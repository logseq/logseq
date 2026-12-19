# Portable plugin lazy activation

Status: proposed
Date: 2026-12-20
Refines: `2026-12-03-cross-platform-plugin-system.md`

## Decision

Adopt manifest-driven lazy activation for non-theme portable plugins. Installing or enabling a plugin must not execute its JavaScript. The host scans the manifest, builds a typed catalog of contributions, and creates the QuickJS runtime only when a declared activation trigger occurs.

The manifest becomes the authoritative source for host-visible contributions. Runtime API calls bind callbacks and implementations to those declared contributions. They no longer create host-visible chrome entries or surfaces by themselves.

When a plugin surface becomes hidden, the host may destroy its surface tree. Hiding or destroying a surface does not unload the runtime. Runtime unload remains tied to disable, uninstall, update, crash handling, reload, or application shutdown.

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

## Domain model

Runtime lifecycle and surface lifecycle are separate state machines.

### Runtime lifecycle

```text
Cataloged → Activating → Ready → Unloaded
               ↓  ↑
             Failed
```

- **Cataloged**: the host has a validated manifest and a typed catalog. No plugin JavaScript has run. No QuickJS runtime exists.
- **Activating**: the host creates the runtime, evaluates the bundle, and runs plugin initialization. The trigger that caused activation and any later accepted triggers are retained under the trigger rules below.
- **Ready**: initialization completed. The runtime can receive invocations and events.
- **Failed**: activation or initialization failed. Pending triggers are dropped with the activation error. The manager shows the error. The next explicit user trigger may retry. A changed package stamp returns the package to Cataloged.
- **Unloaded**: the runtime is closed and every registration, callback identity, surface, network stream, and queued invocation is invalidated.

Repeated activation of the same plugin is idempotent. A second trigger while Activating does not create another runtime. Discrete user invocations retain their keys and contexts in a FIFO queue bounded to 8 entries per plugin. A full queue drops the newest invocation and records a diagnostic. Renderer visibility does not queue individual occurrences. The host recomputes visible renderer slots after activation. Activation events coalesce to the latest payload for each event kind. Lifecycle state is scoped to one package generation. An update or local file change creates a new generation.

### Surface lifecycle

```text
Declared → Materialized ↔ Destroyed
```

- **Declared**: the manifest describes the surface. The host can show a loading placeholder.
- **Materialized**: the host has accepted a live UI tree for the surface.
- **Destroyed**: the host has released the surface tree and its rendering resources.

Visibility controls the transition between Materialized and Destroyed. The host sends surface visibility events to the Ready runtime. The SDK serializes and pushes a surface tree only while that surface is visible. A state write to a hidden surface marks the surface dirty without serializing its tree. The next visible event renders the dirty surface. When a surface is hidden, the host may either retain its tree or destroy it. The host does not destroy the accepted tree of a visible surface except when the surface closes, the plugin unloads, or the surface enters an error state. Destroying a surface does not change the runtime state. The next visible use materializes the surface again without running plugin initialization again.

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

Manifest validation parses `settings` into typed settings entries. It also rejects a contribution whose required capabilities are absent, using the same capability rules as the broker.

`activation.startup` defaults to `false`. `activation.events` may contain only host event names that can activate a plugin: `graph`, `db`, `theme`, and `settings`. Runtime event subscription remains dynamic. The manifest list means that the plugin wants activation even when the user has not opened a surface.

The catalog resolves cross-plugin conflicts deterministically in sorted plugin-id order. Chrome entries and editor commands from different plugins can coexist because the host knows their owners. Identical shortcut bindings conflict. Renderer tokens and owned asset types also conflict because one token or type can have only one implementation. The catalog chooses the sorted-first owner, marks the conflict, and shows it in the manager.

A non-theme manifest is invalid when it has no activation path. A valid activation path is at least one chrome entry, editor command, renderer, owned asset type, activation event, or `activation.startup: true`. Unknown fields, duplicate `(kind, key)` chrome pairs, duplicate editor command keys, duplicate surface keys, dangling surface references, and malformed bindings remain hard manifest errors.

## Registration semantics

The manifest owns the host-visible catalog. SDK registration becomes key-based binding: runtime calls supply implementations, not host-visible metadata. Passing labels, icons, shortcuts, surface geometry, or settings schema through runtime registration would create a second source of truth.

The key-based forms are:

- `logseq.App.registerToolbarItem(key, callback)` binds a declared `toolbar` key.
- `logseq.App.registerCommandPalette(key, callback)` binds a declared `command-palette` key.
- `logseq.App.registerShortcut(key, callback)` binds a declared `shortcut` key.
- block context menu registration binds a declared `block-context-menu` key.
- `logseq.Commands.registerEditorCommand(key, callback)` binds a declared editor command key.
- `logseq.UI.panel(key, view)` and popup creation bind an implementation for a declared surface key.

`logseq.useSettingsSchema` is removed. The manifest `settings` array is the only schema. `getSettings` and setting updates continue to use the host-managed values produced from that schema.

A runtime registration for an undeclared key fails activation. Every declared chrome key, editor command key, and surface key must bind a callback during initialization. Every declared activation event must have a matching event subscription during initialization. A missing binding or subscription also fails activation. Binding a surface implementation does not invoke its view factory or serialize its UI tree. Visibility events control when the SDK invokes the factory and pushes the resulting tree. The optional no-view surface form is removed so every surface has one construction path. `setTree` can still replace a tree imperatively after initial materialization. When the surface is hidden, the host records the replacement without materializing it. The portable plugin system is still pre-release, so no dynamic-registration compatibility path is kept.

