const artistSeparator = /\s*(?:、|[,，/&／;；])\s*|\s+(?:feat\.?|ft\.?)\s+/iu
const normalize = value => String(value ?? '').normalize('NFKC').trim().toLowerCase().replace(/\s+/g, ' ')
const artistNames = value => String(value ?? '').split(artistSeparator).map(normalize).filter(Boolean)
const songId = row => String(row?.songmid || row?.songId || row?.copyrightId || row?.id || row?.hash || '')
const title = row => row?.name || row?.title || ''
const artist = row => row?.singer || row?.artist || ''
const songKey = row => `${normalize(title(row))}:\0${artistNames(artist(row)).sort().join(',')}`

function combine(results, excluded = new Set(), limit = 30) {
  const lists = results.filter(result => result.status === 'fulfilled').map(result => result.value)
  if (!lists.length) throw Error('所选平台暂未返回结果')
  const seen = new Set(excluded)
  const list = []
  for (let i = 0; i < Math.max(...lists.map(rows => rows.length)) && list.length < limit; i++) {
    for (const rows of lists) {
      const row = rows[i]
      if (!row || !songId(row) || !title(row)) continue
      const key = songKey(row)
      const id = `${row.source}:${songId(row)}`
      if (seen.has(key) || seen.has(id)) continue
      seen.add(key)
      seen.add(id)
      list.push(row)
      if (list.length === limit) break
    }
  }
  return { list }
}

export async function discoveryRadar(catalog, sources, input) {
  const seeds = Array.isArray(input) ? input.slice(0, 5) : input ? [input] : []
  const artists = new Map()
  const excluded = new Set()
  for (const seed of seeds) {
    const artistName = String(artist(seed)).split(artistSeparator)[0].trim()
    const wanted = normalize(artistName)
    if (wanted && !artists.has(wanted)) artists.set(wanted, artistName)
    if (songId(seed)) excluded.add(`${seed.source}:${songId(seed)}`)
    if (title(seed)) excluded.add(songKey(seed))
  }
  if (!artists.size) throw Error('请选择带歌手信息的歌曲，或输入歌手名')
  const results = await Promise.allSettled(sources.flatMap(source =>
    Array.from(artists, async ([wanted, artistName]) => {
      const data = await catalog('search', source, { query: artistName, page: 1 })
      return data.list.filter(row => artistNames(artist(row)).includes(wanted)).slice(0, 12)
    })
  ))
  return combine(results, excluded)
}

export async function discoveryScene(catalog, sources, keyword) {
  const results = await Promise.allSettled(sources.map(async source => {
    const candidates = await catalog('lists', source, { query: keyword, page: 1 })
    const tracks = []
    let lastError
    for (const list of candidates.list.slice(0, 3)) {
      const id = list.id || list.listId || list.playlistId
      if (!id) continue
      try {
        const detail = await catalog('list', source, { id, page: 1 })
        tracks.push(...detail.list.slice(0, 12))
      } catch (error) { lastError = error }
      if (tracks.length >= 18) break
    }
    if (!tracks.length && lastError) throw lastError
    return tracks
  }))
  return combine(results)
}

const newSongCharts = { wy: '3779629', tx: '27', kg: '21608', kw: '17', mg: '27553319' }

export async function discoveryNewSongs(catalog, sources, page) {
  const results = await Promise.allSettled(sources.map(source =>
    catalog('chart', source, { id: newSongCharts[source], page })
  ))
  const data = combine(results.map(result => result.status === 'fulfilled'
    ? { status: 'fulfilled', value: sources.length > 1 ? result.value.list.slice(0, 20) : result.value.list }
    : result), new Set(), Infinity)
  return { ...data, more: results.some(result => result.value?.more),
    failed: sources.filter((source, index) => results[index].status === 'rejected') }
}
