# QuickJS text service

Build from the repository root with
`pnpm --dir libs build:quickjs --env plugin=examples/text-service/index.ts --env output=examples/text-service/main.mjs`.
Install the manifest and bundle together under `~/.logseq/plugins/text-service/`.
Approve the reviewed modules in `~/.logseq/local-services.json`. For example,
to use Ask Chats as the consumer during development, replace its manifest
import with `text-service/text/1/echo` and its resolve and call lines with

```ts
const echo = await logseq.services.resolve('text-service', 'text', 1)
const result = await echo.call('echo', { text })
```

Rebuild both modules. Merge these entries with existing approvals, replacing
the placeholders with the respective SHA-256 digests of the installed modules.

```json
{
  "text-service": {
    "sha256": "PROVIDER_DIGEST",
    "exports": ["text-service/text/1/echo"]
  },
  "chats-completion": {
    "sha256": "CONSUMER_DIGEST",
    "imports": ["text-service/text/1/echo"]
  }
}
```

Disable Text Service in Plugins. Sending now returns `Unsupported`. Re-enable
it and send again to use the new activation.

Use `logseq.effect(() => release)` for synchronous cleanup on unload and
`instance.effect(() => release)` for pane-local cleanup. Each returns an
idempotent disposer. Hiding a pane keeps its effects alive. The host runs
shutdown callbacks with a shared 5 ms budget and releases its own resources
independently. Finish asynchronous host work while the runtime is live.
