# Cross Platform Plugin System

## Problem

Logseq needs one plugin system that works on the web app, the native desktop
application, and mobile, sharing a single plugin artifact and a single public
API contract. The legacy plugin runtime is browser-only: plugins execute in
iframes or shadow-DOM sandboxes and extend the UI by injecting HTML/CSS into a
shared DOM (`libs/src/LSPlugin.core.ts`, `libs/src/LSPlugin.shadow.ts`). The
native desktop renderer is self-drawn LUI with no DOM; mobile (SwiftUI/Compose)
has no plugin support at all.

The legacy sandbox is not a security boundary in practice. 216 of 647 scanned
marketplace plugin repositories call `window.top.document` or
`parent.document` directly, including most high-download plugins; 316 of 650
marketplace packages are `effect` plugins with host-level capabilities. Network
access is ambient, so any plugin can exfiltrate graph content.

A marketplace-wide source scan (647 cloned repositories, statistics filtered
to the 149 `supportsDB` packages) shows that 76% of DB plugins and 97% of
downloads depend on DOM UI injection. Portable UI is therefore the central
design problem; data-API compatibility is comparatively easy. Only DB-graph
plugins are in scope; file-graph plugins are not considered.

## Proposal

Adopt a single-track portable plugin system. One plugin artifact (a single
DOM-free JavaScript module plus a declarative manifest) executes on every
platform through the same typed broker protocol, with no WebView, no fake DOM,
and no CSS/HTML injection on any platform, including the web build. There is
no legacy transition track: the iframe runtime is not part of the target
architecture.

### Execution

- native desktop and mobile: QuickJS C embedding per plugin, using the merged
  typed bridge (`deps/ui/quickjs/quickjs_runtime.ml`,
  `deps/ui/src/contracts/plugin_protocol.ml`,
  `deps/ui/src/shared/plugin_broker.ml`, `deps/ui/native/plugin_runner.ml`).
- web app and Electron: the same QuickJS engine compiled to WASM running in a
  Web Worker, executing the same artifact and the same protocol, so plugin
  authors maintain exactly one artifact.
- One JavaScript engine family (upstream Bellard QuickJS) everywhere; engine
  versions and enabled language features are pinned identically across
  platforms.

### SDK

A new DOM-free SDK (v2) replacing `@logseq/libs` for portable plugins:

- Class-based plugins (`onLoad`/`onUnload`), capability objects
  (`editor`/`graph`/`ui`/`events`/`net`/`storage`), typed domain objects
  (Block/Page/Property) rather than generic database proxies, modeled on the
  Thymer plugin SDK's semantic shape.
- Method naming follows the legacy API where semantics match
  (`getBlock`/`updateBlock`/`insertAtEditingCursor`/...), so logic-only
  plugins mostly need a rebuild, not a rewrite. All DB-specific APIs
  (tags/properties/recycle/bin/templates/icons) are preserved regardless of
  current marketplace usage frequency.
- Deletion is decided by semantics, never by usage frequency:
  - platform concepts that do not exist are not ported (`Git.*`,
    `DB.getFileContent`/`setFileContent` on DB graphs; windowing verbs such as
    `relaunch`/`quit`/`setFullScreen` become platform-gated or disappear);
  - dangerous semantics are removed however popular: plugin-supplied block
    UUIDs (`customUUID` breaks uniqueness and sync-conflict semantics; bulk
    import uses a reviewed upsert API instead), `getStateFromStore`/
    `setStateFromStore` (internal-state escape), `invokeExternalPlugin`/
    `getExternalPlugin` (live cross-plugin object references);
  - DOM concepts do not enter the API: selectors, element rectangles, pixel
    cursor coordinates, slot ids, React/DOM renderers. Logical replacements:
    cursor = block + text offset; positioning = declarative anchors.
  - query surface converges on `datascriptQuery` with typed inputs/outputs
    plus a future high-level semantic query; `DB.q` and `customQuery` are not
    ported. Query execution budgets are explicitly deferred (user decision
    2026-12-03) and are not part of this system.

### UI contributions

Two layers:

1. Semantic chrome contributions rendered natively by the host: toolbar
   items, command palette entries, slash commands, block/highlight context
   menus, sidebar items and widgets, status bar items, settings forms
   (schema-driven), panels. Plugins supply labels, icons, data and callback
   identities; the host owns the pixels.
2. Custom rendering regions (widgets, panels, macro renderers) with two
   escalating forms:
   - a typed declarative UI tree composed of host-owned widgets (text,
     buttons, lists, tables, inputs, chart containers), with events returned
     as opaque callback identities routed through the broker;
   - a typed 2D drawing surface (lines/rects/text/paths as data commands) for
     custom visualizations such as calendars, mind maps and heatmaps,
     implemented natively in the LUI rendering pipeline and mapped to canvas
     on web.

Deep host-modifying plugins (global input interception, replacement of host
navigation chrome such as tabs/vim-style plugins) are not supported by these
extension points in v1 and require explicitly designed future extension
points rather than a return to DOM access.

### Themes

Themes no longer depend on CSS on any platform, including web. A theme is a
declarative semantic-token document (named color/typography/spacing/radius
values) consumed natively by LUI per platform. Structural restyling plugins
(e.g. bullet threading) are served by host-owned semantic style points
(component-level tokens such as thread line color/width), not by arbitrary
style injection.

