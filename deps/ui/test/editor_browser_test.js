// Run on a disposable origin with clipboard read/write permission.
// The long block fixtures require block/title-max-length of at least 50000.
// Load this file in DevTools, then await runEditorBrowserTests().
// Every assertion drives the production editor and worker, not a mock.
globalThis.runEditorBrowserTests = async function (filter = '') {
  const results = [];
  globalThis.editorBrowserProgress = {results, done: false};
  const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
  const wait = async predicate => {
    for (let i = 0; i < 200; i++) {
      if (await predicate()) return;
      await pause(10);
    }
    throw new Error('Editor did not become ready');
  };
  const input = () => document.querySelector('.ed-input');
  const surface = () => document.querySelector('.block-editor');
  const text = () => surface()?.textContent.replaceAll('\u200b', '');
  const key = (name, modifiers = {}) => {
    const event = new KeyboardEvent('keydown', {
      key: name, bubbles: true, cancelable: true, ...modifiers,
    });
    (input() || document.body).dispatchEvent(event);
    return event;
  };
  const insert = value => input().dispatchEvent(new InputEvent('beforeinput', {
    inputType: 'insertText', data: value, bubbles: true, cancelable: true,
  }));
  const composition = (state, value = '') => input().dispatchEvent(
    new CompositionEvent('composition' + state, {data: value, bubbles: true}),
  );
  const select = async (lo, hi) => {
    key('Home');
    for (let i = 0; i < lo; i++) key('ArrowRight');
    for (let i = lo; i < hi; i++) key('ArrowRight', {shiftKey: true});
    await pause(20);
  };
  const openBeside = uuid => {
    const link = document.createElement('a');
    link.className = 'page-ref';
    link.dataset.uuid = uuid;
    document.body.append(link);
    link.dispatchEvent(new MouseEvent('click', {shiftKey: true, bubbles: true, cancelable: true}));
    link.remove();
  };
  const fixture = async (titles, child = false) => {
    key('Escape');
    await pause(50);
    const name = 'Editor regression ' + crypto.randomUUID();
    const page = await logseq.api.create_page(name, {}, {});
    const blocks = [];
    for (const title of titles)
      blocks.push(await logseq.api.append_block_in_page(name, title, {}));
    if (child) await logseq.api.insert_block(blocks[0].uuid, 'child', {sibling: false});
    location.hash = '#/page/' + page.uuid;
    await wait(() => document.querySelector('#block-content-' + blocks[0].uuid));
    document.querySelector('#block-content-' + blocks[0].uuid).scrollIntoView({block: 'start'});
    document.querySelector('#block-content-' + blocks[0].uuid).click();
    try { await wait(() => input() && document.activeElement === input() && document.querySelector('.ed-caret')); }
    catch (error) { throw new Error(JSON.stringify({fixture: blocks[0].uuid, input: input()?.id, active: document.activeElement?.id, caret: !!document.querySelector('.ed-caret')})); }
    await pause(30);
    return {page, blocks};
  };
  const assert = (condition, evidence) => {
    if (!condition) throw new Error(JSON.stringify(evidence));
  };
  const test = async (name, run) => {
    if (typeof filter === 'function' ? !filter(name) : !name.includes(filter)) return;
    try { results.push({name, passed: true, evidence: await run()}); }
    catch (error) { results.push({name, passed: false, error: String(error), detail: JSON.stringify(error, Object.getOwnPropertyNames(error))}); }
  };

  await wait(() => document.querySelector('.page-blocks-inner'));
  const blockReferenceFixture = async title => {
    key('Escape'); await pause(50);
    const name = 'Block reference regression ' + crypto.randomUUID();
    await logseq.api.create_page(name, {}, {});
    const target = await logseq.api.append_block_in_page(name, title, {});
    return {target, ...(await fixture(['prefix [[' + target.uuid + ']] suffix']))};
  };
  const assertNativeInsertion = phase => {
    const selection = window.getSelection();
    assert(document.activeElement === input() && selection.rangeCount > 0
      && selection.isCollapsed, {phase, active: document.activeElement?.id,
        ranges: selection.rangeCount, collapsed: selection.isCollapsed});
  };
  const prepareNativeMenu = () => {
    const selected = surface().querySelector('.ed-sel').getBoundingClientRect();
    const target = document.elementFromPoint(selected.x + 2, selected.y + selected.height / 2);
    const coordinates = {clientX: selected.x + 2, clientY: selected.y + selected.height / 2};
    target.dispatchEvent(new MouseEvent('mousedown', {
      ...coordinates, button: 2, buttons: 2, bubbles: true, cancelable: true,
    }));
    return {target, coordinates};
  };
  for (const [title, lo, hi, expected] of [
    ['hello world', 6, 11, 'world'],
    ['hello **bold** world', 6, 14, '**bold**'],
    ['a😀中z', 1, 4, '😀中'],
    ['first\nsecond', 0, 12, 'first\nsecond'],
  ]) {
    await test('Regression: native context menu exposes selected text ' + JSON.stringify(title), async () => {
      await fixture([title]); key('Home', {metaKey: true});
      for (const character of title.slice(0, lo)) key('ArrowRight');
      for (const character of title.slice(lo, hi)) key('ArrowRight', {shiftKey: true});
      await pause(20);
      const {target, coordinates} = prepareNativeMenu();
      const selected = window.getSelection().toString().replaceAll('\u200b', '');
      assert(selected.replaceAll('\n', '') === expected.replaceAll('\n', ''), {selected, expected});
      const copied = new DataTransfer();
      target.dispatchEvent(new ClipboardEvent('copy', {clipboardData: copied, bubbles: true, cancelable: true}));
      assert(copied.getData('text/plain') === expected, {copied: copied.getData('text/plain'), expected});
      target.dispatchEvent(new MouseEvent('contextmenu', {...coordinates, button: 2, bubbles: true, cancelable: true}));
      await pause(30);
      assert(document.activeElement === input(), {active: document.activeElement?.id});
      insert('x'); await pause(20); assertNativeInsertion('typing after native menu');
      assert(text() === title.slice(0, lo) + 'x' + title.slice(hi), {value: text()});
    });
  }
  await test('Regression: native context menu preserves a dragged selection', async () => {
    await fixture(['hello world']); key('Home');
    const node = [...surface().querySelectorAll('.ed-r')].find(run => run.textContent === 'hello world').firstChild;
    const point = offset => {
      const range = document.createRange(); range.setStart(node, offset); range.setEnd(node, offset);
      const rect = range.getBoundingClientRect(); return {clientX: rect.x, clientY: rect.y + rect.height / 2};
    };
    const target = node.parentElement;
    target.dispatchEvent(new MouseEvent('mousedown', {...point(6), button: 0, buttons: 1, bubbles: true, cancelable: true}));
    target.dispatchEvent(new MouseEvent('mousemove', {...point(11), buttons: 1, bubbles: true}));
    target.dispatchEvent(new MouseEvent('mouseup', {...point(11), button: 0, bubbles: true}));
    await pause(20);
    const menu = prepareNativeMenu();
    assert(window.getSelection().toString() === 'world', {selected: window.getSelection().toString()});
    menu.target.dispatchEvent(new MouseEvent('contextmenu', {...menu.coordinates, button: 2, bubbles: true, cancelable: true}));
    await pause(30); key('ArrowRight'); await pause(20);
    assertNativeInsertion('dismissing native menu and collapsing selection');
    insert('x'); await pause(20);
    assert(text() === 'hello worldx', {value: text()});
  });
  await test('Regression: consecutive input retains the native insertion selection', async () => {
    await fixture(['base']); key('End');
    for (const character of 'abcdef') {
      insert(character); await pause(20); assertNativeInsertion(character);
    }
    assert(text() === 'baseabcdef', {value: text()});
  });
  await test('Regression: composition preview retains the native insertion selection', async () => {
    await fixture(['base']); key('End');
    composition('start');
    try {
      composition('update', 'ni'); await pause(20);
      assertNativeInsertion('composition preview');
    } finally { composition('end', '你'); }
    await pause(20); assertNativeInsertion('composition commit');
    insert('x'); await pause(20); assertNativeInsertion('continued input');
    assert(text() === 'base你x', {value: text()});
  });
  await test('Regression: collapsing a painted selection restores native insertion', async () => {
    await fixture(['base']); await select(0, 4);
    const range = document.createRange();
    range.selectNodeContents([...surface().querySelectorAll('.ed-r')]
      .find(run => run.textContent === 'base'));
    window.getSelection().removeAllRanges(); window.getSelection().addRange(range);
    assert(!window.getSelection().isCollapsed
      && window.getSelection().getRangeAt(0).cloneContents().textContent === 'base',
      {selected: window.getSelection().getRangeAt(0).cloneContents().textContent});
    key('ArrowRight'); await pause(20); assertNativeInsertion('selection collapsed');
    insert('x'); await pause(20); assertNativeInsertion('continued input');
    assert(text() === 'basex', {value: text()});
  });
  await test('Regression: block references display only the first line', async () => {
    const {target, blocks} = await blockReferenceFixture('first line\nsecond line');
    key('Home', {metaKey: true});
    assert(text() === 'prefix [[first line]] suffix', {value: text(), target: target.uuid});
    key('Escape'); await pause(450);
    const read = document.getElementById('block-content-' + blocks[0].uuid);
    assert(read.textContent.includes('first line') && !read.textContent.includes('second line'), {value: read.textContent});
  });
  await test('Regression: block references navigate and select as immutable units', async () => {
    await blockReferenceFixture('reference content');
    key('Home', {metaKey: true});
    for (let i = 0; i < 7; i++) key('ArrowRight');
    key('ArrowRight');
    await wait(() => input().__lsEd.caret_off === 47);
    key('ArrowLeft');
    await wait(() => input().__lsEd.caret_off === 7);
    key('ArrowRight', {shiftKey: true}); insert('replacement');
    assert(text() === 'prefix replacement suffix', {value: text()});
  });
  await test('Regression: block reference saves preserve UUID identity', async () => {
    const {target, blocks} = await blockReferenceFixture('unique target ' + crypto.randomUUID());
    key('End', {metaKey: true}); insert(' edited'); key('Escape'); await pause(450);
    const saved = (await logseq.api.get_block(blocks[0].uuid)).content;
    assert(saved === 'prefix [[' + target.uuid + ']] suffix edited', {saved, target: target.uuid});
    assert(!(await logseq.api.get_page(target.content)), {createdPage: target.content});
  });
  await test('Regression: block reference math renders LaTeX in edit and read mode', async () => {
    const {blocks} = await blockReferenceFixture('$x^2$\nhidden second line');
    assert(surface().querySelector('.katex'), {value: text()});
    key('Escape'); await pause(450);
    assert(document.getElementById('block-content-' + blocks[0].uuid).querySelector('.katex'), {mode: 'read'});
  });
  const mathEditor = async () => {
    const editor = () => document.querySelector('[data-node-type="math"] .CodeMirror')?.CodeMirror;
    await wait(() => editor()?.hasFocus());
    return editor();
  };
  const pasteSource = (cm, text) => {
    const clipboardData = new DataTransfer();
    clipboardData.setData('text/plain', text);
    cm.getInputField().dispatchEvent(new ClipboardEvent('paste', {clipboardData, bubbles: true, cancelable: true}));
  };
  const sourceKey = (cm, key) => cm.getInputField().dispatchEvent(
    new KeyboardEvent('keydown', {key, code: key, bubbles: true, cancelable: true}));
  for (const [marker, type] of [['$$', 'math'], ['> ', 'quote']]) {
    await test('Regression: leading ' + JSON.stringify(marker) + ' converts while typing', async () => {
      const {blocks: [block]} = await fixture(['']);
      for (const character of marker) insert(character);
      assert(text() === '', {marker, value: text()});
      insert('x');
      if (type === 'math') {
        insert('y');
        input().dispatchEvent(new InputEvent('beforeinput', {
          inputType: 'deleteContentBackward', bubbles: true, cancelable: true,
        }));
        const cm = await mathEditor();
        await wait(() => cm.getValue() === 'x');
        sourceKey(cm, 'Escape');
      } else {
        await wait(() => surface()?.closest('[data-node-type]')?.dataset.nodeType === type && text() === 'x');
        assert(text() === 'x' && document.activeElement === input(), {value: text(), type});
        key('Escape');
      }
      await wait(async () => (await logseq.api.get_block(block.uuid)).content === 'x');
      const saved = await logseq.api.get_block(block.uuid);
      assert(saved[':logseq.property.node/display-type'] === type, {saved});
    });
  }
  await test('Regression: leading greater-than converts to a quote immediately', async () => {
    const {blocks: [block]} = await fixture(['']);
    insert('>');
    await wait(() => surface()?.closest('[data-node-type]')?.dataset.nodeType === 'quote');
    assert(text() === '', {value: text()});
    insert(' '); insert('x'); key('Escape');
    await wait(async () => (await logseq.api.get_block(block.uuid)).content === 'x');
    const saved = await logseq.api.get_block(block.uuid);
    assert(saved[':logseq.property.node/display-type'] === 'quote', {saved});
  });
  await test('Regression: inline math follows the caret without rewriting the formula', async () => {
    const source = 'Energy $E=mc^2$ today';
    const {blocks: [block]} = await fixture([source]);
    key('End');
    await wait(() => surface()?.querySelector('.ed-latex .katex'));
    await select(10, 10);
    assert(!surface().querySelector('.katex') && text() === source, {value: text()});
    key('End');
    await wait(() => surface()?.querySelector('.ed-latex .katex'));
    key('Escape');
    await wait(async () => (await logseq.api.get_block(block.uuid)).content === source);
  });
  for (const before of [false, true]) {
    await test('Regression: math prefix preserves literal source typed ' + (before ? 'before' : 'after'), async () => {
      const {blocks: [block]} = await fixture(['']);
      const source = '# literal [[not a page]]';
      if (before) {
        insert(source); key('Home'); insert('$$');
      } else {
        insert('$'); insert('$'); insert(source);
      }
      await wait(async () => (await logseq.api.get_block(block.uuid)).content === source);
      const saved = await logseq.api.get_block(block.uuid);
      assert(saved[':logseq.property.node/display-type'] === 'math' && !saved[':logseq.property/heading'], {saved});
    });
  }
  await test('Regression: a single leading dollar stays inline through autosave', async () => {
    const {blocks: [block]} = await fixture(['']);
    insert('$');
    await wait(async () => (await logseq.api.get_block(block.uuid)).content === '$$');
    assert(text() === '$$' && !surface().closest('[data-node-type]'), {value: text()});
    insert('x'); insert('$'); insert('!');
    key('Escape');
    await wait(async () => (await logseq.api.get_block(block.uuid)).content === '$x$!');
    const saved = await logseq.api.get_block(block.uuid);
    assert(!saved[':logseq.property.node/display-type'], {saved});
  });
  await test('Regression: math prefix requires a fresh pair even after autosave', async () => {
    const {blocks: [block]} = await fixture(['']);
    insert('$');
    await wait(async () => (await logseq.api.get_block(block.uuid)).content === '$$');
    insert('$');
    const cm = await mathEditor();
    assert(cm.getValue() === '', {value: cm.getValue()});
  });
  await test('Regression: math prefix ignores existing and revisited delimiters', async () => {
    for (const source of ['$$x^2$$ tail', 'tail']) {
      const {blocks: [block]} = await fixture([source]);
      key('Home');
      if (source === 'tail') insert('$');
      await select(1, 1);
      insert('$');
      const expected = source === 'tail' ? '$$$$tail' : '$$$$x^2$$ tail';
      assert(text() === expected, {source, value: text()});
      key('Escape');
      await wait(async () => (await logseq.api.get_block(block.uuid)).content === expected);
      const saved = await logseq.api.get_block(block.uuid);
      assert(!saved[':logseq.property.node/display-type'], {saved});
    }
  });
  await test('Regression: Hide from node applies to blocks opened in a pane', async () => {
    const {blocks} = await fixture(['x', 'y']);
    key('Escape');
    const tag = await logseq.api.get_tag('logseq.class/Math-block');
    const hidden = 'logseq.property.class/hide-from-node';
    try {
      for (const [i, block] of blocks.entries()) {
        if (i) await logseq.api.upsert_block_property(tag.uuid, hidden, false, {});
        await logseq.api.add_block_tag(block.uuid, tag.uuid);
        openBeside(block.uuid);
        const row = () => document.querySelector('.ls-pane[data-active="true"] #ls-block-' + block.uuid);
        await wait(() => row()?.querySelector('[data-node-type="math"]'));
        const chip = row().querySelector('.block-tag[data-tag-uuid="' + tag.uuid + '"]');
        assert(!!chip === (i === 1), {i, chip: chip?.textContent});
      }
    } finally {
      await logseq.api.upsert_block_property(tag.uuid, hidden, true, {});
    }
  });
  await test('Regression: inline markers keep dollar pairing and literal greater-than', async () => {
    await fixture(['a']);
    key('End'); insert('>'); insert('$'); insert('$'); insert('x');
    assert(text() === 'a>$$x$$' && !surface().closest('[data-node-type]'), {value: text()});
  });
  await test('Regression: block prefixes preserve existing text and the caret', async () => {
    for (const [marker, type] of [['$$', 'math'], ['> ', 'quote'], ['1. ', 'number']]) {
      const {blocks: [block]} = await fixture(['中😀']);
      key('Home');
      for (const character of marker) insert(character);
      if (type === 'math') {
        const cm = await mathEditor();
        pasteSource(cm, 'x');
        assert(cm.getValue() === 'x中😀', {marker, value: cm.getValue()});
        sourceKey(cm, 'Escape');
        continue;
      }
      await wait(() => type === 'number'
        ? document.getElementById('dot-' + block.uuid)?.classList.contains('as-order-list')
        : surface()?.closest('[data-node-type]')?.dataset.nodeType === type);
      insert('x');
      assert(text() === 'x中😀', {marker, value: text()});
    }
  });
  await test('Regression: Hide from node preserves neighboring tag links on pages and blocks', async () => {
    const {page, blocks: [block]} = await fixture(['text']);
    key('Escape');
    const visible = await logseq.api.create_tag('Visible ' + crypto.randomUUID(), {});
    const other = await logseq.api.create_tag('Other ' + crypto.randomUUID(), {});
    for (const target of [page, block]) {
      await logseq.api.add_block_tag(target.uuid, visible.uuid);
      await logseq.api.add_block_tag(target.uuid, other.uuid);
    }
    const count = tag => document.querySelectorAll('.block-tag[data-tag-uuid="' + tag.uuid + '"]').length;
    await wait(() => count(visible) === 2 && count(other) === 2);
    for (const hide of [true, false]) {
      await logseq.api.upsert_block_property(other.uuid, 'logseq.property.class/hide-from-node', hide, {});
      await wait(() => count(other) === (hide ? 0 : 2));
      assert(count(visible) === 2, {hide, visible: count(visible)});
    }
  });
  await test('Regression: Hide from node controls Math, Quote and Code tags', async () => {
    const names = ['Math', 'Quote', 'Code'];
    const {blocks} = await fixture(['x', 'words', 'source']);
    key('Escape');
    const tags = await Promise.all(names.map(name => logseq.api.get_tag('logseq.class/' + name + '-block')));
    const hidden = 'logseq.property.class/hide-from-node';
    const row = i => document.getElementById('ls-block-' + blocks[i].uuid);
    const chip = (tag, i) => row(i)?.querySelector('.block-tag[data-tag-uuid="' + tag.uuid + '"]');
    const setHidden = async value => {
      for (const tag of tags) await logseq.api.upsert_block_property(tag.uuid, hidden, value, {});
    };
    for (const [i, tag] of tags.entries()) await logseq.api.add_block_tag(blocks[i].uuid, tag.uuid);
    await wait(() => names.every((name, i) => row(i)?.querySelector('[data-node-type="' + name.toLowerCase() + '"]')));
    assert(!tags.some(chip), {phase: 'default'});
    try {
      await setHidden(false);
      await wait(() => tags.every(chip));
    } finally {
      await setHidden(true);
    }
    await wait(() => !tags.some(chip));
  });
  await test('Regression: actual math block references render LaTeX', async () => {
    const {blocks: [target]} = await fixture(['']);
    insert('/'); insert('math'); await wait(() => document.querySelector('[role=dialog]'));
    key('Enter');
    const cm = await mathEditor();
    pasteSource(cm, 'x^2\nhidden line');
    sourceKey(cm, 'Escape');
    await wait(async () => (await logseq.api.get_block(target.uuid)).content === 'x^2\nhidden line');
    const math = await logseq.api.get_block(target.uuid);
    assert(math[':logseq.property.node/display-type'] === 'math', {math});
    const {blocks} = await fixture(['[[' + target.uuid + ']]']);
    assert(surface().querySelector('.katex'), {value: text()});
    key('Escape'); await pause(450);
    assert(document.getElementById('block-content-' + blocks[0].uuid).querySelector('.katex'), {mode: 'read'});
  });
  await test('Regression: replacing block reference changes the rendered target', async () => {
    const {target, blocks, page} = await blockReferenceFixture('target A');
    const other = await logseq.api.append_block_in_page(page.uuid, 'target B', {});
    key('Home', {metaKey: true}); key('a', {metaKey: true});
    insert('prefix [[' + other.uuid + ']] suffix'); await pause(100);
    assert(text() === 'prefix [[target B]] suffix', {value: text(), first: target.uuid, other: other.uuid});
    key('Escape'); await pause(450);
    assert((await logseq.api.get_block(blocks[0].uuid)).content === 'prefix [[' + other.uuid + ']] suffix', {mode: 'saved'});
  });
  await test('Regression: newly typed block reference cannot retain an interior caret', async () => {
    const {target, blocks} = await blockReferenceFixture('target');
    key('a', {metaKey: true}); insert(''); insert('['); insert('['); insert(target.uuid);
    assert(input().__lsEd.caret_off === 40, {offset: input().__lsEd.caret_off});
    insert('x'); key('Escape'); await pause(450);
    const saved = (await logseq.api.get_block(blocks[0].uuid)).content;
    assert(saved === '[[' + target.uuid + ']]x', {saved, target: target.uuid});
  });
  for (const direction of ['forward', 'backward']) {
    await test('Regression: block reference word deletion stays whole ' + direction, async () => {
      const {target} = await blockReferenceFixture('target');
      key('a', {metaKey: true}); insert(direction === 'forward' ? ' [[' + target.uuid + ']]' : '[[' + target.uuid + ']] ');
      key(direction === 'forward' ? 'Home' : 'End', {metaKey: true});
      key(direction === 'forward' ? 'Delete' : 'Backspace', {altKey: true});
      assert(text() === '', {value: text(), target: target.uuid});
    });
    await test('Regression: block reference merge inserts separator ' + direction, async () => {
      const {target} = await blockReferenceFixture('target');
      const {blocks} = await fixture(['[[' + target.uuid + ']]', 'text']);
      if (direction === 'forward') { key('End', {metaKey: true}); key('Delete'); }
      else {
        document.getElementById('block-content-' + blocks[1].uuid).click(); await wait(() => input()?.id.endsWith(blocks[1].uuid));
        key('Home', {metaKey: true}); key('Backspace');
      }
      await pause(450); key('Escape'); await pause(450);
      const saved = (await logseq.api.get_block(blocks[0].uuid)).content;
      assert(saved === '[[' + target.uuid + ']] text', {saved});
    });
  }
  await test('Regression: wrapped block reference end caret follows its final visual row', async () => {
    await blockReferenceFixture('long reference ' + 'one two three four five six seven eight '.repeat(12));
    key('Home', {metaKey: true}); for (let i = 0; i < 7; i++) key('ArrowRight'); key('ArrowRight');
    const content = document.querySelector('.ed-block-ref');
    const range = document.createRange(); range.selectNodeContents(content);
    const rects = [...range.getClientRects()].filter(r => r.width > 0);
    const last = rects.at(-1);
    await wait(() => input().__lsEd.caret_off === 47
      && Math.abs(document.querySelector('.ed-caret').getBoundingClientRect().top - last.top) < 5);
    const caret = document.querySelector('.ed-caret').getBoundingClientRect();
    assert(Math.abs(caret.top - last.top) < 5 && Math.abs(caret.left - last.right) < 5, {caret: {top: caret.top, left: caret.left}, last: {top: last.top, right: last.right}});
  });
  await test('Regression: wrapped block reference bracket clicks use their visual row', async () => {
    const {target} = await blockReferenceFixture('long reference ' + 'one two three four five six seven eight '.repeat(12));
    const content = document.querySelector('.ed-block-ref');
    const range = document.createRange(); range.selectNodeContents(content);
    const rects = [...range.getClientRects()].filter(r => r.width > 0 && r.height > 0);
    assert(rects.length > 1 && rects[0].top < rects.at(-1).top,
      {rects: rects.map(r => [r.left, r.top, r.width, r.height])});
    const click = async (rect, edge) => {
      const x = edge === 'start' ? rect.left + 4 : rect.right - 4;
      const y = rect.top + rect.height / 2;
      content.dispatchEvent(new MouseEvent('mousedown', {clientX: x, clientY: y, button: 0, buttons: 1, bubbles: true, cancelable: true}));
      content.dispatchEvent(new MouseEvent('mouseup', {clientX: x, clientY: y, button: 0, buttons: 0, bubbles: true, cancelable: true}));
      await pause(30);
    };
    const brackets = [...content.querySelectorAll('.bracket')];
    assert(brackets.length >= 2, {brackets: brackets.length});
    const end = 7 + target.uuid.length + 4;
    await click(brackets.at(-1).getBoundingClientRect(), 'end');
    assert(input().__lsEd.caret_off === end, {edge: 'end', offset: input().__lsEd.caret_off, expected: end});
    await click(brackets[0].getBoundingClientRect(), 'start');
    assert(input().__lsEd.caret_off === 7, {edge: 'start', offset: input().__lsEd.caret_off, expected: 7});
    const last = [...content.getClientRects()].filter(r => r.width > 48).at(-1);
    assert(last, {rects: content.getClientRects().length});
    const interior = {left: last.left + last.width / 4, right: last.right - last.width / 4,
      top: last.top, height: last.height};
    await click(interior, 'end');
    assert(input().__lsEd.caret_off === end, {edge: 'right half', offset: input().__lsEd.caret_off});
    await click(interior, 'start');
    assert(input().__lsEd.caret_off === 7, {edge: 'left half', offset: input().__lsEd.caret_off});
  });
  const clickReadText = async (id, needle, index, center = false) => {
    const content = document.getElementById('block-content-' + id);
    const walker = document.createTreeWalker(content, NodeFilter.SHOW_TEXT);
    let node;
    while ((node = walker.nextNode()) && !node.data.includes(needle)) {}
    assert(node, {needle});
    const range = document.createRange();
    range.setStart(node, node.data.indexOf(needle) + index);
    range.collapse(true);
    if (center) {
      let port = content;
      while (port && !(port.scrollHeight > port.clientHeight
        && /auto|scroll/.test(getComputedStyle(port).overflowY))) port = port.parentElement;
      assert(port, {needle});
      port.scrollTop += range.getBoundingClientRect().top - innerHeight / 2;
      await pause(100);
    }
    const rect = range.getBoundingClientRect();
    const x = rect.x + (index === 0 ? 1 : index === needle.length ? -1 : 0);
    const y = rect.y + rect.height / 2;
    const target = document.elementFromPoint(x, y);
    assert(content.contains(target), {needle, x, y});
    for (const type of ['mousedown', 'mouseup', 'click'])
      target.dispatchEvent(new MouseEvent(type, {bubbles: true, clientX: x, clientY: y}));
    await wait(() => input() && document.activeElement === input() && document.querySelector('.ed-caret'));
    await pause(50);
    const caret = document.querySelector('.ed-caret').getBoundingClientRect();
    assert(Math.abs(caret.x - x) < 2 && Math.abs(caret.y + caret.height / 2 - y) < 3,
      {needle, x, y, caret: caret.toJSON()});
  };
  await test('Regression: click entry preserves a deep line through typing and save', async () => {
    const lines = Array.from({length: 2500}, (_, i) => 'Row ' + String(i).padStart(4, '0') + ' 中文 🦉');
    const limit = 'block/title-max-length';
    const prior = await logseq.api.get_current_graph_configs(limit);
    try {
      await logseq.api.set_current_graph_configs({[limit]: lines.join('\n').length + 1});
      const {blocks: [block]} = await fixture([lines.join('\n')]);
      key('Escape'); await pause(200);
      await clickReadText(block.uuid, lines[1000], 5, true);
      insert('X');
      lines[1000] = 'Row 1X000 中文 🦉';
      key('Escape');
      await wait(async () => (await logseq.api.get_block(block.uuid)).content === lines.join('\n'));
    } finally {
      await logseq.api.set_current_graph_configs({[limit]: prior ?? 10000});
    }
  });
  await test('Regression: Rename reveals a page title above the viewport', async () => {
    const {blocks: [block]} = await fixture(['line\n'.repeat(120) + 'end']);
    key('Escape'); await pause(200);
    const content = document.getElementById('block-content-' + block.uuid);
    content.scrollIntoView({block: 'end'});
    await wait(() => content.getBoundingClientRect().top < 0);
    document.querySelector('.toolbar-dots-btn').click();
    const rename = () => [...document.querySelectorAll('button, [role=menuitem], .lui-text')]
      .find(el => el.textContent.trim() === 'Rename' && el.getClientRects().length);
    await wait(rename);
    rename().click();
    await wait(() => input() && document.activeElement === input() && document.querySelector('.ed-caret'));
    const caret = document.querySelector('.ed-caret').getBoundingClientRect();
    assert(caret.top >= 0 && caret.bottom <= innerHeight, {caret: caret.toJSON()});
    key('Escape');
  });
  await test('Regression: click entry keeps formatted text under the pointer', async () => {
    const cases = [['**bold**', 'bold'], ['`code`', 'code'], ['~~strike~~', 'strike'], ['==highlight==', 'highlight']];
    const {blocks} = await fixture(cases.map(([source]) => source));
    for (const [i, [source, word]] of cases.entries()) {
      key('Escape'); await pause(150);
      await clickReadText(blocks[i].uuid, word, 2);
      assert(input().__lsEd.caret_off === source.indexOf(word) + 2, {word, offset: input().__lsEd.caret_off});
      insert('X'); await pause(40);
      assert(text() === source.replace(word, word.slice(0, 2) + 'X' + word.slice(2)), {word, value: text()});
      key('ArrowLeft'); await pause(40);
      assert(surface().querySelector('.ed-delim:not(.ed-hidden)'), {word});
    }
  });
  await test('Regression: dragging inside folded bold text replaces the visual selection', async () => {
    const {blocks: [block]} = await fixture(['**abcdefghijk**']);
    key('Escape'); await pause(150);
    await clickReadText(block.uuid, 'abcdefghijk', 2);
    const run = [...surface().querySelectorAll('.ed-r')].find(el => el.textContent === 'abcdefghijk');
    const points = [2, 3, 4, 5].map(offset => {
      const range = document.createRange();
      range.setStart(run.firstChild, offset); range.collapse(true);
      const r = range.getBoundingClientRect();
      return {clientX: r.left, clientY: r.top + r.height / 2};
    });
    const send = (type, point) => document.elementFromPoint(point.clientX, point.clientY)
      .dispatchEvent(new MouseEvent(type, {...point, buttons: type === 'mouseup' ? 0 : 1,
        bubbles: true, cancelable: true}));
    send('mousedown', points[0]);
    for (const point of points.slice(1)) {
      send('mousemove', point);
      await pause(30);
    }
    send('mouseup', points.at(-1));
    insert('X'); await pause(40);
    assert(text() === '**abXfghijk**', {value: text()});
  });
  await test('Regression: deletion reveals hidden delimiters before editing them', async () => {
    const source = 'foo **bold** bar';
    const {blocks} = await fixture(Array(4).fill(source));
    for (const [block, offset, direction, expected, word] of [
      [blocks[0], 1, 'Backspace', 'foo **old** bar', false],
      [blocks[1], 3, 'Delete', 'foo **bol** bar', false],
      [blocks[2], 0, 'Backspace', source, true],
      [blocks[3], 4, 'Delete', source, true],
    ]) {
      key('Escape'); await pause(150);
      await clickReadText(block.uuid, 'bold', offset);
      assert(input().__lsEd.caret_off === 6 + offset, {offset, hit: input().__lsEd.caret_off});
      if (!word) key(direction);
      key(direction, {altKey: word}); await pause(40);
      assert(text() === expected && surface().querySelector('.ed-delim:not(.ed-hidden)'),
        {direction, value: text()});
    }
  });
  for (const [direction, suffix] of [['ArrowRight', 'cd'], ['ArrowLeft', 'abcd']]) {
    await test('Regression: undo restores the final keyboard selection after ' + direction, async () => {
      await fixture(['abcd']);
      key('Home');
      key('ArrowRight', {shiftKey: true});
      key(direction, {shiftKey: true});
      insert('X');
      await wait(() => text() === 'X' + suffix);
      key('z', {metaKey: true});
      await wait(() => text() === 'abcd');
      insert('Y');
      await pause(40);
      assert(text() === 'Y' + suffix, {value: text()});
    });
  }
  await test('Regression: Chinese double click selects a word without punctuation or adjacent scripts', async () => {
    const source = '周末去西湖骑行，带上水壶。🦉Logseq';
    await fixture([source]);
    const run = surface().querySelector('.ed-r');
    const range = document.createRange();
    range.setStart(run.firstChild, 3);
    range.setEnd(run.firstChild, 5);
    const r = range.getBoundingClientRect();
    run.dispatchEvent(new MouseEvent('dblclick', {
      clientX: r.right - 2, clientY: r.top + r.height / 2, detail: 2, bubbles: true, cancelable: true,
    }));
    await wait(() => input().__lsEd.caret_off === 5);
    insert('X');
    await wait(() => text() === source.replace('西湖', 'X'));
    key('z', {metaKey: true});
    await wait(() => text() === source && surface().querySelector('.ed-sel'));
    insert('Y');
    await wait(() => text() === source.replace('西湖', 'Y'));
  });
  await test('Regression: click entry never paints the fallback end caret', async () => {
    const value = 'click near the start rather than at the end of this long block';
    const {blocks} = await fixture([value]); key('Escape'); await pause(450);
    const content = document.getElementById('block-content-' + blocks[0].uuid);
    const walker = document.createTreeWalker(content, NodeFilter.SHOW_TEXT);
    const node = walker.nextNode();
    const range = document.createRange(); range.setStart(node, 3); range.collapse(true);
    const rect = range.getBoundingClientRect(); const x = rect.left, y = rect.top + rect.height / 2;
    const positions = [];
    const observer = new MutationObserver(records => {
      for (const record of records) {
        if (record.target.matches?.('.ed-pos') && record.attributeName === 'style' && record.oldValue)
          positions.push(record.oldValue);
      }
    });
    observer.observe(document.body, {subtree: true, attributes: true, attributeOldValue: true});
    try {
      for (const type of ['mousedown', 'mouseup', 'click']) content.dispatchEvent(new MouseEvent(type, {bubbles: true, clientX: x, clientY: y}));
      await wait(() => input() && document.activeElement === input()); await pause(100);
      assert(input().__lsEd.caret_off === 3, {offset: input().__lsEd.caret_off});
      const editorLeft = surface().getBoundingClientRect().left;
      const limit = x - editorLeft + 20;
      const painted = positions.map(p => /padding(?:-inline|-left)?:\s*([\d.]+)px/.exec(p)?.[1]).filter(Boolean).map(Number);
      assert(painted.every(px => px < limit), {positions, painted, limit});
      return {positions, offset: input().__lsEd.caret_off};
    } finally { observer.disconnect(); }
  });
  await test('Regression: master autopair preserves selected whitespace', async () => {
    for (const opener of ['[', '$']) {
      await fixture(['a  b']); await select(1, 3); insert(opener);
      const closer = opener === '[' ? ']' : '$';
      assert(text() === 'a' + opener + closer + '  b', {opener, value: text()});
    }
  });
  await test('Regression: master autopair closer overtypes selected content', async () => {
    await fixture(['a]bc']); await select(1, 3); insert(']');
    assert(text() === 'a]bc' && input().__lsEd.caret_off === 2, {value: text(), offset: input().__lsEd.caret_off});
  });
  await test('Block completion inserts a cloze and keeps the caret inside after Unicode', async () => {
    const {blocks: [block]} = await fixture(['中🦉']);
    key('End');
    for (const char of ' /Cloze') insert(char);
    await wait(() => document.querySelector('a.menu-link.chosen[id^="ac-"]')?.innerText.includes('Cloze'));
    key('Enter');
    await wait(() => input().__lsEd.caret_off === '中🦉 {{cloze '.length);
    insert('答案');
    key('Escape');
    const expected = '中🦉 {{cloze 答案}}';
    await wait(async () => (await logseq.api.get_block(block.uuid)).content === expected);
  });
  await test('Regression: master slash Backspace deletes only the trigger', async () => {
    await fixture(['//']); key('Home', {metaKey: true}); key('ArrowRight'); key('Backspace');
    await wait(() => text() === '/');
    assert(text() === '/', {value: text()});
  });
  await test('Regression: moving caret stays visible and resumes idle blinking', async () => {
    await fixture(['arrow visibility']); key('Home'); await pause(400);
    for (const direction of ['ArrowRight', 'ArrowLeft']) {
      const caret = document.querySelector('.ed-caret');
      caret.getAnimations()[0].currentTime = 750;
      key(direction);
      await new Promise(requestAnimationFrame);
      assert(getComputedStyle(caret).opacity === '1', {direction, opacity: getComputedStyle(caret).opacity});
    }
    const caret = document.querySelector('.ed-caret');
    const states = new Set();
    for (let i = 0; i < 12; i++) { states.add(getComputedStyle(caret).opacity); await pause(100); }
    assert(states.has('0') && states.has('1'), {states: [...states]});
  });
  await test('Regression: vertical caret movement is visible when its new row paints', async () => {
    await fixture(['first line\nsecond line']); key('Home', {metaKey: true});
    const caret = document.querySelector('.ed-caret');
    const move = async (direction, before, sign) => {
      caret.getAnimations()[0].currentTime = 750;
      await new Promise(requestAnimationFrame);
      assert(getComputedStyle(caret).opacity === '0', {direction, phase: 'hidden', opacity: getComputedStyle(caret).opacity});
      key(direction);
      await new Promise(requestAnimationFrame);
      const after = caret.getBoundingClientRect().y;
      const opacity = getComputedStyle(caret).opacity;
      assert((after - before) * sign > 10 && opacity === '1', {direction, before, after, opacity});
      return after;
    };
    const second = await move('ArrowDown', caret.getBoundingClientRect().y, 1);
    await move('ArrowUp', second, -1);
  });
  for (const [name, modifiers] of [
    ['f', {ctrlKey: true}], ['b', {ctrlKey: true}],
    ['a', {ctrlKey: true}], ['e', {ctrlKey: true}],
    ['n', {ctrlKey: true}], ['p', {ctrlKey: true}],
    ['ArrowRight', {}], ['ArrowLeft', {}], ['Home', {}], ['End', {}],
  ]) {
    await test('Native caret: repeated navigation stays visible ' + name, async () => {
      await fixture([Array(12).fill('a sufficiently long line').join('\n')]);
      key('Home', {metaKey: true});
      for (let i = 0; i < 5; i++) key('ArrowDown');
      for (let i = 0; i < 8; i++) key('ArrowRight');
      await pause(30);
      const caret = document.querySelector('.ed-caret');
      for (let i = 0; i < 4; i++) {
        caret.getAnimations()[0].currentTime = 750;
        key(name, {...modifiers, repeat: i > 0});
        await new Promise(requestAnimationFrame);
        assert(document.querySelector('.ed-caret') === caret && getComputedStyle(caret).opacity === '1',
          {name, i, opacity: getComputedStyle(caret).opacity});
      }
    });
  }
  await test('Native caret: navigation updates geometry before returning to the browser', async () => {
    await fixture(['a long enough line for immediate navigation']); key('Home'); await pause(400);
    for (const [name, modifiers, direction] of [
      ['ArrowRight', {}, 1], ['f', {ctrlKey: true}, 1],
      ['ArrowLeft', {}, -1], ['b', {ctrlKey: true}, -1],
    ]) {
      const before = document.querySelector('.ed-caret').getBoundingClientRect().x;
      key(name, modifiers);
      const after = document.querySelector('.ed-caret').getBoundingClientRect().x;
      assert((after - before) * direction > 0, {name, before, after});
    }
  });
  await test('Native caret: text insertion and deletion restart the visible blink phase', async () => {
    await fixture(['native blink']); key('End'); await pause(30);
    const caret = document.querySelector('.ed-caret');
    for (const action of [() => insert('x'), () => key('Backspace'), () => key('h', {ctrlKey: true})]) {
      caret.getAnimations()[0].currentTime = 750;
      action(); await new Promise(requestAnimationFrame);
      assert(getComputedStyle(caret).opacity === '1', {opacity: getComputedStyle(caret).opacity});
    }
    const states = new Set();
    for (let i = 0; i < 12; i++) { states.add(getComputedStyle(caret).opacity); await pause(100); }
    assert(states.has('0') && states.has('1'), {states: [...states]});
  });
  await test('Native caret: readline shortcuts navigate visual rows and extend selection', async () => {
    await fixture(['one two three four five six seven eight nine ten '.repeat(30)]);
    key('Home', {metaKey: true});
    const first = document.querySelector('.ed-caret').getBoundingClientRect().y;
    key('n', {ctrlKey: true}); await wait(() => input().__lsEd.caret_off > 0);
    const second = document.querySelector('.ed-caret').getBoundingClientRect().y;
    assert(second > first + 10, {first, second});
    const wrapped = input().__lsEd.caret_off;
    key('p', {ctrlKey: true}); await wait(() => input().__lsEd.caret_off === 0);
    key('n', {ctrlKey: true}); await wait(() => input().__lsEd.caret_off === wrapped);
    key('e', {ctrlKey: true}); await wait(() => input().__lsEd.caret_off === text().length);
    key('a', {ctrlKey: true}); await wait(() => input().__lsEd.caret_off === 0);
    key('n', {ctrlKey: true, shiftKey: true}); await wait(() => surface().querySelector('.ed-sel')); insert('X');
    assert(text().startsWith('X') && text().length < 48 * 30, {value: text()});
  });
  await test('Regression: wrapped lines support Down Up Home End and selection', async () => {
    const value = 'First line wraps naturally: ' + 'one two three four five six seven eight nine ten '.repeat(12);
    const {blocks} = await fixture([value, 'next']); key('Home', {metaKey: true});
    const top = document.querySelector('.ed-caret').getBoundingClientRect().top;
    key('ArrowDown');
    const next = document.querySelector('.ed-caret').getBoundingClientRect().top;
    assert(next > top + 10 && input().id.endsWith(blocks[0].uuid), {top, next, id: input().id});
    key('Home'); const lo = input().__lsEd.caret_off;
    key('End'); const hi = input().__lsEd.caret_off;
    assert(hi > lo, {lo, hi});
    key('Home'); key('ArrowUp');
    assert(input().__lsEd.caret_off === 0, {offset: input().__lsEd.caret_off});
    key('ArrowDown', {shiftKey: true}); insert('X');
    assert(text().startsWith('X') && text().length < value.length, {text: text()});
  });
  await test('Regression: wrapped unbroken text has consistent row navigation', async () => {
    const {blocks} = await fixture(['a'.repeat(600), 'next']); key('Home', {metaKey: true});
    const initial = document.querySelector('.ed-caret').getBoundingClientRect().top;
    key('ArrowDown'); key('Home'); const start = input().__lsEd.caret_off;
    const second = document.querySelector('.ed-caret').getBoundingClientRect().top;
    assert(start > 0 && second > initial + 10, {start, initial, second});
    key('ArrowUp'); assert(input().__lsEd.caret_off === 0 && input().id.endsWith(blocks[0].uuid), {offset: input().__lsEd.caret_off});
    key('ArrowDown'); assert(document.querySelector('.ed-caret').getBoundingClientRect().top > initial + 10, {offset: input().__lsEd.caret_off});
  });
  await test('Regression: Enter and indent keep following rows mounted', async () => {
    const {blocks} = await fixture(['parent', 'current', ...Array.from({length: 20}, (_, i) => 'following ' + i)]);
    await wait(() => document.getElementById('block-content-' + blocks.at(-1).uuid));
    const contents = blocks.slice(2).map(b => document.getElementById('block-content-' + b.uuid));
    const removed = [];
    const observer = new MutationObserver(records => {
      for (const record of records) for (const node of record.removedNodes)
        for (const content of contents) if (node === content || node.contains?.(content)) removed.push(content.id);
    });
    observer.observe(document.querySelector('.page-blocks-inner'), {childList: true, subtree: true});
    try {
      key('End'); key('Enter'); await pause(450); key('Tab'); await pause(450);
      assert(removed.length === 0 && contents.every((node, i) => node === document.getElementById('block-content-' + blocks[i + 2].uuid)), {removed});
    } finally { observer.disconnect(); }
  });
  await test('Regression: arrow navigation stays within a frame budget', async () => {
    await fixture(['a'.repeat(600)]); key('Home', {metaKey: true}); await pause(400);
    const samples = [];
    for (let i = 0; i < 60; i++) {
      const start = performance.now();
      key('ArrowRight', {repeat: i > 0});
      samples.push(performance.now() - start);
      await new Promise(requestAnimationFrame);
    }
    const sorted = [...samples].sort((a, b) => a - b);
    const p95 = sorted[Math.floor(sorted.length * .95)];
    assert(p95 < 8.33, {p95, samples});
    assert(input().__lsEd.caret_off === 60, {offset: input().__lsEd.caret_off});
    return {p95, median: sorted[Math.floor(sorted.length / 2)]};
  });
  await test('Regression: edit references retain brackets and URL geometry', async () => {
    const {blocks} = await fixture(['prefix [[reference label]] https://example.com/path tail']);
    key('Escape'); await pause(450);
    const read = document.querySelector('#block-content-' + blocks[0].uuid + ' a.external-link');
    const readStyle = getComputedStyle(read);
    const readText = document.createRange(); readText.selectNodeContents(read);
    const expected = {font: readStyle.font, color: readStyle.color, height: [...readText.getClientRects()].at(-1).height};
    document.getElementById('block-content-' + blocks[0].uuid).click(); await wait(() => input());
    key('Home', {metaKey: true});
    const reference = document.querySelector('.ed-page-ref');
    const url = document.querySelector('.ed-url');
    assert(reference.textContent === '[[reference label]]', {reference: reference.textContent});
    const actual = getComputedStyle(url);
    assert(actual.font === expected.font && actual.color === expected.color && Math.abs(url.getBoundingClientRect().height - expected.height) <= 1,
      {expected, actual: {font: actual.font, color: actual.color, height: url.getBoundingClientRect().height}});
  });
  await test('Regression: entering a rendered reference block reuses loaded titles', async () => {
    key('Escape'); await pause(50);
    const name = 'Loaded reference ' + crypto.randomUUID();
    const target = await logseq.api.create_page(name, {}, {});
    const {blocks} = await fixture(['[[' + target.uuid + ']] [[' + target.uuid + ']]']);
    key('Escape'); await pause(450);
    const original = Worker.prototype.postMessage;
    const requests = [];
    Worker.prototype.postMessage = function(message, ...rest) {
      requests.push(JSON.stringify(message));
      return original.call(this, message, ...rest);
    };
    try {
      document.getElementById('block-content-' + blocks[0].uuid).click();
      await wait(() => input() && document.activeElement === input());
      const pulls = requests.filter(m => m.includes('thread-api/pull'));
      assert(pulls.length === 0 && text().includes(name), {pulls, value: text()});
    } finally { Worker.prototype.postMessage = original; }
  });
  for (const url of ['http://example.com/path', 'https://example.com/path']) {
    await test('Regression: URL deletes character by character ' + url, async () => {
      const {blocks} = await fixture([url]); key('End', {metaKey: true});
      key('Backspace'); await wait(() => text() === url.slice(0, -1));
      assert(text() === url.slice(0, -1), {value: text()});
      key('Home', {metaKey: true}); key('Delete'); await wait(() => text() === url.slice(1, -1));
      assert(text() === url.slice(1, -1), {value: text()});
      key('Escape'); await pause(450);
      assert((await logseq.api.get_block(blocks[0].uuid)).content === url.slice(1, -1), {value: text()});
    });
  }
  for (const [opener, closer, pairWithoutSelection] of [
    ['[', ']', true], ['{', '}', true], ['(', ')', true], ['`', '`', true], ['~', '~', true],
    ['*', '*', false], ['_', '_', false], ['^', '^', false], ['=', '=', false], ['/', '/', false], ['+', '+', false], ['$', '$', true],
  ]) {
    await test('Regression: master autopair ' + opener, async () => {
      await fixture(['']); insert(opener);
      assert(text() === (pairWithoutSelection ? opener + closer : opener), {opener, value: text()});
      if (pairWithoutSelection) {
        key('Backspace'); await wait(() => text() === '');
      }
      await fixture(['word']); await select(0, 4); insert(opener);
      assert(text() === opener + 'word' + closer, {opener, wrapped: text()});
      insert('X'); assert(text() === opener + 'X' + closer, {opener, replaced: text()});
    });
  }
  await test('Regression: deletion commands publish text and caret in the key event', async () => {
    await fixture(['abc']);
    key('End');
    insert('[');
    key('Backspace');
    assert(text() === 'abc' && input().__lsEd.caret_off === 3, {value: text(), offset: input().__lsEd.caret_off});
    key('Backspace');
    assert(text() === 'ab' && input().__lsEd.caret_off === 2, {value: text(), offset: input().__lsEd.caret_off});
    key('Home');
    key('Delete');
    assert(text() === 'b' && input().__lsEd.caret_off === 0, {value: text(), offset: input().__lsEd.caret_off});
  });

  await test('Regression: nested reference autopair deletion and overtype', async () => {
    await fixture(['']); insert('['); insert('['); await pause(50);
    assert(text() === '[[]]' && input().__lsEd.caret_off === 2, {value: text(), offset: input().__lsEd.caret_off});
    key('Backspace'); assert(text() === '[]' && input().__lsEd.caret_off === 1, {value: text(), offset: input().__lsEd.caret_off});
    key('Backspace'); await wait(() => text() === '');
    insert('['); insert('['); insert(']'); insert(']');
    assert(text() === '[[]]' && input().__lsEd.caret_off === 4, {value: text(), offset: input().__lsEd.caret_off});
    await fixture(['abc']); key('End'); insert('(');
    assert(text() === 'abc(', {value: text()});
    await fixture(['']); insert('`'); insert('`'); insert('`');
    await wait(() => document.querySelector('.cm-content'));
    assert(document.querySelector('.cm-content').textContent === '', {phase: 'code block'});
  });

  await test('Multiline flow preserves empty lines and caret navigation', async () => {
    const {blocks} = await fixture(['first\n\nthird\nlast']);
    key('Home', {metaKey: true});
    const top = document.querySelector('.ed-caret').getBoundingClientRect().top;
    key('ArrowDown'); key('Home');
    const blank = document.querySelector('.ed-caret').getBoundingClientRect().top;
    assert(blank > top + 10, {top, blank});
    insert('B'); key('ArrowDown'); key('Home'); insert('C');
    key('End', {metaKey: true});
    const end = document.querySelector('.ed-caret').getBoundingClientRect().top;
    insert('\n\n');
    const trailing = document.querySelector('.ed-caret').getBoundingClientRect().top;
    assert(trailing > end + 20, {end, trailing});
    key('Backspace'); key('Backspace'); key('Escape'); await pause(450);
    const stored = await logseq.api.get_block(blocks[0].uuid);
    assert(stored.content === 'first\nB\nCthird\nlast', {content: stored.content});
  });
  await test('Multiline flow keeps source spans through selection and reference reveal', async () => {
    await fixture(['first\n[[flow page]]\nlast']);
    key('Home', {metaKey: true});
    for (let i = 0; i < 6; i++) key('ArrowRight');
    await wait(() => surface().querySelector('.ed-raw') && document.activeElement === input());
    key('Home', {metaKey: true});
    for (let i = 0; i < 7; i++) key('ArrowRight', {shiftKey: true});
    assert(document.querySelectorAll('.ed-sel').length >= 2, {selection: document.querySelectorAll('.ed-sel').length});
    insert('X');
    assert(text().startsWith('X[flow page]]\nlast'), {text: text()});
  });
  await test('Multiline flow crosses a bounded flow edge into an empty line', async () => {
    const lines = Array.from({length: 65}, (_, i) => 'Line ' + i);
    lines[31] = '[[flow edge]]'; lines[32] = '';
    const {blocks} = await fixture([lines.join('\n')]);
    const expected = (await logseq.api.get_block(blocks[0].uuid)).content.split('\n');
    key('Home', {metaKey: true});
    for (let i = 0; i < 31; i++) key('ArrowDown');
    key('End');
    const edge = document.querySelector('.ed-caret').getBoundingClientRect().top - surface().getBoundingClientRect().top;
    key('ArrowDown'); key('Home');
    const viewportTop = document.querySelector('.ed-caret').getBoundingClientRect().top;
    const blank = viewportTop - surface().getBoundingClientRect().top;
    assert(blank > edge + 10 && viewportTop > 48 && viewportTop < innerHeight - 24,
      {edge, blank, viewportTop, viewportHeight: innerHeight});
    insert('B'); key('ArrowDown'); key('Home'); insert('C');
    key('Escape'); await pause(450);
    expected[32] = 'B'; expected[33] = 'CLine 33';
    const stored = await logseq.api.get_block(blocks[0].uuid);
    assert(stored.content === expected.join('\n'), {content: stored.content});
  });
  await test('Multiline atomic content is rendered once across a flow edge', async () => {
    const prefix = Array(30).fill('plain').join('\n');
    const content = prefix + '\n$$' + Array(20).fill('x').join('\n') + '$$\ntail';
    const {blocks} = await fixture([content]);
    key('Home', {metaKey: true});
    assert(document.querySelectorAll('.ed-pill.ed-latex').length === 1,
      {pills: document.querySelectorAll('.ed-pill.ed-latex').length});
    document.querySelector('.ed-pill.ed-latex').click();
    assert(document.querySelectorAll('.ed-raw.ed-latex').length === 1 && document.activeElement === input(),
      {raw: document.querySelectorAll('.ed-raw.ed-latex').length});
    key('Escape'); await pause(450);
    const stored = await logseq.api.get_block(blocks[0].uuid);
    assert(stored.content === content, {content: stored.content});
  });
  await test('Stationary caret avoids repeated IME anchor style writes', async () => {
    await fixture(['stationary']); key('Home'); await pause(400);
    let writes = 0;
    const observer = new MutationObserver(records => writes += records.length);
    observer.observe(input(), {attributes: true, attributeFilter: ['style']});
    try {
      key('Home'); key('Home'); await pause(30);
      assert(writes === 0, {writes});
    } finally { observer.disconnect(); }
  });

  for (const logical of [false, true]) {
    await test('Outdent configuration ' + (logical ? 'logical' : 'direct'), async () => {
      key('Escape'); await pause(50);
      const prior = await logseq.api.get_current_graph_configs('editor/logical-outdenting?');
      try {
        await logseq.api.set_current_graph_configs({'editor/logical-outdenting?': logical});
        const name = 'Outdent regression ' + crypto.randomUUID();
        const page = await logseq.api.create_page(name, {}, {});
        const parent = await logseq.api.append_block_in_page(name, 'parent', {});
        const before = await logseq.api.insert_block(parent.uuid, 'before', {sibling: false});
        const current = await logseq.api.insert_block(before.uuid, 'abcdef', {sibling: true});
        const after = await logseq.api.insert_block(current.uuid, 'after', {sibling: true});
        const own = await logseq.api.insert_block(current.uuid, 'own', {sibling: false});
        location.hash = '#/page/' + page.uuid;
        await wait(() => document.querySelector('#block-content-' + current.uuid));
        document.querySelector('#block-content-' + current.uuid).click();
        await wait(() => input() && document.activeElement === input());
        await select(2, 2); insert('X'); key('Tab', {shiftKey: true});
        await wait(async () => (await logseq.api.get_page_blocks_tree(page.uuid)).length === 2);
        await pause(150);
        const tree = await logseq.api.get_page_blocks_tree(page.uuid);
        const parentChildren = tree[0].children.map(b => b.uuid);
        const ownChildren = tree[1].children.map(b => b.uuid);
        assert(JSON.stringify(parentChildren) === JSON.stringify(logical ? [before.uuid, after.uuid] : [before.uuid])
          && JSON.stringify(ownChildren) === JSON.stringify(logical ? [own.uuid] : [own.uuid, after.uuid])
          && tree[1].uuid === current.uuid && tree[1].content === 'abXcdef'
          && input()?.id.includes(current.uuid) && document.activeElement === input(),
          {logical, parentChildren, ownChildren, title: tree[1].content, active: input()?.id});
        insert('Y'); key('Escape'); await pause(450);
        const stored = await logseq.api.get_block(current.uuid);
        assert(stored.content === 'abXYcdef', {logical, content: stored.content});
      } finally {
        await logseq.api.set_current_graph_configs({'editor/logical-outdenting?': prior ?? false});
      }
    });
  }

  for (const [kind, left] of [
    ['reference', 'prefix [[merge reference]]'],
    ['tag', 'prefix #merge-tag'],
    ['URL', 'prefix https://example.test/path'],
    ['plain', 'prefix'],
  ]) for (const direction of ['Backspace', 'Delete']) {
    await test('Merge separator ' + kind + ' ' + direction, async () => {
      const {page, blocks} = await fixture([left, 'suffix']);
      const prefix = (await logseq.api.get_block(blocks[0].uuid)).content;
      if (direction === 'Backspace') {
        key('Escape'); await pause(60);
        document.querySelector('#block-content-' + blocks[1].uuid).click();
        await wait(() => input()?.id.includes(blocks[1].uuid) && document.activeElement === input());
        key('Home');
      } else key('End');
      key(direction);
      await wait(async () => (await logseq.api.get_page_blocks_tree(page.uuid)).length === 1);
      await pause(100);
      const stored = await logseq.api.get_block(blocks[0].uuid);
      const expected = prefix + (kind === 'plain' ? '' : ' ') + 'suffix';
      assert(stored.content === expected && input()?.id.includes(blocks[0].uuid)
        && document.activeElement === input(), {kind, direction, expected, actual: stored.content, active: document.activeElement?.id});
      insert('X'); key('Escape'); await pause(450);
      const continued = await logseq.api.get_block(blocks[0].uuid);
      assert(continued.content === expected.replace(/suffix$/, 'Xsuffix'),
        {kind, direction, actual: continued.content});
    });
  }

  await test('Unicode before an opening parenthesis', async () => {
    await fixture(['中文😀']);
    key('End'); insert('('); await pause(30);
    assert(text() === '中文😀(', {text: text()});
  });
  await test('Enter replaces selected text', async () => {
    const {page} = await fixture(['abcDEFghi']);
    await select(3, 6); key('Enter'); await pause(600);
    const blocks = await logseq.api.get_page_blocks_tree(page.uuid);
    const titles = blocks.map(block => block.content);
    assert(JSON.stringify(titles) === JSON.stringify(['abc', 'ghi']), {titles});
  });
  await test('Enter at start preserves content identity and children', async () => {
    const {page, blocks} = await fixture(['original'], true);
    key('Home'); key('Enter'); await pause(600);
    const tree = await logseq.api.get_page_blocks_tree(page.uuid);
    assert(tree.length === 2 && tree[0].content === '' && tree[1].uuid === blocks[0].uuid
      && tree[1].content === 'original' && tree[1].children.length === 1, {tree});
  });
  for (const [title, prefix, lo, hi, remaining] of [
    ['selected suffix', '', 0, 9, 'suffix'],
    ['original', '  ', 2, 2, 'original'],
    ['selected suffix', '  ', 2, 11, 'suffix'],
  ]) await test('Enter before nonblank suffix preserves identity ' + prefix + title, async () => {
    const {page, blocks} = await fixture([title], true);
    if (prefix) { key('Home'); insert(prefix); }
    await select(lo, hi); key('Enter');
    await pause(600);
    const tree = await logseq.api.get_page_blocks_tree(page.uuid);
    assert(tree[0].content === '' && tree[1].uuid === blocks[0].uuid
      && tree[1].content === remaining && tree[1].children.length === 1
      && input()?.id.includes(tree[0].uuid) && document.activeElement === input(),
      {title, lo, hi, tree, active: document.activeElement?.id});
  });
  await test('Enter at zoomed root start inserts a child', async () => {
    const {page, blocks} = await fixture(['zoomed root']);
    key('.', {metaKey: true});
    await wait(() => location.hash.includes(blocks[0].uuid) && input()?.id.includes(blocks[0].uuid)
      && input().closest('.cp__page-inner-wrap')?.querySelector('.breadcrumb--block-page')
      && document.activeElement === input());
    key('Home'); key('Enter'); await pause(600);
    const tree = await logseq.api.get_page_blocks_tree(page.uuid);
    const stored = tree.find(b => b.uuid === blocks[0].uuid);
    assert(stored.content === '' && stored.children.length === 1
      && stored.children[0].content === 'zoomed root', {tree});
  });
  await test('Cancelling IME preserves selection text', async () => {
    await fixture(['abcDEFghi']); await select(3, 6);
    composition('start'); composition('update', '中'); composition('end');
    await pause(30); assert(text() === 'abcDEFghi', {text: text()});
  });
  await test('IME preedit is visible and committed only once', async () => {
    const {blocks} = await fixture(['abcDEFghi']); await select(3, 6);
    composition('start'); composition('update', '中文'); await pause(30);
    assert(text() === 'abc中文ghi', {text: text()});
    await pause(450);
    const stored = await logseq.api.get_block(blocks[0].uuid);
    assert(stored.content === 'abcDEFghi', {stored});
    composition('end', '中文'); await pause(30);
    assert(text() === 'abc中文ghi', {text: text()});
  });
  await test('IME owns candidate arrows and structural shortcuts', async () => {
    await fixture(['first', 'second']); const original = input().id;
    key('End'); composition('start'); composition('update', '中');
    key('ArrowDown', {isComposing: true}); await pause(30);
    assert(input()?.id === original, {original, active: input()?.id});
    key('Enter', {shiftKey: true, isComposing: true});
    key('Delete', {isComposing: true}); await pause(30);
    composition('end'); await pause(30);
    assert(input()?.id === original && text() === 'first', {text: text(), active: input()?.id});
  });
  await test('Clipboard shortcuts reach native clipboard events', async () => {
    await fixture(['clipboard']);
    const prevented = ['c', 'x', 'v'].map(name => key(name, {metaKey: true}).defaultPrevented);
    assert(prevented.every(value => !value), {prevented});
  });
  await test('Caret follows insertion on the next frame without remount', async () => {
    await fixture(['ab']); key('End'); await pause(20);
    const caret = document.querySelector('.ed-caret');
    const before = caret.getBoundingClientRect().x; insert('x');
    await new Promise(resolve => requestAnimationFrame(resolve));
    const current = document.querySelector('.ed-caret');
    assert(current === caret && current.getBoundingClientRect().x > before,
      {exists: !!current, same: current === caret, before, after: current?.getBoundingClientRect().x});
  });
  await test('Caret geometry is measured after the content patch once', async () => {
    await fixture(['geometry']); key('End'); await pause(30);
    let calls = 0;
    const original = Range.prototype.getClientRects;
    Range.prototype.getClientRects = function (...args) {
      calls++; return Reflect.apply(original, this, args);
    };
    try { insert('X'); }
    finally { Range.prototype.getClientRects = original; }
    assert(calls === 1 && text() === 'geometryX', {calls, text: text()});
  });
  await test('IME input anchor follows the visible caret after insertion', async () => {
    await fixture(['anchor']); key('End'); insert('XYZ');
    const scratch = input().getBoundingClientRect();
    const caret = document.querySelector('.ed-caret').getBoundingClientRect();
    assert(Math.abs(scratch.x - caret.x) <= 1 && Math.abs(scratch.y - caret.y) <= 1,
      {scratch: scratch.toJSON(), caret: caret.toJSON()});
  });
  await test('Remount key is consumed by one owner', async () => {
    const {blocks} = await fixture(['ownership']);
    let targetCalls = 0;
    const target = event => { if (event.key === 'Home') targetCalls++; };
    document.body.addEventListener('keydown', target);
    try {
      document.body.dispatchEvent(new KeyboardEvent('keydown', {
        key: 'Home', bubbles: true, cancelable: true,
      }));
      insert('X'); key('Escape'); await pause(450);
      const stored = await logseq.api.get_block(blocks[0].uuid);
      assert(targetCalls === 0 && stored.content === 'Xownership',
        {targetCalls, content: stored.content});
    } finally { document.body.removeEventListener('keydown', target); }
  });
  await test('Measured line navigation publishes the new caret', async () => {
    await fixture(['alpha beta']);
    key('End', {metaKey: true});
    assert(input().__lsEd.caret_off === 10, {phase: 'end', caret: input().__lsEd.caret_off});
    key('Home');
    assert(input().__lsEd.caret_off === 0, {phase: 'home', caret: input().__lsEd.caret_off});
    key('End');
    assert(input().__lsEd.caret_off === 10, {phase: 'end again', caret: input().__lsEd.caret_off});
  });
  await test('Immediate Undo and Redo preserve typed text', async () => {
    const {blocks} = await fixture(['base']); key('End'); insert('suffix');
    key('z', {metaKey: true}); await pause(600);
    key('z', {metaKey: true, shiftKey: true}); await pause(600);
    const stored = await logseq.api.get_block(blocks[0].uuid);
    assert(stored?.content === 'basesuffix', {stored, text: text()});
  });
  await test('Rejected autosave keeps unsaved text dirty', async () => {
    const {blocks} = await fixture(['base']); key('End');
    const original = Worker.prototype.postMessage;
    let rejected = false;
    Worker.prototype.postMessage = function (message, ...rest) {
      if (!rejected && message.argumentList?.[0]?.value === 'thread-api/apply-outliner-ops') {
        rejected = true; throw new Error('Injected editor save rejection');
      }
      return Reflect.apply(original, this, [message, ...rest]);
    };
    try { insert('suffix'); await pause(500); }
    finally { Worker.prototype.postMessage = original; }
    assert(rejected, {rejected});
    await logseq.api.update_block(blocks[0].uuid, 'remote'); await pause(600);
    assert(text() === 'basesuffix', {text: text()});
    key('Escape'); await pause(450);
    const stored = await logseq.api.get_block(blocks[0].uuid);
    assert(stored.content === 'basesuffix', {stored});
  });
  await test('Rejected Enter restores the original editor and queued input', async () => {
    const {page, blocks} = await fixture(['before']); key('End');
    const original = Worker.prototype.postMessage;
    let rejected = false;
    Worker.prototype.postMessage = function (message, ...rest) {
      if (!rejected && message.argumentList?.[0]?.value === 'thread-api/apply-outliner-ops'
        && message.argumentList?.[1]?.value.includes('insert-blocks')) {
        rejected = true; throw new Error('Injected editor insertion rejection');
      }
      return Reflect.apply(original, this, [message, ...rest]);
    };
    try { key('Enter'); insert('X'); await pause(600); }
    finally { Worker.prototype.postMessage = original; }
    assert(rejected && input()?.id.includes(blocks[0].uuid)
      && document.activeElement === input() && text() === 'beforeX',
      {rejected, input: input()?.id, active: document.activeElement?.id, text: text()});
    key('Escape'); await pause(450);
    const tree = await logseq.api.get_page_blocks_tree(page.uuid);
    assert(tree.length === 1 && tree[0].content === 'beforeX', {tree});
  });
  for (const direction of ['Backspace', 'Delete']) {
    await test('Rejected merge preparation releases input ' + direction, async () => {
      const {page, blocks} = await fixture(direction === 'Backspace'
        ? ['prefix [[failure reference]]', 'suffix']
        : ['prefix', 'suffix [[failure reference]]']);
      let current = blocks[0];
      if (direction === 'Backspace') {
        key('Escape'); await pause(50); current = blocks[1];
        document.querySelector('#block-content-' + current.uuid).click();
        await wait(() => input()?.id.includes(current.uuid) && document.activeElement === input());
        key('Home');
      } else key('End');
      const prior = text();
      const original = Worker.prototype.postMessage;
      let rejected = false;
      Worker.prototype.postMessage = function (message, ...rest) {
        const [method, args] = message.argumentList || [];
        const lookup = direction === 'Backspace'
          ? method?.value === 'thread-api/pull' && args.value.includes(':block/refs')
          : method?.value === 'thread-api/get-case-page' && args.value.includes('failure reference');
        if (!rejected && lookup) {
          rejected = true; throw new Error('Injected editor reference rejection');
        }
        return Reflect.apply(original, this, [message, ...rest]);
      };
      try { key(direction); await pause(120); }
      finally { Worker.prototype.postMessage = original; }
      assert(rejected, {rejected});
      insert('X'); await pause(40);
      assert(text() === (direction === 'Backspace' ? 'X' + prior : prior + 'X')
        && input()?.id.includes(current.uuid) && document.activeElement === input(),
        {direction, prior, text: text(), active: document.activeElement?.id});
      key('Escape'); await pause(450);
      const tree = await logseq.api.get_page_blocks_tree(page.uuid);
      assert(tree.length === 2, {tree});
    });
  }
  await test('Pending merge cannot move queued text across an explicit block click', async () => {
    const {page, blocks} = await fixture(['prefix', 'suffix', 'other']);
    key('Escape'); await pause(50);
    document.querySelector('#block-content-' + blocks[1].uuid).click();
    await wait(() => input()?.id.includes(blocks[1].uuid) && document.activeElement === input());
    key('Home');
    const original = Worker.prototype.postMessage;
    let held;
    Worker.prototype.postMessage = function (message, ...rest) {
      if (!held && message.argumentList?.[0]?.value === 'thread-api/apply-outliner-ops'
        && message.argumentList?.[1]?.value.includes('delete-blocks')) {
        held = [this, message, rest]; return;
      }
      return Reflect.apply(original, this, [message, ...rest]);
    };
    try {
      key('Backspace'); await wait(() => held);
      insert('X');
      document.querySelector('#block-content-' + blocks[2].uuid).click();
      insert('Y');
      const [worker, message, rest] = held;
      Worker.prototype.postMessage = original;
      Reflect.apply(original, worker, [message, ...rest]); held = undefined;
      await wait(() => input()?.id.includes(blocks[2].uuid) && document.activeElement === input());
      await pause(600);
      assert(input()?.id.includes(blocks[2].uuid) && text() === 'otherY'
        && document.activeElement === input(), {text: text(), active: document.activeElement?.id});
      key('Escape'); await pause(450);
      const tree = await logseq.api.get_page_blocks_tree(page.uuid);
      assert(tree.length === 2 && tree[0].content === 'prefixXsuffix'
        && tree[1].content === 'otherY', {tree});
    } finally {
      Worker.prototype.postMessage = original;
      if (held) Reflect.apply(original, held[0], [held[1], ...held[2]]);
    }
  });
  await test('Repeated Enter and Backspace preserve exact block count and focus', async () => {
    const {page} = await fixture(['held']); key('End');
    for (let i = 0; i < 20; i++) { key('Enter', {repeat: i > 0}); await pause(20); }
    try { await wait(async () => (await logseq.api.get_page_blocks_tree(page.uuid)).length === 21); }
    catch (error) { throw new Error(JSON.stringify({phase: 'held Enter', tree: await logseq.api.get_page_blocks_tree(page.uuid)})); }
    let tree = await logseq.api.get_page_blocks_tree(page.uuid);
    assert(tree.length === 21 && input() && document.activeElement === input(), {count: tree.length, active: document.activeElement?.id});
    for (let i = 0; i < 20; i++) { key('Backspace', {repeat: i > 0}); await pause(20); }
    try { await wait(async () => (await logseq.api.get_page_blocks_tree(page.uuid)).length === 1); }
    catch (error) { throw new Error(JSON.stringify({phase: 'held Backspace', tree: await logseq.api.get_page_blocks_tree(page.uuid)})); }
    tree = await logseq.api.get_page_blocks_tree(page.uuid);
    assert(tree.length === 1 && tree[0].content === 'held' && document.activeElement === input(), {tree, active: document.activeElement?.id});
  });
  await test('Repeated Delete preserves the merge boundary and preceding text', async () => {
    const {page} = await fixture(['first', 'A', 'B', 'C', 'D']); key('End');
    // Hold the first merge so the next three key repeats replay in one turn.
    const original = Worker.prototype.postMessage;
    let release;
    Worker.prototype.postMessage = function (message, ...rest) {
      if (!release && message.argumentList?.[0]?.value === 'thread-api/apply-outliner-ops'
          && message.argumentList?.[1]?.value.includes('delete-blocks')) {
        release = () => original.call(this, message, ...rest);
        return;
      }
      return original.call(this, message, ...rest);
    };
    try {
      key('Delete');
      await wait(() => release);
      for (let i = 0; i < 3; i++) key('Delete', {repeat: true});
    } finally {
      Worker.prototype.postMessage = original;
      release?.();
    }
    await wait(async () => {
      const tree = await logseq.api.get_page_blocks_tree(page.uuid);
      return JSON.stringify(tree.map(b => b.content)) === JSON.stringify(['first', 'C', 'D']);
    });
    assert(text() === 'first', {text: text()});
  });
  await test('Rejected optimistic split preserves subsequent input and splits', async () => {
    const {page} = await fixture(['before']); key('End');
    const original = Worker.prototype.postMessage;
    let held, released = false, rejected = false;
    Worker.prototype.postMessage = function (message, ...rest) {
      if (message.argumentList?.[0]?.value === 'thread-api/apply-outliner-ops'
        && message.argumentList?.[1]?.value.includes('insert-blocks')) {
        if (!held) { held = [this, message, rest]; return; }
        if (released && !rejected) {
          rejected = true; throw new Error('Injected second optimistic insertion rejection');
        }
      }
      return Reflect.apply(original, this, [message, ...rest]);
    };
    try {
      key('Enter'); await wait(() => held); insert('A');
      key('Enter'); insert('B'); key('Enter'); insert('C');
      released = true; Reflect.apply(original, held[0], [held[1], ...held[2]]);
      await pause(1500);
      assert(rejected && text() === 'C' && document.activeElement === input(),
        {rejected, text: text(), active: document.activeElement?.id});
      key('Escape'); await pause(450);
      const tree = await logseq.api.get_page_blocks_tree(page.uuid);
      assert(JSON.stringify(tree.map(b => b.content)) === JSON.stringify(['before', 'AB', 'C']), {tree});
    } finally {
      Worker.prototype.postMessage = original;
      if (held && !released) Reflect.apply(original, held[0], [held[1], ...held[2]]);
      await pause(500);
    }
  });
  await test('Optimistic Enter paints text and pointer moves before worker completion', async () => {
    const {page} = await fixture(['before']); key('End');
    const original = Worker.prototype.postMessage;
    let held;
    Worker.prototype.postMessage = function (message, ...rest) {
      if (!held && message.argumentList?.[0]?.value === 'thread-api/apply-outliner-ops'
        && message.argumentList?.[1]?.value.includes('insert-blocks')) {
        held = [this, message, rest]; return;
      }
      return Reflect.apply(original, this, [message, ...rest]);
    };
    try {
      key('Enter'); await wait(() => held);
      for (let i = 0; i < 6; i++) {
        if (i) key('Enter');
        insert('row' + i);
        await pause(20);
        assert(text() === 'row' + i && input().__lsEd.caret_off === 4,
          {phase: 'pending insert', i, text: text(), caret: input().__lsEd.caret_off});
      }
      const run = surface().querySelector('.ed-r');
      const range = document.createRange(); range.setStart(run.firstChild, 1); range.collapse(true);
      const rect = range.getBoundingClientRect();
      run.dispatchEvent(new MouseEvent('mousedown', {
        clientX: rect.x, clientY: rect.y + rect.height / 2,
        button: 0, buttons: 1, bubbles: true, cancelable: true,
      }));
      document.dispatchEvent(new MouseEvent('mouseup', {button: 0, bubbles: true}));
      assert(input().__lsEd.caret_off === 1,
        {phase: 'pending pointer', caret: input().__lsEd.caret_off});
      insert('!');
      Worker.prototype.postMessage = original;
      Reflect.apply(original, held[0], [held[1], ...held[2]]); held = undefined;
      await pause(1500);
      assert(text() === 'r!ow5' && input().__lsEd.caret_off === 2
        && document.activeElement === input(),
        {phase: 'settled caret', text: text(), caret: input().__lsEd.caret_off});
      key('Escape'); await pause(450);
      const tree = await logseq.api.get_page_blocks_tree(page.uuid);
      assert(JSON.stringify(tree.map(b => b.content)) ===
        JSON.stringify(['before', 'row0', 'row1', 'row2', 'row3', 'row4', 'r!ow5']), {tree});
      return {count: tree.length, contents: tree.map(b => b.content)};
    } finally {
      Worker.prototype.postMessage = original;
      if (held) Reflect.apply(original, held[0], [held[1], ...held[2]]);
      await pause(500);
    }
  });
  await test('Text typed immediately after Enter belongs to the new block', async () => {
    const {page} = await fixture(['before']); key('End'); key('Enter'); insert('after');
    await pause(900);
    const tree = await logseq.api.get_page_blocks_tree(page.uuid);
    assert(tree.length === 2 && tree[0].content === 'before' && tree[1].content === 'after', {tree});
  });
  await test('Indent and outdent preserve identity, children and live text', async () => {
    const {page, blocks} = await fixture(['parent', 'sibling']);
    key('Escape'); await pause(30);
    document.querySelector('[data-block-title="sibling"] .block-content').click();
    await wait(() => input()?.dataset.blockId === blocks[1].uuid && document.activeElement === input());
    key('End'); insert('typed'); key('Tab'); await pause(500);
    let tree = await logseq.api.get_page_blocks_tree(page.uuid);
    assert(tree.length === 1 && tree[0].children[0]?.uuid === blocks[1].uuid
      && tree[0].children[0].content === 'siblingtyped', {tree});
    key('Tab', {shiftKey: true}); await pause(500);
    tree = await logseq.api.get_page_blocks_tree(page.uuid);
    assert(tree.length === 2 && tree[1].uuid === blocks[1].uuid && tree[1].content === 'siblingtyped', {tree});
  });
  await test('Caret stays visible during continuous text input', async () => {
    await fixture(['blink']); key('End'); await pause(20);
    const caret = document.querySelector('.ed-caret');
    const animation = caret.getAnimations()[0];
    assert(animation, {animation: getComputedStyle(caret).animationName});
    for (let i = 0; i < 50; i++) {
      insert('x'); await pause(20);
      assert(document.querySelector('.ed-caret') === caret, {at: i});
      assert(getComputedStyle(caret).opacity === '1', {at: i, opacity: getComputedStyle(caret).opacity});
    }
    assert(document.activeElement === input(), {active: document.activeElement?.id});
  });
  const paste = (target, value) => {
    const data = new DataTransfer();
    data.setData('text/plain', value);
    const event = new ClipboardEvent('paste', {clipboardData: data, bubbles: true, cancelable: true});
    target.dispatchEvent(event);
    return event;
  };
  await test('Firefox HTML paste collapses soft line breaks', async () => {
    const {blocks: [block]} = await fixture(['Notes:']);
    key('End');
    const data = new DataTransfer();
    data.setData('text/plain', 'plain text fallback');
    data.setData('text/html', "<meta charset='utf-8'><p>Delegated access\n management means you can select a subset of roles for a given project \nand allow the granted organization to self-manage those roles for their \nusers.</p>");
    input().dispatchEvent(new ClipboardEvent('paste', {clipboardData: data, bubbles: true, cancelable: true}));
    await wait(() => text().includes('users.') || text().includes('fallback'));
    const expected = 'Notes:Delegated access management means you can select a subset of roles for a given project and allow the granted organization to self-manage those roles for their users.';
    assert(text() === expected, text());
    key('Escape');
    await wait(async () => (await logseq.api.get_block(block.uuid)).content === expected);
  });
  await test('Node embed: double parentheses stay literal after saving', async () => {
    const {blocks: [host, source]} = await fixture(['host', 'source']);
    const literal = '((' + source.uuid + '))';
    key('End');
    insert(literal);
    key('Escape');
    await wait(async () => (await logseq.api.get_block(host.uuid)).content === 'host' + literal);
    const saved = await logseq.api.get_block(host.uuid);
    assert(!saved.link && !saved.refs?.length, saved);
  });
  const pasteEmbed = async uuid => {
    const graph = (await logseq.api.get_current_graph()).url;
    const data = new DataTransfer();
    data.setData('text/plain', '[[' + uuid + ']]');
    data.setData('application/logseq', '{:graph ' + JSON.stringify(graph)
      + ' :embed-block? true :blocks [{:block/uuid #uuid "' + uuid + '"}]}');
    input().dispatchEvent(new ClipboardEvent('paste', {clipboardData: data, bubbles: true, cancelable: true}));
  };
  await test('Property menu keeps the name inline and reveals clipped text on hover', async () => {
    const name = 'ProjectDeliveryScheduleAndOwnership' + crypto.randomUUID().replaceAll('-', '');
    const {blocks} = await fixture(['Release notes']);
    key('Escape');
    await logseq.api.upsert_property(name, {type: 'number'});
    await logseq.api.upsert_block_property(blocks[0].uuid, name, 12, {});
    const trigger = () => document.querySelector('#ls-block-' + blocks[0].uuid + ' .property-k');
    await wait(trigger);
    trigger().click();
    const field = () => [...document.querySelectorAll('.ls-property-dropdown .lui-text')]
      .find(el => el.textContent === name);
    await wait(field);
    const value = field();
    const item = value.closest('[role="menuitem"]');
    const label = item.querySelector('.lui-text');
    try {
      await wait(() => value.scrollWidth > value.clientWidth);
      const a = label.getBoundingClientRect(), b = value.getBoundingClientRect();
      assert(a.right <= b.left && Math.abs(a.top + a.height / 2 - b.top - b.height / 2) < 1
        && getComputedStyle(value).textOverflow === 'ellipsis', {a, b});
      item.dispatchEvent(new PointerEvent('pointerenter', {pointerType: 'mouse'}));
      value.dispatchEvent(new PointerEvent('pointerenter', {pointerType: 'mouse'}));
      const tip = () => document.querySelector('.lui-tooltip[data-open]');
      await wait(() => tip()?.textContent === name && tip().clientWidth > 0);
      assert(tip().scrollWidth <= tip().clientWidth && document.querySelector('[data-property-menu-part="nested"]'),
        {width: tip().clientWidth, contentWidth: tip().scrollWidth});
    } finally {
      value.dispatchEvent(new PointerEvent('pointerleave', {pointerType: 'mouse'}));
      item.dispatchEvent(new PointerEvent('pointerleave', {pointerType: 'mouse'}));
      await pause(350);
      key('Escape');
    }
  });
  const blockMenu = () => document.getElementById('block-context-menu');
  const menuKey = (key, options = {}) => document.activeElement.dispatchEvent(
    new KeyboardEvent('keydown', {key, bubbles: true, cancelable: true, ...options}));
  await test('Alt+Enter keeps the normal block split without opening a menu', async () => {
    const {page} = await fixture(['firstsecond']);
    await select(5, 5);
    key('Enter', {altKey: true});
    await wait(() => text() === 'second');
    await wait(async () => (await logseq.api.get_page_blocks_tree(page.uuid)).length === 2);
    const rows = await logseq.api.get_page_blocks_tree(page.uuid);
    assert(!blockMenu() && rows[0].content === 'first' && rows[1].content === 'second', {rows});
  });
  await test('Keyboard context menu ignores held Enter until a fresh press', async () => {
    await fixture(['keep this text']);
    await select(0, 4);
    key('F10', {shiftKey: true});
    await wait(() => blockMenu()?.contains(document.activeElement));
    menuKey('Enter', {repeat: true});
    await pause(50);
    assert(blockMenu()?.contains(document.activeElement) && text() === 'keep this text', {text: text()});
    menuKey('Enter', {altKey: true});
    await wait(() => !blockMenu() && text() === ' this text');
  });
  await test('Keyboard context menu keeps the block selection on dismissal', async () => {
    await fixture(['first', 'second']);
    key('Escape');
    await wait(() => !input());
    key('ArrowDown', {shiftKey: true});
    const selected = () => [...document.querySelectorAll('.ls-block.selected')].map(el => el.id);
    await wait(() => selected().length === 2);
    const original = selected();
    for (const [name, shiftKey] of [['Tab', false], ['Tab', true], ['Escape', false]]) {
      key('m');
      await wait(() => blockMenu()?.contains(document.activeElement));
      menuKey(name, {shiftKey});
      await wait(() => !blockMenu());
      assert(JSON.stringify(selected()) === JSON.stringify(original), {name, shiftKey, selected: selected()});
    }
  });
  await test('Keyboard context menu anchors to the selected embed beside its source', async () => {
    const {blocks: [source, host]} = await fixture(['source', 'host']);
    document.getElementById('block-content-' + host.uuid).click();
    await wait(() => text() === 'host');
    key('End');
    await pasteEmbed(source.uuid);
    const row = () => document.querySelector('.embed-block.ls-block');
    await wait(row);
    row().querySelector('.block-content').click();
    await wait(() => row().contains(input()));
    key('Escape');
    await wait(() => !input() && row().classList.contains('selected'));
    key('m');
    await wait(blockMenu);
    await pause(200);
    const bounds = blockMenu().getBoundingClientRect();
    const anchor = row().getBoundingClientRect();
    const beside = Math.abs(bounds.y + bounds.height / 2 - (anchor.y + anchor.height / 2)) < 2;
    assert(beside || Math.abs(bounds.top - anchor.bottom) < 2 || Math.abs(bounds.bottom - anchor.top) < 2,
      {bounds, anchor});
    menuKey('Escape');
    await wait(() => !blockMenu());
  });
  await test('Node embed: Markdown bullets link only bracketed UUIDs', async () => {
    const {page, blocks: [, literal, target]} = await fixture(['host', 'literal', 'target']);
    key('End');
    paste(input(), '- ((' + literal.uuid + ')) [[' + target.uuid + ']]\n- Next');
    const rows = () => logseq.api.get_page_blocks_tree(page.uuid);
    await wait(async () => (await rows()).length === 5);
    const saved = await logseq.api.get_block((await rows())[1].uuid);
    assert(saved.content.includes('((' + literal.uuid + '))')
      && saved.refs?.length === 1 && saved.refs[0].id === target.id, saved);
  });
  await test('Node embed: mutual page links are rejected without losing edits', async () => {
    const a = await fixture(['one']);
    const b = await fixture(['two']);
    key('End');
    await pasteEmbed(a.page.uuid);
    await wait(async () => (await logseq.api.get_page_blocks_tree(b.page.uuid))[1]?.link);
    await wait(() => document.querySelector('.embed-block'));
    location.hash = '#/page/' + a.page.uuid;
    const id = 'block-content-' + a.blocks[0].uuid;
    await wait(() => document.getElementById(id) && document.body.innerText.includes('Linked references')
      && !document.getElementById(id).closest('.embed-block'));
    document.getElementById(id).click();
    await wait(() => text() === 'one');
    key('End');
    insert(' edited');
    await pasteEmbed(b.page.uuid);
    await wait(() => document.body.innerText.includes('You can’t embed a node'));
    const rows = await logseq.api.get_page_blocks_tree(a.page.uuid);
    assert(rows.length === 1 && rows[0].content === 'one edited' && !rows[0].link, rows);
  });
  await test('Node embed: structured paste replaces an empty host with a link', async () => {
    const {page, blocks: [host, source]} = await fixture(['host', 'source']);
    await select(0, 4);
    key('Backspace');
    await wait(() => text() === '');
    await pasteEmbed(source.uuid);
    await wait(async () => (await logseq.api.get_page_blocks_tree(page.uuid))[0]?.link);
    const tree = await logseq.api.get_page_blocks_tree(page.uuid);
    assert(tree.length === 2 && tree[0].link.id === source.id
      && tree[1].uuid === source.uuid && !tree[0].content, {host: host.uuid, tree});
  });
  if (globalThis.ClipboardItem?.supports?.('web application/logseq')) {
    await test('Node embed: cutting a placement keeps the source and pastes a link', async () => {
      const {page, blocks: [host, source]} = await fixture(['host', 'source']);
      const rows = () => logseq.api.get_page_blocks_tree(page.uuid);
      key('End');
      await pasteEmbed(source.uuid);
      const bullet = () => document.querySelector('.embed-block .bullet-container');
      await wait(bullet);
      const write = navigator.clipboard.write;
      let item;
      try {
        navigator.clipboard.write = async items => { item = items[0]; };
        bullet().dispatchEvent(new MouseEvent('contextmenu', {button: 2, bubbles: true, cancelable: true}));
        const cut = () => [...document.querySelectorAll('.lui-menu-item-label')].find(el => el.textContent === 'Cut');
        await wait(cut);
        cut().click();
        await wait(async () => item && (await rows()).length === 2);
        const remaining = await rows();
        assert(remaining[1].uuid === source.uuid && !remaining[1].link, remaining);
        document.getElementById('block-content-' + host.uuid).click();
        await wait(() => text() === 'host');
        key('End');
        const data = new DataTransfer();
        data.setData('text/plain', await (await item.getType('text/plain')).text());
        data.setData('application/logseq', await (await item.getType('web application/logseq')).text());
        input().dispatchEvent(new ClipboardEvent('paste', {clipboardData: data, bubbles: true, cancelable: true}));
        await wait(async () => (await rows())[1]?.link?.id === source.id);
        assert((await rows())[2].uuid === source.uuid, await rows());
      } finally {
        navigator.clipboard.write = write;
      }
    });
    await test('Node embed: copy saves edits and paste preserves an empty parent', async () => {
      const {page, blocks: [host, source]} = await fixture(['host', 'source'], true);
      const clipboard = navigator.clipboard;
      const write = clipboard.write;
      let item;
      try {
        clipboard.write = async items => { item = items[0]; };
        key('Escape');
        await wait(() => !input());
        document.getElementById('block-content-' + source.uuid).click();
        await wait(() => text() === 'source');
        key('End');
        insert(' edited');
        key('e', {metaKey: true, shiftKey: true});
        await wait(() => item);
        const plain = await (await item.getType('text/plain')).text();
        const payload = await (await item.getType('web application/logseq')).text();
        assert(plain === '[[' + source.uuid + ']]', {plain});
        assert((await logseq.api.get_block(source.uuid)).content === 'source edited', {source});
        key('Escape');
        await wait(() => !input());
        document.getElementById('block-content-' + host.uuid).click();
        await wait(() => text() === 'host');
        await select(0, 4);
        key('Backspace');
        const data = new DataTransfer();
        data.setData('text/plain', plain);
        data.setData('application/logseq', payload);
        input().dispatchEvent(new ClipboardEvent('paste', {clipboardData: data, bubbles: true, cancelable: true}));
        await wait(async () => (await logseq.api.get_page_blocks_tree(page.uuid)).length === 3);
        const tree = await logseq.api.get_page_blocks_tree(page.uuid);
        assert(!tree[0].link && tree[0].children[0].content === 'child'
          && tree[1].link.id === source.id && tree[2].uuid === source.uuid, tree);
      } finally {
        clipboard.write = write;
      }
    });
  } else if (globalThis.ClipboardItem) {
    await test('Node embed: HTML clipboard distinguishes an ordinary copy of the same reference', async () => {
      const {page, blocks: [source, host]} = await fixture(['source', 'host']);
      const rows = () => logseq.api.get_page_blocks_tree(page.uuid);
      const clipboard = navigator.clipboard;
      const write = clipboard.write;
      let item;
      try {
        clipboard.write = async items => { item = items[0]; };
        key('e', {metaKey: true, shiftKey: true});
        await wait(() => item);
        const plain = await (await item.getType('text/plain')).text();
        const html = await (await item.getType('text/html')).text();
        const openHost = async () => {
          document.getElementById('block-content-' + host.uuid).click();
          await wait(() => text() === 'host');
          key('End');
        };
        key('Escape');
        await wait(() => !input());
        await openHost();
        const data = new DataTransfer();
        data.setData('text/plain', plain);
        data.setData('text/html', html);
        input().dispatchEvent(new ClipboardEvent('paste', {clipboardData: data, bubbles: true, cancelable: true}));
        await wait(() => document.querySelector('.embed-block'));
        assert((await rows())[2].link.id === source.id, await rows());
        await openHost();
        paste(input(), plain);
        await wait(() => text().includes('source'));
        key('Escape');
        await wait(async () => (await rows())[1].content === 'host' + plain);
        assert((await rows()).length === 3, await rows());
      } finally {
        clipboard.write = write;
      }
    });
  }
  await test('Review follow-up: autosave preserves whitespace until exit', async () => {
    const {blocks} = await fixture(['base']);
    key('a', {metaKey: true}); insert('  value  '); await pause(650);
    const saved = (await logseq.api.get_block(blocks[0].uuid)).content;
    assert(saved === '  value  ' && text() === '  value  ', {saved, value: text()});
    key('Escape'); await pause(450);
    assert((await logseq.api.get_block(blocks[0].uuid)).content === 'value', {phase: 'exit'});
  });
  await test('Review follow-up: opening and switching ordinary blocks trim at the boundary', async () => {
    const {blocks} = await fixture(['base', 'other']);
    key('a', {metaKey: true}); insert('  first  '); await pause(650);
    document.getElementById('block-content-' + blocks[1].uuid).click();
    await wait(() => input()?.id.endsWith(blocks[1].uuid)); await pause(450);
    assert((await logseq.api.get_block(blocks[0].uuid)).content === 'first', {phase: 'switch'});
    key('Escape'); await pause(450);
    await logseq.api.update_block(blocks[0].uuid, '  externally spaced  ');
    await pause(450); document.getElementById('block-content-' + blocks[0].uuid).click();
    await wait(() => input()?.id.endsWith(blocks[0].uuid));
    assert(text() === 'externally spaced', {phase: 'open', value: text()});
  });
  for (const navigate of [false, true]) {
    await test('Review follow-up: trim when leaving through ' + (navigate ? 'navigation' : 'blur'), async () => {
      const {blocks} = await fixture(['base']);
      key('a', {metaKey: true}); insert('  boundary  '); await pause(650);
      if (navigate) location.hash = '#/all-pages';
      else document.getElementById('head').dispatchEvent(new MouseEvent('mousedown', {bubbles: true}));
      await pause(650);
      const saved = (await logseq.api.get_block(blocks[0].uuid)).content;
      assert(saved === 'boundary' && !input(), {saved, editing: input()?.id});
    });
  }
  const copyHeading = (start, end, expected) => {
    const selection = window.getSelection();
    selection.setBaseAndExtent(start, 0, end, end.childNodes.length);
    const copied = new DataTransfer();
    start.dispatchEvent(new ClipboardEvent('copy', {clipboardData: copied, bubbles: true, cancelable: true}));
    selection.removeAllRanges();
    assert(copied.getData('text/plain') === expected, {expected, copied: copied.getData('text/plain')});
  };
  await test('Regression: multiline heading separates the body and preserves Markdown on copy', async () => {
    const link = '[site](https://example.org)';
    const {blocks} = await fixture(['# Roses\n' + link + '\nNotes']);
    key('Escape');
    const block = document.querySelector('#block-content-' + blocks[0].uuid);
    await wait(() => block.querySelector('.block-body a'));
    const heading = block.querySelector('.block-title-wrap');
    const body = block.querySelector('.block-body');
    const anchor = body.querySelector('a');
    assert(heading.textContent === 'Roses' && body.textContent.includes('Notes'), {html: block.innerHTML});
    copyHeading(body, body, link + '\nNotes');
    copyHeading(anchor, anchor, link);
    copyHeading(heading, heading, 'Roses');
    copyHeading(heading, anchor, 'Roses\n' + link);
  });

  await test('Regression: multiline heading keeps bold across the first break', async () => {
    const {blocks} = await fixture(['# **Meeting\nnotes**']);
    key('Escape');
    const block = document.querySelector('#block-content-' + blocks[0].uuid);
    await wait(() => block.querySelector('.block-body'));
    const heading = block.querySelector('.block-title-wrap');
    const body = block.querySelector('.block-body');
    assert(heading.textContent === 'Meeting' && body.textContent === 'notes', {html: block.innerHTML});
    assert(heading.querySelector('b') && body.querySelector('b'), {html: block.innerHTML});
    copyHeading(heading, body, '**Meeting\nnotes**');
  });

  await test('Regression: multiline heading dollar prices do not swallow the body break', async () => {
    const {blocks} = await fixture(['# Costs $10\nThen $20']);
    key('Escape');
    const block = document.querySelector('#block-content-' + blocks[0].uuid);
    await wait(() => block.querySelector('.block-body'));
    const heading = block.querySelector('.block-title-wrap');
    const body = block.querySelector('.block-body');
    assert(heading.textContent === 'Costs $10' && body.textContent === 'Then $20',
      {heading: heading.textContent, body: body.textContent, html: block.innerHTML});
  });

  await test('Review follow-up: heading autosave retains trailing whitespace', async () => {
    const {blocks} = await fixture(['base']);
    key('a', {metaKey: true}); insert('## heading  '); await pause(650);
    const saved = (await logseq.api.get_block(blocks[0].uuid)).content;
    assert(saved === 'heading  ', {saved});
    key('Escape'); await pause(450);
    assert((await logseq.api.get_block(blocks[0].uuid)).content === 'heading', {phase: 'exit'});
  });
  await test('Review follow-up: splitting trims the block that leaves editing', async () => {
    const {blocks} = await fixture(['base']);
    key('a', {metaKey: true}); insert('  split boundary  '); key('End'); key('Enter');
    await pause(650);
    const saved = (await logseq.api.get_block(blocks[0].uuid)).content;
    assert(saved === 'split boundary' && !input()?.id.endsWith(blocks[0].uuid)
      && text() === '', {saved, editing: input()?.id, value: text()});
  });
  for (const exit of [false, true]) {
    await test('Review follow-up: newer save wins delayed reference parsing' + (exit ? ' on exit' : ''), async () => {
      const {blocks} = await fixture(['base']);
      const original = Worker.prototype.postMessage;
      let held, released = false;
      Worker.prototype.postMessage = function(message, ...rest) {
        if (!held && message.argumentList?.[0]?.value === 'thread-api/get-case-page') {
          held = {worker: this, message, rest}; return;
        }
        return Reflect.apply(original, this, [message, ...rest]);
      };
      try {
        key('a', {metaKey: true}); insert('old [[Save order ' + crypto.randomUUID() + ']]');
        await wait(() => held);
        key('a', {metaKey: true}); insert('newer');
        if (exit) key('Escape');
        await pause(650);
        released = true; Reflect.apply(original, held.worker, [held.message, ...held.rest]);
        await pause(800);
        const saved = (await logseq.api.get_block(blocks[0].uuid)).content;
        assert(saved === 'newer', {saved, exit, live: text()});
      } finally {
        Worker.prototype.postMessage = original;
        if (held && !released) Reflect.apply(original, held.worker, [held.message, ...held.rest]);
      }
    });
  }
  await test('Review follow-up: code source survives save, exit and remount verbatim', async () => {
    const {page, blocks} = await fixture(['']);
    document.dispatchEvent(new CustomEvent('ls:editor-command', {detail: {command: 'code-block', block: blocks[0].uuid, from: 0, to: 0}}));
    await wait(() => document.querySelector('.CodeMirror')?.CodeMirror);
    const cm = document.querySelector('.CodeMirror').CodeMirror;
    const source = '  #literal [[not a page]]\n';
    cm.focus();
    const clipboardData = new DataTransfer();
    clipboardData.setData('text/plain', source);
    cm.getInputField().dispatchEvent(new ClipboardEvent('paste', {clipboardData, bubbles: true, cancelable: true}));
    await wait(async () => (await logseq.api.get_block(blocks[0].uuid)).content === source);
    const saved = await logseq.api.get_block(blocks[0].uuid);
    assert(saved.content === source, {phase: 'autosave', saved, widget: cm.getValue()});
    const escape = editor => editor.getInputField().dispatchEvent(
      new KeyboardEvent('keydown', {key: 'Escape', code: 'Escape', bubbles: true, cancelable: true}));
    escape(cm); await pause(450);
    assert((await logseq.api.get_block(blocks[0].uuid)).content === source, {phase: 'exit'});
    await fixture(['temporary route']); location.hash = '#/page/' + page.uuid;
    await wait(() => document.querySelector('.CodeMirror')?.CodeMirror);
    const reopened = document.querySelector('.CodeMirror').CodeMirror;
    reopened.focus(); await pause(100);
    assert(reopened.getValue() === source, {phase: 'reopen', value: reopened.getValue()});
    escape(reopened); await pause(450);
  });
  await test('Review follow-up: math source preserves whitespace and literal references', async () => {
    const {blocks: [block]} = await fixture(['']);
    document.dispatchEvent(new CustomEvent('ls:editor-command', {detail: {command: 'math-block', block: block.uuid, from: 0, to: 0}}));
    const cm = await mathEditor();
    const wrapper = cm.getWrapperElement();
    const source = '# a [[not a page]] 中😀\n  #literal [[second ref]]\n';
    pasteSource(cm, source);
    await wait(async () => (await logseq.api.get_block(block.uuid)).content === source);
    const saved = await logseq.api.get_block(block.uuid);
    assert(saved.content === source, {phase: 'autosave', saved, value: cm.getValue()});
    assert(cm.getValue() === source, {phase: 'raw source rendering', value: cm.getValue()});
    assert(!wrapper.querySelector('.ed-page-ref, .ed-tag-ref, .ed-block-ref'),
      {phase: 'reference chrome', html: wrapper.innerHTML.slice(0, 500)});
    assert(!wrapper.classList.contains('uniline-block') && !wrapper.classList.contains('h1'),
      {phase: 'heading chrome', className: wrapper.className});
    pasteSource(cm, '/');
    await pause(100);
    assert(!document.querySelector('[role=dialog]'), {phase: 'slash autocomplete'});
    sourceKey(cm, 'Backspace');
    await wait(async () => (await logseq.api.get_block(block.uuid)).content === source);
    sourceKey(cm, 'Escape');
    await wait(() => {
      const rendered = document.querySelector('#block-content-' + block.uuid + ' .latex');
      return rendered && !rendered.querySelector('.opacity-0');
    });
    const rendered = document.querySelector('#block-content-' + block.uuid + ' .latex');
    assert(!rendered.querySelector('.katex-error'),
      {phase: 'invalid math fallback', html: rendered.innerHTML.slice(0, 500)});
    assert(rendered.textContent === source,
      {phase: 'invalid math raw source', text: rendered.textContent, source});
    const blockEl = document.querySelector('.ls-block[data-blockid="' + block.uuid + '"]');
    const bulletRect = blockEl.querySelector('.bullet-link-wrap').getBoundingClientRect();
    const firstLine = document.createRange();
    firstLine.setStart(rendered.firstChild, 0);
    firstLine.setEnd(rendered.firstChild, Math.min(2, rendered.firstChild.textContent.length));
    const firstLineRect = firstLine.getBoundingClientRect();
    const bulletCenter = bulletRect.y + bulletRect.height / 2;
    assert(bulletCenter >= firstLineRect.y && bulletCenter <= firstLineRect.y + firstLineRect.height,
      {phase: 'invalid math bullet alignment', bulletCenter, firstLine: {y: firstLineRect.y, height: firstLineRect.height}});
    assert((await logseq.api.get_block(block.uuid)).content === source, {phase: 'exit'});
  });
  await test('Review follow-up: search input owns copy and cut with block selection', async () => {
    const {blocks} = await fixture(['must remain']); key('Escape'); await pause(100);
    document.querySelector('[aria-label="Search"]').click();
    await wait(() => document.querySelector('.cp__cmdk-search-input'));
    const field = document.querySelector('.cp__cmdk-search-input');
    field.value = 'query'; field.focus(); field.select();
    const prevented = [];
    for (const type of ['copy', 'cut']) {
      const data = new DataTransfer();
      const event = new ClipboardEvent(type, {clipboardData: data, bubbles: true, cancelable: true});
      field.dispatchEvent(event); prevented.push(event.defaultPrevented);
    }
    await pause(650);
    field.dispatchEvent(new KeyboardEvent('keydown', {key: 'Escape', bubbles: true, cancelable: true}));
    await wait(() => !document.querySelector('.cp__cmdk-search-input'));
    await wait(() => document.activeElement === document.body);
    assert(prevented.every(v => !v) && (await logseq.api.get_block(blocks[0].uuid))?.content === 'must remain', {prevented});
  });
  await test('Review follow-up: plain external paste resolves fresh tags and page references', async () => {
    const {page} = await fixture(['target']); key('Escape'); await pause(100);
    const tag = 'paste-tag-' + crypto.randomUUID();
    const ref = 'Paste page ' + crypto.randomUUID();
    paste(document.body, 'hello #' + tag + ' [[' + ref + ']]'); await pause(800);
    const tree = await logseq.api.get_page_blocks_tree(page.uuid);
    assert(tree.length === 2 && tree[1].content.startsWith('hello #')
      && tree[1].tags?.some(t => t.name === tag)
      && tree[1].refs?.some(r => r.name === ref.toLowerCase()), {tree});
    assert(await logseq.api.get_page(tag), {tag});
    assert(await logseq.api.get_page(ref), {ref});
  });
  await test('Review follow-up: switching editors cancels pending markdown extraction', async () => {
    const {page, blocks} = await fixture(['target', 'other']);
    const original = Worker.prototype.postMessage;
    let held, released = false;
    Worker.prototype.postMessage = function(message, ...rest) {
      if (!held && message.argumentList?.[0]?.value === 'thread-api/paste-extract-blocks') {
        held = {worker: this, message, rest}; return;
      }
      return Reflect.apply(original, this, [message, ...rest]);
    };
    try {
      paste(input(), '- pasted one\n- pasted two'); await wait(() => held);
      document.getElementById('block-content-' + blocks[1].uuid).click();
      await wait(() => input()?.id.endsWith(blocks[1].uuid)); key('End'); insert(' AFTER');
      released = true; Reflect.apply(original, held.worker, [held.message, ...held.rest]);
      await pause(800);
      assert(input()?.id.endsWith(blocks[1].uuid) && text() === 'other AFTER', {input: input()?.id, value: text()});
      const tree = await logseq.api.get_page_blocks_tree(page.uuid);
      assert(JSON.stringify(tree.map(b => b.content)) === JSON.stringify(['target', 'other AFTER']), {tree});
    } finally {
      Worker.prototype.postMessage = original;
      if (held && !released) Reflect.apply(original, held.worker, [held.message, ...held.rest]);
    }
  });
  await test('Review follow-up: Enter reopens the selected pane occurrence', async () => {
    const {page, blocks} = await fixture(['shared occurrence']); key('Escape'); await pause(100);
    openBeside(page.uuid);
    const selector = '[data-cid^="pane-"] #block-content-' + blocks[0].uuid;
    const inPane = () => input()?.closest('[data-cid]')?.dataset.cid.startsWith('pane-');
    await wait(() => document.querySelector(selector));
    document.querySelector(selector).click(); await wait(inPane);
    key('Escape'); await pause(100); key('Enter'); await pause(300);
    assert(inPane(), {scope: input()?.closest('[data-cid]')?.dataset.cid});
  });
  await test('Review follow-up: vertical navigation does bounded fragment discovery', async () => {
    await fixture([Array.from({length: 500}, (_, i) => 'Line ' + i + ' **bold** and `code` https://example.com').join('\n')]);
    key('Home', {metaKey: true}); await pause(30);
    const original = Element.prototype.querySelectorAll;
    let visits = 0, queries = 0;
    Element.prototype.querySelectorAll = function(selector) {
      const result = Reflect.apply(original, this, [selector]);
      if (selector === '.ed-r') { visits += result.length; queries++; }
      return result;
    };
    try {
      key('ArrowDown', {shiftKey: true}); await pause(30);
      const fragments = Reflect.apply(original, surface(), ['.ed-r']).length;
      assert(visits <= fragments * 12, {visits, queries, fragments});
      assert(input().__lsEd.caret_off > 0, {offset: input().__lsEd.caret_off});
      return {visits, queries, fragments};
    } finally { Element.prototype.querySelectorAll = original; }
  });
  await test('Review follow-up: unmatched bracket input stays within the long-text budget', async () => {
    await fixture([('item [unfinished\n').repeat(2000)]); key('End', {metaKey: true});
    const samples = [];
    for (let i = 0; i < 10; i++) {
      await new Promise(requestAnimationFrame);
      const start = performance.now(); insert('x'); samples.push(performance.now() - start);
    }
    const median = [...samples].sort((a, b) => a - b)[4];
    assert(median < 20, {median, samples}); return {median, samples};
  });
  await test('Review: rejected exit preserves input received during saving', async () => {
    const {blocks} = await fixture(['base']); key('End'); insert('before');
    const original = Worker.prototype.postMessage;
    let rejected = false;
    Worker.prototype.postMessage = function(message, ...rest) {
      if (!rejected && message.argumentList?.[0]?.value === 'thread-api/apply-outliner-ops') {
        rejected = true; throw new Error('Injected exit save rejection');
      }
      return Reflect.apply(original, this, [message, ...rest]);
    };
    try { key('Escape'); insert('AFTER'); await pause(650); }
    finally { Worker.prototype.postMessage = original; }
    assert(rejected && text() === 'basebeforeAFTER', {rejected, value: text()});
    key('Escape'); await pause(450);
    assert((await logseq.api.get_block(blocks[0].uuid)).content === 'basebeforeAFTER', {mode: 'persisted'});
  });
  await test('Review: structured paste waits for optimistic split persistence', async () => {
    const {page} = await fixture(['base']); key('End');
    const original = Worker.prototype.postMessage;
    let held;
    Worker.prototype.postMessage = function(message, ...rest) {
      if (!held && message.argumentList?.[0]?.value === 'thread-api/apply-outliner-ops'
          && message.argumentList?.[1]?.value.includes('insert-blocks')) {
        held = {worker: this, message, rest}; return;
      }
      return Reflect.apply(original, this, [message, ...rest]);
    };
    try {
      key('Enter'); await wait(() => held && input());
      paste(input(), '- pasted one\n- pasted two'); await pause(120);
      Reflect.apply(original, held.worker, [held.message, ...held.rest]);
      await pause(700);
    } finally { Worker.prototype.postMessage = original; }
    key('Escape'); await pause(450);
    const titles = (await logseq.api.get_page_blocks_tree(page.uuid)).map(b => b.content);
    assert(titles.join('|') === 'base|pasted one|pasted two', {titles});
  });
  await test('Review: link form owns its clipboard paste', async () => {
    const {blocks} = await fixture(['link source']); key('End');
    document.dispatchEvent(new CustomEvent('ls:editor-command',
      {detail: {command: 'link', block: blocks[0].uuid, from: 11, to: 11}}));
    await wait(() => document.querySelector('.ls-editor-link-form input'));
    const field = document.querySelector('.ls-editor-link-form input'); field.focus();
    const event = paste(field, 'https://example.com');
    assert(!event.defaultPrevented && text() === 'link source/link', {prevented: event.defaultPrevented, value: text()});
    key('Escape');
  });
  const copyBlocks = async expected => {
    await navigator.clipboard.writeText('');
    key('c', {metaKey: true});
    await wait(async () => await navigator.clipboard.readText() === expected);
  };
  await test('Review: normal paste uses current external clipboard content', async () => {
    const {page} = await fixture(['internal original']); key('Escape'); await pause(100);
    await copyBlocks('- internal original\n');
    await navigator.clipboard.writeText('external replacement');
    paste(document.body, 'external replacement'); await pause(650); key('Escape'); await pause(450);
    const titles = (await logseq.api.get_page_blocks_tree(page.uuid)).map(b => b.content);
    assert(titles.join('|') === 'internal original|external replacement', {titles});
  });
  await test('Review: pane navigation and selection stay in their tree', async () => {
    await fixture(['main block']); key('Escape'); await pause(100);
    const name = 'Pane review ' + crypto.randomUUID();
    const page = await logseq.api.create_page(name, {}, {});
    const first = await logseq.api.append_block_in_page(name, 'pane first', {});
    const second = await logseq.api.append_block_in_page(name, 'pane second', {});
    openBeside(page.uuid);
    const pane = '.ls-pane[data-active="true"] ';
    await wait(() => document.querySelector(pane + '#block-content-' + second.uuid));
    const content = document.querySelector(pane + '#block-content-' + first.uuid);
    const owner = content.closest('.ls-pane');
    content.scrollIntoView(); content.click();
    await wait(() => input()?.id.endsWith(first.uuid) && document.activeElement === input()
      && input().closest('.ls-pane') === owner && document.querySelector('.ed-caret'));
    key('End'); key('ArrowDown'); await pause(350);
    assert(input()?.id.endsWith(second.uuid), {input: input()?.id, expected: second.uuid});
    key('Home'); key('ArrowUp'); await pause(350);
    assert(input()?.id.endsWith(first.uuid), {input: input()?.id, expected: first.uuid});
    key('Escape'); await pause(100);
    await copyBlocks('- pane first\n');
  });
  await test('Review: navigation resets selection to the current page tree', async () => {
    const {blocks} = await fixture(['old zoom']);
    key('.', {metaKey: true});
    await wait(() => location.hash.includes(blocks[0].uuid) && input()?.id.includes(blocks[0].uuid));
    key('Escape'); await pause(100);
    const name = 'Selection navigation ' + crypto.randomUUID();
    const page = await logseq.api.create_page(name, {}, {});
    const block = await logseq.api.append_block_in_page(name, 'current page', {});
    location.hash = '#/page/' + page.uuid;
    await wait(() => document.getElementById('block-content-' + block.uuid));
    key('a', {metaKey: true, shiftKey: true}); await pause(50);
    await copyBlocks('- current page\n');
  });
  await test('Review: reopening an editor releases selection subscriptions', async () => {
    const {blocks} = await fixture(['selection lifecycle']);
    const original = Selection.prototype.removeAllRanges;
    let updates = 0;
    Selection.prototype.removeAllRanges = function(...args) { updates++; return Reflect.apply(original, this, args); };
    const selectWord = async () => {
      key('Home', {metaKey: true}); await pause(30); updates = 0;
      key('ArrowRight', {shiftKey: true}); await pause(30); return updates;
    };
    try {
      const before = await selectWord();
      for (let i = 0; i < 5; i++) {
        key('Escape'); await pause(100);
        document.getElementById('block-content-' + blocks[0].uuid).click(); await wait(() => input()); await pause(50);
      }
      const after = await selectWord(); assert(before === 1 && after === before, {before, after});
    } finally { Selection.prototype.removeAllRanges = original; }
  });
  await test('Review: editor unmount removes document double-click listeners', async () => {
    const {blocks} = await fixture(['listener lifecycle']); key('Escape'); await pause(100);
    const add = document.addEventListener, remove = document.removeEventListener;
    const retained = new Set(); let added = 0;
    document.addEventListener = function(type, fn, ...args) {
      if (type === 'dblclick') { retained.add(fn); added++; }
      return Reflect.apply(add, this, [type, fn, ...args]);
    };
    document.removeEventListener = function(type, fn, ...args) {
      if (type === 'dblclick') retained.delete(fn);
      return Reflect.apply(remove, this, [type, fn, ...args]);
    };
    try {
      for (let i = 0; i < 5; i++) {
        document.getElementById('block-content-' + blocks[0].uuid).click(); await wait(() => input());
        key('Escape'); await pause(120);
      }
      assert(added === 5 && retained.size === 0, {added, retained: retained.size});
    } finally { document.addEventListener = add; document.removeEventListener = remove; }
  });
  await test('Review: double-click word beginnings do not include the preceding word', async () => {
    await fixture(['one two']);
    const span = [...surface().querySelectorAll('.ed-r')].find(e => e.textContent === 'one two');
    const range = document.createRange(); range.setStart(span.firstChild, 4); range.setEnd(span.firstChild, 5);
    const rect = range.getBoundingClientRect();
    span.dispatchEvent(new MouseEvent('dblclick', {bubbles: true, cancelable: true,
      clientX: rect.left + rect.width * .2, clientY: rect.top + rect.height / 2}));
    await pause(30); insert('X');
    assert(text() === 'one X', {value: text()});
  });
  for (const [heading, ordered] of [
    [0, false], [1, false], [2, false], [3, false],
    [4, false], [5, false], [6, false], [0, true],
  ]) {
    await test('Regression: child guides align with parent bullet centers, heading ' + heading + ', ordered ' + ordered, async () => {
      const {blocks} = await fixture(['#'.repeat(heading) + (heading ? ' ' : '') + 'parent']);
      if (ordered) {
        document.dispatchEvent(new CustomEvent('ls:editor-command', {detail: {command: 'number-list', block: blocks[0].uuid, from: 0, to: 0}}));
        await wait(() => document.getElementById('dot-' + blocks[0].uuid)?.classList.contains('as-order-list'));
      }
      const child = await logseq.api.insert_block(blocks[0].uuid, 'child', {sibling: false});
      await logseq.api.insert_block(child.uuid, 'grandchild', {sibling: false});
      await pause(150); key('Escape'); await pause(100);
      for (const uuid of [blocks[0].uuid, child.uuid]) {
        const guides = [...document.querySelectorAll('[data-guide-owner="' + uuid + '"]')]
          .map(rail => rail.parentElement.querySelector('.block-children-indent-guide'));
        assert(guides.length >= 2 && guides.every(Boolean), {uuid, phase: 'missing guide'});
        const d = document.getElementById('dot-' + uuid).getBoundingClientRect();
        const segments = guides.map(guide => guide.getBoundingClientRect());
        assert(segments.some(g => g.height >= 24), {uuid, segments});
        for (const [i, g] of segments.entries()) {
          assert(g.width === 1 && Math.abs(g.x + g.width / 2 - d.x - d.width / 2) <= .02,
            {uuid, guide: g.toJSON(), bullet: d.toJSON()});
          assert(getComputedStyle(guides[i]).backgroundColor !== 'rgba(0, 0, 0, 0)', {uuid, phase: 'invisible guide'});
        }
      }
      return {levels: 2, heading, ordered};
    });
  }
  for (const [title, word] of [
    ['hello world', 'world'],
    ['hello **bold** finalword', 'finalword'],
    ['hello 世界', '世界'],
    ['hello finalword!', 'finalword'],
    ['hello finalword  ', 'finalword'],
  ]) {
    await test('Regression: final-word double-click paints selection and accepts typing ' + JSON.stringify(title), async () => {
      await fixture(['seed']); key('a', {metaKey: true}); insert(title);
      await pause(30); key('End', {metaKey: true}); await pause(30);
      const run = [...surface().querySelectorAll('.ed-r')].find(e => e.textContent.includes(word));
      const start = run.textContent.indexOf(word);
      const range = document.createRange(); range.setStart(run.firstChild, start);
      range.setEnd(run.firstChild, start + 1);
      const rect = range.getBoundingClientRect();
      const point = {clientX: rect.x + rect.width * .3, clientY: rect.y + rect.height / 2};
      for (const detail of [1, 2]) {
        run.dispatchEvent(new MouseEvent('mousedown', {...point, detail, button: 0, buttons: 1, bubbles: true, cancelable: true}));
        run.dispatchEvent(new MouseEvent('mouseup', {...point, detail, button: 0, bubbles: true}));
      }
      run.dispatchEvent(new MouseEvent('dblclick', {...point, detail: 2, bubbles: true, cancelable: true}));
      await pause(30);
      assert(surface().querySelector('.ed-sel')?.getBoundingClientRect().width > 0,
        {phase: 'painted selection', title, selection: window.getSelection().toString()});
      const copied = new DataTransfer();
      input().dispatchEvent(new ClipboardEvent('copy', {clipboardData: copied, bubbles: true, cancelable: true}));
      assert(copied.getData('text/plain') === word, {title, copied: copied.getData('text/plain')});
      key('x'); assertNativeInsertion('typing over final-word selection');
      insert('X'); await pause(30);
      assert(text() === title.replace(word, 'X'), {title, value: text()});
    });
  }
  await test('Review: calendar labels follow the selected locale', async () => {
    const {blocks} = await fixture(['calendar']);
    document.dispatchEvent(new CustomEvent('ls:editor-command', {detail: {command: 'scheduled', block: blocks[0].uuid}}));
    await wait(() => document.querySelector('.ls-date-month-select'));
    const lang = JSON.parse(localStorage.getItem('preferred-language') || '"en"');
    const formatter = new Intl.DateTimeFormat(lang, {month: 'long'});
    const label = document.querySelector('.ls-date-month-select').textContent;
    assert(label === formatter.format(new Date()), {lang, label});
    document.querySelector('.ls-date-month-select').click(); await pause(50);
    const months = [...document.querySelectorAll('.ls-date-month-menu .lui-menu-item')].map(e => e.textContent);
    assert(months.length === 12 && months.every((label, i) => label === formatter.format(new Date(2026, i, 1))), {lang, months});
    const labels = [...document.querySelectorAll('#editor-calendar-prev, #editor-calendar-next')].map(e => e.getAttribute('aria-label'));
    assert(labels.join('|') === (lang === 'zh-CN' ? '上个月|下个月' : 'Previous month|Next month'), {lang, labels});
    key('Escape');
  });
  console.table(results);
  globalThis.editorBrowserProgress.done = true;
  return results;
};

