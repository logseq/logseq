import { logseq, ui } from '@logseq/libs'

void logseq.ready(async () => {
  await logseq.Workspace.registerLayout('focus', {
    tabs({ active, count }) {
      return { first: active, count: 1, limit: 133, showMore: count > 1, showNew: true }
    },
    arrange({ shares }) { return shares.map((_, i) => [405 * i, 400]) },
    canvas() { return 'panes' },
  })
  await logseq.useSettingsSchema([
    { key: 'enabled', type: 'boolean', title: 'Enabled', default: true },
    { key: 'label', type: 'string', title: 'Label', default: 'def' },
  ])
  const latePopup = logseq.state('first')
  await logseq.App.registerToolbarItem(
    { key: 'probe-toolbar', label: 'Probe toolbar', icon: 'calendar' },
    () => {
      /* first-open regression shape: even when the chrome handler itself
         returns void, the data-read continuation it fires must remain
         inside the invocation drain and be able to push the final tree */
      const open = async (): Promise<void> => {
        await logseq.Editor.getCurrentPageBlocksTree()
        text.value = 'opened'
      }
      void open()
      /* Surface export is intentionally fire-and-forget here, matching
         mark-map's menu action: the host operation must complete without
         requiring the plugin to keep its event invocation open. */
      void logseq.UI.exportSurfacePng('main', 'probe.png')
      void logseq.UI.exportSurfaceSvg('main', 'probe.svg')
    }
  )
  for (let i = 2; i <= 8; i++) {
    await logseq.App.registerToolbarItem(
      { key: 'tool-' + i, label: 'Tool ' + i, icon: 'star' },
      () => {}
    )
  }
  await logseq.App.registerShortcut(
    { key: 'probe-shortcut', label: 'Probe shortcut', binding: 'ctrl+alt+a' },
    () => {
      text.value = 'shortcut'
      latePopup.value = 'second'
    }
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
  await logseq.App.onLinkHover(async (payload) => {
    sequence += 1
    const prefix = 'hover:' + String(payload.phase ?? '') + ':' + String(payload.url ?? '')
    if (payload.phase !== 'enter') {
      events.value = prefix
      return
    }
    try {
      const response = await logseq.Network.fetch({ url: String(payload.url ?? ''), method: 'GET' })
      events.value = prefix + ':status:' + String(response.status) + ':' + response.headers['content-type']
    } catch (error) {
      events.value = prefix + ':error:' + String((error as { message?: unknown }).message ?? error)
    }
  })
  await logseq.Editor.onMacroRenderer(async (payload) => {
    const slot = String(payload.slot ?? '')
    const args = Array.isArray(payload.arguments) ? payload.arguments.map(String) : []
    if (!slot || !args[0]?.startsWith(':linkpreview')) return
    await logseq.UI.setTree(slot, ui.row({ width: 400, height: 80 }, [
      ui.image({
        url: 'https://example.com/cover.png',
        alt: 'cover',
        width: 16,
        height: 16,
        minWidth: undefined,
      }),
      ui.text('macro:' + String(args[1] ?? '')),
    ]) as never)
  })
  const count = logseq.state(0)
  const text = logseq.state('')
  /* pen overlay regression: mirror the mark-map stroke model — committed
     strokes in reactive state, the in-progress stroke in a plain variable
     appended at render time. Pointer events arrive as host invocations;
     every commit must ACCUMULATE in the tree the host receives. */
  interface ProbeStroke {
    points: Array<[number, number]>
  }
  const penStrokes = logseq.state<ProbeStroke[]>([])
  let penCurrent: ProbeStroke | null = null
  const penUndo: ProbeStroke[] = []
  function penPointer(args: unknown): void {
    const event = args as { type?: string; x?: number; y?: number } | null
    if (!event || typeof event.x !== 'number' || typeof event.y !== 'number') return
    if (event.type === 'down') {
      penCurrent = { points: [[event.x, event.y]] }
    } else if (event.type === 'move' && penCurrent) {
      penCurrent.points.push([event.x, event.y])
      /* the mark-map flush throttle copies the committed list so the
         reactive write re-renders while drawing */
      penStrokes.value = [...penStrokes.value]
    } else if ((event.type === 'up' || event.type === 'cancel') && penCurrent) {
      penCurrent.points.push([event.x, event.y])
      penStrokes.value = [...penStrokes.value, penCurrent]
      penCurrent = null
    }
  }
  function penCanvas() {
    const children: unknown[] = [
      ui.positioned({ key: 'anchor', x: 0, y: 0, child: ui.text('pen') }),
    ]
    const strokesNow = penStrokes.value
    const allStrokes = penCurrent ? [...strokesNow, penCurrent] : strokesNow
    for (let index = 0; index < allStrokes.length; index++) {
      const stroke = allStrokes[index]
      if (stroke.points.length < 2) continue
      const [x0, y0] = stroke.points[0]
      children.push(
        ui.path({
          key: `pen-${index}-${stroke.points.length}`,
          x: x0,
          y: y0,
          commands: stroke.points.map(([px, py], pi) => ({
            type: pi === 0 ? 'move' : 'line',
            x: px - x0,
            y: py - y0,
          })),
          stroke: '#ff0000',
          strokeWidth: 2,
        })
      )
    }
    return ui.canvas({ panEnabled: false, onPointer: penPointer }, children)
  }
  void logseq.UI.onKey((event) => {
    /* q-close regression: the original device failure was a runtime kill
       with Unsupported. The close request is a surface mutation issued
       from inside an event callback — it must be servicable and the
       runtime must survive. */
    if (event.key === 'q' && !event.ctrl && !event.meta && !event.alt) {
      void logseq.UI.setPopupVisible('main', false)
      return
    }
    if ((event.ctrl || event.meta) && event.key === 'z' && !event.shift) {
      const strokes = [...penStrokes.value]
      const popped = strokes.pop()
      if (popped) {
        penUndo.push(popped)
        penStrokes.value = strokes
      }
    }
  })

  await logseq.UI.popup({ key: 'main', title: 'UI probe' }, async () => {
    const settings = await logseq.Settings.all()
    return ui.column({ gap: 8 }, [
      ui.text(
        `count:${count.value} text:${text.value} enabled:${String(settings.enabled)} label:${String(settings.label)} event:${events.value}`
      ),
      ui.button({
        label: 'increment', actionKey: 'increment',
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
      ui.grid({ columns: 7, gap: 2, cross: 'stretch', minWidth: 0, minHeight: 0, grow: 1 }, [
        ui.text({ content: 'Mo', size: 10, whiteSpace: 'nowrap', ellipsis: true }),
        ui.text({ content: 'Tu', size: 10, strikethrough: true, maxLines: 1 }),
        ui.text({ content: 'We', size: 10, whiteSpace: 'pre-wrap' }),
        ui.text({ content: 'Th', size: 10 }),
        ui.text({ content: 'Fr', size: 10 }),
        ui.text({ content: 'Sa', size: 10 }),
        ui.text({ content: 'Su', size: 10 }),
      ]),
      ui.button({
        label: 'navigate', actionKey: 'navigate',
        icon: 'calendar',
        variant: 'ghost',
        children: [ui.text({ content: 'nav', align: 'center' })],
        onPress: async () => {
          await logseq.App.navigate({ kind: 'journal', date: '2026-12-03' })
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
      penCanvas(),
    ])
  })

  await logseq.Editor.setBulletThreading({ enabled: true, width: 2, color: '#ff8800' })

  /* Slot bookkeeping regression: a view whose shape changes allocates a
     path-keyed callback slot per new path, and the host's callback table is
     bounded. Shrinking from 40 rows to 1 must hand the 39 unused slots back;
     without that the second growth would need 79 live entries instead of 40.
     Row counts stay well under the per-invocation host-call budget. */
  const rows = logseq.state(40)
  await logseq.UI.popup({ key: 'growth', title: 'Growth probe' }, () =>
    ui.column(
      Array.from({ length: rows.value }, (_, index) =>
        ui.button({ label: 'row ' + String(index), onPress: () => {} })
      )
    ) as never
  )
  for (const count of [1, 40]) {
    rows.value = count
    await logseq.Settings.all()
  }

  const layout = logseq.state<'bare' | 'flat' | 'nested'>('bare')
  const flat = () =>
    Array.from({ length: 256 }, (_, index) =>
      ui.button({ label: 'flat ' + String(index), onPress: () => {} })
    )
  const nested = () =>
    Array.from({ length: 256 }, (_, index) =>
      ui.button({ label: 'nested ' + String(index), onPress: () => {} })
    )
  await logseq.UI.popup({ key: 'churn', title: 'Churn probe' }, () => {
    const body =
      layout.value === 'flat'
        ? flat()
        : layout.value === 'nested'
          ? [ui.column(nested())]
          : []
    return ui.column([
      ui.button({
        label: 'switch layout', actionKey: 'switch layout',
        onPress: () => {
          layout.value =
            layout.value === 'bare'
              ? 'flat'
              : layout.value === 'flat'
                ? 'nested'
                : 'bare'
        },
      }),
      ...body,
    ]) as never
  })

  await logseq.UI.registerLayout('pair', {
    widths: ({ width, count }) => Array(count).fill(width >= 400 ? width / 2 : width),
    layout({ width, sizes }) {
      const [a, b] = sizes
      const side = width >= 400
      return {
        height: side ? Math.max(a.height, b.height) : a.height + b.height,
        frames: [{ x: 0, y: 0, ...a }, { x: side ? a.width : 0, y: side ? 0 : a.height, ...b }],
      }
    },
  })
  await logseq.UI.pane({ key: 'study', title: 'Study' }, () =>
    ui.column({ layout: 'pair' }, [
      ui.column({ height: 37 }, [ui.text(text.value)]),
      ui.column({ height: 42 }, [ui.text('Notes')]),
    ]))
  await logseq.UI.popup(
    { key: 'late-popup', title: 'Late popup', width: 0.5, height: 0.5, chrome: 'frameless' },
    () => logseq.ui.text(latePopup.value)
  )
  const reviews = logseq.state(0)
  await logseq.Workspace.registerSidebar('reading', () =>
    ui.column({ gap: 8, padding: 12 }, [
      ui.text(`Reviews: ${reviews.value}`),
      ui.button({ label: 'Review', onPress: () => { reviews.value++ } }),
      ui.text(text.value),
    ])
  )

  const menuState = logseq.state('idle')
  await logseq.UI.popup({ key: 'context-menu', title: 'Context menu probe' }, () =>
    ui.column({
      gap: 4,
      onPress: () => { menuState.value = 'col-pressed' },
      onContextMenu: (event) => {
        menuState.value = `menu:${event.x},${event.y},${event.button},${event.ctrl},${event.shift},${event.meta},${event.alt}`
        void logseq.UI.showContextMenu({
          x: event.x,
          y: event.y,
          items: [
            { id: 'open', label: 'Open', icon: 'external-link', shortcut: 'Enter' },
            { id: 'disabled-item', label: 'Disabled', disabled: true },
            { type: 'separator' },
            { id: 'delete', label: 'Delete', icon: 'trash', tone: 'destructive' },
          ],
          onSelect: (id) => {
            menuState.value = `selected:${id}`
          },
          onDismiss: () => {
            menuState.value = 'dismissed'
          },
        })
      },
    }, [
      ui.row({
        gap: 4,
        onPress: () => { menuState.value = 'row-pressed' },
      }, [ui.text(menuState.value)]),
    ])
  )
})
