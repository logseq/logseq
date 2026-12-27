# Plugin network capability

Status: proposed, implemented as the host primitive for portable plugins.

## Problem

Portable plugins need to fetch remote data while the host enforces the destinations and resource limits granted to each plugin.

## Proposal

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

Private-network destinations are denied by default even when `domains` is `*`.
Reaching them requires the explicit opt-in:

```json
{
  "capabilities": ["network"],
  "network": {
    "domains": ["*"],
    "privateNetwork": true
  }
}
```

`privateNetwork` is optional and defaults to `false`; a non-boolean value or an
unknown key in the `network` object makes the manifest invalid. It widens the
address-class dimension only: the domain allowlist still applies unchanged.

The v1 private-address classifier covers loopback (`127.0.0.0/8`, `::1`),
link-local (`169.254.0.0/16`, `fe80::/10`), RFC1918 IPv4 (`10.0.0.0/8`,
`172.16.0.0/12`, `192.168.0.0/16`), IPv6 unique-local (`fc00::/7`), the
unspecified addresses (`0.0.0.0`, `::`), carrier-grade NAT (`100.64.0.0/10`),
IPv4 forms embedded in IPv6 and NAT64 well-known-prefix addresses, and the
shortened/octal/hexadecimal IPv4 forms accepted by socket libraries. Obviously
local names are also private: `localhost` and subdomains, `.local`, `.internal`,
`.lan`, `home.arpa`, and single-label hostnames.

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
duplicate headers, hop-by-hop/body-framing headers, oversized values, hosts
outside the manifest allowlist, and private destinations without
`privateNetwork`. The host lowercases and merges duplicate response headers
before exposing them as an object.

The broker is the first enforcement point for both `fetch` and `fetchStream` and
returns the typed `Permission_denied` error before network service entry. The
native network service repeats the same pure classifier before connecting and
threads the manifest opt-in into both implementations: the buffered
`Lui_plugin_fetch` transport receives `allow_private`, while the progressive
streaming transport is entered only after the identical check. A streaming
request therefore cannot bypass a restriction imposed on the buffered transport,
and both denials surface as `Permission_denied` rather than as transport
failures.

The v1 classifier is syntactic: it classifies the URL host exactly as written
and does not perform DNS resolution. Consequently a public-looking hostname
whose DNS answer is a private address is not covered reliably by this version,
and DNS rebinding remains outside the v1 guarantee. Closing that hole requires
resolution/connect-time enforcement that pins or validates the address libcurl
actually uses; it must be added uniformly to both transports rather than only
to the buffered path. Redirect following remains disabled, so redirect targets
cannot be used to evade either the domain or private-network check.

## Alternatives considered

### Give plugins direct access to the host network stack

Direct access would let requests skip the manifest checks and per-plugin budgets that the broker applies to both buffered and streaming requests.

## Acceptance criteria

- Reject inconsistent capability and domain declarations before activation.
- Apply the same domain and private-network policy to both transports and retire stream registrations when requests finish.

## Risks

- The hostname classifier cannot reliably detect a public name resolving to a private address. The limits described in the security notes apply to both transports.

## Testing

Headless probes cover manifest/domain validation, the `privateNetwork` opt-in,
private literal/hostname classification, wire decoding, byte budgets,
capability enforcement, domain enforcement, uniform buffered/streaming denials,
and stream registration/retirement ordering. The platform HTTP implementation
remains outside the QuickJS probe: it is the existing libcurl-backed
`Lui_plugin_fetch` service, invoked off the UI thread.
