import { chmodSync, existsSync, readFileSync, statSync } from 'node:fs';
import { dirname, join } from 'node:path';
import assert from 'node:assert/strict';
import { createConnection } from 'node:net';
import { setTimeout as delay } from 'node:timers/promises';

const [socketPath, mode] = process.argv.slice(2);
assert(socketPath, 'Usage: node native_test_control_smoke.mjs /path/to/control.sock [--settings|--quick-capture|--logs]');

function request(op, args = {}) {
  return new Promise((resolve, reject) => {
    const socket = createConnection(socketPath);
    let reply = '';
    socket.setEncoding('utf8');
    socket.setTimeout(12_000, () => socket.destroy(new Error(`Timed out: ${op}`)));
    socket.once('connect', () => socket.write(JSON.stringify({ v: 1, op, ...args }) + '\n'));
    socket.on('data', chunk => { reply += chunk; });
    socket.once('error', reject);
    socket.once('close', hadError => {
      if (hadError) return;
      try {
        const message = JSON.parse(reply);
        assert.equal(message.v, 1);
        assert.equal(message.ok, true, JSON.stringify({op, target: args.target, error: message.error}));
        resolve(message.result);
      } catch (error) {
        reject(error);
      }
    });
  });
}

async function until(description, read) {
  const deadline = performance.now() + 30_000;
  do {
    const value = await read();
    if (value) return value;
    await delay(40);
  } while (performance.now() < deadline);
  throw new Error(`Timed out waiting for ${description}`);
}

function findBlock(blocks, uuid) {
  for (const block of blocks) {
    if (block.uuid === uuid) return block;
    const child = findBlock(block.children, uuid);
    if (child) return child;
  }
}

const settings = mode === '--settings';
const quickCapture = mode === '--quick-capture';
const nodes = async target => (await request('tree', {target, visible: true})).nodes;
const state = await until('the isolated window', async () => {
  try {
    const state = await request('state');
    return state.phase === 'ready' && (settings || quickCapture || state.journals.length) && state;
  } catch (error) {
    if (error.code === 'ENOENT') return false;
    throw error;
  }
});
await request('wait');

if (mode === '--logs') {
  const key = (key, modifiers = []) => request('key', {key, modifiers});
  const visible = async text => (await nodes({})).some(node => node.text?.includes(text));
  await key('k', [process.platform === 'darwin' ? 'Meta' : 'Ctrl']);
  await request('wait');
  await request('type', {text: 'View logs'});
  await request('wait', {cmdkQuery: 'View logs'});
  await request('click', {target: {cmdkItemKey: 'cmd-ui/view-logs'}});
  await until('native host diagnostics', () => visible('renderer='));
  await request('click', {target: {text: 'DB Worker'}});
  await until('the active graph worker log', () => visible('db-worker-node-ready'));
  assert.ok(!await visible('renderer='));
  await request('click', {target: {text: 'Refresh'}});
  await request('wait');
  assert.ok(await visible('db-worker-node-ready'));
  await request('click', {target: {text: 'UI'}});
  await until('native host diagnostics again', () => visible('renderer='));
  assert.ok(!await visible('db-worker-node-ready'));
  await key('Escape');
  await until('the log viewer to close', async () => !await visible('renderer='));
  console.log('Native log viewer opened, switched sources and closed');
  process.exit(0);
}

