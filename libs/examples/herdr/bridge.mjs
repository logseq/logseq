import { execFile } from 'node:child_process'
import { createServer } from 'node:http'
import { promisify } from 'node:util'
import { setTimeout as delay } from 'node:timers/promises'

const run = promisify(execFile)
const key = process.env.HERDR_BRIDGE_KEY
if (!key || !/^[a-f0-9]{64}$/.test(key))
  throw Error('Set HERDR_BRIDGE_KEY to 32 random bytes in hex.')
delete process.env.HERDR_BRIDGE_KEY

async function hc(...args) {
  // send waits for the agent's next turn even after delivering the text.
  const timeout = args[0] === 'send' ? 30000 : 5000
  const { stdout } = await run('hc', ['--json', ...args], { timeout })
  return JSON.parse(stdout)
}

// Bind communication to explicitly selected live roots, including their creation time.
const leads = new Map()
async function root(address) {
  const terminal = await hc('get', address)
  if (
    terminal.address !== address ||
    terminal.state !== 'live' ||
    terminal.parent ||
    !Number.isSafeInteger(terminal.created_ms)
  )
    throw Error('Expected a live root address')
  return terminal.created_ms
}
for (const address of process.argv.slice(2)) {
  if (!/^(?:[a-z0-9_.-]+\/)?t\d+$/.test(address))
    throw Error('Use hc addresses, e.g. t1 or vm1/t2')
  leads.set(address, await root(address))
}

async function snapshot() {
  const { terminals } = await hc('ls')
  const rows = terminals
    .filter((t) => t.state === 'live')
    .map((t) => ({
      address: t.address,
      parent: t.parent,
      name: t.name,
      agent: t.agent,
      role: t.template,
      status: t.status || 'running',
      lead: !t.parent && leads.has(t.address),
    }))
  return JSON.stringify(rows)
}

async function action(req, res) {
  let body = ''
  req.setEncoding('utf8')
  for await (const chunk of req) {
    body += chunk
    if (body.length > 8192) return res.writeHead(413).end()
  }
  const { address, message } = JSON.parse(body)
  if (!leads.has(address) || (await root(address)) !== leads.get(address))
    return res.writeHead(403).end()
  if (req.url === '/read') {
    const { text } = await hc('read', address, '--lines', '12')
    return res.end(JSON.stringify({ text: text.slice(-2000) }))
  }
  if (
    typeof message !== 'string' ||
    !message.trim() ||
    /[\x00-\x1f\x7f]/.test(message)
  )
    return res.writeHead(400).end()
  const result = await hc('send', address, '--', message)
  res.end(JSON.stringify({ started: result.started }))
}

const server = createServer(async (req, res) => {
  res.setHeader('Cache-Control', 'no-store')
  if (
    req.headers.host !== '127.0.0.1:17371' ||
    req.headers.origin ||
    req.headers.authorization !== 'Bearer ' + key
  )
    return res.writeHead(403).end()
  try {
    if (req.method === 'GET' && req.url === '/tree') {
      // End each stream well before the host's time and byte limits.
      res.setHeader('Content-Type', 'application/x-ndjson')
      let last
      for (let i = 0; i < 5 && !res.destroyed; i++) {
        const next = await snapshot()
        if (Buffer.byteLength(next) > 60000) throw Error('Tree too large')
        if (next !== last) res.write(next + '\n')
        last = next
        await delay(1000)
      }
      res.end()
    } else if (req.method === 'POST' && ['/read', '/send'].includes(req.url)) {
      await action(req, res)
    } else res.writeHead(404).end()
  } catch {
    if (res.headersSent) res.destroy()
    else res.writeHead(502).end()
  }
})
server.listen(17371, '127.0.0.1', () =>
  console.log('Herdr bridge listening on 127.0.0.1:17371')
)
