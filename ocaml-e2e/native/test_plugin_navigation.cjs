const { test } = require('node:test');
const assert = require('node:assert/strict');
const { writeFileSync } = require('node:fs');
const { join, resolve } = require('node:path');
const { fixtureText, request, waitFor, withHost } = require('./native_runtime.cjs');

const { install, toggleTheme } = require('./plugin_preview.cjs');

async function prepareExample(dir, name) {
  const example = resolve(__dirname, '../../libs/examples', name);
  const manifest = name === 'vertical-sidebar' ? require(join(example, 'manifest.json')) :
    { id: name, name, version: '1.0.0', main: 'main.mjs', capabilities: ['editor-command'] };
  await install(dir, join(example, 'index.ts'), manifest);
  openSidebar(dir);
}

function openSidebar(dir) {
  writeFileSync(join(dir, 'state', 'ui-state.json'), JSON.stringify({
    'system-theme?': 'false', theme: JSON.stringify('light'),
    'ls-left-sidebar-open?': 'true', 'ls-left-sidebar-width-px': '240',
  }));
}

test('vertical sidebar preserves search, tab identity and keyboard focus', () =>
  withHost(async fixture => {
    const send = (op, fields = {}) => request(fixture, op, fields);
    const nodes = async () => (await send('tree', { visible: true })).nodes;
    const until = (description, predicate) => waitFor(description, 8000, async () => predicate(await nodes()));
    const key = key => send('key', { key });
    const click = node => send('click', { target: { id: node.id } });
    const tabs = tree => tree.filter(node => /^nav-\d+-\d+$/.test(node.identifier))
      .sort((a, b) => a.rect.y - b.rect.y);
    const active = title => until('selected ' + title,
      tree => tree.some(node => node.kind === 'link' && node.text === 'Open ' + title + ' ↗'));
    const input = await until('search field', tree =>
      tree.find(node => node.kind === 'search-field' && node.identifier?.startsWith('nav-search-')));
    const query = (text, focused = true) => until('search field retains identity', tree =>
      tree.some(node => node.id === input.id && node.focused === focused && node.text === text));
    await click(input);
    await send('type', { text: 'wiki' });
    await query('wiki');
    await until('one matching tab', tree => tabs(tree).length === 1 && tabs(tree)[0].label === 'Wikipedia');
    // Leave the text editor so the application receives the theme shortcut.
    await key('Tab');
    await query('wiki', false);
    for (const mode of ['dark', 'light']) {
      await toggleTheme(fixture, mode);
      await query('wiki', false);
      assert.deepEqual(tabs(await nodes()).map(n => n.label), ['Wikipedia']);
    }
    await click(input);
    await key('Escape');
    await query('');
    await key('Escape');
    await query('');

    const initial = await until('unfiltered tabs', tree => tabs(tree).length === 5 && tabs(tree));
    const hit = await until('pointer target', tree =>
      tree.find(node => node.identifier?.endsWith('-hit-1')));
    await click(hit);
    await active('MDN Web Docs');
    await key('Down');
    await until('arrow moves focus', tree => tabs(tree).some(node => node.focused && node.label === 'GitHub'));
    await active('MDN Web Docs');
    await key('Return');
    await active('GitHub');
    const close = await until('close action', tree =>
      tree.find(node => node.label === 'Close tab GitHub'));
    await click(close);
    await active('Hacker News');
    const remaining = await until('focus follows close', tree =>
      tabs(tree).some(node => node.focused && node.label === 'Hacker News') && tabs(tree));
    assert.deepEqual(remaining.map(n => n.id), initial.filter(n => n.label !== 'GitHub').map(n => n.id));
    const from = remaining[1].rect;
    const to = remaining[3].rect;
    const x = from.x + from.width / 2;
    const gesture = { x1: x, y1: from.y + from.height / 2,
      x2: x, y2: to.y + to.height / 2, steps: 16, holdMs: 50 };
    await send('drag', { ...gesture, escape: true });
    await send('wait');
    assert.deepEqual(tabs(await nodes()).map(n => n.id), remaining.map(n => n.id));
    await active('Hacker News');
    await send('drag', gesture);
    await until('reordered by stable ID', tree => tabs(tree)[3]?.id === remaining[1].id);
    await active('Hacker News');
    const github = await until('dock shortcut', tree => tree.find(n => n.kind === 'button' && n.label === 'GitHub'));
    await click(github);
    await active('GitHub');
    await until('reopen closed tab', tree => tabs(tree)[0]?.label === 'GitHub' && tabs(tree).length === 5);
  }, { prepare: dir => prepareExample(dir, 'vertical-sidebar') }));

