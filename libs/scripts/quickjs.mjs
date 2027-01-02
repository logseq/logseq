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
  diagnostics: ['INVALID_MANIFEST', 'INVALID_ID', 'INVALID_VERSION', 'INVALID_ENTRY',
    'INVALID_SOURCE', 'WRONG_SDK', 'MISSING_UI_GRANT', 'EXTRA_GRANTS', 'INVALID_BUNDLE',
    'UNKNOWN_RECIPE', 'CREATE_FAILED', 'USAGE', 'UNKNOWN_OPERATION', 'MISSING_GRANT'],

}
const [command, target, id] = process.argv.slice(2)
function catalog() {
  return JSON.parse(readFileSync(new URL('../dist/quickjs/operations.json', import.meta.url), 'utf8'))
}
function grants(operations, names) {
  return [...new Set(names.flatMap(name => {
    if (!Object.hasOwn(operations, name)) fail('UNKNOWN_OPERATION', 'Unknown installed SDK operation ' + name)
    return operations[name].grants
  }))]
}
const write = (file, content) => writeFileSync(file, content, { flag: 'wx' })
function fail(code, message) {
  process.stderr.write(JSON.stringify({ code, message }) + '\n')
  process.exit(1)
}
function checkId(value) {
  if (typeof value !== 'string' || value.length > 128 || !/^[a-z0-9](?:[a-z0-9_.-]*[a-z0-9])?$/.test(value))
    fail('INVALID_ID', 'Use a lowercase plugin ID such as reading-list.')
}
// Inspect the entire module without evaluating a plugin in the CLI process.
function checkImports(body) {
  const stack = [...body]
  while (stack.length) {
    const node = stack.pop()
    if (node.type === 'ImportDeclaration' || node.type === 'ImportExpression' ||
        (node.type.startsWith('Export') && node.source))
      fail('INVALID_BUNDLE', 'Bundle all dependencies into main.mjs.')
    for (const child of Object.values(node)) {
      if (Array.isArray(child)) {
        for (const item of child) if (item?.type) stack.push(item)
      } else if (child?.type) stack.push(child)
    }
  }
}

function* bindingNames(pattern) {
  switch (pattern.type) {
    case 'Identifier': yield pattern.name; break
    case 'RestElement': yield* bindingNames(pattern.argument); break
    case 'AssignmentPattern': yield* bindingNames(pattern.left); break
    case 'ObjectPattern':
      for (const prop of pattern.properties) yield* bindingNames(prop.value ?? prop)
      break
    case 'ArrayPattern':
      for (const item of pattern.elements) if (item) yield* bindingNames(item)
  }
}

