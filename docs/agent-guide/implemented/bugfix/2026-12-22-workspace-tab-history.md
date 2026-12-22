# Workspace tab history

## Problem

[Opening a reference](https://github.com/logseq/db-test/issues/1649) appends a copy of the source workspace, including its history. [Switching tabs](https://github.com/logseq/db-test/issues/1650) loses screens such as All pages. Back can then take the user into a different tab.

## Decision

This plan supersedes the opening and history rules in [Tabs and tiling](../../proposed/architecture/2026-12-05-tabs-tiling-window-layout.md). Keep the existing per-graph workspace strip and pane layout.

1. Give each tab its own navigation timeline. The main pane owns the current destination and its Back and Forward stacks. Other panes keep independent stacks. Switching or restoring a tab displays its current destination without recording a visit.
2. Open a reference in a fresh single pane beside its opener, after earlier links from that opener. Remember the opener so closing the new tab returns there while it exists. Keep the usual neighbor selection for unrelated tabs.
3. Append a tab created with Cmd+T, Ctrl+T or the plus button. Keep the visible layout and clear every pane's history.
4. Capture document and application routes in the same saved layout. Derive titles and route restoration from the destination. Keep dialogs and separate windows outside the timeline.
5. Route toolbar, keyboard and mouse navigation through the same pane history. Stop at either end. Visiting a new destination after Back clears Forward only in that pane.

### Implementation plan

- In the layout model, separate opening a reference from copying a layout. Persist the opener by workspace ID, so dragging a tab keeps the relationship intact. Older layouts have no opener.
- Store application screens as named destinations. Store file paths and plugin identifiers decoded. Encode them once when building a route. Derive each tab title from its destination.
- On startup, resolve explicit deep links first. Use a saved destination for a default launch. Reopening a graph from the picker also resumes its saved tab, including Forward history. Graph readiness can precede the first route commit, so skip the outgoing graph's route during restore.
- Send toolbar actions, shortcuts, mouse navigation and plugin requests through the visible main pane. Record distinct search anchors within a page. Resolving a reference alias or renaming a page replaces its address. Recycling removes the current visit without adding an undo step.
- Keep tab selection and history traversal out of the graph undo stack. Store the workspace ID with recorded navigation so undoing an earlier visit cannot change another tab's destination.

## Alternatives considered

### Keep a second history for application screens

Two stacks cannot determine whether a document or a screen came first without another ordering mechanism. The pane already records visits in order.

## Consequences

### Regression checks

- From the middle of four tabs, open two references from the same source. Check their order and close the second. The source is active again.
- Check that Back and Forward are unavailable on opening a link or creating a tab. Navigate, switch tabs and traverse both histories independently.
- Switch away from All pages, All graphs, Import, a file, Settings, Plugins and Bug report. Check the title and route on return and after restoring the graph.
- Retain document navigation, split layouts, plugin pages, explicit startup links and closing the final tab.

### Scope and trade-offs

- Saving a file destination restores its address only. Unsaved editor text still belongs to the editor.
- Closing an opener must leave its children usable. Manual reordering must preserve tab identities.
