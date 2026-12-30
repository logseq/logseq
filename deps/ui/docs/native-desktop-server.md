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
- API and MCP requests require `Authorization: Bearer <token>` when the server is enabled. The landing page at `/` is public.
- Set `LOGSEQ_CHATS_ORIGIN` to the exact trusted web origin to enable the optional `/chats` WebSocket on `127.0.0.1`. The browser and server verify a per-start pairing code before sending chat data. Pairing grants no API, MCP or graph access. See [Chats](../README.md#chats).
- The native settings UI exposes the same runtime controls as the desktop app: the HTTP server feature switch in Features, the MCP switch in AI settings, and the header server menu for start/stop/restart, tokens, host, port, and autostart. Manual file edits are read when the app boots; UI edits are saved back to the same file.

## HTTP API

`POST /api` accepts the desktop API envelope:

```json
{"method":"logseq.cli.listPages","args":[{}]}
```

Omit `args` for zero arguments or pass a positional array. DataScript queries accept additional inputs after the query string.

As in Electron, `logseq.App`, `logseq.Editor`, `logseq.DB` and `logseq.cli` share one method table. The server converts camelCase names to snake_case and looks them up in the native `Sdk_api.api_methods` registry. For example, both `logseq.App.search` and `logseq.Editor.search` call `search`.

| Operation | Examples |
| --- | --- |
| Graph and app information | `getCurrentGraph`, `getAppInfo`, `getInfo`, `getUserConfigs` |
| Pages and blocks | `getPage`, `getBlock`, `getAllPages`, `getPageBlocksTree` |
| Editing | `createPage`, `insertBlock`, `updateBlock`, `removeBlock` |
| Queries | `datascriptQuery`, `q`, `customQuery`, `search` |
| CLI operations | `listPages`, `getPageData`, `listProperties`, `listTags`, `upsertNodes`, `insertBlockTree`, `moveBlocks` |

`getCurrentGraph` returns the graph URL, name and local directory path. `getInfo` accepts an optional field name such as `"version"`. The native user configuration omits the account profile. `getStateFromStore` exposes only `ui/theme`, `ui/system-theme?` and `ui/radix-color`. Native notifications are available through `logseq.UI.showMsg` and `logseq.UI.closeMsg`.

**Anyone with an API token can edit the open graph, restart the app or quit it.** SDK writes such as `insertBlock` apply immediately. The CLI write methods keep their existing dry-run options. The MCP tool list is unchanged.

Calls execute on the app main thread. DOM inspection methods `queryElementRect` and `queryElementById` are unavailable. Methods that require the Electron plugin host, including plugin registration, plugin file management and script loading, are also unavailable. Unknown methods return HTTP 500 with an `error` field.

### Quit and relaunch

Send either `{"method":"logseq.App.quit"}` or `{"method":"logseq.App.relaunch"}` to `POST /api`. Both take zero arguments. The server finishes the HTTP 200 response with a JSON `null` body before requesting the normal native shutdown or restart. This acknowledges the request. A failure to save edits can still cancel it.

With the HTTP feature and `server/autostart` enabled, the replacement process listens on the configured port using the saved tokens. Reconnect and poll `logseq.App.getCurrentGraph` until the expected graph is open. The old process releases the port before launching its replacement and resumes listening if process creation fails. With autostart disabled, start the server manually after a restart.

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

`native_desktop_server_test` covers method mapping, EDN config round-trip including token metadata, bearer auth, server-control lifecycle and persistence, MCP initialization, tool discovery, tool calls, schema errors, dry-run forwarding, SSE responses, session deletion, loopback `/api` auth, app/editor/db/cli leaf routing, HTTP dry-run forwarding, DOM/plugin-management/unknown-method rejection, and loopback MCP initialization.
