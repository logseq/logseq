import { test } from 'node:test'
import assert from 'node:assert/strict'
import { activate, logseq, ui } from '../src/LSPlugin.quickjs.ts'

test('view observers, query windows and workspace observers have independent lifetimes', async () => {
  const events = new Map()
  const frames = [], reads = [], revisions = [], tabs = [], errors = []
  let dispatch, stop, count = 1, closes = 0, stopped = 0
  const host = {
    getPluginInfo: async () => ({
      id: 'tabs', runtime: 'quickjs', grantedCapabilities: ['editor_command', 'graph_read', 'db_query'],
      workspace: { version: 1, granted: true, operations: ['UI.paneFactory.v2', 'UI.paneFactory.v3'] },
    }),
    log: async (_, text) => errors.push(text),
    allocateCallback: async fn => {
      dispatch = event => fn(host, { key: ':1', ...event })
      return { slot: 1 }
    },
    subscribeEvent: async (kind, fn) => {
      assert.ok(!events.has(kind))
      events.set(kind, args => fn(host, args))
    },
    registerSurface: async d => assert.equal(d.instanceVersion, 3),
    setUiTree: async () => {},
    queryWindow: async request => {
      reads.push(request.slice(0, 2))
      if (request.length === 1) return null
      return { revision: reads.length, reset: !request[1], rows: [], order: [], removed: [] }
    },
    workspace: async () => ({ tabs: [{ id: String(count), active: true, panes: [] }] }),
  }
  void logseq.ready(async () => {
    await logseq.Workspace.onChanged(({tabs}) => {
      if (tabs[0].id === '2') throw Error('failed observer')
    })
    const unsubscribe = await logseq.Workspace.onChanged(snapshot => tabs.push(snapshot.tabs[0].id))
    stop = await logseq.DB.watchQuery({query: '[:find ?e :where [?e :block/uuid]]'},
      delta => revisions.push([delta.revision, delta.reset]))
    await logseq.UI.paneFactory({key: 'example', title: 'Example'}, opening => {
      assert.equal(opening.paneId, 'opaque-pane')
      opening.onViewChange(view => frames.push([view.visible, view.focused, view.size?.width]))
      opening.onViewChange(() => stopped++)()
      opening.onClose(() => { throw Error('failed cleanup') })
      opening.onClose(async () => { closes++; unsubscribe(); await stop(); await stop() })
      return () => ui.text('Live')
    })
  })
  await activate(host)
  await dispatch({ opened: true, paneId: 'opaque-pane' })
  const resize = width => dispatch({ action: 0, args: { width, height: 40, focused: true } })
  await resize(100)
  await dispatch({ opened: true, visible: false })
  await resize(150)
  await dispatch({ opened: true, visible: true })
  await resize(200)
  await events.get('workspace')({})
  count++
  await events.get('workspace')({})
  await events.get('query')({ reset: false })
  await events.get('query')({ reset: true })
  await dispatch({ opened: false })
  await dispatch({ opened: false })
  await resize(300)
  await events.get('query')({ reset: false })
  count++
  await events.get('workspace')({})
  assert.deepEqual(tabs, ['1', '2'])
  assert.deepEqual(frames, [
    [true, false, undefined], [true, true, 100], [false, false, undefined],
    [true, false, undefined], [true, true, 200],
  ])
  assert.equal(stopped, 1)
  assert.equal(closes, 1)
  assert.deepEqual(errors, ['failed observer', 'failed cleanup'])
  assert.deepEqual(revisions, [[1, true], [2, false], [3, true]])
  assert.deepEqual(reads, [[1, 0], [1, 1], [1, 0], [1]])
})

test('tab headings accept up to three labeled icon actions', () => {
  const props = { items: [], onSelect() {}, heading: 'Tabs' }
  const action = { icon: 'plus', label: 'New tab', onPress() {} }
  const group = { ...props, headingActions: [action] }
  assert.doesNotThrow(() => ui.tabList(group))
  assert.throws(() => ui.tabList({ ...group, heading: '' }), /headingActions/)
  assert.throws(() => ui.tabList({ ...group, headingActions: Array(4).fill(action) }), /headingActions/)
  for (const invalid of [{ label: '' }, { icon: 'bad icon' }, { onPress: 0 }])
    assert.throws(() => ui.tabList({ ...props, headingActions: [{ ...action, ...invalid }] }), /heading action/)
})
