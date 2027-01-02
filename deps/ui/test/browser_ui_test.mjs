import u from "../../../test/fixtures/unicode.json" with {type: "json"};
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import test, {after} from 'node:test';
import {measureKeymapRecording, assertKeymapRecording, measureRecordingBounds, assertRecordingBounds} from './keymap_record_checks.mjs';
import {measureKeymapSearch, assertKeymapSearch, measureKeymapCategories, assertKeymapCategories} from './keymap_search_checks.mjs';
import {measureSettingsNavigation, assertSettingsNavigation} from './settings_nav_geometry.mjs';
import {measureModalTheme, assertModalTheme, measureKeymapFilterPaint, assertKeymapFilterPaint, measureAccentControls, assertAccentControls, measureThemeAliases, measureSemanticAliases, assertThemeAliases, measureGraphSwitch, assertGraphSwitch} from './theme_surface_checks.mjs';
import {measureSurfaceMotion, assertSurfaceMotion} from './surface_motion_checks.mjs';
import {measureControlHits, assertControlHits} from './overlay_hit_checks.mjs';
import {measurePropertyPicker, assertPropertyPicker} from './property_picker_checks.mjs';
import {measureTransferDialog, assertDialogCloseGeometry, assertExportTypography} from './transfer_dialog_checks.mjs';
import {measureImportView, assertImportView} from './import_view_checks.mjs';
import {measureDockGeometry, assertDockGeometry} from './split_geometry_checks.mjs';
import {measureShortcutHelp, assertShortcutHelp, measureShortcutTableLayout, assertShortcutTableLayout, shortcutHelpDesktopReference} from './shortcut_help_checks.mjs';
import {measureHandbook, assertHandbook, assertHandbookImages, assertHandbookSearch, assertHandbookCleared, handbookDesktopReference, measureHandbookArticle, assertHandbookArticle, handbookIntroductionArticleReference, handbookJournalsArticleReference, measureHandbookSearchPaint, assertHandbookSearchPaint, handbookSearchPaintReference} from './handbook_checks.mjs';
import {measureBugReport, assertBugReport, bugReportDesktopReference, measureClipboardInspector, assertClipboardInspector} from './bug_report_checks.mjs';
import {measureHandbookCategoryContent, assertHandbookCategoryContent, handbookCategoryContentReference} from './handbook_checks.mjs';
import {measureHandbookArticleHeader, assertHandbookArticleHeader, handbookArticleHeaderReference} from './handbook_checks.mjs';

import {measurePageTitleLayout, assertPageTitleLayout} from './page_title_checks.mjs';

const session = 'logseq-ui-regressions';
const origin = process.env.LOGSEQ_UI_TEST_URL || 'http://localhost:3001';
const browser = (...args) => execFileSync('agent-browser', ['--session', session, ...args], {encoding: 'utf8', timeout: 30000}).trim();
const evaluate = source => JSON.parse(browser('eval', source));
const open = () => {
  browser('open', origin);
  browser('wait', '--fn', "document.querySelector('.cp__graphs-selector .item')?.textContent.includes('Demo') === true");
};
const button = name => browser('find', 'role', 'button', 'click', '--name', name, '--exact');
const openWithSidebar = () => {
  open();
  if (!evaluate("document.querySelector('#left-sidebar').classList.contains('is-open')")) {
    button('Toggle left sidebar');
  }
  browser('wait', '--fn', "document.querySelector('#left-sidebar.is-open')?.offsetWidth > 0");
};
const clickInView = selector => {
  evaluate(`document.querySelector(${JSON.stringify(selector)}).scrollIntoView({block:'center',behavior:'instant'})`);
  browser('click', selector);
};
const waitForSettingsSurface = selector => {
  browser('wait', '--fn', `(() => {
    const surface = document.querySelector('${selector}');
    if (!surface) return false;
    for (let el = surface; el; el = el.parentElement) {
      if (el.getAnimations().some(a => a.playState === 'running')) return false;
    }
    return true;
  })()`);
};
const openSettings = () => {
  evaluate("document.dispatchEvent(new CustomEvent('ls:open-dialog',{detail:{name:'settings'}}))");
  waitForSettingsSurface('#settings');
};
after(() => browser('close'));

test('Unchanged built-in titles exit with Escape, Enter and blur', () => {
  open();
  browser('open', `${origin.replace(/#.*$/, '')}#/page/Task`);
  browser('wait', '--fn', "document.querySelector('.ls-page-title .block-title-wrap') !== null");
  for (const key of ['Escape', 'Enter']) {
    browser('click', '.ls-page-title .block-title-wrap');
    browser('wait', '--fn', "document.activeElement === document.querySelector('.ls-page-title .ed-input')");
    browser('press', key);
    browser('wait', '--fn', "document.querySelector('.ls-page-title .editor-wrapper') === null");
  }
  browser('click', '.ls-page-title .block-title-wrap');
  browser('wait', '--fn', "document.activeElement === document.querySelector('.ls-page-title .ed-input')");
  button('More');
  browser('wait', '--fn', "document.querySelector('.ls-page-title .editor-wrapper') === null");
  browser('press', 'Escape');
  browser('wait', '--fn', "document.activeElement?.id === 'toolbar-dots-btn'");
  browser('press', 'Enter');
  browser('wait', '--fn', "document.querySelector('[role=menu]') !== null");
  browser('press', 'Escape');
});

test('Emoji header actions keep popup focus and never enter title editing', () => {
  open();
  browser('open', `${origin.replace(/#.*$/, '')}#/page/Task`);
  browser('wait', '--fn', "document.querySelector('.ls-page-icon-btn') !== null");
  button('Set icon');
  browser('wait', '--fn', "document.activeElement?.placeholder === 'Search all'");
  browser('click', '.ls-emoji-preview em-emoji[id="smile"]');
  browser('wait', '--fn', "document.querySelector('.ls-page-icon-btn em-emoji[id=smile]') !== null");
  assert.equal(evaluate("document.querySelector('.ls-page-title .editor-wrapper') !== null"), false);
  browser('click', '.ls-page-icon-btn em-emoji');
  browser('wait', '--fn', "document.activeElement?.placeholder === 'Search all'");
  assert.equal(evaluate("document.querySelector('.ls-page-title .editor-wrapper') !== null"), false);
  button('Delete');
  browser('wait', '--fn', "document.querySelector('.ls-page-icon-btn [data-name=\"app:hash\"]') !== null");
  assert.equal(evaluate("document.querySelector('.ls-page-title .editor-wrapper') !== null"), false);
});

test('Arrow keys move the emoji highlight and Enter selects the same result', () => {
  open();
  browser('open', `${origin.replace(/#.*$/, '')}#/page/Task`);
  browser('wait', '--fn', "document.querySelector('.ls-page-icon-btn') !== null");
  button('Set icon');
  browser('fill', '.cp__emoji-icon-picker input', 'happy');
  browser('wait', '--fn', "document.querySelector('.cp__emoji-icon-picker .ls-ep-section-title')?.textContent.includes('Matched') === true");
  const second = evaluate("document.querySelectorAll('.ls-emoji-preview em-emoji')[1].id");
  const colors = () => evaluate("Array.from(document.querySelectorAll('.ls-emoji-preview')).slice(0, 2).map(el => getComputedStyle(el).backgroundColor)");
  const [active, idle] = colors();
  assert.notEqual(active, idle);
  browser('press', 'ArrowRight');
  assert.deepEqual(colors(), [idle, active]);
  browser('press', 'Enter');
  browser('wait', '--fn', `document.querySelector('.ls-page-icon-btn em-emoji')?.id === '${second}'`);
  browser('click', '.ls-page-icon-btn em-emoji');
  button('Delete');
  browser('wait', '--fn', "document.querySelector('.ls-page-icon-btn [data-name=\"app:hash\"]') !== null");
});

test('Keyboard navigation reveals virtualized icons before selection', () => {
  open();
  browser('open', `${origin.replace(/#.*$/, '')}#/page/Task`);
  browser('wait', '--fn', "document.querySelector('.ls-page-icon-btn') !== null");
  button('Set icon');
  button('Icons');
  const list = "document.querySelector('.cp__emoji-icon-picker .lui-virtual-list')";
  browser('wait', '--fn', `${list}?.querySelectorAll('.ls-emoji-cell').length > 1`);
  const second = evaluate(`${list}.querySelectorAll('.ls-emoji-cell')[1].id`);
  evaluate(`${list}.scrollTop = 2300`);
  browser('wait', '--fn', `!document.getElementById('${second}')`);
  browser('press', 'Enter');
  browser('wait', '--fn', `document.getElementById('${second}') !== null`);
  evaluate(`${list}.scrollTop = 2300`);
  browser('wait', '--fn', `!document.getElementById('${second}')`);
  browser('press', 'ArrowRight');
  browser('wait', '--fn', `document.getElementById('${second}') !== null && ${list}.scrollTop === 0`);
  browser('press', 'Enter');
  browser('wait', '--fn', "document.querySelector('.cp__emoji-icon-picker') === null");
  button('Set icon');
  button('Delete');
  browser('wait', '--fn', "document.querySelector('.ls-page-icon-btn [data-name=\"app:hash\"]') !== null");
});

test('Icon color search stays usable and node results preserve contextual icons', () => {
  open();
  // Navigate from a different page so Task enters the recent results.
  browser('open', `${origin.replace(/#.*$/, '')}#/page/Contents`);
  browser('wait', '--fn', "document.querySelector('.ls-page-title')?.textContent.includes('Contents') === true");
  browser('click', '#search-button');
  browser('fill', '.cp__cmdk-search-input', 'Task');
  browser('wait', '--fn', "document.querySelector('[data-cmdk-item][data-item-key^=node-]') !== null");
  browser('click', '[data-cmdk-item][data-item-key^=node-]');
  browser('wait', '--fn', "document.querySelector('.ls-page-icon-btn') !== null");
  browser('errors', '--clear');
  button('Set icon');
  button('Select icon color');
  button('Color #5e69d2');
  const searchStar = () => {
    browser('fill', '.cp__emoji-icon-picker input', 'star');
    browser('wait', '--fn', "document.querySelector('button.ls-emoji-cell[aria-label=Star]') !== null");
  };
  searchStar();
  button('Clear search');
  browser('wait', '--fn', "document.querySelector('.cp__emoji-icon-picker input')?.value === ''");
  assert.equal(evaluate("document.activeElement === document.querySelector('.cp__emoji-icon-picker input')"), true);
  searchStar();
  browser('click', '.cp__emoji-icon-picker button.ls-emoji-cell[aria-label=Star]');
  browser('wait', '--fn', "document.querySelector('.ls-page-icon-btn [data-name=\"app:star\"]') !== null");
  browser('click', '#search-button');
  browser('fill', '.cp__cmdk-search-input', 'Task');
  browser('wait', '--fn', "['node-', 'recent-'].every(key => document.querySelector('[data-cmdk-item][data-item-key^=' + key + '] [data-name=\"app:star\"]'))");
  const icons = evaluate(`Array.from(document.querySelectorAll('[data-cmdk-item]'))
    .filter(row => row.textContent.includes('Task') && row.querySelector('[data-name="app:star"]'))
    .map(row => ({key: row.dataset.itemKey,
      chip: row.querySelector('.cmdk-item-icon [data-name]')?.dataset.name,
      inline: row.querySelector('[data-name]:not(.cmdk-item-icon [data-name])')?.dataset.name,
      starColor: getComputedStyle(row.querySelector('[data-name="app:star"]')).color}))`);
  assert.ok(icons.some(row => row.key.startsWith('node-') && row.chip === 'app:hash' && row.inline === 'app:star'));
  assert.ok(icons.some(row => row.key.startsWith('recent-') && row.chip === 'app:star' && row.inline === undefined));
  assert.ok(icons.every(row => row.starColor === 'rgb(94, 105, 210)'));
  browser('press', 'Escape');
  browser('press', 'Escape');
  button('Set icon');
  button('Select icon color');
  button('Reset icon color');
  button('Delete');
  browser('wait', '--fn', "document.querySelector('.ls-page-icon-btn [data-name=\"app:hash\"]') !== null");
  assert.equal(browser('errors'), '', 'icon picking and search must not reject a patch batch');
});

test('Page titles retain block padding and their trailing content edge', () => {
  open();
  browser('find', 'text', 'Journals', 'click', '--exact');
  browser('wait', '--fn', "document.querySelector('.ls-page-title .is-page-title-row') !== null");
  assertPageTitleLayout(evaluate(`(${measurePageTitleLayout.toString()})()`));
  browser('open', `${origin.replace(/#.*$/, '')}#/page/Task`);
  browser('wait', '--fn', "document.querySelector('.page-tabs .ls-view-head') !== null");
  const objects = evaluate(`(${measurePageTitleLayout.toString()})()`);
  assert.notEqual(objects.objectHeadGap, null);
  assert.ok(objects.icon);
  assertPageTitleLayout(objects);
  browser('hover', '.ls-page-title');
  const toggle = '.ls-page-title .is-page-title-row .block-control-wrap';
  browser('click', toggle);
  browser('wait', '--fn', "document.querySelectorAll('.ls-page-title .property-k').length >= 6");
  const panel = evaluate(`(() => {
    const area = document.querySelector('.ls-page-title .ls-page-properties');
    const start = area.getBoundingClientRect().left;
    const keys = [...area.querySelectorAll('.property-k')].map(key => ({
      label: key.textContent.trim(), inset: key.getBoundingClientRect().left - start,
      fits: key.scrollWidth <= key.clientWidth, size: getComputedStyle(key).fontSize,
      weight: getComputedStyle(key).fontWeight
    }));
    const description = [...area.querySelectorAll('.lui-text')].find(el =>
      el.textContent.startsWith('Tag properties are inherited'));
    const center = el => {
      const rect = el.getBoundingClientRect();
      return rect.y + rect.height / 2;
    };
    const extendsRow = area.querySelector('.property-pair');
    const offsets = ['.property-icon .bullet', '.property-panel-bullet .bullet', '.page-ref']
      .map(selector => center(extendsRow.querySelector(selector)) -
        center(extendsRow.querySelector('.property-k .lui-button-label')));
    const bullets = [...area.querySelectorAll('.property-pair')]
      .filter(row => ['Deadline', 'Scheduled'].includes(row.querySelector('.property-k').textContent.trim()))
      .map(row => row.querySelectorAll('.property-value-panel .bullet').length);
    return {keys, offsets, bullets, description: description.getBoundingClientRect().left - start,
      button: area.querySelector('.ls-new-property button').getBoundingClientRect().left - start,
      parent: area.querySelector('.property-value-panel').textContent.trim()};
  })()`);
  assert.equal(panel.parent, 'Root Tag');
  assert.deepEqual(panel.offsets, [0, 0, 0]);
  assert.deepEqual(panel.bullets, [1, 1]);
  assert.equal(panel.description, 20);
  assert.equal(panel.button, 20);
  for (const label of ['Extends', 'Tag Properties', 'Status', 'Priority', 'Deadline', 'Scheduled']) {
    assert.deepEqual(panel.keys.find(key => key.label === label), {
      label, inset: 20, fits: true, size: label === 'Tag Properties' ? '15px' : '16px', weight: '400'
    });
  }
  browser('click', toggle);
  browser('wait', '--fn', "!document.querySelector('.ls-page-title .property-k')");
  browser('click', '.ls-page-title .block-title-wrap');
  browser('fill', '.ls-page-title .ed-input', 'A long draft title that wraps onto another line '.repeat(3));
  browser('wait', '--fn', "document.querySelector('.ls-page-title-container').offsetHeight > 90");
  const wrapped = evaluate(`(${measurePageTitleLayout.toString()})()`);
  assert.ok(wrapped.icon);
  assertPageTitleLayout(wrapped);
  browser('press', 'Escape');
  evaluate("location.hash = '#/journals'");
  browser('wait', '--fn', "document.querySelector('.block-add-button') !== null");
});