if (!settings && !quickCapture && process.platform === 'linux') {
  const key = (key, modifiers = []) => request('key', {key, modifiers});
  const settingsStatus = async () => (await request('state')).settingsWindow;
  const closeDetachedSettings = async () => {
    const status = await settingsStatus();
    if (status?.open && status.pid) {
      try { process.kill(status.pid, 'SIGKILL'); } catch (error) {
        if (error.code !== 'ESRCH') throw error;
      }
      await until('the detached Settings window to close', async () => !(await settingsStatus())?.open);
      await delay(150);
    }
  };
  const expectActivation = async (description, activate) => {
    await closeDetachedSettings();
    await activate();
    const status = await until(`${description} to open detached Settings`, async () => {
      const status = await settingsStatus();
      return status?.open && status.presented && status.repo === state.repo && status;
    });
    await delay(150);
    assert.equal((await settingsStatus())?.pid, status.pid,
      `${description} should leave the presented Settings process alive`);
  };

  await expectActivation('Ctrl+, outside editing', () => key(',', ['Ctrl']));

  await expectActivation('t s outside editing', async () => {
    await key('t');
    await key('s');
  });

  await expectActivation('command palette Return', async () => {
    await key('p', ['Ctrl', 'Shift']);
    await request('wait');
    await request('type', {text: 'Toggle settings'});
    await request('wait', {cmdkQuery: 'Toggle settings'});
    await key('Return');
  });

  await expectActivation('command palette click', async () => {
    await key('p', ['Ctrl', 'Shift']);
    await request('wait');
    await request('type', {text: 'Toggle settings'});
    await request('wait', {cmdkQuery: 'Toggle settings'});
    await request('click', {target: {cmdkItemKey: 'cmd-ui/toggle-settings'}});
  });

  await expectActivation('toolbar More Settings item', async () => {
    await request('click', {target: {identifier: 'toolbar-dots-btn'}});
    await until('the Settings menu item', async () => (await nodes({kind: 'menu-item', text: 'Settings'})).length);
    await request('click', {target: {kind: 'menu-item', text: 'Settings'}});
  });
  await closeDetachedSettings();
}

if (quickCapture) {
  const draft = await until('the quick capture editor to have focus without a click', async () => {
    const {editing} = await request('state');
    const {nodes} = await request('tree', {target: {kind: 'extension:logseq-editor'}});
    return editing?.scope === 'quick-add' && nodes.some(node => node.focused) && editing;
  });
  const marker = 'λ';
  await request('type', {text: marker});
  await until('the first quick capture input', async () =>
    (await request('state')).editing?.text === draft.text + marker);
  await request('key', {key: 'Backspace'});
  await until('the original draft', async () =>
    (await request('state')).editing?.text === draft.text);
  if (process.platform === 'darwin' && !draft.text) {
    const footer = async () => (await nodes({identifier: 'quick-add-submit'}))[0]?.rect.y;
    const initial = await footer();
    await request('type', {text: 'wrapping draft '.repeat(80)});
    await until('the panel to grow while the footer stays visible', async () => (await footer()) > initial);
    await request('key', {key: 'a', modifiers: ['Meta']});
    await request('key', {key: 'Backspace'});
    await until('the compact panel to return', async () =>
      (await request('state')).editing?.text === '' && (await footer()) === initial);

    const key = (key, ...modifiers) => request('key', {key, modifiers});
    const row = uuid => nodes({identifier: `ls-block-${uuid}`});
    const first = (await row(draft.uuid))[0];
    assert(first.rect.x > 0, 'The disclosure control needs room on the left');
    await request('type', {text: 'First'});
    await key('Return');
    const second = await until('a second draft block', async () => {
      const {editing} = await request('state');
      return editing && editing.uuid !== draft.uuid && editing;
    });
    await request('type', {text: 'Second'});
    await until('the second draft input', async () =>
      (await request('state')).editing?.text === 'Second');
    await request('wait');
    for (const label of ['Todo', 'Doing', 'Done']) {
      await key('Return', 'Meta');
      await until(`task status ${label}`, async () => (await nodes({kind: 'button', label})).length);
      assert.equal((await request('state')).editing?.text, 'Second');
    }
    await key('Return');
    const third = await until('a third draft block', async () => {
      const {editing} = await request('state');
      return editing && editing.uuid !== second.uuid && editing;
    });
    // Enter publishes the new editor before its structural operation finishes.
    // Escape selects that row asynchronously once the insertion is committed.
    const selectRow = async uuid => {
      await key('Escape');
      await until('the active draft block to become selected', async () => {
        const {editing, selected} = await request('state');
        return !editing && selected.length === 1 && selected[0] === uuid;
      });
    };
    await request('wait');
    await selectRow(third.uuid);
    await key('Up', 'Shift');
    await until('two selected draft blocks', async () => (await request('state')).selected.length === 2);
    await key('Backspace');
    await until('deletion and previous editor focus', async () =>
      (await request('state')).editing?.uuid === draft.uuid &&
      !(await row(second.uuid)).length && !(await row(third.uuid)).length);
    assert.equal((await row(draft.uuid))[0].id, first.id);
    await selectRow(draft.uuid);
    await key('Backspace');
    await until('a fresh editor after deleting the last block', async () => {
      const {editing} = await request('state');
      return editing && editing.text === '' && editing.uuid !== draft.uuid && !(await row(draft.uuid)).length;
    });
    await key('z', 'Meta');
    await until('undo restores the draft', async () => (await row(draft.uuid)).length);
    await key('z', 'Meta', 'Shift');
    await until('redo restores the blank editor', async () =>
      (await request('state')).editing?.text === '' && !(await row(draft.uuid)).length);
  }
  await request('click', {target: {identifier: 'quick-add-graph'}});
  const graph = {kind: 'menu-item', text: 'Demo'};
  await until('the local graph menu', async () => (await nodes(graph)).length);
  await request('click', {target: graph});
  await until('the graph menu to close', async () => !(await nodes(graph)).length);
  assert.equal((await request('state')).repo, 'logseq_db_Demo');
  const submit = {identifier: 'quick-add-submit'};
  const [{rect, label}] = await nodes(submit);
  assert.equal(label, 'Add to today');
  assert.deepEqual(await nodes({kind: 'kbd'}), []);
  await request('key', {key: 'e', modifiers: [process.platform === 'darwin' ? 'Meta' : 'Control']});
  await request('wait');
  assert.equal((await nodes(submit)).length, 1);
  if (process.platform === 'darwin') {
    // Tree geometry uses backing pixels. Pointer coordinates use points.
    const scale = rect.height / 28;
    await request('scroll', {x: (rect.x + rect.width / 2) / scale,
      y: (rect.y + rect.height / 2) / scale, dy: 0});
    await until('the global shortcut tooltip', async () => (await nodes({kind: 'kbd'})).length);
    assert.deepEqual((await nodes({kind: 'kbd'})).map(n => n.text), ['⌘', '⇧', 'L']);
  }
  console.log('Native quick capture button and shortcut passed');
  process.exit(0);
}

