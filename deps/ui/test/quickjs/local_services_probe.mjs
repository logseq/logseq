import { once } from 'node:events'
import { spawn } from 'node:child_process'
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { WebSocketServer } from 'ws'

const binaryPath = process.argv[2] ?? join(process.cwd(), '_build/default/test/quickjs/local_services_probe.exe')
const home = mkdtempSync(join(tmpdir(), 'local-services-'))
const server = new WebSocketServer({ host: '127.0.0.1', port: 0, verifyClient({req}) {
  if (req.url === '/echo/reject') {
    req.socket.destroy()
    return false
  }
  return true
} })
let peerClose
server.on('connection', socket => {
  socket.on('message', (data, binary) => {
    if (!binary && data.toString() === 'close') socket.close(1000)
    else socket.send(data, { binary })
  })
  socket.on('close', code => { peerClose = code })
})
try {
  await once(server, 'listening')
  const url = 'ws://127.0.0.1:' + server.address().port + '/echo'
  mkdirSync(join(home, '.logseq'))
  writeFileSync(join(home, '.logseq/local-services.json'), JSON.stringify({
    test: { sha256: 'approved', sockets: [url, url + '/reject'], commands: {
      fixture: { path: binaryPath, args: [['closed-stdin'], ['burst'], ['slow'], ['large']] },
      tail: { path: '/usr/bin/printf', args: [['%1000000s😀ok', 'x']], stdoutTailBytes: 5 },
      echo: { path: '/bin/cat', args: [[]] },
      print: { path: '/usr/bin/printf', args: [['%s', '$id']] },
    } },
  }))
  const probe = spawn(binaryPath, [url], {
    stdio: 'inherit', env: { ...process.env, HOME: home, LOGSEQ_ROOT_DIR: home }, timeout: 30000,
  })
  const [code, signal] = await once(probe, 'exit')
  if (signal) console.error('Probe terminated by', signal)
  process.exitCode = code ?? 1
  if (code === 0 && peerClose !== 1000) throw Error('Missing close response: ' + peerClose)
} finally {
  server.close()
  rmSync(home, { recursive: true, force: true })
}
