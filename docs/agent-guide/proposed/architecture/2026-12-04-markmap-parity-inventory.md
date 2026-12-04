# mark-map port parity inventory

Source: original plugin `logseq-mark-map` (~/repos/markmap-ref, latest master).
Mandate: all ported plugins must match the original in features AND UI ("功能要跟原插件匹配", applies to every top-N port). This file is the acceptance checklist for the mark-map port; each item gets checked off with device verification evidence.

## Entry points

- [ ] Command palette: `Open Markmap` (configurable keybinding, default from settings `keyBindings.openMarkmap`)
- [ ] Command palette: `Open Full Markmap` (keybinding `keyBindings.openMarkmapFull`)
- [ ] Slash command `/Markmap` → block mode on current block
- [ ] Block context menu item `Markmap` → block mode
- [ ] Pagebar toolbar button (tournament icon, mirrored) → toggles open
- [x] Two modes: editing a block when opening roots the map at its subtree; otherwise whole page
- [ ] Trigger logic: if invoked while editing or with a selection, opens block mode rooted at current block; otherwise full page

## Rendering

- [x] Horizontal tree layout (d3-flextree with measured node sizes), bezier connectors (d3 linkHorizontal) — VERIFIED on device: curved beziers render through native vector paint; node sizes still estimated, real measurement lands with the frame-event integration
- [ ] Branch colors cycle per top-level child (markmap color hashing), `colorFreezeLevel` setting controls at which depth color freezes
- [~] Node content: markup STRIPPED to plain text (parseBlockContent ported one-to-one: admonition emoji prefixes, logbook removal, renderer/cloze transforms, property-line filtering, reference collapsing). Rich inline rendering (bold/italic/links as styled spans) is a deviation: portable nodes are plain text today; the block-embed vocabulary is the long-term answer
- [x] Logseq syntax stripping/parsing in block content — ported with exact regex semantics; async block-ref content resolution (fetching referenced block text) not yet ported
- [x] `syncCollapsedState`: Logseq collapsed blocks start collapsed in the map (initial state; the setting toggle itself not yet exposed)
- [ ] `nodeAnchorEnabled` + `nodeAnchorIcon` (default 🟢): clicking anchor navigates back to the block in the main UI
- [ ] Image rendering in nodes, gated by `enableRenderImage` with `minRenderImageSize`/`maxRenderImageSize`
- [ ] `replaceLatexMathExpressionEnabled`: latex rendering in nodes
- [ ] Multi-line blocks get prefix handling (addPrefixToMultipleLinesBlock)

## Interaction / navigation keys

- [~] Pan/zoom: host-native drag-pan on canvas + viewport transform landed (dc08e2764c); wheel zoom NOT yet host-side; autofit is approximate because the plugin cannot know the canvas pixel size (fit targets a 720x480 estimate); `autofitEnabled` setting not yet wired. Popup is near-fullscreen (0.92×0.9 viewport fraction) like the original's overlay — user-drag resizing not available in the native popover
- [x] Click node circle toggles collapse/expand of children — circle button at node right edge (open/filled), layout recomputes
- [~] zoom/fit/depth/help controls implemented — docked in rows/panels rather than the original floating positions (overlay positioning gap)

### Audited keymap parity (reference `src/stores/markmap.ts` + `src/components/Help.vue`, master ffdcfc58)

Important correction to the earlier inventory: numeric depth keys are original behavior. `0` and `1`-`5` perform hide-all then expand-to-level, and `9` expands all; they are not portable additions.

