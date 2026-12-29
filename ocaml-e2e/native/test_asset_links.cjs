const { test } = require('node:test');
const assert = require('node:assert/strict');
const { createServer } = require('node:http');
const { randomUUID, createHash } = require('node:crypto');
const { dirname, join } = require('node:path');
const { writeFileSync, readFileSync, unlinkSync, existsSync } = require('node:fs');
const { request, waitFor, withHost } = require('./native_runtime.cjs');

async function journalEditor(fixture) {
  const send = (op, fields) => request(fixture, op, fields);
  const state = () => send('state');
  const nodes = async () => (await send('tree', { visible: true })).nodes;
  const input = async (op, fields) => {
    await send(op, fields);
    await send('wait');
  };
  const { journals, repo } = await waitFor('journal', 15000, async () => {
    const snapshot = await state();
    return snapshot.journalsStatus === 'loaded' && snapshot.journals.length && snapshot;
  });
  const journal = journals[0].uuid;
  const add = async () => {
    await waitFor('journal add button', 5000, async () =>
      (await nodes()).some(n => n.parentBlockUuid === journal));
    await input('click', { target: { parentBlockUuid: journal } });
    return waitFor('new block', 5000, async () => {
      const { editing } = await state();
      if (editing?.text !== '') return false;
      const editors = await send('tree', { target: { kind: 'extension:logseq-editor' } });
      return editors.nodes.some(n => n.focused) && editing.uuid;
    });
  };
  const finish = async () => {
    await input('key', { key: 'Escape' });
    await input('key', { key: 'Escape' });
  };
  return { state, nodes, input, add, finish, journal, repo };
}

test('an image selected from autocomplete has a menu and an editable reference', () => withHost(async fixture => {
  const { state, nodes, input, add, finish } = await journalEditor(fixture);
  const image = join(dirname(fixture.socketPath), 'Lake.png');
  writeFileSync(image, Buffer.from(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=', 'base64'));
  await add();
  await input('drop-files', { paths: [image] });
  const asset = await waitFor('image imported', 5000, async () =>
    (await state()).journals[0].blocks.find(b => b.title === 'Lake'));
  await finish();
  const owner = await add();
  for (const text of ['[', '[', 'Lake']) await input('type', { text });
  const suggestion = await waitFor('asset suggestion', 5000, async () => {
    const matches = (await nodes()).filter(n => n.text === 'Lake');
    return matches.length === 2 && matches[1];
  });
  await input('click', { target: { id: suggestion.id } });
  await waitFor('asset reference', 5000, async () => (await state()).editing?.text === '[[' + asset.uuid + ']]');
  await finish();
  const caption = await waitFor('image, controls and caption on the reference', 5000, async () => {
    const visible = await nodes();
    const count = prefix => visible.filter(n => n.identifier === prefix + asset.uuid).length;
    const labels = visible.filter(n => n.text === 'Lake');
    return count('asset-img-') === 2 && count('asset-menu-btn-') === 2 && labels.length === 2 && labels[1];
  });
  await input('click', { target: { id: caption.id } });
  assert.equal((await state()).editing?.uuid, owner);
  assert.equal((await state()).editing?.text, '[[' + asset.uuid + ']]');
}));

test('duplicate drop restores the original asset file without creating a second asset', () => withHost(async fixture => {
  const { state, input, add, finish, repo } = await journalEditor(fixture);
  const dir = dirname(fixture.socketPath);
  const source = join(dir, 'Report.txt');
  const payload = 'Uploaded again with the same checksum';
  writeFileSync(source, payload);
  await add();
  await input('drop-files', { paths: [source] });
  const asset = await waitFor('first upload', 5000, async () =>
    (await state()).journals[0].blocks.find(b => b.title === 'Report'));
  await finish();
  const file = join(dir, 'graphs', repo.replace(/^logseq_db_/, ''), 'assets', asset.uuid + '.txt');
  assert.equal(readFileSync(file, 'utf8'), payload);
  const retry = join(dir, 'Retry.md');
  writeFileSync(retry, payload);
  unlinkSync(file);
  await add();
  await input('drop-files', { paths: [retry] });
  await waitFor('restored payload', 5000, () => existsSync(file) && readFileSync(file, 'utf8') === payload);
  await finish();
  writeFileSync(file, 'Local edits');
  await add();
  await input('drop-files', { paths: [retry] });
  await finish();
  assert.equal(readFileSync(file, 'utf8'), 'Local edits');
  const blocks = (await state()).journals[0].blocks;
  assert.ok(!blocks.some(b => b.title === '[[' + asset.uuid + ']]'));
  assert.deepEqual(blocks.filter(b => ['Report', 'Retry'].includes(b.title)).map(b => b.uuid), [asset.uuid]);
}));

async function remotePdf(fixture, repo, journal, url) {
  const kw = kw => ({ kw });
  const block = { map: [
    ['block/uuid', { uuid: randomUUID() }], ['block/title', 'Remote paper'],
    ['block/tags', [kw('logseq.class/Asset')]], ['logseq.property.asset/type', 'pdf'],
    ['logseq.property.asset/size', 0], ['logseq.property.asset/external-url', url],
    ['logseq.property.asset/checksum', createHash('sha256').update(url).digest('hex')],
  ] };
  const op = kw('insert-blocks');
  const opts = { map: [[kw('outliner-op'), op], [kw('sibling?'), false], [kw('keep-uuid?'), true]] };
  await request(fixture, 'invoke', {
    name: 'thread-api/apply-outliner-ops', args: [repo, [[op, [[block], { uuid: journal }, opts]]], opts],
  });
  await fixture.restart();
}

for (const pdf of [false, true]) {
  const subject = pdf ? 'an external PDF without a local copy' : 'a website';
  test('Shift-click opens ' + subject + ' in a browser split', { skip: process.platform !== 'darwin' }, async t => {
    const hits = [];
    const server = createServer((req, res) => {
      hits.push(req.url);
      if (pdf) {
        res.setHeader('Content-Type', 'application/pdf');
        res.end(readFileSync(join(__dirname, '../../deps/graph-parser/test/resources/zotero/storage/RX5JS7SY/zlib.pdf')));
      } else res.end('Local website');
    });
    await new Promise(done => server.listen(0, '127.0.0.1', done));
    t.after(() => { server.closeAllConnections(); server.close(); });
    const path = pdf ? '/paper.pdf?edition=2' : '/article?edition=2';
    const url = 'http://127.0.0.1:' + server.address().port + path;
    await withHost(async fixture => {
      const { state, nodes, input, add, finish, repo, journal } = await journalEditor(fixture);
      if (pdf) await remotePdf(fixture, repo, journal, url);
      else {
        await add();
        await input('type', { text: '[Website](' + url + ')' });
        await finish();
      }
      const link = await waitFor(subject, 5000, async () =>
        (await nodes()).find(n => pdf ? n.text === 'Remote paper' : n.identifier?.startsWith('link-hover-')));
      const route = (await state()).route;
      await input('click', { target: { id: link.id }, modifiers: ['Shift'] });
      await waitFor('document loaded inside a new pane', 5000, async () =>
        hits.includes(path) && (await nodes()).some(n => n.identifier === 'browser-3-webview'));
      assert.equal((await state()).route, route);
    });
  });
}
