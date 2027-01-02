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

test('select, popover, and split validate props and serialize state refs', async () => {
  const selected = logseq.state('todo')
  const open = logseq.state(false)
  const ratio = logseq.state(0.4)

  const selectNode = ui.select({
    value: selected,
    placeholder: 'Pick status',
    label: 'Status',
    disabled: false,
    options: [
      { value: 'todo', label: 'Todo', icon: 'circle' },
      { value: 'done', label: 'Done', disabled: true },
    ],
    onChange: ({ value }) => { selected.value = value },
  })
  assert.equal(selectNode.type, 'select')
  assert.equal(selectNode.options.length, 2)
  assert.doesNotThrow(() => ui.select({ value: null, options: [], onChange() {} }))
  assert.throws(() => ui.select({ options: [{ value: 'a', label: 'A' }, { value: 'a', label: 'B' }], onChange() {} }))
  assert.throws(() => ui.select({ options: [{ value: '', label: 'Empty' }], onChange() {} }))
  assert.throws(() => ui.select({ options: [{ value: 'a', label: '' }], onChange() {} }))
  assert.throws(() => ui.select({ options: [{ value: 'a', label: 'A', icon: 'Bad!' }], onChange() {} }))
  assert.throws(() => ui.select({
    options: Array.from({ length: 257 }, (_, i) => ({ value: 'v' + i, label: 'Item ' + i })),
    onChange() {},
  }))
  assert.throws(() => ui.select({ options: [], onChange: 'bad' }))

  const popoverNode = ui.popover({
    open,
    side: 'right',
    align: 'center',
    offset: 8,
    trigger: ui.button({ label: 'Info', onPress: () => { open.value = !open.value } }),
    content: ui.text('Details'),
    onDismiss: () => { open.value = false },
  })
  assert.equal(popoverNode.type, 'popover')
  assert.throws(() => ui.popover({ open: 'yes', trigger: ui.text('t'), content: ui.text('c'), onDismiss() {} }))
  assert.throws(() => ui.popover({ open: true, side: 'top', trigger: ui.text('t'), content: ui.text('c'), onDismiss() {} }))
  assert.throws(() => ui.popover({ open: true, align: 'stretch', trigger: ui.text('t'), content: ui.text('c'), onDismiss() {} }))
  assert.throws(() => ui.popover({ open: true, offset: 65, trigger: ui.text('t'), content: ui.text('c'), onDismiss() {} }))
  assert.throws(() => ui.popover({ open: true, trigger: ui.text('t'), content: ui.text('c'), onDismiss: null }))

  const splitFrac = ui.split({
    fraction: ratio,
    gap: 6,
    label: 'Two panes',
    first: ui.text('Left'),
    second: ui.text('Right'),
    onResize: ({ fraction }) => { ratio.value = fraction },
  })
  assert.equal(splitFrac.type, 'split')
  assert.doesNotThrow(() => ui.split({ firstWidth: 240, first: ui.text('L'), second: ui.text('R'), onResize() {} }))
  assert.throws(() => ui.split({ fraction: 0.5, firstWidth: 200, first: ui.text('L'), second: ui.text('R') }))
  assert.throws(() => ui.split({ fraction: 0.04, first: ui.text('L'), second: ui.text('R') }))
  assert.throws(() => ui.split({ fraction: 0.96, first: ui.text('L'), second: ui.text('R') }))
  assert.throws(() => ui.split({ firstWidth: 39, first: ui.text('L'), second: ui.text('R') }))
  assert.throws(() => ui.split({ firstWidth: 240.5, first: ui.text('L'), second: ui.text('R') }))
  assert.throws(() => ui.split({ gap: 65, first: ui.text('L'), second: ui.text('R') }))
  assert.throws(() => ui.split({ first: ui.text('L'), second: ui.text('R'), onResize: 'bad' }))
})

test('stack, grid, text and richText validate layout and typography props', () => {
  const grow = logseq.state(1)
  const strike = logseq.state(true)
  assert.doesNotThrow(() => ui.column({
    cross: 'stretch', minWidth: 0, minHeight: 40, maxHeight: 4096, grow, flexBasis: 0,
  }, []))
  assert.doesNotThrow(() => ui.row({
    cross: 'stretch', minWidth: 120, minHeight: 0, maxHeight: 240, grow: 2.5, shrink: 0, flexBasis: 160,
  }, []))
  assert.doesNotThrow(() => ui.grid({
    columns: 3, cross: 'stretch', minWidth: 0, minHeight: 60, grow: 1,
  }, []))
  assert.doesNotThrow(() => ui.text({
    content: 'Done', strikethrough: strike, maxLines: 2, whiteSpace: 'pre-wrap', ellipsis: true,
  }))
  assert.doesNotThrow(() => ui.richText([
    { kind: 'text', text: 'old', strikethrough: true },
  ]))
  assert.throws(() => ui.column({ cross: 'baseline' }, []))
  assert.throws(() => ui.column({ minWidth: -1 }, []))
  assert.throws(() => ui.column({ minHeight: 1.5 }, []))
  assert.throws(() => ui.row({ maxHeight: 4097 }, []))
  assert.throws(() => ui.row({ flexBasis: -1 }, []))
  assert.throws(() => ui.row({ grow: 16.5 }, []))
  assert.throws(() => ui.row({ grow: NaN }, []))
  assert.throws(() => ui.grid({ columns: 0 }, []))
  assert.throws(() => ui.grid({ columns: 2, cross: 'baseline' }, []))
  assert.throws(() => ui.grid({ columns: 2, minWidth: -1 }, []))
  assert.throws(() => ui.grid({ columns: 2, minHeight: 4097 }, []))
  assert.throws(() => ui.grid({ columns: 2, grow: -1 }, []))
  assert.throws(() => ui.grid({ columns: 2, flexBasis: 10 }, []))
  assert.throws(() => ui.text({ content: 'x', strikethrough: 'yes' }))
  assert.throws(() => ui.text({ content: 'x', ellipsis: 1 }))
  assert.throws(() => ui.text({ content: 'x', maxLines: 0 }))
  assert.throws(() => ui.text({ content: 'x', maxLines: 65 }))
  assert.throws(() => ui.text({ content: 'x', maxLines: 1.5 }))
  assert.throws(() => ui.text({ content: 'x', whiteSpace: 'pre-line' }))
  assert.throws(() => ui.richText([{ kind: 'text', text: 'x', strikethrough: 'yes' }]))
})
