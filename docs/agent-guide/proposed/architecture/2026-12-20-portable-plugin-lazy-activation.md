# Portable plugin lazy activation

Status: proposed
Date: 2026-12-20
Refines: `2026-12-03-cross-platform-plugin-system.md`

## Problem

The current native lifecycle treats installation, contribution registration, activation, and surface rendering as one operation. `Plugin_packages.autoload` scans the package store and then calls `load_all` for every enabled package. Each non-theme load creates a fresh QuickJS runtime and evaluates the plugin bundle.

The host cannot lazily activate the current contributions because they exist only after JavaScript runs. `Register_chrome` is accepted only while the plugin session is in its registration phase. The left sidebar then renders the registered in-memory callbacks through `Plugin_host.portable_chrome_items`. Before activation there is no typed representation of a toolbar item, command palette entry, shortcut, editor command, surface, or settings schema.

This design has three costs:

1. Startup pays for every enabled plugin, including plugins the user never opens.
2. A lazy host cannot replay the user's first action because the action's contribution key does not exist before execution.
3. Surface construction, runtime activation, and runtime lifetime share one lifecycle. The current SDK serializes the initial tree when a surface is registered and serializes updates for every bound surface, even when the surface is hidden.

## Measured cost

A Linux release-profile measurement used an empty Demo graph, host plus db-worker RSS, and the median of five samples. The no-plugin baseline was about 247 MB.

| State | Delta from baseline |
| --- | ---: |
| Web Clipper, Kanban, and Calendar installed but never opened | +6.4 MB |
| All three opened | +14.8 MB |

The 6.4 MB figure is not three independent per-plugin costs. The first plugin pays shared QuickJS and broker initialization that later plugins reuse. It still proves that enabled but unused plugins have a nonzero startup cost. The measurement does not show what happens with dozens of plugins, so the design must not assume linear growth. It only needs to remove the avoidable work.

## Proposal

Adopt manifest-driven lazy activation for non-theme portable plugins. Installing or enabling a plugin must not execute its JavaScript. The host scans the manifest, builds a typed catalog of contributions, and creates the QuickJS runtime only when a declared activation trigger occurs.

The manifest becomes the authoritative source for host-visible contributions. Runtime API calls bind callbacks and implementations to those declared contributions. They no longer create host-visible chrome entries or surfaces by themselves.

When a plugin surface becomes hidden, the host may destroy its surface tree. Hiding or destroying a surface does not unload the runtime. Runtime unload remains tied to disable, uninstall, update, crash handling, reload, explicit stop, or application shutdown.

This ADR covers non-theme QuickJS packages in the plugin package store. Themes keep their existing lifecycle. Built-in webview island plugins already use static manifest registration and keep their existing mount lifecycle; their asset ownership remains part of the shared conflict catalog.

## Domain model

Runtime lifecycle and surface lifecycle are separate state machines.

### Runtime lifecycle

The runtime states are `Cataloged`, `Activating`, `Ready`, and `Failed`.

- **Cataloged**: the host has a validated manifest and a typed catalog. No plugin JavaScript has run. No QuickJS runtime exists.
- **Activating**: the host creates the runtime, evaluates the bundle, and runs plugin initialization. The trigger that caused activation and any later accepted triggers are retained under the trigger rules below.
- **Ready**: initialization completed. The runtime can receive invocations and events.
- **Failed**: activation or initialization failed. Pending triggers are dropped with the activation error. The manager shows the error. The next explicit user trigger may retry. A changed package stamp returns the package to Cataloged.

The transitions are explicit:

- `Cataloged` plus an activation trigger becomes `Activating`.
- successful activation becomes `Ready`.
- failed activation becomes `Failed`.
- `Failed` plus an explicit user trigger becomes `Activating` again.
- `Ready` plus disable, uninstall, update, reload, crash handling, explicit stop, or application shutdown unloads the runtime.
- unloading a still-enabled plugin returns it to `Cataloged` after every registration, callback identity, surface, network stream, and queued invocation is invalidated.

The manager shows whether a runtime is active and offers an explicit **Stop** action. Stop unloads the runtime but keeps the catalog entries. This gives the user a way to reclaim memory without disabling the plugin. A later trigger activates the plugin again.

