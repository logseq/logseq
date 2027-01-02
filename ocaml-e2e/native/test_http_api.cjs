const { test } = require('node:test');
const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const { setTimeout: delay } = require('node:timers/promises');
const { once } = require('node:events');
const { createServer } = require('node:http');
const { basename, dirname, join } = require('node:path');
const { mkdirSync, readdirSync, readFileSync, writeFileSync } = require('node:fs');
const { fixtureText, request, waitFor, withHost, readClipboard } = require('./native_runtime.cjs');

test('native startup keeps the initial journal clear of automatic backups', () =>
  withHost(async fixture => {
    await waitFor('initial journal', 10000, async () =>
      (await request(fixture, 'state')).journalsStatus === 'loaded');
    const log = () => readFileSync(join(dirname(fixture.socketPath), 'host.log'), 'utf8');
    await waitFor('automatic backup', 10000, () => log().includes('invoke thread-api/backup-db-sqlite done'));
    const trace = log();
    const ready = trace.indexOf('initial route ready');
    assert.ok(ready >= 0 && ready < trace.indexOf('invoke thread-api/backup-db-sqlite'));
  }, { prepare: () => ({ LOGSEQ_BOOT_TRACE: '1' }) }));

async function listen(server) {
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  return server.address().port;
}

async function withApi(run, { mcp = false, setup } = {}) {
  const server = createServer();
  const port = await listen(server);
  server.close();
  await once(server, 'close');
  const token = randomUUID();
  const called = new Set();
  async function prepare(dir) {
    await setup?.(dir);
    const config = join(dir, 'configs.edn');
    writeFileSync(config, `{:server/host "127.0.0.1" :server/port ${port}
      :server/tokens [{:name "test" :value "${token}"}] :server/mcp-enabled? ${mcp} :server/autostart true}`, { mode: 0o600 });
    writeFileSync(join(dir, 'state', 'ui-state.json'), JSON.stringify({
      'http-server-enabled': 'true', 'system-theme?': 'false', theme: '"light"',
    }));
    return { LOGSEQ_SERVER_CONFIG: config };
  }
  async function post(method, args, auth = true) {
    return fetch(`http://127.0.0.1:${port}/api`, {
      method: 'POST', signal: AbortSignal.timeout(15_000),
      headers: { 'Content-Type': 'application/json', Connection: 'close',
        ...(auth ? { Authorization: 'Bearer ' + token } : {}) },
      body: JSON.stringify({ method: 'logseq.' + method, args }),
    });
  }
  async function api(method, ...args) {
    const response = await post(method, args);
    const result = await response.json();
    if (response.status !== 200) assert.fail(method + ' returned HTTP ' + response.status + ': ' + JSON.stringify(result).slice(0, 500));
    called.add(method);
    return result;
  }
  await withHost(async fixture => {
    const state = () => request(fixture, 'state', {});
    await waitFor('the new graph', 30_000, async () => (await state()).journals?.length);
    await run({ fixture, api, post, state, called, port });
  }, { prepare });
}

const has = (items, uuid) => items.some(item => item.uuid === uuid);
const ids = items => items.map(item => item.uuid);

async function preferences(api, graph) {
  assert.equal(await api('App.checkCurrentIsDBGraph'), true);
  const info = await api('App.getAppInfo');
  assert.ok(info.version && info.supportDb);
  assert.equal(await api('App.getInfo', 'version'), info.version);
  assert.equal((await api('App.getUserConfigs')).currentGraph, graph.url);
  await api('App.setThemeMode', 'dark');
  assert.equal((await api('App.getUserConfigs')).preferredThemeMode, 'dark');
  await api('App.setStateFromStore', 'ui/radix-color', 'blue');
  assert.equal(await api('App.getStateFromStore', ['ui/radix-color']), 'blue');
  await api('App.setCurrentGraphConfigs', { 'start-of-week': 2 });
  assert.equal(await api('App.getCurrentGraphConfigs', 'start-of-week'), 2);
  assert.equal((await api('App.getUserConfigs')).preferredStartOfWeek, 2);
  assert.equal(await api('DB.setFileContent', 'logseq/custom.css', '/* saved */'), true);
  assert.equal(await api('DB.getFileContent', 'logseq/custom.css'), '/* saved */');
  assert.equal(await api('App.forceSaveGraph'), true);
}

async function pages(api) {
  assert.ok((await api('Editor.getTodayPage')).uuid);
  const journal = await api('Editor.createJournalPage', '2025-03-19');
  assert.equal(journal.journalDay, 20250319);
  const page = await api('Editor.createPage', fixtureText('API project'));
  assert.equal((await api('Editor.getPage', page.title)).uuid, page.uuid);
  assert.ok(has(await api('Editor.getAllPages'), page.uuid));
  await waitFor('created page navigation', 5000,
    async () => (await api('Editor.getCurrentPage'))?.uuid === page.uuid);
  assert.equal((await api('App.getCurrentRoute')).pathParams.name, page.uuid);
  assert.ok(has(await api('App.getCurrentGraphRecent'), page.uuid));
  assert.deepEqual(await api('App.getCurrentGraphFavorites'), []);
  await api('App.invokeExternalCommand', 'logseq.page/toggle-favorite');
  await waitFor('favorite saved', 5000, async () => has(await api('App.getCurrentGraphFavorites'), page.uuid));
  await api('App.replaceState', 'page', { name: journal.uuid });
  await waitFor('journal navigation', 5000, async () => (await api('Editor.getCurrentPage'))?.uuid === journal.uuid);
  await api('App.pushState', 'page', { name: page.uuid });
  await waitFor('page navigation', 5000, async () => (await api('Editor.getCurrentPage'))?.uuid === page.uuid);
  return page;
}

async function blocks(api, page, fixture) {
  const uuid = await api('Editor.newBlockUUID');
  assert.match(uuid, /^[0-9a-f-]{36}$/);
  const block = await api('Editor.insertBlock', page.uuid, fixtureText('First block'), { customUUID: uuid });
  assert.equal(block.uuid, uuid);
  await api('Editor.updateBlock', uuid, 'Riverstone');
  assert.equal((await api('Editor.getBlock', uuid)).title, 'Riverstone');
  const last = await api('Editor.appendBlockInPage', page.title, fixtureText('Last'));
  const first = await api('Editor.prependBlockInPage', page.title, fixtureText('Start'));
  const tree = () => api('Editor.getPageBlocksTree', page.uuid);
  assert.deepEqual(ids(await tree()), [first.uuid, uuid, last.uuid]);
  assert.equal((await api('Editor.getPreviousSiblingBlock', uuid)).uuid, first.uuid);
  assert.equal((await api('Editor.getNextSiblingBlock', uuid)).uuid, last.uuid);
  await api('Editor.moveBlock', last.uuid, first.uuid);
  assert.deepEqual(ids(await api('Editor.getCurrentPageBlocksTree')), [first.uuid, last.uuid, uuid]);
  await api('Editor.removeBlock', last.uuid);
  assert.deepEqual(ids(await tree()), [first.uuid, uuid]);
  const children = await api('Editor.insertBatchBlock', uuid, [{ content: fixtureText('Red') }, { content: fixtureText('Blue') }]);
  assert.deepEqual(children.map(b => b.title), [fixtureText('Red'), fixtureText('Blue')]);
  assert.deepEqual(ids((await tree())[1].children), ids(children));
  await waitFor('rendered children', 5000, async () =>
    (await request(fixture, 'tree', { target: { text: fixtureText('Blue') } })).nodes.length);
  for (const collapsed of [true, false]) {
    await api('Editor.setBlockCollapsed', uuid, collapsed);
    await waitFor('persisted collapse state', 5000,
      async () => Boolean((await api('Editor.getBlock', uuid))['collapsed?']) === collapsed);
  }
  await api('Editor.setBlockIcon', uuid, 'tabler-icon', 'star');
  assert.equal((await api('Editor.getBlock', uuid))[':logseq.property/icon'].id, 'star');
  await api('Editor.removeBlockIcon', uuid);
  assert.ok(!(await api('Editor.getBlock', uuid))[':logseq.property/icon']);
  return block;
}

async function queries(api, page, block) {
  const query = '[:find ?e :where [?e :block/name "' + fixtureText('api project').normalize('NFC') + '"]]';
  assert.deepEqual(await api('DB.customQuery', query), [page.id]);
  assert.equal(await api('DB.datascriptQuery',
    '[:find ?e . :in $ ?a ?b ?c ?name :where [?e :block/name ?name]]',
    null, 2, 3, page.name), page.id);
  assert.ok(has(await api('DB.q', '(page "' + fixtureText('API project') + '")'), block.uuid));
  await waitFor('full-text indexing', 10_000,
    async () => has((await api('Editor.search', 'Riverstone')).blocks, block.uuid));
  const ref = await api('Editor.insertBlock', page.uuid, 'See [[API target]]');
  const references = await api('Editor.getPageLinkedReferences', 'API target');
  assert.deepEqual(ids(references[page.id]), [ref.uuid]);
}

