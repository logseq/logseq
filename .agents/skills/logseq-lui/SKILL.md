---
name: logseq-lui
description: "LUI view-layer rules for deps/ui (OCaml + lui_ppx). Use whenever writing or editing deps/ui view code: component kinds, reactive/signal usage, dyn ban, if_/keyed, style_class policy, platform extension rules."
---

# deps/ui LUI View Rules

All view code in `deps/ui/src/**` and `deps/ui/native/**` is built from
`Lui_elements` kinds + typed props. `lui_ppx` is enabled.

## Hard rules

1. **Never call `dyn` directly** — not `Lui_elements.dyn`, not
   `Logseq_dom.dyn`. `dyn` is a ppx expansion target (implementation
   detail). Writing `dyn` in view code is a bug; use `reactive` in
   children position instead.
2. **No DOM escape hatches** — no `~attrs` JSON, no `~html`, no DOM event
   name strings, no `dom ~tag` calls. Everything is a kind + typed props.
3. **Typed props are the only layout channel** — gap/padding/width/height/
   flex/alignment go through typed props, never through class names.
   Layout that "needs" `display:flex`/`flex:1`/`min-height` in
   `resources/css` is a bug: `~grow` only works inside `column`/`row`
   parents (a `box` kind is `display:block` on web and a plain
   container elsewhere — `~grow` children inside it are silently
   ignored). Fix the kind (`box` → `column`/`row`) and use `~grow` /
   alignment props; the same layout then works identically on every
   platform. Similarly, a `scroll` kind lays all its children in one
   grid cell — wrap multiple children in a single `column`, never in
   absolute-positioning CSS.
4. **`~style_class` carries only app-semantic classes** (e.g.
   `ui__toast`, `cp__*`) that real stylesheets target. Utility classes
   (`flex`, `gap-2`, `p-3`, `w-full`, `text-sm`, ...) are deleted, not
   preserved.
5. **The extension channel is only for genuinely platform-specific
   widgets** (editor surface, split/dock, pdf/media).
   Generic UI must not use extensions.
6. **Theme colors & WCAG contrast (single owner: `Ui_theme`)**:
   - **Forbidden**: Do not hardcode raw hex/rgb colors, Radix background steps
     (`--lx-gray-01`..`--lx-gray-09`), or low-opacity foreground hacks
     (e.g. `hsl(var(--popover-foreground) / 0.2)`) as text `~foreground` or
     active tab chrome in view components. Do not render destructive actions
     (delete, remove, revoke, reset) with plain neutral text or unstyled menu
     items. Do not bake light/dark hex colors into cached resource URLs (such
     as `logseq-math:`) or sample `dark_theme ()` once at mount time without
     subscribing to theme updates. Do not call WCAG contrast calculations
     inside per-widget render or paint paths.
   - **Required**: Consume semantic tokens from `Ui_theme.Semantic`
     (`text_primary`, `text_secondary`, `text_muted`, `text_strong`,
     `surface_*`, `border_default`, `accent`, `danger`, `danger_bg`,
     `danger_bg_hover`, `danger_text`, `danger_foreground`, `active_tab_bg`,
     `active_tab_border`, `tab_hover_bg`, `success`, `warning`). Mark all
     destructive buttons and menu items with `~variant:`destructive` (or
     `~destructive:true` on `Menu_item.el`). Any new theme color role or WCAG
     threshold belongs in `Ui_theme` (`Ui_theme.Contrast` +
     `Ui_theme.calibrate_colors`) so calibration runs once at startup / theme
     switch and is verified by `ui_theme_scenarios.ml` for both light and dark
     modes.

## Reactive API (the only reactive vocabulary)

`reactive` is the single reactive form. Three positions:

```ocaml
(* 1. prop position: ~p:(reactive f s) — value changes, node stays put *)
button ~icon:(reactive (fun v -> if v then `eye_off else `eye) visible) []

(* 2. children position: model -> subtree, replaces dyn *)
column [ reactive (fun m -> pane_of m.tab) model_s ]

(* 3. children position with custom comparator — ~equal leads, like
   `dyn ~equal f s`. Omit ~equal when (=) suffices (the default). *)
reactive ~equal:(fun a b -> a.id = b.id) (fun m -> view_of m) model_s

