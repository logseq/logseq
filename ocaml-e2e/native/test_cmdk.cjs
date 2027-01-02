const { test } = require('node:test');
const { randomUUID } = require('node:crypto');
const assert = require('node:assert/strict');
const { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } = require('node:fs');
const { dirname, join } = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');
const { createServer } = require('node:http');
const { fixtureText, request, waitFor, withHost } = require('./native_runtime.cjs');

const { han_grin: hanGrin } = require('../../test/fixtures/unicode.json');
const mod = process.platform === 'darwin' ? 'Meta' : 'Ctrl';
let captureDir;

function prepare(dir, nested = false, ratio = 0.5, focus = 3, leftPayload = ['page', 'Contents'], rightPayload = ['home']) {
  // The saved split has Contents on the left and focus on the right journal.
  const pane = (id, payload) => ({ leaf: { id, payload, scroll: 0, back: [], fwd: [] } });
  const contents = pane(2, leftPayload);
  const left = nested ? { split: { id: 6, dir: 'h', ratio: 0.5,
    a: contents, b: pane(5, ['page', 'Task']) } } : contents;
  const root = { split: { id: 4, dir: 'h', ratio, a: left, b: pane(3, rightPayload) } };
  const layout = {
    version: 2, active_ws: 1, next_id: nested ? 7 : 5, next_z: 1, strip: [],
    workspaces: [{ ws_id: 1, focus, zoomed: 0, root, floating: [] }],
  };
  writeFileSync(join(dir, 'state', 'ui-state.json'), JSON.stringify({
    'ls-layout-state-v2-logseq_db_Demo': JSON.stringify(layout),
  }), { mode: 0o600 });
}

const paneTitle = (nodes, id) => {
  const title = nodes.find(node => node.identifier === `pane-${id}-title`);
  return title && nodes.find(node => node.text && node.id !== title.id &&
    node.rect.x >= title.rect.x && node.rect.x < title.rect.x + title.rect.width &&
    node.rect.y >= title.rect.y && node.rect.y < title.rect.y + title.rect.height)?.text;
};
const splitInput = send => waitFor('focused search in the new pane', 5000, async () => {
  const { nodes } = await send('tree', { visible: true });
  assert.ok(!nodes.some(n => n.identifier === 'cmdk-input'));
  return nodes.find(n => n.identifier?.startsWith('split-search-') && n.focused);
});

const splitQuery = async (send, title) => {
  const input = await splitInput(send);
  const id = input.identifier.slice('split-search-'.length);
  await send('type', { text: title });
  await waitFor('split result ' + title, 5000, async () => {
    const { nodes } = await send('tree', { visible: true });
    return nodes.find(n => n.identifier === `split-result-${id}-0` &&
      (n.text === title || n.label === title));
  });
  return id;
};

const openBrowser = async send => {
  await send('click', { target: { identifier: 'split-add' } });
  const id = await splitQuery(send, 'Browser');
  await send('key', { key: 'Return' });
  return { id, control: name => `browser-${id}-${name}` };
};

const savedBrowserUrl = dir => {
  const values = JSON.parse(readFileSync(join(dir, 'state/ui-state.json'), 'utf8'));
  const layout = JSON.parse(values['ls-layout-state-v2-logseq_db_Demo']);
  return layout.workspaces[0].root.split.b.leaf.payload[1];
};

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
    await send('key', { key, modifiers: [mod] });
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
  await send('click', { target: { identifier: 'pane-2-forward' } });
  await waitFor('pane Forward to Task', 10000, async () => (await send('state')).page?.uuid === page.uuid);
  await shortcut(']');
  await waitFor('Forward to All Pages', 10000, async () => (await send('state')).route === '/all-pages');
}, { prepare }));

test('native control accepts input while a palette wait is pending', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  await waitFor('journal', 15000, async () => (await send('state')).journalsStatus === 'loaded');
  await send('key', { key: 'k', modifiers: [mod] });
  await send('wait', { cmdkQuery: '' });
  await Promise.all([
    send('wait', { cmdkQuery: 'Contents' }),
    send('type', { text: 'Contents' }),
  ]);
}));

test('native-workspace-number', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const active = async () => (await send('tree', { visible: true })).nodes
    .find(n => /^ws-\d+$/.test(n.identifier) && n.dataAttrs.includes('aria-current\x1fpage'))?.identifier;
  await waitFor('last workspace', 10000, async () => await active() === 'ws-10');
  const note = await waitFor('journal block', 10000, async () =>
    (await send('tree', { visible: true })).nodes.find(n => n.parentBlockUuid));
  await send('click', { target: { id: note.id } });
  await waitFor('journal editor', 5000, async () => (await send('state')).editing);
  for (const digit of '123456789') {
    await send('key', { key: digit, modifiers: [mod] });
    await send('wait');
    assert.equal(await active(), digit === '9' ? 'ws-10' : 'ws-' + digit, 'mod+' + digit);
  }
}, { prepare(dir) {
  const workspaces = Array.from({ length: 10 }, (_, index) => ({
    ws_id: index + 1, focus: 11 + index, zoomed: 0, floating: [],
    root: { leaf: { id: 11 + index, payload: ['home'], scroll: 0, back: [], fwd: [] } },
  }));
  writeFileSync(join(dir, 'state', 'ui-state.json'), JSON.stringify({
    'ls-layout-state-v2-logseq_db_Demo': JSON.stringify({
      version: 2, active_ws: 10, next_id: 21, next_z: 1, strip: [], workspaces,
    }),
  }), { mode: 0o600 });
} }));

function outlineFixture(send, repo) {
  const kw = kw => ({ kw });
  const op = kw('insert-blocks');
  const opts = { map: [[kw('outliner-op'), op], [kw('sibling?'), false], [kw('keep-uuid?'), true]] };
  const block = (uuid, title) => ({ map: [['block/uuid', uuid], ['block/title', title]] });
  const insert = (parent, blocks) => send('invoke', {
    name: 'thread-api/apply-outliner-ops', args: [repo, [[op, [blocks, parent, opts]]], opts],
  });
  return { block, insert };
}

test('focused block navigation keeps the journal fold when reusing a pane', () => withHost(async fixture => {
  const send = (op, args) => request(fixture, op, args);
  const nodes = async () => (await send('tree', { visible: true })).nodes;
  const { repo, journals: [journal] } = await waitFor('journal', 15000, async () => {
    const state = await send('state');
    return state.journals.length && state;
  });
  const { block, insert } = outlineFixture(send, repo);
  const root = { uuid: randomUUID() };
  const folded = block(root, fixtureText('Planning retreat'));
  folded.map.push(['block/collapsed?', true]);
  await insert({ uuid: journal.uuid }, [folded]);
  await insert(root, [block({ uuid: randomUUID() }, fixtureText('Arrange catering'))]);
  const click = identifier => send('click', { target: { identifier } });
  const find = text => waitFor(text, 5000, async () => (await nodes()).find(n => n.text === text));
  const split = async () => {
    await click('split-add');
    await splitInput(send);
    await waitFor('root in left pane', 5000, async () =>
      (await nodes()).some(n => n.identifier === 'pane-2-ls-block-' + root.uuid));
  };

  await send('navigate', { path: '#/page/' + root.uuid });
  await find(fixtureText('Arrange catering'));
  await split();
  await find(journal.title);
  await find(fixtureText('Arrange catering'));
  await click('pane-3-close');
  await waitFor('single pane', 5000, async () => !(await nodes()).some(n => n.identifier === 'pane-2-close'));
  await send('click', { target: { id: (await find(journal.title)).id } });
  await waitFor('journal page', 5000, async () => (await send('state')).page?.uuid === journal.uuid);
  await find(fixtureText('Planning retreat'));
  const foldedInJournal = async () => !(await nodes()).some(n => n.text === fixtureText('Arrange catering'));
  assert.ok(await foldedInJournal());
  await split();
  assert.ok(await foldedInJournal(), 'Zooming must not unfold the original block in the journal pane');
  await click('control-' + root.uuid);
  await find(fixtureText('Arrange catering'));
}));

for (const [surface, tiled, selection] of [
  ['main editor', false, false],
  ['pane editor', true, false],
  ['pane selection', true, true],
]) {
  test('focused block navigation in ' + surface, () => withHost(async fixture => {
    const send = (op, args) => request(fixture, op, args);
    const nodes = async () => (await send('tree', { visible: true })).nodes;
    const { repo, journals } = await waitFor('journal', 15000, async () => {
      const state = await send('state');
      return state.journals.length && state;
    });
    const { block, insert } = outlineFixture(send, repo);
    const parent = { uuid: randomUUID() }, root = { uuid: randomUUID() };
    await insert({ uuid: journals[0].uuid }, [block(parent, fixtureText('Research notes'))]);
    await insert(parent, [block(root, fixtureText('Working outline'))]);
    const count = 40;
    const title = i => 'Project note ' + i;
    const ids = Array.from({ length: count }, () => ({ uuid: randomUUID() }));
    await insert(root, ids.map((id, i) => block(id, title(i + 1))));
    if (tiled) {
      await waitFor('split pane', 5000, async () => (await nodes()).some(n => n.identifier === 'pane-2-minimize'));
      await send('click', { target: { identifier: 'pane-2-minimize' } });
    }
    await send('navigate', { path: '#/page/' + root.uuid });
    const find = text => waitFor(text, 5000, async () => (await nodes()).find(n => n.text === text));
    const key = key => send('key', { key });
    const crumb = await find(fixtureText('Research notes'));
    if (!tiled) {
      // With no prior selection, Up should mount and reveal the last child.
      await key('Up');
      await find(title(count));
      assert.deepEqual((await send('state')).selected, [ids.at(-1).uuid]);
      await key('Escape');
      await key('Down');
      await find(fixtureText('Research notes'));
      assert.deepEqual((await send('state')).selected, [root.uuid]);
    }
    const steady = await find(title(4));
    await send('click', { target: { id: (await find(title(1))).id } });
    const at = i => waitFor(title(i), 5000, async () => {
      const state = await send('state');
      return selection ? state.selected.includes(ids[i - 1].uuid) : state.editing?.text === title(i);
    });
    await waitFor('first editor', 5000, async () => (await send('state')).editing?.text === title(1));
    if (selection) await key('Escape');
    await at(1);
    await key('Down');
    await at(2);
    assert.equal((await find(title(4))).rect.y, steady.rect.y);
    for (let i = 2; i < count; i++) await key('Down');
    await at(count);
    const { rect: port } = (await nodes()).find(n => n.identifier === 'main-content-container');
    const last = await find(title(count));
    assert.ok(last.rect.y + last.rect.height * 2 <= port.y + port.height, 'Keep space after the final block');
    for (let i = 0; i < count; i++) await key('Up');
    await waitFor('focused root', 5000, async () => {
      const state = await send('state');
      return selection ? state.selected.includes(root.uuid) : state.editing?.text === fixtureText('Working outline');
    });
    const restored = await find(fixtureText('Research notes'));
    assert.equal(restored.rect.y, crumb.rect.y);
    await send('click', { target: { id: restored.id } });
    await waitFor('parent block', 5000, async () => (await send('state')).page?.uuid === parent.uuid);
  }, tiled ? { prepare: dir => prepare(dir) } : {}));
}

test('native workspace opens the requested page over a saved Pages tab', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  const { repo, journals: [journal] } = await waitFor('journal in the focused pane', 15000, async () => {
    const state = await send('state');
    return state.journals?.length && (await visible()).some(n => n.identifier === 'pane-2-minimize') && state;
  });
  await send('click', { target: { identifier: 'pane-2-minimize' } });
  await waitFor('minimized Contents', 5000, async () =>
    (await visible()).some(n => n.identifier === 'pane-thumb-2'));
  await send('navigate', { path: '#/all-pages' });
  await waitFor('saved Pages tab', 5000, () => {
    const values = JSON.parse(readFileSync(join(dirname(fixture.socketPath), 'state/ui-state.json'), 'utf8'));
    const layout = JSON.parse(values['ls-layout-state-v2-' + repo]);
    return layout.workspaces[0].root.leaf?.payload[1] === 'all-pages';
  });

  // Replay the child window's launch argument with the same graph and saved layout.
  await fixture.restart({
    initialHash: '#/?graph-repo=' + encodeURIComponent(repo) + '&page=' + journal.uuid,
    expectedRoute: '/page/' + journal.uuid,
  });
  await waitFor('requested page entity after restart', 5000, async () =>
    (await send('state')).page?.uuid === journal.uuid);
  await waitFor('requested page in the restored tab', 5000, async () =>
    (await visible()).some(n => n.text === journal.title + ' · Contents'));
}, { prepare }));

