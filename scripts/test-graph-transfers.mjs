// Run with node --test scripts/test-graph-transfers.mjs against scripts/serve-static.mjs 3002.
import samples from '../test/fixtures/unicode.json' with { type: 'json' }
import { strict as assert } from 'node:assert'
import { mkdtemp, mkdir, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { after, before, test } from 'node:test'
import { chromium, expect } from '@playwright/test'
import JSZip from 'jszip'

const title = `Review ${samples.chinese_grin}`
const parent = `Parent${samples.han_grin}`
const child = `Child${samples.accent_grin}`
const assets = {
  'flat.bin': [0, 128, 255], 'a/x.txt': [1], 'b/x.txt': [2],
  [`b/${samples.han_plus_grin}.txt`]: [3],
  [`a/${samples.mixed}.txt`]: [4]
}
let browser, dir

before(async () => {
  dir = await mkdtemp(join(tmpdir(), 'graph-transfers-'))
  browser = await chromium.launch()
})
after(async () => {
  await browser?.close()
  if (dir) await rm(dir, { recursive: true, force: true })
})

async function ready(page, name) {
  await page.locator('.cp__graphs-selector .item').filter({ hasText: name }).first().waitFor({ timeout: 45000 })
  await expect.poll(() => page.evaluate(async () =>
    (await window.logseq.api.get_current_graph(null, null, null, null))?.name
  )).toBe('logseq_db_' + name)
}

async function open(t) {
  const page = await browser.newPage()
  page.setDefaultTimeout(12000)
  t.after(() => page.close())
  await page.addInitScript(() => {
    localStorage.setItem('preferred-language', JSON.stringify('en'))
    localStorage.setItem('developer-mode', JSON.stringify('true'))
  })
  await page.goto('http://localhost:3002/?rtc-test=true')
  await ready(page, 'Demo')
  return page
}

async function menu(page, label) {
  await page.keyboard.press('Escape')
  await page.keyboard.press('Escape')
  await page.locator('.toolbar-dots-btn').click()
  await page.getByRole('menuitem').filter({ hasText: label }).first().click()
}

async function download(page, label, filename) {
  const pending = page.waitForEvent('download')
  await page.locator('.export').getByText(label, { exact: true }).click()
  const path = join(dir, filename)
  await (await pending).saveAs(path)
  return path
}

async function submit(page, type, path, graph) {
  await menu(page, 'Import')
  const pending = page.waitForEvent('filechooser')
  await page.locator('#import-' + type).click()
  await (await pending).setFiles(path)
  if (type === 'file-graph') await page.getByRole('button', { name: 'Confirm', exact: true }).click()
  await page.locator('.form-input').fill(graph)
  await page.getByRole('button', { name: 'Submit', exact: true }).click()
}

async function restore(page, type, path) {
  await submit(page, type, path, 'Restored')
  await ready(page, 'Restored')
  await page.reload()
  await ready(page, 'Restored')
}

async function seed(page) {
  return page.evaluate(async ({ title, parent, child }) => {
    const api = window.logseq.api
    await api.create_page(title, {}, {}, null)
    const a = await api.insert_block(title, parent, {}, null)
    const b = await api.insert_block(a.uuid, child, { sibling: false }, null)
    return [a.uuid, b.uuid]
  }, { title, parent, child })
}

async function tree(page) {
  const [a] = await page.evaluate(name => window.logseq.api.get_page_blocks_tree(name, null, null, null), title)
  assert.equal(a.title, parent)
  assert.equal(a.children.length, 1)
  assert.equal(a.children[0].title, child)
  return [a.uuid, a.children[0].uuid]
}

for (const [type, label, filename] of [
  ['sqlite-db', 'Export SQLite DB', 'db.sqlite'],
  ['db-edn', 'Export EDN file', 'graph.edn'],
  ['debug-transit', 'Export debug transit file', 'graph.transit'],
  ['sqlite-zip', 'Export both SQLite DB and assets', 'graph.zip']
]) {
  test(type + ' preserves block identities and hierarchy after reopening', async t => {
    const page = await open(t)
    const ids = await seed(page)
    if (type === 'sqlite-zip') {
      await page.evaluate(async files => {
        for (const dir of ['/Demo', '/Demo/assets', '/Demo/assets/a', '/Demo/assets/b']) {
          try { await window.pfs.mkdir(dir) } catch (e) { if (e.code !== 'EEXIST') throw e }
        }
        for (const [name, content] of Object.entries(files)) {
          await window.pfs.writeFile('/Demo/assets/' + name, new Uint8Array(content))
        }
      }, assets)
    }
    await menu(page, 'Export graph')
    const path = await download(page, label, filename)
    if (type === 'sqlite-zip') {
      const archive = await JSZip.loadAsync(await readFile(path))
      for (const [name, data] of Object.entries(assets)) {
        const entry = archive.file('assets/' + name)
        assert.ok(entry, name)
        assert.deepEqual([...await entry.async('uint8array')], data)
      }
    }
    await restore(page, type, path)
    if (type === 'debug-transit') {
      const rows = await page.evaluate(() => window.logseq.api.datascript_query(
        '[:find ?u ?t ?v ?s :where [?p :block/uuid ?u] [?p :block/title ?t] [?b :block/parent ?p] [?b :block/uuid ?v] [?b :block/title ?s]]',
        null, null, null))
      const row = rows.find(([a, , b]) => a === ids[0] && b === ids[1])
      assert.ok(row)
      assert.match(row[1], /^debug /)
      assert.match(row[3], /^debug /)
    } else {
      assert.deepEqual(await tree(page), ids)
    }
    if (type === 'sqlite-zip') {
      for (const [name, data] of Object.entries(assets)) {
        assert.deepEqual(await page.evaluate(async name =>
          [...await window.pfs.readFile('/Restored/assets/' + name)], name), data)
      }
    }
  })
}

test('standard Markdown archive imports as a file graph', async t => {
  const page = await open(t)
  await seed(page)
  await menu(page, 'Export graph')
  const archive = await JSZip.loadAsync(await readFile(await download(page,
    'Export as standard Markdown (no block properties)', 'markdown.zip')))
  const entry = Object.keys(archive.files).find(path => path.endsWith('/' + title + '.md'))
  assert.ok(entry)
  const markdown = await archive.files[entry].async('string')
  assert.equal(markdown.trim(), '- ' + parent + '\n\t- ' + child)
  const folder = join(dir, 'markdown')
  await mkdir(join(folder, 'pages'), { recursive: true })
  await writeFile(join(folder, 'pages', title + '.md'), markdown)
  await restore(page, 'file-graph', folder)
  await tree(page)
})

for (const [type, file, content, message] of [
  ['debug-transit', 'broken.transit', 'not transit', 'Import failed.'],
  ['debug-transit', 'empty.transit', '[]', 'Import failed.'],
  ['sqlite-db', 'broken.sqlite', 'not sqlite', 'Import failed.'],
  ...['', 'nil', '[]', '{}', '{} {}', '{:unrelated true}', '{:pages-and-blocks 42}',
      '{:logseq.db.sqlite.export/graph-format :datoms :datoms []}'].map((content, i) =>
    ['db-edn', 'bad-' + i + '.edn', content, 'The given EDN file is not valid EDN.']),
  ['db-edn', 'block.edn',
    '{:logseq.db.sqlite.export/export-type :block :logseq.db.sqlite.export/block {:block/title "Block"} :pages-and-blocks []}',
    "Can't import block into a non-block entity."]
]) {
  test(file + ' leaves the active graph usable and no partial database', async t => {
    const page = await open(t)
    const path = join(dir, file)
    await writeFile(path, content)
    await submit(page, type, path, 'Rejected')
    await page.getByText(message).first().waitFor()
    await ready(page, 'Demo')
    const pools = await page.evaluate(async () => Array.fromAsync((await navigator.storage.getDirectory()).keys()))
    assert.ok(!pools.some(name => name.includes('Rejected')))
    const ids = await seed(page)
    assert.deepEqual(await tree(page), ids)
  })
}

for (const paths of [
  ['first/assets/a', 'second/assets/a'],
  [`first/assets/${samples.mixed}`, `second/assets/${samples.mixed}`],
  ['assets/a', 'assets/a/b']
]) {
  test('reject conflicting destinations before creating a graph ' + paths.join(', '), async t => {
    const page = await open(t)
    const ids = await seed(page)
    await menu(page, 'Export graph')
    const db = await readFile(await download(page, 'Export SQLite DB', 'original.sqlite'))
    const archive = new JSZip()
    archive.file('db.sqlite', db)
    paths.forEach((path, i) => archive.file(path, String(i), { createFolders: false }))
    const file = join(dir, 'conflict.zip')
    await writeFile(file, await archive.generateAsync({ type: 'nodebuffer' }))
    await submit(page, 'sqlite-zip', file, 'Rejected')
    await page.getByText('Import failed.').first().waitFor()
    await ready(page, 'Demo')
    const pools = await page.evaluate(async () => Array.fromAsync((await navigator.storage.getDirectory()).keys()))
    assert.ok(!pools.some(name => name.includes('Rejected')))
    assert.deepEqual(await tree(page), ids)
  })
}

test('an hourly backup directory belongs to the graph that selected it', async t => {
  const page = await open(t)
  await page.evaluate(() => {
    window.showDirectoryPicker = async () =>
      (await navigator.storage.getDirectory()).getDirectoryHandle('backups-test', { create: true })
    const interval = window.setInterval
    window.setInterval = (fn, ms, ...args) => interval(fn, ms === 3600000 ? 250 : ms, ...args)
  })
  await menu(page, 'Export graph')
  const path = await download(page, 'Export SQLite DB', 'backup.sqlite')
  await page.getByText('Set backup folder first', { exact: true }).click()
  await page.getByText('Backup now', { exact: true }).waitFor()
  await expect.poll(() => page.evaluate(async () => {
    const root = await (await navigator.storage.getDirectory()).getDirectoryHandle('backups-test')
    if (!(await Array.fromAsync(root.keys())).includes('Demo')) return false
    const dir = await root.getDirectoryHandle('Demo')
    if (!(await Array.fromAsync(dir.keys())).includes('db.sqlite')) return false
    return (await (await dir.getFileHandle('db.sqlite')).getFile()).size > 0
  })).toBe(true)
  await submit(page, 'sqlite-db', path, 'Another')
  await ready(page, 'Another')
  await menu(page, 'Export graph')
  await page.getByText('Set backup folder first', { exact: true }).waitFor()
  const names = await page.evaluate(async () => {
    const root = await (await navigator.storage.getDirectory()).getDirectoryHandle('backups-test')
    return Array.fromAsync(root.keys())
  })
  assert.deepEqual(names, ['Demo'])
})

test('pasting an EDN graph snapshot asks for a new graph and preserves later edits', async t => {
  const page = await open(t)
  const ids = await seed(page)
  await menu(page, 'Export graph')
  const snapshot = await readFile(await download(page, 'Export EDN file', 'paste.edn'), 'utf8')
  await page.keyboard.press('Escape')
  await page.evaluate(name => window.logseq.api.insert_block(name, 'After snapshot', {}, null), title)
  await page.keyboard.press('Meta+Shift+p')
  await page.locator('.cp__cmdk-search-input').fill('Import EDN data')
  await page.locator('.cp__cmdk').getByText('Import EDN data', { exact: true }).click()
  await page.locator('textarea.ls-prompt-input').fill(snapshot)
  await page.getByRole('button', { name: 'Import', exact: true }).click()
  await page.getByText('New graph name', { exact: true }).waitFor()
  const original = await page.evaluate(name => window.logseq.api.get_page_blocks_tree(name, null, null, null), title)
  assert.ok(original.some(block => block.title === 'After snapshot'))
  const later = samples.mixed
  await page.evaluate(([name, text]) => window.logseq.api.insert_block(name, text, {}, null), [title, later])
  const edited = await page.evaluate(name => window.logseq.api.get_page_blocks_tree(name, null, null, null), title)
  assert.ok(edited.some(block => block.title === later))
  await page.locator('.form-input').fill('Restored')
  await page.getByRole('button', { name: 'Submit', exact: true }).click()
  await ready(page, 'Restored')
  assert.deepEqual(await tree(page), ids)
})
