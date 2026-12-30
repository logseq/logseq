import { logseq } from '@logseq/libs/quickjs'

void logseq.ready(async () => {
  await logseq.Workspace.registerTabBadge('numbers', tab => String(tab.index + 1))
  await logseq.Flashcards.registerAnswerFooter('ratings', ({ split }) => ({
    ratings: ['good', 'again', 'hard', 'easy'],
    showIntervals: !split,
  }))
})