Repeated activation of the same plugin is idempotent. A second trigger while Activating does not create another runtime. Discrete action invocations retain their keys and contexts in a FIFO queue bounded to 8 entries per plugin. A full queue drops the newest invocation and records a diagnostic. Surface visibility invocations are level-triggered and coalesce to the latest requested visibility. Renderer visibility does not queue individual occurrences. The host recomputes visible renderer slots after activation. Activation events coalesce to the latest payload for each event kind. Lifecycle state is scoped to one package generation. An update or local file change creates a new generation.

### Surface lifecycle

```text
Declared → Materialized ↔ Destroyed
```

- **Declared**: the manifest describes the surface. The host can show a loading placeholder.
- **Materialized**: the host has accepted a live UI tree for the surface.
- **Destroyed**: the host has released the surface tree and its rendering resources.

Visibility controls the transition between Materialized and Destroyed. The host sends surface visibility events to the Ready runtime. A declared surface has one implementation mode for one runtime generation:

- **Reactive**: registration supplies a view factory. The SDK invokes the factory and serializes the tree only while the surface is visible. A state write to a hidden surface marks the surface dirty without serializing its tree.
- **Imperative**: registration does not supply a view factory. The plugin uses `setTree`. The SDK stores the latest tree for a hidden surface without serializing it and serializes only the latest tree when the surface becomes visible. Reactive mode is the default for expensive trees because the factory itself does not run while hidden.

A visible surface renders its dirty tree on the next visibility event or state flush. When a surface is hidden, the host may either retain its tree or destroy it. The host does not destroy the accepted tree of a visible surface except when the surface closes, the plugin unloads, or the surface enters an error state. Destroying a surface does not change the runtime state. The next visible use materializes the surface again without running plugin initialization again.

## Manifest contract

Add four top-level manifest fields: `chrome`, `commands`, `surfaces`, and `activation`. Keep the existing top-level `settings`, `renderers`, and `assetTypes` fields.

```json
{
  "id": "task-kanban",
  "name": "Task Kanban",
  "version": "0.1.0",
  "main": "main.mjs",
  "capabilities": ["editor-command", "editor-read", "graph-read", "db-query", "graph-write"],
  "chrome": [
    {
      "kind": "toolbar",
      "key": "open",
      "label": "Open task kanban",
      "icon": "layout-kanban",
      "surface": "main"
    },
    {
      "kind": "command-palette",
      "key": "open",
      "label": "Task Kanban: open board",
      "surface": "main"
    }
  ],
  "surfaces": [
    {
      "key": "main",
      "kind": "popup",
      "title": "Task Kanban",
      "chrome": "framed",
      "width": 0.7,
      "height": 0.8
    }
  ],
  "activation": {
    "startup": false,
    "events": []
  }
}
```

`chrome` entries use the existing wire kinds: `toolbar`, `shortcut`, `command-palette`, and `block-context-menu`. Optional fields mirror the existing descriptor: `binding`, `icon`, `text`, and `flip`. The optional `surface` field names a declared surface that the host opens as a loading surface when that chrome entry is invoked.

`commands` entries declare editor commands with the existing `key` and `label` shape. These entries appear in slash or autocomplete UI before activation. Selecting one activates the plugin and replays the command invocation.

`surfaces` entries use the existing surface kinds `panel` and `popup` and the existing chrome values `framed` and `frameless`. `width` and `height` remain optional viewport fractions.

Manifest validation parses `settings` into typed settings entries. It also rejects a contribution whose required capabilities are absent, using the same capability rules as the broker. An activation event carries the same capability requirements as its runtime subscription; in particular, `db` requires `graph-read` and `db-query`.

`activation.startup` defaults to `false`. `activation.events` may contain only host event names that can activate a plugin: `graph`, `db`, `theme`, and `settings`. Runtime event subscription remains dynamic. The manifest list means that the plugin wants activation even when the user has not opened a surface. `activation.startup: true` or a non-empty `activation.events` requires the `background` capability. Invocation through visible chrome, editor commands, visible renderers, or asset operations does not require that capability.

Chrome entries and editor commands from different plugins can coexist because the host knows their owners. Identical shortcut bindings conflict. Renderer tokens conflict when two exact tokens are equal or when either prefix token is a prefix of the other. Owned asset types conflict when they claim the same extension. One token or type can have only one implementation. The catalog marks the conflicting contribution disabled for every owner and shows every owner in the manager. The user can explicitly choose one owner. The host persists that choice across restarts while the conflicting owner set is unchanged.

