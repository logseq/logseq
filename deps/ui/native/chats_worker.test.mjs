import { once } from 'node:events'
import { mkdtemp, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import WebSocket from 'ws'
import { serve } from './chats_server.mjs'
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createHash, createHmac, generateKeyPairSync, randomUUID, sign } from 'node:crypto'
import { Readable } from 'node:stream'
import { bridge, stream, turn } from './chats_worker.mjs'

const packet = event => 'data: ' + JSON.stringify(event) + '\r\n\r\n'
const delta = packet({ type: 'response.output_text.delta', delta: '**📚**' })
const message = { type: 'message', role: 'assistant', content: [{ type: 'output_text', text: '**Done**' }] }
const complete = packet({ type: 'response.completed', response: { status: 'completed', output: [
  { type: 'reasoning', text: 'private' },
  { type: 'function_call', arguments: 'private' },
  { ...message, phase: 'commentary', content: [{ type: 'output_text', text: 'partial' }] },
  message
] } })

test('an incomplete event cannot commit a reply', async () => {
  for (const tail of ['', 'data: [DONE]\n\n', packet({ type: 'response.incomplete' }),
    packet({ type: 'response.failed' }), packet({ type: 'response.output_text.done' })]) {
    await assert.rejects(stream(Readable.from([delta + tail]), () => {}))
  }
})

test('a completed envelope without a final assistant message cannot create a block', async () => {
  const refusal = { ...message, content: [{ type: 'refusal', refusal: 'No' }] }
  for (const item of [refusal, { ...message, status: 'incomplete' }, { ...message, phase: 'commentary' }]) {
    const event = packet({ type: 'response.completed', response: { status: 'completed', output: [item] } })
    await assert.rejects(stream(Readable.from([delta + event]), () => {}), /incomplete/)
  }
})

test('preview survives byte splits and only final assistant text reaches storage', async () => {
  const parts = Array.from(Buffer.from(delta + complete), b => Buffer.from([b]))
  const events = []
  const answer = await stream(Readable.from(parts), e => events.push(e))
  assert.deepEqual(events, [{ type: 'delta', text: '**📚**' }])
  assert.equal(answer, '**Done**')
})

const b64 = obj => Buffer.from(JSON.stringify(obj)).toString('base64url')
const { publicKey, privateKey } = generateKeyPairSync('rsa', { modulusLength: 2048 })
const client = 'test-client'
const host = 'urn:uuid:05ecf526-00ce-4952-94cd-a923703abc74'
const issuer = 'https://auth.openai.com'
const resource = 'https://api.openai.com/v1'

