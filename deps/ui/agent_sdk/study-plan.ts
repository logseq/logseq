// The caller supplies an initialized scoped MCP client. Keep authorization in
// the transport. Operation arguments never contain an account or server token.
import { version, type Call, type Failure, type Operation, type Operations } from './agent'

type Receipt = Operations['insertBlockTree']['output']

function requireSuccess<T extends object>(result: T | Failure): T {
  if ('error' in result) throw new Error(result.error.code + ' — ' + result.error.recovery)
  return result
}

// Navigation is intentionally repeatable without requesting another insertion.
export async function showPlan(call: Call, receipt: Receipt) {
  const current = requireSuccess(await call('getAppContext', {}))
  return call('openBlock', {
    context: current.context, paneId: current.sourcePaneId, uuid: receipt.changed[0], split: true,
  })
}

export async function studyPlan(call: Call, key: string) {
  const capabilities = requireSuccess(await call('listCapabilities', {}))
  const required: Operation[] = ['getAppContext', 'getBlock', 'insertBlockTree', 'openBlock']
  for (const name of required) {
    if (!capabilities.operations.some(op => op.name === name && op.version === version)) {
      throw new Error('Missing grant or unsupported operation — ' + name)
    }
  }
  const { context, selection, selectionTruncated } = requireSuccess(await call('getAppContext', {}))
  if (selectionTruncated || selection.length !== 1) throw new Error('Select one study note.')
  const note = requireSuccess(await call('getBlock', { context, uuid: selection[0] }))
  if (!note.items[0]?.title) throw new Error('The selected note has no readable title.')
  const input = {
    key, context, targetId: selection[0],
    blocks: [{ title: 'Study plan', depth: 0 },
      { title: 'Recall the key idea without looking at the note.', depth: 1 },
      { title: 'Review it again tomorrow.', depth: 1 }],
  }
  // Keep input and key together for retries. Never interpret a timeout as a rejection.
  const receipt = requireSuccess(await call('insertBlockTree', input))
  try {
    return { receipt, navigation: await showPlan(call, receipt) }
  } catch (error) {
    return { receipt, navigationError: error }
  }
}