async function sidebar(fixture) {
  const { scale, bounds } = await waitFor('plugin sidebar', 8000, async () => {
    const { scale, nodes } = await request(fixture, 'tree', { visible: true });
    const region = nodes.find(n => n.identifier?.startsWith('sbi-plugin-'));
    return region && { scale, bounds: region.rect };
  });
  const right = bounds.x + bounds.width;
  const nodes = async () => (await request(fixture, 'tree', { visible: true })).nodes;
  const find = (label, predicate) => waitFor(label, 8000, async () =>
    (await nodes()).find(n => n.rect.x >= bounds.x && n.rect.x < right && predicate(n)));
  const text = value => find(value, n => n.text === value);
  const button = label => find(label, n => n.kind === 'button' && n.label === label);
  const click = node => request(fixture, 'click', { target: { id: node.id } });
  return { find, text, button, click, right, scale };
}

test('search results preserve the field across empty and populated states', () =>
  withHost(async fixture => {
    const { find, text, button, click } = await sidebar(fixture);
    const input = await find('search', n => n.kind === 'search-field');
    await click(await button('Reading list'));
    await text('Bird migration, navigation and memory.');
    await click(input);
    await request(fixture, 'type', { text: 'swallows' });
    await text('A pair of swallows returned to the barn on April 2.');
    await request(fixture, 'type', { text: fixtureText('zz') });
    await text('No matching notes');
    await find('original input', n => n.id === input.id && n.focused && n.text === fixtureText('swallowszz'));
    await request(fixture, 'key', { key: 'Escape' });
    await text('Bird migration, navigation and memory.');
    await find('restored input', n => n.id === input.id && n.focused && !n.text);
  }, { prepare: dir => prepareExample(dir, 'search-results') }));

test('review card actions fit the sidebar and keep their state across theme changes', () =>
  withHost(async fixture => {
    const { text, button, click, right, scale } = await sidebar(fixture);
    const press = async label => click(await button(label));
    await press('Reveal answer');
    const answer = await text('Uranus. Its axis tilts by about 98 degrees.');
    const [again, hard, good, easy] = await Promise.all(['Again', 'Hard', 'Good', 'Easy'].map(button));
    for (const { rect } of [again, hard, good, easy]) {
      assert.ok(rect.width >= 44 * scale && rect.height >= 24 * scale && rect.x + rect.width <= right);
    }
    assert.equal(again.rect.y, hard.rect.y);
    assert.equal(good.rect.y, easy.rect.y);
    assert.ok(again.rect.x + again.rect.width < hard.rect.x);
    assert.ok(again.rect.y + again.rect.height < good.rect.y);
    await toggleTheme(fixture, 'dark');
    assert.equal((await text(answer.text)).id, answer.id);
    await click(again);
    await text('Which planet has the shortest day?');
    await press('Reveal answer');
    await press('Good');
    await text('Which planet rotates on its side?');
    await press('Reveal answer');
    await press('Easy');
    await text('Review complete');
    await press('Start again');
    await button('Reveal answer');
  }, { prepare: dir => prepareExample(dir, 'review') }));

