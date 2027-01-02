import { test } from 'node:test'
import assert from 'node:assert/strict'
import { activate, logseq, ui } from '../src/LSPlugin.quickjs.ts'

test('deep 64-level UI trees serialize, cycles fail cleanly, and oversized setTree rejects recoverably', async () => {
  const trees = new Map()
  const released = []
  let nextSlot = 0
  let rejectResourceLimit = false
  const deepColumns = (depth, leaf) => {
    let node = leaf
    for (let i = 0; i < depth; i++) node = ui.column([node])
    return node
  }
  const host = {
    getPluginInfo: async () => ({
      id: 'deep-test', runtime: 'quickjs', grantedCapabilities: ['editor_command'],
    }),
    allocateCallback: async () => ({ slot: ++nextSlot }),
    releaseCallbacks: async slots => { released.push(...slots) },
    registerSurface: async () => {},
    setUiTree: async (key, tree) => {
      if (rejectResourceLimit) throw 'Resource_limit'
      trees.set(key, tree)
    },
  }
  let caughtCycle
  let caughtTooDeep
  let caughtWireLimit
  let deepDepthOk = false
  void logseq.ready(async () => {
    const deep64 = deepColumns(64, ui.text('deep-64'))
    await logseq.UI.setTree('deep', deep64)
    let cursor = trees.get('deep')
    for (let i = 0; i < 64; i++) cursor = cursor.children[0]
    deepDepthOk = cursor?.content === 'deep-64'

    const cycle = { type: 'column', children: [] }
    cycle.children.push(cycle)
    try {
      await logseq.UI.setTree('deep', cycle)
    } catch (error) {
      caughtCycle = error
    }

    const tooDeep = deepColumns(130, ui.text('too-deep'))
    try {
      await logseq.UI.setTree('deep', tooDeep)
    } catch (error) {
      caughtTooDeep = error
    }

    rejectResourceLimit = true
    try {
      await logseq.UI.setTree('deep', ui.button({ label: 'Rollback', onPress() {} }))
    } catch (error) {
      caughtWireLimit = error
    } finally {
      rejectResourceLimit = false
    }

    await logseq.UI.setTree('deep', ui.text('recovered'))
  })
  await activate(host)
  assert.equal(deepDepthOk, true)
  assert.equal(caughtCycle?.code, 'Invalid_request')
  assert.ok(caughtTooDeep instanceof RangeError)
  assert.ok(caughtWireLimit instanceof RangeError)
  assert.ok(released.length >= 1)
  assert.equal(trees.get('deep')?.content, 'recovered')
})
