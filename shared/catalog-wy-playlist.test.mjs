import assert from 'node:assert/strict'
import test from 'node:test'
import { makeWyPlaylistDetail } from './catalog-wy-playlist.js'

const ok = data => ({ statusCode: 200, body: { code: 200, ...data } })

function fixture(respond) {
  const calls = []
  const detail = makeWyPlaylistDetail({
    playlists: {
      getListId: async raw => ({ id: raw.replace('https://music.163.com/#/playlist?id=', '') }),
      filterListDetail: ({ playlist, privileges }) => playlist.tracks.map((track, i) => {
        assert.equal(privileges[i].id, track.id)
        return track.id
      }),
    },
    httpFetch: (address, { form }) => {
      const path = new URL(address).pathname
      calls.push({ path, form })
      return { promise: Promise.resolve(respond(path, form)) }
    },
    weapi: data => data,
  })
  return { detail, calls }
}

test('fills a partial NetEase playlist in bounded batches and preserves order across pages', async () => {
  const ids = Array.from({ length: 1002 }, (_, i) => i + 1)
  const tracks = ids.map(id => ({ id }))
  const { detail, calls } = fixture((path, form) => {
    if (path === '/weapi/v6/playlist/detail') {
      assert.equal(form.id, '18359211192')
      return ok({ playlist: { trackIds: tracks, tracks: tracks.slice(0, 10), name: 'Public playlist' }, privileges: tracks.slice(0, 10) })
    }
    assert.equal(path, '/weapi/v3/song/detail')
    const songs = JSON.parse(form.c).reverse()
    assert.ok(songs.length <= 100)
    return ok({ songs, privileges: [...songs].reverse() })
  })
  const first = await detail('https://music.163.com/#/playlist?id=18359211192', 1)
  assert.equal(first.total, 1002)
  assert.equal(first.info.name, 'Public playlist')
  assert.deepEqual(first.list, ids.slice(0, 1000))
  assert.equal(calls.length, 11)
  const second = await detail('18359211192', 2)
  assert.deepEqual(second.list, [1001, 1002])
  assert.equal(calls.length, 13)
})

test('reuses complete playlist tracks and reports upstream failure without retrying the old gateway', async () => {
  const tracks = [{ id: 2 }, { id: 1 }]
  const { detail, calls } = fixture((path, { id }) => id === '42'
    ? { statusCode: 502, body: '<html>Bad Gateway</html>' }
    : ok({ playlist: { trackIds: tracks, tracks }, privileges: tracks }))
  assert.deepEqual((await detail('1', 1)).list, [2, 1])
  assert.equal(calls.length, 1)
  await assert.rejects(detail('42', 1), /请刷新重试/)
  assert.equal(calls.length, 2)
})
