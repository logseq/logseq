const { test } = require('node:test');
const assert = require('node:assert/strict');
const { mkdirSync, readFileSync, readdirSync, writeFileSync } = require('node:fs');
const { dirname, join } = require('node:path');
const { request, waitFor, withHost } = require('./native_runtime.cjs');

const kw = kw => ({ kw });

test('selected files export under their titles from the Asset page and a tag page', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const nodes = async target => (await send('tree', { visible: true, target })).nodes;
  const click = async target => {
    await waitFor(`a visible node matching ${JSON.stringify(target)}`, 8000, async () =>
      (await nodes(target)).length > 0);
    await send('click', { target });
    await send('wait');
  };
  // The test host uses its fixture directory in place of the folder dialog.
  const dir = dirname(fixture.socketPath);
  const { repo } = await waitFor('the initial journal', 15000, async () => {
    const snapshot = await send('state');
    return snapshot.journalsStatus === 'loaded' && snapshot.journals.length && snapshot;
  });
  const invoke = async (name, ...args) =>
    (await send('invoke', { name: 'thread-api/' + name, args: [repo, ...args] })).wire;
  const query = (...args) => invoke('q', args);
  const exported = () => readdirSync(dir).filter(name => name.endsWith('.txt')).sort();

  const sources = [['one', 'Report', 'first'], ['two', 'Report', 'second'], ['one', 'Unselected', 'third']];
  for (const [folder, title, content] of sources) {
    mkdirSync(join(dir, 'sources', folder), { recursive: true });
    writeFileSync(join(dir, 'sources', folder, title + '.txt'), content);
  }
  await send('drop-files', { paths: sources.map(([folder, title]) => join(dir, 'sources', folder, title + '.txt')) });
  const ids = title => query(
    '[:find [?b ...] :in $ ?title :where [?b :logseq.property.asset/type] [?b :block/title ?title]]', title);
  const reports = await waitFor('the imported files', 10000, async () => {
    const found = await ids('Report');
    return found?.length === 2 && (await ids('Unselected'))?.length === 1 && found;
  });

  const open = async ident => {
    const { uuid } = await query('[:find ?u . :in $ ?ident :where [?e :db/ident ?ident] [?e :block/uuid ?u]]', kw(ident));
    await send('navigate', { path: '#/page/' + uuid });
    await waitFor('the page of ' + ident, 8000, async () => (await send('state')).page?.uuid === uuid);
  };
  const exportReports = async () => {
    for (const id of reports) await click({ identifier: id + '-checkbox' });
    await click({ kind: 'button', label: 'Export files' });
  };

  await open('logseq.class/Asset');
  await exportReports();
  await waitFor('the exported files', 8000, () => exported().length === 2);
  assert.deepEqual(exported(), ['Report (2).txt', 'Report.txt']);
  assert.deepEqual(exported().map(name => readFileSync(join(dir, name), 'utf8')).sort(), ['first', 'second']);
  await waitFor('the selection to clear', 8000, async () =>
    !(await nodes({ kind: 'button', label: 'Export files' })).length);

  const task = await query('[:find ?t . :where [?t :db/ident :logseq.class/Task]]');
  const targets = await query('[:find [?u ...] :in $ [?b ...] :where [?b :block/uuid ?u]]', reports);
  await invoke('apply-outliner-ops',
    [[kw('batch-set-property'), [targets, kw('block/tags'), task, { map: [[kw('entity-id?'), true]] }]]],
    { map: [[kw('outliner-op'), kw('batch-set-property')]] });
  await open('logseq.class/Task');
  await exportReports();
  await waitFor('the second export', 8000, () => exported().length === 4);
  assert.deepEqual(exported(), ['Report (2).txt', 'Report (3).txt', 'Report (4).txt', 'Report.txt']);
}));