test('native workspace tabs keep independent destinations and history', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const shortcut = key => send('key', { key, modifiers: [mod] });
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
  await click('pane-2-back');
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
      return current.route === path && (!repo || current.repo === repo)
        && (path !== '/page/Task' || current.page?.title === 'Task');
    });
    // An unresolved block anchor can keep the host painting after the page has loaded.
    if (!(await state()).routeAnchor) await send('wait');
  };
  const navigate = async path => {
    await send('navigate', { path: '#' + path });
    await at(path.split('?')[0]);
    const anchor = path.split('?anchor=')[1];
    if (anchor) await waitFor(anchor, 5000, async () => (await state()).routeAnchor === anchor);
  };
  await waitFor('the first journal', 15000, async () => (await state()).journals.length);
  await navigate('/page/Task?anchor=ls-block-first');
  await navigate('/page/Task?anchor=ls-block-second');
  await click('nav-back');
  await waitFor('previous block on Task', 5000, async () => (await state()).routeAnchor === 'ls-block-first');
  assert.equal((await state()).route, '/page/Task', 'Back first reveals the preceding block on Task');
  await click('nav-back');
  await at('/journals');

  await navigate('/graphs');
  await clickText('Demo', true);
  await at('/', 'logseq_db_Demo');
  await navigate('/graphs');
  await clickText('Create a new graph');
  await send('wait');
  await send('type', { text: fixtureText('TabGraph') });
  await clickText('Submit');
  await waitFor('a second graph', 15000, async () => (await state()).repo === 'logseq_db_' + fixtureText('TabGraph'));
  await send('wait');
  await navigate('/all-pages');
  await navigate('/page/Task');
  await click('nav-back');
  await at('/all-pages');
  if (!(await state()).leftSidebarOpen) await click('left-menu');
  await send('wait');
  await click('graph-selector');
  await clickText('Demo');
  // The chooser is transient rather than Demo's restorable destination.
  await at('/', 'logseq_db_Demo');
  await navigate('/graphs');
  await clickText(fixtureText('TabGraph'), true);
  await at('/all-pages', 'logseq_db_' + fixtureText('TabGraph'));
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
  await send('type', { text: fixtureText('From journal') + ' [[Foobar]]' });
  await key('Escape');
  const journals = (await visible()).find(n => n.identifier === 'journals');
  await waitFor('saved link', 5000, async () =>
    (await visible()).find(n => n.text === fixtureText('From journal') + ' '));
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
  const source = (await visible()).find(n => n.text === fixtureText('From journal') + ' ' && n.rect.x > journals.rect.x);
  const reference = await waitFor('reference row', 5000, async () =>
    (await visible()).find(n => n.text === fixtureText('From journal') + ' ' && n.rect.x < journals.rect.x));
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
  await send('type', { text: fixtureText('first') });
  await waitFor('page focus after first click', 5000, async () => (await send('state')).page?.uuid === page.uuid);
  assert.equal((await send('state')).editing?.text, fixtureText('first'));
  await checkPanels();
  await key('Return');
  await send('type', { text: fixtureText('second') });
  await key('Return');
  await checkPanels();
  await focus(3);
  await waitFor('back to journal', 5000, async () => (await send('state')).journalsStatus === 'loaded');
  await checkPanels();
  await focus(2);
  await waitFor('back to page', 5000, async () => (await send('state')).page?.uuid === page.uuid);
  await checkPanels();
  assert.deepEqual((await send('state')).page.blocks.map(b => b.title), [fixtureText('first'), fixtureText('second'), '']);

  await focus(3);
  await waitFor('journal before direct edit', 5000, async () => (await send('state')).journalsStatus === 'loaded');
  await click((await visible()).find(n => n.text === fixtureText('first')).id);
  await key('End');
  await send('type', { text: ' draft' });
  await waitFor('direct edit activates the page and appends the draft', 5000, async () => {
    const state = await send('state');
    return state.page?.uuid === page.uuid && state.editing?.text === fixtureText('first') + ' draft';
  });
  await checkPanels();
  await send('click', { target: { identifier: 'pane-2-back' } });
  await waitFor('pane history', 5000, async () => (await send('state')).page?.title === 'Contents');
  assert.equal((await send('state')).editing, null);
  await send('click', { target: { identifier: 'pane-2-forward' } });
  await waitFor('saved draft', 5000, async () => (await send('state')).page?.blocks[0]?.title === fixtureText('first') + ' draft');
  await fixture.restart();
  await waitFor('restored split page', 10000, async () => (await send('state')).page?.uuid === page.uuid);
  const add = await waitFor('inactive journal placeholder', 5000, async () =>
    (await visible()).find(n => n.parentBlockUuid === journal.parentBlockUuid));
  await click(add.id);
  await send('type', { text: fixtureText('after restart') });
  await waitFor('restored journal focus', 5000, async () => (await send('state')).journalsStatus === 'loaded');
  assert.equal((await send('state')).editing?.text, fixtureText('after restart'));
  assert.ok((await visible()).some(n => n.text === fixtureText('after restart')));
}, { prepare }));

const panesOn = nodes => nodes.filter(n => /^leaf-\d+$/.test(n.identifier ?? ''))
  .sort((a, b) => a.rect.x - b.rect.x);
const pointIn = ({ x, y, width, height }) => ({ x: x + width / 2, y: y + height / 2 });

test('native-split-wraps-page-properties', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  const { repo, journals } = await waitFor('journal', 15000, async () => {
    const state = await send('state');
    return state.journals.length && state;
  });
  const kw = kw => ({ kw });
  const map = fields => ({ map: Object.entries(fields).map(([key, value]) => [kw(key), value]) });
  const apply = (op, ...args) => send('invoke', {
    name: 'thread-api/apply-outliner-ops', args: [repo, [[kw(op), args]], map({ 'outliner-op': kw(op) })],
  });
  const first = 'a'.repeat(107), second = 'b'.repeat(46);
  for (const [name, value] of [['txtpro', first], ['txtpro2', second]]) {
    const ident = kw('user.property/' + name);
    await apply('upsert-property', ident, map({
      'logseq.property/type': kw('default'), 'db/cardinality': kw('db.cardinality/one'),
    }), map({ 'property-name': name }));
    await apply('create-property-text-block', { uuid: journals[0].uuid }, ident, value,
      map({ 'set-block-property?': true }));
  }
  await fixture.restart();
  const rows = async () => {
    const nodes = await visible();
    const rect = text => nodes.find(n => n.text === text)?.rect;
    const a = rect(first), b = rect(second), add = rect('Add property');
    return a && b && add && { a, b, add };
  };
  const wide = await waitFor('restored page properties', 15000, rows);
  const divider = async () => (await visible()).find(n => n.identifier === 'pane-divider-2').rect;
  const resize = async x => {
    const at = pointIn(await divider());
    await send('drag', { x1: at.x, y1: at.y, x2: x, y2: at.y, steps: 12, holdMs: 60 });
    await waitFor('resized journal', 5000, async () => Math.abs(pointIn(await divider()).x - x) <= 3);
    return rows();
  };
  const start = pointIn(await divider()).x;
  const narrow = await resize(start + 360);
  assert.ok(narrow.a.height >= 3 * wide.a.height);
  assert.ok(narrow.b.height > wide.b.height);
  assert.ok(narrow.b.y >= narrow.a.y + narrow.a.height);
  assert.ok(narrow.add.y >= narrow.b.y + narrow.b.height);
  assert.deepEqual(await resize(start), wide);
}, { prepare }));

test('native-split-divider-resizes-and-puts-a-pane-away', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  const find = async identifier => (await visible()).find(n => n.identifier === identifier);
  const key = key => send('key', { key });
  const divider = () => find('pane-divider-2');
  const position = async () => (await divider())?.rect.x;
  await focusContents(send);
  const x = await position();
  const at = pointIn((await divider()).rect);
  await send('drag', { x1: at.x, y1: at.y, x2: at.x + 80, y2: at.y, steps: 8, holdMs: 50 });
  await waitFor('divider drag', 5000, async () => Math.abs(await position() - x - 80) <= 3);
  await send('click', { target: { identifier: 'pane-divider-2' } });
  await key('Left');
  await waitFor('keyboard resize', 5000, async () => (await position()) < x + 70);
  const resized = await position();
  await delay(400); // Widths are saved once the drag settles.
  await fixture.restart();
  await waitFor('restored divider', 10000, async () => Math.abs(await position() - resized) <= 2);
  await send('click', { target: { identifier: 'pane-divider-2' } });
  await key('Return');
  await waitFor('balanced panes', 5000, async () => Math.abs(await position() - x) <= 2);
  const edge = pointIn((await divider()).rect);
  const last = (await find('leaf-3')).rect;
  await send('drag', { x1: edge.x, y1: edge.y, x2: last.x + last.width - 20, y2: edge.y, steps: 20, holdMs: 50 });
  await waitFor('minimized journal', 5000, async () => {
    const nodes = await visible();
    return !panesOn(nodes).length && nodes.some(n => n.identifier === 'pane-thumb-3');
  });
  await send('click', { target: { identifier: 'pane-thumb-3' } });
  await waitFor('journal back on the right', 5000, async () =>
    panesOn(await visible()).map(n => n.identifier).join() === 'leaf-2,leaf-3');
}, { prepare }));

test('native-split-panes-move-by-their-handle', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  const order = async () => panesOn(await visible()).map(n => n.identifier).join();
  const center = async identifier => pointIn((await visible()).find(n => n.identifier === identifier).rect);
  const drag = async (from, to) => {
    const { x: x1, y: y1 } = await center(from);
    await send('drag', { x1, y1, x2: to.x, y2: to.y, steps: 16, holdMs: 80 });
    await send('wait');
  };
  await focusContents(send);
  assert.equal(await order(), 'leaf-2,leaf-3');
  const right = await center('leaf-3');
  await drag('pane-2-grip', right);
  await waitFor('reordered panes', 5000, async () => (await order()) === 'leaf-3,leaf-2');
  const tab = await center('ws-1');
  await drag('pane-2-grip', { x: tab.x + 260, y: tab.y });
  await waitFor('the pane in its own tab', 5000, async () => {
    const nodes = await visible();
    return !panesOn(nodes).length && nodes.filter(n => /^ws-\d+$/.test(n.identifier ?? '')).length === 2;
  });
  assert.equal((await send('state')).page?.title, 'Contents');
  const own = (await visible()).filter(n => /^ws-\d+$/.test(n.identifier ?? ''))
    .sort((a, b) => b.rect.x - a.rect.x)[0].identifier;
  await drag(own, right);
  await waitFor('the tab back in the split', 5000, async () => (await order()) === 'leaf-3,leaf-2');
}, { prepare }));

test('native-split-caret-is-painted', { skip: process.platform !== 'darwin' }, () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const pixels = capturePixels(fixture);
  await focusContents(send);
  // Adding a pane runs the motion that hides the caret.
  await send('click', { target: { identifier: 'split-add' } });
  await splitQuery(send, 'Task');
  await send('key', { key: 'Return' });
  await delay(900);
  const { nodes } = await send('tree', { visible: true });
  await send('click', { target: { id: nodes.find(n => n.parentBlockUuid).id } });
  await send('type', { text: 'abc' });
  // Let scrollbars and hover effects finish. Only the caret still changes then.
  await delay(2500);
  const first = await pixels();
  await waitFor('the caret to blink off or on', 3000, async () => !first.equals(await pixels()));
  await waitFor('the caret to return', 3000, async () => first.equals(await pixels()));
}, { prepare: dir => {
  prepare(dir);
  captureDir = dir;
  return { LUI_GPU: 'cocoa', LOGSEQ_NATIVE_TREEDUMP: '1', LOGSEQ_NATIVE_SCENE_CAPTURE: join(dir, 'scene') };
} }));

test('native-split-minimize-keeps-the-other-pane', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  // The tab and the pane header repeat the title above the page.
  const heading = async () => (await visible()).filter(n => n.text === 'Contents')
    .sort((a, b) => b.rect.y - a.rect.y)[0]?.id;
  await focusContents(send);
  const before = await waitFor('Contents heading', 5000, heading);
  const steps = [['pane-3-minimize', 'pane-thumb-3'], ['pane-thumb-3', 'leaf-3'], ['pane-3-close', 'single-pane']];
  for (const [press, shown] of steps) {
    await send('click', { target: { identifier: press } });
    await waitFor(shown, 5000, async () => (await visible()).some(n => n.identifier === shown));
    await delay(700);
    assert.equal(await heading(), before, `${press} mounts the other page again`);
  }
}, { prepare }));

async function typeInEmptyRow(send, visible, text) {
  const uuid = await waitFor(`mounted editor for ${text}`, 5000, async () => {
    const { editing } = await send('state');
    if (editing?.text !== '') return false;
    return (await visible()).some(n => n.identifier === 'editor-edit-block-' + editing.uuid) && editing.uuid;
  });
  await send('type', { text });
  await waitFor(`typed ${text}`, 5000, async () => {
    const { editing } = await send('state');
    assert.equal(editing?.uuid, uuid, `Typing ${text} keeps the active row`);
    return editing.text === text;
  });
}

test('native-split-keeps-folded-blocks', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  const shows = async text => (await visible()).some(n => n.text === text);
  const click = async identifier => { await send('click', { target: { identifier } }); await delay(900); };
  const key = async (key, modifiers = []) => { await send('key', { key, modifiers }); await delay(300); };
  await focusContents(send);
  // Fold a block on each page, one of them in the journal.
  for (const [pane, parent, child] of [[2, 'page parent', 'page child'], [3, 'day parent', 'day child']]) {
    await click(`pane-${pane}-title`);
    const { rect } = (await visible()).find(n => n.identifier === `leaf-${pane}`);
    const add = (await visible()).find(n => n.parentBlockUuid && n.rect.x > rect.x && n.rect.x < rect.x + rect.width);
    await send('click', { target: { id: add.id } });
    await typeInEmptyRow(send, visible, parent);
    await key('Return');
    await typeInEmptyRow(send, visible, child);
    await key('Tab');
    await waitFor(child, 5000, () => shows(child));
    await key('Up');
    await key('Up', ['Meta']);
    await waitFor(`${child} to fold`, 5000, async () => !(await shows(child)));
    await key('Escape');
    await delay(600);
  }
  // A restart forgets the folds of this session and keeps the stored ones.
  await fixture.restart();
  await waitFor('both panes', 15000, async () => await shows('page parent') && await shows('day parent'));
  const folded = async step => {
    assert.ok(!(await shows('page child')), `${step} unfolds the page`);
    assert.ok(!(await shows('day child')), `${step} unfolds the journal`);
  };
  await delay(900);
  await folded('Reloading');
  for (const step of ['pane-2-title', 'pane-3-title', 'pane-3-minimize', 'pane-thumb-3',
                      'pane-2-minimize', 'pane-thumb-2', 'pane-3-close']) {
    await click(step);
    await folded(step);
  }
}, { prepare }));

test('native-escape-clears-the-block-selection', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  const key = async (key, modifiers = []) => { await send('key', { key, modifiers }); await delay(250); };
  const selected = async () => (await send('state')).selected.length;
  await waitFor('journal', 15000, async () => (await send('state')).journalsStatus === 'loaded');
  const add = await waitFor('journal row', 5000, async () => (await visible()).find(n => n.parentBlockUuid));
  await send('click', { target: { id: add.id } });
  for (const text of ['one', 'two', 'three']) {
    await send('type', { text });
    await key('Return');
  }
  await key('Escape');
  await key('Escape');
  const check = async place => {
    const rows = (await visible()).filter(n => ['one', 'two', 'three'].includes(n.text))
      .sort((a, b) => a.rect.y - b.rect.y);
    const [first, last] = [rows[0].rect, rows[2].rect];
    await send('drag', { x1: first.x + 6, y1: first.y + first.height / 2,
      x2: last.x + 20, y2: last.y + last.height / 2, steps: 12, holdMs: 60 });
    await waitFor(`selection in ${place}`, 5000, async () => await selected() === 3);
    await delay(500);
    await key('Escape');
    assert.equal(await selected(), 0, `One Escape clears the selection in ${place}`);
  };
  await check('a page');
  await send('click', { target: { identifier: 'split-add' } });
  await splitQuery(send, 'Contents');
  await send('key', { key: 'Return' });
  await delay(1200);
  await send('click', { target: { identifier: 'pane-2-title' } });
  await delay(600);
  await check('a pane');
}));

