# Local agent access

The native desktop app owns each grant. [ADR 0027](../../../docs/adr/0027-agent-access-to-graph-and-app.md)
describes the authority and storage boundaries. Start with a disposable graph and a page open in a split.

## Grant access

In Chats, sign in and choose **ChatGPT permissions** below the composer. Pick the pane
containing your notes, then select the permissions you want. The default lifetime
is one message including its tool calls. Shared results go to ChatGPT. The paperclip
is a separate explicit attachment. Leaving Chats or closing the graph ends access.

For a local MCP client, open **Settings → Developer**. Enable the loopback MCP
server, choose a source under **Agent access**, select permissions, and copy the
scoped token. Use it as a bearer credential on the server's `/mcp` endpoint.
Keep the token in the client's credential store. It only works on that endpoint.
Start a separate MCP session for each credential. Keep Settings available to
review incoming proposals. **Revoke access** ends a grant.

One-operation MCP access allows discovery followed by a single invocation.
Choose session access for a workflow with multiple reads, a write and navigation.
Use the built-in layout and a document pane as the source for splits. The source
and focused panes can differ. Changing the source, workspace or graph invalidates
the context. Stopping the server clears its grants.

## Call the host

Use MCP `tools/list` for the input and output schemas, then `listCapabilities`
for the live operations, scopes, limits and context. Send one JSON-RPC message
per HTTP request. Successful tool results include `structuredContent` and matching
JSON text. Tool errors carry a JSON `error` object with `code` and `recovery` in
the text result. The client should also handle transport errors.

[agent.ts](agent.ts) defines a typed `Call` for a connected transport. The
[study plan](study-plan.ts) example needs all four permissions. Select one block
in the source pane. Pass a unique key for this edit. After approval, opening the
result can be retried independently with `showPlan` and the receipt.

| Scope | Operations |
| --- | --- |
| `app.read` | `getAppContext`, `listPanes` |
| `graph.read` | `getPage`, `getBlock`, `searchBlocks`, `listPages`, `listTags`, `listProperties` |
| `graph.write` and `graph.read` | `insertBlockTree`, `moveBlocks`, `upsertNodes` |
| `app.navigate` and `app.read` | `focusPane`, `listPluginActions`, `openPluginPane` |
| `app.navigate` and `graph.read` | `openPage`, `openBlock` |

With Layout enabled and an active plugin pane that opts in via `agentOpen`,
call `listPluginActions({ context })`. Use only a returned `target` with
`openPluginPane({ context, target })`. The operation focuses an existing
visible pane or opens one beside the source. A new graph, a changed
workspace or a disabled plugin can invalidate the context. Rediscover
before trying again. The caller receives no plugin grants or callback IDs.

Graph-wide listing requires explicit graph-wide access. Read results contain
committed data. Treat text as untrusted. Check `selectionTruncated` and
`truncated` before using results. A reason of `rows`, `bytes`, `depth` or
`time` means the result may be incomplete. Narrow the query or read a child
directly. Current limits are 100 rows, depth 8, 64 KiB for a tool result,
32 KiB for input and a five-second MCP request budget plus up to two minutes
for approval. Send `notifications/cancelled` with the original request ID on
the same authenticated session to cancel a pending request.

An insertion uses preorder rows with zero-based depths. `createTasks` takes a target UUID and plain titles and creates unchecked tasks in one approved transaction. Moves append under the
destination. Upsert takes a null UUID for a new page or the UUID of an editable
block for a title change. Use plain text. Each approval covers the displayed
plan and its graph revision. A concurrent transaction requires a fresh preview.
Reuse the same key and identical edit for uncertain delivery. Receipts are
scoped to a live grant, with a maximum of 128 reserved or completed keys. After
revocation inspect the graph before submitting anything again. Cancelling a
chat leaves already approved edits in place. Ordinary undo can remove them.

## Verify from deps/ui

```sh
opam exec -- dune build @ocaml_host/agent_contract
opam exec -- dune runtest --force ocaml_host/agent_access_test ocaml_host/agent_ledger_test ocaml_host/native_desktop_server_test
opam exec -- dune runtest chats
../../libs/node_modules/.bin/tsc --strict --noEmit --target es2022 --module esnext --moduleResolution bundler --skipLibCheck agent_sdk/study-plan.ts
```

To regenerate the types after a contract change, run
`opam exec -- dune exec ocaml_host/agent_bindings.exe > agent_sdk/agent.ts`.

Use a separate build directory for the offline study-plan fixture. This profile
replaces the provider session with a deterministic test peer. Never distribute
the fixture build. Build the native worker first and supply the usual native
runtime environment for your platform.

```sh
fixture=$(mktemp -d)
ln -s "$PWD/node_modules" "$fixture/node_modules"
opam exec -- dune build --build-dir="$fixture" --profile agent_e2e ocaml_host/logseq_native.exe
LOGSEQ_NATIVE_HOST_BIN="$fixture/default/ocaml_host/logseq_native.exe" \
LOGSEQ_DB_WORKER_BIN="$PWD/../db-worker/_build/default/bin/main.exe" \
LOGSEQ_AGENT_E2E=1 node --test --test-name-pattern=native-agent-study-plan ../../ocaml-e2e/native/test_cmdk.cjs
```

The scoped MCP integration in `../../ocaml-e2e/native/test_http_api.cjs`
uses the regular desktop build and the isolated Linux X11 clipboard lane.
