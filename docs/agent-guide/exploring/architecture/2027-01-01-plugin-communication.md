# Plugin Communication

## Problem

Herdr needs Layout and Terminal to open an interactive session. A notebook
plugin may need a separate kernel provider to execute a cell and stream results.
Adding a host method for each pairing couples independent release schedules.
We need discovery, invocation and cleanup across isolated runtimes.

All non-core plugins use the QuickJS SDK. Core providers can implement the
same contract through an app-registered adapter. The existing plugin design
rules out live cross-plugin references. Only validated data and opaque IDs
cross the boundary. [Cross-platform plugin design](../../proposed/architecture/2026-12-03-cross-platform-plugin-system.md)

### Precedents

- VS Code lets an extension return an API from activation. Consumers find the
  extension by ID, activate it and use its exports. Commands provide a second
  named dispatch surface. Keep the discoverability and generate local typed
  proxies for isolated VMs. [Extensions](https://code.visualstudio.com/api/references/vscode-api#extensions)
  and [commands](https://code.visualstudio.com/api/extension-guides/command)
- pi-roam 1.11.0 exposes typed Chord references. The Logseq client resolves
  Workspace and AgentConversation by key, pages through entries, consumes
  the initial watch value and coalesces subsequent snapshots. Separate durable
  history from transient view updates. [Adapter](https://github.com/logseq/plugin-demos/blob/ea3918fc9809e851e90a3175961a9d184857bd0c/pi-roam-logseq/adapter.ts)
- Herdr Core 0.1.23 owns terminal lifetime. Its connect command carries
  newline-delimited JSON-RPC with correlated IDs. A client can list terminals
  and subscribe to changes. Interactive attach has a separate data path.
  Closing a viewer should release its subscription while preserving the session.
  [Core](https://herdr.dev/core/) and [client](https://github.com/logseq/herdr-logseq-plugin/blob/ccdb8f3/main.ts)
- Rex Server scopes events to the server or a selected session, including
  custom block events. The Rex demo follows events and refreshes a bounded
  capture by block ID. Treat notifications as invalidations when an
  authoritative snapshot exists. [CLI](https://www.superlogical.com/rex/docs/reference/cli)
  and [provider](https://github.com/logseq/plugin-demos/blob/ea3918fc9809e851e90a3175961a9d184857bd0c/rex-logseq/provider.ts)

## Proposal

### A. Versioned service registry with host-mediated calls

Start with A for explicit dependencies such as Herdr and Terminal. One caller
gets one result or a typed error. The following SDK sketches describe proposed APIs.

```ts
// Provider activation
const dispose = await logseq.services.provide('sessions', 1, { list, open })
// Consumer activation
const sessions = await logseq.services.resolve('herdr-logseq', 'sessions', 1)
const items = await sessions.call('list', {})
await sessions.call('open', { id: items[0].id })
```

Providers declare method schemas and majors in the manifest. Consumers
declare required or optional imports with allowed methods. The host indexes
enabled manifests, rejects duplicate registrations and resolves exact majors.
Activate lazily with a bounded deadline. Disable an optional action if absent.
Fail a required dependency with an actionable provider and version error.
Additive optional fields fit the same major.

The broker authenticates both ends, validates arguments and queues a fresh
provider invocation. A correlation ID ties the result to the caller, graph,
window and both activation generations. Suspend the caller without holding
the provider queue. Reject cycles and concurrent wait dependencies that would
deadlock. If the runtime serializes all invocations, deliver completion as
a later event after the initiating callback returns.

For Herdr, expose a session handle bound to its creation time. Resolve it
again before attach. Herdr calls the existing approved Terminal.open SDK
operation under its own grants. A caller needs separate permission to ask
Herdr to open the session. The host retains PTY ownership and checks command
policy. Consumers never supply argv. This first use case can validate A
without requiring Terminal to export a second launch path.

## Alternatives considered

### B. Scoped resources with snapshot and subscription APIs

A provider publishes a resource type, a snapshot reader and a fixed set of
commands. A host broker multiplexes watchers by resource identity. Consumers
can join a running session without knowing which pane created it.

```ts
const session = await logseq.resources.open('kernel', 'execution', 1, executionId)
const watch = await session.watch({ after: lastRevision }, render)
await session.command('cancel', { requestId })
await watch.close()
```

The provider returns an atomic snapshot at revision R and queues updates
after R. Within a resource, revisions increase monotonically. Consumers
discard duplicates and request a fresh snapshot on a gap. Coalesce transient
status updates. Preserve ordered output through paged reads by cursor.
A bounded replay window returns ResetRequired when the cursor expires.
The final watcher releases the upstream connection. Only an explicit
authorized command can terminate the execution.

B fits shared notebook output and multiple live dashboards. It adds cursor
storage, backpressure, resubscription and resource ownership rules to every
provider. Choose B first if multiple independent viewers and reconnectable
streams are launch requirements. Otherwise ship A first and use a second
consumer of a live stream to justify B.

### Rules shared by both designs

- Bind the caller identity in the host. Scope discovery to declared imports.
  Ask for per-provider, per-method or resource grants. Limit delegated
  operations by the initiating caller's authority and the provider's grants.
  Require explicit user approval for privileged effects. Redact error details.
- Enforce schema and size checks in both directions. Begin with 32 KiB per
  message, eight outstanding requests per caller and a five-second deadline.
  These are proposed budgets. Reject overflow with Busy. Send cancellation
  on timeout and never retry a mutation automatically.
- Revoke handles on unload, graph switch or permission changes. Cancel pending
  work, remove subscriptions and discard late replies. Keep provider IDs
  stable across platforms and return Unsupported for unavailable capabilities.

## Acceptance criteria

- Two independent QuickJS packages can discover an approved API, call it and
  receive a validated response. A core adapter passes the same contract tests.
- Wrong major, absent provider, malformed payload, forged caller, denied
  method, dependency cycle and queue exhaustion produce distinct bounded errors.
- Switching graphs mid-call exposes no previous graph data. Reloading a
  provider invalidates old handles. A timed-out launch creates at most one PTY.
- For B, two viewers observe the same execution. Dropping updates forces
  resynchronization. Closing both releases the watcher and preserves the job.

## Risks

- Generic dispatch can turn a privileged provider into a confused deputy.
Audit method grants with request IDs and omit payloads. A introduces a
dependency on provider availability. B introduces retained state and potential
data leakage through stale subscriptions. Measure queue depth, latency and
memory with 16 concurrent consumers before increasing budgets.

## Questions

- Should the first release prioritize A for explicit API calls or B for shared live resources?