// Launch the host with --settings-window <repo> and an open parent pipe.
if (settings) {
  const field = {identifier: 'settings-search'};
  const center = async target => {
    const [{rect}] = await nodes(target);
    return rect.y + rect.height / 2;
  };
  const heading = {kind: 'heading', text: 'General'};
  const y = await center(heading);
  assert.equal(y, await center({label: 'Previous settings page'}));
  assert.equal(y, await center({label: 'Next settings page'}));
  assert.equal((await nodes({kind: 'dialog'})).length, 0);
  await request('click', {target: {kind: 'select', text: 'English'}});
  await request('click', {target: {text: 'Français'}});
  await until('French Settings', async () => (await nodes({kind: 'heading', text: 'Général'})).length);
  const titlebarRow = {identifier: 'settings-native-titlebar'};
  if (process.platform === 'darwin') {
    assert.deepEqual(await nodes(titlebarRow), []);
  } else {
    await request('click', {target: {identifier: 'editor'}});
    await request('wait');
    await request('click', {target: field});
    await request('type', {text: 'barre de titre'});
    await request('key', {key: 'Return'});
    await until('the localized native title bar setting', async () =>
      (await nodes(titlebarRow)).length);
  }
  await request('click', {target: {kind: 'select', text: 'Français'}});
  await request('key', {key: 'Up'});
  await request('key', {key: 'Return'});
  await until('English Settings', async () => (await nodes(heading)).length);
  if (!(await nodes({text: 'Manage themes'})).length) {
    await request('scroll', {x: 500, y: 250, dy: -5});
    await request('wait');
  }
  await request('click', {target: {text: 'Manage themes'}});
  await until('the theme manager in Settings', async () =>
    (await nodes({kind: 'dialog', label: 'Plugins'})).length === 1);
  await request('key', {key: 'Escape'});
  await until('the theme manager to close', async () => !(await nodes({kind: 'dialog'})).length);
  await request('click', {target: field});
  await request('type', {text: 'accent'});
  await request('key', {key: 'Escape'});
  assert.equal((await nodes(field))[0].text, '');
  await request('type', {text: 'wide'});
  await request('key', {key: 'Return'});
  await until('the matched editor setting', async () => (await nodes({identifier: 'settings-wide'})).length);
  await request('click', {target: {label: 'Previous settings page'}});
  assert.equal(await center(heading), y);
  await request('scroll', {x: 500, y: 250, dy: -300});
  assert.equal(await center(heading), y, 'The title stays fixed while the article scrolls');
  const scale = y / 24;
  for (const identifier of ['editor', 'advanced', 'features', 'developer']) {
    await request('click', {target: {identifier}});
    await request('wait');
    const switches = await nodes({kind: 'switch'});
    assert.ok(switches.length, identifier);
    for (const {label, rect} of switches) {
      assert.ok(label, identifier);
      assert.equal(rect.width, 32 * scale, label);
    }
  }
  if (process.platform === 'darwin') {
    await request('click', {target: {identifier: 'keymap'}});
    await request('click', {target: {text: 'Global Quick Add'}});
    await until('the shortcut recorder', async () => (await nodes({kind: 'popover'})).length);
    await request('key', {key: 'Escape'});
    await until('the recorder to close', async () => !(await nodes({kind: 'popover'})).length);
  }
  await request('click', {target: {identifier: 'general'}});
  await request('wait');
  const titlebar = {kind: 'switch', label: 'Native title bar'};
  if (process.platform === 'linux' && process.getuid() !== 0) {
    const profile = join(dirname(socketPath), 'state');
    const preferences = () => ['ui-preferences.json', 'ui-state.json']
      .map(name => join(profile, name)).find(existsSync);
    const saved = () => JSON.parse(readFileSync(preferences(), 'utf8'))['window/native-titlebar?'];
    const initial = saved();
    const enabled = initial === undefined || initial === 'true';
    const failThenRetry = async (path, mode) => {
      const previous = saved();
      const originalMode = statSync(path).mode & 0o777;
      chmodSync(path, mode);
      try {
        await request('click', {target: titlebar});
        await request('wait');
        await until('the save error', async () => (await nodes({text: 'Failed to save changes.'})).length);
      } finally {
        chmodSync(path, originalMode);
      }
      assert.equal(saved(), previous);
      await request('click', {target: titlebar});
    };
    await failThenRetry(profile, 0o500);
    await until('retry to save the original toggle action', () => saved() === String(!enabled));
    await failThenRetry(preferences(), 0o000);
    await until('restore the previous frame preference', () => saved() === String(enabled));
  }
  await request('key', {key: 'Escape', modifiers: ['Shift']});
  await request('wait');
  assert.equal((await nodes(heading)).length, 1);
  await request('key', {key: 'Escape'});
  await until('Escape to close Settings', () => !existsSync(socketPath));
  console.log('Native settings window, nested dialogs, navigation and search passed');
  process.exit(0);
}

