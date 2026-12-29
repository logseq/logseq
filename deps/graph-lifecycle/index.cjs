'use strict';

// Node-only lifecycle protocol shared by Electron, the CLI, and graph workers.
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const crypto = require('node:crypto');
const cp = require('node:child_process');
const http = require('node:http');
const { ownershipPath, acquireOwnership } = require('./ownership.cjs');
const { contextualError, sqliteOperation } = require('./diagnostics.cjs');
const PROTOCOL = 'sqlite-v1';
const ownership = new WeakMap();
const children = new Map();

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
// Spend the old 1s probe + 5s exit-wait budget on verifying the endpoint, outside the lease.
const HEALTH_PROBE_BUDGET = 6000;
// One readiness poll includes the bounded health request and a 50ms sleep.
const READY_POLL_MAX_ELAPSED = HEALTH_PROBE_BUDGET + 1000;
const READY_BUDGET = 30000;
const id = () => crypto.randomUUID();
function fail(message, code = 'server-stop-failed') {
  throw Object.assign(new Error(message), { code });
}
function readJSON(file) {
  try { return JSON.parse(fs.readFileSync(file, 'utf8')); }
  catch (error) { if (error.code === 'ENOENT') return null; throw error; }
}
// state.json is replaced atomically, so one that cannot be read or parsed was damaged from outside. Like other
// invalid lifecycle metadata it is refused with a coded error and left as it is, never rewritten.
function readState(file) {
  try { return readJSON(file); }
  catch (error) { throw Object.assign(new Error(`Invalid lifecycle state: ${error.message}`, { cause: error }), { code: 'server-stop-failed' }); }
}
function writeJSON(file, value) {
  const temporary = `${file}.${id()}.tmp`;
  try {
    fs.writeFileSync(temporary, JSON.stringify(value), { flag: 'wx' });
    fs.renameSync(temporary, file);
  } finally { fs.rmSync(temporary, { force: true }); }
}
function graphName(repo) {
  if (typeof repo !== 'string' || !repo) fail('repo is required', 'missing-repo');
  const name = repo.trim().replace(/^logseq_db_/, '').trim();
  if (!name) fail('repo is required', 'missing-repo');
  return name;
}
function encodeGraph(repo) {
  return encodeURIComponent(graphName(repo)).replace(/%20/g, ' ').replace(/~/g, '%7E').replace(/%/g, '~');
}
function canonicalGraphDirectory(name) {
  let decoded;
  try { decoded = decodeURIComponent(name.replace(/~/g, '%')); }
  catch (error) { if (error instanceof URIError) return null; throw error; }
  if (!decoded.trim() || decoded === 'Unlinked graphs' || decoded === 'backup'
      || decoded.startsWith('logseq_db_') || decoded.startsWith('logseq_local_')) return null;
  return encodeGraph(decoded) === name ? decoded : null;
}
function canonicalRoot(root) {
  if (typeof root !== 'string' || !root) fail('root-dir is required', 'missing-root-dir');
  return fs.realpathSync(root.startsWith('~/') ? path.join(os.homedir(), root.slice(2)) : root);
}
function resolveStorage(root, graphsDir) {
  fs.mkdirSync(root, { recursive: true });
  root = canonicalRoot(root);
  if (typeof graphsDir !== 'string' || !graphsDir) fail('graphs-dir is required', 'missing-graphs-dir');
  fs.mkdirSync(graphsDir, { recursive: true });
  graphsDir = canonicalRoot(graphsDir);
  const storeId = crypto.createHash('sha256').update(graphsDir).digest('hex');
  const lifecycleDir = path.join(path.dirname(graphsDir), '.graph-lifecycle', storeId);
  fs.mkdirSync(lifecycleDir, { recursive: true });
  return { root, graphsDir, lifecycleDir };
}
// `unsignalableIsGone` chooses how every liveness probe made for this context treats a PID this user cannot
// signal (see pidExists); the default is the strict one.
function context(storage, repo, unsignalableIsGone = false) {
  const { root, graphsDir, lifecycleDir } = storage;
  if (!root || !graphsDir || !lifecycleDir) fail('Canonical storage context is required');
  repo = graphName(repo);
  const dir = path.join(lifecycleDir, encodeGraph(repo));
  fs.mkdirSync(dir, { recursive: true });
  return { root, graphsDir, lifecycleDir, repo, dir, graphDir: path.join(graphsDir, encodeGraph(repo)),
    stateFile: path.join(dir, 'state.json'),
    pidExists: unsignalableIsGone ? pid => pidExists(pid, { unsignalableIsGone: true }) : pidExists };
}
// The liveness probe of a context; runtime objects built by other callers have none and are strict.
const existsFor = ctx => ctx.pidExists || pidExists;
function snapshot(storage, repo) {
  return readState(path.join(storage.lifecycleDir, encodeGraph(repo), 'state.json'));
}
function sameStorage(ctx, value) {
  return value && value.graphsDir && value.lifecycleDir
    && canonicalRoot(value.graphsDir) === ctx.graphsDir
    && canonicalRoot(value.lifecycleDir) === ctx.lifecycleDir;
}

// PID existence deliberately does not establish OS process-instance identity.
// EPERM means the PID belongs to a process this user cannot signal. Delete and stop treat that as an error,
// because they must not go on while a process they cannot stop may hold the graph. Startup cleanup, start,
// create and admit pass `unsignalableIsGone`: a worker is always signalable by the user who started it, so
// such a PID has been reused by someone else's process and the record is stale; whether a worker really
// holds the graph is decided by the ownership lock, which they all take or test next.
function pidExists(pid, { unsignalableIsGone = false } = {}) {
  if (!Number.isSafeInteger(pid) || pid <= 0) fail('Invalid PID');
  try { process.kill(pid, 0); return true; }
  catch (error) {
    if (error.code === 'ESRCH' || (unsignalableIsGone && error.code === 'EPERM')) return false;
    throw error;
  }
}
// A publication whose PID cannot be signalled may be a worker of this graph that was never registered. It is never
// taken for gone, whichever probe the caller uses for registered workers: it is probed through its port instead,
// and neither refused on its PID nor removed from server-list.
function publishedPidMayRun(pid) {
  try { return pidExists(pid); }
  catch (error) { if (error.code === 'EPERM') return true; throw error; }
}
function signalProcess(pid, signal) {
  if (pid === process.pid) fail('Cannot stop the calling process');
  if (!pidExists(pid)) return;
  try { process.kill(pid, signal); }
  catch (error) { if (error.code !== 'ESRCH') throw error; }
}

