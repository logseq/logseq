# Webview-Island Plugins: excalidraw and tldraw

## Problem

ADR `2026-12-03-cross-platform-plugin-system.md` adopts a single-track
portable plugin system with no WebView on any platform: semantic chrome,
a typed declarative UI tree, and a typed 2D drawing surface. That system
covers plugins whose UI is *composable widgets or drawings owned by the
host*. It does not cover **application-class plugins** — self-contained
interactive applications such as excalidraw and tldraw:

- They are mature, fast-moving applications (tens of thousands of lines),
  not widgets. Reimplementing them against the typed drawing vocabulary
  means forking the ecosystem permanently: every upstream feature
  (collaboration, arrow binding, hand-drawn stroke physics, infinite-canvas
  tile rendering) must be re-derived by hand.
- Their interaction model is canvas-internal: continuous pointer capture,
  pinch/pan/zoom compositing, offscreen tile caches, canvas text
  measurement. These are not representable as a closed vocabulary of
  lines/rects/paths without becoming a reimplementation of a canvas 2D
  context — i.e. a slow, worse WebView.
- They are the *content*, not the chrome. A whiteboard inside Logseq is
  embedded application content in exactly the sense a PDF or a video is —
  and the platform-extension boundary already accepts host-rendered PDF
  and media islands.

The user decided on 2026-12-04: support excalidraw and tldraw as plugins
through a sandboxed WebView island (方案 A), both embedding Logseq nodes
into the canvas, with scene files stored uniformly in the graph `assets`
directory.

## Relationship to the single-track decision

This ADR **amends** `2026-12-03-cross-platform-plugin-system.md` with a
narrow exception. It does not reopen the dual-track question:

- Ordinary plugins — commands, panels, widgets, themes, visualizations —
  remain on the single portable track (QuickJS + typed broker +
  declarative UI/drawing surface). The WebView island is **not** a general
  plugin UI channel.
- The portability contract stays typed. The plugin never touches host
  pixels, host DOM, or ambient network. The only channel in or out of the
  island is the same typed broker protocol the QuickJS track uses.
- The WebView is a *sandbox*, not a *host integration surface*: it is the
  boundary that keeps the untrusted rendering runtime away from the host,
  the same role the iframe already plays for untrusted remote content on
  web (`plugin_readme.ml`) and PDF/media islands on native.
- The manifest declares `kind: "webview"` explicitly. Users see what they
  install; marketplace review gates the kind so it does not become the
  path of least resistance for ordinary plugin UI.

## Proposal

### Plugin kind and artifact

A portable plugin manifest gains an optional kind discriminator:

```json
{
  "id": "logseq-excalidraw",
  "name": "Excalidraw",
  "version": "0.1.0",
  "kind": "webview",
  "entry": "index.html",
  "capabilities": ["graph-read", "db-query", "assets"]
}
```

- `kind` absent or `"headless"` → the existing QuickJS track (`main`
  ESM bundle). `kind: "webview"` → the artifact is a self-contained HTML
  document (`entry`, default `index.html`) with every script and style
  bundled; no runtime network access is required to render it.
- The **same HTML/JS artifact runs on every platform** — web iframe,
  Electron iframe, native WKWebView/Android WebView island — because the
  only host contact is the typed bridge.

### Sandbox construction

- **Web / Electron**: `<iframe sandbox="allow-scripts">` whose document is
  the artifact served from an opaque origin (blob URL or a dedicated
  plugin origin). Without `allow-same-origin` the plugin cannot reach
  host storage, cookies, or DOM even if the bundle is malicious; the
  sandbox is enforced by the browser, not by review.
- **Native**: a WebView island embedded as a LUI platform extension — the
  same architectural category as the existing PDF/media/editor-surface
  extensions, not a new rendering layer. JavaScript bridges on native
  carry only the typed protocol; no host object is injected into the page.
- **No ambient network**: the artifact is self-contained and the host
  applies a `connect-src 'none'` policy (web: iframe CSP/permissions;
  native: navigation/loading interception). Network access, when a plugin
  legitimately needs it, must go through the brokered `net` capability
  like every other plugin.

### Bridge: the same typed protocol

The island speaks the *same* numeric operation + payload encoding the
QuickJS bridge uses (`Plugin_protocol.decode_request`), transported over
`postMessage` (web) or the platform webview message channel (native):

