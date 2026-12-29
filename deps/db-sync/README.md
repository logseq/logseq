# Logseq DB Sync (deps/db-sync)

This package contains the DB sync server code and tests used by Logseq.
It includes the Cloudflare Worker implementation and a Node.js adapter for self-hosting.

## Requirements
- Node.js (see repo root for required version)
- Clojure (for shadow-cljs builds)

## Build and Test

### Cloudflare Worker

Graph sync clients POST to the authenticated asset endpoint with
`action: "prepare"` and the asset's plaintext size and SHA-256 checksum.
The Cloudflare Worker returns a presigned R2 PUT for encoded bodies over
100 MiB. After the PUT, the client POSTs to the same endpoint with
`action: "complete"` before publishing the asset's remote metadata.
Smaller uploads and the self-hosted Node adapter receive a plan to PUT
the file to the Logseq asset endpoint.

Older clients can continue to PUT directly to the Logseq asset endpoint with
their existing authorization and asset metadata headers. The Worker also
accepts a streamed body without a Content-Length header.

`R2_ASSET_UPLOAD_BUCKET` must name the bucket used by `LOGSEQ_SYNC_ASSETS`.
Set `R2_ASSET_UPLOAD_ENDPOINT` to the account's R2 S3 API endpoint and configure
the Worker secrets `R2_ASSET_UPLOAD_ACCESS_KEY_ID` and
`R2_ASSET_UPLOAD_SECRET_ACCESS_KEY` with Object Read & Write credentials scoped
to that environment's bucket. Configure bucket CORS to allow `PUT` from the
Logseq browser origins and the `content-type`, `if-match`, `if-none-match`,
`x-amz-meta-checksum`, `x-amz-meta-size` and `x-amz-meta-type` headers.

```bash
cd deps/db-sync
pnpm watch

# open another terminal
cd deps/db-sync/worker
wrangler dev
```

### D1 Schema (Worker)

The worker no longer initializes schema at request time. Apply the D1 schema
via migrations during deployment/CI.

```bash
cd deps/db-sync/worker
wrangler d1 migrations apply logseq-sync-graph-meta-staging --env staging
wrangler d1 migrations apply logseq-sync-graphs-prod --env prod
```

For local development, run `wrangler d1 migrations apply DB --local`.

### Production Graph Lookup

Show the graphs available to a production user by `username` or `user id`:

```bash
cd deps/db-sync
pnpm show-graphs-for-user --username alice
pnpm show-graphs-for-user --user-id us-east-1:example-user-id
```

The script uses `worker/wrangler.toml`, runs against the remote D1 binding `DB`,
defaults to `--env prod`, and prints JSON when `--json` is added.

Show usage totals (total users, total graphs, users created today, graphs created today):

```bash
cd deps/db-sync
pnpm show-usage-stats
pnpm show-usage-stats --days 7
pnpm show-usage-stats --json
```

`created today` uses UTC day boundaries from D1 (`date('now')`).
`active_*_last_n_days` uses deduplicated UTC-day activity rows from
`daily_active_entities` with the provided `--days` window.

Download a graph snapshot into a local sqlite debug file matching local graph DB schema (`kvs` table only):

```bash
cd deps/db-sync
pnpm run download-graph-db -- --graph-id 6f2d7f6f-xxxx-xxxx-xxxx-xxxxxxxxxxxx --admin-token <admin-token>
```

You can also pass `--admin-token <token>` or set `DB_SYNC_ADMIN_TOKEN`. The output defaults to
`tmp/graph-<graph-id>.snapshot.sqlite` and can be changed with `--output`.

Show stored and recomputed checksum for a local sqlite graph db:

```bash
cd deps/db-sync
pnpm run show-sqlite-checksum -- --db ~/Downloads/test.sqlite
```

Delete the graphs owned by a production user after an explicit confirmation:

```bash
cd deps/db-sync
pnpm delete-graphs-for-user --username alice
pnpm delete-graphs-for-user --user-id us-east-1:example-user-id
```

The delete script shows the owned graphs first and requires typing `DELETE`
before it calls the worker delete endpoint for each graph. Set
`DB_SYNC_BASE_URL` and `DB_SYNC_ADMIN_TOKEN` or pass `--base-url` and
`--admin-token` when running it.

Delete a user completely (owned graphs, memberships, keys, and user row):

```bash
cd deps/db-sync
pnpm run delete-user-totally -- --username alice
pnpm run delete-user-totally -- --user-id us-east-1:example-user-id
```

The script prints all linked graphs first, deletes owned graphs through the
admin graph delete endpoint, then removes the user's remaining D1 references.
It requires typing `DELETE` as confirmation.

