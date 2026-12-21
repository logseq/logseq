# Native desktop HTTP and MCP server

The experimental native desktop host can run the same local automation surface as the desktop API server without Electron or Node. The implementation is native OCaml and runs inside the UI process.

## Configuration

Configuration is stored as EDN in `configs.edn` under the native app support directory. `LOGSEQ_SERVER_CONFIG` overrides that path, which is useful for tests.

```edn
{:server/host "127.0.0.1"
 :server/port 12315
 :server/tokens [{:name "development" :value "development-token"}]
 :server/autostart true
 :server/mcp-enabled? true}
```

- `server/autostart` starts the HTTP server when the native app boots, provided the desktop HTTP server feature is enabled in settings.
- `server/mcp-enabled?` registers the `/mcp` route on that server.
- API and MCP requests require `Authorization: Bearer <token>` when the server is enabled. `/` is the only unauthenticated route.
- The native settings UI exposes the same runtime controls as the desktop app: the HTTP server feature switch in Features, the MCP switch in AI settings, and the header server menu for start/stop/restart, tokens, host, port, and autostart. Manual file edits are read when the app boots; UI edits are saved back to the same file.

## HTTP API

`POST /api` accepts the desktop API envelope:

```json
{"method":"logseq.cli.listPages","args":[{}]}
```

The native dispatcher resolves the same desktop method surface as the existing API bridge:

- `logseq.cli.listPages`
- `logseq.cli.getPageData`
- `logseq.cli.listProperties`
- `logseq.cli.listTags`
- `logseq.cli.upsertNodes`
- `logseq.cli.insertBlockTree`
- `logseq.cli.moveBlocks`
- `logseq.app.search`
- `logseq.App.getCurrentGraph`
- `logseq.Editor.getCurrentPage`
- `logseq.Editor.getPage`
- `logseq.Editor.getBlock`
- `logseq.Editor.getAllPages`
- `logseq.Editor.getPageBlocksTree`
- `logseq.DB.datascriptQuery`
- `logseq.DB.q`

Calls are executed through the native `Sdk_api` implementation on the app main thread. Transport threads never touch UI or model state directly.

## MCP

`POST /mcp` implements the stateful Streamable HTTP session flow:

1. `initialize` returns an SSE-framed JSON-RPC response and an `Mcp-Session-Id` header.
2. `notifications/initialized` and other notification-only posts return `202`.
3. `tools/list` and `tools/call` use the session header and return SSE-framed JSON-RPC responses.
4. `GET /mcp` opens the session SSE stream.
5. `DELETE /mcp` closes the session.

The MCP core uses the `mcp-kit` OCaml library for JSON-RPC dispatch, initialization lifecycle, tool registration, and input-schema validation. Logseq owns the stateful HTTP session transport because the library's adapters do not provide this exact transport model.

Registered tools:

- `listPages`
- `getPage`
- `upsertNodes`
- `insertBlockTree`
- `moveBlocks`
- `searchBlocks`
- `listTags`
- `listProperties`

## Shared HTTP transport

`deps/native-http` is the single implementation of the threaded HTTP/1.1 transport used by both the native UI server and the db-worker daemon. The db-worker keeps a thin platform-spec adapter in `runtime/native/http_server.ml`; socket parsing, keep-alive, chunked responses, and streaming-response handling are not duplicated.

## Validation

`native_desktop_server_test` covers method mapping, EDN config round-trip including token metadata, bearer auth, server-control lifecycle and persistence, MCP initialization, tool discovery, tool calls, schema errors, dry-run forwarding, SSE responses, session deletion, loopback `/api` auth, unknown-method errors, and loopback MCP initialization.
