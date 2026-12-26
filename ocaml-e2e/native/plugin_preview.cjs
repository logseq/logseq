// Build against the public SDK, then run in a disposable native profile.
// node plugin_preview.cjs ENTRY.ts_OR_STARTER_DIRECTORY OUTPUT [sidebar|layout|counter]
const { execFileSync } = require('node:child_process');
const { existsSync, mkdirSync, readFileSync, rmSync, statSync, writeFileSync } = require('node:fs');
const { dirname, join, resolve } = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');
const { request, waitFor, withHost } = require('./native_runtime.cjs');

const libs = resolve(__dirname, '../../libs');
const dependency = name => require(require.resolve(name, { paths: [libs] }));

function checkTypes(dir, entry) {
  const project = join(dir, 'tsconfig.json');
  writeFileSync(project, JSON.stringify({
    extends: join(libs, 'tsconfig.quickjs.json'),
    include: [entry],
    compilerOptions: { rootDir: '/' },
  }));
  execFileSync(join(libs, 'node_modules/.bin/tsc'), ['--noEmit', '-p', project], { stdio: 'inherit' });
}

async function install(dir, entry, manifest) {
  const plugin = join(dir, '.logseq', 'plugins', manifest.id);
  mkdirSync(plugin, { recursive: true });
  writeFileSync(join(plugin, 'manifest.json'), JSON.stringify(manifest));
  const webpack = dependency('webpack');
  const config = require(join(libs, 'webpack.config.quickjs.js'));
  await new Promise((done, reject) => webpack(config({
    plugin: entry, output: join(plugin, 'main.mjs'),
  }), (error, stats) => {
    if (error) reject(error);
    else if (stats.hasErrors()) reject(new Error(stats.toString({ all: false, errors: true })));
    else done();
  }));
}

async function toggleTheme(fixture, expected) {
  const prefs = join(dirname(fixture.socketPath), 'state', 'ui-state.json');
  await request(fixture, 'key', { key: 't' });
  await request(fixture, 'key', { key: 't' });
  await waitFor('switch to ' + expected, 4000, () =>
    JSON.parse(readFileSync(prefs)).theme === JSON.stringify(expected));
}

async function installPreview(dir, entry, id) {
  if (!statSync(entry).isDirectory()) {
    checkTypes(dir, entry);
    return install(dir, entry, { id, version: '1.0.0', name: 'UI preview',
      main: 'main.mjs', capabilities: ['editor-command'] });
  }
  execFileSync(process.execPath, [join(libs, 'scripts/quickjs.mjs'), 'check', entry, '--built'],
    { stdio: 'inherit' });
  const plugin = join(dir, '.logseq', 'plugins', id);
  mkdirSync(plugin, { recursive: true });
  const { version, minHostVersion } = JSON.parse(readFileSync(join(entry, 'manifest.json')));
  // Use a fixed local identity and UI grant, even for an externally built bundle.
  writeFileSync(join(plugin, 'manifest.json'), JSON.stringify({
    id, version, minHostVersion, name: 'UI preview', main: 'main.mjs', capabilities: ['editor-command'],
  }));
  writeFileSync(join(plugin, 'main.mjs'), readFileSync(join(entry, 'main.mjs')));
}

function workspace(mode, id) {
  if (mode === 'sidebar') return {};
  const workspaces = [1, 3].map(ws_id => ({
    ws_id, focus: ws_id + 1, floating: [], root: { leaf: {
      id: ws_id + 1, scroll: 0, back: [], fwd: [],
      payload: mode === 'counter' && ws_id === 1
        ? ['plugin', 'logseq.sdk-pane', id + '/counter'] : ['home'],
    } },
  }));
  return { 'ls-layout-state-v2-logseq_db_Demo': JSON.stringify({
    version: 2, active_ws: 1, next_id: 5, next_z: 1, workspaces,
  }) };
}