test('Table title actions retain hover and isolate navigation from splitting', () => {
  open();
  const taskUrl = `${origin.replace(/#.*$/, '')}#/page/Task`;
  browser('open', taskUrl);
  browser('wait', '--fn', "document.querySelector('.page-tabs .ls-view-head') !== null");
  if (!evaluate("document.querySelector('.table-block-title') !== null")) {
    button('New node');
    browser('wait', '--fn', "document.querySelector('.table-block-title') !== null");
  }
  if (evaluate("document.querySelectorAll('.ls-pane').length") === 2) {
    browser('click', ".ls-pane[data-active='true'] button[aria-label='Close pane']");
    browser('wait', '--fn', "document.querySelectorAll('.ls-pane').length === 0");
  }
  const row = evaluate("document.querySelector('.table-block-title').closest('.ls-block').id");
  const uuid = row.replace(/^ls-block-/, '');
  const selector = `[id="${row}"] .table-block-title`;
  browser('hover', selector);
  browser('wait', '--fn', `getComputedStyle(document.querySelector(${JSON.stringify(selector + ' .ls-title-ghosts')})).opacity === '1'`);
  const geometry = evaluate(`(() => {
    const title = document.querySelector(${JSON.stringify(selector)});
    const rect = title.getBoundingClientRect();
    return {height: rect.height, overflow: getComputedStyle(title).overflow,
      buttons: [...title.querySelectorAll('button')].map(button => {
        const bounds = button.getBoundingClientRect();
        return {width: bounds.width, height: bounds.height, top: bounds.top - rect.top};
      })};
  })()`);
  assert.equal(geometry.height, 32);
  assert.equal(geometry.overflow, 'hidden');
  assert.equal(geometry.buttons.length, 2);
  assert.ok(geometry.buttons.every(button => button.width === 24 && button.height === 24 && button.top === 4));
  browser('hover', selector + ' button[aria-label="Open"]');
  assert.equal(evaluate(`getComputedStyle(document.querySelector(${JSON.stringify(selector + ' .ls-title-ghosts')})).opacity`), '1');
  browser('click', selector + ' button[aria-label="Open"]');
  browser('wait', '--fn', `location.hash.startsWith(${JSON.stringify('#/page/' + uuid)})`);
  assert.equal(evaluate("document.querySelectorAll('.ls-pane').length"), 0,
    'Open must not bubble into the split action');
  browser('open', taskUrl);
  browser('wait', '--fn', `document.querySelector(${JSON.stringify(selector)}) !== null`);
  browser('click', selector + ' button[aria-label="Open as split"]');
  browser('wait', '--fn', "document.querySelectorAll('.ls-pane').length === 2");
  assert.equal(evaluate(`document.querySelector(".ls-pane[data-active='false'] .page-tabs .ls-view-head") !== null`), true,
    'The table must stay visible beside its row');
  browser('click', ".ls-pane[data-active='true'] button[aria-label='Close pane']");
  browser('wait', '--fn', "document.querySelectorAll('.ls-pane').length === 0");
  browser('hover', '#head');
  browser('wait', '--fn', `getComputedStyle(document.querySelector(${JSON.stringify(selector + ' .ls-title-ghosts')})).opacity === '0'`);
});

test('Table titles retain rich editing, cell anchoring and focus after submission', () => {
  open();
  browser('open', `${origin.replace(/#.*$/, '')}#/page/Task`);
  browser('wait', '--fn', "document.querySelector('.page-tabs .ls-view-head') !== null");
  if (!evaluate("document.querySelector('.table-block-title') !== null")) {
    button('New node');
    browser('wait', '--fn', "document.querySelector('.table-block-title') !== null");
  }
  if (evaluate("document.querySelectorAll('.ls-pane').length") === 2) {
    browser('click', ".ls-pane[data-active='true'] button[aria-label='Close pane']");
    browser('wait', '--fn', "document.querySelectorAll('.ls-pane').length === 0");
  }
  const row = evaluate("document.querySelector('.table-block-title').closest('.ls-block').id");
  const selector = `[id="${row}"] .table-block-title`;
  const hash = evaluate('location.hash');
  for (const key of ['Escape', 'Enter']) {
    browser('click', selector);
    browser('wait', '--fn', "document.activeElement === document.querySelector('.ls-table-block .ed-input')");
    const geometry = evaluate(`(() => {
      const title = document.querySelector(${JSON.stringify(selector)});
      const content = document.querySelector('.ls-table-block');
      const popup = document.querySelector('#ls-table-block-editor');
      const editor = content.querySelector('.editor-wrapper');
      const caret = content.querySelector('.ed-caret').getBoundingClientRect();
      const pads = content.querySelectorAll('.ed-pad');
      const end = pads[pads.length - 1].getBoundingClientRect();
      return {top: content.getBoundingClientRect().top - title.getBoundingClientRect().top,
        contentWidth: content.getBoundingClientRect().width,
        editorWidth: editor.getBoundingClientRect().width,
        popupWidth: popup.getBoundingClientRect().width, caretEndGap: caret.left - end.left};
    })()`);
    assert.ok(Math.abs(geometry.top) < 1);
    assert.equal(geometry.contentWidth, 342);
    assert.equal(geometry.editorWidth, 338);
    assert.equal(geometry.popupWidth, 358);
    assert.ok(Math.abs(geometry.caretEndGap) < 1, 'The visible caret must start at the title end');
    browser('press', key);
    browser('wait', '--fn', "document.querySelector('.ls-table-block') === null");
    assert.equal(evaluate('document.activeElement.id'), evaluate(`document.querySelector(${JSON.stringify(selector)}).id`));
    assert.equal(evaluate('location.hash'), hash);
    assert.equal(evaluate("document.querySelectorAll('.ls-pane').length"), 0);
  }
});

test('Rapid table title replacement persists through immediate Enter and reload', () => {
  open();
  browser('open', `${origin.replace(/#.*$/, '')}#/page/Task`);
  browser('wait', '--fn', "document.querySelector('.page-tabs .ls-view-head') !== null");
  if (!evaluate("document.querySelector('.table-block-title') !== null")) {
    button('New node');
    browser('wait', '--fn', "document.querySelector('.table-block-title') !== null");
  }
  if (evaluate("document.querySelectorAll('.ls-pane').length") === 2) {
    browser('click', ".ls-pane[data-active='true'] button[aria-label='Close pane']");
    browser('wait', '--fn', "document.querySelectorAll('.ls-pane').length === 0");
  }
  const row = evaluate("document.querySelector('.table-block-title').closest('.ls-block').id");
  const uuid = row.replace(/^ls-block-/, '');
  const selector = `[id="${row}"] .table-block-title`;
  const original = evaluate(`(async () => (await logseq.api.get_block(${JSON.stringify(uuid)})).content)()`);
  const replace = text => {
    browser('click', selector);
    browser('wait', '--fn', "document.activeElement === document.querySelector('.ls-table-block .ed-input')");
    browser('press', 'Meta+a');
    browser('keyboard', 'type', text);
    browser('press', 'Enter');
    browser('wait', '--fn', "document.querySelector('.ls-table-block .ed-input') === null");
  };
  try {
    for (const text of ['Rapid submit', `${u.yosh} ${u.e_nfd} ${u.jamo} ${u.arabic} ${u.devanagari} ${u.woman_technologist_medium}${u.un_flag}`, `Rapid ${u.cafe_nfc} ${u.chinese} 👋 ` + 'x'.repeat(200)]) {
      replace(text);
      browser('wait', '--fn', `document.querySelector(${JSON.stringify(selector)})?.textContent === ${JSON.stringify(text)}`);
      browser('reload');
      browser('wait', '--fn', `document.querySelector(${JSON.stringify(selector)})?.textContent === ${JSON.stringify(text)}`);
    }
  } finally {
    replace(original);
    browser('wait', '--fn', `(async () => (await logseq.api.get_block(${JSON.stringify(uuid)})).content === ${JSON.stringify(original)})()`);
  }
});

test('Rich title selections cover styled Unicode text across every wrapped row', () => {
  open();
  browser('open', `${origin.replace(/#.*$/, '')}#/page/Task`);
  browser('wait', '--fn', "document.querySelector('.table-block-title') !== null");
  const row = evaluate("document.querySelector('.table-block-title').closest('.ls-block').id");
  const uuid = row.replace(/^ls-block-/, '');
  const selector = `[id="${row}"] .table-block-title`;
  const original = evaluate(`(async () => (await logseq.api.get_block(${JSON.stringify(uuid)})).content)()`);
  browser('click', selector);
  browser('wait', '--fn', "document.activeElement === document.querySelector('.ls-table-block .ed-input')");
  try {
    for (const source of [
      `${u.yosh} **${u.e_nfd}${u.jamo}** ${u.arabic} ${u.devanagari} ${u.woman_technologist_medium}${u.un_flag} with enough words to overflow the entire table column`,
      'A **bold title** 汉字 café 👋 with enough words to overflow the entire table column',
      'A `code` ==marked== 汉字 café 👋 with enough words to overflow the entire table column'
    ]) {
      browser('press', 'Meta+a');
      browser('keyboard', 'type', source);
      browser('wait', '--fn', `document.querySelector('.ed-line').textContent.replaceAll(String.fromCharCode(8203), '') === ${JSON.stringify(source)}`);
      browser('press', 'Meta+a');
      browser('wait', '--fn', "document.querySelectorAll('.ed-sel').length > 0");
      const geometry = evaluate(`(() => {
        const editor = document.querySelector('.block-editor').getBoundingClientRect();
        const selected = [...document.querySelectorAll('.ed-sel')].map(n => n.getBoundingClientRect());
        const textRects = [...document.querySelectorAll('.ed-r:not(.ed-pad)')].flatMap(node => {
          const range = document.createRange(); range.selectNodeContents(node);
          return [...range.getClientRects()].filter(r => r.width > 0 && r.height > 0);
        });
        return {
          rows: new Set(textRects.map(r => Math.round(r.top))).size,
          covered: textRects.every(r => selected.some(s =>
            s.left <= r.left + 1 && s.right >= r.right - 1 &&
            s.top <= r.top + 1 && s.bottom >= r.bottom - 1)),
          contained: selected.every(r => r.left >= editor.left - 1 && r.right <= editor.right + 1 &&
            r.top >= editor.top - 1 && r.bottom <= editor.bottom + 1)
        };
      })()`);
      assert.ok(geometry.rows >= 2, 'The selection fixture must really wrap');
      assert.ok(geometry.covered, 'Every selected text fragment must have its own painted coverage');
      assert.ok(geometry.contained, 'Selection backgrounds must stay inside the edited paragraph');
      browser('press', 'ArrowRight');
      browser('wait', '--fn', "document.querySelectorAll('.ed-sel').length === 0");
    }
  } finally {
    browser('press', 'Meta+a');
    browser('keyboard', 'type', original);
    browser('press', 'Enter');
    browser('wait', '--fn', `(async () => (await logseq.api.get_block(${JSON.stringify(uuid)})).content === ${JSON.stringify(original)})()`);
  }
});

test('Pages tag filters keep live multi-selection and restore reference titles', () => {
  open();
  browser('find','text','Pages','click','--exact');
  browser('wait','--fn',"document.querySelector('[id^=vfilter-]') !== null");
  button('Filter');
  browser('click','[role="menu"] button:has-text("Tags")');
  browser('wait','--fn',"document.querySelector('input[placeholder=Tags]') !== null");
  button('Journal');
  assert.equal(evaluate("document.activeElement === document.querySelector('input[placeholder=Tags]')"),true,'row selection returns focus to search');
  browser('find','role','checkbox','click','--name','Page','--exact');
  assert.equal(evaluate("document.activeElement === document.querySelector('input[placeholder=Tags]')"),true,'checkbox selection returns focus to search');
  browser('fill','input[placeholder=Tags]','Journal');
  browser('press','Enter');
  assert.equal(evaluate("document.querySelector('input[placeholder=Tags]').value"),'Journal','selection preserves the query');
  assert.equal(evaluate("document.activeElement === document.querySelector('input[placeholder=Tags]')"),true,'keyboard selection preserves search focus');
  browser('press','Enter');
  assert.equal(evaluate("document.querySelectorAll('.ls-vf-chip').length"),1,'tag values share one filter');
  assert.equal(evaluate("document.querySelector('input[placeholder=Tags]') !== null"),true,'selection keeps the picker open');
  assert.equal(evaluate("document.querySelector('.ls-vf-chip').textContent.includes('Journal') && document.querySelector('.ls-vf-chip').textContent.includes('Page')"),true,'tag titles render immediately');
  browser('press','Escape');browser('reload');
  browser('wait','--fn',"document.querySelector('.ls-vf-chip')?.textContent.includes('Journal') && document.querySelector('.ls-vf-chip')?.textContent.includes('Page')");
  browser('click','[id^=vchip-value-]');
  browser('wait','--fn',"document.querySelector('input[placeholder=Tags]') !== null");
  assert.equal(evaluate("[...document.querySelectorAll('[role=menu] input[type=checkbox]')].filter(input=>input.checked).length"),2,'reopening restores both selected tags');
  assert.equal(evaluate("getComputedStyle(document.querySelector('input[placeholder=Tags]')).paddingLeft"),'12px','existing value search uses the reference inset');
  assert.equal(evaluate("[...document.querySelectorAll('[role=menu] button')].find(button=>button.textContent==='Empty').getBoundingClientRect().height"),28,'Empty uses the shared small-button height');
  for (const name of ['Journal','Page']) browser('find','role','checkbox','click','--name',name,'--exact');
  assert.equal(evaluate("document.querySelectorAll('.ls-vf-chip').length"),1,'editing to an empty set preserves the clause');
  assert.equal(evaluate("document.querySelector('[id^=vchip-value-]').textContent"),'All');
  button('Empty');
  assert.equal(evaluate("document.querySelector('[id^=vchip-value-]').textContent"),'Empty');
  assert.equal(evaluate("document.querySelector('input[placeholder=Tags]') !== null"),true,'Empty keeps the existing-value editor open');
  browser('press','Escape');
  browser('wait','--fn',"document.querySelector('input[placeholder=Tags]') === null");
  const chips=evaluate("[...document.querySelector('.ls-vf-chip').querySelectorAll('button')].map(button=>({height:button.getBoundingClientRect().height,font:getComputedStyle(button).fontSize}))");
  assert.ok(chips.every(control=>control.height===28),'filter controls retain the reference height');
  assert.equal(evaluate("document.querySelector('.ls-vf-chip button[aria-label=Delete]').getBoundingClientRect().width"),26,'Delete retains its compact reference width');
  assert.ok(chips.slice(0,3).every(control=>control.font==='12px'),'filter labels retain the reference typography');
  browser('click','.ls-vf-chip button[aria-label=Delete]');
  browser('wait','--fn',"document.querySelector('.ls-vf-chip') === null");
});

test('Page name filters retain rapid input, persist Unicode and normalize operator changes', () => {
  open();
  browser('find','text','Pages','click','--exact');
  browser('wait','--fn',"document.querySelector('[id^=vfilter-]') !== null");
  button('Filter');
  browser('click','[role=menu] button:has-text("Page name")');
  browser('wait','--fn',"document.querySelector('[id^=vchip-input-]') !== null");
  browser('type','[id^=vchip-input-]','x'.repeat(200));
  assert.equal(evaluate("document.querySelector('[id^=vchip-input-]').value"),'x'.repeat(200));
  for (const query of [u.cafe_chinese_grin, `${u.rare_nfd} ${u.arabic} ${u.jamo} ${u.woman_technologist_medium}${u.un_flag}`]) {
    browser('fill','[id^=vchip-input-]',query);
    browser('wait','--fn',"[...document.querySelectorAll('button')].some(button=>button.textContent.trim()==='All')");
    browser('reload');
    browser('wait','--fn',`document.querySelector('[id^=vchip-input-]')?.value === ${JSON.stringify(query)}`);
  }
  browser('click','[id^=vchip-op-]');
  browser('find','role','menuitem','click','--name','is','--exact');
  browser('wait','--fn',"document.querySelector('[id^=vchip-input-]') === null && document.querySelector('[id^=vchip-value-]')?.textContent === 'All'");
  browser('click','.ls-vf-chip button[aria-label=Delete]');
  browser('wait','--fn',"document.querySelector('.ls-vf-chip') === null");
});

