import { test } from 'node:test'
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, mkdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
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
  // Extracting a tarball bypasses npm's dependency installation.
  symlinkSync(join(libs, 'node_modules/acorn'), join(cwd, 'node_modules/acorn'), 'junction')
  const cli = (...args) => execFileSync(process.execPath, [join(installed, 'scripts/quickjs.mjs'), ...args],
    { cwd, encoding: 'utf8', stdio: 'pipe' })
  const describe = JSON.parse(cli('describe'))
  assert.deepEqual(JSON.parse(cli('describe', 'Workspace.snapshot')), describe.operations['Workspace.snapshot'])
  assert.deepEqual(JSON.parse(cli('permissions', 'Workspace.addSidebarWidget', 'DB.watchQuery')).capabilities,
    ['editor-command', 'graph-read', 'db-query'])
  assert.throws(() => cli('describe', 'Workspace.registerPane'), /UNKNOWN_OPERATION/)
  assert.throws(() => cli('permissions', 'DB.unknown'), /UNKNOWN_OPERATION/)
  assert.ok(describe.linkedOnly.includes('Workspace.registerPane'))
  const manual = readFileSync(join(installed, 'dist/quickjs/operations.md'), 'utf8')
  for (const [name, entry] of Object.entries(describe.operations)) {
    assert.ok(manual.includes('## ' + name + '\n'))
    if (entry.example) assert.ok(describe.recipes[entry.example])
  }
  const controls = execFileSync(process.execPath, ['--input-type=module', '-e', `
    import { ui } from '@logseq/libs/quickjs'
    process.stdout.write(JSON.stringify(Object.keys(ui)))
  `], { cwd, encoding: 'utf8' })
  assert.deepEqual(describe.controls.sort(), JSON.parse(controls).sort())
  const tsc = join(libs, 'node_modules/.bin/tsc')
  execFileSync(process.execPath, ['-e', "require.resolve('@logseq/libs')"], { cwd })
  writeFileSync(join(cwd, 'legacy.ts'), `
    import '@logseq/libs'
    import type { ILSPluginUser } from '@logseq/libs/dist/LSPlugin'
    import type * as User from '@logseq/libs/dist/LSPlugin.user'
    const user: ILSPluginUser = logseq
  `)
  execFileSync(tsc, ['--noEmit', '--skipLibCheck', '--module', 'esnext', '--moduleResolution', 'bundler',
    '--target', 'es2022', 'legacy.ts'], { cwd, stdio: 'inherit' })
  for (const path of ['dist/quickjs/LSPlugin.workspace.js', 'dist/quickjs/LSPlugin.workspace', 'src/LSPlugin.workspace.ts']) {
    assert.throws(() => execFileSync(process.execPath, ['-e', `require.resolve('@logseq/libs/` + path + `')`],
      { cwd, stdio: 'pipe' }), /ERR_PACKAGE_PATH_NOT_EXPORTED/)
  }
  for (const code of ['USAGE', 'UNKNOWN_RECIPE', 'CREATE_FAILED'])
    assert.ok(describe.diagnostics.includes(code))
  assert.throws(() => cli('new', 'unknown', 'one'), /UNKNOWN_RECIPE/)
  assert.throws(() => cli('bad-command'), /USAGE/)
  const guide = readFileSync(join(libs, 'README.quickjs.md'), 'utf8')
  const capability = guide.match(/type QuickjsCapability =\s+([^\n]+)/)[1]
  writeFileSync(join(cwd, 'async.ts'), `
    import type { Operation, OperationMap, RequiredGrants } from '@logseq/libs/quickjs/operations'
    const read: OperationMap['Workspace.snapshot'] = () => Promise.resolve({tabs: []})
    const query: RequiredGrants['DB.watchQuery'] = ['graph-read', 'db-query']
    // @ts-expect-error The linked registry is private.
    const internal: Operation = 'Workspace.registerPane'
    import type { QuickjsCapability } from '@logseq/libs/quickjs'
    type Documented = ${capability}
    type Matches<T extends never> = T
    type Check = Matches<Exclude<QuickjsCapability, Documented> | Exclude<Documented, QuickjsCapability>>
    import { logseq, SEMANTIC_COLORS, ui } from '@logseq/libs/quickjs'
    import type { SemanticColor, UiColor } from '@logseq/libs/quickjs'
    const semanticSample: SemanticColor = SEMANTIC_COLORS[0]
    const hexSample: UiColor = '#112233'
    const transparentSample: UiColor = 'transparent'
    // @ts-expect-error Typoed semantic color tokens are rejected at compile time.
    const badSemantic: SemanticColor = 'muted-fg'
    // @ts-expect-error Arbitrary non-hex strings are rejected at compile time.
    const badUiColor: UiColor = 'text-primary'
    const colored = ui.column({ background: 'popover', borderColor: semanticSample }, [
      ui.text({ content: 'ok', color: 'popover-foreground' }),
      ui.circle({ diameter: 12, fill: hexSample, stroke: transparentSample }),
      ui.math({ tex: 'x', color: 'info' }),
      ui.richText([
        { kind: 'text', text: logseq.state('live'), background: logseq.state<UiColor>('muted'),
          strikethrough: logseq.state(false), bold: logseq.state(true) },
        { kind: 'link', text: 'Open', target: { kind: 'page', name: logseq.state('Home') } },
        { kind: 'image', url: logseq.state('asset:logo'), width: logseq.state(24) },
      ]),
    ])
    // @ts-expect-error Invalid text color is rejected at compile time.
    const badText = ui.text({ content: 'no', color: 'surface-elevated' })
    void [badSemantic, badUiColor, colored, badText]
    const view = async () => ui.text('Ready')
    void logseq.ready(async () => {
      await logseq.Workspace.registerSidebar('notes', view)
      await logseq.UI.pane({ key: 'notes', title: 'Notes' }, view)
      await logseq.UI.paneFactory({ key: 'review', title: 'Review' }, () => view)
    })
  `)
  execFileSync(tsc, ['--noEmit', '--strict', '--lib', 'es2022', '--module', 'esnext',
    '--moduleResolution', 'bundler', '--target', 'es2022', 'async.ts'], { cwd, stdio: 'inherit' })
  for (const target of [...Object.keys(describe.recipes), 'guide']) {
    const recipe = target === 'guide' ? 'counter' : target
    cli('new', recipe, target)
    assert.throws(() => cli('new', recipe, target), /CREATE_FAILED/)
    assert.throws(() => cli('check', target, '--built'), /INVALID_BUNDLE/)
    const dir = join(cwd, target)
    const manifest = join(dir, 'manifest.json')
    if (target === 'guide') {
      const guide = readFileSync(join(installed, 'README.quickjs.md'), 'utf8')
      const example = guide.split('## Workspace panes')[1].split('```ts')[1].split('```')[0]
      writeFileSync(join(dir, 'index.ts'), example)
    }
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
      let surfaces = [], n = 0, keys = new Set()
      await run({
        getPluginInfo: async () => ({ id: 'demo', runtime: 'quickjs', grantedCapabilities: ['editor_command'] }),
        subscribeEvent: async () => {},
        workspace: async () => ({ tabs: [] }),
        queryWindow: async () => ({ revision: 1, order: [], rows: [], removed: [], reset: true }),
        allocateCallback: async () => ({ slot: ++n }),
        registerSurface: async ({kind, agentOpen, key}) => {
          if (keys.has(key)) throw new Error('Duplicate surface key ' + key)
          keys.add(key)
          if (agentOpen) throw new Error('Starter unexpectedly enables navigation')
          surfaces.push(kind)
        },
        setUiTree: async () => {},
        registerWorkspaceProvider: async kind => { surfaces.push(kind) }
      })
      process.stdout.write(JSON.stringify(surfaces))
    `], { cwd, encoding: 'utf8' })
    const expected = { counter: ['pane'], 'independent-panes': ['pane'],
      'workspace-controls': ['workspace.tab', 'flashcards.answer.footer'] }
    assert.deepEqual(JSON.parse(result), expected[recipe] ?? [recipe])
    const valid = JSON.parse(readFileSync(manifest, 'utf8'))
    writeFileSync(manifest, JSON.stringify({ ...valid, minHostVerison: '2.0.4' }))
    assert.throws(() => cli('check', target, '--built'), /minHostVerison/)
    writeFileSync(manifest, JSON.stringify({ ...valid, minHostVersion: 'next' }))
    assert.throws(() => cli('check', target), /INVALID_VERSION/)
    writeFileSync(manifest, JSON.stringify({ ...valid, capabilities: ['editor-command', 'graph-read'] }))
    assert.throws(() => cli('check', target), /EXTRA_GRANTS/)
    writeFileSync(manifest, JSON.stringify(valid))
    writeFileSync(join(dir, 'main.mjs'), "throw Error('never execute'); /* export {run} */ export {}")
    assert.throws(() => cli('check', target, '--built'), /must export run/)
    if (target === 'guide') {
      for (const source of [
        "export async function run() { await import('./extra.mjs'); return [] }",
        "export const run = () => () => import('./extra.mjs')",
        "export { run } from './extra.mjs'",
        'export const run = 1',
        'const entry = {}; export {entry as run}',
        'export class run {}',
      ]) {
        writeFileSync(join(dir, 'main.mjs'), source)
        assert.throws(() => cli('check', target, '--built'), /INVALID_BUNDLE/, source)
      }
      for (const source of [
        'export const {run} = {run: async () => []}',
        'export const [{start: run}] = [{start: () => []}]',
        'const start = () => []; export {start as "run"}',
        "throw Error('never execute'); export function run() { return [] }",
      ]) {
        writeFileSync(join(dir, 'main.mjs'), source)
        cli('check', target, '--built')
      }
    }
    if (target === 'guide') {
      writeFileSync(join(dir, 'tsconfig.json'), JSON.stringify({
        logseq: { operations: ['Workspace.addSidebarWidget', 'DB.watchQuery'] },
      }))
      assert.throws(() => cli('check', target), /MISSING_GRANT/)
    }
    const invalid = { ...valid, capabilities: [] }
    writeFileSync(manifest, JSON.stringify(invalid))
    assert.throws(() => cli('check', target), /MISSING_UI_GRANT/)
  }
})