async function editing(api, block, fixture) {
  const { uuid } = block;
  await api('Editor.editBlock', uuid, { pos: 5 });
  assert.equal(await api('Editor.checkEditing'), uuid);
  assert.equal((await api('Editor.getCurrentBlock')).uuid, uuid);
  assert.equal(await api('Editor.getEditingBlockContent'), 'Riverstone');
  await api('Editor.restoreEditingCursor');
  await waitFor('focused block editor', 5000, async () => {
    const tree = await request(fixture, 'tree', { target: { kind: 'extension:logseq-editor' }, visible: false });
    return tree.nodes.some(node => node.focused);
  });
  assert.equal((await api('Editor.getEditingCursorPosition')).pos, 5);
  await api('Editor.insertAtEditingCursor', ' 水 ');
  assert.equal(await api('Editor.getEditingBlockContent'), 'River 水 stone');
  await api('Editor.saveFocusedCodeEditorContent');
  await waitFor('saved editor buffer', 5000,
    async () => (await api('Editor.getBlock', uuid)).title === 'River 水 stone');
  await api('Editor.insertAtEditingCursor', 'new ');
  await api('Editor.exitEditingMode');
  await waitFor('editor exit', 5000, async () => await api('Editor.checkEditing') === false);
  await waitFor('pending changes committed on exit', 5000,
    async () => (await api('Editor.getBlock', uuid)).title === 'River 水 new stone');
  await api('Editor.selectBlock', uuid);
  assert.deepEqual(ids(await api('Editor.getSelectedBlocks')), [uuid]);
  await api('Editor.clearSelectedBlocks');
  assert.deepEqual(await api('Editor.getSelectedBlocks'), []);
}

async function schema(api, page, block) {
  const parent = await api('Editor.createTag', fixtureText('Vehicle'));
  const tag = await api('Editor.createTag', fixtureText('Bicycle'));
  const readTag = () => api('Editor.getTag', tag.uuid);
  assert.equal((await readTag()).title, tag.title);
  assert.ok(has(await api('Editor.getAllTags'), tag.uuid));
  assert.deepEqual(ids(await api('Editor.getTagsByName', tag.title)), [tag.uuid]);
  assert.ok(has(await api('cli.listTags', {}), tag.uuid));
  const parents = async () => (await readTag())[':logseq.property.class/extends'];
  await api('Editor.addTagExtends', tag.uuid, parent.uuid);
  assert.ok((await parents()).includes(parent.id));
  await api('Editor.removeTagExtends', tag.uuid, parent.uuid);
  assert.ok(!(await parents()).includes(parent.id));
  await api('Editor.addBlockTag', block.uuid, tag.uuid);
  assert.ok(has(await api('Editor.getTagObjects', tag.uuid), block.uuid));
  await api('Editor.removeBlockTag', block.uuid, tag.uuid);
  assert.ok(!has(await api('Editor.getTagObjects', tag.uuid), block.uuid));

  const prop = await api('Editor.upsertProperty', fixtureText('TestFinish'), { type: 'default' });
  assert.equal((await api('Editor.getProperty', prop.title)).uuid, prop.uuid);
  assert.ok(has(await api('Editor.getAllProperties'), prop.uuid));
  assert.ok(has(await api('cli.listProperties', {}), prop.uuid));
  await api('Editor.addTagProperty', tag.uuid, prop.title);
  assert.ok((await readTag())[':logseq.property.class/properties'].includes(prop.id));
  await api('Editor.removeTagProperty', tag.uuid, prop.title);
  assert.ok(!(await readTag())[':logseq.property.class/properties']?.includes(prop.id));
  const link = await api('Editor.upsertProperty', fixtureText('TestVehicle'), { type: 'node' });
  await api('Editor.setPropertyNodeTags', link.uuid, [tag.id]);
  assert.deepEqual((await api('Editor.getProperty', link.title))[':logseq.property/classes'], [tag.id]);
  await api('Editor.upsertBlockProperty', block.uuid, prop.title, 'Gloss');
  const value = await api('Editor.getBlockProperty', block.uuid, prop.title);
  assert.equal(value.value, 'Gloss');
  assert.equal((await api('Editor.getBlockProperties', block.uuid))[prop.ident], 'Gloss');
  await api('Editor.upsertBlockProperty', page.uuid, prop.title, fixtureText('Matte'));
  assert.equal((await api('Editor.getPageProperties', page.uuid))[prop.ident], fixtureText('Matte'));
  const matte = await api('Editor.getBlockProperty', page.uuid, prop.title);
  await api('Editor.addPropertyValueChoices', prop.title, [value.uuid, matte.uuid]);
  assert.equal(await api('DB.datascriptQuery',
    '[:find ?p . :in $ ?e :where [?e :block/closed-value-property ?p]]', value.id), prop.id);
  await api('Editor.removeBlockProperty', page.uuid, prop.title);
  assert.equal(await api('Editor.getBlockProperty', page.uuid, prop.title), null);
  await api('Editor.removeProperty', link.title);
  assert.ok(!has(await api('Editor.getAllProperties'), link.uuid));
}

async function cli(api) {
  const title = fixtureText('CLI project');
  const ops = [{ operation: 'add', entityType: 'page', data: { title } }];
  assert.match(await api('cli.upsertNodes', ops, { dryRun: true }), /^Dry run:/);
  assert.equal(await api('Editor.getPage', title), null);
  assert.match(await api('cli.upsertNodes', ops), /Added: \{:page 1\}/);
  const page = (await api('cli.getPageData', title)).entity;
  assert.equal(page.title, title);
  assert.ok(has(await api('cli.listPages', {}), page.uuid));
  const tree = () => api('Editor.getPageBlocksTree', page.uuid);
  const args = { targetId: page.uuid, blocks: [{ title: fixtureText('Parent'), children: [{ title: fixtureText('Child') }] }, { title: fixtureText('Move me') }] };
  assert.equal((await api('cli.insertBlockTree', args, { dryRun: true }))['dry-run'], true);
  assert.deepEqual(await tree(), []);
  const [parent, moved] = (await api('cli.insertBlockTree', args)).blocks;
  assert.deepEqual(ids(await tree()), [parent.uuid, moved.uuid]);
  const move = { blockIds: [moved.uuid], targetId: parent.uuid, position: 'first-child' };
  assert.equal((await api('cli.moveBlocks', move, { dryRun: true })).moved, false);
  assert.deepEqual(ids(await tree()), [parent.uuid, moved.uuid]);
  assert.equal((await api('cli.moveBlocks', move)).moved, true);
  assert.deepEqual(ids((await tree())[0].children), [moved.uuid, parent.children[0].uuid]);
}

async function recycle(api) {
  const page = await api('Editor.createPage', fixtureText('Recycling'));
  assert.equal(await api('Editor.renamePage', page.uuid, 'Renamed'), true);
  assert.equal((await api('Editor.getPage', 'Renamed')).uuid, page.uuid);
  const deleted = () => api('DB.datascriptQuery',
    '[:find ?date . :in $ ?page :where [?page :logseq.property/deleted-at ?date]]', page.id);
  await api('Editor.deletePage', page.uuid);
  assert.ok(await deleted());
  await api('Editor.restorePage', page.uuid);
  assert.equal(await deleted(), null);
  await api('Editor.deletePage', page.uuid);
  await api('Editor.deleteRecycledPagePermanently', page.uuid);
  assert.equal(await api('Editor.getPage', page.uuid), null);
}

async function transfers(api, dir) {
  // Import an actual page export after permanently removing its original.
  const original = await api('Editor.createPage', fixtureText('Import source'));
  await api('Editor.insertBlock', original.uuid, fixtureText('Exported text'));
  const data = await api('DB.exportEdn', { 'export-type': 'page', 'page-id': original.id });
  assert.equal(data.graph, 'Demo');
  assert.match(data['export-body'], /Exported text/);
  await api('Editor.deletePage', original.uuid);
  await api('Editor.deleteRecycledPagePermanently', original.uuid);
  assert.equal(await api('Editor.getPage', original.uuid), null);
  await api('DB.importEdn', data['export-body']);
  assert.equal((await api('Editor.getPageBlocksTree', original.title))[0].title, fixtureText('Exported text'));

  async function download(method, suffix) {
    await api(method);
    const file = await waitFor(suffix + ' download', 15_000,
      () => readdirSync(dir).find(name => name.endsWith(suffix)));
    return join(dir, file);
  }
  const db = await download('App.downloadGraphDB', '.sqlite');
  assert.equal(execFileSync('sqlite3', ['-readonly', db, 'PRAGMA quick_check;'], { encoding: 'utf8' }).trim(), 'ok');
  const zip = await download('App.downloadGraphPages', '.zip');
  execFileSync('unzip', ['-tq', zip]);
  assert.match(execFileSync('unzip', ['-Z1', zip], { encoding: 'utf8' }), /db\.sqlite$/m);
}

