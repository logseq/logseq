import { logseq, ui } from '@logseq/libs/quickjs'

const notes = [
  { id: 'p1', icon: 'file', label: 'Field notes', body: 'A notebook for the spring migration.' },
  { id: 'b1', icon: 'box', label: 'First sighting', body: 'A pair of swallows returned to the barn on April 2.' },
  { id: 'p2', icon: 'file', label: 'Reading list', body: 'Bird migration, navigation and memory.' },
  { id: 'b2', icon: 'box', label: 'Open question', body: 'How do swallows find the same barn every spring?' },
]

void logseq.ready(() => {
  const query = logseq.state('')
  const selected = logseq.state(notes[0].id)
  const select = (id: string) => { selected.value = id }

  return logseq.Workspace.registerSidebar('notes', () => {
    const term = query.value.trim().toLowerCase()
    const items = notes.filter(n => (n.label + ' ' + n.body).toLowerCase().includes(term))
    const note = items.find(n => n.id === selected.value) ?? items[0]
    return ui.sidebar({
      search: ui.searchField({
        value: query, placeholder: 'Search pages and blocks',
        onChange: ({ value }) => { query.value = value },
        onSubmit: () => { if (items.length) select(items[0].id) },
      }),
      content: ui.column([
        ui.tabList({
          heading: 'Notes', items, selected: note?.id, onSelect: select,
          emptyLabel: 'No matching notes',
        }),
        ...(note ? [ui.actionCard({ title: note.label, body: note.body })] : []),
      ]),
    })
  })
})
