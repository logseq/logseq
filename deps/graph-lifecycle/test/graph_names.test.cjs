const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const sample = require('../../test-support/sample.cjs');
const lifecycle = require('../index.cjs');

async function seedClosedPlainGraph(storage, repo) {
  await lifecycle.createGraph(storage, repo);
  const runtime = await lifecycle.admit({ storage, repo, owner: 'cli' });
  try {
    fs.writeFileSync(path.join(runtime.graphDir, 'db.sqlite'), 'original');
    await lifecycle.publish(runtime, 1, () => {
      fs.appendFileSync(path.join(runtime.root, 'server-list'), `${process.pid} 1\n`);
    });
    lifecycle.recordStop(runtime);
  } finally {
    lifecycle.releaseOwnership(runtime);
  }
  return runtime;
}

test('graph creation shares trimmed identities without changing the storage root', async () => {
  const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'graph-name-trim-'));
  try {
    const name = sample('space name/child');
    const root = path.join(temporary, ` ${sample('storage root')} `);
    fs.mkdirSync(root);
    const storage = lifecycle.resolveStorage(root, path.join(root, 'graphs'));
    const first = await lifecycle.createGraph(storage, `  logseq_db_ ${name}  `);
    const second = await lifecycle.createGraph(storage, name);
    assert.equal(first, second);
    assert.deepEqual(fs.readdirSync(storage.graphsDir), [encodeURIComponent(name).replaceAll('%', '~').replaceAll('~20', ' ')]);
    assert.equal(lifecycle.snapshot(storage, ` logseq_db_${name} `).generation, first);
  } finally {
    fs.rmSync(temporary, { recursive: true, force: true });
  }
});

test('delete removes a prefixed asset sibling and a later delete still does', async () => {
  const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'graph-asset-dir-'));
  try {
    const storage = lifecycle.resolveStorage(temporary, path.join(temporary, sample('graphs')));
    await lifecycle.createGraph(storage, 'logseq_db_docs-master1');
    const stray = path.join(storage.graphsDir, 'logseq_db_docs-master1');
    fs.mkdirSync(path.join(stray, 'assets'), { recursive: true });
    fs.writeFileSync(path.join(stray, 'assets', sample('a.png')), 'x');
    await lifecycle.deleteGraph(storage, 'logseq_db_docs-master1');
    assert.equal(fs.existsSync(path.join(storage.graphsDir, 'docs-master1')), false);
    assert.equal(fs.existsSync(stray), false);
    fs.mkdirSync(path.join(stray, 'assets'), { recursive: true });
    fs.writeFileSync(path.join(stray, 'assets', sample('a.png')), 'x');
    const again = await lifecycle.deleteGraph(storage, 'docs-master1');
    assert.equal(again.existed, false);
    assert.equal(again.destination, null);
    assert.equal(fs.existsSync(stray), false);
  } finally {
    fs.rmSync(temporary, { recursive: true, force: true });
  }
});

test('delete keeps a prefixed directory that still holds a database', async () => {
  const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'graph-asset-db-'));
  try {
    const storage = lifecycle.resolveStorage(temporary, path.join(temporary, sample('graphs')));
    await lifecycle.createGraph(storage, 'logseq_db_docs-master1');
    const stray = path.join(storage.graphsDir, 'logseq_db_docs-master1');
    fs.mkdirSync(path.join(stray, 'assets'), { recursive: true });
    fs.writeFileSync(path.join(stray, 'db.sqlite'), 'db');
    await lifecycle.deleteGraph(storage, 'docs-master1');
    assert.equal(fs.existsSync(path.join(stray, 'db.sqlite')), true);
    assert.equal(fs.existsSync(path.join(storage.graphsDir, 'docs-master1')), false);
  } finally {
    fs.rmSync(temporary, { recursive: true, force: true });
  }
});

test('graph creation rejects names that become empty after trimming', async () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'graph-name-empty-'));
  try {
    const storage = lifecycle.resolveStorage(root, path.join(root, 'graphs'));
    for (const repo of ['   ', ' logseq_db_ ']) {
      await assert.rejects(lifecycle.createGraph(storage, repo), { code: 'missing-repo' });
    }
    assert.deepEqual(fs.readdirSync(storage.graphsDir), []);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('stopGraph preserves verified plain graph ownership before cleanup', async t => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'graph-plain-clean-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const storage = lifecycle.resolveStorage(root, path.join(root, 'graphs'));
  const repo = 'Demo A';
  const { graphDir } = await seedClosedPlainGraph(storage, repo);
  await lifecycle.stopGraph(storage, repo, 'cli');
  assert.equal(fs.readFileSync(path.join(graphDir, '.logseq-utf8-key'), 'utf8'), repo);
  assert.deepEqual(lifecycle.snapshot(storage, repo).workers, []);
});

test('admission refuses a replaced database with restored modification times', async t => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'graph-plain-replaced-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const storage = lifecycle.resolveStorage(root, path.join(root, 'graphs'));
  const repo = 'Demo A';
  const { graphDir } = await seedClosedPlainGraph(storage, repo);
  const db = path.join(graphDir, 'db.sqlite');
  const original = fs.statSync(db);
  await new Promise(resolve => setTimeout(resolve, 20));
  fs.writeFileSync(db, 'replacement');
  fs.utimesSync(db, original.atime, Math.floor(original.mtimeMs) / 1000);
  await assert.rejects(lifecycle.admit({ storage, repo, owner: 'cli' }), /Ambiguous graph storage/);
  assert.equal(fs.existsSync(path.join(graphDir, '.logseq-utf8-key')), false);
  assert.equal(fs.readFileSync(db, 'utf8'), 'replacement');
});