async function acquireLease(ctx, operation, checkWaiting) {
  const { DatabaseSync } = require('node:sqlite');
  const file = path.join(ctx.dir, 'lease.sqlite');
  const db = sqliteOperation(file, 'lease-open', () => new DatabaseSync(file));
  const deadline = Date.now() + 30000;
  let acquired = false;
  try {
    for (;;) {
      if (checkWaiting) checkWaiting();
      try { db.exec('BEGIN IMMEDIATE'); acquired = true; break; }
      catch (error) {
        if (error.errcode !== 5 || Date.now() >= deadline)
          throw contextualError(error, { phase: 'lease-begin', dbPath: file, operation });
        await sleep(25);
      }
    }
    const current = state(ctx);
    const owner = { id: id(), pid: process.pid, operation };
    current.owner = owner;
    writeJSON(ctx.stateFile, current);
    let released = false;
    return () => {
      if (released) return;
      released = true;
      try {
        // The action may have replaced the generation or advanced deletion state.
        const latest = readState(ctx.stateFile);
        if (latest?.owner?.id !== owner.id) fail('Lifecycle lease ownership changed');
        delete latest.owner;
        writeJSON(ctx.stateFile, latest);
      } finally {
        // This connection only holds an exclusion lock; state is persisted in JSON.
        // COMMIT would unnecessarily request an exclusive lock against schema readers.
        try { sqliteOperation(file, 'lease-release', () => db.exec('ROLLBACK')); } finally { db.close(); }
      }
    };
  } catch (error) {
    if (acquired) db.exec('ROLLBACK');
    db.close();
    throw error;
  }
}
async function withLease(ctx, operation, action, checkWaiting) {
  const release = await acquireLease(ctx, operation, checkWaiting);
  try { return await action(); } finally { release(); }
}
function state(ctx) {
  let value = readState(ctx.stateFile);
  if (value === null && !fs.existsSync(ctx.stateFile)) {
    value = { generation: id(), phase: fs.existsSync(ctx.graphDir) ? 'available' : 'absent', workers: [] };
    writeJSON(ctx.stateFile, value);
  }
  if (!value || !Array.isArray(value.workers) || typeof value.generation !== 'string' || typeof value.phase !== 'string'
      || value.workers.some(record => !record || typeof record !== 'object' || Array.isArray(record)))
    fail('Invalid lifecycle state');
  return value;
}
function requireAvailable(ctx, current, generation) {
  if (generation && generation !== current.generation) fail('Graph generation changed', 'graph-not-exists');
  if (current.phase !== 'available' || !fs.existsSync(ctx.graphDir)) fail('Graph is absent or stopped by deletion', 'graph-not-exists');
}
function ownershipAvailable(ctx) {
  let handle;
  try { handle = acquireOwnership(ctx); }
  catch (error) { if (error.code === 'repo-locked') return false; throw error; }
  handle.release();
  return true;
}
async function createGraph(storage, repo, exclusive = false) {
  const ctx = context(storage, repo, true);
  return withLease(ctx, 'create', async () => {
    const current = state(ctx);
    if (current.phase === 'available' && fs.existsSync(ctx.graphDir)) {
      if (exclusive) fail('Graph already exists', 'graph-already-exists');
      return current.generation;
    }
    if (current.deletion && !current.deletion.moved && fs.existsSync(ctx.graphDir))
      fail('Graph deletion must finish before recreation');
    await stopUnderLease(ctx, current, true);
    const handle = acquireOwnership(ctx);
    try {
      fs.mkdirSync(ctx.graphDir, { recursive: true });
      const next = { generation: id(), phase: 'available', workers: [], owner: current.owner };
      writeJSON(ctx.stateFile, next);
      return next.generation;
    } finally { handle.release(); }
  });
}
function runtimeFile(ctx, ticket) {
  if (!/^[\w-]+$/.test(ticket)) fail('Invalid admission ticket');
  return path.join(ctx.dir, `runtime-${ticket}.json`);
}
async function admit({ storage, repo, ticket, generation, owner }) {
  const ctx = context(storage, repo, true);
  if (!owner) fail('Worker owner is required');
  return withLease(ctx, 'admit', async () => {
    const current = state(ctx);
    requireAvailable(ctx, current, generation);
    await legacy.retireGraph(ctx, current);
    let record;
    if (ticket) {
      record = current.workers.find(worker => worker.ticket === ticket);
      if (!record || record.owner !== owner || record.pid !== process.pid)
        fail('Worker admission generation or process identity changed');
      validateRegistration(ctx, current, record);
    }
    const previous = ticket ? [] : (await discover(ctx, current)).targets;
    if (previous.some(target => pending(target, existsFor(ctx)))) fail('Graph ownership admission is pending', 'repo-locked');
    const handle = acquireOwnership(ctx);
    try {
      if (!record) {
        await cleanup(ctx, current, previous);
        record = runtimeRecord({ ...ctx, ticket: id(), generation: current.generation, pid: process.pid, owner,
          'ownership-protocol': PROTOCOL });
        current.workers = [record];
        writeJSON(ctx.stateFile, current);
      }
      const runtime = { ...ctx, ...record };
      writeJSON(runtimeFile(ctx, runtime.ticket), { ...record, phase: 'initializing' });
      ownership.set(runtime, handle);
      return runtime;
    } catch (error) { handle.release(); throw error; }
  }, ticket ? () => {
    const current = readState(ctx.stateFile);
    if (current?.generation !== generation || !current.workers.some(record => record.ticket === ticket && record.pid === process.pid))
      fail('Worker admission registration was revoked', 'server-start-failed');
  } : undefined);
}
function assertOwnership(runtime) {
  const handle = ownership.get(runtime);
  if (!handle) fail('Graph ownership handle is missing', 'repo-locked');
  handle.assert();
  const current = readState(runtime.stateFile);
  if (!current || current.generation !== runtime.generation || !registered(current, runtime))
    fail('Graph ownership admission changed', 'repo-locked');
}
function releaseOwnership(runtime) {
  const handle = ownership.get(runtime);
  if (!handle) fail('Graph ownership handle is missing', 'repo-locked');
  handle.release();
}
async function publish(runtime, port, exposeReady) {
  return withLease(runtime, 'publish', () => {
    checkAdmission(runtime);
    assertOwnership(runtime);
    writeJSON(runtimeFile(runtime, runtime.ticket), { ...runtimeRecord(runtime), port, phase: 'ready' });
    exposeReady();
  });
}
function runtimeRecord(runtime) {
  const { ticket, generation, pid, owner, root, graphsDir, lifecycleDir, repo } = runtime;
  return { ticket, generation, pid, owner, root, graphsDir, lifecycleDir, repo,
    'ownership-protocol': runtime['ownership-protocol'] };
}
function checkAdmission(runtime) {
  const current = readState(runtime.stateFile);
  if (!current) fail('Worker admission registration changed', 'server-start-failed');
  requireAvailable(runtime, current, runtime.generation);
  if (!registered(current, runtime)) fail('Worker admission registration changed', 'server-start-failed');
}
function pending(target, exists = pidExists) {
  return !target.phase && target.expires > Date.now() && exists(target.parent);
}
function registered(current, runtime) {
  return current.workers.some(record => Object.entries(runtimeRecord(runtime))
    .every(([key, value]) => record[key] === value));
}
function recordStop(runtime, error) {
  const file = runtimeFile(runtime, runtime.ticket);
  const previous = readJSON(file);
  writeJSON(file, { ...(previous || runtimeRecord(runtime)), phase: error ? 'close-error' : 'closed',
    error: error ? String(error.message || error) : null });
}
function abortAdmission(runtime, error) {
  const current = readState(runtime.stateFile);
  if (current && registered(current, runtime)) recordStop(runtime, error);
}
function entries(root) {
  let raw;
  try { raw = fs.readFileSync(path.join(root, 'server-list'), 'utf8'); }
  catch (error) {
    if (error.code === 'ENOENT') return [];
    throw Object.assign(new Error(`Unreadable server publication list: ${error.message}`, { cause: error }), { code: 'server-stop-failed' });
  }
  return raw.split('\n').filter(line => line.trim()).map(line => {
    const match = line.trim().match(/^(\d+)\s+(\d+)$/);
    if (!match) fail('Invalid server publication');
    return { pid: Number(match[1]), port: Number(match[2]) };
  });
}
function request(port, endpoint, method = 'GET', headers = {}, timeoutMs = 1000) {
  return new Promise((resolve, reject) => {
    const req = http.request({ hostname: '127.0.0.1', port, path: endpoint, method, headers }, res => {
      let body = '';
      res.setEncoding('utf8');
      res.on('data', chunk => { body += chunk; });
      res.on('end', () => { clearTimeout(timer); resolve({ status: res.statusCode, body }); });
      res.on('error', reject);
    });
    const timer = setTimeout(() => req.destroy(Error('Worker request timeout')), timeoutMs);
    req.on('error', error => { clearTimeout(timer); reject(error); });
    req.end();
  });
}
function validateRegistration(ctx, current, record) {
  if (!Number.isSafeInteger(record.pid) || record.pid <= 0 || !record.ticket || !record.owner
      || !record.root || record.generation !== current.generation || record.repo !== ctx.repo
      || record['ownership-protocol'] !== PROTOCOL
      || record.graphsDir !== ctx.graphsDir || record.lifecycleDir !== ctx.lifecycleDir)
    fail('Invalid worker registration');
}
// A registration is stale when its PID is gone, or when nothing holds the graph and no start is pending: the PID
// was then reused by an unrelated process, which is how a leftover record is handled everywhere else.
function staleRegistration(ctx, record, exists) {
  return !exists(record.pid) || (ownershipAvailable(ctx) && !pending(record, exists));
}
function readRuntime(ctx, record, exists = pidExists) {
  const file = runtimeFile(ctx, record.ticket);
  // A worker can create or remove its file mid-check (admission, publish,
  // close, cleanup); confirm an unusable read is stable before judging it.
  for (let attempt = 0; ; attempt++) {
    let runtime = null;
    let unusable = false;
    try { runtime = readJSON(file); }
    catch { unusable = true; }
    if (unusable || (runtime === null && fs.existsSync(file)) || (runtime !== null && (typeof runtime !== 'object' || Array.isArray(runtime)))) {
      // A worker that is gone, or whose registration is stale, cannot be writing its file, so what it left
      // unreadable is only stale.
      if (staleRegistration(ctx, record, exists)) return null;
      if (attempt < 3) continue;
      fail('Invalid worker runtime metadata');
    }
    if (runtime !== null && Object.entries(runtimeRecord(record)).some(([key, value]) => runtime[key] !== value))
      fail('Worker runtime identity differs from registration');
    return runtime;
  }
}
async function health(ctx, target, port, timeoutMs = 1000) {
  const response = await request(port, '/healthz', 'GET', {}, timeoutMs);
  const value = JSON.parse(response.body);
  if (![200, 503].includes(response.status) || value.pid !== target.pid || value.port !== port
      || !sameStorage(ctx, value.storage) || graphName(value.repo) !== ctx.repo
      || typeof value['root-dir'] !== 'string' || canonicalRoot(value['root-dir']) !== canonicalRoot(target.root)
      || typeof value.revision !== 'string' || !value.revision
      || value.host !== '127.0.0.1' || value.ticket !== target.ticket
      || value.generation !== target.generation || value['owner-source'] !== target.owner
      || target['ownership-protocol'] !== PROTOCOL || value['ownership-protocol'] !== PROTOCOL) fail('Worker endpoint identity mismatch');
  return value;
}
function ignorableDiscoveryError(error) {
  return error instanceof SyntaxError || ['ECONNREFUSED', 'ECONNRESET'].includes(error.code)
    || error.message === 'Worker request timeout';
}
// Routing observations live for one upgrade scan only. Shutdown still validates
// the current registration and endpoint under the graph's lease.
function publicationScan() {
  const exists = pid => pidExists(pid, { unsignalableIsGone: true });
  const roots = new Map();
  const probes = new Map();
  const grouped = new Map();
  const read = root => {
    if (!roots.has(root)) {
      const publications = entries(root);
      const byPid = new Map();
      for (const publication of publications) {
        if (!byPid.has(publication.pid)) byPid.set(publication.pid, []);
        byPid.get(publication.pid).push(publication);
      }
      roots.set(root, { publications, byPid });
    }
    return roots.get(root);
  };
  const probe = publication => {
    const key = `${publication.pid}:${publication.port}`;
    if (!probes.has(key)) probes.set(key, request(publication.port, '/healthz').then(response => JSON.parse(response.body)));
    return probes.get(key);
  };
  return {
    pidExists: exists,
    entries: root => read(root).publications,
    matching: (root, pid) => read(root).byPid.get(pid) || [],
    probe,
    async forGraph(root, repo) {
      if (!grouped.has(root)) grouped.set(root, (async () => {
        const groups = new Map();
        const results = await Promise.allSettled(read(root).publications.map(async candidate => {
          if (!publishedPidMayRun(candidate.pid)) return;
          let value;
          try { value = await probe(candidate); }
          catch (error) { if (!ignorableDiscoveryError(error)) throw error; }
          if (value?.repo) {
            const name = graphName(value.repo);
            if (!groups.has(name)) groups.set(name, []);
            groups.get(name).push({ candidate, value });
          }
        }));
        for (const result of results) if (result.status === 'rejected') throw result.reason;
        return groups;
      })());
      return (await grouped.get(root)).get(repo) || [];
    },
  };
}
async function discover(ctx, current, scan, registeredOnly = false) {
  const exists = scan ? scan.pidExists : existsFor(ctx);
  const targets = new Map();
  const goneDuplicates = [];
  for (const record of current.workers) {
    validateRegistration(ctx, current, record);
    const target = { ...record, ...readRuntime(ctx, record, exists) };
    if (targets.has(record.pid)) {
      // Two registrations of one PID cannot be told apart while a worker runs under it; stale ones are only stale.
      if (!staleRegistration(ctx, record, exists) || !staleRegistration(ctx, targets.get(record.pid), exists))
        fail('Duplicate worker registration');
      goneDuplicates.push(target);
    } else targets.set(record.pid, target);
  }
  const attach = (target, candidate) => {
    if (target.port && target.port !== candidate.port) fail('Worker publication identity mismatch');
    target.port = candidate.port;
  };
  const checkUnregistered = value => {
    if (value?.repo && graphName(value.repo) === ctx.repo
        && (value.storage ? sameStorage(ctx, value.storage)
          : (!value['root-dir'] || canonicalRoot(value['root-dir']) === ctx.root)))
      fail('Published graph worker is unregistered');
  };
  const probes = [];
  for (const root of new Set([ctx.root, ...current.workers.map(record => record.root)])) {
    if (scan) {
      for (const target of targets.values()) {
        if (exists(target.pid)) for (const candidate of scan.matching(root, target.pid)) attach(target, candidate);
      }
      if (!registeredOnly) probes.push(async () => {
        for (const { candidate, value } of await scan.forGraph(root, ctx.repo))
          if (publishedPidMayRun(candidate.pid) && !targets.has(candidate.pid)) checkUnregistered(value);
      });
    } else {
      for (const candidate of entries(root)) {
        const target = targets.get(candidate.pid);
        if (!(target ? exists(candidate.pid) : publishedPidMayRun(candidate.pid))) continue;
        if (target) attach(target, candidate);
        else probes.push(async () => {
          let value;
          try { value = JSON.parse((await request(candidate.port, '/healthz')).body); }
          catch (error) { if (!ignorableDiscoveryError(error)) throw error; }
          checkUnregistered(value);
        });
      }
    }
  }
  const results = await Promise.allSettled(probes.map(probe => probe()));
  for (const result of results) if (result.status === 'rejected') throw result.reason;
  return { targets: [...targets.values(), ...goneDuplicates] };
}
// The lock is created with writeFileSync, so a crash or a full disk can leave it empty or truncated,
// and a lock without a holder PID has no live owner to wait for.
// Returns null when the lock is gone, otherwise its raw text and its holder (null when unusable, which
// includes a lock that cannot be read at all, such as one without permissions or a directory).
function readServerListLock(lockFile) {
  let raw;
  try { raw = fs.readFileSync(lockFile, 'utf8'); }
  catch (error) {
    if (error.code === 'ENOENT') return null;
    return { raw: '', holder: null };
  }
  try {
    const holder = JSON.parse(raw);
    if (holder && Number.isSafeInteger(holder.pid) && holder.pid > 0) return { raw, holder };
  } catch (error) { if (!(error instanceof SyntaxError)) throw error; }
  return { raw, holder: null };
}
// A live writer's lock is briefly empty between creating the file and writing the holder, so an
// unusable lock only counts as stale once it has stayed unusable for this long (milliseconds).
const UNUSABLE_LOCK_GRACE = 500;
// The lock only guards server-list rewrites and its holders are this user's lifecycle processes, so a
// holder PID this user cannot signal has been reused and the lock is stale.
function serverListLockIsStale(lockFile, lock) {
  if (lock.holder) return !pidExists(lock.holder.pid, { unsignalableIsGone: true });
  try { return Date.now() - fs.statSync(lockFile).mtimeMs >= UNUSABLE_LOCK_GRACE; }
  catch (error) { if (error.code === 'ENOENT') return false; throw error; }
}
// Staleness is a property of one lock file, not of its text: between judging a lock and removing it, another
// reclaimer can delete it and a writer can create a new one (still empty until its holder is written), and
// removing by path would take that live lock. So the lock is first renamed to a name only this call knows,
// which fixes the instance, and judged again there. A live lock caught by mistake is put back.
function reclaimServerListLock(lockFile) {
  const claim = `${lockFile}.${id()}.reclaim`;
  try { fs.renameSync(lockFile, claim); }
  catch { return; } // another reclaimer took it, or it cannot be moved now; the caller retries
  try {
    const claimed = readServerListLock(claim);
    if (claimed && !serverListLockIsStale(claim, claimed)) {
      try { fs.linkSync(claim, lockFile); }
      catch { /* taken again meanwhile */ }
    }
  } finally { fs.rmSync(claim, { force: true, recursive: true }); }
}
async function removeEntries(root, removed) {
  const lockFile = path.join(root, 'server-list.lock');
  const owner = { pid: process.pid, 'lock-id': id() };
  const deadline = Date.now() + 2000;
  for (;;) {
    try { fs.writeFileSync(lockFile, JSON.stringify(owner), { flag: 'wx' }); break; }
    catch (error) {
      if (error.code !== 'EEXIST') throw error;
      const previous = readServerListLock(lockFile);
      if (previous && serverListLockIsStale(lockFile, previous)) reclaimServerListLock(lockFile);
      if (Date.now() >= deadline) fail('Timed out acquiring server-list lock');
      await sleep(25);
    }
  }
  try {
    const retained = entries(root).filter(entry => !removed.some(target => target.pid === entry.pid && target.port === entry.port));
    const file = path.join(root, 'server-list');
    const temporary = `${file}.${id()}.tmp`;
    try {
      fs.writeFileSync(temporary, retained.map(entry => `${entry.pid} ${entry.port}\n`).join(''));
      fs.renameSync(temporary, file);
    } finally { fs.rmSync(temporary, { force: true }); }
  } finally {
    if (readServerListLock(lockFile)?.holder?.['lock-id'] !== owner['lock-id']) fail('Server-list lock ownership changed');
    fs.unlinkSync(lockFile);
  }
}
async function waitExit(pid, milliseconds) {
  const deadline = Date.now() + milliseconds;
  do {
    if (!pidExists(pid)) return true;
    await sleep(50);
  } while (Date.now() < deadline);
  return !pidExists(pid);
}
async function terminate(ctx, target, deleting, verified = false) {
  const exists = existsFor(ctx);
  if (!exists(target.pid)) return;
  if (ownershipAvailable(ctx)) {
    // Free ownership fences abandoned tickets, but a verified endpoint still has
    // to exit before management can complete a stop or filesystem mutation.
    if (target.port) {
      let responsive = false;
      try { await health(ctx, target, target.port); responsive = true; }
      catch (error) {
        if (!['ECONNREFUSED', 'ECONNRESET'].includes(error.code) && error.message !== 'Worker request timeout') throw error;
      }
      if (responsive) {
        await shutdownAndWait(ctx, target, deleting, true);
        return;
      }
    }
    const waiting = pending(target, exists);
    if (waiting) {
      const latest = state(ctx);
      latest.workers = latest.workers.filter(record => record.ticket !== target.ticket);
      writeJSON(ctx.stateFile, latest);
    }
    const child = children.get(target.ticket);
    if (child && child.pid === target.pid) {
      signalProcess(target.pid, 'SIGTERM');
      if (!await waitExit(target.pid, 1000)) signalProcess(target.pid, 'SIGKILL');
      if (!await waitExit(target.pid, 2000)) fail('Startup worker did not exit');
    } else if (waiting && !await waitExit(target.pid, 5000)) {
      fail('Revoked startup worker did not exit', 'server-stop-timeout');
    }
    return;
  }
  if (target.pid === process.pid) fail('Cannot stop the calling process');
  if (verified) return shutdownAndWait(ctx, target, deleting, true);
  let responsive = false;
  if (target.port) {
    try { await health(ctx, target, target.port); responsive = true; }
    catch (error) {
      if (!['ECONNREFUSED', 'ECONNRESET'].includes(error.code) && error.message !== 'Worker request timeout') throw error;
    }
  }
  await shutdownAndWait(ctx, target, deleting, responsive);
}
async function shutdownAndWait(ctx, target, deleting, responsive) {
  if (target.pid === process.pid) fail('Cannot stop the calling process');
  if (!existsFor(ctx)(target.pid)) return;
  if (responsive) {
    try {
      const response = await request(target.port, '/v1/shutdown', 'POST',
        deleting ? { 'x-logseq-graph-deleting': 'true' } : {});
      if (response.status !== 200) fail('Worker rejected shutdown');
    } catch (error) {
      if (!['ECONNREFUSED', 'ECONNRESET'].includes(error.code) && error.message !== 'Worker request timeout') throw error;
    }
  }
  for (const [stage, milliseconds] of [['graceful', 5000], ['SIGTERM', 1000], ['SIGKILL', 2000]]) {
    if (stage !== 'graceful') signalProcess(target.pid, stage);
    process.stderr.write(`[graph-lifecycle] ${JSON.stringify({ event: 'worker-termination',
      repo: ctx.repo, graphsDir: ctx.graphsDir, generation: target.generation,
      ticket: target.ticket, pid: target.pid, stage })}\n`);
    if (await waitExit(target.pid, milliseconds)) return;
  }
  fail(`Timed out stopping worker ${target.pid}`, 'server-stop-timeout');
}

