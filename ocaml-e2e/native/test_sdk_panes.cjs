const { test } = require('node:test');
const assert = require('node:assert/strict');
const { join, resolve } = require('node:path');
const { writeFileSync } = require('node:fs');
const { install } = require('./plugin_preview.cjs');
const { request, waitFor, withHost } = require('./native_runtime.cjs');

function prepare(recipe, options = {}) {
  return async dir => {
    const entry = resolve(__dirname, '../../libs/examples', recipe, 'index.ts');
    await install(dir, entry, {
      id: 'desk', name: 'Desk', version: '1.0.0', main: 'main.mjs',
      capabilities: ['editor-command'], ...options,
    });
    return { LOGSEQ_WIDTH: '1500', LOGSEQ_HEIGHT: '800' };
  };
}

function controls(fixture) {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const nodes = async () => (await send('tree', { visible: true })).nodes;
  const until = (label, select) => waitFor(label, 8000, async () => select(await nodes()));
  const click = async identifier => {
    await waitFor('graph loaded', 15000, async () => (await send('state')).phase === 'ready');
    await until(identifier, tree => tree.some(n => n.identifier === identifier));
    await send('click', { target: { identifier } });
  };
  const open = async () => {
    await click('split-add');
    await until('search', tree => tree.some(n => n.identifier?.startsWith('split-search-') && n.focused));
    await send('type', { text: 'Counter' });
    await until('Counter', tree => tree.some(n => n.identifier?.startsWith('split-result-') &&
      (n.label === 'Counter' || n.text === 'Counter')));
    await send('key', { key: 'Return' });
  };
  const manager = async () => {
    await click('plugin-toolbar-plugins-manager');
    await click('pm-x-plugins');
    await until('Desk package', tree => tree.some(n => n.text === 'Desk'));
  };
  return { send, until, click, open, manager };
}

for (const recipe of ['counter', 'independent-panes']) {
  test('SDK opening lifetime · ' + recipe, () => withHost(async fixture => {
    const { send, until, click, open } = controls(fixture);
    const buttons = count => until(count + ' counter buttons', tree => {
      const result = tree.filter(n => n.label === 'Add').sort((a, b) => a.rect.x - b.rect.x);
      return result.length === count && result;
    });
    const counters = expected => until('counter values ' + expected, tree => {
      const columns = tree.filter(n => n.identifier?.startsWith('sbi-plugin-desk/'));
      const values = columns.sort((a, b) => a.rect.x - b.rect.x).map(column =>
        tree.find(n => /^[01]$/.test(n.text) && n.rect.x >= column.rect.x &&
          n.rect.x < column.rect.x + column.rect.width && n.rect.y >= column.rect.y)?.text);
      return values.join() === expected;
    });
    await open();
    await buttons(1);
    await open();
    const [first] = await buttons(2);
    await send('click', { target: { id: first.id } });
    await counters(recipe === 'counter' ? '1,1' : '1,0');
    const left = await until('left counter pane', tree => tree.find(n => n.identifier?.startsWith('leaf-') &&
      n.rect.x <= first.rect.x && n.rect.x + n.rect.width > first.rect.x));
    await click('pane-' + left.identifier.slice(5) + '-close');
    await buttons(1);
    await open();
    await buttons(2);
    await counters(recipe === 'counter' ? '1,1' : '0,0');
    await fixture.restart();
    await counters('0,0');
  }, { prepare: prepare(recipe) }));
}

test('incompatible local SDK package is rejected before activation', () => withHost(async fixture => {
  const { manager, until } = controls(fixture);
  await manager();
  await until('minimum host requirement', tree => tree.some(n => n.text?.includes('9999.0.0')));
}, { prepare: prepare('counter', { minHostVersion: '9999.0.0' }) }));

for (const [failure, canvas] of [
  ['invalid result', "() => 'single'"],
  ['timeout', "({ tiled }) => { if (tiled) for (;;) {} return 'single' }"],
]) {
  test('a failed layout can be retried independently of its sidebar · ' + failure,
    () => withHost(async fixture => {
      const { send, until, click, manager } = controls(fixture);
      await click('split-add');
      await until('split search', tree => tree.some(n => n.identifier?.startsWith('split-search-')));
      await send('key', { key: 'Escape' });
      await manager();
      const retry = await until('failure and recovery', tree =>
        tree.some(n => n.text?.includes('canvas')) && tree.find(n => n.label === 'Retry · Workspace layout'));
      await send('click', { target: { id: retry.id } });
      await until('recovered layout', tree => tree.some(n => n.label === 'Use built-in · Workspace layout') &&
        tree.some(n => n.label === 'Use built-in · Left sidebar'));
      assert.ok(await until('sidebar stays mounted', tree => tree.find(n => n.text === 'Study notes')));
    }, { prepare: async dir => {
      const entry = join(dir, 'desk.ts');
      writeFileSync(entry, `
        import { logseq, ui } from '@logseq/libs/quickjs'
        void logseq.ready(async () => {
          await logseq.Workspace.registerSidebar('notes', () => ui.text('Study notes'))
          await logseq.Workspace.registerLayout('compact', {
            tabs: ({ count }) => ({ first: 0, count, limit: 160, showNew: true, showMore: false }),
            arrange: ({ shares }) => shares.map((_, i) => [i * 400, 396]),
            canvas: ${canvas},
          })
        })`);
      await install(dir, entry, { id: 'desk', name: 'Desk', version: '1.0.0',
        main: 'main.mjs', capabilities: ['editor-command'] });
      writeFileSync(join(dir, 'state', 'ui-state.json'), JSON.stringify({ 'ls-left-sidebar-open?': 'true' }));
    } }));
}
