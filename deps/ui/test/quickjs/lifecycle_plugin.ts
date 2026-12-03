import { logseq } from '@logseq/libs'

void logseq.ready(async () => {
  await logseq.Commands.registerEditorCommand(
    { key: 'lifecycle-echo', label: 'Lifecycle echo' },
    async () => {
      return [{ kind: 'insert-text', text: 'echo' }]
    }
  )
})
