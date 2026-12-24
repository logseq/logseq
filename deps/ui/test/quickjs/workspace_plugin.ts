import { logseq } from '@logseq/libs'

// A compact workspace for reviewing notes beside a reference pane.
void logseq.ready(async () => {
  await logseq.Workspace.registerSidebar('compact', {
    header: ['graph'], body: ['recents', 'favorites'],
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