| Key | Exact original semantics | Port verdict |
| --- | --- | --- |
| `space` | `mm.fit()` | [~] implemented, approximate viewport size |
| `shift+space` | fit and align left when wide / top when tall | [~] implemented with the same aspect rule, approximate viewport size |
| `shift+g` | fit and align right when wide / bottom when tall | [~] implemented with the same aspect rule, approximate viewport size |
| `0` | set level 0 and fold the displayed root | [x] fixed; previously incorrectly reused for fit |
| `1`-`5` | hide all, then expand exactly to that level | [x] parity; keys collapse nodes at or beyond the level |
| `9` | show the whole displayed tree and set level to total | [x] parity |
| `=` / `-` | rescale by `1.25` / `0.8` | [x] parity |
| `h` | decrement the explicit expansion level (clamped at 0), hide all, expand to it | [x] fixed; no longer inferred from the visible frontier, so manual toggles do not resync it |
| `l` | increment the explicit expansion level (clamped at total), hide all, expand to it | [x] fixed; same explicit-level semantics |
| `j` | unfold the first folded node in pre-order traversal | [x] parity |
| `k` | fold the first expanded node found by reverse-child post-order traversal | [x] parity |
| arrows / `shift+hjkl` | pan viewport by 100 px in the corresponding direction | [x] fixed from 80 px to 100 px |
| `.` | focus in: re-root the displayed markmap at the FIRST child of the current displayed root, remember the parent and sibling pointer, expand that child subtree, decrement total/current level | [x] fixed; the port now re-roots instead of dimming or moving a focus selection |
| `b` | focus out: restore the most recent parent as displayed root, restore its sibling pointer, expand it, increment total/current level | [x] fixed |
| `,` | reset to the original tree root, clear the focus stack, expand it, restore original total/current level | [x] fixed; `.` and `,` had been inverted relative to the reference |
| `n` / `p` | only meaningful after focus-in: display next/previous sibling under the innermost remembered parent; does NOT expand or otherwise mutate folds | [x] fixed; no effect before focus-in, matching the reference |
| `` ` `` | click the random-theme control | [x] fixed; previously incorrectly reloaded the graph |
| `mod+b` | click the reset-theme control: leave manual theme mode and follow the Logseq theme | [x] implemented through host theme projection/events; `auto` is persisted because portable settings cannot delete a written key |
| `esc` / `q` | close the mindmap | [x] `q` closes explicitly; Escape still depends on host popover dismissal because key delivery is asynchronous |
| `mod+[` / `mod+]` | invoke external commands `logseq.go/backward` / `logseq.go/forward` | [x] implemented through new portable `logseq.App.navigateBack/Forward` host requests |
| `?` (`shift+/`) | toggle the help modal; the broad key handler is gated while open, but the separately registered `.` / `,` focus keys and history keys still fire | [~] implemented as a popup-wide keybinding panel, not a floating modal scrim (surface vocabulary gap); key gating matches, including that reference quirk |
| `r` | registered in the broad hotkeys string but has NO switch case, so it is a dead no-op in the reference | [x] parity restored by removing the port's extra reload binding |
| `shift+1` / `shift+2` / `shift+3` | switch page / namespace / linked-reference views | [ ] still missing; view modes are outside the current portable data model |

Focus implementation note: reference focus is unambiguously RE-ROOTING, not dimming. `focusIn` calls `mm.setData(root.children[pointer])`; `focusOut`, sibling movement and reset call `mm.setData` with their respective root nodes. The former dimming implementation was removed. Host keyed-canvas re-root corruption (missing new root, stale duplicate labels, close/reopen ghost superposition) is fixed host-side by resolving lensed canvas-child content through stable keys rather than captured child indices; quickjs regression probe is red before/green after, with device re-verification still pending.

- [ ] `shift+1`/`shift+2`/`shift+3` page/namespace/reference quick-filter buttons

## Themes

- [~] 16 themes with exact tailwind values implemented, dots + random down the left edge — deviation: no hover-reveal (needs hover events)
- [x] Text color auto-derived per background (themeList mapping)
- [x] manual pick persists via Settings API (markmapTheme); `auto` follows host theme and `mod+b` resets to it
- [ ] `enableBlurBackground` backdrop blur

## Pen overlay (ctrl+p)

- [~] drauu-style freehand drawing layer above the map: modes draw/line/rectangle/ellipse/arrow implemented (keys d/f/r/t/a); stylus (pressure input) and eraseLine not portable yet. Stroke accumulation fixed host-side 2026-12-04: keyed canvas child reconciliation keeps the canvas element (and its pointer capture) mounted across mid-gesture tree pushes — needs device re-verification
- [~] Colors mod+1-8 (black/red/orange/yellow/green/blue/purple/brown) implemented; brush size `alt+=`/`alt+-` not yet
- [ ] Line styles ctrl+alt+1/2/3 solid/dashed/dotted (dash support is a paint-op vocabulary gap)
- [ ] Background layer white/black toggle keys mod+9/mod+0
- [~] Undo/redo ctrl+z/ctrl+shift+z + clear `c` implemented; undo was a no-op on device because strokes never committed (same root cause as accumulation) — needs device re-verification
- [~] Pen toolbar UI: compact control-row form (colors join the row while pen is active) rather than the original's floating toolbar

## Reactivity / lifecycle

- [ ] Re-render on route change, graph change, settings change, ui-visible change
- [ ] Images open in a lightbox on click

## Device verification status (2026-12-04, host f168f276a6)

VERIFIED on device: tree renders with REAL measured node sizes (measurement
feedback loop converges), curved branch-colored connectors, collapse
toggles hide/show children with layout recompute, node click navigation,
graph-edit refresh, syntax stripping cases.

HOST BUGS in fix cycle (workflow host-input-fixes): ctrl+p leaks to the
host keymap. RESOLVED 2026-12-04: viewport transforms (504358dc7d),
q-kills-runtime (plugin-side wrong SDK method, probe-verified), pen
stroke accumulation (keyed canvas child reconciliation — mid-gesture
panel remounts killed the pointer capture so strokes never committed),
getCurrentPageBlocksTree flakiness (route_page fallback to
last_route_page, matching current_page), popup sizing (surface descriptor
viewport fractions; markmap requests 0.92×0.9). Follow-up root-cause
pass the same day: sized popups are now point-positioned at their
authoritative fractional frame instead of Cover fullscreen plus
post-mount resizing, canvas ancestor containers propagate flexible
space, first-open no longer starts a graph read inside plugin
activation, and vim keys match the reference expansion semantics. The
follow-up re-root/ghost defect is also host-side and probe-fixed: keyed
canvas children now resolve lensed content by stable key after shrink or
reorder instead of through a stale mount-time index. All pending device
re-verification.

PLUGIN-SIDE FIXED since: settings schema registration (theme selection
crashed without it), focus edge brightness semantics, left-edge theme dot
strip, ctrl+alt+m binding (mod+m is macOS minimize), editing owns the
keyboard over popup capture.

## Porting notes

- markmap-lib Transformer, d3-flextree, d3-shape linkHorizontal are pure JS — reuse as npm packages bundled with vite.
- Drawing lands on the typed paint ops surface (canvas contract); node measurement uses the layout feedback loop (2026-12-04-plugin-canvas-layout-feedback.md).
- Pen overlay reuses the same paint ops surface with pointer input events — requires pointer-event support in the canvas contract (check gap before implementing).
- The help overlay and theme dots are ordinary declarative UI, no new vocabulary needed.