A non-theme manifest is invalid when it has no activation path. A valid activation path is at least one chrome entry, editor command, renderer, owned asset type, activation event, or `activation.startup: true`. Unknown fields, duplicate `(kind, key)` chrome pairs, duplicate editor command keys, duplicate surface keys, dangling surface references, and malformed bindings remain hard manifest errors.

## Registration semantics

The manifest owns the host-visible catalog. SDK registration becomes key-based binding: runtime calls supply implementations, not host-visible metadata. Passing labels, icons, shortcuts, surface geometry, or settings schema through runtime registration would create a second source of truth.

Chrome keys are namespaced by kind. A plugin can reuse `open` for its toolbar, palette, and shortcut entries without collision; only duplicate keys inside the same chrome kind are invalid. Editor commands use a separate key namespace.

The key-based forms are:

- `logseq.App.registerToolbarItem(key, callback)` binds a declared `toolbar` key.
- `logseq.App.registerCommandPalette(key, callback)` binds a declared `command-palette` key.
- `logseq.App.registerShortcut(key, callback)` binds a declared `shortcut` key.
- block context menu registration binds a declared `block-context-menu` key.
- `logseq.Commands.registerEditorCommand(key, callback)` binds a declared editor command key.
- `logseq.UI.panel(key, view?)` and `logseq.UI.popup(key, view?)` bind an implementation for a declared surface key. Omitting `view` selects the imperative mode.

`logseq.useSettingsSchema` is removed. The manifest `settings` array is the only schema. `getSettings` and setting updates continue to use the host-managed values produced from that schema.

A runtime registration for an undeclared key fails activation. Every chrome key without a surface link, every editor command key, and every surface key must bind an implementation during initialization. A surface-linked chrome key may omit its callback because host-owned visibility is already a complete implementation. Every declared activation event must have a matching event subscription during initialization. A missing required binding or subscription also fails activation. A surface implementation is either a reactive view factory or an imperative registration without a factory. One surface key cannot use both modes in one runtime generation. Binding either mode does not invoke a factory or serialize a UI tree. Visibility events control when the SDK renders or pushes the tree. The portable plugin system is still pre-release, so no dynamic-registration compatibility path is kept.

A manifest with `renderers` must subscribe to `macro-render` during initialization. Renderer slots are ephemeral host-generated keys, so they are not listed in `surfaces`. A renderer uses `setTree` imperatively for its leased slots. The same visibility rules apply: hidden or unmounted slots do not serialize replacement trees.

This split gives the host one source of truth before execution and prevents a plugin from changing host chrome after activation unless the manifest changes.

## Developer experience

Static declarations must not make the plugin inner loop slower or more fragile. The implementation must ship these tools with the lifecycle change:

1. `logseq plugin validate` validates a package directory with the same manifest parser, capability rules, and contribution limits used by the host. It reports stable error codes before installation or activation.
2. The plugin build validates the manifest and can generate TypeScript unions for chrome keys, editor command keys, surface keys, settings keys, and activation events. Typed registration calls reject misspelled keys at compile time. Plain JavaScript packages still receive the same runtime validation.
3. Activation errors name the missing or undeclared key, its contribution kind, and the owning manifest field. A mismatch is a development error with a precise diagnostic, not a generic initialization failure.
4. Local package reload re-scans only the changed package. It does not restart the application or invalidate unrelated plugin runtimes.
5. A JSON schema for editors describes the manifest fields and enum values. The host validator remains authoritative.

Version 1 does not support conditional chrome registration. Conditional behavior belongs inside the invoked callback or surface. A plugin can show an unavailable-state explanation there. This keeps the host catalog complete and avoids a second dynamic registration model.

## Activation triggers

The host activates a Cataloged plugin on the first of these events:

1. The user invokes one of its static toolbar, command palette, shortcut, or block context menu entries.
2. The user selects one of its editor commands in slash or autocomplete UI.
3. A block macro or renderer token owned by the plugin becomes visible.
4. The user opens or creates an asset type owned by the plugin.
5. A host event listed in `activation.events` occurs.
6. The plugin declares `activation.startup: true`. The host starts it after the first frame, when the host can supply a valid invocation context.

A renderer must not activate because a hidden block exists somewhere in the graph. The host activates it when the owning block is mounted or becomes visible in the current view. This preserves viewport-driven loading and avoids a full-graph scan.

