const { test } = require('node:test');
const assert = require('node:assert/strict');
const { writeFileSync } = require('node:fs');
const { join } = require('node:path');
const { request, waitFor, withHost } = require('./native_runtime.cjs');

function prepare(dir, nested = false) {
  // The saved split has Contents on the left and focus on the right journal.
  const pane = (id, payload) => ({ leaf: { id, payload, scroll: 0, back: [], fwd: [] } });
  const contents = pane(2, ['page', 'Contents']);
  const left = nested ? { split: { id: 6, dir: 'h', ratio: 0.5,
    a: contents, b: pane(5, ['page', 'Task']) } } : contents;
  const root = { split: { id: 4, dir: 'h', ratio: 0.5, a: left, b: pane(3, ['home']) } };
  const layout = {
    version: 2, active_ws: 1, next_id: nested ? 7 : 5, next_z: 1, strip: [],
    workspaces: [{ ws_id: 1, focus: 3, zoomed: 0, root, floating: [] }],
  };
  writeFileSync(join(dir, 'state', 'ui-state.json'), JSON.stringify({
    'ls-layout-state-v2-logseq_db_Demo': JSON.stringify(layout),
  }), { mode: 0o600 });
}

const paneTitle = (nodes, id) => nodes.find(node => node.identifier === `pane-${id}-title`)?.label;
const focusContents = async send => {
  const restored = await waitFor('both panes with focus on the journal', 15000, async () => {
    const { nodes } = await send('tree', { visible: true });
    return paneTitle(nodes, 2) === 'Contents' && paneTitle(nodes, 3) &&
      (await send('state')).journalsStatus === 'loaded' && nodes;
  });
  await send('click', { target: { identifier: 'pane-2-title' } });
  await waitFor('focus to move to Contents', 10000,
    async () => (await send('state')).page?.title === 'Contents');
  return paneTitle(restored, 3);
};

test('macOS command search keeps editing after Control shortcuts', {
  skip: process.platform !== 'darwin',
}, () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const key = (key, modifier = 'Ctrl') => send('key', { key, modifiers: [modifier] });
  const query = cmdkQuery => send('wait', { cmdkQuery });
  await waitFor('app ready', 15000, async () => (await send('state')).phase === 'ready');
  await send('wait');
  await key('k', 'Meta');
  await send('wait');
  await send('type', { text: 'Task' });
  await query('Task');
  await key('a');
  await send('type', { text: '中' });
  await query('中Task');
  await key('d');
  await query('中ask');
  await key('e');
  await key('h');
  await query('中as');
  await key('a');
  await send('type', { text: 'New' });
  await key('k');
  await query('New');
  await key('a', 'Meta');
  await send('type', { text: 'Task' });
  await query('Task');
}));

test('native-search-enter-after-restoring-split', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  const shortcut = async key => {
    await send('key', { key, modifiers: [process.platform === 'darwin' ? 'Meta' : 'Ctrl'] });
    await send('wait');
  };
  const journal = await focusContents(send);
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
  assert.equal(paneTitle(nodes, 2), 'Task', 'Search opens in the focused pane');
  assert.equal(paneTitle(nodes, 3), journal, 'The journal stays visible in the other pane');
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
  await focusContents(send);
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
  await visit('/page/Contents');
  await visit('/page/Task');
  await click(source);
  await at('/all-pages');
  await shortcut('z');
  await send('wait');
  assert.equal((await send('state')).route, '/all-pages', 'Undo cannot replace the selected tab');
  await fixture.restart({ expectedRoute: '/all-pages' });
  await at('/all-pages');
  await click(copy);
  await at('/page/Task');
  await click('nav-back');
  await at('/page/Contents');
  await click('nav-back');
  await at('/graphs');
  await fixture.restart({ initialHash: '#/page/Task' });
  await at('/page/Task');
  await shortcut('[');
  await at('/graphs');
}, { prepare }));

