const { test } = require('node:test');
const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
const { fixtureText, request, waitFor, withHost } = require('./native_runtime.cjs');

async function tableFixture(fixture) {
  const send = (op, args) => request(fixture, op, args);
  const nodes = async () => (await send('tree', { visible: true })).nodes;
  const journal = () => waitFor('journal', 15000, async () => {
    const state = await send('state');
    return state.journals.length && state;
  });
  const { repo, journals } = await journal();
  const kw = kw => ({ kw });
  const invoke = async (name, ...args) =>
    (await send('invoke', { name: 'thread-api/' + name, args: [repo, ...args] })).wire;
  const pull = async (entity, attr) =>
    (await invoke('pull', '[:' + attr + ']', entity.uuid ? [kw('block/uuid'), entity] : entity)).map.find(([k]) => k.kw === attr)?.[1];
  const insert = async blocks => {
    const op = kw('insert-blocks');
    const opts = { map: [[kw('outliner-op'), op], [kw('sibling?'), false], [kw('keep-uuid?'), true]] };
    await invoke('apply-outliner-ops', [[op, [blocks, { uuid: journals[0].uuid }, opts]]], opts);
  };
  const fit = async column => {
    // Loading a new window invalidates pending measurements. Let initial
    // hydration and any preceding width save finish before double-clicking.
    let frame, since;
    await waitFor('settled table', 5000, async () => {
      const idle = await send('wait');
      if (frame !== idle.frame) {
        frame = idle.frame;
        since = performance.now();
      }
      return performance.now() - since >= 300;
    });
    const tree = await nodes();
    const header = ns => ns.find(n => n.identifier?.startsWith('vhc-') && n.identifier.endsWith('-' + column));
    const view = tree.find(n => n.identifier?.startsWith('view-tab-'));
    const uuid = view.identifier.slice(-36);
    const before = header(tree);
    const grip = tree.find(n => n.parent === before.id && n.dataAttrs?.includes('data-no-dnd'));
    await send('click', { target: { id: grip.id }, count: 2 });
    await send('wait');
    let saved, rendered;
    return waitFor('double-click resize of ' + column + ' from ' + before.rect.width, 5000, async () => {
      const sizes = await pull({ uuid }, 'logseq.property.table/sized-columns');
      saved = sizes?.map.find(([key]) => key.kw === column)?.[1];
      const { nodes: [current] } = await send('tree', { visible: true, target: { identifier: before.identifier } });
      rendered = current?.rect.width;
      return saved && rendered === saved && saved;
    }).catch(error => {
      error.message += ` (view ${uuid}, saved ${saved}, rendered ${rendered})`;
      throw error;
    });
  };
  return { send, nodes, journal, kw, invoke, pull, insert, fit };
}

async function linkTable(fixture, cardinality) {
  const { send, nodes, fit, kw, invoke, pull, insert } = await tableFixture(fixture);
  const map = fields => ({ map: Object.entries(fields).map(([k, v]) => [kw(k), v]) });
  const apply = (op, ...args) =>
    invoke('apply-outliner-ops', [[kw(op), args]], map({ 'outliner-op': kw(op) }));
  const ident = kw('user.property/Link');
  await apply('upsert-property', ident, map({
    'logseq.property/type': kw('default'), 'db/cardinality': kw('db.cardinality/' + cardinality),
  }), map({ 'property-name': 'Link' }));
  const page = await pull(ident, 'block/uuid');
  const open = async () => {
    const path = '#/page/' + page.uuid;
    // The first preview precedes creation of the default view. Wait for
    // its tab so the cold restart loads the same persisted view.
    await send('navigate', { path });
    await waitFor('default property view', 10000, async () =>
      (await nodes()).some(n => n.identifier?.startsWith('view-tab-')));
    await fixture.restart({ initialHash: path });
  };
  return { nodes, fit, kw, invoke, insert, map, apply, ident, open };
}