test('Pages value filters open and apply both empty-value actions', () => {
  open();
  browser('find','text','Pages','click','--exact');
  browser('wait','--fn',"document.querySelector('[id^=vfilter-]') !== null");
  for (const action of ['Is Empty','Is Not Empty']) {
    button('Filter');
    browser('click','[role="menu"] button:has-text("Tags")');
    browser('wait','--fn',"document.querySelector('input[placeholder=Tags]') !== null");
    button(action);
    browser('wait','--fn',"document.querySelector('.ls-vf-chip') !== null && document.querySelector('input[placeholder=Tags]') === null");
    browser('click','.ls-vf-chip button[aria-label=Delete]');
    browser('wait','--fn',"document.querySelector('.ls-vf-chip') === null");
  }
});

test('dock resize handle overlays its pane without reserving content width', () => {
  open();
  const measure = () => evaluate(`(${measureDockGeometry.toString()})(document)`);
  if (measure()[0].closed) button('Toggle left sidebar');
  browser('wait', '350');
  for (let toggle = 0; toggle < 2; toggle++) {
    assertDockGeometry(measure());
    button('Toggle left sidebar');
    browser('wait', '350');
  }
  assertDockGeometry(measure());
});

const openHelp = () => {
  button('More');
  browser('find', 'role', 'menuitem', 'click', '--name', 'Help', '--exact');
  browser('wait', '--fn', "!!document.querySelector('#hm-handbook,#handbook-panel')");
  assert.equal(evaluate("document.querySelector('#help-menu-trigger') === null"), true);
};

test('Help copies the displayed version and revision without navigating', () => {
  browser('set', 'viewport', '1024', '720');
  open();
  openHelp();
  const version = '#hm-copy-version';
  browser('wait', '--fn', "!!document.querySelector('#hm-copy-version')");
  const lines = evaluate("Array.from(document.querySelectorAll('#hm-copy-version, #hm-revision'), el => el.innerText.trim())");
  assert.ok(lines.length === 1 || lines.length === 2);
  assert.match(lines[0], /^Logseq .+/);
  if (lines.length > 1) assert.match(lines[1], /^Revision: .+/);
  evaluate(`(() => {
    Object.defineProperty(navigator, 'clipboard', {configurable: true, value: {
      writeText: async value => { window.copiedBuild = value; }
    }});
    return true;
  })()`);
  browser('click', version);
  browser('wait', '--fn', "typeof window.copiedBuild === 'string'");
  assert.equal(evaluate('window.copiedBuild'), lines.join('\n'));
  const icon = name => browser('wait', '--fn',
    `document.querySelector('#hm-copy-version [data-name]')?.dataset.name === 'app:${name}'`);
  icon('check');
  evaluate(`(() => {
    navigator.clipboard.writeText = () => new Promise((_, reject) => { window.denyCopy = reject; });
    return true;
  })()`);
  browser('click', version);
  icon('copy');
  evaluate("(() => { window.denyCopy(new Error('denied')); return true; })()");
  browser('wait', '--fn', "document.body.innerText.includes('Could not copy version information.')");
  assert.equal(evaluate("!!document.querySelector('#hm-notes')"), true);
  evaluate("delete navigator.clipboard");
  const label = evaluate("document.querySelector('#hm-copy-version').getAttribute('aria-label')");
  for (const line of lines) assert.ok(label.includes(line));
});

test('Help reports an unavailable clipboard', () => {
  open();
  openHelp();
  evaluate("(() => { Object.defineProperty(navigator, 'clipboard', {configurable: true, value: undefined}); return true; })()");
  browser('click', '#hm-copy-version');
  browser('wait', '--fn', "document.body.innerText.includes('Could not copy version information.')");
  evaluate("delete navigator.clipboard");
});

test('Help opens complete shortcut content in a dialog', () => {
  browser('set', 'viewport', '1280', '720');
  open();
  openHelp();
  browser('wait', '--fn', "!!document.querySelector('.ls-pane #hm-handbook')");
  const labels = evaluate(`[...document.querySelectorAll('#help-resources button')].map(b => b.getAttribute('aria-label'))`);
  assert.deepEqual(labels, ['Handbook', 'Keyboard shortcuts', 'Documentation', 'Bug report',
    'Feature request', 'Submit feedback', 'Ask the community', 'Support forum', 'Release notes']);
  assert.equal(evaluate("document.querySelector('#hm-notes').getBoundingClientRect().bottom < innerHeight"), true);
  assert.equal(evaluate("!!document.querySelector('#handbook-panel')"), false);
  button('Keyboard shortcuts');
  browser('wait', '--fn', "document.querySelector('.cp__shortcut-page') !== null");
  assertShortcutHelp(evaluate(`(${measureShortcutHelp.toString()})(document)`));
  browser('wait', '--fn', `document.fonts.status === "loaded" && !!document.querySelector('.cp__shortcut-page .katex') && !!document.querySelector('.cp__shortcut-page pre code[data-highlighted="yes"]')`);
  assertShortcutTableLayout(evaluate(`(${measureShortcutTableLayout.toString()})(document)`), shortcutHelpDesktopReference);
  browser('press', 'Escape');
  browser('wait', '--fn', "document.querySelector('.cp__shortcut-page') === null");
  paneAction(activePane, 'close');
  waitSplit(`${settled} && !document.querySelector('#handbook-panel,#hm-handbook')`);
});

const serveHandbookCatalog = catalog => {
  evaluate(`(() => {
    const fetch = window.fetch.bind(window);
    window.fetch = (url, options) => (url.url ?? String(url)) === "https://docs.logseq.com/db/handbooks.edn"
      ? Promise.resolve(new Response(${JSON.stringify(catalog)}))
      : fetch(url, options);
    return true;
  })()`);
};

const installHandbookCatalog = () => {
  const steps = '<p>Follow the sync instructions.</p>'.repeat(25);
  const catalog = `{:title "logseq Handbook" :popular-topics ["start/intro" "sync/setup"]
    :children [{:key "start" :title "Getting started" :children [
      {:key "start/intro" :title "The only features you need to get started with Logseq"
       :description "A brief look at Logseq’s core features: blocks, pages, and references."
       :cover "media/references.webp"
       :content "<p>Links</p><video src='media/link.mp4'></video><p>Tasks</p><video src='media/task.mp4'></video><p>Next</p>"}
      {:key "start/blocks" :title "Fundamental 1: Blocks" :content "<p>Fundamental 1: Write a block.</p>"}
      {:key "start/journal" :title "Journals" :content "<p><code>#hashtag</code> <code>[[double brackets]]</code></p>"}]}
    {:key "sync" :title "Sync" :children [
      {:key "sync/setup" :title "How to enable Logseq Sync" :cover "media/backup.webp"
       :description "Learn how to enable the Sync feature and register your Logseq account."
       :content "<h2 id='setup'>Setup</h2>${steps}<h2 id='devices'>Devices</h2>${steps}"}]}]}`;
  serveHandbookCatalog(catalog);
};

const openStandaloneHandbook = t => {
  // Exercise the standalone Handbook when the core layout plugin is off.
  const toggleLayout = () => {
    openSettings();
    button('Core plugins');
    browser('find','role','switch','click','--name','Workspace layout','--exact');
    button('Close');
  };
  toggleLayout();
  t.after(() => {
    browser('set', 'viewport', '1280', '720');
    if (evaluate("!!document.querySelector('#handbook-panel')")) browser('click', '#handbook-close');
    toggleLayout();
  });
  openHelp();
};

test('Handbook searches text and shortcuts, jumps between sections and confirms practice imports', t => {
  open();
  const media = [
    "<p><code>logseq query -g sample-personal --query '[:find ?title :where [?p :block/name ?title]]'</code></p>",
    "<p><a href='https://docs.logseq.com/db/media/link.mp4'>Link a journal entry and find the original note on its project page · 0:14 · MP4</a></p>",
    "<p><img src='media/references.webp' alt='A journal reference'></p>",
  ].join('');
  const paragraphs = '<p>Compare a recorded passage.</p>'.repeat(24);
  const catalog = `{:title "Handbook" :popular-topics ["examples/student"]
    :children [{:key "examples" :title "Examples" :children [
      {:key "examples/student" :title "Review a lecture" :aliases ["mod+shift+p"]
       :content "<h2 id='one'>First</h2>${media}${paragraphs}<h3 id='two'>Second</h3>${paragraphs}"}]}]}`;
  serveHandbookCatalog(catalog);
  openStandaloneHandbook(t);
  browser('fill', '#handbook-search', 'recorded passage');
  browser('wait', '--fn', "document.querySelector('#handbook-panel').textContent.includes('Review a lecture')");
  browser('fill', '#handbook-search', 'Ctrl+Shift+P');
  browser('press', 'Enter');
  browser('set', 'viewport', '380', '800');
  browser('wait', '--fn', "document.querySelector('#handbook-scroll img')?.naturalWidth > 0");
  assert.equal(evaluate(`(() => {
    const root = document.querySelector('#handbook-scroll');
    const video = root.querySelector('a[href$=".mp4"]');
    const code = root.querySelector('code');
    return root.clientWidth < 330 && root.scrollWidth === root.clientWidth &&
      [code, video, root.querySelector('img')].every(el => el?.getBoundingClientRect().width > 0) &&
      code.getBoundingClientRect().height > 30 && video.getBoundingClientRect().height > 30 &&
      getComputedStyle(video).pointerEvents !== 'none';
  })()`), true, 'Commands, video links and screenshots fit a narrow Handbook');
  browser('set', 'viewport', '1280', '720');
  browser('click', '#handbook-contents');
  browser('press', 'Escape');
  browser('wait', '--fn', "document.activeElement.id === 'handbook-contents' && !document.querySelector('#handbook-jump-two')");
  for (const id of ['two', 'one']) {
    browser('click', '#handbook-contents');
    browser('focus', '#handbook-jump-' + id);
    browser('press', 'Enter');
    browser('wait', '--fn', `Math.abs(document.querySelector('#handbook-section-${id}').getBoundingClientRect().top -
      document.querySelector('#handbook-scroll').getBoundingClientRect().top) < 2`);
    assert.equal(evaluate('document.activeElement.id'), 'handbook-section-' + id);
  }
  clickInView('#handbook-practice');
  browser('wait', '--fn', "[...document.querySelectorAll('input')].some(input => input.value === 'Practice - Student')");
  browser('press', 'Escape');
});

test('Handbook preserves dashboard geometry, search focus and embedded media', t => {
  browser('set', 'viewport', '1280', '720');
  open();
  button('More');
  browser('find', 'role', 'menuitem', 'click', '--name', 'Appearance', '--exact');
  clickInView('#scheme-light');
  button('Logseq classic color');
  browser('press', 'Escape');
  installHandbookCatalog();
  openStandaloneHandbook(t);
  browser('wait', '--fn', "document.querySelector('#handbook-search') !== null && [...document.querySelectorAll('.cp__handbooks-popup img')].length === 2 && [...document.querySelectorAll('.cp__handbooks-popup img')].every(image=>image.complete && image.naturalWidth>0)");
  browser('find', 'role', 'heading', 'click', '--name', 'Help', '--exact');
  const measure = () => evaluate(`(${measureHandbook.toString()})(document)`);
  waitForSettingsSurface('#handbook-panel');
  const actual = measure();
  assertHandbook(actual, handbookDesktopReference);
  assertHandbookSearch(actual, handbookDesktopReference);
  assertHandbookImages(actual, handbookDesktopReference);
  assertHandbookCategoryContent(evaluate(`(${measureHandbookCategoryContent.toString()})(document)`),handbookCategoryContentReference);
  const paint = () => evaluate(`(${measureHandbookSearchPaint.toString()})(document)`);
  browser('click', '#handbook-search');
  assertHandbookSearchPaint(paint(), handbookSearchPaintReference.light.focused);
  browser('fill', '#handbook-search', 'sync');
  browser('press', 'Tab');
  assertHandbookSearchPaint(paint(), handbookSearchPaintReference.light.focused);
  browser('press', 'Enter');
  assertHandbookCleared(measure());
  for (const theme of ['dark','light']) {
    browser('press', 'Tab');
    browser('press', 't');browser('press', 't');
    assertHandbookSearchPaint(paint(), handbookSearchPaintReference[theme].blurred);
    browser('click', '#handbook-search');
    assertHandbookSearchPaint(paint(), handbookSearchPaintReference[theme].focused);
  }
  for (const width of [1,32,63,64,80,1280]) {
    browser('set', 'viewport', String(width), '720');
    browser('wait', '--fn', `Number.parseFloat(document.querySelector('.cp__handbooks-popup').style.width) === ${Math.min(420,Math.max(0,width-64))}`);
    assert.equal(evaluate("document.activeElement === document.querySelector('#handbook-search')"),true,'resize preserves search focus');
  }
  browser('find','role','button','click','--name','The only features you need to get started with Logseq','--exact');
  browser('wait','--fn',"document.querySelectorAll('.cp__handbooks-popup video').length === 2 && [...document.querySelectorAll('.cp__handbooks-popup video')].every(video=>video.readyState>=1)");
  assertHandbookArticle(evaluate(`(${measureHandbookArticle.toString()})(document)`),handbookIntroductionArticleReference);
  assertHandbookArticleHeader(evaluate(`(${measureHandbookArticleHeader.toString()})(document)`),handbookArticleHeaderReference);
  clickInView('#handbook-panel button[aria-label="Next chapter"]');
  browser('wait','--fn',"document.querySelector('.cp__handbooks-popup').textContent.includes('Fundamental 1:') && [...document.querySelectorAll('.cp__handbooks-popup video')].every(video=>video.readyState>=1)");
  clickInView('#handbook-panel button[aria-label="Next chapter"]');
  browser('wait','--fn',"document.querySelectorAll('.cp__handbooks-popup code').length === 2");
  assertHandbookArticle(evaluate(`(${measureHandbookArticle.toString()})(document)`),handbookJournalsArticleReference);
  browser('press','Escape');
  browser('wait', '--fn', "document.querySelector('#handbook-panel') === null");
});

test('Help opens the diagnostic page and its resettable clipboard tool', () => {
  browser('set', 'viewport', '1280', '720');
  open();
  const splits=evaluate(`(${measureDockGeometry.toString()})(document)`);
  if (splits[0].closed) button('Toggle left sidebar');
  button('More');
  browser('find', 'role', 'menuitem', 'click', '--name', 'Appearance', '--exact');
  clickInView('#scheme-light');
  button('Logseq classic color');
  browser('press', 'Escape');
  openHelp();
  browser('wait', '--fn', "!!document.querySelector('#hm-bug')");
  button('Bug report');
  browser('wait', '--fn', "document.querySelector('.cp__bug-report-reporter') !== null");
  assertBugReport(evaluate(`(${measureBugReport.toString()})(document)`),bugReportDesktopReference);
  button('Clipboard helper');
  assertClipboardInspector(evaluate(`(${measureClipboardInspector.toString()})(document)`));
  button('Go back');
  assertBugReport(evaluate(`(${measureBugReport.toString()})(document)`),bugReportDesktopReference);
  button('Clipboard helper');
  browser('reload');
  browser('wait', '--fn', "document.querySelector('#clipboard-inspector-input') !== null");
  assertClipboardInspector(evaluate(`(${measureClipboardInspector.toString()})(document)`));
  button('Go back');
  middleClick('.ls-tab-strip [aria-current=page]');
  waitSplit(`${settled} && !!document.querySelector('#hm-handbook')`);
  paneAction(activePane, 'close');
  waitSplit(`${settled} && !document.querySelector('#handbook-panel,#hm-handbook')`);
  if (splits[0].closed) button('Toggle left sidebar');
});

test('Import keeps shared typography, theme and option geometry', () => {
  open();
  button('More');
  browser('find', 'role', 'menuitem', 'click', '--name', 'Appearance', '--exact');
  clickInView('#scheme-light');
  button('Logseq classic color');
  browser('press', 'Escape');
  button('More');
  browser('find', 'role', 'menuitem', 'click', '--name', 'Import', '--exact');
  browser('wait', '--fn', "document.querySelector('#import-options') !== null");
  browser('wait', '--fn', "[...document.querySelectorAll('#import-choices img')].every(img => img.complete)");
  assertImportView(evaluate(`(${measureImportView.toString()})(document.querySelector('#importer'))`), {
    text: 'rgb(23, 23, 23)', muted: 'rgb(111, 111, 111)',
  });
});

