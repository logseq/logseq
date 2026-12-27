// Local bridge for web Chats. Only the owner-selected origin can pair.
import { createServer } from 'node:http'
import { createHmac, randomBytes, timingSafeEqual } from 'node:crypto'
import { pathToFileURL } from 'node:url'
import { WebSocketServer } from 'ws'
import { bridge } from './chats_worker.mjs'

export function serve(origin, port = 11439) {
  const url = new URL(origin)
  if (url.origin !== origin || !(url.protocol === 'https:' ||
      (url.protocol === 'http:' && ['localhost','127.0.0.1','[::1]'].includes(url.hostname)))) {
    throw new Error('Use the exact HTTPS or loopback origin of your Logseq tab')
  }
  const code = randomBytes(24).toString('base64url')
  const server = createServer((_, res) => res.writeHead(404).end())
  const sockets = new WebSocketServer({noServer:true, maxPayload:16 * 1024 * 1024})
  server.on('upgrade', (req, socket, head) => {
    if (req.headers.origin !== origin || req.url !== '/' ||
        req.headers.host !== '127.0.0.1:' + server.address().port) return socket.destroy()
    sockets.handleUpgrade(req, socket, head, ws => {
      const timer = setTimeout(() => ws.terminate(), 5000)
      const handle = bridge(event => {
        if (ws.readyState === ws.OPEN) ws.send(JSON.stringify(event))
      })
      // Fresh nonces bind both proofs to this socket. Neither side sends the code.
      const nonce = randomBytes(24).toString('base64url')
      const proof = (role, challenge) => createHmac('sha256', code)
        .update([role, nonce, challenge].join(':')).digest('base64')
      let paired = false, started = false
      ws.send(nonce)
      ws.on('error', () => ws.terminate())
      ws.once('close', () => { clearTimeout(timer); void handle({type:'cancel'}) })
      ws.on('message', async (data, binary) => {
        if (binary) return ws.terminate()
        if (!paired) {
          const [challenge, response] = data.toString().split(':')
          if (!/^[a-zA-Z0-9-]{36}$/.test(challenge) || !response) return ws.close(1008)
          const expected = Buffer.from(proof('client', challenge))
          const actual = Buffer.from(response)
          if (actual.length !== expected.length || !timingSafeEqual(actual, expected)) return ws.close(1008)
          ws.send(proof('server', challenge))
          paired = true
          clearTimeout(timer)
          return
        }
        try {
          const cmd = JSON.parse(data)
          if (!(started ? ['ask','cancel','signout'].includes(cmd.type) : cmd.type === 'signin') ||
              cmd.tools?.length || !Number.isSafeInteger(cmd.id)) return ws.close(1008)
          started = true
          await handle(cmd)
        } catch { ws.close(1008) }
      })
    })
  })
  server.listen(port, '127.0.0.1')
  return {server, code}
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const origin = process.argv[2]
  if (!origin) throw new Error('Usage: node deps/ui/native/chats_server.mjs <Logseq origin>')
  const {server, code} = serve(origin)
  server.on('listening', () => console.log('Logseq Chats ·', origin, '\nPairing code:', code,
    '\nKeep this terminal open. Press Ctrl+C to disconnect.'))
}