async function appUi(api, state, fixture, page) {
  const visible = async target => (await request(fixture, 'tree', { target, visible: true })).nodes.length;
  for (const open of [false, true]) {
    await api('App.setLeftSidebarVisible', open);
    await waitFor('left sidebar', 5000, async () => (await state()).leftSidebarOpen === open);
  }
  const text = fixtureText('Native HTTP notification');
  assert.equal(await api('App.showMsg', text, 'success', { key: 'saved' }), 'saved');
  await waitFor('notification', 5000, () => visible({ text }));
  await api('UI.closeMsg', 'saved');
  await waitFor('dismissed notification', 5000, async () => !await visible({ text }));
  // Local developers can opt into launching their actual default browser.
  const route = (await state()).route;
  assert.equal(await api('App.openExternalLink', 'file:///unsupported'), null);
  assert.equal((await state()).route, route);
  if (process.env.LOGSEQ_NATIVE_E2E_OPEN_URL === '1') {
    const path = '/' + randomUUID();
    let opened = false;
    const receiver = createServer((req, res) => {
      if (req.method === 'GET' && req.url === path) opened = true;
      res.writeHead(204, { Connection: 'close' }).end();
    });
    try {
      const port = await listen(receiver);
      await api('App.openExternalLink', 'http://127.0.0.1:' + port + path);
      await waitFor('browser to request the local URL', 20_000, () => opened);
    } finally {
      receiver.close();
      receiver.closeAllConnections();
    }
  }
  await api('App.showThemes');
  await waitFor('themes dialog', 5000, () => visible({ kind: 'dialog' }));
  await request(fixture, 'key', { key: 'Escape', modifiers: [] });
}

test('native HTTP API uses a real graph', () => withApi(async ({ fixture, api, state, called }) => {
  const graph = await api('App.getCurrentGraph');
  assert.equal(graph.path, join(dirname(fixture.socketPath), 'graphs', 'Demo'));
  await preferences(api, graph);
  const page = await pages(api);
  const block = await blocks(api, page, fixture);
  await queries(api, page, block);
  await editing(api, block, fixture);
  await cli(api);
  await schema(api, page, block);
  await recycle(api);
  await transfers(api, dirname(fixture.socketPath));
  await appUi(api, state, fixture, page);
  // getInfo and closeMsg extend the 98 methods shared with the original SDK.
  called.delete('App.getInfo');
  called.delete('UI.closeMsg');
  assert.equal(called.size, 98);
}));

test('native error notifications can be copied and survive dismissal in the log', () =>
  withApi(async ({ fixture, api }) => {
    const message = 'Could not open example page\nDetails with  two spaces';
    const log = () => readFileSync(join(dirname(fixture.socketPath), 'host.log'), 'utf8');
    const nodes = async () => (await request(fixture, 'tree', { visible: true })).nodes;
    await api('App.showMsg', message, 'error', { key: 'example' });
    const copy = await waitFor('notification copy action', 5000, async () =>
      (await nodes()).find(n => n.kind === 'button' && n.label === 'Copy to clipboard'));
    if (process.platform === 'linux') {
      const { frame } = await request(fixture, 'click', { target: { id: copy.id } });
      // Click only queues input. Let the host own the X11 selection before querying it.
      await request(fixture, 'wait', { afterFrame: frame });
      await waitFor('full error on clipboard', 5000, async () => (await readClipboard()) === message);
    }
    await api('UI.closeMsg', 'example');
    await waitFor('notification dismissal', 5000, async () => !(await nodes()).some(n => n.id === copy.id));
    assert.equal(log().split(message).length - 1, 1);
  }));

test('arrow navigation reveals both ends of an ordinary page', () =>
  withApi(async ({ fixture, api, state }) => {
    const send = (op, args) => request(fixture, op, args);
    const key = key => send('key', { key });
    const visible = async identifier =>
      (await send('tree', { visible: true, target: { identifier } })).nodes[0]?.rect;
    const page = await api('Editor.createPage', fixtureText('Outlining'), {}, { redirect: false });
    const { blocks } = await api('cli.insertBlockTree', {
      targetId: page.uuid, blocks: Array.from({ length: 48 }, (_, i) => ({ title: 'Item ' + i })),
    });
    await send('navigate', { path: '#/page/' + encodeURIComponent(page.title) });
    const first = blocks[0].uuid, last = blocks.at(-1).uuid;
    const row = uuid => visible('ls-block-' + uuid);
    const start = await waitFor('first block', 5000, () => row(first));
    const port = await visible('main-content-container');
    await send('click', { target: { identifier: 'block-content-' + first } });
    for (const editing of [true, false]) {
      if (!editing) await key('Escape');
      const at = uuid => waitFor((editing ? 'editor ' : 'selection ') + uuid, 5000, async () => {
        const s = await state();
        return (editing ? s.editing?.uuid === uuid : s.selected.includes(uuid)) && row(uuid);
      });
      // Each vertical edit needs layout before the next queued key can run.
      // Check progress in bursts so the deadline covers a bounded number of frames.
      const traverse = async (direction, rows) => {
        await at(rows[0].uuid);
        await send('wait');
        for (let i = 1; i < rows.length; ++i) {
          await key(direction);
          if (i % 12 === 0 || i === rows.length - 1) await at(rows[i].uuid);
        }
      };
      await traverse('Down', blocks);
      await send('wait');
      const end = await row(last);
      assert.ok(end.y + end.height < port.y + port.height, 'Show the space after the last block');
      await traverse('Up', [...blocks].reverse());
      await send('wait');
      assert.equal((await row(first)).y, start.y, 'Bring the page heading back into view');
    }
  }));

test('heading icons and guides share the sibling bullet axis', () =>
  withApi(async ({ fixture, api }) => {
    const page = await api('Editor.createPage', 'Guides', {}, { redirect: false });
    const plain = await api('Editor.appendBlockInPage', page.uuid, 'Plain');
    const heading = await api('Editor.appendBlockInPage', page.uuid, '# Heading');
    await api('Editor.setBlockIcon', heading.uuid, 'tabler-icon', 'scale');
    await api('Editor.insertBatchBlock', heading.uuid, [{ content: 'Child' }]);
    await request(fixture, 'navigate', { path: '#/page/Guides' });
    const tree = await waitFor('heading guide', 5000, async () => {
      const { nodes } = await request(fixture, 'tree', { visible: true });
      return nodes.some(n => n.dataAttrs?.includes('data-guide-owner\x1f' + heading.uuid)) && nodes;
    });
    const center = n => n.rect.x + n.rect.width / 2;
    const bullet = block => center(tree.find(n => n.identifier === 'dot-' + block.uuid));
    assert.equal(bullet(heading), bullet(plain));
    for (const guide of tree.filter(n => n.dataAttrs?.includes('data-guide-owner\x1f' + heading.uuid))) {
      assert.equal(center(guide), bullet(plain));
    }
  }));

test('long block drag previews stay compact next to the pointer', () =>
  withApi(async ({ fixture, api }) => {
    const page = await api('Editor.createPage', 'Preview', {}, { redirect: false });
    const block = await api('Editor.appendBlockInPage', page.uuid, 'Long paragraph '.repeat(40));
    const send = (op, args) => request(fixture, op, args);
    await send('navigate', { path: '#/page/Preview' });
    const dot = await waitFor('bullet', 5000, async () =>
      (await send('tree', { visible: true, target: { identifier: 'dot-' + block.uuid } })).nodes[0]?.rect);
    await send('drag', { x1: dot.x + 8, y1: dot.y + 8, x2: dot.x + 88, y2: dot.y + 40,
      steps: 8, holdMs: 80, escape: true });
    const preview = (await send('tree', { target: { identifier: 'drag-preview' } })).nodes[0].rect;
    assert.equal(preview.width, 320);
    assert.ok(preview.x > dot.x);
  }));

