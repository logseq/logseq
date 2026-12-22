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

test('native workspace tabs keep independent destinations and history', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const shortcut = key => send('key', { key, modifiers: [process.platform === 'darwin' ? 'Meta' : 'Ctrl'] });
  const click = identifier => send('click', { target: { identifier } });
  const tabs = async () => (await send('tree', { visible: true })).nodes
    .filter(node => /^ws-\d+$/.test(node.identifier));
  const order = async () => (await tabs()).map(node => node.identifier);
  const at = async path => {
    await waitFor(path, 10000, async () => (await send('state')).route === path);
    await send('wait');
  };
  const visit = async path => {
    await send('navigate', { path: '#' + path });
    await at(path);
  };
  await at('/page/Contents');
  await visit('/all-pages');
  await shortcut('t');
  await send('wait');
  const [source, copy] = await order();
  await shortcut('[');
  await at('/all-pages');
  await visit('/graphs');
  await click(source);
  await at('/all-pages');
  const [pages, graphs] = await tabs();
  assert.ok(pages.dataAttrs.includes('Pages'));
  assert.ok(graphs.dataAttrs.includes('All graphs'));
  await click('nav-back');
  await at('/page/Contents');
  await click(copy);
  await at('/graphs');
  await shortcut('[');
  await at('/all-pages');
  await shortcut('[');
  await at('/all-pages');
  await click('nav-fwd');
  await at('/graphs');
  await click(source);
  await at('/page/Contents');
  await shortcut(']');
  await at('/all-pages');

  await shortcut('k');
  await send('wait');
  await send('type', { text: 'Task' });
  await send('wait', { cmdkQuery: 'Task' });
  await shortcut('Return');
  await waitFor('Task in a new tab', 10000, async () => (await send('state')).page?.title === 'Task');
  await send('wait');
  const opened = await order();
  assert.equal(opened.length, 3);
  assert.deepEqual([opened[0], opened[2]], [source, copy]);
  await shortcut('[');
  await send('wait');
  assert.equal((await send('state')).page?.title, 'Task', 'Back stops at the opened reference');
  await send('click', { target: { identifier: opened[1] }, button: 2 });
  await at('/all-pages');
  await click(copy);
  await at('/graphs');
  await visit('/page/Task');
  await click(source);
  await at('/all-pages');
  await fixture.restart({ expectedRoute: '/all-pages' });
  await at('/all-pages');
  await click(copy);
  await at('/page/Task');
  await click('nav-back');
  await at('/graphs');
  await fixture.restart({ initialHash: '#/page/Task' });
  await at('/page/Task');
  await shortcut('[');
  await at('/graphs');
}, { prepare }));
