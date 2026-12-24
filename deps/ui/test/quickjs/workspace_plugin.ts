import { logseq, ui } from '@logseq/libs'

// A compact workspace for reviewing notes beside a reference pane.
void logseq.ready(async () => {
  const query = logseq.state('')
  const completed = logseq.state(0)
  const pages = ['Contents', 'Card', 'Task']
  await logseq.Workspace.registerSidebar('reading', () => {
    const matches = pages.filter(title => title.toLowerCase().includes(query.value.toLowerCase()))
    return ui.column({ padding: 16, gap: 14 }, [
      ui.text({ content: 'Reading desk', size: 20, weight: 600 }),
      ui.input({
        value: query, placeholder: 'Filter pages',
        onChange: event => { query.value = (event as { value: string }).value },
      }),
      ui.text({ content: `Pinned pages · ${matches.length}`, weight: 600 }),
      ...matches.map(title => ui.button({
        label: title, variant: 'ghost',
        onPress: () => logseq.App.navigate({ kind: 'page', title }),
      })),
      ui.divider(),
      ui.text(`Reviewed today · ${completed.value}`),
      ui.button({
        label: 'Mark reviewed', variant: 'outline',
        onPress: () => { completed.value++ },
      }),
    ])
  })
  await logseq.Workspace.registerLayout('reading', {
    tabs({ active, count }) {
      return { first: active, count: 1, limit: 156, showMore: count > 1, showNew: true }
    },
    arrange({ width, shares }) {
      const gap = 5
      const room = Math.max(320 * shares.length, width - gap * (shares.length - 1))
      const extra = room - 320 * shares.length
      let x = 0
      return shares.map((_, i) => {
        const weight = shares.length === 1 ? 1 : i === 0 ? 0.9 : 0.1 / (shares.length - 1)
        const size = 320 + Math.round(weight * extra)
        const left = x
        x += size + gap
        return [left, size]
      })
    },
    canvas() { return 'panes' },
  })
})
