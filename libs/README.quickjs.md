# DOM-free QuickJS SDK

The QuickJS target uses a separate SDK entry, `src/LSPlugin.quickjs.ts`, and a
typed OCaml broker. It does not use the legacy iframe transport or expose the
browser, Node, Electron, raw worker RPC, or arbitrary UI source execution.

This inventory describes the QuickJS SDK on this branch. It is not a promise that
the legacy plugin API works everywhere, or that a QuickJS Web/WASM or mobile
host has shipped.

## Build a native plugin outside this repository

Run `npm pack` in `libs` on this branch. In a new npm project install that
local tarball, then generate a starter. The package root serves legacy iframe
plugins. Native entries use named imports from `@logseq/libs/quickjs`.

```sh
npm install /absolute/path/to/logseq-libs-0.3.6.tgz
npm install -D typescript esbuild
npx logseq-plugin describe
npx logseq-plugin new counter reading-list
npx logseq-plugin check reading-list
npx tsc -p reading-list
npx esbuild reading-list/index.ts --bundle --format=esm --platform=neutral --target=es2022 --outfile=reading-list/main.mjs
npx logseq-plugin check reading-list --built
```

Use `sidebar` for search over sample notes, `layout` for a compact tab
strip, `independent-panes` for separate counters or `workspace-controls`
for native tab badges and review controls. Each
starter exports `run`. The JSON from `describe` lists the starter
effects, controls and diagnostic codes. The check reads files without
running plugin code. It validates starter fields. With `--built` it also checks the module
size, syntax, imports and named `run` export without evaluating the code.
TypeScript checks callback shapes. The native host validates the
manifest, activation, grants and every submitted tree.

Preview with the disposable profile below before installing. To apply,
copy only `manifest.json` and `main.mjs` to `~/.logseq/plugins/reading-list/`
and enable the package in Plugins. Review its access first. Set
`minHostVersion` to a numeric `major.minor` or `major.minor.patch` when a
plugin needs a newer application. Incompatible packages fail before execution.

## Discover session grants

After `logseq.ready`, the callback argument and `logseq.baseInfo` refer to the
same immutable metadata snapshot:

```ts
interface PortablePluginInfo {
  readonly id: string
  readonly runtime: 'quickjs'
  readonly grantedCapabilities: readonly QuickjsCapability[]
  readonly workspace?: {
    readonly version: number
    readonly granted: boolean
    readonly operations: readonly string[]
  }
}

type QuickjsCapability =
  'editor_read' | 'editor_command' | 'graph_read' | 'db_query' | 'graph_write' | 'assets' | 'network' | 'local_services'
```

Use `workspace?.operations.includes('UI.paneFactory')` to detect host
support. Check `workspace?.granted` separately for the session grant.
The graph's core plugin switches still determine which features are visible.
A host without this field has no advertised workspace contract.

```ts
logseq.ready(async ({ grantedCapabilities }) => {
  if (
    grantedCapabilities.includes('graph_read') &&
    grantedCapabilities.includes('db_query')
  ) {
    const rows = await logseq.DB.datascriptQuery(
      '[:find ?e :where [?e :block/uuid]]'
    )
    console.info(rows)
  }
})
```

The broker obtains this list from the host-created session, not from a plugin
manifest, request argument, or JS object. Names are unique and use the stable
order shown above. Duplicate or reordered host grants do not change the list.
Both the metadata object and its copied grant array are frozen by the SDK.
An empty grant list is valid, and metadata/logging do not require a read grant.

**A grant is not an API support or platform support claim.** In particular,
`editor_command` permits typed editor command registration and execution through
the command loader. With `graph_write`, command invocations can also use the
listed editor mutations. The read-only loader rejects both grants; neither loader
provides unrestricted graph writes or arbitrary transactions.
Likewise, `db_query` alone does not imply `graph_read`. The broker still checks
every request against its own session, freshness, and resource limits; editing
or replacing the JS list cannot grant access. A loaded graph or active editor
is not guaranteed by a grant either.

This is a session snapshot, not a permission-request API or an event stream.
There is no dynamic grant escalation. `baseInfo` is unavailable before
initialization. New SDK bundles require a matching host that supplies
`grantedCapabilities`; an older reply without that field fails with
`Unsupported`, not an invented empty/full permission list. Older bundles may
ignore this additive reply field.

## API and permission inventory

Sibling navigation is also available as
`Editor.getPreviousSiblingBlock(identity)` and
`Editor.getNextSiblingBlock(identity)`, each requiring only `graph_read`.
They accept an entity ID, UUID, or `{ uuid }` and return an immediate sibling
entity or `null`. They do not flatten descendants or follow visible UI order.