test('large sidebar wraps shortcuts and retains the scrolled row on theme changes', () =>
  withHost(async fixture => {
    const { button, find, click, right, scale } = await sidebar(fixture);
    const first = await button('Shortcut tab-0');
    const last = await button('Shortcut tab-9');
    assert.ok(last.rect.y > first.rect.y);
    assert.ok(last.rect.x + last.rect.width <= right && last.rect.width >= 36 * scale);
    const before = await button('Document 5');
    // Scroll uses SDL window coordinates. Tree rectangles are drawable pixels.
    const { backingScale } = await request(fixture, 'tree', { visible: true });
    await request(fixture, 'scroll', {
      x: (before.rect.x + before.rect.width / 2) / backingScale,
      y: (before.rect.y + before.rect.height / 2) / backingScale, dy: -3,
    });
    const row = await find('scrolled document', n =>
      n.kind === 'button' && n.label === 'Document 5' && n.rect.y < before.rect.y);
    await click(row);
    await toggleTheme(fixture, 'dark');
    const after = await button('Document 5');
    assert.equal(after.id, row.id);
    assert.equal(after.rect.y, row.rect.y);
  }, { prepare: async dir => {
    await install(dir, resolve(__dirname, '../../deps/ui/test/quickjs/navigation_plugin.ts'),
      { id: 'navigation', name: 'Navigation', version: '1.0.0', main: 'main.mjs', capabilities: ['editor-command'] });
    writeFileSync(join(dir, 'state', 'ui-state.json'), JSON.stringify({
      'system-theme?': 'false', theme: JSON.stringify('light'),
      'ls-left-sidebar-open?': 'true', 'ls-left-sidebar-width-px': '240',
    }));
  } }));

test('sidebar change at the same position updates the button and preserves search focus', () =>
  withHost(async fixture => {
    const { find, text, button, click } = await sidebar(fixture);
    const input = await find('sidebar filter', n => n.kind === 'search-field');
    await button('Choose all');
    await click(input);
    await request(fixture, 'type', { text: 'red' });
    const red = await button('Choose red');
    assert.equal(red.text, 'Choose red');
    await find('filter keeps focus', n => n.id === input.id && n.focused && n.text === 'red');
    await click(red);
    await text('Selected red');
  }, { prepare: async dir => {
    const entry = join(dir, 'choice.ts');
    writeFileSync(entry, `
      import { logseq, ui } from '@logseq/libs/quickjs'
      void logseq.ready(() => {
        const query = logseq.state('')
        const selected = logseq.state('')
        return logseq.Workspace.registerSidebar('choice', () => {
          const choice = query.value || 'all'
          return ui.column([
            ui.searchField({value: query, placeholder: 'Filter', onChange: ({value}) => { query.value = value }}),
            ui.button({label: 'Choose ' + choice, onPress: () => { selected.value = choice }}),
            ui.text('Selected ' + selected.value),
          ])
        })
      })`);
    await install(dir, entry, { id: 'choice', name: 'Choice', version: '1.0.0',
      main: 'main.mjs', capabilities: ['editor-command'] });
    writeFileSync(join(dir, 'state/ui-state.json'), JSON.stringify({ 'ls-left-sidebar-open?': 'true' }));
  } }));