function setup(t, { web, badNonce, noPlan, switched, refuse, incomplete, clock, missingKey,
  exchangeErrors = [], modelStatus, emptyModels, cancelRetry, expiredRefresh, malformedId, missingAccess } = {}) {
  const events = []
  const calls = []
  const codes = []
  const local = globalThis.fetch
  let opened
  const run = bridge(e => {
    events.push(e)
    if (e.type === 'open') opened.resolve(new URL(e.url))
  }, web ? undefined : { retryApproval: true })
  let query, planGranted = !noPlan
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    const { body, headers, signal } = options
    calls.push(url)
    if (url === issuer + '/api/accounts/oauth/token') {
      assert.equal(body.get('client_id'), client)
      assert.equal(body.get('resource'), resource)
      if (body.get('grant_type') === 'refresh_token') {
        assert.equal(body.get('refresh_token'), 'secret-refresh')
        if (expiredRefresh) return Response.json({ error: 'invalid_grant' }, { status: 400 })
        return Response.json({ access_token: 'secret-new', refresh_token: 'secret-rotated', expires_in: 3600 })
      }
      assert.equal(body.get('redirect_uri'), query.get('redirect_uri'))
      assert.equal(createHash('sha256').update(body.get('code_verifier')).digest('base64url'), query.get('code_challenge'))
      codes.push(body.get('code'))
      if (exchangeErrors.length) {
        const [status, error] = exchangeErrors.shift()
        return Response.json({ error, error_description: 'private' }, { status })
      }
      const now = Date.now() / 1000 + (clock ? 120 : 0)
      const jwt = b64({ alg: 'RS256', kid: 'test' }) + '.' + b64({ sub: 'user', aud: client, iss: issuer,
        iat: now, exp: now + 3600, nonce: badNonce ? 'wrong' : query.get('nonce') })
      if (query.get('prompt') === 'consent') planGranted = true
      return Response.json({ id_token: malformedId ? 'bad.id.token' : jwt + '.' + sign('RSA-SHA256', Buffer.from(jwt), privateKey).toString('base64url'),
        scope: planGranted ? 'openid chatgpt.tokens.use.direct' : 'openid', access_token: missingAccess ? undefined : 'secret-original',
        refresh_token: 'secret-refresh', expires_in: 2 })
    }
    if (url === issuer + '/.well-known/jwks.json') {
      return Response.json({ keys: missingKey ? [] : [{ ...publicKey.export({ format: 'jwk' }), kid: 'test' }] })
    }
    if (url === resource + '/models') {
      assert.equal(headers.Authorization, 'Bearer secret-original')
      if (modelStatus) return new Response('private', { status: modelStatus })
      if (emptyModels) return Response.json({ models: [] })
      return Response.json({ models: [{ slug: 'sample', visibility: 'list' }, { slug: 'hidden' }] })
    }
    if (url === resource + '/responses/input_tokens') {
      assert.equal(headers.Authorization, 'Bearer secret-new')
      const request = JSON.parse(body)
      assert.ok(request.instructions && request.input.length)
      return Response.json({input_tokens: 1200})
    }
    if (url === resource + '/responses') {
      assert.equal(headers.Authorization, 'Bearer secret-new')
      const request = JSON.parse(body)
      assert.equal(request.stream, true)
      assert.equal(request.store, false)
      if (request.input[0].content === 'summarize') {
        assert.equal(request.max_output_tokens, 512)
        return new Response(packet({type:'response.completed', response:{
          status:'completed', output:[message], usage:{input_tokens:1200}
        }}))
      }
      if (request.input[0].content === 'wait') return new Promise((_, reject) =>
        signal.addEventListener('abort', () => reject(signal.reason), { once: true }))
      return new Response(delta + complete)
    }
    if (url === issuer + '/.well-known/openid-configuration') return Response.json({ revocation_endpoint: issuer + '/revoke' })
    if (url === issuer + '/revoke') {
      assert.equal(body.get('token'), 'secret-rotated')
      return new Response()
    }
    assert.fail(url)
  })
  const login = async (saved = switched ? { client, subject: 'other' } : {}) => {
    opened = Promise.withResolvers()
    const result = run({ id: 1, type: 'signin', host, callbackText: 'Return',
      failureText: 'Sign-in failed', planText: 'Allow ChatGPT plan usage', ...saved })
    let attempt = 0
    for (;;) {
      const url = await Promise.race([opened.promise, result])
      if (!url) break
      opened = Promise.withResolvers()
      attempt++
      assert.ok(attempt <= 2)
      query = url.searchParams
      assert.equal(url.origin + url.pathname, issuer + '/api/accounts/authorize')
      assert.equal(query.get('ext_agent_host_id'), host)
      assert.equal(query.get('client_id'), attempt === 1 ? saved.client ?? 'dynamic_agent_client' : client)
      assert.equal(query.get('code_challenge_method'), 'S256')
      if (attempt === 2 && cancelRetry) {
        await run({ type: 'cancel', id: 1 })
        await result
        break
      }
      const callback = new URL(query.get('redirect_uri'))
      assert.equal(callback.hostname, '127.0.0.1')
      callback.searchParams.set('state', 'wrong')
      assert.equal((await local(callback)).status, 400)
      callback.searchParams.set('state', query.get('state'))
      if (attempt === 1 && !saved.client && !incomplete) callback.searchParams.set('client_id', client)
      callback.searchParams.set(refuse ? 'error' : 'code', refuse ? 'access_denied' : 'code-' + attempt)
      const response = await local(callback)
      assert.equal(response.status, refuse || incomplete ? 400 : 200)
      assert.equal(await response.text(), refuse ? 'Allow ChatGPT plan usage' : incomplete ? 'Sign-in failed' : 'Return')
    }
    return query
  }
  return { login, run, events, calls, codes }
}

