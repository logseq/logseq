const { test } = require('node:test');
const assert = require('node:assert/strict');
const { writeFileSync } = require('node:fs');
const { join } = require('node:path');
const { request, waitFor, withHost } = require('./native_runtime.cjs');

function prepare(dir) {
  // Only the first pane is visible, but the saved split focused the second.
  const pane = (id, payload) => ({ leaf: { id, payload, scroll: 0, back: [], fwd: [] } });
  const root = { split: { id: 4, dir: 'h', ratio: 0.5,
    a: pane(2, ['page', 'Contents']), b: pane(3, ['home']) } };
  const layout = {
    version: 2, active_ws: 1, next_id: 5, next_z: 1, strip: [],
    workspaces: [{ ws_id: 1, focus: 3, zoomed: 0, root, floating: [] }],
  };
  writeFileSync(join(dir, 'state', 'ui-state.json'), JSON.stringify({
    'ls-layout-state-v2-logseq_db_Demo': JSON.stringify(layout),
  }), { mode: 0o600 });
}

test('native-search-enter-after-restoring-split', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  const shortcut = async key => {
    await send('key', { key, modifiers: [process.platform === 'darwin' ? 'Meta' : 'Ctrl'] });
    await send('wait');
  };
  await waitFor('the restored Contents page', 15000,
    async () => (await send('state')).page?.title === 'Contents');
  await send('wait');
  await shortcut('k');
  await send('type', { text: 'Task' });
  await send('wait', { cmdkQuery: 'Task' });
  assert.ok((await visible()).some(node => node.cmdkItemKey?.startsWith('node-')));
  await send('key', { key: 'Return' });
  const page = await waitFor('Enter to open Task in the current tab', 10000, async () => {
    const { page } = await send('state');
    return page?.title === 'Task' && page;
  });
  await send('wait');
  const nodes = await visible();
  assert.ok(!nodes.some(node => node.cmdkItemKey), 'Search results should close');
  assert.ok(nodes.some(node => node.identifier === `page-menu-title-${page.uuid}`),
    'The page title should be visible');
  assert.deepEqual(nodes.map(node => node.identifier).filter(id => /^ws-\d+$/.test(id)), ['ws-1']);

  await send('navigate', { path: '#/all-pages' });
  await send('wait');
  await waitFor('All Pages', 10000, async () => (await send('state')).route === '/all-pages');
  await shortcut('[');
  await waitFor('Back from All Pages to Task', 10000, async () => (await send('state')).page?.uuid === page.uuid);
  await shortcut('[');
  await waitFor('Back to Contents', 10000, async () => (await send('state')).page?.title === 'Contents');
  await shortcut('[');
  assert.equal((await send('state')).page?.title, 'Contents', 'Back stops at the first page');
  await send('click', { target: { identifier: 'nav-fwd' } });
  await waitFor('toolbar Forward to Task', 10000, async () => (await send('state')).page?.uuid === page.uuid);
  await shortcut(']');
  await waitFor('Forward to All Pages', 10000, async () => (await send('state')).route === '/all-pages');
}, { prepare }));