```
plugin → host:  { ns: "logseq-plugin", id, op, payload }
host  → plugin: { ns: "logseq-plugin", id, ok, value | error }
host  → plugin: { ns: "logseq-plugin", event, args }      (subscriptions)
```

- Every message is validated by `Plugin_protocol` exactly as in the
  QuickJS bridge; capability checks, resource budgets (message bytes,
  string bytes, nodes, depth), and the closed mutation vocabulary are
  unchanged — the broker cannot tell which transport a request arrived on.
- Unlike the invocation-scoped QuickJS lifecycle, a WebView plugin is
  long-lived. Each bridge request executes against a fresh broker
  invocation capturing current editing context, so staleness rules are
  identical per request.
- Events (`graph-changed`, `theme-changed`, `settings-changed`) fan in
  over the same channel for subscribed plugins.
- A thin SDK shim (`sdk-webview.js`, a few hundred lines, part of the
  host-controlled artifact contract) exposes the typed API as JavaScript
  methods and Promise-returning calls. Plugin authors never write
  postMessage payloads by hand.

### Surfaces and presentation

- A WebView plugin presents as a full-area application surface, not a
  sidebar panel: whiteboards need the main content area. The host opens
  the surface from the plugin's chrome contribution (toolbar/palette) or
  from an asset reference in the graph (below).
- Multiple drawings are managed *inside* the plugin (its own document
  picker) in v1; the host does not multiplex surface instances. Per-file
  deep links (`logseq://plugin/<id>/<asset>` or a block embed) are the
  designed future extension, noted here so the asset layout below is
  forward-compatible.

### Scene storage: uniform files in graph assets

- Scene files live in the graph `assets/` directory:
  `assets/whiteboards/<name>.excalidraw` and `assets/whiteboards/<name>.tldr`
  (JSON documents in both cases). One file per drawing, owned by the
  plugin that wrote it; nothing plugin-private outside `assets/`.
- New broker requests under a new capability `assets`:

  | request | semantics |
  | --- | --- |
  | `Write_asset` (op 50) | atomic write of UTF-8 text or base64 bytes to a validated assets-relative path |
  | `Read_asset` (op 51) | read back, same encoding |
  | `List_assets` (op 52) | list one validated subdirectory |
  | `Delete_asset` (op 53) | remove one file |

  Paths are validated: relative segments only, no `..`, no leading `/`,
  confined to `<graph>/assets/`. Size caps match the bridge message
  budgets (a whiteboard scene is small JSON; media binaries are out of
  scope for this API in v1).
- Web implementation: the existing lightning-fs asset store
  (`src/assets/asset_store.ml`, `/<graph>/assets/<name>`). Native and
  sync propagation of asset files follow the platform's existing asset
  pipeline; sync conflict semantics for scene files are explicitly out
  of scope for v1 and recorded here as a known gap.

### Embedding Logseq nodes in the canvas

Both reference plugins embed graph nodes as first-class canvas objects:

- The plugin reads block/page content through the existing typed read
  API (`Get_block`, `Get_block_tree`, `Get_page`, `Datascript_query` for
  search) — no new host surface is needed for reads.
- An embedded node renders inside the canvas as a card (page title or
  block text summary) with the Logseq node identity stored in the
  canvas element's custom data. Activation (click) calls `Navigate` /
  `Open_sidebar` — already in the protocol — so embeds are live links
  into the graph.
- v1 insertion UX: an in-canvas picker inside the plugin (search input
  driven by `Datascript_query`/`Get_all_pages`), plus "insert current
  block/page" using `Get_editing_state`. Host-side drag-and-drop from
  the outliner into the island is a designed future extension (requires
  a drag payload type in the platform extension contract), not v1 scope.
- Embedded cards re-resolve on `graph-changed` events so renames/edits
  propagate into open canvases.

## Reference implementations

Two reference plugins in the `logseq/plugin-demos` repository, each a
vite-built single-file bundle:

1. `excalidraw` — `@excalidraw/excalidraw` in the island, scene JSON in
   `assets/whiteboards/*.excalidraw`, block/page embeds as card elements
   carrying the node uuid in `customData`, navigation through the
   bridge.
2. `tldraw` — `tldraw` in the island, scene JSON in
   `assets/whiteboards/*.tldr`, block/page embeds as custom shapes.

Plugin sources live outside this repository; only the host bridge, the
manifest/protocol extensions and the staging script
(`scripts/stage-webview-plugins.sh`) ship here. The bundles are
single-file artifacts because sandboxed iframes have an opaque origin —
every subresource request would be a CORS failure — which also makes
them work from `file://` or custom protocol handlers on native hosts.