Changing settings in the manager persists the value. It activates an inactive plugin only when that plugin declares `settings` in `activation.events`. If the plugin is already Ready, the normal settings event is delivered whether or not the manifest uses it as an activation event.

## Invocation semantics

Activation must preserve the original action. A trigger is a typed value, not only a plugin id. It contains the trigger kind, contribution key when one exists, invocation payload, captured context, and package generation. Renderer triggers carry the slot, macro name, arguments, and block UUID. Asset triggers carry the asset type and operation. Host event triggers carry the event payload.

A plugin shortcut activation consumes the key event synchronously. It never falls through to text input or another handler while the plugin activates. For editor-facing chrome triggers, the host captures selection synchronously before showing any surface. It still drains pending editor input before invoking the plugin. The activation completion replays the original key with that captured context.

Editor command activation captures the autocomplete trigger position, caret, selection, block identity, and editor generation before activation. The host revalidates that invocation context before replaying the command. A changed block, editor generation, focus owner, or composition state makes the invocation stale and cancels it without writing. The first activation must present a non-destructive loading affordance because there is no declared surface for most editor commands.

If a chrome entry references a surface, toolbar invocation toggles that surface and the other chrome kinds ensure that it is visible. The host opens a hidden declared surface immediately with a host-owned loading state. A surface-linked chrome callback is replayed only for a request whose final visibility is visible. Hiding is reported through surface visibility events rather than through another chrome callback. The plugin does not control that placeholder. Closing the placeholder before activation completes cancels its pending invocation. It does not interrupt runtime evaluation that already started. If activation completes after that close, the host does not reopen the surface or materialize its tree. If the placeholder is still open when activation completes, the invocation replays and the surface can materialize normally. Activation failure replaces the placeholder with the plugin error and keeps the error available in the manager.

A trigger without a declared surface shows activation progress in the invoking control or in a transient host status. The user never has to guess whether the first activation started.

Visibility-triggered work is revalidated after activation. The host recomputes renderer invocations from the slots visible at activation completion. It drops an asset invocation when the asset operation is no longer current. Activation events describe state transitions, so the host replays only the latest payload for each declared event kind. The replay is delivered to the required subscription after initialization. The replay is not a complete event history. A plugin that depends on these events must read current state during initialization.

Triggers are deterministic:

- repeated activation of the same plugin creates at most one runtime
- discrete action invocations use the bounded FIFO queue
- surface visibility invocations coalesce to the latest requested visibility
- renderer visibility is recomputed instead of queued
- activation events coalesce to the latest payload for each kind
- host keyboard shortcuts always win over plugin shortcuts
- plugin shortcut conflicts disable the conflicting binding and are surfaced in the manager

## Performance rules

Lazy activation must not move startup cost into input latency or repeated linear scans.

The catalog is indexed when the package store is scanned. Lookup paths use indexes rather than walking every package:

- normalized shortcut binding to candidate owners, with modifiers sorted in one canonical order
- renderer token to owner or conflict, with exact tokens indexed by equality and prefix tokens indexed for prefix-overlap lookup
- asset extension to owner or conflict
- activation event kind to inactive interested plugins
- plugin id plus surface key to surface metadata

Startup cataloging reads manifests and package metadata. It does not read, hash, or evaluate plugin bundles. Catalog memory scales with declared contribution counts, not with bundle size.

Startup plugins run after the first frame and one at a time. A direct user trigger preempts queued startup activation. An event activation lookup only visits inactive plugins that declare that event kind. Renderer activation only examines blocks that the current view mounts or makes visible.

The first activation of the small fixture plugin on the Linux release reference build must show progress in the invoking control in the next rendered frame and reach Ready within 100 ms when the bundle is already on local disk. The host must let that progress frame render before evaluating the bundle. QuickJS interrupt and pump budgets remain active during activation so a large bundle cannot monopolize input handling. Larger bundles can exceed that runtime budget, but the host must still show progress immediately. The implementation must record activation duration, runtime memory, surface materialization count, and trigger queue drops as lifecycle probes.

## Security rules

The manifest parser is a security boundary because it runs before plugin JavaScript. Validation must be total, bounded, and shared with plugin tooling:

