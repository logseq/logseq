import { logseq, ui } from '@logseq/libs'

void logseq.ready(async () => {
  await logseq.useSettingsSchema([
    { key: 'enabled', type: 'boolean', title: 'Enabled', default: true },
    { key: 'label', type: 'string', title: 'Label', default: 'def' },
  ])
  await logseq.App.registerToolbarItem(
    { key: 'probe-toolbar', label: 'Probe toolbar', icon: 'calendar' },
    () => []
  )
  await logseq.App.registerShortcut(
    { key: 'probe-shortcut', label: 'Probe shortcut', binding: 'mod+shift+k' },
    () => []
  )
  const events = logseq.state('none')
  /* a repeating kind must still re-render: append a sequence number so
     consecutive same-kind events never collapse into a no-op write */
  let sequence = 0
  await logseq.App.onSettingsChanged(async () => {
    sequence += 1
    const label = logseq.Settings.get('label')
    const rows = (await logseq.DB.datascriptQuery(
      '[:find (count ?b) :where [?b :block/uuid]]'
    )) as number[][]
    void label
    void rows
    events.value = 'settings' + String(sequence)
  })
  await logseq.App.onThemeModeChanged(() => {
    sequence += 1
    events.value = 'theme' + String(sequence)
  })
  await logseq.App.onGraphChanged(() => {
    sequence += 1
    events.value = 'graph' + String(sequence)
  })
  const count = logseq.state(0)
  const text = logseq.state('')
  await logseq.UI.panel({ key: 'main', title: 'UI probe' }, async () => {
    const settings = await logseq.Settings.all()
    return ui.column({ gap: 8 }, [
      ui.text(
        `count:${count.value} text:${text.value} enabled:${String(settings.enabled)} label:${String(settings.label)} event:${events.value}`
      ),
      ui.button({
        label: 'increment',
        onPress: () => {
          count.value += 1
        },
      }),
      ui.input({
        value: text,
        placeholder: 'type here',
        onChange: (args) => {
          text.value = String((args as { value?: unknown }).value ?? '')
        },
      }),
      ui.checkbox({
        label: 'flag',
        checked: count.value % 2 === 1,
        onToggle: async () => {
          count.value += 10
          const current = await logseq.Settings.all()
          await logseq.Settings.set('enabled', current.enabled !== true)
          await logseq.Settings.set('label', 'set')
        },
      }),
      ui.grid({ columns: 7, gap: 2 }, [
        ui.text({ content: 'Mo', size: 10 }),
        ui.text({ content: 'Tu', size: 10 }),
        ui.text({ content: 'We', size: 10 }),
        ui.text({ content: 'Th', size: 10 }),
        ui.text({ content: 'Fr', size: 10 }),
        ui.text({ content: 'Sa', size: 10 }),
        ui.text({ content: 'Su', size: 10 }),
      ]),
      ui.button({
        label: 'navigate',
        icon: 'calendar',
        variant: 'ghost',
        children: [ui.text({ content: 'nav', align: 'center' })],
        onPress: async () => {
          await logseq.App.navigate({ kind: 'journal', date: '2026-12-03' })
          await logseq.App.openInSidebar({ kind: 'page', title: 'contents' })
          const info = await logseq.App.getHostInfo()
          const graph = info.graph as { name?: unknown } | null
          text.value = 'g:' + String(graph && graph.name)
        },
      }),
      ui.canvas({ panEnabled: false, onMeasure: () => {} }, [
        ui.positioned({
          key: 'measured',
          x: 0,
          y: 0,
          measure: true,
          child: ui.text('measure me'),
        }),
      ]),
    ])
  })
  await logseq.Editor.setBulletThreading({ enabled: true, width: 2, color: '#ff8800' })
})