test('workspace tabs follow host actions and coexist with another sidebar widget', () =>
  withHost(async fixture => {
    const send = (op, fields = {}) => request(fixture, op, fields);
    const nodes = async () => (await send('tree', { visible: true })).nodes;
    const until = (description, predicate) => waitFor(description, 8000, async () => predicate(await nodes()));
    const tabs = count => until(count + ' real tabs', tree =>
      tree.filter(n => /^ws-\d+$/.test(n.identifier)).length === (count === 1 ? 0 : count) &&
      tree.filter(n => /^nav-\d+-\d+$/.test(n.identifier)).length === count);
    const click = async label => {
      const n = await until(label, tree => tree.find(n => n.label === label || n.identifier === label));
      await send('click', { target: { id: n.id } });
    };
    await tabs(1);
    await until('second widget', tree => tree.some(n => n.text === 'Ready to check'));
    const { nodes: before, scale } = await send('tree', { visible: true });
    const rect = label => before.find(n => n.label === label || n.text === label).rect;
    const heading = rect('Tabs');
    const row = before.find(n => /^nav-\d+-\d+$/.test(n.identifier));
    assert.equal(row.rect.height, 28 * scale);
    assert.equal(rect('Check workspace').height, 28 * scale);
    for (const section of ['Favorites', 'Recent']) {
      assert.equal(heading.height, rect(section).height);
      assert.equal(heading.x, rect(section).x);
    }
    for (const action of ['New tab', 'Split']) {
      assert.equal(rect(action).y, heading.y);
      assert.equal(rect(action).height, heading.height);
      assert.equal(rect(action).width, 28 * scale);
    }
    await click('Tabs');
    await until('tabs folded', tree => !tree.some(n => /^nav-\d+-\d+$/.test(n.identifier)));
    await click('Tabs');
    await tabs(1);
    await click('New tab');
    await tabs(2);
    await click('Check workspace');
    await until('stale tab rejected', tree => tree.some(n => n.text === 'Request rejected'));
    await tabs(2);
    await send('key', { key: 'w', modifiers: [process.platform === 'darwin' ? 'Meta' : 'Ctrl'] });
    await tabs(1);
    await fixture.restart();
    await tabs(1);
    await until('second widget after restart', tree => tree.some(n => n.text === 'Ready to check'));
    await click('Split');
    await until('split search', tree => tree.some(n => n.identifier?.startsWith('split-search-') && n.focused));
    await send('key', { key: 'Escape' });
    await until('split dismissed', tree => !tree.some(n => n.identifier?.startsWith('split-search-')));
    await tabs(1);
  }, { prepare: async dir => {
    openSidebar(dir);
    const probe = join(dir, 'heading.ts');
    writeFileSync(probe, `
      import {logseq, ui} from '@logseq/libs/quickjs'
      void logseq.ready(async () => {
        const ws = logseq.Workspace
        const items = logseq.state([])
        await ws.onChanged(({ tabs }) => { items.value = tabs })
        await ws.addSidebarWidget('probe', () => {
          const active = items.value.find(t => t.active)
          return ui.tabList({
            heading: 'Tabs',
            headingActions: [
              { label: 'New tab', icon: 'plus', onPress: () => ws.newTab(active.id) },
              { label: 'Split', icon: 'layout-columns', onPress: () => ws.split(active.panes.find(p => p.focused).id) },
            ],
            items: items.value.map(t => ({ id: t.id, label: t.id })),
            onSelect: ws.activateTab,
          })
        })
      })
    `);
    await install(dir, probe, { id: 'heading', name: 'Heading', version: '1.0.0', main: 'main.mjs',
      capabilities: ['editor-command'] });
    const entry = join(dir, 'extra.ts');
    writeFileSync(entry, `
      import {logseq, ui} from '@logseq/libs/quickjs'
      void logseq.ready(() => {
        const state = logseq.state('Ready to check')
        const ws = logseq.Workspace
        return ws.addSidebarWidget('status', () => ui.column([
          ui.text(state.value),
          ui.button({label: 'Check workspace', onPress: async () => {
            const [a, b] = (await ws.snapshot()).tabs
            await ws.moveTab(b.id, a.id)
            if ((await ws.snapshot()).tabs[0].id !== b.id) throw Error('Move failed')
            await ws.activateTab(a.id)
            await ws.newTab(a.id)
            const temp = (await ws.snapshot()).tabs.find(t => t.active)
            await ws.closeTab(temp.id)
            try { await ws.activateTab(temp.id) }
            catch (error) { state.value = error.message === 'Invalid_request' ? 'Request rejected' : error.message }
          }}),
        ]))
      })
    `);
    await install(dir, entry, { id: 'extra', name: 'Extra', version: '1.0.0', main: 'main.mjs',
      capabilities: ['editor-command'] });
  } }));

test('workspace IDs expire on a graph switch even when both graphs have a single tab', () =>
  withHost(async fixture => {
    const send = (op, fields = {}) => request(fixture, op, fields);
    const find = text => waitFor(text, 15000, async () =>
      (await send('tree', { visible: true })).nodes.find(n => n.text === text || n.label === text));
    const click = async text => send('click', { target: { id: (await find(text)).id } });
    await find('Saved workspace');
    await send('navigate', { path: '#/graphs' });
    await click('Create a new graph');
    await send('wait');
    await send('type', { text: fixtureText('SDKGraph') });
    await click('Submit');
    await waitFor('second graph', 15000, async () => (await send('state')).repo === 'logseq_db_' + fixtureText('SDKGraph'));
    await find('Workspace changed');
    await click('Use previous tab');
    await find('Previous tab expired');
  }, { prepare: async dir => {
    const entry = join(dir, 'workspace.ts');
    writeFileSync(entry, `
      import {logseq, ui} from '@logseq/libs/quickjs'
      void logseq.ready(async () => {
        const ws = logseq.Workspace
        const status = logseq.state('Saved workspace')
        const first = (await ws.snapshot()).tabs[0].id
        await ws.onChanged(({tabs}) => {
          if (tabs[0].id !== first) status.value = 'Workspace changed'
        })
        await ws.addSidebarWidget('check', () => ui.column([
          ui.text(status.value),
          ui.button({label: 'Use previous tab', onPress: async () => {
            try { await ws.activateTab(first) }
            catch (e) { status.value = e.message === 'Invalid_request' ? 'Previous tab expired' : e.message }
          }}),
        ]))
      })
    `);
    await install(dir, entry, { id: 'check', name: 'Check', version: '1.0.0', main: 'main.mjs',
      capabilities: ['editor-command'] });
    writeFileSync(join(dir, 'state', 'ui-state.json'), JSON.stringify({ 'ls-left-sidebar-open?': 'true' }));
  } }));