### Node.js Adapter (self-hosted)

Build the adapter:

```bash
cd deps/db-sync
pnpm build:node-adapter
```

Run the adapter with Cognito auth:

```bash
DB_SYNC_PORT=8787 \
COGNITO_ISSUER=https://cognito-idp.us-east-1.amazonaws.com/us-east-1_dtagLnju8 \
COGNITO_CLIENT_ID=69cs1lgme7p8kbgld8n5kseii6 \
COGNITO_JWKS_URL=https://cognito-idp.us-east-1.amazonaws.com/us-east-1_dtagLnju8/.well-known/jwks.json \
node worker/dist/node-adapter.js
```

On the Node adapter, signed-in graph owners can create personal access tokens
for their graphs. Users with a Team or RTC group claim in their login token can
also create tokens for graphs shared with them. Signed-in users can list and
revoke their own tokens. This policy uses the login token claims and local graph
ownership without consulting Logseq Cloud for groups. To enable it on a
self-hosted Cloudflare Worker, set `DB_SYNC_PAT_ALLOW_GRAPH_OWNERS` to `true`
in the Worker variables.

Token management requires a verified Cognito ID token issued for the server's
`COGNITO_CLIENT_ID`. For users limited to their own graphs, the token list
includes `creatable-graphs`, the ready graphs that the user owns.

### Tests

Run db-sync tests (includes Node adapter tests):

```bash
cd deps/db-sync
pnpm test:node-adapter
```

### Page history compatibility

Build the Node adapter, CLI and Node DB worker in both checkouts. The master
checkout supplies the original server and two unmodified clients. Both
client versions sync an encrypted graph before and after the server upgrade
and exchange offline edits. One scenario forces a rollback in history storage.
The other runs the master server again, writes an edit, then upgrades again.
Both check that a fresh master client can download the complete graph and
that all three checksums agree. All services run on
loopback with a disposable test issuer. To run from `deps/db-sync`, use

```bash
MASTER_ROOT=/path/to/master node --test worker/history_compat_test.mjs
```

Set `CURRENT_DIST` to the absolute directory containing the candidate
`logseq-cli.js` and `db-worker-node.js` if they are built outside `static/`.

## Environment Variables

| Variable | Purpose |
| --- | --- |
| DB_SYNC_PORT | HTTP server port |
| DB_SYNC_HOST | Optional HTTP server bind address; use `127.0.0.1` for local-only test servers |
| DB_SYNC_BASE_URL | External base URL for asset links |
| DB_SYNC_ADMIN_TOKEN | Admin-only token (header `x-db-sync-admin-token`): passes the graph access check on sync and asset routes, and the operator graph deletion endpoints |
| DB_SYNC_DATA_DIR | Data directory for sqlite + assets |
| DB_SYNC_STORAGE_DRIVER | Storage backend selection (sqlite) |
| DB_SYNC_ASSETS_DRIVER | Assets backend selection (filesystem) |
| SENTRY_DSN | Sentry DSN |
| SENTRY_RELEASE | Release identifier for Sentry events and sourcemaps |
| SENTRY_ENVIRONMENT | Sentry environment name (prod, staging, etc.) |
| SENTRY_TRACES_SAMPLE_RATE | Traces sample rate (0.0 - 1.0) |
| COGNITO_ISSUER | Cognito issuer URL |
| COGNITO_CLIENT_ID | Cognito client id |
| COGNITO_JWKS_URL | Cognito JWKS URL |

### Mobile discussion push

Devices register with `PUT /mobile/push-device` and unregister with
`DELETE /mobile/push-device`. Keep `DISCUSSION_PUSH_ENABLED=false` while
applying D1 migrations 0008–0010 and deploying the matching Worker. These
migrations add the delivery queue, device preferences and preview fields.
The Worker omits comment previews for encrypted graphs.

Configure the provider credentials in the Worker environment:

- APNs: `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_PRIVATE_KEY` (PKCS#8 PEM)
  and `APNS_TOPIC` (mobile bundle ID).
- FCM: `FCM_PROJECT_ID`, `FCM_CLIENT_EMAIL` and `FCM_PRIVATE_KEY`
  (PKCS#8 PEM). The service account needs permission to send FCM messages.

Run `pnpm test:discussion-push` locally and verify delivery with signed
builds in staging before enabling production. With `DISCUSSION_PUSH_ENABLED=true`,
the cron processes due deliveries every minute.

## Notes
- Runtime and db-sync engineering guidance is consolidated in `../../docs/agent-guide/implemented/architecture/2026-08-24-logseq-runtime-and-engineering-guide.md`; current protocol and route definitions live under `src/logseq/db_sync/worker/`.
