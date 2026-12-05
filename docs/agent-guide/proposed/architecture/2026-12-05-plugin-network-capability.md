# Plugin network capability

Status: proposed, implemented as the host primitive for portable plugins.

## Decision

Portable plugins do not receive sockets, `XMLHttpRequest`, `fetch`, or any other
ambient network primitive. Network access is a manifest capability named
`network`. A plugin that declares it must also declare a bounded domain policy:

```json
{
  "capabilities": ["network"],
  "network": {
    "domains": ["api.openai.com"]
  }
}
```

Domain entries are lowercase hostnames, `*.example.com` subdomain wildcards, or
the explicit `*` escape hatch. `*.example.com` matches subdomains only, not
`example.com` itself. A manifest that declares `network` without a non-empty
`domains` array is invalid; a `network` object without the capability is also
invalid. The broker revalidates every request host against the granted entries
at runtime.

Redirects are not followed. A redirect target could leave the manifest's
allowlist after validation, and libcurl would otherwise follow it inside the
transport where the broker cannot re-check it. Redirect responses are returned
to the plugin as ordinary 3xx responses.

## SDK surface

The QuickJS SDK exposes:

```ts
logseq.Network.fetch(request): Promise<NetworkResponse>
logseq.Network.fetchStream(request, handlers): Promise<{ streamId: number }>
```

`request` is `{ url, method?, headers?, body? }`; methods are `GET`, `POST`,
`PUT`, `PATCH`, `DELETE`, and `HEAD`. Header values and bodies are UTF-8 text.
`NetworkResponse` is `{ status, headers, body }`.

`fetchStream` handlers are `onResponse`, `onChunk`, `onDone`, and `onError`.
The returned promise means only that the host accepted and registered the
stream. It is not a response-completion promise. Completion arrives later as a
`done` event. This distinction is deliberate: awaiting response completion in
the initiating invocation would keep that invocation alive while its events
queued behind it.

## Budgets and lifetime

The JSON bridge remains bounded by the existing 64 KiB message, 32 KiB string,
4096-node, and depth-16 budgets. Network-specific limits are:

| Item | Limit |
| --- | ---: |
| URL | 2048 UTF-8 bytes |
| headers | 32 |
| header name | 64 bytes |
| header value | 2048 UTF-8 bytes |
| response headers | 32 headers, 8 KiB total |
| request body | 24 KiB UTF-8 |
| non-streaming response body | 24 KiB UTF-8 |
| stream event chunk | 8 KiB UTF-8 |
| stream total body | 1 MiB UTF-8 |
| non-streaming timeout | 8 seconds |
| streaming timeout | 120 seconds |
| active streams | 4 per plugin, 32 globally |

The 24 KiB non-streaming response cap leaves room for status and headers inside
the existing 64 KiB bridge envelope and fits the 10-second invocation wall
deadline. Streaming chunks are individually small enough to travel in ordinary
event invocations.

A non-streaming fetch is host work inside one invocation. A streaming request
uses the established two-phase retirement pattern: the invocation allocates the
stream and registers a start hook, resolves with `streamId`, then the broker
runs the start hook when the invocation retires. Network work starts off the
QuickJS thread; `response`, `chunk`, `done`, and `error` notifications are
ordinary serialized `network` event invocations. Closing or unloading a plugin
logically cancels its streams and suppresses their events; the buffered v1
transport cannot abort an already-running libcurl operation, so the underlying
request still runs until completion or timeout.

## Streaming transport

The event-facing lifecycle is streaming and, on the POSIX libcurl backends,
the transport is incrementally read from the wire. The host's progressive
libcurl transport releases the OCaml runtime around `curl_easy_perform` and
re-enters it only inside libcurl's header and write callbacks. Header blocks
produce the serialized `response` event; body bytes are incrementally decoded
as UTF-8, split on scalar boundaries into at most 8 KiB protocol chunks, and
emitted as those bytes arrive. Stream events are bounded by the 1 MiB stream
budget, so the serialized invocation backlog is bounded even when a plugin is
slow to consume events. The transport retains a 32 MiB hard stop as a last
line of defense.

Platforms without the progressive transport use the original buffered
`Lui_plugin_fetch.perform` transport. In that case the host waits for the
complete response body and then emits the same bounded protocol chunks in
order. This fallback does not change the plugin SDK or event contract.

## Security notes

User-owned API keys belong in plugin settings when users enter them there; the
host does not treat those values as host secrets. The network capability limits
exfiltration by destination rather than by inspecting request content. The SDK
and broker both reject non-HTTP(S) URLs, userinfo, ambiguous authority syntax,
duplicate headers, hop-by-hop/body-framing headers, oversized values, and hosts
outside the manifest allowlist. The host lowercases and merges duplicate
response headers before exposing them as an object.

The platform transport already rejects private/link-local/file destinations by
default. Loopback is permitted by that transport's existing policy, but only if
the manifest domain policy also permits the loopback host.

## Testing

Headless probes cover manifest/domain validation, wire decoding, byte budgets,
capability enforcement, domain enforcement, and stream registration/retirement
ordering. The platform HTTP implementation remains outside the QuickJS probe:
it is the existing libcurl-backed `Lui_plugin_fetch` service, invoked off the
UI thread.
