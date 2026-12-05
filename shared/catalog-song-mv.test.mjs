import assert from 'node:assert/strict'
import { test } from 'node:test'
import { makeSongMvLookup } from './catalog-song-mv.js'

test('finds primary MVs in a batch and matches other platforms by both name and artist', async () => {
  const calls = []
  const lookup = makeSongMvLookup({ weapi: value => value, httpFetch: (address, { form }) => {
    calls.push([address, form])
    return { promise: Promise.resolve({ statusCode: 200, body: address.endsWith('/song/detail')
      ? { code: 200, songs: [{ id: 123, mv: 11 }] }
      : { code: 200, result: { mvs: [
        { id: 22, name: 'Track', artistName: 'Different performer' },
        { id: 33, name: 'Track (Official Video)', artistName: 'Original Artist' },
      ] } } }) }
  } })
  const { result } = await lookup([
    { key: 'wy:123', source: 'wy', songmid: '123', name: 'Track', singer: 'Original Artist' },
    { key: 'kw:456', source: 'kw', songmid: '456', name: 'Track (Explicit)', singer: 'Original Artist' },
    { key: 'kg:789', source: 'kg', songmid: '789', name: 'TRACK', singer: 'ORIGINAL ARTIST' },
    { key: 'tx:999', source: 'tx', songmid: '999', name: 'Track', singer: 'Unrelated Artist' },
  ])
  assert.deepEqual(result['wy:123'], { hasMv: true, mvId: '11', mvSource: 'wy' })
  assert.deepEqual(result['kw:456'], { hasMv: true, mvId: '33', mvSource: 'wy' })
  assert.deepEqual(result['kg:789'], result['kw:456'])
  assert.equal(result['tx:999'].hasMv, false)
  assert.equal(calls.filter(([, form]) => form.s === 'track original artist').length, 1)
})
