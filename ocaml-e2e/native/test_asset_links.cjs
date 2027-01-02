const { test } = require('node:test');
const assert = require('node:assert/strict');
const { createServer } = require('node:http');
const { randomUUID, createHash } = require('node:crypto');
const { dirname, join } = require('node:path');
const { copyFileSync, existsSync, mkdirSync, readdirSync, readFileSync, unlinkSync, writeFileSync } = require('node:fs');
const { fixtureText, request, waitFor, withHost } = require('./native_runtime.cjs');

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

test('Markdown links open the full URL through nested parentheses',
  { skip: process.platform !== 'darwin' }, async t => {
    const path = '/link(abc(def)ghi)end?edition=2';
    const hits = [];
    const server = createServer((req, res) => {
      hits.push(req.url);
      res.end('Field notes');
    });
    await new Promise(done => server.listen(0, '127.0.0.1', done));
    t.after(() => { server.closeAllConnections(); server.close(); });
    await withHost(async fixture => {
      const { nodes, input, add, finish } = await journalEditor(fixture);
      const url = 'http://127.0.0.1:' + server.address().port + path;
      await add();
      await input('type', { text: '[' + fixtureText('Field notes') + '](' + url + ')' });
      await finish();
      const link = await waitFor('link', 5000, async () =>
        (await nodes()).find(n => n.identifier?.startsWith('link-hover-')));
      await input('click', { target: { id: link.id }, modifiers: ['Shift'] });
      await waitFor('request', 5000, () => hits.length > 0);
      assert.equal(hits[0], path);
    });
  });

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
  const reference = '[[' + asset.uuid + ']]';
  const checkEditing = async () => {
    const { editing } = await state();
    assert.equal(editing?.uuid, owner);
    assert.equal(editing.text, reference);
    const visible = await nodes();
    const images = visible.filter(n => n.identifier === 'asset-img-' + asset.uuid);
    assert.equal(images.length, 2);
    assert.equal(visible.filter(n => n.identifier === 'asset-menu-btn-' + asset.uuid).length, 2);
    const label = visible.find(n => n.text === '[[Lake]]');
    assert.ok(label?.rect?.width > 0 && label.rect.y >= images[1].rect.y + images[1].rect.height,
      'the reference stays editable below its image');
  };
  await waitFor('asset reference', 5000, async () => (await state()).editing?.text === reference);
  await checkEditing();
  await finish();
  const content = await waitFor('image and controls on the reference', 5000, async () => {
    const visible = await nodes();
    const count = prefix => visible.filter(n => n.identifier === prefix + asset.uuid).length;
    return count('asset-img-') === 2 && count('asset-menu-btn-') === 2
      && visible.find(n => n.identifier === 'block-content-' + owner);
  });
  assert.equal((await nodes()).filter(n => n.text === 'Lake').length, 1, 'only the original has a caption');
  await input('click', { target: { id: content.id } });
  await checkEditing();
  await input('key', { key: 'End' });
  await input('type', { text: fixtureText(' caption') });
  assert.equal((await state()).editing.text, reference + fixtureText(' caption'));
  await finish();
  await waitFor('saved mixed reference with image actions', 5000, async () => {
    const { blocks } = (await state()).journals[0];
    return blocks.find(b => b.uuid === owner)?.title === reference + fixtureText(' caption')
      && blocks.find(b => b.uuid === asset.uuid)?.title === 'Lake'
      && (await nodes()).filter(n => n.identifier === 'asset-menu-btn-' + asset.uuid).length === 2;
  });
  const saved = await nodes();
  const preview = saved.filter(n => n.identifier === 'asset-img-' + asset.uuid)[1];
  const added = saved.find(n => n.text?.trim() === fixtureText('caption'));
  assert.ok(added?.rect?.y >= preview.rect.y + preview.rect.height, 'following text is below the image');
  assert.equal(saved.filter(n => n.text === 'Lake').length, 1,
    'adjacent text must not make the reference repeat the asset caption');

  const owner2 = await add();
  await input('type', { text: reference + ' secondref' });
  assert.equal((await state()).editing?.text, reference + ' secondref');
  await finish();
  await waitFor('second exact reference with image actions', 5000, async () => {
    const { blocks } = (await state()).journals[0];
    const visible = await nodes();
    return blocks.find(b => b.uuid === owner2)?.title === reference + ' secondref'
      && visible.filter(n => n.identifier === 'asset-img-' + asset.uuid).length === 3
      && visible.filter(n => n.identifier === 'asset-menu-btn-' + asset.uuid).length === 3;
  });
  const multiple = await nodes();
  assert.equal(multiple.filter(n => n.text === 'Lake').length, 1,
    'multiple references must not repeat the asset caption');
  assert.ok(multiple.some(n => n.text?.trim() === 'secondref'), 'adjacent text remains visible');
}));

