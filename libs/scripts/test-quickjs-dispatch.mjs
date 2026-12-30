import samples from '../../test/fixtures/unicode.json' with { type: 'json' }
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { activate, logseq, ui } from '../src/LSPlugin.quickjs.ts'

test('one factory slot routes accepted actions and discards stale events', async () => {
  const trees = new Map()
  const calls = []
  const closed = []
  let dispatch
  let reject = false
  const host = {
    getPluginInfo: async () => ({
      id: 'test', runtime: 'quickjs', grantedCapabilities: ['editor_command'],
      workspace: { version: 1, granted: true, operations: ['UI.paneFactory.v2'] },
    }),
    allocateCallback: async callback => {
      assert.equal(dispatch, undefined)
      dispatch = args => callback(host, args)
      return { slot: 1 }
    },
    registerSurface: async descriptor => assert.equal(descriptor.instanceVersion, 2),
    setUiTree: async (key, tree) => {
      if (reject) throw new Error('rejected tree')
      trees.set(key, tree)
    },
  }
  void logseq.ready(() => logseq.UI.paneFactory({ key: 'notes', title: 'Notes' }, ({id, onClose}) => {
    onClose(() => closed.push(id))
    const n = logseq.state(0)
    if (id === ':4') {
      const field = logseq.state('')
      return () => ui.input({ value: field, onChange: ({ value }) => { field.value = value } })
    }
    if (id === ':5') {
      const rows = logseq.state(['Alpha', 'Beta', 'Gamma'])
      return () => ui.column(rows.value.map(name => ui.button({ label: 'Delete', onPress() {
        rows.value = rows.value.filter(row => row !== name)
      } })))
    }
    if (id === ':3') return () => ui.column(Array.from({ length: 3 }, () =>
      ui.column(Array.from({ length: 400 }, () => ui.button({ label: 'Large', onPress() {} })))))
    return () => ui.button({ label: 'Click ' + n.value, onPress: args => {
      calls.push([id, args])
      n.value++
    } })
  }))
  await activate(host)
  const open = key => dispatch({ key, opened: true })
  const press = (key, action) => dispatch({ key, action, args: { value: 'x' } })
  const slot = key => trees.get(key).onPress.slot
  await open(':1')
  await open(':2')
  const original = slot(':1')
  await press(':2', original)
  reject = true
  await press(':1', original)
  reject = false
  await press(':1', original)
  assert.equal(trees.get(':1').label, 'Click 2')
  await press(':1', original)
  const old = slot(':1')
  await dispatch({ key: ':1', opened: true, visible: false })
  await press(':1', old)
  reject = true
  await assert.rejects(dispatch({ key: ':1', opened: true, visible: true }), /rejected tree/)
  reject = false
  await open(':1')
  await press(':1', old)
  assert.deepEqual(closed, [])
  assert.equal(calls.length, 2)
  await press(':1', slot(':1'))
  assert.equal(trees.get(':1').label, 'Click 3')
  await dispatch({ key: ':1', opened: false })
  await press(':1', slot(':1'))
  await assert.rejects(open(':3'), /1024 actions/)
  assert.deepEqual(closed, [':1', ':3'])
  await press(':2', slot(':2'))
  assert.equal(calls.length, 4)
  assert.deepEqual(calls.at(-1), [':2', { value: 'x' }])
  await open(':5')
  const first = trees.get(':5').children[0].onPress.slot
  await press(':5', first)
  await press(':5', first)
  assert.equal(trees.get(':5').children.length, 2)
  await open(':4')
  const action = trees.get(':4').onChange.slot
  for (const value of ['r', 're', 'red', samples.tools_graph, samples.case_input, samples.shalom, samples.mixed, samples.rare_nfd]) {
    await dispatch({ key: ':4', action, args: { value } })
    assert.equal(trees.get(':4').value, value)
  }
})