const legacy = require('./legacy-retirement.cjs')({ fail, readJSON, writeJSON, graphName, canonicalRoot,
  sameStorage, pidExists, publishedPidMayRun, entries, request, shutdownAndWait, removeEntries, runtimeFile, state });

async function probeUpgradeTarget(ctx, target, operationDeadline) {
  const exists = existsFor(ctx);
  const deadline = Math.min(operationDeadline, Date.now() + HEALTH_PROBE_BUDGET);
  for (;;) {
    if (!exists(target.pid)) return { target };
    try {
      return { target, value: await health(ctx, target, target.port, Math.max(1, deadline - Date.now())) };
    } catch (error) {
      if (!ignorableDiscoveryError(error) || Date.now() >= deadline) {
        return { target, error: contextualError(error, {
          phase: 'upgrade-health', repo: ctx.repo, pid: target.pid, port: target.port,
        }) };
      }
      // Connection resets during teardown can recover or end in process exit.
      // No lifecycle lease is held while waiting or making HTTP requests.
      await sleep(50);
    }
  }
}

function sameTarget(first, second) {
  return second && first.port === second.port && Object.entries(runtimeRecord(first))
    .every(([key, value]) => second[key] === value);
}

async function upgradeGraph(ctx, revision, initialScan, registeredOnly) {
  const retired = [];
  const deadline = Date.now() + 30000;
  const checkDeadline = () => {
    if (Date.now() >= deadline) fail('Worker upgrade verification deadline exceeded', 'server-start-failed');
  };
  let waitingTicket;
  let publicationDeadline;
  let generation;
  let scan = initialScan;
  // stopOutdatedWorkers makes the context lenient: startup cleanup takes an unsignalable PID for a reused one.
  const exists = existsFor(ctx);
  for (;;) {
    checkDeadline();
    const observed = await withLease(ctx, 'upgrade', async () => {
      checkDeadline();
      const current = state(ctx);
      if (generation !== undefined && current.generation !== generation)
        fail('Graph generation changed during upgrade', 'graph-not-exists');
      generation = current.generation;
      retired.push(...await legacy.retireGraph(ctx, current, scan));
      const { targets } = await discover(ctx, current, scan, registeredOnly);
      const available = ownershipAvailable(ctx);
      const live = [];
      for (const target of targets) {
        // Free ownership fences expired/abandoned admissions. Preserve the
        // existing unverified termination rules; never signal a recycled PID
        // merely because an earlier endpoint probe succeeded.
        if (available && !pending(target, exists)) {
          await terminate(ctx, target, false);
          await cleanup(ctx, current, [target]);
          // A gone worker's publication has no port on the target, so cleanup left it in server-list, where
          // the strict probes of later start and stop calls would meet its unsignalable PID again. Discovery
          // looked for it in every root of this graph, so it is removed from every one of them.
          if (!exists(target.pid)) {
            for (const root of new Set([ctx.root, ...current.workers.map(record => record.root)])) {
              const published = scan.matching(root, target.pid);
              if (published.length) await removeEntries(root, published);
            }
          }
          current.workers = current.workers.filter(record => record.ticket !== target.ticket);
          writeJSON(ctx.stateFile, current);
          retired.push(target);
        } else live.push(target);
      }
      return live;
    }, checkDeadline);
    if (!observed.length) return retired;
    const unpublished = observed.find(target => exists(target.pid) && !target.port);
    if (unpublished) {
      if (waitingTicket !== unpublished.ticket) {
        waitingTicket = unpublished.ticket;
        publicationDeadline = Math.min(deadline, Date.now() + HEALTH_PROBE_BUDGET);
      }
      if (Date.now() >= publicationDeadline)
        fail('Worker endpoint is not published; retry after initialization', 'server-start-failed');
      // A concurrent ensure may just have admitted the successor. Let it publish
      // under the same lease before taking a fresh registration snapshot.
      await sleep(50);
      scan = publicationScan();
      continue;
    }
    const probes = await Promise.all(observed.map(target => probeUpgradeTarget(ctx, target, deadline)));
    const applied = await withLease(ctx, 'upgrade', async () => {
      checkDeadline();
      const current = state(ctx);
      if (current.generation !== generation)
        fail('Graph generation changed during upgrade', 'graph-not-exists');
      // Never act on the pre-wait registration/publication snapshot. Re-read both
      // under exclusion and bind the health revision to that exact worker identity.
      const { targets } = await discover(ctx, current, publicationScan(), true);
      const latest = probes.map(probe => targets.find(target => sameTarget(probe.target, target)));
      if (latest.some(target => !target)) return false;
      const available = ownershipAvailable(ctx);
      for (let index = 0; index < probes.length; index++) {
        const target = latest[index];
        const { value, error } = probes[index];
        if (exists(target.pid)) {
          if (available && !pending(target, exists)) {
            await terminate(ctx, target, false);
          } else {
            if (error) throw error;
            // An exited worker can have been replaced between the PID and HTTP
            // observations; let the next scan verify the new state instead.
            if (!value) return false;
            if (value.revision === revision) continue;
            await terminate(ctx, target, false, true);
          }
        }
        await cleanup(ctx, current, [target]);
        current.workers = current.workers.filter(record => record.ticket !== target.ticket);
        writeJSON(ctx.stateFile, current);
        retired.push(target);
      }
      return true;
    }, checkDeadline);
    if (applied) return retired;
    scan = publicationScan();
  }
}