| QuickJS SDK API                                           | Required grants             | Implemented boundary                                                                          |
| --------------------------------------------------------- | --------------------------- | --------------------------------------------------------------------------------------------- |
| `ready(callback?)`                                        | None                        | Activation and asynchronous initialization, not subscriptions or a general resident lifecycle |
| `baseInfo`                                                | None                        | `id`, `runtime`, and immutable `grantedCapabilities` after initialization                     |
| `Editor.checkEditing()`                                   | `editor_read`               | Editing UUID or `false`                                                                       |
| `Editor.getEditingBlockContent()`                         | `editor_read`               | Live editing text or `null`                                                                   |
| `Editor.getCurrentBlock()`                                | `editor_read`, `graph_read` | Current graph entity or `null`                                                                |
| `Editor.getCurrentPage()`                                 | `editor_read`, `graph_read` | Page entity, route summary, or `null`                                                         |
| `Editor.getBlock(identity, opts?)`                        | `graph_read`                | Numeric entity ID, UUID, or `{ uuid }`; properties and optional recursive children            |
| `Editor.getPage(identity, opts?)`                         | `graph_read`                | Numeric entity ID, UUID, `{ uuid }`, or page name; no child tree expansion                    |
| `Editor.getBlockProperties(identity)`                     | `graph_read`                | Readable own/class-default properties or `null`                                               |
| `Editor.getPageBlocksTree(identity)`                      | `graph_read`                | Ordered nested page blocks; IDs, UUIDs, or page names                                         |
| `Editor.getBlockChildren(identity)`                       | `graph_read`                | Ordered direct content children, including collapsed children                                 |
| `Editor.insertBlock(identity, content, opts?)`            | `graph_write`               | Insert one block during a command invocation                                                  |
| `Editor.setBlockProperties(identity, values)`             | `graph_write`               | Merge plugin-owned scalar assignments; omitted keys survive                                   |
| `Editor.patchBlockProperties(identity, patch)`            | `graph_write`               | Assign scalars or explicitly remove with `null`; acknowledgement only                         |
| `Editor.createBlock(identity, content, opts?)`            | `graph_write`               | One create-with-properties operation; UUID-only receipt                                       |
| `Editor.insertBatchBlock(identity, batch, opts?)`         | `graph_write`               | Ordered plain-block trees, bounded shared schema preflight, preorder UUID receipts            |
| `Editor.prependBlockInPage(page, content, opts?)`         | `graph_write`               | First direct child of an explicit existing page; UUID-only receipt                            |
| `Editor.appendBlockInPage(page, content, opts?)`          | `graph_write`               | Last direct child of an explicit existing page; UUID-only receipt                             |
| `Editor.updateBlock(identity, content, opts?)`            | `graph_write`               | Replace a nonediting block title and patch plugin-owned properties                            |
| `Editor.upsertBlockProperty(identity, key, value, opts?)` | `graph_write`               | Plugin-owned property value                                                                  |
| `Editor.removeBlockProperty(identity, key)`               | `graph_write`               | Remove a plugin-owned property value                                                          |
| `Editor.removeBlock(identity)`                            | `graph_write`               | Remove a nonediting block subtree through the outliner                                        |
| `Editor.moveBlock(source, target, opts?)`                 | `graph_write`               | Move before, after, or into a target                                                          |
| `Editor.createPage(name, properties?, opts?)`             | `graph_write`               | Create or reuse a page without navigation; empty initial properties only                      |
| `Editor.renamePage(identity, name)`                       | `graph_write`               | Rename a nonactive page; returns `true`                                                       |
| `Editor.deletePage(identity)`                             | `graph_write`               | Recycle a nonactive page using the existing outliner operation                                |
| `DB.datascriptQuery(query, ...inputs)`                    | `graph_read`, `db_query`    | DataScript query with bounded plain-data inputs/results                                       |
| `Commands.registerEditorCommand(descriptor, handler)`     | `editor_command`            | Activation-time registration; handlers return the closed editor action program                |
| `console.log/info/warn/error/debug`                       | None                        | Bounded application diagnostics, not a browser console                                        |
| `Editor.getPageLinkedReferences(identity)`                | `graph_read`                | References grouped as `[PageEntity, BlockEntity[]][]`, or `null` for a missing target         |
| `DB.q(query, ...inputs)`                                  | `graph_read`, `db_query`    | Exact read-only Datalog alias of `datascriptQuery`, not the legacy simple-query DSL           |
| `Editor.getCurrentPageBlocksTree()`                       | `editor_read`, `graph_read` | Ordered recursive worker tree for the captured materialized route page, or `[]`               |
| `Editor.getSelectedBlocks()`                              | `editor_read`, `graph_read` | Selected entities in the owning projection's order, or `[]`                                   |
| `Editor.getBlockProperty(identity, canonicalIdent)`       | `graph_read`                | Structured property value, including class defaults, or `null`                                |
| `Editor.getPageProperties(identity)`                      | `graph_read`                | Canonical property map, including class defaults, or `null` for a missing page                |
| `Editor.getTodayPage()`                                   | `graph_read`                | Existing page for the captured application date, or `null`; never creates it                  |
| `Editor.getAllPages()`                                    | `graph_read`                | Bounded, sorted visible-page metadata from the captured graph, or `[]` without a graph        |

`getBlock` preserves properties and expands nested, ordered block entities when
`includeChildren: true`, including collapsed descendants. Omitted/false keeps
the existing single-entity read. Property values retain existing reference/value
maps rather than being flattened to scalars. `getPage` still rejects `includeChildren: true`
as `Unsupported`; unknown options are `Invalid_request`. Linked references accept
the same identities as `getPage`, including block UUID targets. Existing targets
with no references return `[]`; missing targets and absent graphs return `null`.
Groups follow first page appearance in worker results, preserving reference order
within each page. Missing/malformed source-page metadata rejects rather than
silently dropping references. Explicit
identity reads use graph services; active-editor reads also retain the captured
editing context. A graph/context transition invalidates late replies. Read,
query, diagnostics, and initialization calls remain subject to the existing
bridge message, Unicode, depth, size, call, and execution budgets.

The six additional reads are portable extensions, not complete legacy API
compatibility. Property identifiers are qualified canonical names such as
`plugin.property.example/score`, with an optional leading `:`; display-name
resolution is not supported. Property-map keys include the leading `:`.
Values retain their structured data and references rather than flattening
them to titles or IDs. Explicit values override inherited class defaults.
An existing page with no properties yields `{}`; a missing property or target
yields `null`. A block is not accepted as a page-properties target. Property
projection is bounded independently of unrelated block content.

Current-page trees exclude page roots and follow worker sibling order, including
collapsed descendants. Zoomed block roots follow the existing tree endpoint's
include-root behavior. Entity fields are those supplied by
the existing tree endpoint; this does not add the separate explicit-block
children/property hydration surface. Selections follow the captured selection
scope, not main-page order or sorted UUIDs, and return flat selected entities,
not a recursive tree. A missing selected entity invalidates the captured read.

The catalog excludes `logseq.property/hide?` pages and contains only ID, UUID,
name, title, and available creation/update metadata (plus standard DTO title
aliases). Its `PortablePageMetadata` type requires `id`, `uuid`, `name` and
`title`, with optional `createdAt` and `updatedAt`; legacy `format`, `type` and
`journal?` fields are not promised. It sorts by case-sensitive UTF-8 title, then entity ID. It does not
accept a repository argument or return a truncated success when limits are
exceeded: oversized complete results reject with `Resource_limit`. Today-page
lookup uses the application date captured at invocation, not a JS/browser clock.

Registered command handlers return `insertText`, `replaceBlock`,
`showDatePicker`, or `exitEditing` actions. `replaceBlock` replaces the whole
active editing block through the configured editor transaction; inside a slash
command, editing-content reads expose the document with the reserved typed
slash input removed. Separately granted graph writes are described below. They use a fresh invocation host
and the existing configured editor executor. Read/query calls inside a handler
still need their separate grants. The command slice requires a noncomposing,
collapsed editor selection; delayed UI commits retain the plugin/editor lease.
See [the command migration notes](../docs/api-migrations.md).

## Discover operations

Run `npx logseq-plugin describe Workspace.onChanged` for a signature,
lifetime, grants and starter. Combine operations with
`npx logseq-plugin permissions Workspace.addSidebarWidget DB.watchQuery`.
Check conditional grants in `describe` before requesting access. For
example, workspace titles require both `editor-read` and `graph-read`.
The generated starter stores the operations in `logseq.operations` in
`tsconfig.json`. Keep this list current and use plain JSON. `check`
compares it with the manifest. It does not infer operations from your
code. The host checks actual calls.

The build joins the public declarations to the operation metadata in
`scripts/build-quickjs-catalog.mjs`. Missing and repeated entries fail the
build. The published `dist/quickjs/operations.md` and `operations.json`
describe the same installed API. Import `Operation`, `OperationMap` and
`RequiredGrants` as types from `@logseq/libs/quickjs/operations`. Check
`linkedOnly` before generating code for an installed package. For example,
use `UI.paneFactory` for a native pane. `Workspace.registerPane` belongs
to the linked registry.

## Follow the workspace

`await logseq.Workspace.snapshot()` returns ordered tabs. Each has an
`active` flag and panes with `focused` and `minimized` flags. Subscribe
with `const stop = await logseq.Workspace.onChanged(render)` to receive
the initial snapshot and subsequent changes. Call `stop()` to detach.
Store view state locally and let the app persist the workspace.

