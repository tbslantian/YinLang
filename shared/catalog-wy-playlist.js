import { formatPlayCount } from './catalog-format.js'

const host = 'https://music.163.com'
const pageSize = 1000
const songBatchSize = 100

export function makeWyPlaylistDetail({ playlists, httpFetch, weapi }) {
  return async (rawId, page) => {
    const { id, cookie } = await playlists.getListId(String(rawId ?? '')).catch(() => {
      throw Error('暂时无法打开网易云分享链接，请重试。')
    })
    if (!/^\d+$/.test(id)) throw Error('无法识别网易云歌单 ID。')

    const headers = { Referer: host + '/', Origin: host, ...(cookie ? { Cookie: cookie } : {}) }
    const request = (path, data) => httpFetch(host + path, { method: 'POST', headers, form: weapi(data) }).promise
    const { statusCode, body } = await request('/weapi/v6/playlist/detail', { id, n: page === 1 ? pageSize : 10, s: 8 })
      .catch(() => { throw Error('暂时无法连接网易云歌单接口，请刷新重试。') })
    if ([statusCode, body?.code].some(code => code === 401 || code === 403)) {
      throw Error('网易云拒绝访问此歌单，可能需要登录或歌单已设为私密。')
    }
    const playlist = body?.playlist
    if (statusCode !== 200 || body?.code !== 200 || !Array.isArray(playlist?.trackIds)) {
      throw Error('暂时无法读取网易云歌单，请刷新重试。')
    }

    const total = playlist.trackIds.length
    const ids = playlist.trackIds.slice((page - 1) * pageSize, page * pageSize).map(track => track.id)
    const tracks = new Map((playlist.tracks ?? []).map(track => [String(track.id), track]))
    const privileges = new Map((body.privileges ?? []).map(row => [String(row.id), row]))
    const missing = ids.filter(id => !tracks.has(String(id)) || !privileges.has(String(id)))
    for (let start = 0; start < missing.length; start += songBatchSize) {
      const batch = missing.slice(start, start + songBatchSize)
      const { statusCode, body } = await request('/weapi/v3/song/detail', {
        c: JSON.stringify(batch.map(id => ({ id }))),
        ids: JSON.stringify(batch),
      }).catch(() => { throw Error('暂时无法获取网易云歌单里的歌曲，请刷新重试。') })
      if (statusCode !== 200 || body?.code !== 200 || !Array.isArray(body?.songs)) {
        throw Error('暂时无法获取网易云歌单里的歌曲，请刷新重试。')
      }
      for (const song of body.songs) tracks.set(String(song.id), song)
      for (const row of body.privileges ?? []) privileges.set(String(row.id), row)
    }

    const ordered = ids.flatMap(id => tracks.has(String(id)) ? [tracks.get(String(id))] : [])
    const list = playlists.filterListDetail({
      playlist: { tracks: ordered },
      privileges: ordered.map(track => ({ ...privileges.get(String(track.id)), id: track.id })),
    })
    return {
      list, page, limit: pageSize, total, source: 'wy',
      info: {
        name: playlist.name,
        img: playlist.coverImgUrl,
        desc: playlist.description,
        author: playlist.creator?.nickname,
        play_count: formatPlayCount(playlist.playCount),
      },
    }
  }
}
