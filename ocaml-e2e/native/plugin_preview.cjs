// Build against the public SDK, then run in a disposable native profile.
// node plugin_preview.cjs path/to/index.ts path/to/output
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

async function preview(entry, out) {
  if (process.platform !== 'darwin') throw new Error('Screenshot capture requires the macOS Cocoa renderer');
  mkdirSync(out, { recursive: true });
  const id = 'sidebar-preview';
  await withHost(async fixture => {
    const tree = async () => (await request(fixture, 'tree', { visible: true })).nodes;
    const mounted = await waitFor('registered sidebar from ' + entry, 10000, async () =>
      (await tree()).find(n => n.identifier?.startsWith('sbi-plugin-' + id + '/')));
    const image = join(dirname(fixture.socketPath), 'scene.bgra');
    for (const mode of ['light', 'dark']) {
      if (mode === 'dark') await toggleTheme(fixture, mode);
      await request(fixture, 'wait');
      await delay(200);
      const nodes = await tree();
      if (!nodes.some(n => n.id === mounted.id)) throw new Error('Sidebar remounted on theme change');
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
  }, { prepare: async dir => {
    checkTypes(dir, entry);
    await install(dir, entry, { id, version: '1.0.0', name: 'Sidebar preview',
      main: 'main.mjs', capabilities: ['editor-command'] });
    writeFileSync(join(dir, 'state', 'ui-state.json'), JSON.stringify({
      'system-theme?': 'false', theme: JSON.stringify('light'),
      'ls-left-sidebar-open?': 'true', 'ls-left-sidebar-width-px': '260',
    }));
    return { LOGSEQ_WIDTH: '1000', LOGSEQ_HEIGHT: '720', LUI_GPU: 'cocoa',
      LOGSEQ_NATIVE_TREEDUMP: '1', LOGSEQ_NATIVE_SCENE_CAPTURE: join(dir, 'scene') };
  } });
}

module.exports = { install, toggleTheme };
if (require.main === module) {
  if (process.argv.length !== 4) throw new Error('Usage: node plugin_preview.cjs ENTRY.ts OUTPUT_DIR');
  preview(resolve(process.argv[2]), resolve(process.argv[3])).catch(error => {
    console.error(error);
    process.exitCode = 1;
  });
}
