# Plugin System Challenge Log

## Problem

The cross-platform plugin system is a new runtime, SDK, packaging format, and
UI surface built at the same time. Implementation decisions that look correct
in the ADR routinely turn out to have sharp edges in practice: default UI that
does not look good, lifecycle state bugs, memory or latency regressions, and
crashes that only appear with real plugins. Without a single place that
records these findings, the same traps are rediscovered by every later slice
of the work and the SDK never converges on being good to use.

## Proposal

Keep a running log of implementation challenges encountered while building
the plugin system and porting the reference plugins and themes. Each entry
records the symptom, the reproduction evidence (test, probe output,
recording), the root cause once known, and the fix or the open follow-up. The
log is append-only within a release cycle: entries are never rewritten to
hide a wrong first design, only extended with the resolution.

### Entries

#### 2026-12-03 Package rescan forgets live plugin state

Symptom: `Plugin_packages.scan` rebuilt the package table from disk and reset
every entry's `loaded` runtime handle to `None`. A second `autoload` then
tried to activate already-running plugins again, hitting duplicate-plugin-id
rejections from the broker. Found by the `autoload idempotent` case of
`test/quickjs/package_probe.ml`.

Root cause: treating the scan as a pure disk projection instead of a
reconciliation between disk state and live runtime state.

Fix: scan now preserves the `loaded` handle and load error of packages still
present on disk, updates manifest/dir in place, and unloads entries whose
directories disappeared.

#### 2026-12-03 Read-path activation needs a real SDK fixture

Symptom: loading a hand-written no-op source through the read-only plugin
path failed activation because activation invokes the module's `ready`
callback, which only exists when the plugin links the QuickJS SDK.

Root cause: the runtime contract is that every plugin artifact is an SDK-
linked module; a raw source string is not a valid artifact even when empty.

Fix: the lifecycle probe builds a real `empty_read_plugin.ts` fixture through
the same webpack pipeline as shipping plugins. Documented because it means
dev/test tooling cannot shortcut the bundling step when validating packages.

#### 2026-12-03 Callback slots share the invocation call budget

Symptom: the QuickJS stub sized its callback stash with `MAX_CALLS` (32), the
same constant that budgets host calls per invocation. UI trees re-allocate a
slot for every event handler, so a plugin re-rendering a panel with a handful
of buttons would have exhausted all 32 slots within a few user interactions
and then failed closed with `resource-limit`. Found while wiring the
declarative UI event path, before it could bite a real plugin.

Root cause: two unrelated budgets (per-invocation host calls, lifetime event
handler allocations) shared one constant because the first callback-using
feature (editor commands) allocates exactly one slot per command.

Fix: split into `MAX_CALLS` (unchanged, per-invocation) and `MAX_CALLBACKS`
(1024, lifetime slots per runtime), mirrored in the runtime slot validation.
The SDK additionally deduplicates allocations by function identity so
re-renders that pass the same handler closure reuse its slot instead of
leaking — plugins that allocate fresh closures per render can still exhaust
the table, which is a documented SDK constraint rather than a silent crash.

#### 2026-12-03 LUI vocabulary lookup is compiler-driven

