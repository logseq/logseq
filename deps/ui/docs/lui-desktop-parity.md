# LUI Desktop Parity Notes

This document records UX/UI differences between the experimental native SDL/Metal desktop host and the web app on the same `refactor/lui` revision, plus the follow-up fixes verified on `refactor/lui` and its follow-up PRs.

Audit baseline: `refactor/lui` @ `a5dd20796628acacc0ac2467ffa31b8169b3ebaa` (`2026-11-26 01:15:38 +0800`).

## Scope and setup

- Web: `static/` served at `http://localhost:3010/`, Chrome with an isolated profile.
- Native: direct macOS SDL/Metal host `deps/ui/_build/default/ocaml_host/logseq_native.exe`, launched with isolated graph/UI-state roots, `LUI_GPU=metal`, and the matching native DB worker.
- Both menu paths were smoke-tested: the default native NSMenu path and `LOGSEQ_NATIVE_MENUS=0` overlay-menu path.
- Both windows were sized to approximately 1575x1080 during the initial comparison. Initial captures used light theme; later captures used dark theme after theme-switch testing.
- Fresh isolated graphs were used. No existing user graph was mutated. Exact content parity was impossible after interactive editing because the seeded text necessarily diverged.
- Setup artifact only: the first web boot failed because `static/js/db-worker.js` had not been built. After `pnpm db-worker:build`, the web app booted normally. This is not counted as a parity finding.
- Login and RTC were intentionally skipped in the follow-up pass.
- The LUI revision used in this comparison was `fbc737c4464084aa764af75728197d6bf3e2898e`, which includes the compatibility backports through [lui#426](https://github.com/logseq/lui/pull/426), the Linux horizontal-RGB subpixel glyph coverage pipeline from [lui#429](https://github.com/logseq/lui/pull/429), the programmatic native text-selection API from [lui#430](https://github.com/logseq/lui/pull/430), the modal-panel focus restoration from [lui#431](https://github.com/logseq/lui/pull/431), the compact SVG arc-flag parser fix from [lui#432](https://github.com/logseq/lui/pull/432), direct textarea Enter newline insertion, the Linux WebKitGTK repeated-initialization fix from [lui#433](https://github.com/logseq/lui/pull/433), the Linux WebKitGTK script-channel repair from [lui#434](https://github.com/logseq/lui/pull/434), the modal-scrim overflow correction from [lui#439](https://github.com/logseq/lui/pull/439), and the registered-extension decoration correction from [lui#440](https://github.com/logseq/lui/pull/440).
- The current LUI pin also includes fractional grayscale glyph coverage on Linux from [lui#454](https://github.com/logseq/lui/pull/454).

## Intentional desktop differences

These differences are deliberate desktop-host behavior. They should not be counted as parity defects unless the product decision changes.

| Area | Native desktop behavior | Web behavior | Status |
| --- | --- | --- | --- |
| Navigation history controls | The native desktop header always mounts back/forward buttons, matching packaged desktop-app chrome. | Browser web hides these buttons because the browser already provides navigation chrome; the web implementation mounts them only for Electron. | Intentional |
| Native performance bar | The native desktop host shows a bottom performance bar with FPS availability and a metrics-dialog control. | The web app has no equivalent visible bottom performance bar. | Intentional |

## Runtime-verified issues fixed in this branch

| Severity | Surface | Original native behavior | Fix | Runtime verification |
| --- | --- | --- | --- | --- |
| Critical | Journal editing / empty block | Clicking the empty journal block blanked the journal content area. The native log reported `shrink is unsupported by backend profile`. | LUI now accepts `shrink` and focus-within observation on generic native hosts ([lui#411](https://github.com/logseq/lui/pull/411)). | Pass: clicking the empty block kept the journal visible and allowed typing. No shrink/focus-within/flush errors remained. |
| High | Caret placement by mouse | Clicking inside a non-empty block entered edit mode but typed text appended at the end rather than the clicked offset. | The same LUI runtime admission removed the flush failure that interrupted editing behavior. | Pass: inserting `X` into `12345` produced `123X45`. |
| High | `[[` page-reference autocomplete | Quick-add autocomplete was invisible. | Native overlay ordering was corrected so popups render above dialogs. | Pass: `[[J` showed `Journal` and `New page J`. |
| High | `#` tag autocomplete | Quick-add tag autocomplete was invisible. | Same overlay ordering fix. | Pass: `#J` showed `New tag J` and the inline-tag hint. |
| Medium | Slash-menu layering | The slash menu was dimmed/obscured underneath the quick-add modal/backdrop. | Same overlay ordering fix. | Pass: slash entries rendered bright/opaque above the modal. |
| Medium | Settings modal backdrop | Native emitted the viewport scrim inside the dialog card clip, so `overflow:hidden` hid the dimmed backdrop. | The LUI pin includes [lui#439](https://github.com/logseq/lui/pull/439), which paints modal scrims outside the card clip while keeping card content clipped. | Pass: real macOS pixel validation matched the web-authored white/90 backdrop within rounding, dialog contents remained clipped, close/reopen and Escape passed, and theme thumbnails rendered correctly. |
| High | Popover collision measurements | Slash/upload autocomplete anchored near or beyond the bottom of the viewport could compute a negative popover `available-height`; the value violated LUI's validated nonnegative layout contract and crashed the native host before collision measurement could flip or clip the popup. | Popover measurement and render paths now clamp transient offscreen available heights to zero at the shared popup boundary instead of passing invalid values into the host protocol. | Pass: real macOS SDL/Metal validation recreated the slash-upload near-bottom/offscreen path after strict exact-diff packaging; the popup clipped safely, the host remained alive, and logs contained no negative `available-height`, invalid-argument, fatal, exception, or crash entries. Preserved baseline evidence at the same parent revision showed `available-height value=-527.0` followed by a fatal host exception. |
| High | Plugins dialog | Page menu → Plugins was a runtime no-op. | The LUI focus-within runtime rejection was removed. | Pass: Plugins opened with Installed/Marketplace tabs. |
| High | Export graph dialog | Page menu → Export graph was a runtime no-op. | The LUI focus-within runtime rejection was removed. | Pass: the export dialog opened with SQLite/assets/EDN/Markdown/public-pages/debug-transit choices. |
| Medium | Block context menu UX | Native initially used large component-menu rows and omitted compact swatches/heading options/shortcut hints. | Native now uses the same legacy menu implementation as web for block context menus. | Pass: compact swatches, heading rows, submenu arrows, and shortcut hints appeared. |
| Low | Document/window title | Native window title remained `Logseq Native (Experimental)` across routes. | The shared document-title setter is wired to the host window title, and startup uses `Logseq`. | Pass: cold start was `Logseq`; routes included `Pages`, journal date, and block-zoom title `Child one`. |
| Low | Help/version details | Help popup omitted the revision line. | The OCaml version generator now embeds the short Git revision. | Pass: Help showed `Logseq 2.0.2` and `Revision: a5dd20796`. |
| Low | Right-sidebar Contents disclosure | Expanded Contents showed a right-pointing/collapsed-looking arrow. | Hosts without CSS transform support swap to the downward disclosure icon. | Pass: expanded Contents showed a downward-looking disclosure. |
| High | Import file picker | Clicking SQLite import produced no picker; logs had `dom-op open-file-picker unsupported`. | The native host implements `open-file-picker` and returns `files-picked`; LUI shell file dialogs now support SDL hosts ([lui#412](https://github.com/logseq/lui/pull/412)). | Pass: a real macOS picker appeared, a selected `/tmp` SQLite file advanced the import flow, and invalid input reached expected validation failure. |
| High | Export completion | Clicking export produced no save panel; logs had `dom-op download-text/binary unsupported`. | The native host implements save-panel downloads for text and base64 binary payloads; LUI shell file dialogs now support SDL hosts. | Pass: Export EDN showed a modal save panel and wrote an 88,819-byte `/tmp/logseq-export-test.edn`. PNG export re-lays out the retained target subtree offscreen with a full-height layout viewport, paints it minus popup chrome, rasterizes the CPU scene and crops the target rect: Linux SDL validation passed for page and single-block previews, transparent-mode alpha output, and save-dialog downloads. PNG clipboard copy writes exact binary `image/png` clipboard data through the same platform pipeline as PDF area copy. See [full-page PNG export after scrolling](#full-page-png-export-after-scrolling) for the retained-row limit. |
| Medium | Sidebar chrome and typography | Native sidebars did not continue their background through the top strip, center-header controls could be blocked by the leading overlay, and sidebar text used an unresolved size. | Native chrome ownership and concrete sidebar typography now match the web shell more closely. | Pass: real SDL/Metal validation covered sidebar backgrounds, center-header clicks, menu icons, and graph-selector typography. |
| Medium | Menu/select/list interaction states | Menu hover could invert to unreadable white-on-white states, select rows had mismatched height/check placement, and flashcards could use inconsistent selection colors. | Shared menu/select row metrics and muted hover/selected/trigger state colors were aligned with master behavior. | Pass: browser probes verified 32px preferred-date-format rows and the corrected state treatment. |
| Medium | Selection toolbar Copy | Clicking Copy copied the blocks but left selection mode active. | Toolbar Copy now clears block selection immediately, matching master; keyboard Copy still preserves selection. | Pass: browser probe changed the selected-block count from 2 to 0 after clicking Copy. |
| High | Enter-created middle-block bullet | Pressing Enter between blocks could hide the new empty block bullet while editing. | Empty middle blocks now retain the bullet while edited, matching master. | Pass: browser runtime validation. |
| High | First-click math editing | Clicking rendered math on web treated rendered-output coordinates as raw-source positions, causing wrong placement or a stall; native raw TeX needed different handling. | Web-rendered math ignores rendered click coordinates for source hit-testing while native keeps raw-TeX click placement. | Pass: web first-click editing and real SDL/Metal second-line placement passed; native non-edit block math also preserves multiline raw TeX lines. |
| Medium | Tag-chip removal | The hover remove control used mismatched icon geometry and had flickering/small hit targets. | The chip now uses master's 13px x icon, root-only hover tracking, and a wider press target. | Pass: web and real SDL/Metal validation. |
| Medium | Asset-editing host stability | Repeated references to the same native asset reused uuid-only reload keys, so editing around them could crash with `Invalid_argument("duplicate reload key among siblings")`. | Native asset containers no longer assign uuid-only reload keys. Local image decoding/sizing was fixed separately in this branch. | Pass: real SDL/Metal validation rendered repeated same-asset references and edited around them without crashing. |
| High | Local image assets | Native asset blocks produced raw filesystem paths that the image loader refused, so uploaded PNGs and PDF area captures rendered blank/textually. Large images could also overflow the journal width. | Local asset paths now use canonical `file://` resource URLs and block images use the horizontal container-relative frame, so images decode and scale proportionally to the journal content width. | Pass: real SDL/Metal validation rendered PNG/PDF area captures inline without image-loader errors and kept large captures inside the journal width. |
| High | Native FPS and journal input latency | Software/Cocoa/GL presentation frames were not counted, Metal could remain at zero FPS, input latency samples were cleared before an input-driven frame painted, and asynchronous edit updates could wait for the next frame deadline. | The host now counts non-skipped surface presentations across backends, keeps input latency measurement until the dirty input frame is painted, and prioritizes pending-input frames instead of quantizing them to the frame deadline. | Pass: real SDL/Metal validation showed finite FPS and correct typing; measured input-to-presented-frame p95 improved from 17.6ms to 10.8ms without extra GPU submissions. |
| High | CJK IME composition in block editing | Journal blocks accepted committed IME text but showed only a caret while composition was active; the visible inline preedit that web/native text input provides was missing. | The host now bridges SDL composition updates into the existing `logseq-editor` composition contract, routes IME commits through composition end/cancel instead of ordinary insertion, and prevents IME-owned keydowns from leaking into editor DOM-key handling. | Pass: real macOS Pinyin validation showed inline `ni hao`/`zhong wen` preedit in a journal block, exact single commits for `你好`/`中文`, correct composition Backspace and Escape cancellation, Enter committing raw `ceshi` in place without creating an extra block, normal mixed ASCII/CJK text, and ordinary Enter still creating a new block outside composition. |
| High | Native text clarity | Small journal text looked bloated/fuzzy because glyph coverage was composited without output-gamma correction and CoreText's light-ink coverage gain was also applied to near-black text. | The earlier scene gamma fix ([lui#418](https://github.com/logseq/lui/pull/418)) improved clarity. The macOS host now composites display-encoded coverage derived from CoreText using the default scene gamma ([lui#473](https://github.com/logseq/lui/pull/473)). Linux and Windows keep their existing scene gamma and rasterizers. | Pass for body text in both macOS themes. See [Outline and titlebar measurements](#outline-and-titlebar-measurements). |
| High | Linux native text clarity | Linux native text used grayscale-only antialiasing, making bundled Inter look thinner and less crisp than browser subpixel text at scale 1. | Linux now consumes LUI horizontal RGB subpixel coverage for monochrome glyphs while preserving color-font bitmaps. Horizontal RGB is the current assumption; users on BGR or rotated panels who see color fringes can set `LUI_TEXT_ANTIALIAS=gray` before startup to restore grayscale rendering. | Pass: isolated Linux SDL validation showed correctly tinted subpixel text in light and dark themes across GL and raster backends, correct emoji colors, and a working grayscale fallback. |
| High | Live resize presentation | Cocoa live resize starved SDL event delivery, so the host could composite stale stretched frames and transiently expose black edges, especially during vertical resize. | The macOS Metal path repaints from the display-link live-resize callback while SDL is blocked in its runtime-lock-releasing wait, then rethrows any callback failure on the main loop. | Partial pass. The black edge did not reproduce, and diagonal drags can still briefly stretch the content. See [macOS live resize follow-up](#macos-live-resize-follow-up). |
| Medium | Tooltip stability | Native element snapshots reported `connected=true` forever, so tooltip timers could measure/show against stale detached nodes after UI refreshes. | Native DOM snapshots now ask the embedding runtime whether their node is still live; unresolved bare ref handles keep browser-like optimistic connectedness. | Pass: toggle-sidebar tooltip appeared after the normal delay, remained stable, switched/hid correctly, re-armed after UI refresh, and typing continued to work. |
| Medium | Built-in query disclosure | Built-in journal queries used static chevrons and instant mount/unmount rather than master foldable animation. | They now use shared foldable structure, 200ms grid/opacity animation on web, rotating caret, hover visibility, and delayed unmount; hosts without CSS animations collapse immediately. | Pass: browser recording showed progressive expansion/collapse, stable rapid toggles, caret rotation, and interactive results. |
| Low | Configured journal query title icons | Chromium and signed macOS omitted the yellow `InProgress50` glyph shown by Master before the localized Doing heading. | Configured journal queries render `:title-icon` alongside `:title-key` through the shared icon catalog. | Pass in Chromium and signed macOS SDL3/Metal. Both showed the icon, the localized title, and one result. Clicking the icon expanded or collapsed the result. A localized title without an icon and a plain string title stayed iconless. |
| Low | Configured journal query count alignment | In Chromium and signed macOS, short counts followed each title's width. Master aligned them at the right edge. With the same 264-character title in an 890-unit sidebar lane, Master and clean Chromium split `1 result` across four lines. Clean macOS kept it on one line. | The heading fills the available query width and gives the count its intrinsic width before giving the title the remaining space. | Chromium and signed macOS SDL3/Metal aligned all three counts at the lane edge with the sidebar open. The long title wrapped to three lines at 890 units and four at around 723 units. The count stayed on one line at both widths. The status icon and heading whitespace toggled the same result. |
| Low | Configured journal query disclosure click | The caret sits outside the title row's bounds. On clean signed macOS SDL3/Metal at `d24f89014d`, a direct caret click left the query collapsed, while the heading whitespace toggled it. Chromium and Master Nightly opened the query from the caret. | The caret and heading are sibling press targets that call the same toggle. The caret remains visible in both states. | Chromium and signed macOS SDL3/Metal opened and closed the Doing and 264-character query headings from the painted caret with Contents open and closed. The count stayed aligned at the lane edge and on one line at both sidebar widths. |
| Low | Configured journal query caret keyboard focus | Tab skipped the caret on signed macOS SDL3/Metal, including after the pointer fix. Chromium could Tab to the Doing caret and toggle it with Enter and Space. | The caret is a focusable button and stays visible off-hover with a neutral focus outline. | On signed macOS SDL3/Metal, Tab and Shift+Tab reached the Doing caret, and Return and Space toggled the query without moving focus. Direct AppKit AXPress and VoiceOver VO+Space activated both the caret and the heading. The updated control was untested on Chromium, Master and other native platforms. |
| Low | Configured journal query result breadcrumbs | Master Nightly `b9db415864` showed the parent of a nested result when `:breadcrumb-show?` was omitted or true and hid it when false. Chromium and signed macOS SDL3/Metal at `d3b2f093e8` showed only the leaf in all three cases. | Expanded configured list queries load parent paths from the shared breadcrumb resource in batches and keep them at query scope across collapse and reopen. | Chromium and signed macOS SDL3/Metal matched the Master settings with `:group-by-page? false`. All three queries retained the same leaf and one-result count, with the owning page omitted. Repeated reopens preserved the parent. Plain click kept the Journal in place, Shift-click opened Block references, and a sidebar rename updated the visible paths. Moving the leaf to the top level removed the breadcrumbs. |
| Medium | Advanced query nested results | In a Journal fixture matching a parent, its child, and an independent block, Master Nightly `b9db415864` returned 2, 2, and 3 rows when `:remove-block-children?` was omitted, true, and false respectively. Chromium and signed macOS SDL3/Metal at `a9611f106b` returned 2 rows in all three cases. | The shared Datalog query spec passes the configured option to the worker. Omission keeps the default pruning. | Chromium and signed macOS SDL3/Metal returned 2, 2, and 3 rows, and preserved the extra child row after reopening. Explicit nil also returned 3 rows on both candidates. An ordinary Advanced Query with false showed all 3 table rows in Master and both candidates. The native ordinary-query check used EDN import. Native query-editor authoring has since passed on macOS: the slash menu offered Query, Query function, and Advanced Query; Advanced Query inserted an Untitled query block whose gear control opened the inline query text editor, a typed edn query committed on Escape, and the block rendered a live results table with the full query-view chrome. The simple-query visual builder also passed end-to-end on macOS: the + Filter popup listed every operator (Tags, Page reference, Property, Task, Priority, Page, Full text search, between, Sample, and, or, not), the node-type picker offered Tag through Comments, applying a Tag filter rendered a live 19-row results table with sortable Name/Tags/Created At/Updated At columns, and the Flashcards review flow completed fully (card render, Show answers, FSRS rating buttons, rating submit, and the completion state). |
| Medium | Advanced query custom-view inputs | Master Nightly `b9db415864` passed a pulled block as a UUID and a single projected string as a string to `:view`. Chromium and signed macOS SDL3/Metal at `988ec268c3` passed both values as one-element tuples. | The shared worker passes normalized post-transform rows to `:view` and returns the same rows in the query resource. Only vector rows are unpacked as tuples. A list returned by a transform remains a collection-valued result. | Chromium and signed macOS SDL3/Metal matched Master on configured Journal fixtures. A singleton-list transform let the view read the full title at one result in all three runtimes. The initial paired run also passed the static span and reopening checks. Multi-column input passed at the worker boundary. Ordinary Advanced Query UI and macro-specific UI behavior were untested. |
| Medium | Advanced query custom views with zero results | Master Nightly `b9db415864` skipped calling the view body for zero rows. Chromium and signed macOS SDL3/Metal at `9b4fde0d5b` showed a custom body on an empty ordinary query and an error in a configured Journal query whose view threw on empty input. | The shared worker evaluates `:view` when the final normalized rows after any result transform are nonempty. | Chromium and signed macOS SDL3/Metal matched Master as an ordinary query changed from zero to one result and back without navigating. Empty Journal headings stayed hidden, including when a transform removed the only match. The one-result control still displayed its custom view. The ordinary checks reused imported fixtures. Fresh import and malformed view declarations were untested. |
| Medium | Advanced query custom views returning nil | Master Nightly `b9db415864` left the body blank when a custom view returned nil with one result. Chromium and signed macOS SDL3/Metal at `bfbd626cb6` showed the default outline for a pulled block and a bare view error for a scalar. | The shared UI preserves the worker's explicit nil view and renders an empty body. A missing view field continues through the default result path. | Both candidates matched Master for both one-result Journal queries after reopening and for an ordinary query that moved between Hiccup and nil during a live edit. The clean Metal ordinary query was untested because native EDN import failed. The configured scalar control with no custom view still showed its separate baseline error. |
| Medium | Advanced query string projections without a custom view | Master Nightly `b9db415864` displayed a projected title and UUID-shaped text literally in Journal and ordinary Advanced Queries. Chromium and signed macOS SDL3/Metal at `b32c4ac4aa` tried to load both strings as blocks and showed view errors. | The shared decoder routes query rows to the block view when all rows carry the wire UUID type. Plain strings render as scalars. | Chromium and signed macOS SDL3/Metal matched Master on both string probes after Journal fold and reopen and ordinary page revisit. Pulled blocks still rendered as outlines in Journals and a row in ordinary queries. A typed UUID projection still rendered a row in ordinary Chromium and Metal while Master reported `?uuid is not ISeqable`. Live title edits, numeric scalar UI and native GUI import were untested. |
| Medium | Nil rows in default advanced query results | Master Nightly `b9db415864` omitted top-level nil rows from the body and included them in the configured Journal count. Chromium and signed macOS SDL3/Metal at `0d511331b7` displayed an extra `nil` line. | The shared default scalar view skips top-level nil values and leaves nil-only bodies blank. The raw rows still drive the count and custom views. | Chromium and signed macOS SDL3/Metal matched Master after Journal fold and reopen and ordinary page revisit. A mixed five-row query retained four visible values, including the string `"nil"`, false, and zero. A nil-only Journal query still counted one result. Nested nil, custom views, and genuinely empty queries also matched. List bullets and spacing still differ from Master. The candidates reused baseline fixtures. |
| Medium | Disabled advanced query declarations | Master Nightly `b9db415864` displayed the projected title when literal nil or false was assigned to `:view` or `:result-transform`. Chromium and signed macOS SDL3/Metal at `a791705831` reported a function error for all four declarations. | The shared query spec omits literal nil and false declarations before resolving or serializing query forms. | Chromium and signed macOS SDL3/Metal matched Master in configured Journal and ordinary Advanced Queries, including after reopening. A view function returning nil still left the body blank, and a callable transform and view still rendered. Ordinary missing view and transform aliases retained their fallback and error behavior. Master rejected aliases explicitly configured as nil. Journal alias bodies and fresh imports were untested on the candidates. |
| Medium | Advanced query custom views that throw | Master Nightly `b9db415864` showed an inline custom-view error and kept the configured Journal count at one for a throwing scalar or pulled-block view. Chromium and signed macOS SDL3/Metal at `ca565af4d8` showed a whole-query error and counted zero. | The shared worker returns normalized rows with a dedicated view error. Both query surfaces render the localized custom-view error in the body. | Chromium and signed macOS SDL3/Metal matched Master's error category and Journal counts after folding and reopening and after revisiting the ordinary query page. A failing transform still showed a whole-query error. Live Chromium worker replies and direct native worker replay retained the scalar and UUID rows. The evaluator diagnostics differ in format. In-place source recovery, callable nil in the UI, and native GUI import were untested. |
| Medium | Advanced query current-page input in the right sidebar | Master Nightly resolved `:current-page` to the page displayed in the sidebar. Chromium and signed macOS SDL3/Metal at `e95cfce42a` resolved it to the main page at sidebar mount. The result stayed on the previous main page after navigation and changed to the new main page after reopening the sidebar panel. | Ordinary queries use the page title from the query block's metadata. Configured journal queries supply their journal title explicitly. | Chromium and signed macOS SDL3/Metal matched Master for a query in the main pane and in a page panel opened over a different main page, including navigation and reopening. The `:query-page` control resolved to the owner on all three runtimes. Both candidates also passed duplicate main/sidebar placement and main-page revisit after closing the copy. A cold-restored native panel sometimes left one or both query bodies blank on baseline or candidate. Manually reopening the panel loaded the bodies. DSL and configured Journal UI checks for this input and in-place refresh after closing the duplicate were untested. |
| Medium | Advanced query current-page input inside a Node embed | With the Owner query embedded on Main using `/Node embed`, Master Nightly and clean Chromium at `e95cfce42a` returned Main for `:current-page` and Owner for `:query-page`. The sidebar fix in #14845 returned Owner for both on Chromium and signed macOS SDL3/Metal. | The flat outliner supplies the host page title for a Node embed. Query instances distinguish the host title so the embed and a direct view can show different results for the same query block. | Chromium and signed macOS SDL3/Metal returned Main or Third in the corresponding embed while the direct sidebar query continued to return Owner through navigation and reopening. The source-page control stayed Owner. Chromium requests retained the source query UUID and sent each placement's page title. The linked parent inside a full sidebar page panel rendered blank on the first candidate and was not retested. Same-host duplicate embeds, native settings, and function macros were untested. |
| High | View toolbar popup dismissal | Filter/sort/view-type/more popups closed and immediately reopened when their trigger was pressed again. | These anchored toolbar popups now opt into trigger toggling instead of unconditional reopen. | Pass: browser validation for all four triggers, outside dismissal, and item selection. |
| High | Popup/dialog/menu exit icons | Icons disappeared early or became black blocks while surfaces exited. | The merged LUI exit-icon retention backport is consumed through the compatibility pin ([lui#415](https://github.com/logseq/lui/pull/415)). | Pass: real SDL/Metal graph-menu and search-dialog exit frames retained icons without black blocks. |
| High | Query-builder anchored tooltips | Anchored tooltips painted permanently as empty inverse rectangles, leaving a persistent black `Set query` fragment and no readable label. | The LUI compatibility pin now includes [lui#422](https://github.com/logseq/lui/pull/422): anchored tooltips hide at rest, open after hover delay or immediately on keyboard focus, close after pointer leave/press/Escape, and paint inverse-surface text. | Pass: real SDL/Metal validation showed no tooltip at rest, readable `Set query` while hovered, and collapse to `0x0` after pointer leave. |
| High | Math/KaTeX rendering | Native math rendered as readable source text rather than typeset KaTeX. | Native now embeds KaTeX through the trusted QuickJS runtime, flattens KaTeX layout commands in OCaml, rasterizes text/rules/stretchy SVG art through the host image pipeline, and falls back to raw source only for invalid or out-of-bounds input. | Pass: real SDL/Metal validation showed inline `x^2` and centered display fraction/square-root math, click-to-edit raw TeX, Escape round-trip, invalid-input fallback, and web/native ink metrics within roughly 6%. |
| Medium | Calculator blocks | Native calculator blocks initially showed only a shell without live evaluation. | Block-role calculator editors now mount the native textarea fallback with reactive output; Shift+Enter saves the current source and inserts/focuses a true next sibling even when the calculator has expanded children. | Pass: retained-host/shared regressions cover live evaluation, blur retention, edited-source delivery, inactive edit-state activation, exactly one Shift+Enter event, and expanded-child sibling insertion; real SDL/Metal validation showed Shift+Enter saving `1+1`, keeping output `2`, and creating/focusing a same-level empty next block. The expanded-child case is covered by regressions rather than real UI input. |
| Low | Wide-mode content width | Native normal routes always used the 960px content cap and ignored the `wide-mode` preference. | Native now reacts to settings state and uses the web-compatible 1440px cap when wide mode is enabled, while keeping All Pages full-width and the default cap at 960px. | Pass: real SDL/Metal retained-tree validation measured 960px before with wide mode enabled, then live expansion to 1392px usable width in a 1440px viewport after the fix; toggling wide mode off/on live-returned to 960px/1392px. |
| Medium | Application content zoom | Native had no equivalent of the desktop browser content zoom commands. | The host now treats content zoom as an additional display scale while keeping the macOS Metal layer at the display backing scale: the CSS viewport shrinks or grows, hit testing and scroll geometry use zoomed CSS coordinates, and native overlays remain aligned in window coordinates. macOS exposes View → Zoom In/Zoom Out/Reset Zoom with standard Command equivalents; the same primary-modifier shortcuts are handled directly on Linux and Windows. Zoom is process-local, matching the current native window-state model. | Real macOS validation passed exact single-step zoom factors, second-line click/caret placement at zoom-in and zoom-out, YouTube overlay/backing alignment, and reset. Linux and Windows runtime validation remain pending. |
| Medium | Image asset lightbox | Normal image assets rendered inline but clicking them only selected the block; there was no native equivalent of the web PhotoSwipe surface. | Native image assets now open a retained-overlay lightbox fitted to the window, with a dark full-window backdrop, top-right close control, image click-through suppression, backdrop dismissal, and Escape dismissal. | Pass: real macOS SDL/Metal validation opened a 1600x900 image from the inline asset, centered/fitted it as 1376x774 in a 1440x900 overlay, kept image clicks open, dismissed through top/bottom backdrop clicks, the close button, and Escape, and allowed reopening afterward. The normal gallery counts from the clicked occurrence and wraps through the mounted images in document order. Earlier Linux SDL validation confirmed navigation wraparound. Pinch gestures provide continuous 1x–4x zoom, using natural-image bounds for small images. See the follow-up below for duplicate URLs and Control-wheel zoom. |
| Medium | Macro rendering shells and warnings | Video embed shells measured zero height, unknown-macro warning text existed in the retained tree but did not paint, and the YouTube timestamp clock icon measured `0x0`. | Video embed frames now carry schema-valid typed width/height lengths in addition to the web aspect-ratio style; generic raw-element text painting now covers warning text; the timestamp uses a direct 20px icon node. | Pass: real macOS SDL/Metal validation measured five default video frames at `560x315`, the explicit-width fixture at `300x168`, the timestamp icon at `20x20`, visible warning text, and unchanged deprecated warning/cloze rendering. The compact-arc Heroicons clock glyph itself now paints on native after the LUI SVG arc-flag parser fix. Cloze toggling passed; the earlier first-click caveat was automation/hit-target friction rather than a selection bug. Provider playback now uses the native webview overlay row below. |
| Medium | Direct Markdown image links | Direct `![alt](url)` images used raw web-only DOM extension nodes, bypassed native image decode/measurement, and could collapse to zero size. | Web keeps browser-native `<img>` behavior; generic native hosts use the typed image pipeline with intrinsic bitmap measurement and container capping. | Pass: real isolated Linux SDL validation fetched an 80x40 PNG from a loopback HTTP fixture through the default native URL loader policy and rendered it at exact intrinsic geometry with following text visible. Decode failure now keeps the browser-parity alt/broken-image fallback, zero-area images can discover intrinsic dimensions, and lazy images defer network loads until they approach the viewport. |
| Medium | Linux text clarity | Default horizontal RGB coverage could leave colored fringes, and grayscale glyph masks rounded fractional positions to whole pixels. | The Linux host defaults to grayscale, the atlas rounds pens to the nearest phase across pixel boundaries, and the LUI pin preserves fractional positions when drawing grayscale outlines. Set `LUI_TEXT_ANTIALIAS=rgb` for horizontal RGB coverage on a matching panel. | Isolated SDL3/X11 comparison at scale 1 showed neutral coverage and changed glyph placement in bundled Inter 16px text. |
| Medium | Linux UI preference persistence | Theme and other ordinary UI preferences were process-local on Linux because their persistence was incorrectly gated on unimplemented OS credential storage. | Ordinary local-storage keys now use the locked `ui-state.json` persistence path independent of keychain availability. Auth-token keys still reject plaintext persistence, and unmigrated legacy plaintext tokens keep writes in the pre-fix memory-only degraded state instead of being erased. | Pass: real isolated Linux SDL validation selected dark mode, wrote `theme` to `ui-state.json`, restarted twice into dark mode, and contained no auth-token keys. Login/RTC and credential migration remain intentionally out of scope. |
| High | Icon picker caret ownership | In the icon picker search field, caret keys such as Home/End/ArrowLeft could be stolen by menu navigation, closing the picker and sending later characters to the editor. | Native DOM key targeting now prefers a focused editable descendant inside the top overlay, and shared menu keyboard handling leaves caret keys to editable targets while preserving submenu navigation for non-editable rows. | Pass: real macOS SDL/Metal validation kept the picker open through the exact sequence `a c Home b End d ArrowLeft e ArrowRight f` and produced `bacedf`; non-editable ArrowLeft submenu behavior still closed the submenu. |
| High | Icon picker click-to-focus | Clicking the visible picker search field after blur often hit the full-height results body because native hit testing followed sibling stacking order and the body's top padding reserved the search band. | The picker keeps its original child/keyboard order and marks the absolutely positioned search/tab bands with explicit `z-index: 1`, matching browser layering without changing DOM traversal. | Pass: real macOS SDL/Metal validation restored input focus after click, typed `cat` into the input, filtered results, and preserved emoji-cell click/reaction behavior. |
| Medium | Programmatic text selection ranges | Native `set-selection-range` only emulated select-all through a synthetic accelerator and silently ignored every partial or collapsed range. | LUI now exposes `Ui.set_selection` with UTF-8-boundary clamping, and the native host applies arbitrary byte-offset ranges through that API instead of synthesizing select-all. | Pass: real Linux SDL validation changed cmdk text `abcdef` with range 2–4 plus typed `X` into `abXef`, while the negative control appended `abcdefX`; retained dom-op coverage verifies focus, anchor/caret, and replacement. |
| Medium | FPS reporting and journal editing latency | The user-reported native performance label could show `n/a FPS`, and journal editing needed validation for visible typing lag. | Current native presentation metrics publish numeric FPS once measured; no additional patch was required in this pass. | Pass: real macOS SDL/Metal validation showed numeric FPS rather than `n/a` and typed a 142-character real-keyboard sequence in 6.502s with progressive repaints at 1.5s intervals, exact final text, no missed characters, and no long stall. FIFO-only timing was rejected as automation evidence in favor of real OS keyboard events. |
| High | macOS open/save panel focus restoration | After a real `NSOpenPanel` closed, the previously focused prompt input could still draw a caret while the native window did not regain key/active status; real keyboard input was dropped until the user clicked, and the first click was swallowed as activation. | The LUI compatibility pin now reactivates the application and restores a visible key-capable non-panel window after open/save modal sessions, while preserving an already restored eligible key window. | Pass: real macOS SDL/Metal validation typed `noclick` without clicking into the focused prompt after choosing a directory; open-panel Cancel, save-panel OK, and save-panel Cancel also delivered real keyboard input without a focus-restoring click. |

- Mouse block drag-and-drop reordering is implemented on both platforms: web uses dnd-kit DOM sensors (`deps/ui/src/dnd/block_dnd.ml`); native uses a hit-tested bullet-drag gesture (`editor_keys.ml` `arm_drag`/`move_native_drag`/`on_native_pointerup`, gated by `env_native_drag`). Validated on macOS: dragging a nested block by its bullet out of its parent and up the journal reordered the tree (drop transaction committed). `deps/ui/native/block_dnd.ml` is an intentional no-op stub because the native path does not use DOM sensors. Drop zones follow master semantics (top/nested/sibling via the shared `Block_drag.zone`).
- Property value editing validated on macOS: clicking a scalar property value (e.g. Description) activates the inline editor surface and typed input lands in the value; commit renders the updated text. The task status marker is a closed-value picker: clicking it opens the anchored "Set Status" popup (Backlog/Todo/... with the current value checked), matching master. Note for testers: synthetic input needs a realistic down/up gap (~0.2s); zero-delay click injection can hit a mid-remount tree and miss press activation, which is a harness artifact rather than an app defect.
- Collapse/expand toggle validated on macOS: clicking the block arrow flips rotating-arrow between not-collapsed and collapsed and hides/shows children, matching master.
- Macro shell validation: typing `{{query [[PageRef]]}}` parses as a macro and renders the master's deprecation shell ("{{query}} is deprecated. Use '/Query' command instead."), confirming macro parsing/rendering for db graphs.
- Page-reference bracket input validated: typing `[[TestRef]]` inline produces a working page reference with no input loss. Tester note: a block still in edit mode shows raw markup split across editor render segments in the retained tree, so treedump text nodes must not be read as the committed block content; always leave edit mode (Escape) before asserting on rendered text.
- Block-reference embed chain validated end-to-end on macOS: context menu Copy block ref, then paste into another block inserts `((uuid))`, which resolves and renders the referenced block content inline as a live block-ref link, matching master.
- Drag visual state validated: mid-drag retained tree carries `block-dragging` on the dragged block and `block-drag-over block-drag-over-<zone>` on the current drop target, so the shared drop-zone logic drives native rendering state correctly.
- Input fifo protocol correction: lines are `key|keydown|keyup <sc> <mod>` (two numeric fields); modifier mask uses SDL keymod bits (1024=GUI/Cmd, 1=Shift). The earlier three-field doc comment was wrong and lines in that shape were silently dropped (fixed in #14899).

## Remaining confirmed gaps or architectural differences

### Native sticky positioning

Logseq sets `position: sticky`, a top inset of `-4px`, and a higher stacking
order on the Recent sidebar header. To test on macOS, open the sidebar
in an isolated graph with at least 15 recent pages, shorten the window,
and scroll the sidebar down.

The signed SDL/Metal build at Logseq `117d7486d4` with LUI `76ba3b54`
reported these AppKit frames in screen points as `(x, y, width, height)`.

| Scroll checkpoint | Recent header | First row |
| --- | --- | --- |
| Before | `(92, 392, 221, 32)` | `(92, 424, 221, 32)` |
| Partly clipped | `(92, 352, 221, 28)` | `(92, 380, 221, 32)` |
| Header out of view | `(80, 124, 0, 0)` | `(92, 352, 221, 16)` |

The baseline screenshots show the header disappear while the rows remain
visible. With the shared sticky placement pass, the signed SDL/Metal
candidate reported `(92, 393, 221, 32)` before scrolling and
`(92, 353, 221, 28)` both after crossing the threshold and at the bottom
of the sidebar. The visible height reflects the 4-point overlap with the
top scroll clip. All nine AppKit point queries in the overlap selected
Recent or its descendant. Clicking the overlap collapsed Recent.

Chromium at Logseq master build `08b9489ecf` also keeps Recent visible
while the rows scroll beneath it. AppKit point queries in Chromium can
return the covered link or the header ancestor, depending on the point.

Logseq enables native sticky placement for the left-sidebar group
headers and table pinned-column groups.
The native flex pass preserves the header's flow slot and the scroll
extent. The nearest scrollport determines where the header pins, and
the containing block limits its translation. Retained paint, scroll
clipping, pointer hits, and accessibility bounds share that placement.
AppKit point hits follow paint order while semantic traversal retains
tree order. A native window test covers release at the containing
block boundary with a section following the sticky header.
[Implementation](https://github.com/logseq/lui/pull/480) ·
[Runtime evidence](https://app.devin.ai/sessions/080ddc2ca5e04e0e9b04ce829fb74951)

#### Pinned table columns

The shared column menu persists pinned property identities. Tables render
pinned columns first even on the native baseline (`36408e58d9`, LUI
`ff1e6b5bd2`), where the host had enabled sticky placement only for sidebar
headers. In exact Chromium builds of master `2ccc54b0c0` and shared Web
`36408e58d9`, scrolling the same table 300 CSS px moved the unpinned
columns by 300 px. Flat query and Pages headers stayed in place while their
body cells scrolled. Grouped query headers and body cells both stayed in
place. All of those native header and body cells scrolled on the baseline.

The native table uses the existing left-inset placement. The clipped body
rows of flat queries and Pages establish their own sticky scrollport.
Unclipped grouped rows use the table's horizontal viewport. In the six-row
grouped fixture, the native header and body pinned groups stayed at x=401
through the right edge (+1,411 points). Shared Web kept the header at
x=381, but its body pinned group moved to x=-320 at the same offset.
With a 572-point/pixel pinned group in a 508-point native or 512-pixel
Web viewport, the unpinned headers are covered even at maximum scroll.
Both runtimes expose Unpin in the pinned column menu to recover those
controls.

The selection toolbar scrolls with the header and paints above pinned
properties. The separately pinned Select all control paints above the
toolbar. Its button group follows master with a 6 px outer radius and
single 1 px dividers between square button interiors. Earlier shared Web
and the first native sticky candidate both hid Set tags and Copy behind
PinCode at the left edge. A viewport-anchored
prototype made the toolbar follow body rows in tab order and kept its
trailing Delete button outside a 336 px pane at every scroll position.
In the revised Chromium candidate, Tab reached Set tags before any body
row and Delete took pointer hits at +100 and +220 in that pane. In the
338-point macOS SDL3/Metal pane, Tab reached Set tags before the body
and Delete took the pointer at +220. At +220 in the wider Pages fixture,
Select all selected four rows and Unset property opened its chooser in
both runtimes. Master Chromium put its toolbar over Select all at that
offset. Grouped tables share a trigger key across groups, so opening
Unset property can render a chooser in each group. The original shared
Web source also mounts those triggers with the same key.

In grouped tables, the macOS SDL3/Metal and Chromium baselines put Tab
focus on the Name cell's `#StickyFixture` title link behind pinned PinCode
at +220. Master showed the tag as text and ArrowRight from PinCode to
Name moved the offset from 220 to 0. The shared table title renderer now
shows the tag as text. The Tags property chip remains a link, including
when occluded, as in master. On the candidate, Tab from a checked row
checkbox focused PinCode at +220. ArrowRight focused and revealed Name
at 0, and ArrowLeft returned to PinCode at 0. Both runtimes showed a focus
ring that cleared when focus moved to a nested control. Pinned columns
retained their positions. The outer vertical position stayed at 0 during
the reveal.

At an intermediate offset, the reviewed Chromium build focused Name
while the left 160 CSS px of the cell stayed behind PinCode. The
horizontal reveal now uses the right edge of the pinned strip. Chromium
at +160 px and signed macOS SDL3/Metal at +176 pt both moved Name into
the visible area and showed its focus ring. The native outer scroll
offset stayed at +35 pt. A second fixture put the same row in the
StickyFixture and Comment groups. On the reviewed build, ArrowRight
from Comment focused Name in StickyFixture. Both corrected runtimes
focused the Name cell in Comment. This matches master's lookup of
adjacent cells within the current rendered row.

Flat table body columns move with the row. When their pinned strip
reached the right edge of a narrow scrollport, the reviewed native
build focused Name but left the cell fully clipped. Master Nightly and
current Chromium both scrolled to show the focused cell. The corrected
signed macOS SDL3/Metal and Chromium builds reveal Name on ArrowRight
and PinCode on ArrowLeft in this narrow flat table.

### Other confirmed gaps

The configured query breadcrumb replay covered the main Journal. The candidate
sidebar Journal showed its ordinary block but had no configured query headings on
either runtime. Baseline sidebar behavior, older Journals, deep ancestor paths,
shipped Doing/Todo date predicates and icons, and string titles with
`title-icon` were outside this replay.

| Severity | Area | Current native behavior | Status |
| --- | --- | --- | --- |
| Medium | Accessibility tree | macOS application content is exposed through the AppKit accessibility tree; Linux exposes AT-SPI objects with live component bounds and editable text interfaces. The Windows SDL host exposes UI Automation through the window handle. | Basic editable-block activation, keyboard editing persistence, link-only secondary edit actions, and editor text/selection interfaces are implemented across macOS, Linux AT-SPI, and Windows UIA. macOS toggle notifications now use the AppKit ordering fixed in [#14533](https://github.com/logseq/logseq/pull/14533). Windows supports keyboard access to the secondary Edit block action via [#14364](https://github.com/logseq/logseq/pull/14364). Remaining gaps include first-click focus in cross-site WebView2 iframes, live read-only event nuances, native page-title draft persistence, GTK chooser lifetime, and hardware-backed Wayland validation. |
| Medium | Code editing | Native code blocks now mount CodeMirror ML behind the platform textarea bridge. CodeMirror owns document state, selection and history; LUI supplies shaping, input, accessibility, caret reveal and scrolling. Native rendering includes default left line numbers and syntax colors from the native catalog covering the audited Logseq mode modules plus Elixir. | Basic editing, saving, undo/redo, Shift-Enter, line numbers, exact language selection, and syntax highlighting passed on macOS. The merged [#14240](https://github.com/logseq/logseq/pull/14240) target at `b1ff4b15cf8f46cdbb555c2aa92729f1bb491c53` also passed the full native host suite and isolated SDL/Metal checks for `/code` input, highlighting, line numbers, and focus restoration in both code and ordinary block editors. Native fold and decoration rendering, catalog-documented dialect and embedded-language differences, and UIA `SetValue` in the Windows code editor remain open. Windows native CodeMirror editing and highlighting passed on a packaged host. Syntax highlighting is preserved during IME preedit after [#14531](https://github.com/logseq/logseq/pull/14531). Ordinary block editors intentionally do not use CodeMirror ML. |
| Medium | Query block layout | `/query` insertion, operator/filter completion, Apply, popup dismissal, and compact control geometry now match web closely; direct query-settings tooltips failed on web because the web backend resolved the trigger to inner icon content rather than the retained button. | Native tooltip behavior was fixed in [lui#422](https://github.com/logseq/lui/pull/422) and kept within the pointer-hit allocation budget in [lui#423](https://github.com/logseq/lui/pull/423); web direct-child trigger resolution is fixed in [lui#426](https://github.com/logseq/lui/pull/426). `task: Todo` still returns `No matched result` for a matching `TODO` block in both apps, so that is a shared query-semantics question rather than a native parity mismatch. |
| Medium | Structured block clipboard | Native now transports `text/plain`, `text/html`, and `application/logseq` through the OS clipboard and prefers the structured payload on paste. | Fixed for platform transport and validated on Linux/macOS, including cross-process macOS pasteboard reads. Linux restart persistence depends on the desktop clipboard manager: in the validation environment the owner exit removed all formats. Structured paste inside comment drafts is fixed. Mixed `th`/`td` first-row table behavior is an intentional native enhancement: native synthesizes a legal Markdown header/separator instead of reproducing web/master output that may not form a valid Markdown table. |
| Medium | Block context-menu keyboard | Native now closes the menu on Tab, closes the current submenu/root layer on Shift+Tab, opens submenu rows with ArrowRight, and closes them with ArrowLeft while preserving ArrowDown/Enter/Escape behavior. | Submenu traversal and restoration of the previously focused element after root-menu Tab/Shift+Tab dismissal are fixed and validated in a real isolated Linux SDL host. Deeper keyboard ownership is validated for what this surface exposes: ArrowRight enters the one non-picker submenu (`Developer tools`, present only in developer mode, which the validation host enabled) beside its trigger with the first child focused, and ArrowLeft returns to the trigger with correct focus; pointer hover uses the same adjacent placement, first Escape closes only the submenu and focuses the trigger while the second closes the root menu, Tab closes the root menu, Shift+Tab inside a submenu returns to its trigger, and focus restores to the edited block after full dismissal. No second-level non-picker submenu exists on this surface, so deeper nesting has nothing to traverse. One shared-semantics inconsistency is recorded rather than fixed: Enter on a submenu row opens the submenu without seeding a highlighted item (ArrowRight explicitly seeds the first item), so an immediate second Enter activates nothing — this lives in the shared `popups_view.ml` implementation and affects web identically — and it matches Base UI submenu semantics rather than deviating from them: ArrowRight seeds through list navigation while Enter/Space open through the click path, and submenus use `initialFocus=false` on open, so no seeding is the faithful behavior. The one residual difference (Base UI toggles the submenu closed on a second Enter while the shared implementation ignores it) is low-value and deliberately left as is. |
| Medium | Plugin runtime beyond opening the dialog | Native reports no installed plugins, toolbar items, palette commands, marketplace install/update/uninstall actions/settings, or plugin README support. Marketplace browsing, loading state, search semantics, SVG package icons, and card GitHub links match hosted master. | Source-confirmed capability gap. Opening the Plugins dialog itself is fixed. |
| Medium | Multi-window support | Native windows are process-isolated rather than multiple SDL windows inside one host process. All Graphs now exposes `Open in new window`, which launches another native host process with the target graph deep link; both windows share the per-graph db-worker daemon. Shared native preferences use a cross-process lock plus read-modify-write merge so concurrent windows do not overwrite each other's keys. Deleting a graph broadcasts `local-graph-gone` through the shared daemon so other attached windows remove that graph and navigate away instead of remaining editable. | Runtime pass on macOS: two native windows opened the same graph, edits from both windows appeared in the shared journal, closing one window left the other alive, and external HTTP links still used the system browser. The macOS Window menu now includes New Window (Cmd+N), which launches another native process for the current graph. |
| Medium | Block heading typography | Plain Markdown headings use browser stylesheet typography that style-less native hosts cannot consume. | Plain h1/h2/h3 title typography is fixed through typed font size, weight, line-height, and h1/h2 spacing props. Mixed formatted h1/h2/h3 titles now use the same typed typography on the raw-element path and lay inline runs out horizontally; real macOS validation matched glyph geometry exactly or within 1px, edit/blur and restart did not blank the headings, and ordinary row pitch remained unchanged. h1/h2 bottom rules now use the shared inset-shadow hairline on plain and mixed headings; real macOS validation measured full-content-width rules with exact web color `(226,226,226)`, no h3 rule, and no ordinary-row pitch regression. The mixed-heading path depends on the LUI native extension-decoration fix in `fbc737c4`. Plain h4-h6 and clean single-line mixed h4-h6 headings now have real macOS measurements closely matching web, including shared plain/bold baselines for mixed h6. The earlier mixed-h6 bold-baseline defect was a fixture artifact: multi-line paste concatenated following ordinary text into the heading, and the larger container stretched inline children on native. Native h1/h2 reserve the 1px of vertical layout occupied by the Web border. See [Outline and titlebar measurements](#outline-and-titlebar-measurements). |
| Medium | Sidebar typography | Native sidebar row metrics are close to Web. On macOS, the text atlas uses display coverage derived from CoreText. | Sidebar foreground colors differ across renderers and the tested light and dark themes show mixed coverage results. |
| Medium | Asset/media richness | PDF assets intentionally open a self-drawn native viewer on the left on macOS with PDFKit rendering, page navigation, zoom, scrolling, text highlights and area highlights. PDF popout windows are an intentional process-isolated multi-window design: the toolbar popout action opens a dedicated PDF process while the parent keeps its embedded viewer; closing or docking that popout returns to the parent. Multiple simultaneous PDF windows are intentional and share the graph daemon/master-compatible annotation data. Normal-clicking another PDF intentionally replaces the embedded PDF, while mod+click intentionally opens that PDF directly in a new window. On macOS the annotation menu uses a real AppKit `NSMenu`; Linux keeps the in-host fallback. Linux/Windows use the same viewer contract through a dynamically loaded PDFium adapter; the Linux x86_64 release bundles pinned PDFium `chromium/8179` and Linux runtime validation passed for loading, rendering, and selection geometry. The experimental Windows package also bundles PDFium. On Windows, inline PDF rendering and opening the PDF in a separate process with the toolbar and Ctrl-click passed. PNG upload and local image rendering now pass for PNG/PDF area captures, including proportional journal-width scaling; normal image assets now open a native lightbox with document-order multi-image navigation including ArrowLeft/ArrowRight keyboard stepping scoped to the lightbox subtree, with PhotoSwipe-style double-click/control zoom in a scrollable view, panning, a document-order counter, and continuous 1x-4x pinch zoom. Sharing chrome is not a parity gap because the shared web lightbox does not enable PhotoSwipe sharing UI. PNG/GIF/BMP/PNM decode through the bundled cross-platform image decoder; JPEG decoding uses platform decoders on macOS and Linux. On macOS, WebP/HEIC/AVIF decode through the same native ImageIO pipeline when the installed operating system includes those codecs; HEIC/AVIF were validated on the macOS 15 test host, while older OS codec coverage remains unverified. Linux packages include libwebp for WebP decoding. Still AVIF/HEIC use runtime-loaded system libheif. On Windows, still WebP/AVIF/HEIC depend on the installed WIC codecs. MP4/WAV upload plumbing copies files into isolated assets. Linux native audio/video assets now render owner-scoped controls backed by the platform media host: WAV/MP3 playback, pause, seek, end-of-media state preservation, concurrent audio playback, navigation teardown/recreate, and corrupt/missing-file error rendering passed isolated SDL validation; MP4/H.264 continuous playback, pause, seek, and end-of-media state pass isolated SDL validation, and audio drag scrubbing (held-drag progress follows the pointer) also passes — the pipeline is slaved to the system clock because the PulseAudio clock freezes when audio output is headless or broken, which previously stalled all playback. On macOS the same controls use LUI media playback/decoding: MP4 poster/frame playback, pause, resume, and seek passed isolated SDL/Metal validation, with synchronized audio-channel playback through the merged LUI video transport; audible output remains physically unverified on the headless validation host. MP4 startup can still take about 2–3 seconds in the headless PulseAudio validation VM. PDF area-highlight image copy now writes exact binary `image/png` clipboard data. | PDF viewer/annotation creation, placement, popout windows, macOS annotation menus, Linux PDFium validation, local image rendering, and native media playback improved in this branch. Windows local MP4/WAV playback uses Media Foundation. Local-media mute controls are implemented on macOS, Linux ([#14522](https://github.com/logseq/logseq/pull/14522)), and Windows ([#14529](https://github.com/logseq/logseq/pull/14529)); Windows HTTP audio playback through WebView2 is implemented in [#14534](https://github.com/logseq/logseq/pull/14534). Remaining HTTP video/codec combinations, physical audible-output validation, and HEIF/AVIF sequence playback remain gaps. macOS plays animated GIFs in the outline and lightbox, and Linux animated GIF playback is implemented in [#14521](https://github.com/logseq/logseq/pull/14521). [Animated WebP](#animated-webp-and-image-sequences) playback and first-frame export are implemented across platforms, with platform-specific runtime evidence recorded below. |
| Medium | Custom CSS | Native custom-CSS functions are no-ops. | Source-confirmed capability gap. |
| Low | Markdown-to-HTML conversion | Native `markdown_to_html` returns input unchanged. The only real callers are plugin marketplace descriptions and plugin READMEs, so this is deliberately deferred while plugins remain out of scope; a correct fix needs markdown rendering plus sanitization decisions. | Deliberate deferred dependency/architecture decision, not a current supported-surface UX gap. |
| Medium | Remote-image redirect/private-network policy | Web/Electron uses ordinary browser image loading with no Logseq-level private-network or redirect restriction. | Native image loading opts into private addresses for image content, matching browser behavior. General application fetches retain the stricter default. macOS and Linux use libcurl. Windows uses WinHTTP, checks the URL policy on each redirect, blocks HTTPS-to-HTTP downgrades, and clears explicit credentials when the origin changes. |
| Low | Online status | The Linux and macOS hosts sample active non-loopback interface addresses, emit `online`/`offline` transitions, and preserve the last good value if the OS interface read fails. The Windows SDL host reads the Windows Network List Manager connection state. | Linux runtime validation covered loopback-only, IPv4, IPv6-only, down, and no-address transitions. The macOS host build and tests passed. An app-local Windows probe dispatched both transition events. Live OS-level Windows connectivity transitions remain unverified. |
| Medium | Publish page/share URLs | Native builds the page payload, attempts to upload page assets and custom `logseq/publish.css`/`publish.js`, posts publish metadata, stores the returned published URL, and supports unpublish. | macOS SDL/Metal production validation passed for guest access, responsive PNGs, custom CSS/JS, same-page Published URL refresh, and unpublish. Windows generates responsive PNG, JPEG, and WebP variants. Linux support is tracked in [#14361](https://github.com/logseq/logseq/pull/14361). See [production publish validation](#production-publish-validation). |
| Medium | Math/KaTeX fidelity | Native rasterizes KaTeX into one image per formula. The bitmap lacks selectable terms and interior source offsets. | Fixes cover chemistry and stretchy braces ([#14321](https://github.com/logseq/logseq/pull/14321)), labeled arrow spacing and stacked delimiter fonts ([#14328](https://github.com/logseq/logseq/pull/14328)), operator-limit clipping and centering ([#14341](https://github.com/logseq/logseq/pull/14341)), and display placement in wrapping outline titles, headings, and video titles ([#14330](https://github.com/logseq/logseq/pull/14330)), and display rows inside emphasis ([#14347](https://github.com/logseq/logseq/pull/14347)). Native and Web still center emphasized display formulas differently when the prose is narrower than the outline. See [the measured comparison](#math-and-katex-parity). |
| Low | CSS animation/transform behavior | Native disables CSS-transform icons and CSS animations. | Source-confirmed platform limitation; specific visual impact uncertain. |
| Low | Comments | Native comment titles and comment draft input use the shared editor surface. | Comment-title editing, empty-block conversion, immediate full-width conversion rendering, post-conversion reply autofocus, and comment-list bottom scrolling are fixed and validated on real native hosts. Comment body painting is fixed in this branch: the top-trailing action alignment is now inside the reactive actions branch so reactive reconciliation cannot drop it and stretch the opaque action row over the comment text; real macOS validation confirmed visible timestamps/bodies and small trailing action geometry (`88x34` rather than the previous full-row overlay). |
| Low | Content layout details | Native uses simplified hard-coded padding/margins and bottom spacing; web uses CSS container classes and bottom padding. Wide-mode max-width behavior itself is fixed in this branch. Collapsible-block disclosure caret visibility is fixed in this branch: native rows now use the same row-hover visibility contract instead of showing expanded carets at rest. Native block-row vertical pitch is fixed in this branch by moving the 2px vertical block-shell padding to typed props on all backends. | Disclosure caret behavior passes paired native/web validation: hidden at rest, visible on row hover, visible while collapsed, and collapse/expand clicks work. Real wide-mode validation showed native/web row pitch exactly matching (`28,29,27,28...25`), exact text-top alignment after browser chrome offset, continuous indent guides, and preserved collapse/edit hit-testing; nested bullet centroids remain about 1px higher relative to text in native. The shared flat outliner paints the 1px guide beside the 4px collapse rail so the rail's opacity affects only its hover paint. On macOS the guide lands 1px right of Chromium master. See [Outline and titlebar measurements](#outline-and-titlebar-measurements). |
| Low | Slash-menu fast-typing input | In one macOS interactive round, characters typed immediately after the slash trigger did not reach the block editor while the menu popup was opening. Deliberate single keystrokes and subsequent retries all registered, and the menu filtered correctly once input landed. | Uncertain: possibly a synthetic-input timing artifact of the test harness. Socket-driven e2e slash scenarios pass on web, Linux native, and macOS native lanes, and real-time typing in the editor is otherwise reliable. Needs reproduction at real-user typing speed before any action. |
| Low | Keymap binding editor activation | Linux native keycap clicks dispatch `Press` successfully on the first click; label clicks and category headers also activate on the first click. A follow-up real Linux audit repeated same-row and different-row post-Escape reopens eight times and found no exists-but-invisible editor frame; the first post-click rendered frame was already visible and remained visible through three seconds. | Closed as fixed/no longer reproducible on `454f22fe33`; no keymap activation change is needed. |
| Low | Interactive surface sweep 2026-12-03 | — | macOS interactive validation passed on: bullet zoom-in with breadcrumb, in-block page-reference click navigation, shift+click right-sidebar open, multi-panel sidebar stacking, the Help tab sections, the keyboard-shortcuts reference panel with rendered KaTeX examples, the tag page with tagged-items table and linked references, the page menu item set including Convert Tag to Page, and reactive favorites (adding a favorite updated the sidebar and the linked-reference count immediately). The query-results table passed further interactions: the Name column header opened the sort menu, ascending reordered rows alphabetically with the header sort indicator, row click toggled checkbox selection with the bulk-action bar, the row-action arrow navigated to the entity page, and the name cell supported inline editing. |
| Low | Graph and window management sweep 2026-12-03 | — | macOS interactive validation passed on: the graph switcher dropdown (Create db graph, Import existing notes, Add existing graph, All graphs), the All graphs page with per-graph row menu (Open in new window, Delete local graph, Open graph folder), the Pages list with correct backlink counts, the macOS Window menu integration (Fill, Center, Move & Resize, New Window, Minimize, Zoom, Close, Always on Top), and Open in new window spawning a process-isolated second host instance with its own live window sharing the same graph, and live cross-instance synchronization: text committed in one instance's journal appeared in the other instance within seconds through the shared per-graph db-worker daemon. |
| Low | Page rename and reference rewrite 2026-12-03 | Interactively validated on macOS: the page title is inline-editable; typing and committing a rename updated the page title, sidebar Recents, right-sidebar panels, and all inbound `[[ref]]` text in journal blocks (verified both directions on a round-trip rename). | Pass. |
| Low | Recycle bin delete and restore loop 2026-12-03 | Interactively validated on macOS: page deletion shows a confirmation dialog naming the page, the deleted page appears in the Recycle bin grouped under its deletion date with Restore and Delete actions, and Restore returns the page to the graph and sidebar Recents while emptying the bin. Block deletion via text selection and Backspace also works. | Pass. |
| Low | Datepicker slash command and calendar 2026-12-03 | Interactively validated on macOS: the `/date` slash filter lists Date picker, Deadline, Scheduled, Tomorrow, Yesterday, Today, and Current time in master's categories; the Date picker opens a month calendar grid with today highlighted, month navigation arrows, and a natural-language input, and clicking a day inserts the corresponding `[[Dec 10th, 2026]]` journal page reference into the block. | Pass. |
| Low | Go-to keyboard navigation and sidebar shortcut hints 2026-12-03 | Interactively validated on macOS: sidebar navigation items show their keyboard shortcut hints on hover (e.g. `G J` for Journals), and the `g` `f` sequence opens the Flashcards review modal from the journal. The Flashcards sidebar item shows the correct due-card count badge. | Pass. |
| Low | Export page dialog 2026-12-03 | Interactively validated on macOS: the Export page dialog renders Text/OPML/HTML/EDN format tabs with a live preview that updates per format (verified Text dash outline and HTML `<ul>/<li>` markup), plus the indentation-style dropdown, text-transform checkboxes, level filter, Copy to clipboard, and Save to file controls matching master's dialog. | Pass. |
| Medium | Datepicker natural-language date parsing | The natural-language input takes focus and submits correctly, but both `dec 25` and `next friday` are rejected with a retry error toast on native. Root cause confirmed in `deps/ui/src/editor/editor_commands.ml` (`parse_nlp_date`): master parses this input with the nld natural-language date library, while LUI falls back to a plain host date parse that only accepts standard date formats, so natural-language phrases could never parse. The calendar day grid itself inserts correct journal date references that create working journal pages with backlinks. | Fixed: `Dates.parse_natural` now covers the common natural-language phrases; interactively validated on macOS with `next friday` inserting `[[Dec 4th, 2026]]` and `dec 25` inserting `[[Dec 25th, 2026]]`. |
| Medium | Find-in-page | `deps/ui/src/pages/find_in_page.ml` and `Cmdk_state.Find_in_page` port master's find-in-page state, but nothing references either module: no keyboard trigger, no cmdk mode switch, and no page mount. The feature is unreachable on both web and native, and Cmd+F is inert. Master implements it via Electron `webContents.findInPage` IPC — rendered-DOM text search with match ordinal counting — so the LUI port cannot reuse that provider and needs a custom text-search implementation over the retained tree (web) and host rendering (native). | Source-confirmed shared porting gap: the state/view layer exists but is never wired, and the search provider itself must be reimplemented rather than ported. |

| Low | Inline text-selection formatting toolbar | Neither refactor/lui nor master's DB app has a floating formatting toolbar for in-editor text selections; both implement only the block-range selection action bar. Master source has no selection-formatting component at all. | Resolved: not a gap — behavior matches master. |

| Medium | Whiteboards | Neither refactor/lui web nor native has any whiteboard module: `deps/ui/src` contains no whiteboard surface beyond incidental icon/name references, so the feature is absent on both platforms. Master ships the tldraw-based whiteboard editor. | Source-confirmed shared capability gap affecting web and native equally. |
| High | Embedded video playback | Native `logseq-iframe` nodes use retained LUI webviews for HTTP(S) sources. Standard and privacy-enhanced YouTube HTTPS embeds with `enablejsapi=1`, an optional `start` parameter, and no sandbox use the hosted player. Sandboxed embeds and URLs with additional parameters use the inline embedding document, as do other providers. Native clips overlays to the viewport and scrollable ancestors, hides unpainted nodes, and destroys detached nodes. | macOS SDL/Metal and a Windows WebView2 candidate passed hosted YouTube playback checks. Earlier macOS and Linux X11 checks covered the inline player, including timestamp seeking and insertion. Linux X11 also passed two simultaneous overlays, click routing, clipping, teardown, and overlay reuse. On macOS partial scrolling crops the overlay while preserving the full WKWebView viewport. X11 and Windows still size their overlays to the visible intersection. Modal surfaces and intersecting popovers hide the webview until they close. Native Wayland uses WPE WebKit with WPEBackend-fdo ([merge commit](https://github.com/logseq/logseq/commit/5b50784e51d1d72d969a9edfc6d4191beb092845)). Injected SDL composition passed on software Weston. Real desktop IME composition remains unverified. Hosted playback passed on [software Weston](#linux-wayland-hosted-youtube-playback) and [X11](#linux-x11-hosted-youtube-playback) with process-local libav. Mobile hosted playback remains unverified. |

## Production publish validation

The macOS SDL/Metal host (`lui_metal`) ran Logseq `4be87832da5910a93edbeacfd9bd3db4f92de46b`
with LUI `91203b530b4bc23d4d3530e35b5f14f6d262d9f6` and CodeMirror core
and native modes `b8e1c44069f928f92922c6b10594ee6212d101ea`. The runs
used the default production service, an authorized test account, disposable
graphs and UI state, and a loopback-only native worker. Guest checks used
fresh Chromium contexts without cookies.

| Check | Result |
| --- | --- |
| Sign in and publish | Native sign-in and publishing succeeded in both runs. An initial attempt with a substituted GUI home stopped at “Keychain Not Found” before publishing. A benign create/read/delete preflight passed with the normal GUI home before retrying. |
| Guest page and custom assets | The returned public link served HTTP 200 and rendered the exact synthetic marker. In the asset run, both custom files returned HTTP 200. The CSS custom property and the JS-set data attribute were present in the guest browser. |
| Guest PNG | An attached 64 × 40 px PNG rendered locally. The worker's `build-publish-page-payload` contained its UUID and type, and the 170-byte graph asset matched the source byte for byte. The guest page rendered an image element for the same UUID, but its request returned HTTP 404 and the browser reported 0 × 0 natural dimensions. Follow-up tracing isolated the failure to the missing responsive uploads. |
| Unpublish | The success toast showed the share link immediately. The Published URL row and Unpublish action appeared after a page revisit in the first run and immediately in the asset run. Unpublish cleared the row in both runs, and a fresh guest context got HTTP 404 on each former share link. |

Both pages were unpublished. The native UI signed out, the matching Logseq
Keychain entries were confirmed absent, the owned processes exited, and
disposable local state was removed.

Follow-up tracing confirmed that the original PNG upload and anonymous retrieval
both returned HTTP 200, and the retrieved bytes matched the local file. The
browser selected the advertised `@1024` URL. Both variants still returned 404
about 92 seconds after publication because the native client had uploaded only
the base asset. [#14352](https://github.com/logseq/logseq/pull/14352) adds both
variant sizes for still PNG, JPEG and WebP on macOS. Animated PNG and WebP keep
the original at the base URL.

The macOS SDL/Metal build at `cf6a74d3fd` published a synthetic 2048 × 1280
PNG. In a fresh Chromium context, the page and its custom CSS and JS loaded,
and the browser successfully selected `@1024`. The base, `@1024`, and
`@1600` requests all returned HTTP 200 and decoded at 1600 × 1000,
1024 × 640, and 1600 × 1000 pixels respectively.
With [#14348](https://github.com/logseq/logseq/pull/14348), Published URL and
Unpublish were visible without navigating when checked about 5.2 seconds
after submit. Unpublishing cleared the controls and a fresh guest received
HTTP 404 for the page. The production build restored a Keychain session
created during diagnostic sign-in. The initial generic sign-in error remains
unexplained. The test signed out and verified local cleanup.

Windows uses WIC for PNG and JPEG and statically links libwebp. Linux uses
libpng, libjpeg and runtime-loaded libwebp with Little CMS
([#14361](https://github.com/logseq/logseq/pull/14361)). Both platforms apply
EXIF orientation and embedded ICC-to-sRGB conversion, then generate same-MIME
variants with 1024- and 1600-pixel longest-edge caps without upscaling.
macOS, Windows, and Linux publish the first animation frame on the full
canvas, matching Chromium.
APNG IDAT counts only when it is the first animation frame. Pixels outside a
partial first frame stay transparent. A separate APNG poster and a WebP
animation background contribute zero pixels. The base UUID uses the larger
variant's bytes. Linux retains the original WebP if a required runtime
library is missing.

The public renderer needs to advertise only uploaded variants with verified
widths. This covers original-only clients and files and avoids using a
longest-edge cap as the width of an image with missing dimensions.
The original-image fallback at variant URLs was closed in
[#14346](https://github.com/logseq/logseq/pull/14346) because it could serve
images whose widths differed from their descriptors.

## Outline and titlebar measurements

The macOS SDL3/Metal host and Chromium master (`08b9489e`) rendered the
same isolated outline at 1280 × 960 and 1× scale. The native baseline was
Logseq `1713014344` with LUI `cc9c8b76`. Native PNGs were normalized to
sRGB. Guide and heading layout changes are shared across native platforms.
The CoreText and traffic-light changes are specific to macOS. Linux and
Windows were outside this runtime comparison.

| Sample | Before | After | Chromium master |
| --- | --- | --- | --- |
| Refactor Web nested guide, light sRGB | (242, 241, 240) | (236, 234, 233) | (236, 234, 232) |
| Refactor Web nested guide, dark sRGB | (7, 61, 76) | (11, 74, 90) | (11, 74, 90) |
| Native h2 row / content / heading height | 53 / 49 / 37 px | 54 / 50 / 38 px | 54.125 / 50.125 / 38.125 px |
| Native h2 rule positions in the fixture | y=340 / 477 / 530 px | y=341 / 479 / 533 px | y=341 / 479 / 533 px |
| Native Inter 16px body coverage, light | 881.371 | 1046.345 | 1019.590 |
| Native Inter 16px body coverage, dark | 1234.706 | 1155.762 | 1165.038 |
| macOS traffic-light centers from window top | 26 px | 24 px | — |

Native guides were already painted at the theme color and were 1px wide
at both depths before and after the change. The Web change removes the
extra opacity that the collapse rail applied to the guide. Rail clicks
continued to collapse the selected branch on both hosts and the
disclosure control reopened it.

The h3 row height is 28px in both renderers. Some mixed-heading ink gaps
still differ by 1px.

On the same 1× fixture at Logseq `c5c8318c55`, the classic dark theme left
`--lx-gray-06` unset. Metal and refactor Web previously fell back to
`--ls-border-color` (14, 82, 99). Using the same fallback as the master
`border-gray-06` utility resolved `--ls-quaternary-background-color`
(9, 75, 90). The RGB absolute error against master Chromium dropped from
19,530 to zero across the same 930 rule pixels. In both Metal and refactor
Web, all 2,742 changed pixels were on the three original rule rows, and
the light screenshots were pixel-identical before and after.

Body coverage is the sum of per-pixel opacity estimated against identical
foreground and background colors. The candidate matched Chromium's dark
ink bounds and was 1px narrower in light mode. The macOS atlas approximates
CoreText coverage using a shade bucket and a reference backdrop. Sidebar
foregrounds differ, and the contrast-normalized “Pages” ink coverage moved
farther from Chromium in light mode and closer in dark mode.

At 1×, the macOS window buttons share the 24px center line of the sidebar
and search icons. The alignment held after a resize and relaunch. AppKit
continues to manage the standard controls in fullscreen. After fullscreen
exit, both the baseline and candidate had a 66px gap above the app header.
The candidate kept the buttons aligned with the header in that state.

### Selection across projected outline rows

A 1280 × 960, 1× fixture contained a parent, child, grandchild, and sibling,
with a text property on both the parent and child. Chromium master paints
the selected parent behind its properties and entire visible subtree.
Web and Metal used separate rows and stopped the highlight before the child.
Each projected descendant now paints the selected ancestor's background
from that ancestor's left edge. The fill in a 700 × 86 descendant region
went from zero to 60,200 matching pixels on Web and Metal in each theme.
The fill colors match master at RGB(192, 230, 253) in classic light and
RGB(10, 61, 75) in classic dark. Small corner differences remain where
the projected rows meet and at the bottom of the selection.

In all three clients, extending selection down from the parent chooses
the next sibling while the descendants remain visually highlighted.
Reversing direction contracts the range to the parent, clicking outside
clears it, and selecting the child directly highlights its own property
and grandchild. On Metal, the selected child's indent rail still
collapses its descendants and the arrow expands them again.

### Compact headings and sidebar text

The follow-up compared signed macOS SDL 3.4.20/Metal builds at
1280 × 960 and 1× scale on separate copies of the same outline fixture.
The baseline was Logseq `1050289b09`, and the candidate was
`214a6378d0`. Both native builds used LUI `fc489ea6`. Chromium master
used `08b9489ecf`.

| Sample | Native before | Native after | Chromium master |
| --- | --- | --- | --- |
| H3 row / content / heading height | 28 / 24 / 22 px | 28 / 24 / 24 px | 28 / 24 / 24 px |
| Plain h3 ink bounds (top / bottom, exclusive bottom) | 551 / 570 px | 550 / 570 px | 550 / 570 px |
| Bold word width in mixed h2 / h3 | 95 / 77 px | 98 / 79 px | 98.42 / 78.73 px |
| Ink gaps, light | 23 / 15 / 23 / 11 px | 22 / 15 / 22 / 11 px | 22 / 14 / 23 / 11 px |
| Ink gaps, dark | 22 / 15 / 23 / 11 px | 22 / 14 / 22 / 11 px | 22 / 14 / 23 / 11 px |
| Pages text peak sRGB, light | (68, 68, 68) | (51, 56, 68) | (51, 56, 68) |
| Pages text peak sRGB, dark | (132, 156, 159) | (194, 204, 207) | (194, 204, 207) |
| Pages normalized coverage, light | 180.744 | 180.229 | 158.899 |
| Pages normalized coverage, dark | 197.169 | 214.950 | 159.124 |

Gap order is mixed h2 to h3, mixed h3 to h2, plain h2 to h3, and an
ordinary-text control. Bounds use a 10-channel-value threshold against
the local backdrop. All three h2 rules stayed at y=341 / 479 / 533 px.
The 24px minimum applies to compact block heading carriers (h3–h6).
Chromium refactor measured 23.03125px before and 24px after for
plain and mixed h3 carriers. Its ink gaps stayed at 22 / 14 / 23 / 11 px
in both themes. The raw heading path supplies a pixel length so both
the Web and native layout engines accept it.
Chromium resolves `bolder` inside a weight-600 heading to 900. In a
controlled Chromium refactor run, forcing that run to 700 moved the
mixed h3 ink top down by 1px and reduced the bold word width by 2.61px.
The native bundle includes Inter Black and Black Italic decoded from the
`inter-ui@4.1.1` Web assets.

The Pages label now uses the same theme foreground token as Web. Its
effective peak color matches in both themes after row opacity. Normal
and active states retain 0.8 opacity, and hover raises it to 1.
Clicking Pages opens the list and keeps the active background after
the pointer leaves. The contrast-normalized coverage (the sum of
estimated per-pixel ink opacity) remains higher on macOS and moves
farther from Chromium in dark mode. The SDL compositor paints cached
bitmap masks shaped and rasterized by the platform text backend. On
macOS, the CoreText atlas
uses shade buckets and a reference backdrop, while Chromium rasterizes
and composites text through its browser pipeline. Glyph coverage and
pixel snapping can differ at matching styles, so the remaining gaps
and coverage values describe this fixture at 1×. Linux and Windows were
outside this runtime comparison. See the [Windows host setup guide](../ocaml_host/README.md)
for bundled font registration on Windows.

### Sidebar spacing and glyph coverage

The Pages row now supplies 6px left and 2px right padding through shared
layout properties. At 1×, the macOS Metal icon moved from x=14 to x=18
and the label origin from x=38 to x=42, matching the Chromium reference.
Chromium refactor had applied 0.8 opacity to both the outer link and the
navigation row, giving 0.64 at rest. The navigation row now supplies the
single 0.8 factor, matching Chromium master.

The leading navigation icons now use the label's theme foreground and
apply their own 0.7 opacity inside the row. The refactor Web stylesheet
already gave them both through CSS inheritance and the icon selector.
In the 1280 × 960 SDL/Metal 1× fixture, the sum of absolute sRGB channel
differences against refactor Chromium across the Journals, Flashcards
and Pages icon crops fell from 29,999 to 10,326 in light mode and from
9,986 to 8,819 in dark mode. All 330 light and 324 dark pixels changed
by the native fix were inside these icon crops. The two refactor Web
before/after captures were pixel-identical in both themes.

Legacy Chromium master applied `brightness(0.8)` to dark sidebar SVGs.
The dark crop error against that build rose from 14,469 to 17,748. With
the legacy filter disabled in Chromium, the three Web icon crops agreed
within a total of two channel levels in dark mode. The shared properties
match refactor Web's icon styling in both themes.

With the spacing and opacity correction, the thresholded Pages ink started
at y=203 on Metal and y=202 on both Chromium builds. Screenshot coverage
in light/dark was 180.229/214.950 on Metal, 176.368/211.558 on Chromium
refactor, and 158.899/159.124 on Chromium master. All three had the same
peak text color in each theme. The master and refactor coverage estimates
describe their respective rendered paths.

Recompositing the five Pages glyphs from the native atlas with the scene
foreground, row opacity and backdrop reproduced all 2,352 screenshot
pixels in the two label crops. The masks sum to 180.188 (light) and
215.024 (dark) full-opacity pixels before final output rounding. The
difference in coverage is already present in the native masks for this
sample. The bundled Inter and Web Inter assets have matching glyph
outlines and font metrics. This check covers the label at 1× on macOS.
The CoreText mask generation and bitmap atlas remain in use.

### Sidebar section label foreground

The Navigations, Favorites and Recent labels inherited body text color.
Chromium master uses `hsl(var(--foreground))` for those labels. The
shared view now supplies that token and keeps the 0.5 label opacity.
At 1280 × 960 and 1× on Logseq `7b5c903e28` with LUI `ff1e6b5b`,
all three labels reached the same peak sRGB values as Chromium master
`be949fe7b1` in both renderers. In classic dark mode the peak moved from
RGB(83, 118, 125) to RGB(122, 148, 154). Every changed Metal pixel fell
inside the three labels. The Pages label was pixel-identical before and
after in all four theme combinations.

Both Chromium builds loaded Inter Medium at 12px, but master used
`-webkit-font-smoothing: antialiased` where refactor Web used `auto`.
The raw label crop error against unmodified master rose after matching
the colors. A browser-only control set master's three labels to `auto`.
With crops aligned to each label's bounds, the corrected Web labels
matched that control pixel for pixel. Setting the corrected Web labels
to `antialiased` also reproduced master's original classic light and
dark label pixels exactly. The table reports the sRGB absolute channel
error across the three crops against master with `auto`.

| Theme | Metal changed pixels | Metal before → after | Web before → after |
| --- | ---: | ---: | ---: |
| Classic light | 949 | 22,220 → 19,001 | 9,748 → 0 |
| Classic dark | 1,107 | 79,914 → 21,779 | 74,990 → 0 |
| Blue light | 951 | 22,082 → 19,114 | 9,981 → 0 |
| Blue dark | 1,096 | 26,479 → 23,053 | 5,199 → 0 |

### Native text baseline snapping

The native Logseq host snaps the final glyph baseline to the nearest
device pixel for standalone text, rich text flows and code line numbers.
Previously it snapped toward increasing y. On macOS SDL/Metal at 1×,
the unsnapped Pages baseline was y=213.093. Matching the CoreText glyph
bitmaps to the Metal atlas put the painted baseline at y=214 before and
y=213 after. Chromium's CSS baseline was y=213 at both 1× and 2×. The
first row of Pages ink moved from y=203 to y=202, matching both Chromium
builds. Moving the baseline left the label's per-glyph masks and total
coverage unchanged.

The first mixed h2 and h3 baselines moved from y=330 and y=374 to y=329
and y=373. The corresponding Chromium CSS baselines were y=329 and
y=373.078. The plain h2 baseline moved from y=522 to y=521, and the
plain h3 baseline stayed at y=565. The compact h3 carriers stayed 24px.

| Ink gap at 1× | Metal before (light/dark) | Metal after (light/dark) | Chromium master and refactor (light/dark) |
| --- | ---: | ---: | ---: |
| Mixed h2 to h3 | 22/22 | 22/22 | 22/22 |
| Mixed h3 to h2 | 14/13 | 14/13 | 14/14 |
| Plain h2 to h3 | 22/22 | 23/23 | 23/23 |
| Ordinary body control | 11/11 | 11/11 | 11/11 |

The table counts empty pixel rows at a minimum channel delta of 10 from
the background. It includes the full h3 descenders, which extended past
the heading box in the earlier Metal capture. The remaining dark gap comes
from the mixed h2 edge. At y=447 the maximum channel delta was 39 on
Metal and 2 in Chromium, while both had strong ink at y=448.

### macOS glyph coverage follow-up

On the macOS SDL/Metal 1× fixture, reconstructing Pages and three headings
from the atlas in sRGB matched all 37,730 screenshot pixels across both
themes. Drawing directly with CoreText using the actual foreground and
background still produced the 39-level dark h2 edge at y=447, before
atlas extraction. Chromium was at 2. The build used
[Logseq `113fcf3844`][macos-parity-logseq] and [LUI `7ab3514669`][macos-parity-lui].

In the offline probe, changing both coverage extraction and blending to
linear RGB reduced the edge only to 38 and increased fixed-crop Pages RGB
error against Chromium from 9,515 to 10,390 in light mode and from 11,542 to
11,645 in dark mode. These are sums of absolute channel differences.
Disabling font smoothing removed the edge and increased the error for Pages
and all three sampled headings. A fixed black reference with smoothing
reduced the error for some h2 samples and increased it for dark Pages and
plain h3. The result covers the 1× fixture, with CoreText rasterization and
the bitmap atlas still in use.

[macos-parity-logseq]: https://github.com/logseq/logseq/commit/113fcf3844ff69e7d4eda3c9578e0b9f761e3141
[macos-parity-lui]: https://github.com/logseq/lui/commit/7ab3514669e0eb82b7e3f6e4475b8c6f8b0efba6

#### WebKit comparison and rasterization controls

At 1× on macOS 26.6.2, the Safari system WebKit framework rendered a
snapshot of the Chromium fixture's DOM and styles. Replacing the Web fonts
with the exact Inter TTFs used by Metal produced byte-identical WebKit
screenshots in both themes. With the usual font smoothing, WebKit also
showed the dark mixed h2 edge at y=447.

| Renderer | Pages coverage, light / dark | Dark mixed h3 to h2 gap | Dark h2 edge channel delta at y=447 |
| --- | ---: | ---: | ---: |
| SDL/Metal | 180.229 / 214.950 | 13 px | 39 |
| Chromium `refactor/lui` | 176.368 / 211.558 | 14 px | 2 |
| WebKit, default smoothing | 180.544 / 214.051 | 13 px | 28 |
| WebKit, `-webkit-font-smoothing: antialiased` | 159.244 / 158.336 | 14 px | 0 |

All Chromium comparisons in this section use the `refactor/lui` capture.
The earlier Chromium master Pages coverage was 158.899 / 159.124.

At the captured Metal glyph positions, enabling Core Graphics subpixel
quantization left both mixed h2 masks unchanged. Disabling fractional
positioning kept the dark edge at 39 and increased Pages RGB error against
Chromium to 20,986 / 19,545. Drawing into a transparent sRGB context kept
Pages coverage identical and moved the dark edge to 40. Disabling
antialiasing removed the edge but increased Pages error to 40,899 / 36,560.
The earlier offscreen 2× Metal measurement matched the Chromium gap at
29 device pixels. A real 2× window was unavailable.

At the captured positions, the extra row in Metal comes from the dot of
the 24 px Inter Black `i` in “heading”. At (461, 447), direct CoreText
changes the background RGB (0, 43, 54) to (39, 76, 85). With
the same foreground, background, and glyph positions, toggling
`CGContextSetShouldSmoothFonts` from on to off reduced the maximum edge
channel delta from 39 to 0. The same toggle reduced direct-draw Pages
coverage from 180.724 / 214.375 to 159.493 / 158.300 and increased dark
mixed h2 RGB error against Chromium from 56,574 to 103,611.

On Logseq `678275c473` at 1×, Metal and Chromium 158 used the same heading
line heights (22.08 px for h3 and 33.12 px for h2) and the same 600 and 900
Inter weights. Chromium's baseline positions (429.078 and 467.125 px)
round to Metal's measured device baselines (429 and 467 px). The h2 box
top and height differ by 0.125 px. Both paint the rule at y=479.
Moving the h2 in Chromium from −0.50 to +0.375 CSS px
left its glyph pixels identical. At +0.50 px, the ink moved down one row.

With smoothing enabled, applying Chromium's fractional baseline offsets
in a CoreText replay reduced the dark top-row channel delta from 39 to
19 and kept the gap at 13 px. Moving only the Metal h2 down 0.25 px
produced a 14 px gap at a maximum-channel delta threshold of 10. The shift
increased the sum of absolute RGB channel differences across the h2 from
56,553 to 62,796 in dark mode and from 71,637 to 121,464 in light mode.
These measurements locate the extra ink row in the smoothed glyph mask
at the aligned baseline, so keep the current heading placement.

Keep font smoothing enabled in the macOS [CoreText rasterizer]. This
keeps the 13 px dark ink gap measured with WebKit's default smoothing and
preserves Pages coverage. Logseq's device-pixel baseline rounding is
independent of this rasterization setting. The browsers produce
different reference pixels for the same 1× fixture, so a single output
cannot exactly match both.

[CoreText rasterizer]: https://github.com/logseq/lui/blob/b67b1684693b7af88fac992d069ebb8b43f844df/platform/native/lui_text/lui_text_coretext.c#L1057-L1084

### macOS live resize follow-up

On the same SDL/Metal build, vertical, horizontal and diagonal drags showed
no black edge. A 60 fps recording caught a diagonal drag briefly changing
the title width from 265 to 258 and back to 265 px alongside the sidebar and
outline. The restored 1280×960 screenshot matched the starting PNG
byte-for-byte.

A same-binary comparison scanned three matched drag passes. It measured
ink bounding boxes below grayscale level 105 in fixed crops of the title,
Pages label and outline guide. Relative to the idle capture, a scaling
candidate required a title width change of at least 2 px plus either a
title-top or Pages width/top change of at least 1 px or a guide width
change of at least 2 px. This flagged 3 of 2,222 default frames and 197 of
2,247 frames with a scratch Core Animation transaction-based presentation
path. A crop had no detectable ink in another 463 experimental frames.

One experimental capture still showed a 310 px title at about 655 ms
after mouse-up even though the window was back at 1280×960. Both paths
eventually restored the same idle frame. The experiment was discarded.

A follow-up on Logseq `82cabd1822`, LUI `b67b1684693` and SDL 3.4.20
matched each 60 fps capture to its Metal frame using a marker painted into
the scene. During the drag, SDL's early pixel-size watcher updated
`CAMetalLayer.drawableSize` before the host dequeued the resize events.
Expose and display-link callbacks read current SDL sizes and laid out the
scene during the drag. The main loop dequeued logical and pixel resize
events after mouse-up. Every submitted scene matched its acquired texture
size in the trace.

In one stretch, the captured title grew from 265 to 267 px while the same
1161×893 Metal frame remained visible. SDL and the host had reached
1179×903 by the flagged sample. The next drawable took 36.2 ms to render,
and newer callbacks hit the renderer's busy gate. In the default path,
the queue runs acquisition and rendering before a separate present
command buffer. The async present consumed the drawable before the
callback's synchronous drain, so the drain had no drawable to present.
The ordering hypothesis is that the compositor can apply new window
bounds while still using a drawable for an earlier size. Metal reported
zero `presentedTime` in this VM, leaving the exact compositor latch timing
unverified.

Using the same signed build and three identical pointer trajectories,
the scan flagged 2 of 2,164 held frames on the default path. Routing
callback frames directly through the existing Metal present-and-wait
entry flagged 95 of 2,161. Disabling SDL's early drawable-size update
flagged 3 of 2,172 with the default presentation order. Each path had
zero candidates in 142 post-release samples, and each idle image matched
its start after excluding the diagnostic marker. Neither change was
retained.

#### Resize callback and drawable timing

On Logseq `c9d014ec38`, LUI `b67b1684693` and SDL 3.4.20, an instrumented
signed build correlated SDL event-watch and dequeue timestamps, store and
layout revisions, paint and drawable IDs, and AppKit model and presentation
layer samples. SDL's event watch ran within 0.002 ms at p95. The six
resize events observed at dequeue arrived after release, 92–105 ms after
their event timestamps. During the drag, resize callbacks used current
SDL sizes and layout invalidations advanced without a store revision change
across the flagged frames.

Capture 1690 shows the 1174×900 scene and matching Metal frame 1692.
Relative to that frame's queue timestamp, Metal acquired its drawable at
+0.68 ms, encoded present at +0.94 ms, and completed GPU rendering at
+4.54 ms. SDL reported 1179×903 at +3.64 ms and 1182×904 at +16.73 ms.
AppKit sampled both layer bounds at 1179×903 at +16.01 ms. Capture 1690 at
+30.19 ms still showed frame 1692 and a 263 px title between two 265 px
samples. The presented-handler event carries a zero `presentedTime` in this
VM, leaving the exact compositor latch ordering unobserved.

In the longest synchronous drain, the callback waited 17.6 ms, almost all
of it for the queue's `nextDrawable`. Async present took the drawable before
the drain ran. For the three matched diagonal runs below, pointer offsets
are the maximum right and bottom AppKit window-frame deviations from the
2 px corner grab offset during movement. The corresponding p95 offsets
were 3 and 2 px in all three runs. The baseline model and presentation
layers also differed by up to 8 px in width and 5 px in height.

| Path | Held scaling candidates | Scene/texture mismatches | Max pointer offset, right / bottom |
| --- | ---: | ---: | ---: |
| Default | 2 / 2,146 | 0 / 2,385 | 42 / 24 px |
| Skip synchronous drain | 29 / 2,178 | 1,667 / 2,415 | 6 / 3 px |
| Skip drain and disable SDL's early drawable-size update | 19 / 2,166 | 0 / 2,413 | 8 / 4 px |

With the drain removed, SDL updated the drawable between queue and
acquisition. For example, frame 46 queued at 1236×935 and acquired
1233×933 about 7 ms later. The renderer owned drawable sizing when the
SDL update was disabled and the mismatch disappeared. The remaining
scaling candidates are consistent with reuse of a drawable at changed
window bounds. A separate, wider diagonal drag on the default path
flagged 14 of 2,168 samples with every scene/texture pair matching.

Fast single-axis drags changed width by 408 px or height by 260 px with
each stroke taking about 0.4 seconds. In the 60 fps comparison, two
drawable slots flagged 2 of 351 horizontal and 0 of 358 vertical samples.
Three slots flagged 188 of 357 and 115 of 357, respectively, with matching
scene/texture dimensions in both runs. The vertical scan requires the
title-to-guide and title-to-Pages spacing to shift in the same direction.
Either spacing must also change by at least 2 px, or the title height must
change by at least 1 px. Drain wait p95 rose from
7.9 ms to 10.2 ms with three slots. After release, all six runs had zero
scaling candidates. The moving right/bottom interior strips and center
of the light fixture had zero black-background candidates (at least half
the crop below grayscale level 43). The reported black background remains
unreproduced in these regions. None of the tested changes was retained.

#### SDL version guard follow-up

On Logseq `678275c473` and LUI `b67b1684693`, signed arm64 builds paired
the same host code with SDL 3.2.30 and 3.4.20. The 3.2.30 path retains
SDL's drawable-size watcher and the synchronous drain. On 3.4.20 the
host disables the watcher, leaves drawable sizing to Metal, anchors the
layer contents at the top left over the theme clear color, and skips
the drain. At 1×, each held pass repeated the same corner drag six times
with 408 px horizontal and/or 260 px vertical travel in about 0.4 s
per stroke. The 60 fps scan counted these scaling candidates.

| SDL and theme | Horizontal | Vertical | Diagonal |
| --- | ---: | ---: | ---: |
| 3.2.30 dark | 4 / 345 | 0 / 353 | 0 / 354 |
| 3.2.30 light | 0 / 353 | 0 / 352 | 1 / 352 |
| 3.4.20 dark | 0 / 346 | 0 / 353 | 0 / 358 |
| 3.4.20 light | 0 / 354 | 0 / 357 | 0 / 353 |

The horizontal dark candidates on SDL 3.2.30 had a 267 px title against
the 265 px reference. The light diagonal candidate had a 272 px title.
The right, bottom and interior scans found no black candidates using a
50% crop-area threshold below grayscale level 18 (dark) or 43 (light).
The 427 post-release samples had no scaling candidates, and all four runs
returned to identical idle pixels at 1280×960.

During diagonal movement, the p95 right and bottom deviations from the
2 px corner grab offset were 45/29 px on 3.2.30 and 34/22 px on 3.4.20 in
dark mode, and 46/29 px and 45/28 px in light mode. These compare each
posted drag position with the immediately queried WindowServer bounds.
They include input dispatch delay and are distinct from the in-process
AppKit timing samples above. The runs validate the bundled runtime's
scaling behavior on this fixture. They do not isolate the remaining
edge lag to a particular stage of the compositor pipeline. Retina and
cross-display resizing remain untested.

#### Fast diagonal pointer-to-edge timing

The timing audit used Logseq `70df5ab246`, LUI `b67b1684693` and
SDL 3.4.20 on the 1600×1200 1× macOS VM. Each run posts 876 drags over
two six-cycle passes using the diagonal stroke above. A per-process
CGEvent tap marks input routing, a
4 ms probe samples the cursor and WindowServer bounds, and a full-display
ScreenCaptureKit stream samples the composed window against a contrasting
background at up to 60 fps. An empty resizable AppKit window serves as a
reference. The two traced Logseq runs tag scenes with an on-screen Metal
frame ID. Four runs of the same signed Logseq build disable the trace.

| Edge difference, p95 right / bottom in px | AppKit reference (2 runs) | Logseq trace off (4 runs) | Logseq traced (dark / light runs) |
| --- | ---: | ---: | ---: |
| Cursor to AppKit model | 23 / 15 | — | 12 / 8 in both |
| Cursor to WindowServer bounds | 23–33 / 15–21 | 34–45 / 22–29 | 44 / 28 in both |
| Cursor to captured edge | 45–46 / 29–30 | 56–57 / 36 | 57 / 36 and 56 / 36 |
| WindowServer bounds to captured edge | 23 / 15 | 23–33 / 15–21 | 24 / 16 and 23 / 15 |
| Drawable size to captured edge | — | — | 13 / 9 and 23 / 14 |

Edge differences are absolute and remove the 2 px grab offset. The probe
sample nearest each screen frame supplies the cursor and WindowServer
observations. Timing pairs use the same requested dimensions within a
stroke whenever the stage exposes dimensions. Coalescing and sampling
mean only 187–215 of the 876 drags in each traced/reference run have an
exact size match in the captured frames. Each p95 describes its own
matched sample set.

| Timing, p95 in ms | AppKit reference | Logseq traced dark / light |
| --- | ---: | ---: |
| CGEvent timestamp to target routing tap | 0.56–0.63 | 0.26 / 0.25 |
| Routing tap to SDL logical resize watch | — | 9.71 / 9.56 |
| SDL watch to AppKit resize notification | — | 0.04 / 0.04 |
| SDL watch to host resize callback | — | 6.37 / 7.96 |
| Host paint start to scene submit, including layout | — | 9.93 / 9.52 |
| Scene submit to Metal queue | — | 0.72 / 0.69 |
| Metal drawable acquisition | — | 13.14 / 12.82 |
| Render command commit to GPU completion callback | — | 3.33 / 3.13 |
| Metal present command commit to frame ID in capture | — | 32.77 / 32.79 |
| AppKit resize notification to sampled WindowServer bounds | 10.95–21.24 | 28.46 / 29.89 |
| Sampled WindowServer bounds to captured edge | 28.61–28.75 | 30.77 / 30.97 |

The SDL watch ran within 2 µs p95 of the SDL event timestamp. The host
painted during the drag with no live resize dequeues in its main loop.
Measured layout passes within the visible paints took 1.96 / 1.86 ms p95.
In one dark shrink frame, the cursor and AppKit model already indicated
1126×862 and WindowServer reported 1148×876. The screen still showed
1170×890, and its tagged Metal drawable was also 1170×890. A 44 / 28 px
gap existed with content and visible window size in agreement.

The largest observed edge lag in the Logseq trace builds after AppKit
has registered the new size. The empty AppKit window also exhibits
substantial lag and gives a platform reference for the delay between
WindowServer bounds and the captured edge. Logseq exhibits an additional
visible gap under this fixture, with measurable time in paint and drawable
acquisition. These stages overlap window updates, and the source of the
extra gap remains unisolated. All 1,710
Metal presented handlers reported a zero `presentedTime`. The capture
timestamp identifies the sampled frame and leaves the exact WindowServer
latch time and physical display time unresolved. The four trace-off runs
returned to pixel-identical idle screenshots. No measured production
improvement emerged from this audit.

## Additional runtime smoke results after the fixes

Passed:

- Shift-Tab outdent.
- Multi-block selection and selection toolbar.
- Plain multi-block copy/paste preserving nested structure.
- Block drag/drop is validated on the Linux SDL host: 6/6 correctly aimed end-drop drags reordered — including the first attempt after page load, slow/fast variants, and direct jumps — with the drop indicator visible while held. The earlier end-drop failure could not be reproduced and is most consistent with automation hit precision: a negative control starting on block text instead of the bullet/gutter produces selection rather than a drag (`editor_keys.ml` arms drags only from `.bullet-container`), though the original failed gesture was not itself captured.
- Block zoom through bullet click.
- Cmd+Enter TODO cycling.
- Property picker/editing, with confusing intermediate commit/display feedback.
- `#Task` table opening and Status cell editing from `Doing` to `Done`.
- Direct Unicode rendering/input for `😀` and `中文` (this is not real IME composition proof).
- Default macOS NSMenu smoke, including `View → Toggle Left Sidebar`.
- `LOGSEQ_NATIVE_MENUS=0` overlay-menu smoke, including block context menu → `Open in sidebar`.
- Import SQLite picker plumbing through file selection; an intentionally invalid SQLite file reached the expected `Import failed` validation.
- Export EDN save-panel plumbing and file writing.
- The latest paired audit found the native Flashcards review matrix passing for the tested cards/actions, the Export dialog choices matching web, EDN export succeeding, and cmdk theme/wide-mode/settings/flashcards commands passing. Graph View remains intentionally classified as a shared product gap because `g g` is inert in both native and the `refactor/lui` web app.

Uncertain or caveated:

- Property value commit/display feedback is confusing in both apps; the value eventually appeared, but the exact commit timing/gesture needs product-level UX review. Named property picker anchoring is fixed in this branch: native waits for asynchronous block measurement before choosing the picker position, so priority/status pickers open below the block like web instead of falling back to a centered modal. Real macOS validation passed for anchored priority selection and preserved the generic centered Add Property dialog.
- Search palette footer text may differ because tips are randomized per mount; do not treat the original footer-text difference as a defect without a controlled comparison.
- The sampled dark Chromium master search row applies 0.6 opacity to the whole row. Current Web and native render the row at full opacity. The search selection color comparison uses current Web's rendered colors.
- Chromium master scales the search-only clear button to a 24px box and its X icon to a 13.5px box. Current Web and native use a 32px button and a 16px icon box. The X has a 10×10 visible pixel footprint in all three at 1×.
- `Copy page URL` remains desktop-only and copies the internal graph/page URL rather than a published public URL.
- Quick-add focus/draft edge case after closing Help while quick add was open remains low-confidence and convoluted.
- The web run exposed a separate modal-close regression: after closing quick add with Escape, an inert/invisible layer appeared to intercept sidebar clicks until reload. This is a web issue, not a native parity gap.


Follow-up runtime results:

- Code-block slash-command focus is fixed in this branch: native now installs the textarea-backed code-editor focus provider, so choosing Code block focuses the mounted editor and immediate typing lands without an extra click. Real macOS validation also preserved ordinary editing focus, middle/blank hit testing, and Escape blur. Code blocks now use CodeMirror ML; remaining richness gaps are limited to folds/decorations and catalog-documented dialect differences.
- Passed on Linux: WAV/MP3 playback, pause, seek, and live time/progress repaint render through native media controls in an isolated graph. MP4/H.264 continuous playback passes after slaving the pipeline to the system clock; the earlier stall was the frozen PulseAudio clock on the headless validation host, not a decoder problem. Remaining caveat: MP4 playback startup took about 2–3 seconds in the headless PulseAudio validation VM; the Windows platform backend remains unimplemented; macOS video plays visually through LUI media and its audio track is now routed through the merged AVPlayer-backed transport; physical audible output remains unverified on the headless validation host.
- A macOS VM with no Core Audio output device imported a valid eight-second PCM WAV byte for byte. Standalone AVFoundation opened the same file and decoded PCM. Its output node reported zero channels at 0 Hz, and starting AVAudioEngine failed with code 560227702 (`canPerformIO`). The native player now distinguishes missing media files, load failures, and unavailable audio output. When output is unavailable, the audio engine reports that condition before attempting to decode the file.
- Failed: custom CSS text entry accepted `body { background: red !important; }`, but no visual change occurred.
- Passed with caveat: block context-menu ArrowDown/Enter opened `Open in sidebar`. The later ArrowLeft/ArrowRight, Shift+Tab, and repeated-Tab failures in this bullet were historical pre-fix results; they are superseded by the fixed context-menu keyboard row above. Restoration of the previously focused element is fixed; deeper non-picker nested-list traversal is validated for the single level this surface exposes (see the context-menu keyboard row).
- Failed before later fixes: math remained raw `x^2` and calculator showed only a shell without evaluation; both results are superseded by the fixed rows above. The later macro matrix also superseded the initial `{{youtube abcdef12345}}` probe: macro parsing is shared, shell geometry/warning/icon visibility fixes are runtime-verified, and provider playback itself is covered by the embedded-video row.
- Passed: fixed caret placement, quick-add autocomplete/slash layering, compact context menu, open panels, and save-panel presentation remained working in the follow-up run.
- Passed on macOS: Markdown directory import completed through the real native directory picker in an isolated graph. Imported journal/page content, nested blocks, page links, search results, and a copied image asset were visible; the copied asset exactly matched the fixture bytes. Caveat: immediately after the picker closed, the first automated graph-name typing did not land until the input was clicked, matching the existing focus-transition caveat.
- Linux same-process structured nested copy/paste passed. While the source app stayed alive, X11 exposed `text/plain`, `text/html`, and `application/logseq`. After it exited, the selection owner disappeared and all formats became unavailable in the environment without clipboard-manager/SAVE_TARGETS persistence. Cross-application paste after source exit remains unverified on a desktop with a clipboard manager.
- Linux table controls: objectively validated on the SDL host with direct db-worker fixtures and hit-node-confirmed input. Sort direction passes (owner ascending Alice/Alice/Bob/Carol/Carol, descending reversed), filter apply/clear passes (`rating=high` narrowed 4 rows to 2 and deleting the clause restored all 4), and grouping by rating clusters rows under the expected group headers. No product failure found.

## macOS editor vertical selection

In a focused block with text `abc def\nsecond line\nthird line`, start at
UTF-16 offset 3 and press Command+Shift+Down twice, then Command+Shift+Up.
The ranges below are UTF-16 start and end offsets.

| Runtime | First Down | Second Down | Up |
| --- | --- | --- | --- |
| Signed native SDL/Metal `7f58e39365`, LUI `76142bb7` | `[3, 30)` | `[3, 30)` | `[0, 3)` (`abc`) |
| Hosted master `b9db415864`, Chrome 158 on macOS | `[3, 3)` | `[3, 3)` | `[3, 3)` |
| TextEdit on the same Mac | `[3, 30)` | `[3, 30)` | `[0, 30)` (entire text) |

Hosted master prevented the default action for all three keydowns in two
runs. Its macOS shortcut map binds these chords to moving blocks. Plain
Shift+Down selected `[3, 11)`, confirming that the focused textarea could
extend a selection. In a separate comparator, setting the textarea selection
to `[3, 30)` forward and sending Command+Shift+Up left that range and the
rendered block order unchanged. Moving across an eligible sibling was
untested. The hosted replay used the demo graph in an existing Chrome profile.

The master comparison leaves the intended native reverse-selection behavior
open. [Runtime evidence](https://app.devin.ai/sessions/080ddc2ca5e04e0e9b04ce829fb74951)

## Surfaces that appeared parity-passing in runtime comparison

- Fresh journal home/startup layout, allowing for host chrome and intentional desktop deltas.
- Left sidebar open state, navigation sections, Favorites/Recent structure, graph selector menu.
- Search palette structure and Journal search results.
- Right-sidebar open state and Contents/Help tabs after the disclosure fix.
- Settings dialog structure, General and Editor panes, theme thumbnails, and dark-theme switching.
- Tag page/table rendering.
- All Pages and All Graphs tables/routes.
- Import surface/options.
- Empty Flashcards state.
- Help menu and Handbook content.
- Once a native editor was genuinely focused: ASCII typing, `é`, Enter/new block, Tab indent, Escape commit, undo, and redo.

## Recent follow-up fixes

- Native Cmd+K keyboard activation now matches master's reviewed core flow. Enter opens the highlighted result, Shift+Enter opens it in the sidebar, modified Enter keeps search-sidebar behavior, and staged Escape clears state before closing. Result navigation also waits for nonzero target geometry before revealing a block, and a restored query is selected so typing replaces it. Signed macOS validation covered Enter, pointer activation, offscreen block reveal/selection, Shift+Enter, Cmd+Enter, and staged Escape. Merged in [#14568](https://github.com/logseq/logseq/pull/14568), [#14570](https://github.com/logseq/logseq/pull/14570), and [#14574](https://github.com/logseq/logseq/pull/14574).
- Keyboard deletion or cutting of selected blocks now opens the previous visible block at its end, matching master. Single-block bullet-menu Delete and Cut intentionally keep the previous block in read mode, also matching master. Merged in [#14569](https://github.com/logseq/logseq/pull/14569).
- Readonly double/triple clicks that arrive while native is replacing the block with its editor surface are replayed at the resolved caret. Real Linux validation covered word selection across hidden markup, moved multi-clicks, triple-click line selection, and ordinary single-click caret placement. Merged in [#14554](https://github.com/logseq/logseq/pull/14554).
- Windows bitmap-only clipboard data, including Print Screen's `CF_BITMAP`, is converted through WIC and pasted as a graph PNG while registered PNG bytes keep priority. Packaged Windows validation showed pixel-identical paste and cold-restart persistence. Linux system appearance now follows the desktop color scheme, and the Linux window icon uses the existing libpng decoder so it works with SDL 3.2 and 3.4. Merged in [#14571](https://github.com/logseq/logseq/pull/14571), [#14563](https://github.com/logseq/logseq/pull/14563), and [#14573](https://github.com/logseq/logseq/pull/14573).
- PDF text selection remains active when the automatic selection menu is disabled, and pressing the PDF surface releases text-field focus so Cmd+C copies the selection. Signed macOS validation matched hosted master copy behavior after a Finder-populated drag; Escape intentionally clears native selection while master leaves it copyable. Merged in [#14575](https://github.com/logseq/logseq/pull/14575).
- HTTPS audio players on macOS participate in keyboard focus and support the shared WebKit transport keys, including seeking and outline PageUp/PageDown scrolling. Signed macOS validation covered Tab/Shift+Tab, paused seeking, mouse seeking, and scrolling. Merged in [#14578](https://github.com/logseq/logseq/pull/14578).
- Search and menu visual geometry now use Web-sized icons, correct shortcut-tip spacing, and typed 2px search-result horizontal insets. Signed Cocoa and Metal validation compared light/dark pixels and keyboard activation with Chromium Web. Merged in [#14576](https://github.com/logseq/logseq/pull/14576), [#14579](https://github.com/logseq/logseq/pull/14579), and [#14583](https://github.com/logseq/logseq/pull/14583).
- Pinned-table keyboard focus now distinguishes grouped rows from flat rows. Physical Tab and arrow navigation reveal clipped cells across the full flat-table viewport while grouped rows preserve the pinned-strip boundary and originating duplicate group. Signed macOS and Chromium validation covered narrow flat tables, pinned occlusion, repeated rows, and focus-ring cleanup. Merged in [#14565](https://github.com/logseq/logseq/pull/14565).
- Native Cmd+K file search now includes graph files such as custom and publish configuration files while excluding Markdown content files, and Windows native blocks accept Shift+Insert paste unless a custom key binding cancels the keydown. Signed macOS and packaged Windows validation covered result activation, custom-binding cancellation, normal paste, and PNG-only paste. Merged in [#14585](https://github.com/logseq/logseq/pull/14585) and [#14582](https://github.com/logseq/logseq/pull/14582).
- macOS PDF phrase search now finds phrases that wrap across adjacent lines without changing the original UTF-16 highlight offsets. Signed macOS validation covered the wrapped query, per-line highlights, Find Next, same-line phrases, and Match case. Merged in [#14586](https://github.com/logseq/logseq/pull/14586).
- Linux X11 webview overlays keep their full layout viewport while X11 window shapes clip painting and pointer targeting to the visible intersection. Packaged X11 validation passed pixel-exact partial clipping at 100% and 110%, click routing inside and outside the shape, hide/reveal, and clean shutdown. Merged in [#14587](https://github.com/logseq/logseq/pull/14587) with [lui#506](https://github.com/logseq/lui/pull/506).
- Native Search text selection now uses the Web theme colors in light and dark modes, including selection replacement and cancellation behavior. Signed Cocoa and Metal pixel validation matched Chromium Web. Merged in [#14589](https://github.com/logseq/logseq/pull/14589).
- macOS self-drawn asset players have a per-player **Mute** control. In Chromium, the same WAV and MP4 fixtures toggled `HTMLMediaElement.muted` while their clocks advanced, both on `refactor/lui` at `f1e0dd3471` and on master at `be949fe7b1`. Master's [audio and video control implementation](https://github.com/logseq/logseq/blob/be949fe7b1/src/main/frontend/components/block.cljs#L495-L546) was unchanged through `2ccc54b0c0`. The signed SDL3/Metal baseline at `f1e0dd3471` played the local MP4 and the WAV through its cleartext HTTP path with no mute action. The macOS fix adds a trailing accessible button. In the same fixture, mouse and keyboard activation changed each player's mute state independently while playback advanced, mute survived pause and resume, and seeking left mute state alone. Physical audio output and the local WAV engine could not be tested because the VM had no Core Audio output. The scope is mute and unmute on macOS. Browser volume sliders and Linux or Windows self-drawn player controls are outside this result.
- Assets and Tasks navigation uses the `:block/uuid` of `:logseq.class/Asset` and `:logseq.class/Task`, matching [master's UUID routes](https://github.com/logseq/logseq/blob/be949fe7b1/src/main/frontend/components/left_sidebar.cljs#L342-L354). On `31ab0d60af`, both Chromium and macOS SDL3/Metal resolved the Assets click by title to the separate `:logseq.property/asset` entity. On macOS its **+ New** opened the property object's editor. With the fix, both apps opened the class pages and highlighted the corresponding sidebar items. On macOS, Assets **+ New** and ordinary `/upload` each opened the system file picker. The shared UI regression clicks both links and checks the resulting UUID routes.
- Native table title drag selection now starts from the left padding. In a Task table Name cell on macOS SDL/Metal, the same drag left the selection collapsed on the baseline and selected from the first character after the fix. Native hit-path regression coverage passed at 1x and 2x. Merged in [#14257](https://github.com/logseq/logseq/pull/14257).
- Dispatching a command while the command palette is closed now preserves the saved search. The shared UI regression closes Commands mode, dispatches a command, and reopens search. Merged in [#14254](https://github.com/logseq/logseq/pull/14254).
- Native block editor carets now clip to each enclosing scroll viewport. On macOS SDL/Metal the title bar stayed clear while the editor was scrolled away. Scrolling back restored the blinking caret and typing. Merged in [#14252](https://github.com/logseq/logseq/pull/14252).
- Shortcut punctuation now uses the typed character when the stroke has a binding. Unbound punctuation can fall back to the physical key code. An explicitly removed default character binding stays removed. Regression coverage includes AZERTY `mod+;`, German `shift+/`, Russian bracket and slash positions, and custom chord continuations. Merged in [#14255](https://github.com/logseq/logseq/pull/14255).
- The experimental Windows x64 SDL3 host and package now include the native SQLite worker, runtime DLLs, PDFium, and the WebView2 loader. Package `e3de82ca08` passed clean window shutdown, graph creation through UI Automation, persistence of an edited journal block after a cold restart, and Search Invoke and `SetValue`. Earlier packages verified graph and PDF popouts, rich block clipboard, JPEG orientation, and Windows folder-picker import. Merged in [#14244](https://github.com/logseq/logseq/pull/14244).
- Windows block edit entry merged into `refactor/lui` in [#14273](https://github.com/logseq/logseq/pull/14273), using [LUI #461](https://github.com/logseq/lui/pull/461). The final Windows Server 2022 test used Logseq `0969ab9` (same source tree as merge commit `9a20951c0f`) and LUI `c911ab98`. An external UI Automation client invoked an editable block, focused a writable Edit control with visible bounds, updated it through `ValuePattern.SetValue`, and confirmed persistence after a cold host and worker restart. The host exited normally. The test cleaned up the detached worker separately. Link-only edit entry is covered by [#14295](https://github.com/logseq/logseq/pull/14295).
- Windows editor text and selection merged in [#14284](https://github.com/logseq/logseq/pull/14284) as `2127505dc2`, pinning merged [LUI #466](https://github.com/logseq/lui/pull/466) at `0a47d982`. On the final clean Windows package (`ef197ca7a9` / `0a47d982`), an external UI Automation client mapped a point inside `W` to UTF-16 offset 12 on its visual line and a point inside `l` on the next line to offset 15. The visual edges of Hebrew `ב` mapped to offsets 6 and 5. An earlier clean package (`58bbcfc191` / `7fd8d81d`) verified managed text and selection events, and `9950d9c536` / `b0a36a3c` covered broader text-range navigation and cold persistence. Read-only event delivery was covered by provider fixtures. Live read-only events remain unverified; production native IME composition is covered by [#14305](https://github.com/logseq/logseq/pull/14305) below.
- Windows link-only edit entry merged in [#14295](https://github.com/logseq/logseq/pull/14295) as `52e59af0f6`, using [LUI #469](https://github.com/logseq/lui/pull/469) at `cc9c8b76`. On the final clean Windows package (`5410c81937` / `cc9c8b76`), an external UI Automation client navigated a link-only block through the link's default Invoke action, invoked the separate nonfocusable **Edit block** companion control, typed in the resulting editor, and confirmed persistence. ControlViewWalker found the companion beside the hyperlink, and negative mixed-content cases did not expose it. Narrator scan mode reached and activated the companion twice on merged `55ea57e859`. Spoken output remains unverified because the validation VM had no audio endpoint.
- Windows keyboard entry merged in [#14364](https://github.com/logseq/logseq/pull/14364). Tab reaches the hyperlink. Shift+F10 or the Application key opens and focuses a one-item **Edit block** menu. External UI Automation verified that Enter and Space can open the original block source after the pointer leaves the menu. Space activates on release without inserting a space. Escape and Tab dismiss the menu and restore keyboard focus to the hyperlink.
- Packaged Windows revalidation on Logseq `556f86fa0a` with LUI `b6f7f00f` confirmed both keyboard shortcuts, writable UI Automation Edit focus, and persistence after typing, blur, and reopen. Enter did not activate the external Markdown hyperlink on that build. On packaged Logseq `ce944cda70`, Enter generated exactly one request for links both alone and surrounded by text. The Edit block menu and ordinary editor Enter still worked. [Windows runtime evidence](https://app.devin.ai/sessions/978d91b67ac346efb4ea87a40102afc2?testRecording=cd0bd74c-7c1d-4e5a-a02b-124812d96b8c)
- On macOS SDL/Metal, [#14274](https://github.com/logseq/logseq/pull/14274) added VoiceOver's **Edit block** action for blocks that contain a single link. On PR head `426d1a8350`, VoiceOver listed **Edit block**, invoking it focused the original Markdown, and adding ordinary text removed the action while preserving standard link activation. A separate navigation retest used the same isolated page-link fixture before the merge (Logseq `624475ed8a`, LUI `c911ab98`) and at the merge (Logseq `6f74a9af6e`, LUI `ae2353d7`). With the Quartz hover preview open and VoiceOver focused on the source AXLink, one VO+Space left the preview open and the journal route unchanged on both builds. After moving the pointer away to close the preview, VO+Space opened the target page on the merged build. The pre-merge build stayed in the journal. [Runtime evidence](https://app.devin.ai/sessions/080ddc2ca5e04e0e9b04ce829fb74951)
- The macOS hover-preview accessibility fix merged as `55ea57e859` in [#14298](https://github.com/logseq/logseq/pull/14298). On the tested SDL/Metal PR head `f765ad4c` with LUI `0a47d982`, both VO+Space and direct AXPress on the source AXLink opened the full Quartz page and closed its hover preview with the pointer held in place. In the same isolated graph on baseline `7fa9d06a` with the same SDK, the preview covered the source link's center and the host's pointer hit test dropped its AXPress. Chromium on `7fa9d06a` opened the preview below the source and navigated through VO+Space on retry, direct AXPress, and Enter. Chromium on master `08b9489e` also opened the preview below the source and focused the preview's AXGroup. The source anchor lacked an href and exposed no source AXLink for the equivalent AXPress. On both tested native revisions, accessibility navigation with the preview closed lost uncommitted page-title drafts. [Runtime evidence](https://app.devin.ai/sessions/080ddc2ca5e04e0e9b04ce829fb74951)
- The title-draft result above predates [#14310](https://github.com/logseq/logseq/pull/14310), which made page-reference navigation wait for the active title commit through `Page_ops.after_title_edit`. On strict-signed SDL/Metal Logseq `0311a47f48` with LUI `b6f7f00f`, independent isolated runs began with the preview closed, a focused title editor, and a draft absent from SQLite and its WAL. Direct AppKit AXPress and VoiceOver VO+Space each activated the original page-reference link. Go Back reopened the source with its new title, and both titles were stored under the original page UUID after worker shutdown. A brief “no action available, link” caption followed successful VO+Space navigation.
- Windows native inline IME composition merged in [#14305](https://github.com/logseq/logseq/pull/14305) as `199fcd3149`. The exact packaged candidate `ac879ee7ed` with LUI `cc9c8b76` passed Microsoft Japanese IME inline preedit, candidate placement at a wrapped caret, cancellation, blur, and single insertion of printable keys and commits. External UI Automation verified the committed text and both read-only transitions. Explicit `SDL_IME_IMPLEMENTED_UI` launcher settings still take precedence. On the merged build, giving the iframe fixture a measurable parent mounted its WebView2 overlay. The hosted textarea passed Japanese IME preedit, candidate placement, and single insertion of ASCII and the IME commit.
- First-click focus in cross-site iframes remains an open Windows WebView2 issue. In clean packaged Logseq `b2945114d0` with LUI `b6f7f00f` and WebView2 Evergreen `158.0.4370.45`, the first click from the native editor placed the caret in the iframe textarea. The textarea blurred before mouse-up, UI Automation reported focus on the document, and the next keystroke reached the page body. The second click retained focus on the Edit element and typed in the textarea. [Packaged runtime evidence](https://app.devin.ai/sessions/978d91b67ac346efb4ea87a40102afc2?testRecording=696e5c84-fdae-4d85-b63e-6f4dbc7096e8)
- The loss also reproduced in a plain Win32 WebView2 host. The same-origin iframe and direct-navigation controls passed there. Desktop Edge on the same reported version and the Electron version pinned by master both passed the cross-site first click. A queued WebView2 controller `MoveFocus` returned `S_OK` while the packaged textarea still blurred. Earlier dispatch yielded inconsistent results in the standalone host. The browser-internal focus transfer remains unresolved. [Standalone runtime evidence](https://app.devin.ai/sessions/978d91b67ac346efb4ea87a40102afc2?testRecording=e7e886ab-b9ba-4e1c-8791-6c1d448d3a7d)
- Linux AT-SPI block edit entry merged as `01efaf2440` in [#14275](https://github.com/logseq/logseq/pull/14275), using [LUI #463](https://github.com/logseq/lui/pull/463). The final PR head `e9884e8613` passed Ubuntu and macOS CI. The Linux native build, host tests, and 24 focused LUI bridge tests also passed. In isolated SDL/X11 graphs, a pyatspi client activated an ordinary block and a plain-text heading, and keyboard edits persisted to the correct blocks. Date and tag labels and zero-width placeholders retained their static text interfaces. A separate libatspi probe observed the Action interface change on the same object across enable and disable transitions.
- Linux block-editor Text and EditableText merged as Logseq `2a7d414b15` with LUI `687d9d6b21`. The isolated Xvfb and private D-Bus run verified Unicode ranges, hard and wrapped lines, visible geometry, caret, selection, all six EditableText operations, and interface changes on the same object after blur and focus. Partial edits inside a collapsed reference were rejected. Literal `[[` survived, native typing replaced an AT-SPI selection, and an immutable SQLite read verified the saved text in the source block. Hardware-backed Wayland and real desktop IME remain unverified. [Logseq #14280](https://github.com/logseq/logseq/pull/14280) · [LUI #464](https://github.com/logseq/lui/pull/464)
- Linux AT-SPI exposes **Edit block** for single-link blocks after Logseq `b2831190b5`. The isolated Xvfb and pyatspi run verified default activation, action ordering, and editor focus with persisted edits for the original blocks. The action disappeared after adding text around a link. The focused Linux build and host tests passed on PR head `346d6573fd`, which pins LUI `fffd1391c5`. The runtime SDK candidate had the same source tree as that pin. [Logseq #14287](https://github.com/logseq/logseq/pull/14287) · [LUI #467](https://github.com/logseq/lui/pull/467)
- On the post-merge Linux X11 host, a full Logseq Cloze answer passed pyatspi unchecked→checked→unchecked while preserving independent activation of a nested page link and a graph-relative PDF asset. In the same fixture, an absolute `file://` PDF link failed through both AT-SPI activation and pointer input.
- The absolute local PDF fix merged as `8ba408048b56` in [#14300](https://github.com/logseq/logseq/pull/14300). In the isolated Linux SDL3/X11 PR validation, plain, percent-encoded, and `localhost` file URIs rendered page 1 through both pointer input and AT-SPI activation. The graph-relative control rendered before and after the fix. The absolute PDF supported zoom and page navigation. At that revision, annotation controls required a backing graph asset; [#14318](https://github.com/logseq/logseq/pull/14318) added a registration flow that can create that backing asset for an absolute local PDF.
- Absolute local PDF annotation registration merged as `d21085bd72` in [#14318](https://github.com/logseq/logseq/pull/14318). Native reuses an existing external asset for equivalent local references, including Electron's asset-protocol wrapper. After registration it navigates to the asset page so master-compatible text and area annotations can be created and reopened. Linux SDL/X11 validation passed cold-start reopen, deduplication, Electron-wrapped URLs, encoded filenames, text and area highlight creation, and annotation-link navigation.
- Native Create asset offers editable title and URL fields with the current PDF as the default and a platform file picker for choosing another PDF. The form accepts readable local PDFs by absolute path or file URL. The graph Asset links to the original file.
- Focused Wayland WPE embeds receive SDL text input after [Logseq #14270](https://github.com/logseq/logseq/pull/14270) and [LUI #460](https://github.com/logseq/lui/pull/460). The merged path passed under software Weston with injected SDL events. Hardware-backed Wayland and event ordering with a real desktop IME remain unverified.

## macOS clipboard and local media validation

These checks used isolated DB graphs in the macOS SDL/Metal host and
isolated profiles for the `refactor/lui` Chromium comparison.

| Path | Observed result |
| --- | --- |
| External Markdown paste on macOS | A three-level list, a page link, and a `[[UUID]]` reference to an image were preserved. One Undo removed the pasted tree and restored the original blank block. |
| Same-graph block copy on macOS | Same-window and cross-window paste preserved nested blocks, page and image references, a numeric property, a checkbox, multiple text values, and a page-reference property. The fixture kept its Doing status and Task tag. The cross-window paste was undone and repeated, then verified after restarting the host and worker. |
| Image, video, and audio import on macOS | Finder file paste and the file picker imported PNG, MP4, and WAV fixtures. Asset SHA-256 values matched the source files. A bitmap-only PNG clipboard rendered immediately, and a TIFF clipboard was converted to PNG with matching decoded pixels. Image rendering and media controls survived a cold restart. MP4 time advanced. WAV decoding passed in a standalone AVFoundation control, while audible playback remained unverified on the VM with no Core Audio output device. [Clipboard import](https://github.com/logseq/logseq/pull/14377) |
| Image, video, and audio import on Chromium | Clipboard and file-picker imports preserved PNG, MP4, and WAV bytes. All seven imported references survived restart with matching SHA-256 values, and both MP4 and WAV playback advanced. Missing or corrupt audio and video left disabled controls at 0:00. The macOS native player now reports local load failures separately. [Native error handling](https://github.com/logseq/logseq/pull/14388) |
| Same-graph PNG cut and paste on macOS | The worker at `95c14a9ff3` restored the original asset UUID, file, and numeric metadata through paste and Redo, even when the size and width matched the source entity ID. The pasted image also rendered after a cold restart. [Asset paste fix](https://github.com/logseq/logseq/pull/14379) |

A follow-up on the merged macOS SDL/Metal build `fae5fb2dc5` used one
isolated graph, two native host processes, and a shared worker. External
Markdown Redo restored the full pasted snapshot, including references.
Same-window and cross-window block copy produced identical AppKit
packets. Both pastes preserved sibling order, property values, and the
direct link to the original PNG. Undo restored the starting snapshots.
Redo restored the same block UUIDs, content, properties, and direct
`block/link`. A cold restart reproduced the state after Redo, rendered
the PNG on all three pages, and kept one asset file with its original
SHA-256.

Structured Redo omitted 10 derived `block/refs` edges in each macOS
window mode. These included seven property and tag edges, the ordinary
child's inline page and PNG references, and the asset link's backlink.
A master outliner history probe at `f082a8891c` reproduced the loss of
all three kinds of derived edges while preserving the pasted content,
property values, and direct asset link. The master comparison exercised
transaction replay. [macOS runtime recording](https://app.devin.ai/sessions/1b270ce9732e481f869211815c018246?testRecording=cac073c3-bd07-4aee-a1d4-048c89e2120b)

The master probe summarized its snapshots with the following output.
The last assertion compares block UUIDs, child title, property values,
and the direct asset link before Undo and after Redo.

```text
:canonical-ops [:insert-blocks] [:delete-blocks]
:source-asset #uuid "f06aa50d-25bc-479e-b353-d7ce73844913"
:columns [:phase :refs-per-block :total-refs :block/link]
:ref-order [:root-refs :child-refs :link-refs]
:after-paste [8 2 1] 11 #uuid "f06aa50d-25bc-479e-b353-d7ce73844913"
:after-undo nil
:after-redo [0 0 0] 0 #uuid "f06aa50d-25bc-479e-b353-d7ce73844913"
:matched-non-derived-state true
```

## Animated WebP and image sequences

Before playback support, the native image service completed each URL
load with one RGBA bitmap. The macOS decoder took the primary ImageIO
thumbnail. An independent
ImageIO probe on macOS 26.6.2 opened a 16 × 16 animated WebP containing
red and blue frames with delays of 150 and 350 ms and a loop count of two.
ImageIO reported both frames, both delays and the loop count. The primary
thumbnail contained just the red first frame.

An isolated Logseq graph on macOS 26.6.2 with SDL3 3.4.20 and Metal
used a 280 × 140 WebP configured to loop red for two seconds and blue
for three seconds. The uploaded bytes matched the Chromium fixture
(SHA-256 `8414ad50ea10dc8368186a9d29aaf222f189c24bf78971b7593e4e010cd2cf98`).
All 11 outline and all 11 lightbox samples showed the red first frame
over 10.3 seconds per surface. Chromium 158.0.8127.90 displayed both
colors in a local image fixture over 11.3 seconds. The static green WebP
control stayed green in the native outline and the browser. The native
binary used Logseq `07300b5f73` with the emphasis layout change and
LUI `91203b53`.
[Paired runtime capture](https://app.devin.ai/sessions/e57c2de462b54cce9819d0dd40325538?testRecording=a3b65fa7-e6a9-4b3c-a025-402c688106d3)

The prior Linux still-image path rejected the WebP animation flag.
The Windows WIC path requested frame zero when an installed codec
could open the container. The native HEIF/AVIF sniffing path excludes
known sequence brands, and the bundled GIF decoder returns a single
image through the common API.

### Decoder follow-up

A three-frame lossless WebP probed disposal as well as frame enumeration.
Its canvas was 16 × 16 with a transparent background and two plays.
The first frame filled the canvas red for 150 ms. The second blended a
4 × 4 blue patch at (8, 4) for 250 ms and disposed it to the background.
The third replaced a 4 × 4 patch at (0, 0) with green for 350 ms.
ImageIO on macOS 26.6.2 returned three full-canvas frames and the expected
delays and loop metadata. On the third frame it returned opaque black
(`000000ff` RGBA) at (9, 5) where the blue patch had been. Chromium
158.0.8127.90's WebCodecs image decoder and libwebpdemux 1.6.0 both
returned transparent black (`00000000`) at that pixel. Chromium also
reported three frames, the three original delays and one repeat after
the initial play. The unchanged corner stayed red in every ImageIO and
Chromium frame. This is a decoder probe on the tested OS, alongside
the separate app playback capture above.

### Native WebP playback

The native host now uses libwebpdemux's `WebPAnimDecoder` on macOS,
Linux and Windows. It copies each composited premultiplied RGBA frame
out of the decoder and keeps one lookahead frame per source. Each
animation reserves a budget for its encoded copy, decoder and pixel
buffers, with a 16 MiB canvas limit and a 128 MiB shared playback
budget. The displayed frame's reservation lasts until its final owner
retires. PNG export stages compressed animations on disk and decodes
frame zero as each image is rasterized, independent of the playback
budget. The export retains only one decoded animation preview at a time.
Linux packages bundle libwebp and libwebpdemux, plus libsharpyuv when
linked by libwebp. Animated WebP applies EXIF orientation to the composited
frames and displayed dimensions. Other image loads use the existing still
decoder paths.

The outline and lightbox use the same playback state and bitmap. A
monotonic SDL deadline advances the frame and invalidates paint for
the visible owners. The host publishes dimensions on initial load.
It holds the final frame of a finite animation. When the window is
occluded or all retained owners are clipped out, playback holds the
current frame and the time remaining. Dropping the last owner closes
the decoder after any active frame decode returns. A virtualized node
that remounts without an existing owner starts a fresh playback.

Paired macOS 26.6.2 SDL3 3.4.20 / Metal runs at 1× used unmodified
`d6ca3852a8` and the patch built on that base. The outline stayed red
for 12.006 s before the change. With the patch it showed 2 s red and
3 s blue frame intervals, within the 250 ms sample period. The
two-play fixture held its final blue frame at a follow-up sample
approximately 18 s later. A partial blue patch cleared to both the
light outline background and the tinted lightbox background. The still
green image stayed green. Chromium 158.0.8127.90 showed matching
playback and disposal using these bytes in a standalone fixture.

The final candidate matched outline and lightbox frames in 33 of 33
simultaneous samples. Minimizing and restoring retained the blue
frame and its remaining time. In the tested scrolling outline, the
image reappeared on frame one after scrolling fully away. The host
test separately verifies retained-owner pause, queued decode retirement
and one dimension notification per owner. With six independent
3072 × 192 animated images loaded, median process RSS was 257.2 MiB
versus 158.6 MiB on the empty page. Process RSS includes host, layout
and renderer allocations in addition to decoded frames.

Linux and Windows SDL playback, measured per-frame layout counts in
the full app and translucent blending over both backgrounds remain
unverified.

[Paired SDL recording](https://app.devin.ai/sessions/e57c2de462b54cce9819d0dd40325538?testRecording=ccb86ed9-2aad-412e-bfb3-70ca10374574)
[Decoder](../ocaml_host/host_image.ml) ·
[Platform codecs](../ocaml_host/ocaml_host_stubs.c) ·
[Image resources](../ocaml_host/host_images.ml) ·
[Host loop](../ocaml_host/logseq_native.ml)

### GIF and timed HEIF/AVIF on macOS

On the signed macOS SDL3/Metal host at `b81a28bf6f5`, the same
1,174-byte GIF that cycled red for two seconds and blue for three
seconds in Chromium held its red first frame in the outline and
lightbox. The signed candidate played both colors on both surfaces.
Measured holds were 2.00–2.07 seconds red and 3.00–3.07 seconds blue.
The GIF still played after leaving and reopening its page and after a
cold host and worker restart. The test graph retained the same asset
bytes. A static blue GIF and an animated WebP also passed.

ImageIO decodes GIF frames onto the logical canvas. Playback uses the
same visibility, timing and memory budget as animated WebP. A host test
checks frame delays, a partial frame's disposal to transparency, and
the final frame of a GIF with two plays.

On the earlier signed baseline, an AVIF with an `avis` brand and a
five-frame, five-second AV1 track held its first frame in the outline
and lightbox. Chromium played both colors from the same file.

An ImageIO prototype on `1f48e3a5cf` with LUI `e05b5904` reused the GIF
scheduler in the signed SDL3/Metal host on macOS 26.6.2. The red/blue
sequence played in the outline and lightbox, including after a cold
restart of the host and bundled worker on the same isolated graph.
All five asset hashes matched. A second AVIF had a separate alpha
track and ImageIO decoded each frame as a full canvas. Transparent
pixels cleared the preceding color, translucent blue blended over the
background, and the third frame held after two plays. A 2,050 × 2,050
sequence showed its orange first frame. A separate host probe verified
a still fallback when two distinct, individually eligible sequences
exceeded the shared animation budget. Retiring a decoder freed room
for a subsequent animation.

Frame timing blocked shipping the prototype. Chromium's ImageDecoder
reported the three AVIF frames at 520, 1,240 and 330 ms and one repeat
after the initial play. Monotonic screen sampling showed the first
three holds at 4.02, 4.06 and 4.04 seconds in the signed host.
Pointer activity made no material difference. The GIF control in the
same process held red for 1.99–2.13 seconds and blue for 2.89–3.03
seconds, close to its two- and three-second delays.

Outside Logseq, ImageIO returned each indexed image handle in under
1 ms, but drawing the AVIF into an RGBA bitmap took 2–12 seconds per
frame in the same VM. The immediate-cache option still took seconds.
The thumbnail API spent 2–4 seconds obtaining each decoded frame.
ImageIO's animation callback accepted the file, but the first three
callbacks arrived at approximately 7.14, 11.21 and 15.40 seconds.
The signed prototype already queues the next frame on the shared
animation executor. In a standalone follow-up, using one to three
independent ImageIO sources on background workers still missed at
least four of five deadlines when the three-frame sequence started
as soon as frame zero was ready. The first frame was ready in about
2.2 seconds. The fastest complete first pass took 6.16 seconds, and
the five-frame sample took 10.13 seconds with two workers. Caching
every decoded frame could preserve timing after that initial wait.
At the 2,048 × 2,048 canvas boundary, each retained RGBA frame alone
would use 16 MiB of the 128 MiB shared animation budget. Incremental
ImageIO loading and direct pixel-provider reads also took about two
seconds per frame. AVFoundation could not open the original AVIF as
a video asset.

Passing the extracted AV1 samples directly to VideoToolbox bypassed the
AVIF container path. On the same VM, its decoder emitted the
2,048 × 2,048 Main-profile 4:2:0 frames and the three-frame sample's
monochrome alpha track in under 9 ms per sample. It rejected the
corresponding High-profile 4:4:4 color track with
`kVTVideoDecoderUnsupportedDataFormatErr` (`-12910`), including when
hardware decoding was optional. The probe measured decoded pixel
buffers. Native playback would also need AVIF track demuxing,
color conversion, and alpha compositing within the animation budget.

A visible standalone WKWebView showed both AVIF plays with
approximately 0.51-, 1.23-, and 0.31-second holds on the first play.
It also rendered the five-frame red/blue sample with approximately
two- and three-second color holds. That path exposed no WebCodecs
`ImageDecoder` interface. Offscreen snapshots advanced but had
longer holds in parts of the loop and returned opaque pixels in
transparent areas with a clear page background. The native image
pipeline still needs a decoder that yields timely, alpha-preserving
frames within its budget. The macOS host still shows a static
preview. ImageIO timing on physical hardware remains unverified.

A separate timed `.heics` sample with an `msf1` brand appeared as a
filename in both the earlier signed baseline and the signed prototype.
Chromium returned `EncodingError` with natural width zero when served
the same bytes as `image/heic-sequence`. ImageIO on macOS 26.6.2
identified it as `public.heics` and decoded five 96 × 64 frames from
its HEVC track. Each frame had a one-second delay and the sequence
reported one total play. ImageIO drew those frames into RGBA in about
5–42 ms per frame in the standalone VM probes.

[Reproduction instructions, tested patch, probes, and fixtures](lui-desktop-parity-avif-repro.md) ·
[Signed AVIF and HEIF recording (Devin session access)](https://app.devin.ai/sessions/1b270ce9732e481f869211815c018246?testRecording=24d153f2-608f-4a87-a4bb-0b47c6858e98)

### Full-page PNG export after scrolling

The macOS SDL3/Metal build `4234bbd3da` with LUI `b67b1684`
exported the complete oriented WebP first frame and neighboring static
PNG when their rows were retained, including partial viewport clipping.
After deep scrolling recycled those rows, the page PNG omitted both
images and their text markers. Text export still included the markers.
The native PNG renderer re-lays out the retained outline subtree. It
has no row data for nodes already removed from that subtree.

The signed `153d016309` package with LUI `b142a109` exported the same
image regions at page top and with the row partially clipped. Each PNG
contained 32,384 red, 32,384 green and 17,968 magenta pixels from the
two images. The clipped export used frame zero while the live outline
showed the blue frame. Deep-scroll export was not repeated on that build.

The signed `07f5c691f6` package with LUI `b81c7665` reproduced both
cases. When the viewport showed markers 20–40, the PNG contained markers
14–40 and omitted both image rows and their labels. Text export still
contained all 41 markers.
[SDL3/Metal retest](https://app.devin.ai/sessions/e57c2de462b54cce9819d0dd40325538?testRecording=c965371d-b781-4031-b3ac-595d49b335a0)

Chromium 158.0.8127.90 on master `f082a8891c` and `refactor/lui`
`aaabd947cf` retained all 41 markers and both image elements in the DOM
after deep scrolling the same fixture. Their page Text previews included
all 41 markers. HTML retained those markers and both image URLs. The Web
SDK rebuild completed, but the SDK revision loaded by the open
`refactor/lui` tab was not independently rechecked. The tested page and
single-block dialogs exposed Text,
OPML, HTML and EDN. On master, the legacy html2canvas button is gated to
non-sequence targets, while the standard routes resolve IDs to a
sequence. Current Web explicitly disables PNG export in
`export_page.ml`. Browser PNG row inclusion remains unverified for these
routes.
[Master export routes](https://github.com/logseq/logseq/blob/f082a8891c9b0701ea54cd89818db192f9516c37/src/main/frontend/components/export.cljs#L266-L335) ·
[Current Web export](../src/export/export_page.ml) ·
[Chromium comparison](https://app.devin.ai/sessions/e57c2de462b54cce9819d0dd40325538?testRecording=df0acbe0-1b26-44e3-903b-34e39c080b21)

### Native PNG export memory

A macOS host-export probe exercised the same page PNG renderer with
24 distinct 1920 × 1080 two-frame animations displayed at 96 × 54 px
each. Peak process RSS fell from 287.1 MiB on `878039bd18` to 65.6 MiB
with deferred decoding and LUI `b142a109`. The 96 × 1296 PNG was
byte-for-byte identical, with all 24 frame-zero colors present. The
export's temporary directory was empty after completion.

The same probe on Logseq `73ef1ddfed` with the merged LUI
commit `e2766d874658063d9ddd489094e331ad6b66e2d4` used 67.8 MiB peak
RSS. The PNG matched the baseline byte-for-byte and the staging directory
was empty after export. The native host suite also verified that both
occurrences of a shared WebP resolve to frame zero and that disposing
the image cache removes the staged file.

## Math and KaTeX parity

### Native display math mixed with prose

Current Chromium Web places short display equations in a line box before
applying the 15 px vertical margins. The native image had collapsed that
line box to its ink height. On macOS Metal at 1×, prose around `$$x+x=2x$$`
started 72 px apart before the change and 80 px apart with the minimum
line box. Current Chromium Web measures 80.219 px. Around `$$x$$` the same
gap went from 66 to 80 px. Taller fractions, sums and matrices still
size the native row from their image bounds.

For the bold equation at 1280 × 960, the aligned block crop's RGB
absolute error against current Chromium Web went from 489,759 to 154,041
in light mode and from 363,850 to 128,790 in dark mode. The short formula
centers already agreed within 0.5 px.

At 768 × 960, native soft wrapping returned the width of the longest
visible line (633 px) to the enclosing column, while Chromium Web used
the available 674 px. Keeping the offered width when a single native
prose leaf soft-wraps in a mixed display-math row moved the formula image
center from x=378.5 to x=399.5
(Chromium Web x=398.99). Aligned block RGB absolute error fell from
494,022 to 392,790 in light mode and from 392,167 to 311,721 in dark
mode. The 91 × 18 formula image was identical after aligning its bounds.
Only its old and new positions changed pixels at 768 × 960, and both
1280 × 960 screenshots were pixel-identical. These measurements used
the same fixtures in Chromium master, Chromium Web, and the signed
SDL/Metal host at 1×.

The width rule applies only when the prose leaf has the row to itself.
In the same Metal viewport, ordinary wrapped prose retained its trailing
inline code on the same row. The fixture with explicit hard breaks was
pixel-identical before and after in both themes.

Chromium master displays literal TeX within the tested emphasis and
strikethrough wrappers, so current Chromium Web is the rendering
reference for those cases. Removing line-through in Chromium Web changed
zero pixels in the formula interiors for both display and inline math in
both themes. The prose retains its decoration on Metal and the formula
image needs no additional painter decoration.

#### Read-to-edit caret placement

On the 143-byte fixture below, the signed macOS SDL3/Metal build for
[#14674](https://github.com/logseq/logseq/pull/14674) preserved the source
positions of the painted prose rows around the centered formula. The 11
footnote markers on the first line occupied one read row and two editor rows
on native. The native replay used SDL3 3.4.22 and LUI `4bcedfced`.

```text
é猫 FIRST [^note] [^note] [^note] [^note] [^note] [^note] [^note] [^note] [^note] [^note] [^note] ROWONE
BEFORE $$x^2+1$$ AFTERLONG
FINALTAIL
```

There is no trailing newline. Chromium `158.0.8127.89` on master
`b9db4158640470d0b2c8f1d846b6d6d489e0b803` reproduced the following three
differences twice. Coordinates are viewport-relative CSS pixels in a 620 px
Web title column. The native clicks used the equivalent locations in its
own painted layout. Each result is the zero-based UTF-8 caret byte before
typing `Q` and the resulting source fragment.

| Painted target | Chromium point (x, y) | Chromium master result | Native result with #14674 |
| --- | --- | --- | --- |
| Blank after `BEFORE` | (382.1875, 224) | 116, `BEFORE $$Qx^2+1$$` | 114, `BEFORE Q$$x^2+1$$` |
| Glyph in `AFTERLONG` | (329.7703125, 304.21875) | 143, `FINALTAILQ` on the next source line | 126, `AFQTERLONG` |
| Blank after `AFTERLONG` | (416.046875, 304.21875) | 143, `FINALTAILQ` on the next source line | 133, `AFTERLONGQ` before the newline |

The first-row blank, `BEFORE` glyph, and final-row blank controls agreed at
bytes 106, 109, and 143. The Chromium differences are Web source-position
issues. Native places each insertion on the source boundary represented by
the clicked prose. Native undo restored all 143 bytes, and representative redo
and cold-reopen checks passed. The Web harness restored the fixture with
Backspace between probes.

#### Literal HTML break tags

Chromium `158.0.8127.89` on master
`b9db4158640470d0b2c8f1d846b6d6d489e0b803` displayed both `<br>` and
`<br/>` as literal text between `BEFORE` and `AFTERLONG`. The native
SDL3/Metal build instead laid out a zero-width break leaf that increased the
row height to 48 logical pixels. The words on either side shared a baseline.

The fixture used 11 `[^note]` markers on the first source line, followed
by `BEFORE <br> AFTERLONG` on the second and `FINALTAIL` on the third.
The second run substituted `<br/>`. The native reading layout put the
first source line on one row. Its editor expanded that line to two rows.

| Tag | Chromium `AFTERLONG` box (x, y, width, height in CSS px) | Native click above the glyphs (x, y in logical px) | Native caret byte after [#14703](https://github.com/logseq/logseq/pull/14703) |
| --- | --- | --- | --- |
| `<br>` | (415.671875, 214, 95.546875, 20) | (423, 223) | 123 |
| `<br/>` | (420.890625, 214, 95.5625, 20) | (423, 323) | 124 |

Both native clicks inserted `Q` as `AFTEQRLONG` on the second source
line. Chromium's 20 px text boxes offered no equivalent blank area above
the glyphs, so the comparison covers rendering geometry only. The intended
cross-platform rendering of the tags remains an open product question.

### Native KaTeX rasterization

The paired audit used isolated graphs on a `VirtualMac2,1` running macOS
`26.6.2` (`25G83`). The baseline was Logseq `371cfaa060` on SDL3/Metal
(SDL `3.4.20`) and the same Logseq source on Chromium `158.0.8127.90`.
The native candidate was `7c9832f7a0` from [#14321](https://github.com/logseq/logseq/pull/14321),
which merged as `3822e7acc3`.
Both native builds used LUI `18417af4f1e66f0159f06d2bc99c3af43d79dc3a`.
The candidate used the pinned CodeMirror/native modes `b8e1c440` and reused
the unchanged baseline worker binary. The earlier baseline used the installed
CodeMirror `dcd5dbe7`. The interaction fixture used the ordinary block editor.
The master comparison was a Chromium fixture using the ordinary-outline
render options and KaTeX, CSS, fonts, and mhchem `0.16.45` from master
`08b9489ecf`. Full master app interaction remains unverified.

Native QuickJS flattens KaTeX's internal tree into text, rule, and SVG paint
items. The macOS host shapes and rasterizes the bundled KaTeX fonts through
LUI's CoreText backend, then paints the result as one image. Chromium lays
out the KaTeX DOM using its CSS and font engine. The candidate loads the
same mhchem extension as Web, restores the percentage positions and widths
of stretchy SVG slices, confines annotation alignment to its own vertical
list, and rounds SVG rectangle edges together. On SDL/Metal,
`\ce{H2O}` changed from literal source to H₂O, `\overbrace{a+b+c}^{n}`
covered the full expression with a centered annotation, and the exponent
in `\overbrace{x_{abcdefgh}^{2}+y}^{n}` stayed beside `x`.
The narrow brace in `a+\overbrace{x+y}` looked continuous at scale 1.
In a bounds calculation at the 2× raster scale, the center slice's
exclusive right edge moved from pixel 129 to 130, where the next slice
starts. The source PNG's edge pixels were not directly measured.
[QuickJS layout](../native/katex_layout.js) · [Native rasterizer](../ocaml_host/host_math.ml)

The table compares **layout advance**, excluding native PNG padding, at
default settings. Native values come from the initial candidate layout in ems times
`18.15` logical px/em (`15 × 1.21`). Browser values are Chromium CSS px
from the formula's KaTeX HTML box, or its inner content for display math.
The running Web app used `19.36` px/em (`16 × 1.21`). The master fixture
used the same `18.15` px/em as native. This measure is distinct from the
visible ink bounds and baseline.

| TeX | Native at 18.15 px/em | Web at 19.36 px/em | Master fixture at 18.15 px/em |
| --- | ---: | ---: | ---: |
| `x^2+1` | 48.89 | 52.16 | 48.92 |
| `a\!+\,b` | 39.57 | 42.22 | 39.59 |
| `a\qquad b` | 53.68 | 57.28 | 53.70 |
| `\displaystyle\sum_{i=1}^{n}\frac{1}{i^2}` | 47.11 | 50.23 | 47.11 |
| `\left(\begin{matrix}a&b\\c&d\end{matrix}\right)` | 63.91 | 68.17 | 63.91 |
| `\begin{aligned} a&=b+c\\ d&=e \end{aligned}` | 71.62 | 76.42 | 71.64 |
| `\overbrace{a+b+c}^{n}` | 69.60 | 74.27 | 69.64 |
| `\xrightarrow{long\ label}` | 49.30 | 70.84 | 66.42 |
| `\ce{H2O}` | 34.99 | 37.33 | 35.02 |
| `a\phantom{A}b` | 31.00 | 33.09 | 31.03 |

- **Font metrics and ink.** On 1× screenshots, the bounding boxes of dark
  formula pixels (RGB channels below 128) measured `46 × 17`, `50 × 17`,
  and `47 × 14` px for `x^2+1` in native, Web, and the master fixture,
  respectively. The full overbrace measured `69 × 35`, `74 × 36`, and
  `70 × 35` px. The bottom ink of the numeral `1` was 1 px above adjacent
  prose's `O` in native and level in both Chromium captures. This is a
  screenshot proxy for baseline alignment. The matrix's left parenthesis
  was 18 px high in native before and after the chemistry fix, 46 px in
  Web, and 43 px in the master fixture. The native layout advance already
  matched the master fixture. KaTeX puts `.delimsizing.size3` on the
  parent span. The native walker previously looked for the sizing class
  on the symbol and painted it in `KaTeX_Main`. On the same macOS host
  at scale 1.00, the delimiter fix candidate `e1ca03d9b7` inherited
  `KaTeX_Size3` and measured 43 px. The complete matrix was enclosed, and
  ordinary parentheses in `(x+1)` still rendered at normal size.
  [Delimiter fix #14324](https://github.com/logseq/logseq/pull/14324)
  [QuickJS layout](../native/katex_layout.js)
- **Labeled arrows and stacked delimiters.** The follow-up compared
  native baseline `1050289b09158ec44a04523d7c82620c0a1855d1` and
  combined candidate `55bc1b04f3412e134837be2773ece37443aec4c7` on
  the same macOS VM with LUI `fc489ea6e582255e1525b6da076700589dc10382`,
  CodeMirror/native modes `b8e1c44069f928f92922c6b10594ee6212d101ea`,
  SDL `3.4.20`, Metal, and output scale 1.00. Both builds used separate
  disposable graphs and the same worker binary. The #14328 candidate walker
  uses the stylesheet's script-size padding and includes the nonbreaking
  space inside an explicit `\ ` node. It centers the labels over the shaft
  and selects the KaTeX Size1 or Size4 font for pieces that meet the SVG
  connectors in stacked delimiters. At `18.15` px/em the single arrow's
  native layout advance increased from `49.30` to `65.18` logical px. The earlier Logseq Web
  Chromium reference measured `70.84` CSS px at `19.36` px/em, and the
  master-derived fixture measured `66.42` CSS px at `18.15` px/em.
  In 1× native screenshots of `\xrightarrow[long\ label]{k}`, the shaft
  grew from 50 to 66 px of ink on the densest shaft row, using an RGB
  maximum below 200. The center of the upper label's ink moved from 21.5 px
  left of the shaft center to within 0.5 px. The joins of the
  six-row matrix braces looked continuous after the change.
  Both harpoons and `\Bigg\uparrow` looked connected. Ordinary overbraces
  and two-row matrix parentheses remained readable. The screenshot
  comparison leaves subpixel and source-raster continuity unverified.
  A separate SDL3/Metal 1× run compared the same baseline with combined
  candidate `c15eb44c07620dcf8a49d090f82316de152473e8`. The arrow walker
  was byte-identical in both combined candidates and merged PR head
  `c6986c593dab3d879ba4a13a707df7124db30595`. The image rectangles for
  `\xrightarrow{long\ label}` and `\xrightarrow{longlabel}` were both 54 pt
  on the baseline and 70 and 67 pt on the candidate, which showed a
  visible word gap. In `\scriptscriptstyle a\mathrlap{\xrightarrow{k}}b`,
  both builds showed the tiny arrow and label above adjacent `a` and `b`.
  The paint-item regression covers the invalid coordinates from the
  intermediate implementation. Both live hosts exited normally and both
  graph databases passed SQLite `quick_check`.
  [Arrow and stacked delimiter fix #14328](https://github.com/logseq/logseq/pull/14328)
  [QuickJS layout](../native/katex_layout.js)
- **Display-marked inline placement.** In `Before $$\sum_{i=1}^{n}i$$ after`
  the baseline showed a single line. The native candidate centered the
  formula between the surrounding text on its own row at outline widths
  of 914 and 776 pt. The retest used combined candidate
  `34d75e85908235bf0ba2a3b68b115eaadfea88ef` with the same baseline, SDK,
  worker, and isolation. At both widths, display math in a heading also
  centered on its own row. In the narrow window, the long preceding text
  wrapped to three lines and the following text stayed below the formula.
  Both revisions kept the display formula inside bold or italic text inline.
  Ordinary `$...$` stayed inline, and the standalone sum stayed centered.
  In a follow-up video-title fixture, `34d75e85` left-aligned the formula.
  Combined candidate `c15eb44c07620dcf8a49d090f82316de152473e8` includes
  #14330 revision `6c7cf75fe752affc6e936f67f690778aa1dd7760`, which adds
  explicit display row placement for each title's outer text flow. On the
  same native runtime, the formula centered in a 914 pt video title and
  in an 884 pt nested title. Bold and italic formulas stayed inline.
  Video playback was outside this layout check.
  Both hosts exited normally and both graph databases passed SQLite
  `quick_check`. Chromium at DPR 1 rendered the unstyled comparison on three
  rows in a 1,376 CSS px outline centered at x=720 using the fixture derived
  from master `08b9489ecf` and KaTeX `0.16.45`. The prior Logseq Web
  measurements are from `371cfaa060`. A fresh build of the latest Logseq Web,
  full master app interaction, Retina output, and other native platforms
  remain unverified for this follow-up.
  [Native retest](https://app.devin.ai/sessions/e57c2de462b54cce9819d0dd40325538?testRecording=9286c62b-3621-4c2d-813b-775e452e9e66)
  [Display placement fix #14330](https://github.com/logseq/logseq/pull/14330)
  [Inline parser](../src/render/render_inline.ml) · [Native KaTeX component](../native/logseq_katex.ml)
- **Operator limits.** The QuickJS walker now centers each
  `.op-limits` row using its margin box, including the signed slant
  margin and the glyph's italic correction. It resolves stack offsets
  in the local KaTeX size. Chromium `158.0.8127.90` ran the master
  `08b9489ecf` fixture with KaTeX `0.16.45` at 18.15 CSS px/em.
  The following x origins are in root ems from the start of the formula.
  Native values are paint-item origins and Chromium values are DOM row
  origins.

  | TeX and measured item | Native before | Native after | Chromium |
  | --- | ---: | ---: | ---: |
  | `\int\limits_{0}^{1}x`, lower `0` | −0.4445 | 0.1028 | 0.1024 |
  | `\sum_{n=0}^{123456}x`, `∑` | 0.0000 | 0.3278 | 0.3271 |
  | `\int\limits_{abcdefgh}^{k}x`, `∫` | 0.4445 | 1.1443 | 1.1441 |
  | `{\scriptstyle\int\limits_{0}^{1}}x`, lower `0` | −0.1945 | 0.0403 | 0.0396 |

  On the same macOS VM, the isolated SDL3/Metal runs at 1× compared
  baseline `9e018a35ae` with the walker patch on `695e9d4de3`.
  Both used SDL `3.4.20`, LUI `91203b530b4bc23d4d3530e35b5f14f6d262d9f6`,
  CodeMirror/native modes `b8e1c440`, and worker SHA-256
  `615959ce9d32f98ee65bf2b306b7ff0561817e6ab7e02d9d0ce7841838e46b72`.
  In screenshot crops thresholded at all RGB channels below 128,
  the short lower `0` went from absent to 5 × 9 px (Chromium 6 × 8 px).
  Relative to the upper digits, the sum symbol's ink center moved from
  −6.0 to −0.5 px (Chromium −0.5 px). The long integral's ink center
  relative to its lower label moved from −7.5 to +4.5 px (Chromium +3.5 px).
  The ordinary `\int_0^1x` crop had identical RGB values before and after.
  Both hosts exited normally and both graphs passed SQLite `quick_check`.

  A second isolated run compared the initial patch (`9f9d261ddf`)
  with the review fixes. The wide lower limit in
  `\Huge\smallint\limits_{W}^{1}` overhung the formula advance by
  0.4839 em. Expanding the bitmap to include the lower limit extended
  the visible `W` from 33 to 38 px (Chromium 38 px). In
  `\sum_{\xrightarrow{y}}^{n}x`, scaling the SVG viewport reduced the
  arrow ink width from 27 to 18 px (Chromium 18 px) and restored two
  blank pixel rows between the label and arrow ink. The standalone
  arrow was 26 px in all three captures. These ink measurements used
  all RGB channels below 160. The native standalone arrow and short
  integral crops were pixel-identical across the two runs.
  [QuickJS layout](../native/katex_layout.js)
- **Display math in emphasis.** Master `08b9489ecf` with its pinned
  mldoc `1.5.9` parses `$$x^2$$` as literal text inside Markdown bold
  or italic, including nested emphasis. On the Chromium fixture, the
  surrounding text had 0 CSS px of y separation and no KaTeX node.
  The current shared parser recognizes a display formula inside emphasis.
  The earlier native capture at
  `695e9d4de3` plus the operator-limit patch measured 0 pt for all four
  markers (`**`, `*`, `__`, `_`). In macOS 26.6.2 / SDL3 3.4.20 /
  Metal at 1×, the candidate at `07300b5f73` plus the emphasis change
  measured 74 pt between the starts of the surrounding text, matching
  the unstyled native display control. The formula centered at x=735
  within the 914 pt outline span and x=386 within the 648 pt span.
  [#14347](https://github.com/logseq/logseq/pull/14347) preserves shared
  delimiter recognition and lifts display formulas into the native title
  flow. The native host regression also verifies inherited bold, italic
  and underline in both surrounding text runs.

  The full Logseq Web app at `500c31159e` in Chromium 158.0.8127.90
  placed the formula on its own row for all four markers. Prose starts
  were 80.21875 CSS px apart at a 1,600 CSS px viewport and about
  80.43 CSS px apart at 640 CSS px. The earlier source-derived Web
  fixture measured 75.28125 CSS px at a 430 CSS px outline width.
  The app preserved bold and underline in the nested HTML case.
  Single-dollar math stayed inline in both the native and Web runs.
  The isolated browser graph retained the fixture after restart and
  passed SQLite `quick_check`.

  The same formula centered at different positions depending on the
  width of the emphasized prose. With the short bold-star prose, the
  Web text container was 127.5 CSS px wide and the formula centered at
  x=421.75. The 914 CSS px outline had its midpoint at x=815. Longer
  prose filled the Web outline and the formula centered across it.
  The native title now sizes the separate prose and formula rows as
  one column. On macOS 26.6.2 with SDL 3.4.20, Metal at 1× and LUI
  `2a674070`, the short bold-star case centered 64 pt from the start
  of the text in both wide and narrow windows, compared with 63.75 CSS
  px in Chromium and 457 pt in the earlier 914 pt native outline.
  The long case reflowed from three to five lines with 15 pt of formula
  clearance. The native text layout sizes to the longest wrapped line,
  leaving the formula center 2 pt and 9 pt left of the outline midpoint
  at the two tested widths. The short case retained its 74 pt separation
  between prose starts. Heading and video-title controls still centered
  across the outline in the native run.
  The master application was not run.
  [Inline parser](../src/render/render_inline.ml) · [Native KaTeX component](../native/logseq_katex.ml)
- **Selection and copy.** Dragging across a rendered formula in the two running
  Logseq apps and using Cmd+C returned a block reference. Entering the editor,
  selecting the whole block, and using Cmd+C copied the exact raw source,
  including both delimiters and the emoji in
  `Caret: 😀 Alpha $x^2+1$ between $a+b$ Omega`.
  Chromium's **Copy selections as text** (Cmd+Shift+C) copied the same
  source when the whole block was selected. It left the clipboard unchanged
  after a rendered-math drag opened the editor. The explicit command in
  native and master DOM selection remain unverified.
  Native term-level selection would need a selectable layout or a retained
  mapping from rendered terms to source. The bitmap exposes one image and the
  editor models the entire math token as one atomic source range.
  [Inline parser](../src/render/render_inline.ml)
- **Click-to-source.** At default scale, click, insert `!`, copy the raw
  editor text, and undo gave zero-based UTF-16 offsets of **16 / 17**
  at the two tested edges of `x^2+1` in native and **17 / 17** in Chromium.
  Offset 16 is before the opening dollar sign, and 17 is before `x`.
  The plain-text control gave offset 21 in both apps. Clicks inside
  `between` gave 28 in native and 27 in Chromium, and inside `Omega`
  gave 41 in both. These points were selected relative to the visible text
  on each backend. Both editors support opening the raw source. Chromium's
  DOM hit test and native's shaped-text hit test both resolve math
  through a shared atomic run. Neither had term-level offsets in this
  flow. Native bitmap-to-source mapping would need a retained source map.
  [Native hit test](../ocaml_host/host_requests.ml) · [Web hit test](../src/extension/logseq_editor.ml)
- **Native bitmap math source interaction.** The host uses the same
  padding and rounding for PNG rasterization and pointer coordinates.
  QuickJS reads KaTeX parse locations for a bounded ASCII TeX subset
  (literal glyphs, groups, scripts and fractions) and assigns a source
  position only when the literal is unique in both the parse tree and
  paint list. The editor resolves that position within a single matching
  math token or the complete source of a math block. Padding, unsupported
  syntax, overlapping glyph bounds, grouped paint items, repeated glyphs,
  repeated tokens and macro output use ordinary click placement.
  Right-clicking a native formula offers **Copy to clipboard** for its
  TeX body without entering edit mode.

  In an isolated macOS 26.6.2 graph with SDL3 3.4.20 and Metal at 1×,
  clicking the `2` and `1` in the same emoji-prefixed inline fixture
  inserted a marker at UTF-16 offsets 19 and 21. Clicking the numerator
  and denominator of `\frac{x}{y}` inserted at offsets 24 and 27
  in the display fixture. Two identical inline formulas retained the
  ordinary click path near their respective occurrences. The clipboard
  held exactly the 11-byte fraction source without the dollar delimiters.
  The browser's KaTeX DOM has independently addressable nodes and a MathML
  source annotation. In the full Logseq Web build at `500c31159e`
  (Chromium 158.0.8127.90), clicks on the same `2` and `1` both
  inserted at offset 17, before `x`. Right-clicking the display fraction
  opened Chromium's generic menu. The drag control selected the block.
  Native read-mode drag selection inside the image requires geometry and
  source ranges for the full rendered expression, including repeated
  terms, command expansions and non-text paint items.
  [QuickJS layout](../native/katex_layout.js) · [Editor source runs](../src/editor/edit_runs.ml)
- **Feasibility of bitmap drag selection.** A probe ran the shipped
  KaTeX 0.16.45 and layout walker through the host's QuickJS build.
  For flat, single-baseline expressions it could match each painted
  text run to consecutive literal parse locations in left-to-right
  order, provided the run covered the exact contiguous source text and
  its horizontal bounds were disjoint. This preserved the bitmap and
  resolved repeated terms without matching on glyph uniqueness.
  Offsets are zero-based, half-open UTF-16 ranges.

  | Formula | Probe result |
  | --- | --- |
  | `x+x` | Three runs at `[0,1)`, `[1,2)`, and `[2,3)`. |
  | `11+11` | Each pair of digits is one run, at `[0,2)` and `[3,5)`, with the plus at `[2,3)`. |
  | `1 23` | One painted `123` run spans noncontiguous literal source. |
  | `x_i^2` | Text runs have distinct baselines. |
  | `\frac{x}{y}` | The denominator at offset 9 paints first, followed by the rule and the numerator at offset 6. A raw range between the letters includes the group boundary `x}{y`. |
  | `\left(x\right)`, `\ce{H2O}`, and `\def\f{x+x}\f` | Paired delimiters and command expansions reach the paint list without reliable literal source ranges. |

  Both current Web and master call KaTeX's DOM renderer. Its MathML
  annotation holds the whole formula's TeX. The current Chromium app
  uses the rendered drag for block selection in the comparison above.
  Master drag behavior was inspected in source only. The bounded
  run mapping demonstrates how a bitmap could carry selection geometry
  alongside its pixels. A shipped gesture would also need ownership
  tied to a specific formula occurrence, a paint-only selection
  overlay, and clipboard rules for whole terms and partial expressions.
  Pointer capture, click suppression and cancellation would have to
  coexist with the existing document-level block selection gesture.
  The QuickJS probe measured geometry and source ranges only. Native
  read-mode selection behavior remains at the existing click and copy
  contract above.
  [Web KaTeX](../src/render/render_libs.ml) · [Block range gesture](../src/editor/block_selection.ml) · [Master KaTeX](https://github.com/logseq/logseq/blob/08b9489ecf78522bba51ba7050f6c3070d33b4a1/src/main/frontend/extensions/latex.cljs)
- **Scale.** Native used output scale 1.00 on this Mac. The PNG generator
  uses a fixed 2× backing bitmap. Chromium page zoom from 100% to 110% raised
  `devicePixelRatio` from 1 to 1.1 and kept the simple inline formula near
  52.16 CSS px, increasing its device-pixel width from about 52 to 57.
  Native **Window → Zoom** resized the window while the formula scale
  stayed the same. The current native host lacks a content-zoom command.
  Native Retina output, other native platforms, and full master app zoom
  remain unverified.

## Direct HTTP(S) video assets

Master (`f082a8891c`) and the shared Web UI give the asset URL to an
HTML video element with browser controls. The native host at `87016ac276`
sent the same asset to its local-file media path. Clicking Play on an
8-second H.264 MP4 served over loopback stayed at 0:00 and sent no HTTP
request. Referencing the identical file on disk displayed a decoded frame.
Chromium 154 using master's video element markup passed play, pause, seek,
resume, and end of stream against the loopback fixture.

The native host now plays direct HTTP(S) video assets in an HTML video
element inside its retained webview when WebKit accepts the URL. On macOS,
a cleartext hostname that WebKit rejects falls back to
`AVPlayerItemVideoOutput`; decoded frames are painted by the existing
SDL/Metal controls instead of embedding AVKit. The fallback applies the
presentation transform and pixel-aspect ratio, supports play, pause, seek,
mute and keyboard control, and stops requesting frames while the player is
outside the viewport. Direct URL playback on Linux and Windows, formats
beyond the tested combinations below, and physical audible output remain
unverified.

During the initial macOS WKWebView playback validation, the separate
hosted YouTube embed reported ready at its requested 30-second offset.
YouTube showed its sign-in challenge after Play, so advancing YouTube
playback remains unverified in that run.

On signed macOS SDL/Metal `6a5dd4bb05`, WKWebView played the same
8-second H.264 MP4 over numeric loopback with two `206` responses. The
same bytes at `127.0.0.1.nip.io` produced an unavailable player and
zero app requests. Both URLs passed range preflight, and standalone
Chromium played the hostname URL using master's HTML video markup.
A standalone signed WKWebView with the app's media-only ATS policy
reproduced media error 4 at 0:00 with zero hostname requests. Adding
an exception for the test hostname to the probe alone restored both
`206` responses and advancing playback. A separate AVPlayerView probe
received the same two `206` responses and reached 4.965 s with the
app's existing media-only ATS policy. AVFoundation returned `-11828`
for the valid VP9 WebM control.

Hostname HTTP video is fixed for direct MP4 assets. An earlier AVKit
prototype played the media but made subsequent clicks on the application
toolbar and adjacent content ineffective, so that approach was withdrawn.
The merged implementation keeps the existing SDL/Metal control owner and
uses `AVPlayerItemVideoOutput` only as a decoder after WebKit rejects the
cleartext URL. Signed macOS validation covered a 90-degree rotation,
non-square pixels, playback, pause, forward and backward seeks, mute,
keyboard activation, nonzero-byte-range `206` responses, isolated 404 and
corrupt-MP4 errors, surrounding block clicks and navigation, cold restart,
and viewport-offscreen frame cessation. [Before/after replay](https://app.devin.ai/sessions/1b270ce9732e481f869211815c018246?testRecording=40522c62-5b5e-4b97-b91c-422f4d0278d0) [Scroll regression replay](https://app.devin.ai/sessions/1b270ce9732e481f869211815c018246?testRecording=1916061d-930c-4c8c-a6e8-11fadacf9570)

The packaged host's HTTP video controls showed an unavailable icon for
both an invalid response body (`206`) and a missing URL (`404`).
Adjacent blocks and page navigation remained usable. A public HTTPS
MP4 advanced to 0:03. A separate cold host and worker restart kept
the numeric HTTP video block and URL and reset playback to paused near
the beginning. The previous playback position was 2.800 s.

## Direct HTTP(S) audio assets on macOS

In an isolated SDL/Metal graph at `4cb2ab2abb`, a typed MP3 asset with an
HTTP URL and no local file stayed at 0:00 with a platform-unsupported
message because the host tried the local-file path. A first WKWebView
candidate at `fdcfab883e` loaded the fixture over a numeric loopback IP.
Using `127.0.0.1.nip.io` for the same server showed a media error and
sent no request. A standalone AVPlayer with default App Transport
Security (ATS) also failed with underlying error `-1022` for that
hostname.

The packaged macOS host now uses AVPlayer for cleartext HTTP audio and
the `NSAllowsArbitraryLoadsForMedia` ATS key for AVFoundation media
requests. A standalone URLSession request still failed with `-1022`
under that policy. HTTPS audio uses the retained WebKit controls. Direct
HTTP(S) video uses WebKit when accepted and the AVPlayer frame-output
fallback described above when WebKit rejects a cleartext hostname. Audio
format support on the cleartext path depends on AVFoundation.

On macOS 26.6.2 (25G83) with LUI `e2766d8746`, the patched SDL/Metal
package fetched the hostname MP3 with `206` responses for `bytes=0-1`
and `bytes=0-64555`, showed 8 seconds, and sought to 4.279 seconds
while paused. A cold host and worker restart preserved the asset URL
and reset the player to paused at 0:00. Mixed-case and uppercase HTTP
schemes also returned `206`. A 404 and an invalid MP3 showed errors in
their own controls. The Radio Paradise stream loaded metadata. Its
public HTTP endpoint returned `206` without a redirect in preflight.
A public SoundHelix HTTP URL redirected to HTTPS, showed 6:12, and sought
to 3:18 while paused.

On signed macOS SDL/Metal `6a5dd4bb05`, Tab focused the cleartext HTTP
audio control and Shift+Tab moved focus backward. Space and Return
triggered playback, the arrow keys sought five seconds, and Home and
End sought to the track bounds. After a 14-second response delay, the
duration appeared without another interaction and a queued seek
landed at 4.150 s. The same delayed response in the preceding build
could leave the control at 0:00 until the next click. A delayed 404
also showed an error without another interaction.

The independent audit on the same revision confirmed `206` and
eight-second metadata for numeric and hostname HTTP MP3. Both an
invalid MP3 body and an HTTP 404 showed “Can't open media” in the
affected control. A public HTTPS MP3 showed 5:48 in WKWebView. A cold
host and worker restart preserved the numeric HTTP MP3 block and URL
and reset its paused position from 3.112 s to 0:00.

The VM listed no audio output device and `afplay` failed with
`AudioQueueStart failed (-66680)`. Play briefly put AVPlayer in a
playing or buffering state before returning to paused at the same
position. Sustained playback, manual Pause during playback, and replay
after end of stream still require a Mac with an audio output device.

### macOS local decoder and control differences

Missing local MP4 showed “Media file missing”. Both a corrupt local
MP4 and a valid four-second FFV1 MOV showed “Can't open media”.
FFprobe identified the FFV1 stream and standalone AVFoundation loaded
the duration, then returned `-11833` because the required decoder could
not be found. The same AVFoundation probe decoded a frame from the
known-good H.264 MP4. Remote FFV1 and a corrupt local WAV on a Mac
with an audio output device remain unverified.

On `6a5dd4bb05`, click-to-seek worked for numeric HTTP audio, numeric
HTTP video, and local video. WKWebView video updated its position from
2.800 s to 6.567 s while the seek thumb was held. The self-drawn HTTP
audio and local video controls stayed at the initial click positions,
3.112 s and 3.833 s respectively, during the equivalent held drags.
Chromium's control using master's HTML audio markup exposed a speaker
control, and WKWebView video exposed a speaker control and volume
slider. The self-drawn HTTP audio control had no volume or mute
control, and the compact HTTPS WKWebView audio control exposed a speed
menu without visible volume or mute. Tab traversal for the retained
WKWebView media controls remains unverified.
[Runtime evidence](https://app.devin.ai/sessions/1b270ce9732e481f869211815c018246?testRecording=59d6ed52-4190-4853-834a-eb56618563cc)

### macOS timeline scrubbing and codec matrix

On the signed SDL/Metal baseline at `17b2618d3f`, pressing the
hostname HTTP H.264 timeline moved the paused player to 3.607 s and
decoded a frame at 3.583 s. Further motion with the left button held and
release outside the bar left it at the initial seek. The macOS host now
keeps the press on its original player, updates the timeline as the
pointer moves, and clamps at either end. If the player was running, it
pauses during the drag and resumes on release below the end. A paused
player stays paused. On macOS, the self-drawn player for local media,
hostname HTTP fallback video, and cleartext HTTP audio accepts Tab
focus. Space or Return toggles playback, the left and right arrows
seek five seconds, and Home and End seek to the ends of the timeline.

The signed macOS 26.6.2 (`25G83`) validation used SDL 3.4.20, Metal,
LUI `270f835d97`, and an isolated graph and worker. All comparisons
used the same fixture bytes for each container and codec. The MP4 and
MP3 were 24 s, and FFprobe identified the 12 s WebM as VP9. FFmpeg
decoded the VP9 and FFV1 samples through end of stream.

| Asset and route | Observed result |
| --- | --- |
| Local H.264 MP4, native display | The paused timeline moved to about 19 s and back to 6 s while held. |
| Hostname HTTP H.264 MP4, AVPlayer frame fallback | Paused scrubbing moved from 3 s to 18 s and back to 11 s before release, with decoded frames at the new positions. A running player reached the right edge, returned to 6 s, and resumed after release over a neighboring block. A subsequent click on that block navigated normally. |
| Numeric HTTP and HTTPS H.264 MP4, retained WKWebView controls | Both routes played through WebKit. |
| Hostname HTTP MP3, native AVPlayer audio | The server returned `206`. The paused timeline moved to about 17 s and back to 8 s while held. The position stayed there after release and did not advance when Play was pressed. |
| Local MP3, native audio | The host reported “No audio output” and presented no seekbar. The VM reported no audio output devices. Local audio scrubbing and sustained audio playback remain unverified on a Mac with an output device. |
| Local VP9 WebM, native decoder | The typed video asset mounted and showed “Can't open media”. |
| Hostname HTTP VP9 WebM, retained WKWebView | The same bytes showed an unavailable control. The fixture server saw zero requests, and the host did not reopen WebM through the MP4-only fallback. |
| Numeric HTTP VP9 WebM, retained WKWebView | The same bytes returned HTTP 200 and played to about 4 s, confirming that this WKWebView can decode the tested VP9 stream when the URL loads. |
| Local and hostname HTTP FFV1 MKV | Native local open failed. The hostname WebKit control did not play and the server saw zero matching requests. |
| Hostname corrupt MP4, AVPlayer frame fallback | The server returned `206` for a deliberately invalid 12-byte body. AVPlayer reported `-11829`, the affected player showed “Can't open media”, and the neighboring H.264 video kept playing. |

Follow-up validation after the audit: [#14514](https://github.com/logseq/logseq/pull/14514) fixed local VP9 WebM playback in the signed macOS native host. The before/after run used the same file that the baseline could not open; the fixed host and Logseq Web both played it, and native keyboard play/pause/seek, scroll clipping, and cold-start behavior passed. [#14518](https://github.com/logseq/logseq/pull/14518) then made Page Up/Page Down scroll the pane containing the focused WebM player rather than always scrolling the main pane. Timed HEIF and FFV1 samples did not play in either the native host or Logseq Web, so they remain shared media-support gaps rather than native-only regressions.

After shutting down and restarting both the signed host and worker,
the hostname H.264 asset retained its original URL and opened paused at
0:00 with first-frame PTS 0.000 s. Its previous position was 13.882 s.
On the same route, Tab focused the player, Right Arrow moved from 0 to
5 s, and Right Arrow during a stationary hold left the frame at
13.625 s. The player kept focus after release. Right Arrow then moved
to 18.625 s and Space started and paused playback.
In standalone Chrome `158.0.8127.37`, the same H.264 fixture on an
HTML `<video controls>` element presented new frames at 17.625 s and
8.833 s while the pointer was held and stayed paused after release.
[Signed host and Chromium recording](https://app.devin.ai/sessions/1b270ce9732e481f869211815c018246?testRecording=dbad0ad9-2601-402e-b1a8-5f8a1cec6e0a)

These results cover the VP9 WebM container and the URL routes above.
VP9 over HTTPS, VP9 in MP4, and other VP9 profiles remain unverified. The
earlier local FFV1 MOV probe identified a missing decoder (`-11833`).

## iOS simulator hosted YouTube playback

An initial standalone WKWebView run on iOS Simulator 26.5 loaded the privacy-enhanced
YouTube embed for `M7lc1UVf-VE` with `playsinline=1`, `start=30`, and the
`Referer: https://logseq.com/` request header. The view had
`allowsInlineMediaPlayback` enabled, matching the mobile player
configuration. Navigation returned HTTP 200. YouTube displayed a
sign-in challenge on Play in both the simulator and a desktop Chrome
control. The simulator video stayed paused at 0:00.

In a later paired run, the stock Logseq iOS 2.0.2 build `1796108769`
from [mobile `e6096960f9`](https://github.com/logseq/mobile/commit/e6096960f92fb58061e6bf1a0e5b479aad278016)
saved `{{YouTube https://youtu.be/M7lc1UVf-VE?t=30}}` through Capture in
a fresh offline graph on an iPhone 17 simulator running iOS 26.5
(`23F73`). The inline player rendered and its thumbnail returned after
a cold restart. On Play the player spun at 0:00 and went black. WebKit
logged Managed Media Source `DecodeError` events for H.264/Opus and
reported `currentTime=30` with `timeIsProgressing:false`.

The standalone WKWebView repeated the configured request on the same
simulator and returned HTTP 200. It also went black on Play and logged
`DecodeError`. Its video element briefly reported 30 seconds, then reset
to 0:00 and paused. Both players went straight to the loading failure in
this paired run. The failed decoder or stream condition remains
unconfirmed.

As a progressive playback control, Logseq's native AVPlayer played the
full 6.2-second unencrypted H.264 MP4 over loopback HTTP with byte-range
responses. The Files picker staged the MP4, but the minimal offline
fixture lacked the Asset class required to save it. Attached-file
playback and physical-device hosted playback remain unverified.
[Paired runtime recording](https://app.devin.ai/sessions/1b270ce9732e481f869211815c018246?testRecording=3769564a-6962-4653-8a69-1a5b5df3d095)

## Linux Wayland hosted YouTube playback

On Ubuntu 22.04.5 LTS with nested software Weston (Pixman, XWayland disabled, and `DISPLAY` unset in the clients), the hosted YouTube player stayed black with the stock GStreamer plugins. Adding Ubuntu's `gstreamer1.0-libav` to the test processes restored playback without rebuilding Logseq or WPE.

| Control | Stock GStreamer | With process-local libav |
| --- | --- | --- |
| Standalone WPE, local WebM (VP8) | Moving frames and advancing time | Decoder override unnecessary |
| Standalone WPE, local MP4 (H.264 Baseline) | HTTP 200, unsupported source (media error 4), time and frame count stayed at zero | Moving frames, 6.31 s and 152 frames |
| Standalone WPE, hosted YouTube wrapper | The wrapper and iframe loaded, and WPE exported frames, but the player stayed black | Play control appeared and video frames changed |
| Logseq native WPE, same hosted wrapper | Player reported ready at 0.0 s and stayed black | Play control appeared, the on-screen counter advanced from 0:03 to 0:08, and the picture changed |

The comparison used a standalone WPE FDO shared-memory shell. The bundled MiniBrowser could not present shared-memory buffers in that Weston session, and Cog `0.12.1-1` exited with status 139. The local VP8 control verified that WPE could render and present video frames before adding libav. The process-local plugin made the GStreamer `avdec_h264` decoder available. The H.264 control and the hosted player both recovered. The codec YouTube selected, the outgoing iframe Referer header, and hardware-backed Wayland playback remain unverified.

| Component | Tested version |
| --- | --- |
| Ubuntu / kernel | 22.04.5 LTS / `6.8.0-1060-aws` |
| Weston | `9.0.0-4ubuntu1` |
| WPE WebKit | `2.36.0-2ubuntu3` |
| WPEBackend-fdo / libwpe | `1.14.2-0ubuntu0.22.04.1` / `1.14.0-0ubuntu0.22.04.1` |
| GStreamer core | `1.20.3-0ubuntu1.1` |
| GStreamer plugins-base / GL | `1.20.1-1ubuntu0.9` |
| GStreamer plugins-good | `1.20.3-0ubuntu1.11` |
| GStreamer libav (test override) | `1.20.3-0ubuntu1` |
| Logseq | `2be1d8c5fcb7293e6ef82eb4e251a29f1af93a3a` |
| LUI | `be3565f4f18646ea22d7866544b781a9b19ac254` |

To reproduce in a disposable graph, add `{{youtube https://www.youtube.com/watch?v=M7lc1UVf-VE}}` and leave block edit mode. The standalone URL is <https://logseq.com/youtube.html?v=M7lc1UVf-VE&enablejsapi=1>. For the process-local comparison on Jammy, run `apt-get download gstreamer1.0-libav` in a disposable directory and extract the downloaded package with `dpkg-deb -x`. Relaunch with `GST_PLUGIN_PATH_1_0` pointing to the directory containing the extracted `libgstlibav.so` and `GST_REGISTRY_1_0` set to a fresh file path in the disposable directory.

## Linux X11 hosted YouTube playback

Packaged WebKitGTK MiniBrowser and native Logseq on Ubuntu 22.04.5 LTS
used the same hosted wrapper, Logseq/LUI revisions, and GStreamer
package versions listed above. All X11 runs used WebKitGTK
`2.50.4-0ubuntu0.22.04.1`, isolated profiles, and a fresh GStreamer registry
per condition.

| X11 surface | Stock GStreamer | With process-local libav |
| --- | --- | --- |
| Packaged WebKitGTK MiniBrowser | The wrapper loaded and stayed black. | Play appeared, the counter advanced from 0:14 to 2:12, and the picture changed. |
| Unchanged Logseq native | The player reported ready at 0.0 s and stayed black. | Play appeared, the counter advanced from 0:03 to 0:08, and the picture changed. |

The plugin exposed `avdec_h264` and was mapped in both WebKit web processes.
The comparison used the same process-local override as the Weston test.
GL, compositing, sandbox settings, and host binaries stayed the same.
The exact codec selected by YouTube remains unverified.

The experimental Linux archive delegates WebKit and GStreamer plugin
discovery to the installed distribution stack. On Debian and Ubuntu,
install `gstreamer1.0-libav` and verify that
`gst-inspect-1.0 avdec_h264` reports the decoder. A future Debian package
can declare the dependency in its package metadata. The current release
archive has no package-manager dependency field. See the
[Linux distribution notes](../ocaml_host/README-linux.md).

## Surfaces not tested or only partially tested

- Audible VoiceOver during the macOS editor audit at Logseq `ab868e2290` with LUI `2a674070` remains unverified. macOS and AVFoundation listed no audio device. The VoiceOver capture and a spoken `say` control through the same capture path both measured `-91 dB` peak. VoiceOver captions identified editing and navigation targets, and an external AppKit observer recorded focus returning to the window on editor close. The audible effect of the offscreen title-close value notification remains unverified. [Runtime evidence](https://app.devin.ai/sessions/080ddc2ca5e04e0e9b04ce829fb74951)

- macOS Japanese inline preedit, conversion candidates, exact commit, and cancellation passed. Korean inline composition and Escape behavior also passed. Switching from ABC to Korean 2-Set through the system input menu produced composed `가나다라` on the first attempt and a repeat in TextEdit, Chromium, and a fresh native block editor. An earlier native run that switched input sources programmatically committed `rkskekfk` first and `ㄱㅏㄴㅏㄷㅏㄹㅏ` after reopening the block. The system-menu run did not reproduce those results, and the cause of the programmatic-switch result remains open.
- A Japanese IME retest on macOS SDL/Metal at Logseq `6f74a9af6e` with LUI `ae2353d7` used an isolated block with 327 committed UTF-16 units across three visual lines. The first explicit Space conversion selected `良い` without moving the segment, and the candidate panel anchored below `良` at the end of line 3 while `い` wrapped to line 4. Automatic Live Conversion suggestions during typing remain unverified. A separate diagnostic build observed AppKit's `firstRectForCharacterRange:actualRange:` request before SDL/OCaml received the updated selection. The request and actual range both reported `(2,11)` with a matching snapshot. A request for `(0,11)` returned `(0,1)` at the soft wrap. After Escape cleared AppKit's mark, the host rejected its stale snapshot before OCaml received the SDL empty edit. [#14272](https://github.com/logseq/logseq/pull/14272) · [Runtime evidence](https://app.devin.ai/sessions/080ddc2ca5e04e0e9b04ce829fb74951)
- macOS Korean IME platform caveat. A standalone program linked to the same SDL 3.4.20 dylib committed `ㄱㅏ나다라` on the first system-menu switch to Korean 2-Set. Uninterrupted input composed normally. Stopping and restarting SDL text input reproduced the decomposed first syllable. This isolates the first-syllable reproduction to SDL and the macOS input context. [SDL #15807](https://github.com/libsdl-org/SDL/issues/15807)
- Real macOS Pinyin composition passed in the block editor, including Pinyin → ABC → Pinyin input-source roundtrips and Search candidate-window placement.
- Structured clipboard parity passed real macOS isolated-graph validation: multi-block copy/paste and cut/paste preserved nested children, native-to-web cross-application paste preserved structure, external plain-text pasteboard output matched web exactly, and both backends exposed HTML (native as a fragment, web with a full wrapper — a minor implementation-format difference rather than a functional bug). Follow-up validation also passed web-specific cut/paste and clipboard persistence after full browser/native restarts.
- Advanced query editor validation on Linux SDL passed for filter add/edit/delete (menu-based value replacement), NOT wrap/unwrap, multi-clause structures, header sort ascending/descending, clause input keyboard interaction (arrows/Backspace/Ctrl+A replacement), completion popup dismissal (Escape/outside click/selection), live result refresh, empty state rendering, and autosave persistence across navigation.
- Mixed AND/OR editing. Chromium and macOS SDL/Metal both reproduced the loss of a singleton OR group and its add control. Merged [#14258](https://github.com/logseq/logseq/pull/14258) preserves explicit AND/OR groups in saved source. The worker still simplifies groups for execution. An earlier macOS candidate retained two clauses inside OR after reopening the journal. On `17a3ab6d`, Chromium preserved a singleton OR beside another clause in the outer AND after reload. The OR control added a second term inside OR, and a second reload retained both groups. The latest focused test also verified that `page` and page-reference conditions retain their saved UUIDs after a rename and another OR edit. On `bab8ec7cfb`, macOS SDL/Metal verified that replacing a two-clause group with AND keeps both clauses after Reload Page. The builder cannot produce invalid DSL. On that build both apps returned `No matched result` for a matching TODO block.
- Query-builder Escape parity. Master Nightly, Chromium, and signed macOS SDL3/Metal at the `cfc7547884` comparison all dismissed the rendered clause action menu and the `+ Filter` popup after one Escape without changing the query or its results.
- Sorting settings. Master Nightly moves sorting rules during the drag and applies their new precedence on release. Chromium and signed macOS SDL3/Metal at `cfc7547884` showed a grip with no reorder. The shared fix on the `c2324e6ae6` base highlights the destination while held, then reorders the rules and results on release. Chromium reload and a cold signed macOS restart preserved both rules and their precedence. A Chromium toolbar remount can close the Sort popup after a change. The same dismissal occurred on the unmodified base when changing a rule's direction. [Runtime evidence](https://app.devin.ai/sessions/e57c2de462b54cce9819d0dd40325538?testRecording=9f4948ec-b51f-46e3-bd06-7a0cccf7d4e8)
- With the same disposable SQLite fixture, the real `(task "Todo")` query on Logseq `757111bb9b` showed six rows in macOS SDL3/Metal and Chromium, including three false positives from a Record class that reused Status. The [#14471](https://github.com/logseq/logseq/pull/14471) candidate `9f363ea48f` showed the same three expected rows on both hosts: direct Task blocks with explicit and inherited Todo, plus a Work subclass with inherited Todo. It merged as `576ef0127b`. Master's `a662b2f4e0` source applies the same Task class rule. The query-builder selection and save path was outside this comparison. [macOS runtime recording](https://app.devin.ai/sessions/e57c2de462b54cce9819d0dd40325538?testRecording=ca15433b-c7f8-45be-9d05-7666bad90c85)
- Chromium on `9f363ea48f` kept a custom Datalog query mounted with the built-in Journal Doing clauses and `:14d` to `:today` inputs. Editing Work's Extends property in the right sidebar removed, restored, and removed its Doing row as the class stopped, started, and stopped inheriting Task. The direct Task Doing row stayed visible, the Todo control stayed excluded, and the page never reloaded. Native live refresh and the built-in Journal widget were outside this check.
- Page-shaped query strings intentionally follow master-compatible DSL semantics on Web and native. Both bare `[[页面]]` and quoted `"[[页面]]"` are treated as page references. The worker classifies the decoded string by its bracket shape, and the query builder serializes it as a bare page reference. Quoting the entire token does not request a literal full-text match.
- Removing the last nested OR clause passed a compiled shared query-builder probe on `b410f2af3c`. The serialized expression `(and "Outer" (or ) (and "Sibling" (or "Deep")))` round-tripped to an empty OR. Adding `"Replacement"` at that insertion point preserved the outer text clause and the sibling AND/OR branch. Chromium reloads and full macOS SDL/Metal restarts preserved the empty OR after autosave and the restored clause after adding it back. Escape dismissed the open clause menu without an edit on both hosts. A read-only copy of the native database showed `(and (or "alpha") "sibling")` before deletion and `(and (or ) "sibling")` after deletion. Live results changed from zero rows to the single sibling match and back. The shared worker omits empty groups from query evaluation, as master does.
- On `b410f2af3c`, a macOS SDL/Metal gallery with all four images mounted wrapped from C (4/4) to A (1/4) and back. Navigating away and back reset zoom to fit. Clicking the backdrop while zoomed closed the gallery, and reopening reset zoom to fit. Opening A from the top counted 1/3. After scrolling the fourth image into view, opening C counted 4/4. Both LUI implementations and master collect the gallery from currently mounted image nodes. In Chromium the same imported fixture showed no image pixels after reload, so the matching gallery count remains unverified.
- `markdown_to_html` on native is the identity fallback (matches the cljs behavior when `window.marked` is unavailable). Real callers are only the plugin marketplace description (`plugins_view.ml`) and the plugin README dialog (`plugin_readme.ml`), so marketplace descriptions and READMEs show raw markdown text instead of rendered HTML. Root cause: no vendored `marked`/DOMPurify equivalents on native and no OCaml markdown renderer in the dependency tree. Deliberately not fixed: the only beneficiaries are the plugin marketplace surface, which remains out of scope, and a correct fix needs a markdown dependency (cmarkit/omd) plus DOMPurify-equivalent sanitization decisions — an architectural choice rather than a small repair.
- Image lightbox richness. Native supports fitted open/close, panning, and pinch zoom from 1x to 4x. Merged [#14260](https://github.com/logseq/logseq/pull/14260) adds occurrence-aware gallery selection and native Control-wheel zoom. In the isolated `A / B / A / C` comparison, native and Chromium advanced from the second A to C. With the 1440x900 test image, the native candidate zoomed using Control-wheel, panned using ordinary wheel, returned to fit, and closed on Escape. On `378348c52`, macOS SDL/Metal also verified the first Control-wheel notch on a single wide image. Sharing controls are disabled in Web and master.
- Normal image galleries in [#14478](https://github.com/logseq/logseq/pull/14478) count from the clicked occurrence, matching Chromium on `9f363ea48f` and the retained master build `2ccc54b0c0`. With A, B, and a second reference to A mounted, clicking the third occurrence opened at 3/3 on the retained native baseline and at 1/3 on signed macOS SDL3/Metal candidate `7e2e3ad94d`. Next showed the first A at 2/3, then B at 3/3, then wrapped to the clicked A at 1/3. Previous, keyboard arrows, Escape and reopen, and single-image opening at 1/1 passed. Native PDF area galleries use document-order numbering. On the same candidate, Maximize on the second capture opened at 2/2, Previous showed 1/2, and Next returned to 2/2.
- The mounted-image sets differed after scrolling to C in the comparison. C was initially outside both sets. After 160 filler blocks, Chromium opened C as the only mounted image, while the smaller native window still had one A mounted. A separate patterned image zoomed on both hosts. Chromium panned it with a primary-button drag. Native panned with horizontal scrolling, and primary-button drag left it stationary. Master zoom and pan and matched viewport virtualization were outside this check. Generic HTTP Markdown images rendered in both hosts, and clicking them left the registered-asset gallery closed.
- Duplicate PDF area captures passed on macOS SDL3/Metal with Logseq build `a8e29fa1da` (same source tree as `2be1d8c5fc`) and LUI `be3565f4f`. Capturing the same blue region twice around one orange capture produced two byte-identical PNGs with separate asset UUIDs and three rendered thumbnails in blue/orange/blue order. Maximize on the third thumbnail opened blue at 3/3. Previous showed orange at 2/3, and two Next presses showed blue at 3/3 and wrapped to blue at 1/3. Chromium on `2be1d8c5fc` displayed blue/red/blue thumbnails. Maximize on the third thumbnail opened blue at 1/3, then Next showed blue at 2/3 and red at 3/3. The Chromium drags used offset rectangles of equal size on a uniform region. Byte identity was verified on macOS only in this comparison.
- On Windows Logseq `0969ab9b00` (same source tree as `9a20951c0f`) with LUI `c911ab98` and PDFium `chromium/8179`, two captures of the same PDF region produced separate thumbnails and PNGs with the same SHA-256. In the main pane, Maximize on the second thumbnail opened at 2/2, Previous showed 1/2, and Next returned to 2/2. Windows popout and cold persistence remain unverified.
- On Linux SDL3/X11 Logseq `2be1d8c5fc` with pinned LUI `be3565f4f`, two capture drags over the exact same rectangle of a PDF page produced separate visible thumbnails and byte-identical PNGs. Opening the second thumbnail showed 2/2. Clicking Previous and Next in that first gallery session left the counter at 2/2. After closing the gallery and reopening from the second thumbnail, Previous and Next showed 2/2 → 1/2 → 2/2. The cause remains unverified. The private AT-SPI registry failed to initialize, so this evidence covers visible interaction. Reusing the same PDF asset URL was outside both the Linux and Windows fixtures.
- In the earlier isolated Lightbox baseline at Logseq `e1f13c3cba` with LUI `ae2353d7e0`, the image boundary under the pointer moved 22 px on macOS SDL3/Metal and 1 px in Chromium at about 1.7× fit. The native Control-wheel fix captures the image coordinates under the pointer before scaling and adjusts both scroll axes after layout, within their scroll limits.
- The native fix diff in `361ccea17c` was tested on Logseq `4e1b49e3de` with LUI `5e093d80` and SDL3 `3.4.20` using Metal. In an isolated graph with a 1600 × 1200 grid PNG, the first off-center crossing moved (0, 0) device px at 1.68× fit. A second zoom after panning moved another crossing (−0.5, +1) device px. Isolated Chromium `158.0.8127.90` on the same Logseq base measured (−0.10, +0.65) CSS px at 1.65× fit and (−0.44, +0.10) CSS px on the second zoom. Standalone PhotoSwipe 5.4.4 using the options from master `08b9489e` reproduced the first Chromium result. The full master app and the reference's second zoom were untested. The native test covered both one-axis overflow orientations. Native and Chromium passed ordinary panning, reset to fit, Escape and reopen, and stepping to the second image. Both hosts exited normally and the isolated databases passed SQLite `quick_check`. [Runtime evidence](https://app.devin.ai/sessions/e57c2de462b54cce9819d0dd40325538?testRecording=938d1de8-c1e0-45d1-b713-f8ce510a7174)
- Graph View rendering interactions remain untested because no accessible graph visualization surface exists; the correct web hash-route probe also redirected back to journals, so this remains a shared product gap rather than a native regression. Native debug-transit export passed in a real isolated macOS host: the Export dialog exposed the choice, the real save panel wrote `Demo-debug-datoms_1795997964.transit`, and the artifact was valid transit JSON containing 2,433 tagged `datascript/Datom` rows in the shared filename/content shape. Direct native-versus-web Flashcards comparison passed for deterministic card ordering (Alpha then Beta), cloze reveal, 1/2/3/4 rating shortcuts, keyboard Good advancement, pointer Easy completion, and the finished state; exact initial due-state parity remains unproven because the copied fixture already carried prior FSRS scheduling state.
- Custom user macros from config.edn `:macros` are validated on the Linux SDL host: positional `$1..$n` substitution, unknown-name warning literals, and single-text expansions match web semantics (missing args remain literal, matching cljs macro-subs). Multi-inline-node expansions are fixed in this branch: known macro wrappers now use the inline `span` raw element while preserving the web `display:inline` contract, and real macOS validation showed bold plus plain fragments adjacent on one line (`logseq-span` height `24`) instead of vertically fragmented inside `logseq-div` (height `48`). Config live-reload is fixed in this branch by deriving macro expansions from the reactive effective graph config rather than memoizing them in the pull cache; real macOS validation showed an existing `{{mfrag end}}` and a fresh `{{mfrag new}}` repaint from `Bold plain-*` to `CHANGED text-*` immediately after a supported in-app config edit, preserving inline `logseq-span` geometry (`150x24`/`153x24`) and restart persistence.
- Built-in `img` macro rendering is fixed in this branch: hiccup image nodes now mount through the native typed image loader rather than a browser-only raw element, so the host fetches/decodes the URL and applies intrinsic or explicit dimensions. Real macOS validation showed a valid PNG requested over HTTP, painted inline at exactly `120x60`, with surrounding text on the same line and no host/worker errors.
- Built-in tweet embeds are fixed in this branch: native iframe nodes now carry typed `width:100%` and `min-height:240px` layout constraints instead of relying on browser-only CSS parsing. Real macOS validation showed the tweet webview overlay visibly loading at `1346x240`; Linux X11 validation showed the complete tweet card inside a `914x240` overlay. Surrounding text appeared before/after the full-width embed on both platforms, with no host/worker errors. Database table row titles now pass the same table context as master, so `tweet`/`twitter` macros render the literal `{{twitter <url-or-id>}}` text there instead of mounting an embedded player.
- Built-in `query`/`namespace`/`embed` deprecation macro layout is fixed in this branch: they now render through full-width `div.warning` nodes so surrounding inline text wraps before and after the block-style warning, matching master's DOM semantics instead of keeping the warning inline.
- Zotero `zotero-imported-file` and `zotero-linked-file` macros are fixed in this branch: they read `:zotero/settings-v2` profiles, render master's missing-directory warnings when unset, and otherwise render inline Open buttons. Real macOS validation showed imported and linked PDF buttons opening distinct fixture PDFs in the internal viewer, a linked non-PDF opening externally in TextEdit, correct full-width missing-settings warnings, sane surrounding inline text, and no host/worker errors.
- Built-in macros. The existing matrix covers image, tweet, video, timestamp, unknown-warning, and cloze cases. On `55b97b19`, macOS SDL/Metal and Chromium also mounted Vimeo, Bilibili, Loom, and generic video shells. Both rendered the invalid-video warning, query/namespace/embed deprecation warnings, Zotero unset-directory warnings, and the literal `{{function audit}}` fallback after a source save and reload. Provider playback remains unverified for this added matrix. Loom returned a provider 404 in both clients. Query-result evaluation for `{{function ...}}` remains a shared gap relative to master's SCI/Clojure evaluator. Merged [#14256](https://github.com/logseq/logseq/pull/14256) fixed the mid-title fenced video macro mismatch. The baseline rendered both the fenced and live macros as players and wrote the width into the fence. The macOS candidate rendered one player and persisted the resized width only on the live macro after a full relaunch. On `55b97b19`, macOS SDL/Metal again rendered one player. Reopened source and the isolated graph database showed `w=410` only on the live occurrence. Native host tests passed, including the occurrence rewrite, and the fence boundaries were compared with master's pinned Mldoc. The existing cloze implementation uses only the final `\\` segment as the cue, matching master.
- The shared function-macro gap was reproduced with a real Task query on `9f363ea48f`. Signed macOS SDL 3.4.20/Metal and Chromium 158 rendered three query rows and kept a nested `{{function (count result)}}` as a literal. The retained master Chromium build `2ccc54b0c0` rendered the matching query's count as `3`. A copy of the expression outside the query stayed literal in all three runs. Master `a662b2f4e0` source still passes the query rows to the SCI evaluator.
- A compiled shared renderer probe on `b410f2af3c` verified `img` source and class substitution, `tweet` and `twitter` mapping to the same status iframe, omission of a long tweet URL with no status ID, query/namespace/embed deprecation warnings, the `function` fallback, both Zotero missing-directory warnings, and the unknown-macro warning. Like master, the renderer treats a tweet argument of at most 15 characters as a direct ID. A Chromium smoke check showed the final cue for a cloze with multiple separators and warning or literal output for unset Zotero imported-file settings, `function`, and an unknown macro. Short invalid tweet arguments left blank iframe space and relative and empty image sources showed broken-image placeholders in this fixture.
- Before [#14293](https://github.com/logseq/logseq/pull/14293), a real 400 × 250 PNG rendered at 173 × 89 on macOS SDL3/Metal and 400 × 250 in Chromium when the `img` macro supplied unitless dimensions `173, 89`. The native build identified as `a8e29fa1da` and shared its source tree with Chromium `2be1d8c5fc`. Both used LUI `be3565f4f`. Native treated the dimensions as pixels. The shared browser renderer emits `width:173;height:89`, which Chromium ignores for layout. The Hiccups 0.3.0 renderer pinned by master `08b9489ecf` emits `style="{:width 173, :height 89}"` for the same expanded style map, which also leaves the intrinsic size. The master comparison covered source and the pinned rendering dependency.
- On the [#14293](https://github.com/logseq/logseq/pull/14293) candidate `b90414dc508c4a0bd94cd34e86e3ed802bc3048f` with LUI `0a47d982095bc9d014ccba744a4c0ff04b7f45bd`, the same PNG rendered at 400 × 250 with unitless dimensions and at 173 × 89 with quoted `"173px", "89px"` in both macOS SDL 3.4.20/Metal and Chromium 158.0.8127.90. Screenshot pixel measurements and Chromium's computed sizes agreed. Both isolated graph databases passed SQLite `quick_check`. Unitless zero and numeric HTML attribute fallback were covered by the native host regression, with interactive coverage limited to the two macro fixtures.
- A compiled shared renderer probe on `a8e29fa1da` mounted `tweet` and `twitter` in table mode. Both produced literal `{{twitter URL}}` text without an iframe. In an isolated Chromium graph on `2be1d8c5fc`, the database table **Name** cell preserved the literal macro and surrounding text and contained zero iframes. On macOS SDL3/Metal, Logseq `a8e29fa1da` (same source tree as `2be1d8c5fc`) and LUI `be3565f4f` rendered both spellings as literal `{{twitter URL}}` text in real **Name** cells. The longer row was visually clipped at maximum column width. AppKit exposed its complete text, including the trailing words. AppKit reported zero web areas with the table open and two nested web areas when the public control post was loaded in the outline. The native host quit normally and SQLite `quick_check` returned `ok`. The table-title and macro code in master `08b9489ecf` uses the same table mode. Full master app rendering was outside this check.
- The outline fixture for tweet ID `1593969270893658112` reserved an embed container on Chromium and macOS SDL3/Metal on the `2be1d8c5fc` source tree, with no post body or visible error. A direct request returned HTTP 200 with the provider's embed bootstrap shell. The provider's oEmbed endpoint returned HTTP 404 for that status. A separate public control (`463440424141459456`) rendered its post body and photo in both the Chromium iframe and the native webview on the same builds. Chromium received HTTP 200 for both the iframe and the post payload. The native overlay clipped the bottom of the photo.
- On macOS 26.6.2 with SDL 3.4.20, Logseq `1e1d5342f7` and LUI `cc9c8b76` reduced a partially clipped `914 × 240` tweet viewport to `914 × 131`. This pinned the header to the top edge when it should have scrolled out of view. Logseq `dedd3248e1` with [LUI #472](https://github.com/logseq/lui/pull/472) at `7589d487` kept the full `(278, −75, 914, 240)` viewport inside a `(278, 48, 914, 117)` clip. The header disappeared and the photo moved with the outline. Bottom-edge clipping, scrolling fully out and back, and Search hide and restore also passed. A clean Logseq `f528324733` build with LUI `196fde40` also verified right-click routing across the top edge. A click inside the full frame and 22 points above the clip reached the native toolbar. At the same x coordinate, a click on the visible photo opened WebKit's image menu. Native horizontal clipping and input edges or gestures beyond this right-click case were untested. [Runtime evidence](https://app.devin.ai/sessions/e57c2de462b54cce9819d0dd40325538?testRecording=26a969e7-9d6f-4d74-a046-18b6b7bbe527)
- Chromium `158.0.8127.90` on the same Logseq Web source kept the tweet's `300 × 240` iframe viewport as the outline clipped its top. The loaded tweet measured `410 px` tall. A Chromium fixture using master `08b9489e`'s iframe markup in a `914 px` container measured a `914 × 240` viewport and a `553 px` tweet document. The complete master application was untested. Both browser runs and the native overlay initially showed only part of the photo, and all three reached the footer by scrolling inside the embed. The same-branch Web frame's narrower width is a separate discrepancy.
- The Vimeo playhead for video `76979871` previously advanced from 00:00 to 00:09 after Play in Chromium on `55b97b197a`, while macOS SDL/Metal `e1f13c3cba` with LUI `ae2353d7e0` stayed at 00:00 with an authorization error. A matching-revision retest used `{{vimeo 76979871}}` in isolated graphs on clean Logseq `1e1d5342f785d699ababa7e29c84c99b147e3468` with LUI `cc9c8b7676705acb6fa9f474a63e2728bb2bd443`. SDL3 `3.4.20` with Metal confirmed the expected player URL and reproduced Vimeo's **Rights issue** at 00:00. Chromium `158.0.8127.90` reached 00:08 with media requests returning HTTP 200 and video `readyState=4`. Moving video pixels were unverified. Both hosts exited normally and the isolated databases passed SQLite `quick_check`.
- On macOS `26.6.2` (`25G83`), standalone WKWebView reproduced the same Vimeo error with the exact native wrapper, the default referrer policy, a loopback base URL, an HTTP-served loopback wrapper, and direct top-level navigation to the Vimeo player. Chromium advanced to 00:05 through the same HTTP-served wrapper. A controlled endpoint confirmed the loopback HTTP `Referer` for both loopback wrapper modes. The HTTPS-base probe reported `document.referrer` as `https://logseq.com`, and the direct probe reported an empty value. The actual native HTTP header sent to Vimeo was unverified. The error reproduced without Logseq or its wrapper. The underlying cause in the WKWebView environment or the provider response remains unconfirmed. [Runtime evidence](https://app.devin.ai/sessions/e57c2de462b54cce9819d0dd40325538?testRecording=1e20611f-0b46-4b34-bcff-e12da6278e24)
- A standalone follow-up on `VirtualMac2,1` with the same macOS build and Safari/WebKit `21624.5.1.11.3` reproduced **Rights issue** at 00:00 with the default WKWebView user agent in fresh ephemeral and persistent stores and with Chromium's exact UA. Both stores received Vimeo cookies. Loopback requests confirmed the UA overrides on the wire. The Chromium UA did not add `Sec-CH-UA` or Widevine support to WKWebView. With the default UA, Vimeo's DASH manifest and initialization media returned HTTP 200, its `com.apple.fps.1_0` EME request rejected with `NotSupportedError`, and the video stayed at `readyState=0` without a reported decoder error. A separate `sinf`/H.264 request for the same key system resolved.
- Safari's exact UA switched standalone WKWebView to FairPlay/HLS. The CDN GET to `f.vimeocdn.com/…/v2/fairplay/…` returned HTTP 200. After `encrypted` with `initDataType=skd` and a legacy `WebKitMediaKeys.createSession` call, WebKit repeatedly emitted `webkitkeyerror` code `6` with system code `0xe00002c7` (`kIOReturnUnsupported`). No key-message or key-added event was observed. The video element subsequently reported `MEDIA_ERR_DECODE` and stayed at 00:00. Stock Safari Private Browsing stayed at 00:00 both directly and in the identical HTTP wrapper. The direct visit showed **Player error**. Safari Web Inspector showed HLS playlist requests and cross-origin frame-access warnings of undetermined relevance. Unencrypted H.264 visibly played in both Safari and WKWebView.
- Chromium `158.0.8127.90` advanced to 10.64 s in the same wrapper with 256 presented-frame callbacks. The captured picture stayed black. Chromium's actual Vimeo iframe request carried the loopback `Referer` and UA client hints. The Vimeo document and observed license-discovery route returned HTTP 200. WebKit-to-Vimeo request headers were uncaptured, and neither WKWebView run showed an HTTP license denial. The FairPlay session failure was reproduced in standalone WKWebView on this VM. Whether it generalizes to physical Macs or other FairPlay streams is unverified. [Runtime evidence](https://app.devin.ai/sessions/e57c2de462b54cce9819d0dd40325538?testRecording=ed8567c7-4785-441e-885d-1fd7e9be50e7)
- Revealed cloze answers on `b410f2af3c` rendered as a single text value in Chromium and on macOS SDL/Metal. Merged [#14276](https://github.com/logseq/logseq/pull/14276) uses the shared inline renderer, matching master's formatting and page references. On PR head `667a436257` (LUI `b3a4840a9f` on SDL/Metal), both hosts revealed bold `Study` and a working `Reference Target` link from the `(hint)` cue. Clicking `Study` restored the cue. Chromium verified Tab, Enter, Space, and focus retention. Repeated Space keydowns were consumed without additional toggles or scrolling. A nested PDF opened in Chromium. At that revision the native nested control received Press and kept the answer revealed without opening the viewer.
- Clean Logseq `e1f13c3cba` with LUI `ae2353d7e0` skipped the Cloze control in both Tab directions and exposed it as static text in AppKit. The paired candidate, Logseq `2a55fb7bca` and LUI `713466a6`, passed Tab and Shift+Tab, a visible ring, Enter and Space activation with focus retained, Button role and AXPress, pointer toggling, and independent pointer navigation of a nested reference. The LUI regression test covers repeated keydowns. No repeat events appeared during the macOS key-hold run. Enter on standalone and nested page references failed to navigate on both the clean baseline and the paired candidate. Both builds opened the reference by pointer. With the inline PDF fix added, clicking the nested PDF rendered page 1 and kept the answer revealed. [Logseq #14283](https://github.com/logseq/logseq/pull/14283) · [LUI #465](https://github.com/logseq/lui/pull/465)
- LUI `17e40e09`, pinned by Logseq candidate `4fd06b4614`, fixes two regressions found during review. The native window suite confirmed drag selection and copy on selectable pressable text, and that repeats from Enter or Space do not activate a menu item after the first press moves focus. It also exercised an actual click on a nested URL-only Link without activating the outer text. The clean Logseq `6a86ecfac7` bundle records SDL `3.4.20` and LUI `f181106c`, including the merged Linux Text and EditableText support. The native host suite, 133 native SDK window tests, and 7,197 Melange UI checks passed. An isolated SDL3/Metal run on that same bundle verified both Tab directions, a visible focus ring, focus retention through Enter and Space, Button role and AXPress, a separate Tab stop for the nested page reference, and page 1 of the nested PDF while the answer stayed revealed. The host quit normally and the isolated database passed SQLite `quick_check`.
- Logseq [#14283](https://github.com/logseq/logseq/pull/14283) merged as `2be1d8c5fc` after its Ubuntu and macOS CI passed. The verified PR head `a8e29fa1da` includes target `b63acf3bcc` and pins merged LUI `be3565f4f18646ea22d7866544b781a9b19ac254`. The clean SDL `3.4.20` Metal bundle passed local host and shared UI checks again. All 133 LUI window tests passed on the merged SDK. In a separate isolated graph, Tab reached Cloze, Enter revealed the answer with focus retained, and the next Tab reached the nested page reference. Enter opened that page in the main pane without entering edit mode. After returning, AXPress toggled the answer in both directions. The host exited normally and SQLite `quick_check` returned `ok`. Nested PDF interaction was verified on the earlier bundle.
- Direct AppKit inspection on the same source tree found `AXButton` both before and after reveal, with focus retained and the title changing from the cue to the revealed answer. The node returned no `AXValue` or `AXPressed`, and `AXExpanded` remained false in both states.
- [LUI #468](https://github.com/logseq/lui/pull/468) uses the existing reactive `aria-pressed` on Cloze to expose a native toggle button. On isolated macOS SDL3/Metal at Logseq `2be1d8c5fc` with SDK candidate `ef2a1e44`, direct AppKit inspection reported `AXCheckBox` with subrole `AXToggle`, and `AXValue` changed from 0 to 1 to 0 through two AXPress actions while focus stayed on the control. Enter reopened the answer, Tab focused the nested link independently, and Enter opened its target. `AXExpanded` stayed false and `AXPressed` was unavailable. The host exited normally and SQLite `quick_check` returned `ok`. Real VoiceOver output on macOS read the collapsed control as the hint text plus "toggle button", then the revealed answer and "selected" after expansion while `AXValue` moved 0→1→0. The PR head `92c1944c` passed 208 focused SDK tests, including the Linux bridge's indeterminate state and named press action. [Logseq #14294](https://github.com/logseq/logseq/pull/14294) merged the SDK pin at `5e093d80`. Live platform validation passed on macOS (`AXValue` 0→1→0), Linux (pyatspi unchecked→checked→unchecked in both fixture and full Logseq), and Windows (production TogglePattern 0→1→0 through external UI Automation, plus Space/Enter and pointer toggling).
- On signed SDL/Metal Logseq `17cb04abf9` with LUI `78b7a89e`, AppKit posted `AXValueChanged` followed by `AXTitleChanged` on the focused `AXToggle`. An external observer read the changed value during both callbacks. The immediate VoiceOver caption showed the revealed answer. A signed comparison build posted title before value, retaining both events and focus. The immediate caption then included “selected,” the answer, and “toggle button.”
- Logseq adopted the shared AppKit notification order in [#14533](https://github.com/logseq/logseq/pull/14533). On strict-signed SDL/Metal Logseq `0311a47f48` with LUI `b6f7f00f`, VO+Space immediately captioned the selected state on reveal and omitted it on collapse. The external observer received `AXTitleChanged` before `AXValueChanged` on both transitions, with values 1 and 0 on the same focused toggle. The focused SDK suites also passed in-process AT-SPI and UI Automation checks. Live Linux and Windows toggle validation is recorded above under #14294. [macOS runtime recording](https://app.devin.ai/sessions/080ddc2ca5e04e0e9b04ce829fb74951?testRecording=d118b479-74b5-45a4-9c99-c75930708897)
- The macOS VM has silent audio output. These signed runs verified VoiceOver captions and external AppKit events. Spoken output remains unverified.
- Native page-reference Enter activation merged in [#14286](https://github.com/logseq/logseq/pull/14286). On isolated macOS SDL3/Metal, Logseq `c0aae5fe8e` with LUI `ae2353d7e0` opened standalone and revealed Cloze references in read mode. Space left both links in place. Pointer navigation still worked. Ctrl, Command, and Alt combinations did not navigate. Chromium `667a436257` also opened the revealed reference with Enter. Review revision `919606658a` retested both native references with Enter and Shift+Enter and opened a standard tag with Enter. The sidebar action left the Cloze revealed. An href-only Scheduled and Deadline heading received Enter and retained focus without navigation. The handler checks for reference metadata before canceling Enter, and the host trace did not capture the cancellation flag. Both completed review runs quit normally, and their isolated databases passed SQLite `quick_check`. Wrapper-only tag metadata, key repeats, prior cancellation, and IME composition remain unverified.
- On clean Logseq `acea81fbd2`, signed macOS SDL 3.4.20/Metal (LUI `fe130c4c`, CodeMirror ML `4417595351`) and Chromium 158 (CodeMirror JS `5.65.21`) both tabbed to the Cloze cue in both directions and showed its focus outline. Enter and Space revealed the formatted answer and hid it again with focus retained. Tab reached the revealed page link independently and Enter opened the page in read mode. External AppKit inspection reported `AXToggle` with `AXValue` changing from 0 to 1. The retained master Chromium build `2ccc54b0c0` confirmed Tab reachability. Master `a662b2f4e0` was inspected in source and still sets the button role and tab index. [macOS runtime recording](https://app.devin.ai/sessions/e57c2de462b54cce9819d0dd40325538?testRecording=a98230c8-0dc3-4ac5-ac2f-b81fcfe3baf3)
- A fresh macOS SDL/Metal graph confirmed that both ordinary and nested inline Markdown PDF links received Press without opening the viewer on Logseq `624475ed8a` with LUI `c911ab98`. The same PDF opened from its registered asset block. Merged [#14282](https://github.com/logseq/logseq/pull/14282) registers the native inline handler. At PR head `6b2f89e49a` with LUI `ae2353d7`, all three entry points rendered page 1. The standalone block stayed in read mode, and closing and reopening the viewer inside Cloze preserved the revealed answer. The host quit normally. The test cleaned up the detached worker separately.
- Overlong video timestamps are rejected by the shared Web and native parser after [#14267](https://github.com/logseq/logseq/pull/14267). Melange tests and a native OCaml probe covered integer parsing and total-seconds overflow. Native playback and seeking were outside this fix's validation.
- The shared YouTube URL parser now selects `v`, `t`, and `start` by query key after [#14269](https://github.com/logseq/logseq/pull/14269). The regression fixture put `list` ahead of `v` and a lookalike `t=` inside a parameter value. The generated embed URL used the real video ID and start time. Playback on that URL was outside this fix's validation.
- Native video resize updates the webview-backed frame during drag, saves `w=N` on release, restores the default width on double-click, cancels on window blur, and limits the width to 160 pixels through the block title width. Prior macOS and Linux X11 validation covered playback through native webview overlays. Native YouTube playback timestamps are sampled asynchronously and interpolated during playback. Native Wayland uses WPE WebKit for embeds.
- A native Wayland candidate for [#14259](https://github.com/logseq/logseq/pull/14259) loaded a hosted YouTube embed container under software Weston without XWayland. A test-only URL substitution played local VP8 WebM with verified frame changes and pointer, wheel, and keyboard input. The final head `2da418a368` passed the native build and host tests. X11 WebKitGTK passed local webview lifecycle checks. See [Linux Wayland hosted YouTube playback](#linux-wayland-hosted-youtube-playback) for the later hosted playback test.
- YouTube request identification shipped in [#14251](https://github.com/logseq/logseq/pull/14251). Chromium at `8e41ed1c` passed guest playback, a 30-second start, and timestamp seeking for standard and privacy-enhanced embeds. A disposable Windows package combining `426a011833` from #14244 with the changed files from #14251 passed the same playback and seek checks through the hosted wrapper. Native YouTube playback through the hosted wrapper was also verified on macOS, plus software Weston and X11 with the process-local decoder. Mobile hosted playback remains unverified.
- Native PDF document metadata now sources user-visible Info values through PDFKit/PDFium and presents them in one fixed canonical order in the dialog and Copy all ([#14535](https://github.com/logseq/logseq/pull/14535)). The whole-file marker scan was removed because markers in unrelated streams could falsely report encryption and form/signature flags; bounded structural checks now omit unresolved encryption, AcroForm, XFA, collection, and signature rows instead of guessing. pdf.js `Trapped` and `Custom` fields are documented as unsupported, and object-stream metadata expansion is intentionally frozen. Signed macOS validation matched 12 expected values for a normal control and 14 for an encrypted control, while password unlock, Search, Outline, annotation jumps, continuous scrolling, and modified-wheel zoom still passed.
- Native PDF password and modified-wheel behavior now matches the audited master flows: encrypted PDFs open through a masked retry prompt rather than a blank viewer ([#14516](https://github.com/logseq/logseq/pull/14516)), and Ctrl/Command-wheel zooms around the pointer while plain wheel scrolling is unchanged ([#14517](https://github.com/logseq/logseq/pull/14517)). Signed macOS validation covered wrong-password retry, unlock, search, cancellation/reopen, detached windows, off-center pointer anchoring, Auto Fit at very small scales, and ordinary scrolling.
- Rotated PDF pages now keep PDFKit rendering, hit testing, selection, and copied text aligned with their displayed rotation, while scaled/cropped glyphs are omitted consistently from Linux PDFium copies ([#14555](https://github.com/logseq/logseq/pull/14555)). Signed macOS validation covered rotated rendering and copy ordering; the Linux PDFium probe covered crop-edge selection after automated review corrections.
- Windows native block editors now paste registered PNG clipboard data as graph assets ([#14559](https://github.com/logseq/logseq/pull/14559)). Packaged Windows validation used scan-code Ctrl+V and external UI Automation: the pasted image was byte-identical, ordinary text paste was preserved, PNG data did not leak into search input, and the asset survived a cold host and worker restart.
- Native H1/H2 outliner controls now use the same vertical alignment as Chromium master and current Web: signed Cocoa and Metal measurements moved H2 bullets from 8px to 18px below the heading top ([#14553](https://github.com/logseq/logseq/pull/14553)) and H1 bullets to 24px ([#14556](https://github.com/logseq/logseq/pull/14556)), without changing H3-H6 or ordinary rows. Expanded-row hover caret opacity is also aligned at 0.40 instead of the previous multiplied 0.16 ([#14560](https://github.com/logseq/logseq/pull/14560)).
- Direct HTTP(S) video players on macOS are keyboard reachable and operable like their local counterparts ([#14561](https://github.com/logseq/logseq/pull/14561)). Signed SDL/Metal validation covered Tab/Shift+Tab focus, Space/Enter play-pause, arrow/Home/End seeking, and PageUp/PageDown scrolling the containing outline while focus stayed on the player.
- Native search and editor visual details continue to align with master: CSS hex colors render as their literal values ([#14590](https://github.com/logseq/logseq/pull/14590)), the Cmd+K clear control matches master's icon state ([#14593](https://github.com/logseq/logseq/pull/14593)), HTTPS audio mute state is independent per player ([#14594](https://github.com/logseq/logseq/pull/14594)), wrapped read-mode titles preserve end-of-visual-line caret placement when entering edit mode ([#14595](https://github.com/logseq/logseq/pull/14595)), native Slim code blocks highlight `scss:` filters and dedented lines correctly ([#14599](https://github.com/logseq/logseq/pull/14599)), and Rust unary/never-type bang operators use operator ink ([#14601](https://github.com/logseq/logseq/pull/14601)). Signed macOS validation covered the visual and copy regressions for these changes.
- macOS VoiceOver interaction is now isolated correctly behind native modal dialogs ([#14580](https://github.com/logseq/logseq/pull/14580) with [lui#507](https://github.com/logseq/lui/pull/507)). Signed validation covered permission-revoke confirmation ownership, ordinary popover dismissal, background control inertness while modal, and focus restoration afterward. Linux X11 embedded WebKitGTK content also repaints newly exposed pixels when scrolling back into view ([#14596](https://github.com/logseq/logseq/pull/14596) with [lui#508](https://github.com/logseq/lui/pull/508)); packaged 1×/2× validation matched every paused-video pixel after scroll-back.
- Windows native block editors now support Ctrl+Insert copy with WebView2 scan-code delivery and cancellation semantics ([#14597](https://github.com/logseq/logseq/pull/14597)). Packaged Windows validation copied selected block text, preserved collapsed-caret behavior, respected a custom binding that cancelled the keydown, and kept Ctrl+C plus Shift+Insert behavior intact.
- Native graph management now covers asset-inclusive local backup/restore, encrypted graph download/upload, collaborator invitation/removal/leave UX, presence editing markers, and transfer progress/cancellation aligned with master ([#14545](https://github.com/logseq/logseq/pull/14545), [#14547](https://github.com/logseq/logseq/pull/14547), [#14581](https://github.com/logseq/logseq/pull/14581)). Isolated runtime validation covered local server flows and duplicate-session editing markers; production Cognito authorization, hosted RTC reconnect behavior, and Cloudflare Durable Object deployment remain environment-limited. Server-side graph deletion now requires the same manager permission as the UI action ([#14611](https://github.com/logseq/logseq/pull/14611)), encrypted invitations confirm recipient-key delivery before reporting success ([#14612](https://github.com/logseq/logseq/pull/14612)), and the db-sync lockfile again supports frozen production installs ([#14617](https://github.com/logseq/logseq/pull/14617)).
- Query result function macros now evaluate against the nearest query's post-transform rows, including duplicate main/sidebar mounts, nested map/set aggregates, reference-valued properties, and invalid-expression isolation ([#14600](https://github.com/logseq/logseq/pull/14600)). Signed macOS, Chromium, and master validation covered the complete duplicate-view lifecycle: closing the sidebar copy, editing membership in the main query, and observing the main table and macros refresh without reload.
- Query result macro `min` and `max` compare `nil` as zero and return the winning operand. A two-row query's child macro generated `12.5` from the row count. Master Nightly rendered `[nil 12.5]` and the clean macOS worker left the macro literal. The patched worker rendered `[nil 12.5]` in Chromium and signed macOS SDL3/Metal. On both runtimes, the ordinary query and sidebar copy agreed on property extrema. After closing the copy, a property edit updated the main query and maximum from `12.5` to `15.75` without navigation. The same Master builder query supplied `nil` for the qualified property lookups, so property-derived extrema were verified on Chromium and macOS only.
- Cmd+K, slash-command, and editor caret behavior continues to align with master: Link and Image link cancellation preserves `/link` while submission replaces it with Markdown ([#14621](https://github.com/logseq/logseq/pull/14621)), protected Status defaults show one worker warning and user-defined defaults are marked active ([#14628](https://github.com/logseq/logseq/pull/14628)), wrapped-title clicks use the native read layout's byte hit ([#14622](https://github.com/logseq/logseq/pull/14622)), and Delete/Backspace near folded references no longer triggers paired-completion insertion ([#14616](https://github.com/logseq/logseq/pull/14616)). Signed macOS replay and the full shared UI suite covered these paths.
- Native syntax highlighting now matches Web for Go custom type declarations/references ([#14610](https://github.com/logseq/logseq/pull/14610)) and Clojure qualified call heads ([#14624](https://github.com/logseq/logseq/pull/14624)). Native media routing opens remote `Audio-*` WebM recordings in the compact audio player ([#14619](https://github.com/logseq/logseq/pull/14619)); audible playback and paused seeking still require validation on an audio-capable Mac.
- PDF annotation navigation now briefly fades in the destination highlight ([#14618](https://github.com/logseq/logseq/pull/14618)), and Command/Shift modifier drags can create area highlights without breaking text selection or toolbar capture ([#14630](https://github.com/logseq/logseq/pull/14630)). Signed macOS validation covered repeated linked-highlight navigation, persistence after reopen, modifier ordering, copy, and ordinary capture.
- Linux native accessibility now scopes AT-SPI to the active modal ([#14613](https://github.com/logseq/logseq/pull/14613)), publishes initial dialog focus before Tab ([#14625](https://github.com/logseq/logseq/pull/14625)), and exposes localized accessible names for the Sync/Publish Server URL dialogs ([#14631](https://github.com/logseq/logseq/pull/14631)). Packaged X11 and native Wayland validation covered focus entry, nested cancellation, window switching, and restored opener focus. Windows native editors now honor cancellable Shift+Delete cut and Ctrl+V paste semantics through WebView2 scan-code delivery ([#14615](https://github.com/logseq/logseq/pull/14615), [#14627](https://github.com/logseq/logseq/pull/14627)).
- Right-sidebar Help and Contents now match Chromium master's shared spacing, list markers, page-body spacing, and row geometry ([#14614](https://github.com/logseq/logseq/pull/14614), [#14623](https://github.com/logseq/logseq/pull/14623), [#14629](https://github.com/logseq/logseq/pull/14629)). Signed Cocoa and Metal validation compared light and dark themes against Chromium master/current Web, including Keyboard shortcuts activation and pixel-identical unchanged Contents crops.
- macOS block-link context menus now expose AppKit `AXShowMenu` for VoiceOver and right-click parity while remaining suppressed inside active native modal dialogs ([#14620](https://github.com/logseq/logseq/pull/14620), with [lui#509](https://github.com/logseq/lui/pull/509)). Signed validation covered direct AppKit, VoiceOver, hover-preview hit ordering, Flashcards modal suppression, and focus restoration after dismissal.
- Native editor text-selection and block-drag edge auto-scroll now scroll continuously at the bottom viewport edge and stop after release ([#14637](https://github.com/logseq/logseq/pull/14637)). Real Linux validation covered selection growth into newly revealed rows, undo restoration, correct drag-drop placement, and no data loss; the browser-master implementation relies on native HTML drag/selection behavior rather than an explicit shared implementation.
- macOS PDF search now finds phrases hyphenated across line wraps and highlights both parts of the result ([#14638](https://github.com/logseq/logseq/pull/14638)). The PDFium backend used by Linux and Windows now has the same wrapped-phrase capability, including the dotted-capital `İ` case-fold boundary ([#14643](https://github.com/logseq/logseq/pull/14643)). Signed macOS validation and the pinned Linux PDFium probe covered cross-page navigation, suffix-only queries, inline hyphens, whitespace wraps, match-case behavior, and result ordering; Linux and Windows desktop UI interaction remains unverified.
- The inline and standalone PDF viewers expose the window-switching icons as named buttons. Signed macOS SDL/Metal validation covered keyboard traversal and activation, pointer, AppKit AXPress, and VoiceOver VO+Space in both directions. Opening the standalone viewer preserves the inline page at launch. Docking returns to the original inline viewer at its own page.
- Windows native block editors now treat Alt+Backspace as undo in the same editing cases as master ([#14642](https://github.com/logseq/logseq/pull/14642)). Packaged Windows validation used scan-code input and external UI Automation for selection and collapsed-caret undo, while Ctrl+Z, ordinary Backspace, and Ctrl+V cancellation remained intact. Active IME composition and custom Alt+Backspace bindings remain untested.
- Flashcards exposes its localized dialog name to native accessibility clients ([#14644](https://github.com/logseq/logseq/pull/14644)). The sidebar opener is now a focusable button ([#14668](https://github.com/logseq/logseq/pull/14668)). Signed macOS SDL/Metal validation confirmed that both Escape and Close return AppKit focus and the VoiceOver cursor to Flashcards. With VoiceOver off, Tab reached Flashcards, Return opened the dialog, and Escape restored focus so the next Tab reached Pages. VoiceOver speech audio was untested.
- Linux AT-SPI can open the same block context menu as right-click on standalone, inline, and revealed-cloze links ([#14648](https://github.com/logseq/logseq/pull/14648)); packaged X11 validation covered menu actions, dismissal, link activation, Simplified Chinese UI text, and stale-action rejection while Settings is modal.
- Right-sidebar Contents context-menu targeting now matches current Web more closely: menu anchoring uses the hit element ([#14640](https://github.com/logseq/logseq/pull/14640)), and the title row has the same 20px hit area ([#14645](https://github.com/logseq/logseq/pull/14645)). Signed Cocoa and Metal validation covered light and dark themes, both menu entry points, Escape, Collapse, and Expand; Chromium master still anchors right-clicks to the full header. The disclosure arrow foreground now matches the shared sidebar control color ([#14650](https://github.com/logseq/logseq/pull/14650)).
- The native graph switcher now exposes refresh and restore/add-existing actions aligned with master ([#14647](https://github.com/logseq/logseq/pull/14647)), with the host contract updated in [#14653](https://github.com/logseq/logseq/pull/14653). Signed macOS loopback validation covered preparing-to-ready refresh without duplicate requests, restoring a disposable SQLite graph into a new local graph, signed-out restore availability, and hidden refresh while signed out.
- Tag settings schema rows now edit the property description instead of opening the Status picker, in both the regular tag page and Cmd+K ([#14649](https://github.com/logseq/logseq/pull/14649)). Signed macOS validation covered first-click focus, blank and existing descriptions, persistence, one-Escape editor dismissal without closing tag settings, tagged-block Status behavior, and Cmd+K page/block/tag activation.
- Native Clojure highlighting now matches Web for bare core symbols, Unicode suffixes such as `comment全` and `map全😀`, `comment` form bodies, and custom call heads including accented names ([#14632](https://github.com/logseq/logseq/pull/14632), [#14651](https://github.com/logseq/logseq/pull/14651), [#14656](https://github.com/logseq/logseq/pull/14656)). Signed macOS comparisons used CodeMirror 5.65.18 token classes. Leading-Unicode call heads such as `全map` remain a real tokenizer gap because the pinned Lezer grammar rejects their initial character and recovery assigns the operator role to a later token; fixing that requires upstream grammar widening or a larger recovery-role correction.
- The expanded right-sidebar Contents disclosure caret now points in the correct direction in Cocoa and Metal across light and dark themes ([#14655](https://github.com/logseq/logseq/pull/14655)). Linux AT-SPI can open the same block context menu as right-click from plain block text and headings as well as links ([#14658](https://github.com/logseq/logseq/pull/14658)); packaged X11 validation covered menu targeting, dismissal, press-to-edit, and modal rejection.
- macOS WebKit video players can enter element fullscreen and return inline without losing the paused timestamp ([#14659](https://github.com/logseq/logseq/pull/14659), with [lui#511](https://github.com/logseq/lui/pull/511)). Signed validation covered remote H.264 and local VP9, Escape, scrolling, Cmd+K, and app quit while fullscreen. WebKit can still stall a paused seek after an ended video is hidden and shown again, and the pointer-to-keyboard duplicate-key issue remains separate.
- Native tag settings now stay open when Escape closes an idle inline editor, matching master ([#14660](https://github.com/logseq/logseq/pull/14660)). Signed validation covered inline description commits, nested picker Escape, backdrop dismissal, ordinary Settings Escape, and staged Cmd+K Escape.
- Linux and other non-mac native editors now treat exact Ctrl+Shift+ArrowUp/Down as vertical text selection rather than collapse/expand ([#14661](https://github.com/logseq/logseq/pull/14661)). Real Linux validation covered multiline selection replacement, cross-block selection, plain Ctrl collapse/expand, Alt+Shift block movement, and Ctrl+Shift horizontal word selection.
- Query view sorting rules can now be reordered by dragging in Chromium and native, with the destination highlighted while held and precedence persisted before refresh ([#14663](https://github.com/logseq/logseq/pull/14663)). Signed macOS validation covered both drag directions, result ordering, reload/cold-restart persistence, and live query refresh after database edits. The flat-outliner collapse rail now restores the native pointer cursor, hover fill, pressed opacity, and correct overlapping input order ([#14664](https://github.com/logseq/logseq/pull/14664)).
- Linux native tag/table Name cells were rechecked against hosted master with mixed inline titles. Current native renders `[[Beta]]` with master's visible bracket chrome and a clickable `Beta` reference, renders bold emphasis, clips long mixed titles inside the Name cell, and navigates to Beta when the reference is clicked; hosted master follows the same click behavior. Hosted master also renders the display-form inline `#Movie` tag as plain text in this table title, so native's plain `#Movie` is parity. The earlier raw-markup, wrapping/overlap, and click-routing mismatch no longer reproduces on current `refactor/lui`, and no remaining defect is confirmed in this lane. Runtime evidence: `/tmp/table-inline-closeout/`.
- Right-sidebar `+ Add property` rapid-open and duplicate Contents identity defects are addressed in [#14892](https://github.com/logseq/logseq/pull/14892). Real Linux validation passed the rapid-open race, tag picker, External URL persistence, duplicate Contents panes, and collapse cleanup; navigation away while the picker remains open is still unverified, and one collapse attempt needed repeated outside clicks before collapsing. Runtime evidence: `/home/ubuntu/screencasts/props-final-review-verify/props-final-review-verify-edited.mp4`.
- Controlled Linux property-editor follow-up: first-property discoverability is not a mismatch (native and master both expose page-title `Set property` on hover and `Ctrl-Alt-P`), and committed date navigation/reopen/clear behavior matches master. The remaining literal empty text affordance is addressed in [#15041](https://github.com/logseq/logseq/pull/15041); the missing in-picker node `Clear` affordance is addressed in [#15045](https://github.com/logseq/logseq/pull/15045).
- Graph View is intentionally removed from the LUI desktop surface: the sidebar entry is absent, and the unimplemented `g g`/`go/graph-view` shortcut and command registration have been removed rather than treated as native parity defects. Legacy graph-visualization behavior is therefore out of scope for native-versus-web comparison. Earlier runtime evidence: `/tmp/logseq-parity-audit/evidence/graph-view-gg-native-vs-web.png`.
- Linux Settings theme thumbnails were blank only in a development executable that lacked the repository asset root. With `LOGSEQ_NATIVE_ASSET_DIR` pointing at `resources`, this is environment setup rather than a product defect. Runtime evidence: `/tmp/logseq-parity-audit/evidence/settings-theme-thumbnails-native-vs-web.png`.
- Linux native advanced query source editing is fixed in [#14866](https://github.com/logseq/logseq/pull/14866) and [#14868](https://github.com/logseq/logseq/pull/14868): the visible settings control opens a typed native source editor by mouse or keyboard, typed Datalog evaluates as `Live query (2)`, and Escape flushes the pending save without closing the editor. The focused result-view audit also fixed missing Page grouping controls in [#14900](https://github.com/logseq/logseq/pull/14900), stale Name-column visibility in [#14901](https://github.com/logseq/logseq/pull/14901), gallery card layout/selection in [#14903](https://github.com/logseq/logseq/pull/14903), flattened grouped-gallery boundaries in [#14905](https://github.com/logseq/logseq/pull/14905), and UUID gallery titles including nested references in [#14909](https://github.com/logseq/logseq/pull/14909). Non-Page scalar grouping and duplicate row membership across non-Page groups were subsequently validated in the extended scalar-Label fixture, including nested journal partitions and synchronized collapse state. Cover-bearing gallery media is fixed in [#15122](https://github.com/logseq/logseq/pull/15122): video, PDF, text/file, and image asset covers render in native gallery cards like hosted master. Gallery custom card sizing is fixed in [#15112](https://github.com/logseq/logseq/pull/15112); real Linux validation covered pointer dragging, keyboard stepping, persistence, and the media-volume slider regression. Runtime evidence: `/tmp/group-list-headers-validation/report.md` and `/tmp/group-list-foldable-sync-validation/report.md`.
- Extended Linux advanced-query follow-up fixed empty grouped headings in [#15054](https://github.com/logseq/logseq/pull/15054), distinct grouped counts in [#15055](https://github.com/logseq/logseq/pull/15055), scalar grouped-list headings and cross-pane collapse in [#15056](https://github.com/logseq/logseq/pull/15056), virtual-row sort/filter popover anchoring in [#15057](https://github.com/logseq/logseq/pull/15057) and [#15079](https://github.com/logseq/logseq/pull/15079), query-column ordering and Page omission in [#15081](https://github.com/logseq/logseq/pull/15081), empty-filter picker lifecycle in [#15082](https://github.com/logseq/logseq/pull/15082), Match all/any select mounting in [#15083](https://github.com/logseq/logseq/pull/15083), and temporal operator value preservation in [#15088](https://github.com/logseq/logseq/pull/15088). Controlled SQLite inspection showed persisted multi-key sorting is decoded and applied by the worker in the correct order. The earlier apparent `Updated At` tie-break mismatch is not confirmed as a native defect: an update that only rewrites `block/updated-at` does not stamp `block/tx-id` in either master or native, so a mounted row snapshot can continue displaying the old timestamp while fresh worker sorting uses the new value. This stale display is shared master behavior and needs a product decision before changing it. Exact-value filter suggestions are not confirmed as a native parity defect. Static master comparison shows that custom queries pass only `:query-row-uuids` into `views/view`; master never converts those rows to the `:query-entity-ids` option read by `filter-property` and `filter-value-select`, while `get-view-entities` returns `nil` for `:query-result`. Consequently hosted master cannot populate exact-value suggestions for custom-query filters either. This is a shared upstream master gap that needs a product decision before changing native behavior. Query-scroll persistence has since been validated in a real Linux client: after resizing the native window so the query was genuinely clipped, scrolling down, and mutating a visible `Rank` cell, native stayed in the same lower region just as hosted master did. Runtime evidence: `/tmp/parity-remaining-export-query/report.md`.
- Linux native favorites drag reorder hit-testing is fixed in [#14862](https://github.com/logseq/logseq/pull/14862), and live row rearrangement is fixed in [#14955](https://github.com/logseq/logseq/pull/14955). Focused Linux audit matched hosted Web for unpin/re-pin insertion at the top of Favorites, inert Recent-row dragging, post-drag Recent click navigation, `mod+c`, `mod+c mod+c`, and the `mod+c mod+s` completion toast. A controlled instrumented retest did not reproduce the earlier rapid-collapse or picker-first-click mismatches: all five rapid collapse toggles fired, and picker-dismissed navigation reached `push-page` before the visible route update. Those earlier observations remain timing/hit-accuracy suspects rather than confirmed defects. The reindex progress indicator remains untested because the small fixture rebuild completes too quickly to compare; wider reorder/re-pin boundaries also remain untested. Runtime evidence: `/tmp/sidebar-edge-parity-evidence/native-repin-alpha-top.png`, `/tmp/sidebar-edge-parity-evidence/web-repin-alpha-top.png`, `/tmp/sidebar-edge-parity-continuation-evidence/native-recent-click-beta.png`, `/tmp/sidebar-edge-parity-continuation-evidence/web-recent-click-beta.png`, `/tmp/right-collapse-rapid-evidence/native-collapse-instrumented.log`, and `/tmp/right-collapse-diagnostic2-evidence/native-instrumented-second-pass.log`.
- Signed-out Settings/profile surfaces matched hosted Web in the focused Linux audit: Account/profile navigation was absent on both, and General/Features/Advanced controls showed no obvious missing signed-out controls. Signed-in profile surfaces remain environment-limited. A deeper Linux audit verified signed-out tab presence, General language/theme/font/accent rows, Editor toggles and date format, Advanced toggles, Features home page, and Flashcards persistence. Sync/Publish Server URL Save/Reset initially closed their native editor while hosted master kept it open; that defect is fixed in [#15165](https://github.com/logseq/logseq/pull/15165). Native updates the Advanced row label immediately while hosted master can remain stale until the pane remounts; do not regress native to master's stale rendering. The apparent half-size Settings layout comparison is not confirmed as a product defect because hosted-browser device-scale-factor overrides have repeatedly distorted prior visual comparisons. Runtime evidence: `/tmp/logseq-surfaces-audit/evidence/native-settings-features.png`, `/tmp/logseq-surfaces-audit/evidence/web-settings-features.png`, `/tmp/settings-profiles-parity/`, and `/tmp/settings-url-fix-validation/`.
- The French Settings `What's new?` comparison is not a native translation defect. Hosted master renders `Quoi de neuf ?` when French is already selected before loading, but after changing English to French in a live Settings session it keeps the stale English link until reload. The master root cause is `app-updater`'s memoized HSX component receiving only the immutable `version` argument and not subscribing to `:preferred-language`; native correctly retranslates immediately. Do not regress native to the stale master behavior; a fix belongs to master's i18n/render invalidation ownership.
- Signed-in Settings/profiles were compared on the same `e2etest` account and remote graph. The empty-state Invite button, user-menu logout reveal, and Encryption key/reset-password presentation mismatches are fixed in [#15175](https://github.com/logseq/logseq/pull/15175). The Personal access token expiration control remains an architectural difference rather than a confirmed local defect: hosted master uses Chromium's native `input type="date"` presentation (`mm/dd/yyyy` in the audit locale, with browser Clear/Today actions), while the native host has no browser-native date control and uses the shared custom calendar. Do not rewrite that control cosmetically without a product decision about the intended native date-input contract. Direct interactive native sign-in remains environment-limited on Linux by missing Secret Service support; sensitive/destructive account actions were intentionally not exercised.
- A follow-up signed-in interaction audit passed email mask/unmask toggling, the self-manager Collaboration row, Copy public key clipboard bytes, Encryption reset/forgot form structure, PAT permission selection, and valid PAT date commits. The private-key password input width, unbounded PAT graph dropdown, and stale-date validation mismatches are fixed in [#15176](https://github.com/logseq/logseq/pull/15176). Hosted master's private-key dialog close button also closes the entire Settings modal because its `on-close` callback invokes `shui/dialog-close!`; do not replicate that surprising close semantics without a product decision. Hosted master's PAT form validation accepts parseable future dates beyond its `:max` one-year attribute even though the token API rejects them; native intentionally keeps the API-compatible upper-bound validation while committing the invalid selection so Create visibly disables instead of silently retaining stale state. Multi-member Collaboration rows and destructive/sensitive submissions remain untested.
- Settings → Keymap static coverage matched hosted master for the shared command catalog and default bindings in the controlled Linux audit. Interaction parity fixes landed in [#15123](https://github.com/logseq/logseq/pull/15123), [#15124](https://github.com/logseq/logseq/pull/15124), [#15125](https://github.com/logseq/logseq/pull/15125), [#15126](https://github.com/logseq/logseq/pull/15126), [#15127](https://github.com/logseq/logseq/pull/15127), [#15128](https://github.com/logseq/logseq/pull/15128), and [#15130](https://github.com/logseq/logseq/pull/15130): custom binding labels, live custom counts, clean-add Undo behavior, the keystroke-filter remove hint, recorder focus ownership, staged search Escape behavior, and immediate disabled-row refresh now match master. Runtime evidence: `/tmp/keymap-rebinding-parity-evidence/`.
- Settings file-editor parity is fixed in [#15168](https://github.com/logseq/logseq/pull/15168): the file editor surface, blur/Escape saving, config schema and duplicate-key validation, ordered native writes, graph-switch draining, quit-time flushing, and input suppression during close preparation now match master's save semantics on the validated Linux matrix. Runtime evidence is linked from the PR.
- Keyboard shortcut runtime coverage was audited in isolated Linux native instances against master's shortcut configuration. Settings/help/layout/appearance/wide/theme/document-mode/recency toggles, custom rebinding and disabled custom bindings, property shortcuts, comment opening, and journal navigation all matched the applicable master semantics. The earlier apparent journal-navigation failures were editor-focus contamination: a newly created journal is editing, so master's `global-non-editing-only` commands are correctly suppressed until Escape. Two confirmed defects are fixed in this module: `g f`/`t c` now toggle an open flashcards dialog instead of only opening it, and `mod+shift+f` favorite toggling is owned by the configurable keymap rather than a hardcoded sidebar handler, uses master's exact `:page` route target, and no longer favorites today's journal from Home. A follow-up audit confirmed that `mod+m` incorrectly opened Publish from a zoomed-block route because native used the last loaded page rather than master's strict current-page route; the route gate is fixed in this keyboard-follow-up module while exact-page publishing still opens. Master's special `misc/copy` registration remains a product-behavior uncertainty for non-editing DOM text selection: block-selection copy matches, but native does not yet have a confirmed browser-equivalent read-only text-selection case to compare. Runtime evidence: `/tmp/keyboard-runtime-parity/` and `/tmp/keyboard-publish-parity-validation/`.
- Help surface follow-up: Handbook footer cards now use master's link-card visual contract, Handbook search Escape is staged (clear query first, close second), and the shortcut-help example link label follows the active locale. The Handbook shortcut count is not a confirmed defect: hosted Web counts only commands active in that browser runtime, while Linux native includes applicable desktop commands and intentionally omits the removed Graph View command. Shortcut help also shows the effective native search binding rather than master's hardcoded `mod+k`; copying master's stale display after custom rebinding would regress native behavior, so changing it needs a product decision. The block math preview uses a native inline host instead of master's block wrapper, but runtime geometry matched and no user-visible mismatch is confirmed. Runtime evidence: `/tmp/keyboard-runtime-parity/`.
- Property configuration parity is fixed in [#15161](https://github.com/logseq/logseq/pull/15161) and [#15164](https://github.com/logseq/logseq/pull/15164): built-in property menu gating matches master, scoped and hidden property choices render correctly, same-popup choice edits refresh live, and real press-and-drag choice reordering persists. Runtime evidence is linked from the PRs.
- Page and graph EDN pretty-printing are fixed in [#14881](https://github.com/logseq/logseq/pull/14881) and [#14886](https://github.com/logseq/logseq/pull/14886). Graph Markdown export pipeline parity is implemented in [#14889](https://github.com/logseq/logseq/pull/14889), with the tested journal payload byte-identical to hosted Web. A controlled byte matrix covering nested blocks, page references, tags, emphasis, links, remote-image Markdown, footnotes, rich pages, empty pages, and the newline-after-block option found Text/OPML/HTML byte parity; the empty HTML self-closing mismatch was fixed in [#15025](https://github.com/logseq/logseq/pull/15025). The matrix was later expanded through the structured-export modules [#15153](https://github.com/logseq/logseq/pull/15153), [#15156](https://github.com/logseq/logseq/pull/15156), [#15157](https://github.com/logseq/logseq/pull/15157), and [#15158](https://github.com/logseq/logseq/pull/15158), plus rich HTML clipboard export in [#15162](https://github.com/logseq/logseq/pull/15162). EDN structures matched after fixture-dependent normalization, while exact EDN map-key ordering remains a separate product decision if byte equality beyond pretty formatting is required. Exhaustive byte-for-byte coverage across every page type and formatting construct remains open-ended rather than a confirmed defect. Runtime evidence: `/tmp/logseq-markdown-export-verify/evidence/zip-analysis.txt` and `/tmp/export-byte-parity-audit/report.md`.
- Export removal/level handling is fixed in [#15134](https://github.com/logseq/logseq/pull/15134) and [#15135](https://github.com/logseq/logseq/pull/15135), structured continuation paragraphs and footnotes in [#15136](https://github.com/logseq/logseq/pull/15136), markdown property-drawer text output in [#15137](https://github.com/logseq/logseq/pull/15137), descendant `include-properties?` propagation in [#15138](https://github.com/logseq/logseq/pull/15138), and the native/npm mldoc property-line parser mismatch in [#15139](https://github.com/logseq/logseq/pull/15139). The earlier EDN `:build/tags` mismatch is classified as fixture construction rather than an export defect: worker-side paste extraction intentionally strips pasted `block/tags` like cljs, while the hosted-master comparison subsequently saved the root block again through `update_block`, which materialized the hashtag as a class tag. The same-edit-path comparison is resolved in [#15147](https://github.com/logseq/logseq/pull/15147): paste-only now demotes pasted hashtags to ordinary page references like hosted master, while an explicit same-input update still materializes the tag reference and class in both clients.
- Org example blocks remain a structured-export product decision. Hosted master recognizes `#+BEGIN_EXAMPLE` in OPML, but its HTML path emits malformed hiccup-derived markup (the first example line can become an XML tag and invalid lines can collapse the pretty-printed document). Native currently preserves the org markers as text. Do not replicate master's malformed HTML byte-for-byte or redesign it locally without a product decision; any correct fix likely belongs in shared upstream export behavior first.
- Target and radio-target angle-bracket forms (`<<target>>`/`<<<target>>>`) now have matching visible text in native and hosted-master OPML/HTML, but hosted master emits those raw angle brackets into HTML and the result collapses to malformed one-line output. Native emits well-formed pretty-printed HTML instead. Do not replicate the malformed serialization without a product decision; any correct escaping or target rendering change belongs in shared upstream export behavior. Runtime evidence: `/tmp/hosted-ui-export-atomedge/html.html` and `/tmp/native-ui-export-atomedge-fix/html.html`.
- Local pasted image assets lost their asset reference in native formatted Text/HTML export because the OCaml worker omitted master's image-asset title serialization; that independent defect is addressed in [#15104](https://github.com/logseq/logseq/pull/15104). Follow-up real-client validation after the worker fix showed OPML using the same `![caption](../assets/<uuid>.png)` shape as hosted master, while EDN on both clients represents the pasted image as an Asset-tagged entity rather than a rewritten Markdown link. The fresh paste/import control later confirmed the missing image `width`/`height` metadata as a native measurement defect rather than an export mismatch: Linux native rendered pasted images without writing dimensions while hosted master persisted them. Native measurement and persistence are fixed in [#15119](https://github.com/logseq/logseq/pull/15119); real Linux client validation persisted 37x23, 41x29, and 31x17 image dimensions after paste/render. Runtime evidence: `/tmp/asset-measure-validation/` and `/tmp/asset-measure-simple-validation/`. Hidden page-property visibility has since been controlled with a Task-status page and is parity: both hosted master and Linux native show `Status` plus `Show hidden properties` by default, reveal the hidden empty Priority/Deadline/Scheduled rows through the disclosure, and honor `p a` global visibility. Their row order follows the graph's stored property `block/order` (hosted master had Priority `b07`, Deadline `b0C`, Scheduled `b0E`; the copied native fixture had Deadline later at `b0WV`), so differing legacy order data is not a display mismatch. Runtime evidence: `/tmp/parity-export-page-tag-followup/report.md` and `/tmp/page-hidden-properties-parity/report.md`.
- Right-clicking an All Pages or advanced-query result row opened a block-oriented application menu on Linux native, while hosted Web exposed the browser link context menu. The rows intentionally carry `.ls-block`/block metadata for drag, selection, and picker behavior, so it is unclear whether native should suppress the block menu there or whether Web is missing the intended menu; do not change this without a product decision. Runtime evidence: `/tmp/logseq-surfaces-audit/evidence/native-all-pages-row-context.png` and `/tmp/logseq-surfaces-audit/evidence/web-all-pages-row-context.png`.
- Linux native graph export and graph-picker surfaces intentionally expose platform-specific affordances that hosted Web does not: the export dialog includes public-page/backup wording shaped by native capabilities, and local graph rows expose native file-management actions such as opening or deleting the local graph. These are plausible platform differences rather than confirmed defects, but the exact product boundary is undecided; do not remove or emulate them without a product decision.
- The native page-header `···` menu exposes desktop/publishing entries such as `Copy page URL` and `Make it public for publishing` that are absent from hosted Web. This is intentional platform gating rather than a defect: master shows copy-url for Electron/mobile and public/private for Electron, while native uses the equivalent desktop gate. Real Linux validation confirmed the native public/private property writes and labels match master desktop semantics. `Copy page URL` writes the canonical `/page/<uuid>?graph-id=<id>` shape, but in the Linux dev host it points at `localhost:3001`, which this native host does not serve; production-release usability remains untested. Do not remove these entries as a Web/native mismatch. Runtime evidence: `/tmp/boundary-parity-audit-evidence/native-page-menu.png`, `/tmp/boundary-parity-audit-evidence/web-page-menu.png`, and `/tmp/page-menu-url-parity/`.
- The focused signed-out Linux audit showed `Contents` and `Help` in the native right sidebar, while hosted Web also showed `Page graph`. This may be an intentional native capability omission rather than a defect. Runtime evidence: `/tmp/logseq-surfaces-audit/evidence/native-right-sidebar.png` and `/tmp/logseq-surfaces-audit/evidence/web-right-sidebar.png`.
- Plugin marketplace installation/actions.
- RTC login and production deployment behavior remain environment-limited; local graph-management transport and collaborator UX validation are recorded above.
- macOS native menu command coverage has been audited in a real isolated host: application hide/about/quit/settings, edit undo/redo/cut/copy/paste/select-all, left/right-sidebar toggles, wide-mode toggle, window new/close/minimize/restore/zoom/always-on-top, Help keyboard shortcuts, and Help documentation passed with zero errors. Settings and keyboard-shortcut menu commands open the expected surfaces exactly once. `Reload Page` now performs the native analogue of Electron's full renderer reload by replacing the window host process with the current hash, navigation history, and window geometry; real macOS validation verified a fresh process, restored route/content, back/forward history, exact geometry, and no duplicate window. Fullscreen state is also preserved across reload, and exiting fullscreen after the replacement restores the pre-fullscreen windowed geometry. Application content zoom is available through View → Zoom In/Zoom Out/Reset Zoom; real macOS validation passed exact zoom factors, hit/caret alignment, overlay alignment, and reset. Linux X11 validation passed content zoom, caret alignment, and reset. Windows package validation passed scan-code zoom/reset while WebView2 retained keyboard focus, independent overlay resize/seek at 100% and 110%, and clipboard delivery inside a focused WebView2 textarea; the Windows implementation uses the merged WebView2 accelerator callback from [lui#502](https://github.com/logseq/lui/pull/502) and [logseq#14513](https://github.com/logseq/logseq/pull/14513). Physical-trackpad scrolling and hardware-specific Wayland zoom behavior remain environment-limited.
- Directory import edge cases have been audited in a real isolated macOS host: missing config, mixed valid/ignored content, name collisions, and a 46-file tree behaved correctly. Malformed `logseq/config.edn` recovery rejects invalid EDN before graph creation with the specific invalid-EDN toast, leaves no partial graph files, and failure cleanup unlinks a partially created graph before restoring the previous graph. A 430-file synthetic tree completed through the real macOS picker in 8.666 seconds with zero validation errors; nested content and search worked, all six assets copied, copied PNG bytes matched exactly, and ignored files stayed absent. Directory imports now expose a cancellation control while the background import worker is active; cancellation is forwarded to the importing worker, stops at cooperative file boundaries, removes the partially created graph, and real macOS validation confirmed worker/search cleanup plus successful same-name reimport.
- Windows Logseq `9792eb7c31` with LUI `893c6acdc7` passed basic directory selection and import. Windows Logseq `5b50784e51` opened and canceled both Select Folder and SQLite Open, returning to the importer. Linux X11 file and folder dialog launch and cancel passed earlier in [#14242](https://github.com/logseq/logseq/pull/14242). These builds predate [#14268](https://github.com/logseq/logseq/pull/14268).
- After [#14268](https://github.com/logseq/logseq/pull/14268), Windows Logseq `0969ab9b00` (same source tree as `9a20951c0f`) with LUI `c911ab98` passed three isolated native picker cases. Cancel kept the starting graph active and alone in the graph list. Malformed `logseq/config.edn` containing `{:broken [` was reported as invalid EDN without adding a visible graph. Import under the existing graph name was rejected, and the original journal sentinel remained visible. These checks covered the graph list and the active journal.
- Linux SDL3/X11 Logseq `2be1d8c5fc` with LUI `be3565f4f` also kept the starting graph active and its graph list unchanged after cancel, invalid EDN, and rejection of an existing graph name. Reopening the existing graph showed its original sentinel. Read-only SQLite after shutdown confirmed the sentinel was preserved and the attempted import contents were absent from both graphs. These post-merge cases covered cancellation and rejection. A successful post-merge import was outside the Linux and Windows runs.
- A macOS SDL/Metal comparison on `00b0488eda` sent 75 separate keypresses while idle and 75 while a 4,001-page import request was outstanding. Both complete strings persisted only in the original graph. Idle SDL-event-to-host-frame median and p95 were 9.49 ms and 11.45 ms. The import-outstanding values were 14.94 ms and 18.58 ms. The sample covers one burst per condition and ends at host-frame completion.
- Native directory import keeps the original graph active while the destination daemon stages the import and publishes the saved graph before navigation. Merged in [#14268](https://github.com/logseq/logseq/pull/14268). The destination reservation and graph-list filtering are local to each host process. A macOS native transport probe with real workers confirmed that two processes sharing isolated storage can persist concurrent 650-page imports into different destinations, and each can list the other process's staged graph. In a synchronized attempt with the same unused name, both passed preflight and attempted daemon startup. One staged the graph and the other hit the worker ownership lock. This probe did not drive two GUI folder pickers.
- Table property submenu hover behavior is fixed in this branch: submenu opening uses a 100ms dwell so fast diagonal travel does not activate crossed sibling rows, moving away arms a 120ms grace close, and entering the submenu or a nested choice popup cancels it. Real macOS before/after validation reproduced overlapping stuck submenus before the fix and verified close-away, submenu entry, lower-item diagonal travel, nested checkbox-mapping choices, and selection afterward. Keyboard submenu navigation is fixed in this branch: ArrowRight opens the anchored submenu, ArrowLeft closes it and restores the parent row highlight, Enter selection persists, layered Escape behavior is preserved, and ordinary editor horizontal arrows still move the caret. Real macOS SDL/Metal validation passed this matrix, including ArrowDown inside the submenu before ArrowLeft. Core sorting, filtering, clearing, grouping, and ungrouping passed real macOS SDL/Metal validation on a deterministic multi-row fixture.
- Post-merge review triage on #14845: the embedded-query `:current-page` regression was real, but it was already fixed by merged [#14858](https://github.com/logseq/logseq/pull/14858). Master binds embedded queries to the host page while direct/sidebar queries keep their owner page; current `views_query.ml` uses `query_host_page_title` for embeds.
- Markdown graph export with `:export/bullet-indentation :eight-spaces` is shared master behavior rather than a native regression for the implicated nested-bullet bytes. Master's cljs exporter maps the setting to eight spaces and repeats that exact unit once per level; the OCaml worker exporter uses the same mapping and repetition after [#14849](https://github.com/logseq/logseq/pull/14849). If a Markdown consumer reads deeply space-indented bullets as text/code, master produces the same indentation bytes. A full byte-for-byte export matrix remains untested.
- Cloud graph download schema-version rejection after a major migration is a shared sync-index limitation rather than a native regression. Master and the OCaml worker both validate the major version from the graph-list/index metadata before requesting the snapshot; if the sync index still carries the creation-time version after a migrated snapshot changes major versions, either client can reject the download. Updating that index after migration is a sync-server ownership issue, as noted in [#14856](https://github.com/logseq/logseq/pull/14856).

- macOS interactive validation on `0a4cd91111` (isolated Demo graph, real SDL input): block editing/Enter split, slash menu, full block context menu, open-in-sidebar with block toolbar, dark theme toggle (`t t`), Pages table with backlink counts, Flashcards modal, tag-chip navigation to the tag page, graph menu and All graphs view, Cmd+K search with Enter selecting the matching block, quick typing into the search palette without character loss, async result filtering settling correctly, and the create-page flow (creates, opens, updates Recent) all behave per master. All five Settings tabs render fully; the Flashcards feature toggle interactively adds/removes the sidebar entry. Right-clicking a page reference correctly opens only the context menu without navigating; earlier reproductions were artifacts of the GPU-less iosurface fallback resizing corruption on the validation VM, not an input-path defect (verified: no `click` DOM event follows `button=2` sequences on macOS or Linux). Keystrokes injected immediately after click-to-edit land correctly through both the scripted input channel and real SDL input; there is no edit-activation input race.
- Resolved master comparison: pasting while a block selection is active (not editing) is a no-op in both master and native. Master has no global paste listener and no non-editing paste shortcut — all paste handling (`paste-copied-blocks-or-text`, `paste-text-parseable`) is driven by textarea paste events, which only fire while editing; master's text paste path additionally requires `(state/get-edit-block)`. Native's no-op matches master exactly.
- Resolved master comparison: clicking the empty area of an empty block row enters editing on native, validated interactively on macOS.
- RTC remote property rerendering is verified working end-to-end: the ocaml-e2e `rtc-property-update-rerenders-mounted-block` failure was diagnosed with instrumented chain logging (`run_sync_subs` → `refresh_affected` → area hit → `block_fetch` returning rows=1 on the remote client) plus a DOM capture showing the property row present and visible on the remote observer. The only product divergence found was a DOM-contract gap: master nests panel values in `.property-value.property-value-panel-inner` (property.cljs) while LUI rendered the value directly in the container — fixed in [#14910](https://github.com/logseq/logseq/pull/14910). The remaining test failure was a legacy `.property-value`/`:text()` selector compatibility issue in the test itself, not a rerender defect. Separately, the macOS e2e CI lane exposed a real host crash: SDL window teardown and frame flushing are not strictly ordered, so a late drag-region update hit `Invalid_argument("Native drag regions require a live window")` and killed the host mid-test; the C stub now treats dead windows as a no-op in [#14911](https://github.com/logseq/logseq/pull/14911).
- Resolved master comparisons: block tag chips are correctly right-aligned at the row end — master's `.block-content-inner` uses `flex-row justify-between`, which pushes `.ls-block-right` to the row end on desktop; the `-ml-1` rule is mobile-only (`@media (max-width: 640px)`). macOS wide-mode validation confirmed chips moving from x≈562 to x≈942 when the content column widened, matching master's layout contract. The paste-echo duplication reported by the unified-e2e harness does not reproduce in real user-level flows on either Linux or macOS native (typing "Hello" then pasting two plain-text lines yields exactly one copy, correct multi-line paste semantics); it is an ocaml-e2e harness textarea-remount race, not an application defect.
- Additional macOS interactive validation: deleting a selected block with Backspace opens the preceding block in edit mode per master; undo (Cmd+Z) restores the deleted block with caret placement; select-all (Cmd+Shift+A) highlights all blocks; copy places both Markdown and HTML flavors on the clipboard; structured paste preserves tags and properties exactly; accent color selection in Settings applies theme-wide reactively; wide mode visually widens the content column.
- Further macOS interactive validation on `78ac229054`: the toolbar `···` page menu renders fully (Delete/Export/Publish page, Settings, Plugins, Appearance, Recycle, Export graph, Import, Login) and Export page shows the complete dialog (Text/OPML/HTML/EDN tabs, live preview, indentation style, all filter checkboxes) with Copy-to-clipboard producing correctly nested Markdown bytes. The task system is fully interactive: `/todo` slash conversion applies the checkbox and `#Task` tag with exact trigger-text consumption, clicking the checkbox opens the six-state status picker (Backlog/Todo/Doing/In Review/Done/Canceled/Clear), and status transitions render correctly (green Done checkmark). Tab indents a block under its predecessor, clicking a bullet zooms into the block with breadcrumb navigation back, `Cmd+,` opens Settings per the macOS menu convention (same shadowing as master desktop), the Help `?` menu and Keyboard-shortcuts sidebar panel render fully with live KaTeX/markup examples, and a full process restart preserves all blocks, task states, tags, properties, and the Recent list exactly.

- Resolved defect: pasted small images rendered stretched to the full content-column width in the native host (a 200x100 image laid out at 1070x535). Root cause: native asset blocks render through the separate minimal implementation in `deps/ui/native/asset_dom.ml` (`block_view_content`), not the shared `src/assets/asset_dom.ml` — the native build substitutes platform modules, and that renderer forced `container_relative_frame:horizontal` (width 100% of container) on both the trigger row and the image, ignoring resize metadata and natural size. Fixed by measuring at intrinsic size capped at 250px unless resize metadata exists; validated on macOS (200x100 natural size after the fix). The missing `.ls-resize-image` overlay in the retained tree is expected — the native renderer never creates it. Resize handles and hover affordances are not implemented in the native renderer at all (the minimal implementation has no overlay/handle structure); recorded as a gap, not a regression. Master comparison for hover feedback: `.ls-resize-image` in master (`block.css`) shows no rounded highlight, border, or shadow on the image itself — the only hover effect is the left/right resize handles fading from opacity 0 to 100, so with handles deferred the native lack of hover feedback matches master exactly.

- Resolved advanced-query parity: on Linux native, sort/filter popovers of an embedded advanced query could open clipped at the viewport top-left when their anchor was inside virtualized journal rows. The retained tree showed the target button with valid geometry while the popup subtree had no laid-out rect. Root cause: LUI native anchor resolution searched only the persistent layout mirror, while virtual-list row descendants lived in the row side forest. Fixed upstream by [lui#528](https://github.com/logseq/lui/pull/528), [lui#529](https://github.com/logseq/lui/pull/529), and [lui#530](https://github.com/logseq/lui/pull/530), then pinned by [#15079](https://github.com/logseq/logseq/pull/15079). Real Linux native validation against hosted master passed for embedded-query sort/filter popover placement.

- Known remaining export-fidelity gap: nested Markdown quote blocks are still flattened too aggressively in OPML (the nested `>` marker can leak as text) and are not rendered as nested `<blockquote>` structures in HTML. Hosted master preserves the nesting structure, although its continuation placement is itself nonstandard. This is deferred because correct bug-compatible nesting requires a recursive quote parser and the case is rare; ordinary single-level quote export now matches hosted master exactly.

- Known remaining export-fidelity gap: an ATX heading embedded in multi-line block content is now outside a preceding quote and renders its title text, but it is still not promoted into the nested outline/list structure produced by hosted master's mldoc AST walker. Exact emulation requires reconstructing mldoc heading hierarchy rather than line segmentation and is deferred as a rare edge case.

- Page-properties/tag UI follow-up on Linux native: Add-property search and selection, custom URL auto-edit, the Tags class picker, new-tag creation and the right-aligned page tag chip, and the property-key configuration menu were compared against hosted master without additional confirmed defects. One scalar layout defect was confirmed: text/url values were measured at their natural shrink-to-fit width inside a full-width value control, so native device-pixel snapping could reshape even `https://example.com` into two lines despite a wide value cell. The fix gives scalar cell content a full-width flex column, matching master's `w-full min-w-0` layout chain; long values still wrap inside the cell. Real Linux client evidence: `/tmp/ux-review-20261215/evidence/pageprops-before-after-comparison.png`, `/tmp/ux-review-20261215/evidence/pageprops-before-native-client.mp4`, and `/tmp/ux-review-20261215/evidence/pageprops-after-native-client.mp4`. The exact post-selection editing affordance for built-in string properties remains uncertain rather than a confirmed defect because hosted master's own custom-string selection flow also uses an intermediate card-like state.

- Scalar property URL activation defect on Linux native: hosted master opens external links inside scalar URL values because its click-to-edit hit test excludes anchors, while native unconditionally activated the property editor. The fix applies the shared click-to-edit exclusion contract to the scalar property cell and suppresses edit activation only when the real pointer target is inside an anchor or another interactive control; plain text and whitespace still enter the editor. Real Linux client evidence: `/tmp/ux-review-20261215/evidence/pageprops-linkact-before.mp4`, `/tmp/ux-review-20261215/evidence/pageprops-linkact-after.mp4`, `/tmp/ux-review-20261215/evidence/pageprops-linkact-before-result.json`, and `/tmp/ux-review-20261215/evidence/pageprops-linkact-after-result.json`.

## Evidence inventory

Runtime evidence is under `/tmp` because these are test artifacts rather than repository files:

- `/tmp/logseq-native-web-parity` — original paired audit report, screenshots, recording, and logs.
- `/tmp/logseq-native-fix-verify` — empty-block/caret/Plugins/Export dialog verification.
- `/tmp/logseq-native-fix-verify-overlay` — quick-add autocomplete and slash-menu layering verification.
- `/tmp/logseq-native-fix-verify-small` — context menu, disclosure, window-title verification.
- `/tmp/logseq-native-untested-smoke` — broad editing/menu/table smoke report and screenshots.
- `/tmp/logseq-native-fileops-verify2` — file picker/download verification, recording, screenshots, and exported EDN artifact.
- `/tmp/logseq-native-remaining-smoke` — partial asset/query smoke report, follow-up media/CSS/macro/sidebar report, annotated recording, screenshots, crash logs, and evidence archives.
- `/tmp/logseq-native-multiwindow` — process-isolated multi-window verification reports, recordings, screenshots, process evidence, and host logs.
- `/tmp/native-content-zoom-validation/evidence` — unlanded content-zoom experiment validation, including objective metrics, screenshots, process evidence, and the uncommitted diff snapshot.
- `/tmp/native-parity-continuation/evidence` — debug-transit export artifact and analysis plus direct native/web Flashcards comparison evidence.
- `/tmp/native-lightbox-pinch-validation2/evidence` and `/tmp/native-lightbox-pinch-sdl-validation/evidence` — lightbox pinch validation, including objective scale measurements, panning screenshots, SDL watcher boundary evidence, process provenance, and the uncommitted diff snapshots.
- `/tmp/native-lightbox-pinch-head-validation/evidence` — final lightbox pinch validation covering exact small-image 1.2x/2x scaling, zero-scale pinch-end reset, large-image 1.8x regression, panning, navigation reset, close paths, process provenance, and error scans.

- Native query-builder tooltips previously persisted as empty inverse rectangles because anchored tooltips had no host-managed visibility lifecycle and native tooltip chrome did not paint its own text. Fixed in [lui#422](https://github.com/logseq/lui/pull/422): anchored tooltips hide at rest, open on hover/focus delay, close after pointer leave/press/Escape, and paint readable text.
