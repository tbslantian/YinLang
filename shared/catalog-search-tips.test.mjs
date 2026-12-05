import test from 'node:test'
import assert from 'node:assert/strict'
import { makeCatalog } from './catalog-api.js'
import { makeSearchTips } from './catalog-search-tips.js'

test('a pinyin query uses the selected platform suggestion route', async () => {
  const searchTips = makeSearchTips({ httpFetch(address, { headers }) {
    const url = new URL(address)
    assert.equal(url.host, 'c.y.qq.com')
    assert.equal(url.searchParams.get('key'), 'zhou jie')
    assert.equal(headers.Referer, 'https://y.qq.com/portal/player.html')
    return { promise: Promise.resolve({ statusCode: 200, body: { data: {
      singer: { itemlist: [{ name: '周杰伦' }] },
      song: { itemlist: [{ name: '晴天', singer: '周杰伦' }] },
    } } }) }
  } })
  const catalog = makeCatalog({}, null, searchTips)
  assert.deepEqual(await catalog('search-tips-batch', { sources: ['tx'], query: 'zhou jie' }),
    { groups: { tx: ['周杰伦', '晴天 - 周杰伦'] } })
})

test('aggregation retains successful results when a platform fails or stalls', async () => {
  const requests = []
  const tips = makeSearchTips({ httpFetch(address) {
    const host = new URL(address).host
    requests.push(host)
    if (host === 'tips.kuwo.cn') return {
      promise: Promise.resolve({ statusCode: 200, body: { WORDITEMS: [{ RELWORD: '周深' }] } }),
    }
    if (host === 'searchtip.kugou.com') return { promise: Promise.reject(new Error('platform unavailable')) }
    let reject
    return {
      promise: new Promise((resolve, rejectRequest) => { reject = rejectRequest }),
      cancel() { requests.push('cancelled'); reject(new Error('cancelled')) },
    }
  } })
  assert.deepEqual(await tips.batch({ sources: ['kg', 'tx', 'kw', 'kw'], query: 'zhou' }, 25),
    { groups: { kw: ['周深'] } })
  assert.deepEqual(requests, ['searchtip.kugou.com', 'c.y.qq.com', 'tips.kuwo.cn', 'cancelled'])
})