test('native-split-selects-in-any-pane', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  const find = async identifier => (await visible()).find(n => n.identifier === identifier);
  const key = async key => { await send('key', { key }); await delay(250); };
  const click = async identifier => { await send('click', { target: { identifier } }); await delay(700); };
  await focusContents(send);
  // One page shows its history in the header. Panes have their own.
  assert.equal(await find('nav-back'), undefined);
  assert.equal(await find('nav-fwd'), undefined);
  const texts = { 2: ['page a', 'page b', 'page c'], 3: ['day a', 'day b', 'day c'] };
  for (const pane of [2, 3]) {
    await click(`pane-${pane}-title`);
    const { rect } = await find(`leaf-${pane}`);
    const add = (await visible()).find(n => n.parentBlockUuid && n.rect.x > rect.x && n.rect.x < rect.x + rect.width);
    await send('click', { target: { id: add.id } });
    for (const text of texts[pane]) {
      await typeInEmptyRow(send, visible, text);
      // Let the row insertion settle before sending input to the next editor.
      const { frame } = await send('key', { key: 'Return' });
      await send('wait', { afterFrame: frame });
    }
    await key('Escape');
    await key('Escape');
  }
  // The journal has focus now. Start in the other pane, then come back.
  for (const pane of [2, 3]) {
    const rows = await waitFor(`three rows in pane ${pane}`, 5000, async () => {
      const nodes = await visible();
      const matches = texts[pane].map(text => nodes.find(n => n.text === text));
      return matches.every(Boolean) && matches.sort((a, b) => a.rect.y - b.rect.y);
    });
    const [first, last] = [rows[0].rect, rows[2].rect];
    await send('drag', { x1: first.x + 6, y1: first.y + first.height / 2,
      x2: last.x + 20, y2: last.y + last.height / 2, steps: 12, holdMs: 60 });
    await delay(800);
    assert.equal((await send('state')).selected.length, 3, `One drag selects in pane ${pane}`);
    const bar = await find('sb-cpy');
    const { rect } = await find(`leaf-${pane}`);
    assert.ok(bar && bar.rect.x > rect.x && bar.rect.x < rect.x + rect.width, `The action bar opens in pane ${pane}`);
    await key('Escape');
    assert.equal(await find('sb-cpy'), undefined);
  }
  await send('key', { key: 'Left', modifiers: [mod, 'Alt'] });
  await waitFor('left pane', 5000, async () => (await send('state')).page?.title === 'Contents');
  await key('Down');
  const snapshot = await send('state');
  assert.deepEqual(snapshot.selected, [snapshot.page.blocks[0].uuid]);
  await send('key', { key: 'K', modifiers: [mod] });
  await send('wait', { cmdkQuery: '' });
  for (const arrow of ['Down', 'Right', 'Up', 'Left', 'End', 'Home', 'PageUp', 'PageDown']) {
    await key(arrow);
    assert.deepEqual((await send('state')).selected, snapshot.selected);
  }
  await key('Escape');
  await key('Escape');
  await click('pane-3-minimize');
  assert.ok(await find('nav-back'));
}, { prepare }));

async function splitEditor(fixture) {
  const send = (op, args) => request(fixture, op, args);
  const state = () => send('state');
  const key = (key, modifiers = []) => send('key', { key, modifiers });
  const edit = async (pane, text) => {
    const button = await waitFor('add block in pane ' + pane, 5000, async () => {
      const { nodes } = await send('tree', { visible: true });
      const rect = nodes.find(n => n.identifier === 'leaf-' + pane)?.rect;
      return rect && nodes.find(n => n.parentBlockUuid &&
        n.rect.x > rect.x && n.rect.x < rect.x + rect.width);
    });
    await send('click', { target: { id: button.id } });
    const { uuid } = await waitFor('new editor', 5000, async () => {
      const { editing } = await state();
      return editing?.scope === 'pane-' + pane && editing.text === '' && editing;
    });
    await send('type', { text });
    await key('Left');
    await waitFor('caret before final character', 5000, async () => {
      const { editing } = await state();
      return editing?.text === text && editing.caret === Buffer.byteLength(text) - 1;
    });
    return uuid;
  };
  await waitFor('journal', 15000, async () => (await state()).journalsStatus === 'loaded');
  return { send, state, key, edit };
}

test('pane shortcuts restore each block and caret before accepting input', () => withHost(async fixture => {
  const { send, state, key, edit } = await splitEditor(fixture);
  const right = await edit(3, hanGrin + 'R');
  await key('Left', [mod, 'Alt']);
  await waitFor('Contents', 5000, async () => (await state()).page?.title === 'Contents');
  const left = await edit(2, 'left');
  for (const [direction, uuid, expected] of [['Right', right, hanGrin + 'XR'], ['Left', left, 'lefXt']]) {
    await key(direction, [mod, 'Alt']);
    await waitFor('restored editor ' + direction, 5000, async () => (await state()).editing?.uuid === uuid);
    await send('wait');
    const { nodes } = await send('tree');
    const editors = nodes.filter(n => n.identifier?.startsWith('editor-edit-block-'));
    assert.deepEqual(editors.map(n => n.identifier), ['editor-edit-block-' + uuid]);
    if (direction === 'Right') {
      await key('Left', [mod, 'Alt']);
      await key('Right', [mod, 'Alt']);
      await waitFor('return before the other pane finished loading', 5000,
        async () => (await state()).editing?.uuid === uuid);
    }
    await send('type', { text: 'X' });
    await waitFor('insertion at restored caret', 5000, async () => (await state()).editing?.text === expected);
  }
}, { prepare }));

test('pane shortcuts restore the latest edit on an immediate round trip', () => withHost(async fixture => {
  const { send, state, key, edit } = await splitEditor(fixture);
  const uuid = await edit(3, 'Hello');
  for (const text of ['HellXo', 'HellXXo', 'HellXXXo']) {
    await send('type', { text: 'X' });
    await key('Left', [mod, 'Alt']);
    await key('Right', [mod, 'Alt']);
    await waitFor('latest edit after switching back', 5000, async () => {
      const { editing } = await state();
      return editing?.uuid === uuid && editing.text === text && editing.caret === text.length - 1;
    });
  }
}, { prepare }));

test('pane shortcuts restore the embedded occurrence instead of its source row', () => withHost(async fixture => {
  const { send, key, state } = await splitEditor(fixture);
  const { repo, journals: [journal] } = await state();
  const { block, insert } = outlineFixture(send, repo);
  const source = { uuid: randomUUID() };
  const prefix = fixtureText('Source') + ' tex';
  await insert({ uuid: journal.uuid }, [block(source, prefix + 't')]);
  const { wire } = await send('invoke', {
    name: 'thread-api/get-blocks', args: [repo, [{ map: [[{ kw: 'id' }, source]] }]],
  });
  const field = (obj, name) => obj.map.find(([key]) => key.kw === name)[1];
  const host = { uuid: randomUUID() };
  const link = block(host, '');
  link.map.push(['block/link', field(field(wire[0], 'block'), 'db/id')]);
  await insert({ uuid: journal.uuid }, [link]);
  await fixture.restart();
  const row = await waitFor('embed before the original row', 5000, async () => {
    const { nodes } = await send('tree', { visible: true });
    const rows = nodes.filter(n => n.text === prefix + 't');
    return rows.length === 2 && rows[0];
  });
  await send('click', { target: { id: row.id } });
  const editor = await waitFor('editing the embed', 5000, async () => {
    const { editing } = await state();
    return editing?.scope.includes(host.uuid) && editing;
  });
  await send('wait');
  await key('Left');
  await key('Left', [mod, 'Alt']);
  await waitFor('Contents', 5000, async () => (await state()).page?.title === 'Contents');
  await key('Right', [mod, 'Alt']);
  await waitFor('same embedded row', 5000, async () => {
    const { editing } = await state();
    return editing?.scope === editor.scope && editing.uuid === source.uuid && editing.caret === editor.caret - 1;
  });
  await send('wait');
  await send('type', { text: 'X' });
  await waitFor('typing in the embed', 5000, async () => (await state()).editing?.text === prefix + 'Xt');
}, { prepare }));

test('native shortcuts ignore legacy UI state when global bindings are missing', () => withHost(async fixture => {
  const state = () => request(fixture, 'state');
  await waitFor('journal', 15000, async () => (await state()).journalsStatus === 'loaded');
  const open = (await state()).leftSidebarOpen;
  await request(fixture, 'key', { key: 'F9' });
  await request(fixture, 'wait');
  assert.equal((await state()).leftSidebarOpen, open);
}, { prepare(dir) {
  writeFileSync(join(dir, 'state', 'ui-state.json'), JSON.stringify({
    'ls-shortcuts': '{:ui/toggle-left-sidebar ["f9"]}',
  }));
} }));

test('block zoom, zoom out and history back keep typing in the active pane', () => withHost(async fixture => {
  const { send, state, key, edit } = await splitEditor(fixture);
  const uuid = await edit(3, '  # world');
  const zoomed = '/page/' + uuid;
  for (const [shortcut, modifier, entering, text] of [
    ['Right', 'Alt', true, 'worlXd'], ['Left', 'Alt', false, 'worlXXd'],
    ['Right', 'Alt', true, 'worlXXXd'], ['[', mod, false, 'worlXXXXd'],
  ]) {
    await key(shortcut, [modifier]);
    await waitFor('zoom navigation ' + shortcut, 5000, async () => ((await state()).route === zoomed) === entering);
    await send('wait');
    assert.equal((await state()).editing?.uuid, uuid);
    await send('type', { text: 'X' });
    await waitFor('typing after ' + shortcut, 5000, async () => (await state()).editing?.text === text);
  }
}, { prepare(dir) {
  prepare(dir);
  const config = join(dir, '.logseq', 'config');
  mkdirSync(config, { recursive: true });
  writeFileSync(join(config, 'config.edn'), '{:shortcuts {:editor/zoom-in "alt+right" :editor/zoom-out "alt+left"}}');
} }));

test('native-split-create-page', () => withHost(async fixture => {
  const send = (op, args) => request(fixture, op, args);
  await waitFor('journal', 15000, async () => (await send('state')).journalsStatus === 'loaded');
  await send('click', { target: { identifier: 'split-add' } });
  const input = await splitInput(send);
  const title = fixtureText('New workspace reading notes');
  await send('type', { text: title });
  await waitFor('create page choice', 5000, async () => (await send('tree', { visible: true })).nodes
    .some(n => n.identifier?.startsWith('split-result-') && (n.label?.includes(title) || n.text?.includes(title))));
  await send('key', { key: 'Return' });
  await waitFor('new page in chosen split', 6000, async () => {
    const { nodes } = await send('tree', { visible: true });
    return nodes.some(n => n.identifier === 'leaf-2') &&
      paneTitle(nodes, input.identifier.slice('split-search-'.length)) === title;
  });
}));

test('native-split-same-page-twice', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  const find = async identifier => (await visible()).find(n => n.identifier === identifier);
  const key = async key => { await send('key', { key }); await delay(300); };
  await waitFor('journal', 15000, async () => (await send('state')).journalsStatus === 'loaded');
  await send('navigate', { path: '#/page/Contents' });
  // The rows of the journal stay on screen until the page has loaded.
  await waitFor('Contents', 10000, async () => (await send('state')).page?.title === 'Contents');
  // Use the same URL as the split search result, including the page UUID.
  const { uuid } = (await send('state')).page;
  const path = '#/page/' + uuid;
  const navigation = await send('navigate', { path });
  await send('wait', { afterFrame: navigation.frame });
  await waitFor('UUID route', 5000, async () => (await send('state')).route === path.slice(1));
  const add = await waitFor('Contents placeholder', 5000, async () =>
    (await visible()).find(n => n.parentBlockUuid === uuid));
  const click = await send('click', { target: { id: add.id } });
  await send('wait', { afterFrame: click.frame });
  for (const text of ['one', 'two']) {
    await typeInEmptyRow(send, visible, text);
    await key('Return');
  }
  await key('Escape');
  await key('Escape');
  await send('click', { target: { identifier: 'split-add' } });
  await splitQuery(send, 'Contents');
  await key('Return');
  await delay(1000);
  for (const pane of [2, 3, 2]) {
    const { rect } = await find(`leaf-${pane}`);
    const inside = node => node && node.rect.x >= rect.x && node.rect.x < rect.x + rect.width;
    const row = async text => (await visible()).find(n => n.text === text && inside(n));
    const [first, last] = [(await row('one')).rect, (await row('two')).rect];
    await send('drag', { x1: first.x + 6, y1: first.y + first.height / 2,
      x2: last.x + 20, y2: last.y + last.height / 2, steps: 12, holdMs: 60 });
    await delay(800);
    assert.equal((await send('state')).selected.length, 2);
    assert.ok(inside(await find('sb-cpy')), `The action bar opens in pane ${pane}`);
    await key('Escape');
    await send('click', { target: { id: (await row('two')).id } });
    await delay(400);
    assert.equal((await send('state')).editing?.scope, `pane-${pane}`);
    await key('Escape');
    await key('Escape');
  }
  const left = await find('leaf-2');
  const row = (await visible()).find(n => n.text === 'one' && n.rect.x < left.rect.x + left.rect.width);
  await send('click', { target: { id: row.id } });
  const editor = await waitFor('left editor', 5000, async () => {
    const { editing } = await send('state');
    return editing?.scope === 'pane-2' && editing;
  });
  const { frame } = await send('key', { key: 'Right', modifiers: [mod, 'Alt'] });
  await waitFor('left editor suspended', 5000, async () => !(await send('state')).editing);
  // State changes before the new pane's hit targets have been rendered.
  await send('wait', { afterFrame: frame });
  const right = (await visible()).find(n => n.text === 'one' && n.rect.x >= left.rect.x + left.rect.width);
  await send('click', { target: { id: right.id } });
  await waitFor('same block on the right', 5000, async () => {
    const { editing } = await send('state');
    return editing?.scope === 'pane-3' && editing.uuid === editor.uuid;
  });
  await send('type', { text: 'B' });
  await send('key', { key: 'Left', modifiers: [mod, 'Alt'] });
  await waitFor('same page in original pane', 5000, async () => {
    const { editing } = await send('state');
    return editing?.scope === editor.scope && editing.uuid === editor.uuid && editing.caret === editor.caret;
  });
  await send('type', { text: 'X' });
  await waitFor('both edits kept', 5000, async () => (await send('state')).editing?.text === 'oneXB');
}));

test('Journals pane and tab follow the graph date format after restart', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const { repo } = await waitFor('journal', 15000, async () => {
    const state = await send('state');
    return state.journals.length && state;
  });
  const kw = kw => ({ kw });
  const invoke = async (name, ...args) =>
    (await send('invoke', { name: 'thread-api/' + name, args: [repo, ...args] })).wire;
  const journal = await invoke('pull', '[:block/uuid]', kw('logseq.class/Journal'));
  const uuid = journal.map.find(([k]) => k.kw === 'block/uuid')[1];
  const op = kw('set-block-property');
  await invoke('apply-outliner-ops', [[op, [uuid, kw('logseq.property.journal/title-format'), 'yyyy-MM-dd']]],
    { map: [[kw('outliner-op'), op]] });
  await send('wait');
  await fixture.restart();
  const day = await waitFor('restored journal', 5000, async () => (await send('state')).journals[0]?.title);
  assert.match(day, /^\d{4}-\d{2}-\d{2}$/);
  await waitFor('journal date in the pane and tab', 5000, async () => {
    const { nodes } = await send('tree', { visible: true });
    return paneTitle(nodes, 3) === day && nodes.some(n => n.text === 'Contents · ' + day);
  });
}, { prepare }));