test('move a subtree through a long child list and drag it under another block', () =>
  withApi(async ({ fixture, api, state }) => {
    const send = (op, args) => request(fixture, op, args);
    const key = (key, modifiers = []) => send('key', { key, modifiers });
    const visible = async identifier =>
      (await send('tree', { visible: true, target: { identifier } })).nodes[0]?.rect;
    const page = await api('Editor.createPage', fixtureText('Reorder'), {}, { redirect: false });
    const parent = await api('Editor.appendBlockInPage', page.uuid, fixtureText('Parent'));
    const siblings = await api('Editor.insertBatchBlock', parent.uuid,
      Array.from({ length: 40 }, (_, i) => ({ content: 'Child ' + i })));
    const [moving, , , target] = siblings;
    const [child] = await api('Editor.insertBatchBlock', moving.uuid, [{ content: 'Nested' }]);
    const children = async () => (await api('Editor.getPageBlocksTree', page.uuid))[0].children;
    const bullet = () => visible('dot-' + moving.uuid);
    const move = async (direction, index) => {
      for (let i = 1; i < siblings.length; ++i) {
        await key(direction, [process.platform === 'darwin' ? 'Meta' : 'Alt', 'Shift']);
      }
      await waitFor('subtree at index ' + index, 15000, async () => {
        const row = (await children())[index];
        return row?.uuid === moving.uuid && row.children[0]?.uuid === child.uuid;
      });
      await send('wait');
      await waitFor('moved block visible after ' + direction, 5000, bullet);
    };
    await send('navigate', { path: '#/page/' + encodeURIComponent(page.title) });
    await waitFor('first child', 5000, bullet);
    await send('click', { target: { identifier: 'block-content-' + moving.uuid } });
    await waitFor('editing the subtree', 5000, async () => (await state()).editing?.uuid === moving.uuid);
    await send('wait');
    await key('Left');
    await move('Down', siblings.length - 1);
    await send('type', { text: 'X' });
    await waitFor('typing after moving', 5000, async () => (await state()).editing?.text === 'Child X0');
    await key('Escape');
    await waitFor('selected subtree', 5000, async () => (await state()).selected.includes(moving.uuid));
    await move('Up', 0);
    assert.deepEqual((await state()).selected, [moving.uuid]);
    const from = await bullet();
    const to = await visible('block-content-' + target.uuid);
    await send('drag', { x1: from.x + from.width / 2, y1: from.y + from.height / 2,
      x2: to.x + 3 * to.height, y2: to.y + to.height * 0.7, steps: 20, holdMs: 100 });
    await waitFor('drop with the entire subtree', 5000, async () => {
      const rows = await children();
      const nested = rows.find(row => row.uuid === target.uuid).children[0];
      return rows.length === siblings.length - 1 && nested?.uuid === moving.uuid &&
        nested.title === 'Child X0' && nested.children[0]?.uuid === child.uuid;
    });
  }));

test('moving down into a block taller than the viewport keeps its first line visible', () =>
  withApi(async ({ fixture, api, state }) => {
    const send = (op, args) => request(fixture, op, args);
    const page = await api('Editor.createPage', fixtureText('Long block'), {}, { redirect: false });
    const first = await api('Editor.appendBlockInPage', page.uuid, fixtureText('Start'));
    const last = await api('Editor.appendBlockInPage', page.uuid, 'Long paragraph '.repeat(400));
    await send('navigate', { path: '#/page/' + encodeURIComponent(page.title) });
    const visible = async identifier =>
      (await send('tree', { visible: true, target: { identifier } })).nodes.length > 0;
    await waitFor('first block', 5000, () => visible('block-content-' + first.uuid));
    await send('click', { target: { identifier: 'block-content-' + first.uuid } });
    await waitFor('editing the first block', 5000, async () => (await state()).editing?.uuid === first.uuid);
    await send('key', { key: 'Down' });
    await waitFor('editing the long block', 5000, async () => (await state()).editing?.uuid === last.uuid);
    await send('wait');
    assert.ok(await visible('dot-' + last.uuid), 'The first line of the editor must stay on screen');
  }));

test('arrows navigate the page title, block, text and URL properties in display order', () =>
  withApi(async ({ fixture, api, state }) => {
    const send = (op, args) => request(fixture, op, args);
    const tree = async () => (await send('tree', { visible: true })).nodes;
    const page = await api('Editor.createPage', fixtureText('Team notes'), {}, { redirect: false });
    const first = await api('Editor.appendBlockInPage', page.uuid, 'hello');
    const last = await api('Editor.appendBlockInPage', page.uuid, 'world');
    async function property(name, type, value) {
      const prop = await api('Editor.upsertProperty', name, { type });
      await api('Editor.upsertBlockProperty', first.uuid, prop.title, value);
      return api('Editor.getBlockProperty', first.uuid, prop.title);
    }
    const text = await property('Notes', 'default', 'draft');
    const url = await property('Website', 'url', 'https://example.org');
    await send('navigate', { path: '#/page/' + encodeURIComponent(page.title) });
    const row = (nodes, block) => nodes.find(n => n.identifier === 'ls-block-' + block.uuid);
    const nodes = await waitFor('value row', 5000, async () => {
      const nodes = await tree();
      return row(nodes, text) && nodes;
    });
    assert.equal(row(nodes, first).transition, 'transform 0.3s ease');
    assert.equal(row(nodes, text).transition, row(nodes, first).transition);
    await send('click', { target: { identifier: 'block-content-' + first.uuid } });
    const editing = (block, caret) => waitFor('editing ' + block.uuid, 5000, async () => {
      const editor = (await state()).editing;
      return editor?.uuid === block.uuid && editor.caret === caret && editor;
    });
    const press = key => send('key', { key });
    await editing(first, 5);
    await press('Up');
    await waitFor('page title editor', 5000, async () =>
      (await tree()).some(n => n.identifier === 'editor-edit-block-' + page.uuid));
    await send('type', { text: 'X' });
    await press('Down');
    await editing(first, 5);
    await waitFor('renamed page after the title editor closes', 5000, async () => {
      const current = await state();
      return current.page?.uuid === page.uuid && current.page.title === page.title + 'X';
    });
    await press('Left');
    await press('Left');
    await press('Down');
    await editing(text, 3);
    await send('type', { text: 'X' });
    await press('Down');
    await editing(url, 4);
    await press('Down');
    await editing(last, 4);
    await press('Down');
    await editing(last, 5);
    await press('Up');
    await editing(url, 5);
    await press('Up');
    assert.equal((await editing(text, 5)).text, 'draXft');
    await press('Up');
    await editing(first, 5);
    await waitFor('property edit saved', 5000, async () =>
      (await api('Editor.getBlock', text.uuid)).title === 'draXft');
  }));

test('reaction search selects the focused emoji with arrow keys and Enter', () =>
  withApi(async ({ fixture, api }) => {
    const send = (op, args) => request(fixture, op, args);
    const tree = async () => (await send('tree', { visible: true })).nodes;
    const find = (name, predicate) => waitFor(name, 5000, async () => (await tree()).find(predicate));
    const page = await api('Editor.createPage', fixtureText('Reactions'), {}, { redirect: false });
    const block = await api('Editor.appendBlockInPage', page.uuid, fixtureText('Reaction target'));
    await send('navigate', { path: '#/page/' + page.uuid });
    const dot = await find('block bullet', n => n.identifier === 'dot-' + block.uuid);
    await send('click', { target: { id: dot.id }, button: 3 });
    const reaction = await find('reaction menu', n => n.label === 'Add reaction');
    await send('click', { target: { id: reaction.id } });
    await find('emoji search', n => n.kind === 'search-field' && n.focused);
    await send('type', { text: 'happy' });
    const emojis = async () => (await tree()).filter(n => n.kind === 'extension:logseq-em-emoji');
    const results = await waitFor('happy results', 5000, async () => {
      const nodes = await emojis();
      return nodes.length === 15 && nodes;
    });
    const target = results[1].text;
    for (const key of ['Right', 'Right', 'Left', 'Down', 'Up', 'Return']) {
      await send('key', { key });
    }
    await waitFor('chosen reaction', 5000, async () => {
      const nodes = await emojis();
      return nodes.length === 1 && nodes[0].text === target;
    });
  }));

test('property pills leave room for an empty number and constrain long node options', () =>
  withApi(async ({ fixture, api }) => {
    const send = (op, args) => request(fixture, op, args);
    const tree = async () => (await send('tree', { visible: true })).nodes;
    const find = (name, predicate) => waitFor(name, 5000, async () => (await tree()).find(predicate));
    const page = await api('Editor.createPage', 'Project', {}, { redirect: false });
    const block = await api('Editor.appendBlockInPage', page.uuid, 'Properties');
    const target = await api('Editor.createPage', 'Link target', {}, { redirect: false });
    const longTitle = 'Long candidate with needle '.repeat(12);
    await api('Editor.appendBlockInPage', page.uuid, longTitle.trim());
    for (const [name, type, value] of [['Count', 'number', 7], ['Related', 'node', target.uuid]]) {
      const prop = await api('Editor.upsertProperty', name, { type });
      await api('Editor.upsertBlockProperty', block.uuid, prop.title, value);
    }
    await send('navigate', { path: '#/page/' + page.uuid });
    const number = await find('number', n => n.label === '7');
    await send('click', { target: { id: number.id } });
    const scalar = n => n.identifier?.startsWith('property-scalar-') && n.focused;
    await find('number editor', scalar);
    await send('key', { key: 'Backspace' });
    const empty = await find('empty number editor', n => scalar(n) && n.text === '');
    assert.ok(empty.rect.width >= empty.rect.height * 2);
    await send('type', { text: '8' });
    await send('key', { key: 'Return' });
    await find('saved number', n => n.label === '8');
    const node = await find('node picker', n =>
      n.identifier?.startsWith('property-nav-') && n.identifier.endsWith('/Related'));
    await send('click', { target: { id: node.id } });
    await find('picker search', n => n.kind === 'text-field' && n.focused);
    await send('type', { text: 'needle' });
    const field = await find('filtered options', n => n.focused && n.text === 'needle');
    const { option, fieldWidth } = await waitFor('wrapped option', 5000, async () => {
      const nodes = await tree();
      const popover = nodes.findIndex(n => n.kind === 'popover');
      const option = popover >= 0 && nodes.slice(popover).find(n => n.text === longTitle.trim());
      return option && { option, fieldWidth: nodes.find(n => n.id === field.id).rect.width };
    });
    // Native tree bounds are in device pixels. The search row is 32 logical pixels tall.
    assert.ok(fieldWidth <= 600 * field.rect.height / 32);
    assert.ok(option.rect.width <= fieldWidth);
    assert.ok(option.rect.height > field.rect.height);
  }));

