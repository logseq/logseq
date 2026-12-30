const samples = require('../../test/fixtures/unicode.json')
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

test('task dates, tag membership and inclusive ranges survive projection and pagination', t => {
  const { cli, run } = graph(t)
  const [tag] = cli('upsert', 'tag', '--name', 'Q2').result
  cli('upsert', 'page', '--page', 'Plan')
  const [id] = cli('upsert', 'task', '--target-page', 'Plan', '--content', 'Ship',
    '--scheduled', '2026-12-19', '--deadline', '2027-11-10', '--status', 'todo').result
  cli('upsert', 'block', '--id', id, '--update-tags', '["Q2"]')
  cli('upsert', 'task', '--target-page', 'Plan', '--content', 'Unscheduled')
  const tasks = (...args) => cli('list', 'task', ...args).items
  const both = ['--tags', 'Task,Q2', '--scheduled-from', '2026-12-19', '--scheduled-to',
    '2026-12-19', '--deadline-from', '2027-11-10', '--deadline-to', '2027-11-10']
  const rows = tasks(...both, '--limit', 1)
  assert.equal(rows.length, 1)
  assert.equal(rows[0]['db/id'], id)
  assert.equal(rows[0]['logseq.property/scheduled'], Date.parse('2026-12-19'))
  assert.equal(rows[0]['logseq.property/deadline'], Date.parse('2027-11-10'))
  assert.equal(tasks('--tags', 'Q2').length, 1)
  assert.equal(tasks('--tags', 'Task,Q2').length, 1)
  assert.equal(tasks('--scheduled-to', '2026-12-18').length, 0)
  assert.equal(tasks('--deadline-from', '2027-11-11').length, 0)
  assert.throws(() => tasks('--scheduled-from', '2026-02-31'), /YYYY-MM-DD/)
  assert.throws(() => tasks('--deadline-from', '2027-11-10', '--deadline-to', '2027-11-09'), /range/)
  assert.match(run(['list', 'task', ...both], 'human'), /2026-12-19.*2027-11-10/)
  const refs = cli('show', '--id', tag)['linked-references']
  assert.equal(refs.count, 1)
  cli('upsert', 'page', '--page', 'Archive')
  cli('upsert', 'block', '--target-page', 'Archive', '--content', 'Gone', '--update-tags', '["Q2"]')
  assert.equal(cli('show', '--id', tag)['linked-references'].count, 2)
  cli('remove', 'page', '--page', 'Archive')
  assert.equal(cli('show', '--id', tag)['linked-references'].count, 1)
  assert.equal(refs.blocks[0]['db/id'], id)
  assert.equal(cli('show', '--id', tag, '--linked-references', 'false')['linked-references'], undefined)
  assert.match(run(['show', '--page', 'Plan'], 'human'), /Scheduled: 2026-12-19/)
})

test('named page writes protect schemas and date properties resolve to journals', t => {
  const { cli, run } = graph(t)
  const [prop] = cli('upsert', 'property', '--name', 'Purchase', '--type', 'date').result
  cli('upsert', 'tag', '--name', 'Inventory')
  for (const name of ['Purchase', 'Inventory']) {
    assert.throws(() => cli('upsert', 'page', '--page', name, '--update-tags', '["Task"]'), /property or tag/)
  }
  const show = () => cli('show', '--id', prop).root
  assert.equal(show()['block/tags'].length, 1)
  const ident = show()['db/ident']
  cli('upsert', 'page', '--page', 'Phone', '--update-properties', '{"Purchase" "2020-10-24"}')
  const page = () => cli('show', '--page', 'Phone').root
  const original = page()[ident]['db/id']
  assert.match(run(['show', '--page', 'Phone'], 'human'), /Oct 24th, 2020/)
  cli('upsert', 'property', '--id', prop, '--name', 'Bought')
  assert.equal(show()['block/title'], 'Bought')
  assert.equal(show()['db/ident'], ident)
  assert.equal(page()[ident]['db/id'], original)
  cli('upsert', 'page', '--page', 'Phone', '--update-properties', '{"Bought" 20201025}')
  const updated = page()[ident]['db/id']
  assert.notEqual(updated, original)
  assert.throws(() => cli('upsert', 'page', '--page', 'Phone',
    '--update-properties', '{"Bought" 20200231}'), /Invalid journal date/)
  assert.equal(page()[ident]['db/id'], updated)
  const status = cli('list', 'property', '--include-built-in', 'true').items
    .find(p => p['db/ident'] === 'logseq.property/status')
  assert.throws(() => cli('upsert', 'property', '--id', status['db/id'], '--name', 'Changed'), /built-in/)
  cli('upsert', 'property', '--name', 'Dates', '--type', 'date', '--cardinality', 'many')
  cli('upsert', 'page', '--page', 'Phone', '--update-properties', '{"Dates" ["2024-02-29" 20250101]}')
  const text = run(['show', '--page', 'Phone'], 'human')
  assert.match(text, /Feb 29th, 2024/)
  assert.match(text, /Jan 1st, 2025/)
})

test('Unicode page titles survive upsert and lookup', async t => {
  const { cli } = graph(t)
  const title = samples.tools_page
  const [id] = cli('upsert', 'page', '--page', title).result
  const lookup = name => cli('show', '--page', name).root['db/id']
  assert.equal(lookup(title), id)
  assert.equal(lookup(title.normalize('NFD')), id)
  await t.test('page lookup trims Unicode whitespace', { todo: 'CLI trims ASCII whitespace only' }, () => {
    assert.equal(lookup('\u3000' + title + '\u00a0'), id)
  })
})