test('native tab history preserves search anchors and survives graph switches', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const click = identifier => send('click', { target: { identifier } });
  const clickText = async (text, graphRow = false) => {
    const row = await waitFor(text, 10000, async () =>
      (await send('tree', { visible: true })).nodes.find(node => node.text === text
        && (!graphRow || node.dataAttrs?.includes('logseq/graphs/' + text))));
    await send('click', { target: { id: row.id } }).catch(error => {
      throw new Error('Could not select ' + text, { cause: error });
    });
  };
  const state = () => send('state');
  const at = async (path, repo) => {
    await waitFor(path, 10000, async () => {
      const current = await state();
      return current.route === path && (!repo || current.repo === repo);
    });
    await send('wait');
  };
  const navigate = async path => {
    await send('navigate', { path: '#' + path });
    await at(path.split('?')[0]);
  };
  await waitFor('the first journal', 15000, async () => (await state()).journals.length);
  await navigate('/page/Task?anchor=ls-block-first');
  await navigate('/page/Task?anchor=ls-block-second');
  await click('nav-back');
  await send('wait');
  assert.equal((await state()).route, '/page/Task', 'Back first reveals the preceding block on Task');
  await click('nav-back');
  await at('/journals');

  await navigate('/graphs');
  await clickText('Demo', true);
  await at('/', 'logseq_db_Demo');
  await navigate('/graphs');
  await clickText('Create a new graph');
  await send('wait');
  await send('type', { text: 'TabGraph' });
  await clickText('Submit');
  await waitFor('a second graph', 15000, async () => (await state()).repo === 'logseq_db_TabGraph');
  await navigate('/all-pages');
  await navigate('/page/Task');
  await click('nav-back');
  await at('/all-pages');
  if (!(await state()).leftSidebarOpen) await click('left-menu');
  await send('wait');
  await click('graph-selector');
  await clickText('Demo');
  await at('/graphs', 'logseq_db_Demo');
  await clickText('TabGraph', true);
  await at('/all-pages', 'logseq_db_TabGraph');
  await click('nav-fwd');
  await at('/page/Task');
}));

