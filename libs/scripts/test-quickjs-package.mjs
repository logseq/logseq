import { test } from 'node:test'
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { pathToFileURL } from 'node:url'
import webpack from 'webpack'

test('packed starters compile and activate without a repo path mapping', async t => {
  const cwd = mkdtempSync(join(tmpdir(), 'logseq-quickjs-'))
  t.after(() => rmSync(cwd, { recursive: true, force: true }))
  const libs = resolve(import.meta.dirname, '..')
  const file = execFileSync('npm', ['pack', '--silent', '--pack-destination', cwd], { cwd: libs, encoding: 'utf8' }).trim().split('\n').at(-1)
  const installed = join(cwd, 'node_modules/@logseq/libs')
  mkdirSync(installed, { recursive: true })
  execFileSync('tar', ['-xzf', join(cwd, file), '-C', installed, '--strip-components=1'])
  const cli = (...args) => execFileSync(process.execPath, [join(installed, 'scripts/quickjs.mjs'), ...args],
    { cwd, encoding: 'utf8', stdio: 'pipe' })
  const describe = JSON.parse(cli('describe'))
  const controls = execFileSync(process.execPath, ['--input-type=module', '-e', `
    import { ui } from '@logseq/libs/quickjs'
    process.stdout.write(JSON.stringify(Object.keys(ui)))
  `], { cwd, encoding: 'utf8' })
  assert.deepEqual(describe.controls.sort(), JSON.parse(controls).sort())
  const tsc = join(libs, 'node_modules/.bin/tsc')
  for (const target of Object.keys(describe.recipes)) {
    cli('new', target, target)
    assert.throws(() => cli('new', target, target), /CREATE_FAILED/)
    assert.throws(() => cli('check', target, '--built'), /INVALID_BUNDLE/)
    const dir = join(cwd, target)
    const manifest = join(dir, 'manifest.json')
    assert.equal(JSON.parse(cli('check', target)).id, target)
    execFileSync(tsc, ['-p', dir, '--noEmit', 'false'], { cwd, stdio: 'inherit' })
    await new Promise((done, reject) => webpack({
      context: dir, entry: './index.js', mode: 'production', target: 'es2022',
      experiments: { outputModule: true },
      output: { path: dir, filename: 'main.mjs', library: { type: 'module' } },
    }, (error, stats) => {
      if (error || stats.hasErrors()) reject(error ?? new Error(stats.toString()))
      else done()
    }))
    cli('check', target, '--built')
    // Run each package in a fresh process. The SDK owns globalThis.logseq.
    const result = execFileSync(process.execPath, ['--input-type=module', '-e', `
      import { run } from '${pathToFileURL(join(dir, 'main.mjs'))}'
      let surfaces = [], n = 0
      await run({
        getPluginInfo: async () => ({ id: 'demo', runtime: 'quickjs', grantedCapabilities: ['editor_command'] }),
        allocateCallback: async () => ({ slot: ++n }),
        registerSurface: async ({kind}) => { surfaces.push(kind) },
        setUiTree: async () => {},
        registerWorkspaceProvider: async kind => { surfaces.push(kind) }
      })
      process.stdout.write(JSON.stringify(surfaces))
    `], { cwd, encoding: 'utf8' })
    const expected = { counter: ['pane'], 'independent-panes': ['pane'],
      'workspace-controls': ['workspace.tab', 'flashcards.answer.footer'] }
    assert.deepEqual(JSON.parse(result), expected[target] ?? [target])
    const valid = JSON.parse(readFileSync(manifest, 'utf8'))
    writeFileSync(manifest, JSON.stringify({ ...valid, minHostVersion: 'next' }))
    assert.throws(() => cli('check', target), /INVALID_VERSION/)
    writeFileSync(manifest, JSON.stringify({ ...valid, capabilities: ['editor-command', 'graph-read'] }))
    assert.throws(() => cli('check', target), /EXTRA_GRANTS/)
    const invalid = { ...valid, capabilities: [] }
    writeFileSync(manifest, JSON.stringify(invalid))
    assert.throws(() => cli('check', target), /MISSING_UI_GRANT/)
  }
})
