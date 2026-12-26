import { logseq, ui } from '@logseq/libs/quickjs'

void logseq.ready(() =>
  logseq.UI.paneFactory({ key: 'counter', title: 'Counter', agentOpen: true }, () => {
    const count = logseq.state(0)
    return () => ui.column([
      ui.text(String(count.value)),
      ui.button({ label: 'Add', onPress: () => { count.value++ } }),
    ])
  })
)
