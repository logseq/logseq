import u from "../../../test/fixtures/unicode.json" with {type: "json"};
// Run with node --test against a freshly built app served by scripts/serve-static.mjs.
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import assert from 'node:assert/strict';
import test from 'node:test';
import { chromium } from 'playwright';

const origin = process.env.LOGSEQ_UI_TEST_URL || 'http://localhost:3001';

async function openGraph(t, virtualized = false) {
  const entry = origin + '/index.html?rtc-test=true' + (virtualized ? '&virtualized=true' : '');
  const browser = await chromium.launch();
  t.after(() => browser.close());
  const page = await browser.newPage();
  await page.goto(entry);
  const ready = () => page.waitForFunction(() =>
    window.logseq?.api && document.querySelector('.cp__graphs-selector .item')?.textContent.includes('Demo'));
  await ready();
  const api = (key, ...args) => page.evaluate(([key, ...args]) => window.logseq.api[key](...args), [key, ...args]);
  const name = 'ConfigCheck';
  await api('create_page', name, {}, { redirect: true, createFirstBlock: false });
  await page.waitForSelector('.ls-page-title');
  const insert = title => api('insert_block', name, title);
  const configure = async options => {
    await api('set_current_graph_configs', options);
    await page.goto(entry + '#/page/' + name);
    await page.reload();
    await ready();
  };
  return { page, api, insert, configure, ready };
}

test('Unicode page lookups and case-distinct tags survive a reload', async t => {
  const { page, api, ready } = await openGraph(t);
  await api('create_page', 'École', {}, { redirect: false, createFirstBlock: false });
  const { uuid } = await api('insert_block', 'École', '#Étoile and #étoile');
  const identities = async () => {
    const block = await api('get_block', uuid);
    assert.ok(block.pageUuid);
    for (const name of ['École', u.ecole, u.uppercase_ecole_nfd]) {
      assert.equal((await api('get_page', name)).uuid, block.pageUuid);
    }
    const tags = block.tags.map(({ title, uuid }) => [title, uuid]).sort();
    assert.deepEqual(tags.map(([title]) => title), ['Étoile', 'étoile']);
    assert.notEqual(tags[0][1], tags[1][1]);
    return [block.pageUuid, tags];
  };
  const before = await identities();
  await page.reload();
  await ready();
  assert.deepEqual(await identities(), before);
});

test('Zoom titles preserve complete graphemes without changing the block', async t => {
  const { page, insert } = await openGraph(t);
  for (const [count, suffix] of [[46, u.woman_technologist], [45, u.woman_technologist_medium], [46, u.un_flag], [47, u.e_nfd], [47, u.jamo]]) {
    const prefix = 'a'.repeat(count);
    const title = prefix + suffix + 'x';
    const { uuid } = await insert(title);
    await page.goto(origin + '/index.html?rtc-test=true#/page/' + uuid);
    await page.locator(`[data-cid="zoom-${uuid}"]`).getByText(title, { exact: true }).first().waitFor();
    assert.equal(await page.title(), prefix + '...');
  }
});

test('Only the zoomed block opens incoming references automatically', async t => {
  const { page, insert, configure } = await openGraph(t);
  const { uuid } = await insert('Target');
  await insert(`Source [[${uuid}]]`);
  const target = page.locator(`.ls-block[data-blockid="${uuid}"]`).first();
  const counter = target.locator('.block-refs-count');
  const incoming = target.getByText('Source', { exact: false });
  for (const enabled of [true, false]) {
    await configure({ 'ui/auto-expand-block-refs?': enabled });
    await counter.waitFor();
    assert.equal(await incoming.count(), 0);
    await page.locator(`a.page-ref[data-uuid="${uuid}"]`).first().click();
    await page.locator(`[data-cid="zoom-${uuid}"] .block-refs-count`).waitFor();
    if (enabled) {
      await incoming.first().waitFor({ timeout: 3000 });
      await counter.click();
    }
    assert.equal(await incoming.count(), 0);
    await counter.click();
    await incoming.first().waitFor();
    assert.equal(await page.getByText('Linked references', { exact: true }).count(), 1);
  }
});

