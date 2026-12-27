# Native plugin local services

## Problem

A plugin that speaks to a terminal or a local conversation service needs a way to exchange messages with a process or WebSocket. Requiring each developer to run a separate network bridge adds another service and a pairing step.

## Decision

Logseq Native brokers local I/O for QuickJS plugins on Unix. Plugins own provider registration, authentication, session discovery and rendering. Providers can share a client inside one bundle. Independent QuickJS runtimes remain isolated.

## Authorization

The manifest declares the `local-services` capability and the command names or socket URLs it requests in `localServices`. The package loader binds the grant to the SHA-256 digest of the main module. The Native broker checks the plugin ID and digest against `~/.logseq/local-services.json` at open time. Each process needs an absolute executable path and a matching argument template. Each socket requires an exact approved loopback address. The host invokes executables directly with a limited set of environment variables.

The [QuickJS SDK guide](../../../../libs/README.quickjs.md) documents the policy format, templates and usage.

## Lifetime and limits

- `Process.exec` collects UTF-8 stdout and stderr, capped at 24 KiB per stream, with an eight-second timeout. A command rule can limit stdout to a complete UTF-8 suffix with `stdoutTailBytes`.
- `Process.spawn` and `Network.connectWebSocket` return owned handles. Native routes process, text, binary and completion events to the current plugin. Socket URLs use `ws://127.0.0.1:port/path`.
- `App.onInterval` provides a cancellable interval for clients that need periodic reads. A plugin may own up to four intervals and twelve transports. Unloading closes handles and stops direct child processes.
- `deps/ui/test/quickjs/local_services_probe.mjs` runs the native probe against disposable approvals, local processes and a loopback WebSocket server. The SDK and broker suites cover request validation and lifecycle behavior.

## Alternatives considered

### Product-specific host adapters

Embedding individual CLI and conversation protocols in Logseq would tie product releases to upstream protocol changes. The clients in plugin-demos can evolve independently.

### Persistent network bridge

A separate daemon would require installation, authentication and lifecycle management. The Pi Roam client instead runs its Chord library in a short-lived Node process connected over private pipes. The Rex plugin invokes the installed CLI directly.

## Consequences

Approving a local executable grants access with the desktop user's OS permissions. Sending text to a terminal can execute commands. Users must trust both the plugin and its approved executables. A bundle update requires new approval. Removing a rule prevents new connections. Disable the plugin to terminate active connections. Windows, web and mobile do not provide the Native transport.