async function stopOutdatedWorkers(storage, revision, repo) {
  if (typeof revision !== 'string' || !revision) fail('Build revision is required');
  const names = repo === undefined
    ? fs.readdirSync(storage.graphsDir, { withFileTypes: true }).filter(entry => entry.isDirectory())
      .map(entry => canonicalGraphDirectory(entry.name)).filter(name => name !== null)
    : [repo];
  const scan = publicationScan();
  const results = await Promise.allSettled(names.map(name =>
    upgradeGraph(context(storage, name, true), revision, scan, repo !== undefined)));
  const errors = results.filter(result => result.status === 'rejected').map(result => result.reason);
  if (errors.length) throw new AggregateError(errors, `Outdated worker cleanup failed: ${errors.map(error => error.message).join('; ')}`);
  return results.flatMap(result => result.value);
}
async function cleanup(ctx, current, targets) {
  for (const root of new Set([ctx.root, ...targets.map(target => target.root)]))
    await removeEntries(root, targets);
  for (const target of targets) {
    let record = null;
    try { record = readJSON(runtimeFile(ctx, target.ticket)); }
    catch { /* a runtime file the worker left unreadable has no close error to report */ }
    if (record?.error && !current.acknowledgedErrors?.includes(target.ticket)) {
      current.acknowledgedErrors = [...(current.acknowledgedErrors || []), target.ticket];
      writeJSON(ctx.stateFile, current);
      fail(`Worker close failed: ${record.error}`);
    }
  }
  for (const target of targets) fs.rmSync(runtimeFile(ctx, target.ticket), { force: true });
}
async function stopUnderLease(ctx, current, deleting, owner) {
  const retired = await legacy.retireGraph(ctx, current);
  const { targets } = await discover(ctx, current);
  const available = ownershipAvailable(ctx);
  if (!deleting) {
    for (const target of targets) {
      if (!existsFor(ctx)(target.pid) || (available && !pending(target, existsFor(ctx)))) continue;
      const source = target.owner;
      if (source !== owner && !(owner === 'cli' && source === 'unknown'))
        fail('Server is owned by another process', 'server-owned-by-other');
    }
  }
  for (const target of targets) await terminate(ctx, target, deleting);
  const probe = acquireOwnership(ctx);
  probe.release();
  await cleanup(ctx, current, targets);
  current.workers = [];
  writeJSON(ctx.stateFile, current);
  return retired.length > 0 || targets.length > 0;
}
async function stopGraph(storage, repo, owner) {
  const ctx = context(storage, repo);
  return withLease(ctx, 'stop', async () => {
    const current = state(ctx);
    const stopped = await stopUnderLease(ctx, current, false, owner);
    if (!stopped) fail('Server is not running', 'server-not-found');
    return { repo };
  });
}
function directoryIdentity(directory) {
  try {
    const info = fs.statSync(directory);
    return { dev: info.dev, ino: info.ino };
  } catch (error) { if (error.code === 'ENOENT') return null; throw error; }
}
function sameDirectory(a, b) {
  return a && b && a.dev === b.dev && a.ino === b.ino;
}
async function deleteGraph(storage, repo, commit, generation) {
  const ctx = context(storage, repo);
  const observed = snapshot(storage, repo);
  return withLease(ctx, 'delete', async () => {
    const current = state(ctx);
    if ((generation && generation !== current.generation) ||
        (observed && observed.generation !== current.generation))
      fail('Graph generation changed', 'graph-not-exists');
    if (observed?.deletion && observed.deletion.id !== current.deletion?.id)
      fail('Graph deletion operation changed', 'graph-not-exists');
    if (current.phase === 'deleted') return { existed: false, destination: null };
    if (!current.deletion) current.deletion = { id: id(), generation: current.generation, moved: false };
    const operation = current.deletion;
    if (operation.generation !== current.generation) fail('Graph deletion generation changed', 'graph-not-exists');
    current.phase = 'deleting';
    writeJSON(ctx.stateFile, current);
    let mutationOwnership;
    try {
      await stopUnderLease(ctx, current, true);
      mutationOwnership = acquireOwnership(ctx);
      // The persisted move intent closes the crash window between rename and state publication.
      if (operation.destination && !operation.moved) {
        const source = directoryIdentity(ctx.graphDir);
        const destination = directoryIdentity(operation.destination);
        if (!source && sameDirectory(operation.source, destination)) operation.moved = true;
        else if (!sameDirectory(operation.source, source) || destination)
          fail('Graph directory identity changed', 'graph-not-exists');
      }
      if (operation.moved) {
        if (fs.existsSync(ctx.graphDir) || !sameDirectory(operation.source, directoryIdentity(operation.destination)))
          fail('Graph directory identity changed', 'graph-not-exists');
      } else {
        const source = directoryIdentity(ctx.graphDir);
        operation.existed = !!source;
        if (source) {
          if (!operation.destination) {
            const parent = path.join(ctx.graphsDir, 'Unlinked graphs');
            fs.mkdirSync(parent, { recursive: true });
            const name = encodeGraph(repo);
            let destination = path.join(parent, name);
            for (let suffix = 1; fs.existsSync(destination); suffix++) destination = path.join(parent, `${name}-${suffix}`);
            Object.assign(operation, { source, destination });
            writeJSON(ctx.stateFile, current);
          }
          fs.renameSync(ctx.graphDir, operation.destination);
          operation.moved = true;
        }
      }
      writeJSON(ctx.stateFile, current);
      if (operation.existed && commit) {
        const result = await commit();
        if (!result.ok) fail(result.error);
      }
      current.phase = 'deleted';
      delete current.error;
      writeJSON(ctx.stateFile, current);
      return { existed: operation.existed, destination: operation.destination || null };
    } catch (error) {
      current.phase = 'deletion-failed';
      current.error = String(error.message || error);
      writeJSON(ctx.stateFile, current);
      throw error;
    } finally { if (mutationOwnership) mutationOwnership.release(); }
  });
}
async function cancelStartup(ctx, record) {
  return withLease(ctx, 'cancel-start', async () => {
    const current = state(ctx);
    if (current.generation !== record.generation || !registered(current, record)) {
      if (pidExists(record.pid)) fail('Startup registration changed while its worker remains alive');
      return;
    }
    const { targets } = await discover(ctx, current);
    const target = targets.find(candidate => candidate.ticket === record.ticket);
    await terminate(ctx, target, false);
    await cleanup(ctx, current, [target]);
    current.workers = current.workers.filter(candidate => candidate.ticket !== record.ticket);
    writeJSON(ctx.stateFile, current);
  });
}
async function startGraph({ storage, repo, script, owner = 'cli', createEmpty = false, generation, extraArgs = [], revision }) {
  const ctx = context(storage, repo, true);
  // Capture the instance before queuing for exclusion, not after a delete/recreate.
  const observed = snapshot(storage, repo)?.generation;
  let created;
  const startOrJoin = (previous, outdated) =>
    withLease(ctx, 'start', async () => {
      const current = state(ctx);
      requireAvailable(ctx, current, previous?.generation || generation || observed);
      await legacy.retireGraph(ctx, current);
      const { targets } = await discover(ctx, current);
      const available = ownershipAvailable(ctx);
      const live = targets.filter(target => existsFor(ctx)(target.pid) && (!available || pending(target, existsFor(ctx))));
      if (!available && !live.length) fail('Graph ownership is locked without a registered worker', 'repo-locked');
      if (live.length > 1) fail('Multiple live graph workers', 'server-start-failed');
      const existing = live[0];
      if (existing && (!outdated || !sameTarget(outdated, existing))) return existing;
      if (previous && !existing) fail('Worker stopped before becoming ready', 'server-start-failed');
      // Retire only the verified worker and register its successor under the same lease.
      for (const target of targets) await terminate(ctx, target, false, target === existing);
      await cleanup(ctx, current, targets);
      const ticket = id();
      const args = [script, '--repo', `logseq_db_${ctx.repo}`, '--root-dir', ctx.root, '--graphs-dir', ctx.graphsDir, '--lifecycle-dir', ctx.lifecycleDir, '--owner-source', owner,
        '--admission-ticket', ticket, '--graph-generation', current.generation];
      if (createEmpty) args.push('--create-empty-db');
      args.push(...extraArgs);
      const env = { ...process.env, ELECTRON_RUN_AS_NODE: '1' };
      // Use process.env for case-insensitive lookup on Windows.
      if (process.env.NODE_USE_SYSTEM_CA === undefined) env.NODE_USE_SYSTEM_CA = '1';
      if (owner === 'electron' && !extraArgs.includes('--embedding-endpoint')) delete env.LOGSEQ_EMBEDDINGS_URL;
      const child = cp.spawn(process.execPath, args, { detached: owner !== 'electron',
        stdio: 'ignore', env });
      child.on('error', () => {}); // Readiness or the missing PID reports spawn failure.
      const pid = child.pid;
      if (!pid || !pidExists(pid)) fail('Worker failed to spawn', 'server-start-failed');
      child.unref();
      children.set(ticket, child);
      child.once('exit', () => children.delete(ticket));
      const spawned = { ...runtimeRecord({ ...ctx, ticket, generation: current.generation, pid, owner, 'ownership-protocol': PROTOCOL }), parent: process.pid, expires: Date.now() + 30000 };
      current.workers = [spawned];
      try { writeJSON(ctx.stateFile, current); }
      catch (error) {
        // An unregistered child must exit before the parent releases admission exclusion.
        signalProcess(pid, 'SIGKILL');
        if (!await waitExit(pid, 2000)) fail('Unregistered worker did not exit');
        throw error;
      }
      created = spawned;
      return spawned;
    });
  try {
    let record = await startOrJoin();
    // The wall clock jumps across system sleep, so budget only the time each poll observed.
    let budget = READY_BUDGET;
    let last = Date.now();
    for (;;) {
      const ticket = record.ticket;
      const current = readJSON(ctx.stateFile);
      requireAvailable(ctx, current, record.generation);
      const stillRegistered = registered(current, record);
      if (!stillRegistered || !pidExists(record.pid)) {
        if (created || !revision)
          fail(stillRegistered ? 'Worker exited before becoming ready' : 'Worker admission registration changed', 'server-start-failed');
        // An upgrade may have replaced the worker while this caller was polling it.
        // Rejoin under the lease so an explicit stop cannot cause a new spawn.
        record = await startOrJoin(record);
      } else {
        const runtime = readRuntime(ctx, record);
        const port = runtime?.port || record.port;
        if (port) {
          let value;
          try {
            value = await health(ctx, record, port, Math.max(1, Math.min(budget, HEALTH_PROBE_BUDGET)));
          } catch (error) {
            if (!ignorableDiscoveryError(error)) throw error;
            if (budget <= 0) throw contextualError(error, { phase: 'startup-health', repo: ctx.repo, pid: record.pid, port });
          }
          if (value?.status === 'ready') {
            if (created || !revision || value.revision === revision) return { ...value, generation: record.generation };
            record = await startOrJoin(record, { ...record, port });
          }
        }
      }
      if (record.ticket !== ticket) {
        budget = READY_BUDGET;
        last = Date.now();
        continue;
      }
      if (budget <= 0) fail('Worker failed to become ready', 'server-start-failed');
      await sleep(50);
      const now = Date.now();
      budget -= Math.min(Math.max(now - last, 0), READY_POLL_MAX_ELAPSED);
      last = now;
    }
  } catch (error) {
    if (created) {
      try { await cancelStartup(ctx, created); }
      catch (cleanupError) {
        throw Object.assign(new AggregateError([error, cleanupError],
          `${error.message}; startup cleanup failed: ${cleanupError.message}`), { code: 'server-start-failed' });
      }
    }
    throw error;
  }
}

