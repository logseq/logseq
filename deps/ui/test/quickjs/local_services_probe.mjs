import { once } from 'node:events'
import { spawn } from 'node:child_process'
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { WebSocketServer } from 'ws'

const home = mkdtempSync(join(tmpdir(), 'local-services-'))
const server = new WebSocketServer({ host: '127.0.0.1', port: 0 })
server.on('connection', socket => socket.on('message', (data, binary) => socket.send(data, { binary })))
try {
  await once(server, 'listening')
  const url = 'ws://127.0.0.1:' + server.address().port + '/echo'
  mkdirSync(join(home, '.logseq'))
  writeFileSync(join(home, '.logseq/local-services.json'), JSON.stringify({
    test: { sha256: 'approved', sockets: [url], commands: {
      fixture: { path: join(process.cwd(), '_build/default/test/quickjs/local_services_probe.exe'), args: [['closed-stdin'], ['burst']] },
      tail: { path: '/usr/bin/printf', args: [['%1000000s😀ok', 'x']], stdoutTailBytes: 5 },
      echo: { path: '/bin/cat', args: [[]] },
      print: { path: '/usr/bin/printf', args: [['%s', '$id']] },
    } },
  }))
  const probe = spawn('_build/default/test/quickjs/local_services_probe.exe', [url], {
    stdio: 'inherit', env: { ...process.env, HOME: home, LOGSEQ_ROOT_DIR: home }, timeout: 30000,
  })
  const [code, signal] = await once(probe, 'exit')
  if (signal) console.error('Probe terminated by', signal)
  process.exitCode = code ?? 1
} finally {
  server.close()
  rmSync(home, { recursive: true, force: true })
}