Use the opaque IDs from the current snapshot. `activateTab`, `closeTab`
and `moveTab(id, before?)` operate on tabs. Omitting `before` appends.
`newTab(activeTabId)` opens Home. `focusPane` and `closePane` work in the
active tab. `split(focusedPaneId)` opens the app's split picker.
`openPane(key)` opens or focuses a pane registered by this plugin via
`UI.pane` or `UI.paneFactory` when `workspace?.operations.includes('Workspace.openPane')`
is true. Refresh after a stale ID or focus change. The last tab and last
pane cannot be closed with these commands. The layout must be enabled and ready.

Use `Workspace.addSidebarWidget`, `App.registerToolbarItem` and
`Flashcards.addReviewWidget` during activation for additive contributions.
Give each surface a distinct key within the package. Widgets coexist
with sidebar replacements and other packages. A review widget gets no
card data or grading authority. The host owns scheduling, undo and
interval visibility. Unloading the package removes its contributions.

## Watch a bounded projection

Await `logseq.DB.watchQuery({ query, inputs, limit }, onChange)` and retain the
returned function. Call `await stop()` to release the window. Each row
must be a tuple whose first field is a unique string or numeric ID. Use
a stable query order. The initial update has `reset: true`. Clear old
state on reset, remove `removed` IDs, upsert `rows`, and replace your ID
order only when `order` is non-null. A missed revision or a transaction
marked truncated causes a full refresh. Unchanged results are silent.

The default window holds 64 rows. Each package may watch up to 16
windows of at most 128 rows each. Keep projections narrow enough for
the 64 KiB bridge budget. The worker still runs the query and returns
its result to the host before windowing. The delta reduces traffic from
the host into QuickJS. Use selective queries even with a small limit.

## Workspace panes

Use `logseq.UI.pane` or `logseq.UI.paneFactory` paired with
`logseq.Workspace.openPane` for full-canvas and full-page workspace views
(such as mindmaps, boards, and graphs). Register a pane during activation
to make it searchable in the split picker, and open or focus it from a
toolbar item or command when
`logseq.baseInfo.workspace?.operations.includes('Workspace.openPane')` is
true. Use a stable key so saved workspaces can find it after a restart.

```ts
import { logseq, ui } from '@logseq/libs/quickjs'
export { activate as run } from '@logseq/libs/quickjs'

void logseq.ready(async (info) => {
  const count = logseq.state(0)
  await logseq.UI.pane({ key: 'counter', title: 'Counter' }, () =>
    ui.column([
      ui.text(String(count.value)),
      ui.button({ label: 'Add', onPress: () => { count.value += 1 } }),
    ])
  )
  if (info.workspace?.operations.includes('Workspace.openPane')) {
    await logseq.App.registerToolbarItem(
      { key: 'open-counter', label: 'Counter', icon: 'layout-board' },
      () => logseq.Workspace.openPane('counter')
    )
  }
})
```

The host owns the pane title, size, drag handle and navigation controls.
Each plugin ID and surface key identifies one reactive tree shared by all
openings when using `UI.pane`. Reserve `logseq.UI.popup` for transient
anchored popovers or modal overlays rather than full-canvas views;
viewport-fraction popups (`width`/`height` in `(0, 1]`) are clamped and
centered within the host window's usable viewport below the titlebar safe
area so native window controls are never covered. A pane and popup cannot
share a key. Popup visibility and anchor operations reject pane keys.

### Lay out the children of a column

A native QuickJS plugin with `editor-command` can register a measured layout
during activation. Check `logseq.baseInfo.workspace?.operations.includes('UI.registerLayout')`
for host support. Register before publishing the view. Keys are unique within
a plugin instance. This API does not change workspace panes or tabs.

```ts
await logseq.UI.registerLayout('pair', {
  widths({ width, count }) {
    return Array(count).fill(width >= 400 && count === 2 ? width / 2 : width)
  },
  layout({ width, sizes }) {
    let height = 0
    const frames = sizes.map((size, i) => {
      const x = size.width < width ? i * size.width : 0
      const y = x ? 0 : height
      height = Math.max(height, y + size.height)
      return { x, y, ...size }
    })
    return { height, frames }
  },
})
await logseq.UI.pane({ key: 'notes', title: 'Notes' }, () =>
  ui.column({ layout: 'pair' }, [ui.text('Inbox'), ui.text('Today')]))
```

The first call assigns a positive width to each visible child. The host
measures each child at that width, then calls `layout` with the measurements
in source order. Return one rectangle per child relative to the content box,
with its allocated width and at least its measured height. Include gaps in
the coordinates. Use logical pixels and keep all rectangles inside the
reported bounds. The host retains control identity, focus and painting.

Both callbacks must be pure, synchronous and independent of state changes.
Use the inputs to compute each result. They share a 5 ms JavaScript budget
per window frame, including repeat measurements. Avoid host calls and promises.
An empty column skips the callbacks. A column accepts at most 512 children.
Invalid output, missing runtime callbacks and timeouts use the ordinary
column and its authored gap. When the frame runs out of time, the host
retries skipped calls on subsequent frames and reuses completed results
for unchanged inputs. An unregistered key rejects the UI update.

The native canvas PNG and SVG exporters lack live measured child frames.
They return `Unsupported` for a canvas containing a measured column.
A measured column around the canvas does not prevent export.

### Give each opening its own state

```ts
import { logseq, ui } from '@logseq/libs/quickjs'
export { activate as run } from '@logseq/libs/quickjs'

void logseq.ready(() =>
  logseq.UI.paneFactory({ key: 'notes', title: 'Notes' }, ({ onClose }) => {
    const query = logseq.state('')
    return () => ui.searchField({
      value: query, placeholder: 'Filter notes',
      onChange: ({ value }) => { query.value = value },
    })
  })
)
```

Create state inside the factory for a private filter. Move it outside for
shared state. Use `onClose(dispose)` for per-opening subscriptions. The
opening ID is transient. Restored factory panes start on first display.
Switching tabs or minimizing keeps existing state. With `UI.paneFactory.v2`
in `workspace.operations`, the SDK uses one callback per factory. Hiding a
pane releases its tree and handlers. Showing it rebuilds from the latest
state. Only closing it calls the registered disposers during normal use.
On hosts advertising `UI.paneFactory.v3`, `instance.paneId` identifies
the corresponding workspace pane. `instance.onViewChange(listener)`
immediately sends the current view and returns a disposer. Size starts
as `null` and becomes a width and height in logical pixels. A visible
sibling can lose focus without being hidden. A hidden pane keeps its
state and reports a null size. Register cleanup with `instance.onClose`
for each opening.

On hosts advertising `UI.surfaceActions`, shared panes, popups and sidebars
also dispatch actions through one callback per surface. A view can bind up to
1,024 actions. A successful refresh retires unkeyed button presses from the
previous tree. To allow repeated presses across refreshes, give the button
a unique `actionKey` such as `"increment:" + row.id`. Use a stable target ID
and an action name. A removed target loses its pending presses. Rebuild older bundles with the current
SDK to opt in automatically. Unversioned factories keep their original
open/close events and per-control callbacks. Older hosts also use that path.

Unloading the package destroys its runtime. Synchronous views refresh when a state
reference they read changes. Async views can read after an await, so any
state change can refresh them. Keep view functions free of side effects.

Setting `agentOpen: true` on either pane descriptor permits discovery and
navigation for [authorized callers](../deps/ui/agent_sdk/README.md). It
grants no access to the plugin's own callbacks, credentials or graph data.

