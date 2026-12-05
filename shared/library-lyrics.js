const normalized = value => String(value ?? '').normalize('NFKC').toLowerCase().replace(/[^\p{L}\p{N}\p{M}]/gu, '')

function artists(value) {
  return new Set(String(value ?? '').normalize('NFKC')
    .split(/[、;]+|\s+[,&/]\s*|,\s+/u).map(normalized).filter(Boolean))
}

function sameArtist(expected, actual) {
  if (normalized(expected) === normalized(actual)) return true
  const wanted = artists(expected)
  const found = artists(actual)
  return wanted.size === found.size && [...wanted].every(artist => found.has(artist))
}

function seconds(interval) {
  const value = String(interval ?? '')
  return /^\d{1,3}(?::\d{2}){1,2}$/.test(value)
    ? value.split(':').reduce((total, part) => total * 60 + Number(part), 0)
    : 0
}

export function selectTrack(rows, input) {
  const title = normalized(input.title)
  const album = normalized(input.album)
  const duration = Number(input.duration) || 0
  let best = null
  let bestScore = -Infinity
  for (const track of rows) {
    if (normalized(track?.name) !== title || !sameArtist(input.artist, track?.singer)) continue
    const length = seconds(track.interval)
    const delta = duration > 0 && length > 0 ? Math.abs(length - duration) : null
    // The same title and artist can still refer to a live cut or a different edit.
    if (delta != null && delta > Math.max(4, Math.min(8, duration * .02))) continue
    const albumMatch = album && normalized(track.albumName) === album
    const score = (albumMatch ? 10 : 0) + (delta == null ? 0 : 20 - delta)
    if (score > bestScore) { best = track; bestScore = score }
  }
  return best
}

function hasWords(value) {
  return String(value ?? '').split(/\r?\n/).some(line => {
    const text = line.replace(/\[[^\]]*\]|<[^>]*>/g, '').trim()
    return text && !/^https?:\/\//i.test(text)
  })
}

function hasWordTiming(value) {
  const lineTag = /^\[\d+:\d+(?:[.:]\d+)?\]/
  const wordTag = /<(?:\d+,\d+(?:,\d+)?|\d+:\d+(?:[.:]\d+)?)>/
  return String(value ?? '').split(/\r?\n/).some(line => {
    const text = line.trim()
    return lineTag.test(text) && text.split(wordTag).slice(1).some(hasWords)
  })
}

export async function matchLibraryLyrics(input, platforms, search, fetchLyric) {
  if (!normalized(input.title) || !normalized(input.artist)) return {}
  const keyword = `${input.title} ${input.artist}`
  let fallback
  for (const source of platforms) {
    if (source === input.excludeSource) continue
    let timer
    let expired = false
    const deadline = new Promise(resolve => {
      timer = setTimeout(() => { expired = true; resolve(null) }, 3500)
    })
    const attempt = async () => {
      const result = await search(source, keyword)
      const track = selectTrack(Array.isArray(result) ? result : result?.list || [], input)
      if (expired || !track) return null
      const lyric = await fetchLyric(source, track)
      return hasWords(lyric?.lyric) || hasWords(lyric?.lxlyric) ? lyric : null
    }
    try {
      const lyric = await Promise.race([attempt(), deadline])
      if (!lyric) continue
      if (!input.preferWordTiming || hasWordTiming(lyric.lxlyric) || hasWordTiming(lyric.lyric)) return lyric
      fallback ??= lyric
    } catch {
      // A provider can be unavailable while another still has the lyric.
    } finally {
      clearTimeout(timer)
    }
  }
  return fallback ?? {}
}
