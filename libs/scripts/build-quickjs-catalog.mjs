import { ts, Project } from 'ts-morph'
import { writeFileSync } from 'node:fs'
import { resolve } from 'node:path'

// Compile only SDK declarations. No plugin code is loaded during discovery.
const dir = resolve(import.meta.dirname, '../dist/quickjs')
const entry = resolve(dir, 'LSPlugin.quickjs.d.ts')
const project = new Project({ compilerOptions: {
  strict: true, target: ts.ScriptTarget.ES2022, moduleResolution: ts.ModuleResolutionKind.Bundler,
  module: ts.ModuleKind.ESNext, types: [], lib: ['lib.es2022.d.ts'],
} })
const file = project.addSourceFileAtPath(entry).compilerNode
const checker = project.getTypeChecker().compilerObject
const api = checker.getExportsOfModule(checker.getSymbolAtLocation(file)).find(s => s.name === 'logseq')
const signatures = new Map()
function collect(object, prefix = '') {
  for (const field of object.getProperties()) {
    const name = prefix + field.name
    if (name === 'baseInfo') continue
    const type = checker.getTypeOfSymbolAtLocation(field, file)
    const calls = type.getCallSignatures()
    if (!calls.length && !prefix) collect(type, name + '.')
    else if (calls.length) signatures.set(name, calls.map(call =>
      checker.signatureToString(call, file, ts.TypeFormatFlags.NoTruncation)).join(' | '))
    else throw Error('Unclassified public field ' + name)
  }
}
collect(checker.getTypeOfSymbolAtLocation(api, file))

