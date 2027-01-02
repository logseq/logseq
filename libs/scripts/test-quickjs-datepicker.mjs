import { test } from 'node:test'
import assert from 'node:assert/strict'
import { activate, logseq, ui, PluginError } from '../src/LSPlugin.quickjs.ts'

test('ui.datePicker validates dates, datetimes, callbacks, and unknown props', () => {
  const onPick = () => {}
  const onClear = () => {}

  assert.deepEqual(ui.datePicker({ onPick }), { type: 'date-picker', onPick })
  assert.deepEqual(ui.datePicker({ value: null, onPick }), {
    type: 'date-picker',
    value: null,
    onPick,
  })
  assert.doesNotThrow(() => ui.datePicker({ value: '2026-04-15', onPick }))
  assert.doesNotThrow(() => ui.datePicker({ value: '1000-01-01', onPick }))
  assert.doesNotThrow(() => ui.datePicker({ value: '9999-12-31', onPick }))
  assert.doesNotThrow(() => ui.datePicker({ value: '2024-02-29', onPick }))
  assert.doesNotThrow(() => ui.datePicker({ value: '2000-02-29', onPick }))
  assert.doesNotThrow(() =>
    ui.datePicker({ value: '2026-04-15', includeTime: true, onPick, onClear })
  )
  assert.doesNotThrow(() =>
    ui.datePicker({ value: '2026-04-15T00:00', includeTime: true, onPick })
  )
  assert.doesNotThrow(() =>
    ui.datePicker({ value: '2027-03-14T02:30', includeTime: true, onPick })
  )
  assert.doesNotThrow(() =>
    ui.datePicker({ value: '2026-04-15T23:59', includeTime: true, onPick })
  )
  assert.doesNotThrow(() =>
    ui.datePicker({ value: logseq.state(null), onPick })
  )
  assert.doesNotThrow(() =>
    ui.datePicker({
      value: '2026-04-15T09:30',
      includeTime: logseq.state(true),
      onPick,
    })
  )

  const invalidCalls = [
    ['non-object props', () => ui.datePicker(null)],
    ['unknown prop', () => ui.datePicker({ onPick, extra: true })],
    ['missing onPick', () => ui.datePicker({})],
    ['non-function onPick', () => ui.datePicker({ onPick: 'nope' })],
    ['non-function onClear', () => ui.datePicker({ onPick, onClear: null })],
    ['non-boolean includeTime', () => ui.datePicker({ onPick, includeTime: 'yes' })],
    ['non-string value', () => ui.datePicker({ onPick, value: 20260415 })],
    ['feb 30', () => ui.datePicker({ onPick, value: '2026-02-30' })],
    ['non-leap 2026-02-29', () => ui.datePicker({ onPick, value: '2026-02-29' })],
    ['non-leap century 1900-02-29', () => ui.datePicker({ onPick, value: '1900-02-29' })],
    ['apr 31', () => ui.datePicker({ onPick, value: '2026-04-31' })],
    ['month 13', () => ui.datePicker({ onPick, value: '2026-13-01' })],
    ['month 00', () => ui.datePicker({ onPick, value: '2026-00-01' })],
    ['day 00', () => ui.datePicker({ onPick, value: '2026-04-00' })],
    ['year 0000', () => ui.datePicker({ onPick, value: '0000-01-01' })],
    ['year 0099', () => ui.datePicker({ onPick, value: '0099-01-01' })],
    ['year 0999', () => ui.datePicker({ onPick, value: '0999-12-31' })],
    ['year 10000', () => ui.datePicker({ onPick, value: '10000-01-01' })],
    ['time rejected when includeTime false', () => ui.datePicker({ onPick, value: '2026-04-15T09:30' })],
    ['hour 24', () => ui.datePicker({ onPick, includeTime: true, value: '2026-04-15T24:00' })],
    ['hour 25', () => ui.datePicker({ onPick, includeTime: true, value: '2026-04-15T25:00' })],
    ['minute 60', () => ui.datePicker({ onPick, includeTime: true, value: '2026-04-15T12:60' })],
    ['space separator', () => ui.datePicker({ onPick, includeTime: true, value: '2026-04-15 12:30' })],
    ['seconds rejected', () => ui.datePicker({ onPick, includeTime: true, value: '2026-04-15T12:30:00' })],
  ]
  for (const [label, fn] of invalidCalls) {
    assert.throws(
      fn,
      (error) => error instanceof PluginError && error.code === 'Invalid_request',
      label
    )
  }
})

test('ui.datePicker serializes StateRef values and dispatches onPick and onClear', async () => {
  const callbacks = []
  const trees = new Map()
  const descriptors = new Map()
  const pickedLog = []
  let clearedCount = 0

  const host = {
    getPluginInfo: async () => ({
      id: 'datepicker-test',
      runtime: 'quickjs',
      grantedCapabilities: ['editor_command'],
      workspace: { version: 1, granted: true, operations: ['UI.surfaceActions'] },
    }),
    allocateCallback: async (fn) => ({
      slot: callbacks.push((args) => fn(host, args)),
    }),
    registerSurface: async (descriptor) => descriptors.set(descriptor.key, descriptor),
    setUiTree: async (key, tree) => trees.set(key, tree),
  }

  void logseq.ready(async () => {
    const due = logseq.state('2026-04-15T09:30')
    await logseq.UI.pane({ key: 'schedule', title: 'Schedule' }, () =>
      ui.datePicker({
        value: due,
        includeTime: true,
        onPick: (picked) => {
          pickedLog.push(picked)
          due.value = picked.date
        },
        onClear: () => {
          clearedCount += 1
          due.value = null
        },
      })
    )
  })

  await activate(host)

  const send = callbacks[descriptors.get('schedule').actionSlot - 1]
  const initialTree = trees.get('schedule')
  assert.equal(initialTree.type, 'date-picker')
  assert.equal(initialTree.value, '2026-04-15T09:30')
  assert.equal(initialTree.includeTime, true)
  assert.equal(typeof initialTree.onPick?.slot, 'number')
  assert.equal(typeof initialTree.onClear?.slot, 'number')

  const pickedEvent = {
    date: '2026-04-20T14:45',
    year: 2026,
    month: 4,
    day: 20,
    dayInt: 20260420,
    hour: 14,
    minute: 45,
  }
  await send({ key: 'schedule', action: initialTree.onPick.slot, args: pickedEvent })
  assert.deepEqual(pickedLog, [pickedEvent])
  assert.equal(trees.get('schedule').value, '2026-04-20T14:45')

  await send({ key: 'schedule', action: trees.get('schedule').onClear.slot, args: null })
  assert.equal(clearedCount, 1)
  assert.equal(trees.get('schedule').value, null)
})