test('split search previews multiline blocks without a loading row', () =>
  withApi(async ({ fixture, api, state }) => {
    const send = (op, args) => request(fixture, op, args);
    const tree = async () => (await send('tree', { visible: true })).nodes;
    const click = identifier => send('click', { target: { identifier } });
    const page = await api('Editor.createPage', fixtureText('Review notes'), {}, { redirect: false });
    const title = 'Flashcardpractice\n\n  Review 中文 📚\nNext session';
    const block = await api('Editor.appendBlockInPage', page.uuid, title);
    await click('split-add');
    await waitFor('split search', 5000, async () =>
      (await tree()).some(n => n.identifier?.startsWith('split-search-') && n.focused));
    await send('type', { text: 'flashcardpractice' });
    assert.ok(!(await tree()).some(n => n.text === 'Loading...'));
    const result = await waitFor('block preview', 5000, async () =>
      (await tree()).find(n => n.identifier?.startsWith('split-result-') && n.text?.startsWith('Flashcardpractice')));
    assert.equal(result.text, 'Flashcardpractice Review 中文 📚 Next session');
    await click(result.identifier);
    await waitFor('original page', 5000, async () => (await state()).page?.uuid === page.uuid);
    assert.equal((await api('Editor.getBlock', block.uuid)).title, title);
  }));

async function reviewCard(api) {
  const page = await api('Editor.createPage', fixtureText('Recall practice'), {}, { redirect: false });
  const [tag] = await api('Editor.getTagsByName', 'Card');
  const { blocks: [card] } = await api('cli.insertBlockTree', {
    targetId: page.uuid, blocks: [{ title: 'Question', children: [{ title: 'Answer' }] }],
  });
  await api('Editor.addBlockTag', card.uuid, tag.uuid);
  return card;
}

async function openReview(fixture) {
  const send = (op, fields) => request(fixture, op, fields);
  const visible = async () => (await send('tree', { visible: true })).nodes;
  const click = async identifier => {
    const node = await waitFor(identifier, 5000, async () => (await visible()).find(n => n.identifier === identifier));
    await send('click', { target: { id: node.id } });
  };
  await click('split-add');
  await waitFor('split search', 5000, async () =>
    (await visible()).some(n => n.identifier?.startsWith('split-search-') && n.focused));
  await send('type', { text: 'Flashcards' });
  await waitFor('Flashcards result', 5000, async () =>
    (await visible()).some(n => n.identifier?.startsWith('split-result-') && n.text === 'Flashcards'));
  await send('key', { key: 'Return' });
  await click('card-answers');
  return { visible, click };
}

test('Flashcards panes grade a shared card once and allow deliberate practice', () =>
  withApi(async ({ api, fixture }) => {
    const card = await reviewCard(api);
    const { visible, click } = await openReview(fixture);
    await openReview(fixture);
    const buttons = async name => (await visible()).filter(n => n.identifier === name);
    await waitFor('two revealed cards', 5000, async () => (await buttons('card-good')).length === 2);
    const reps = async () => {
      const props = await api('Editor.getBlockProperties', card.uuid);
      return props[':logseq.property.fsrs/state']?.reps;
    };
    await click('card-good');
    await waitFor('both queues finished', 5000, async () => (await buttons('card-practice-again')).length === 2);
    assert.equal(await reps(), 1);
    await click('card-practice-again');
    await click('card-answers');
    await click('card-good');
    await waitFor('practice grade', 5000, async () => (await reps()) === 2);
  }));

async function reviewIntervals({ api, fixture }, custom) {
  await reviewCard(api);
  const { visible, click } = await openReview(fixture);
  const ratings = async single => {
    const rows = await waitFor('revealed card in ' + (single ? 'single pane' : 'split'), 5000, async () => {
      const tree = await visible();
      return tree.some(n => n.identifier === 'single-pane') === single &&
        tree.some(n => n.identifier === 'card-good') && tree;
    });
    const x = rating => rows.find(n => n.identifier === 'card-' + rating).rect.x;
    assert.equal(x('good') < x('again'), custom, 'native rating order');
    return rows.filter(n => /^\d+ (minute|day)s?$/.test(n.text)).length;
  };
  if (custom) {
    const nodes = await visible();
    const tab = nodes.find(n => n.identifier === 'ws-1');
    assert.ok(tab && nodes.some(n => n.text === '1' && n.rect.x >= tab.rect.x &&
      n.rect.x < tab.rect.x + tab.rect.width && n.rect.y < tab.rect.y + tab.rect.height), 'tab badge');
  }
  await click('pane-2-minimize');
  assert.equal(await ratings(true), 4);
  await click('pane-thumb-2');
  assert.equal(await ratings(false), 0);
  await click('pane-2-close');
  assert.equal(await ratings(true), 4);
  await click('card-good');
}

test('Flashcards only shows review intervals when the pane is alone', () =>
  withApi(ctx => reviewIntervals(ctx, false)));

test('SDK tab badge and answer footer preserve native review intervals', () => withApi(async ctx => {
  await reviewIntervals(ctx, true);
}, { setup: dir => require('./plugin_preview.cjs').install(dir,
  join(__dirname, '../../libs/examples/workspace-controls/index.ts'), {
    id: 'controls', version: '1.0.0', name: 'Controls', main: 'main.mjs', capabilities: ['editor-command'],
  }) }));

test('Editor.createPage redirect controls navigation', () => withApi(async ({ api, state }) => {
  const initial = (await state()).route;
  const uuid = randomUUID();
  const page = await api('Editor.createPage', 'Background', { Status: 'Ready' },
    { redirect: false, customUUID: uuid });
  assert.equal(page.uuid, uuid);
  assert.equal((await api('Editor.getBlockProperty', uuid, 'Status')).value, 'Ready');
  assert.ok(!has(await api('App.getCurrentGraphRecent'), uuid));
  assert.equal((await state()).route, initial);
  for (const opts of [{}, { redirect: false }, { redirect: 'yes' }]) {
    assert.equal((await api('Editor.createPage', page.title, {}, opts)).uuid, page.uuid);
    assert.equal((await state()).route, initial);
  }
  const journal = await api('Editor.createPage', '2025-04-23', {}, { journal: true, redirect: false });
  assert.equal(journal.journalDay, 20250423);
  assert.equal((await state()).route, initial);
  const reused = await api('Editor.createPage', '2025-04-23', {}, { journal: true });
  assert.equal(reused.uuid, journal.uuid);
  assert.equal((await state()).route, initial);

  async function expectOpen(title, opts) {
    const opened = await api('Editor.createPage', title, {}, opts);
    await waitFor(title + ' navigation', 5000, async () => (await state()).page?.uuid === opened.uuid);
  }
  await expectOpen(page.title, { redirect: true });
  await expectOpen('New page', { redirect: true });
  await expectOpen('Default', {});
  await expectOpen('Nonboolean', { redirect: 'yes' });
  await expectOpen('2025-04-24', { journal: true });
}));

test('App.relaunch restores HTTP access to the same graph until App.quit', () => withApi(async ({ fixture, api, post }) => {
  const graph = await api('App.getCurrentGraph');
  const page = await api('Editor.createPage', 'Persistent page');
  const block = await api('Editor.insertBlock', page.uuid, fixtureText('Before relaunch'));
  assert.equal((await post('App.quit', [], false)).status, 401);
  assert.equal((await post('App.relaunch', [true])).status, 400);
  assert.equal(await api('App.relaunch'), null);
  const status = await Promise.race([fixture.hostExit, delay(30_000, 'timeout', { ref: false })]);
  assert.equal(status, 'exit 0', 'original host must exit after relaunch');

  // Poll only reads. Retrying a lifecycle command could restart the replacement.
  await waitFor('the relaunched HTTP server', 30_000, async () => {
    try {
      return (await api('App.getCurrentGraph'))?.path === graph.path;
    } catch (error) {
      if (['ECONNREFUSED', 'ECONNRESET', 'UND_ERR_SOCKET'].includes(error.cause?.code)) return false;
      throw error;
    }
  });
  assert.deepEqual(await api('App.getCurrentGraph'), graph);
  assert.equal((await post('App.getCurrentGraph', [], false)).status, 401);
  assert.equal((await api('Editor.getBlock', block.uuid)).title, fixtureText('Before relaunch'));
  await api('Editor.updateBlock', block.uuid, 'After relaunch');
  assert.equal((await api('Editor.getBlock', block.uuid)).title, 'After relaunch');
  assert.deepEqual(await api('DB.customQuery',
    '[:find ?e :where [?e :block/name "persistent page"]]'), [page.id]);

  // Workers and capture helpers can outlive the app in its detached group.
  const hostName = basename(process.env.LOGSEQ_NATIVE_HOST_BIN ?? 'logseq_native.exe');
  const processes = execFileSync('ps', ['-ww', '-axo', 'pid=,pgid=,comm='], { encoding: 'utf8' });
  const replacement = processes.trim().split('\n').map(line => line.trim().split(/\s+/))
    .find(([, group, ...command]) => Number(group) === fixture.hostPid && basename(command.join(' ')) === hostName);
  assert.ok(replacement, 'replacement host running in the fixture process group');
  const pid = Number(replacement[0]);
  assert.notEqual(pid, fixture.hostPid);
  assert.equal(await api('App.quit'), null);
  await waitFor('replacement process exit', 15_000, () => {
    try {
      process.kill(pid, 0);
      return false;
    } catch (error) {
      if (error.code === 'ESRCH') return true;
      throw error;
    }
  });
  await assert.rejects(post('App.getCurrentGraph', []), error => error.cause?.code === 'ECONNREFUSED');
}));