const journal = state.journals[0];
if (!journal.blocks.length) {
  const footer = await request('tree', { target: { parentBlockUuid: journal.uuid }, visible: true });
  assert.equal(footer.nodes.length, 1, 'Expected one visible journal add-block row');
  await request('activate', { target: { id: footer.nodes[0].id } });
}
const firstBlock = await until('the first journal block', async () => {
  const { journals } = await request('state');
  return journals.find(page => page.uuid === journal.uuid)?.blocks[0];
});
if ((await request('state')).editing?.uuid !== firstBlock.uuid) {
  const target = { identifier: `block-content-${firstBlock.uuid}` };
  await until('the journal block to be visible', async () => (await nodes(target)).length === 1);
  await request('click', { target });
}
const editor = await until('the block editor to receive focus', async () => {
  const { editing } = await request('state');
  if (editing?.uuid !== firstBlock.uuid) return false;
  const { nodes } = await request('tree', { target: { kind: 'extension:logseq-editor' } });
  return nodes.some(node => node.focused) && editing;
});
assert.equal(editor.text, '', 'Run the smoke client with a fresh isolated graph');
await request('type', {text: 'A plain mention of Preview example'});
await request('key', {key: 'Return'});
const linked = await until('the second journal block', async () => {
  const {editing} = await request('state');
  return editing && editing.uuid !== editor.uuid && editing;
});
const marker = 'native semantic smoke λ [[Preview example]]' + ' trailing text'.repeat(20) + ` [[${firstBlock.uuid}]]`;
await request('type', { text: marker });
const typed = await until('the committed editor text', async () => {
  const { editing } = await request('state');
  return editing?.text === marker && editing;
});
assert.equal(typed.caret, Buffer.byteLength(marker));
const closed = await request('key', { key: 'Escape' });
await request('wait', { afterFrame: closed.frame });
const saved = await until('the edited title in the journal model', async () => {
  const state = await request('state');
  const updated = state.journals.find(page => page.uuid === journal.uuid);
  const block = updated && findBlock(updated.blocks, linked.uuid);
  return !state.editing && block?.title === marker && block;
});
console.log(JSON.stringify({ block: saved.uuid, title: saved.title, caret: typed.caret }));