### Distribution and lifecycle

- Plugins install from the marketplace over HTTPS without restarting the
  host: download bundle, verify integrity, persist under a per-plugin storage
  root, create a fresh QuickJS runtime, evaluate the module, activate
  registrations. Unload closes the runtime, invalidates callback identities,
  removes UI contributions and subscriptions, and cancels in-flight
  invocations. Uninstall never rolls back graph data the plugin already
  wrote; in-flight operations are cancelled.
- Updates follow the same hot path; generations invalidate stale callbacks.

### Security model

- The manifest declares capabilities: `graph:read`, `graph:write`, `editor`,
  `net` with per-domain allowlists, `storage` (per-plugin namespace with
  quota). Consent is shown at install time; the broker enforces at runtime.
  Network access exists only through the net capability; there is no ambient
  network in the engine.
- Per-plugin QuickJS runtime with heap/stack limits, interrupt budget,
  bounded messages/nodes/depth/calls (already implemented in the merged
  bridge). Writes execute through the closed mutation vocabulary, never
  arbitrary transactions.
- Marketplace review and signing remain a second line of defense, not the
  primary boundary.
- On mobile the pure-interpreter engine plus capability mediation keeps
  plugins inside platform store rules.

### Testing

- Protocol/broker/runtime unit tests in OCaml (capability denial, stale
  contexts, resource limits, unload invalidation, mutation correctness).
- Golden plugin fixtures: minimal JS plugins exercised end-to-end through the
  real QuickJS runtime in native tests.
- Reference plugin ports (below) serve as acceptance evidence per platform.

### Reference implementations

- Port the top ten DB plugins (by marketplace downloads), starting with
  journals-calendar, tabs, mark-map as declarative-UI/drawing-surface probes.
- Port the top three DB themes to the semantic token format.
- A new AI assistant plugin: chat with the graph, accepts selected blocks as
  context, answers questions in a chat panel.

### Challenge log

Implementation challenges discovered while building and porting (unattractive
default widget rendering, UI bugs, memory footprint, crashes, lifecycle
leaks) must be recorded as they are found in
`docs/agent-guide/proposed/architecture/2026-12-03-plugin-system-challenge-log.md`
with reproduction evidence and resolution, and linked from pull requests.

## Alternatives considered

### Dual-track: keep the iframe runtime permanently on web/Electron

Rejected by the user (2026-12-03): plugin authors would have no incentive to
migrate, the portable track would never grow, security stays split, and two
runtimes/SDKs must be maintained forever. The web transition-period variant of
this alternative was also rejected explicitly ("不要 web 过渡期").

### WebView-based plugin host on native

Rejected previously (ADR 2026-11-14): keeps DOM in the portability contract
and carries per-plugin web content costs.

### Full-fidelity compat: run existing iframe bundles unchanged

Rejected: impossible without a DOM, and the security properties of the legacy
model are unacceptable. The compatibility target is source-level API
compatibility after rebundling against SDK v2.

## Acceptance criteria

- A plugin built once as a single artifact installs and runs on native
  desktop and web without modification and without restarting the host.
- Install, update, disable, and uninstall are hot operations; unload
  invalidates callbacks and removes contributions.
- Capabilities are enforced by the broker; denied operations fail with typed
  errors, never fake success.
- No plugin UI path involves HTML, DOM, CSS injection, or a WebView on any
  platform.
- Top-ten reference plugin ports and top-three reference themes run on the
  new system; the AI assistant plugin supports graph chat with selected
  blocks as context.
- The challenge log exists and records real implementation findings.

## Risks

- The declarative UI tree and drawing surface may not cover complex plugin
  UIs (calendar grids, drag-and-drop boards). Mitigation: prototype with
  journals-calendar and kanban first; escalate honestly where v1 falls short.
- Ecosystem migration friction: UI-heavy plugins must be rewritten. Most
  plugins pin ancient SDK versions and rebundle rarely, so the rebuild cost
  is real but bounded.
- QuickJS WASM on web is unproven in this codebase; engine parity with the
  native pin must be verified.
- Unload cleanliness (in-flight writes, pending net requests) can leak
  resources or corrupt ordering; lifecycle tests are required acceptance
  evidence.
- Query execution is unbudgeted in v1 by explicit user decision; a plugin can
  submit expensive Datalog. This is accepted temporary risk, recorded for
  revisit.

## Questions

All questions were answered explicitly by the user in the planning session
on 2026-12-03:

- Single-track or dual-track? — Single-track only, no web transition period.
- Do themes keep CSS anywhere? — No; themes must not depend on CSS.
- Should zero-usage APIs be deleted? — No; deletion is decided by semantics,
  and DB-specific APIs are kept regardless of usage frequency.
- Are query execution budgets part of v1? — No, explicitly deferred.
- Must plugins be limited to host-provided components? — Semantic chrome yes;
  custom regions escalate from typed UI trees to a typed 2D drawing surface;
  host-modifying plugins are out of v1 scope.
- Can install be restartless? — Yes; hot install/unload is a core design
  requirement on native and mobile.
