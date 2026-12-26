import { logseq, ui, type WorkspaceSnapshot } from '@logseq/libs/quickjs'

void logseq.ready(async () => {
  const workspace = logseq.Workspace
  const current = logseq.state<WorkspaceSnapshot>({ tabs: [] })
  await workspace.onChanged(value => { current.value = value })
  await workspace.addSidebarWidget('tabs', () => {
    const { tabs } = current.value
    const selected = tabs.find(tab => tab.active)
    const focused = selected?.panes.find(pane => pane.focused)
    return ui.column({ gap: 6, padding: 8 }, [
      ui.tabList({
        items: tabs.map((tab, index) => ({
          id: tab.id, label: tab.panes.find(pane => pane.focused)?.title || 'Tab ' + (index + 1),
        })),
        heading: 'Tabs · ' + tabs.length, selected: selected?.id,
        onSelect: workspace.activateTab,
        onClose: tabs.length > 1 ? workspace.closeTab : undefined,
        onReorder: workspace.moveTab,
      }),
      ui.row({ gap: 6 }, [
        ...(selected ? [ui.button({ label: 'New tab', onPress: () => workspace.newTab(selected.id) })] : []),
        ...(focused ? [ui.button({ label: 'Split', onPress: () => workspace.split(focused.id) })] : []),
      ]),
    ])
  })
})