test('property table fits the first named reference and count of a compact text cell', () => withHost(async fixture => {
  const { nodes, fit, insert, map, apply, ident, open } = await linkTable(fixture, 'many');
  const row = { uuid: randomUUID() };
  const name = 'Quarterly notes';
  await insert([map({ 'block/uuid': row, 'block/title': name })]);
  // UUID breaks ties between values with the same block order.
  const add = (text, uuid) => apply('create-property-text-block', row, ident, text,
    map({ 'set-block-property?': true, 'new-block-id': { uuid } }));
  await add('[[' + name + ']]', '10000000-0000-4000-8000-000000000001');
  await add('Long hidden paragraph '.repeat(8), '20000000-0000-4000-8000-000000000002');
  await open();
  await waitFor('compact property preview', 5000, async () => {
    const tree = await nodes();
    return tree.some(n => n.text === '+1') && tree.some(n => n.text === '[[');
  });
  const title = await fit('block/title');
  const width = await fit(ident.kw);
  assert.ok(width > title + 30 && width < title + 70,
    'Include the brackets and +1 only, got ' + width + ' vs ' + title);
}));

test('property table fits reference titles and Markdown labels on double-click', () => withHost(async fixture => {
  const { nodes, fit, kw, invoke, insert, map, ident, open } = await linkTable(fixture, 'one');
  const target = { uuid: randomUUID() }, nested = { uuid: randomUUID() }, leaf = { uuid: randomUUID() };
  const rows = Array.from({ length: 120 }, () => ({ uuid: randomUUID() }));
  const owner = 'Quarterly planning notes';
  const label = '文档 😀 example';
  const ref = entity => '[[' + entity.uuid + ']]';
  await insert([
    map({ 'block/uuid': target, 'block/title': 'Draft' }),
    map({ 'block/uuid': leaf, 'block/title': 'End' }),
    map({ 'block/uuid': nested, 'block/title': ref(leaf) }),
    ...rows.map((row, i) => map({
      'block/uuid': row, 'block/title': i === 119 ? owner : i === 118 ? ref(target) : 'Item ' + i,
    })),
  ]);
  // The middle row is outside the viewport. Its references start cold after restart.
  const op = kw('create-property-text-block');
  const values = rows.map((row, i) => {
    const value = i === 119 ? ref(row) : i === 118 ? '[' + label + '](https://example.org/' + 'x'.repeat(100) + ')'
      : i === 54 ? '[[ ' + nested.uuid + ' ]]' : 'Note';
    return [op, [row, ident, value, map({ 'set-block-property?': true })]];
  });
  await invoke('apply-outliner-ops', values, map({ 'outliner-op': op }));
  await open();
  await waitFor('rendered reference and link', 5000, async () => {
    const tree = await nodes();
    return tree.some(n => n.text === label) && tree.some(n => n.label === '[[' + owner + ']]');
  });
  const titleWidth = await fit('block/title');
  const linkWidth = await fit(ident.kw);
  assert.ok(titleWidth < 300, 'The title fits the visible text, including the short Draft reference');
  assert.ok(linkWidth > titleWidth && linkWidth < titleWidth + 50,
    'The longest label is the owning row title with brackets, got ' + linkWidth + ' vs ' + titleWidth);
}));

test('yesterday’s deadline and scheduled times survive reopening the graph', () => withHost(async fixture => {
  const { nodes, kw, invoke, insert } = await tableFixture(fixture);
  const task = { uuid: randomUUID() };
  await insert([{ map: [
    [kw('block/uuid'), task], [kw('block/title'), fixtureText('Prepare the field report')],
    [kw('block/tags'), [kw('logseq.class/Task')]],
  ] }]);
  const yesterday = new Date();
  yesterday.setDate(yesterday.getDate() - 1);
  const op = kw('set-block-property');
  for (const [key, hour] of [['deadline', 17], ['scheduled', 13]]) {
    const time = yesterday.setHours(hour, 0, 0, 0);
    await invoke('apply-outliner-ops', [[op, [task, kw('logseq.property/' + key), time]]],
      { map: [[kw('outliner-op'), op]] });
  }
  await fixture.restart();
  const labels = await waitFor('both date pills', 5000, async () => {
    const text = (await nodes()).map(n => n.text);
    return text.includes('17:00') && text.includes('13:00') && text;
  });
  for (const time of ['17:00', '13:00']) assert.equal(labels[labels.indexOf(time) - 1], 'Yesterday');
}));

