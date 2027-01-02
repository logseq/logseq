const { test } = require('node:test');
const assert = require('node:assert/strict');
const { mkdirSync, readFileSync, writeFileSync } = require('node:fs');
const { dirname, join } = require('node:path');
const { request, waitFor, withHost } = require('./native_runtime.cjs');

function catalog(dir) {
  writeFileSync(join(dir, 'curl'), `#!/bin/sh
case "$*" in
  *plugins.json)
    for i in 1 2 3 4 5 6 7 8 9 10; do
      [ -e "$0.stats" ] && break
      sleep 0.1
    done
    [ -e "$0.stats" ] || exit 1
    echo '{"packages":[{"id":"a","title":"Alpha","repo":"demo/a"},{"id":"b","title":"Beta","repo":"demo/b"}]}' ;;
  *stats.json) touch "$0.stats"; echo '{"a":{"stargazers_count":31,"releases":[[1,2,12],[1,2,11]]}}' ;;
  *) exit 1 ;;
esac
`, { mode: 0o755 });
  return { PATH: dir + ':' + process.env.PATH };
}

async function openPlugins(fixture) {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const nodes = async () => (await send('tree', { visible: true })).nodes;
  const find = (label, pred) => waitFor(label, 5000, async () => (await nodes()).find(pred));
  const click = node => send('click', { target: { id: node.id } });
  await waitFor('journal', 10000, async () => (await send('state')).journals[0]);
  await send('key', { key: 'k', modifiers: ['Meta'] });
  await find('command input', n => n.focused);
  await send('type', { text: 'Plugins' });
  await find('plugins command', n => n.text === 'Plugins');
  await send('key', { key: 'Return' });
  return { send, nodes, find, click };
}

test('plugin search keeps focus and filters cards from concurrent catalog requests', () =>
  withHost(async fixture => {
    const { send, nodes, find, click } = await openPlugins(fixture);
    const installed = await find('installed search', n => n.kind === 'search-field');
    await click(installed);
    await send('type', { text: 'browser' });
    const changed = await find('updated query', n => n.kind === 'search-field' && n.text === 'browser');
    assert.equal(changed.id, installed.id);
    assert.ok(changed.focused);
    await click(await find('marketplace tab', n => n.text === 'Marketplace'));
    const alpha = await find('alpha card', n => n.text === 'Alpha');
    await find('beta card', n => n.text === 'Beta');
    await find('total downloads', n => n.text === '23');
    await click(await find('marketplace search', n => n.kind === 'search-field'));
    await send('type', { text: 'Alp' });
    await waitFor('filtered cards', 5000, async () => !(await nodes()).some(n => n.text === 'Beta'));
    assert.equal((await find('retained alpha card', n => n.text === 'Alpha')).id, alpha.id);
  }, { prepare: catalog }));

test('installed themes allow switching back without reopening the panel', () =>
  withHost(async fixture => {
    const { send, find, click } = await openPlugins(fixture);
    const prefs = join(dirname(fixture.socketPath), '.logseq', 'preferences.json');
    const active = () => JSON.parse(readFileSync(prefs, 'utf8')).activeTheme;
    await click(await find('installed themes', n => n.text === 'Themes (2)'));
    await click(await find('activate second theme', n => n.text === 'Activate'));
    await waitFor('second theme active', 5000, () => active() === 'second-theme');
    await click(await find('installed search', n => n.kind === 'search-field'));
    await send('type', { text: 'First' });
    await find('first theme card', n => n.text === 'First');
    await click(await find('reactivate first theme', n => n.text === 'Activate'));
    await waitFor('first theme active', 5000, () => active() === 'first-theme');
  }, { prepare: dir => {
    for (const name of ['First', 'Second']) {
      const id = name.toLowerCase() + '-theme';
      const path = join(dir, '.logseq', 'plugins', id);
      mkdirSync(path, { recursive: true });
      writeFileSync(join(path, 'manifest.json'), JSON.stringify({ id, name, version: '1.0.0', kind: 'theme' }));
      writeFileSync(join(path, 'theme.json'), JSON.stringify({
        specVersion: 1, appearance: 'adaptive', shared: { colors: { text: { primary: '#403f53' } } }
      }));
    }
    writeFileSync(join(dir, '.logseq', 'preferences.json'), JSON.stringify({ activeTheme: 'first-theme' }));
  } }));

test('marketplace retries failed loads and searches beyond the mounted cards', () =>
  withHost(async fixture => {
    const { send, find, click } = await openPlugins(fixture);
    await click(await find('marketplace tab', n => n.text === 'Marketplace'));
    await waitFor('failed request finished', 5000, async () => {
      const { nodes } = await send('tree', { visible: true });
      return nodes.some(n => n.text === 'Plugins (0)') && !nodes.some(n => n.kind === 'spinner');
    });
    await send('key', { key: 'Escape' });
    await waitFor('dialog closed', 5000, async () =>
      !(await send('tree', { visible: true })).nodes.some(n => n.text === 'Marketplace'));
    const next = await openPlugins(fixture);
    await click(await next.find('reopened marketplace', n => n.text === 'Marketplace'));
    await next.find('entire catalog', n => n.text === 'Plugins (287)');
    const first = await next.find('first card', n => n.text === 'Example 0');
    const { nodes, backingScale } = await send('tree');
    const mounted = new Set(nodes.filter(n => n.text?.startsWith('Example ')).map(n => n.text));
    assert.ok(mounted.size > 0 && mounted.size < 100, mounted.size + ' cards mounted');
    await send('scroll', { x: (first.rect.x + 10) / backingScale, y: (first.rect.y + 5) / backingScale, dy: -60 });
    await next.find('newly mounted row', n => n.text?.startsWith('Example ') && !mounted.has(n.text));
    await click(await next.find('search', n => n.kind === 'search-field'));
    await send('type', { text: 'Example 286' });
    await next.find('last result', n => n.text === 'Example 286');
    await next.find('retried stats', n => n.text === '567');
  }, { prepare: dir => {
    const packages = Array.from({ length: 287 }, (_, i) => ({ id: 'p' + i, title: 'Example ' + i }));
    writeFileSync(join(dir, 'packages.json'), JSON.stringify({ packages }));
    writeFileSync(join(dir, 'curl'), `#!/bin/sh
case "$*" in
  *plugins.json) if mkdir "$0.catalog"; then exit 1; fi; cat "$HOME/packages.json" ;;
  *stats.json) if mkdir "$0.stats"; then exit 1; fi; echo '{"p286":{"stargazers_count":567}}' ;;
  *) exit 1 ;;
esac
`, { mode: 0o755 });
    return { PATH: dir + ':' + process.env.PATH };
  } }));