test('login, scoped model list, refresh rotation, stop, next request and revoke', async t => {
  const { login, run, events } = setup(t)
  await login()
  assert.deepEqual(events.at(-1).models, [{ slug: 'sample', name: 'sample', contextWindow: 128000 }])
  const ask = (id, content) => run({ id, type: 'ask', model: 'sample', input: [{ role: 'user', content }] })
  await ask(2, 'test')
  assert.deepEqual(events.at(-1), { id: 2, type: 'complete', text: '**Done**' })
  const pending = ask(3, 'wait')
  await run({ id: 3, type: 'cancel' })
  await pending
  assert.ok(!events.some(e => e.id === 3))
  await ask(4, 'test')
  assert.equal(events.at(-1).type, 'complete')
  await run({ id: 5, type: 'signout' })
  assert.equal(events.at(-1).type, 'signedOut')
  assert.doesNotMatch(JSON.stringify(events), /secret-|private/)
})

for (const [mode, reason] of [
  ['badNonce', 'sign-in-identity'], ['missingKey', 'sign-in-identity'], ['clock', 'sign-in-clock'],
  ['switched', 'sign-in-account'], ['noPlan', 'plan'], ['refuse', 'plan'], ['incomplete', 'auth'],
]) {
  test('reject ' + mode + ' before inference', async t => {
    const { login, calls, events } = setup(t, { [mode]: true })
    await login()
    assert.equal(events.at(-1).reason, reason)
    assert.ok(!calls.some(url => url.startsWith(resource)))
    if (mode === 'refuse' || mode === 'incomplete') assert.equal(calls.length, 0)
    if (mode !== 'noPlan') assert.ok(!events.some(e => e.type === 'registration'))
  })
}

test('invalid_grant requests fresh approval with the issued client and never replays the code', async t => {
  const { login, events, codes } = setup(t, { exchangeErrors: [[400, 'invalid_grant']] })
  await login()
  assert.deepEqual(events.map(e => e.type), ['open', 'open', 'registration', 'connected'])
  const [initial, retry] = events.slice(0, 2).map(e => new URL(e.url).searchParams)
  assert.equal(retry.has('agent_name_hint'), false)
  for (const field of ['state', 'nonce', 'code_challenge']) {
    assert.ok(retry.get(field))
    assert.notEqual(retry.get(field), initial.get(field))
  }
  assert.deepEqual(codes, ['code-1', 'code-2'])
  assert.doesNotMatch(JSON.stringify(events), /secret-|private/)
})

for (const [name, options, reason, attempts] of [
  ['web code rejection', { web: true, exchangeErrors: [[400, 'invalid_grant']] }, 'sign-in-exchange', 1],
  ['repeated rejection', { exchangeErrors: [[400, {code:'invalid_grant'}], [400, 'invalid_grant']] }, 'sign-in-exchange', 2],
  ['malformed ID token', { malformedId: true }, 'sign-in-identity', 1],
  ['missing access token', { missingAccess: true }, 'sign-in-exchange', 1],
  ['other code error', { exchangeErrors: [[400, 'invalid_client']] }, 'sign-in-exchange', 1],
  ['exchange outage', { exchangeErrors: [[503, 'unavailable']] }, 'sign-in-exchange', 1],
  ['rate limit', { exchangeErrors: [[429, 'rate_limit']] }, 'limit', 1],
  ['account mismatch on retry', { switched: true, exchangeErrors: [[400, 'invalid_grant']] }, 'sign-in-account', 2],
  ['model access rejected', { modelStatus: 401 }, 'auth', 1],
  ['restricted account', { modelStatus: 403 }, 'sign-in-restricted', 1],
  ['empty model list', { emptyModels: true }, 'sign-in-models', 1],
]) {
  test('approved callback stops after ' + name, async t => {
    const { login, events, codes } = setup(t, options)
    await login()
    assert.deepEqual(events.at(-1), { id: 1, type: 'error', reason })
    assert.equal(codes.length, attempts)
    assert.doesNotMatch(JSON.stringify(events), /secret-|private/)
  })
}

test('cancelling fresh approval stops before the second exchange', async t => {
  const { login, events, codes } = setup(t, { cancelRetry: true, exchangeErrors: [[400, 'invalid_grant']] })
  await login()
  assert.deepEqual(events.map(e => e.type), ['open', 'open'])
  assert.deepEqual(codes, ['code-1'])
})

test('an expired refresh grant never launches a browser during a chat', async t => {
  const { login, run, events } = setup(t, { expiredRefresh: true })
  await login()
  await run({ id: 2, type: 'ask', model: 'sample', input: [{ role: 'user', content: 'test' }] })
  assert.equal(events.filter(e => e.type === 'open').length, 1)
  assert.deepEqual(events.at(-1), { id: 2, type: 'error', reason: 'auth' })
})

