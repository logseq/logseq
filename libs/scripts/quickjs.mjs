#!/usr/bin/env node
import { readFileSync, mkdirSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { parse } from 'acorn'

const recipes = {
  'independent-panes': { source: 'independent-panes', entry: 'UI.paneFactory', effect: 'add pane with per-opening state' },
  'workspace-controls': { source: 'workspace-controls', entry: ['Workspace.registerTabBadge', 'Flashcards.registerAnswerFooter'], effect: 'label tabs and reorder review buttons' },
  counter: { source: 'counter', entry: 'UI.pane', effect: 'add pane' },
  sidebar: { source: 'search-results', entry: 'Workspace.registerSidebar', effect: 'replace sidebar' },
  layout: { source: 'layout', entry: 'Workspace.registerLayout', effect: 'replace layout' },
}
const contract = {
  version: 1, runtime: 'quickjs', module: '@logseq/libs/quickjs',
  recipes, capabilities: ['editor-command'],
  availability: 'logseq.baseInfo.workspace',
  controls: [
    'actionCard', 'shortcutDock', 'tabList', 'sidebar', 'text', 'button', 'searchField',
    'input', 'checkbox', 'link', 'column', 'row', 'grid', 'circle', 'slider', 'overlay',
    'align', 'hoverable', 'scroll', 'divider', 'spacer', 'progress', 'canvas', 'positioned',
    'path', 'image', 'media', 'math', 'richText', 'dropTarget', 'dragSource', 'block',
  ],
  diagnostics: ['INVALID_MANIFEST', 'INVALID_ID', 'INVALID_VERSION', 'INVALID_ENTRY',
    'INVALID_SOURCE', 'WRONG_SDK', 'MISSING_UI_GRANT', 'EXTRA_GRANTS', 'INVALID_BUNDLE'],

}
const [command, target, id] = process.argv.slice(2)
const write = (file, content) => writeFileSync(file, content, { flag: 'wx' })
function fail(code, message) {
  process.stderr.write(JSON.stringify({ code, message }) + '\n')
  process.exit(1)
}
function checkId(value) {
  if (typeof value !== 'string' || value.length > 128 || !/^[a-z0-9](?:[a-z0-9_.-]*[a-z0-9])?$/.test(value))
    fail('INVALID_ID', 'Use a lowercase plugin ID such as reading-list.')
}
function checkBundle(bundle) {
  let body
  try {
    body = parse(bundle.toString('utf8'), { sourceType: 'module', ecmaVersion: 2022 }).body
  } catch (error) {
    fail('INVALID_BUNDLE', 'main.mjs: ' + error.message)
  }
  if (body.some(node => node.type === 'ImportDeclaration' || node.source))
    fail('INVALID_BUNDLE', 'Bundle all dependencies into main.mjs.')
  const hasRun = body.some(node => node.type === 'ExportNamedDeclaration' && (
    node.specifiers.some(spec => spec.exported.name === 'run') ||
    node.declaration?.id?.name === 'run' ||
    node.declaration?.declarations?.some(item => item.id.name === 'run')
  ))
  if (!hasRun)
    fail('INVALID_BUNDLE', "main.mjs must export run. Add export { activate as run } from '@logseq/libs/quickjs' to index.ts and rebuild.")
}
if (command === 'describe') {
  process.stdout.write(JSON.stringify(contract, null, 2) + '\n')
} else if (command === 'new') {
  if (!Object.hasOwn(recipes, target)) fail('UNKNOWN_RECIPE', 'Choose one of ' + Object.keys(recipes).join(', '))
  checkId(id)
  const recipe = recipes[target]
  const source = readFileSync(new URL(`../examples/${recipe.source}/index.ts`, import.meta.url), 'utf8')
  try { mkdirSync(id) }
  catch { fail('CREATE_FAILED', 'Choose an unused directory name in a writable location.') }
  write(join(id, 'index.ts'), source + "\nexport { activate as run } from '@logseq/libs/quickjs'\n")
  write(join(id, 'manifest.json'), JSON.stringify({
    id, name: id, version: '0.1.0', main: 'main.mjs', capabilities: contract.capabilities,
  }, null, 2) + '\n')
  write(join(id, 'tsconfig.json'), JSON.stringify({ compilerOptions: {
    strict: true, noEmit: true, moduleResolution: 'bundler', module: 'ESNext',
    target: 'ES2022', lib: ['ES2022'], types: [],
  }, include: ['index.ts'] }, null, 2) + '\n')
} else if (command === 'check') {
  // Only inspect files. In particular, never import or evaluate the plugin.
  const dir = target ?? '.'
  let manifest
  try { manifest = JSON.parse(readFileSync(join(dir, 'manifest.json'), 'utf8')) }
  catch { fail('INVALID_MANIFEST', 'Add a valid JSON manifest.json to the plugin directory.') }
  checkId(manifest?.id)
  const fields = ['id', 'name', 'version', 'main', 'capabilities', 'minHostVersion', 'description', 'author']
  for (const key of Object.keys(manifest)) {
    if (!fields.includes(key))
      fail('INVALID_MANIFEST', 'Unsupported starter field in manifest.json: ' + key + '. Allowed fields: ' + fields.join(', '))
    if (['description', 'author'].includes(key) && typeof manifest[key] !== 'string')
      fail('INVALID_MANIFEST', 'Expected a string in manifest.json for ' + key + '.')
  }
  if (typeof manifest.name !== 'string' || !manifest.name.trim())
    fail('INVALID_MANIFEST', 'Set a nonempty name in manifest.json.')
  if (typeof manifest.version !== 'string' || !/^[a-z0-9.-]{1,64}$/.test(manifest.version) ||
      (manifest.minHostVersion !== undefined && (typeof manifest.minHostVersion !== 'string' ||
       !/^\d{1,9}\.\d{1,9}(?:\.\d{1,9})?$/.test(manifest.minHostVersion))))
    fail('INVALID_VERSION', 'Use a version such as 0.1.0 and a numeric minHostVersion such as 2.0.4.')
  if (manifest.main !== 'main.mjs') fail('INVALID_ENTRY', 'Set main to main.mjs for this starter.')
  let source
  try { source = readFileSync(join(dir, 'index.ts'), 'utf8') }
  catch { fail('INVALID_SOURCE', 'Run check on the starter directory containing index.ts.') }
  if (!source.includes(contract.module)) fail('WRONG_SDK', 'Import from @logseq/libs/quickjs.')
  if (!Array.isArray(manifest.capabilities) || !manifest.capabilities.includes('editor-command'))
    fail('MISSING_UI_GRANT', 'Workspace contributions require editor-command. Review the manifest before applying.')
  const extra = manifest.capabilities.filter(name => !contract.capabilities.includes(name))
  if (extra.length || manifest.capabilities.length !== 1)
    fail('EXTRA_GRANTS', 'Keep only editor-command in this UI starter. Remove duplicate or unused grants.')
  if (id === '--built') {
    let bundle
    try { bundle = readFileSync(join(dir, manifest.main)) }
    catch { fail('INVALID_BUNDLE', 'Bundle index.ts into main.mjs before preview.') }
    if (!bundle.length || bundle.length > 256 * 1024)
      fail('INVALID_BUNDLE', 'Provide one nonempty ES module of at most 256 KiB.')
    checkBundle(bundle)
  } else if (id) fail('USAGE', 'Use check DIRECTORY [--built].')
  process.stdout.write(JSON.stringify({ id: manifest.id, runtime: contract.runtime, capabilities: manifest.capabilities }) + '\n')
} else {
  fail('USAGE', 'logseq-plugin describe | new <recipe> <id> | check [directory] [--built]')
}
