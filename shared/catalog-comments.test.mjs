import test from 'node:test'
import assert from 'node:assert/strict'
import { makeCatalog } from './catalog-api.js'

test('dispatches platform comments with native identifiers and normalized replies', async () => {
  const catalog = makeCatalog({
    tx: [null, null, null, null, {
      getHotComment(input, page, limit) {
        assert.deepEqual(input, { songmid: '001trackQQ', songId: '123' })
        assert.deepEqual([page, limit], [1, 20])
        return { total: 50, comments: [{ userName: 'A &amp; B', text: '很喜欢', likedCount: '12',
          reply: [{ text: '同感', timeStr: '刚刚' }] }] }
      },
    }],
  })
  const result = await catalog('comments', { source: 'tx', music: { songmid: 'tx_001trackQQ', meta: { id: 123 } }, type: 'hot' })
  assert.equal(result.source, 'tx')
  assert.equal(result.more, true)
  assert.equal(result.total, 50)
  assert.equal(result.comments[0].userName, 'A & B')
  assert.equal(result.comments[0].likes, 12)
  assert.equal(result.comments[0].reply[0].text, '同感')
})

test('matches library songs by metadata and keeps the chosen source for later pages', async () => {
  let searches = 0
  const catalog = makeCatalog({
    wy: [{ search: async () => {
      searches++
      return { list: [{ name: 'Song', singer: 'Artist', interval: '5:00', songmid: 127 },
        { name: 'Song', singer: 'Artist', interval: '3:25', songmid: 135 }] }
    } }, null, null, null, {
      getHotComment(input, page) {
        assert.equal(input.songmid, '135')
        return { maxPage: 2, comments: [{ text: 'Page ' + page }] }
      },
    }],
  })
  const options = { match: { title: 'Song', artist: 'Artist', duration: 205 }, type: 'hot' }
  const first = await catalog('comments', options)
  const next = await catalog('comments', { ...options, page: 2 })
  assert.equal(first.source, 'wy')
  assert.equal(first.more, true)
  assert.equal(next.more, false)
  assert.equal(searches, 1)
  const mismatch = await catalog('comments', { ...options, match: { ...options.match, artist: 'Different' } })
  assert.equal(mismatch.source, '')
})

test('restores Migu cursor pages when their runtime or track changes', async () => {
  const calls = []
  const catalog = makeCatalog({ mg: [null, null, null, null, {
    getComment({ songmid }, page) {
      calls.push([songmid, page])
      return { total: 100, comments: [{ text: songmid + ':' + page }] }
    },
  }] })
  await catalog('comments', { source: 'mg', music: { songmid: 'MIGU1' }, page: 3 })
  await catalog('comments', { source: 'mg', music: { songmid: 'MIGU2' } })
  await catalog('comments', { source: 'mg', music: { songmid: 'MIGU1' }, page: 2 })
  assert.deepEqual(calls, [['MIGU1', 1], ['MIGU1', 2], ['MIGU1', 3], ['MIGU2', 1], ['MIGU1', 1], ['MIGU1', 2]])
})