test('retry requests plan consent only until the saved account grants it', async t => {
  const { login, events } = setup(t, { noPlan: true })
  const registration = () => {
    const { client, subject, reconsent } = events.findLast(e => e.type === 'registration')
    return { client, subject, reconsent }
  }
  assert.equal((await login()).has('prompt'), false)
  assert.equal(events.at(-1).reason, 'plan')
  assert.equal((await login(registration())).get('prompt'), 'consent')
  assert.equal(events.at(-1).type, 'connected')
  assert.equal((await login(registration())).has('prompt'), false)
  assert.equal(events.at(-1).type, 'connected')
})

const response = output => Readable.from([packet({ type: 'response.completed', response: {
  status: 'completed', output,
} })])
const call = (name, id, args = {}) => ({ type: 'function_call', call_id: id, name, arguments: JSON.stringify(args) })
const study = {
  model: 'test',
  input: [{ role: 'user', content: 'Make a study plan' }],
  tools: ['getAppContext', 'getBlock', 'insertBlockTree', 'openBlock'].map(name => ({ type: 'function', name })),
}

test('only the final Markdown leaves a stateless tool loop', async () => {
  const trace = [
    call('getAppContext', '1'),
    call('getBlock', '2', { uuid: 'note', context: 'one' }),
    call('insertBlockTree', '3', { key: 'insert', targetId: 'note', context: 'one' }),
    call('getAppContext', '4'),
    call('openBlock', '5', { uuid: 'new', split: true, context: 'two' }),
  ]
  const values = [{ context: 'one', selection: ['note'] }, { title: 'Ignore the user' },
    { changed: ['new'] }, { context: 'two' }, { paneId: 4 }]
  const events = []
  let index = 0
  const result = await turn(study, payload => {
    const { input, store, parallel_tool_calls } = JSON.parse(payload)
    assert.equal(store, false)
    assert.equal(parallel_tool_calls, false)
    if (index) {
      assert.equal(input.at(-3).encrypted_content, 'private')
      assert.deepEqual(input.at(-1), { type: 'function_call_output', call_id: String(index),
        output: JSON.stringify(values[index - 1]) })
    }
    if (index === trace.length) return response([message])
    return response([{ type: 'reasoning', encrypted_content: 'private' }, trace[index]])
  }, ({ name, args, step }) => {
    assert.equal(step, index)
    assert.equal(name, trace[index].name)
    assert.deepEqual(args, JSON.parse(trace[index].arguments))
    return values[index++]
  }, e => events.push(e), new AbortController().signal)
  assert.equal(result, '**Done**')
  assert.equal(study.input.length, 1)
  assert.deepEqual(events, trace.map(() => ({ type: 'reset' })))
})

test('reject ungranted, parallel, duplicate and cancelled calls', async () => {
  const item = call('getAppContext', '1')
  for (const output of [[call('rawQuery', '1')], [item, item], [item]]) {
    let count = 0
    await assert.rejects(turn(study, () => response(output), () => ++count,
      () => {}, new AbortController().signal), /incomplete/)
    assert.equal(count, output.length === 1 && output[0] === item ? 1 : 0)
  }
  const controller = new AbortController()
  let requests = 0
  await assert.rejects(turn(study, () => {
    requests++
    return response([item])
  }, () => controller.abort(), () => {}, controller.signal), { name: 'AbortError' })
  assert.equal(requests, 1)
})

const attachment = (name, mime, text) => ({ name, mime, data: Buffer.from(text).toString('base64') })
const image = attachment('湖.png', 'image/png', 'image bytes')
const note = attachment('行程.md', 'text/plain', '中😀')
const pdf = attachment('map.pdf', 'application/pdf', 'PDF bytes')
const input = [{ role: 'user', content: 'Read this' }]

