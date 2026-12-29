import { execFileSync } from 'node:child_process'
import { readdirSync } from 'node:fs'
import { basename, dirname, join, sep } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = dirname(fileURLToPath(import.meta.url))
const sources = readdirSync(root, { recursive: true }).filter(file => /\.mli?$/.test(file))

// Check plugin ownership in tests and platform-specific code as well as UI libraries.
const owners = new Map()
for (const file of sources) {
  const name = basename(file).split('.')[0]
  const module = name[0].toUpperCase() + name.slice(1)
  const plugin = file.split(sep)[0]
  if (!owners.has(module)) owners.set(module, new Set())
  owners.get(module).add(plugin)
}
const graph = execFileSync('ocamldep', ['-modules', ...sources], { cwd: root, encoding: 'utf8' })
for (const line of graph.trim().split(/\r?\n/)) {
  const [file, imports] = line.split(':')
  const plugin = file.split(sep)[0]
  for (const dependency of imports.trim().split(/\s+/)) {
    const plugins = owners.get(dependency)
    if (plugins && !plugins.has(plugin)) throw new Error(`${file} imports ${dependency} from ${[...plugins]}`)
  }
}

const output = join(root, '../deps/ui/_build/default/test/ui_test/test')
const suites = ['layout', 'sidebar', 'flashcards', 'chats', 'terminal']
const tests = suites.map(name => join(output, '../core_plugins', name, 'test', name + '_test.js'))
tests.push(join(output, 'test_drive_sidebar.js'))
execFileSync(process.execPath, ['--test', ...tests], { stdio: 'inherit' })
