import samples from '../../test/fixtures/unicode.json' with { type: 'json' }
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { activate, logseq, ui } from '../src/LSPlugin.quickjs.ts'

test('pane filters are disposable even if the initial render fails', async () => {
  const query = new Map()
  const shown = new Map()
  const shared = logseq.state('all')
  const closed = []
  let dispatch
  const host = {
    getPluginInfo: async () => ({ id: 'test', runtime: 'quickjs', grantedCapabilities: ['editor_command'] }),
    allocateCallback: async callback => {
      dispatch = args => callback(host, args)
      return { slot: 1 }
    },
    registerSurface: async descriptor => {
      assert.equal(descriptor.instanceSlot, 1)
      assert.equal('instanceVersion' in descriptor, false)
    },
    setUiTree: async (key, tree) => {
      if (key === ':3') throw new Error('rejected tree')
      shown.set(key, tree.content)
    },
  }
  void logseq.ready(() => logseq.UI.paneFactory({ key: 'filters', title: 'Filters' }, ({ id, onClose }) => {
    const filter = logseq.state('')
    query.set(id, filter)
    onClose(() => { closed.push(id) })
    return () => ui.text(shared.value + '/' + filter.value)
  }))
  await activate(host)
  await dispatch({ key: ':1', opened: true })
  query.get(':1').value = 'red'
  await dispatch({ key: ':2', opened: true })
  assert.deepEqual([...shown.values()], ['all/red', 'all/'])
  await dispatch({ key: ':2', opened: true, visible: false })
  shared.value = 'new'
  await dispatch({ key: ':1', opened: true, visible: false })
  assert.equal(shown.get(':2'), 'all/')
  shared.value = 'recent'
  await dispatch({ key: ':1', opened: true, visible: true })
  assert.equal(shown.get(':1'), 'recent/red')
  assert.equal(shown.get(':2'), 'all/')
  await dispatch({ key: ':2', opened: true, visible: true })
  assert.equal(shown.get(':2'), 'recent/')
  query.get(':2').value = samples.mixed
  await dispatch({ key: ':2', opened: true, visible: true })
  assert.equal(shown.get(':2'), `recent/${samples.mixed}`)
  query.get(':2').value = ''
  await dispatch({ key: ':1', opened: false })
  query.get(':1').value = 'blue'
  shared.value = 'today'
  await dispatch({ key: ':1', opened: false })
  assert.deepEqual([...shown.values()], ['recent/red', 'today/'])
  await assert.rejects(dispatch({ key: ':3', opened: true }), /rejected tree/)
  assert.deepEqual(closed, [':1', ':3'])
})
