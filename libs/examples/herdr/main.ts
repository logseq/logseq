import { logseq, ui, type UiTree } from '@logseq/libs'

interface Agent {
  address: string
  parent?: string
  name?: string
  agent: string
  role?: string
  status: string
  lead: boolean
}

const endpoint = 'http://127.0.0.1:17371'
const slots = new Map<string, string>()
const connection = logseq.state('Connecting…')
const agents = logseq.state<Agent[]>([])
const selected = logseq.state('')
const draft = logseq.state('')
const feedback = logseq.state('')
const sending = logseq.state(false)
let headers: Record<string, string>
let stream: { cancel(): Promise<void> } | undefined

function label(agent: Agent) {
  const role = agent.lead ? 'Lead' : agent.role
  const name = agent.name || agent.agent
  return (
    name +
    (role ? ' (' + role + ')' : '') +
    ' · ' +
    agent.address +
    ' · ' +
    agent.status
  )
}

function outline(address = '') {
  if (connection.value) return ui.text(connection.value)
  const rows = agents.value
  if (address) {
    const agent = rows.find((row) => row.address === address)
    return ui.text(agent ? label(agent) : address + ' · offline')
  }
  if (!rows.length) return ui.text('No live terminals')
  const children = new Map<string, Agent[]>()
  for (const row of rows) {
    if (!row.parent) continue
    if (!children.has(row.parent)) children.set(row.parent, [])
    children.get(row.parent)!.push(row)
  }
  const seen = new Set<string>()
  const blocks: UiTree[] = []
  function visit(row: Agent, depth: number) {
    if (seen.has(row.address)) return
    seen.add(row.address)
    blocks.push(
      ui.row({ paddingHorizontal: Math.min(depth, 8) * 12 }, [
        ui.text((depth ? '↳ ' : '• ') + label(row)),
      ])
    )
    for (const child of children.get(row.address) || []) visit(child, depth + 1)
  }
  const ids = new Set(rows.map((row) => row.address))
  for (const row of rows) if (!row.parent || !ids.has(row.parent)) visit(row, 0)
  for (const row of rows) visit(row, 0)
  return ui.column({ gap: 6 }, blocks)
}

async function renderSlot(slot: string, address: string) {
  try {
    await logseq.UI.setTree(slot, outline(address))
  } catch {
    // The host releases a macro slot when its block leaves the viewport.
    slots.delete(slot)
  }
}

async function update(status: string, rows: Agent[] = []) {
  if (
    status === connection.value &&
    JSON.stringify(rows) === JSON.stringify(agents.value)
  )
    return
  connection.value = status
  agents.value = rows
  if (!rows.some((row) => row.lead && row.address === selected.value)) {
    selected.value = ''
    draft.value = ''
    feedback.value = ''
  }
  for (const [slot, address] of slots) await renderSlot(slot, address)
}

async function watch() {
  let pending = ''
  let received = false
  let status = 0
  const offline = () => update('Bridge unavailable. Check hc and the bridge.')
  try {
    stream = await logseq.Network.fetchStream(
      { url: endpoint + '/tree', headers },
      {
        onResponse(response) {
          status = response.status
        },
        async onChunk(chunk) {
          if (status !== 200) return
          const lines = (pending + chunk).split('\n')
          pending = lines.pop()!
          for (const line of lines) {
            try {
              const rows = JSON.parse(line)
              if (!Array.isArray(rows)) throw Error()
              await update('', rows)
              received = true
            } catch {
              status = 502
              return offline()
            }
          }
        },
        async onDone({ truncated }) {
          stream = undefined
          if (status === 403)
            return update('Check the bridge key in plugin settings.')
          if (status !== 200 || truncated || pending || !received)
            return offline()
          await watch()
        },
        onError() {
          stream = undefined
          return offline()
        },
      }
    )
  } catch {
    await offline()
  }
}

async function connect() {
  if (stream) {
    await stream.cancel().catch(() => {})
    stream = undefined
  }
  const key = await logseq.Settings.get('bridgeKey')
  if (!key) return update('Set the bridge key in plugin settings.')
  headers = { authorization: 'Bearer ' + key }
  await update('Connecting…')
  await watch()
}

async function readOutput() {
  if (sending.value || !selected.value) return
  try {
    const response = await logseq.Network.fetch({
      method: 'POST',
      url: endpoint + '/read',
      headers,
      body: JSON.stringify({ address: selected.value }),
    })
    if (response.status !== 200) throw Error()
    feedback.value = JSON.parse(response.body).text || 'No output yet'
  } catch {
    feedback.value = 'Could not read Lead output.'
  }
}

async function send() {
  const address = selected.value
  const message = draft.value.trim()
  if (sending.value || !address || !message) return
  sending.value = true
  feedback.value = 'Sending to ' + address + '…'
  let body = ''
  let status = 0
  function failed() {
    sending.value = false
    if (selected.value === address)
      feedback.value =
        'Delivery unconfirmed. Check Lead output before retrying.'
  }
  try {
    // Keep the UI and status stream responsive while hc waits for a turn.
    await logseq.Network.fetchStream(
      {
        method: 'POST',
        url: endpoint + '/send',
        headers,
        body: JSON.stringify({ address, message }),
      },
      {
        onResponse(response) {
          status = response.status
        },
        onChunk(chunk) {
          body += chunk
        },
        onDone({ truncated }) {
          if (status !== 200 || truncated) return failed()
          sending.value = false
          if (selected.value !== address) return
          try {
            const result = JSON.parse(body)
            if (draft.value.trim() === message) draft.value = ''
            feedback.value =
              result.started === false
                ? 'Sent to ' + address + '. Work has not started.'
                : 'Sent to ' + address
          } catch {
            failed()
          }
        },
        onError: failed,
      }
    )
  } catch {
    failed()
  }
}

void logseq.ready(async () => {
  await logseq.useSettingsSchema([
    { key: 'bridgeKey', type: 'string', title: 'Bridge key', default: '' },
  ])
  await logseq.App.onSettingsChanged(connect)
  await logseq.Editor.onMacroRenderer(async ({ slot, arguments: args }) => {
    if (
      typeof slot !== 'string' ||
      !Array.isArray(args) ||
      args[0] !== ':herdr'
    )
      return
    const address = String(args[1] || '').trim()
    slots.set(slot, address)
    await renderSlot(slot, address)
  })
  await logseq.UI.panel({ key: 'main', title: 'Herdr' }, () => {
    const controls = agents.value
      .filter((row) => row.lead)
      .map((row) =>
        ui.button({
          label: 'Talk to ' + (row.name || row.agent) + ' · ' + row.address,
          variant: selected.value === row.address ? 'primary' : 'outline',
          onPress() {
            if (sending.value || selected.value === row.address) return
            draft.value = ''
            selected.value = row.address
            feedback.value = ''
          },
        })
      )
    if (connection.value && connection.value !== 'Connecting…') {
      controls.push(ui.button({ label: 'Reconnect', onPress: connect }))
    }
    return ui.column({ gap: 10 }, [
      outline(),
      ...controls,
      ...(selected.value
        ? [
            ui.input({
              value: draft,
              placeholder: 'Message ' + selected.value,
              onChange(args) {
                draft.value = String((args as { value: string }).value)
              },
              onSubmit: send,
            }),
            ui.row({ gap: 6 }, [
              ui.button({
                label: sending.value ? 'Sending…' : 'Send to ' + selected.value,
                variant: 'primary',
                onPress: send,
              }),
              ui.button({
                label: 'Read output',
                onPress: readOutput,
              }),
            ]),
            ui.text(feedback.value),
          ]
        : []),
    ])
  })
  await connect()
})
