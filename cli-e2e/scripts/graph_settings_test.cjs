const test = require('node:test')
const assert = require('node:assert/strict')
const { spawnSync } = require('node:child_process')
const { mkdtempSync, rmSync } = require('node:fs')
const { tmpdir } = require('node:os')
const { resolve, join } = require('node:path')

const bin = resolve(__dirname, '../../cli/_build/default/dist/logseq-cli.js')
function graph(t) {
  const dir = mkdtempSync(join(tmpdir(), 'logseq-structured-'))
  function run(args, format, input) {
    const result = spawnSync(process.execPath,
      [bin, '--root-dir', dir, '--graph', 'test', '-o', format, ...args],
      { encoding: 'utf8', input, timeout: 30000 })
    assert.ifError(result.error)
    if (result.status !== 0) throw new Error(result.stdout + result.stderr)
    return result.stdout
  }
  const cli = (...args) => JSON.parse(run(args, 'json')).data
  t.after(() => {
    try { cli('server', 'stop') } finally { rmSync(dir, { recursive: true, force: true }) }
  })
  cli('graph', 'create')
  return { cli, run }
}

test('icons, favorite pages and ordered property choices', t => {
  const { cli } = graph(t)
  const icon = '{:type :tabler-icon :id "book"}'
  const show = id => cli('show', '--id', id).root
  const [page] = cli('upsert', 'page', '--page', 'Library', '--icon', icon, '--favorite').result
  const [tag] = cli('upsert', 'tag', '--name', 'Reading', '--icon', icon).result
  const [block] = cli('upsert', 'block', '--target-page', 'Library', '--content', 'A book', '--icon', icon).result
  const [prop] = cli('upsert', 'property', '--name', 'Stage', '--type', 'default',
    '--hide-empty-value', 'true', '--enable-history', 'true', '--icon', icon,
    '--choices', '["Draft" "Review" "Complete"]').result
  for (const id of [page, tag, block, prop]) {
    assert.deepEqual(show(id)['logseq.property/icon'], {type: 'tabler-icon', id: 'book'})
  }
  assert.equal(show(prop)['logseq.property/hide-empty-value'], true)
  assert.equal(show(prop)['logseq.property/enable-history?'], true)
  const favorites = () => cli('list', 'page', '--favorites').items.map(v => v['db/id'])
  assert.deepEqual(favorites(), [page])
  cli('upsert', 'page', '--id', page, '--unfavorite')
  assert.deepEqual(favorites(), [])
  const choices = () => cli('query', '--query',
    '[:find ?name ?ord ?e :where [?e :block/closed-value-property ' + prop +
    '] [?e :block/order ?ord] [?e :block/title ?name]]').result
    .sort((a, b) => a[1] < b[1] ? -1 : 1)
  const initial = choices()
  assert.deepEqual(initial.map(row => row[0]), ['Draft', 'Review', 'Complete'])
  cli('upsert', 'property', '--id', prop, '--choices',
    '["Review" {:from "Draft" :value "Writing"} {:remove "Complete"}]')
  const updated = choices()
  assert.deepEqual(updated.map(row => row[0]), ['Review', 'Writing'])
  assert.equal(updated[1][2], initial[0][2])
  cli('upsert', 'property', '--name', 'Stage', '--choices', '["Review" "Writing"]',
    '--enable-history', 'false', '--hide-empty-value', 'false')
  assert.deepEqual(choices(), updated)
  assert.ok(!show(prop)['logseq.property/enable-history?'])
  assert.ok(!show(prop)['logseq.property/hide-empty-value'])
  assert.throws(() => cli('upsert', 'property', '--id', prop, '--choices', '["X" "X"]'), /Duplicate/)
  assert.throws(() => cli('upsert', 'page', '--page', 'Library', '--favorite', '--unfavorite'), /Choose/)
  assert.throws(() => cli('upsert', 'page', '--page', 'Library', '--icon', '{}'), /Expected/)
})

test('converting open values to choices reuses values promoted by the worker', t => {
  const { cli, run } = graph(t)
  const [prop] = cli('upsert', 'property', '--name', 'Phase', '--type', 'default').result
  for (const name of ['Draft', 'Done']) {
    cli('upsert', 'page', '--page', name, '--update-properties', '{"Phase" "' + name + '"}')
  }
  cli('upsert', 'property', '--id', prop, '--choices', '["New" "Draft" "Done" "Later"]')
  const rows = cli('query', '--query',
    '[:find ?name ?ord :where [?e :block/closed-value-property ' + prop +
    '] [?e :block/order ?ord] [?e :block/title ?name]]').result
  assert.deepEqual(rows.sort((a, b) => a[1] < b[1] ? -1 : 1).map(r => r[0]),
    ['New', 'Draft', 'Done', 'Later'])
  assert.match(run(['show', '--page', 'Draft'], 'human'), /Phase: Draft/)
  assert.match(run(['show', '--page', 'Done'], 'human'), /Phase: Done/)
})