test('QuickJS service calls survive caller unload and timeout, and failed batches publish nothing', () =>
  withHost(async fixture => {
    const send = (op, fields = {}) => request(fixture, op, fields);
    const nodes = async () => (await send('tree', { visible: true })).nodes;
    const find = (label, match) => waitFor(label, 15000, async () => (await nodes()).find(match));
    const named = label => find(label, n => n.text === label || n.label === label);
    const click = node => send('click', { target: { id: node.id } });
    async function toggleConsumer() {
      for (const id of ['plugin-toolbar-plugins-manager', 'pm-x-plugins'])
        await click(await find(id, n => n.identifier === id));
      const row = await named('Service consumer');
      await click(await find('consumer switch', n => n.kind === 'switch' && Math.abs(n.rect.y - row.rect.y) < 18));
      await send('key', { key: 'Escape' });
    }

    await click(await named('Check batch'));
    await named('Unsupported');
    await click(await named('Hang'));
    await toggleConsumer();
    await toggleConsumer();
    await click(await named('Read count'));
    await named('Count 1');
    await click(await named('Hang'));
    await named('Runtime_failure');
    await click(await named('Read count'));
    await named('Count 2');
  }, { prepare: async dir => {
    const { readFileSync } = require('node:fs');
    const { createHash } = require('node:crypto');
    const policy = {};
    async function add(id, name, services, source) {
      const entry = join(dir, id + '.ts');
      writeFileSync(entry, source);
      await install(dir, entry, { id, name, version: '1.0.0', main: 'main.mjs',
        capabilities: ['editor-command', 'local-services'], localServices: services });
      const bundle = readFileSync(join(dir, '.logseq', 'plugins', id, 'main.mjs'));
      policy[id] = { ...services, sha256: createHash('sha256').update(bundle).digest('hex') };
    }
    const methods = ['run', 'partial'].map(method => 'provider/demo/1/' + method);
    await add('provider', 'Service provider', { exports: methods }, `
      import { logseq } from '@logseq/libs/quickjs'
      void logseq.ready(async () => {
        let count = 0
        await logseq.services.provide('demo', 1, {
          async run({ hang }) {
            if (hang) { count++; await new Promise(() => {}) }
            return { count }
          },
        })
        try {
          await logseq.services.provide('demo', 1, { partial: () => ({ count }), run: () => ({ count }) })
        } catch (error) {
          if (error.message !== 'Invalid_request') throw error
        }
      })
    `);
    await add('consumer', 'Service consumer', { imports: methods }, `
      import { logseq, ui } from '@logseq/libs/quickjs'
      void logseq.ready(async () => {
        const service = await logseq.services.resolve('provider', 'demo', 1)
        const status = logseq.state('Ready')
        async function call(method, hang = false) {
          try { status.value = 'Count ' + (await service.call(method, { hang })).count }
          catch (error) { status.value = error.message }
        }
        await logseq.Workspace.addSidebarWidget('service', () => ui.column([
          ui.text(status.value),
          ui.button({ label: 'Check batch', onPress: () => call('partial') }),
          ui.button({ label: 'Hang', onPress: () => call('run', true) }),
          ui.button({ label: 'Read count', onPress: () => call('run') }),
        ]))
      })
    `);
    writeFileSync(join(dir, '.logseq', 'local-services.json'), JSON.stringify(policy));
    openSidebar(dir);
  } }));