test('export dialog keeps theme typography and card-relative close placement', () => {
  open();
  button('More');
  browser('find', 'role', 'menuitem', 'click', '--name', 'Appearance', '--exact');
  clickInView('#scheme-light');
  button('Logseq classic color');
  browser('press', 'Escape');
  button('More');
  browser('find', 'role', 'menuitem', 'click', '--name', 'Export graph', '--exact');
  browser('wait', '--fn', "document.querySelector('.ls-dialog-export-graph')?.getAnimations().every(a => a.playState === 'finished') === true");
  const measurement = evaluate(`(${measureTransferDialog.toString()})(document.querySelector('.ls-dialog-export-graph'))`);
  assertDialogCloseGeometry(measurement);
  assertExportTypography(measurement, {
    title: 'rgb(23, 23, 23)', description: 'rgb(111, 111, 111)',
  });
  browser('press', 'Escape');
});

test('graph switch keeps the shared trailing indicator geometry', () => {
  openWithSidebar();
  assertGraphSwitch(evaluate(`(${measureGraphSwitch.toString()})(document.querySelector('.cp__graphs-selector > .item'))`));
});

test('web chrome omits native-only performance controls', () => {
  open();
  assert.equal(evaluate("document.querySelector('[aria-label=\"dialog\"]') === null"), true);
});

test('graph switch focuses its first action so Enter opens graph creation', () => {
  openWithSidebar();
  browser('click', '.cp__graphs-selector > .item');
  browser('wait', '--fn', "document.activeElement?.textContent === 'Create db graph'");
  browser('press', 'Enter');
  browser('wait', '--fn', "document.querySelector('#ls-dialog-title-new-graph') !== null");
  assert.equal(evaluate("document.activeElement?.tagName"), 'INPUT');
  browser('press', 'Escape');
});

test('graph menu Escape returns focus through the popup lifecycle', () => {
  openWithSidebar();
  browser('click', '.cp__graphs-selector > .item');
  browser('wait', '--fn', "document.activeElement?.textContent === 'Create db graph'");
  browser('press', 'Escape');
  browser('wait', '--fn', "document.activeElement === document.querySelector('.cp__graphs-selector > .item')");
  assert.equal(evaluate("document.querySelector('.repos-list[data-open]') === null"), true);
});

test('table property pickers retain shared paint and full-sized rows while filtering', () => {
  open();
  browser('click', '.all-pages-nav .item');
  browser('wait', '--fn', "document.querySelector('[aria-label=\"Select row\"]') !== null");
  browser('click', '[aria-label="Select row"]:first-of-type');
  button('Set property');
  browser('wait', '--fn', "document.querySelector('.ls-property-dialog .lui-list-item') !== null");
  assertPropertyPicker(evaluate(`(${measurePropertyPicker.toString()})()`));
  browser('fill', '.ls-property-dialog input', 'Priority');
  browser('wait', '--fn', "document.querySelector('.ls-property-dialog .lui-list-item')?.textContent === 'Priority'");
  assertPropertyPicker(evaluate(`(${measurePropertyPicker.toString()})()`));
  browser('press', 'Enter');
  browser('wait', '--fn', "document.querySelector('.ls-property-dialog')?.textContent.includes('Urgent') === true");
  browser('press', 'Escape');
  browser('wait', '--fn', "document.querySelector('.ls-property-dialog') === null");
  browser('click', '[aria-label="Select all"]');
});

test('empty overlay chrome passes pointers through after popup and modal dismissal', () => {
  open();
  browser('errors', '--clear');
  if (evaluate("document.querySelector('#left-sidebar').getBoundingClientRect().width") === 0) {
    button('Toggle left sidebar');
  }
  browser('click', '.all-pages-nav .item');
  browser('wait', '--fn', "document.querySelector('[id^=vsort-]') !== null");
  const verify = selector => assertControlHits(evaluate(
    `(${measureControlHits.toString()})(${JSON.stringify(selector)})`,
  ));
  const main = '.view-actions button, .ls-view-tab';
  for (let cycle = 0; cycle < 2; cycle += 1) {
    verify(main);
    button('Sort groups by');
    browser('wait', '--fn', "document.querySelector('.ls-sort-order') !== null");
    verify('.ls-sort-order, .ls-sort-x, .ls-sort-delete');
    browser('click', '.ls-sort-order');
    browser('wait', '--fn', "document.querySelectorAll('.ls-sort-option').length === 2");
    verify('.ls-sort-option');
    browser('press', 'Escape');
    browser('wait', '--fn', "document.querySelector('.ls-sort-option') === null");
    browser('press', 'Escape');
    browser('wait', '--fn', "document.querySelector('.ls-sort-order') === null");
    verify(main);
    openSettings();
    browser('wait', '--fn', "document.querySelector('[role=dialog] button') !== null");
    verify('[role=dialog] button[aria-label=Close]');
    assert.ok(evaluate(`(${measureControlHits.toString()})(${JSON.stringify(main)})`)
      .every(control => !control.receivesPointer), 'The modal must still block background controls');
    button('Close');
    browser('wait', '--fn', "document.querySelector('[role=dialog]') === null");
    verify(main);
  }
  assert.equal(browser('errors'), '');
});

const appendBlock = text => {
  evaluate("document.querySelector('.block-add-button').scrollIntoView({block:'center'})");
  browser('click', '.block-add-button');
  browser('wait', '--fn', "document.querySelector('.ed-input') !== null");
  const uuid = evaluate("document.querySelector('.ed-input').getAttribute('data-block-id')");
  browser('keyboard', 'type', text);
  return uuid;
};

const middleClick = selector => evaluate(`document.querySelector('${selector}').dispatchEvent(
  new MouseEvent('auxclick', {button: 1, bubbles: true, cancelable: true}))`);

test('middle-click opens one workspace and closes it from the tab strip', () => {
  open();
  const tab = '.ls-tab-strip [data-workspace-id]';
  const count = () => evaluate(`document.querySelectorAll('${tab}').length`);
  const newTabCount = () => evaluate("document.querySelectorAll('.ls-tab-strip #ws-new').length");
  assert.equal(count(), 0);
  assert.equal(newTabCount(), 0);
  const uuid = appendBlock('See [[Wheel fixture]]');
  browser('press', 'Escape');
  const ref = `#ls-block-${uuid} a.page-ref`;
  browser('wait', '--fn', `document.querySelector('${ref}') !== null`);
  const checkOpenAndClose = (selector, title) => {
    assert.equal(middleClick(selector), false, 'Cancel the browser default for an in-app target');
    browser('wait', '--fn', `document.querySelectorAll('${tab}').length === 2`);
    assert.equal(newTabCount(), 1);
    const opened = `${tab}[data-tooltip="${title}"]`;
    browser('wait', '--fn', `document.querySelector('${opened}') !== null`);
    middleClick(opened);
    browser('wait', '--fn', `document.querySelectorAll('${tab}').length === 0`);
    assert.equal(newTabCount(), 0);
    browser('wait', '--fn', `document.querySelector('${ref}') !== null`);
  };
  checkOpenAndClose(ref, 'Wheel fixture');
  browser('click', '#search-button');
  browser('fill', '.cp__cmdk-search-input', 'Wheel fixture');
  const result = `[data-cmdk-item][data-item-key*="${uuid}"]`;
  browser('wait', '--fn', `document.querySelector('${result}') !== null`);
  checkOpenAndClose(result, 'See Wheel fixture');
});

// Cards and shrinking pages are copies outside the canvas.
const splitPanes = '#pane-canvas .ls-pane';
const splitDivider = '.ls-pane-divider';
const activePane = '#pane-canvas .ls-pane[data-active="true"]';
const otherPane = '#pane-canvas .ls-pane[data-active="false"]';
const paneAction = (pane, action) => browser('click', pane + ' [id^="pane-"][id$="-' + action + '"]');
const paneTitle = pane => "document.querySelector('" + pane + " [id^=\"pane-\"][id$=\"-title\"]')?.textContent.trim()";
const waitSplit = condition => browser('wait', '--fn', condition);
// Panes mount in creation order. Read them as they appear on screen.
const panesInOrder = `[...document.querySelectorAll('#pane-canvas .ls-pane')].sort((a, b) =>
  a.getBoundingClientRect().x - b.getBoundingClientRect().x)`;
const paneTitles = `${panesInOrder}.map(p => p.querySelector('[id$="-title"]').textContent.trim())`;
const showsPanes = names => `${settled} && JSON.stringify(${paneTitles}) === '${JSON.stringify(names)}'`;
const settled = "!document.querySelector('.ls-pane-motion > *, .ls-pane-plates > *, .ls-pane-actors > *')";
const visitPage = name => {
  evaluate(`location.hash = '#/page/${name}'`);
  waitSplit(`document.querySelector('.ls-page-title')?.textContent.includes('${name}')`);
};
const center = selector => evaluate(`(() => {
  const {x, y, width, height} = document.querySelector('${selector}').getBoundingClientRect();
  return [Math.round(x + width / 2), Math.round(y + height / 2)];
})()`);
const workspaceAction = (name, tab = '.ls-tab-strip [data-workspace-id]', edge = false) => {
  const {x, y, width, height} = evaluate(`document.querySelector('${tab}').getBoundingClientRect().toJSON()`);
  browser('mouse', 'move', String(Math.round(x + (edge ? 5 : width / 2))), String(Math.round(y + height / 2)));
  browser('mouse', 'down', 'right');
  browser('mouse', 'up', 'right');
  browser('find', 'text', name, 'click', '--exact');
};
const pickSplit = name => {
  browser('click', '#split-add');
  const field = 'input[id^=split-search-]';
  browser('fill', field, name);
  waitSplit(`document.querySelector('[id^=split-result-]')?.innerText.trim().startsWith('${name}')`);
  browser('press', 'Enter');
  waitSplit(`${settled} && ${paneTitle(activePane)} === '${name}'`);
};
const dragTo = (from, ...points) => {
  const move = ([x, y]) => browser('mouse', 'move', String(x), String(y));
  move(from);
  browser('mouse', 'down');
  points.forEach(move);
};

test('split panes open beside the focused pane, scroll when narrow and return after reload', () => {
  open();
  browser('set', 'viewport', '1280', '720');
  if (evaluate("document.querySelector('#left-sidebar')?.classList.contains('is-open') === true"))
    button('Toggle left sidebar');
  visitPage('Property');
  browser('click', '#split-add');
  waitSplit("document.querySelector('input[id^=split-search-]') !== null");
  browser('press', 'Escape');
  waitSplit("!document.querySelector('input[id^=split-search-]') && document.activeElement.id === 'split-add'");
  pickSplit('Task');
  pickSplit('Contents');
  waitSplit(showsPanes(['Property', 'Task', 'Contents']));
  assert.ok(evaluate(`${panesInOrder}.every(p => Math.abs(p.clientWidth - ${panesInOrder}[0].clientWidth) <= 2)`));
  browser('set', 'viewport', '700', '720');
  const visible = `(() => {
    const pane = document.querySelector('${activePane}')?.getBoundingClientRect();
    const port = document.querySelector('#workspace-panes')?.getBoundingClientRect();
    return pane && port && pane.left >= port.left - 1 && pane.right <= port.right + 1;
  })()`;
  waitSplit(visible);
  waitSplit(`${panesInOrder}.every(p => p.clientWidth >= 317)`);
  browser('reload');
  waitSplit(`${showsPanes(['Property', 'Task', 'Contents'])} && ${visible}`);
  paneAction(activePane, 'close');
  waitSplit(`${showsPanes(['Property', 'Task'])} && ${paneTitle(activePane)} === 'Task'`);
  browser('set', 'viewport', '1280', '720');
  workspaceAction('Separate tabs');
  const tab = '.ls-tab-strip [data-workspace-id]';
  waitSplit(`document.querySelectorAll('${tab}').length === 2 && !document.querySelector('.ls-pane')`);
  middleClick(tab);
  waitSplit(`document.querySelectorAll('${tab}').length === 1`);
  evaluate("location.hash = '#/journals'");
  waitSplit("document.querySelector('.block-add-button') !== null && !document.querySelector('[data-workspace-id]')");
});

test('panes reorder by their handle, leave as a tab and come back as a pane', () => {
  open();
  browser('set', 'viewport', '1280', '720');
  visitPage('Property');
  pickSplit('Task');
  const grip = `${otherPane} .ls-pane-grip`;
  const start = center(grip);
  dragTo(start, [start[0] + 30, start[1] + 40], [900, 300], [1000, 320]);
  waitSplit("document.querySelector('.ls-pane-card') !== null");
  assert.deepEqual(evaluate(paneTitles).length, 2, 'The dragged pane keeps its document mounted');
  browser('mouse', 'up');
  waitSplit(`${showsPanes(['Task', 'Property'])} && ${paneTitle(activePane)} === 'Property'`);

  // Escape puts the pane back.
  const again = center(`${activePane} .ls-pane-grip`);
  dragTo(again, [again[0] - 30, again[1] + 40], [200, 300]);
  waitSplit("document.querySelector('.ls-pane-card') !== null");
  browser('press', 'Escape');
  browser('mouse', 'up');
  waitSplit(showsPanes(['Task', 'Property']));

  const out = center(`${activePane} .ls-pane-grip`);
  dragTo(out, [out[0] - 30, out[1] + 40], [500, 120], [420, 24], [421, 24]);
  waitSplit("getComputedStyle(document.querySelector('.ls-pane-card-tab')).opacity > 0.9");
  browser('mouse', 'up');
  const tab = '.ls-tab-strip [data-workspace-id]';
  waitSplit(`${settled} && !document.querySelector('.ls-pane') && document.querySelectorAll('${tab}').length === 2`);
  assert.equal(evaluate(`document.querySelector('${tab}[aria-current=page]').innerText.trim()`), 'Property');

  const from = center(`${tab}[aria-current=page]`);
  dragTo(from, [from[0] + 2, from[1] + 12], [from[0] + 10, 90]);
  waitSplit("document.querySelector('.ls-pane-card') !== null && document.querySelector('.ls-single-canvas, #pane-canvas') !== null");
  browser('mouse', 'move', '200', '300');
  browser('mouse', 'move', '210', '310');
  browser('mouse', 'up');
  waitSplit(`${showsPanes(['Property', 'Task'])} && document.querySelectorAll('${tab}').length === 1`);
  paneAction(activePane, 'close');
  waitSplit(`${settled} && !document.querySelector('.ls-pane')`);
  evaluate("location.hash = '#/journals'");
});

test('Help uses pane history and restores its article from the menu', () => {
  open();
  browser('set', 'viewport', '1280', '720');
  visitPage('Property');
  installHandbookCatalog();
  openHelp();
  waitSplit(`${settled} && !!document.querySelector('#hm-handbook')`);
  button('Handbook');
  waitSplit(`${settled} && !!document.querySelector('#handbook-search')`);
  paneAction(activePane, 'back');
  waitSplit("!!document.querySelector('#hm-handbook')");
  paneAction(activePane, 'forward');
  waitSplit("!!document.querySelector('#handbook-search')");
  assert.equal(evaluate("!!document.querySelector('#handbook-header')"), false);
  const iconOffsets = () => evaluate(`(() => {
    const input = document.querySelector('#handbook-search');
    const center = ({top, height}) => top + height / 2;
    const middle = center(input.getBoundingClientRect());
    return [...input.parentElement.querySelectorAll('svg')].map(icon =>
      center(icon.getBoundingClientRect()) - middle);
  })()`);
  assert.deepEqual(iconOffsets(), [0], 'search icon is centered in the empty field');
  browser('fill', '#handbook-search', 'sync');
  assert.deepEqual(iconOffsets(), [0, 0], 'search and clear icons stay centered while typing');
  browser('press', 'Enter');
  const article = "!!document.querySelector('#handbook-copy-link')";
  waitSplit(article);
  browser('click', '#handbook-contents');
  browser('click', '#handbook-jump-devices');
  waitSplit(`Math.abs(document.querySelector('#handbook-section-devices').getBoundingClientRect().top -
    document.querySelector('#handbook-panel .ls-pane-scroll').getBoundingClientRect().top) < 2`);
  assert.equal(evaluate('document.activeElement.id'), 'handbook-section-devices');
  paneAction(activePane, 'minimize');
  waitSplit(`${settled} && !!document.querySelector('.ls-pane-thumb[aria-label="Help"]')`);
  openHelp();
  waitSplit(`${settled} && ${article} && !document.querySelector('#pane-folds')`);
  paneAction(activePane, 'back');
  waitSplit("document.querySelector('#handbook-search')?.value === 'sync'");
  paneAction(activePane, 'forward');
  waitSplit(article);
  paneAction(activePane, 'close');
  waitSplit(`${settled} && !document.querySelector('#handbook-panel,#hm-handbook')`);
});