This split gives the host one source of truth before execution and prevents a plugin from changing host chrome after activation unless the manifest changes.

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

For editor-facing chrome triggers, the host captures selection synchronously before showing any surface. It still drains pending editor input before invoking the plugin. The activation completion replays the original key with that captured context.

Editor command activation captures the autocomplete trigger position, caret, selection, block identity, and editor generation before activation. The host revalidates that invocation context before replaying the command. A changed block, editor generation, focus owner, or composition state makes the invocation stale and cancels it without writing. The first activation must present a non-destructive loading affordance because there is no declared surface for most editor commands.

If a chrome entry references a surface, the host opens the declared surface immediately with a host-owned loading state. The plugin does not control that placeholder. Closing the placeholder before activation completes cancels its pending invocation. It does not interrupt runtime evaluation that already started. When the runtime is Ready, the surface remains hidden and no tree is materialized. Activation failure replaces the placeholder with the plugin error and keeps the error available in the manager.

A trigger without a declared surface shows activation progress in the invoking control or in a transient host status. The user never has to guess whether the first activation started.

Visibility-triggered work is revalidated after activation. The host recomputes renderer invocations from the slots visible at activation completion. It drops an asset invocation when the asset operation is no longer current. Activation events describe state transitions, so the host replays only the latest payload for each declared event kind. The replay is delivered to the required subscription after initialization. The replay is not a complete event history. A plugin that depends on these events must read current state during initialization.

Triggers are deterministic:

- repeated activation of the same plugin creates at most one runtime
- discrete user invocations use the bounded FIFO queue
- renderer visibility is recomputed instead of queued
- activation events coalesce to the latest payload for each kind
- host keyboard shortcuts always win over plugin shortcuts
- plugin shortcut conflicts are resolved in sorted plugin-id order and surfaced in the manager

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
- updating a Ready package unloads the old runtime and reactivates the new package only because it was active before the update
- disabling or uninstalling unloads the runtime and removes the catalog entries
- activation failure never starts a retry loop

## Themes

Themes already follow the correct split. The package store can catalog theme metadata without a JavaScript runtime, compile the selected theme document, and apply only the active theme. This ADR does not change theme lifecycle.

## Migration sequence

Deliver the change in verifiable units:

1. Extend manifest parsing and validation with `chrome`, `commands`, `surfaces`, and `activation`. Add catalog types and tests.
2. Build the package-store catalog from scanned manifests. Render toolbar, palette, shortcut, editor command, settings, and manager entries from the catalog.
3. Change the SDK to key-based registration and remove runtime settings-schema registration. Migrate the in-repo fixtures and plugin demos in the same wave.
4. Replace `Plugin_packages.autoload` with scan-only cataloging. Load only the active theme and explicit startup plugins.
5. Route every trigger through activation-aware invocation and replay the original key.
6. Add loading and error placeholders for declared surfaces.
7. Move renderer and asset activation to visibility or explicit open events.
8. Add surface visibility events. Change surface registration and reactive rendering so hidden surfaces stay dirty without serialization.
9. Add lifecycle probes and release-memory measurements.

Do not keep the old dynamic chrome registration path as a second lifecycle. The migration is coordinated inside the portable plugin system, and the plugin demos can move in the same wave.

## Verification

Acceptance requires behavior evidence, not only type checks:

- a package-store probe proves that autoloading three enabled plugins creates zero QuickJS runtimes
- a toolbar probe proves that the first click activates exactly one runtime and replays the original key
- repeated clicks during activation create one runtime and replay each accepted trigger exactly once
- many visible renderer slots during activation create one runtime and do not flood the invocation queue
- command palette, shortcut, block context menu, editor command, renderer, and asset triggers each activate their owner
- settings edits do not activate an inactive plugin unless `settings` is a declared activation event
- closing a loading surface before activation completes cancels the pending invocation
- closing and reopening a surface does not rerun plugin initialization
- a state write to a hidden surface does not serialize or push its tree
- disable, uninstall, update, and crash paths invalidate callbacks and close surfaces
- a failing plugin shows the error in the manager and can retry after an explicit trigger
- the Linux release memory check shows three installed but unopened plugins within 0.5 MB of baseline, excluding measurement noise
- the first activation of a small plugin shows surface or control progress quickly enough that the action does not feel lost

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

## Risks

- Static contribution declarations can drift from runtime registration expectations. Strict key checking and SDK validation are required.
- Plugin activation latency can make the first click feel unresponsive. Declared surfaces and host-owned loading placeholders are part of the design, not polish.
- Background plugins can misuse `startup` and recreate eager loading. The plugin manager should show activation reason and make startup plugins visible.
- Application-scoped runtimes can hold graph-specific references after graph switching. Existing stale-context checks must remain enforced, and documentation must tell plugin authors to re-read graph state on graph changes.
- Memory savings apply only to plugins that were not activated. Once the user opens every plugin, total memory can match eager loading.

## References

- `deps/ui/native/plugin_packages.ml`: current scan and eager `load_all` lifecycle
- `deps/ui/src/shared/plugin_broker.ml`: registration-phase-only `Register_chrome`
- `deps/ui/src/sidebar/left_sidebar_view.ml`: toolbar rendering from live runtime registrations
- `docs/agent-guide/proposed/architecture/2026-12-03-cross-platform-plugin-system.md`: portable runtime, capability, and hot lifecycle baseline
