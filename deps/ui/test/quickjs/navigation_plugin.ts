import { logseq, ui } from '@logseq/libs'

function rejects(path: string, build: () => unknown) {
  try {
    build()
  } catch (error) {
    if (error instanceof Error && error.message.includes(path)) return
    throw error
  }
  throw new Error('Expected an SDK error for ' + path)
}

void logseq.ready(() => {
  const items = Array.from({ length: 100 }, (_, i) => ({
    id: 'tab-' + i, label: 'Document ' + i,
  }))
  const selected = logseq.state(items[0].id)
  const onSelect = (id: string) => { selected.value = id }
  rejects('items[1].id', () => ui.tabList({ items: [items[0], items[0]], onSelect }))
  rejects('items[0].icon', () => ui.tabList({ items: [{ ...items[0], icon: 'bad icon' }], onSelect }))
  // @ts-expect-error The same invalid callback must fail at runtime for JS authors.
  rejects('onReorder', () => ui.tabList({ items, onSelect, onReorder: 'move' }))
  // @ts-expect-error Raw styles are outside the semantic UI contract.
  rejects('style', () => ui.searchField({ style: {}, onChange: () => {} }))
  // @ts-expect-error The native renderer accepts explicit pixel dimensions only.
  rejects('column.width', () => ui.column({ width: '100%' }, []))
  // @ts-expect-error Unknown variants must include the allowed choices in the error.
  rejects('secondary', () => ui.button({ label: 'Test', onPress: () => {}, variant: 'bad' }))

  // Deliberately return before the first tree has crossed the bridge.
  void logseq.Workspace.registerSidebar('many', () => ui.sidebar({
    shortcuts: ui.shortcutDock({
      items: items.slice(0, 10).map(item => ({ ...item, label: 'Shortcut ' + item.id, icon: 'file' })),
      onSelect,
    }),
    content: ui.tabList({ heading: 'Documents', items, selected: selected.value, onSelect }),
  }))
})