test('exitEditingMode preserves unsaved edits to an existing comment', () => withApi(async ({ api, post, fixture, state }) => {
  const page = await api('Editor.createPage', 'Comment drafts');
  await waitFor('comment page', 5000, async () => (await api('Editor.getCurrentPage'))?.uuid === page.uuid);
  const block = await api('Editor.insertBlock', page.uuid, 'Review schedule');
  await api('Editor.selectBlock', block.uuid);
  await api('App.invokeExternalCommand', 'logseq.editor/add-comment');
  const click = target => request(fixture, 'click', { target });
  const type = text => request(fixture, 'type', { text });
  const editing = async text => (await state()).editing?.text === text;
  await waitFor('new comment editor', 5000, () => editing(''));
  await type(fixtureText('Review Friday'));
  await waitFor('comment text', 5000, () => editing(fixtureText('Review Friday')));
  await click({ label: 'Submit' });
  const edit = await waitFor('saved comment', 5000, async () => {
    const { nodes } = await request(fixture, 'tree', { visible: true });
    return nodes.find(node => node.identifier?.startsWith('ce-'));
  });
  await click({ identifier: edit.identifier });
  await waitFor('existing comment editor', 5000, () => editing(fixtureText('Review Friday')));
  const uuid = (await state()).editing.uuid;
  await type(' afternoon');
  const updated = fixtureText('Review Friday') + ' afternoon';
  await waitFor('unsaved edit', 5000, () => editing(updated));
  const response = await post('Editor.exitEditingMode', []);
  assert.equal(response.status, 500);
  assert.match(await response.text(), /submit or cancel/i);
  assert.ok(await editing(updated));
  assert.equal((await api('Editor.getBlock', uuid)).title, fixtureText('Review Friday'));
  await click({ label: 'Submit' });
  await waitFor('submitted edit', 5000, async () =>
    (await api('Editor.getBlock', uuid)).title === updated);
}));

test('macOS logseq links capture text and open graph destinations', { skip: process.platform !== 'darwin' }, () =>
  withApi(async ({ fixture, api, state }) => {
    // Address only the disposable host, even if another app owns logseq://.
    const sender = join(dirname(fixture.socketPath), 'open-link');
    execFileSync('swiftc', ['-o', sender, '-'], { input: `
      import Carbon
      import Foundation
      let target = NSAppleEventDescriptor(processIdentifier: Int32(CommandLine.arguments[1])!)
      let event = NSAppleEventDescriptor(eventClass: AEEventClass(kInternetEventClass),
        eventID: AEEventID(kAEGetURL), targetDescriptor: target,
        returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
      event.setParam(NSAppleEventDescriptor(string: CommandLine.arguments[2]), forKeyword: keyDirectObject)
      try event.sendEvent(options: .waitForReply, timeout: 5)
    ` });
    const open = url => execFileSync(sender, [String(fixture.hostPid), url]);
    const capture = args => open('logseq://x-callback-url/quickCapture?' + new URLSearchParams(args));
    const today = await api('Editor.getTodayPage');
    const blocks = page => api('Editor.getPageBlocksTree', page.uuid);
    capture({ title: 'Example', url: 'https://example.com', page: 'TODAY', append: true });
    await waitFor('today capture', 5000, async () =>
      (await blocks(today)).some(b => b.title.includes('[Example](https://example.com)')));
    assert.equal((await state()).route, '/');

    await api('Editor.createPage', '2025-04-23', {}, { journal: true, redirect: false });
    for (const [day, journalTitle] of [['2025-04-23', 'Apr 23rd, 2025'], ['2025-04-24', 'Apr 24th, 2025']]) {
      capture({ page: day, content: 'Dated capture', append: true });
      const journal = await waitFor('journal destination', 5000, () =>
        api('Editor.getPage', journalTitle));
      await waitFor('captured date', 5000, async () =>
        (await blocks(journal)).some(b => b.title.includes('Dated capture')));
    }

    const title = 'Inbox 中 + %20';
    await api('App.setCurrentGraphConfigs', {
      'quick-capture-templates': { text: '{text} {url}' },
      'quick-capture-options': { 'default-page': title, 'redirect-page?': true },
    });
    capture({ content: '  Highlight 🌿  ', title: 'A & B', append: true });
    const page = await waitFor('capture page', 5000, () => api('Editor.getPage', title));
    await waitFor('capture redirect', 5000, async () => (await state()).page?.uuid === page.uuid);
    const first = (await blocks(page))[0];
    assert.equal(first.title, 'Highlight 🌿 A & B');
    await waitFor('capture focus', 5000, async () => (await state()).editing?.uuid === first.uuid);
    await api('Editor.exitEditingMode');
    await api('Editor.editBlock', first.uuid, { pos: 4 });
    assert.equal((await state()).editing.caret, 4);
    capture({ content: 'insert', title: 'here' });
    await waitFor('capture at cursor', 5000, async () =>
      (await api('Editor.getEditingBlockContent')) === 'High\ninsert herelight 🌿 A & B');
    capture({ page: title, content: 'next', title: 'clip', append: true });
    await waitFor('named page append', 5000, async () => (await blocks(page)).at(-1)?.title === 'next clip');

    const empty = await api('Editor.appendBlockInPage', title, '');
    capture({ content: 'reuse', title: 'blank', append: true });
    await waitFor('blank row reuse', 5000, async () =>
      (await api('Editor.getBlock', empty.uuid)).title === 'reuse blank');
    assert.equal((await blocks(page)).length, 3);
    await waitFor('caret at the end of the reused capture', 5000, async () => {
      const { editing } = await state();
      return editing?.uuid === empty.uuid && editing.text === 'reuse blank' &&
        editing.caret === editing.text.length && (editing.anchor === null || editing.anchor === editing.caret);
    });
    capture({ content: 'at', title: 'cursor', page: 'TODAY' });
    await waitFor('cursor precedes page without append', 5000, async () =>
      (await state()).editing?.text === 'reuse blank\nat cursor');

    open('logseq://graph/%20Demo%20?block-id=' + first.uuid);
    await waitFor('linked block', 5000, async () => (await state()).route === '/page/' + first.uuid);
    open('logseq://graph/Demo?page=' + encodeURIComponent(title));
    await waitFor('linked page', 5000, async () => (await state()).page?.uuid === page.uuid);
    open('logseq://graph/Demo?page=' + encodeURIComponent(title) + '&block-id=' + first.uuid);
    await waitFor('linked block in page', 5000, async () => (await state()).selected.includes(first.uuid));

    await api('App.setCurrentGraphConfigs', {
      'quick-capture-templates': { text: '{date} {url}' },
      'quick-capture-options': { 'insert-today?': true, 'prettify-url?': false },
    });
    const video = 'https://youtu.be/abcDEFG1234';
    capture({ title: 'Movie', url: video, append: true });
    const expected = today.title + ' [Movie](' + video + ')';
    await waitFor('plain video link in journal', 5000, async () => (await blocks(today)).at(-1)?.title === expected);
    assert.equal((await state()).page.uuid, page.uuid);
    const plugin = join(dirname(fixture.socketPath), '.logseq', 'plugins', 'org.link-test');
    mkdirSync(plugin, { recursive: true });
    writeFileSync(join(plugin, 'manifest.json'), JSON.stringify({
      id: 'org.link-test', name: 'Link test', version: '1', main: 'main.mjs',
      capabilities: ['editor-command', 'graph-read', 'graph-write'],
    }));
    writeFileSync(join(plugin, 'main.mjs'), `export async function run(host) {
      await host.subscribeEvent('external-model', async (current, { key, payload }) => {
        await current.createPage(key + ' ' + payload, { redirect: false });
        return [];
      });
      await host.registerChrome({ kind: 'command-palette', key: 'clip.receive', label: 'Clip' },
        async (current, { args }) => {
          await current.createPage('command ' + args[0], { redirect: false });
          return [];
        });
      return [];
    }`);
    await fixture.restart();
    assert.equal((await blocks(today)).at(-1).title, expected);
    assert.equal((await api('Editor.getBlock', empty.uuid)).title, 'reuse blank\nat cursor');

    for (const [group, prefix] of [['models', 'clip.receive'], ['commands', 'command']]) {
      const payload = '中 + %20';
      const params = new URLSearchParams({ action: 'plugin.org.link-test.' + group + '.clip.receive', payload });
      open('logseq://x-callback-url/invokeCommand?' + params);
      await waitFor('plugin ' + group, 5000, () => api('Editor.getPage', prefix + ' ' + payload));
    }

    const missing = 'Dec 22nd, 2034';
    open('logseq://graph/Demo?page=' + encodeURIComponent(missing));
    open('logseq://handbook/');
    await waitFor('handbook panel', 5000, async () =>
      (await request(fixture, 'tree', { visible: true })).nodes.some(n => n.identifier === 'handbook-panel'));
    assert.equal(await api('Editor.getPage', missing), null);
    const original = (await state()).route;
    open('logseq://new-window/Demo?page=' + encodeURIComponent(title) + '&block-id=' + first.uuid);
    const hash = '#/?graph-repo=logseq_db_Demo&page=' + encodeURIComponent(title) + '&block-id=' + first.uuid;
    await waitFor('separate window with page and anchor', 5000, () =>
      execFileSync('ps', ['-ww', '-axo', 'pid=,pgid=,command='], { encoding: 'utf8' })
        .split('\n').some(line => {
          const [pid, group] = line.trim().split(/\s+/);
          return Number(group) === fixture.hostPid && Number(pid) !== fixture.hostPid &&
            line.endsWith('--initial-hash ' + hash);
        }));
    assert.equal((await state()).route, original);
  }));

