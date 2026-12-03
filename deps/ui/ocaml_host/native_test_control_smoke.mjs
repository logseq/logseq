import assert from 'node:assert/strict';
import { createConnection } from 'node:net';
import { setTimeout as delay } from 'node:timers/promises';

const [socketPath] = process.argv.slice(2);
assert(socketPath, 'Usage: node native_test_control_smoke.mjs /path/to/control.sock');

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
        assert.equal(message.ok, true, JSON.stringify(message.error));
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

const state = await until('the isolated journal', async () => {
  try {
    const state = await request('state');
    return state.phase === 'ready' && state.journals.length && state;
  } catch (error) {
    if (error.code === 'ENOENT') return false;
    throw error;
  }
});
await request('wait');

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
const target = { identifier: `block-content-${firstBlock.uuid}` };
await until('the journal block to be visible', async () =>
  (await request('tree', { target, visible: true })).nodes.length === 1);
await request('click', { target });
const editor = await until('the block editor to receive focus', async () => {
  const { editing } = await request('state');
  if (editing?.uuid !== firstBlock.uuid) return false;
  const { nodes } = await request('tree', { target: { kind: 'extension:logseq-editor' } });
  return nodes.some(node => node.focused) && editing;
});
const marker = 'native semantic smoke λ';
assert.equal(editor.text, '', 'Run the smoke client with a fresh isolated graph');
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
  const block = updated && findBlock(updated.blocks, editor.uuid);
  return !state.editing && block?.title === marker && block;
});
console.log(JSON.stringify({ block: saved.uuid, title: saved.title, caret: typed.caret }));
