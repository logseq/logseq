# mark-map port parity inventory

Source: original plugin `logseq-mark-map` (~/repos/markmap-ref, latest master).
Mandate: all ported plugins must match the original in features AND UI ("功能要跟原插件匹配", applies to every top-N port). This file is the acceptance checklist for the mark-map port; each item gets checked off with device verification evidence.

## Entry points

- [ ] Command palette: `Open Markmap` (configurable keybinding, default from settings `keyBindings.openMarkmap`)
- [ ] Command palette: `Open Full Markmap` (keybinding `keyBindings.openMarkmapFull`)
- [ ] Slash command `/Markmap` → block mode on current block
- [ ] Block context menu item `Markmap` → block mode
- [ ] Pagebar toolbar button (tournament icon, mirrored) → toggles open
- [ ] Two modes: page mode renders whole page tree; block mode renders the subtree rooted at the editing/selected block
- [ ] Trigger logic: if invoked while editing or with a selection, opens block mode rooted at current block; otherwise full page

## Rendering

- [ ] Horizontal tree layout (d3-flextree with measured node sizes), bezier connectors (d3 linkHorizontal)
- [ ] Branch colors cycle per top-level child (markmap color hashing), `colorFreezeLevel` setting controls at which depth color freezes
- [ ] Node content: markdown inline rendering — bold/italic/links/inline-code/headings — via markmap-lib Transformer semantics
- [ ] Logseq syntax stripping/parsing in block content (parseBlockContent): page refs `[[x]]`, block refs `((x))`, tags, properties, task markers, highlights
- [ ] `syncCollapsedState` setting: Logseq collapsed blocks start collapsed in the map
- [ ] `nodeAnchorEnabled` + `nodeAnchorIcon` (default 🟢): clicking anchor navigates back to the block in the main UI
- [ ] Image rendering in nodes, gated by `enableRenderImage` with `minRenderImageSize`/`maxRenderImageSize`
- [ ] `replaceLatexMathExpressionEnabled`: latex rendering in nodes
- [ ] Multi-line blocks get prefix handling (addPrefixToMultipleLinesBlock)

## Interaction / navigation keys

- [ ] Pan/zoom (d3-zoom semantics); autofit on open when `autofitEnabled`
- [ ] Click node circle toggles collapse/expand of children
- [ ] `space` fit; `shift+space` fit aligning left edge; `shift+g` fit aligning right edge
- [ ] Focus dimming: `,` focus-in root / `.` focus reset; `p`/`n` focus previous/next sibling; `b` focus out to parent — non-focused branches dim
- [ ] Vim navigation: `h`/`l` parent/child, `j`/`k` next/previous sibling; `shift+h/j/k/l` pan viewport; arrow keys pan
- [ ] `-`/`=` zoom out/in; `0` fit; `1`..`5` collapse to depth N (or expand); `9` expand all?
- [ ] `` ` `` / `r` reload map; `q`/`esc` close overlay (esc also ends image lightbox first)
- [ ] `ctrl/cmd+b` toggle help sidebar? `shift+/` help overlay
- [ ] `cmd+[` / `cmd+]` invoke host history back/forward
- [ ] `shift+1`/`shift+2`/`shift+3` page/namespace/reference quick-filter buttons
- [ ] Toolbar (markmap standard): zoom in/out/fit controls, bottom-right

## Themes

- [ ] 16 background themes (8 light + 8 dark), selectable via hover-revealed color dots on the left edge + random button
- [ ] Text color auto-derived per background (themeList mapping)
- [ ] `theme` setting `auto` follows the host theme; manual pick persists across reopen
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

## Porting notes

- markmap-lib Transformer, d3-flextree, d3-shape linkHorizontal are pure JS — reuse as npm packages bundled with vite.
- Drawing lands on the typed paint ops surface (canvas contract); node measurement uses the layout feedback loop (2026-12-04-plugin-canvas-layout-feedback.md).
- Pen overlay reuses the same paint ops surface with pointer input events — requires pointer-event support in the canvas contract (check gap before implementing).
- The help overlay and theme dots are ordinary declarative UI, no new vocabulary needed.