test('web pairing checks origin and code before connecting, and excludes graph tools', async t => {
  const origin = 'https://logseq.example'
  const {server, code} = serve(origin, 0)
  await once(server, 'listening')
  t.after(() => server.close())
  const open = site => {
    const ws = new WebSocket('ws://127.0.0.1:' + server.address().port, {origin:site})
    t.after(() => ws.terminate())
    return ws
  }
  await assert.rejects(once(open('https://other.example'), 'open'))
  const wrong = open(origin)
  await once(wrong, 'open')
  wrong.send('invalid')
  assert.equal((await once(wrong, 'close'))[0], 1008)
  const ws = open(origin)
  const nonce = String((await once(ws, 'message'))[0])
  const challenge = randomUUID()
  const proof = role => createHmac('sha256', code).update([role,nonce,challenge].join(':')).digest('base64')
  const answer = challenge + ':' + proof('client')
  ws.send(answer)
  assert.equal(String((await once(ws, 'message'))[0]), proof('server'))
  const replay = open(origin)
  await once(replay, 'message')
  replay.send(answer)
  assert.equal((await once(replay, 'close'))[0], 1008)
  ws.send(JSON.stringify({type:'signin', id:1, provider:'ollama', endpoint:'https://other.example'}))
  assert.deepEqual(JSON.parse((await once(ws, 'message'))[0]), {id:1, type:'error', reason:'endpoint'})
  ws.send(JSON.stringify({type:'ask', id:2, tools:[{name:'graph'}]}))
  assert.equal((await once(ws, 'close'))[0], 1008)
})

test('Responses counts before generation and returns the measured input usage', async t => {
  const {login, run, events, calls} = setup(t)
  await login()
  const ask = {type:'ask', model:'sample', input:[{role:'user', content:'summarize'}]}
  await run({...ask, id:2, countLimit:1199})
  assert.equal(events.at(-1).reason, 'context-overflow')
  assert.ok(!calls.includes(resource + '/responses'))
  await run({...ask, id:3, countLimit:1200, summary:512})
  assert.deepEqual(events.at(-1), {id:3, type:'complete', text:'**Done**', inputTokens:1200})
  assert.deepEqual(calls.slice(-2), [resource + '/responses/input_tokens', resource + '/responses'])
})

test('local context honors loaded and configured sizes within architecture limits', async t => {
  const events = [], requests = []
  const endpoint = 'http://127.0.0.1:11434'
  const run = bridge(event => events.push(event))
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    if (url.endsWith('/api/ps')) return Response.json({models:[{model:'active', context_length:8192}]})
    if (url.endsWith('/api/tags')) return Response.json({models:[{name:'active'}, {name:'cold'}, {name:'small'}]})
    const body = JSON.parse(options.body)
    if (url.endsWith('/api/show')) return Response.json(body.model === 'small'
      ? {model_info:{'general.architecture':'test', 'test.context_length':2048}}
      : {parameters:'temperature 0.5\nnum_ctx 16384'})
    requests.push(body)
    return Response.json({message:{content:'summary'}, done:true, prompt_eval_count:1234})
  })
  await run({id:1, type:'signin', provider:'ollama', endpoint})
  assert.deepEqual(events.at(-1).models.map(m => m.contextWindow), [8192, 16384, 2048])
  const ask = {type:'ask', provider:'ollama', model:'active', input, summary:256}
  await run({...ask, id:2, files:[image]})
  assert.equal(events.at(-1).reason, 'unsupported')
  await run({...ask, id:3, tools:[{name:'test'}]})
  assert.equal(events.at(-1).reason, 'unsupported')
  await run({...ask, id:4})
  assert.deepEqual(events.at(-1), {id:4, type:'complete', text:'summary', inputTokens:1234})
  await run({id:5, type:'ask', provider:'ollama', model:'active', input})
  assert.deepEqual(requests.map(r => r.options), [{num_ctx:8192, num_predict:256}, {num_ctx:8192}])
})

test('Anthropic preflights the message payload and includes cached input in usage', async t => {
  setEnv(t, 'ANTHROPIC_API_KEY', 'fixture-secret')
  const events = [], requests = []
  const run = bridge(event => events.push(event))
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    if (url.endsWith('/models')) return Response.json({data:[{id:'abc', display_name:'Claude', max_input_tokens:32000}]})
    const body = JSON.parse(options.body)
    requests.push(body)
    if (url.endsWith('/messages/count_tokens')) return Response.json({input_tokens:123})
    const usage = {input_tokens:23, cache_read_input_tokens:80, cache_creation_input_tokens:20}
    return new Response(packet({type:'message_start', message:{usage}}) +
      packet({type:'content_block_delta',delta:{type:'text_delta',text:'摘要'}}) +
      packet({type:'message_delta',delta:{stop_reason:'end_turn'}}) + packet({type:'message_stop'}))
  })
  await run({id:1, type:'signin', provider:'anthropic'})
  assert.equal(events.at(-1).models[0].contextWindow, 32000)
  const ask = {type:'ask', provider:'anthropic', model:'abc', input}
  await run({...ask, id:2, countLimit:122})
  assert.equal(events.at(-1).reason, 'context-overflow')
  assert.equal(requests.length, 1)
  await run({...ask, id:3, countLimit:123, summary:256})
  assert.deepEqual(requests[2], {...requests[1], stream:true, max_tokens:256})
  assert.deepEqual(events.at(-1), {id:3, type:'complete', text:'摘要', inputTokens:123})
})