test('Handbook section jumps keep focus and scroll in their own pane', () => {
  open();
  browser('set', 'viewport', '1440', '800');
  visitPage('Property');
  installHandbookCatalog();
  const openArticle = () => {
    openHelp();
    button('Handbook');
    waitSplit(`${settled} && !!document.querySelector('#handbook-search')`);
    browser('fill', '#handbook-search', 'sync');
    browser('press', 'Enter');
    waitSplit(`${settled} && !!document.querySelector('#handbook-contents')`);
  };
  openArticle();
  workspaceAction('Separate tabs');
  const tab = '.ls-tab-strip [data-workspace-id]';
  waitSplit(`${settled} && document.querySelectorAll('${tab}').length === 2 && !document.querySelector('.ls-pane')`);
  browser('click', tab + '[data-tooltip="Property"]');
  waitSplit("!!document.querySelector('.ls-page-title')");
  openArticle();
  workspaceAction('Open as split', tab + '[data-tooltip="Help"]');
  waitSplit(`${settled} && document.querySelectorAll('#handbook-contents').length === 2`);
  const pane = evaluate("[...document.querySelectorAll('#handbook-contents')][1].closest('.ls-pane').id");
  const scope = '#' + pane;
  browser('click', scope + ' #handbook-contents');
  browser('press', 'Escape');
  waitSplit(`document.activeElement === document.querySelector('${scope} #handbook-contents') &&
    !document.querySelector('#handbook-jump-devices')`);
  browser('click', scope + ' #handbook-contents');
  browser('click', scope + ' #handbook-jump-devices');
  waitSplit(`document.activeElement === document.querySelector('${scope} #handbook-section-devices')`);
  assert.equal(evaluate("document.querySelector('#handbook-panel .ls-pane-scroll').scrollTop"), 0);
  paneAction(scope, 'close');
  waitSplit(`${settled} && document.querySelectorAll('#handbook-contents').length === 1`);
  paneAction('.ls-pane:has(#handbook-panel)', 'close');
  waitSplit(`${settled} && !document.querySelector('.ls-pane')`);
});

test('minimized panes overlay the bottom right and retain their visit', () => {
  open();
  browser('set', 'viewport', '1280', '720');
  if (evaluate("document.querySelector('#left-sidebar')?.classList.contains('is-open') === true"))
    button('Toggle left sidebar');
  visitPage('Property');
  pickSplit('Task');
  pickSplit('Contents');
  const thumbs = "[...document.querySelectorAll('.ls-pane-thumb')].map(n => n.getAttribute('aria-label'))";
  const width = `document.querySelector('${activePane}').clientWidth`;
  paneAction(activePane, 'minimize');
  waitSplit(`${showsPanes(['Property', 'Task'])} && ${thumbs}.join() === 'Contents'`);
  paneAction(activePane, 'minimize');
  waitSplit(`${settled} && !document.querySelector('.ls-pane') && ${thumbs}.join() === 'Contents,Task'`);
  const overlay = evaluate(`(() => {
    const box = selector => document.querySelector(selector).getBoundingClientRect();
    const folds = box('#pane-folds'), panes = box('#workspace-panes');
    return [panes.right - folds.right, panes.bottom - folds.bottom, folds.height];
  })()`);
  assert.deepEqual(overlay, [16, 14, 31]);
  browser('hover', '.ls-pane-thumb');
  waitSplit("document.querySelector('#pane-fold-preview')?.textContent.includes('Contents')");
  browser('reload');
  waitSplit(`document.querySelector('.ls-page-title')?.textContent.includes('Property') && ${thumbs}.join() === 'Contents,Task'`);
  browser('click', '.ls-pane-thumb');
  waitSplit(`${showsPanes(['Property', 'Contents'])} && ${paneTitle(activePane)} === 'Contents'`);
  browser('click', '.ls-pane-thumb');
  waitSplit(`${showsPanes(['Property', 'Task', 'Contents'])} && ${thumbs}.length === 0`);
  assert.ok(evaluate(width) > 390);
  for (const count of [2, 0]) {
    paneAction(activePane, 'close');
    waitSplit(`${settled} && document.querySelectorAll('${splitPanes}').length === ${count}`);
  }
  evaluate("location.hash = '#/journals'");
});

test('split panes keep first clicks, duplicate property menus and Pages in their own pane', () => {
  open();
  visitPage('Property');
  pickSplit('Task');
  const filter = '[aria-label="Filter"]';
  const position = pane => `document.querySelector('${pane} ${filter}')?.getBoundingClientRect().x`;
  waitSplit(`${position(otherPane)} > 0 && document.querySelector('${otherPane}').innerText.includes('Apply template to tags')`);
  const x = evaluate(position(otherPane));
  browser('click', otherPane + ' ' + filter);
  waitSplit(`${paneTitle(activePane)} === 'Property' && document.querySelector('[id^=vpsel-]') !== null`);
  assert.ok(Math.abs(evaluate(position(activePane)) - x) < 1);
  browser('press', 'Escape');
  evaluate("location.hash = '#/all-pages'");
  const rows = pane => `document.querySelector('${pane} .ls-all-pages')?.innerText.includes('#Journal')`;
  waitSplit(rows(activePane));
  paneAction(otherPane, 'title');
  waitSplit(`${paneTitle(activePane)} === 'Task' && ${rows(otherPane)}`);
  paneAction(otherPane, 'close');
  waitSplit(`${settled} && document.activeElement?.id === 'main-content-container' && document.querySelector('.ls-page-title .block-control-wrap')`);
  browser('click', '.ls-page-title .block-control-wrap');
  pickSplit('Task');
  const key = '.property-k[id$="/extends"]';
  waitSplit(`document.querySelectorAll('${splitPanes} ${key}').length === 2`);
  browser('click', activePane + ' .ls-page-title .block-title-wrap');
  waitSplit(`document.activeElement.matches('${activePane} .ls-page-title .ed-input')`);
  browser('press', 'ArrowDown');
  waitSplit(`document.activeElement.matches('${activePane} .property-value-container')`);
  for (const pane of [activePane, otherPane]) {
    browser('click', pane + ' ' + key);
    waitSplit(`[...document.querySelectorAll('.lui-popover')].some(menu => {
      const owner = document.querySelector('${activePane} ${key}').getBoundingClientRect();
      return menu.innerText.includes('Configure property') && Math.abs(menu.getBoundingClientRect().left - owner.left) < 20;
    })`);
    browser('press', 'Escape');
  }
  paneAction(activePane, 'close');
  waitSplit(`${settled} && !document.querySelector('.ls-pane')`);
  evaluate("location.hash = '#/journals'");
});

test('pane dividers resize by pointer and keyboard, balance and put a pane away', () => {
  open();
  browser('set', 'viewport', '1280', '720');
  visitPage('Property');
  pickSplit('Task');
  const width = `${panesInOrder}[0]?.getBoundingClientRect().width`;
  const even = evaluate(width);
  evaluate(`document.querySelector('${splitDivider}').focus(); true`);
  browser('press', 'End');
  waitSplit(`${width} > 900`);
  browser('press', 'Home');
  waitSplit(`Math.abs(${width} - 320) < 2`);
  browser('press', 'Enter');
  waitSplit(`${settled} && Math.abs(${width} - ${even}) < 2`);
  let at = center(splitDivider);
  dragTo(at, [at[0] + 60, at[1]], [at[0] + 120, at[1]]);
  browser('mouse', 'up');
  waitSplit(`Math.abs(${width} - ${even} - 120) < 3`);
  const preferred = evaluate(width);
  const scroller = "document.querySelector('.ls-pane[data-active=\"false\"] [id^=pscroll-]')";
  waitSplit(`${scroller}?.scrollHeight > ${scroller}?.clientHeight + 100`);
  evaluate(`${scroller}.scrollTop = 100`);
  browser('reload');
  waitSplit(`${showsPanes(['Property', 'Task'])} && Math.abs(${width} - ${preferred}) < 2`);
  browser('dblclick', splitDivider);
  waitSplit(`${settled} && Math.abs(${width} - ${even}) < 2`);
  at = center(splitDivider);
  dragTo(at, [900, at[1]], [1100, at[1]], [1240, at[1]]);
  browser('mouse', 'up');
  waitSplit(`${settled} && !document.querySelector('.ls-pane') && document.querySelector('.ls-pane-thumb')?.getAttribute('aria-label') === 'Task'`);
  browser('click', '.ls-pane-thumb');
  waitSplit(showsPanes(['Property', 'Task']));
  paneAction(activePane, 'close');
  waitSplit(`${settled} && !document.querySelector('.ls-pane')`);
  evaluate("location.hash = '#/journals'");
});

test('split panes keep separate visits, sizes and tabs across navigation and reload', () => {
  open();
  const wait = waitSplit, panes = splitPanes, divider = splitDivider;
  const active = activePane, other = otherPane, title = paneTitle, click = paneAction;
  const tab = '.ls-tab-strip [data-workspace-id]';
  wait("document.querySelector('.block-add-button') !== null");
  visitPage('Task');
  workspaceAction('Open in split');
  const field = 'input[id^=split-search-]';
  wait(`document.querySelector('${field}') !== null`);
  browser('fill', field, 'Prop');
  browser('press', 'Escape');
  wait("!document.querySelector('.ls-pane') && document.activeElement?.id === 'split-add'");
  pickSplit('Property');
  wait(`${title(other)} === 'Task' && ${title(active)} === 'Property'`);
  assert.equal(evaluate(`document.querySelectorAll('${tab}').length`), 1);
  assert.equal(evaluate("document.querySelectorAll('#main-content-container').length"), 1);
  assert.equal(evaluate(`document.querySelector('${active} [id$="-back"]').disabled`), true, 'A new pane starts its own history');
  evaluate("location.hash = '#/page/Contents'");
  wait(`${title(active)} === 'Contents'`);
  click(active, 'back');
  wait(`${title(active)} === 'Property'`);
  click(active, 'forward');
  wait(`${title(active)} === 'Contents'`);
  click(active, 'back');
  wait(`${title(active)} === 'Property'`);
  const width = `${panesInOrder}[0]?.getBoundingClientRect().width`;
  const before = evaluate(width);
  evaluate(`document.querySelector('${divider}').focus(); true`);
  browser('press', 'ArrowRight');
  wait(`${width} > ${before} + 5`);
  const resized = evaluate(width);
  const main = "document.querySelector('#main-content-container')";
  const preview = "document.querySelector('.ls-pane [id^=pscroll-]')";
  wait(`${main}.scrollHeight > ${main}.clientHeight + 100`);
  evaluate(`${main}.scrollTop = 100`);
  browser('reload');
  wait(`${title(active)} === 'Property' && ${main}?.scrollTop === 100`);
  click(other, 'title');
  wait(`${title(active)} === 'Task' && ${title(other)} === 'Property'`);
  wait(`${preview}?.scrollTop === 100`);
  browser('click', `${active} .ls-pane-grip`);
  browser('find', 'text', 'Move right', 'click', '--exact');
  wait(showsPanes(['Property', 'Task']));
  wait(`${preview}?.scrollTop === 100`);
  browser('click', `${active} .ls-pane-grip`);
  browser('find', 'text', 'Move left', 'click', '--exact');
  wait(showsPanes(['Task', 'Property']));
  click(active, 'minimize');
  wait(`${settled} && !document.querySelector('.ls-pane') && document.querySelector('.ls-page-title')?.textContent.includes('Property')`);
  wait(`${main}.scrollTop === 100`);
  browser('reload');
  wait(`document.querySelector('.ls-page-title')?.textContent.includes('Property') && ${main}?.scrollTop === 100`);
  browser('click', '.ls-pane-thumb');
  wait(`${showsPanes(['Task', 'Property'])} && Math.abs(${width} - ${resized}) < 2`);
  workspaceAction('Separate tabs');
  wait(`document.querySelectorAll('${tab}').length === 2 && !document.querySelector('.ls-pane')`);
  workspaceAction('Open as split', tab + '[data-tooltip="Property"]');
  wait(`${showsPanes(['Task', 'Property'])} && ${title(active)} === 'Property'`);
  click(active, 'close');
  wait(`${settled} && !document.querySelector('.ls-pane') && document.querySelector('.ls-page-title')?.textContent.includes('Task')`);
  evaluate("location.hash = '#/journals'");
  wait("document.querySelector('.block-add-button') !== null && !document.querySelector('[data-workspace-id]')");
});

test('tabs and the new tab button follow the title on the first frame of sidebar navigation', () => {
  openWithSidebar();
  const tab = '.ls-tab-strip [data-workspace-id]';
  evaluate("location.hash = '#/page/Task'");
  browser('wait', '--fn', `document.querySelector('${tab}')?.dataset.tooltip === 'Task'`);
  const first = evaluate(`document.querySelector('${tab}').id`);
  browser('click', '#ws-new');
  try {
    browser('wait', '--fn', `document.querySelectorAll('${tab}').length === 2 &&
      !document.querySelector('.ls-tab-strip').getAnimations({subtree:true}).length`);
    browser('click', `#${first}`);
    const [before, after] = evaluate(`new Promise(resolve => {
      const geometry = () => {
        const [a, b, plus] = [...document.querySelectorAll('${tab}, #ws-new')].map(el => el.getBoundingClientRect());
        return {width: a.width, gaps: [b.left - a.right, plus.left - b.right]};
      };
      const initial = geometry();
      document.querySelector('#all-pages-nav').click();
      requestAnimationFrame(function check() {
        if (document.querySelector('${tab}')?.dataset.tooltip === 'Pages') resolve([initial, geometry()]);
        else requestAnimationFrame(check);
      });
    })`);
    assert.ok(after.width > before.width);
    assert.deepEqual(after.gaps, before.gaps);
  } finally {
    const other = `${tab}:not(#${first})`;
    if (evaluate(`document.querySelector('${other}') !== null`)) middleClick(other);
    evaluate("location.hash = '#/journals'");
    browser('wait', '--fn', "document.querySelector('.journals-nav .item.active') !== null");
  }
});

test('workspace tabs follow the grab point through a reversal and drop into the previewed gap', () => {
  open();
  const tab = '.ls-tab-strip [data-workspace-id]';
  const positions = () => evaluate(`[...document.querySelectorAll('${tab}')].map(el => {
    const {x, y, width, height} = el.getBoundingClientRect();
    return {id: el.id, x, y, width, height};
  })`);
  browser('press', process.platform === 'darwin' ? 'Meta+t' : 'Control+t');
  browser('click', '#ws-new');
  browser('wait', '--fn', `document.querySelectorAll('${tab}').length === 3 &&
    !document.querySelector('.ls-tab-strip').getAnimations({subtree:true}).length`);
  const [first, second, third] = positions();
  const waitAt = (id, x) => browser('wait', '--fn',
    `Math.abs(document.getElementById('${id}').getBoundingClientRect().x - ${x}) < 1`);
  const move = dx => browser('mouse', 'move', String(Math.round(first.x + first.width / 3) + dx),
    String(Math.round(first.y + first.height / 2)));
  move(0);
  browser('mouse', 'down');
  try {
    const acrossBoth = Math.round(third.x - first.x - 8);
    for (const dx of [12, acrossBoth, 18, Math.round(second.width * 0.75)]) {
      move(dx);
      const current = positions().find(t => t.id === first.id);
      assert.ok(Math.abs(current.x - first.x - dx) < 1,
        `Pointer moved ${dx}px, tab moved ${current.x - first.x}px`);
      if (dx === acrossBoth) waitAt(third.id, second.x);
    }
    waitAt(second.id, first.x);
    waitAt(third.id, third.x);
  } finally {
    browser('mouse', 'up');
  }
  assert.deepEqual(positions().map(t => t.id), [second.id, first.id, third.id]);
  // Removing the grabbed tab also removes the element holding pointer capture.
  move(0);
  browser('mouse', 'down');
  try {
    move(Math.round(second.width * 0.75));
    waitAt(first.id, first.x);
    middleClick(`#${second.id}`);
  } finally {
    browser('mouse', 'up');
  }
  waitAt(first.id, first.x);
  waitAt(third.id, second.x);
  middleClick(`#${third.id}`);
  browser('wait', '--fn', `document.querySelectorAll('${tab}').length === 0`);
  browser('wait', '--fn', `Object.entries(localStorage).some(([key, value]) =>
    key.startsWith('ls-layout-state-v2-') && JSON.parse(value).workspaces.length === 1)`);
});