### Customize native tabs and reviews

See [workspace-controls](examples/workspace-controls/index.ts).
`Workspace.registerTabBadge` receives a tab ID, zero-based index, active,
split and closable flags. Return `null` or a label up to 24 UTF-8 bytes.
`Flashcards.registerAnswerFooter` receives rating IDs and the split flag.
Return each rating exactly once plus `showIntervals`. The host always hides
intervals in split view and owns grading, shortcuts, focus and undo.
Both callbacks run synchronously with a 5 ms budget. Neither receives
document text or card contents.

### Replace the workspace layout or left sidebar

An installed native plugin with the `editor-command` grant can register one
layout and one sidebar during activation. Each slot is independent. The most
recent successful activation takes precedence. Disabling or unloading it
restores the previous provider, then the built-in. The graph's Core plugins
switches control whether each slot is shown.

In Plugins, choose **Use built-in** to revert one slot, **Use plugin** to
switch providers, or **Retry** to try a failed callback again. Selections
last for the current session. Disable the package to keep it off across
restarts. Invalid or slow callbacks fall back to the next working provider
for that slot. A failed activation never installs new providers. Keep a
copy of the original bundle before overwriting a local package. A reload
starts a fresh runtime and cannot restore unsaved plugin state.

```ts
import { logseq } from '@logseq/libs/quickjs'
export { activate as run } from '@logseq/libs/quickjs'

void logseq.ready(async () => {
  await logseq.Workspace.registerSidebar('reading', {
    header: ['graph'],
    body: ['recents', 'favorites'],
  })
  await logseq.Workspace.registerLayout('reading', {
    tabs({ active, count }) {
      return { first: active, count: 1, limit: 156, showMore: count > 1, showNew: true }
    },
    arrange({ width, shares }) {
      const room = width - 5 * (shares.length - 1)
      const size = Math.max(320, Math.floor(room / shares.length))
      return shares.map((_, i) => [i * (size + 5), size])
    },
    canvas({ tiled, tool }) {
      return tiled ? 'panes' : tool ? 'tool' : 'single'
    },
  })
})
```

Layout callbacks run synchronously inside the package's QuickJS runtime
with a 5 ms deadline per call. Keep them pure. They receive no host handle
or document content. Exceptions, timeouts, promises and invalid results
deactivate that contribution until the next activation. The tab window
uses zero-based indices and must include the active tab when nonempty.
Return one ordered, non-overlapping integer pixel pair `[left, width]` per
column. Wider layouts scroll horizontally. A tiled workspace must keep
`panes`. Sidebar sections are unique, ordered host views. Choose from
`graph` and `navigation` in the header, and `favorites` and `recents` in the
body. Include at least one section.

### Size controls and follow live output

Plugin text and icon buttons use the compact 28 px height. An icon-only
button uses its label for the tooltip. Buttons with children take their
height from their content.

Use `ui.viewport(child, { anchor: 'start', resetToken: 0 })` inside a
height-constrained column to fill its remaining space. Replacing the child
does not remount sibling controls, so a filter can keep keyboard focus as
the result count changes. Use `anchor: 'end'` for logs or conversations.
Native follows new content while the reader is at the end. Increment the
nonnegative integer `resetToken` to return to the anchor when switching
sessions or jumping to the latest output.

Set `multiline: true` on `ui.input` for a growing text area. With an
`onSubmit` handler, Enter submits and Shift+Enter adds a line. Moving
focus to another control does not submit.

`ui.column` and `ui.row` accept optional `onPress` and `onContextMenu`
callbacks directly. Clicking an interactive child inside a pressable
container keeps the child action instead of activating the enclosing
container. `onContextMenu` receives `{ x, y, button, ctrl, shift, meta, alt }`
in host viewport coordinates, which can be passed straight to
`logseq.UI.showContextMenu`:

```ts
ui.column({
  padding: 8,
  onPress: () => selectCard(card.id),
  onContextMenu: ({ x, y }) => {
    void logseq.UI.showContextMenu({
      x,
      y,
      items: [
        { id: 'open', label: 'Open', icon: 'external-link', shortcut: 'Enter' },
        { type: 'separator' },
        { id: 'delete', label: 'Delete', icon: 'trash', tone: 'destructive' },
      ],
      onSelect: (id) => handleCardAction(card.id, id),
      onDismiss: () => {},
    })
  },
}, [ui.text(card.title)])
```

`logseq.UI.showContextMenu` requires the `editor-command` grant and must be
called from a live event or command invocation after activation completes (calls
during `logseq.ready` startup are rejected). It accepts up to 64 items (actions
with unique non-empty IDs and `{ type: 'separator' }` dividers), resolves
immediately once the host opens the menu, and invokes `onSelect(id)` or
`onDismiss()` in a fresh event turn while releasing its temporary callback slot
automatically. No menu nodes or callback slots exist while the menu is closed.

`ui.column` and `ui.row` accept `minWidth`, `minHeight`, `maxHeight`, and
`flexBasis` (integer logical pixels `0`–`4096`), `grow` (`0`–`16`), and
`cross: 'start' | 'center' | 'end' | 'stretch'`. `ui.grid` also accepts
`cross`, `minWidth`, `minHeight`, and `grow`. Explicit `grow`, `minWidth`,
and `minHeight` take precedence over the host's canvas-ancestor flex fill.

`ui.text` accepts `strikethrough` (boolean), `maxLines` (`1`–`64`),
`whiteSpace` (`'normal' | 'nowrap' | 'pre-wrap'`), and `ellipsis` (boolean;
clips overflow to enable single-line or clamped ellipsis). Inline text runs
in `ui.richText` also accept `strikethrough`.

### Preserve state across list updates with `key`

Pass an optional `key` string on children of `ui.column`, `ui.row`, or
`ui.grid` (for example board columns, cards, or calendar cells) so the host
reconciles those children by identity instead of remounting the enclosing
container or pane. When keyed items are inserted, removed, or reordered,
surviving siblings and any enclosing `ui.scroll` stay mounted—preserving
scroll offsets, focused `ui.input` controls, editable `ui.block` embeds,
and stable event handler slots.

Keys must be nonempty UTF-8 strings of at most 128 bytes without ASCII
control characters, and must be unique among siblings in the same
container. `ui.dropTarget` and `ui.dragSource` reuse their required `key`
prop for sibling reconciliation automatically.

### Declarative hover and pressed styling

`ui.column` and `ui.row` accept optional host-managed interaction-state props:
`hoverBackground`, `hoverBorderColor`, `hoverOpacity`, `pressedBackground`,
`pressedOpacity`, and `cursor` (`'default' | 'pointer' | 'text'`). Colors accept
semantic tokens or `#rrggbb`/`#rrggbbaa` literals, and opacities lie in `[0, 1]`.
The host applies these states locally on both native and web without any QuickJS
round-trip or tree re-render. Reserve `ui.hoverable` for cases that genuinely
need plugin-side state changes on pointer enter/leave.

### Batch vector shapes on a canvas

Use `ui.paintLayer({ key, shapes, x?, y? })` inside `ui.canvas` to draw
many vector shapes (`circle`, `rect`, `line`, `path`) in a single host
paint node instead of mounting one canvas child per node or edge.