const counter = await until('the incoming block reference count', async () =>
  (await nodes({label: 'Open block references'}))[0]);
const digit = (await nodes({text: '1'})).find(node => node.parent === counter.id);
const centerX = node => node.rect.x + node.rect.width / 2;
assert.ok(Math.abs(centerX(counter) - centerX(digit)) <= 0.5,
  'The reference count is centered within its button');

const link = {kind: 'link', text: 'Preview example'};
const firstLink = await until('the page link', async () => (await nodes(link))[0]);
const header = (await nodes({identifier: 'head'}))[0];
const scale = header.rect.height / 48;
const drag = async (x1, y1, x2, y2) => {
  await request('drag', {x1, y1, x2, y2, steps: 8, holdMs: 25});
  await request('wait');
  return request('state');
};
const title = (await nodes({identifier: 'block-content-' + firstBlock.uuid}))[0].rect;
const firstRow = (await nodes({identifier: 'ls-block-' + firstBlock.uuid}))[0].rect;
const y = title.y + 12 * scale;
const endY = firstLink.rect.y + firstLink.rect.height / 2;
const left = firstRow.x - 8 * scale;
const selectedRows = await drag(left, y, left, endY);
assert.equal(selectedRows.editing, null);
assert.deepEqual(selectedRows.selected.sort(), [firstBlock.uuid, linked.uuid].sort(),
  'A drag in the blank margin selects the rows it passes');
await request('key', {key: 'M'});
const selectionMenu = await until('the selection menu', async () =>
  (await nodes({identifier: 'block-context-menu'}))[0]);
assert.ok(Math.abs(centerX(selectionMenu) - (firstRow.x + firstRow.width / 2)) <= scale,
  'The keyboard menu is centered on the first selected row');
await request('key', {key: 'Escape'});
await until('the selection menu to close', async () =>
  !(await nodes({identifier: 'block-context-menu'})).length);
assert.deepEqual((await request('state')).selected.sort(), selectedRows.selected);
const selectedText = await drag(title.x + title.width - 2 * scale, y, title.x, y);
assert.equal(selectedText.editing, null, 'Dragging a rendered title should not open the editor');
assert.deepEqual(selectedText.selected, []);
assert.equal(selectedText.selectedText, 'A plain mention of Preview example');
await request('key', {key: 'Escape'});
await request('wait');
assert.equal((await request('state')).selectedText, null);
const move = ({rect}, dy) => request('scroll', {
  x: (rect.x + rect.width / 2) / scale, y: (rect.y + rect.height / 2) / scale, dy,
});
const openPreview = async ref => {
  await move(ref, 0);
  const card = await until('the page preview', async () => (await nodes({kind: 'popover'}))[0]);
  await request('wait');
  assert.ok(card.rect.y >= ref.rect.y + ref.rect.height,
    'The preview should open below the journal link without covering it');
  const center = ref.rect.x + ref.rect.width / 2;
  assert.ok(card.rect.x <= center && center <= card.rect.x + card.rect.width,
    'The preview should line up with the hovered link');
  return card;
};
const dismissPreview = async () => {
  await move(header, 0);
  await until('the preview to close on pointer exit', async () => !(await nodes({kind: 'popover'})).length);
};
await openPreview(firstLink);
await dismissPreview();

