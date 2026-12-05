const host = 'https://music.163.com'
const normalize = value => String(value ?? '').normalize('NFKC').toLowerCase().trim().replace(/\s+/g, ' ')
const songName = value => normalize(value).replace(/\s*\((?:explicit|clean|official (?:music )?video)\)$/, '')
const singers = value => normalize(value).split(/\s*[,，、;/&]+\s*/).filter(Boolean)
const match = id => ({ hasMv: Boolean(id), mvId: id ? String(id) : '', mvSource: 'wy' })

export function makeSongMvLookup({ httpFetch, weapi }) {
  async function request(path, payload, encrypted = false) {
    const { statusCode, body } = await httpFetch(host + path, { method: 'POST', timeout: 5000,
      headers: { Referer: host + '/', Origin: host }, form: encrypted ? weapi(payload) : payload }).promise
    if (statusCode !== 200 || body?.code !== 200) throw Error('网易云暂未返回 MV 数据')
    return body
  }

  return async songs => {
    const entries = Array.isArray(songs) ? songs : []
    const ids = entries.filter(song => song.source === 'wy' && /^\d+$/.test(song.songmid)).map(song => song.songmid)
    const primary = new Map()
    if (ids.length) {
      try {
        const { songs: tracks } = await request('/weapi/v3/song/detail', {
          c: JSON.stringify(ids.map(id => ({ id }))), ids: JSON.stringify(ids),
        }, true)
        for (const track of tracks ?? []) primary.set(String(track.id), track.mv || '')
      } catch { /* Try title and artist matching if the detail endpoint is unavailable. */ }
    }

    const result = {}
    const searches = new Map()
    let cursor = 0
    async function worker() {
      while (cursor < entries.length) {
        const song = entries[cursor++]
        const id = song.source === 'wy' ? primary.get(song.songmid) : ''
        if (id) { result[song.key] = match(id); continue }
        const name = songName(song.name)
        const artists = singers(song.singer)
        if (!name || !artists.length) { result[song.key] = match(''); continue }
        const key = JSON.stringify([name, artists[0]])
        if (!searches.has(key)) searches.set(key, request('/api/cloudsearch/pc', {
          s: `${name} ${artists[0]}`, type: 1004, limit: 8, offset: 0,
        }))
        try {
          const { result: found } = await searches.get(key)
          const video = found?.mvs?.find(item => item.id && songName(item.name) === name &&
            [...singers(item.artistName), ...(item.artists ?? []).flatMap(artist => singers(artist.name))].includes(artists[0]))
          result[song.key] = match(video?.id)
        } catch { /* Leave failed lookups uncached so a later visit can retry. */ }
      }
    }
    await Promise.all(Array.from({ length: Math.min(entries.length, 4) }, worker))
    return { result }
  }
}
