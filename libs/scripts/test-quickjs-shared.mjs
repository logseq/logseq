import samples from '../../test/fixtures/unicode.json' with { type: 'json' }
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { activate, logseq, ui } from '../src/LSPlugin.quickjs.ts'

test('shared surfaces dispatch through one slot and preserve only live targets', async () => {
  const callbacks = []
  const trees = new Map()
  const descriptors = new Map()
  const host = {
    getPluginInfo: async () => ({
      id: 'test', runtime: 'quickjs', grantedCapabilities: ['editor_command'],
      workspace: { version: 1, granted: true, operations: ['UI.surfaceActions'] },
    }),
    allocateCallback: async fn => ({ slot: callbacks.push(event => fn(host, event)) }),
    registerSurface: async descriptor => descriptors.set(descriptor.key, descriptor),
    setUiTree: async (key, tree) => trees.set(key, tree),
  }
  const rowLabel = samples.mixed
  const view = () => {
    const rows = logseq.state(['A', 'B', 'C'])
    const count = logseq.state(0)
    return () => ui.column([
      ui.button({ label: 'Reverse', actionKey: 'reverse', onPress: () => { rows.value = rows.value.slice().reverse() } }),
      ui.button({ label: 'More', actionKey: 'more', onPress: () => { count.value++ } }),
      ...rows.value.map(name => ui.button({ label: 'Delete', onPress: () => {
        rows.value = rows.value.filter(id => id !== name)
      } })),
      ...rows.value.map(name => ui.button({ label: name, actionKey: 'remove:' + name, onPress: () => {
        rows.value = rows.value.filter(id => id !== name)
      } })),
      ...Array.from({ length: count.value }, () => ui.column(Array.from({ length: 256 }, (_, index) =>
        ui.button({ label: index === 0 ? rowLabel : 'Row', onPress() {} })))),
    ])
  }
  void logseq.ready(async () => {
    await logseq.UI.pane({ key: 'pane', title: 'Pane' }, view())
    await logseq.Workspace.registerSidebar('sidebar', view())
    await logseq.UI.popup({ key: 'popup', title: 'Popup' }, view())
  })
  await activate(host)
  for (const key of ['pane', 'sidebar', 'popup']) {
    const send = callbacks[descriptors.get(key).actionSlot - 1]
    const children = () => trees.get(key).children
    const [reverse, more, first, , , , beta] = children().map(c => c.onPress.slot)
    const press = action => send({ key, action, args: null })
    await press(first)
    await press(first)
    assert.deepEqual(children().slice(-2).map(c => c.label), ['B', 'C'])
    await press(reverse)
    assert.equal(children().at(-1).label, 'B')
    await press(beta)
    assert.equal(children().at(-1).label, 'C')
    await press(beta)
    await press(more)
    assert.equal(children().at(-1).children.length, 256)
    assert.equal(children().at(-1).children[0].label, rowLabel)
    await press(more)
    await press(more)
    const accepted = trees.get(key)
    await press(more)
    assert.equal(trees.get(key), accepted)
    assert.equal('actionKey' in children()[0], false)
  }
  assert.equal(callbacks.length, 3)
})
