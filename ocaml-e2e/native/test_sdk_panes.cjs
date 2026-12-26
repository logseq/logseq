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
      await until('provider mounted', tree => tree.some(n => n.text === 'Study progress') &&
        tree.some(n => n.text === 'Study notes'));
      await send('wait');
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
      await until('widget beside replacement', tree => tree.some(n => n.text === 'Study progress'));
    }, { prepare: async dir => {
      const entry = join(dir, 'desk.ts');
      writeFileSync(entry, `
        import { logseq, ui } from '@logseq/libs/quickjs'
        void logseq.ready(async () => {
          await logseq.Workspace.registerSidebar('notes', () => ui.text('Study notes'))
          await logseq.Workspace.addSidebarWidget('progress', () => ui.text('Study progress'))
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

function restoredPanes(count, source, { split = false, legacy = false, reads = false } = {}) {
  return async dir => {
    const entry = join(dir, 'desk.ts');
    writeFileSync(entry, "import { logseq, ui } from '@logseq/libs/quickjs'\n" + source);
    await install(dir, entry, {
      id: 'desk', name: 'Desk', version: '1.0.0', main: 'main.mjs',
      capabilities: reads ? ['editor-command', 'editor-read'] : ['editor-command'],
    });
    if (legacy) writeFileSync(join(dir, '.logseq/plugins/desk/main.mjs'), source);
    const workspaces = Array.from({ length: count }, (_, index) => {
      const id = 2 * index + 2;
      return { ws_id: id - 1, focus: id, floating: [], root: { leaf: {
        id, payload: ['plugin', 'logseq.sdk-pane', 'desk/tasks'], scroll: 0, back: [], fwd: [],
      } } };
    });
    let nextId = 2 * count + 1;
    if (split) {
      const roots = workspaces.splice(1).map(ws => ws.root);
      workspaces[0].root = roots.reduceRight((b, a, index) => ({
        split: { id: nextId++, dir: 'h', ratio: 1 / (count - index), a, b },
      }), workspaces[0].root);
    }
    writeFileSync(join(dir, 'state/ui-state.json'), JSON.stringify({
      'ls-left-sidebar-open?': 'false',
      'ls-layout-state-v2-logseq_db_Demo': JSON.stringify({
        version: 2, workspaces, active_ws: 1, next_id: nextId, next_z: 1,
      }),
    }));
    return { LOGSEQ_WIDTH: '1320', LOGSEQ_HEIGHT: '768' };
  };
}

test('only visible openings publish shared changes and hidden local state survives', () =>
  withHost(async fixture => {
    const { send, until, click } = controls(fixture);
    const press = async label => {
      const button = await until(label, tree => tree.find(n => n.label === label));
      await send('click', { target: { id: button.id } });
    };
    const shown = value => until(value, tree => tree.some(n => n.text === value));
    await shown('Task 1');
    await press('Complete');
    await shown('Task 1 done');
    await until('visible and accessible label', tree => tree.some(n => n.label === 'Undo' && n.text === 'Undo'));
    for (let i = 2; i <= 4; i++) {
      await click('ws-' + (2 * i - 1));
      await shown('Task ' + i);
    }
    await press('Expand');
    await shown('Row 0');
    await click('ws-1');
    await shown('Task 1 done');
    await shown('Row 0');
    await press('Undo');
    await shown('Task 1');
  }, { prepare: restoredPanes(4, `
    void logseq.ready(() => {
      const expanded = logseq.state(false)
      let created = 0
      return logseq.UI.paneFactory({ key: 'tasks', title: 'Tasks' }, () => {
        const id = ++created
        const done = logseq.state(false)
        return () => ui.scroll(ui.column([
          ui.actionCard({ title: 'Task ' + id + (done.value ? ' done' : ''), actions: [
            { label: done.value ? 'Undo' : 'Complete', onPress: () => { done.value = !done.value } },
            { label: 'Expand', onPress: () => { expanded.value = true } },
          ] }),
          ...(expanded.value ? Array.from({length: 64}, (_, i) =>
            ui.button({ label: 'Row ' + i, onPress: () => {} })) : []),
        ]))
      })
    })
  `) }));

test('retry a failed opening without replacing a working sibling', () =>
  withHost(async fixture => {
    const { send, until, click } = controls(fixture);
    const shown = value => until(value, tree => tree.find(n => n.text === value));
    await shown('Retry');
    await click('ws-3');
    await shown('Opening 2');
    await click('ws-1');
    await send('click', { target: { id: (await shown('Retry')).id } });
    await shown('Opening 3');
    await click('ws-3');
    await shown('Opening 2');
  }, { prepare: restoredPanes(2, `
    void logseq.ready(() => {
      let created = 0
      return logseq.UI.paneFactory({ key: 'tasks', title: 'Tasks' }, () => {
        const id = ++created
        if (id === 1) throw Error('initial load failed')
        return () => ui.text('Opening ' + id)
      })
    })
  `) }));

const listFactory = (size, startExpanded) => `
  void logseq.ready(() => {
    const expanded = logseq.state(${startExpanded})
    let created = 0
    return logseq.UI.paneFactory({ key: 'tasks', title: 'Tasks' }, () => {
      const pane = ++created
      const selected = logseq.state(-1)
      return () => ui.scroll(ui.column([
        ui.button({ label: 'Expand', onPress: () => { expanded.value = true } }),
        ...(expanded.value ? Array.from({length: ${size}}, (_, row) => ui.button({
          label: 'Task ' + pane + '-' + row + (selected.value === row ? ' selected' : ''),
          onPress: () => { selected.value = row },
        })) : []),
      ]))
    })
  })
`;

test('four visible lists expand together and dispatch to the right opening', () =>
  withHost(async fixture => {
    const { send, until } = controls(fixture);
    const all = await until('four lists', nodes => {
      const buttons = nodes.filter(n => n.label === 'Expand');
      return buttons.length === 4 && buttons;
    });
    await send('click', { target: { id: all[0].id } });
    await until('all lists expanded', nodes => nodes.filter(n => /^Task \d-0$/.test(n.label)).length === 4);
    for (const id of [3, 1, 4, 2]) {
      const label = 'Task ' + id + '-1';
      const button = await until(label, nodes => nodes.find(n => n.label === label));
      await send('click', { target: { id: button.id } });
      await until('selected ' + label, nodes => nodes.some(n => n.label === label + ' selected'));
    }
  }, { prepare: restoredPanes(4, listFactory(64, false), { split: true }) }));

test('nine visited lists retain state and rebind controls on every reveal', () =>
  withHost(async fixture => {
    const { send, until, click } = controls(fixture);
    const button = label => until(label, nodes => nodes.find(n => n.label === label));
    for (let id = 1; id <= 9; id++) {
      if (id > 1) await click('ws-' + (2 * id - 1));
      const label = 'Task ' + id + '-0';
      await send('click', { target: { id: (await button(label)).id } });
      await button(label + ' selected');
    }
    for (const id of [1, 9]) {
      await click('ws-' + (2 * id - 1));
      await button('Task ' + id + '-0 selected');
      await send('click', { target: { id: (await button('Task ' + id + '-1')).id } });
      await button('Task ' + id + '-1 selected');
    }
  }, { prepare: restoredPanes(9, listFactory(114, true)) }));

test('unversioned factories only receive open and close, including after failure', () =>
  withHost(async fixture => {
    const { send, until, click } = controls(fixture);
    const shown = value => until(value, nodes => nodes.find(n => n.text === value));
    await shown('Retry');
    await click('ws-3');
    await shown('Opening 2');
    await click('ws-1');
    await send('click', { target: { id: (await shown('Retry')).id } });
    await shown('Opening 3');
    await click('ws-3');
    await shown('Opening 2');
  }, { prepare: restoredPanes(2, `
    export async function run(host) {
      let attempts = 0
      const {slot} = await host.allocateCallback(async (current, event) => {
        if (event.opened) {
          if (++attempts === 1) throw Error('load failed')
          await current.setUiTree(event.key, {type:'text', content:'Opening ' + attempts})
        }
        return []
      })
      await host.registerSurface({kind:'pane', key:'tasks', title:'Tasks', instanceSlot:slot})
      return []
    }
  `, { legacy: true }) }));

test('an oversized opening fails locally and leaves the next pane usable', () =>
  withHost(async fixture => {
    const { click, until } = controls(fixture);
    await until('oversized pane can retry', nodes => nodes.some(n => n.text === 'Retry'));
    await click('ws-3');
    await until('sibling still loads', nodes => nodes.some(n => n.text === 'Ready for study'));
  }, { prepare: restoredPanes(2, `
    void logseq.ready(() => {
      let first = true
      return logseq.UI.paneFactory({key: 'tasks', title: 'Tasks'}, () => {
        if (!first) return () => ui.text('Ready for study')
        first = false
        return () => ui.column(Array.from({length: 3}, () =>
          ui.column(Array.from({length: 400}, () => ui.button({ label: 'Read', onPress() {} })))))
      })
    })
  `) }));

test('a queued successful reveal supersedes an earlier failure', () =>
  withHost(async fixture => {
    const { send, until, click } = controls(fixture);
    const shown = text => until(text, tree => tree.some(n => n.text === text));
    await shown('View 1.1');
    await click('ws-3');
    await shown('View 2.1');
    for (const identifier of ['ws-1', 'ws-3', 'ws-1'])
      await send('click', { target: { identifier } });
    await shown('View 1.3');
    await click('ws-3');
    await shown('View 2.3');
  }, { prepare: restoredPanes(2, `
    void logseq.ready(() => {
      let created = 0
      return logseq.UI.paneFactory({ key: 'tasks', title: 'Tasks' }, () => {
        const id = ++created
        let render = 0
        return async () => {
          if (++render === 2 && id === 1) {
            for (let i = 0; i < 145; i++)
              await logseq.Editor.getEditingBlockContent().catch(() => {})
            throw Error('failed reveal')
          }
          return ui.text('View ' + id + '.' + render)
        }
      })
    })
  `, { reads: true }) }));

test('dismissing the last split search survives restart', () =>
  withHost(async fixture => {
    const { send, until, click } = controls(fixture);
    const hasSearch = tree => tree.some(n => n.identifier?.startsWith('split-search-'));
    await click('split-add');
    await until('picker', hasSearch);
    await click('pane-2-close');
    await until('sole picker ready for Escape', tree =>
      !tree.some(n => n.identifier === 'pane-2-close') &&
      tree.some(n => n.identifier?.startsWith('split-search-') && n.focused));
    await send('key', { key: 'Escape' });
    await until('dismissed picker', tree => !hasSearch(tree));
    await fixture.restart();
    await waitFor('restored graph', 15000, async () => (await send('state')).phase === 'ready');
    assert.equal(hasSearch((await send('tree', { visible: true })).nodes), false);
  }));

test('visible siblings receive focus and content size changes independently', () =>
  withHost(async fixture => {
    const { send, until } = controls(fixture);
    const panel = (name, focus) => until(name + ' ' + focus, tree =>
      tree.find(n => n.text?.startsWith(name + ' ' + focus + ' ')));
    const active = await panel('2', 'active');
    const other = await panel('4', 'blurred');
    const focus = await until('focus request', tree => tree.find(n => n.label === 'Focus 4'));
    await send('click', { target: { id: focus.id } });
    await panel('2', 'blurred');
    await panel('4', 'active');
    const close = await until('close request', tree => tree.find(n => n.label === 'Close 2'));
    await send('click', { target: { id: close.id } });
    await until('surviving pane grows', tree => tree.some(n => n.text?.startsWith('4 active ') &&
      Number(n.text.split(' ')[2]) > Number(other.text.split(' ')[2])));
    assert.ok(Number(active.text.split(' ')[2]) > 0);
  }, { prepare: restoredPanes(2, `
    void logseq.ready(() => logseq.UI.paneFactory({ key: 'tasks', title: 'Tasks' }, instance => {
      const frame = logseq.state(null)
      instance.onViewChange(v => { frame.value = v })
      let id
      return async () => {
        if (!id) {
          const {tabs} = await logseq.Workspace.snapshot()
          const pane = tabs[0].panes.find(p => p.id === instance.paneId)
          if (pane.title !== undefined) throw Error('Unexpected title without read grants')
          id = pane.focused ? '2' : '4'
        }
        const status = frame.value
        return ui.column([
          ui.text(status.size ? id + (status.focused ? ' active ' : ' blurred ') + status.size.width : 'Loading'),
          ui.button({label: 'Focus ' + id, onPress: () => logseq.Workspace.focusPane(instance.paneId)}),
          ui.button({label: 'Close ' + id, onPress: () => logseq.Workspace.closePane(instance.paneId)}),
        ])
      }
    }))
  `, { split: true }) }));
