# Reference Plugin Port Gap Analysis

## Problem

The ADR commits to porting the top DB plugins to the portable runtime, but
"port" here means reimplementation against the portable SDK — none of the
top plugins can run as-is, because every one of them drives DOM iframes.
Without a per-plugin gap analysis the porting work has no sequencing: each
plugin needs host capabilities that may not exist yet, and the order in
which those capabilities are built determines how many plugins unblock.

## Proposal

Record what each reference plugin actually uses, grouped into host
capabilities, and port in an order that front-loads the capabilities
shared by the most plugins. This document is the living queue; update it
as capabilities land and as per-plugin analysis completes.

### journals-calendar (269k downloads, #1) — analysis complete

Source: xyhp915/logseq-journals-calendar @ master (Vue + v-calendar).

API surface used:

| capability | status in portable runtime |
| --- | --- |
| `DB.datascriptQuery` (journal-day range) | available |
| `Editor.getPage` / `createPage` / `getCurrentPage` | available, but `createPage` rejects `journal: true` — journal creation semantics missing |
| settings schema + `settings:changed` (10 keys incl. hotkeys, colors) | missing — the single most-used plugin API (99-102 of 149 DB plugins) |
| toolbar `registerUIItem` with icon | missing — chrome contribution point |
| `registerCommandShortcut` (3 hotkeys) | missing — keybinding contribution |
| `App.getUserConfigs` (date format, language, theme mode) | missing — host preference projection |
| `App.getCurrentGraph` / graph type detection | missing — graph info projection |
| `App.pushState` page navigation | missing — navigation intent |
| `Editor.openInRightSidebar` | missing — navigation intent |
| theme mode / graph change / today-journal events | missing — app event subscriptions |
| month calendar grid with per-day dots, today highlight, week numbers | missing — vocabulary widget (see below) |

Key design finding: the calendar grid is not a custom visualization — it
is a generic month-view date picker with markers. The right port is a
semantic `calendar` vocabulary widget owned by the host (attributes:
marked dates, today highlight, first-day-of-week, week numbers; events:
`onSelect`, `onMoveMonth`), not a canvas surface. The canvas surface
remains necessary for mark-map style mind maps but not for this plugin.

### Capability build order (by share across the 149 scanned DB plugins)

1. **settings** — schema declaration, typed storage, change events,
   host-rendered settings UI (99-102 plugins; blocks every real port)
2. **navigation intents** — `pushState`, open-in-right-sidebar,
   journal creation semantics (needed by journals-calendar, tags,
   agenda, almost every graph plugin)
3. **host preference + graph info projections** — user configs, theme
   mode, graph type (nearly universal)
4. **chrome contributions** — toolbar items, command shortcuts,
   command palette (62-64 plugins)
5. **app event subscriptions** — graph change, theme change, route
   change (the reactive lifeline of every dashboard-style plugin)
6. **vocabulary widgets** — calendar first (journals-calendar), then
   list/table selection models, then the canvas drawing surface
   (mark-map, heatmaps)

### Top-10 port queue (DB plugins by downloads)

1. logseq-journals-calendar (269582) — analysis above
2. logseq-tabs (211249) — host-chrome modification, out of portable
   scope by design; candidate for a dedicated host tab-extension point
   or explicit non-support
3. logseq-mark-map (126558) — needs canvas surface
4. logseq-tags (124850)
5. logseq-pdf-export-plugin (106695) — needs document export surface;
   possibly a host feature rather than a plugin
6. logseq-plugin-gpt3-openai (84893) — needs network access capability
   (fetch through host with per-plugin consent)
7. logseq-link-preview (60107) — needs network + hover overlay surface
8. logseq-kanban-plugin (59129) — needs list/board vocabulary widgets
   with drag-drop semantics

(themes port separately: night-owl is now the first data-only semantic-token
port; transparent and iawriter remain later acceptance themes)

## Alternatives considered

### Canvas-first instead of semantic widgets

Giving plugins a drawing surface first would unblock more plugins per
host feature, at the cost of every plugin reimplementing focus,
accessibility, localization, and platform look — the exact failure mode
(the SDK producing ugly, buggy UI by default) this system is supposed to
eliminate. Semantic widgets first; canvas only for genuinely custom
visualizations.

## Acceptance criteria

- Every ported reference plugin lists the capabilities it consumed here,
  and every capability built is justified by at least one queued plugin.

## Risks

- The download ranking is a snapshot; re-scan if the queue is revisited
  after a long pause.

## Implementation status (2026-12-03, updated in flight)

Capability build order vs. what landed:

1. Settings — DONE (schema declare, typed validation, defaults, writes).
2. Navigation intents — DONE at protocol level (`navigate`/`openInSidebar`
   with page/block/journal targets); app-shell router wiring pending.
3. Host preference + graph info projection — DONE at protocol level
   (`getHostInfo`); shell wiring pending.
4. Chrome contributions — toolbar items + keyboard shortcuts
   (`registerToolbarItem`/`registerShortcut`, activation-time, semantic
   icon names, modifiers+key binding grammar).
