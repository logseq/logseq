import assert from 'node:assert/strict'
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { setTimeout as delay } from 'node:timers/promises'
import { dirname, join, resolve } from 'node:path'
import { spawnSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import test from 'node:test'
import lifecycle from '../../../deps/graph-lifecycle/index.cjs'

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), '../../..')
const daemonScript = join(repoRoot, 'static/db-worker-node.js')

function runWorker(args) {
  const result = spawnSync(process.execPath, [daemonScript, ...args], {
    cwd: repoRoot,
    encoding: 'utf8',
    timeout: 30000,
  })
  assert.ifError(result.error)
  return result
}

test('worker startup prints help', () => {
  const result = runWorker(['--help'])
  assert.equal(result.status, 0, result.stderr)
  assert.match(result.stdout, /db-worker-node options:/)
})

test('worker startup prints build metadata', () => {
  const result = runWorker(['--version'])
  assert.equal(result.status, 0, result.stderr)
  assert.match(result.stdout, /Revision:/)
})

test('worker startup fails without required options', () => {
  const result = runWorker([])
  assert.notEqual(result.status, 0)
  assert.match(result.stderr, /root-dir is required/)
})

test('managed startup verifies the previous graph before replacing its ticket', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'worker-graph-upgrade-'))
  const storage = lifecycle.resolveStorage(root, join(root, 'graphs'))
  const repo = 'EXPERIMENTAL Demo en'
  const marker = join(storage.graphsDir, repo, '.logseq-utf8-key')
  const options = { storage, repo, script: daemonScript }
  t.after(() => rmSync(root, { recursive: true, force: true }))
  await lifecycle.createGraph(storage, repo)
  let worker = await lifecycle.startGraph({ ...options, createEmpty: true })
  try {
    // Older workers shut down without writing the UTF-8 ownership marker.
    rmSync(marker)
    const response = await fetch(`http://127.0.0.1:${worker.port}/v1/shutdown`, { method: 'POST' })
    assert.equal(response.status, 200)
    const deadline = Date.now() + 5000
    while (lifecycle.pidExists(worker.pid) && Date.now() < deadline) await delay(20)
    assert.equal(lifecycle.pidExists(worker.pid), false)
    assert.equal(existsSync(marker), false)
    worker = await lifecycle.startGraph(options)
    assert.equal(worker.status, 'ready')
    assert.equal(readFileSync(marker, 'utf8'), repo)
  } finally {
    if (lifecycle.pidExists(worker.pid)) await lifecycle.stopGraph(storage, repo, 'cli')
  }
})
