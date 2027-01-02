const { test } = require('node:test');
const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { dirname, join } = require('node:path');
const { existsSync, readFileSync, readdirSync } = require('node:fs');
const { setTimeout: delay } = require('node:timers/promises');
const { fixtureText, request, withHost } = require('./native_runtime.cjs');

async function until(read) {
  const deadline = Date.now() + 10000;
  do {
    const value = await read();
    if (value) return value;
    await delay(80);
  } while (Date.now() < deadline);
  assert.fail('Timed out waiting for ' + read);
}

test('native snapshots and Markdown Mirror survive restart', () => withHost(async fixture => {
  const send = (op, args = {}) => request(fixture, op, args);
  const visible = async target => (await send('tree', { target, visible: true })).nodes.length;
  const click = target => send('click', { target });
  const graph = join(dirname(fixture.socketPath), 'graphs', 'Demo');
  const snapshots = () => existsSync(join(graph, 'backup')) &&
    readdirSync(join(graph, 'backup')).filter(name => !name.startsWith('.'));
  const mirror = join(graph, 'mirror', 'markdown');
  const journal = day => join(mirror, 'journals', '2026_12_' + day + '.md');
  const features = { identifier: 'features' };
  const mirrorSwitch = { kind: 'switch', label: 'Markdown Mirror' };
  async function openFeatures() {
    await send('navigate', { path: '#/settings' });
    await until(() => visible(features));
    await click(features);
    await until(() => visible(mirrorSwitch));
  }
  async function edit(day) {
    await send('navigate', { path: '#/page/Dec%20' + day + 'th%2C%202026' });
    const page = await until(async () => {
      const { page } = await send('state');
      return page?.title === 'Dec ' + day + 'th, 2026' && page;
    });
    const insert = { parentBlockUuid: page.uuid };
    await until(() => visible(insert));
    if (!(await send('state')).editing) await click(insert);
    // The editing session starts before the worker inserts the block and
    // the native editor can receive text input.
    await until(async () => {
      const { page: current, editing } = await send('state');
      if (!editing || current?.uuid !== page.uuid ||
          !current.blocks.some(block => block.uuid === editing.uuid)) return false;
      const { nodes } = await send('tree', { target: { kind: 'extension:logseq-editor' }, visible: false });
      return nodes.some(node => node.focused);
    });
    await send('type', { text: fixtureText('mirror text ' + day) });
    await until(async () => (await send('state')).editing?.text === fixtureText('mirror text ' + day));
    await send('key', { key: 'Escape', modifiers: [] });
    await until(async () => !(await send('state')).editing);
  }
  await until(async () => (await send('state')).journals?.length);
  await until(() => snapshots()?.length);
  const first = snapshots();
  assert.equal(first.length, 1);
  const db = join(graph, 'backup', first[0], 'db.sqlite');
  assert.equal(execFileSync('sqlite3', [db, 'pragma quick_check;'], { encoding: 'utf8' }).trim(), 'ok');
  await openFeatures();
  await click(mirrorSwitch);
  await delay(550); // Allow the configuration transaction to reach the worker.
  await edit(10);
  await until(() => existsSync(journal(10)) && readFileSync(journal(10), 'utf8').includes(fixtureText('mirror text 10')));
  await openFeatures();
  await click({ identifier: 'markdown-mirror-regenerate' });
  await until(() => existsSync(join(mirror, 'pages', 'Contents.md')));
  await fixture.restart({ expectedRoute: '/settings' });
  await edit(11);
  await until(() => existsSync(journal(11)) && readFileSync(journal(11), 'utf8').includes(fixtureText('mirror text 11')));
  assert.deepEqual(snapshots(), first);
  await openFeatures();
  await click(mirrorSwitch);
  await delay(550); // Allow the configuration transaction to reach the worker.
  await edit(12);
  await delay(1500);
  assert.equal(existsSync(journal(12)), false);
  assert.ok(existsSync(journal(11)));
}));
