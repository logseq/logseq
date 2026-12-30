import samples from '../../test/fixtures/unicode.json' with { type: 'json' }
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { activate, logseq, ui } from '../src/LSPlugin.quickjs.ts'

test('first publication catches pending writes and updates only dependent views', async () => {
  const trees = new Map()
  const replay = Promise.withResolvers()
  const pending = Promise.withResolvers()
  const read = Promise.withResolvers()
  const label = logseq.state('loading')
  const typed = logseq.state('')
  const choice = logseq.state(false)
  const snapshot = () => ui.text(choice.value ? typed.value : 'no filter')
  const counts = new Map()
  void logseq.ready(async info => {
    assert.equal(info.workspace?.operations.includes('UI.paneFactory'), undefined)
    assert.ok(info.grantedCapabilities.includes('assets'))
    const registration = logseq.Workspace.registerSidebar('sidebar', async () => {
      const value = label.value
      read.resolve()
      await pending.promise
      return ui.text(value)
    })
    await read.promise
    label.value = 'partial'
    label.value = 'loaded'
    pending.resolve()
    await registration
    await replay.promise
    assert.equal(trees.get('sidebar'), 'loaded')
    await logseq.UI.pane({ key: 'filter', title: 'Filter' }, snapshot)
    await logseq.UI.pane({ key: 'static', title: 'Static' }, () => ui.text('static'))
    await logseq.UI.pane({ key: 'ref', title: 'Ref' }, () => ui.text({ content: typed }))
    typed.value = 'a'
    await logseq.UI.pane({ key: 'other', title: 'Other' }, () => ui.text('other'))
    choice.value = true
    typed.value = 'ab'
    const message = `${samples.mixed}\n${samples.tools_graph}`
    await logseq.UI.pane({ key: 'message', title: samples.tools_graph }, () => ui.text(message))
    void logseq.UI.pane({ key: 'unawaited', title: 'List' }, () =>
      ui.column(Array.from({ length: 20 }, () => ui.text('row'))))
  })
  await activate({
    getPluginInfo: async () => ({ id: 'test', runtime: 'quickjs', grantedCapabilities: ['editor_command', 'assets'] }),
    registerSurface: async () => {},
    setUiTree: async (key, tree) => {
      counts.set(key, (counts.get(key) ?? 0) + 1)
      trees.set(key, tree.content)
      if (key === 'sidebar' && counts.get(key) === 2) replay.resolve()
    },
  })
  assert.equal(trees.get('sidebar'), 'loaded')
  assert.equal(counts.get('unawaited'), 1)
  assert.equal(trees.get('filter'), 'ab')
  assert.equal(trees.get('ref'), 'ab')
  assert.equal(trees.get('message'), `${samples.mixed}\n${samples.tools_graph}`)
  assert.equal(counts.get('static'), 1)
  assert.equal(counts.get('other'), 1)
})

test('viewport anchors and multiline input validate options before publication', () => {
  const child = ui.text('latest')
  for (const anchor of ['start', 'end']) {
    assert.doesNotThrow(() => ui.viewport(child, { anchor, resetToken: 0 }))
  }
  for (const resetToken of [-1, 0.5, 2 ** 31, NaN]) {
    assert.throws(() => ui.viewport(child, { anchor: 'end', resetToken }))
  }
  assert.throws(() => ui.viewport(child, { anchor: 'middle', resetToken: 1 }))
  assert.throws(() => ui.input({ multiline: 1, onChange() {} }))
  assert.doesNotThrow(() => ui.input({ multiline: true, onChange() {}, onSubmit() {} }))
})
