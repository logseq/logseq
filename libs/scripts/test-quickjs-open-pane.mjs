import { test } from 'node:test'
import assert from 'node:assert/strict'
import { activate, logseq, ui } from '../src/LSPlugin.quickjs.ts'

test('Workspace.openPane capability is discoverable and forwards the registered pane key', async () => {
  const calls = []
  const host = {
    getPluginInfo: async () => ({
      id: 'mindmap',
      runtime: 'quickjs',
      grantedCapabilities: ['editor_command'],
      workspace: {
        version: 1,
        granted: true,
        operations: ['UI.pane', 'Workspace.openPane'],
      },
    }),
    registerSurface: async () => {},
    setUiTree: async () => {},
    workspace: async (op, id, before) => {
      calls.push([op, id, before])
      return null
    },
  }
  let advertised = false
  void logseq.ready(async (info) => {
    advertised = info.workspace?.operations.includes('Workspace.openPane') ?? false
    await logseq.UI.pane({ key: 'canvas', title: 'Canvas' }, () => ui.text('canvas'))
    if (advertised) {
      await logseq.Workspace.openPane('canvas')
    }
  })
  await activate(host)
  assert.equal(advertised, true)
  assert.equal(logseq.baseInfo.workspace?.operations.includes('Workspace.openPane'), true)
  assert.deepEqual(calls, [['openPane', 'canvas', '']])
})
