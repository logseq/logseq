const { execFile, spawn } = require('node:child_process');
const { constants, accessSync, closeSync, mkdirSync, mkdtempSync,
  openSync, readFileSync, readdirSync, realpathSync, rmSync, writeFileSync } = require('node:fs');
const { createConnection } = require('node:net');
const { join, resolve } = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');
const { promisify } = require('node:util');

const runFile = promisify(execFile);


function base64Url(value) {
  return Buffer.from(JSON.stringify(value)).toString('base64')
    .replace(/=/g, '').replace(/\+/g, '-').replace(/\//g, '_');
}

function testAuthJson() {
  const now = Math.floor(Date.now() / 1000);
  const token = base64Url({ alg: 'RS256', typ: 'JWT', kid: 'e2e' }) + '.' + base64Url({
    sub: '302246b1-72ed-4d45-b531-e5f2e119dd75',
    'cognito:username': 'e2etest',
    email: 'e2etest@example.com',
    iss: 'https://cognito-idp.us-east-2.amazonaws.com/us-east-2_kAqZcxIeM',
    aud: '1qi1uijg8b6ra70nejvbptis0q',
    token_use: 'id', iat: now, exp: now + 86400 * 30,
  }) + '.ZmFrZXNpZw';
  return JSON.stringify({
    'id-token': token,
    'access-token': token,
    'refresh-token': 'e2e-local-refresh-token',
  });
}

function request({ socketPath }, op, fields) {
  return new Promise((resolve, reject) => {
    const socket = createConnection(socketPath);
    let reply = '';
    socket.setEncoding('utf8');
    socket.setTimeout(12_000, () => {
      const error = new Error(`Native ${op} socket timeout`);
      error.code = 'ETIMEDOUT';
      socket.destroy(error);
    });
    socket.once('connect', () => socket.write(JSON.stringify({ v: 1, op, ...fields }) + '\n'));
    socket.on('data', chunk => { reply += chunk; });
    socket.once('error', reject);
    socket.once('end', () => {
      try {
        if (!reply) throw new Error(`Native ${op}: host closed the socket without a response`);
        const response = JSON.parse(reply);
        if (response.v !== 1 || response.ok !== true) {
          const selector = op === 'click' && fields?.target ? ` by ${Object.keys(fields.target).join(', ')}` : '';
          const error = new Error(`Native ${op}${selector}: ${JSON.stringify(response.error ?? response)}`);
          error.code = response.error?.code;
          throw error;
        }
        resolve(response.result);
      } catch (error) {
        reject(error);
      }
    });
  });
}

function observe(child) {
  const running = { child, status: null };
  running.done = new Promise(resolve => {
    const finish = status => {
      running.status = status;
      resolve(status);
    };
    child.once('error', error => finish(error.message));
    child.once('exit', (code, signal) => finish(signal ?? `exit ${code}`));
  });
  return running;
}

async function stop(running, { group = false } = {}) {
  if (!running?.child.pid) return;
  function signalChild(name) {
    try {
      if (!running.status) running.child.kill(name);
    } catch (error) {
      if (error.code !== 'ESRCH') throw error;
    }
  }
  function signal(name) {
    try {
      if (group) process.kill(-running.child.pid, name);
      else signalChild(name);
    } catch (error) {
      if (error.code === 'ESRCH') return;
      // macOS can report EPERM for killpg while the group leader is in the
      // middle of exiting. The child handle still knows whether the leader is
      // alive, so try it directly before treating teardown as failed.
      if (error.code === 'EPERM' && group) {
        signalChild(name);
        return;
      }
      throw error;
    }
  }
  signal('SIGTERM');
  await Promise.race([running.done, delay(2000, undefined, { ref: false })]);
  // The worker can outlive its host. Keep the final signal scoped to the
  // detached process group created by this fixture.
  if (group || !running.status) signal('SIGKILL');
  await Promise.race([running.done, delay(2000, undefined, { ref: false })]);
  if (!running.status) {
    throw new Error(`Native process ${running.child.pid} did not exit during fixture cleanup`);
  }
  if (group) {
    // running.done only observes the direct host child. Worker processes in
    // the fixture process group can still be exiting (and flushing mirror
    // files) when recursive cleanup starts, which intermittently makes rm see
    // a directory entry reappear and fail with ENOTEMPTY on macOS.
    const deadline = performance.now() + 2000;
    for (;;) {
      let exists = true;
      try {
        process.kill(-running.child.pid, 0);
      } catch (error) {
        if (error.code === 'ESRCH') exists = false;
        else if (error.code !== 'EPERM') throw error;
      }
      if (!exists) break;
      if (performance.now() >= deadline) {
        throw new Error(`Native process group ${running.child.pid} did not empty during fixture cleanup`);
      }
      await delay(25);
    }
  }
}

async function waitFor(description, deadlineMs, read) {
  const deadline = performance.now() + deadlineMs;
  do {
    const value = await read();
    if (value) return value;
    await delay(25);
  } while (performance.now() < deadline);
  throw new Error(`Timed out waiting for ${description}`);
}

function requireX11Clipboard() {
  if (process.platform !== 'linux') {
    throw new Error('Native E2E clipboard requires the Linux X11 lane');
  }
}

async function readClipboardData(target) {
  requireX11Clipboard();
  const { stdout } = await runFile('xclip', ['-selection', 'clipboard', '-out', '-t', target],
    { timeout: 500, encoding: 'buffer' });
  return stdout;
}

async function readClipboard() {
  return (await readClipboardData('UTF8_STRING')).toString('utf8');
}

async function writeClipboardData(fixture, target, data) {
  requireX11Clipboard();
  await stop(fixture.clipboard);
  // Protocol v1 injects Ctrl+V through SDL. A foreground X11 selection
  // owner supplies the clipboard contents until the host requests them.
  const clipboard = observe(spawn('xclip', ['-selection', 'clipboard', '-quiet', '-in', '-t', target],
    { stdio: ['pipe', 'ignore', 'ignore'] }));
  fixture.clipboard = clipboard;
  clipboard.child.stdin.on('error', () => {}); // Report an early child exit below.
  clipboard.child.stdin.end(data);
  await waitFor('X11 clipboard ownership', 2500, async () => {
    if (clipboard.status) throw new Error(`xclip: ${clipboard.status}`);
    try {
      return (await readClipboardData(target)).equals(data);
    } catch {
      return false;
    }
  });
}

function writeClipboard(fixture, text) {
  return writeClipboardData(fixture, 'UTF8_STRING', Buffer.from(text, 'utf8'));
}

function writeClipboardPng(fixture, base64) {
  return writeClipboardData(fixture, 'image/png', Buffer.from(base64, 'base64'));
}

function printLogs(dir) {
  const paths = [join(dir, 'host.log')];
  const root = join(dir, 'root');
  for (const name of readdirSync(root)) {
    if (name.startsWith('db-worker-') && name.endsWith('.log')) paths.push(join(root, name));
  }
  for (const path of paths) {
    const log = readFileSync(path, 'utf8').trim();
    if (log) console.error(`${path}:\n${log.slice(-4000)}`);
  }
}

function platformLaunch() {
  switch (process.platform) {
    case 'linux':
      if (!process.env.DISPLAY) {
        throw new Error('The Linux native E2E lane requires an X11 display (use xvfb-run)');
      }
      return {
        hostBin: process.env.LOGSEQ_NATIVE_HOST_BIN ?? 'deps/ui/_build/default/ocaml_host/logseq_native.exe',
        hostEnv: { SDL_VIDEODRIVER: 'x11', LUI_GPU: 'cpu' },
      };
    case 'darwin':
      if (!process.env.LOGSEQ_NATIVE_HOST_BIN || !process.env.LOGSEQ_DB_WORKER_BIN) {
        throw new Error('Set LOGSEQ_NATIVE_HOST_BIN and LOGSEQ_DB_WORKER_BIN to the binaries inside the macOS native app bundle');
      }
      return { hostBin: process.env.LOGSEQ_NATIVE_HOST_BIN, hostEnv: {} };
    default:
      throw new Error(`No native E2E transport for ${process.platform}; use Linux or macOS`);
  }
}

async function withHost(run, { prepare } = {}) {
  const launch = platformLaunch();
  const hostBin = resolve(launch.hostBin);
  const workerBin = resolve(process.env.LOGSEQ_DB_WORKER_BIN ??
    'deps/db-worker/_build/default/bin/main.exe');
  const hostEnv = { ...process.env, ...launch.hostEnv };
  // The packaged macOS host already links the SDL3 library inside its bundle.
  if (process.platform === 'darwin') delete hostEnv.SDL3_LIBRARY;
  for (const binary of [hostBin, workerBin]) accessSync(binary, constants.X_OK);
  // Keep the socket path short and canonical. macOS /tmp is a symlink.
  const dir = mkdtempSync(join(realpathSync('/tmp'), 'ls-e2e-'));
  const fixture = { socketPath: join(dir, 'control.sock'), clipboard: null, restart: null };
  async function startingState(window) {
    try {
      return await request(window, 'state', {});
    } catch (error) {
      if (['ENOENT', 'ECONNREFUSED', 'ETIMEDOUT'].includes(error.code)) return false;
      throw error;
    }
  }
  async function start(window, initialHash) {
    const logFd = openSync(join(dir, 'host.log'), 'a', 0o600);
    try {
      window.host = observe(spawn(hostBin, initialHash ? ['--initial-hash', initialHash] : [], {
        detached: true,
        stdio: ['ignore', logFd, logFd],
        env: {
          ...hostEnv,
          HOME: dir,
          LOGSEQ_NATIVE_TEST_DIR: dir,
          LOGSEQ_NATIVE_TEST_PEER: window === fixture ? '0' : '1',
          LOGSEQ_ROOT_DIR: join(dir, 'root'),
          LOGSEQ_GRAPHS_DIR: join(dir, 'graphs'),
          LOGSEQ_UI_STATE_DIR: join(dir, 'state'),
          LOGSEQ_NAV_STATE: '',
          LOGSEQ_DB_WORKER_BIN: workerBin,
          LOGSEQ_NO_LOGIN_DAEMON: '1',
          ...(process.env.LOGSEQ_NATIVE_E2E_SYNC_URL
            ? { LOGSEQ_NATIVE_TEST_AUTH_JSON: testAuthJson() }
            : {}),
        },
      }));
      window.hostPid = window.host.child.pid;
      window.hostExit = window.host.done;
    } finally {
      closeSync(logFd);
    }
    await waitFor('the native control socket', 15_000, async () => {
      if (window.host.status) throw new Error(`Native host: ${window.host.status}`);
      return await startingState(window);
    });
  }
  fixture.withPeer = async (initialHash, runPeer) => {
    const peer = { socketPath: join(dir, 'peer.sock') };
    try {
      await start(peer, initialHash);
      return await runPeer(peer);
    } finally {
      await stop(peer.host, { group: true });
      rmSync(peer.socketPath, { force: true });
    }
  };
  fixture.restart = async ({ initialHash, expectedRoute } = {}) => {
    await stop(fixture.host, { group: true });
    rmSync(fixture.socketPath, { force: true });
    await start(fixture, initialHash);
    // phase=ready precedes the initial home-route load; interacting before
    // Journal_loaded can race the first navigation commit.
    await waitFor('native app boot after restart', 15_000, async () => {
      const state = await startingState(fixture);
      if (!state) return false;
      const { phase, repo, page, journalsStatus, route } = state;
      if (phase === 'failed') throw new Error('Native app boot failed after restart');
      return phase === 'ready' && repo && (expectedRoute ? route === expectedRoute : page || journalsStatus === 'loaded');
    });
  };
  try {
    for (const leaf of ['root', 'graphs', 'state']) mkdirSync(join(dir, leaf), { mode: 0o700 });
    if (process.env.LOGSEQ_NATIVE_E2E_SYNC_URL) {
      writeFileSync(join(dir, 'state', 'ui-state.json'), JSON.stringify({
        'sync-server-url': process.env.LOGSEQ_NATIVE_E2E_SYNC_URL,
      }), { mode: 0o600 });
    }
    if (prepare) Object.assign(hostEnv, await prepare(dir));
    await start(fixture);
    return await run(fixture);
  } catch (error) {
    const { host } = fixture;
    if (host) {
      // A socket EOF can arrive just before the child exit event.
      await Promise.race([host.done, delay(250, undefined, { ref: false })]);
      if (host.status) console.error(`Native host ${host.child.pid}: ${host.status}`);
      try {
        printLogs(dir);
      } catch (logError) {
        console.error('Could not read native fixture logs:', logError);
      }
    }
    throw error;
  } finally {
    try {
      await stop(fixture.clipboard);
    } finally {
      await stop(fixture.host, { group: true });
      if (!process.env.LOGSEQ_NATIVE_E2E_KEEP) rmSync(dir, { recursive: true, force: true });
      else console.error(`kept native fixture ${dir}`);
    }
  }
}

module.exports = {
  request, waitFor, restart: fixture => fixture.restart(), withHost, readClipboard, writeClipboard, writeClipboardPng,
};