test('dragging the home tab continues when activation hides the Home button', () => {
  open();
  const home = '#home-default-page';
  const setHome = title => {
    openSettings();
    button('Features');
    const previous = evaluate(`document.querySelector('${home}').value`);
    browser('fill', home, title);
    browser('press', 'Enter');
    browser('wait', '--fn', `!document.querySelector('${home}').disabled`);
    button('Close');
    return previous;
  };
  const previous = setHome('Task');
  try {
    browser('reload');
    const tab = '.ls-tab-strip [data-workspace-id]';
    browser('wait', '--fn', `document.querySelector('${tab}')?.dataset.tooltip === 'Task'`);
    browser('click', '#ws-new');
    evaluate("location.hash = '#/page/Property'");
    browser('wait', '--fn', `document.querySelectorAll('${tab}')[1]?.dataset.tooltip === 'Property'`);
    const width = evaluate("document.querySelector('.ls-tab-strip').offsetWidth");
    const {x, y} = evaluate(`document.querySelector('${tab}').getBoundingClientRect().toJSON()`);
    browser('mouse', 'move', String(Math.round(x + 16)), String(Math.round(y + 13)));
    browser('mouse', 'down');
    try {
      browser('wait', '--fn', `document.querySelector('.ls-tab-strip').offsetWidth > ${width}`);
      browser('mouse', 'move', String(Math.round(x + 100)), String(Math.round(y + 13)));
    } finally {
      browser('mouse', 'up');
    }
    assert.deepEqual(evaluate(`[...document.querySelectorAll('${tab}')].map(t => t.dataset.tooltip)`),
      ['Property', 'Task']);
    middleClick(`${tab}[data-tooltip="Property"]`);
  } finally {
    setHome(previous);
    evaluate("location.hash = '#/journals'");
    browser('wait', '--fn', "document.querySelector('.journals-nav .item.active') !== null");
  }
});

test('sidebar group headings stay legible and disclose their content by keyboard or pointer', () => {
  openWithSidebar();
  const headings = evaluate(`[...document.querySelectorAll('#left-sidebar .hd')].map(e => {
    const label = getComputedStyle(e.querySelector('.lui-text'));
    return [e.offsetHeight, label.fontSize, label.opacity];
  })`);
  assert.deepEqual(headings, Array(3).fill([28, '12px', '1']));
  const carets = evaluate(`[...document.querySelectorAll('#left-sidebar .hd[aria-expanded]')].map(e => {
    const label = e.querySelector('.lui-text').getBoundingClientRect();
    const caret = e.querySelector('.sidebar-caret').getBoundingClientRect();
    return [caret.width, caret.height, caret.left - label.right,
      caret.top + caret.height / 2 - (label.top + label.height / 2)];
  })`);
  assert.deepEqual(carets, Array(2).fill([16, 16, 2, 0]));
  const disclosure = '.sidebar-content-group.recent .hd';
  browser('focus', disclosure);
  browser('press', 'Enter');
  browser('wait', '--fn', "document.querySelector('.recent .hd').getAttribute('aria-expanded') === 'false'");
  assert.equal(evaluate("document.querySelector('.recent .bd').inert"), true);
  browser('press', 'Space');
  browser('wait', '--fn', "document.querySelector('.recent .hd').getAttribute('aria-expanded') === 'true'");
  assert.equal(evaluate("document.activeElement === document.querySelector('.recent .hd')"), true);
  for (let cycle = 0; cycle < 2; cycle += 1) {
    browser('click', '.sidebar-content-group.recent .hd');
    browser('wait', '--fn', "!document.querySelector('.sidebar-content-group.recent').classList.contains('is-expand')");
    browser('wait', '--fn', "document.querySelector('.sidebar-content-group.recent .bd').offsetHeight === 0");
    assert.equal(evaluate("document.querySelector('.sidebar-content-group.recent .bd').inert"), true,
      'Collapsed groups must exclude their rows from keyboard navigation');
    browser('click', '.sidebar-content-group.recent .hd');
    browser('wait', '--fn', "document.querySelector('.sidebar-content-group.recent .bd:not([inert])')?.offsetHeight > 0");
  }
});

test('sidebar navigation keeps label width and distinguishes keyboard focus from the current route', () => {
  openWithSidebar();
  browser('wait', '--fn', "document.querySelector('.journals-nav .item.active') !== null");
  assert.equal(evaluate("document.querySelector('.journals-nav').getAttribute('aria-current')"), 'page');
  assert.doesNotMatch(evaluate("getComputedStyle(document.querySelector('.journals-nav .item')).boxShadow"), /inset/);
  assert.notEqual(evaluate("getComputedStyle(document.querySelector('.journals-nav .item')).backgroundColor"),
    evaluate("getComputedStyle(document.querySelector('.all-pages-nav .item')).backgroundColor"));
  const widths = evaluate(`['.journals-nav', '.flashcards-nav', '.all-pages-nav'].map(selector =>
    document.querySelector(selector + ' .item .lui-text').offsetWidth)`);
  assert.ok(widths[0] > 0);
  assert.deepEqual(widths, [widths[2], widths[2], widths[2]]);
  const columns = evaluate(`['.journals-nav', '.flashcards-nav', '.all-pages-nav']
    .map(selector => {
      const row = document.querySelector(selector);
      const left = document.querySelector('#left-sidebar').getBoundingClientRect().left;
      const icon = row.querySelector('.ui__icon').getBoundingClientRect();
      const label = row.querySelector('.lui-text');
      return [icon.left - left, icon.width, label.getBoundingClientRect().left - left,
        row.offsetHeight, getComputedStyle(label).fontSize];
    })`);
  assert.deepEqual(columns, Array(3).fill([20, 14, 40, 28, '13px']));
  const graph = evaluate(`(() => {
    const row = document.querySelector('.cp__graphs-selector .item');
    const tile = row.querySelector('.thumb').getBoundingClientRect();
    const name = row.querySelector('.lui-text');
    return [tile.width, name.getBoundingClientRect().left - tile.right, getComputedStyle(name).fontSize];
  })()`);
  assert.deepEqual(graph, [20, 8, '13px']);
  browser('focus', '.journals-nav');
  browser('press', 'Tab');
  browser('wait', '--fn', "document.querySelector('.flashcards-nav button') === document.activeElement");
  assert.equal(evaluate("getComputedStyle(document.activeElement).outlineStyle"), 'solid');
  browser('wait', '--fn', "document.querySelector('#lui-tooltip')?.textContent.includes('Flashcards') === true");
  assert.deepEqual(evaluate("[...document.querySelectorAll('#lui-tooltip .lui-kbd')].map(k => k.textContent)"), ['G', 'F']);
  browser('press', 'Escape');
  assert.equal(evaluate("document.querySelector('#lui-tooltip')?.textContent ?? null"), null);
  assert.equal(evaluate("document.activeElement === document.querySelector('.flashcards-nav button')"), true);
  assert.equal(evaluate("document.querySelector('.journals-nav .item.active') !== null"), true);
});

const assertExited = () => {
  browser('wait', '250');
  assert.equal(evaluate("document.querySelectorAll('.editor-wrapper').length"), 0);
  assert.equal(evaluate("document.querySelectorAll('#ui__ac,#date-time-picker,.ls-editor-link-form').length"), 0);
};

test('Escape dismisses the slash menu before the next Escape saves and exits', () => {
  open();
  const text = 'Escape persistence /dead';
  const uuid = appendBlock(text);
  browser('wait', '--fn', "document.querySelector('#ui__ac')?.innerText.includes('Deadline')");
  browser('press', 'Escape');
  browser('wait', '--fn', "document.querySelector('#ui__ac') === null");
  assert.equal(evaluate("document.activeElement.getAttribute('data-block-id')"), uuid);
  browser('press', 'Escape');
  assertExited();
  browser('reload');
  browser('wait', '--fn', `document.querySelector('#ls-block-${uuid}') !== null`);
  assert.ok(evaluate(`document.querySelector('#ls-block-${uuid}').textContent`).includes(text));
});

test('outside press saves the block and closes the command menu', () => {
  open();
  const text = 'Outside persistence /sched';
  const uuid = appendBlock(text);
  browser('click', '#head');
  assertExited();
  browser('reload');
  browser('wait', '--fn', `document.querySelector('#ls-block-${uuid}') !== null`);
  assert.ok(evaluate(`document.querySelector('#ls-block-${uuid}').textContent`).includes(text));
});

for (const command of ['deadline', 'scheduled']) {
  test(`/${command} opens its calendar, applies a date and exits on Escape`, () => {
    open();
    browser('errors', '--clear');
    const uuid = appendBlock(`Calendar ${command} /${command}`);
    browser('press', 'Enter');
    assert.equal(evaluate("document.querySelectorAll('#date-time-picker').length"), 1);
    browser('press', 'Enter');
    browser('wait', '300');
    browser('press', 'Escape');
    assertExited();
    const label = command === 'deadline' ? 'Deadline' : 'Scheduled';
    const hasDate = `document.querySelector('#ls-block-${uuid}')?.innerText.includes('${label}')`;
    browser('wait', '--fn', hasDate);
    assert.equal(browser('errors'), '', 'calendar and repeat controls must mount without renderer errors');
    browser('reload');
    browser('wait', '--fn', hasDate);
  });
}

test('editing a page reference searches, moving the caret does not', () => {
  open();
  appendBlock('Reference [[foo]] suffix');
  const popupOpen = () => evaluate("document.querySelector('#ui__ac') !== null");
  for (let move = 0; move < 11; move++) browser('press', 'ArrowLeft');
  assert.equal(popupOpen(), false);
  browser('press', 'ArrowRight');
  assert.equal(popupOpen(), false);
  browser('keyboard', 'type', 'x');
  browser('wait', '--fn', "document.querySelector('#ui__ac') !== null");
  const position = () => evaluate(`(() => {
    const popup = document.querySelector('#ui__ac');
    const ref = document.querySelector('.editor-wrapper .ed-page-ref');
    const range = document.createRange();
    range.setStart(ref.firstChild, 2);
    range.collapse(true);
    return [popup.getBoundingClientRect().left, range.getBoundingClientRect().left];
  })()`);
  evaluate("window.referencePopup = document.querySelector('#ui__ac'); true");
  const [left, trigger] = position();
  assert.ok(Math.abs(left - trigger) <= 21, 'search opens beside the reference trigger');
  browser('keyboard', 'type', 'bar');
  browser('wait', '--fn', "document.querySelector('#ui__ac')?.textContent.includes('foxbar')");
  assert.equal(evaluate("window.referencePopup === document.querySelector('#ui__ac')"), true);
  assert.ok(Math.abs(position()[0] - left) <= 1, 'continued typing keeps the anchor');
  browser('press', 'ArrowLeft');
  browser('wait', '--fn', "document.querySelector('#ui__ac') === null");
  browser('press', 'ArrowRight');
  assert.equal(popupOpen(), false);
  browser('press', 'Escape');
  assertExited();
});

for (const value of ['Selected text', u.mixed]) test('Escape exits editing even with text selected: ' + value, () => {
  open();
  appendBlock(value);
  browser('press', 'Control+a');
  browser('press', 'Escape');
  assertExited();
});

const editBlock = uuid => {
  browser('click', `#ls-block-${uuid} .block-content`);
  browser('wait', '--fn', `document.querySelector('.ed-input')?.getAttribute('data-block-id') === '${uuid}'`);
};
const editedText = () => evaluate("document.querySelector('.editor-wrapper')?.textContent.replaceAll('\\u200b', '')");
const history = redo => {
  browser('press', redo ? 'Control+Shift+z' : 'Control+z');
  browser('wait', '300');
};

for (const redo of [false, true]) for (const [variant, left, right, inserted, second] of [
  ['', 'ab', 'cd', 'X', 'second'],
  [' Unicode', u.rare_nfd, u.jamo + u.un_flag, u.woman_technologist_medium, u.rtl_spaced],
]) {
  const operation = (redo ? 'redo' : 'undo') + variant;
  test(`${operation} restores the caret after typing`, () => {
    open();
    const uuid = appendBlock(left + right);
    browser('press', 'Escape');
    assertExited();
    editBlock(uuid);
    browser('press', 'ArrowLeft');
    browser('press', 'ArrowLeft');
    browser('keyboard', 'type', inserted);
    assert.equal(editedText(), left + inserted + right);
    history(false);
    if (redo) history(true);
    browser('keyboard', 'type', '!');
    assert.equal(editedText(), redo ? left + inserted + '!' + right : left + '!' + right);
  });
  test(`${operation} restores the block and caret after Enter`, () => {
    open();
    const uuid = appendBlock(left + right);
    browser('press', 'Escape');
    assertExited();
    editBlock(uuid);
    browser('press', 'ArrowLeft');
    browser('press', 'ArrowLeft');
    browser('press', 'Enter');
    browser('wait', '300');
    history(false);
    if (redo) history(true);
    browser('keyboard', 'type', '!');
    assert.equal(editedText(), redo ? '!' + right : left + '!' + right);
  });
  test(`${operation} restores the block and caret after Backspace merge`, () => {
    open();
    appendBlock(left);
    browser('press', 'Enter');
    browser('wait', '300');
    browser('keyboard', 'type', right);
    browser('wait', '500');
    browser('press', 'ArrowLeft');
    browser('press', 'ArrowLeft');
    browser('press', 'Backspace');
    browser('wait', '300');
    history(false);
    if (redo) history(true);
    browser('keyboard', 'type', '!');
    assert.equal(editedText(), redo ? left + '!' + right : '!' + right);
  });
  test(`${operation} restores the caret after indentation`, () => {
    open();
    appendBlock('Indent parent');
    browser('press', 'Enter');
    browser('wait', '300');
    browser('keyboard', 'type', left + right);
    const uuid = evaluate("document.querySelector('.ed-input').getAttribute('data-block-id')");
    browser('press', 'Escape');
    assertExited();
    editBlock(uuid);
    browser('press', 'ArrowLeft');
    browser('press', 'ArrowLeft');
    browser('press', 'Tab');
    browser('wait', '300');
    history(false);
    if (redo) history(true);
    assert.equal(evaluate("document.querySelector('.ed-input')?.getAttribute('data-block-id')"), uuid);
    browser('keyboard', 'type', '!');
    assert.equal(editedText(), left + '!' + right);
  });
  test(`${operation} restores the editing target after a block paste`, () => {
    open();
    const uuid = appendBlock(left + right);
    browser('press', 'Escape');
    assertExited();
    editBlock(uuid);
    browser('press', 'ArrowLeft');
    browser('press', 'ArrowLeft');
    const outline = '- first\n- ' + second;
    evaluate(`(() => {const data=new DataTransfer();data.setData('text/plain',${JSON.stringify(outline)});document.querySelector('.ed-input').dispatchEvent(new ClipboardEvent('paste',{clipboardData:data,bubbles:true,cancelable:true}));return true;})()`);
    browser('wait', '500');
    assert.equal(editedText(), second);
    history(false);
    if (redo) history(true);
    browser('keyboard', 'type', '!');
    assert.equal(editedText(), redo ? second + '!' : left + '!' + right);
  });
}