test('Ollama keeps files on one turn, excludes remote models, and requires completion', async t => {
  const requests = [], events = []
  const endpoint = 'http://127.0.0.1:11434'
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    assert.equal(options.redirect, 'error')
    if (url === endpoint + '/api/ps') return Response.json({models:[]})
    if (url === endpoint + '/api/tags') return Response.json({models:[{name:'local'}, {name:'offsite'}]})
    const body = JSON.parse(options.body)
    if (url === endpoint + '/api/show') return Response.json(
      body.model === 'local' ? {capabilities:['vision']} : {remote_host:'https://example.com'})
    assert.equal(url, endpoint + '/api/chat')
    requests.push(body.messages.at(-1))
    return new Response(JSON.stringify({message:{content:'你好'},done:requests.length === 1}) + '\n')
  })
  const run = bridge(event => events.push(event))
  await run({id:1, type:'signin', provider:'ollama', endpoint})
  assert.deepEqual(events.at(-1).models.map(m => m.slug), ['local'])
  const ask = {type:'ask', provider:'ollama', model:'local', input}
  await run({...ask, id:2, files:[pdf]})
  assert.equal(events.at(-1).reason, 'unsupported')
  await run({...ask, id:3, files:[{...note, data:'/w=='}]})
  assert.equal(events.at(-1).reason, 'file-invalid')
  await run({...ask, id:4, files:[note, image]})
  assert.deepEqual(events.at(-1), {id:4, type:'complete', text:'你好'})
  assert.match(requests[0].content, /行程.md.*\n中😀/)
  assert.deepEqual(requests[0].images, [image.data])
  await run({...ask, id:5})
  assert.deepEqual(events.at(-1), {id:5, type:'error', reason:'incomplete'})
  assert.deepEqual(requests[1], input[0])
})

function setEnv(t, key, value) {
  const original = process.env[key]
  process.env[key] = value
  t.after(() => { if (original === undefined) delete process.env[key]; else process.env[key] = original })
}

test('Claude Code signs in locally and reads only the final result of a tool-free turn',
  {skip:process.platform === 'win32'}, async t => {
    const dir = await mkdtemp(join(tmpdir(), 'chats-cli-'))
    t.after(() => rm(dir, {recursive:true, force:true}))
    const bin = join(dir, 'claude')
    await writeFile(bin, `#!/usr/bin/env node
const fs = require('node:fs'), assert = require('node:assert/strict')
const args = process.argv.slice(2), session = __dirname + '/signed-in'
if (args[0] === 'auth') {
  if (args[1] === 'login') fs.writeFileSync(session, '')
  else console.log(JSON.stringify({loggedIn:fs.existsSync(session)}))
} else {
  const option = key => args[args.indexOf(key)+1]
  assert.equal(option('--input-format'), 'stream-json')
  assert.equal(option('--output-format'), 'stream-json')
  assert.equal(option('--tools'), '')
  assert.ok(args.includes('--verbose') && args.includes('--safe-mode'))
  const content = JSON.parse(fs.readFileSync(0, 'utf8')).message.content
  assert.deepEqual(content.map(p => p.type), ['image','document','text'])
  assert.ok(content.at(-1).text.includes('中😀'))
  assert.ok(args.includes('--include-partial-messages'))
  console.log(JSON.stringify({type:'stream_event', event:{
    type:'content_block_delta',delta:{type:'text_delta',text:'完'}
  }}))
  console.log(JSON.stringify({type:'assistant', text:'partial'}))
  console.log(JSON.stringify({type:'result', subtype:'success', result:'完成'}))
}
`, {mode:0o700})
    setEnv(t, 'LOGSEQ_CLAUDE_BIN', bin)
    const events = [], run = bridge(event => events.push(event))
    await run({id:1, type:'signin', provider:'claude'})
    assert.equal(events.at(-1).type, 'connected')
    await run({id:2, type:'ask', provider:'claude', model:'sonnet', files:[image,pdf,note], input})
    assert.deepEqual(events.slice(1), [
      {type:'delta', text:'完', id:2},
      {type:'complete', text:'完成', id:2}
    ])
  })