test('native-split-editor-focus-and-inserts', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  const click = id => send('click', { target: { id } });
  const focus = id => send('click', { target: { identifier: `pane-${id}-title` } });
  const key = key => send('key', { key });
  const journal = await waitFor('journal placeholder', 15000, async () => {
    const nodes = await visible();
    const right = nodes.find(n => n.identifier === 'leaf-3');
    return right && (await send('state')).journalsStatus === 'loaded' &&
      nodes.find(n => n.parentBlockUuid && n.rect.x > right.rect.x);
  });
  await click(journal.id);
  await waitFor('journal editor', 5000, async () => (await send('state')).editing);
  await send('type', { text: 'From journal [[Foobar]]' });
  await key('Escape');
  const journals = (await visible()).find(n => n.identifier === 'journals');
  await waitFor('saved link', 5000, async () =>
    (await visible()).find(n => n.text === 'From journal '));
  await focus(2);
  await waitFor('Contents', 5000, async () => (await send('state')).page?.title === 'Contents');
  await send('navigate', { path: '#/page/Foobar' });
  const page = await waitFor('empty page', 5000, async () => {
    const { page } = await send('state');
    return page?.title === 'Foobar' && page;
  });
  const footer = await waitFor('page placeholder', 5000, async () =>
    (await visible()).find(n => n.parentBlockUuid === page.uuid));
  const refs = await waitFor('linked reference', 5000, async () =>
    (await visible()).find(n => n.text === 'Linked references'));
  const tab = (await visible()).find(n => n.identifier?.startsWith('view-tab-') && n.rect.x < journals.rect.x);
  assert.ok(tab, 'The reference tab is visible');
  assert.doesNotMatch(tab.transition, /\blayout\b/, 'The idle tab moves with its section on the first frame');
  const source = (await visible()).find(n => n.text === 'From journal ' && n.rect.x > journals.rect.x);
  const reference = await waitFor('reference row', 5000, async () =>
    (await visible()).find(n => n.text === 'From journal ' && n.rect.x < journals.rect.x));
  const checkPanels = async () => {
    const nodes = await visible();
    assert.ok(nodes.some(n => n.id === journals.id && n.identifier === 'journals'));
    assert.ok(nodes.some(n => n.id === reference.id && n.text === reference.text), 'The reference row stays mounted');
    assert.ok(nodes.some(n => n.id === source.id && n.text === source.text), 'The journal row stays mounted');
    assert.ok(nodes.some(n => n.id === refs.id && n.text === refs.text), 'The reference section stays mounted');
  };
  await checkPanels();
  await focus(3);
  await waitFor('journal focus', 5000, async () => (await send('state')).journalsStatus === 'loaded');
  await checkPanels();
  await click(footer.id);
  await click(footer.id);
  await click(footer.id);
  await send('type', { text: 'first' });
  await waitFor('page focus after first click', 5000, async () => (await send('state')).page?.uuid === page.uuid);
  assert.equal((await send('state')).editing?.text, 'first');
  await checkPanels();
  await key('Return');
  await send('type', { text: 'second' });
  await key('Return');
  await checkPanels();
  await focus(3);
  await waitFor('back to journal', 5000, async () => (await send('state')).journalsStatus === 'loaded');
  await checkPanels();
  await focus(2);
  await waitFor('back to page', 5000, async () => (await send('state')).page?.uuid === page.uuid);
  await checkPanels();
  assert.deepEqual((await send('state')).page.blocks.map(b => b.title), ['first', 'second', '']);

  await focus(3);
  await waitFor('journal before direct edit', 5000, async () => (await send('state')).journalsStatus === 'loaded');
  await click((await visible()).find(n => n.text === 'first').id);
  await key('End');
  await send('type', { text: ' draft' });
  await waitFor('direct edit activates the page', 5000, async () => (await send('state')).page?.uuid === page.uuid);
  assert.equal((await send('state')).editing?.text, 'first draft');
  await checkPanels();
  await send('click', { target: { identifier: 'pane-2-back' } });
  await waitFor('pane history', 5000, async () => (await send('state')).page?.title === 'Contents');
  assert.equal((await send('state')).editing, null);
  await send('click', { target: { identifier: 'pane-2-forward' } });
  await waitFor('saved draft', 5000, async () => (await send('state')).page?.blocks[0]?.title === 'first draft');
  await fixture.restart();
  await waitFor('restored split page', 10000, async () => (await send('state')).page?.uuid === page.uuid);
  const add = await waitFor('inactive journal placeholder', 5000, async () =>
    (await visible()).find(n => n.parentBlockUuid === journal.parentBlockUuid));
  await click(add.id);
  await send('type', { text: 'after restart' });
  await waitFor('restored journal focus', 5000, async () => (await send('state')).journalsStatus === 'loaded');
  assert.equal((await send('state')).editing?.text, 'after restart');
  assert.ok((await visible()).some(n => n.text === 'after restart'));
}, { prepare }));

test('native-split-divider-resize-swap-and-restore', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  const find = async identifier => (await visible()).find(n => n.identifier === identifier);
  const key = key => send('key', { key });
  const divider = () => find('workspace-divider');
  const position = async () => (await divider())?.rect.x;
  await focusContents(send);
  const { x, y, width, height } = (await divider()).rect;
  const x1 = x + width / 2, y1 = y + height / 2;
  await send('drag', { x1, y1, x2: x1 + 80, y2: y1, steps: 8, holdMs: 50 });
  await waitFor('divider drag', 5000, async () => (await position()) > x + 60);
  await send('wait');
  const dragged = await position();
  await send('click', { target: { identifier: 'ws-1' }, button: 3 });
  const swap = await waitFor('swap menu item', 5000, async () =>
    (await visible()).find(n => n.text === 'Swap panes' || n.label === 'Swap panes'));
  await send('click', { target: { id: swap.id } });
  await waitFor('swapped panes', 5000, async () => {
    const left = await find('leaf-3');
    return left && left.rect.x < x && (await find('leaf-2'))?.rect.x > x;
  });
  await send('wait');
  assert.ok(Math.abs(await position() - dragged) <= 2);
  await send('click', { target: { identifier: 'workspace-divider' } });
  await key('Left');
  await waitFor('keyboard resize', 5000, async () => (await position()) < dragged);
  const resized = await position();
  await key('Return');
  await waitFor('focused restore', 5000, async () => (await find('pane-2-restore'))?.focused);
  await key('Return');
  await waitFor('focused divider', 5000, async () => (await divider())?.focused);
  assert.ok(Math.abs(await position() - resized) <= 2);
  await fixture.restart();
  await waitFor('restored divider', 10000, async () => Math.abs(await position() - resized) <= 2);
}, { prepare }));

