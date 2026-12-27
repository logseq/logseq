import { logseq, ui } from '@logseq/libs/quickjs'

const cards = [
  { question: 'Which planet rotates on its side?', answer: 'Uranus. Its axis tilts by about 98 degrees.' },
  { question: 'Which planet has the shortest day?', answer: 'Jupiter rotates once in about ten hours.' },
]
const ratings = [
  { label: 'Again', variant: 'danger' },
  { label: 'Hard', variant: 'warning' },
  { label: 'Good', variant: 'info' },
  { label: 'Easy', variant: 'success' },
] as const

// The demo keeps a local queue. The linked Flashcards provider owns scheduling.
void logseq.ready(() => {
  const queue = logseq.state(cards)
  const revealed = logseq.state(false)

  return logseq.Workspace.registerSidebar('review', () => {
    const [card, ...rest] = queue.value
    if (!card) return ui.sidebar({
      content: ui.actionCard({
        title: 'Review complete',
        actions: [{ label: 'Start again', onPress: () => { queue.value = cards } }],
      }),
    })
    return ui.sidebar({
      content: ui.actionCard({
        title: card.question,
        body: revealed.value ? card.answer : undefined,
        actions: revealed.value ? ratings.map(rating => ({
          ...rating,
          onPress: () => {
            revealed.value = false
            queue.value = rating.label === 'Again' ? [...rest, card] : rest
          },
        })) : [{ label: 'Reveal answer', onPress: () => { revealed.value = true } }],
      }),
    })
  })
})