```ts
ui.canvas({ panEnabled: true, zoomEnabled: true }, [
  ui.paintLayer({
    key: 'graph',
    shapes: [
      { type: 'line', x1: 0, y1: 0, x2: 120, y2: 60, stroke: 'border', strokeWidth: 1.5 },
      { type: 'circle', cx: 0, cy: 0, r: 10, fill: 'accent', stroke: 'background', strokeWidth: 2 },
      { type: 'rect', x: 100, y: 44, width: 40, height: 32, radius: 6, fill: 'surface-raised', stroke: 'border' },
      { type: 'path', commands: [{ type: 'move', x: 20, y: 10 }, { type: 'line', x: 40, y: 20 }, { type: 'close' }], fill: 'accent' },
    ],
  }),
])
```

Each layer accepts up to 2,048 `UiPaintShape` entries in world coordinates
(with optional layer origin `x`/`y`, defaulting to `0`). `circle`, `rect`
and `path` require at least one of `fill` or `stroke`; `strokeWidth`
defaults to `1` and must be in `(0, 64]`. Panning, zooming and updating
`shapes` update the mounted paint node in place without remounting, and
SVG export emits native `<circle>`, `<rect>`, `<line>` and `<path>`
elements. The entire tree must still fit the host’s `setUiTree` wire budget.

### Select menus, anchored popovers and split panes

- `ui.select({ value?, placeholder?, label?, disabled?, options, onChange })`
  renders the host select trigger and anchored option menu. Pass up to 256
  options with unique nonempty `value` strings (at most 256 UTF-8 bytes),
  nonempty `label` strings, optional lowercase app `icon` names and optional
  `disabled` flags. Selecting an option calls `onChange({ value })`; changing
  `value`, `placeholder` or `disabled` updates the mounted control in place.
- `ui.popover({ open, side?, align?, offset?, trigger, content, onDismiss })`
  anchors a pane-local floating card to `trigger` (`side`: `'above' | 'below' |
  'left' | 'right'`, default `'below'`; `align`: `'start' | 'center' | 'end'`,
  default `'start'`; `offset`: `0..64`, default `4`). Outside press and Escape
  call `onDismiss()`. Toggling `open` or updating `content` reconciles inside
  the popover without remounting `trigger` or the enclosing pane.
- `ui.split({ fraction? | firstWidth?, gap?, label?, first, second, onResize? })`
  renders a resizable two-pane split container. `fraction` (`0.05..0.95`,
  default `0.5`) and `firstWidth` (integer `40..4096` px) are mutually
  exclusive. `gap` is an integer in `0..64` (default `4`). When supplied,
  `onResize` receives `{ fraction }` in fraction mode (clamped to `0.05..0.95`)
  or `{ firstWidth }` in pixel mode (rounded and clamped to `40..4096`), and
  updating the sizing value keeps both panes mounted.

### Render a custom sidebar

Pass a view function instead of the section list to replace the entire sidebar
below the window controls. The host keeps the resize handle, hide/show
behavior and narrow-window overlay. The plugin controls the content.

```ts
import { logseq, ui } from '@logseq/libs/quickjs'
export { activate as run } from '@logseq/libs/quickjs'

void logseq.ready(async () => {
  const count = logseq.state(0)
  await logseq.Workspace.registerSidebar('review', () =>
    ui.column({ gap: 8, padding: 12 }, [
      ui.text(`Reviewed today · ${count.value}`),
      ui.button({ label: 'Mark reviewed', onPress: () => { count.value++ } }),
    ])
  )
})
```

The view can return a `UiTree` or a promise for one. It uses the same
validated widgets, event handlers and graph permissions as a pane. Use
`ui.scroll` for long lists. Keep the filter input at a stable child index so
it retains focus while results change. Surface keys are unique across
sidebars, panes and popups within a plugin. Sidebars cannot be shown as
popups and never appear in split search. Activation requires a valid initial
tree. A failed update leaves the last accepted tree visible.

### Build a sidebar from data and actions

Start with the semantic controls. The host supplies spacing, theme colors,
keyboard navigation, focus and drag feedback. This example filters a small
set of tabs and lets the user bring a shortcut back into view.

```ts
import { logseq, ui } from '@logseq/libs/quickjs'
export { activate as run } from '@logseq/libs/quickjs'

void logseq.ready(async () => {
  const sites = [
    { id: 'notes', label: 'Notes', icon: 'book-2' },
    { id: 'docs', label: 'Documentation', icon: 'world' },
  ]
  const query = logseq.state('')
  const selected = logseq.state('notes')
  const select = (id: string) => {
    selected.value = id
    query.value = ''
  }

  await logseq.Workspace.registerSidebar('sites', () => {
    const term = query.value.toLowerCase()
    const items = sites.filter(site => site.label.toLowerCase().includes(term))
    return ui.sidebar({
      search: ui.searchField({
        placeholder: 'Search tabs', value: query,
        onChange: ({ value }) => { query.value = value },
        onSubmit: () => { if (items.length) select(items[0].id) },
      }),
      shortcuts: ui.shortcutDock({ items: sites, onSelect: select }),
      content: ui.tabList({
        heading: 'Tabs', items, selected: selected.value, onSelect: select,
        emptyLabel: 'No matching tabs',
      }),
    })
  })
})
```

Use a stable, unique string ID for each item. Two items may share a label.
Keep the selected ID when filtering hides the selected tab. Pass a small
array of shortcuts to the dock. The SDK sends only each item's ID, label and
optional app icon to the host. Keep URLs and graph data in plugin state.

Supply `onClose(id)` to enable closing and `onReorder(id, targetId)` to enable
dragging. Move the source to the target's original index. The host sends one
event on a changed drop. The plugin controls the resulting order. Omit
`onReorder` during filtering if moving a hidden neighbor would be ambiguous.
Press Escape in a nonempty search field to clear the query and keep focus.

The [Melange bindings](../deps/ui/plugin_sdk/logseq.ml) expose the same
controls. The [Melange example](../deps/ui/test/quickjs/melange/navigation.ml)
runs in the native QuickJS test harness. Run
`bash test/quickjs/melange/run.sh` from `deps/ui` to verify both the bindings
and the events returned by the host.

See the [vertical sidebar example](examples/vertical-sidebar/index.ts).
Its website shortcuts and tabs use local plugin state. Selecting a site
shows an explicit link to open it. The example does not manipulate the
host's workspace tabs or live browser sessions.

From `libs/`, build the example with the SDK dependencies installed.

```sh
mkdir -p /tmp/vertical-sidebar
cp examples/vertical-sidebar/manifest.json /tmp/vertical-sidebar/
./node_modules/.bin/webpack --config webpack.config.quickjs.js \
  --env plugin="$PWD/examples/vertical-sidebar/index.ts" \
  --env output=/tmp/vertical-sidebar/main.mjs
```

The resulting `vertical-sidebar` folder is a native plugin package.

### Choose controls by task

For a new sidebar, start with `ui.sidebar({ content })`. Pick the controls
below by the action the user should be able to take. The same recipes work
when generating a plugin from a short description.

