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

test('batch upserts use earlier IDs, keep literal content and preflight malformed references', t => {
  const { cli, run } = graph(t)
  const batch = items => JSON.parse(run(['upsert', 'batch', '--stdin'], 'json', JSON.stringify(items))).data
  const rows = batch([
    { op: 'page', page: 'Imports', as: 'p' },
    { op: 'tag', name: 'Backlog' },
    { op: 'property', name: 'Estimate', type: 'number' },
    { op: 'block', 'target-id': '$p', content: 'Project', as: 'parent' },
    { op: 'block', 'target-id': '$parent', content: 'Task $parent', as: 'child',
      'update-tags': ['Backlog'], 'update-properties': { Estimate: 3 } },
    { op: 'task', id: '$child', status: 'todo', deadline: '2027-01-02' }
  ])
  assert.equal(rows.length, 6)
  assert.deepEqual(rows[4], rows[5])
  const child = cli('show', '--id', rows[4].result[0]).root
  assert.equal(child['block/title'], 'Task $parent')
  assert.equal(child['block/parent']['db/id'], rows[3].result[0])
  assert.equal(child['logseq.property/deadline'], Date.parse('2027-01-02'))
  assert.ok(child['block/tags'].some(tag => tag['block/title'] === 'Backlog'))
  assert.match(run(['show', '--page', 'Imports'], 'human'), /Estimate: 3/)
  assert.throws(() => batch([{op: 'page', page: 'Untouched'},
    {op: 'block', 'target-id': '$unknown', content: 'Fail'}]), /Batch item 2/)
  assert.throws(() => cli('show', '--page', 'Untouched'), /page not found/)
  assert.throws(() => batch([{op: 'page', page: 'Bad', graph: 'other'}]), /Unsupported batch option/)
  assert.throws(() => batch([]), /non-empty/)
  const id = rows[4].result[0]
  batch([{op: 'task', id, priority: 'high', 'no-deadline': false}])
  assert.equal(cli('show', '--id', id).root['logseq.property/deadline'], Date.parse('2027-01-02'))
  assert.throws(() => batch([{op: 'block', id, content: {text: 'bad'}}]), /must be a string/)
  assert.equal(cli('show', '--id', id).root['block/title'], 'Task $parent')
  const content = `${samples.mixed} $parent ${samples.cn_flag}`
  const [added] = batch([{op: 'block', 'target-page': 'Imports', content}])
  assert.equal(cli('show', '--id', added.result[0]).root['block/title'], content)
  const tree = {op: 'block', 'target-page': 'Imports', blocks: '- Extra\n  - Child'}
  assert.throws(() => batch([{...tree, as: 'tree'}]), /named item/)
  assert.doesNotMatch(run(['show', '--page', 'Imports'], 'human'), /Extra/)
  assert.equal(batch([tree])[0].result.length, 2)
  batch([{op: 'task', id, 'no-deadline': true}])
  assert.equal(cli('show', '--id', id).root['logseq.property/deadline'], undefined)
  const { writeFileSync } = require('node:fs')
  const dir = mkdtempSync(join(tmpdir(), 'logseq-ops-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const file = join(dir, 'ops.edn')
  writeFileSync(file, '[{:op :page :page "Imports"}]')
  assert.deepEqual(cli('upsert', 'batch', '--file', file)[0], rows[0])
})
