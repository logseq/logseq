const { test } = require('node:test');
const assert = require('node:assert/strict');
const { fixtureText, request, waitFor, withHost } = require('./native_runtime.cjs');

const kw = kw => ({ kw });

async function editor(fixture) {
  const send = (op, fields = {}) => request(fixture, op, fields);
  const state = () => send('state');
  const input = async (op, fields) => {
    const { frame } = await send(op, fields);
    await send('wait', { afterFrame: frame });
  };
  const type = text => input('type', { text });
  const key = key => input('key', { key });
  const visible = async text => (await send('tree', { visible: true, target: { text } })).nodes.length > 0;
  const waitText = text => waitFor(text, 5000, () => visible(text));
  const { repo, journals } = await waitFor('the initial journal', 15000, async () => {
    const snapshot = await state();
    return snapshot.journalsStatus === 'loaded' && snapshot.journals.length && snapshot;
  });
  const add = async parentBlockUuid => {
    const target = { parentBlockUuid };
    await waitFor('add block button', 5000, async () =>
      (await send('tree', { visible: true, target })).nodes.length > 0);
    await input('click', { target });
    await waitFor('focused editor on the new block', 5000, async () => {
      const { editing, journals, page } = await state();
      const parent = page?.uuid === parentBlockUuid ? page : journals.find(j => j.uuid === parentBlockUuid);
      if (editing?.text !== '' || !parent?.blocks.some(b => b.uuid === editing.uuid)) return false;
      const { nodes } = await send('tree', { target: { kind: 'extension:logseq-editor' } });
      return nodes.some(node => node.focused);
    });
  };
  const tag = async name => {
    await type('#');
    await type(name);
    await waitText(name);
    await key('Return');
  };
  const template = async (parent, name, child) => {
    await add(parent);
    const { uuid } = (await state()).editing;
    await type(name + ' ');
    await tag('Template');
    if (child) {
      await key('Return');
      await key('Tab');
      await type(child);
    }
    await key('Escape');
    await key('Escape');
    await waitText(child || name);
    return { uuid };
  };
  const invoke = async (name, ...args) =>
    (await send('invoke', { name: 'thread-api/' + name, args: [repo, ...args] })).wire;
  const op = async (name, ...args) => {
    await invoke('apply-outliner-ops', [[kw(name), args]], { map: [[kw('outliner-op'), kw(name)]] });
    await send('wait');
  };
  return { send, state, input, type, key, visible, waitText, add, tag, template, invoke, op, journal: journals[0].uuid };
}

test('native template picker skips recycled pages and edits the best match in place', () => withHost(async fixture => {
  const { send, state, input, type, key, visible, waitText, add, template, op, journal } = await editor(fixture);
  await template(journal, 'Long planning', fixtureText('Partial match'));
  await template(journal, 'Plan', fixtureText('Exact match'));
  await add(journal);
  await type('[[Old templates]]');
  await key('Escape');
  await key('Escape');
  await waitText('Old templates');
  await input('click', { target: { kind: 'link', text: 'Old templates' } });
  const page = await waitFor('template page', 5000, async () => (await state()).page);
  await template(page.uuid, 'Plan archived', fixtureText('Obsolete'));
  await input('navigate', { path: '/' });
  await waitText(fixtureText('Exact match'));
  await op('delete-page', { uuid: page.uuid }, { map: [] });
  await add(journal);
  const target = (await state()).editing.uuid;
  await type('/');
  await type('template');
  await key('Return');
  await type('plan');
  await waitFor('both matching templates in the picker', 5000, async () =>
    (await send('tree', { visible: true, target: { text: 'Long planning' } })).nodes.length === 2);
  assert.equal(await visible('Plan archived'), false, 'A recycled template is not selectable');
  await key('Return');
  await waitFor('the exact match in the original editor', 5000, async () => {
    const { editing } = await state();
    return editing?.uuid === target && editing.text === fixtureText('Exact match');
  });
  await type(' edited');
  await key('Escape');
  await fixture.restart();
  const blocks = (await state()).journals[0].blocks;
  assert.equal(blocks.find(b => b.uuid === target)?.title, fixtureText('Exact match') + ' edited');
  assert.equal(blocks.find(b => b.title === 'Plan').children[0].title, fixtureText('Exact match'));
}));

