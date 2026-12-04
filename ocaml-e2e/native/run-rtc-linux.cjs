#!/usr/bin/env node
/* Start the disposable db-sync adapter, then run the native two-client RTC lane. */
const { spawn, spawnSync } = require('node:child_process');
const fs = require('node:fs');
const http = require('node:http');
const os = require('node:os');
const path = require('node:path');

const repo = path.resolve(__dirname, '../..');
const adapter = path.join(repo, 'deps/db-sync/worker/dist/node-adapter.js');
if (!fs.existsSync(adapter)) {
  console.error(`db-sync node adapter missing: ${adapter}\nbuild it: pnpm --dir deps/db-sync build:node-adapter`);
  process.exit(2);
}

const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'db-sync-native-e2e-'));
const server = spawn('node', [adapter], {
  env: {
    ...process.env,
    NODE_PATH: path.join(repo, 'deps/db-sync/node_modules') + (process.env.NODE_PATH ? `:${process.env.NODE_PATH}` : ''),
    DB_SYNC_PORT: '8787',
    DB_SYNC_HOST: '127.0.0.1',
    DB_SYNC_DATA_DIR: dataDir,
    COGNITO_ISSUER: 'https://cognito-idp.us-east-2.amazonaws.com/us-east-2_kAqZcxIeM',
    COGNITO_CLIENT_ID: '1qi1uijg8b6ra70nejvbptis0q',
    COGNITO_JWKS_URL: 'http://127.0.0.1:9/jwks.json',
    DB_SYNC_ALLOW_UNVERIFIED_JWT_CLAIMS: 'true',
  },
  stdio: ['ignore', 'pipe', 'pipe'],
});
server.stdout.on('data', chunk => process.stderr.write(`[db-sync] ${chunk}`));
server.stderr.on('data', chunk => process.stderr.write(`[db-sync] ${chunk}`));

function base64Url(value) {
  return Buffer.from(JSON.stringify(value)).toString('base64')
    .replace(/=/g, '').replace(/\+/g, '-').replace(/\//g, '_');
}
function token() {
  const now = Math.floor(Date.now() / 1000);
  return base64Url({ alg: 'RS256', typ: 'JWT', kid: 'e2e' }) + '.' + base64Url({
    sub: '302246b1-72ed-4d45-b531-e5f2e119dd75',
    'cognito:username': 'e2etest', email: 'e2etest@example.com',
    iss: 'https://cognito-idp.us-east-2.amazonaws.com/us-east-2_kAqZcxIeM',
    aud: '1qi1uijg8b6ra70nejvbptis0q', token_use: 'id', iat: now, exp: now + 86400 * 30,
  }) + '.ZmFrZXNpZw';
}
function health() {
  return new Promise(resolve => {
    const started = Date.now();
    const tick = () => http.get('http://127.0.0.1:8787/health', res => {
      res.resume();
      resolve(res.statusCode === 200);
    }).on('error', () => {
      if (Date.now() - started > 15000) resolve(false);
      else setTimeout(tick, 250);
    });
    tick();
  });
}
async function main() {
  if (!(await health())) throw new Error('local db-sync server failed health check');
  const seeded = await fetch('http://127.0.0.1:8787/e2ee/user-keys', {
    method: 'POST',
    headers: { authorization: `Bearer ${token()}`, 'content-type': 'application/json' },
    body: JSON.stringify({
      'public-key': 'e2e-local-public-key',
      'encrypted-private-key': 'e2e-local-encrypted-private-key',
    }),
  }).then(response => response.ok);
  if (!seeded) throw new Error('seeding e2etest user rsa keys failed');
  const test = path.join(repo, 'ocaml-e2e/_build/default/native/test_native/native/test_native_rtc.js');
  const args = ['--test'];
  if (process.env.LOGSEQ_NATIVE_E2E_TEST_PATTERN) {
    args.push('--test-name-pattern', process.env.LOGSEQ_NATIVE_E2E_TEST_PATTERN);
  }
  args.push(test);
  const result = spawnSync('node', args, {
    cwd: repo,
    env: {
      ...process.env,
      LOGSEQ_NATIVE_E2E_SYNC_URL: 'http://127.0.0.1:8787',
      ...(process.env.LOGSEQ_NATIVE_E2E_KEEP ? { LOGSEQ_NATIVE_E2E_KEEP: process.env.LOGSEQ_NATIVE_E2E_KEEP } : {}),
    },
    stdio: 'inherit',
  });
  process.exitCode = result.status ?? 1;
}
main().catch(error => {
  console.error(error);
  process.exitCode = 2;
}).finally(() => {
  try { server.kill(); } catch {}
  if (process.env.LOGSEQ_NATIVE_E2E_KEEP) console.error(`kept db-sync data ${dataDir}`);
  else fs.rmSync(dataDir, { recursive: true, force: true });
});