test('native-split-nested-widths', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  await waitFor('restored journal', 15000, async () => (await send('state')).journalsStatus === 'loaded');
  await send('wait');
  const [a, b, c] = panesOn((await send('tree', { visible: true })).nodes).map(n => n.rect);
  assert.ok(a.x + a.width <= b.x && b.x + b.width <= c.x);
  assert.ok(a.width >= 318 && b.width >= 318);
  const widths = async count => waitFor('visible panes', 5000, async () => {
    const panes = panesOn((await send('tree', { visible: true })).nodes);
    return panes.length === count && panes.map(n => n.rect.width);
  });
  for (const id of [5, 3]) {
    await send('click', { target: { identifier: 'pane-' + id + '-minimize' } });
    assert.equal((await widths(2))[0], a.width);
    await send('click', { target: { identifier: 'pane-thumb-' + id } });
    assert.deepEqual(await widths(3), [a.width, b.width, c.width]);
  }
}, { prepare: dir => {
  prepare(dir, true, 0.75);
  return { LOGSEQ_WIDTH: '1200' };
} }));

test('native split search leaves focus and proportions intact on cancel and restart', () =>
  withHost(async fixture => {
    const send = (op, fields = {}) => request(fixture, op, fields)
    const widths = async () => (await send('tree', { visible: true })).nodes
      .filter(n => /^leaf-\d+$/.test(n.identifier)).sort((a, b) => a.rect.x - b.rect.x)
      .map(n => n.rect.width)
    const restored = () => waitFor('original split and focus', 10000, async () => {
      const panes = await widths()
      return panes.length === 2 && panes[0] > 2 * panes[1] &&
        (await send('state')).route === '/page/Contents' && panes
    })
    const before = await restored()
    await send('click', { target: { identifier: 'split-add' } })
    await splitInput(send)
    await send('key', { key: 'Escape' })
    assert.deepEqual(await restored(), before)
    await send('click', { target: { identifier: 'split-add' } })
    await splitInput(send)
    await fixture.restart()
    assert.deepEqual(await restored(), before)
  }, { prepare: dir => {
    prepare(dir, false, 0.7, 2)
    return { LOGSEQ_WIDTH: '1320' }
  } }))

test('native-split-repeat-right', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  const click = identifier => send('click', { target: { identifier } });
  const select = async title => {
    await click('split-add');
    const id = await splitQuery(send, title);
    await send('key', { key: 'Return' });
    return id;
  };
  const revealed = async (id, title) => {
    const nodes = await visible();
    const port = nodes.find(n => n.identifier === 'workspace-panes')?.rect;
    const pane = nodes.find(n => n.identifier === `leaf-${id}`)?.rect;
    return port && pane && paneTitle(nodes, id) === title &&
      pane.width >= 318 && Math.abs(pane.x + pane.width - port.x - port.width) < 3;
  };
  await waitFor('restored journal', 15000, async () => (await send('state')).journalsStatus === 'loaded');
  await click('split-add');
  await splitInput(send);
  await send('key', { key: 'Escape' });
  await waitFor('cancel returns to the split button', 5000, async () =>
    (await visible()).some(n => n.identifier === 'split-add' && n.focused));
  const third = await select('Task');
  await waitFor('third pane beside journal', 5000, () => revealed(third, 'Task'));
  const fourth = await select('Property');
  await waitFor('fourth pane fully visible', 5000, () => revealed(fourth, 'Property'));
  await fixture.restart();
  await waitFor('restored rightmost pane', 15000, () => revealed(fourth, 'Property'));
  await click(`pane-${fourth}-close`);
  await waitFor('neighbor focused after close', 5000, async () =>
    (await send('state')).page?.title === 'Task' && await revealed(third, 'Task'));
}, { prepare: dir => {
  prepare(dir);
  return { LOGSEQ_WIDTH: '900' };
} }));

test('native-page-first-input', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const state = () => send('state');
  const add = (left = 0) => waitFor('add row', 5000, async () =>
    (await send('tree', { visible: true })).nodes.find(n => n.parentBlockUuid && n.rect.x >= left));
  // Type in the same moment as the click. Nothing may wait for the database.
  const enter = async (text, left) => {
    await send('click', { target: { id: (await add(left)).id } });
    for (const letter of text) await send('type', { text: letter });
    assert.equal((await state()).editing?.text, text);
    await delay(500);
    assert.equal((await state()).editing?.text, text, 'The stored row keeps the text');
    await send('key', { key: 'Escape' });
    const { frame } = await send('key', { key: 'Escape' });
    await send('wait', { afterFrame: frame });
  };
  const titles = blocks => blocks.map(b => b.title);
  const saved = (name, read, expected) => waitFor(name, 10000, async () =>
    JSON.stringify(read((await state()).page)) === JSON.stringify(expected));
  await waitFor('journal', 15000, async () => (await state()).journalsStatus === 'loaded');
  await send('navigate', { path: '#/page/Contents' });
  await waitFor('Contents', 10000, async () => (await state()).page?.title === 'Contents');
  await enter(fixtureText('first'));
  await enter(fixtureText('second'));
  await saved('page rows', page => titles(page.blocks), [fixtureText('first'), fixtureText('second')]);
  const { uuid } = (await state()).page.blocks[0];
  await send('navigate', { path: '#/page/' + uuid });
  await waitFor('zoomed block', 10000, async () => (await state()).page?.uuid === uuid);
  await enter('child');
  await saved('zoomed rows', page => titles(page.blocks[0].children), ['child']);
  await send('navigate', { path: '#/page/Contents' });
  await saved('one copy of each row', page => page && titles(page.blocks), [fixtureText('first'), fixtureText('second')]);
  await send('click', { target: { identifier: 'split-add' } });
  await splitQuery(send, fixtureText('second'));
  await send('key', { key: 'Return' });
  await delay(1200);
  const pane = (await send('tree', { visible: true })).nodes.find(n => n.identifier === 'leaf-3');
  await enter('pane child', pane.rect.x);
}));

test('native-journal-first-input loads slash choices once per popup', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const nodes = async () => (await send('tree', { visible: true })).nodes;
  const add = await waitFor('journal placeholder', 15000, async () =>
    (await nodes()).find(n => n.parentBlockUuid));
  await send('click', { target: { id: add.id } });
  const calls = () => readFileSync(join(dirname(fixture.socketPath), 'host.log'), 'utf8')
    .match(/invoke thread-api\/get-property-closed-values done/g)?.length ?? 0;
  const before = calls();
  for (const text of '/priority') await send('type', { text });
  await waitFor('priority choices', 5000, async () => (await nodes()).some(n => n.text === 'Priority High'));
  assert.equal(calls() - before, 2);
}, { prepare: () => ({ LOGSEQ_BOOT_TRACE: '1' }) }));

test('native-journal-first-input', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const add = await waitFor('journal placeholder', 15000, async () =>
    (await send('state')).journalsStatus === 'loaded' &&
    (await send('tree', { visible: true })).nodes.find(n => n.parentBlockUuid));
  await send('click', { target: { id: add.id } });
  const prefix = fixtureText('Keep') + ' thi';
  await send('type', { text: prefix + 's' });
  await send('key', { key: 'Left' });
  await send('wait');
  const before = (await send('state')).editing;
  assert.equal(before?.text, prefix + 's');
  assert.equal(before.caret, Buffer.byteLength(prefix));
  await send('key', { key: 'k', modifiers: [mod] });
  await send('wait', { cmdkQuery: '' });
  await send('key', { key: 'Escape' });
  await waitFor('journal editor restored', 5000, async () => {
    const editor = (await send('state')).editing;
    return editor?.uuid === before.uuid && editor.caret === before.caret;
  });
  await send('type', { text: 'X' });
  await send('wait');
  assert.equal((await send('state')).editing?.text, prefix + 'Xs');
}));

test('native workspace providers switch without remounting open panes', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const nodes = async () => (await send('tree', { visible: true })).nodes;
  const click = async identifier => {
    await waitFor(identifier, 5000, async () => (await nodes()).some(n => n.identifier === identifier));
    await send('click', { target: { identifier } });
  };
  const toggle = async () => {
    await click('plugin-toolbar-plugins-manager');
    await click('pm-x-plugins');
    const control = await waitFor('provider switch', 5000, async () =>
      (await nodes()).find(n => n.kind === 'switch'));
    await send('click', { target: { id: control.id } });
    await send('key', { key: 'Escape' });
  };
  const mounted = custom => waitFor('workspace provider', 8000, async () => {
    const { nodes: tree, scale } = await send('tree', { visible: true });
    const left = tree.find(n => n.identifier === 'leaf-2');
    const right = tree.find(n => n.identifier === 'leaf-3');
    if (!left || !right || tree.some(n => n.identifier === 'graph-selector') === custom) return false;
    if (tree.some(n => n.identifier === 'sbi-plugin-workspace-probe/reading') !== custom) return false;
    const delta = left.rect.width - right.rect.width;
    if (custom ? delta < 50 * scale : Math.abs(delta) > scale) return false;
    return [left.id, right.id];
  });
  await waitFor('journals', 15000, async () => (await send('state')).journalsStatus === 'loaded');
  if (!(await send('state')).leftSidebarOpen) await click('left-menu');
  const ids = await mounted(true);
  const tree = await nodes();
  const sidebar = tree.find(n => n.identifier === 'sbi-plugin-workspace-probe/reading').rect;
  const input = tree.find(n => n.kind === 'input' && n.rect.x < sidebar.x + sidebar.width);
  assert.ok(input);
  await send('click', { target: { id: input.id } });
  for (const text of 'ab') {
    await send('type', { text });
    const value = text === 'a' ? 'a' : 'ab';
    await waitFor('live filter keeps focus', 4000, async () => {
      const tree = await nodes();
      return tree.some(n => n.id === input.id && n.focused && n.text === value)
        && tree.some(n => n.label === 'Search: ' + value)
        && !tree.some(n => n.text === 'All notes');
    });
  }
  const clear = (await nodes()).find(n => n.label === 'Search: ab');
  await send('click', { target: { id: clear.id } });
  await waitFor('clear filter', 4000, async () => (await nodes()).some(n => n.text === 'All notes'));
  await toggle();
  assert.deepEqual(await mounted(false), ids);
  await toggle();
  assert.deepEqual(await mounted(true), ids);
}, { prepare(dir) {
  prepare(dir);
  const state = join(dir, 'state', 'ui-state.json');
  writeFileSync(state, JSON.stringify({ ...JSON.parse(readFileSync(state)), 'ls-left-sidebar-open?': 'true' }));
  const path = join(dir, '.logseq', 'plugins', 'workspace-probe');
  mkdirSync(path, { recursive: true });
  writeFileSync(join(path, 'manifest.json'), JSON.stringify({
    id: 'workspace-probe', name: 'Workspace probe', version: '1.0.0',
    main: 'main.mjs', capabilities: ['editor-command'],
  }));
  writeFileSync(join(path, 'main.mjs'), `
    export async function run(host) {
      await host.registerSurface({kind:'sidebar', key:'reading', title:'Reading'});
      const publish = (current, value) => current.setUiTree('reading', {
        type: 'column', children: [
          {type:'text-input', value, onChange},
          {type:'button', label:'Search: ' + value, onPress: clear},
          ...(value ? [] : [{type:'text', content:'All notes'}]),
        ],
      });
      const clear = await host.allocateCallback(async current => {
        await publish(current, '');
        return [];
      });
      const onChange = await host.allocateCallback(async (current, event) => {
        await publish(current, event.value);
        return [];
      });
      await publish(host, '');
      await host.registerWorkspaceProvider('layout', 'reading', ({method, input}) => {
        if (method === 'canvas') return 'panes';
        if (method === 'tabs')
          return {first: input.active, count: 1, limit: 156, showNew: true, showMore: false};
        return input.shares.map((_, i) => [i ? 425 + (i - 1) * 325 : 0, i ? 320 : 420]);
      });
      return [];
    }
  `);
} }));

test('navigation choices follow the Flashcards setting', () => withHost(async fixture => {
  const send = (op, fields) => request(fixture, op, fields);
  const nodes = async () => (await send('tree', { visible: true })).nodes;
  const click = target => send('click', { target });
  await waitFor('journals', 15000, async () => (await send('state')).journalsStatus === 'loaded');
  if (!(await send('state')).leftSidebarOpen) await click({ identifier: 'left-menu' });
  for (const enabled of [false, true]) {
    await send('navigate', { path: '#/settings' });
    await waitFor('settings', 5000, async () => (await nodes()).some(n => n.identifier === 'core-plugins'));
    await click({ identifier: 'core-plugins' });
    await click({ kind: 'switch', label: 'Flashcards' });
    await send('navigate', { path: '#/page/Contents' });
    await waitFor('Contents', 5000, async () => (await send('state')).page?.title === 'Contents');
    await send('wait');
    await click({ identifier: 'nav-edit-trigger' });
    const menu = await waitFor('navigation menu', 5000, async () => {
      const choices = (await nodes()).filter(n => n.dataAttrs?.includes('menuitemcheckbox'));
      return choices.some(n => n.text === 'Tasks') && choices;
    });
    assert.equal(menu.some(n => n.text === 'Flashcards'), enabled);
    await send('key', { key: 'Escape' });
    await send('key', { key: 'p', modifiers: [mod, 'Shift'] });
    await send('type', { text: 'flashcards' });
    const command = await waitFor('command results', 5000, async () => {
      const tree = await nodes();
      return tree.find(n => n.cmdkItemKey === 'cmd-go/flashcards' || n.text === 'No matched result');
    });
    assert.equal(command.cmdkItemKey === 'cmd-go/flashcards', enabled);
    if (!enabled) {
      await fixture.restart();
      await waitFor('reopened graph', 15000, async () => (await send('state')).repo);
    }
  }
}));