test('native journal renders date headings immediately after applying a template', () => withHost(async fixture => {
  const { send, state, type, key, waitText, add, tag, journal } = await editor(fixture);
  await add(journal);
  await type('Week ');
  await tag('Template');
  await key('Return');
  await key('Tab');
  await type('## <%today%>');
  await key('Return');
  await type('## <%in 1 days%>');
  await key('Escape');
  await key('Escape');
  await waitText('<%today%>');
  await add(journal);
  await type('/');
  await type('template');
  await key('Return');
  // Opening the picker starts a separate worker request for templates.
  const weekInPicker = async () =>
    (await send('tree', { visible: true, target: { text: 'Week' } })).nodes.length === 2;
  await waitFor('the template in the picker', 5000, weekInPicker);
  await type('Week');
  await waitFor('the matching template', 5000, weekInPicker);
  await key('Return');
  const titles = await waitFor('both inserted dates', 5000, async () => {
    const blocks = (await state()).journals[0].blocks;
    const refs = blocks.filter(b => b.title.startsWith('[[') && b.title.endsWith(']]'));
    return refs.length === 2 && refs.map(b => b.title.slice(2, -2));
  });
  await key('Escape');
  await key('Escape');
  await waitFor('both date links in the journal without navigating', 5000, async () => {
    const { nodes } = await send('tree', { visible: true, target: { kind: 'link' } });
    return titles.every(title => nodes.some(n => n.text === title));
  });
}));

test('native empty template leaves the editor ready and explains how to add content', () => withHost(async fixture => {
  const { send, state, type, key, waitText, add, template, journal } = await editor(fixture);
  await template(journal, 'Hollow');
  await add(journal);
  const target = (await state()).editing.uuid;
  await type('/');
  await type('template');
  await key('Return');
  await type('Hollow');
  await waitFor('empty template in picker', 5000, async () =>
    (await send('tree', { visible: true, target: { text: 'Hollow' } })).nodes.length === 2);
  await key('Return');
  await waitText('No blocks were inserted. Add child blocks to the template and try again.');
  const { editing } = await state();
  assert.equal(editing.uuid, target);
  assert.equal(editing.text, '');
}));

async function taskTags(invoke) {
  const task = await invoke('q', ['[:find ?t . :where [?t :db/ident :logseq.class/Task]]']);
  const field = (entity, name) => entity.map.find(([k]) => k.kw === name)?.[1];
  const lookup = name => invoke('get-case-page', name);
  const tagged = async name => {
    const entity = await lookup(name);
    return entity != null && (field(entity, 'block/tags')?.set ?? []).includes(task);
  };
  return { field, lookup, tagged };
}

test('native page title shows tag choices immediately after a space and #', () => withHost(async fixture => {
  const { state, input, type, key, visible, waitText, op, invoke } = await editor(fixture);
  const title = fixtureText('Reading notes');
  await op('create-page', title, { map: [] });
  await input('navigate', { path: '/page/' + encodeURIComponent(title) });
  const page = await waitFor('the new page', 5000, async () => (await state()).page);
  await input('click', { target: { identifier: 'page-menu-title-' + page.uuid } });
  await key('End');
  await type(' ');
  await type('#');
  await waitText('Task');
  await key('Escape');
  assert.equal(await visible('Task'), false);
  await type(' revised ');
  await type('#');
  await waitText('Task');
  await input('click', { target: { text: 'Task' } });
  const { tagged } = await taskTags(invoke);
  await waitFor('Task attached by click', 5000, () => tagged({ uuid: page.uuid }));
  assert.equal(await visible(`Page name can't include "#".`), false);
  await type('#');
  await type('TripNotes');
  await waitText('New tag TripNotes');
  await key('Return');
  await waitText('TripNotes');
  await type('today');
  await key('Return');
  await waitFor('the edited title without tag text', 5000, async () =>
    (await state()).page?.title === title + ' revised today');
  await waitText('Task');
}));