test('native task table shows one line for a multiline logbook and edits the full title', () => withHost(async fixture => {
  const { send, nodes, kw, insert, pull } = await tableFixture(fixture);
  const source = 'Due\n<2022-04-15 Fri>\n:LOGBOOK:\nCLOCK: [2022-04-15 Fri 12:44:15]\n:END:';
  const uuid = randomUUID();
  await insert([{ map: [
    ['block/uuid', { uuid }], ['block/title', source], ['block/tags', [kw('logseq.class/Task')]],
  ] }]);
  await send('navigate', { path: '#/page/Task' });
  const row = () => waitFor('task title', 5000, async () =>
    (await nodes()).find(n => n.identifier?.startsWith('table-title-') && n.identifier.endsWith(uuid)));
  await row();
  const tree = await nodes();
  const first = tree.find(n => n.text === 'Due');
  const deadline = tree.find(n => n.text === '<2022-04-15 Fri>');
  assert.ok(first && deadline, 'The title and timestamp should both be visible');
  assert.equal(deadline.rect.y, first.rect.y, 'The preview must keep both lines on one baseline');
  assert.ok(deadline.rect.x >= first.rect.x + first.rect.width, 'The deadline must not overlap the title');
  await send('click', { target: { id: (await row()).id } });
  await waitFor('original multiline title', 5000, async () =>
    (await send('state')).editing?.text === source);
  const suffix = fixtureText(' reviewed');
  await send('type', { text: suffix });
  await send('key', { key: 'Return' });
  await waitFor('saved multiline title', 5000, async () =>
    !(await send('state')).editing && await pull({ uuid }, 'block/title') === source + suffix);
  await send('click', { target: { id: (await row()).id } });
  await waitFor('reopened multiline title', 5000, async () =>
    (await send('state')).editing?.text === source + suffix);
}));

test('native code tables preserve literal source and filter mixed language spellings', () => withHost(async fixture => {
  const { send, nodes, journal, kw, invoke, pull, insert } = await tableFixture(fixture);
  const tag = kw('logseq.class/Code-block');
  const page = await pull(tag, 'block/uuid');
  const source = '{{var}}{{var}}{{var}}\nreturn x';
  const modes = ['Go', 'go', 'powershell', 'PowerShell', 'Élan'];
  const ids = modes.map(() => ({ uuid: randomUUID() }));
  const blocks = modes.map((lang, i) => ({ map: [
    ['block/uuid', ids[i]], ['block/title', i === 1 ? source : 'sample ' + i],
    ['block/tags', [tag]], ['logseq.property.node/display-type', kw('code')],
    ['logseq.property.code/lang', lang],
  ] }));
  await insert(blocks);
  await fixture.restart();
  await journal();
  const click = async (description, match) => {
    const node = await waitFor(description, 5000, async () => (await nodes()).find(match));
    await send('click', { target: { id: node.id } });
    await send('wait');
  };
  const choose = label => click(label, n => /^ac-\d+$/.test(n.identifier) && n.label === label);
  await click('language selector', n => n.identifier === 'code-language-' + ids[2].uuid);
  await send('type', { text: 'powershell' });
  await choose('PowerShell');
  await waitFor('canonical language stored', 5000, async () =>
    await pull(ids[2], 'logseq.property.code/lang') === 'PowerShell');
  await send('navigate', { path: '#/page/' + page.uuid });
  const visibleRows = async count => waitFor(count + ' code rows', 5000, async () => {
    const tree = await nodes();
    return tree.filter(n => n.identifier?.startsWith('table-title-')).length === count && tree;
  });
  const literal = n => n.text === source.replace('\n', ' ');
  assert.ok((await visibleRows(5)).some(literal));
  await click('filter', n => n.identifier?.startsWith('vfilter-'));
  await choose('Code Mode');
  await choose('Go');
  const filtered = await visibleRows(2);
  assert.ok(filtered.some(literal));
  assert.ok(filtered.some(n => n.text === 'sample 0'));
  assert.ok(!filtered.some(n => n.label === 'go'));
  await send('key', { key: 'Escape' });
  await click('saved language filter', n => n.identifier?.startsWith('vchip-value-'));
  await choose('Go');
  await visibleRows(5);
  // Change only the spelling of a selected language after saving the filter.
  await choose('Élan');
  await visibleRows(1);
  await send('key', { key: 'Escape' });
  const change = kw('set-block-property');
  await invoke('apply-outliner-ops', [[change, [ids[4], kw('logseq.property.code/lang'), 'élan']]],
    { map: [[kw('outliner-op'), change]] });
  await fixture.restart();
  await visibleRows(1);
  await click('reopen the saved filter', n => n.identifier?.startsWith('vchip-value-') && n.label === 'Élan');
  await choose('élan');
  await visibleRows(5);
  assert.equal(await pull(ids[1], 'block/title'), source);
  assert.equal(await pull(ids[1], 'logseq.property.code/lang'), 'go');
}));

