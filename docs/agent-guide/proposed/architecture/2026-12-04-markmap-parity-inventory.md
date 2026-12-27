# mark-map port parity inventory

Source: original plugin `logseq-mark-map` (~/repos/markmap-ref, latest master).
Mandate: all ported plugins must match the original in features AND UI ("功能要跟原插件匹配", applies to every top-N port). This file is the acceptance checklist for the mark-map port; each item gets checked off with device verification evidence.

## Problem

A working mind-map view can still omit entry points, keyboard commands or export behavior that users rely on in the original plugin.

## Proposal

Track parity by feature and record the device evidence for each completed interaction. Keep partial implementations visible in the checklist.

## Alternatives considered

### Use a single rendering comparison

A screenshot cannot verify block selection, command dispatch, plugin teardown or the lifetime of an export request.

## Acceptance criteria

- Check both page and block entry points against the original plugin.
- Exercise the rendering, interaction and lifecycle cases below on a device. Record remaining differences alongside each case.

## Risks

- Headless export tests can pass while text metrics and viewport cropping still differ on a device.

## Entry points

- [~] Command palette: portable `command-palette` chrome contribution implemented host-side and the plugin registers `Markmap: open mindmap mode`; palette activation now toggles the plugin's unambiguous popup surface like toolbar activation. Original configurable keybinding settings (`keyBindings.openMarkmap`) are still missing
- [ ] Command palette: `Open Full Markmap` (keybinding `keyBindings.openMarkmapFull`)
- [x] Slash command `/Markmap` → opens the map; the existing open path roots at the current editing block when an editing context exists
- [ ] Block context menu item `Markmap` → block mode
- [~] Pagebar toolbar button (tournament icon) → toggles open; horizontal mirroring of the icon is still missing because the typed icon vocabulary has no transform/flip prop (low-priority host gap)
- [x] Two modes: editing a block when opening roots the map at its subtree; otherwise whole page
- [ ] Trigger logic: if invoked while editing or with a selection, opens block mode rooted at current block; otherwise full page

## Rendering

- [x] Horizontal tree layout (d3-flextree with measured node sizes), bezier connectors (d3 linkHorizontal) — VERIFIED on device: curved beziers render through native vector paint; node sizes still estimated, real measurement lands with the frame-event integration
- [ ] Branch colors cycle per top-level child (markmap color hashing), `colorFreezeLevel` setting controls at which depth color freezes
- [~] Node content: markup STRIPPED to plain text (parseBlockContent ported one-to-one: admonition emoji prefixes, logbook removal, renderer/cloze transforms, property-line filtering, reference collapsing). Rich inline rendering (bold/italic/links as styled spans) is a deviation: portable nodes are plain text today; the block-embed vocabulary is the long-term answer
- [x] Logseq syntax stripping/parsing in block content — ported with exact regex semantics; async block-ref content resolution (fetching referenced block text) not yet ported
- [x] `syncCollapsedState`: Logseq collapsed blocks start collapsed in the map (initial state; the setting toggle itself not yet exposed)
- [ ] `nodeAnchorEnabled` + `nodeAnchorIcon` (default 🟢): clicking anchor navigates back to the block in the main UI
- [~] Image rendering in nodes: typed portable `ui.image` vocabulary added (http/https plus validated graph-local `asset:<path>` sources), and mark-map extracts the first png/jpg/jpeg/webp markdown image with 50/100 px min/max sizing. Remaining deviations: only one image per block, no lightbox, no `enableRenderImage`/`minRenderImageSize`/`maxRenderImageSize` settings, and asset resolution currently targets the native graph store
- [~] `replaceLatexMathExpressionEnabled`: typed portable `ui.math` vocabulary added through host KaTeX rendering; mark-map extracts the first `$$...$$`, `$...$`, or equation environment and recognizes display-type math blocks (whose SDK content is bare TeX). Round 12 root-caused fraction vertical compression to the fixed 40px design-system button height around composite node content; composite plugin buttons now size to content host-side. Remaining deviations: one formula per block, no setting gate, and formulas are separate node content rather than inline rich markdown
- [x] Node typography matches the original `300 16px/20px sans-serif` through typed `size`/`weight`/`lineHeight` text props
- [x] Per-node branch-colored underline painted below each node, extending from one pixel before the node to two pixels beyond it
- [ ] Multi-line blocks get prefix handling (addPrefixToMultipleLinesBlock)

## Interaction / navigation keys