test('Full references and title folding affect different occurrences of a multiline block', async t => {
  const { page, api, insert, configure } = await openGraph(t);
  const { uuid } = await insert('Heading\nBody line');
  await insert(`See [[${uuid}]]`);
  const reference = page.locator(`a.page-ref[data-uuid="${uuid}"]`);
  const row = page.locator('#ls-block-' + uuid);
  await configure({ 'ui/show-full-blocks?': false, 'outliner/block-title-collapse-enabled?': false });
  assert.equal(await reference.innerText(), 'Heading');
  assert.equal(await row.getAttribute('data-haschild'), 'false');
  await api('set_current_graph_configs', { 'ui/show-full-blocks?': true });
  await reference.getByText(/Body line/).first().waitFor();
  assert.match(await reference.innerText(), /Heading\s+Body line/);
  assert.equal(await row.getAttribute('data-haschild'), 'false');
  await api('set_current_graph_configs', { 'outliner/block-title-collapse-enabled?': true });
  await row.locator('.rotating-arrow').waitFor({ state: 'attached' });
  await row.hover();
  await row.locator('.block-control').click();
  await row.getByText('Heading', { exact: true }).waitFor();
  assert.match(await reference.innerText(), /Body line/);
  await row.locator('.block-control').click();
  await row.getByText(/Body line/).first().waitFor();
});

test('Toggling a folded checklist updates its visible item and keeps the hidden lines', async t => {
  const { page, api, insert } = await openGraph(t);
  const second = '* [ ] map 😀';
  const { uuid } = await insert('- [ ] map 😀\n' + second);
  await api('set_current_graph_configs', { 'outliner/block-title-collapse-enabled?': true });
  const row = page.locator('#ls-block-' + uuid);
  const toggleFold = async () => {
    await row.hover();
    await row.locator('.block-control').click();
  };
  await toggleFold();
  const boxes = row.getByRole('checkbox');
  await boxes.nth(1).waitFor({ state: 'detached' });
  await boxes.first().click();
  await page.waitForFunction(([id, title]) => document.getElementById(id)?.dataset.blockTitle === title,
    ['ls-block-' + uuid, '- [x] map 😀\n' + second], { timeout: 3000 });
  await toggleFold();
  assert.equal(await boxes.first().isChecked(), true);
  assert.equal(await boxes.nth(1).isChecked(), false);
});

for (const [kind, prefix, label] of [
  ['a footnote definition', '[^one]: Notes 😀\n', 'Review[^one]'],
  ['a Unicode footnote', `[^two]: ${u.woman_technologist_medium}${u.rare_nfd}\n`, `${u.hebrew} ${u.jamo}${u.un_flag}[^two]`],
  ['a code fence', '~~~sh\n- [ ] literal\n~~~\n', 'Review'],
]) {
  test('A checklist after ' + kind + ' updates the original marker', async t => {
    const { page, insert } = await openGraph(t);
    const { uuid } = await insert(prefix + '- [ ] ' + label);
    const row = page.locator('#ls-block-' + uuid);
    await row.waitFor();
    const boxes = row.getByRole('checkbox');
    assert.equal(await boxes.count(), 1);
    assert.equal(await boxes.isEnabled(), true);
    await boxes.click();
    await page.waitForFunction(([id, title]) => document.getElementById(id)?.dataset.blockTitle === title,
      ['ls-block-' + uuid, prefix + '- [x] ' + label], { timeout: 3000 });
  });
}

test('Checklist and callout decks keep their Practice buttons', async t => {
  const { page, api, insert } = await openGraph(t);
  for (const title of ['- [ ] Review', '#+BEGIN_TIP\nReview\n#+END_TIP',
    `- [ ] ${u.rare_nfd_emoji}`, `#+BEGIN_TIP\n${u.hebrew} ${u.jamo} ${u.devanagari} ${u.un_flag}\n#+END_TIP`]) {
    const { uuid } = await insert(title);
    await api('add_block_tag', uuid, 'Cards');
    const row = page.locator('#ls-block-' + uuid);
    await row.getByText('Practice', { exact: true }).waitFor({ timeout: 3000 });
  }
});