const tabs = async () => (await nodes({})).filter(node => /^ws-\d+$/.test(node.identifier));
const newTab = {identifier: 'ws-new'};
const journalOnly = async () => !(await tabs()).length && !(await nodes(newTab)).length;
assert.ok(await journalOnly(), 'A lone journal hides both the date tab and the new tab button');
const middleClick = target => request('click', {target, button: 2});
const closeSecondTab = async () => {
  const openedTabs = await tabs();
  assert.equal(openedTabs.length, 2, 'Middle-click opens exactly one workspace');
  await request('wait');
  await middleClick({identifier: openedTabs[1].identifier});
  await until('middle-click to close the tab and restore the journal', async () =>
    await journalOnly() && (await nodes(link)).length);
};
await middleClick(link);
await until('middle-click on a reference', async () => (await request('state')).page?.title === link.text);
await request('key', {key: 'Tab', modifiers: ['Ctrl', 'Shift']});
await until('Ctrl+Shift+Tab to return to the journal', async () =>
  (await request('state')).page?.title !== link.text && (await nodes(link)).length);
await request('key', {key: 'Tab', modifiers: ['Ctrl']});
await until('Ctrl+Tab to select the reference again', async () =>
  (await request('state')).page?.title === link.text);
await closeSecondTab();
const toggleLeft = async () => {
  await request('click', {target: {identifier: 'left-menu'}});
  await request('wait');
};
await toggleLeft();
await request('click', {target: {identifier: 'search-button'}});
await request('wait');
await request('type', {text: link.text});
await request('wait', {cmdkQuery: link.text});
const blockResult = await until('a matching block in search', async () =>
  (await nodes({})).find(node => node.cmdkItemKey?.includes(saved.uuid)));
await middleClick({cmdkItemKey: blockResult.cmdkItemKey});
await until('middle-click on a search result', async () => (await request('state')).page?.uuid === saved.uuid);
await closeSecondTab();
await toggleLeft();
await request('click', {target: link, modifiers: [process.platform === 'darwin' ? 'Meta' : 'Ctrl']});
await until('the reference to open in a tab', async () => (await request('state')).page?.title === link.text);
const opened = await tabs();
const [journalTab] = opened;
assert.equal(opened.length, 2, 'One modified click opens exactly one new tab');
const [{rect: forwardRect}] = await nodes({identifier: 'nav-fwd'});
const [{rect: contentRect}] = await nodes({identifier: 'main-content-container'});
const historyEnd = forwardRect.x + forwardRect.width;
assert.equal(opened[0].rect.x, Math.max(historyEnd, contentRect.x) + 4 * scale,
  'Workspace tabs start after the history controls or docked sidebar');
const closeTab = {identifier: opened[1].identifier + '-close'};
await request('click', {target: {identifier: journalTab.identifier}});
await until('the original journal tab', async () => !(await request('state')).page && (await nodes(link)).length);
await request('click', {target: {identifier: opened[1].identifier}});
await until('the linked tab', async () => (await request('state')).page?.title === link.text);
await move(opened[1], 0);
await request('wait');
assert.deepEqual((await tabs()).map(tab => tab.rect), opened.map(tab => tab.rect),
  'Hover must not shift workspace tabs');
assert.ok(opened[1].dataAttrs.includes('data-tooltip\x1f' + link.text),
  'The tab tooltip must carry the page title instead of its UUID');
await until('the tab tooltip', async () => (await nodes({identifier: 'lui-tooltip'})).length);
await request('navigate', {path: '#/page/A'});
await until('a short page label', async () => (await tabs())[1]?.dataAttrs.includes('data-tooltip\x1fA'));
await request('click', {target: {identifier: journalTab.identifier}});
await until('the journal before zooming', async () => (await nodes(link)).length);
await request('navigate', {path: '#/page/' + saved.uuid});
await until('the zoomed block', async () => (await request('state')).page?.uuid === saved.uuid);
await until('the zoomed workspace title', async () => (await tabs())[0].dataAttrs.includes('native semantic smoke'));
await request('wait');
await move((await tabs())[1], 0);
await request('wait');
await request('click', {target: {identifier: opened[1].identifier}});
assert.equal((await tabs()).length, 2, 'A center click selects a short tab without closing it');
await until('the short tab selected', async () => (await request('state')).route === '/page/A');
await request('click', {target: {identifier: journalTab.identifier}});
await until('the original zoom restored', async () => (await request('state')).page?.uuid === saved.uuid);
await request('navigate', {path: '#/journals'});
await until('journal after zoom', async () => !(await request('state')).page && (await nodes(link)).length);
await move((await tabs())[1], 0);
await request('wait');
await request('click', {target: closeTab});
await until('closing the tab to restore the journal', async () =>
  await journalOnly() && (await nodes(link)).length);

