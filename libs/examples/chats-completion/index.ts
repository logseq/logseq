import { logseq, ui } from '@logseq/libs/quickjs'

void logseq.ready(() =>
  logseq.UI.paneFactory({ key: 'prompt', title: 'Ask Chats' }, instance => {
    const prompt = logseq.state('')
    const reply = logseq.state('')
    const busy = logseq.state(false)
    let closed = false
    instance.onClose(() => { closed = true })

    async function submit() {
      const text = prompt.value.trim()
      if (!text || busy.value) return
      busy.value = true
      reply.value = ''
      try {
        const llm = await logseq.services.resolve('chats', 'llm', 1)
        const result = await llm.call('complete', { prompt: text })
        if (!result || typeof result !== 'object' || !('text' in result) || typeof result.text !== 'string')
          throw new Error('Invalid completion')
        if (!closed) reply.value = result.text
      } catch (error) {
        if (!closed) reply.value = String(error)
      } finally {
        if (!closed) busy.value = false
      }
    }

    return () => ui.column({ gap: 8, padding: 12 }, [
      ui.text('Prompt for the first connected Chats model'),
      ui.input({ value: prompt.value, onChange: ({ value }) => { prompt.value = value } }),
      ui.button({ label: busy.value ? 'Waiting for Chats…' : 'Send to Chats', onPress: submit }),
      ui.text(reply.value),
    ])
  })
)