test('The editable title length counts UTF-16 units and preserves the full text', async t => {
  const { page, api, insert, configure } = await openGraph(t);
  for (const title of [u.han_grin, `${u.rare_nfd}${u.jamo}${u.woman_technologist_medium}${u.un_flag}`, `${u.rtl_spaced} ${u.devanagari}`]) {
    const limit = await insert(title);
    const large = await insert(title + 'x');
    await configure({ 'block/title-max-length': title.length });
    const row = page.locator('#ls-block-' + large.uuid);
    assert.match(await row.innerText(), /Large block/);
    await row.locator('.block-title-wrap').click();
    assert.equal(await row.locator('.editor-wrapper').count(), 0);
    assert.equal(await row.locator('.block-title-wrap').innerText(), title + 'x');
    const editable = page.locator('#ls-block-' + limit.uuid);
    assert.doesNotMatch(await editable.innerText(), /Large block/);
    await editable.locator('.block-title-wrap').click();
    await editable.locator('.editor-wrapper').waitFor();
    await page.keyboard.press('Escape');
    await api('set_current_graph_configs', { 'block/title-max-length': title.length + 1 });
    await row.getByText(/Large block/).waitFor({ state: 'detached' });
  }
});

test('Slash command descriptions can be hidden without removing commands', async t => {
  const { page, insert, configure } = await openGraph(t);
  const { uuid } = await insert('Edit');
  for (const show of [true, false]) {
    await configure({ 'ui/show-command-doc?': show });
    await page.locator('#ls-block-' + uuid + ' .block-title-wrap').click();
    await page.keyboard.press('End');
    await page.keyboard.type(' /');
    const menu = page.locator('.cp__commands-slash');
    await menu.locator('a.menu-link').first().waitFor();
    assert.equal((await menu.locator('a.menu-link[title]:not([title=""])').count()) > 0, show);
    await page.keyboard.press('Escape');
    await page.keyboard.press('Escape');
  }
});

test('Hide empty properties keeps populated class properties', async t => {
  const { page, api, insert, configure } = await openGraph(t);
  const { uuid } = await insert('Book');
  await api('create_tag', 'Books', { tagProperties: [{ name: 'Publisher' }, { name: 'Writer' }] });
  await api('add_block_tag', uuid, 'Books');
  await api('upsert_block_property', uuid, 'Writer', 'Ada');
  const row = page.locator('#ls-block-' + uuid);
  await configure({ 'ui/hide-empty-properties?': false });
  const empty = row.getByText('Publisher', { exact: true }).first();
  await empty.waitFor();
  await api('set_current_graph_configs', { 'ui/hide-empty-properties?': true });
  await empty.waitFor({ state: 'detached' });
  await row.getByText('Ada', { exact: true }).first().waitFor();
  await page.reload();
  await row.getByText('Ada', { exact: true }).first().waitFor();
  assert.equal(await empty.count(), 0);
  await page.keyboard.press('p');
  await page.keyboard.press('a');
  await empty.waitFor();
  await page.keyboard.press('p');
  await page.keyboard.press('a');
  await empty.waitFor({ state: 'detached' });
  await api('set_current_graph_configs', { 'ui/hide-empty-properties?': false });
  await empty.waitFor();
});

