// Embedded only in the agent_e2e build profile. Stand in for the provider at
// the private pipe, leaving grants, the outliner and the editor in the host.
import { createInterface } from 'node:readline'

let current
createInterface({ input: process.stdin }).on('line', command => {
  const { id, type, step, value } = JSON.parse(command)
  const send = event => console.log(JSON.stringify({ ...event, id }))
  const tool = (step, name, args) => send({ type: 'tool', step, name, args })
  const fail = () => send({ type: 'error', reason: 'incomplete' })
  if (type === 'signin') return send({ type: 'connected', models: [{ slug: 'fixture', name: 'Fixture', contextWindow: 128000 }] })
  if (type === 'cancel') { current = undefined; return }
  if (type === 'ask') {
    current = { id }
    send({ type: 'delta', text: 'Transient progress' })
    return tool(0, 'getAppContext', {})
  }
  if (id !== current?.id || type !== 'result') return
  if (value.error) return fail()
  switch (step) {
    case 0:
      if (value.selection.length !== 2 || value.selectionTruncated) return fail()
      current.note = value.selection[0]
      current.context = value.context
      return tool(1, 'getBlock', { context: value.context, uuid: current.note })
    case 1:
      if (value.items[0].title !== 'Active recall') return fail()
      return tool(2, 'insertBlockTree', {
        context: current.context, key: 'study-plan', targetId: current.note,
        blocks: [{ title: 'Study plan', depth: 0 }, { title: 'Recall without notes', depth: 1 }],
      })
    case 2:
      current.plan = value.changed[0]
      return tool(3, 'getAppContext', {})
    case 3:
      return tool(4, 'openBlock', {
        uuid: current.plan, context: value.context, paneId: value.sourcePaneId, split: true,
      })
    case 4:
      if (!value.paneId) return fail()
      return send({ type: 'complete', text: '## Study plan created\n\nOpened beside the source.' })
    default:
      return fail()
  }
})
