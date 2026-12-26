import { logseq } from '@logseq/libs/quickjs'

void logseq.ready(async () => {
  await logseq.Workspace.registerLayout('reading', {
    tabs({ active, count }) {
      return { first: active, count: Math.min(1, count), limit: 156, showMore: count > 1, showNew: true }
    },
    arrange({ width, shares }) {
      const room = width - 5 * (shares.length - 1)
      const size = Math.max(320, Math.floor(room / shares.length))
      return shares.map((_, i) => [i * (size + 5), size])
    },
    canvas({ tiled, tool }) {
      return tiled ? 'panes' : tool ? 'tool' : 'single'
    },
  })
})