Symptom: the first draft of the plugin surface renderer used constructor
parameters that do not exist (`scroll ~label`, `spacer ~value`, button
variant `` `accent ``) because the underlying LUI widget signatures differ
from what the contract vocabulary names suggest.

Root cause: the plugin UI contract names concepts (scroll region, spacer
size, primary button) while LUI constructors expose mechanism (grow factors,
width/height ints, a closed variant type). No type-level correspondence
exists between the two vocabularies beyond the renderer itself.

Fix: renderer compiles against the real signatures; the mapping is
intentionally lossy in one direction only (contract concepts never expose
raw mechanism, so portability is preserved). Noted because every future
contract vocabulary addition needs the same compile-checked mapping pass,
and the contract test suite cannot catch a renderer that drops a property
on the floor — only the per-plugin visual verification can.

#### 2026-12-03 Push-model re-renders remount focused inputs

Symptom: a panel that re-pushes its tree in response to input events
remounted the entire panel subtree on every keystroke, so the text input
lost focus after each character. Found by Devin Review on the first
sidebar mounting revision — reproducible with any plugin whose
`onChange` handler echoes the value back through `setTree` (the natural
controlled-input pattern).

Root cause: the first renderer mapped the whole tree to widgets inside a
single children-position `reactive`, which remounts the subtree on every
update. Controlled inputs make this pathological because every keystroke
round-trips through the plugin runtime and back.

Fix: two-level keyed mounting in the sidebar and a fingerprint/lens split
in the renderer. The outer key is the stable surface identity; the inner
key is a structural fingerprint of the tree covering node kinds, child
counts, and every prop the platform cannot update in place. Props with
signal-capable LUI variants (text content, button text, input value and
placeholder, checkbox state, progress) are excluded from the fingerprint
and instead lensed by child-index path into the surface signal as
reactive props. A re-render that only changes values therefore writes
props in place — focus survives — while a shape or style change remounts
just that panel. The fingerprint function is the load-bearing invariant
here: any future vocabulary addition must classify every new prop as
lensed or structural, and forgetting a static prop silently reintroduces
stale-render bugs that no type error will catch.

## Alternatives considered

### Pull request descriptions

Recording challenges only in pull request descriptions was rejected: PRs are
reviewed once and then sink, while the traps they document stay relevant for
every later plugin port. A separate issue tracker was rejected for the same
reason the ADR process uses in-repo documents: the log must version together
with the code it describes.

## Acceptance criteria

- Every non-obvious implementation challenge (correctness, UI quality,
  memory, crash) discovered during the plugin system work has an entry here
  with reproduction evidence.
- Ported reference plugins and themes that hit SDK or host gaps reference
  the entries they produced.

## Risks

- Entries written without reproduction evidence degrade into opinion.
  Mitigation: the acceptance criteria require evidence per entry, and
  reviewers of plugin PRs should reject entries that lack it.

## Reactive SDK: `unknown`-typed views hide a missing `await` (2026-12-03)

`UI.panel` serialized the view result with `serializeUiTree(view())` —
the view typed as `() => unknown`, so an async view handed the promise
itself to the serializer. The promise is an object with a non-plain
prototype, so serialization raised `Invalid_request` inside the plugin
and activation failed with no useful diagnostic: the probe only saw
`Fatal error: exception Failure("Invalid_request")` at load time.
Reproduction was purely empirical bisection over fixture variants
(settings read inside vs outside the view), since the failure carries
no information about where in the plugin it originated.

Two lessons, both applied:

- Views are typed `() => unknown` precisely because they may be sync or
  async — every consume site must `await view()`. The initial render in
  `panel` missed it while `scheduleRender` did not.
- Plugin-originated activation failures need to surface the plugin-side
  message. As a stopgap the SDK test fixture validation is strict enough
  to fail fast, but a diagnostic channel for activation errors is a
  follow-up (today they are indistinguishable from host rejections).

## C stub callback positions are a per-op hardcoded trap (2026-12-03)

Adding op 44 (`registerChrome`) required a function argument at payload
index 1, exactly like op 9. Everything compiled and the SDK/OCaml decode
sides were correct, yet every registration failed activation with a
bare `Invalid_request`: `host_request` decides which argument is a
callback with the hardcoded chain
`operation == 9 ? 1 : operation == 35 ? 0 : -1`, so the function was
never substituted with a slot number nor stashed in the callback table —
the payload reached OCaml with a hole where the slot integer should be.

Reproduced by bisecting fixture variants; the failure gives no signal
about which layer rejected the request. Lesson recorded for future
protocol additions: a new op carrying a callback MUST update the
stub's `callback_arg` chain in the same commit, and the long-term fix
is a table keyed by operation rather than a ternary chain (left as-is
for now since only three ops carry callbacks).

## Startup autoload raced reducer settling; plugins never appeared (2026-12-03)

First real-device test of hello-panel in the native mac app: with a
clean single-plugin install the panel never appeared, but inserting
inert command-only plugins whose ids sort before it — purely delaying
its activation — made it work. Autoload ran in the Boot.run completion
chain, but the reducer absorbs `Boot_graph_ready` through the flush
pipeline, so activation could snapshot the editing context before the
model carried the open repo. Because coherence is snapshot equality,
`repo = None` at capture vs `Some _` later makes every read permanently
stale: the async view threw during the initial render, activation
failed, and the package sat in load-error state invisible to the user.

Fix: autoload is gated on `(Runtime.model()).Model.repo <> None`,
re-checked at every UI flush (constant in a live app) instead of
relying on boot-chain ordering. Challenge note: the probe harness sets
`Runtime.read_model` to a static initial model and never exercises this
settling window — only real-device testing caught it. A probe-level
regression test would need a synthetic model that starts repo-less and
transitions mid-flight; recorded as a testing-gap follow-up.

## Invocation staleness was over-coupled to editing state (2026-12-03)

`capture_editor` gated every request in an invocation on the full
coherence snapshot: repo, route, context revision, editing state and
selection all unchanged. On a live device the reducer mutates the
context revision constantly during startup settling — and on any user
navigation afterward — so any plugin whose activation performs an
async read (settings, query) died with `Stale_context` before its
panel ever appeared. Device bisect: static panels autoload fine,
settings+input and rapid-re-render fixtures fail, always with
`Stale_context`.

Split into two levels: graph reads now gate on graph identity only
(repo unchanged, graph not reloaded) — their results do not depend on
where the user is looking. Writes and editing-text reads keep the
strict snapshot, since they genuinely reason about the editing
surface. The original web API never had this failure mode; the strict
coupling was a new-design invention that turned out to be unusable in
practice.

## Per-round host-request budget too small for real panels (2026-12-03)

The QuickJS stub counts host requests per activation round and capped
them at 32. A month-grid calendar legitimately issues more: surface
registration, initial tree push, settings reads, the journal-range
query and the re-render pushes that follow state writes — all inside
one microtask chain. Activation died with `Resource_limit` on device.
Raised to 256; the wall-clock/execution deadlines remain the primary
runaway guard.

## Journal navigation silently no-opped for missing pages (2026-12-03)

The navigation hook resolved journal dates through
`thread-api/get-journal-page-by-day` and navigated to the returned
uuid — for a date with no journal page yet the lookup returns nothing
and the click silently did nothing. Fixed by routing main-pane journal
intents through the title route, which materializes journal pages on
the fly (the same path the app's own journal navigation uses).

## Event delivery had zero end-to-end coverage and hid behind a fixture artifact (2026-12-04)

The ui probe stripped the trailing `event:` segment for stable assertions, so host-fired change events were never actually verified end to end. When a host-side settings write test was finally added, it appeared to fail — but the cause was a fixture artifact: the settings-changed handler wrote the same string (`settings`) the state ref already held, and the reactive runtime collapses equal writes, so no re-render happened. The tree already contained `event:settings` from an earlier plugin-side write, making the probe positive-looking while proving nothing. Fixture events now carry a sequence suffix and the probe waits for the host-written value itself. Lesson carried forward: reactive state equality collapse is invisible in test design; assertions must key on values that can only appear after the full round-trip.

## Crashed plugins vanished with no diagnostics (2026-12-04)

A failing invocation closed the QuickJS runtime silently: the panel, toolbar items, and the manager row all disappeared with no trace in any log. Device testing of rapid month switching reproduced this as "the plugin is just gone". Two gaps compounded it: the instance registry evicted closed runners, so even postmortem inspection was impossible, and no error was recorded anywhere. Runners now keep their last error, closed instances stay registered (deliberate unloads still forget), the manager shows `crashed: <error>` instead of an empty list, and every crash prints `[plugin:<id>] runtime closed: <error>` to stderr.

## Settings were never persisted (2026-12-04)

Session settings lived only in memory: a restart reverted every plugin setting to schema defaults. Device verification caught this only because the manager happened to be reopened after a restart. Persistence is now broker-mediated with platform hooks: the broker owns load-on-open and persist-on-write semantics, the native host writes one JSON object per plugin into the package store directory.

## Device-verified: Resource_limit kills runtimes under real interaction (2026-12-04)

Rapid month navigation (10 clicks) and even plain startup both intermittently
closed the calendar runtime with `Resource_limit`. Two compounding causes:

- The 1s wall-clock deadline counts host round-trips the plugin cannot
  control. During startup the db-worker is busy indexing, and each query
  response inside the activation chain eats the same budget — a slow worker
  turn alone can consume it. The deadline is now 10s wall; the 0.1s CPU
  execution budget remains the actual runaway-plugin guard.
- Event delivery captured editing state for every instance on every
  broadcast regardless of subscriptions, on the invoking thread. During
  batch writes that extra work pushed command invocations over the wall
  budget. Capture is now gated on actual subscription.

Diagnostic lesson: the crash was invisible until crash visibility landed —
the plugin simply vanished. `last_error` on the instance plus the stderr
line turned a mystery into a one-line repro.

## Visual parity: accessibility labels are not visible text (2026-12-04)

The button contract documents `label` as accessibility text, but the
renderer passed it as the visible label unconditionally, so composed
buttons (icon + children) rendered the label overlapping their content —
`< previous month` instead of a chevron, `day N` struck through the day
digit. Visible content is now exactly one of children / icon / label.

## Device-verified: the dirty-cell reset that froze every plugin surface (2026-12-04)

The "settings wedge": after changing a setting in the plugins manager,
the running calendar never re-rendered again — yet stderr tracing showed
invocations completing `ok` and changed trees reaching the host broker.
Three rounds of device instrumentation (invoke lifecycle, then tree-push
content hashes — after fixing `Hashtbl.hash` sampling only a structure
prefix) proved the fault was downstream of delivery entirely.

Root cause: the native `plugin_host` dirty signal was re-created on
every `dirty_signal` call, overwriting the single reference. Opening the
plugins manager calls it, so the bump path then wrote increments to a
fresh cell while the sidebar's keyed surfaces stayed subscribed to the
orphaned one — every plugin surface froze from that point, for tree
pushes of any kind, until restart. It was never about settings: opening
the manager alone triggered it. The melange SDK host already used the
memoized `State_cell` pattern; the native host now shares it.

Diagnostic lessons: (1) when the runtime looks healthy, suspect the
render/reconciler seam and instrument content, not just control flow;
(2) verify your instrumentation on known-changing data first — the
broken hash wasted one full device round-trip producing consistent
nonsense.

## Popup anchoring — surface keys are not chrome keys (2026-12-04)

The first anchored-popover implementation keyed the anchor target off the
popup's *surface* key, but toolbar buttons are named by their *chrome
contribution* key — plugins pick them independently (calendar: chrome key
`open-calendar`, surface key `main`). The anchor never resolved and the
popover silently fell back to a clipped top-left position. Nothing in the
render pipeline reports an unresolvable anchor target — the failure mode
is silent geometric nonsense, so verify anchor resolution end-to-end on
device rather than reasoning from types. Fix: the visibility state records
which chrome contribution opened the popup. Two adjacent traps surfaced
with it: `Cover` fallback targets make popovers modal (background input
blocked), and a hide request that clears visibility unconditionally
closes whichever popup is open rather than the named one.

Lesson: every new wire-visible identifier namespace (surface keys, chrome
keys, plugin ids) needs an explicit composition rule at every join point —
the type system does not distinguish them (all plain strings), and three
independent bugs in one feature all came from confusing them.

## The escaped activation drain — a missing `await` cost hours (2026-12-04)

After merging the bullet-threading branch the ui probe began failing
deterministically with "surface has no tree": activation completed
(`invoke end (ok)`) yet zero tree pushes ever reached the broker.
Multi-hour bisect across the C stub, the wire protocol, the broker and
the SDK — every single-file revert failed to fix it, and the one apparent
success (reverting the stub) was noise from a machine contaminated with
81 zombie db-worker processes. The actual cause was none of those files:
the *probe plugin itself* had lost the `await` on its `UI.panel(...)`
registration during a backup/restore cycle, so the surface registration
and subsequent tree pushes escaped the activation drain — the drain
finished, the activation context closed, and the late work either never
reached the host or arrived orphaned. Everything downstream of that was
silent: no error at the point of the escape, no log when the orphaned
push was dropped, and `invoke end (ok)` reported health.

Lessons: (1) this is the second time a missing `await` in async view
code produced a silent activation failure — the SDK/host boundary needs
to fail loudly when plugin work escapes the drain, because the current
silence turns a one-line bug into a cross-layer ghost hunt; (2) a bisect
whose individual reverts all "fail to fix" usually means the culprit
lives in the one file you keep restoring verbatim from the same backup;
(3) environmental contamination (zombie daemons holding graph locks)
invalidates every concurrent experiment — clean the machine before
bisecting, not after.

## own() on a shared input signal disposes it with the view (2026-12-04)

The bullet-threading render wiring crashed every native test that mounts
more than one app instance with `cannot observe a disposed signal`. Root
cause: `own (Signal.cutoff eq (own shared_input))` — the inner `own` tied
the *shared* cell signal's lifetime to the first view's scope, so tearing
that view down disposed the shared input underneath every later instance.
`own` must cover only the fresh computation nodes a view creates, never
the shared signals it reads. Two adjacent traps surfaced with it: a
state cell memoized once globally binds the first instance's scheduler
(per-scheduler memoization is the multi-instance-safe shape), and the
failure only surfaced because threading is observed by every outliner
row — plugin-panel-only state never hit it in tests.

Lesson: ownership annotations are lifetime contracts, not bookkeeping —
before wrapping a signal in `own`, ask who else reads it.

## Rounded corners without per-side borders (bullet threading elbow)

The original plugin draws its elbow as one element with `border-left` + `border-bottom` + `border-bottom-left-radius`. LUI borders are uniform (no per-side control), so a direct port is impossible. Working construction: render a full ring (a box whose corner radius equals half its size, with uniform border) inside an overflow-hidden container one radius wide and tall; position the ring so its center sits exactly at the container's top-right corner. Only the lower-left quarter arc survives the clip — vertical line in, horizontal line out. Negative `inset_top` works fine for the ring placement on both renderers. Two lessons: (1) when a vocabulary primitive is missing, first try composing the clipping/overflow primitives before extending the protocol — the composition is host-portable by construction; (2) deep nested prop-wrapper chains in OCaml are paren-counting hell — bind intermediate elements with `let` and compose them named; the compiler errors for a miscounted paren surface dozens of lines away from the actual mistake.

## Width-dependent centering must be computed from the width

Bullet threading parity work surfaced a systematic bullet-vs-guide
misalignment: the guide line inner offset was a fixed `1.5`, which centers
a 1px line inside its 4px hit box — but at threading width 2 the line
drifted half a pixel right of the bullet centerline, and a first correction
to `2 - width` overcorrected a full raster pixel left. The centering
invariant is `offset = 2 - width/2` for a box starting at `inset - 2`.
Lesson: any centering constant paired with a reactive width must itself be
reactive on that width, and sub-pixel geometry claims need raster-level
measurement (PIL on raw captures) — x3 zoom crops invite pixel-phase noise
that reads as phantom offsets.

## Budgets measure CPU, never wall time inside slices

The quickjs execution budget was accrued with `CLOCK_MONOTONIC` across
enter/leave slice pairs. A preempted process inflates monotonic deltas
without the plugin executing a single bytecode, so loaded CI machines
killed legitimate activations with `Resource_limit` — the probe then
`failwith`'d on a step expecting success and the whole macOS lane went red.
`CLOCK_THREAD_CPUTIME_ID` is supported on both macOS (10.12+) and Linux and
is the correct clock for a CPU budget; the wall-clock deadline stays on
`CLOCK_MONOTONIC` since it bounds real elapsed time including host
round-trips.

## Canvas vector paint is a platform primitive gap (2026-12-05)

The typed positioning half of the plugin canvas already exists: LUI carries
`position` and per-edge insets as real properties (exposed in this repo by
`deps/ui/src/shared/ui_parts.ml`), so canvas children can be absolutely
positioned portably inside a relative, clipped box. Vector paint does not.
`Lui_elements.box` has uniform borders and fills but no path/canvas kind,
and `overlay` positions by named alignments rather than coordinates.

Platform investigation:

- Web/Melange has real SVG construction only inside the application-icon
  resolver (`lui/platform/web/melange/widgets/lui_web_widgets.ml`: it uses
  `createElementNS` for icon shapes). That code is not an element primitive
  and cannot be reused for scene graph paint without a new host feature.
- The generic raw-DOM extension whitelist contains `canvas`, `svg`, and
  `path` (`lui/platform/web/melange/extensions/lui_web_dom_ext.ml`), but its
  adapter creates every tag with plain `Document.createElement`, not the SVG
  namespace, and exposes attributes/text/events only. It has no canvas
  context or paint-command channel, so it is not a working portable vector
  primitive.
- Apple already ships SVG *icon* support through SwiftDraw
  (`LUIHostQueries.swift` validates registered SVG data and
  `LUISwiftUIRoot.swift` renders registered SVG icons), but there is no
  exposed wire/schema node for application-authored paths. Android likewise
  shows no `Canvas`/`CustomPaint` draw hook in the LUI platform sources.

Conclusion: correct cubic paint needs a typed LUI path primitive implemented
per platform; it cannot be honestly completed inside the plugin renderer
alone. The v1 plugin canvas therefore accepts typed move/line/cubic data in
the contract (so the wire vocabulary is stable) but paints only straight
line segments, as thin rotated boxes. Cubic commands advance the current
point and paint nothing: they are not approximated with polylines and no
curves are faked. Even the straight-line rotation is a web inline-style
escape because LUI has no transform property; native vector paint remains
host-platform work.

Pan/zoom is deliberately out of scope for v1: the viewport is fixed at the
canvas origin, `onViewport` is decoded and enumerated for future use but no
viewport event is emitted. A related layout constraint is explicit: the
canvas fills its layout box (`container_relative_frame: both`), so the host
layout must give that box a height; the v1 contract has no canvas width or
height fields.

## 2026-12-04 — vector paint primitive lands cross-platform; SDK-line integration hell

The typed vector paint primitive is now real on all four backends
(lui#526): flattened self-contained stroke/fill ops over
move/line/cubic/close, structured JSON on the wire rather than SVG strings.
Web replays into declarative SVG, Apple into SwiftUI `Path`, Android into
Compose `Canvas` (clipped to bounds), and the native SDL backend — the one
the logseq desktop app actually uses — scan-converts cubic paths to
pixel-row coverage spans at paint time, so the CPU rasterizer blends them
directly and every GPU backend compiles them through the existing
rectangle instance pipeline without per-backend curve shaders.

Integration surprises worth recording:

- The pin dance is the bottleneck, not the code. logseq deps/ui pins LUI
  to a moving experimental branch tip (currently a perf branch carrying
  webview host APIs like `zoom_shortcut`), NOT main. The paint branch
  forked off main, so neither branch alone compiles logseq anymore: paint
  needed the merge of #525 plus the SDK-line merge (37 vs 25 divergent
  commits). Resolution was a three-way merge branch
  `devin/lui-vector-paint-sdk`; install-opam-deps.sh now pins that merge
  commit. Every future LUI feature branch faces the same tax until the
  SDK line and main reconverge.
- opam pin by branch ref does not reliably re-resolve upstream movement —
  `opam reinstall` reported "synchronised (no changes)" while the branch
  had moved; verify the actual commit in `.opam-switch/sources/lui` after
  every repin.
- The schema codegen has a circular gate: the generator refuses to run
  when apple admission is stale, but admission can only be exported from
  a successful build, and the build fails when generated files lack the
  new entries. Break the cycle by temporarily disabling the staleness
  `fail()` in tooling/generate_component_schema.mjs, generating,
  restoring, building, then exporting admission — in that order.
- diff3 conflict style in the lui repo (the `|||||||` base marker) breaks
  naive regex-based union mergers that only handle two-way markers.
- `LUI_WRITE_WIRE_FIXTURE=1 dune exec test/test_lui_wire.exe` regenerates
  the canonical wire fixture — never hand-edit that one-line JSON.
- The plugin_fetch loopback test failures on this machine are
  environmental: the python http.server child cannot serve in this
  sandboxed setup even in isolation; CI passes them. Don't chase them.
- Apple admission values need a per-type decoder in the contract test —
  the paint-ops entry fell through to the default double cast and failed
  CI on exactly one test out of 265.

## 2026-12-04 — input plumbing and the frame-event rediscovery

- KEY DISCOVERY: Apple frame reporting already existed on lui main
  (LUIFrameReporter.swift, ownership-fenced, producer-overlap aware) —
  discovered only AFTER a frame-event agent was already launched. The
  mission shrank from "build on four platforms" to "mirror the existing
  contract on web/SDL/Android". Lesson: before scoping cross-platform
  infra work, check what main already has — the SDK line's divergence
  means main carries things the working branch does not.
- Viewport state ownership: host owns the pan/zoom transform (native
  feel), plugin owns the props (initial/authoritative on re-render).
  The protocol hazard: any unrelated plugin re-render with stale
  viewport props resets the user's pan position. Resolution pattern:
  plugin mirrors onViewport events into plain (non-reactive) variables
  and always renders with the latest values; reactive state only bumps
  when the plugin itself drives the viewport (zoom keys). Writing
  viewport to reactive state directly would re-serialize the tree at
  pan gesture frame rate.
- Escape key cannot be intercepted first by plugins: key delivery is
  async through the quickjs bridge, so host-default popup dismissal
  always happens. Plugin-visible consequence: `q` is the reliable
  close binding, esc is host-owned.
- Toolbar-click blurs editing before the plugin invocation snapshots
  editor state, so getCurrentBlock-based block mode fails through
  mouse entry points. Keyboard shortcuts never blur — matches the
  original plugin, whose primary entry IS a keybinding. Mouse-entry
  block mode needs a host editing-grace-window (not yet implemented).
- DB-graph properties reach plugins namespaced, not as raw user keys —
  property checks must tolerate key-shape variation
  (`markMapDisplay` matched case-insensitively across key shapes).
- Hit-testing anomaly on native: clicks behind/around overlays can
  fall through the experimental native window and foreground other
  apps (observed twice with Safari). Uninvestigated; possibly
  overlay-window hit-region related.
- Disk pressure is a real constraint with multiple lui worktrees and
  opam switches: the frame-event agent hit ENOSPC during swift build,
  leaving Apple/Android compile verification incomplete. Budget
  ~1GB per active lui worktree plus build dirs.

## 2026-12-04 — popup input, pen strokes, page reads, surface sizing

Device verification of the mark-map port exposed four coupled failures;
root causes and resolutions:

- q-close killing the runtime with Unsupported was NOT a host invocation
  defect. The host path is servicable end to end (writes flow into event
  invocations since 3d7f02bafe, Set_surface_visible needs no write
  authority, and the quickjs withHost drain keeps event-invoked host
  requests inside the invocation). The actual root cause was SDK-side:
  the plugin called `logseq.UI.setSurfaceVisible`, which does not exist —
  the SDK surfaces are fail-fast proxies, so reading the missing method
  throws PluginError(Unsupported), the event invocation fails, the
  runtime crash-closes, and session teardown closes the popup — exactly
  the observed "popup closes, then runtime dies with Unsupported". The
  portable API is `logseq.UI.setPopupVisible`. Lesson: when a plugin dies
  with an error code that "cannot happen" host-side, check the SDK proxy
  failure paths first — they surface host error vocabulary for SDK
  authoring mistakes. A regression probe in test/quickjs now drives a
  surface-visibility mutation from inside an event callback and asserts
  the runtime survives.
- Pen strokes vanishing + ctrl+z doing nothing are ONE defect, and it is
  host-side: path commands were part of the canvas structural
  fingerprint, so every in-progress stroke flush (every 6 pointer moves)
  remounted the entire panel — including the canvas native view holding
  the pointer capture — mid-gesture. The up event then never reached the
  plugin, the stroke never committed, and the next down replaced the
  in-progress stroke: earlier strokes "disappeared" and the undo stack
  stayed empty. The synthetic probe harness never reproduces this because
  it fires pointer events without native gesture capture — a useful
  reminder that headless greens do not prove gesture-path correctness.
  Fix: canvas children no longer contribute to the surface fingerprint;
  they reconcile through a keyed collection (key = child key +
  non-lensed content fingerprint), so a child update mounts or updates
  only that child while the canvas element — and its pointer capture —
  survives. Position lenses follow children by key rather than index.
- getCurrentPageBlocksTree flakiness: the read required the capture-time
  route_page, but navigation settling and non-page routes leave it empty
  exactly when a popup interacts. current_page already fell back to
  Subs_state.last_route_page (installed for exactly this purpose — plugin
  surfaces have no route of their own); the blocks-tree read did not. It
  now uses the same fallback. Chosen over capturing page identity at
  surface-open time because the read must also serve later invocations
  (refresh keys, graph-change events) where "the page the user is looking
  at" remains the right answer — matching the original plugin semantics.
- Popup sizing: the popover was hardcoded to 300px anchored below the
  toolbar button — unusable for a mindmap. The surface descriptor now
  carries optional width/height viewport fractions in (0, 1] (contract,
  SDK, host rendering): sized surfaces float centered over the window at
  that fraction of the viewport, unsized popups keep the small anchored
  behavior (journals-calendar unaffected). User-drag resizing is not
  implemented — the native popover has no resize affordance yet; the
  declarative size request covers the parity need since the original
  opens near-fullscreen.

## 2026-12-04 — fractional popup frames, first-open activation reads, vim semantics

The final mark-map device triage corrected three different layers that
had been conflated because all three presented as "the popup does not
work":

- The blank near-fullscreen popup was not a data failure. Sized popups
  still used the popover's Cover target, a fullscreen surface mode, and
  fractional width/height were only reactive props written after mount;
  platform popup layout therefore produced a wide but content-height
  strip. Even with the right outer frame, the plugin canvas could not
  fill it because intermediate row/column/scroll containers had no grow
  or zero minimum dimensions. The host now gives sized popups an
  authoritative point target and creation-time fractional dimensions,
  keeps unsized popups on the original 300px anchor path, and
  structurally propagates flexible space through containers that carry
  a canvas subtree, including a real column host container inside the
  popup (a plain box does not flex its children). The harness does not render native flex geometry, so
  this fix is build-verified but still needs device visual confirmation.
- First-open Loading was a plugin lifecycle defect, not proof that async
  chrome continuations lose their host context. The ui_probe now
  exercises exactly the fire-and-forget async continuation shape and the
  final tree push is accepted. The real ordering hazard was the mark-map
  activation preload: it started graph reads while startup was still
  settling; when one never settled, activation never completed, the
  first chrome invocation stayed queued behind it, and the already
  registered surface remained at Loading. The port now matches the
  reference behavior and fetches when the map is opened rather than
  during activation. This is the strongest available static/probe
  explanation, but a device rerun is still required because the harness
  uses an already warm worker and cannot reproduce a startup read that
  never settles.
- h/l/j/k were never focus-movement keys in the reference plugin. Its
  hotkeys use h/l to move expansion one depth level outward/inward and
  k/j to collapse/expand one node step; focus movement is p/n/b/,/. .
  The port now implements those expansion semantics and keeps focus on
  the reference keys. Connector-only dimming was also objectively too
  subtle, so focused-subtree dimming now reaches node label text as well.

## 2026-12-04 — keyed canvas lenses must follow keys, not indices

The mark-map re-root corruption and close/reopen "ghost" nodes were a
host-side lensing defect in the keyed canvas reconciliation introduced
with the pen-stroke fix. Child wrapper positions already followed stable
canvas keys, but every lensed property inside the child (notably text)
still resolved through the child index captured when that keyed child was
mounted. A re-rooting replacement can shrink and reorder the canvas child
array while a key survives at a different index. Because text content is
intentionally lensed rather than part of the structural fingerprint, that
surviving child is not remounted; its text lens then reads whatever now
lives at the old index, or falls back to the mount-time value when the
index is gone. The result is exactly the device symptoms: missing new
roots, stale duplicated labels at updated positions, and apparent ghost
nodes superimposed after a close/reopen cycle. A full theme rerender
cleared them because it remounted the whole surface.

The regression probe answer to the removal question is important: the
keyed diff did unmount absent keys in the shrink/reorder model. The
"ghosts" were not extra removed children that failed to unmount; they
were surviving keyed children drawing stale content through positional
lenses. The root fix is to make host lens paths typed: ordinary container
steps remain positional, while canvas child steps are `Canvas_key` lookups
against the latest pushed tree. Lensed props and lazy callback-slot
resolution therefore follow the same stable identity as the keyed child
and its position signals.

Probe evidence: `test/quickjs/ui_probe.ml` now mounts a real canvas
through `Plugin_surface_view.render_signaled`, pushes tree A, then pushes
tree B with overlapping keys, fewer children, reordered survivors, a new
child, and changed lensed text at a reindexed surviving key. It asserts
that removed keys are absent from the runtime canvas, survivor order is
correct, the updated text appears, and removed labels do not. Before the
fix it failed with `surviving canvas key updates lensed text after
reindexing`; after the fix the complete ui probe is green.

## 2026-12-04 — wheel hit coordinates, palette visibility, math extraction, editor drain

The next mark-map device triage separated four symptoms that all sat at
the host/plugin boundary:

- Wheel input was generated, but the plugin canvas never owned it. SDL
  reaches `native_window.ml` as `Wheel_mods`, and `logseq_native.ml` had
  a plugin-canvas dispatch path. Two independent wiring defects stopped
  it. First, the renderer stored the handler identity through LUI's
  reload-only `key`; reload keys are reconciliation metadata, not
  queryable scene properties, so the host hit path could never find the
  `plugin-canvas-wheel-*` string it was looking for. The canvas now also
  exposes the handler identity in `data-plugin-canvas-wheel`, which the
  native hit path reads. The regression probe is red before that change
  and green after. Second, `Ui.pointer` is logical window geometry while
  hit-test rectangles are scaled scene geometry; the wheel path now
  multiplies by the scale before `hit_path`, like every ordinary pointer
  path, while keeping the callback's local point in logical canvas
  coordinates for conversion to canvas-world coordinates.
- Command-palette activation was not a lost invocation. The device log
  already showed invocation and tree pushes because `exec_palette_command`
  called the same chrome callback path as toolbar activation. What it did
  not call was `toggle_popup`, the separate visibility transition that
  toolbar clicks perform before invocation. Palette execution now toggles
  an unambiguous single popup surface for the target plugin, then invokes
  the contribution. Plugins with several popups still own visibility
  explicitly through `setPopupVisible`; guessing among multiple surfaces
  would be worse than no automatic toggle.
- Raw TeX in a plugin node was not a missing host math renderer. A
  regression probe mounts a realistic canvas/button/column subtree with
  inline and display `ui.math` children and asserts two `logseq-math:`
  image resources plus no raw-source text node. The extraction gap was
  plugin-side: Logseq display-type math blocks expose bare TeX content
  with `:logseq.property.node/display-type = "math"` rather than
  `$$...$$` delimiters, and inline single-dollar math was not recognized.
  The port now extracts both forms and passes the correct display flag.
- The post-edit first-open empty tree was an editor lifecycle race, not
  a route fallback gap. Toolbar mousedown only schedules blur commit;
  palette/menu activation can likewise happen while input or structure
  work is still queued. Invoking immediately snapshots read services
  before the save has reached the worker, so a newly edited page can
  truthfully answer with no committed blocks. Chrome activations that
  originate outside the editor now run through
  `Editor_actions.after_pending_input` before capturing plugin read
  services. Keyboard shortcut invocation intentionally keeps the old
  immediate path because it does not blur the editor and block mode must
  retain the live editing context.

Probe/build evidence: the QuickJS UI probe covers canvas math rendering;
the full QuickJS SDK probe and the native `dune build` are green. These
harnesses prove the ownership/render contracts but not native visual
geometry, so the four device interactions still merit a final on-device
pass.

## 2026-12-04 — wheel delivery entry ownership and coalescing

Device repro: open the mark-map popup, move the cursor over the plugin
canvas, scroll once — the native process died with
`Invalid_argument("UI services require ownership of the application entry")`.

Root cause: the round8 wiring exposed canvas wheel handlers through
`data-plugin-canvas-wheel` and made the host hit path invoke
`Plugin_surface_view.dispatch_wheel` synchronously from raw input
processing in `logseq_native.ml`. That call ran the canvas wheel handler
— and with it `dispatch` → `Plugin_read_services.capture_editor` /
`Plugin_host.invoke_surface_event` — directly on the bare input path,
outside the application entry. Every other input class reaches the same
dispatch machinery from inside an entry that already holds ownership:
pointer events travel through `Native_embed.dispatch_lui`, keys through
`keyboard_event`/`document_event`, and all of those wrap the dispatch and
flush in `with_entry_lock`/`with_ordered_input_entry`. The wheel shortcut
bypassed the runtime event channel entirely, so `(Ui_services.get ()).assert_owner`
in `Plugin_runner.invoke_event` correctly rejected the entry-less
invocation — as a fatal `invalid_arg` on the main thread.

Root fix: wheel delivery is now deferred and coalescing inside the
canvas wheel handler itself (`plugin_surface_view.ml`). A wheel tick no
longer invokes the plugin at hit-test time; it merges into a per-canvas
pending accumulator and schedules exactly one trailing delivery through
the runtime flush deferral, which on native is a zero-delay host timer.
Host timers enqueue onto the host mailbox, and the mailbox is only ever
drained inside the entry lock (`pump` and the ordered input entries), so
delivery lands under exactly the ownership pointer and key events run
under — the same deferred-delivery contract `Plugin_host.fire_event`
already documents for broadcast events.

Coalescing semantics (documented choice): wheel is a continuous signal,
not a counted one — the number of ticks carries no meaning, only how far
the scroll travelled. At most one delivery is pending per canvas; a burst
sums `deltaX`/`deltaY` and keeps the latest position and modifiers, with
world coordinates resolved against the viewport at delivery time. This
matches the graph-change edge treatment (continuous signals coalesce
rather than queue) and means rapid successive scrolls can neither
deadlock the entry nor queue unboundedly behind the plugin runner's FIFO
invocation channel — one QuickJS invocation per raw tick would have been
the unbounded-pathology version of the same defect.

Probe evidence: `test/quickjs/ui_probe.ml` gained `wheel_delivery_probe`,
which mounts a real canvas with `onWheel`, extracts the registered
`plugin-canvas-wheel-*` key from the runtime data attributes, and drives
`Plugin_surface_view.dispatch_wheel` through a queueing flush scheduler.
It asserts delivery is never synchronous, a three-tick burst schedules
exactly one delivery with summed deltas and latest position transformed
through the canvas viewport, and a post-drain tick starts a fresh
unmerged accumulation. `scripts/check-quickjs-sdk.sh` (read, command, UI
and package probes) and the native `dune build` are green.

## 2026-12-04 — PNG export surface lookup used reload-only keys

Device repro: in mark-map's control menu, clicking Save as PNG immediately
closed the popup, removed the plugin toolbar entry, produced no save dialog or
file, and logged `invoke end (Unsupported)` followed by
`runtime closed: Unsupported`.

The first two failure hypotheses were false. The plugin bundle and
`libs/src/LSPlugin.quickjs.ts` both contained `UI.exportSurfacePng`; the QuickJS
host object exposed `exportSurfacePng` as operation 54; the protocol decoder,
reply variant and broker service were present; and the manifest's
`editor-command` grant satisfied the broker capability gate. The Unsupported was
therefore not an SDK-vocabulary or manifest failure.

Root cause: round12's renderer tried to find the mounted surface by scanning the
retained store for `key = plugin-surface-<plugin>/<surface>`. LUI positional keys
are reconciliation-only reload metadata: `Lui_ui.key` writes
`runtime_reload_keys`, not a `KeyValue` scene property, so the scan never found a
popup surface. `Host_export_png.render` returned `None`, the shell mapped that to
`Unsupported`, and the plugin's fire-and-forget promise rejection was unhandled,
which killed the QuickJS runtime and removed the surface/chrome. The correct
queryable identity already existed on the surface container:
`accessibility-identifier = sbi-plugin-<plugin>/<surface>`. The renderer now uses
that identifier and then selects the descendant `plugin-canvas` as before.

This is the same structural lesson as the wheel-handler regression: runtime
metadata needed by the host must be a queryable scene/data property, never a
reload key. It is also why surface-level harnesses must drive the operation in
the plugin's real fire-and-forget shape. `test/quickjs/ui_probe.ml` now installs
an exporter hook, invokes the toolbar callback whose handler calls
`void logseq.UI.exportSurfacePng('main', 'probe.png')`, verifies that the hook
receives exactly that plugin/surface/filename triple, and verifies that the
runtime remains current and error-free. The plugin additionally catches and logs
export rejection so a future platform export failure cannot become an unhandled
rejection that kills the runtime; this is defense in depth, not the root fix.

Destination decision: upstream mark-map uses the browser download flow for PNG
(and SVG). The native host's normal save-file dialog is the equivalent host-owned
destination, so export does not write into graph assets. SVG was initially left
unimplemented because the retained scene lowers text to glyph bitmaps; the later
round-14 solution does not invert that scene and instead serializes the typed
declarative canvas tree directly.

Validation: `cd deps/ui && eval $(opam env) && dune build` green;
`ocaml_host/host_requests_test.exe` green, including a direct retained-store
regression for accessibility-identifier surface lookup;
`deps/ui/scripts/check-quickjs-sdk.sh` green, including the new fire-and-forget
export probe. Device verification of the actual save dialog and pixels remains
pending because this pass is harness-level.

## 2026-12-04 — export work inherited the QuickJS activation wall clock

Device repro at the post-round-13 build: Save as PNG opened the native save
dialog, the chosen file was a valid correct PNG, and immediately afterwards the
popup closed with `invoke end (Resource_limit)` followed by
`runtime closed: Resource_limit`.

The modal dialog was not invoked synchronously by `exportSurfacePng`; native
`download-binary` is a queued host operation. The ordering was still fatal.
`Host_export_png.render` re-layouted, repainted, rasterized, cropped,
unpremultiplied and PNG-encoded inside the broker service path. Even after the
operation enqueued its download request, the frame loop drained host requests
before the pending QuickJS activation had necessarily been pumped to completion.
The modal save dialog therefore ran while that activation's 10-second wall-clock
deadline was still live. When JavaScript re-entered after rasterization and user
decision time, the C deadline check observed `monotonic() >= wall_deadline`,
classified the activation as `Resource_limit`, and the existing fatal-invocation
policy closed the runtime. The thread-CPU 0.1-second runaway guard was not the
important budget here; user/host wait time was the wall-clock problem.

The root fix is not to make `Resource_limit` non-fatal. Invocation errors still
close runtimes; the export invocation must simply not include export execution.
PNG and SVG export now use a narrow two-phase lifetime: the broker performs cheap
ownership/filename validation and captures immutable inputs inside the invocation;
the host returns a deferred operation closure; the broker stores that closure in
the invocation retire hooks; `Quickjs_runtime.finish` runs those hooks only after
`native_stop`; and native code timer-defers actual rasterization/serialization
before enqueueing the normal binary download. Rasterization, serialization and
save-dialog wait time are therefore outside the measured activation rather than
discounted after the fact.

SVG export was added as wire operation 55 and
`logseq.UI.exportSurfaceSvg(surfaceKey, filename)`. It serializes the first typed
canvas in the plugin-owned declarative tree instead of reversing the retained
raster scene. Move/line/cubic commands, positions, scale, stroke width/color,
container boxes, circles, opacity, text content and font size/weight/family/color
are vector SVG data. Fidelity limits are documented in
`ocaml_host/host_export_svg.ml`: viewer-side text shaping/wrapping/fallback can
differ from the host text engine, KaTeX and host-native controls are
approximations, and `asset:` image references remain references rather than
embedded bytes.

Harness evidence: `ocaml_host/host_export_svg_test.exe` verifies SVG viewport,
clipping, escaping, typed path serialization, viewport transform, scaled stroke
and scaled font output. The QuickJS UI probe fire-and-forgets both export methods;
its hooks record receipt only when the post-invocation operation closures execute,
then verifies the runtime remains current and error-free.
`cd deps/ui && eval $(opam env) && dune build` and
`deps/ui/scripts/check-quickjs-sdk.sh` are green. Device verification of this
exact post-export lifetime fix remains pending.
||||||| 94c8bb327a

## Portable themes — data validation is the runtime (2026-12-05)

The first theme port exposed the central inversion from executable plugins:
there is no activation script to debug, so malformed input either becomes a
deterministic document error before installation or becomes silent visual
drift. The implementation therefore keeps the typed document validator ahead
of package storage: unknown token paths, arbitrary CSS strings, unsupported
units, escaping asset paths and reference cycles are hard errors before a
generation enters the catalog. Compilation resolves closed references and
mixes into concrete colors, then activation swaps one immutable snapshot
generation rather than mutating variables piecemeal.

Two integration traps mattered. First, source palette variables are normally
stylesheet-owned and deliberately filtered from application token overrides;
portable themes are the single audited exception, so their palette overrides
travel in a separate snapshot field instead of weakening ownership for every
snapshot. Web also has to remove stale inline palette properties when a theme
is cleared — applying the built-in snapshot alone cannot undo properties that
the built-in generation intentionally does not mention. Second, hot reload
must treat theme updates transactionally: invalid replacement documents leave
the last valid installed generation visible, while valid replacements install
a fresh generation and reapply it only after validation and compilation both
succeed.

The Night Owl package is the first end-to-end acceptance case. Its light and
dark modes are sparse overlays over shared typography/layout values, and the
exact document is duplicated as a validator regression fixture so grammar or
compiler drift fails before the demo package does.
