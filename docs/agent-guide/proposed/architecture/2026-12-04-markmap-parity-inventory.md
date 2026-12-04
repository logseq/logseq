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

- [~] Pan/zoom: host-native drag-pan on canvas + viewport transform landed (dc08e2764c); wheel zoom NOT yet host-side; autofit approximated (plugin cannot know canvas pixel size — fit targets 720x480 estimate); `autofitEnabled` setting not yet wired
- [x] Click node circle toggles collapse/expand of children — circle button at node right edge (open/filled), layout recomputes
- [ ] `space` fit; `shift+space` fit aligning left edge; `shift+g` fit aligning right edge
- [~] Focus navigation keys implemented (h/l/j/k/p/n/b/,/.); dimming applies to CONNECTORS only — node label dimming blocked on button text-color vocabulary gap
- [x] Vim navigation keys + shift/arrow viewport pan — implemented via logseq.UI.onKey
- [x] zoom/fit/depth-collapse keys implemented (fit is approximate, see pan/zoom)
- [~] `r`/backtick reload + `q` close implemented; esc closes the popup host-side but the plugin cannot intercept it first (documented v1 limitation of async key delivery)
- [ ] `ctrl/cmd+b` toggle help sidebar? `shift+/` help overlay
- [ ] `cmd+[` / `cmd+]` invoke host history back/forward
- [ ] `shift+1`/`shift+2`/`shift+3` page/namespace/reference quick-filter buttons
- [~] zoom in/out/fit controls implemented — docked in the top row rather than bottom-right (overlay positioning gap)

## Themes

- [~] 16 themes with exact tailwind values implemented, dots + random in a top row — deviation: no hover-reveal (needs hover events), docked top instead of left edge
- [ ] Text color auto-derived per background (themeList mapping)
- [~] manual pick persists via Settings API (markmapTheme); `auto` host-theme following not yet wired
- [ ] `enableBlurBackground` backdrop blur

## Pen overlay (ctrl+p)

- [ ] drauu-style freehand drawing layer above the map: modes draw/stylus/rectangle/ellipse/line/arrow/eraseLine (keys d/s/t/r/f/a/e)
- [ ] Colors 1-8 (black/red/orange/yellow/green/blue/purple/brown), brush size `alt+=`/`alt+-`
- [ ] Line styles ctrl+alt+1/2/3 solid/dashed/dotted
- [ ] Background layer white/black toggle keys 9/0
- [ ] Undo/redo ctrl+z/ctrl+shift+z, clear `c`
- [ ] Pen toolbar UI

## Reactivity / lifecycle

- [ ] Re-render on route change, graph change, settings change, ui-visible change
- [ ] Images open in a lightbox on click

## Device verification status (2026-12-04, host f168f276a6)

VERIFIED on device: tree renders with REAL measured node sizes (measurement
feedback loop converges), curved branch-colored connectors, collapse
toggles hide/show children with layout recompute, node click navigation,
graph-edit refresh, syntax stripping cases.

HOST BUGS in fix cycle (workflow host-input-fixes): native viewport
transform applies no visual change (CSS-transform assumption in an SDL
world), event-callback invocations lack write authority (q-kills-runtime),
ctrl+p leaks to the host keymap, pen stroke coordinates/painting.

PLUGIN-SIDE FIXED since: settings schema registration (theme selection
crashed without it), focus edge brightness semantics, left-edge theme dot
strip, ctrl+alt+m binding (mod+m is macOS minimize), editing owns the
keyboard over popup capture.

## Porting notes

- markmap-lib Transformer, d3-flextree, d3-shape linkHorizontal are pure JS — reuse as npm packages bundled with vite.
- Drawing lands on the typed paint ops surface (canvas contract); node measurement uses the layout feedback loop (2026-12-04-plugin-canvas-layout-feedback.md).
- Pen overlay reuses the same paint ops surface with pointer input events — requires pointer-event support in the canvas contract (check gap before implementing).
- The help overlay and theme dots are ordinary declarative UI, no new vocabulary needed.