test('native-split-nested-widths', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  await waitFor('restored journal', 15000, async () => (await send('state')).journalsStatus === 'loaded');
  await send('wait');
  const { nodes } = await send('tree', { visible: true });
  const [a, b, c] = [2, 5, 3].map(id => nodes.find(n => n.identifier === `leaf-${id}`).rect);
  assert.ok(a.x + a.width <= b.x && b.x + b.width <= c.x);
  assert.ok(Math.abs(a.width - b.width) <= 2);
}, { prepare: dir => {
  prepare(dir, true);
  return { LOGSEQ_WIDTH: '1600' };
} }));

test('native-split-repeat-right', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  const click = identifier => send('click', { target: { identifier } });
  const select = async (id, title) => {
    await click(`pane-${id}-split`);
    await send('wait', { cmdkQuery: '' });
    await send('type', { text: title });
    await send('wait', { cmdkQuery: title });
    await send('key', { key: 'Return' });
  };
  const revealed = async (id, title) => {
    const nodes = await visible();
    const port = nodes.find(n => n.identifier === 'workspace-panes')?.rect;
    const pane = nodes.find(n => n.identifier === `leaf-${id}`)?.rect;
    return port && pane && paneTitle(nodes, id) === title &&
      pane.width >= port.width / 3 && Math.abs(pane.x + pane.width - port.x - port.width) < 3;
  };
  await waitFor('restored journal', 15000, async () => (await send('state')).journalsStatus === 'loaded');
  await click('pane-3-split');
  await send('wait', { cmdkQuery: '' });
  await send('key', { key: 'Escape' });
  await waitFor('cancel returns to the split button', 5000, async () =>
    (await visible()).some(n => n.identifier === 'pane-3-split' && n.focused));
  await select(3, 'Task');
  await waitFor('third pane beside journal', 5000, () => revealed(5, 'Task'));
  await select(5, 'Property');
  await waitFor('fourth pane fully visible', 5000, () => revealed(7, 'Property'));
  await fixture.restart();
  await waitFor('restored rightmost pane', 15000, () => revealed(7, 'Property'));
  await click('pane-7-close');
  await waitFor('neighbor focused after close', 5000, async () =>
    (await send('state')).page?.title === 'Task' && await revealed(5, 'Task'));
}, { prepare: dir => {
  prepare(dir);
  return { LOGSEQ_WIDTH: '900' };
} }));

test('native-journal-first-input', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const add = await waitFor('journal placeholder', 15000, async () =>
    (await send('state')).journalsStatus === 'loaded' &&
    (await send('tree', { visible: true })).nodes.find(n => n.parentBlockUuid));
  await send('click', { target: { id: add.id } });
  await send('type', { text: 'Keep this' });
  await send('key', { key: 'Left' });
  await send('wait');
  const before = (await send('state')).editing;
  assert.equal(before?.text, 'Keep this');
  assert.equal(before.caret, 8);
  await send('key', { key: 'k', modifiers: ['Meta'] });
  await send('wait', { cmdkQuery: '' });
  await send('key', { key: 'Escape' });
  await waitFor('journal editor restored', 5000, async () => {
    const editor = (await send('state')).editing;
    return editor?.uuid === before.uuid && editor.caret === before.caret;
  });
  await send('type', { text: 'X' });
  await send('wait');
  assert.equal((await send('state')).editing?.text, 'Keep thiXs');
}));
