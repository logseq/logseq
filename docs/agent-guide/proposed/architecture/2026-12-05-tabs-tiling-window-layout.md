# Tabs and Tiling-Window Layout

## Problem

The main content area today is a single page at a time: no tabs, no
splits. The only multi-document surface is the right sidebar, a fixed-width
column where every open item is compressed to share the column height —
long pages become cramped keyholes, and none of the panes can scroll
independently. Power users live in multiple pages at once (writing in one,
reading references in two more), and the current model forces constant
navigation back-and-forth that destroys working context.

Meanwhile `tiensonqin/mlrex` demonstrates a mature interaction model for
exactly this: a binary split tree, per-column tab strips, and a scrolling
strip mode where panes never shrink below their working size — overflow
scrolls instead of compressing. ADR 0001 in that repo was explicitly
motivated by replacing the Logseq right sidebar.

## Locked decisions (Tienson, 2026-12-05)

1. **⇧click** keeps its current meaning: open in the right strip column —
   not a literal split-right of the current pane.
2. **⌘click** follows browser semantics: open in a new tab in the current
   column — not VSCode's split-to-side.
3. **No preview tabs.** Every tab is a real tab; there is no transient
   italic tier.
4. **Strip panes are content-sized.** A pane in a strip column takes its
   natural content height, capped at 80% of the viewport height; content
   beyond that scrolls inside the pane. Panes do not uniformly fill the
   column.
5. **Panes host plugins, including floating panes.** Native desktop adds
   two first-class pane kinds — web browser and terminal — each openable
   via keyboard shortcut.
6. **Scrolling must be very smooth; the interface must not become
   bloated.** This is a hard acceptance requirement, not a polish item.
7. **The left sidebar stays as-is.** It remains a dock, outside the tiling
   tree.

## Proposal

### Layout model

One binary split tree owns all geometry in the main content area:

```
node = Leaf of pane_group | Split of direction * ratio * node * node
```

- A **leaf** is a pane group: an ordered list of tabs plus one active tab.
  A leaf with a single tab renders without visible tab-strip chrome when
  the group has never been split (see "interface must not become bloated").
- A **column projection** derives columns from the tree: vertical splits
  stack within a column, horizontal splits start a new column — the mlrex
  model.
- Each column carries a **layout mode**: `Tile` (panes share column height,
  the classic tiling behavior) or `Strip` (panes are content-sized and the
  column scrolls vertically as a strip when their combined height
  overflows).
- The **rightmost column defaults to Strip mode** — this is the right
  sidebar replacement. "Open in sidebar" becomes "open in the right strip
  column" and the visual result is close to today's sidebar: a right-edge
  column of stacked cards. The differences are all improvements: panes are
  content-sized instead of compressed, each pane scrolls independently,
  and the column itself scrolls as a strip when panes overflow.
- A **floating layer** sits orthogonal to the tree: floating panes carry
  their own geometry (position, size, z-order) and host any payload,
  including plugins.

### Strip pane sizing

Pane height in a strip column = min(natural content height, 80% of
viewport height). Content longer than that scrolls inside the pane. Strip
rows are therefore variable-height, so viewport snapping uses
extent-based stops (cumulative row heights) — a modest generalization of
mlrex's uniform-row model. Collapsed panes (header-only) remain the cheap
way to park a pane in the strip without consuming height.

### Tabs

- Every leaf is a tab list. New tabs append; activation is per-leaf.
- Tab strip affordances follow ADR 0008 in the lui repo (proposed): the
  strip is a first-class element with overflow shrink+fade, drag-reorder
  with FLIP animation, middle-click close, and a `+` button.
- No preview/transient tab tier: every tab is real.
- Tabs convert to splits and back: dragging a tab to a leaf edge splits
  the leaf with that tab; dragging it onto another tab strip merges it
  back. This convertibility is what makes the gesture map forgiving —
  the user can never choose wrong.

### Gestures

One dispatcher, `open_target`, used by every open surface (page links,
cmdk, context menu, favorites, recents, backlinks, search results):

