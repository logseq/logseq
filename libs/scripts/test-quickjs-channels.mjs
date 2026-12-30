import unicode from '../../test/fixtures/unicode.json' with { type: 'json' }
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { activate, logseq } from '../src/LSPlugin.quickjs.ts'

test('process and socket events are scoped and retired, including binary frames', async () => {
  const writes = [], closed = [], events = []
  const text = unicode.mixed
  let dispatch, socket, child, subscriptions = 0
  const host = {
    getPluginInfo: async () => ({ id: 'local', runtime: 'quickjs', grantedCapabilities: ['local_services'] }),
    subscribeEvent: async (name, fn) => {
      assert.equal(name, 'channel')
      subscriptions++
      dispatch = event => fn(host, event)
    },
    processExec: async (command, args) => {
      assert.equal(command, 'example')
      if (args[0] === text) return { stdout: text, stderr: text, code: 0 }
      assert.deepEqual(args, ['hello world'])
      return { stdout: '✓', stderr: '', code: 0 }
    },
    processSpawn: async () => ({ channelId: 1 }),
    socketConnect: async () => ({ channelId: 2 }),
    channelWrite: async (...args) => { writes.push(args) },
    channelClose: async id => { closed.push(id) },
  }
  void logseq.ready(async () => {
    await assert.rejects(logseq.Process.exec('/bin/sh', []), { code: 'Invalid_request' })
    assert.equal((await logseq.Process.exec('example', ['hello world'])).stdout, '✓')
    const output = await logseq.Process.exec('example', [text])
    assert.equal(output.stdout, text)
    assert.equal(output.stderr, text)
    child = await logseq.Process.spawn('example', [], {
      onStdout: async chunk => {
        await new Promise(resolve => setImmediate(resolve))
        await child.write('ack')
        if (chunk === text) {
          await child.write(text)
          await socket.send(text)
        }
        events.push(chunk)
      },
      onExit: code => events.push(code),
    })
    socket = await logseq.Network.connectWebSocket('ws://127.0.0.1:8799/chord', {
      onOpen: () => { void socket.send(new Uint8Array([0, 255, 128, 17])) },
      onMessage: data => {
        events.push([...data])
        void socket.close()
        void socket.close()
      },
    })
    await child.write('ping\n')
  })
  await activate(host)
  assert.equal(subscriptions, 1)
  await dispatch({ type: 'open', channelId: 2 })
  await dispatch({ type: 'stdout', channelId: 1, data: unicode.han_grin })
  assert.deepEqual(events, [unicode.han_grin])
  await dispatch({ type: 'stdout', channelId: 1, data: text })

  await dispatch({ type: 'binary', channelId: 2, data: 'AP+AEQ==' })
  await dispatch({ type: 'text', channelId: 2, data: 'late' })
  await dispatch({ type: 'exit', channelId: 1, code: 5 })
  await dispatch({ type: 'stdout', channelId: 1, data: 'late' })
  assert.deepEqual(writes, [[1, false, 'ping\n'], [2, true, 'AP+AEQ=='], [1, false, 'ack'],
    [1, false, 'ack'], [1, false, text], [2, false, text]])
  assert.deepEqual(closed, [2])
  assert.deepEqual(events, [unicode.han_grin, text, [0, 255, 128, 17], 5])
  await assert.rejects(child.write('late'), { code: 'Cancelled' })
})