test('search focuses its input and closes on Escape or outside press, then reopens', () => {
  open();
  browser('errors', '--clear');
  browser('click', '#search-button');
  browser('wait', '--fn', "document.activeElement === document.querySelector('.cp__cmdk-search-input')");
  browser('keyboard', 'type', 'Search fixture');
  assert.equal(evaluate("document.querySelector('.cp__cmdk-search-input').value"), 'Search fixture');
  browser('press', 'Escape');
  browser('wait', '--fn', "document.querySelector('.cp__cmdk-search-input')?.value === ''");
  browser('press', 'Escape');
  browser('wait', '--fn', "document.querySelector('.cp__cmdk-search-input') === null");
  browser('click', '#search-button');
  browser('wait', '--fn', "document.activeElement === document.querySelector('.cp__cmdk-search-input')");
  browser('click', '#head');
  browser('wait', '--fn', "document.querySelector('.cp__cmdk-search-input') === null");
  browser('click', '#search-button');
  browser('wait', '--fn', "document.activeElement === document.querySelector('.cp__cmdk-search-input')");
  browser('press', 'Escape');
  browser('wait', '--fn', "document.querySelector('.cp__cmdk-search-input') === null");
  assert.equal(browser('errors'), '', 'search lifecycle must not reject the retained dialog');
});

test('graph-switch trigger toggles without an outside-press reopen', () => {
  open();
  if (!evaluate("document.querySelector('#left-sidebar')?.classList.contains('is-open') === true")) button('Toggle left sidebar');
  for (let cycle = 0; cycle < 3; cycle++) {
    browser('click', '.cp__graphs-selector .item');
    assert.equal(evaluate("document.querySelectorAll('.repos-list:not([data-ending-style])').length"), 1);
    browser('click', '.cp__graphs-selector .item');
    browser('wait', '200');
    assert.equal(evaluate("document.querySelectorAll('.repos-list:not([data-ending-style])').length"), 0);
  }
});

test('More menu keeps icons before labels and readable highlighted text', () => {
  open();
  button('More');
  assert.equal(evaluate("(()=>{const row=Array.from(document.querySelectorAll('.ui__dropdown-menu-item')).find(e=>e.textContent==='Settings');const icon=row.querySelector('.lui-menu-item-icon'),label=row.querySelector('.lui-menu-item-label');return icon.getBoundingClientRect().right<=label.getBoundingClientRect().left})()"), true);
  assert.equal(evaluate("(()=>{const rows=document.querySelectorAll('.ui__dropdown-menu-item');return getComputedStyle(rows[0]).color===getComputedStyle(rows[1]).color})()"), true);
});

test('More menu recovers its content height while the retained viewport resizes', () => {
  open();
  browser('set', 'viewport', '1280', '720');
  button('More');
  const measure = "(()=>{const menu=document.querySelector('.ls-dots-menu');const r=menu.getBoundingClientRect();return {id:menu.id,x:r.x,y:r.y,width:r.width,height:r.height,client:menu.clientHeight,scroll:menu.scrollHeight}})()";
  const initial = evaluate(measure);
  try {
    for (const height of [200, 720, 300, 720]) {
      browser('set', 'viewport', '1280', String(height));
      const expected = Math.min(initial.height, height - 45);
      browser('wait', '--fn', `Math.abs(document.querySelector('.ls-dots-menu').getBoundingClientRect().height-${expected})<1`);
      const menu = evaluate(measure);
      assert.equal(menu.id, initial.id, 'resize retains the open menu');
      assert.equal(menu.x, 1019);
      assert.equal(menu.y, 40);
      assert.equal(menu.width, 256);
      assert.ok(Math.abs(menu.height - expected) < 1);
      if (height === 200) {
        assert.ok(menu.scroll > menu.client, 'short menus retain scrollable content');
        browser('scroll', 'down', '1000', '--selector', '.ls-dots-menu');
        browser('wait', '--fn', "(()=>{const menu=document.querySelector('.ls-dots-menu');return Math.abs(menu.scrollTop-(menu.scrollHeight-menu.clientHeight))<1})()");
        const bottom = evaluate("(()=>{const menu=document.querySelector('.ls-dots-menu');const tail=Array.from(menu.querySelectorAll('[role=menuitem]')).at(-1);return {menu:menu.getBoundingClientRect().bottom,tail:tail.getBoundingClientRect().bottom}})()");
        assert.ok(bottom.tail <= bottom.menu, 'the last menu item remains reachable after repositioning');
      }
    }
  } finally {
    browser('press', 'Escape');
    browser('set', 'viewport', '1280', '720');
  }
});

const assertPositionedIconHover = (uuid, name) => {
  const selector = `#ls-block-${uuid} .positioned-properties [data-name="app:${name}"]`;
  const paint = () => evaluate(`(() => {
    const icon = document.querySelector('${selector}');
    const button = icon.closest('button');
    return {
      color: getComputedStyle(icon).color,
      background: getComputedStyle(button).backgroundColor,
      hitWidth: button.offsetWidth,
      slotWidth: button.closest('.property-value-inner').offsetWidth,
      iconWidth: icon.getBoundingClientRect().width,
    };
  })()`);
  browser('hover', '#head');
  const rest = paint();
  browser('hover', selector);
  const hover = paint();
  assert.equal(hover.hitWidth, 24, name + ' keeps its click target');
  assert.equal(hover.slotWidth, hover.iconWidth, name + ' adds no space around the icon');
  assert.equal(hover.background, 'rgba(0, 0, 0, 0)', name + ' keeps the hit area transparent');
  assert.notEqual(hover.color, rest.color, name + ' highlights the icon');
};

test('task status stays before the block text', () => {
  open();
  appendBlock('Task scrolling fixture');
  const lines = Array.from({length: 40}, (_, index) => `- Task fixture ${index}`).join('\n');
  evaluate(`(() => {const data=new DataTransfer();data.setData('text/plain',${JSON.stringify(lines)});document.querySelector('.ed-input').dispatchEvent(new ClipboardEvent('paste',{clipboardData:data,bubbles:true,cancelable:true}));return true;})()`);
  browser('wait', '--fn', "document.querySelector('.editor-wrapper')?.textContent.replaceAll('\\u200b', '') === 'Task fixture 39'");
  browser('press', 'Escape');
  assertExited();
  const uuid = appendBlock('Task placement parity');
  browser('press', 'Control+Enter');
  browser('wait', '300');
  browser('press', 'Escape');
  assertExited();
  const metrics = evaluate(`(() => {const block=document.querySelector('#ls-block-${uuid}');const status=block.querySelector('.positioned-properties.block-left').getBoundingClientRect();const title=block.querySelector('.block-content').getBoundingClientRect();return {statusRight:status.right,titleLeft:title.left};})()`);
  assert.ok(metrics.statusRight<=metrics.titleLeft, 'task status must precede the title instead of following the full-width content');
  assert.equal(evaluate(`document.querySelector('#ls-block-${uuid} .positioned-properties.block-left [data-name="app:todo"]') !== null`), true, 'the task status uses its configured icon');
  assertPositionedIconHover(uuid, 'todo');
  evaluate(`(()=>{const trigger=document.querySelector('#ls-block-${uuid} .pv-closed-value');trigger.click();trigger.click();})()`);
  browser('wait', '300');
  assert.equal(evaluate("document.querySelectorAll('.ls-property-select-compact').length"), 0, 'an asynchronous option load must not reopen a canceled picker');
  browser('click', `#ls-block-${uuid} .pv-closed-value`);
  assert.equal(evaluate("document.querySelectorAll('input[placeholder=\"Set Status\"]').length > 0"), true);
  browser('wait', '--fn', "document.querySelector('.ls-property-select-compact')?.textContent.includes('Todo') === true");
  const picker = evaluate("(()=>{const popup=document.querySelector('.ls-property-select-compact').closest('[role=dialog]');return {color:getComputedStyle(popup).backgroundColor,rowHeight:popup.querySelector('.lui-list-item').offsetHeight,chosen:popup.querySelectorAll('[data-name=\"app:check\"]').length};})()");
  assert.notEqual(picker.color, 'rgba(0, 0, 0, 0)', 'the status picker has an opaque card background');
  assert.equal(picker.rowHeight, 32);
  assert.equal(picker.chosen, 1, 'the current value has a check mark');
  browser('click', `#ls-block-${uuid} .pv-closed-value`);
  browser('wait', '--fn', "document.querySelector('input[placeholder=\"Set Status\"]') === null");
  browser('click', `#ls-block-${uuid} .pv-closed-value`);
  browser('wait', '--fn', "document.querySelector('.ls-property-select-compact')?.textContent.includes('Done') === true");
  browser('find', 'text', 'Done', 'click', '--exact');
  browser('wait', '--fn', `document.querySelector('#ls-block-${uuid} .positioned-properties.block-left [data-name="app:done"]') !== null`);
  browser('reload');
  browser('wait', '--fn', `document.querySelector('#ls-block-${uuid} .positioned-properties.block-left [data-name="app:done"]') !== null`);
  clickInView(`#ls-block-${uuid} .pv-closed-value`);
  browser('wait', '--fn', "document.querySelector('.ls-property-select-compact')?.textContent.includes('Clear') === true");
  browser('find', 'text', 'Clear', 'click', '--exact');
  browser('wait', '--fn', `document.querySelector('#ls-block-${uuid} .positioned-properties.block-left') === null`);
});

test('task priority has its icon and persists picker changes', () => {
  // Start with a fresh journal so the preceding scrolling fixture cannot dismiss the slash menu.
  browser('close');
  open();
  const uuid = appendBlock('Priority parity /priority high');
  browser('wait', '--fn', "document.querySelector('.ls-ac-slash-icon [data-name=\"app:priority-lvl-high\"]') !== null");
  browser('press', 'Enter');
  browser('wait', '--fn', `document.querySelector('#ls-block-${uuid} .pv-closed-value[aria-label="High"]') !== null`);
  browser('press', 'Escape');
  assertExited();
  assert.equal(evaluate(`document.querySelector('#ls-block-${uuid} [data-name="app:priority-lvl-high"]') !== null`), true);
  assertPositionedIconHover(uuid, 'priority-lvl-high');
  browser('click', `#ls-block-${uuid} .pv-closed-value[aria-label="High"]`);
  browser('wait', '--fn', "document.querySelector('.ls-property-select-compact')?.textContent.includes('Urgent') === true");
  browser('find', 'text', 'Urgent', 'click', '--exact');
  browser('reload');
  browser('wait', '--fn', `document.querySelector('#ls-block-${uuid} [data-name="app:priority-lvl-urgent"]') !== null`);
});

test('dialog and recorder motion retain their shared timing and center', () => {
  open();
  openSettings();
  assertSurfaceMotion(evaluate(`(${measureSurfaceMotion.toString()})('.lui-dialog')`),
    {duration: 0.2, easing: 'ease-out'});
  button('Shortcuts');
  button('Search by keys');
  browser('wait', '--fn', "document.querySelector('.shortcut-filter-popover[data-open]') !== null");
  assertSurfaceMotion(evaluate(`(${measureSurfaceMotion.toString()})('.shortcut-filter-popover')`),
    {duration: 0.15, easing: 'ease'});
  browser('press', 'Escape');
  browser('wait', '--fn', "document.querySelector('.shortcut-filter-popover') === null");
  button('Close');
  browser('wait', '--fn', "document.querySelector('.lui-dialog') === null");
});

test('keymap search, filters and category disclosure respond to input', () => {
  open();
  openSettings();
  button('Shortcuts');
  browser('wait', '--fn', "document.querySelector('.cp__shortcut-page-x input') !== null");
  const allCount = evaluate("document.querySelectorAll('.shortcut-row').length");
  browser('fill', '.cp__shortcut-page-x input', 'Undo');
  browser('wait', '--fn', `document.querySelectorAll('.shortcut-row').length < ${allCount}`);
  assert.ok(evaluate("document.querySelector('.shortcut-row').textContent").includes('Undo'));
  browser('fill', '.cp__shortcut-page-x input', '');
  browser('click', '.shortcut-filter-pills button:nth-child(3)');
  const unsetCount = evaluate("document.querySelectorAll('.shortcut-row').length");
  assert.ok(unsetCount > 0 && unsetCount < allCount);
  assert.equal(evaluate("Array.from(document.querySelectorAll('.shortcut-row')).every(e=>e.textContent.includes('Record shortcut'))"), true);
  browser('click', '.shortcut-filter-pills button:nth-child(4)');
  assert.equal(evaluate("Array.from(document.querySelectorAll('.shortcut-row')).every(e=>e.textContent.includes('Disabled'))"), true);
  browser('click', '.shortcut-filter-pills button:nth-child(1)');
  const count = evaluate("document.querySelectorAll('.shortcut-row').length");
  button('Toggle categories pane');
  assert.equal(evaluate("document.querySelectorAll('.shortcut-row').length"), 0);
  button('Toggle categories pane');
  assert.equal(evaluate("document.querySelectorAll('.shortcut-row').length"), count);
});

test('font settings update live and survive a full reload', () => {
  open();
  openSettings();
  clickInView('#editor-font-serif');
  assert.equal(evaluate("document.documentElement.getAttribute('data-font')"), 'serif');
  browser('reload');
  browser('wait', '--fn', "document.querySelector('#head') !== null || document.body.textContent.includes('SyntaxError')");
  assert.equal(evaluate("document.querySelectorAll('#head').length"), 1, 'persisted settings must not break startup');
  assert.equal(evaluate("document.documentElement.getAttribute('data-font')"), 'serif');
  openSettings();
  clickInView('#editor-font-default');
  assert.equal(evaluate("document.documentElement.getAttribute('data-font')"), 'default');
});


test('settings switches match the reference dimensions and persist clicks', () => {
  open();
  openSettings();
  button('Editor');
  const selector = '.ui__switch input[role=switch]';
  const metrics = evaluate(`(() => {const s=document.querySelector('${selector}');const r=s.getBoundingClientRect();const t=getComputedStyle(s,'::after');return [r.width,r.height,t.width,t.height];})()`);
  assert.deepEqual(metrics, [32,18,'12px','12px']);
  assert.equal(evaluate(`getComputedStyle(document.querySelector('${selector}'),'::after').translate`), 'none', 'the thumb must not combine Tailwind translate with its switch transform');
  const before = evaluate(`document.querySelector('${selector}').checked`);
  browser('click', selector + ':first-of-type');
  browser('wait', '250');
  assert.equal(evaluate(`document.querySelector('${selector}').checked`), !before);
  button('Close');
  browser('reload');
  browser('wait', '--fn', "document.querySelector('#head') !== null");
  openSettings();
  button('Editor');
  assert.equal(evaluate(`document.querySelector('${selector}').checked`), !before);
});

test('Flashcards navigation follows saved feature preferences before Settings mounts', () => {
  open();
  const selector = '.panel-wrap .it:nth-child(3) input[role=switch]';
  const show = () => { openSettings(); button('Features'); };
  const checked = () => evaluate(`document.querySelector('${selector}').checked`);
  const set = enabled => {
    if (checked() !== enabled) browser('click', selector);
    browser('wait', '--fn', `document.querySelector('${selector}').checked===${enabled}`);
  };
  show();
  const before = checked();
  set(false);
  button('Close');
  try {
    browser('wait', '--fn', "document.querySelector('.flashcards-nav')===null");
    browser('reload');
    browser('wait', '--fn', "document.querySelector('.ls-page-title .block-title-wrap')!==null");
    assert.equal(evaluate("document.querySelectorAll('.flashcards-nav').length"), 0);
    for (const enabled of [true,false]) {
      show(); set(enabled); button('Close');
      browser('wait', '--fn', `document.querySelectorAll('.flashcards-nav').length===${enabled ? 1 : 0}`);
      assert.equal(evaluate("document.querySelectorAll('.all-pages-nav').length"), 1);
    }
  } finally {
    show(); set(before); button('Close');
    browser('wait', '--fn', `document.querySelectorAll('.flashcards-nav').length===${before ? 1 : 0}`);
  }
});