- the manifest is limited to 64 KiB and JSON nesting depth is limited to 16
- `chrome` has at most 64 total entries, `commands` at most 32, `surfaces` at most 16, `settings` at most 64 entries, `renderers` at most 16, and `assetTypes` at most 16
- key, label, binding, icon, surface, settings, renderer, and asset fields reuse the existing protocol validators and length limits
- labels and other single-line user-visible strings reject control characters
- icon names must resolve to the host icon registry
- unknown fields, duplicate object members, duplicate contribution keys, dangling references, malformed bindings, and invalid capability combinations are hard errors
- validation finishes before the host reads or executes the bundle

Static contributions must not widen capabilities silently. Chrome, editor commands, surfaces, and renderers require `editor-command`. Owned asset types require `assets`. Any passive activation through `activation.startup` or `activation.events` requires a new `background` capability. Install consent and the plugin manager must display that capability as background execution. Invocation through visible chrome, editor commands, visible renderers, or asset operations does not require `background`.

Conflict resolution must not create an ownership-hijacking path. Built-in host-owned asset types are reserved; a package-store plugin cannot override them. Identical shortcut bindings, renderer tokens, and asset extensions across enabled package-store plugins disable the conflicting contribution for every owner until the user resolves the conflict in the manager. The manager shows every conflicting owner. There is no sorted-order winner.

Updates must not bypass consent. The host computes a consent fingerprint from capabilities, network domains, `background` activation, renderer tokens, and owned asset types. When an update changes that fingerprint, the package remains Cataloged with a consent gate. No trigger activates it until the user accepts the new consent. An update that does not change the fingerprint follows the normal hot-update lifecycle.

## Runtime retention

A Ready runtime remains loaded when its surfaces close. Automatic unload on close would discard drafts, timers, queues, network streams, game state, and agent state without giving the plugin a semantic chance to persist them.

Version 1 does not include idle unloading. A later `suspend` feature must be opt-in and must require all of these conditions:

- the manifest declares that the plugin is suspendable
- no surface is visible
- no invocation or network stream is active
- no editor write is pending
- the plugin has a state persistence API
- the next activation restores that state

Runtimes are application-scoped in version 1. Switching graphs does not unload them. Graph data already uses contextual reads and writes, and stale graph objects fail coherence checks. A future graph-scoped plugin kind can introduce workspace-like unload semantics without changing the application-wide lifecycle.

Install, update, disable, uninstall, and reload remain hot operations:

- installing an enabled package creates only a Cataloged entry
- updating an inactive package replaces files and stays Cataloged
- updating a Ready package unloads the old runtime and reactivates the new package only because it was active before the update and its consent fingerprint is unchanged
- disabling or uninstalling unloads the runtime and removes the catalog entries
- activation failure never starts a retry loop

## Themes

Themes already follow the correct split. The package store can catalog theme metadata without a JavaScript runtime, compile the selected theme document, and apply only the active theme. This ADR does not change theme lifecycle.

## Migration sequence

Deliver the change in verifiable units:

1. Extend manifest parsing and validation with `chrome`, `commands`, `surfaces`, `activation`, contribution limits, capability checks, and the `background` capability. Add catalog types and tests.
2. Add `logseq plugin validate`, editor schema generation, and TypeScript key generation using the same contract. Validate the plugin demos with it.
3. Build the indexed package-store catalog from scanned manifests. Render toolbar, palette, shortcut, editor command, settings, and manager entries from the catalog. Add conflict detection and explicit conflict resolution.
4. Change the SDK to key-based registration, remove runtime settings-schema registration, and support the two surface implementation modes. Migrate the in-repo fixtures and plugin demos in the same wave.
5. Replace `Plugin_packages.autoload` with scan-only cataloging. Load only the active theme and permitted startup plugins.
6. Route every trigger through activation-aware invocation and replay the original key. Implement editor-command context capture and staleness cancellation.
7. Add loading, progress, and error placeholders for declared surfaces and controls.
8. Move renderer and asset activation to visibility or explicit open events.
9. Add surface visibility events. Change surface registration, imperative `setTree`, and reactive rendering so hidden surfaces stay dirty without serialization.
10. Add manager runtime state, the explicit **Stop** action, lifecycle probes, and release memory and activation-latency measurements.

Do not keep the old dynamic chrome registration path as a second lifecycle. The migration is coordinated inside the portable plugin system, and the plugin demos can move in the same wave.

## Alternatives considered

### Keep eager activation

