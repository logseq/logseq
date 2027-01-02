# Versioned plugin service calls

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

### Versioned service registry with host-mediated calls

Use explicit service contracts for dependencies such as Herdr and Terminal. One caller
gets one result or a typed error. The following SDK sketches describe proposed APIs.

```ts
// QuickJS consumer
const llm = await logseq.services.resolve('chats', 'llm', 1)
const reply = await llm.call('complete', { prompt: 'Summarize this paragraph.' })
```

### Optional dependencies and ownership

Follow pi-roam's optional dependency model. An import describes authority to
call a method. The consumer can start before the provider. Resolution creates
a local proxy and each explicit call looks up the current provider. Absence
or a missing major returns Unsupported. Keep local drafts and never replay a
request on reconnect. [Pi Roam plugins](https://github.com/earendil-works/pi/blob/main/apps/roam/docs/plugins.md)

Use the reversible effects pattern from DSH. A scope owns each successful
registration and its disposer. Release in reverse order, once, continuing
after individual failures. A plugin owns its activation scope. Each pane
opening has a child lifetime. Hiding a pane preserves it, closing one
releases its effects, and unloading the runtime releases all remaining
effects. Host-owned resources must also be reclaimed on failed activation
or a crash, independently of JavaScript cleanup.
[DSH Cordis primer](https://github.com/deepseek-ai/deepseek-harness/blob/main/docs/cordis-primer.md)

```ts
void logseq.ready(async () => {
  logseq.effect(() => {
    const cache = new Map()
    return () => cache.clear()
  })
  await logseq.services.provide('text', 1, {
    echo: async input => ({ text: input.text }),
  })
})
```

### Registration and call lifecycle

- Use the same desktop registry for core adapters and QuickJS providers.
  Publish after activation succeeds. Bind the namespace to the loaded plugin
  ID. Reserve core IDs and reject duplicates. Validate each provide batch
  before publishing any of its methods. A QuickJS provider declares
  exact method paths in localServices.exports. Consumers declare imports.
  Both require local-services approval bound to the installed code digest.
- Invoke the provider in its own runtime with its own grants. Transfer bounded
  JSON objects only. Each method validates its own fields. Return typed errors
  without sharing exceptions, tokens, handles or editor context.
- Admit one invocation per idle provider. Reject busy providers and cycles
  immediately with Resource_limit. Complete once within the runtime deadline.
  Reserve the last 1.5 seconds of a ten-second caller invocation for
  error handling. A service timeout returns Runtime_failure. Cancellation
  retires that request and discards late results. A graph switch cancels
  outstanding calls while keeping plugin activations and subscriptions. An
  operation already accepted by an external system can still take effect.
- Bind each registration to its activation. Disposal unregisters its methods,
  cancels outstanding waits and prevents late replies crossing generations
  or graphs. Run synchronous JS disposers under a bounded shutdown budget.
  Host cleanup owns timers, channels, service handlers and pending calls.
- The core Chats adapter retains credentials and model configuration. Its
  complete method accepts at most 8 KiB of prompt data and returns at most
  24 KiB of text within eight seconds. Closing the Chats pane preserves the
  service. Disabling Chats cancels pending work and removes the registration.

## Alternatives considered

### Direct object exports

Direct object exports require shared runtime identity. Local typed proxies
  keep the interface familiar across QuickJS isolates.

### Shared live resources

Shared live resources require replay, backpressure and reconnection rules.
  Version one supports request and response only. Providers own their streams
  and can expose bounded reads with opaque cursors.

## Acceptance criteria

- Two independent QuickJS packages can discover an approved API, call it and
  receive a validated response. A core adapter passes the same contract tests.
- A missing provider leaves the consumer usable. An unapproved method fails
  before dispatch. Re-enabling a provider permits a new explicit request.
- A duplicate, busy or recursive call cannot replace the active provider.
  Unloading a provider or changing graphs cannot deliver a stale result.
- A pane effect is disposed once at close. Plugin effects survive pane closure
  and are released at unload, including remaining child effects.

## Risks

- A privileged provider could act as a confused deputy. Audit method grants
  with request IDs and omit payloads.
- Slow providers can exhaust the queue. Measure queue depth, latency and
  memory with 16 concurrent consumers before increasing budgets.

## Questions

- Should the first release prioritize explicit API calls or shared live resources?
  **Answer:** Prioritize explicit versioned API calls. Defer shared live resources.