test('scoped MCP reads, approval, replay, conflict and revocation', {
  skip: process.platform !== 'linux' && 'Uses the isolated X11 clipboard',
}, () => withApi(async ({ fixture, api, port }) => {
  const nodes = async () => (await request(fixture, 'tree', { visible: true })).nodes;
  const button = prefix => waitFor(prefix, 6000, async () =>
    (await nodes()).find(n => n.identifier?.startsWith(prefix)));
  const click = async prefix => {
    const { identifier } = await button(prefix);
    await request(fixture, 'click', { target: { identifier } });
  };
  const page = await api('Editor.createPage', 'Study notes', {}, { redirect: false });
  const insert = title => api('cli.insertBlockTree', { targetId: page.uuid, blocks: [{ title }] });
  const { blocks: [note] } = await insert('Active recall');
  await request(fixture, 'navigate', { path: '#/settings' });
  await click('developer');
  for (const key of ['source-', 'read', 'graph', 'whole', 'write', 'once', 'issue']) {
    await click('agent-' + key);
  }
  await button('agent-revoke-');
  let token = await readClipboard();
  assert.ok(token.startsWith('logseq_agent_'));
  let session, seq = 0;
  const rpc = async (method, params = {}) => {
    const headers = { Authorization: 'Bearer ' + token, Accept: 'application/json, text/event-stream',
      'Content-Type': 'application/json' };
    if (session) headers['Mcp-Session-Id'] = session;
    const id = method.startsWith('notifications/') ? undefined : ++seq;
    const res = await fetch('http://127.0.0.1:' + port + '/mcp', {
      method: 'POST', headers, signal: AbortSignal.timeout(12000),
      body: JSON.stringify({ jsonrpc: '2.0', id, method, params }),
    });
    if (res.status !== 200) return res.status;
    session ??= res.headers.get('mcp-session-id');
    const line = (await res.text()).split('\n').find(line => line.startsWith('data:'));
    return JSON.parse(line.slice(5)).result;
  };
  await rpc('initialize', { protocolVersion: '2025-11-25', capabilities: {}, clientInfo: { name: 'study', version: '1' } });
  await rpc('notifications/initialized');
  const names = (await rpc('tools/list')).tools.map(t => t.name);
  assert.ok(names.includes('insertBlockTree') && !names.includes('openPage'));
  const tool = async (name, args) => {
    const result = await rpc('tools/call', { name, arguments: args });
    const parsed = JSON.parse(result.content[0].text);
    if (!result.isError) assert.deepEqual(result.structuredContent, parsed);
    return parsed;
  };
  const context = async () => (await tool('getAppContext', {})).context;
  const read = async () => (await tool('getPage', { context: await context(), uuid: page.uuid }))
    .items.map(item => item.title);
  const edit = { context: await context(), targetId: note.uuid, key: 'study-1',
    blocks: [{ title: 'Study plan', depth: 0 }, { title: 'Review tomorrow', depth: 1 }] };
  const decide = async (name, args, decision, intervene) => {
    const result = tool(name, args);
    await button('agent-' + decision + '-');
    await waitFor('preview', 3000, async () => (await nodes()).some(n => n.text === 'Review tomorrow' ||
      n.text?.includes('Study plan') || n.text?.includes('Practice')));
    if (intervene) await intervene();
    await click('agent-' + decision + '-');
    return result;
  };
  const cancelled = tool('insertBlockTree', { ...edit, key: 'cancel' });
  await button('agent-approve-');
  assert.equal(await rpc('notifications/cancelled', { requestId: seq }), 202);
  assert.equal((await cancelled).error.code, 'cancelled');
  assert.equal((await decide('insertBlockTree', edit, 'deny')).error.code, 'denied');
  assert.deepEqual(await read(), ['Study notes', 'Active recall']);
  const result = await decide('insertBlockTree', edit, 'approve');
  assert.equal(result.changed.length, 2);
  assert.deepEqual(await tool('insertBlockTree', edit), result);
  assert.equal((await tool('insertBlockTree', { ...edit, targetId: page.uuid })).error.code, 'conflict');
  assert.deepEqual(await read(), ['Study notes', 'Active recall', 'Study plan', 'Review tomorrow']);
  const overlap = await tool('moveBlocks', {
    context: await context(), key: 'overlap', targetId: page.uuid, blockIds: result.changed,
  });
  assert.equal(overlap.error.code, 'denied');
  const uuid = result.changed[1];
  await decide('upsertNodes', { context: await context(), key: 'update', nodes: [{ uuid, title: 'Practice' }] }, 'approve');
  await decide('moveBlocks', { context: await context(), key: 'move', targetId: page.uuid, blockIds: [uuid] }, 'approve');
  const block = await tool('getBlock', { context: await context(), uuid: result.changed[0] });
  assert.deepEqual(block.items.map(b => b.title), ['Study plan']);
  const stale = await decide('insertBlockTree', { ...edit, key: 'study-2', context: await context() },
    'approve', () => insert('Another edit'));
  assert.equal(stale.error.code, 'conflict');
  assert.deepEqual(await read(), ['Study notes', 'Active recall', 'Study plan', 'Practice', 'Another edit']);
  const created = await decide('upsertNodes', { context: await context(), key: 'page',
    nodes: [{ uuid: null, title: 'Practice notes' }] }, 'approve');
  const wide = { uuid: created.changed[0] };
  const createdPage = await tool('getPage', { context: await context(), uuid: wide.uuid });
  assert.equal(createdPage.items[0].title, 'Practice notes');
  const matches = await tool('searchBlocks', { context: await context(), query: 'Practice' });
  assert.deepEqual(matches.items.map(item => item.uuid), [uuid]);
  const practice = await tool('getBlock', { context: await context(), uuid: matches.items[0].uuid });
  assert.equal(practice.items[0].title, 'Practice');
  await api('cli.insertBlockTree', { targetId: wide.uuid,
    blocks: Array.from({ length: 120 }, (_, n) => ({ title: 'Vocabulary ' + n })) });
  const large = await tool('searchBlocks', { context: await context(), query: 'Vocabulary' });
  assert.equal(large.items.length, 100);
  assert.equal(large.truncated, 'rows');
  assert.ok(Buffer.byteLength(JSON.stringify(large)) < 65536);
  await waitFor('preview dismissal', 4000, async () =>
    !(await nodes()).some(n => n.identifier?.startsWith('agent-approve-')));
  await click('agent-revoke-');
  await waitFor('revocation', 4000, async () =>
    !(await nodes()).some(n => n.identifier?.startsWith('agent-revoke-')));
  assert.equal(await rpc('tools/list'), 401);

  await click('agent-issue');
  await button('agent-revoke-');
  token = await readClipboard();
  session = undefined;
  await rpc('initialize', { protocolVersion: '2025-11-25', capabilities: {}, clientInfo: { name: 'switch', version: '1' } });
  await rpc('notifications/initialized');
  assert.ok((await rpc('tools/list')).tools.length);
  const clickText = async text => {
    const { id } = await waitFor(text, 8000, async () => (await nodes()).find(n => n.text === text));
    await request(fixture, 'click', { target: { id } });
  };
  await request(fixture, 'navigate', { path: '#/graphs' });
  await clickText('Create a new graph');
  await request(fixture, 'wait', {});
  await request(fixture, 'type', { text: 'SecondGraph' });
  await clickText('Submit');
  await waitFor('second graph', 15000, async () => (await request(fixture, 'state', {})).repo === 'logseq_db_SecondGraph');
  assert.equal(await rpc('tools/list'), 401);
}, { mcp: true }));

