const assert = require('node:assert/strict');
const { execFile } = require('node:child_process');
const { test } = require('node:test');
const { setTimeout: delay } = require('node:timers/promises');
const { isDeepStrictEqual, promisify } = require('node:util');
const { request, withHost } = require('../native/native_runtime.cjs');

const run = promisify(execFile);

async function xdotool(...args) {
  const { stdout } = await run('xdotool', args.map(String), { timeout: 10_000 });
  return stdout.trim();
}

async function until(description, read, matches = Boolean) {
  const deadline = performance.now() + 10_000;
  let actual;
  do {
    actual = await read();
    if (matches(actual)) return actual;
    await delay(50);
  } while (performance.now() < deadline);
  assert.fail(`Timed out waiting for ${description}. Last value: ${JSON.stringify(actual)}`);
}

async function click(window, rect) {
  // Xvfb uses 1:1 device pixels. xwininfo reports the client origin in
  // root coordinates, including any displacement by a window manager.
  const { stdout } = await run('xwininfo', ['-id', window], {
    env: { ...process.env, LC_ALL: 'C' }, timeout: 2_000,
  });
  const fields = ['Absolute upper-left X', 'Absolute upper-left Y', 'Width', 'Height'];
  const [x, y, width, height] = fields.map(field => {
    const match = stdout.match(new RegExp(`^\\s*${field}:\\s+(-?\\d+)\\s*$`, 'm'));
    assert.ok(match, `Missing ${field} for X11 window ${window}`);
    return Number(match[1]);
  });
  const cx = Math.floor(rect.x + rect.width / 2);
  const cy = Math.floor(rect.y + rect.height / 2);
  assert.ok(cx >= 0 && cx < width && cy >= 0 && cy < height,
    `Target center ${cx},${cy} is outside the ${width}x${height} client window`);
  await xdotool('mousemove', x + cx, y + cy, 'click', 1);
}

function blockTree(blocks) {
  return blocks.map(({ title, children }) => ({ title, children: blockTree(children) }));
}

test('X11 search and keyboard input save two sibling blocks', async () => {
  await withHost(async fixture => {
    const state = () => request(fixture, 'state', {});
    const tree = async (target, visible = true) =>
      (await request(fixture, 'tree', { target, visible })).nodes;
    const wait = () => request(fixture, 'wait', {});

    async function clickTarget(target) {
      const [node] = await until(`one visible node matching ${JSON.stringify(target)}`,
        () => tree(target), nodes => nodes.length === 1);
      await click(window, node.rect);
      await wait();
    }

    async function focusedEditor() {
      const { editing } = await state();
      // An empty editor can have focus before it has a visible rectangle.
      const nodes = await tree({ kind: 'extension:logseq-editor' }, false);
      return nodes.some(node => node.focused) ? editing : null;
    }

    async function keyboard(...args) {
      assert.equal(await xdotool('getwindowfocus'), window, 'Logseq must own X11 keyboard focus');
      // Leave --window unset so xdotool sends XTEST events to the focused client.
      await xdotool(...args);
      await wait();
    }

    const window = await xdotool('search', '--sync', '--onlyvisible', '--pid', fixture.hostPid);
    assert.match(window, /^\d+$/, 'The fixture should own one visible X11 window');
    await xdotool('windowfocus', '--sync', window);
    await until('the host to open its graph', async () => {
      const { phase, repo } = await state();
      assert.notEqual(phase, 'failed', 'Native app boot failed');
      return { phase, repo };
    }, ({ phase, repo }) => phase === 'ready' && repo !== null);

    const pageTitle = 'X11 input smoke';
    await keyboard('key', '--clearmodifiers', 'ctrl+k');
    await until('focused search input', async () =>
      (await tree({ kind: 'input' })).some(node => node.focused));
    await keyboard('type', '--clearmodifiers', '--', pageTitle);
    await clickTarget({ text: `Create page called '${pageTitle}'` });
    await until('the new page', async () => (await state()).page?.title, title => title === pageTitle);
    await until('the focused block editor', focusedEditor);

    const first = 'first real input block';
    const second = 'second real input block';
    const editor = async () => (await state()).editing;
    await keyboard('type', '--clearmodifiers', '--', first);
    const firstEdit = await until('first block text', editor, editing => editing?.text === first);
    await keyboard('key', '--clearmodifiers', 'Return');
    await until('a new focused blank editor', focusedEditor,
      editing => editing?.text === '' && editing.uuid !== firstEdit.uuid);
    await keyboard('type', '--clearmodifiers', '--', second);
    await until('second block text', editor, editing => editing?.text === second);
    await keyboard('key', '--clearmodifiers', 'Escape');

    const expected = { editing: null, blocks: [first, second].map(title => ({ title, children: [] })) };
    await until('Escape to close editing and save two sibling blocks', async () => {
      const { page, editing } = await state();
      return { editing, blocks: page?.title === pageTitle ? blockTree(page.blocks) : null };
    }, saved => isDeepStrictEqual(saved, expected));
  });
});
