// Platform routes adapted from lxserver v2.2.0's musicSdk/*/tipSearch.js.
const rows = value => Array.isArray(value) ? value : []
const names = (items, field) => rows(items).map(item => item?.[field])
const song = (title, artist) => typeof title === 'string' && title.trim()
  ? [title, artist].filter(value => typeof value === 'string' && value.trim()).join(' - ')
  : ''

export function makeSearchTips({ httpFetch, weapi }) {
  const active = new Map()
  const endpoints = {
    kw: (key) => [
      `https://tips.kuwo.cn/t.s?corp=kuwo&newver=3&p2p=1&notrace=0&c=mbox&w=${key}&encoding=utf8&rformat=json`,
      { headers: { Referer: 'https://www.kuwo.cn/' } },
      body => names(body?.WORDITEMS, 'RELWORD'),
    ],
    kg: (key) => [
      `https://searchtip.kugou.com/getSearchTip?MusicTipCount=10&keyword=${key}`,
      { headers: { Referer: 'https://www.kugou.com/' } },
      body => names(body?.data?.[0]?.RecordDatas, 'HintInfo'),
    ],
    tx: (key) => [
      `https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg?is_xml=0&format=json&key=${key}&loginUin=0&hostUin=0&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq&needNewCode=0`,
      { headers: { Referer: 'https://y.qq.com/portal/player.html' } },
      body => [
        ...names(body?.data?.singer?.itemlist, 'name'),
        ...rows(body?.data?.song?.itemlist).map(item => song(item?.name, item?.singer)),
      ],
    ],
    wy: (_, query) => [
      'https://music.163.com/weapi/search/suggest/web',
      { method: 'POST', headers: { Referer: 'https://music.163.com/', Origin: 'https://music.163.com/' }, form: weapi({ s: query }) },
      body => [
        ...names(body?.result?.artists, 'name'),
        ...rows(body?.result?.songs).map(item => song(item?.name, names(item?.artists, 'name').filter(Boolean).join('、'))),
      ],
    ],
    mg: (key) => [
      `https://app.u.nf.migu.cn/pc/resource/content/tone_search_suggest/v1.0?text=${key}`,
      {},
      body => [...names(body?.data?.singerList, 'singerName'), ...names(body?.data?.songList, 'songName')],
    ],
  }

  async function search({ source, query, requestID }) {
    if (!Object.hasOwn(endpoints, source) || typeof query !== 'string' || !query.trim() || query.length > 200) return { tips: [] }
    const [url, options, parse] = endpoints[source](encodeURIComponent(query), query)
    const request = httpFetch(url, options)
    active.set(requestID, request)
    try {
      const { statusCode, body } = await request.promise
      if (statusCode !== 200) return { tips: [] }
      const tips = parse(body).filter(value => typeof value === 'string' && value.trim())
      return { tips: tips.slice(0, 30) }
    } finally {
      if (active.get(requestID) === request) active.delete(requestID)
    }
  }

  function cancel(requestID) {
    active.get(requestID)?.cancel()
    active.delete(requestID)
  }

  async function batch({ sources, query }, timeout = 2000) {
    const groups = {}
    await Promise.all([...new Set(rows(sources))].filter(source => Object.hasOwn(endpoints, source)).map(async source => {
      const requestID = Symbol(source)
      let timer
      try {
        const result = await Promise.race([
          search({ source, query, requestID }),
          new Promise(resolve => { timer = setTimeout(resolve, timeout) }),
        ])
        if (result?.tips.length) groups[source] = result.tips
      } catch {
        // The other platforms can still provide suggestions.
      } finally {
        clearTimeout(timer)
        cancel(requestID)
      }
    }))
    return { groups }
  }

  return { search, batch, cancel }
}