- [~] Pan/zoom: host-native drag-pan, viewport transform and typed canvas wheel delivery implemented; wheel hit testing now converts logical pointer coordinates into the host scene's scaled coordinates before dispatch. Mark-map zooms around the pointer with wheel deltas; the wheel sign was corrected so trackpad/mouse scroll-up zooms in. Pinch-specific delivery is not separate (platform pinch reaches wheel/modifier input only where SDL reports it that way); autofit is approximate because the plugin cannot know the canvas pixel size (fit targets a 720x480 estimate); `autofitEnabled` setting not yet wired. Popup is now a full-viewport frameless overlay (`width: 1`, `height: 1`, `chrome: "frameless"`) like the original; user-drag resizing and truly display-sized browser-window behavior remain host-dependent
- [x] Click node circle toggles collapse/expand of children — now a drawn 12px vector circle at the node right edge: radius 6, 1.5px branch-colored stroke, white fill expanded and branch-colored fill collapsed; layout recomputes
- [~] zoom/fit controls implemented as the original vertical bottom-right column (bottom/right inset, 2px gap, plus/minus/fit, no pen button); approximate because device verification is pending. Depth controls remain keys/menu-less; help is a surface replacement rather than a floating modal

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

- [~] Bottom-left list-icon control menu implemented with working Prev Page, Next Page, Page/Namespace/Reference view selection, Pen, Save as PNG, Save as SVG, Help, and Quit entries, plus separators and shortcut chips. Round 12 added the narrow portable `logseq.UI.exportSurfacePng` capability: the host rasterizes the live canvas inside the named surface and uses the normal save-file flow (matching the original's browser download destination semantics rather than writing graph assets). Round 13 root-fixed the device crash: surface lookup now uses the queryable accessibility identifier rather than LUI reload-only keys, and the plugin handles export rejection so a future host failure cannot kill the runtime. Round 14 added `exportSurfaceSvg` from the typed declarative canvas and moved both export implementations outside the QuickJS activation after acceptance, fixing the post-save `Resource_limit` runtime close. Export is the current viewport rather than the original's fit-then-capture full-map resizing behavior. SVG fidelity is approximate for host-shaped text/widgets: paths, positions, colors, font size/weight/family and opacity are vector data, but the SVG viewer performs text shaping/wrapping/fallback rather than the host text engine; KaTeX and native controls are approximations, and `asset:` image references are not embedded. Settings remains omitted because portable plugins have no `showSettingsUI` operation (the original opens Logseq's plugin settings UI); the original "Free" badge is deliberate upstream marketing chrome and is not ported. Shortcut chips are adjacent rather than truly right-aligned because the closed vocabulary has no width/grow control for menu rows
- [ ] `shift+1`/`shift+2`/`shift+3` page/namespace/reference quick-filter buttons

## Themes

- [~] 16 themes with exact tailwind values implemented down the left edge as circular 16px painted swatches in the original 200/700 swatch shades, refresh at top and reset at bottom; hover reveal is implemented through typed `ui.hoverable` pointer enter/leave events. Device hit-area verification is pending because an opacity-0 strip must still receive the first hover
- [x] Text color auto-derived per background (themeList mapping)
- [x] manual pick persists via Settings API (markmapTheme); `auto` follows host theme and `mod+b` resets to it
- [ ] `enableBlurBackground` backdrop blur

## Pen overlay (ctrl+p)

- [~] drauu-style freehand drawing layer above the map: modes stylus/draw/line/rectangle/ellipse/arrow/eraseLine implemented (keys s/d/f/r/t/a/e). `stylus` shares the non-pressure stylus path because the portable pointer event carries no pressure. `eraseLine` follows drauu whole-element semantics approximately: strokes whose polyline segments intersect the eraser movement are removed as one batched undoable gesture. Stroke accumulation fixed host-side 2026-12-04: keyed canvas child reconciliation keeps the canvas element (and its pointer capture) mounted across mid-gesture tree pushes — needs device re-verification
- [x] Exact drauu colors mod+1-8 (`#000000 #ed153d #ed9a26 #ede215 #30bd20 #2656bf #c24aed #bf6b26`) implemented; default brush is yellow size 5; brush size `alt+=`/`alt+-` adjusts in 0.5px steps clamped to the original 1..10 range
- [x] Line styles ctrl+alt+1/2/3 solid/dashed/dotted implemented plugin-side by geometrically segmenting typed paths (`4`/`1 7` pattern lengths); no paint-op dash vocabulary was added
- [x] Background layer white/black toggle keys mod+9/mod+0 implemented as a canvas background override while pen mode uses it
- [~] Undo/redo ctrl+z/ctrl+shift+z + clear `c` implemented; eraser gestures batch their removed elements into one undo/redo action. Undo was a no-op on device before because strokes never committed (same root cause as accumulation) — needs device re-verification
- [~] Pen toolbar UI implemented as a translucent bottom overlay in the original control order: undo/redo/clear, tool picker, eight circular swatches, white/black background, normalized width slider (mapped and quantized to the original 1..10 range in 0.5px steps), solid/dashed/dotted, close. Round 12 enlarged the tool affordances and added blue −/+ width steppers beside the slider. Remaining deviations: host-native slider styling cannot be recolored through the closed vocabulary, and the portable row cannot wrap or stretch explicitly to full width

## Reactivity / lifecycle

- [ ] Re-render on route change, graph change, settings change, ui-visible change
- [ ] Images open in a lightbox on click

## 2026-12-04 parity enhancement pass

Implemented in host + plugin: `ui.image`/`ui.math` closed-vocabulary nodes, canvas `onWheel` callbacks in canvas-world coordinates, portable `command-palette` chrome contributions, mark-map image/math extraction, wheel zoom around the pointer, command-palette registration and slash-command registration. Theme auto-follow was already present and is now explicitly documented in the portable SDK (`getHostInfo().preferences.themeMode` plus `onThemeModeChanged`).

Designed-but-deferred gaps: block context menu contribution is still absent because portable chrome callbacks receive no invocation payload and therefore cannot know the clicked block uuid; wiring points are `popups_state.ml` block-context construction, `plugin_runner.ml` chrome invocation, and a typed event-args extension to `Register_chrome`/invocation. Image lightbox, settings-gated rendering, multi-image/multi-formula inline layout, pinch-specific events, and configurable command keybindings remain open.

## 2026-12-04 UI parity implementation pass

Implemented host vocabulary additions (all typed, closed and general-purpose): text `lineHeight`, vector `circle`, normalized `slider`, `overlay`/`align` floating placement, `hoverable` pointer enter/leave, and popup surface `chrome: "frameless"`. The port uses them for the bottom-right zoom column, left-edge theme strip, bottom control menu, bottom pen toolbar, drawn collapse circles, exact node typography and full-window frameless presentation. Contract coverage now includes the new nodes and frameless descriptor parsing; the quickjs probe suite remains green. Device verification of the exact visual geometry and first-open behavior is still pending in this pass.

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

## 2026-12-04 device-verified bug-fix pass

Fixed end-to-end after the host `4d969d462e` / plugin `455c4aa9` device
triage:

- wheel delivery: SDL already emitted wheel input, but canvas ownership
  was impossible because the handler identity lived only in LUI's
  reconciliation-only reload key rather than a queryable scene attribute;
  the hit test also compared logical pointer coordinates with scaled
  scene rectangles. The canvas now exposes a typed wheel data attribute,
  the host scales the hit-test point, and dispatch sends delta, modifier,
  and local pointer position to the registered callback.
- palette activation: command-palette execution invoked the chrome
  callback but never toggled popup visibility. Palette activation now
  shares the single-popup visibility toggle used by toolbar clicks, then
  invokes after the editor input queue drains.
- math nodes: the host `ui.math` renderer is probe-verified to produce a
  `logseq-math:` image resource rather than fallback text. The raw-text
  symptom was plugin-side content extraction: display-type math blocks
  carry bare TeX under `:logseq.property.node/display-type = "math"` and
  inline `$...$` was not extracted. The port now recognizes both forms
  and preserves display mode.
- post-edit first open: toolbar/palette activation could capture the
  editor before the deferred blur's save had reached the worker. Mouse
  and palette chrome activations now drain pending editor input/save
  before snapshotting plugin read services; shortcut invocation keeps the
  non-destructive immediate path.


## 2026-12-04 round-12 parity pass

Implemented host + plugin:

- composite plugin buttons now use content height instead of the fixed
  40px plain-control height, removing the layout constraint that crushed
  fraction numerator/denominator stacking inside mark-map nodes;
- new narrow portable `logseq.UI.exportSurfacePng(surfaceKey, filename)`
  operation (operation 54). The broker validates surface ownership and
  filename shape, the native shell finds the canvas beneath the named
  plugin surface, reuses the offscreen retained-tree PNG renderer, and
  invokes the host save-file flow. The renderer now paints exactly the
  target subtree so popup chrome and overlay controls cannot contaminate
  exports. Round 14 later added the typed-tree SVG serializer described
  below;
- mark-map menu gained Save as PNG, separators and shortcut chips. Its
  pen toolbar gained larger controls and blue width steppers.

Validation: `cd deps/ui && eval $(opam env) && dune build` green;
`dune runtest test/quickjs` green (78 plugin UI contract cases plus the
runtime probes); plugin `LOGSEQ_LIBS=~/repos/logseq-plugin-ui/libs npx
vite build` green. Device re-verification of rendered math geometry and
the save panel is still pending.

## Porting notes

- markmap-lib Transformer, d3-flextree, d3-shape linkHorizontal are pure JS — reuse as npm packages bundled with vite.
- Drawing lands on the typed paint ops surface (canvas contract); node measurement uses the layout feedback loop (2026-12-04-plugin-canvas-layout-feedback.md).
- Pen overlay reuses the same paint ops surface with pointer input events — requires pointer-event support in the canvas contract (check gap before implementing).
- The help overlay and theme dots are ordinary declarative UI, no new vocabulary needed.

## 2026-12-04 round-13 export crash fix

Device failure: Save as PNG closed the popup, removed the toolbar entry, emitted
`invoke end (Unsupported)` / `runtime closed: Unsupported`, and produced no file.
The SDK method, manifest capability, opcode registration and broker dispatch were
all present. The failing host path was the renderer's surface lookup: it searched
the retained store for the LUI positional `key` `plugin-surface-<plugin>/<surface>`,
but positional keys are reload-only reconciliation metadata and are never emitted
as queryable store properties (the same lesson as the wheel-handler regression).
The renderer now finds the surface through its queryable accessibility identifier
`sbi-plugin-<plugin>/<surface>`, then rasterizes the `plugin-canvas` subtree.

The operation intentionally saves through the platform save-file flow. This is the
native equivalent of the upstream browser download used by the original plugin; it
does not write into graph assets. Round 14 implements SVG without inverting the
retained render scene: the exporter serializes the plugin's typed declarative
canvas, where connector geometry is already vector data and positioned nodes still
carry text/font data.

Harness evidence: `host_requests_test` directly checks that the retained-store
surface lookup resolves `sbi-plugin-mark-map/main` to its `plugin-canvas` child.
The QuickJS UI probe now drives `exportSurfacePng` in the same
fire-and-forget shape as the menu action and verifies that the operation reaches the
host hook with `("ui-probe", "main", "probe.png")` while the runtime stays alive.
`cd deps/ui && eval $(opam env) && dune build` and
`deps/ui/scripts/check-quickjs-sdk.sh` are green. Device save-dialog verification is
still pending.

## 2026-12-04 round-14 export lifetime and SVG

Device failure after the round-13 fix: Save as PNG produced a valid PNG, but the
popup then closed with `invoke end (Resource_limit)` and `runtime closed:
Resource_limit`. The modal save dialog was not itself synchronous inside the
broker hook, but rasterization ran inside the invocation's service path. In
addition, even a fire-and-forget download request can be drained before the
pending QuickJS activation is pumped to completion, so native rasterization plus
user time in the save dialog remained inside the activation's 10-second wall-clock
span. The next QuickJS re-entry observed the expired wall deadline, returned
`Resource_limit`, and the runtime's existing fatal-invocation policy closed the
runtime.

The root fix is lifetime separation rather than weakening the fatal policy. The
broker now accepts PNG/SVG export inside the invocation only after cheap ownership
and filename validation. The host returns a deferred operation closure; the broker
stores it in the invocation retire hooks, and `Quickjs_runtime.finish` invokes those
hooks only after `native_stop` has ended the measured activation. The native shell
then timer-defers the actual rasterization/serialization and enqueues the normal
binary download/save flow. Thus export cost and modal user wait time cannot extend
the activation wall-clock span.

SVG export is operation 55, exposed as `logseq.UI.exportSurfaceSvg(surfaceKey,
filename)`. The host captures the immutable declarative tree and live logical
viewport dimensions at acceptance time, then serializes the first typed canvas.
Paths use their move/line/cubic commands directly; positions use
`offset + position * scale`; text, container boxes, circles, opacity and image
references are represented as SVG. Fidelity limits are explicit: browser/SVG text
shaping, advances, wrapping, fallback fonts and complex-script shaping can differ
from the host text engine and therefore from PNG; KaTeX and host-native controls
are approximations; `asset:` image references remain textual rather than embedded
bytes. The operation still targets the current viewport, not the upstream
fit-then-capture full-map behavior.

Harness evidence: `ocaml_host/host_export_svg_test.exe` verifies viewport size,
clipping, XML escaping, typed path commands, viewport transform, scaled stroke and
scaled text font serialization. The QuickJS UI probe fire-and-forgets both
`exportSurfacePng` and `exportSurfaceSvg`; the hooks only record receipt when their
post-invocation operation closures execute, and the probe verifies the runtime
remains current and error-free. `cd deps/ui && eval $(opam env) && dune build` and
`deps/ui/scripts/check-quickjs-sdk.sh` are green. Device verification after this
lifetime fix is still pending.
