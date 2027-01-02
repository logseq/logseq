import { test } from 'node:test'
import assert from 'node:assert/strict'
import { activate, logseq, ui } from '../src/LSPlugin.quickjs.ts'

test('legacy callback slots do not churn when keyed siblings are reordered', async () => {
  const trees = new Map()
  const callbacks = new Map()
  let nextSlot = 0
  let allocations = 0
  let releases = 0
  const calls = []

  const host = {
    getPluginInfo: async () => ({
      id: 'keyed-legacy-test',
      runtime: 'quickjs',
      grantedCapabilities: ['editor_command'],
    }),
    allocateCallback: async fn => {
      const slot = ++nextSlot
      allocations++
      callbacks.set(slot, args => fn(host, args))
      return { slot }
    },
    releaseCallbacks: async slots => {
      releases += slots.length
      for (const slot of slots) callbacks.delete(slot)
    },
    registerSurface: async () => {},
    setUiTree: async (key, tree) => trees.set(key, tree),
  }

  const cards = logseq.state(['alpha', 'beta'])
  const rev = logseq.state(1)

  void logseq.ready(async () => {
    await logseq.UI.pane({ key: 'board', title: 'Board' }, () =>
      ui.column([
        ...cards.value.map(id => {
          const r = rev.value
          return ui.column({ key: id }, [
            ui.input({
              value: id,
              onChange: ({ value }) => calls.push([id, r, value]),
            }),
          ])
        }),
        ui.button({
          label: 'Swap',
          actionKey: 'swap',
          onPress: () => {
            rev.value = 2
            cards.value = ['beta', 'alpha']
          },
        }),
      ])
    )
  })

  await activate(host)

  const before = trees.get('board').children
  const alphaSlot = before[0].children[0].onChange.slot
  const betaSlot = before[1].children[0].onChange.slot
  const swapSlot = before[2].onPress.slot
  const allocsBeforeSwap = allocations
  const releasesBeforeSwap = releases

  // Reorder keyed siblings without adding or removing any card: ZERO callback churn!
  await callbacks.get(swapSlot)(null)

  const after = trees.get('board').children
  assert.equal(after[0].key, 'beta')
  assert.equal(after[1].key, 'alpha')
  assert.equal(after[0].children[0].onChange.slot, betaSlot)
  assert.equal(after[1].children[0].onChange.slot, alphaSlot)
  assert.equal(allocations, allocsBeforeSwap)
  assert.equal(releases, releasesBeforeSwap)

  // Dispatching the unchanged slots calls the refreshed rev=2 handlers.
  await callbacks.get(alphaSlot)({ value: 'a2' })
  await callbacks.get(betaSlot)({ value: 'b2' })
  assert.deepEqual(calls, [
    ['alpha', 2, 'a2'],
    ['beta', 2, 'b2'],
  ])
})