(* signal of elements, and multi-signal tuple are also supported: *)
reactive elements_s
reactive (fun (a, b) -> combined a b) s1 s2
```

- `~p:(reactive f s)` creates its derived signal inside the mounted view
  scope; the PPX owns that derivation and releases it on disposal. Never
  write `Signal.map` or `~p_signal:` by hand for derived props.
- Write `~p_signal:s` directly only when you already hold a `Signal.t`
  for that prop.

## Structural primitives (kept, used only when signal-driven)

```ocaml
(* mount/unmount on a bool signal *)
if_ ~test:(reactive (fun v -> v <> "") value) (button ...)

(* signal-driven list with identity *)
keyed ~source:items_s ~key:(fun it -> it.id) ~cmp:Int.compare
  ~mount:(fun item_s -> row item_s)
```

- `if_ ~test` / `keyed ~source` — these params only accept signals; no
  `_signal` suffix.
- **Static structure uses plain OCaml**: `if` for static conditions,
  `List.map`/`for` for static lists. Do not wrap static branching in
  `if_`/`reactive`.

## Decision rules

- Value changes (text, icon, disabled, class, attrs) → `reactive` prop.
- A whole subtree switches shape on a signal → `reactive` in children.
- A child mounts/unmounts on a bool signal → `if_ ~test`.
- List membership/order changes on a signal → `keyed ~source`.
- Anything else → plain OCaml.
- Nested `dyn`-inside-`dyn`/`if_` patterns are almost always wrong: the
  inner layer usually changes only props — demote it to `reactive` props.

## Signals

- Derive view state via `Signal.map` on `*_state` signals (usually
  through `reactive` sugar); never read the DOM or shared refs for view
  state.
- Do not plumb `Signal.value`/manual subscription wiring by hand.
- Caller-provided signals are borrowed by `dyn`/`if_`/`keyed` and property
  bindings. PPX-created `reactive` derivations are owned per mount, including
  `if_ ~test` and `keyed ~source`; they are released on scope disposal.
- Handwritten derivations inside extension adapters need explicit ownership;
  disposing one consumer must never dispose a caller's shared source.
- `Logseq_dom.own` exists only for `extension_property_signal` binding;
  it is not for view code.

## Comments and docs

All code comments and PR descriptions must be in English.

## Local dev loop (web)

Fast iterate on deps/ui view code against the real app — no full rebuild
per change:

1. One-time setup (already done once per VM): root `pnpm install`,
   `pnpm gulp:build` (wipes `static/` — must run first), `npm run css:build`,
   `pnpm --dir deps/db-worker build`, then the initial
   `pnpm ui:build` (or `dune build js_app` inside deps/ui). All
   OCaml-flavored builds run under `opam exec --switch=5.5.2 --`
   (the 5.5.2 switch carries every OCaml dep, web + native).
2. Watch the UI bundle:
   `cd deps/ui && opam exec --switch=5.5.2 -- dune build js_app --watch`
   — re-emits the bundle on every .ml save.
3. Serve the built app:
   `node scripts/serve-static.mjs` from the REPO ROOT (port 3010), open
   `http://localhost:3010/index.html?rtc-test=true`.
4. Refresh the browser to pick up a rebuild. Theme for captures is
   localStorage `theme` = `"light"|"dark"`, `system-theme?` = `"false"`.
5. Playwright drives headless Chrome from
   `~/repos/logseq/node_modules/playwright` with the box chrome at
   `/opt/.devin/chrome/chrome/linux-*/chrome-linux64/chrome`;
   open cmdk with `Control+k` (Meta+k is intercepted by real Chrome),
   wait for `.cp__cmdk input`.

After editing db-worker OCaml code, `npm run ui:build` alone is not enough
for real-browser validation: it can leave the browser executing a stale
`/js/chunks/w-*.js` worker bundle. Run `pnpm --dir deps/db-worker build`
again, reload the app, and verify the loaded worker chunk URL/hash changed
before treating a failure as a product defect.

When validating real paste behavior with Playwright, use lowercase
`Control+v` (or dispatch an actual clipboard paste event), never uppercase
`Control+V`. Uppercase produces key `V`; LUI shortcut normalization treats
it as `mod+shift+v` and takes the plain-text paste path, which can create
false product defects such as nested block-ref delimiters.

DOM-shape traps seen in cmdk: `keyed`/`reactive` children inside a
`text` element mount as `.lui-stack` divs — block-level inside a `<span>`,
so title/info runs must live directly inside a `row` (flex items), never
inside a `text`/`span` element. `data_attrs` may carry a `style` pair as
the documented last-resort inline-declaration channel (merged per
property, e.g. killing `.lui-input`'s hardcoded `ring-2` focus ring that
no typed prop reaches).