| Task | Supply | Host behavior |
| --- | --- | --- |
| Filter notes | `ui.searchField({ value, placeholder, onChange })` | Focus, caret, clear button and Escape |
| Jump to a favorite | `ui.shortcutDock({ items, onSelect })` | App icons, wrapping, labels and tooltips |
| Select a result | `ui.tabList({ items, selected, onSelect, emptyLabel })` | Highlight, arrow navigation and empty state |
| Manage tabs | Add `onClose` and `onReorder` to the list | Close affordance, focus transfer, drag preview and cancellation |
| Pick a date or date-time | `ui.datePicker({ value, includeTime, onPick, onClear })` | Native localized calendar grid, week-start setting, optional time input and clear action |
| Read details or grade a card | `ui.actionCard({ title, body, actions })` | Title hierarchy, single action emphasis or a two-column action grid |

Use `ui.datePicker` for native date and date-time selection. Values represent
wall-clock calendar fields (years `1000..9999`) preserved without timezone or
DST shifting. Pass `value` as `YYYY-MM-DD` (or `YYYY-MM-DDTHH:mm` when
`includeTime: true`), `null`, or a `StateRef<string | null>`. `onPick` receives
`{ date, year, month, day, dayInt }` (plus `hour` and `minute` when
`includeTime` is `true`), where `dayInt` is the Logseq journal day integer
(`YYYYMMDD`). Supply `onClear` to show the clear button.

Use `ui.column([...])` to combine a list with a detail card. The optional
`heading` on a list can include a count. In the sidebar, a heading makes
the list collapsible like Favorites and Recent. Use `headingActions` for
up to three icon buttons beside it, such as
`[{ icon: 'plus', label: 'New tab', onPress: createTab }]`.
The host uses the label for the tooltip and accessibility. Sidebar
buttons default to a compact 28 px height and a quiet background.
A shortcut with no icon displays
its label. Keep search mounted during
empty states. For example, change `items` to an empty array and provide
`emptyLabel`. Keep the selected ID in plugin state and pass its string value
to the list. A search field accepts a string or a state reference.

Each card action takes a label and an `onPress` function. Choose an optional
semantic variant for the action's meaning. Core Flashcards uses `accent`
for reveal, then `danger`, `warning`, `info` and `success` for the four
ratings. Always include labels so that colors are supplementary. Let the
host resolve colors in the current theme. Reserve brand colors for content.

Start from the [search example](examples/search-results/index.ts) or
[review example](examples/review/index.ts). Both use local sample data.
The [Melange review example](../deps/ui/test/quickjs/melange/flashcards.ml)
uses the shared scheduler with the same card controls.

The SDK checks props before dispatch. For instance, an error naming
`tab-list.items[2].id` points to the third item's ID. IDs must be unique
within the list, nonempty and at most 256 UTF-8 bytes. Use lowercase app
icon names such as `book-2`. A list accepts at most 512 items and counts
toward the overall UI budget. Filter large result sets in the plugin.

### Semantic UI colors

Color props (`background`, `borderColor`, `color`, `fill`, `stroke`) accept
`UiColor`: a canonical `SemanticColor` token from `SEMANTIC_COLORS`,
`'transparent'`, or an explicit `#RRGGBB` / `#RRGGBBAA` hex color. Prefer
semantic tokens so surfaces and text follow the user's active light, dark,
accent, and custom themes on both Web and Native:

- Surfaces and chrome: `background`, `foreground`, `card`, `card-foreground`,
  `popover`, `popover-foreground`, `surface`, `surface-foreground`,
  `surface-raised`, `surface-raised-foreground`, `muted`, `muted-foreground`,
  `border`, `input`, `ring`
- Emphasis and status: `primary`, `primary-foreground`, `secondary`,
  `secondary-foreground`, `accent`, `accent-foreground`, `destructive`,
  `destructive-foreground`, `success`, `success-foreground`, `warning`,
  `warning-foreground`, `error`, `error-foreground`, `info`, `info-foreground`

For a reactive color, use `logseq.state<UiColor>('popover-foreground')`
so TypeScript keeps the color constraint. Native formulas use the supplied
ink color. Web formulas inherit their surrounding text color.

Unknown or misspelled token names (for example `'muted-fg'` or `'text-primary'`)
fail fast in both the TypeScript SDK and the host decoder.

### Preview a starter on disposable data

On macOS with Cocoa, FFmpeg and the native build prerequisites installed,
run the following from the repository root. The preview type-checks one
entry point, builds it with the public SDK, starts a disposable Demo profile
with the editor command grant and captures the same mounted view in light
and dark modes. It writes `light.png` and `dark.png` to the output directory.
For bundled starter directories it also verifies a restart and disables the
package in that disposable profile.

```sh
(cd deps/db-worker && opam exec -- dune build bin/main.exe)
(cd deps/ui && opam exec -- dune build ocaml_host/logseq_native.exe)
export LOGSEQ_NATIVE_HOST_BIN="$PWD/deps/ui/_build/default/ocaml_host/logseq_native.exe"
export LOGSEQ_DB_WORKER_BIN="$PWD/deps/db-worker/_build/default/bin/main.exe"
node ocaml-e2e/native/plugin_preview.cjs libs/examples/search-results/index.ts /tmp/notes-preview
# Use the already bundled external starter with its original index.ts
node ocaml-e2e/native/plugin_preview.cjs /absolute/path/to/reading-list /tmp/counter-preview counter
# Choose sidebar or layout as the final argument for the corresponding starter
node --test ocaml-e2e/native/test_plugin_navigation.cjs
```

Try a narrow window, a long title, no matches and keyboard-only navigation.
Check that switching themes preserves selection, scroll position and any
query in progress. The application supplies transient pointer feedback
locally. Only the completed selection, close or move needs plugin state.

### Linked providers

The application builds its Layout, Left sidebar and Flashcards providers from
`deps/ui/core_plugins`. Melange bindings in `logseq.ml` call the typed
`Workspace` registry in `libs/src/LSPlugin.workspace.ts`. The build embeds
the same bundle in the web app and the desktop QuickJS evaluator.
Installed packages stay in their separate brokered runtimes.

Layout receives a viewport and pane width shares. The host retains the
workspace tree, editing scopes, scroll state and document bodies. A pane
provider declares slots, actions and projected properties. Its view decides
which controls to show. Its action returns a patch for the current block.
The host validates property names and submits all changes in one outliner
operation. The graph and block identity stay under host control.

From `deps/ui`, run `LOGSEQ_WORKSPACE_BENCH=1 opam exec -- dune exec
test/quickjs/workspace_test.exe` for native provider timings. This measures
serialization, dispatch and result decoding. Use
`ocaml-e2e/native/bench_workspace.cjs` with the native E2E binary environment
and `test/quickjs/sdk_read_probe.exe` built to measure UI interactions on
an isolated graph.

## Editor graph writes

