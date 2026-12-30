const { test } = require('node:test');
const assert = require('node:assert/strict');
const { fixtureText, request, waitFor, withHost } = require('./native_runtime.cjs');

test('Escape leaves the native file editor and saves its draft', () => withHost(async fixture => {
  const send = (op, fields) => request(fixture, op, fields);
  const { repo } = await waitFor('journal', 15000, async () => {
    const state = await send('state');
    return state.journals.length && state;
  });
  const path = 'logseq/config.edn';
  const target = { identifier: 'ls-file-editor' };
  const editor = async () => (await send('tree', { target, visible: true })).nodes[0];
  const readFile = async () => (await send('invoke', {
    name: 'thread-api/get-file-content', args: [repo, path],
  })).wire;
  await send('navigate', { path: '#/file/' + encodeURIComponent(path) });
  await waitFor('file editor', 5000, editor);
  await send('click', { target });
  await send('key', { key: 'a', modifiers: [process.platform === 'darwin' ? 'Meta' : 'Ctrl'] });
  const draft = '{:start-of-week 6}' + (process.env.E2E_UNICODE === '1' ? fixtureText(' ; ') : '');
  await send('type', { text: draft });
  await waitFor('focused draft', 5000, async () => {
    const field = await editor();
    return field?.focused && field.text === draft;
  });
  assert.notEqual(await readFile(), draft);
  await send('key', { key: 'Escape' });
  await waitFor('Escape to leave the editor', 5000, async () => (await editor())?.focused === false);
  await waitFor('saved draft', 5000, async () => await readFile() === draft);
}));
