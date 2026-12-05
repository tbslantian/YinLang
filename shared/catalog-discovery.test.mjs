import assert from 'node:assert/strict'
import { test } from 'node:test'
import { discoveryNewSongs, discoveryRadar, discoveryScene } from './catalog-discovery.js'

test('radar excludes its seed and interleaves related songs from available platforms', async () => {
  const track = (source, songmid, name, singer = 'Beyond') => ({ source, songmid, name, singer })
  const catalog = async (operation, source, args) => {
    assert.equal(operation, 'search')
    assert.equal(args.query, 'Beyond')
    if (source === 'kg') throw Error('Unavailable')
    if (source === 'wy') return { list: [
      track(source, '1', '海阔天空'), track(source, '2', '光辉岁月'), track(source, '3', '真的爱你'),
    ] }
    return { list: [
      track(source, '12', '光辉岁月', 'ＢＥＹＯＮＤ'), track(source, '13', '喜欢你'), track(source, '14', '海阔天空', '其他艺人'),
    ] }
  }
  const { list } = await discoveryRadar(catalog, ['wy', 'tx', 'kg'], track('wy', '1', '海阔天空'))
  assert.deepEqual(list.map(item => item.name), ['光辉岁月', '喜欢你', '真的爱你'])
})

test('scene tries the next playlist when a matching playlist cannot be loaded', async () => {
  const catalog = async (operation, source, args) => {
    assert.equal(source, 'tx')
    if (operation === 'lists') {
      assert.equal(args.query, '运动')
      return { list: [{ id: 'gone' }, { id: 'available' }] }
    }
    assert.equal(operation, 'list')
    if (args.id === 'gone') throw Error('Removed playlist')
    return { list: [{ id: '1', name: 'Running', source }, { id: '1', name: 'Running', source }] }
  }
  const { list } = await discoveryScene(catalog, ['tx'], '运动')
  assert.deepEqual(list.map(item => item.name), ['Running'])
})

test('radar uses up to five seeds, looks up each artist once and excludes every selected track', async () => {
  const song = (name, singer) => ({ name, singer, source: 'wy', songmid: name })
  const seeds = [song('A1', 'Artist A'), song('B1', 'Artist B'), song('A2', 'Ａｒｔｉｓｔ Ａ'),
    song('C1', 'Artist C'), song('D1', 'Artist D'), song('E1', 'Artist E')]
  const queries = []
  const catalog = async (operation, source, { query }) => {
    assert.equal(operation, 'search')
    assert.equal(source, 'wy')
    queries.push(query)
    return { list: [...seeds, song(`${query} recommendation`, query)] }
  }
  const { list } = await discoveryRadar(catalog, ['wy'], seeds)
  assert.deepEqual(queries, ['Artist A', 'Artist B', 'Artist C', 'Artist D'])
  assert.deepEqual(list.map(track => track.name).sort(), queries.map(artist => `${artist} recommendation`))
})

test('new songs loads selected providers and retains good results when one provider fails', async () => {
  const calls = []
  const catalog = async (operation, source, args) => {
    calls.push([operation, source, args.id, args.page])
    if (source === 'tx') throw Error('Unavailable')
    return { list: [{ source, songmid: `${source}-1`, name: `${source} song` }], more: source === 'mg' }
  }
  const result = await discoveryNewSongs(catalog, ['tx', 'kg', 'mg'], 2)
  assert.deepEqual(calls, [['chart', 'tx', '27', 2], ['chart', 'kg', '21608', 2], ['chart', 'mg', '27553319', 2]])
  assert.deepEqual(result.list.map(song => song.source), ['kg', 'mg'])
  assert.deepEqual(result.failed, ['tx'])
  assert.equal(result.more, true)
})
