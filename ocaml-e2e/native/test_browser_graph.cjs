const { test } = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync, writeFileSync } = require('node:fs');
const { createServer } = require('node:http');
const { join } = require('node:path');
const { fixtureText, request, waitFor, withHost } = require('./native_runtime.cjs');

test('browser navigation belongs to its graph when saved splits reuse leaf IDs',
  { skip: process.platform !== 'darwin' }, async t => {
    const secondGraph = fixtureText('TabGraph');
    const hits = new Map();
    const server = createServer((req, res) => {
      hits.set(req.url, (hits.get(req.url) ?? 0) + 1);
      res.setHeader('Cache-Control', 'no-store');
      res.setHeader('Content-Type', 'text/html');
      res.end('<p>Test page</p>');
    });
    await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
    t.after(() => server.close());
    const base = 'http://127.0.0.1:' + server.address().port;
    const compact = new URL(base).host;
    const storage = graph => 'ls-layout-state-v2-logseq_db_' + graph;
    const leaf = (id, payload) => ({ leaf: { id, payload, scroll: 0, back: [], fwd: [] } });
    const layout = path => JSON.stringify({
      version: 2, active_ws: 1, next_id: 5, next_z: 1,
      workspaces: [{ ws_id: 1, focus: 2, floating: [], root: { split: {
        id: 4, dir: 'h', ratio: 0.5, a: leaf(2, ['home']), b: leaf(3, ['browser', base + path]),
      } } }],
    });
    let prefs;
    await withHost(async fixture => {
      const send = (op, fields = {}) => request(fixture, op, fields);
      const nodes = async () => (await send('tree', { visible: true })).nodes;
      const choose = async token => {
        const node = await waitFor(token, 5000, async () =>
          (await nodes()).find(n => n.identifier === token || n.text === token));
        await send('click', { target: { id: node.id } });
        await send('wait');
      };
      const address = 'browser-3-address';
      const loaded = (graph, path, minimum = 1) => waitFor(graph + path, 12000, async () =>
        (await send('state')).repo === 'logseq_db_' + graph && (hits.get(path) ?? 0) >= minimum &&
        (await nodes()).some(n => n.identifier === address && n.text === compact && !n.focused));
      await loaded('Demo', '/one');
      await send('navigate', { path: '#/graphs' });
      await choose('Create a new graph');
      await send('type', { text: secondGraph });
      await choose('Submit');
      await loaded(secondGraph, '/two');
      for (const [graph, path] of [['Demo', '/one'], [secondGraph, '/two']]) {
        const previous = hits.get(path);
        await choose('graph-selector');
        await choose(graph);
        await loaded(graph, path, previous + 1);
      }
      await choose(address);
      await waitFor('click focus shows the full URL', 5000, async () => {
        const input = (await nodes()).find(n => n.identifier === address);
        return input?.focused && input.text === base + '/two';
      });
      await send('key', { key: 'End' });
      for (let i = 0; i < 3; i++) await send('key', { key: 'Backspace' });
      await send('type', { text: 'three' });
      await send('key', { key: 'Return' });
      await loaded(secondGraph, '/three');
      const saved = graph => {
        const values = JSON.parse(readFileSync(prefs, 'utf8'));
        return JSON.parse(values[storage(graph)]).workspaces[0].root.split.b.leaf.payload[1];
      };
      await waitFor('commit new URL', 5000, () => saved(secondGraph) === base + '/three');
      await choose('browser-3-back');
      await loaded(secondGraph, '/two');
      await waitFor('commit history', 5000, () => saved(secondGraph) === base + '/two');
      assert.equal(saved('Demo'), base + '/one');
    }, { prepare: async dir => {
      prefs = join(dir, 'state/ui-state.json');
      writeFileSync(prefs, JSON.stringify({
        'ls-left-sidebar-open?': 'true', 'ls-left-sidebar-width-px': '260',
        [storage('Demo')]: layout('/one'), [storage(secondGraph)]: layout('/two'),
      }));
      return { LOGSEQ_WIDTH: '1380', LOGSEQ_HEIGHT: '800', LUI_GPU: 'cocoa' };
    } });
  });