## Addendum: manifest-driven asset blocks (implemented)

The first iteration hardcoded the two reference plugins in the host —
slash commands, the extension-to-plugin routing table and the scene
picker. That coupling was wrong: the host core must not know what
tldraw or excalidraw are. The shipped design is declaration-driven:

1. **The plugin manifest owns the type.** Each webview plugin's
   `manifest.json` declares `assetTypes`: the file extensions it owns
   and, per type, an optional slash creation command
   (`create.slash`/`create.description`). `plugin_manifest.ml` validates
   the shape; unknown keys remain hard errors.
2. **The registry is generated, not coded.**
   `scripts/stage-webview-plugins.sh` copies whatever plugin directories
   carry a manifest plus a built `dist/` and generates
   `plugins/index.json`. At startup the host fetches the index and each
   manifest and registers instances from the declarations alone —
   dropping a new plugin directory in is the entire integration.
3. **Slash commands are injected.** `popups_state` renders one item per
   declared `create` command under the PLUGINS group; the command id is
   `wbcreate/<ext>` and dispatch is prefix-based — no per-plugin host
   code anywhere in the chain.
4. **Rendering routes by declaration.** `asset_dom` asks the
   manifest-driven registry which plugin owns an asset extension; the
   lookup reaches the native-safe shared modules through hooks, so the
   (native-copied) editor/popup/asset modules never depend on the
   webview layer.
5. **Whiteboard scenes are ordinary assets.** A slash-created
   whiteboard writes its scene to `assets/<block-uuid>.<ext>` — the same
   shape as an uploaded file, so deletion, backup and sync behave
   uniformly. The block renders a static cover image the plugin exports
   alongside every save (`<cover-uuid>.png`, itself an asset so it
   syncs), stored in the block's `logseq.property/cover` property
   (asset-typed, hidden). Clicking the preview opens the fullscreen
   editor at `#/plugin/<id>/<scene>/<cover>`. Before the first export
   the block shows a placeholder driven by the img element's own
   load/error events. Every plugin write funnels through
   `Asset_store.write_asset`, which invalidates the object-url cache and
   updates the owning asset block's checksum/size through the worker's
   outliner pipeline — the checksum datoms are what asset sync keys off,
   so edits upload without any plugin-specific machinery.

The picker-based multi-board flow (`assets/whiteboards/`) remains as a
secondary entry for opening the plugins standalone.

## Alternatives considered

### Rebuild application plugins with host drawing primitives

A host implementation would have to reproduce pointer capture, text editing and collaboration for each upstream application. The maintenance cost would grow with every upstream release.

## Acceptance criteria

- One artifact per plugin runs unmodified in the web build's sandboxed
  iframe and (when the native island lands) the native WebView extension.
- The island cannot reach the network or host DOM: verified by sandbox
  construction, not by inspection of plugin behavior.
- Scene files round-trip through `assets/whiteboards/` via the brokered
  asset API; a hostile path (`../`, absolute) is rejected with a typed
  error.
- Logseq node embeds render in both canvases, navigate on activation,
  and refresh on graph-changed.
- The challenge log records implementation findings.

## Risks

- The exception can erode the single-track discipline: every plugin
  author will want the webview kind. Mitigation: marketplace review
  gates the kind; in-repo docs state plainly that ordinary UI in a
  webview is rejected.
- WebView island cost on mobile (memory per island) limits how many
  whiteboards can be open; v1 accepts one-at-a-time presentation.
- excalidraw/tldraw bundle sizes (megabytes of JS) make artifact size
  non-trivial; acceptable for app-class plugins, and the bundle is
  cached locally after install.
- Sync of scene files across devices is unimplemented in v1 (files are
  local). This is the same gap file assets had; recorded, not hidden.

## Questions answered

- Why not the typed drawing surface? — It cannot host excalidraw/tldraw
  without reimplementing them; the island treats them as embedded
  application content, like PDF/media.
- Does this reopen dual-track? — No. Ordinary plugins stay on the
  portable track; the webview kind is a gated exception for
  application-class plugins.
- Where do files live? — Uniformly in graph `assets/`
  (`assets/whiteboards/`), user decision 2026-12-04.
- Can canvas objects reference the graph? — Yes, both plugins embed
  Logseq nodes as live cards (user decision 2026-12-04), using existing
  typed read/navigation APIs.
