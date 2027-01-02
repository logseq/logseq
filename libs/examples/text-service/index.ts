import { logseq } from '@logseq/libs/quickjs'

void logseq.ready(async () => {
  await logseq.services.provide('text', 1, {
    async echo({ text }) {
      if (typeof text !== 'string') throw new TypeError('Expected text')
      return { text }
    },
  })
})
