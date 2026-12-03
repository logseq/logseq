import { logseq } from '@logseq/libs'

void logseq.ready(async () => {
  await logseq.useSettingsSchema([
    { key: 'enabled', type: 'boolean', title: 'Enabled', default: true },
    { key: 'label', type: 'string', title: 'Label', default: 'def' },
  ])
  await logseq.UI.registerPanel({ key: 'main', title: 'UI probe' })
  let count = 0
  let text = ''
  const render = async (): Promise<void> => {
    const settings = await logseq.Settings.all()
    await logseq.UI.setTree('main', {
      type: 'column',
      gap: 8,
      children: [
        { type: 'text', content: `count:${count} text:${text} enabled:${String(settings.enabled)} label:${String(settings.label)}` },
        {
          type: 'button',
          label: 'increment',
          onPress: async () => {
            count += 1
            await render()
          },
        },
        {
          type: 'text-input',
          value: text,
          placeholder: 'type here',
          onChange: async (args: unknown) => {
            text = String((args as { value?: unknown }).value ?? '')
            await render()
          },
        },
        {
          type: 'checkbox',
          label: 'flag',
          checked: count % 2 === 1,
          onToggle: async () => {
            count += 10
            const settings = await logseq.Settings.all()
            await logseq.Settings.set('enabled', settings.enabled !== true)
            await logseq.Settings.set('label', 'set')
            await render()
          },
        },
      ],
    })
  }
  await render()
})