function checkBundle(bundle) {
  let body
  try {
    body = parse(bundle.toString('utf8'), { sourceType: 'module', ecmaVersion: 2022 }).body
  } catch (error) {
    fail('INVALID_BUNDLE', 'main.mjs: ' + error.message)
  }
  checkImports(body)
  let entry
  const constants = new Map()
  for (const node of body) {
    const exported = node.type === 'ExportNamedDeclaration'
    if (exported) {
      for (const spec of node.specifiers)
        if ((spec.exported.name ?? spec.exported.value) === 'run') entry = spec.local.name
    }
    const declaration = exported ? node.declaration : node
    if (declaration?.type === 'VariableDeclaration') {
      for (const {id, init} of declaration.declarations) {
        if (exported && [...bindingNames(id)].includes('run')) entry = 'run'
        if (id.type === 'Identifier' && declaration.kind === 'const') constants.set(id.name, init)
      }
    } else if (exported && declaration?.id?.name === 'run') entry = 'run'
    if (exported && declaration?.type === 'ClassDeclaration' && declaration.id.name === 'run')
      fail('INVALID_BUNDLE', 'main.mjs must export a callable run function.')
  }
  if (!entry)
    fail('INVALID_BUNDLE', "main.mjs must export run. Add export { activate as run } from '@logseq/libs/quickjs' to index.ts and rebuild.")
  // Follow immutable aliases only. Computed and reassignable bindings are
  // checked by the native host at activation.
  while (constants.has(entry)) {
    const value = constants.get(entry)
    constants.delete(entry)
    if (['Literal', 'TemplateLiteral', 'ObjectExpression', 'ArrayExpression', 'ClassExpression'].includes(value.type))
      fail('INVALID_BUNDLE', 'main.mjs must export a callable run function.')
    if (value.type !== 'Identifier') break
    entry = value.name
  }
}
if (command === 'describe') {
  const schema = catalog()
  if (target && !Object.hasOwn(schema.operations, target))
    fail('UNKNOWN_OPERATION', 'Unknown installed SDK operation ' + target)
  for (const recipe of Object.values(recipes))
    recipe.capabilities = grants(schema.operations, [recipe.entry].flat())
  const result = target ? schema.operations[target] : { ...contract, ...schema }
  process.stdout.write(JSON.stringify(result, null, 2) + '\n')
} else if (command === 'permissions') {
  if (!target) fail('USAGE', 'Use permissions OPERATION [OPERATION ...].')
  const capabilities = grants(catalog().operations, process.argv.slice(3))
  process.stdout.write(JSON.stringify({ capabilities }) + '\n')
} else if (command === 'new') {
  if (!Object.hasOwn(recipes, target)) fail('UNKNOWN_RECIPE', 'Choose one of ' + Object.keys(recipes).join(', '))
  checkId(id)
  const recipe = recipes[target]
  const source = readFileSync(new URL(`../examples/${recipe.source}/index.ts`, import.meta.url), 'utf8')
  try { mkdirSync(id) }
  catch { fail('CREATE_FAILED', 'Choose an unused directory name in a writable location.') }
  write(join(id, 'index.ts'), source + "\nexport { activate as run } from '@logseq/libs/quickjs'\n")
  write(join(id, 'manifest.json'), JSON.stringify({
    id, name: id, version: '0.1.0', main: 'main.mjs', capabilities: grants(catalog().operations, [recipe.entry].flat()),
  }, null, 2) + '\n')
  write(join(id, 'tsconfig.json'), JSON.stringify({ logseq: { operations: [recipe.entry].flat() }, compilerOptions: {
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
  const fields = ['id', 'name', 'version', 'main', 'capabilities', 'minHostVersion', 'description', 'author', 'localServices']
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
  // Starter operations are explicit. Never guess grants from imports, comments or aliases.
  let uses
  try { uses = JSON.parse(readFileSync(join(dir, 'tsconfig.json'), 'utf8')).logseq?.operations }
  catch (error) {
    if (error.code !== 'ENOENT') fail('INVALID_SOURCE', 'Expected a valid starter tsconfig.json.')
  }
  if (uses !== undefined && (!Array.isArray(uses) || !uses.length || uses.some(name => typeof name !== 'string')))
    fail('INVALID_SOURCE', 'Expected an array of SDK operation names in logseq.operations.')
  const requested = uses ? grants(catalog().operations, uses) : contract.capabilities
  if (!Array.isArray(manifest.capabilities) ||
      (requested.includes('editor-command') && !manifest.capabilities.includes('editor-command')))
    fail('MISSING_UI_GRANT', 'Workspace contributions require editor-command. Review the manifest before applying.')
  const missing = requested.filter(name => !manifest.capabilities.includes(name))
  if (missing.length) fail('MISSING_GRANT', 'Review required capabilities ' + missing.join(', '))
  if (manifest.capabilities.length !== requested.length || manifest.capabilities.some(name => !requested.includes(name)))
    fail('EXTRA_GRANTS', 'Remove duplicate or unused starter grants.')
  if (requested.includes('local-services')) {
    const services = manifest.localServices
    const { commands = [], sockets = [], imports = [], exports = [] } = services ?? {}
    if (!services || Object.keys(services).some(key => !['commands', 'sockets', 'imports', 'exports'].includes(key)) ||
        !Array.isArray(commands) || !Array.isArray(sockets) || !Array.isArray(imports) || !Array.isArray(exports) ||
        commands.length + sockets.length + imports.length + exports.length === 0 ||
        commands.length > 32 || sockets.length > 32 || imports.length > 32 || exports.length > 32 ||
        ![...imports, ...exports].every(name => {
          if (typeof name !== 'string') return false
          const parts = name.split('/')
          return parts.length === 4 && /^[1-9][0-9]{0,4}$/.test(parts[2]) && Number(parts[2]) <= 65535 &&
            /^[A-Za-z0-9_.-]{1,128}$/.test(parts[0]) &&
            [parts[1], parts[3]].every(part => /^[A-Za-z0-9_-]{1,64}$/.test(part))
        }) ||
        !exports.every(name => name.startsWith(manifest.id + '/')) ||
        !commands.every(name => typeof name === 'string' && /^[A-Za-z0-9_-]{1,64}$/.test(name)) ||
        !sockets.every(url => typeof url === 'string' && url.length <= 1024 &&
          /^ws:\/\/127\.0\.0\.1:[1-9]\d{0,4}\/[A-Za-z0-9_.\/-]*$/.test(url) && Number(url.split(':')[2].split('/')[0]) <= 65535))
      fail('INVALID_MANIFEST', 'Declare named commands, versioned imports, exports or exact loopback socket URLs in localServices.')
  } else if (manifest.localServices !== undefined) fail('INVALID_MANIFEST', 'Remove unused localServices.')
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
  fail('USAGE', 'logseq-plugin describe [operation] | permissions operation... | new <recipe> <id> | check [directory] [--built]')
}
