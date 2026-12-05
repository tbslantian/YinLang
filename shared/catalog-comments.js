import { decodeName } from './catalog-format.js'
import { selectTrack } from './library-lyrics.js'

const limit = 20
const token = /^[a-zA-Z0-9_-]{1,128}$/
const numeric = /^\d{1,32}$/
const stringId = value => typeof value === 'string' || typeof value === 'number' ? String(value).trim() : ''

function identity(source, music) {
  if (!music) return null
  const meta = music.meta || {}
  const prefix = new RegExp('^' + source + '_')
  const ids = [music.songmid, meta.songId, music.id, music.songId]
    .map(value => stringId(value).replace(prefix, ''))
  const songmid = ids.find(id => (source === 'wy' || source === 'kw' ? numeric : token).test(id))
  if (source === 'kg') {
    const hash = [music.hash, meta.hash, ...ids].map(stringId)
      .map(id => id.match(/(?:^|_)([a-f0-9]{32})$/i)?.[1]).find(Boolean)
    return hash ? { hash } : null
  }
  if (!songmid) return null
  if (source === 'tx') {
    const songId = [music.songId, meta.id, meta.songId, ...ids].map(stringId).find(id => numeric.test(id))
    return { songmid, songId }
  }
  if (source === 'mg') {
    const copyrightId = stringId(music.copyrightId || meta.copyrightId)
    const songId = [music.songId, music.songmid].map(stringId)
      .find(id => token.test(id) && id !== copyrightId)
    return { songmid, songId, copyrightId }
  }
  return { songmid }
}

function renderable(row, replies = true) {
  return {
    userName: decodeName(row.userName),
    text: decodeName(row.text),
    time: typeof row.timeStr === 'string' ? row.timeStr : '',
    location: typeof row.location === 'string' ? row.location : '',
    likes: row.likedCount == null ? null : Math.max(0, Number(row.likedCount) || 0),
    reply: replies && Array.isArray(row.reply)
      ? row.reply.filter(item => item && typeof item === 'object').map(item => renderable(item, false))
      : [],
  }
}

export function makeComments(adapters, platforms) {
  let matched = null
  const latestPages = new Map()

  async function match(input) {
    if (typeof input?.title !== 'string' || !input.title.trim() ||
        typeof input?.artist !== 'string' || !input.artist.trim()) return null
    let received = false
    for (const source of platforms) {
      let timer
      try {
        const result = await Promise.race([
          adapters[source][0].search(input.title + ' ' + input.artist, 1, limit),
          new Promise(resolve => { timer = setTimeout(resolve, 3000) }),
        ])
        const rows = Array.isArray(result) ? result : result?.list
        if (!Array.isArray(rows)) continue
        received = true
        const candidate = selectTrack(rows, input)
        const music = identity(source, candidate)
        if (music) return { source, music }
      } catch {
        // Keep looking when an individual platform is unavailable.
      } finally { clearTimeout(timer) }
    }
    if (!received) throw Error('音乐平台暂时无法查询')
    return null
  }

  async function selectMatch(input) {
    const key = JSON.stringify(input)
    if (matched?.key === key) return matched.track
    const track = await match(input)
    matched = { key, track }
    return track
  }

  async function comments(args) {
    const source = args.source
    const music = platforms.includes(source) ? identity(source, args.music) : null
    const track = music ? { source, music } : await selectMatch(args.match)
    if (!track) return { source: '', comments: [], total: 0, more: false }
    const adapter = adapters[track.source][4]
    const suppliedPage = Number(args.page)
    const page = Number.isSafeInteger(suppliedPage) && suppliedPage > 0 ? suppliedPage : 1
    const hot = args.type === 'hot'
    const fetch = index => hot ? adapter.getHotComment({ ...track.music }, index, limit)
      : adapter.getComment({ ...track.music }, index, limit)

    if (!hot && ['wy', 'mg'].includes(track.source)) {
      const key = track.music.songmid
      const previous = latestPages.get(track.source)
      // Restore cursors after the Android runtime has been recreated.
      for (let index = (previous?.key === key ? previous.page : 0) + 1; index < page; index++) {
        await fetch(index)
        latestPages.set(track.source, { key, page: index })
      }
      const result = await fetch(page)
      latestPages.set(track.source, { key, page })
      return format(result, track.source, page)
    }
    return format(await fetch(page), track.source, page)
  }
  // The upstream comment objects retain mutable cursor and request state.
  let pending = Promise.resolve()
  return args => {
    const result = pending.then(() => comments(args))
    pending = result.catch(() => {})
    return result
  }
}

function format(result, source, page) {
  if (!Array.isArray(result?.comments)) throw Error('平台未返回有效的评论')
  const rows = result.comments.filter(row => row && typeof row === 'object')
  const total = Math.max(0, Number(result.total) || 0)
  const pages = Math.max(Number(result.maxPage) || 0, Math.ceil(total / limit))
  return { source, comments: rows.map(row => renderable(row)), total, more: rows.length > 0 && page < pages }
}