await request('click', {target: link});
const targetPage = await until('the linked page', async () => (await request('state')).page);
assert.equal((await tabs()).length, 1, 'Plain clicks navigate in the active tab');
assert.equal((await nodes(newTab)).length, 1, 'A single ordinary page keeps the new tab button');
await request('wait');
const collapsed = {identifier: 'view-tab-urefs'};
await until('collapsed unlinked references', async () => (await nodes(collapsed)).length);
const add = (await nodes({label: 'Add new view'})).at(-1);
await request('click', {target: {id: add.id}});
const newViews = () => nodes({kind: 'button', label: 'New view'});
await until('a new unlinked view', async () => (await newViews()).length === 1);
await request('navigate', {path: '#/journals'});
await until('the journal', async () => !(await request('state')).page && (await nodes(link)).length);
await request('click', {target: link});
await until('the collapsed section after reopening', async () => (await nodes(collapsed)).length);
await request('click', {target: collapsed});
await until('the saved unlinked view', async () => (await newViews()).length === 1);
await request('activate', {target: {parentBlockUuid: targetPage.uuid}});
const editing = await until('the page editor', async () => (await request('state')).editing);
await request('wait');
await request('click', {target: {identifier: 'editor-edit-block-' + editing.uuid}});
const prefix = i => 'Preview row ' + i + ' with a link ';
const suffix = i => ' and a long ending '.repeat(4) + i;
const longRow = i => prefix(i) + 'https://example.org/' + 'segment/'.repeat(7) + suffix(i);
for (let i = 0; i < 18; i++) {
  if (i) await request('key', {key: 'Return'});
  if (i === 1) await request('key', {key: 'Tab'});
  await request('wait');
  await request('type', {text: longRow(i)});
  await until('the wrapped block', async () => (await request('state')).editing?.text === longRow(i));
}
await request('key', {key: 'Escape'});
await request('wait');
await request('navigate', {path: '#/journals'});
const ref = await until('the journal link', async () => !(await request('state')).page && (await nodes(link))[0]);
await openPreview(ref);
await dismissPreview();
const card = await openPreview(ref);
const row = async i => (await nodes({text: prefix(i)}))[0]?.rect;
const [end] = await nodes({text: suffix(1)});
assert.ok(end.rect.y + end.rect.height <= (await row(2)).y, 'Wrapped preview rows must not overlap');
await move(card, -100);
await until('the final preview row', () => row(17));
await request('key', {key: 'Escape'});
await until('the preview to close', async () => !(await nodes({kind: 'popover'})).length);

for (const name of ['config.edn', 'custom.css', 'config.edn']) {
  const file = 'logseq/' + name;
  await request('navigate', {path: '#/file/' + encodeURIComponent(file)});
  const heading = await until(file, async () => (await nodes({kind: 'heading', text: file}))[0]);
  const field = await until('file editor', async () => (await nodes({identifier: 'ls-file-editor'}))[0]);
  assert.equal(field.rect.x, heading.rect.x);
  assert.ok(field.rect.y > heading.rect.y + heading.rect.height);
  assert.deepEqual(await nodes({kind: 'text', text: name.split('.').at(-1)}), []);
}

const config = 'logseq/config.edn';
const fileEditor = {identifier: 'ls-file-editor'};
const lines = ['{', ...Array.from({length: 178}, (_, i) => ' ;; row ' + i), ' :start-of-week 6}'];
const content = lines.join('\n');
const readConfig = async () => (await request('invoke', {
  name: 'thread-api/get-file-content', args: [state.repo, config],
})).wire;
await request('click', {target: fileEditor});
await request('key', {key: 'a', modifiers: [process.platform === 'darwin' ? 'Meta' : 'Ctrl']});
await request('type', {text: content});
await request('key', {key: 'Escape'});
await until('the long config to save', async () => (await readConfig()) === content);
assert.equal((await nodes(fileEditor))[0].focused, false, 'Escape should leave the file editor');
await request('navigate', {path: '#/journals'});
await until('leaving the file editor', async () => !(await nodes(fileEditor)).length);
await request('navigate', {path: '#/file/' + encodeURIComponent(config)});
const reopened = await until('the full config to reopen', async () =>
  (await nodes(fileEditor)).find(node => node.text === content));
