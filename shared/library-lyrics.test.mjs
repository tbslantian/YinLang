import test from 'node:test'
import assert from 'node:assert/strict'
import { makeCatalog } from './catalog-api.js'

test('Navidrome lyric matching rejects other artists and edits before looking up provider lyrics', async () => {
  const calls = []
  const song = (songmid, singer, interval, albumName, name = '星河') => ({ songmid, name, singer, interval, albumName })
  const doc = { lyric: '[00:01.00]星河', tlyric: '[00:01.00]River', lxlyric: '[00:01.00]<0,200>星<200,200>河' }
  const catalog = makeCatalog({
    wy: [{
      search: async keyword => {
        calls.push(keyword)
        return { list: [
          song('cover', '另一个歌手', '03:58', '夜空'),
          song('live-name', '甲、乙', '03:58', '夜空', '星河（Live）'),
          song('long-edit', '甲、乙', '04:35', '夜空'),
          song('compilation', '甲、乙', '03:58', '精选'),
          song('original', '乙、甲', '03:59', '夜空'),
        ] }
      },
    }, {}, {}, id => {
      calls.push(id)
      return { promise: Promise.resolve(doc) }
    }],
  })

  assert.deepEqual(await catalog('library-lyric', { title: '星河', artist: '甲; 乙', album: '夜空', duration: 238 }), doc)
  assert.deepEqual(calls, ['星河 甲; 乙', 'original'])
})

test('online lookup tries the next platform when the matched track has no lyric text', async () => {
  const calls = []
  const candidate = { songmid: 'real-id', name: 'Moon Song', singer: 'Echo', interval: '04:00' }
  const doc = { lyric: '[00:01.00]Test', tlyric: '', lxlyric: '' }
  const catalog = makeCatalog({
    wy: [{ search: async () => ({ list: [candidate] }) }, {}, {}, () => {
      calls.push('wy')
      return { promise: Promise.resolve({ lyric: '[ar:Echo]\n[00:00.00]' }) }
    }],
    tx: [{ search: async () => ({ list: [candidate] }) }, {}, {}, { getLyric(track) {
      calls.push(track.songmid)
      return { promise: Promise.resolve(doc) }
    } }],
  })

  assert.deepEqual(await catalog('library-lyric', { title: 'Ｍｏｏｎ Song', artist: 'echo', duration: 240 }), doc)
  assert.deepEqual(calls, ['wy', 'real-id'])
  assert.deepEqual(await catalog('library-lyric', { title: 'Moon Song' }), {})
  assert.deepEqual(calls, ['wy', 'real-id'])
})