5. App event subscriptions — not started.
6. Vocabulary widgets — the calendar question resolved differently than
   the original analysis predicted: a generic `grid` container composes
   the month view from existing vocabulary, so no bespoke calendar
   widget was needed. journals-calendar is ported against grid +
   datascriptQuery + navigation intents in logseq/plugin-demos.


## journals-calendar parity inventory (from the original source, 2026-12-03)

The original plugin is a floating-popup v-calendar driven by ten
settings. Feature-by-feature parity requirements for the portable port:

| original feature | portable status | gap |
| --- | --- | --- |
| month grid with weekday headers | done (grid vocabulary) | — |
| dots on days with journal pages | partial (text marker `•`) | needs cell-level emphasis, not text hacks |
| today highlight ring | missing | vocabulary needs a highlighted/accent cell variant |
| month navigation re-querying the visible range | done | — |
| click day -> open journal, creating missing pages | done (title-route navigation) | — |
| firstDayOfWeek setting (1-7) | missing | settings schema supports it; port must implement |
| showWeekNumbers / ISO week numbers | missing | grid column of week numbers |
| prev/next day journal hotkeys | missing | chrome shortcut contributions wired in shell |
| toolbar today button | missing | chrome toolbar contributions wired in shell |
| theme-aware colors (dark/light) | missing | host info needs theme mode; vocabulary needs themed emphasis |
| custom container background colors | out of scope | per-plugin custom colors conflict with semantic-token theming; deliberately dropped |
| keepOpenOnSelect / popup close semantics | out of scope | panel surfaces do not auto-close; popup surfaces are a separate surface kind if ever needed |
| locale-aware first day / language | partial | host info projection needs preferredLanguage/dateFormat from graph config |

Host-side additions needed for full parity, in order:
1. theme mode + user config projection in `host_info` (dateFormat,
   preferredLanguage, dark/light) — the graph config Wire is already in
   the model;
2. chrome contribution consumers in the native shell (toolbar item in
   the top bar, shortcut registration in the keymap) — protocol and
   broker are done, `chrome_wired` is still false;
3. plugin event subscriptions (settings:changed, journal created,
   theme changed) — not yet in the protocol at all;
4. vocabulary: emphasized/accent cell variant for today highlight.


## Chrome wiring implementation plan (2026-12-03, pre-implementation)

Protocol, broker storage and SDK registration for toolbar/shortcut
contributions are done; `Plugin_broker.chrome_wired` stays false until
the native shell consumes them. Wiring steps:

1. Broker enumeration: add a session-list accessor (or fold into
   `surface_change_hook` consumers) so the shell can collect
   `chrome : t -> session -> chrome_descriptor list` across all live
   sessions, re-collecting whenever the hook fires.
2. Toolbar: render one icon button per toolbar contribution in the app
   top bar (icon names validated lowercase-alnum-dash map onto the
   existing `Icons` vocabulary; unknown icons fall back to a labeled
   button). Press resolves `chrome_callback` and fires it through the
   owning runner's event invocation — same path as editor commands.
3. Shortcuts: register `binding` strings in the native keymap at
   contribution time, scoped to the plugin; firing resolves the same
   callback. Conflicts with existing keys lose (host wins) and the
   registration is rejected at activation — the broker already rejects
   duplicate keys within a session; cross-session/host collision
   handling goes in the shell layer.
4. Only then `chrome_wired := true`, so activations that register
   chrome stop failing with Unsupported.
5. Probe coverage: ui_probe already asserts registration plumbing with
   the flag forced on; the shell path is verified on-device with the
   journals-calendar today button + prev/next day hotkeys.


### chrome wiring progress checkpoint (2026-12-03)

Done: broker storage/callback resolution, `Plugin_runner.invoke_chrome`,
host-layer enumeration (`portable_chrome_items`) + `invoke_chrome_toolbar`,
toolbar buttons rendering in `plugins_toolbar` (left sidebar chrome).

Remaining before `chrome_wired := true`:
1. shortcut-kind registration in the native keymap (mod+shift+x style
   bindings dispatching `invoke_chrome`); host keymap conflicts lose.
2. flip `Plugin_broker.chrome_wired := true` in native_embed init.
3. probe assertion update if needed + device verification with the
   journals-calendar today button and prev/next-day hotkeys.


### shortcut wiring investigation leads (2026-12-03)

Keymap anatomy for the plugin shortcut work:
`deps/ui/src/settings/keymap_data.ml` holds the catalog (items_json has
a literal empty `["c","Plugins"]` category — the intended slot) and
`defaults_json` mapping command-id -> bindings. Chord dispatch lives in
`editor_keys.ml` around the "cljs shortcut dispatch for chords already
bound in commands_data" comment (line ~414), using
`Shortcut_key.of_event`/`normalize` (src/shared/shortcut_key.ml).
Plugin wiring shape: collect `Chrome_shortcut` contributions from
`Plugin_host.portable_chrome_items`, and in the global chord dispatch
(after built-in lookup misses) match the normalized chord against
contribution bindings, firing `invoke_chrome`. Host bindings win on
conflict — the lookup order provides that naturally.
