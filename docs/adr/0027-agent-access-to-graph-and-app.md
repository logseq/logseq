# ADR 0027 — Give agents scoped access to graph data and application state

Date: 2026-12-25
Status: Proposed

## Context

A user asks Chats to turn selected notes into a study plan and open the result
beside the source. The model needs to identify the selection, read the relevant
blocks, propose an insertion, apply the approved change and open the new block.
The user may switch windows, change graphs or keep editing during any step.

The native app already exposes eight tools in
[Native_mcp_tools](../../deps/ui/native/native_mcp_tools.ml) through the
[desktop server](../../deps/ui/native/native_desktop_server.ml). Its authenticated
HTTP API also supports general SDK calls. The
[SDK](../../deps/ui/src/sdk/sdk_api.ml) can plan graph writes and
[Sdk_ui](../../deps/ui/src/sdk/sdk_ui.ml) reads selection from editor state.
The remote graph service has separate graph permissions and cannot observe
a particular desktop window.

## Decision

Define a versioned, provider-independent set of named operations in the Logseq
host. Each operation declares its input and output schema, required permissions,
limits and effects. Use those declarations for discovery, validation, typed
bindings and model tool definitions. Keep model-specific streaming and tool
call formats in adapters.

Chats invokes the host directly. Local agents can use the same contract over
the desktop MCP transport with a scoped grant. Both paths call the same
authorization and execution code. Neither path needs a desktop administrator
token. Existing clients retain the current desktop API and MCP behavior.

### First operations

| Permission | Operations | Result and boundary |
| --- | --- | --- |
| `app.read` | `getAppContext`, `listPanes` | App version, platform, effective theme, locale, enabled Core plugin IDs, active workspace, focused pane, document IDs, selection IDs and revision. Omit content and graph names without graph read access. |
| `graph.read` | `listPages`, `getPage`, `getBlock`, `searchBlocks`, `listTags`, `listProperties` | Selected fields, stable UUIDs and bounded results. Fetch text only for authorized targets. |
| `graph.write` | `upsertNodes`, `insertBlockTree`, `moveBlocks` | Validate a proposed change, show affected blocks, then commit the approved plan through the outliner. Return changed UUIDs and revision. |
| `app.navigate` | `openPage`, `openBlock`, `focusPane` | Navigate to an authorized UUID in an existing pane or a new split, or focus a pane in the bound window. Report the actual destination after the host applies it. |

`listCapabilities` returns only available operations, their versions, limits
and granted scopes. Unsupported actions are absent on hosts without the relevant
feature. Calling an unavailable operation returns `unsupported`. A missing page,
an empty selection and a denied read have distinct results.

The editor and layout own transient state. Read one coherent snapshot on the
UI thread and return a context handle bound to the window, graph instance,
workspace, pane and selection revision. A split containing Chats can use an
explicitly chosen source pane. Never silently use the last journal, a different
window or a newly active graph. Keep the focused pane distinct from the source
pane. Read committed block content from the worker. An unsaved editor buffer
requires a separate explicit share action.

### Permissions and data flow

1. The host binds each request to a caller and grant. The user chooses a graph,
   allowed operations and optionally a page or subtree. Start with no automatic
   graph disclosure. Allow one-time or session access and show how to revoke
   it. ChatGPT authentication grants model usage only.
2. Restrict discovery and results to the grant. Check every target, ancestor,
   destination, reference expansion and cursor. Reject cross-graph IDs and
   out-of-scope moves. Bind cursors to the caller, graph, query and grant.
   Recheck the grant after asynchronous work and before returning data or
   committing. Invalidate handles on graph replacement, window closure,
   revocation and plugin disable.
3. Give scoped MCP clients their own credentials. Reject those credentials on
   the unrestricted `/api` route. Bind each MCP session to its original caller.
   Keep desktop server authentication, host checks and opt-in settings in force.
   Keep remote graph tokens and model tokens out of tool arguments.
4. Apply result-count, depth, byte and time budgets. Return a cursor or an
   explicit truncation reason. Treat retrieved content as untrusted data.
   Show the user which source will be sent to a remote provider. Never expose
   secrets, raw configuration, local paths, browser contents, terminal buffers,
   arbitrary SDK dispatch, shell commands or code evaluation through these tools.

### Writes, cancellation and history

Reuse worker planning and the existing outliner transaction path. A preview
identifies the exact operation, graph, target UUIDs, relevant revisions and
proposed values. The host owns confirmation. A model cannot grant consent by
setting a field. Bind approval to that immutable plan. Revalidate relevant
versions and permissions at commit. Conflicts require a fresh preview.

Use an idempotency key per caller, graph and mutation. A retry of the same
approved request returns the original receipt. Different input under the same
key fails. Use stable planned UUIDs and reconcile uncertain outcomes with the
worker before retrying. Preserve ordinary undo and sync. Navigation failure
after a successful insertion must return the insertion receipt so the caller
can retry navigation alone.

Cancellation stops pending calls and prevents uncommitted writes. Already
committed edits remain visible and undoable. Return structured errors including
`denied`, `staleContext`, `conflict`, `limitExceeded` and `cancelled` with a
recovery action where possible.

Chats renders streaming Markdown in memory. Keep tool requests, results,
reasoning, approval details and partial output ephemeral. Only a completed
assistant answer allows its question and final Markdown to be saved as message
blocks. A failed or cancelled turn produces no transcript blocks. Explicit
user-approved graph edits have their own lifecycle. Do not persist a tool log
in the graph or create a second conversation database.

## Alternatives and consequences

A general SDK method proxy would expose unrelated settings and lifecycle
commands. Driving the screen would depend on focus and mounted rows. Giving
each model provider a separate set of graph operations would duplicate write
rules and permission checks. The shared host contract adds schema and
authorization maintenance, while keeping application state local and graph
operations consistent across clients.

## Delivery and verification

1. Implement discovery, scoped access and read-only context. Test two windows,
   divergent focus and selection, locked graphs, stale handles and revocation.
2. Connect bounded graph reads and approved writes. Test denial, dry runs,
   concurrent edits, repeated delivery, cancellation, undo and sync.
3. Add navigation and connect Chats and a scoped local MCP client. Run the same
   fixtures against both adapters. Prove a selected-block study plan produces
   one approved insertion, opens the right split and saves only the completed
   message pair. Confirm a graph switch discloses nothing to the next graph.
4. Publish typed examples, permission UX, schema drift checks and measurements
   for large selections, deep trees and long results. Verify existing Core
   toggles, desktop API clients and MCP tools continue to work.