test('a linked reference opens while the worker waits for token refresh', () =>
  withApi(async ({ api, fixture, state }) => {
    const source = await api('Editor.createPage', 'Source');
    const target = await api('Editor.createPage', '页面', {}, { redirect: false });
    const journal = await api('Editor.getTodayPage');
    const title = { identifier: 'page-menu-title-' + source.uuid };
    await waitFor('source page mounted before its first backlink', 5000, async () =>
      (await state()).page?.uuid === source.uuid &&
      (await request(fixture, 'tree', { visible: true, target: title })).nodes.length);
    await api('Editor.appendBlockInPage', journal.uuid, 'See [[Source]] and [[页面]]');
    const link = { kind: 'link', text: target.title };
    await waitFor('inline link inside Linked References', 5000, async () =>
      (await state()).page?.uuid === source.uuid &&
      (await request(fixture, 'tree', { visible: true, target: link })).nodes.length);

    const { repo } = await state();
    const registry = readFileSync(join(dirname(fixture.socketPath), 'root', 'server-list'), 'utf8');
    const worker = registry.trim().split(/\s+/)[1];
    const server = createServer();
    const port = await listen(server);
    try {
      const pending = once(server, 'request', { signal: AbortSignal.timeout(5000) });
      const refresh = fetch(`http://127.0.0.1:${worker}/v1/invoke?method=thread-api%2Fensure-id%26access-token`, {
        method: 'POST', headers: { 'Content-Type': 'application/transit+json' },
        signal: AbortSignal.timeout(15000),
        body: JSON.stringify([repo, ['^ ', '~:auth/refresh-token', 'fixture',
          '~:auth/oauth-client-id', 'fixture', '~:auth/oauth-token-url', `http://127.0.0.1:${port}/token`]]),
      });
      const [req, res] = await Promise.race([pending, refresh.then(() => assert.fail('Expected a token request'))]);
      req.resume();
      try {
        await request(fixture, 'click', { target: link });
        await waitFor('destination before token response', 5000, async () =>
          (await state()).page?.uuid === target.uuid);
        assert.ok(!res.destroyed, 'Token refresh should still be pending');
      } finally {
        res.writeHead(503).end('{}');
        await refresh;
      }
    } finally {
      server.close();
    }
  }));

test('native-reference-breadcrumbs', () => withApi(async ({ api, fixture, state }) => {
  const page = await api('Editor.createPage', 'Reference target');
  const journal = await api('Editor.getTodayPage');
  const titles = ['12/11', 'First ancestor ' + 'long title '.repeat(30),
    'Second ancestor ' + 'long title '.repeat(30)];
  const blocks = titles.reduceRight((children, title) => [{ title, children }],
    [{ title: 'See [[Reference target]]' }]);
  const { blocks: [root] } = await api('cli.insertBlockTree', { targetId: journal.uuid, blocks });
  const first = root.children[0];
  const second = first.children[0];
  await api('App.pushState', 'page', { name: journal.uuid });
  for (const [index, target] of [[1, first], [2, second]]) {
    await api('App.pushState', 'page', { name: page.uuid });
    const { nodes, backingScale } = await waitFor('linked reference path', 5000, async () => {
      if ((await state()).page?.uuid !== page.uuid) return false;
      const tree = await request(fixture, 'tree', { visible: true });
      return titles.every(title => tree.nodes.some(n => n.text === title)) && tree;
    });
    const crumbs = titles.map(title => nodes.find(n => n.text === title));
    for (const [i, { rect }] of crumbs.entries()) {
      assert.ok(rect.width > 0 && rect.width <= 224 * backingScale);
      assert.ok(rect.height > 0 && rect.height <= 24 * backingScale);
      if (i === 0) continue;
      const previous = crumbs[i - 1].rect;
      assert.ok(previous.x + previous.width < rect.x, 'adjacent labels leave room for their separator');
      assert.ok(Math.abs(rect.y - previous.y) <= backingScale, 'the path stays on one line');
    }
    await request(fixture, 'click', { target: { id: crumbs[index].id } });
    await waitFor('clicked ancestor opens', 5000, async () => {
      const { route, page: opened } = await state();
      return route === '/page/' + target.uuid && opened?.uuid === target.uuid;
    });
  }
}));

test('history back from a zoomed block keeps typing on the containing page', () =>
  withApi(async ({ fixture, api, state }) => {
    const send = (op, args) => request(fixture, op, args);
    const mac = process.platform === 'darwin';
    const page = await api('Editor.createPage', 'Zoom', {}, { redirect: false });
    const block = await api('Editor.appendBlockInPage', page.uuid, 'note');
    const target = { identifier: 'block-content-' + block.uuid };
    await send('navigate', { path: '#/page/Zoom' });
    await waitFor('block on page', 5000, async () => (await send('tree', { visible: true, target })).nodes.length);
    await send('click', { target });
    await waitFor('block editor', 5000, async () => (await state()).editing?.caret === 4);
    await send('key', mac ? { key: '.', modifiers: ['Meta'] } : { key: 'Right', modifiers: ['Alt'] });
    await waitFor('zoomed editor', 5000, async () => {
      const { page: zoomed, editing } = await state();
      return zoomed?.uuid === block.uuid && editing?.uuid === block.uuid;
    });
    await send('key', { key: '[', modifiers: [mac ? 'Meta' : 'Ctrl'] });
    await waitFor('return to page', 5000, async () => (await state()).page?.uuid === page.uuid);
    await send('wait');
    await send('type', { text: 's' });
    await waitFor('typing in the original block', 5000, async () => {
      const { editing } = await state();
      return editing?.uuid === block.uuid && editing.text === 'notes';
    });
  }));

test('history back from a zoomed block selects the folded ancestor of a hidden editor', () =>
  withApi(async ({ fixture, api, state }) => {
    const send = (op, args) => request(fixture, op, args);
    const mac = process.platform === 'darwin';
    const page = await api('Editor.createPage', 'Fold', {}, { redirect: false });
    const parent = await api('Editor.appendBlockInPage', page.uuid, fixtureText('Parent'));
    const [child] = await api('Editor.insertBatchBlock', parent.uuid, [{ content: fixtureText('Child') }]);
    const childVisible = async () =>
      (await send('tree', { visible: true, target: { identifier: 'ls-block-' + child.uuid } })).nodes.length;
    await send('navigate', { path: '#/page/Fold' });
    await waitFor('visible child', 5000, childVisible);
    await send('click', { target: { identifier: 'control-' + parent.uuid } });
    await waitFor('folded parent', 5000, async () => !await childVisible());
    await send('wait');
    await send('click', { target: { identifier: 'block-content-' + parent.uuid } });
    await waitFor('editing parent', 5000, async () => (await state()).editing?.uuid === parent.uuid);
    await send('key', mac ? { key: '.', modifiers: ['Meta'] } : { key: 'Right', modifiers: ['Alt'] });
    await waitFor('expanded zoom', 5000, childVisible);
    await send('key', { key: 'Down' });
    await waitFor('editing child', 5000, async () => (await state()).editing?.uuid === child.uuid);
    await send('key', { key: '[', modifiers: [mac ? 'Meta' : 'Ctrl'] });
    await waitFor('return to folded parent', 5000, async () => (await state()).selected.includes(parent.uuid));
    assert.ok(!(await state()).editing);
    assert.equal(await childVisible(), 0);
  }));

test('a zoomed block keeps unlinked mentions when its references open', () =>
  withApi(async ({ fixture, api, state }) => {
    const page = await api('Editor.createPage', 'Projects', {}, { redirect: false });
    const block = await api('Editor.appendBlockInPage', page.uuid, 'Project Atlas');
    const journal = await api('Editor.getTodayPage');
    await api('Editor.appendBlockInPage', journal.uuid, 'See [[' + block.uuid + ']]');
    await api('Editor.appendBlockInPage', journal.uuid, 'Discuss Project Atlas tomorrow');
    const visible = async target => (await request(fixture, 'tree', { visible: true, target })).nodes[0];
    await request(fixture, 'navigate', { path: '#/page/' + block.uuid });
    const button = await waitFor('zoomed reference count', 5000, async () =>
      (await state()).page?.uuid === block.uuid && visible({ label: 'Open block references' }));
    await request(fixture, 'click', { target: { id: button.id } });
    await waitFor('unlinked mentions on the zoomed block', 5000, () =>
      visible({ identifier: 'view-tab-urefs' }));
  }));