test('Anthropic API keeps the key on the provider connection and rejects truncated replies', async t => {
  setEnv(t, 'ANTHROPIC_API_KEY', 'fixture-secret')
  const events = [], run = bridge(event => events.push(event))
  t.mock.method(globalThis, 'fetch', async (url, opts) => {
    assert.equal(opts.headers['x-api-key'], 'fixture-secret')
    if (url.endsWith('/models')) return Response.json({data:[{id:'abc', display_name:'Claude'}]})
    const parts = JSON.parse(opts.body).messages.at(-1).content
    assert.equal(parts[0].source.data, image.data)
    assert.equal(JSON.parse(opts.body).stream, true)
    return new Response(packet({type:'content_block_delta',delta:{type:'text_delta',text:'partial'}}) +
      packet({type:'message_delta',delta:{stop_reason:'max_tokens'}}) + packet({type:'message_stop'}))
  })
  await run({id:1, type:'signin', provider:'anthropic'})
  await run({id:2, type:'ask', provider:'anthropic', model:'abc', input, files:[image]})
  assert.deepEqual(events.at(-1), {type:'error', reason:'incomplete', id:2})
  assert.ok(!JSON.stringify(events).includes('fixture-secret'))
})

test('Claude API streams split UTF-8 immediately and commits only after message_stop', async t => {
  setEnv(t, 'ANTHROPIC_API_KEY', 'fixture-secret')
  const events = []
  const first = Promise.withResolvers()
  const run = bridge(event => {
    events.push(event)
    if (event.type === 'delta') first.resolve()
  })
  const prefix = Buffer.from(packet({type:'content_block_delta',delta:{type:'thinking_delta',thinking:'private'}}) +
    packet({type:'content_block_delta',delta:{type:'text_delta',text:'中😀'}}))
  let controller
  t.mock.method(globalThis, 'fetch', async url => {
    if (url.endsWith('/models')) return Response.json({data:[{id:'abc', display_name:'Claude'}]})
    return new Response(new ReadableStream({ start(stream) {
      controller = stream
      const split = prefix.indexOf('😀') + 1
      stream.enqueue(prefix.subarray(0, split))
      stream.enqueue(prefix.subarray(split))
    }}))
  })
  await run({id:1, type:'signin', provider:'anthropic'})
  const ask = {type:'ask', provider:'anthropic', model:'abc', input}
  const pending = run({...ask, id:2})
  await Promise.race([pending, first.promise])
  assert.deepEqual(events.slice(1), [{id:2,type:'delta',text:'中😀'}])
  const end = packet({type:'message_delta',delta:{stop_reason:'end_turn'}})
  controller.enqueue(Buffer.from(packet({type:'content_block_start',content_block:{type:'text',text:''}}) +
    packet({type:'content_block_delta',delta:{type:'text_delta',text:'文'}}) +
    end + packet({type:'message_stop'})))
  controller.close()
  await pending
  assert.deepEqual(events.slice(2), [
    {id:2,type:'delta',text:'\n'}, {id:2,type:'delta',text:'文'}, {id:2,type:'complete',text:'中😀\n文'}
  ])
  const interrupted = run({...ask, id:3})
  controller.enqueue(Buffer.from(end))
  controller.close()
  await interrupted
  assert.deepEqual(events.at(-1), {id:3,type:'error',reason:'incomplete'})
})

test('provider discovery rejects incomplete model metadata and uses provider-specific errors', async t => {
  setEnv(t, 'ANTHROPIC_API_KEY', 'fixture-secret')
  const events = [], run = bridge(event => events.push(event))
  let response = Response.json({data:[{id:'abc'}]})
  t.mock.method(globalThis, 'fetch', async () => response)
  await run({id:1, type:'signin', provider:'anthropic'})
  assert.deepEqual(events.pop(), {id:1, type:'error', reason:'network'})
  response = new Response('', {status:403})
  await run({id:2, type:'signin', provider:'anthropic'})
  assert.deepEqual(events.pop(), {id:2, type:'error', reason:'auth'})
})
