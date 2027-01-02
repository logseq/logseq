import { test } from 'node:test'
import assert from 'node:assert/strict'
import { activate, logseq, ui } from '../src/LSPlugin.quickjs.ts'

test('ui.column and ui.row reject non-function press and context-menu handlers', () => {
  assert.throws(() => ui.column({ onPress: 'bad' }), TypeError)
  assert.throws(() => ui.column({ onContextMenu: 123 }), TypeError)
  assert.throws(() => ui.row({ onPress: {} }), TypeError)
  assert.throws(() => ui.row({ onContextMenu: null }), TypeError)
})

test('container press/context-menu handlers and UI.showContextMenu validate, dispatch, and reclaim slots', async () => {
  const liveSlots = new Map()
  let nextSlot = 0
  const trees = new Map()
  const descriptors = new Map()
  const shownMenus = []
  let rejectNextShow = false

  const host = {
    getPluginInfo: async () => ({
      id: 'test',
      runtime: 'quickjs',
      grantedCapabilities: ['editor_command'],
      workspace: {
        version: 1,
        granted: true,
        operations: ['UI.surfaceActions', 'UI.showContextMenu'],
      },
    }),
    allocateCallback: async (fn) => {
      const slot = ++nextSlot
      liveSlots.set(slot, (event) => fn(host, event))
      return { slot }
    },
    releaseCallbacks: async (slots) => {
      for (const slot of slots) liveSlots.delete(slot)
    },
    registerSurface: async (descriptor) => descriptors.set(descriptor.key, descriptor),
    setUiTree: async (key, tree) => trees.set(key, tree),
    showContextMenu: async (descriptor) => {
      if (rejectNextShow) throw 'Permission_denied'
      shownMenus.push(descriptor)
    },
  }

  const events = []
  const menuResults = []

  void logseq.ready(async () => {
    await logseq.UI.pane({ key: 'board', title: 'Board' }, () =>
      ui.column(
        {
          gap: 8,
          onPress: () => {
            events.push('col-press')
          },
          onContextMenu: (ev) => {
            events.push(['col-cm', ev.x, ev.y, ev.alt])
          },
        },
        [
          ui.row(
            {
              gap: 4,
              onPress: () => {
                events.push('row-press')
              },
              onContextMenu: (ev) => {
                events.push(['row-cm', ev.button, ev.ctrl])
              },
            },
            [ui.text('Card')]
          ),
        ]
      )
    )

    const validItem = { id: 'open', label: 'Open' }
    const baseSlots = liveSlots.size
    const invalidCases = [
      { x: -1, y: 10, items: [validItem], onSelect: () => {} },
      { x: NaN, y: 10, items: [validItem], onSelect: () => {} },
      { x: 10, y: 50000, items: [validItem], onSelect: () => {} },
      { x: 10, y: 20, items: [], onSelect: () => {} },
      { x: 10, y: 20, items: [{ type: 'separator' }], onSelect: () => {} },
      { x: 10, y: 20, items: [validItem, { id: 'open', label: 'Dup' }], onSelect: () => {} },
      { x: 10, y: 20, items: [{ id: 'a', label: 'A', icon: 'INVALID!' }], onSelect: () => {} },
      { x: 10, y: 20, items: [{ id: 'a', label: 'A', tone: 'danger' }], onSelect: () => {} },
      { x: 10, y: 20, items: [{ id: 'a', label: 'A', disabled: 'yes' }], onSelect: () => {} },
      { x: 10, y: 20, items: [{ type: 'separator', id: 's' }], onSelect: () => {} },
      { x: 10, y: 20, items: [validItem], onSelect: 'nope' },
      { x: 10, y: 20, items: [validItem], onSelect: () => {}, extra: true },
      {
        x: 10,
        y: 20,
        items: Array.from({ length: 65 }, (_, i) => ({ id: 'i' + i, label: 'L' + i })),
        onSelect: () => {},
      },
    ]
    for (const bad of invalidCases) {
      await assert.rejects(() => logseq.UI.showContextMenu(bad))
    }
    assert.equal(liveSlots.size, baseSlots)

    // Host rejection rolls back the allocated slot
    rejectNextShow = true
    await assert.rejects(
      () => logseq.UI.showContextMenu({ x: 10, y: 20, items: [validItem], onSelect: () => {} }),
      /Permission_denied/
    )
    assert.equal(liveSlots.size, baseSlots)
    rejectNextShow = false

    await logseq.UI.showContextMenu({
      x: 120,
      y: 240,
      items: [
        { id: 'open', label: 'Open', icon: 'external-link', shortcut: 'Enter' },
        { type: 'separator' },
        { id: 'delete', label: 'Delete', tone: 'destructive', disabled: false },
      ],
      onSelect: (id) => {
        menuResults.push('select:' + id)
      },
      onDismiss: () => {
        menuResults.push('dismiss:1')
      },
    })

    // Menu without onDismiss must still release its slot on dismiss
    await logseq.UI.showContextMenu({
      x: 50,
      y: 60,
      items: [{ id: 'rename', label: 'Rename' }],
      onSelect: (id) => {
        menuResults.push('select2:' + id)
      },
    })

    await logseq.UI.showContextMenu({
      x: 70,
      y: 80,
      items: [{ id: 'archive', label: 'Archive' }],
      onSelect: (id) => {
        menuResults.push('select3:' + id)
      },
      onDismiss: () => {
        menuResults.push('dismiss:3')
      },
    })
  })

  await activate(host)

  // Verify container events
  const tree = trees.get('board')
  assert.equal(typeof tree.onPress.slot, 'number')
  assert.equal(typeof tree.onContextMenu.slot, 'number')
  assert.equal(typeof tree.children[0].onPress.slot, 'number')
  assert.equal(typeof tree.children[0].onContextMenu.slot, 'number')

  const boardSlot = descriptors.get('board').actionSlot
  const dispatchBoard = liveSlots.get(boardSlot)
  await dispatchBoard({ key: 'board', action: tree.onPress.slot, args: null })
  await dispatchBoard({
    key: 'board',
    action: tree.onContextMenu.slot,
    args: { x: 10, y: 20, button: 2, ctrl: false, shift: false, meta: false, alt: true },
  })
  await dispatchBoard({ key: 'board', action: tree.children[0].onPress.slot, args: null })
  await dispatchBoard({
    key: 'board',
    action: tree.children[0].onContextMenu.slot,
    args: { x: 1, y: 2, button: 2, ctrl: true, shift: false, meta: false, alt: false },
  })
  assert.deepEqual(events, [
    'col-press',
    ['col-cm', 10, 20, true],
    'row-press',
    ['row-cm', 2, true],
  ])

  // Verify context menu wire payloads and one-shot slot cleanup
  assert.equal(shownMenus.length, 3)
  assert.equal(liveSlots.size, 4) // 1 board action dispatcher + 3 open menus

  const [m1, m2, m3] = shownMenus
  assert.equal(m1.onSelect, m1.onDismiss)
  assert.equal(m1.x, 120)
  assert.equal(m1.y, 240)
  assert.equal(m1.items.length, 3)
  await liveSlots.get(m1.onSelect)({ id: 'delete' })
  assert.equal(liveSlots.has(m1.onSelect), false)

  await liveSlots.get(m2.onDismiss)(null)
  assert.equal(liveSlots.has(m2.onDismiss), false)

  await liveSlots.get(m3.onDismiss)(null)
  assert.equal(liveSlots.has(m3.onDismiss), false)

  assert.equal(liveSlots.size, 1) // Only the board surface dispatcher remains
  assert.deepEqual(menuResults, ['select:delete', 'dismiss:3'])
})