test('table text previews resolve block and page references without changing the stored value',
  () => withHost(async fixture => {
    const { send, nodes, kw, invoke, pull, insert } = await tableFixture(fixture);
    const map = fields => ({ map: Object.entries(fields).map(([k, v]) => [kw(k), v]) });
    const apply = (op, ...args) =>
      invoke('apply-outliner-ops', [[kw(op), args]], map({ 'outliner-op': kw(op) }));
    await apply('create-page', 'Research', map({ 'class?': true }));
    const { map: fields } = await invoke('get-case-page', 'Research');
    const field = key => fields.find(([k]) => k.kw === key)[1];
    const tag = field('block/uuid');
    const notes = kw('user.property/notes');
    await apply('upsert-property', notes, map({
      'logseq.property/type': kw('default'), 'db/cardinality': kw('db.cardinality/one'),
    }), map({ 'property-name': 'Notes' }));
    await apply('class-add-property', tag, notes);
    const assignee = kw('user.property/assignee');
    await apply('upsert-property', assignee, map({
      'logseq.property/type': kw('node'), 'db/cardinality': kw('db.cardinality/one'),
    }), map({ 'property-name': 'Assignee' }));
    await apply('class-add-property', tag, assignee);
    const row = { uuid: randomUUID() }, ref = { uuid: randomUUID() };
    const person = { uuid: randomUUID() }, nested = { uuid: randomUUID() };
    const hidden = { uuid: randomUUID() };
    const name = 'VeryLongAssigneeNameForCheckingColumnBounds';
    await insert([
      map({ 'block/uuid': row, 'block/title': 'Outline', 'block/tags': [field('db/id')] }),
      map({ 'block/uuid': ref, 'block/title': 'Report [[' + nested.uuid + ']]' }),
      map({ 'block/uuid': nested, 'block/title': 'Summary' }),
      map({ 'block/uuid': person, 'block/title': name }),
      map({ 'block/uuid': hidden, 'block/title': '{{CLOZE hidden answer}}' }),
    ]);
    await apply('set-block-property', row, assignee, await pull(person, 'db/id'));
    const literal = '`[[' + ref.uuid + ']]`';
    const text = 'See [[' + ref.uuid + ']] and [[' + tag.uuid + ']] ' + literal + ' [[' + hidden.uuid + ']]';
    await apply('create-property-text-block', row, notes, text, map({ 'set-block-property?': true }));
    const value = await pull(row, 'user.property/notes');
    const valueId = value.map.find(([k]) => k.kw === 'db/id')[1];
    await fixture.restart();
    await send('navigate', { path: '#/page/Research' });
    const preview = await waitFor('property preview', 5000, async () =>
      (await nodes()).find(n => n.label?.startsWith('See ') && n.label.includes('Summary')));
    assert.match(preview.label, /Report.*Summary.*Research/);
    assert.ok(preview.label.includes(literal), preview.label);
    assert.ok(!preview.label.includes('hidden answer'), preview.label);
    const tree = await nodes();
    const header = tree.find(n => n.kind === 'button' && n.label === 'Assignee');
    const chip = tree.find(n => n.kind === 'button' && n.label === name);
    const content = tree.find(n => n.parent === chip.id && n.text === name);
    const right = n => n.rect.x + n.rect.width;
    assert.ok(content.rect.x >= chip.rect.x && right(content) <= right(chip));
    assert.ok(chip.rect.x >= header.rect.x && right(chip) <= right(header));
    assert.equal(await pull(valueId, 'block/title'), text);
  }));
