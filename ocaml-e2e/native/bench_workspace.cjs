// Run after building the native host, worker and test/quickjs/sdk_read_probe.exe.
// Uses the same isolated profile and control socket as the native split tests.
const { execFileSync } = require('node:child_process');
const { writeFileSync } = require('node:fs');
const { join, resolve } = require('node:path');
const assert = require('node:assert/strict');
const { request, waitFor, withHost } = require('./native_runtime.cjs');

const page = '00000000-0000-0000-0000-000000000099';
function prepare(dir) {
  const root = join(dir, 'root');
  writeFileSync(join(root, '.quickjs-sdk-probe'), '');
  execFileSync(resolve(__dirname, '../../deps/ui/_build/default/test/quickjs/sdk_read_probe.exe'),
    ['--seed-workspace'], { stdio: 'inherit', env: {
      ...process.env, HOME: dir, LOGSEQ_ROOT_DIR: root, LOGSEQ_NO_LOGIN_DAEMON: '1',
      LOGSEQ_GRAPHS_DIR: join(dir, 'graphs'), LOGSEQ_UI_STATE_DIR: join(dir, 'state'),
    } });
  let next = 1;
  const leaf = payload => ({ leaf: { id: next++, payload, scroll: 0, back: [], fwd: [] } });
  const workspaces = Array.from({ length: 100 }, (_, i) => {
    const ws_id = next++;
    let root = leaf(i === 3 ? ['plugin', 'logseq.flashcards'] : i % 2 === 0 ? ['page', page] : ['home']);
    const focus = root.leaf.id;
    if (i === 2) for (let k = 1; k < 8; k++) {
      root = { split: { id: next++, dir: 'h', ratio: k / (k + 1), a: root, b: leaf(['home']) } };
    }
    return { ws_id, focus, root, floating: [] };
  });
  writeFileSync(join(dir, 'state', 'ui-state.json'), JSON.stringify({
    'ls-layout-state-v2-logseq_db_Demo': JSON.stringify({
      version: 2, active_ws: 1, next_id: next, next_z: 1, workspaces,
    }),
  }), { mode: 0o600 });
}

async function benchmark(fixture) {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const nodes = async () => (await send('tree', { visible: true })).nodes;
  await waitFor('journals', 20000, async () => (await send('state')).phase === 'ready');
  await send('wait');
  const tabs = (await nodes()).filter(n => /^ws-\d+$/.test(n.identifier));
  assert.ok(tabs.length >= 4 && tabs.length < 100);
  console.log('Mounted tabs', tabs.length);
  const samples = [[], [], []];
  for (let round = 0; round < 6; round++) {
    for (const i of [1, 2, 0]) {
      const start = performance.now();
      await send('click', { target: { identifier: tabs[i].identifier } });
      await send('wait');
      const elapsed = performance.now() - start;
      const state = await send('state');
      if (i === 1) assert.equal(state.route, '/journals');
      else assert.equal(state.page.blocks.length, 2000);
      if (i === 2 && round === 0) {
        const tree = (await send('tree')).nodes;
        const leaves = tree.filter(n => /^leaf-\d+$/.test(n.identifier));
        assert.equal(leaves.length, 8);
        const mounted = tree.filter(n => n.parentBlockUuid);
        assert.ok(mounted.length > 0 && mounted.length < 2000);
        const parent = new Map(tree.map(n => [n.id, n.parent]));
        const leafIds = new Set(leaves.map(n => n.id));
        const counts = new Map(leaves.map(n => [n.id, 0]));
        for (const node of tree) {
          let id = node.parent;
          while (id && !leafIds.has(id)) id = parent.get(id);
          if (id) counts.set(id, counts.get(id) + 1);
        }
        console.log('Pane visibility and mounted descendants', leaves.map(leaf =>
          [leaf.identifier, leaf.rect?.width ?? 0, counts.get(leaf.id)]));
        console.log('Mounted block nodes', mounted.length);
      }
      if (round) samples[i].push(elapsed);
    }
  }
  samples.forEach((series, i) => {
    series.sort((a,b) => a-b);
    console.log(['long page', 'journal', '8 panes'][i], 'median ms', series[2].toFixed(1), series.map(x => x.toFixed(1)));
  });
  assert.equal((await send('state')).page?.title, 'Workspace Fixture');
  const press = identifier => send('click', { target: { identifier } });
  const ready = async n => waitFor('next card', 8000, async () => {
    const tree = await nodes();
    return tree.some(item => item.text === n + '/2000') &&
      tree.some(item => item.identifier === 'card-answers');
  });
  const start = performance.now();
  await press(tabs[3].identifier);
  await ready(1);
  console.log('Open deck ms', (performance.now() - start).toFixed(1));
  const grades = [];
  for (let i = 1; i <= 6; i++) {
    await press('card-answers');
    await send('wait');
    await press('card-answers');
    await send('wait');
    const start = performance.now();
    await press('card-good');
    await ready(i + 1);
    grades.push(performance.now() - start);
  }
  grades.sort((a, b) => a - b);
  console.log('Grade to next card ms', grades.map(x => x.toFixed(1)));
}
withHost(benchmark, { prepare }).catch(error => { console.error(error); process.exitCode = 1; });