test('duplicate drop restores the original asset file without creating a second asset', () => withHost(async fixture => {
  const { state, nodes, input, add, finish, repo } = await journalEditor(fixture);
  const dir = dirname(fixture.socketPath);
  const source = join(dir, 'Report.png');
  const payload = readFileSync(join(__dirname, '../../resources/icons/logseq.png'));
  writeFileSync(source, payload);
  await add();
  await input('drop-files', { paths: [source] });
  const asset = await waitFor('first upload', 5000, async () =>
    (await state()).journals[0].blocks.find(b => b.title === 'Report'));
  await finish();
  const file = join(dir, 'graphs', repo.replace(/^logseq_db_/, ''), 'assets', asset.uuid + '.png');
  assert.deepEqual(readFileSync(file), payload);
  const retry = join(dir, 'Retry.md');
  writeFileSync(retry, payload);
  unlinkSync(file);
  await fixture.restart();
  await add();
  const imageVisible = async () => (await nodes()).some(n => n.identifier === 'asset-img-' + asset.uuid);
  assert.equal(await imageVisible(), false);
  await input('drop-files', { paths: [retry] });
  await waitFor('restored payload', 5000, () => existsSync(file) && readFileSync(file).equals(payload));
  await waitFor('restored image without another edit', 3000, imageVisible);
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

async function remotePdf(fixture, repo, journal, url, uuid = randomUUID()) {
  const kw = kw => ({ kw });
  const block = { map: [
    ['block/uuid', { uuid }], ['block/title', 'Remote paper'],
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

function copyPdf(fixture, uuid) {
  const assets = join(dirname(fixture.socketPath), 'graphs', 'Demo', 'assets');
  mkdirSync(assets, { recursive: true });
  copyFileSync(join(__dirname, '../../deps/graph-parser/test/resources/zotero/storage/RX5JS7SY/zlib.pdf'),
    join(assets, uuid + '.pdf'));
}

for (const [subject, pdf, local, failure, modifiers = ['Shift']] of [
  ['a website', false, false],
  ['an external PDF without a local copy', true, false],
  ['an unrelated PDF URL despite a local copy', true, true],
  ['a matching PDF URL returning 404', true, false, 404],
  ['a matching PDF URL returning 404', true, false, 404, ['Shift', 'Meta']],
  ['a matching PDF URL returning HTML', true, false, 200],
]) {
  test(modifiers.join('-') + '-click opens ' + subject + ' in a browser split', { skip: process.platform !== 'darwin' }, async t => {
    const hits = [];
    const server = createServer((req, res) => {
      hits.push(req.url);
      if (failure) {
        res.writeHead(failure, { 'Content-Type': 'text/html' });
        res.end('<p>Document unavailable</p>');
      } else if (pdf) {
        res.setHeader('Content-Type', 'application/pdf');
        res.end(readFileSync(join(__dirname, '../../deps/graph-parser/test/resources/zotero/storage/RX5JS7SY/zlib.pdf')));
      } else res.end('Local website');
    });
    await new Promise(done => server.listen(0, '127.0.0.1', done));
    t.after(() => { server.closeAllConnections(); server.close(); });
    const uuid = randomUUID();
    const file = failure ? uuid + '.pdf' : 'paper.pdf';
    const path = pdf ? '/' + file + '?edition=2' : '/article?edition=2';
    const url = 'http://127.0.0.1:' + server.address().port + path;
    await withHost(async fixture => {
      const { state, nodes, input, add, finish, repo, journal } = await journalEditor(fixture);
      if (local) copyPdf(fixture, uuid);
      if (pdf) await remotePdf(fixture, repo, journal, url, uuid);
      else {
        await add();
        await input('type', { text: '[' + fixtureText('Website') + '](' + url + ')' });
        await finish();
      }
      const link = await waitFor(subject, 5000, async () =>
        (await nodes()).find(n => pdf ? n.text === 'Remote paper' : n.identifier?.startsWith('link-hover-')));
      const route = (await state()).route;
      await input('click', { target: { id: link.id }, modifiers });
      await waitFor('document loaded inside a new pane', 5000, async () =>
        hits.filter(hit => hit === path).length >= (failure ? 2 : 1)
        && (await nodes()).some(n => n.identifier === 'browser-3-webview'));
      assert.equal((await state()).route, route);
      assert.ok(!(await nodes()).some(n => n.identifier === 'native-pdf-page-input'));
    });
  });
}

test('a web URL naming a local PDF asset opens the internal reader',
  { skip: process.platform !== 'darwin' }, () => withHost(async fixture => {
    const { repo, journal, nodes, input } = await journalEditor(fixture);
    const uuid = randomUUID();
    const file = uuid + '.pdf';
    copyPdf(fixture, uuid);
    await remotePdf(fixture, repo, journal, 'https://example.invalid/docs/' + file + '?edition=2#page=1', uuid);
    const link = await waitFor('PDF link', 5000, async () => (await nodes()).find(n => n.text === 'Remote paper'));
    await input('click', { target: { id: link.id }, modifiers: ['Shift'] });
    await waitFor('native PDF toolbar', 5000, async () =>
      (await nodes()).some(n => n.identifier === 'native-pdf-page-input'));
  }));

test('a matching remote PDF opens in the reader without creating a graph asset',
  { skip: process.platform !== 'darwin' }, async t => {
    const uuid = randomUUID();
    const path = '/docs/' + uuid + '.pdf?edition=2';
    const hits = [];
    const server = createServer((req, res) => {
      hits.push(req.url);
      res.setHeader('Content-Type', 'application/pdf');
      res.end(readFileSync(join(__dirname, '../../deps/graph-parser/test/resources/zotero/storage/RX5JS7SY/zlib.pdf')));
    });
    await new Promise(done => server.listen(0, '127.0.0.1', done));
    t.after(() => { server.closeAllConnections(); server.close(); });
    await withHost(async fixture => {
      const { repo, journal, nodes, input } = await journalEditor(fixture);
      const url = 'http://127.0.0.1:' + server.address().port + path + '#zoom=100&page=2';
      await remotePdf(fixture, repo, journal, url, uuid);
      const link = await waitFor('PDF link', 5000, async () => (await nodes()).find(n => n.text === 'Remote paper'));
      await input('click', { target: { id: link.id } });
      await waitFor('linked page of the remote PDF', 5000, async () =>
        (await nodes()).some(n => n.identifier === 'native-pdf-page-input' && n.text === '2'));
      await input('click', { target: { identifier: 'native-pdf-action-prev' } });
      await waitFor('first page', 5000, async () =>
        (await nodes()).some(n => n.identifier === 'native-pdf-page-input' && n.text === '1'));
      assert.deepEqual(hits, [path]);
      const dir = dirname(fixture.socketPath);
      assert.equal(existsSync(join(dir, 'graphs', 'Demo', 'assets', uuid + '.pdf')), false);
      const downloads = () => readdirSync(dir).filter(name => name.startsWith('logseq-reader-'));
      assert.equal(downloads().length, 1);
      await input('click', { target: { identifier: 'native-pdf-action-close' } });
      await waitFor('temporary copy removed', 5000, () => downloads().length === 0);
    }, { prepare: dir => ({ TMPDIR: dir }) });
  });