await move(reopened, -300);
await request('wait');
await request('click', {target: fileEditor});
await request('type', {text: ';; edited '});
await request('key', {key: 'Escape'});
const edited = await until('the scrolled edit to save', async () => {
  const value = await readConfig();
  return value.includes(';; edited ') && value;
});
const line = edited.split('\n').findIndex(row => row.includes(';; edited ')) + 1;
assert.ok(line > lines.length / 2, 'Expected to edit the second half of config.edn, got line ' + line);
assert.equal(edited.replace(';; edited ', ''), content);

await request('navigate', {path: '#/journals'});
await until('the journal before filling the tab strip', async () => (await nodes(link)).length);
await request('scroll', {x: 540, y: 240, dy: 0});
const tabModifier = process.platform === 'darwin' ? 'Meta' : 'Ctrl';
await request('key', {key: 't', modifiers: [tabModifier]});
await until('a shortcut to reveal both journal tabs', async () => (await tabs()).length === 2);
await request('click', {target: newTab});
await until('new tab button to create a workspace', async () => (await tabs()).length === 3);
const threeTabs = await tabs();
await request('key', {key: 'k', modifiers: [tabModifier]});
await request('wait');
await request('key', {key: 'w', modifiers: [tabModifier]});
await until('close only the active tab', async () => (await tabs()).length === 2);
assert.deepEqual((await tabs()).map(tab => tab.identifier),
  threeTabs.slice(0, 2).map(tab => tab.identifier));
await request('key', {key: 't', modifiers: [tabModifier]});
await until('restore three tabs before testing overflow', async () => (await tabs()).length === 3);
const moreTabs = {identifier: 'ws-more'};
const menuRows = async () => (await nodes({})).filter(n => n.identifier?.startsWith('ws-item-'));
for (let count = 4; count <= 26; count++) {
  await request('key', {key: 't', modifiers: [tabModifier]});
  if (count === 9 && (await nodes(moreTabs)).length) {
    await request('click', {target: moreTabs});
    await until('nine tab choices', async () => (await menuRows()).length === count);
    const rows = await menuRows();
    assert.equal(rows.at(-1).rect.height, rows[0].rect.height, 'The final menu row fits in full');
    await request('click', {target: {id: rows.at(-1).id}});
    await until('tab list to close', async () => !(await menuRows()).length);
  }
}
await until('the tab overflow menu button', async () => (await nodes(moreTabs)).length);
const checkStrip = async () => {
  const visible = await tabs();
  const [{rect: content}] = await nodes({identifier: 'main-content-container'});
  assert.ok(visible.length > 0 && visible.length < 26);
  assert.equal(visible[0].rect.x, Math.max(historyEnd, content.x) + 4 * scale);
  assert.ok(visible.every(tab => tab.rect.width > 60 * scale),
    'Crowded journal tabs keep a readable title');
};
await request('wait');
await checkStrip();
await toggleLeft();
await checkStrip();
await request('click', {target: moreTabs});
const firstWorkspace = {identifier: journalTab.identifier.replace('ws-', 'ws-item-')};
await until('the first workspace in the overflow menu', async () => (await nodes(firstWorkspace)).length);
await request('click', {target: firstWorkspace});
await until('the chosen workspace back in the strip', async () =>
  (await tabs())[0]?.identifier === journalTab.identifier);

await request('click', {target: moreTabs});
const menu = await until('the long tab list', async () => (await nodes({kind: 'popover'}))[0]);
const rowHeight = (await menuRows())[0].rect.height;
await move(menu, -1000);
await request('wait');
const lastChoice = (await menuRows()).at(-1);
assert.equal(lastChoice.rect.height, rowHeight, 'The last choice is fully visible after scrolling');
await request('click', {target: {id: lastChoice.id}});
await until('the last workspace selected', async () =>
  (await tabs()).at(-1)?.identifier === lastChoice.identifier.replace('ws-item-', 'ws-'));

await request('key', {key: 'w', modifiers: [tabModifier, 'Shift']});
await until('close the window with multiple workspaces', () => !existsSync(socketPath));