test('native tag completion targets only the immediately preceding reference', () => withHost(async fixture => {
  const { state, type, key, add, tag, invoke, waitText, input, journal } = await editor(fixture);
  const { field, lookup, tagged } = await taskTags(invoke);
  const complete = async (text, target) => {
    await add(journal);
    const { uuid } = (await state()).editing;
    await type(text);
    await tag('Task');
    await waitFor('Task on ' + (target ?? 'the editing block'), 5000, () => tagged(target ?? { uuid }));
    assert.equal((await state()).editing.text, text);
    await key('Escape');
    await key('Escape');
    return { uuid };
  };

  const source = await complete('[[Other]] [[新页面]]', '新页面');
  assert.equal(await tagged(source), false);
  assert.equal(await tagged('Other'), false);
  const page = field(await lookup('Other'), 'block/uuid');
  const spaced = await complete('[[Other]] ');
  assert.equal(await tagged(page), false);
  const existing = await complete('[[Other]]', page);
  assert.equal(await tagged(existing), false);
  const explicit = await complete('[[' + existing.uuid + ']]', existing);
  assert.equal(await tagged(explicit), false);
  assert.equal(await tagged(spaced), true);

  await add(journal);
  const { uuid } = (await state()).editing;
  await type('[[Project]]');
  await type('#');
  await type('Fieldwork');
  await waitText('New tag Fieldwork');
  await key('Return');
  await waitFor('new class attached to the new page', 5000, async () => {
    const project = await lookup('Project');
    const tag = await lookup('Fieldwork');
    return project && tag && field(project, 'block/tags').set.includes(field(tag, 'db/id'));
  });
  const project = field(await lookup('Project'), 'block/uuid');
  const block = await lookup({ uuid });
  assert.equal(field(block, 'block/title'), '[[' + project.uuid + ']]');
  assert.equal(field(block, 'block/tags'), undefined);

  // Master keeps the inline hashtag and still tags the adjacent reference.
  await key('Escape');
  await key('Escape');
  await add(journal);
  const inline = { uuid: (await state()).editing.uuid };
  await type('[[Inline]]');
  await type('#');
  await type('Task');
  await waitText('Task');
  await input('key', { key: 'Return', modifiers: [process.platform === 'darwin' ? 'Meta' : 'Ctrl'] });
  await waitFor('inline and adjacent tags', 5000, async () =>
    await tagged('Inline') && await tagged(inline));
  assert.equal((await state()).editing.text, '[[Inline]]#Task');
}));

test('native tag templates keep independent ordered copies on each target', () => withHost(async fixture => {
  const { state, type, key, add, tag, template, invoke, op, journal } = await editor(fixture);
  const task = await invoke('q', ['[:find ?t . :where [?t :db/ident :logseq.class/Task]]']);
  const sources = [
    await template(journal, 'Start', 'First action'),
    await template(journal, 'End', 'Last action'),
  ];
  for (const source of sources) {
    await op('set-block-property', source, kw('logseq.property/template-applied-to'), task);
  }
  // Load the saved assignments before clicking into the journal. Direct worker
  // writes can still be refreshing the previous editor when the call returns.
  await fixture.restart();
  const assigned = await invoke('q', [
    '[:find (count ?t) . :where [?t :logseq.property/template-applied-to ?task] [?task :db/ident :logseq.class/Task]]',
  ]);
  assert.equal(assigned, sources.length);
  await add(journal);
  await type('Check ');
  await tag('Task');
  await key('Escape');
  await key('Escape');
  const targets = [];
  for (const name of ['Batch A', 'Batch B']) {
    await add(journal);
    targets.push({ uuid: (await state()).editing.uuid });
    await type(name);
    await key('Escape');
    await key('Escape');
  }
  await op('batch-set-property', targets, kw('block/tags'), task, { map: [[kw('entity-id?'), true]] });
  await fixture.restart();
  const blocks = (await state()).journals[0].blocks;
  const copies = ['Check', 'Batch A', 'Batch B'].map(name => blocks.find(b => b.title === name).children);
  for (const children of copies) assert.deepEqual(children.map(c => c.title), ['First action', 'Last action']);
  assert.equal(new Set(copies.flat().map(c => c.uuid)).size, 6);

  const between = end => invoke('query-dsl-query', '(between today <%' + end + '%>)',
    { map: [[kw('block-attrs'), [kw('block/title')]]] });
  const tomorrow = await between('tomorrow');
  assert.ok(tomorrow.length > 0);
  assert.deepEqual(await between('in 1 day'), tomorrow);
}));

test('native Template schema protects tag assignments', () => withHost(async fixture => {
  const { send, invoke } = await editor(fixture);
  const wire = await invoke('q', ['[:find ?u . :where [?e :db/ident :logseq.class/Template] [?e :block/uuid ?u]]']);
  await send('navigate', { path: '/page/' + wire.uuid });
  const has = async target => (await send('tree', { visible: true, target })).nodes.length > 0;
  const target = { kind: 'button', label: 'Apply template to tags' };
  await waitFor('template column', 5000, () => has(target));
  await send('click', { target });
  await waitFor('the property menu', 5000, () => has({ text: 'Go to this property' }));
  await send('wait');
  assert.equal(await has({ text: 'Delete property from tag' }), false);
}));
