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
  const batchEdn = text => JSON.parse(run(['upsert', 'batch', '--stdin'], 'json', text)).data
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
  const tree = {op: 'block', 'target-page': 'Imports', blocks: '- Extra\n  - Child'}
  assert.throws(() => batch([{...tree, as: 'tree'}]), /named item/)
  assert.doesNotMatch(run(['show', '--page', 'Imports'], 'human'), /Extra/)
  assert.equal(batch([tree])[0].result.length, 2)
  batch([{op: 'task', id, 'no-deadline': true}])
  assert.equal(cli('show', '--id', id).root['logseq.property/deadline'], undefined)
  const alice = cli('upsert', 'page', '--page', 'Alice').result[0]
  const newTask = title => cli('upsert', 'task', '--target-page', 'Imports',
    '--content', title, '--status', 'todo', '--deadline', '2027-02-02',
    '--repeat', '+1w', '--assignee', 'Alice').result[0]
  const taskState = taskId => {
    const root = cli('show', '--id', taskId).root
    return {
      title: root['block/title'],
      repeat: root['logseq.property.repeat/repeated?'],
      assignee: (root['logseq.property/assignee'] || []).map(row => row['db/id']),
      deadline: root['logseq.property/deadline'],
      status: root['logseq.property/status']['db/ident']
    }
  }
  const withoutTitle = ({ title, ...rest }) => rest
  const initial = {
    repeat: true,
    assignee: [alice],
    deadline: Date.parse('2027-02-02'),
    status: 'logseq.property/status.todo'
  }
  for (const [label, format, option] of [
    ['JSON no-repeat', 'json', 'no-repeat'],
    ['EDN no-repeat', 'edn', 'no-repeat'],
    ['JSON no-assignee', 'json', 'no-assignee'],
    ['EDN no-assignee', 'edn', 'no-assignee']
  ]) {
    const task = newTask(label)
    const control = newTask(`${label} control`)
    const before = taskState(task)
    assert.deepEqual(before, { title: label, ...initial })
    assert.deepEqual(withoutTitle(taskState(control)), withoutTitle(before))
    const result = format === 'edn'
      ? batchEdn(`[{:op :task :id ${task} :${option} true}]`)
      : batch([{ op: 'task', id: task, [option]: true }])
    assert.deepEqual(result, [{ result: [task] }])
    assert.deepEqual(cli('upsert', 'task', '--id', control, `--${option}`, 'true').result, [control])
    const after = option === 'no-repeat'
      ? { ...initial, repeat: false, assignee: [alice] }
      : { ...initial, repeat: true, assignee: [] }
    const afterBatch = taskState(task)
    const afterControl = taskState(control)
    assert.deepEqual(withoutTitle(afterBatch), after)
    assert.deepEqual(withoutTitle(afterControl), after)
    assert.equal(afterBatch.title, label)
    assert.equal(afterControl.title, `${label} control`)
  }
  const keep = newTask('Keep flags')
  const keepInitial = taskState(keep)
  assert.deepEqual(keepInitial, { title: 'Keep flags', ...initial })
  assert.deepEqual(batch([{ op: 'task', id: keep, 'no-repeat': false, 'no-assignee': false, status: 'doing' }]), [{ result: [keep] }])
  assert.deepEqual(taskState(keep), { ...keepInitial, status: 'logseq.property/status.doing' })
  assert.deepEqual(batchEdn(`[{:op :task :id ${keep} :no-repeat false :no-assignee false :status "todo"}]`), [{ result: [keep] }])
  assert.deepEqual(taskState(keep), keepInitial)
  const unchanged = taskState(keep)
  for (const [option, value] of [['no-repeat', 'true'], ['no-assignee', 1]]) {
    assert.throws(() => batch([
      { op: 'page', page: 'Bad Type Sentinel' },
      { op: 'task', id: keep, [option]: value }
    ]), new RegExp(`Batch item 2: ${option} must be a boolean`))
    assert.throws(() => cli('show', '--page', 'Bad Type Sentinel'), /page not found/)
  }
  assert.throws(() => batchEdn(`[{:op :page :page "Bad EDN Sentinel"} {:op :task :id ${keep} :no-repeat "true"}]`),
    /Batch item 2: no-repeat must be a boolean/)
  assert.throws(() => cli('show', '--page', 'Bad EDN Sentinel'), /page not found/)
  for (const [label, conflict, message] of [
    ['repeat', { repeat: '+1w', 'no-repeat': true }, '--no-repeat conflicts with repeat settings'],
    ['assignee', { assignee: 'Alice', 'no-assignee': true }, '--assignee and --no-assignee are mutually exclusive']
  ]) {
    assert.throws(() => batch([
      { op: 'page', page: `Conflict ${label}` },
      { op: 'task', id: keep, ...conflict }
    ]), new RegExp(`Batch item 2: ${message}`))
    assert.throws(() => cli('show', '--page', `Conflict ${label}`), /page not found/)
  }
  assert.deepEqual(taskState(keep), unchanged)
  const { writeFileSync } = require('node:fs')
  const dir = mkdtempSync(join(tmpdir(), 'logseq-ops-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const file = join(dir, 'ops.edn')
  writeFileSync(file, '[{:op :page :page "Imports"}]')
  assert.deepEqual(cli('upsert', 'batch', '--file', file)[0], rows[0])
  const bob = cli('upsert', 'page', '--page', 'Bob').result[0]
  const flagTask = newTask('Assignee flags')
  assert.deepEqual(cli('upsert', 'task', '--id', flagTask, '--assignee', 'Alice', '--assignee', 'Bob', '--assignee', 'Alice').result, [flagTask])
  const jsonTask = newTask('Assignee JSON')
  assert.deepEqual(batch([{ op: 'task', id: jsonTask, assignee: ['Alice', 'Bob', 'Alice'] }]), [{ result: [jsonTask] }])
  const ednTask = newTask('Assignee EDN')
  assert.deepEqual(batchEdn(`[{:op :task :id ${ednTask} :assignee ["Alice" "Bob" "Alice"]}]`), [{ result: [ednTask] }])
  const expected = taskState(flagTask).assignee
  assert.equal(expected.length, 2)
  assert.ok(expected.includes(alice) && expected.includes(bob))
  assert.deepEqual(taskState(jsonTask).assignee, expected)
  assert.deepEqual(taskState(ednTask).assignee, expected)
  assert.throws(() => batch([{ op: 'page', page: 'Bad Assignee Sentinel' }, { op: 'task', id: ednTask, assignee: ['Alice', 42] }]), /Batch item 2: Invalid value for assignee/)
  assert.throws(() => cli('show', '--page', 'Bad Assignee Sentinel'), /page not found/)
  assert.deepEqual(taskState(ednTask).assignee, expected)
  assert.throws(() => batch([{ op: 'task', id: jsonTask, assignee: ['Alice', 'Bob'], 'no-assignee': true }]), /--assignee and --no-assignee are mutually exclusive/)
  assert.deepEqual(taskState(jsonTask).assignee, expected)
})