const operations = {}
const ui = ['editor-command']
const read = ['graph-read']
const write = ['editor-command', 'graph-write']
const query = ['graph-read', 'db-query']
function group(area, names, grants, lifetime, effect, options = {}) {
  for (const local of names.split(' ')) {
    const name = area ? area + '.' + local : local
    const signature = signatures.get(name)
    if (!signature || operations[name]) throw Error('Invalid or repeated catalog entry ' + name)
    const display = name === 'provideModel' ? signature.replace(/: Readonly<.*>$/, ': typeof logseq') : signature
    operations[name] = { signature: display, grants, lifetime, effect, ...options }
  }
}
group('', 'effect', [], 'local', 'Release a synchronous resource at plugin unload')
group('', 'ready', [], 'activation', 'Start the package once')
group('', 'state', [], 'local', 'Create a reactive value')
group('', 'provideModel', [], 'package', 'Publish handlers for external calls')
group('', 'useSettingsSchema', [], 'activation', 'Declare plugin settings')
group('Settings', 'all get', [], 'invocation', 'Read plugin settings')
group('Settings', 'set', [], 'invocation', 'Change a plugin setting')
group('App', 'getHostInfo', [], 'invocation', 'Read application metadata')
group('App', 'navigateBack navigateForward', [], 'invocation', 'Navigate history')
group('App', 'navigate', [], 'invocation', 'Navigate to a destination', { conditional: 'Page names and journals require editor-command and graph-write.' })
group('App', 'onGraphChanged onSettingsChanged onThemeModeChanged', [], 'package', 'Listen to host changes')
group('App', 'onLinkHover', read, 'package', 'Listen for link hover')
group('App', 'registerToolbarItem registerShortcut registerCommandPalette', ui, 'activation', 'Add a host action')
group('Commands', 'registerEditorCommand', ui, 'activation', 'Add an editor command')
group('Editor', 'registerBlockContextMenuItem', ui, 'activation', 'Add a block menu action')
group('Editor', 'onMacroRenderer', [], 'package', 'Listen for declared macro renders')
group('Editor', 'setBulletThreading', ui, 'invocation', 'Configure bullet threading')
group('Editor', 'checkEditing getEditingBlockContent', ['editor-read'], 'invocation', 'Read the editing context')
group('Editor', 'getCurrentPageBlocksTree getSelectedBlocks getCurrentPage getCurrentBlock', ['editor-read', ...read], 'invocation', 'Read the current document or selection')
group('Editor', 'getAllTags getAllProperties getTagsByName getTag getTagObjects getProperty getBlockProperty getPageProperties getTodayPage getAllPages getPageBlocksTree getBlockChildren getPreviousSiblingBlock getNextSiblingBlock getBlock getPage getBlockProperties getPageLinkedReferences', read, 'invocation', 'Read graph data')
group('Editor', 'createTag upsertProperty removeProperty addBlockTag removeBlockTag addTagProperty removeTagProperty addTagExtends removeTagExtends setPropertyNodeTags addPropertyValueChoices', [...write, ...read], 'command', 'Update graph schema or tags')
group('Editor', 'insertBatchBlock prependBlockInPage appendBlockInPage patchBlockProperties setBlockProperties createBlock removeBlock moveBlock createPage renamePage deletePage insertBlock updateBlock upsertBlockProperty removeBlockProperty', write, 'command', 'Modify graph data')
group('App', 'onInterval', ['local-services'], 'invocation', 'Schedule a local service refresh')
group('services', 'provide', ['local-services'], 'activation', 'Publish versioned methods for this activation')
group('services', 'resolve', ['local-services'], 'invocation', 'Bind a versioned service with approval checked per method call')
group('Process', 'exec spawn', ['local-services'], 'invocation', 'Run an approved local command')
group('Terminal', 'open', ['local-services'], 'invocation', 'Open an approved command in a desktop terminal')
group('Network', 'connectWebSocket', ['local-services'], 'invocation', 'Open an approved loopback socket')
group('Network', 'fetch fetchStream', ['network'], 'invocation', 'Request data from an approved domain', { conditional: 'Declare matching domains in the manifest.' })
group('DB', 'q datascriptQuery querySimple', query, 'invocation', 'Execute a bounded graph query')
group('DB', 'onChanged onBlockChanged', query, 'subscription', 'Observe transaction projections')
group('DB', 'watchQuery', query, 'subscription', 'Observe ordered row changes', { limit: '128 rows, 16 windows per package' })
group('Workspace', 'snapshot', ui, 'invocation', 'Read live tabs and panes', { conditional: 'Titles require editor-read and graph-read.' })
group('Workspace', 'onChanged', ui, 'subscription', 'Read and follow live tabs and panes', { conditional: 'Titles require editor-read and graph-read.' })
group('Workspace', 'activateTab closeTab newTab moveTab focusPane closePane split', ui, 'invocation', 'Request a workspace change with a live ID')
group('Workspace', 'openPane', ui, 'invocation', 'Open or focus a pane registered by this plugin')
group('Workspace', 'addSidebarWidget', ui, 'activation', 'Add a widget alongside other plugins')
group('Workspace', 'registerSidebar', ui, 'activation', 'Replace sidebar content', { example: 'sidebar' })
group('Workspace', 'registerLayout', ui, 'activation', 'Replace layout policy', { limit: '5 ms per synchronous callback', example: 'layout' })
group('Workspace', 'registerTabBadge', ui, 'activation', 'Supply a tab badge', { limit: '5 ms per synchronous callback', example: 'workspace-controls' })
group('Flashcards', 'registerAnswerFooter', ui, 'activation', 'Arrange host-owned rating controls', { limit: '5 ms per synchronous callback', example: 'workspace-controls' })
group('Flashcards', 'addReviewWidget', ui, 'activation', 'Add content after a review card')
group('UI', 'writeClipboardText showMsg showContextMenu setTree setPopupVisible setPopupAnchor exportSurfacePng exportSurfaceSvg', ui, 'invocation', 'Update or export native UI')
group('UI', 'onKey', [], 'package', 'Receive keyboard events')
group('UI', 'registerLayout', ui, 'activation', 'Place measured children of a plugin column')
group('UI', 'pane', ui, 'activation', 'Add a shared pane', { example: 'counter', limit: '1024 actions' })
group('UI', 'paneFactory', ui, 'opening', 'Add a pane with private state', { example: 'independent-panes', limit: '1024 actions' })
group('UI', 'popup', ui, 'activation', 'Add a toolbar popup')
const controls = [...signatures.keys()].filter(name => name.startsWith('ui.')).map(name => name.slice(3))
group('ui', controls.join(' '), [], 'local', 'Build a native view node')
for (const name of signatures.keys()) if (!operations[name]) throw Error('Missing SDK operation ' + name)
const linkedOnly = ['Workspace.registerPane']
const output = (name, contents) => writeFileSync(resolve(dir, name), contents + '\n')
output('operations.json', JSON.stringify({ operations, controls, linkedOnly }, null, 2))
const lines = Object.entries(operations)
output('operations.d.ts', [
  "import type { logseq } from './LSPlugin.quickjs'",
  'export interface OperationMap {',
  ...lines.map(([key]) => '  "' + key + '": (typeof logseq)' + key.split('.').map(k => '["' + k + '"]').join('')),
  '}',
  'export type Operation = keyof OperationMap',
  'export interface RequiredGrants {',
  ...lines.map(([key, op]) => '  "' + key + '": readonly ' + JSON.stringify(op.grants)),
  '}',
].join('\n'))
output('operations.md', ['# Installed plugin operations', ...lines.flatMap(([key, op]) => [
  '', '## ' + key, '', op.effect + '.', '', '    ' + key + op.signature, '',
  'Lifetime — ' + op.lifetime, '', 'Required grants — ' + (op.grants.join(', ') || 'none'),
  ...(op.conditional ? ['', op.conditional] : []), ...(op.limit ? ['', op.limit] : []),
  ...(op.example ? ['', 'Example — logseq-plugin new ' + op.example + ' my-plugin'] : []),
])].join('\n'))
