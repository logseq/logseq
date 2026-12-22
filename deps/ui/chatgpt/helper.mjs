// Single-request desktop helper. The host controls the operation, plugins
// supply only the prompt. OAuth credentials stay inside the local SDK.
import { createCipheriv, createDecipheriv, randomBytes } from 'node:crypto'
import { Entry } from '@napi-rs/keyring'
import { createChatGPT } from './dist/sdk.mjs'

const keyring = new Entry('com.logseq.chatgpt', 'credentials-v1', {
  linux: { store: 'secret-service' },
})
const credentialEncryption = {
  id: 'logseq-keyring-v1',
  isAvailable: () => true,
  encrypt(plaintext) {
    // Called under the SDK storage lock. Generate the key only on first write.
    let key = keyring.getSecret()
    if (!key) {
      key = randomBytes(32)
      keyring.setSecret(key)
    }
    const nonce = randomBytes(12)
    const cipher = createCipheriv('aes-256-gcm', Buffer.from(key), nonce)
    const body = Buffer.concat([cipher.update(plaintext, 'utf8'), cipher.final()])
    return Buffer.concat([nonce, cipher.getAuthTag(), body])
  },
  decrypt(bytes) {
    const key = keyring.getSecret()
    if (!key) throw new Error('Missing keyring entry')
    const decipher = createDecipheriv('aes-256-gcm', Buffer.from(key), bytes.subarray(0, 12))
    decipher.setAuthTag(bytes.subarray(12, 28))
    return Buffer.concat([decipher.update(bytes.subarray(28)), decipher.final()]).toString('utf8')
  },
}

const client = createChatGPT({
  appName: 'Logseq',
  appId: 'logseq-chatgpt',
  redirectPort: 0,
  sendHostId: true,
  credentialEncryption,
})

async function request(operation) {
  if (operation === 'disconnect') await client.disconnect()
  let session = await client.getSession()
  if (operation === 'login') {
    // A disconnected registration is still bound to the previous identity.
    // Reuse the active profile only for reauthorization and plan consent.
    session = await client.signIn({
      reconsent: true,
      newProfile: session.status === 'disconnected',
    })
  }
  if (operation === 'generate') {
    let input = ''
    for await (const chunk of process.stdin.setEncoding('utf8')) input += chunk
    if (!session.sharing) return { error: 'sign_in_required' }
    const signal = AbortSignal.timeout(60000)
    const [model] = await client.listModels({ signal })
    if (!model) return { error: 'no_model' }
    const { text } = await client.streamResponse({ input, model: model.slug, signal })
    if (Buffer.byteLength(text) > 16000) return { error: 'too_large' }
    return { text }
  }
  return {
    connected: session.status === 'connected',
    sharing: session.sharing,
    label: session.identity?.email ?? session.profileLabel ?? '',
  }
}

const timeout = setTimeout(() => process.exit(1), 180000)
try {
  console.log(JSON.stringify(await request(process.argv[2])))
} catch {
  // Neither raw HTTP errors nor authorization URLs belong on the bridge.
  console.log(JSON.stringify({ error: 'request_failed' }))
} finally {
  clearTimeout(timeout)
}