async function preview(entry, out, mode = 'sidebar') {
  if (process.platform !== 'darwin') throw new Error('Screenshot capture requires the macOS Cocoa renderer');
  mkdirSync(out, { recursive: true });
  const id = 'sdk-preview';
  await withHost(async fixture => {
    const tree = async () => (await request(fixture, 'tree', { visible: true })).nodes;
    const findView = nodes => mode === 'layout'
      ? nodes.find(n => n.identifier === 'ws-more') : nodes.find(n =>
        n.identifier?.startsWith('sbi-plugin-' + id + '/'));
    await waitFor('graph loaded', 15000, async () => (await request(fixture, 'state')).phase === 'ready');
    const mounted = await waitFor('registered ' + mode + ' from ' + entry, 10000, async () =>
      findView(await tree()));
    const image = join(dirname(fixture.socketPath), 'scene.bgra');
    for (const mode of ['light', 'dark']) {
      if (mode === 'dark') await toggleTheme(fixture, mode);
      await request(fixture, 'wait');
      await delay(200);
      const nodes = await tree();
      if (findView(nodes)?.id !== mounted.id) throw new Error(mode + ' remounted on theme change');
      const { width, height } = nodes[0].rect;
      rmSync(image, { force: true });
      process.kill(fixture.hostPid, 'SIGUSR1');
      await waitFor('complete frame', 5000, () =>
        existsSync(image) && statSync(image).size === width * height * 4);
      const file = join(out, mode + '.png');
      execFileSync('ffmpeg', ['-v', 'error', '-y', '-f', 'rawvideo', '-pix_fmt', 'bgra',
        '-video_size', width + 'x' + height, '-i', image, '-frames:v', '1', file]);
      console.log(file);
    }
    if (statSync(entry).isDirectory()) {
      await fixture.restart();
      await waitFor('starter after restart', 8000, async () => findView(await tree()));
      for (const identifier of ['plugin-toolbar-plugins-manager', 'pm-x-plugins']) {
        await waitFor(identifier, 5000, async () => (await tree()).some(n => n.identifier === identifier));
        await request(fixture, 'click', { target: { identifier } });
      }
      const control = await waitFor('preview package switch', 5000, async () =>
        (await tree()).find(n => n.kind === 'switch'));
      await request(fixture, 'click', { target: { id: control.id } });
      await request(fixture, 'key', { key: 'Escape' });
      await waitFor('starter disabled', 8000, async () =>
        !(findView(await tree())) &&
        JSON.parse(readFileSync(join(dirname(fixture.socketPath), '.logseq', 'settings', id + '.json'))).disabled);
    }
  }, { prepare: async dir => {
    await installPreview(dir, entry, id);
    writeFileSync(join(dir, 'state', 'ui-state.json'), JSON.stringify({
      'system-theme?': 'false', theme: JSON.stringify('light'),
      ...workspace(mode, id),
      'ls-left-sidebar-open?': String(mode === 'sidebar'), 'ls-left-sidebar-width-px': '260',
    }));
    return { LOGSEQ_WIDTH: '1000', LOGSEQ_HEIGHT: '720', LUI_GPU: 'cocoa',
      LOGSEQ_NATIVE_TREEDUMP: '1', LOGSEQ_NATIVE_SCENE_CAPTURE: join(dir, 'scene') };
  } });
}

module.exports = { install, toggleTheme };
if (require.main === module) {
  const mode = process.argv[4] ?? 'sidebar';
  if (![4, 5].includes(process.argv.length) || !['sidebar', 'layout', 'counter'].includes(mode))
    throw new Error('Usage: node plugin_preview.cjs ENTRY.ts_OR_STARTER_DIRECTORY OUTPUT_DIR [sidebar|layout|counter]');
  preview(resolve(process.argv[2]), resolve(process.argv[3]), mode).catch(error => {
    console.error(error);
    process.exitCode = 1;
  });
}