For the portable property-patch and receipt-only creation contracts, see the
[migration guide](../docs/api-migrations.md#quickjs-property-patches-and-plain-block-creation).
These methods do not promise legacy hydrated return values. Batch is limited to
32 nodes and 32 aggregate initial-property assignments; all nodes are preflighted
and submitted together, not through repeated public `insertBlock` calls.

Writes require `graph_write`; it does not imply `graph_read` or `editor_read`.
The configured command loader also requires `editor_command`. Registration-time
writes and invocations without captured write services reject with `Unsupported`.
The read-only loader rejects write grants. Existing read APIs retain their grants.

Block mutations accept a positive entity ID, UUID or `{ uuid }`, not a page
name. Page rename/delete also accept a page name. Missing mutation targets/graphs
are `Invalid_request`, not successful no-ops. `insertBlock` and `createPage`
return the persisted block and a page receipt respectively; `renamePage` returns
`true`; other writes return no value. The page receipt contains only `{ id, uuid,
name }`, including on reuse: write authority must not reveal existing page
properties. Use `getPage` with `graph_read` for the full page entity.

- Insert defaults to the last child. `start: true` inserts the first child;
  `end: true` is an explicit last child. `sibling: true` inserts after the target;
  `before: true` inserts before it. Start/end cannot combine with sibling/before,
  and start/end cannot both be true. `customUUID` must be a valid unused UUID.
- `insertBlock` and `createBlock` inherit the target's ordered-list style by
  default. Pass `autoOrderedList: false` to insert a regular bullet instead.
  The `insertBlock` options `properties` and `schema` are `Unsupported`.
  Unknown fields, wrong value types and contradictory positioning are `Invalid_request`.
- Update accepts `properties`, a patch of at most 32 plugin-owned scalar keys.
  Omitted keys are preserved, `null` removes an own value, and strings/numbers/booleans
  set values using the same namespace/type restrictions as property upsert.
  `schema` is `Unsupported`. Updating page titles or the currently edited block is `Unsupported`, avoiding
  overwriting an editor buffer. Use the configured `insertText` action for that buffer.
- Move defaults to after the target; `{ before: true }` moves immediately before
  it, and `{ children: true }` moves into it as the first child. The flags cannot
  both be true. Self/descendant cycles and sibling moves against page roots are
  `Invalid_request`. Moving page entities through this block API is invalid.
- Removing/moving the active editing block or one of its ancestors, and
  renaming/deleting the active route page or an editing ancestor, are `Unsupported`.
- Create accepts an optional unused `customUUID`. Initial properties must be
  omitted or empty; use separate property writes otherwise. `redirect` may be
  omitted or `false`; this graph-only target never changes the route, unlike the
  legacy default. `redirect: true`, journal/class/schema options and nonempty
  initial properties are `Unsupported`. Rename rejects collisions with another
  page. Delete uses the worker's recoverable recycle semantics, not permanent
  erasure; low-level reads can still inspect recycled entities. Journal, class and
  property page deletion is `Unsupported`: their worker paths may permanently
  retract content instead of recycling it.
- Property keys contain 1–64 ASCII letters, digits, `_` or `-`. Writes resolve
  them only inside `plugin.property.<plugin-id>/<key>`, never a built-in or another
  plugin namespace. Reads expose readable colon-prefixed property idents and
  merge class defaults, so removing an own value can reveal a class default.
- Simple property upserts accept finite numbers, booleans or strings. The
  host creates scalar number, checkbox or default properties as needed.
  For a declared multi-value property pass an array of up to 32 values.
  Use `{ reset: true }` to replace all values and `{ entityId: true }` for
  numeric entity references on node properties. These extended writes
  also require `graph_read`.

## Native tags, property definitions and transactions

`graph_read` enables `Editor.getAllTags`, `getTag`, `getTagsByName`,
`getTagObjects`, `getAllProperties` and `getProperty`. The following
operations require both `graph_read` and `graph_write` in a command or event.

```ts
const tag = await logseq.Editor.createTag('Project')
await logseq.Editor.addBlockTag(blockUuid, tag.uuid)
await logseq.Editor.upsertProperty('score', { type: 'number', cardinality: 'one' })
await logseq.Editor.addTagProperty(tag.uuid, 'score')
await logseq.Editor.upsertBlockProperty(blockUuid, 'score', 3)
```

Tag membership lives in `:block/tags`. The block title stays plain.
`createTag` reuses a matching tag and accepts `uuid` and `tagProperties`
(name and optional schema). Initial tag properties are created (when missing)
and linked in the same host request, one bounded schema operation instead of
an upsert/add round trip per property. Use `removeBlockTag`, `addTagExtends`,
`removeTagExtends` and `removeTagProperty` to edit relationships. Built-in tag definitions are
protected. Property mutations, including `setPropertyNodeTags`,
`addPropertyValueChoices` and `removeProperty`, are scoped to the plugin.
`upsertProperty` accepts type, cardinality, hide and public fields and
an optional third argument with the display name.

With `graph_read` and `db_query`, register listeners in `ready` or a
callback. Both hooks return synchronous unsubscribe functions.

```ts
const stop = logseq.DB.onChanged(({ blocks, txData, txMeta, deletedBlockUuids, truncated }) => {
  if (truncated) return refreshFromGraph()
  for (const [entityId, attribute, value, tx, added] of txData) {
    if (attribute === ':block/tags') console.log(entityId, value, tx, added)
  }
})
const stopBlock = logseq.DB.onBlockChanged(blockUuid, (block, txData, txMeta) => {
  console.log(block.title, txMeta?.outlinerOp)
})
```

Each published worker transaction carries a block projection, deleted UUIDs,
datoms and renderer transaction metadata. The block hook matches a surviving
block by UUID. Use the global hook for deletions and oversized transactions.
Above 512 datoms or the host message budget, the global hook receives
`truncated: true` with empty lists so the listener can query current state.
`App.onGraphChanged` remains a throttled invalidation signal.

## Native local services

A headless QuickJS plugin can request named commands and exact loopback
WebSocket URLs. The manifest declares the maximum scope of the request.

```json
{
  "capabilities": ["editor-command", "local-services"],
  "localServices": {
    "commands": ["example"],
    "sockets": ["ws://127.0.0.1:8799/chord"]
  }
}
```

Approve each trusted bundle separately in `~/.logseq/local-services.json`.
Use the SHA-256 hex digest of the exact main module. Native checks this file
when opening a channel. Disable the plugin to terminate active connections.
After upgrading the bundle, inspect it and update the approved digest.

```json
{
  "example-client": {
    "sha256": "<main.mjs digest>",
    "commands": {
      "example": {
        "path": "/opt/example/bin/example",
        "args": [["list", "--json"], ["watch", "$id"], ["send", "$id", "--", "$text"]]
      }
    },
    "sockets": ["ws://127.0.0.1:8799/chord"]
  }
}
```

For snapshot commands, set `stdoutTailBytes` on the command rule to an integer
from 1 through 24576. Native keeps that many trailing bytes, drops any partial
UTF-8 character at the start and delivers stdout once at EOF. Omit this option
for streaming commands.

Each argument occupies one slot. Literal strings must match exactly. Use
`$id` for an identifier and `$text` for one printable argument after the
command's end-of-options delimiter. Commands run directly with the user's OS
permissions. Approving a shell, interpreter or terminal input can grant code
execution. Only approve trusted bundles and narrowly scoped commands.

- `await logseq.App.onInterval(ms, tick)` returns an async unsubscribe function. Use 500 through 60000 milliseconds. Each plugin can hold four intervals.
- `await logseq.Terminal.open(name, args)` opens an interactive desktop
  Terminal pane with Layout and Terminal enabled. The command rule requires
  a separate `terminalArgs` array of argument templates, for example
  `[["attach", "--", "$id"]]`. The executable inherits the desktop environment.
  The user owns the pane after launch. Closing the calling plugin leaves it open.
  Restoring a layout never replays commands.
- `await logseq.Process.exec(name, args)` returns `{stdout, stderr, code}`.
  The deadline is eight seconds with up to 24 KiB per output stream.
- `await logseq.Process.spawn(name, args, {onStdout, onStderr, onExit, onError})`
  returns a handle with `write(text)` and `close()`. Output arrives in chunks.
- `await logseq.Network.connectWebSocket(url, {onOpen, onMessage, onClose, onError})`
  returns a handle with `send(stringOrUint8Array)` and `close()`. Wait for
  `onOpen` before sending. The initial transport supports exact
  `ws://127.0.0.1:port/path` addresses. Text messages are limited to 32 KiB of UTF-8 and binary messages to 24 KiB in both directions.

Both streaming methods return when the host accepts the request. Notifications
run in later invocations. The host waits for async event handlers to finish.
Return from the initiating callback before waiting
for a notification. Release handles when the pane closes. The host also
closes them when unloading the plugin.

## Network

`Network.fetch(request)` performs a bounded host-mediated HTTP(S) request inside
the current invocation and resolves `{ status, headers, body }`. The request is
`{ url, method?, headers?, body? }`; methods are `GET`, `POST`, `PUT`, `PATCH`,
`DELETE`, and `HEAD`. URLs, headers, and bodies are validated locally and again
by the broker. The manifest must grant `network` and declare matching domains;
redirects are returned rather than followed across the allowlist. Loopback,
LAN/private, link-local, unspecified, and obviously local destinations are
denied by default even under a wildcard domain grant; reaching them requires
`"privateNetwork": true` in the manifest's `network` object. The v1
non-streaming response body is capped at 24 KiB and the timeout at 8 seconds.

`Network.fetchStream(request, handlers)` registers a longer-lived stream and
resolves only `{ streamId }`; it is not a completion promise. `onResponse`,
`onChunk`, `onDone`, and `onError` run in later `network` event invocations
after the initiating invocation retires. Stream chunks are at most 8 KiB, the
stream body at most 1 MiB, and the transport timeout is 120 seconds. Hosts
with the progressive libcurl transport emit chunks as wire bytes arrive; other
hosts buffer the response first and then emit the same ordered protocol chunks.
The private-network policy is identical for streaming and non-streaming calls.
See
`docs/agent-guide/proposed/architecture/2026-12-05-plugin-network-capability.md`.

All calls use the existing runtime/value budgets. The broker validates grants
before entering the service. Application services capture the graph and editor
context, prepare references/operations, then recheck context and invocation
cancellation immediately before sending outliner operations. No raw worker RPC
or transaction payload is exposed to JavaScript. OCaml callers use
`Plugin_protocol.Mutate` with the closed mutation variants through
`Plugin_broker.dispatch`; option/key constructors validate their restricted forms.

`Stale_context` and `Cancelled` prevent mutations before dispatch. Once a worker
operation has been sent, cancellation is not rollback: it may already have
committed, and a late error does not prove that nothing changed. Multiple API
calls and multi-operation property creation are not promised atomic. Do not
blindly retry a mutation after an uncertain result. Backing-service/decoding
failures are `Runtime_failure`; bounded-value/call limits are `Resource_limit`.
Mutations do not force a view reload inside the command: normal worker
subscription refresh resumes after the existing busy-command deferral window.

## Typed OCaml sibling calls

Application-owned callers can use the same authorization and freshness boundary
without constructing JS or interpreting an untyped broker reply:

```ocaml
Plugin_broker.get_sibling_block broker session invocation
  ~direction:Plugin_protocol.Next_sibling (Plugin_protocol.Uuid block_uuid)
```

The result is `(Plugin_protocol.entity option, Plugin_protocol.error) result
Ui_task.t`. The invocation must have application read services. Missing graph,
missing source, or first/last boundary returns `Ok None` (`null` in JS).
Malformed identities/directions are `Invalid_request`; page-name identities are
not accepted. Missing authority is `Permission_denied`; missing read services
is `Unsupported`. Context changes produce `Stale_context`, retired invocations
produce `Cancelled`, transport failures produce `Runtime_failure`, and the
existing bounded-value/call limits produce `Resource_limit`. JS receives these
codes as `PluginError`; local SDK validation can throw before a request is sent.
The application captures the graph before
invocation and rechecks freshness around the existing worker sibling read.

The same boundary exposes `get_current_page_blocks_tree`, `get_selected_blocks`,
`get_block_property`, `get_page_properties`, `get_today_page`, and `get_all_pages`.
Each takes the broker, session and invocation, followed by its typed arguments.
Construct canonical property names with `Plugin_protocol.property_ident`.
Lists return typed entity lists; today returns an optional entity; property
operations return bounded `Json.t` values. Wire methods are respectively
27–32; 25–26 remain reserved for the separate property-write design. No new
worker endpoint, write capability, Dune configuration, or mobile host is needed.

Tree reads return `[]` for absent graphs/targets and retain the shared response
size/depth limits. Page trees contain nested `children`; block children are only
the direct content children, not a flattened descendant walk. The latter uses a
fixed parent-constrained worker query and batched entity reads, not plugin-supplied
query text. Both need only `graph_read`. No worker endpoint is added.

`Plugin_broker.get_block_tree` and `Plugin_broker.get_page_linked_references`
provide typed OCaml reads under the same session/invocation boundary. They return
an optional entity and an optional `(entity * entity list) list`, respectively.
The native bridge retains graph-write operations 11–22 and uses slots 23–24
for these reads without renumbering existing operations.

This target excludes unlisted block/page options, direct timers, filesystem
and Git access, and browser or OS window APIs. DOM, CSS injection, WebView, iframe, and ReactDOM fallbacks are not
part of the portable target. Unsupported calls must not be interpreted as
successful no-ops. DB evaluator CPU budgets and true query cancellation remain
deferred; bridge deadlines do not cancel the worker evaluator.

## Build and validation

From the repository root, package a plugin source entry as a single module:

```sh
pnpm --dir libs run build:quickjs \
  --env plugin=/absolute/path/to/plugin.ts \
  --env output=/absolute/path/to/plugin.mjs
```

The repository bundler resolves both `@logseq/libs/quickjs` and existing `@logseq/libs` imports to the same SDK instance. Its types live in
`libs/src/LSPlugin.quickjs.ts`; legacy DOM-oriented global declarations are not
the type contract for this target. Building a bundle does not install or launch
it, and does not establish Web/WASM/mobile runtime support.

With the repository OCaml dependencies installed, the existing native probe
validates the real bundle, broker, application read services, and an isolated
worker graph:

```sh
opam exec --switch=5.5.0 -- deps/ui/scripts/check-quickjs-sdk.sh
```

Its grant table covers all eight read-grant subsets, reversed/duplicate host
grants, immutable metadata, and unchanged permission enforcement after attempted
JS mutation. This is headless/native engine evidence, not GUI validation or a
portable-host parity claim. The same script also runs the separate configured
command probe on the current application baseline.
