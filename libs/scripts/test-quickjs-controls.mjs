import { test } from 'node:test'
import assert from 'node:assert/strict'
import { activate, logseq, ui } from '../src/LSPlugin.quickjs.ts'

test('select, popover, and split serialize state refs and dispatch callbacks reactively', async () => {
  const selected = logseq.state('todo')
  const disabled = logseq.state(false)
  const open = logseq.state(false)
  const ratio = logseq.state(0.4)
  const firstWidth = logseq.state(240)
  const callbacks = new Map()
  let nextSlot = 0
  const published = new Map()

  const host = {
    getPluginInfo: async () => ({
      id: 'controls-test',
      runtime: 'quickjs',
      grantedCapabilities: ['editor_command'],
    }),
    registerSurface: async () => {},
    allocateCallback: async (fn) => {
      const slot = ++nextSlot
      callbacks.set(slot, fn)
      return { slot }
    },
    releaseCallbacks: async () => {},
    setUiTree: async (key, tree) => {
      published.set(key, tree)
    },
  }

  void logseq.ready(async () => {
    await logseq.UI.pane({ key: 'controls', title: 'Controls' }, () =>
      ui.column([
        ui.select({
          value: selected,
          placeholder: 'Pick status',
          label: 'Status',
          disabled,
          options: [
            { value: 'todo', label: 'Todo', icon: 'circle' },
            { value: 'done', label: 'Done' },
          ],
          onChange: ({ value }) => {
            selected.value = value
          },
        }),
        ui.popover({
          open,
          side: 'right',
          align: 'center',
          offset: 8,
          trigger: ui.button({
            label: 'Toggle',
            actionKey: 'toggle-popover',
            onPress: () => {
              open.value = !open.value
            },
          }),
          content: ui.text(`status:${selected.value}`),
          onDismiss: () => {
            open.value = false
          },
        }),
        ui.split({
          fraction: ratio,
          gap: 6,
          label: 'Fraction split',
          first: ui.text('Left'),
          second: ui.text('Right'),
          onResize: ({ fraction }) => {
            ratio.value = fraction
          },
        }),
        ui.split({
          firstWidth,
          gap: 4,
          first: ui.text('Nav'),
          second: ui.text('Body'),
          onResize: ({ firstWidth: width }) => {
            firstWidth.value = width
          },
        }),
      ])
    )
  })

  await activate(host)

  const initial = published.get('controls')
  assert.equal(initial.type, 'column')
  const [selectTree, popoverTree, splitFracTree, splitPxTree] = initial.children
  assert.equal(selectTree.type, 'select')
  assert.equal(selectTree.value, 'todo')
  assert.equal(selectTree.disabled, false)
  assert.equal(popoverTree.type, 'popover')
  assert.equal(popoverTree.open, false)
  assert.equal(popoverTree.side, 'right')
  assert.equal(popoverTree.align, 'center')
  assert.equal(popoverTree.offset, 8)
  assert.equal(splitFracTree.type, 'split')
  assert.equal(splitFracTree.fraction, 0.4)
  assert.equal(splitPxTree.type, 'split')
  assert.equal(splitPxTree.firstWidth, 240)

  await callbacks.get(selectTree.onChange.slot)(host, { value: 'done' })
  assert.equal(published.get('controls').children[0].value, 'done')
  assert.equal(published.get('controls').children[1].content.content, 'status:done')

  await callbacks.get(popoverTree.trigger.onPress.slot)(host, null)
  assert.equal(published.get('controls').children[1].open, true)
  await callbacks.get(popoverTree.onDismiss.slot)(host, null)
  assert.equal(published.get('controls').children[1].open, false)

  await callbacks.get(splitFracTree.onResize.slot)(host, { fraction: 0.65 })
  assert.equal(published.get('controls').children[2].fraction, 0.65)

  await callbacks.get(splitPxTree.onResize.slot)(host, { firstWidth: 320 })
  assert.equal(published.get('controls').children[3].firstWidth, 320)
})