Rejected. It preserves the current startup memory and startup latency cost. It also prevents precise trigger replay because the host cannot know contribution keys before execution.

### Execute once at install time to discover registrations

Rejected. Install-time discovery executes untrusted plugin code before the user enables or invokes the plugin. The result is non-deterministic, can perform network or graph effects during discovery, and can diverge from later runtime behavior. The manifest is a safer and simpler source of truth.

### Load all plugins after the first frame

Rejected. Delaying eager work improves perceived startup but does not remove the memory cost. The legacy web runtime already delays some plugin registration until after preboot, and that delay is not lazy activation.

### Unload the runtime whenever the surface closes

Rejected. It makes surface close destructive and changes plugin semantics. Surface trees can be destroyed without discarding runtime state.

### Share one QuickJS runtime across plugins

Rejected. Shared runtime state would weaken isolation, make unload unsafe, and turn one plugin crash into a multi-plugin failure. Lazy activation attacks the startup cost without giving up per-plugin ownership.

## Acceptance criteria

Acceptance requires behavior evidence, not only type checks:

- a package-store probe proves that autoloading three enabled plugins creates zero QuickJS runtimes
- `logseq plugin validate` rejects an oversized manifest, excess contribution counts, missing contribution capabilities, and passive activation without `background` before the bundle is read
- the validator and generated TypeScript keys catch an undeclared registration key before installation
- a toolbar probe proves that the first click activates exactly one runtime and replays the original key
- repeated clicks during activation create one runtime and replay each accepted trigger exactly once
- repeated surface toggles during activation coalesce to the final visibility request
- a full trigger queue drops the newest invocation and records a diagnostic
- many visible renderer slots during activation create one runtime and do not flood the invocation queue
- command palette, shortcut, block context menu, editor command, renderer, and asset triggers each activate their owner
- a shortcut activation consumes the original key event without falling through to editing
- a renderer plugin that does not subscribe to `macro-render` fails activation with a key-specific diagnostic
- an editor command invocation whose block, generation, focus owner, or composition state changed before activation completes cancels without writing
- conflicting shortcuts, renderer tokens, and asset extensions activate no owner until the user chooses one
- an update that changes the consent fingerprint does not activate until the user accepts the new consent
- settings edits do not activate an inactive plugin unless `settings` is a declared activation event and the plugin has the `background` capability
- closing a loading surface before activation completes cancels the pending invocation
- closing and reopening a surface does not rerun plugin initialization
- a state write or imperative `setTree` to a hidden surface does not serialize or push its tree
- the manager **Stop** action unloads the runtime, returns the plugin to Cataloged, and allows a later trigger to activate it again
- disable, uninstall, update, and crash paths invalidate callbacks and close surfaces
- a failing plugin shows the error in the manager and can retry after an explicit trigger
- the Linux release memory check shows three installed but unopened plugins within 0.5 MB of baseline, excluding measurement noise
- the first activation of the small fixture plugin shows progress in the next rendered frame and reaches Ready within 100 ms on the Linux release reference build

## Risks

- Static contribution declarations can drift from runtime registration expectations. Generated key types, local validation, strict activation errors, and same-wave fixture migration are required.
- Plugin activation latency can make the first click feel unresponsive. Declared surfaces and host-owned loading placeholders are part of the design, not polish.
- Background plugins can recreate eager loading when many plugins use `startup` or activation events. Install consent, activation reasons, runtime state, and the explicit **Stop** action must make that cost visible and controllable.
- Application-scoped runtimes can hold graph-specific references after graph switching. Existing stale-context checks must remain enforced, and documentation must tell plugin authors to re-read graph state on graph changes.
- Conditional chrome is outside version 1. Plugins that need unavailable states must show them after invocation, which is less direct than hiding a contribution.
- Memory savings apply only to plugins that were not activated. Once the user opens every plugin, total memory can match eager loading.

## References

- `deps/ui/native/plugin_packages.ml`: current scan and eager `load_all` lifecycle
- `deps/ui/src/shared/plugin_broker.ml`: registration-phase-only `Register_chrome`
- `deps/ui/src/sidebar/left_sidebar_view.ml`: toolbar rendering from live runtime registrations
- `docs/agent-guide/proposed/architecture/2026-12-03-cross-platform-plugin-system.md`: portable runtime, capability, and hot lifecycle baseline