test('Appearance reads saved graph preferences immediately after a reload', () => {
  open();
  const show = () => {
    button('More');
    browser('find', 'role', 'menuitem', 'click', '--name', 'Appearance', '--exact');
  };
  const selector = '#appearance_settings .it:nth-child(4) input[role=switch]';
  const checked = () => evaluate(`document.querySelector('${selector}').checked`);
  show();
  const before = checked();
  try {
    if (checked()) browser('click', selector);
    browser('wait', '--fn', `document.querySelector('${selector}').checked===false`);
    browser('press', 'Escape');
    browser('reload');
    browser('wait', '--fn', "document.querySelector('#head') !== null");
    show();
    assert.equal(checked(), false, 'opening Appearance must not depend on opening Settings first');
  } finally {
    if (checked() !== before) {
      browser('click', selector);
      browser('wait', '--fn', `document.querySelector('${selector}').checked===${before}`);
    }
    browser('press', 'Escape');
  }
});

test('Appearance switches share reference chrome across light and dark themes', () => {
  open();
  button('More');
  browser('find', 'role', 'menuitem', 'click', '--name', 'Appearance', '--exact');
  waitForSettingsSurface('#appearance_settings');
  try {
    for (const [theme, accent, on] of [
      ['dark', 'Logseq classic color', 'rgb(3, 125, 186)'],
      ['light', 'Logseq classic color', 'rgb(3, 125, 186)'],
      ['dark', 'Blue', 'rgb(0, 145, 255)'],
    ]) {
      browser('find', 'role', 'button', 'click', '--name', accent, '--exact');
      clickInView('#scheme-' + theme);
      browser('wait', '--fn', `document.body.classList.contains('dark-theme')===${theme === 'dark'}`);
      const controls = evaluate("Array.from(document.querySelectorAll('.ui__switch input[role=switch]')).map(e=>{const r=e.getBoundingClientRect();const t=getComputedStyle(e,'::after');return {checked:e.checked,width:r.width,height:r.height,track:getComputedStyle(e).backgroundColor,thumb:t.backgroundColor,thumbWidth:t.width,thumbHeight:t.height}})");
      assert.equal(controls.length, 2);
      for (const control of controls) {
        assert.deepEqual([control.width,control.height,control.thumbWidth,control.thumbHeight], [32,18,'12px','12px']);
        assert.equal(control.thumb, 'rgb(255, 255, 255)');
        if (control.checked) assert.equal(control.track, on);
        else assert.ok(![on, control.thumb, 'rgba(0, 0, 0, 0)'].includes(control.track));
      }
    }
  } finally {
    browser('find', 'role', 'button', 'click', '--name', 'Logseq classic color', '--exact');
    clickInView('#scheme-light');
    browser('press', 'Escape');
  }
});


test('selecting an empty page reference consumes its autopaired closing brackets', () => {
  open();
  appendBlock('[[Completion target]]');
  browser('press', 'Escape');
  assertExited();
  appendBlock('[[');
  browser('press', 'Enter');
  assert.equal(editedText().endsWith(']]]]'), false);
});

test('settings editor aligns its switches with multiline labels', () => {
  open();
  openSettings();
  button('Editor');
  const metrics = evaluate(`Array.from(document.querySelectorAll('.panel-wrap > .it')).slice(1).map(row => {
    const control = row.querySelector('[role=switch]');
    const s = control.getBoundingClientRect();
    const label = row.firstElementChild.getBoundingClientRect();
    return {right:row.getBoundingClientRect().right-s.right,center:s.y+s.height/2-label.y-label.height/2,
      name:control.getAttribute('aria-label') || control.parentElement.getAttribute('aria-label')};
  })`);
  assert.equal(metrics.length, 9);
  for (const {right,center,name} of metrics) {
    assert.ok(name, 'Each switch has a localized accessible name');
    assert.ok(Math.abs(center)<1, `${name} misses the label center by ${center}px`);
    assert.ok(Math.abs(right)<1, `${name} misses the trailing edge by ${right}px`);
  }
});


for (const level of [1,2,3,4,5,6]) {
  test(`heading ${level} keeps its font size and text origin while editing`, () => {
    open();
    const uuid = appendBlock('#'.repeat(level) + ' Heading parity');
    browser('press', 'Escape');
    assertExited();
    const read = evaluate(`(() => {const h=document.querySelector('#ls-block-${uuid} h${level}');const style=getComputedStyle(h);const walker=document.createTreeWalker(h,NodeFilter.SHOW_TEXT);const range=document.createRange();range.selectNode(walker.nextNode());const rect=range.getBoundingClientRect();return {font:style.fontSize,x:rect.x,y:rect.y};})()`);
    editBlock(uuid);
    const editing = evaluate(`(() => {const h=document.querySelector('#ls-block-${uuid} .ed-line');const style=getComputedStyle(h);const walker=document.createTreeWalker(h,NodeFilter.SHOW_TEXT);const range=document.createRange();range.selectNode(walker.nextNode());const rect=range.getBoundingClientRect();return {font:style.fontSize,x:rect.x,y:rect.y};})()`);
    assert.equal(editing.font, read.font);
    assert.ok(Math.abs(editing.x-read.x)<0.5, `text x moved from ${read.x} to ${editing.x}`);
    assert.ok(Math.abs(editing.y-read.y)<0.5, `text y moved from ${read.y} to ${editing.y}`);
  });
}

test('settings navigation keeps icons before labels across tab changes and reopen', () => {
  open();
  openSettings();
  const verify = () => assertSettingsNavigation(evaluate(
    `(${measureSettingsNavigation.toString()})(document.querySelector('[role="dialog"]'))`,
  ));
  verify();
  for (const name of ['Editor', 'Shortcuts', 'Advanced', 'Features', 'Developer', 'General']) {
    button(name);
    verify();
  }
  button('Close');
  openSettings();
  verify();
  button('Close');
});

test('settings search clears, finds individual rows and opens their categories', () => {
  open();
  openSettings();
  browser('fill', '#settings-search', 'zzzzzzz');
  browser('wait', '--fn', "document.querySelector('.settings-article').textContent.includes('No settings found')");
  browser('press', 'Escape');
  browser('wait', '--fn', "document.querySelector('#settings-search')?.value === ''");
  browser('fill', '#settings-search', 'wide');
  browser('press', 'Enter');
  browser('wait', '--fn', "document.querySelector('#settings-wide') !== null");
  browser('fill', '#settings-search', 'theme');
  button('Previous settings page');
  assert.equal(evaluate("document.querySelector('#settings-search').value"), '');
  assert.ok(evaluate("!!document.querySelector('#settings-appearance')"));
  button('Next settings page');
  assert.ok(evaluate("!!document.querySelector('#settings-wide')"));
  browser('fill', '#settings-search', 'accent');
  button('Accent color');
  browser('wait', '--fn', "document.querySelector('#settings-accent') !== null");
  assert.equal(evaluate("document.querySelector('#settings-search').value"), '');
  browser('fill', '#settings-search', 'theme');
  button('Clear settings search');
  assert.equal(evaluate("document.activeElement.id"), 'settings-search');
  button('Close');
});

test('appearance preferences start on classic and follow keyboard selection across reopen', () => {
  open();
  evaluate("localStorage.removeItem('radix-color')");
  open();
  openSettings();
  const selected = () => evaluate("document.querySelector('#settings-accent [aria-pressed=true]').id");
  assert.equal(selected(), 'accent-logseq');
  const link = () => evaluate("getComputedStyle([...document.querySelectorAll('#settings-preview span')].find(n => n.textContent === '[[Ideas]]')).color");
  const original = link();
  browser('click', '#accent-logseq');
  browser('press', 'ArrowRight');
  assert.equal(selected(), 'accent-tomato');
  assert.equal(evaluate('document.activeElement.id'), selected());
  assert.notEqual(link(), original);
  browser('press', 'ArrowDown');
  assert.equal(selected(), 'accent-blue');
  browser('press', 'ArrowUp');
  assert.equal(selected(), 'accent-tomato');
  clickInView('#scheme-dark');
  browser('press', 'ArrowLeft');
  assert.equal(evaluate('document.activeElement.id'), 'scheme-light');
  assert.equal(evaluate('document.documentElement.dataset.theme'), 'light');
  button('Close');
  openSettings();
  assert.equal(selected(), 'accent-tomato');
  button('Logseq classic color');
  button('Close');
});

test('modal surfaces retain valid theme colors across mode changes and reopen', () => {
  open();
  openSettings();
  button('General');
  const verify = () => assertModalTheme(evaluate(
    `(${measureModalTheme.toString()})(document.querySelector('[role="dialog"]'))`,
  ));
  for (const mode of ['light', 'dark', 'light']) {
    clickInView('#scheme-' + mode);
    verify();
  }
  button('Close');
  openSettings();
  verify();
  button('Close');
});

for (const surface of ['settings', 'appearance']) {
  test(`${surface} accent choices remain separated and each click selects its own color`, () => {
    open();
    if (surface === 'settings') {
      openSettings();
      button('General');
    } else {
      browser('click', '#head button[aria-label="More"]');
      browser('find', 'role', 'menuitem', 'click', '--name', 'Appearance', '--exact');
    }
    waitForSettingsSurface('#settings-accent');
    const choices = ['none', 'logseq', 'tomato', 'red', 'crimson', 'pink', 'plum',
      'purple', 'violet', 'indigo', 'blue', 'cyan', 'teal', 'green', 'grass', 'orange'];
    for (const mode of ['light', 'dark']) {
      clickInView('#scheme-' + mode);
      evaluate("document.querySelector('#settings-accent').scrollIntoView({block:'center',behavior:'instant'})");
      const controls = evaluate(`(${measureAccentControls.toString()})(document.body)`);
      assertAccentControls(controls);
      controls.forEach((control, index) => {
        button(control.label);
        assert.equal(evaluate("document.documentElement.getAttribute('data-color')"), choices[index]);
        assertThemeAliases(evaluate(`(${measureThemeAliases.toString()})(document.body)`));
        assertThemeAliases(evaluate(`(${measureSemanticAliases.toString()})(document.body)`));
      });
    }
    button('Logseq classic color');
    clickInView('#scheme-light');
    if (surface === 'settings') button('Close');
    else browser('press', 'Escape');
  });
}

test('keymap filter selection retains readable text on its muted surface', () => {
  open();
  openSettings();
  const verify = () => assertKeymapFilterPaint(evaluate(
    `(${measureKeymapFilterPaint.toString()})(document.querySelector('[role="dialog"]'))`,
  ));
  for (const mode of ['light', 'dark', 'light']) {
    button('General');
    clickInView('#scheme-' + mode);
    button('Shortcuts');
    for (const index of [1, 2, 3, 0]) {
      const target = evaluate(`document.querySelectorAll('.shortcut-filter-pills button')[${index}].id`);
      browser('click', `#${target}`);
      verify();
    }
  }
  button('Close');
});

test('keymap query ranks commands, updates counts and clears without replacing its field', () => {
  open();
  openSettings();
  button('Shortcuts');
  const measure = () => evaluate(`(${measureKeymapSearch.toString()})(document.querySelector('[role="dialog"]'))`);
  const inputId = measure().inputId;
  browser('fill', `#${inputId}`, 'mod+k');
  assert.deepEqual(measure().labels, ['Search pages and blocks']);
  browser('fill', `#${inputId}`, 'Undo');
  assertKeymapSearch(measure(), {query: 'Undo', inputId});
  button('Disabled · 1');
  assert.equal(measure().labels.length, 1);
  button('Disabled · 1');
  assertKeymapSearch(measure(), {query: 'Undo', inputId});
  button('Clear search');
  assertKeymapSearch(measure(), {query: '', inputId, focused: true});
  browser('fill', `#${inputId}`, 'zzzz-no-shortcut');
  assertKeymapSearch(measure(), {query: 'zzzz-no-shortcut', inputId});
  button('Clear search');
  assertKeymapSearch(measure(), {query: '', inputId, focused: true});
  button('Close');
});

test('category toggle collapses mixed groups and preserves search and filter round trips', () => {
  open();
  openSettings();
  button('Shortcuts');
  const measure = () => evaluate(`(${measureKeymapCategories.toString()})(document.querySelector('[role="dialog"]'))`);
  const {inputId, commands} = measure();
  const verify = (count, grouped = true, tools = true) => assertKeymapCategories(measure(), {inputId, commands: count, grouped, tools});
  verify(commands);
  button('Basics');
  assert.ok(measure().commands > 0 && measure().commands < commands);
  button('Toggle categories pane');
  verify(0);
  browser('fill', `#${inputId}`, 'Undo');
  verify(11, false, false);
  button('Clear search');
  verify(0);
  button('Disabled · 4');
  verify(4, false);
  button('All · 115');
  verify(0);
  button('Basics');
  assert.ok(measure().commands > 0 && measure().commands < commands);
  button('Toggle categories pane');
  verify(0);
  button('Toggle categories pane');
  verify(commands);
  button('Close');
  openSettings();
  button('Shortcuts');
  assertKeymapCategories(measure(), {inputId: measure().inputId, commands});
  button('Close');
});

test('key search records keys without running shortcuts and retains its filter on dismissal', () => {
  const recording = () => evaluate(`(${measureKeymapRecording.toString()})()`);
  open();
  openSettings();
  button('Shortcuts');
  const input = evaluate("document.querySelector('.cp__shortcut-page-x input').id");
  browser('fill', `#${input}`, 'Undo');
  button('Search by keys');
  assert.equal(evaluate("document.querySelectorAll('.shortcut-filter-popover').length"), 1);
  assert.equal(evaluate(`document.getElementById('${input}').value`), '');
  const triggerId = recording().triggerId;
  browser('press', 'Meta+k');
  browser('wait', '--fn', `document.querySelector('.shortcut-filter-popover [data-shortcut-binding="meta+k"]') !== null`);
  assert.equal(evaluate("document.querySelectorAll('.cp__cmdk-search-input').length"), 0);
  assert.equal(evaluate("document.querySelectorAll('.shortcut-row').length"), 1);
  assertKeymapRecording(recording(), {open: true, stroke: 'meta+k', rows: 1, triggerId});
  browser('press', 'Shift+/');
  browser('wait', '--fn', `document.querySelector('.shortcut-filter-popover [data-shortcut-binding="shift+/"]') !== null`);
  assert.ok(recording().rows.includes('Toggle help'));
  browser('press', 'Tab');
  browser('wait', '--fn', `document.querySelector('.shortcut-filter-popover [data-shortcut-binding="tab"]') !== null`);
  assert.ok(evaluate("document.querySelector('.shortcut-filter-popover').textContent").includes('Tab'));
  browser('press', 'Enter');
  browser('wait', '--fn', `document.querySelector('.shortcut-filter-popover [data-shortcut-binding="enter"]') !== null`);
  assert.ok(evaluate("document.querySelector('.shortcut-filter-popover').textContent").includes('⏎'));
  browser('press', 'Escape');
  browser('wait', '--fn', "document.querySelector('.shortcut-filter-popover') === null");
  assert.equal(evaluate("document.querySelectorAll('.shortcut-filter-popover').length"), 0);
  assert.equal(evaluate("document.querySelectorAll('[role=dialog]').length"), 1);
  assertKeymapRecording(recording(), {open: false, triggerId, focused: true});
  button('Clear keystroke filter');
  assert.ok(evaluate("document.querySelectorAll('.shortcut-row').length") > 100);
  button('Search by keys');
  for (let i = 0; i < 5; i += 1) browser('press', 'PageDown');
  browser('wait', '--fn', "document.querySelectorAll('.shortcut-filter-popover [data-recording-pending] [data-shortcut-binding]').length === 5");
  assertRecordingBounds(evaluate(`(${measureRecordingBounds.toString()})()`));
  button('Remove filter');
  browser('press', 'g');
  browser('press', 'j');
  assert.ok(evaluate("document.querySelector('.shortcut-filter-popover').textContent").includes('J'));
  browser('press', 'Backspace');
  browser('press', 'Escape');
  button('Clear keystroke filter');
  button('Close');
});