| input | target |
| --- | --- |
| click | Replace — navigate the current tab (unchanged from today) |
| ⇧click | Strip — open in the right strip column (today's "open in sidebar") |
| ⌘click | Tab — new tab in the current column (browser semantics) |
| ⌘⇧click | Split — open split to the right of the current pane |
| middle-click | same as ⌘click |

Block-level gestures mirror page gestures: the same modifier set applies
to block refs and block bullets, opening the block as a focused pane.

### Pane payloads

```
payload =
  | Page of page_uuid | Block of block_uuid
  | Plugin of plugin_id * plugin_state
  | Browser of url * nav_state        (* native desktop only *)
  | Terminal of session_id            (* native desktop only *)
```

- **Plugin panes** reuse the webview-island infrastructure: one island
  instance per pane, identity `(pane_id, plugin_id)`. Floating panes host
  plugins identically — the floating layer is payload-agnostic. Island
  teardown on pane close releases bridge subscriptions; strip scrolling
  must not teardown live islands (virtualization exception).
- **Browser pane (native)**: generalizes the existing WKWebView media
  islands into full browser chrome (URL field, back/forward, reload).
  Native-only: web/Electron cannot embed a real browser.
- **Terminal pane (native)**: lifts the mlrex terminal stack wholesale —
  `mlterm` (screen model via libghostty-vt), `mlpty` (pty), and the
  session server/client for reattachable sessions. Terminal panes survive
  app restarts by reconnecting to the session server.
- **Shortcuts (native desktop)**: ⌘⇧B browser in strip, ⌘⇧T terminal in
  strip, ⌘⌥B / ⌘⌥T as tab in current column; user-remappable.

### Per-pane scrolling

Every pane owns its scroll independently — this is the headline behavior
change. Content scroll positions persist per pane in the session document
and restore asynchronously after content loads (the mlrex scrollback
approach). Strip columns add a second scroll axis (the strip itself);
scroll ownership follows the pointer: wheel over a pane scrolls the pane
until it exhausts, then the strip — matching macOS nested-scroll
conventions.

### Scrolling smoothness and interface leanness (hard requirement)

- All viewport motion (strip snapping, focus-follow, split open/close,
  drag reorder) runs on springs per lui ADR 0008's `~motion` — no
  instantaneous jumps, no layout thrash.
- 60fps during scroll and split animation: no per-frame datom or signal
  fan-out; strip viewport offset is a single transform, not relayout of
  every pane.
- Visual chrome stays minimal: single-tab unsplit leaves show no tab
  strip; strip panes show a compact header (title + close/collapse);
  focus indication is a single accent line, not a border box.

### The `current_page` singleton refactor

The editing pipeline assumes one active page: `subs_state.current_page`,
selection state, the splice/invalidation layer. Multi-pane means multiple
live outliner instances. The refactor projects editing state per pane:
focus determines the active pane; all editing/selection/keyboard input
routes to the focused pane's projection. Pages shared across panes are
the same underlying entity — edits in one pane appear in the other via
the normal invalidation path. This is the largest single work item and
gates per-pane editing (P1).

### Session persistence

Per-graph, per-window layout document (versioned, local-only, never
synced):

```
{ version, tree, ratios, tab lists + payloads, column modes,
  strip viewport offsets, floating pane geometry, focused pane,
  per-pane content scroll positions }
```

- Deleted pages drop their pane gracefully on restore; the rest of the
  layout survives.
- Terminal panes reattach via session id; browser panes restore their
  URL; plugin panes restore by id + opaque plugin blob.
- Content scroll positions re-anchor after content loads.
- Migration: `ls-right-sidebar-state` imports once as strip-column panes.

## Implementation plan

Single PR on one branch, lands in phases of working software:

- **P0 — layout engine + read-only multi-pane + strip replacement**
  1. Pure layout model module (split tree, column projection, tab lists,
     strip sizing) with unit tests — no UI yet.
  2. Layout rendering in deps/ui: leaves render pages read-only; the
     right sidebar is replaced by the right strip column.
  3. Gesture dispatcher wired into page links, cmdk, context menu,
     favorites/recents/backlinks.
  4. Focus-follow strip scrolling with spring snap.
- **P1 — editing, tabs UX, persistence**
  5. Per-pane editing projection (the `current_page` refactor).
  6. Tab strip interactions: drag-reorder, drag-to-split, drag-to-merge,
     close, middle-click.
  7. Session persistence + migration of existing right-sidebar state.
  8. Plugin payloads in panes.
- **P2 — floating layer + native browser/terminal panes**
  9. Floating panes with drag/resize, hosting any payload.
  10. Native browser pane + shortcut.
  11. Native terminal pane (mlrex term stack) + shortcut.

## Alternatives considered

### Keep secondary documents in the right sidebar

Sharing a single narrow column leaves long documents competing for height. Independent panes let each document retain its own scroll position and usable viewport.

## Acceptance criteria

Layout model:
- [ ] Split tree operations (split, close, move tab, resize ratio,
      convert tab↔split) are total functions with unit-test coverage on
      the pure model.
- [ ] Column projection matches the mlrex semantics: vertical splits
      stack in-column, horizontal splits fork columns.

Right sidebar replacement:
- [ ] ⇧click on any page reference opens it in the right strip column,
      visually a right-edge card stack comparable to today's sidebar.
- [ ] Strip panes are content-sized with the 80% viewport cap; taller
      content scrolls inside the pane.
- [ ] Existing `ls-right-sidebar-state` migrates: previously open sidebar
      items appear as strip panes on first launch.

Tabs and gestures:
- [ ] ⌘click / middle-click opens a new tab in the current column;
      ⌘⇧click splits right; plain click navigates the current tab —
      uniformly across links, cmdk, context menu, favorites, recents,
      backlinks.
- [ ] Dragging a tab to a leaf edge splits; dragging onto a tab strip
      merges; no layout state is ever orphaned by either operation.

Editing:
- [ ] Two panes showing the same page both reflect an edit made in
      either, through the normal invalidation path.
- [ ] Selection, keyboard input, and slash commands route to the focused
      pane only.

Persistence:
- [ ] Quit and relaunch restores the full layout: tree shape, tabs,
      strip offsets, floating geometry, focus, per-pane scroll.
- [ ] Deleting a page that has open panes does not break restore of the
      remaining layout.

Performance and leanness:
- [ ] Strip scrolling, split open/close animation, and tab drag reorder
      hold 60fps on a 1000-block page (measured with the host metrics
      hud or equivalent frame timing).
- [ ] No visible tab chrome on a single-tab unsplit leaf; strip pane
      chrome is a single compact header row.
- [ ] No per-frame signal fan-out: viewport motion is transform-only.

Plugins and native panes:
- [ ] A plugin payload opens in a tiled pane, a strip pane, and a
      floating pane; all three instances are independent and survive
      strip scroll-off without state loss.
- [ ] ⌘⇧T opens a terminal in the strip on native desktop; the shell
      session survives quit/relaunch via reattach.
- [ ] ⌘⇧B opens a browser pane in the strip on native desktop; the URL
      restores after relaunch.

## Risks

- **The `current_page` refactor fans out wide.** Selection, undo,
  keyboard routing, and the splice pipeline all touch it. Mitigation:
  land read-only multi-pane first (P0) so the layout system is usable
  even before per-pane editing completes.
- **Variable-height strip snapping** is a generalization beyond mlrex's
  uniform rows; nearest-edge focus-follow logic must handle rows that
  resize as content loads. Mitigation: measure row extents lazily and
  animate corrections rather than jumping.
- **Nested scroll ownership** (pane vs strip) can feel wrong if the
  handoff is eager. Mitigation: adopt macOS nested-scroll semantics —
  innermost scrollable under the pointer owns the gesture until
  exhausted.
- **Terminal/browser are native-only**, creating a capability gap web
  users will notice. Accepted: Tienson scoped them to native desktop
  explicitly.
- **Interface bloat** is the stated anti-goal; every piece of chrome in
  this design must justify itself. The single-tab no-chrome rule and
  compact strip headers are the guardrails.

## References

- `tiensonqin/mlrex` — `src/terminal_app.ml` (split tree, column
  projection, strip motion) and `docs/adr/0001-scrolling-layout.md`
  (scrolling layout, column-scroll section)
- lui `docs/adr/0008-motion-tabs-and-panels.md` (proposed) — springs,
  structural split animation, first-class tab strip, FLIP
- niri / PaperWM — scrolling tiling lineage
- Research reports: `tabs-tiling-layout-research.md`,
  `tabs-tiling-interactions.md` (session artifacts, 2026-12-05)