test('native-core-plugin-toggles-and-search', () => withHost(async fixture => {
  const send = (op, args) => request(fixture, op, args);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  const has = async identifier => (await visible()).some(n => n.identifier === identifier);
  const click = target => send('click', { target });
  const settings = async () => {
    await send('navigate', { path: '#/settings' });
    await waitFor('Core plugins', 8000, () => has('core-plugins'));
    await click({ identifier: 'core-plugins' });
    await waitFor('Flashcards setting', 5000, async () =>
      (await visible()).some(n => n.kind === 'switch' && n.label === 'Flashcards'));
  };
  const toggle = label => click({ kind: 'switch', label });
  const results = async () => {
    await send('navigate', { path: '#/page/Contents' });
    await waitFor('Contents', 8000, async () => (await send('state')).page?.title === 'Contents');
    await click({ identifier: 'split-add' });
    await splitInput(send);
    return (await visible()).filter(n => n.identifier?.startsWith('split-result-')).map(n => n.text);
  };
  await waitFor('journals', 15000, async () => (await send('state')).journalsStatus === 'loaded');
  if (!(await send('state')).leftSidebarOpen) await click({ identifier: 'left-menu' });
  await settings();
  await toggle('Left sidebar');
  await waitFor('sidebar removed independently', 5000, async () =>
    !(await has('left-menu')) && !(await has('left-sidebar')) && await has('split-add'));
  await toggle('Flashcards');
  await toggle('Chats');
  await toggle('Workspace layout');
  await waitFor('split controls removed', 5000, async () => !await has('split-add'));
  await fixture.restart();
  await settings();
  assert.ok(!await has('split-add'));
  assert.ok(!await has('left-menu'));
  await toggle('Left sidebar');
  await waitFor('sidebar restores open preference', 5000, async () =>
    await has('left-menu') && await has('left-sidebar') && (await send('state')).leftSidebarOpen);
  await toggle('Workspace layout');
  await waitFor('split controls restored', 5000, () => has('split-add'));
  const available = await results();
  assert.ok(!available.includes('Flashcards'));
  assert.ok(!available.includes('Chats'));
  assert.ok(available.includes('Browser'));
  assert.ok(available.includes('Terminal'));
  await send('key', { key: 'Escape' });
  await waitFor('picker closed', 5000, async () =>
    !(await visible()).some(n => n.identifier?.startsWith('split-search-')));
  await settings();
  await toggle('Flashcards');
  await toggle('Chats');
  const enabled = await results();
  assert.ok(enabled.includes('Flashcards'));
  assert.ok(enabled.includes('Chats'));
  const id = await splitQuery(send, 'Flashcards');
  await send('key', { key: 'Return' });
  await waitFor('embedded review', 5000, () => has('flashcards-pane-' + id));
  await waitFor('card deck loaded in place', 5000, async () =>
    (await visible()).some(n => n.text === 'Time to create a card!'));
  assert.ok(!await has('cards-modal'));
}));

for (const action of ['minimize', 'close']) {
  test('tool-only search reopens the current page after ' + action, () => withHost(async fixture => {
    const send = (op, args) => request(fixture, op, args);
    const tree = async () => (await send('tree', { visible: true })).nodes;
    const click = identifier => send('click', { target: { identifier } });
    const search = async () => {
      await send('key', { key: 'k', modifiers: [mod] });
      await send('wait');
      await send('type', { text: 'Contents' });
      await send('wait', { cmdkQuery: 'Contents' });
      await send('key', { key: 'Return' });
      await send('wait');
    };
    await waitFor('journal', 15000, async () => (await send('state')).journalsStatus === 'loaded');
    await search();
    const route = await waitFor('Contents', 8000, async () => {
      const state = await send('state');
      return state.page?.title === 'Contents' && state.route;
    });
    await click('split-add');
    const id = await splitQuery(send, 'Chats');
    await send('key', { key: 'Return' });
    const chats = 'chats-' + id + '-history';
    await waitFor('Chats', 6000, async () => (await tree()).some(n => n.identifier === chats));
    await click('pane-2-' + action);
    await waitFor('hidden document', 5000, async () => !(await tree()).some(n => n.identifier === 'leaf-2'));
    assert.equal((await send('state')).route, route);
    await search();
    await waitFor('visible Contents beside Chats', 5000, async () => {
      const nodes = await tree();
      return nodes.some(n => n.identifier === chats) && nodes.some(n =>
        /^leaf-\d+$/.test(n.identifier) && paneTitle(nodes, n.identifier.slice(5)) === 'Contents');
    });
    assert.equal((await send('state')).route, route);
  }));
}

for (const [scenario, title] of [
  ['split', 'tool focus keeps navigation in the last active document'],
  ['minimize', 'tool-only navigation restores the minimized document'],
  ['close', 'tool-only navigation opens a new document after closing the last one'],
]) {
  test(title, () => withHost(async fixture => {
    const send = (op, args) => request(fixture, op, args);
    const tree = async () => (await send('tree', { visible: true })).nodes;
    const click = async identifier => {
      await waitFor(identifier, 8000, async () => (await tree()).some(n => n.identifier === identifier));
      await send('click', { target: { identifier } });
    };
    await waitFor('journal', 15000, async () => (await send('state')).journalsStatus === 'loaded');
    await click('split-add');
    const id = await splitQuery(send, 'Chats');
    await send('key', { key: 'Return' });
    await waitFor('Chats pane', 6000, async () => (await tree()).some(n => n.identifier === 'chats-' + id + '-history'));
    if (scenario !== 'split') {
      await click('pane-2-' + scenario);
      await waitFor('hidden document', 5000, async () =>
        !(await tree()).some(n => n.identifier === 'leaf-2'));
    }
    await send('navigate', { path: '#/all-pages' });
    await waitFor('pages route', 6000, async () => (await send('state')).route === '/all-pages');
    await send('wait');
    const nodes = await tree();
    assert.ok(nodes.some(n => n.identifier === 'chats-' + id + '-history'));
    if (scenario === 'split') {
      assert.equal(paneTitle(nodes, 2), 'Contents');
      await click('ws-new');
      await send('navigate', { path: '#/graphs' });
      const at = route => waitFor(route, 5000, async () => (await send('state')).route === route);
      await at('/graphs');
      await click('ws-1');
      await at('/all-pages');
      await click('pane-3-back');
      await at('/journals');
      await click('pane-3-forward');
      await at('/all-pages');
      assert.ok((await tree()).some(n => n.identifier === 'chats-' + id + '-history'));
    }
    if (scenario === 'close') {
      const opened = nodes.find(n => /^leaf-\d+$/.test(n.identifier) && n.identifier !== 'leaf-' + id);
      assert.ok(opened && opened.identifier !== 'leaf-2');
      assert.equal(paneTitle(nodes, opened.identifier.slice(5)), 'Pages');
    } else {
      assert.equal(paneTitle(nodes, scenario === 'minimize' ? 2 : 3), 'Pages');
    }
  }, { prepare: scenario === 'split' ? prepare : undefined }));
}