function observe(storage, repo, generation, onChange) {
  const ctx = context(storage, repo);
  let closed = false;
  let previous;
  const inspect = () => {
    if (closed) return;
    let current;
    try { current = readState(ctx.stateFile); }
    catch (error) {
      // A damaged state.json is no reason to stop watching or to throw out of a timer.
      const key = `unreadable: ${error.message}`;
      if (key !== previous) { previous = key; onChange({ phase: 'observation-failed', error: error.message }); }
      return;
    }
    if (!current || current.generation !== generation || current.phase !== 'available') {
      const key = JSON.stringify([current?.generation, current?.phase]);
      if (key !== previous) { previous = key; onChange(current); }
      if (current?.phase !== 'deleting') close();
    }
  };
  const watcher = fs.watch(ctx.dir, (_, file) => { if (file === 'state.json') inspect(); });
  const timer = setInterval(inspect, 250);
  watcher.on('error', error => onChange({ phase: 'observation-failed', error: error.message }));
  const close = () => { closed = true; watcher.close(); clearInterval(timer); };
  inspect();
  return close;
}

module.exports = { ownershipPath, acquireOwnership, assertOwnership, releaseOwnership, resolveStorage, context, snapshot, pidExists, withLease, createGraph, admit, publish,
  checkAdmission, recordStop, abortAdmission, startGraph, stopGraph, deleteGraph, observe, stopOutdatedWorkers };
