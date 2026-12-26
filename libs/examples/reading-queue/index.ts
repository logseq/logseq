import { logseq, ui } from '@logseq/libs/quickjs'

void logseq.ready(async () => {
  const titles = new Map<number, string>()
  let ids: readonly number[] = []
  const items = logseq.state<string[]>([])
  await logseq.DB.watchQuery<[number, string]>({
    query: '[:find ?id ?title :where [?tag :block/name "reading"] [?id :block/refs ?tag] [?id :block/title ?title]]',
    limit: 12,
  }, ({ reset, rows, removed, order }) => {
    if (reset) titles.clear()
    for (const id of removed) titles.delete(id)
    for (const [id, title] of rows) titles.set(id, title)
    if (order) ids = order
    items.value = ids.map(id => titles.get(id)!)
  })
  await logseq.Workspace.addSidebarWidget('reading', () => ui.column({ padding: 8, gap: 4 }, [
    ui.text('Reading · ' + items.value.length),
    ...items.value.map(title => ui.text(title)),
  ]))
  await logseq.Flashcards.addReviewWidget('review-reading', () => ui.text('Reading · ' + items.value.length))
})
