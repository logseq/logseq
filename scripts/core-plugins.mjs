import { execFileSync } from 'node:child_process'
import { existsSync, mkdtempSync, renameSync, rmSync } from 'node:fs'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

const repository = 'https://github.com/logseq/core-plugins.git'
const revision = '87da2c6b08fdeff622bcbee28d821f49b71b9a97'
const root = fileURLToPath(new URL('../', import.meta.url))
const target = join(root, 'core_plugins')

function git(cwd, ...args) {
  return execFileSync('git', args, { cwd, encoding: 'utf8' }).trim()
}

function checkout(directory) {
  git(directory, 'fetch', '--depth=1', repository, revision)
  git(directory, 'checkout', '--detach', revision)
}

if (!existsSync(target)) {
  const pending = mkdtempSync(join(root, '.core-plugins-'))
  try {
    git(pending, 'init', '--quiet')
    git(pending, 'remote', 'add', 'origin', repository)
    checkout(pending)
    renameSync(pending, target)
  } finally {
    rmSync(pending, { recursive: true, force: true })
  }
} else if (process.env.LOGSEQ_LOCAL_CORE_PLUGINS !== '1') {
  if (!existsSync(join(target, '.git')) || git(target, 'status', '--porcelain')) {
    throw new Error('Move your local core_plugins aside or set LOGSEQ_LOCAL_CORE_PLUGINS=1 to use it.')
  }
  if (git(target, 'rev-parse', 'HEAD') !== revision) checkout(target)
}
