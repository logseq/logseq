import { logseq, ui } from '@logseq/libs/quickjs'

void logseq.ready(async () => {
  const count = logseq.state(0)
  await logseq.UI.pane({ key: 'counter', title: 'Counter' }, () =>
    ui.column([
      ui.text(String(count.value)),
      ui.button({ label: 'Add', onPress: () => { count.value += 1 } }),
    ])
  )
})