test('Importing a folder applies the chosen rules after the preview scan', async t => {
  const { page, api } = await openGraph(t);
  const root = await mkdtemp(join(tmpdir(), 'import-rules-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  await mkdir(join(root, 'pages'));
  await writeFile(join(root, 'pages', 'Stories.md'), [
    '- Alpha #Movie #Moviegoer',
    '- Beta #Other',
    '- Gamma',
    '  kind:: [[Novel]]',
    '- Before `inline`',
    '  ```bash',
    '  echo 42',
    '  ```',
    '  After',
  ].join('\n'));
  await page.getByRole('button', { name: 'More', exact: true }).click();
  await page.getByRole('menuitem', { name: 'Import', exact: true }).click();
  const chooseFolder = async () => {
    const chooser = page.waitForEvent('filechooser');
    await page.locator('#import-file-graph').click();
    await (await chooser).setFiles(root);
    await page.getByText('Import preview', { exact: true }).waitFor();
  };
  await chooseFolder();
  const tags = page.getByPlaceholder('tag 1, tag 2');
  await tags.fill('Other');
  await page.getByRole('button', { name: 'Cancel', exact: true }).click();
  await tags.waitFor({ state: 'detached' });
  await chooseFolder();
  assert.equal(await tags.inputValue(), '');
  const all = page.getByText('Import all tags', { exact: true });
  await all.click();
  assert.equal(await tags.isDisabled(), true);
  await all.click();
  await tags.fill(' movie, Movie ');
  await page.getByPlaceholder('e.g. type').fill('kind');
  await page.getByText('Extract fenced code from text as child blocks', { exact: true }).click();
  await page.getByRole('button', { name: 'Import', exact: true }).last().click();
  await page.getByText(/^Import finished in \d+\.\d{3} seconds$/).waitFor();
  const [selected, other, typed, code] = await api('get_page_blocks_tree', 'Stories');
  assert.match(selected.title, /^Alpha\s+\[\[Moviegoer\]\]$/);
  assert.equal(selected.tags[0].title, 'Movie');
  assert.equal(other.tags?.length ?? 0, 0);
  assert.equal(typed.tags[0].title, 'Novel');
  assert.match(code.title, /`inline`/);
  assert.equal(code.children.length, 1);
  assert.equal(code.children[0].title, 'echo 42');
});

test('Image titles respect the same click limit as text', async t => {
  const { page, api, insert } = await openGraph(t);
  const { uuid } = await insert('Photos');
  await page.locator('#ls-block-' + uuid + ' .block-title-wrap').click();
  await page.keyboard.press('End');
  await page.keyboard.type(' /Upload an asset');
  const choose = page.waitForEvent('filechooser');
  await page.locator('.cp__commands-slash a.menu-link').first().click();
  await (await choose).setFiles(fileURLToPath(new URL('../../../resources/img/logo.png', import.meta.url)));
  const image = page.locator('.asset-block-wrap .block-title-wrap').first();
  await image.waitFor();
  await page.keyboard.press('Escape');
  await api('set_current_graph_configs', { 'block/title-max-length': 2 });
  const row = page.locator('.ls-block').filter({ has: page.locator('.asset-block-wrap') }).first();
  const warning = row.getByText(/Large block/);
  await warning.waitFor();
  await image.click();
  assert.equal(await row.locator('.editor-wrapper').count(), 0);
  await api('set_current_graph_configs', { 'block/title-max-length': 4 });
  await warning.waitFor({ state: 'detached' });
  await image.click();
  await row.locator('.editor-wrapper').waitFor();
});

test('Zoom references remember manual toggles after a virtual scroll', async t => {
  const { page, api, insert, configure } = await openGraph(t, true);
  const { uuid } = await insert('Target');
  await api('insert_block', uuid, `Source [[${uuid}]]`, { sibling: true, before: true });
  await api('insert_batch_block', uuid, Array.from({ length: 130 }, (_, i) => ({ content: 'Item ' + i })));
  await configure({ 'ui/auto-expand-block-refs?': true });
  await page.locator(`a.page-ref[data-uuid="${uuid}"]`).first().click();
  const count = page.locator(`[data-cid="zoom-${uuid}"] .block-refs-count`).first();
  await count.waitFor();
  const incoming = page.getByText('Source', { exact: false }).first();
  await incoming.waitFor();
  await count.click();
  await incoming.waitFor({ state: 'detached' });
  const viewport = page.locator('#main-content-container');
  await viewport.evaluate(el => { el.scrollTop = el.scrollHeight; });
  await count.waitFor({ state: 'detached' });
  await viewport.evaluate(el => { el.scrollTop = 0; });
  await count.waitFor();
  assert.equal(await incoming.count(), 0);
  await count.click();
  await incoming.waitFor();
});

test('Plugins receive the destination route when a graph switch opens journals', async t => {
  const { page } = await openGraph(t);
  const savedPage = page.locator('.ls-page-title').getByText('ConfigCheck');
  await savedPage.waitFor();
  await page.evaluate(() => {
    window.routeEvents = [];
    window.LSPluginCore = {
      hookApp(name, payload) {
        if (name === 'route-changed') window.routeEvents.push(payload.template);
      },
    };
  });
  if (!await page.locator('#left-sidebar.is-open').count()) {
    await page.getByRole('button', { name: 'Toggle left sidebar' }).click();
  }
  const selector = page.locator('.cp__graphs-selector > .item');
  await selector.click();
  await page.getByRole('button', { name: 'Create db graph' }).click();
  await page.locator('.new-graph input[placeholder="your graph name"]').fill('Travels');
  await page.getByRole('button', { name: 'Submit' }).click();
  const journals = async () => {
    await selector.getByText('Travels').waitFor();
    await page.locator('.ls-page-title').first().waitFor();
  };
  await journals();
  await selector.click();
  await page.getByRole('menuitem', { name: 'Demo' }).click();
  await savedPage.waitFor();
  await selector.click();
  await page.getByRole('menuitem', { name: 'Travels' }).click();
  await journals();
  assert.deepEqual(await page.evaluate(() => window.routeEvents), ['home', 'page', 'home']);
});
