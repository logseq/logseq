import { logseq, ui } from '@logseq/libs/quickjs'

type Site = { id: string; label: string; icon: string; url: string }

const shortcuts: Site[] = [
  { id: 'logseq', label: 'Logseq', icon: 'atom', url: 'https://logseq.com' },
  { id: 'github', label: 'GitHub', icon: 'brand-github', url: 'https://github.com' },
  { id: 'wiki', label: 'Wikipedia', icon: 'brand-wikipedia', url: 'https://www.wikipedia.org' },
  { id: 'news', label: 'Hacker News', icon: 'brand-ycombinator', url: 'https://news.ycombinator.com' },
]

const initial: Site[] = [
  { id: 'docs', label: 'Logseq Docs', icon: 'book-2', url: 'https://docs.logseq.com' },
  { id: 'mdn', label: 'MDN Web Docs', icon: 'code', url: 'https://developer.mozilla.org' },
  shortcuts[1], shortcuts[3], shortcuts[2],
]

// The example owns its tabs. It never changes a Logseq workspace.
void logseq.ready(async () => {
  const tabs = logseq.state(initial)
  const selected = logseq.state<string | undefined>(initial[0].id)
  const filter = logseq.state('')

  function select(id: string) {
    if (!tabs.value.some(site => site.id === id)) {
      const shortcut = shortcuts.find(site => site.id === id)!
      tabs.value = [shortcut, ...tabs.value]
    }
    selected.value = id
    filter.value = ''
  }

  function close(id: string) {
    const index = tabs.value.findIndex(site => site.id === id)
    tabs.value = tabs.value.filter(site => site.id !== id)
    if (selected.value === id) selected.value = (tabs.value[index] ?? tabs.value[index - 1])?.id
  }

  function reorder(id: string, targetId: string) {
    const next = [...tabs.value]
    const from = next.findIndex(site => site.id === id)
    const to = next.findIndex(site => site.id === targetId)
    next.splice(to, 0, ...next.splice(from, 1))
    tabs.value = next
  }

  await logseq.Workspace.registerSidebar('vertical', () => {
    const query = filter.value.trim().toLowerCase()
    const items = tabs.value.filter(site => site.label.toLowerCase().includes(query))
    const active = tabs.value.find(site => site.id === selected.value)
    return ui.sidebar({
      search: ui.searchField({
        placeholder: 'Search tabs', value: filter,
        onChange: ({ value }) => { filter.value = value },
        onSubmit: () => { if (items.length) select(items[0].id) },
      }),
      shortcuts: ui.shortcutDock({ items: shortcuts, onSelect: select }),
      content: ui.column([
        ui.tabList({
          heading: `Tabs · ${items.length}`, items, selected: selected.value,
          emptyLabel: query ? 'No matching tabs' : 'Choose a site above',
          onSelect: select, onClose: close, onReorder: query ? undefined : reorder,
        }),
        ...(active && !query ? [ui.link({ label: 'Open ' + active.label + ' ↗', url: active.url })] : []),
      ]),
    })
  })
})