// Dispatch-to-DOM time includes production signal stabilization and layout.
// Frame intervals describe the connected display, not a simulated 120 Hz clock.
globalThis.runEditorBrowserPerf = async function (lineCounts = [1, 100, 500], rich = false) {
  const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
  const results = [];
  const percentile = (xs, fraction) => [...xs].sort((a, b) => a - b)[Math.ceil(xs.length * fraction) - 1];
  for (const lines of lineCounts) {
    document.querySelector('.ed-input')?.dispatchEvent(new KeyboardEvent('keydown', {key: 'Escape', bubbles: true}));
    await pause(80);
    const name = 'Editor performance ' + crypto.randomUUID();
    const page = await logseq.api.create_page(name, {}, {});
    const content = Array.from({length: lines}, (_, i) => rich
      ? `Line ${i} **bold** [[Page ${i}]] #topic https://example.com/${i} \`code\``
      : 'Line ' + i + ' plain text').join('\n');
    const block = await logseq.api.append_block_in_page(name, content, {});
    location.hash = '#/page/' + page.uuid;
    let row;
    for (let i = 0; i < 200; i++) {
      row = document.querySelector('#block-content-' + block.uuid);
      if (row) break;
      await pause(10);
    }
    if (!row) throw new Error('Performance fixture did not mount');
    row.click(); await pause(450);
    const input = () => document.querySelector('.ed-input');
    input().dispatchEvent(new KeyboardEvent('keydown', {key: 'Home', bubbles: true, cancelable: true}));
    await pause(30);
    const caret = document.querySelector('.ed-caret');
    const samples = [], intervals = [];
    let previous;
    for (let i = 0; i < 40; i++) {
      const timestamp = await new Promise(resolve => requestAnimationFrame(resolve));
      if (previous !== undefined) intervals.push(timestamp - previous);
      previous = timestamp;
      const start = performance.now();
      input().dispatchEvent(new InputEvent('beforeinput', {
        inputType: 'insertText', data: 'x', bubbles: true, cancelable: true,
      }));
      samples.push(performance.now() - start);
      if (document.querySelector('.ed-caret') !== caret) throw new Error('Caret remounted during performance run');
    }
    results.push({lines, rich, samples: samples.length, inputP50Ms: percentile(samples, .5),
      inputP95Ms: percentile(samples, .95), inputMaxMs: Math.max(...samples),
      frameP50Ms: percentile(intervals, .5), frameP95Ms: percentile(intervals, .95)});
  }
  return results;
};