test('chat draft survives switching workspaces', { skip: process.env.LOGSEQ_AGENT_E2E !== '1' },
  () => withHost(async fixture => {
    const send = (op, args) => request(fixture, op, args);
    const node = identifier => waitFor(identifier, 8000, async () =>
      (await send('tree', { visible: true })).nodes.find(n => n.identifier === identifier));
    const click = async identifier => send('click', { target: { id: (await node(identifier)).id } });
    await waitFor('journal', 15000, async () => (await send('state')).journalsStatus === 'loaded');
    await click('split-add');
    const id = await splitQuery(send, 'Chats');
    await send('key', { key: 'Return' });
    const draft = 'chats-' + id + '-draft';
    await click('chats-' + id + '-signin');
    await click(draft);
    const control = name => 'chats-' + id + '-' + name;
    const { scale } = await send('tree', { visible: true });
    const pane = (await node(control('pane'))).rect;
    const button = (await node(control('send'))).rect;
    assert.equal(button.width, button.height);
    const gap = pane.y + pane.height - button.y - button.height;
    assert.ok(gap >= 0 && gap < 75 * scale, 'Composer stays at the bottom of an empty chat');
    const add = (await node(control('files'))).rect;
    const picker = (await node(control('model'))).rect;
    assert.ok(picker.x >= add.x + add.width && picker.x < add.x + add.width + 16 * scale);

    const height = async () => (await node(draft)).rect.height;
    const clear = async () => {
      await send('key', { key: 'a', modifiers: [mod] });
      await send('key', { key: 'Backspace' });
    };
    const single = await height();
    await send('type', { text: 'One' });
    assert.equal(await height(), single);
    await send('key', { key: 'Return', modifiers: ['Shift'] });
    const lineHeight = await height() - single;
    assert.ok(lineHeight > 0);
    await send('type', { text: 'Two\nThree\nFour\nFive\nSix' });
    const six = await height();
    assert.equal(six, single + 5 * lineHeight);
    await send('type', { text: '\nSeven\nEight' });
    assert.equal(await height(), six);
    assert.equal((await node(control('send'))).rect.y, button.y);
    await clear();
    assert.equal(await height(), single);
    await send('type', { text: 'A long question that wraps automatically. '.repeat(5) });
    assert.ok(await height() > single);
    await clear();
    assert.equal(await height(), single);

    await click(control('model'));
    await click(control('picker-search'));
    await send('type', { text: 'fixt' });
    await click(control('pick-0'));
    await click(draft);
    await send('type', { text: '@mail' });
    assert.ok(!(await send('tree', { visible: true })).nodes.some(n => n.identifier === control('close-picker')));
    await clear();
    await send('type', { text: 'Draft [[page' });
    await node(control('close-picker'));
    await send('key', { key: 'Return', modifiers: ['Shift'] });
    assert.equal((await node(draft)).text, 'Draft [[page\n');
    await send('type', { text: 'Next [[page' });
    await node(control('close-picker'));
    await click(control('new'));
    await send('wait');
    assert.ok(!(await send('tree', { visible: true })).nodes.some(n => n.identifier === control('close-picker')));
    assert.equal((await node(draft)).text, '');
    await click(draft);

    const dir = require('node:path').dirname(fixture.socketPath);
    const file = join(dir, 'Trip.md'), image = join(dir, 'Lake.png');
    writeFileSync(file, hanGrin);
    writeFileSync(image, Buffer.from(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=', 'base64'));
    await send('drop-files', { paths: [image, file] });
    await node(control('remove-1'));
    const remove = (await node(control('remove-0'))).rect;
    const thumb = (await send('tree', { visible: true })).nodes.find(n => n.dataAttrs?.includes('data-chat-attachment')).rect;
    assert.ok(remove.y >= thumb.y && remove.y - thumb.y <= 4 * scale);
    const inset = thumb.x + thumb.width - remove.x - remove.width;
    assert.ok(inset >= 0 && inset <= 4 * scale);
    await click(control('remove-0'));
    await node(control('file-0'));
    await click(draft);
    await send('type', { text: 'Unsent question' });
    assert.equal((await node(draft)).text, 'Unsent question');
    await click('ws-new');
    await send('wait');
    const other = (await send('tree', { visible: true })).nodes;
    assert.ok(!other.some(n => n.identifier === draft || n.text === 'Unsent question'));
    await click('ws-1');
    assert.equal((await node(draft)).text, 'Unsent question');
    assert.equal((await node(control('send'))).rect.y, button.y);
    await click(control('remove-0'));
    await send('wait');
    assert.ok(!(await send('tree', { visible: true })).nodes.some(n => n.identifier === control('remove-0')));
  }));

test('empty chat reference search keeps recent pages past the typed result limit',
  { skip: process.env.LOGSEQ_AGENT_E2E !== '1' }, () => withHost(async fixture => {
    const send = (op, fields) => request(fixture, op, fields);
    const { repo, journals: [journal] } = await waitFor('journal', 15000, async () => {
      const state = await send('state');
      return state.journals.length && state;
    });
    const { block, insert } = outlineFixture(send, repo);
    const create = { kw: 'create-page' };
    let parent = { uuid: journal.uuid };
    const names = Array.from({ length: 13 }, (_, i) => 'Recent note ' + i);
    for (const title of names) {
      await send('invoke', { name: 'thread-api/apply-outliner-ops', args: [
        repo, [[create, [title, { map: [] }]]], { map: [[{ kw: 'outliner-op' }, create]] },
      ] });
      const { wire } = await send('invoke', { name: 'thread-api/get-case-page', args: [repo, title] });
      const page = wire.map.find(([k]) => k.kw === 'block/uuid')[1];
      await insert(parent, [block({ uuid: randomUUID() }, '[[' + page.uuid + ']]')]);
      parent = page;
    }
    await fixture.restart();
    const click = async target => {
      const node = await waitFor(JSON.stringify(target), 5000, async () =>
        (await send('tree', { visible: true })).nodes.find(n =>
          Object.entries(target).every(([k, v]) => n[k] === v)));
      await send('click', { target: { id: node.id } });
    };
    for (const text of names) await click({ text });
    await click({ identifier: 'split-add' });
    const id = await splitQuery(send, 'Chats');
    await send('key', { key: 'Return' });
    for (const name of ['signin', 'draft']) await click({ identifier: 'chats-' + id + '-' + name });
    await send('type', { text: '[[' });
    const recent = await waitFor('recent choices', 5000, async () => {
      const choices = (await send('tree')).nodes.filter(n => n.identifier?.startsWith('chats-' + id + '-pick-'));
      return choices.length && choices.map(n => n.label);
    });
    assert.ok(recent.includes(names[0]), JSON.stringify(recent));
  }));

test('chat references omit saved conversations and keep multiline notes selectable',
  { skip: process.env.LOGSEQ_AGENT_E2E !== '1' }, () => withHost(async fixture => {
    const send = (op, fields) => request(fixture, op, fields);
    const nodes = async () => (await send('tree', { visible: true })).nodes;
    const click = async identifier => {
      await waitFor(identifier, 5000, async () => (await nodes()).some(n => n.identifier === identifier));
      await send('click', { target: { identifier } });
    };
    const { repo, journals: [journal] } = await waitFor('journal', 15000, async () => {
      const state = await send('state');
      return state.journals.length && state;
    });
    const { block, insert } = outlineFixture(send, repo);
    const create = { kw: 'create-page' };
    await send('invoke', { name: 'thread-api/apply-outliner-ops', args: [
      repo, [[create, ['Chats', { map: [] }]]], { map: [[{ kw: 'outliner-op' }, create]] },
    ] });
    const { wire } = await send('invoke', { name: 'thread-api/get-case-page', args: [repo, 'Chats'] });
    const chats = wire.map.find(([k]) => k.kw === 'block/uuid')[1];
    const thread = { uuid: randomUUID() };
    await insert(chats, [block(thread, 'ChatGPT · Orbit questions')]);
    await insert(thread, [...Array.from({ length: 14 }, () => block({ uuid: randomUUID() }, 'Orbit')),
      block({ uuid: randomUUID() }, '**You**\nOrbit questions'),
      block({ uuid: randomUUID() }, '**ChatGPT**\nOrbit overview\nDetails')]);
    await insert({ uuid: journal.uuid }, [block({ uuid: randomUUID() }, 'Orbit\nFriday'),
      block({ uuid: randomUUID() }, 'Orbit research')]);
    await fixture.restart();
    await click('split-add');
    const id = await splitQuery(send, 'Chats');
    await send('key', { key: 'Return' });
    const chat = name => 'chats-' + id + '-' + name;
    await click(chat('signin'));
    await click(chat('draft'));
    await send('type', { text: '[[Orbit' });
    const choices = await waitFor('reference results', 5000, async () => {
      const rows = (await nodes()).filter(n => n.identifier?.startsWith(chat('pick-')));
      return rows.some(n => n.label === 'Orbit research') && rows;
    });
    assert.deepEqual(choices.map(n => n.label).sort(), ['Orbit Friday', 'Orbit research']);
    const [first, second] = choices.map(n => n.rect).sort((a, b) => a.y - b.y);
    assert.ok(first.y + first.height <= second.y);
    await click(choices.find(n => n.label === 'Orbit Friday').identifier);
    await waitFor('selected note', 5000, async () => (await nodes()).some(n => n.text === '[[Orbit\nFriday]]'));
  }));

test('native-chats-opens-without-sign-in-or-graph-writes', () => withHost(async fixture => {
  const send = (op, args) => request(fixture, op, args);
  const nodes = async () => (await send('tree', { visible: true })).nodes;
  const click = identifier => send('click', { target: { identifier } });
  await waitFor('journals', 15000, async () => (await send('state')).journalsStatus === 'loaded');
  await click('split-add');
  const id = await splitQuery(send, 'Chats');
  await send('key', { key: 'Return' });
  const control = name => 'chats-' + id + '-' + name;
  const has = async name => (await nodes()).some(n => n.identifier === control(name));
  await waitFor('sign-in prompt', 5000, () => has('signin'));
  assert.ok(!await has('draft'));
  await click(control('history'));
  await waitFor('empty history', 5000, async () =>
    (await nodes()).some(n => n.text === 'Completed conversations in this graph will appear here.'));
  await click(control('new'));
  await waitFor('new conversation', 5000, () => has('signin'));
  await click(control('account'));
  await waitFor('usage link', 5000, () => has('usage'));
  await click(control('back'));
  await waitFor('back to chat', 5000, () => has('signin'));
}));

test('switching between single and split tabs keeps the header still', () =>
  withHost(async fixture => {
    const send = (op, fields) => request(fixture, op, fields);
    const nodes = async () => (await send('tree', { visible: true })).nodes;
    const positions = tree => tree.filter(n => /^ws-(\d+|new)$/.test(n.identifier))
      .map(n => [n.identifier, n.rect]);
    const click = identifier => send('click', { target: { identifier } });
    await waitFor('split', 15000, async () => (await nodes()).some(n => n.identifier === 'leaf-3'));
    await click('ws-new');
    const single = await waitFor('single tab', 5000, async () => {
      const tree = await nodes();
      return tree.some(n => n.identifier === 'nav-back') && positions(tree).length === 3 && positions(tree);
    });
    for (const [tab, history] of [['ws-1', false], ['ws-5', true]]) {
      await click(tab);
      const tree = await waitFor(tab, 5000, async () => {
        const current = await nodes();
        return current.some(n => n.identifier === 'nav-back') === history && current;
      });
      assert.deepEqual(positions(tree), single);
    }
  }, { prepare }));

test('native-split-terminal-starts-in-home', { skip: process.platform === 'win32' }, () =>
  withHost(async fixture => {
    const send = (op, fields) => request(fixture, op, fields);
    await waitFor('journals', 15000, async () => (await send('state')).journalsStatus === 'loaded');
    await send('click', { target: { identifier: 'split-add' } });
    await splitQuery(send, 'Terminal');
    await send('key', { key: 'Return' });
    const home = require('node:path').dirname(fixture.socketPath);
    const output = join(home, 'shell-start.json');
    await waitFor('shell launch', 5000, () => existsSync(output));
    assert.deepEqual(JSON.parse(readFileSync(output, 'utf8')), [home, home, home]);
  }, { prepare(dir) {
    // Capture the inherited PWD before an interactive shell can correct it.
    const shell = join(dir, 'login.cjs');
    writeFileSync(shell, `#!/usr/bin/env node
require('node:fs').writeFileSync(__dirname + '/shell-start.json',
  JSON.stringify([process.cwd(), process.env.PWD, process.env.HOME]));
`, { mode: 0o700 });
    return { SHELL: shell, PWD: join(dir, 'removed-directory') };
  } }));

test('native-split-terminal-keeps-session-while-minimized', () =>
  withHost(async fixture => {
    const send = (op, fields) => request(fixture, op, fields);
    const node = async identifier => (await send('tree', { visible: true })).nodes.find(n => n.identifier === identifier);
    const click = identifier => send('click', { target: { identifier } });
    await waitFor('journals', 15000, async () => (await send('state')).journalsStatus === 'loaded');
    await click('split-add');
    const id = await splitQuery(send, 'Terminal');
    await send('key', { key: 'Return' });
    const shell = async name => {
      const output = join(require('node:path').dirname(fixture.socketPath), name);
      const terminal = 'terminal-' + id;
      await waitFor('terminal input', 5000, async () => (await node(terminal))?.focused);
      await send('type', { text: `printf '%s' "$$" > '${output}'` });
      await send('key', { key: 'Return' });
      return waitFor('shell response', 8000, () => existsSync(output) && readFileSync(output, 'utf8'));
    };
    const pid = await shell('before');
    assert.match(pid, /^\d+$/);
    await click('terminal-' + id);
    assert.equal(await shell('clicked'), pid);
    await click(`pane-${id}-minimize`);
    await waitFor('minimized terminal', 5000, () => node('pane-thumb-' + id));
    await click('pane-thumb-' + id);
    assert.equal(await shell('after'), pid);
    await click('ws-new');
    await waitFor('another terminal', 5000, async () => (await send('tree', { visible: true })).nodes
      .some(n => n.identifier?.startsWith('terminal-') && n.identifier !== 'terminal-' + id && n.focused));
    await click('ws-1');
    assert.equal(await shell('returned'), pid);
    await click(`pane-${id}-close`);
    await waitFor('shell released', 5000, () => {
      try { process.kill(Number(pid), 0); return false; }
      catch (error) { return error.code === 'ESRCH'; }
    });
  }));

test('unsupported pane drop preserves webview focus', { skip: process.platform !== 'darwin' }, async t => {
  const server = createServer((req, res) => res.end('Browser fixture'));
  await new Promise(done => server.listen(0, '127.0.0.1', done));
  t.after(() => { server.closeAllConnections(); server.close(); });
  const url = 'http://127.0.0.1:' + server.address().port + '/';
  await withHost(async fixture => {
    const send = (op, fields) => request(fixture, op, fields);
    const nodes = async () => (await send('tree', { visible: true })).nodes;
    await waitFor('webview', 5000, async () => (await nodes()).some(n => n.identifier === 'browser-3-webview'));
    assert.equal(paneTitle(await nodes(), 2), 'Pages');
    await send('click', { target: { identifier: 'browser-3-webview' } });
    await send('wait');
    const result = await send('webviewDrop', { x: 320, y: 700, text: 'No target here' });
    assert.equal(result.accepted, false);
    const external = await send('webviewDrop', { x: 320, y: 700, externalText: 'External text' });
    assert.equal(external.accepted, false);
    await send('wait');
    await send('key', { key: 'L', modifiers: [mod] });
    await waitFor('rejected drop retains browser focus', 3000, async () =>
      (await nodes()).some(n => n.identifier === 'browser-3-address' && n.focused));
  }, { prepare: dir => prepare(dir, false, 0.5, 3, ['screen', 'all-pages'], ['browser', url]) });
});

test('Recycle rejects drops in blank space', { skip: process.platform !== 'darwin' }, () =>
  withHost(async fixture => {
    const send = (op, fields) => request(fixture, op, fields);
    await waitFor('journals', 15000, async () => (await send('state')).journalsStatus === 'loaded');
    await send('navigate', { path: '#/page/Recycle' });
    await waitFor('Recycle', 5000, async () => (await send('state')).route === '/page/Recycle');
    await send('wait');
    const result = await send('webviewDrop', { x: 600, y: 700, externalText: 'Hidden text' });
    assert.equal(result.accepted, false);
  }));

test('external text drops into a single journal without a browser pane', { skip: process.platform !== 'darwin' }, () =>
  withHost(async fixture => {
    const send = (op, fields) => request(fixture, op, fields);
    await waitFor('journals', 15000, async () => (await send('state')).journalsStatus === 'loaded');
    const empty = await send('webviewDrop', { x: 600, y: 700, externalText: '  ' });
    assert.equal(empty.accepted, false);
    const result = await send('webviewDrop', { x: 600, y: 700, externalText: 'External selection' });
    assert.ok(result.accepted);
    await waitFor('selection in journal', 3000, async () =>
      (await send('state')).journals[0].blocks.some(b => b.title === 'External selection'));
  }));

test('native-split-browser-navigation-and-restore', { skip: process.platform !== 'darwin' }, () =>
  withHost(async fixture => {
    const hits = [];
    const server = createServer((req, res) => {
      hits.push(req.url);
      res.writeHead(200, { 'Content-Type': 'text/html', 'Cache-Control': 'no-store' });
      res.end(`<style>body{margin:0;min-width:${req.url.startsWith('/one') ? 980 : 0}px}</style>
        <p>Local browser fixture</p><script>
        function report() { fetch('/width/' + location.pathname.slice(1) + '/' + innerWidth); }
        addEventListener('resize', report); report();
        </script>`);
    });
    await new Promise(done => server.listen(0, '127.0.0.1', done));
    try {
      const origin = 'http://127.0.0.1:' + server.address().port;
      const compact = new URL(origin).host;
      const count = path => hits.filter(hit => hit === path).length;
      const send = (op, fields) => request(fixture, op, fields);
      const nodes = async () => (await send('tree', { visible: true })).nodes;
      const click = identifier => send('click', { target: { identifier } });
      await waitFor('journals', 15000, async () => (await send('state')).journalsStatus === 'loaded');
      const { id, control } = await openBrowser(send);
      const address = async () => (await nodes()).find(n => n.identifier === control('address'));
      const idleAt = path => waitFor('idle browser at ' + path, 5000, async () => {
        const field = await address();
        return field?.text === compact && !field.focused && savedBrowserUrl(captureDir) === origin + path;
      });
      await waitFor('address input', 5000, async () => (await address())?.focused);
      await send('type', { text: origin + '/one' });
      await send('key', { key: 'Return' });
      await waitFor('first document', 5000, () => count('/one') === 1);
      await idleAt('/one');
      const width = path => Number(hits.filter(p => p.startsWith('/width/' + path + '/')).at(-1)?.split('/').pop());
      await waitFor('fixed-width page fits', 5000, () => width('one') >= 979);
      const toolbar = await nodes();
      const close = toolbar.find(n => n.identifier === `pane-${id}-close`).rect;
      const field = (await address()).rect;
      assert.ok(Math.abs(field.y + field.height / 2 - close.y - close.height / 2) < 2);
      assert.ok(!toolbar.some(n => n.identifier === `pane-${id}-title`));
      // WKWebView is an OS overlay outside the software framebuffer. A stale
      // paint key hides it on the frame after navigation, even after a 200.
      await waitFor('webview still placed after loading', 5000, () => {
        const log = readFileSync(join(captureDir, 'host.log'), 'utf8');
        const finished = log.indexOf('url=' + origin + '/one');
        return finished >= 0 && log.includes('webview layout', finished);
      });
      // No click should be necessary for page keys to bypass Logseq shortcuts.
      const route = (await send('state')).route;
      for (const key of ['G', 'A', 'G', 'S', 'Down', 'Right']) await send('key', { key });
      await send('wait');
      assert.equal((await send('state')).route, route);
      assert.ok(!(await nodes()).some(n => n.text === 'Shortcuts'));
      await click(control('address'));
      await waitFor('click shows the full first URL', 5000, async () => {
        const input = await address();
        return input?.focused && input.text === origin + '/one';
      });
      await send('key', { key: 'End' });
      for (let i = 0; i < 3; i++) await send('key', { key: 'Backspace' });
      await send('type', { text: 'two' });
      await send('key', { key: 'Return' });
      await waitFor('second document', 5000, () => count('/two') === 1);
      await idleAt('/two');
      const tree = await send('tree', { visible: true });
      const viewport = tree.nodes.find(n => n.identifier === control('webview'));
      await waitFor('responsive page returns to normal size', 5000, () =>
        Math.abs(width('two') - viewport.rect.width / tree.backingScale) < 2);
      await click(control('back'));
      await idleAt('/one');
      await click(control('forward'));
      await idleAt('/two');
      const beforeReload = count('/two');
      await click(control('reload'));
      await waitFor('reload', 5000, () => count('/two') > beforeReload);
      await idleAt('/two');
      await click(control('address'));
      await waitFor('click shows the full second URL', 5000, async () => {
        const input = await address();
        return input?.focused && input.text === origin + '/two';
      });
      const beforeSameUrl = count('/two');
      await send('key', { key: 'Return' });
      await waitFor('same-url submit', 5000, () => count('/two') > beforeSameUrl);
      await idleAt('/two');
      await waitFor('same-url load complete', 5000, async () =>
        (await nodes()).some(n => n.identifier === control('reload') && n.label === 'Reload'));
      const beforeRestore = hits.length;
      await fixture.restart();
      await idleAt('/two');
      await waitFor('restored document ready for drag', 5000, async () =>
        hits.slice(beforeRestore).some(path => path.startsWith('/width/two/')) &&
        (await send('state')).journalsStatus === 'loaded');
      await click(control('webview'));
      const drop = async ({ x, y }, payload) => {
        const result = await send('webviewDrop', { x: Math.round(x), y: Math.round(y), ...payload });
        assert.ok(result.accepted);
      };
      await send('wait');
      const note = await waitFor('current journal drop target', 5000, async () => {
        const journal = (await send('state')).journals[0];
        return journal && (await nodes()).find(n => n.parentBlockUuid === journal.uuid);
      });
      const journalRoute = (await send('state')).route;
      await drop(pointIn(note.rect), { text: 'Quotation from browser' });
      await send('wait');
      assert.equal((await send('state')).route, journalRoute, 'returning focus keeps the current journal route');
      const quote = await waitFor('quoted text with source', 5000, async () => {
        const blocks = (await send('state')).journals[0].blocks;
        return blocks[0]?.title === 'Quotation from browser\n\n— ' + origin + '/two' &&
          (await nodes()).find(n => n.text === 'Quotation from browser');
      });
      await click(control('webview'));
      await drop(pointIn(quote.rect));
      await waitFor('PNG stored under the asset block UUID', 5000, async () => {
        const asset = (await send('state')).journals[0].blocks[1];
        return asset && existsSync(join(captureDir, 'graphs', 'Demo', 'assets', asset.uuid + '.png'));
      });
      await click(control('webview'));
      await send('click', { target: { id: quote.id } });
      const edit = await waitFor('journal owns the editor', 5000, async () =>
        (await send('state')).editing);
      await send('key', { key: edit.caret ? 'Left' : 'Right' });
      await waitFor('arrow moves the graph caret after leaving the page', 3000, async () => {
        const current = (await send('state')).editing;
        return current?.uuid === edit.uuid && current.caret !== edit.caret;
      });
      await click(control('webview'));
      await send('wait');
      const active = (await send('state')).editing;
      assert.equal(active?.uuid, edit.uuid);
      const caret = active.caret;
      assert.equal(typeof caret, 'number');
      await send('key', { key: caret ? 'Left' : 'Right' });
      await send('wait');
      assert.equal((await send('state')).editing?.caret, caret);
      const pane = (await nodes()).find(n => n.identifier === 'leaf-2').rect;
      const blank = { x: pointIn(pane).x, y: pane.y + pane.height - 40 };
      await drop(blank, { text: 'Near the bottom' });
      await waitFor('drop into unused journal space', 3000, async () =>
        (await send('state')).journals[0].blocks[2]?.title === 'Near the bottom\n\n— ' + origin + '/two');
      const link = 'https://example.com/article';
      await drop(blank, { url: link });
      await waitFor('URL-only drag from the browser', 3000, async () =>
        (await send('state')).journals[0].blocks[3]?.title === link + '\n\n— ' + origin + '/two');
      await drop(blank, { externalText: 'First line\nSecond line' });
      await waitFor('external selection keeps lines without attributing it to the open page', 3000, async () =>
        (await send('state')).journals[0].blocks[4]?.title === 'First line\nSecond line');
      await click(control('address'));
      await waitFor('click restores the full committed URL', 5000, async () => {
        const input = await address();
        return input?.focused && input.text === origin + '/two';
      });
      const longQuery = '?q=' + 'logseq'.repeat(65);
      await send('type', { text: longQuery });
      await waitFor('full address is editable', 5000, async () => (await address())?.text.includes(longQuery));
      assert.deepEqual((await address()).rect, field);
      assert.deepEqual((await nodes()).find(n => n.identifier === `pane-${id}-close`).rect, close);
    } finally {
      server.closeAllConnections();
      server.close();
    }
  }, { prepare: dir => {
    captureDir = dir;
    return { LOGSEQ_NATIVE_WEBVIEW_DEBUG: '1' };
  } }));

test('native-browser-navigation-recovery',
  { skip: process.platform !== 'darwin' }, async t => {
    let pending, failSlow = false, stopping = false, cancelled = false;
    let firstAttempt = true, retryAllowed = false;
    const server = createServer((req, res) => {
      if (req.url === '/slow') {
        if (failSlow) return req.socket.destroy();
        pending = res;
        return;
      }
      if (req.url === '/stop') {
        stopping = true;
        res.once('close', () => { cancelled = true; });
        return;
      }
      if (req.url === '/one' && firstAttempt) return req.socket.destroy();
      if (req.url.startsWith('/retry?') && !retryAllowed) return req.socket.destroy();
      res.writeHead(200, { 'Content-Type': 'text/html', 'Cache-Control': 'no-store' });
      res.end('<p>Browser fixture</p>');
    });
    await new Promise(done => server.listen(0, '127.0.0.1', done));
    t.after(() => { server.closeAllConnections(); server.close(); });
    const origin = 'http://127.0.0.1:' + server.address().port;
    await withHost(async fixture => {
      const send = (op, fields) => request(fixture, op, fields);
      const nodes = async () => (await send('tree', { visible: true })).nodes;
      const key = (key, modifiers = []) => send('key', { key, modifiers });
      const type = text => send('type', { text });
      await waitFor('journals', 15000, async () => (await send('state')).journalsStatus === 'loaded');
      const { control } = await openBrowser(send);
      const node = async name => (await nodes()).find(n => n.identifier === control(name));
      const saved = () => savedBrowserUrl(dirname(fixture.socketPath));
      const editing = text => waitFor('editing ' + text, 5000, async () => {
        const field = await node('address');
        return field?.focused && field.text === text;
      });
      const idle = () => waitFor('compact address', 5000, async () => {
        const field = await node('address');
        return field?.text === new URL(origin).host && !field.focused;
      });
      const location = () => key('L', [mod]);
      const invalidMessage = async () => (await nodes()).some(n => n.text === 'Enter a valid HTTP or HTTPS address.');
      const submit = async path => { await type(origin + path); await key('Return'); };
      const press = async name => {
        await waitFor(name, 5000, () => node(name));
        await send('click', { target: { identifier: control(name) } });
      };
      await editing('');
      await submit('/stop');
      await waitFor('first page pending', 5000, () => stopping);
      assert.ok((await nodes()).some(n => n.text === 'Drag selected text into a note to include its source.'));
      await press('reload');
      await waitFor('first load stopped', 5000, () => cancelled);
      stopping = cancelled = false;
      await press('address');
      await editing('');
      await type('unsubmitted');
      await key('Escape');
      await editing('');
      await type(origin + '/one');
      await send('preedit', { text: 'zhong', cursor: 5 });
      await key('Return');
      await editing(origin + '/one');
      await send('preedit', { text: '', cursor: 0 });
      await key('Return');
      await waitFor('first request failed', 5000, () => node('retry'));
      await idle();
      await location();
      await editing(origin + '/one');
      await type('not a url');
      await key('Return');
      await waitFor('only the invalid draft is actionable', 3000, async () =>
        !(await node('retry')) && await invalidMessage());
      await key('Escape');
      await editing(origin + '/one');
      await waitFor('cancel restores retry', 5000, () => node('retry'));
      firstAttempt = false;
      await press('retry');
      await waitFor('first commit', 5000, () => saved() === origin + '/one');
      await idle();
      await location();
      await editing(origin + '/one');
      await type('not a url');
      await key('Return');
      await editing('not a url');
      await key('Escape');
      await idle();
      await location();
      await submit('/slow');
      await waitFor('pending request', 5000, () => pending);
      await location();
      const draft = origin + '/newer?q=' + hanGrin;
      await type(draft);
      await editing(draft);
      pending.end('<p>Slow page</p>');
      await waitFor('slow commit', 5000, () => saved() === origin + '/slow');
      await editing(draft);
      await key('Escape');
      await idle();
      for (const fail of [true, false]) {
        pending = undefined;
        await location();
        await submit('/slow');
        await waitFor('reload before invalid draft', 5000, async () =>
          pending && (await node('reload'))?.label === 'Stop loading');
        await location();
        await type('invalid draft');
        await key('Return');
        await waitFor('draft validation', 3000, invalidMessage);
        failSlow = fail;
        if (fail) pending.destroy();
        else pending.end('<p>Finished loading</p>');
        await waitFor('previous load settled', 5000, async () => (await node('reload'))?.label === 'Reload');
        failSlow = false;
        await editing('invalid draft');
        assert.ok(await invalidMessage());
        assert.equal(await node('retry'), undefined);
        await key('Escape');
        await idle();
      }
      await location();
      await editing(origin + '/slow');
      await key('Tab', ['Shift']);
      await waitFor('focus back', 3000, async () => (await node('back'))?.focused);
      await key('Right');
      await waitFor('skip disabled forward', 3000, async () => (await node('reload'))?.focused);
      const reload = await node('reload');
      pending = undefined;
      await key('Return');
      await waitFor('reload in progress', 5000, () => pending);
      const focusedAction = label => waitFor('focused ' + label, 3000, async () => {
        const button = await node('reload');
        return button?.id === reload.id && button.focused && button.label === label;
      });
      await focusedAction('Stop loading');
      await key('Return');
      await focusedAction('Reload');
      assert.equal(await node('retry'), undefined);
      await key('Tab');
      await editing(origin + '/slow');
      await key('Tab');
      await idle();
      await key('Tab', ['Shift']);
      await editing(origin + '/slow');
      await submit('/stop');
      await waitFor('request to stop', 5000, () => stopping);
      await waitFor('stop action', 5000, async () => (await node('reload'))?.label === 'Stop loading');
      await press('reload');
      await waitFor('request cancelled', 5000, () => cancelled);
      await waitFor('reload available', 5000, async () => (await node('reload'))?.label === 'Reload');
      assert.equal(await node('retry'), undefined);
      assert.equal(saved(), origin + '/slow');
      await press('address');
      await location();
      const destination = '/retry?query=private#section';
      await submit(destination);
      await waitFor('failed navigation', 5000, () => node('retry'));
      assert.equal(saved(), origin + '/slow');
      assert.ok((await nodes()).some(n => n.text === 'Couldn’t open ' + new URL(origin).host + '/retry.'));
      await location();
      await editing(origin + destination);
      const retryFocused = () => waitFor('focused Retry', 3000, async () => (await node('retry'))?.focused);
      await key('Tab');
      await retryFocused();
      await key('Tab', ['Shift']);
      await editing(origin + destination);
      await key('Tab');
      await retryFocused();
      await key('Tab');
      await idle();
      await key('Tab', ['Shift']);
      await retryFocused();
      retryAllowed = true;
      await key('Return');
      await waitFor('successful retry', 5000, () => saved() === origin + destination);
      await idle();
      await location();
      await editing(origin + destination);
      pending = undefined;
      await submit('/slow');
      await waitFor('second pending request', 5000, () => pending);
      const note = (await nodes()).find(n => n.parentBlockUuid);
      await send('click', { target: { id: note.id } });
      await waitFor('journal editor', 5000, async () => (await send('state')).editing);
      pending.end('<p>Late response</p>');
      await waitFor('commit while editing journal', 5000, () => saved() === origin + '/slow');
      await location();
      await waitFor('editor inserts link', 5000, async () => (await send('state')).editing?.text === '[]()');
      assert.equal((await node('address')).focused, false);
    });
  });

// Run only with the dedicated offline provider build described in agent_sdk.
async function studyPlan(fixture, steer, navigate = false) {
  const send = (op, args = {}) => request(fixture, op, args);
  const nodes = async () => (await send('tree', { visible: true })).nodes;
  const find = prefix => waitFor(prefix, 6000, async () =>
    (await nodes()).find(n => n.identifier?.startsWith(prefix)));
  const click = async prefix => {
    const { identifier } = await find(prefix);
    await send('click', { target: { identifier } });
  };
  const key = key => send('key', { key });
  const titles = ['Active recall', 'Spaced repetition'];
  const prompt = 'Turn my selection into a study plan and open it beside my notes.';
  const detail = 'Keep it short.';
  const question = steer ? prompt + '\n\n' + detail : prompt;
  await waitFor('journal', 15000, async () => (await send('state')).journalsStatus === 'loaded');
  await send('navigate', { path: '#/page/Contents' });
  const add = await waitFor('Contents editor', 10000, async () =>
    (await send('state')).page?.title === 'Contents' && (await nodes()).find(n => n.parentBlockUuid));
  await send('click', { target: { id: add.id } });
  for (const text of titles) {
    await send('type', { text });
    await key('Return');
  }
  await key('Escape');
  await key('Escape');
  await click('split-add');
  const id = await splitQuery(send, 'Chats');
  await key('Return');
  const chat = name => 'chats-' + id + '-' + name;
  await click(chat('signin'));
  await click(chat('access'));
  const source = (await nodes()).find(n =>
    n.identifier?.startsWith('agent-source-') && n.identifier !== 'agent-source-' + id);
  assert.ok(source);
  await click(source.identifier);
  for (const item of ['read', 'graph', 'write', 'navigate']) await click('agent-' + item);
  if (!steer) await click('agent-once');
  await click('agent-issue');
  await find(chat('draft'));
  const selectNotes = async () => {
    const rows = (await nodes()).filter(n => titles.includes(n.text)).sort((a, b) => a.rect.y - b.rect.y);
    const [first, last] = rows.map(n => n.rect);
    await send('drag', { x1: first.x + 6, y1: first.y + first.height / 2,
      x2: last.x + 20, y2: last.y + last.height / 2, steps: 12, holdMs: 60 });
    await waitFor('selection', 4000, async () => (await send('state')).selected.length === 2);
    await click(chat('draft'));
  };
  await selectNotes();
  await click(chat('files'));
  await click(chat('selection'));
  await find(chat('source-0'));
  await click(chat('forget-0'));
  await selectNotes();
  await send('type', { text: prompt });
  await key('Return');
  const previous = await find('agent-approve-');
  if (navigate) {
    const { journals: [journal] } = await send('state');
    await send('navigate', { path: '#/page/' + journal.uuid });
    await waitFor('stale proposal dismissed', 3000, async () =>
      !(await nodes()).some(n => n.identifier?.startsWith('agent-approve-')));
    assert.ok(!(await nodes()).some(n => n.text === 'Study plan'));
    return;
  }
  if (steer) {
    await click(chat('draft'));
    await send('type', { text: detail });
    await key('Return');
    await waitFor('replacement approval', 6000, async () =>
      (await nodes()).some(n => n.identifier?.startsWith('agent-approve-') && n.id !== previous.id));
  } else {
    await click(chat('stop'));
    await waitFor('cancelled preview', 4000, async () =>
      !(await nodes()).some(n => n.identifier?.startsWith('agent-approve-')));
    await selectNotes();
    await key('Return');
  }
  assert.ok(!(await nodes()).some(n => n.text === 'Study plan'));
  await click('agent-approve-');
  await waitFor('plan in source and new split', 12000, async () => {
    const rendered = await nodes();
    return rendered.filter(n => n.text === 'Recall without notes').length === 2 &&
      rendered.some(n => n.text === 'Study plan created');
  });
  if (steer) {
    await click(chat('access'));
    await find('agent-issue');
    assert.ok(!(await nodes()).some(n => n.identifier?.startsWith('agent-revoke-')));
    await click(chat('access-back'));
  }
  await click(chat('draft'));
  await key('Up');
  assert.equal((await find(chat('draft'))).text, question);
  await key('Down');
  assert.equal((await find(chat('draft'))).text, '');
  await send('navigate', { path: '#/page/Chats' });
  const page = await waitFor('saved pair', 10000, async () => {
    const { page } = await send('state');
    return page?.title === 'Chats' && page.blocks.length && page;
  });
  assert.equal(page.blocks.length, 1);
  assert.deepEqual(page.blocks[0].children.map(b => b.title),
    ['**You**\n' + question, '**ChatGPT**\n## Study plan created\n\nOpened beside the source.']);
}

for (const steer of [false, true]) {
  test(steer ? 'native-agent-study-plan-steer' : 'native-agent-study-plan',
    { skip: process.env.LOGSEQ_AGENT_E2E !== '1' }, () => withHost(fixture => studyPlan(fixture, steer)));
}

test('native-agent-dismisses-a-pending-proposal-on-source-navigation',
  { skip: process.env.LOGSEQ_AGENT_E2E !== '1' }, () => withHost(fixture => studyPlan(fixture, false, true)));

test('native-agent-create-page-tasks-and-search',
  { skip: process.env.LOGSEQ_AGENT_E2E !== '1' }, () => withHost(async fixture => {
    const send = (op, args = {}) => request(fixture, op, args);
    const nodes = async () => (await send('tree', { visible: true })).nodes;
    const click = async prefix => {
      const node = await waitFor(prefix, 8000, async () =>
        (await nodes()).find(n => n.identifier?.startsWith(prefix)));
      await send('click', { target: { identifier: node.identifier } });
    };
    await waitFor('journals', 15000, async () => (await send('state')).journalsStatus === 'loaded');
    const { repo } = await send('state');
    await click('split-add');
    const id = await splitQuery(send, 'Chats');
    await send('key', { key: 'Return' });
    await click('chats-' + id + '-signin');
    await click('chats-' + id + '-access');
    const source = (await nodes()).find(n => n.identifier?.startsWith('agent-source-') &&
      n.identifier !== 'agent-source-' + id);
    await click(source.identifier);
    for (const item of ['read', 'graph', 'whole', 'write', 'issue']) await click('agent-' + item);
    await click('chats-' + id + '-draft');
    await send('type', { text: 'Create the launch page and tasks, then search.' });
    await send('key', { key: 'Return' });
    await click('agent-approve-');
    await waitFor('task preview', 8000, async () => (await nodes()).some(n => n.text?.includes('Review launch notes')));
    const count = async () => (await send('invoke', { name: 'thread-api/q', args: [repo, [
      '[:find (count ?b) . :where [?b :block/page ?p] [?p :block/title "Launch checklist"] ' +
      '[?b :logseq.property/status ?s] [?s :db/ident :logseq.property/status.todo]]',
    ]] })).wire;
    assert.ok(!(await count()));
    await click('agent-approve-');
    await waitFor('search results', 10000, async () => (await nodes()).some(n => n.text === 'Found both tasks'));
    assert.equal(await count(), 2);
    await click('chats-' + id + '-new');
    await click('chats-' + id + '-history');
    const saved = await waitFor('saved launch conversation', 5000, async () =>
      (await nodes()).find(n => n.identifier?.startsWith('chats-' + id + '-') &&
        n.text?.startsWith('Create the launch page')));
    await click(saved.identifier);
    await waitFor('page title in chat history', 5000, async () =>
      (await nodes()).some(n => n.text === '[[Launch checklist]]'));
  }));

function capturePixels(fixture) {
  const scene = join(captureDir, 'scene');
  const pixels = async () => {
    for (const suffix of ['', '.context', '.bgra']) rmSync(scene + suffix, { force: true });
    process.kill(fixture.hostPid, 'SIGUSR1');
    await waitFor('captured frame', 5000, () => existsSync(scene + '.bgra'));
    return readFileSync(scene + '.bgra');
  };
  return pixels;
}

const withTerminal = run => withHost(async fixture => {
  const send = (op, fields) => request(fixture, op, fields);
  await waitFor('journals', 15000, async () => (await send('state')).journalsStatus === 'loaded');
  await send('click', { target: { identifier: 'split-add' } });
  const id = await splitQuery(send, 'Terminal');
  await send('key', { key: 'Return' });
  const terminal = await waitFor('terminal', 5000, async () =>
    (await send('tree', { visible: true })).nodes.find(n => n.identifier === 'terminal-' + id && n.focused));
  await delay(1000);
  await run({ fixture, send, terminal });
}, { prepare: dir => {
  captureDir = dir;
  const shell = join(dir, 'echo.sh');
  writeFileSync(shell, '#!/bin/sh\nstty raw -echo\nprintf "\\033[2;3H"\nexec tee "$0.raw"\n', { mode: 0o700 });
  return { SHELL: shell, LUI_GPU: 'cocoa', LOGSEQ_NATIVE_TREEDUMP: '1', LOGSEQ_NATIVE_SCENE_CAPTURE: join(dir, 'scene') };
} });

test('native-split-terminal-ime', { skip: process.platform !== 'darwin' }, () =>
  withTerminal(async ({ send, terminal }) => {
    const area = () => send('inputArea');
    const start = await area();
    const { backingScale } = await send('tree');
    assert.ok(Math.abs(start.y - terminal.rect.y / backingScale - 20) <= 1, JSON.stringify({ start, rect: terminal.rect }));
    await send('type', { text: 'a中' });
    const moved = await waitFor('three terminal cells', 3000, async () => {
      const r = await area();
      return r.x - start.x >= 21 && r.y === start.y && r;
    });
    await send('preedit', { text: 'zhong', cursor: 5 });
    await waitFor('preedit follows caret', 3000, async () => (await area()).x > moved.x);
    await send('preedit', { text: '', cursor: 0 });
    await waitFor('cancellation restores caret', 3000, async () => (await area()).x === moved.x);
    await send('type', { text: '\r\n' });
    await waitFor('next row', 3000, async () => (await area()).y === start.y + 20);
  }));

test('native-split-terminal-cursor', { skip: process.platform !== 'darwin' }, () =>
  withTerminal(async ({ fixture, send }) => {
    const pixels = capturePixels(fixture);
    await delay(1200);
    const first = await pixels();
    await waitFor('terminal blink', 3000, async () => !first.equals(await pixels()));
    await waitFor('terminal blink return', 3000, async () => first.equals(await pixels()));
    await send('type', { text: '\x1b[2 q' });
    await delay(200);
    const steady = await pixels();
    await delay(550);
    assert.ok(steady.equals(await pixels()), 'application requested steady cursor');
  }));

test('native-split-terminal-selection', { skip: process.platform !== 'darwin' }, () =>
  withTerminal(async ({ send, terminal }) => {
    const tree = () => send('tree', { visible: true });
    const before = await send('inputArea');
    const text = 'echo 中文';
    const route = (await send('state')).route;
    for (const key of ['G', 'A', 'G', 'S']) await send('key', { key });
    await send('wait');
    assert.equal((await send('state')).route, route);
    assert.ok(!(await tree()).nodes.some(n => n.text === 'Shortcuts'));
    await send('type', { text });
    const after = await waitFor('echoed text', 3000, async () => {
      const area = await send('inputArea');
      return area.x > before.x && area;
    });
    const { backingScale: s, nodes } = await tree();
    const x1 = (before.x + 2) * s, y1 = (before.y + 8) * s;
    const drag = (x2, y2) => send('drag', { x1, y1, x2, y2, steps: 8 });
    await drag((after.x - 2) * s, y1);
    assert.equal((await send('state')).selectedText, text);
    const note = nodes.find(n => n.parentBlockUuid && n.rect.x < terminal.rect.x);
    assert.ok(note);
    const { x, y } = pointIn(note.rect);
    await drag(x, y);
    await waitFor('plain terminal block', 5000, async () => (await tree()).nodes.some(n => n.text === text));
    await send('click', {target: {identifier: terminal.identifier}});
    await send('key', {key: 'Left', modifiers: ['Meta', 'Alt']});
    await waitFor('focus leaves terminal', 3000, async () =>
      (await tree()).nodes.some(n => n.identifier === terminal.identifier && !n.focused));
    await send('key', {key: 'Right', modifiers: ['Meta', 'Alt']});
    await waitFor('focus returns to terminal', 3000, async () =>
      (await tree()).nodes.some(n => n.identifier === terminal.identifier && n.focused));
    await send('key', { key: 'C', modifiers: ['Ctrl'] });
    const raw = () => readFileSync(join(captureDir, 'echo.sh.raw'), 'utf8');
    await waitFor('terminal received Ctrl+C', 3000, () => raw().endsWith('\x03'));
    assert.equal(raw(), text + '\x03', 'pane shortcuts must not send escape sequences');
  }));

test('opening the split picker loads the existing page once', () => withHost(async fixture => {
  const send = (op, fields = {}) => request(fixture, op, fields);
  await waitFor('journal', 15000, async () => (await send('state')).journalsStatus === 'loaded');
  await send('navigate', { path: '#/page/Contents' });
  await waitFor('Contents', 10000, async () => (await send('state')).page?.title === 'Contents');
  await waitFor('Contents placeholder', 5000, async () => {
    const { uuid } = (await send('state')).page;
    return (await send('tree', { visible: true })).nodes.some(n => n.parentBlockUuid === uuid);
  });
  const reads = () => readFileSync(join(dirname(fixture.socketPath), 'host.log'), 'utf8')
    .match(/invoke thread-api\/get-page-blocks-tree\b(?! done)/g)?.length ?? 0;
  const before = reads();
  await send('click', { target: { identifier: 'split-add' } });
  await splitInput(send);
  assert.equal(reads() - before, 1);
}, { prepare: () => ({ LOGSEQ_BOOT_TRACE: '1' }) }));

test('New split offers Contents before searching or visiting the page', () => withHost(async fixture => {
  const send = (op, fields) => request(fixture, op, fields);
  const nodes = async () => (await send('tree', { visible: true })).nodes;
  await waitFor('journal', 15000, async () => (await send('state')).journalsStatus === 'loaded');
  await send('click', { target: { identifier: 'split-add' } });
  await splitInput(send);
  const contents = async () => (await nodes()).filter(n => n.identifier?.startsWith('split-result-') &&
    (n.text === 'Contents' || n.label === 'Contents'));
  await waitFor('Contents shortcut', 3000, async () => (await contents()).length === 1);
  await send('click', { target: { id: (await contents())[0].id } });
  await waitFor('Contents in the new pane', 5000, async () => paneTitle(await nodes(), 3) === 'Contents');
  await send('click', { target: { identifier: 'split-add' } });
  await splitInput(send);
  await waitFor('recent pages', 3000, async () => (await contents()).length > 0);
  assert.equal((await contents()).length, 1);
  await splitQuery(send, 'Contents');
  assert.equal((await contents()).length, 1);
}));

test('New split moves the highlight without flashing both rows', { skip: process.platform !== 'darwin' }, () =>
  withHost(async fixture => {
    const send = (op, fields = {}) => request(fixture, op, fields);
    await waitFor('journal', 15000, async () => (await send('state')).journalsStatus === 'loaded');
    await send('click', { target: { identifier: 'split-add' } });
    await splitInput(send);
    await send('wait');
    const { nodes } = await send('tree', { visible: true });
    const rows = nodes.filter(n => n.identifier?.startsWith('split-result-')).slice(0, 2);
    const pixels = capturePixels(fixture);
    const backgrounds = async () => {
      const frame = await pixels();
      return rows.map(({ rect: r }) => {
        const x = Math.floor(r.x + r.width * 0.8);
        const y = Math.floor(r.y + r.height / 2);
        return frame.readUInt32LE(4 * (y * nodes[0].rect.width + x));
      });
    };
    const [selected, plain] = await backgrounds();
    assert.notEqual(selected, plain);
    await send('key', { key: 'Down' });
    await delay(40);
    assert.deepEqual(await backgrounds(), [plain, selected]);
    await send('scroll', { ...pointIn(rows[0].rect), dy: 0 });
    await send('wait');
    assert.deepEqual(await backgrounds(), [selected, plain]);
    await send('key', { key: 'Down' });
    await send('wait');
    assert.deepEqual(await backgrounds(), [plain, selected]);
  }, { prepare(dir) {
    captureDir = dir;
    return { LUI_GPU: 'cocoa', LOGSEQ_NATIVE_TREEDUMP: '1', LOGSEQ_NATIVE_SCENE_CAPTURE: join(dir, 'scene') };
  } }));

test('hovering old split results during a search cannot change the new selection', () => withHost(async fixture => {
  const send = (op, fields) => request(fixture, op, fields);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  await waitFor('journal', 15000, async () => (await send('state')).journalsStatus === 'loaded');
  await send('click', { target: { identifier: 'split-add' } });
  const field = await splitInput(send);
  const id = field.identifier.slice('split-search-'.length);
  const old = await waitFor('last initial choice', 5000, async () =>
    (await visible()).find(n => n.identifier?.startsWith('split-result-') && n.text === 'Contents'));
  const title = fixtureText('Narrow results');
  await send('type', { text: title });
  await send('scroll', { ...pointIn(old.rect), dy: 0 });
  await waitFor('new result', 5000, async () =>
    (await visible()).some(n => n.identifier === 'split-result-' + id + '-0' && n.text?.includes(title)));
  await send('key', { key: 'Return' });
  await waitFor('new page', 5000, async () => paneTitle(await visible(), id) === title);
}));

test('native-split-search-keeps-results', () => withHost(async fixture => {
  const send = (op, args) => request(fixture, op, args);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  await waitFor('journal', 15000, async () => (await send('state')).journalsStatus === 'loaded');
  await send('click', { target: { identifier: 'split-add' } });
  const field = await splitInput(send);
  const title = fixtureText('Quiet workspace');
  await send('type', { text: title });
  const choice = nodes => nodes.find(n => n.identifier?.startsWith('split-result-') &&
    (n.label?.includes(title) || n.text?.includes(title)));
  await waitFor('first results', 5000, async () => choice(await visible()));
  const suffix = ' notes';
  await send('type', { text: suffix });
  const during = await waitFor('input updated', 1000, async () => {
    const nodes = await visible();
    return nodes.some(n => n.identifier === field.identifier && n.text === title + suffix) && nodes;
  });
  assert.ok(choice(during), 'search results disappeared between keystrokes');
  await send('key', { key: 'Return' });
  await waitFor('only the latest query submitted', 6000, async () =>
    paneTitle(await visible(), field.identifier.slice('split-search-'.length)) === title + suffix);
}));

test('chat access follows the selected pane when its page changes',
  { skip: process.env.LOGSEQ_AGENT_E2E !== '1' }, () => withHost(async fixture => {
    const send = (op, fields) => request(fixture, op, fields);
    const nodes = async () => (await send('tree', { visible: true })).nodes;
    const click = async identifier => {
      await waitFor(identifier, 5000, async () => (await nodes()).some(n => n.identifier === identifier));
      await send('click', { target: { identifier } });
    };
    const { repo, journals: [journal] } = await waitFor('journal', 15000, async () => {
      const state = await send('state');
      return state.journals.length && state;
    });
    const { block, insert } = outlineFixture(send, repo);
    const { wire } = await send('invoke', { name: 'thread-api/get-case-page', args: [repo, 'Contents'] });
    const contents = wire.map.find(([k]) => k.kw === 'block/uuid')[1];
    await insert(contents, [block({ uuid: randomUUID() }, '[[' + journal.uuid + ']]')]);
    await send('navigate', { path: '#/page/Contents' });
    await waitFor('Contents', 5000, async () => (await send('state')).page?.title === 'Contents');
    await click('split-add');
    const id = await splitQuery(send, 'Chats');
    await send('key', { key: 'Return' });
    const chat = name => 'chats-' + id + '-' + name;
    await click(chat('signin'));
    await click(chat('access'));
    const source = (await nodes()).find(n => n.identifier?.startsWith('agent-source-') &&
      n.identifier !== 'agent-source-' + id);
    await click(source.identifier);
    for (const name of ['read', 'graph', 'once', 'issue']) await click('agent-' + name);
    await click(chat('access'));
    const grant = async () => (await nodes()).find(n => n.text?.includes('This session'))?.text;
    assert.match(await grant(), /Contents · pane 1 of 2/);
    await send('click', { target: { text: journal.title } });
    await waitFor('new source title', 5000, async () => (await grant())?.includes(journal.title));
    assert.ok((await nodes()).some(n => n.identifier?.startsWith('agent-revoke-')));
    await click(chat('access-back'));
    const label = async () => (await nodes()).find(n => n.identifier === chat('access'))?.text;
    assert.equal(await label(), journal.title + ' · pane 1 of 2');
    await send('navigate', { path: '#/page/Contents' });
    await waitFor('composer source title', 5000, async () => await label() === 'Contents · pane 1 of 2');
  }));
