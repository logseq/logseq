---
name: esm-cjs-risk-scan
description: Scan Logseq ClojureScript Node targets for npm module loading risks, especially ESM-only packages that may fail when loaded through js/require or shadow-cljs require-based shims. Use when changing db-sync, publish, graph-parser, or other Node-targeted ClojureScript dependencies, debugging startup import errors, or auditing packages before dependency upgrades.
---

# ESM/CJS Risk Scan

Scan the remaining Node-targeted ClojureScript code for npm dependencies that may fail at runtime because shadow-cljs emits `require()` for a package that is ESM-only. Use it when changing db-sync, publish, graph-parser, or script dependencies, debugging startup import errors, or auditing dependency upgrades.

The Electron desktop target no longer exists. Do not use this scanner's old Electron runtime heuristics as evidence for current desktop code; native desktop and Melange worker code are outside this scan.

## Quick Start

```bash
# Default scan (all current Node-targeted CLJS sources)
node .agents/skills/esm-cjs-risk-scan/scripts/scan_esm_cjs_risk.mjs

# Scan only db-sync sources
node .agents/skills/esm-cjs-risk-scan/scripts/scan_esm_cjs_risk.mjs --scope db-sync

# Machine-readable output
node .agents/skills/esm-cjs-risk-scan/scripts/scan_esm_cjs_risk.mjs --format tsv
node .agents/skills/esm-cjs-risk-scan/scripts/scan_esm_cjs_risk.mjs --format json

# Full probe errors
node .agents/skills/esm-cjs-risk-scan/scripts/scan_esm_cjs_risk.mjs --verbose
```

## Parameters

| Parameter | Values | Default | Description |
|-----------|--------|---------|-------------|
| `--scope` | `all-node`, `db-sync` | `all-node` | Source directories and package locations to scan |
| `--format` | `table`, `tsv`, `json` | `table` | Output format |
| `--verbose` / `-v` | flag | off | Show full probe error messages |

## Scanned sources

`all-node` covers the ClojureScript sources still used by Node scripts, tests, db-sync, publish, graph-parser, and shared CLJS libraries:

- `deps/common/src`, `deps/common/test`
- `deps/db-sync/src`, `deps/db-sync/test`
- `deps/db/src`, `deps/db/script`, `deps/db/test`
- `deps/graph-parser/src`, `deps/graph-parser/script`, `deps/graph-parser/test`
- `deps/outliner/src`
- `deps/publish/src`, `deps/publish/test`
- `scripts/src`, `scripts/test`

Browser and worker bundles are intentionally excluded: their npm dependencies are resolved at bundle time rather than through a direct Node `require()` at startup.

## Import patterns

| Pattern | Kind | Meaning |
|---------|------|---------|
| `["pkg" :as x]` | `npm-import` | shadow-cljs npm import, normally compiled to `require()` for Node targets |
| `js/require "pkg"` | `js-require` | direct runtime `require()` |
| `dynamic-import "pkg"` | `dynamic-import` | asynchronous ESM `import()` |

nbb export suffixes such as `fs-extra$default` are normalized to the real module specifier (`fs-extra`) before metadata lookup and probing.

## Risk levels

| Risk | Meaning | Action |
|------|---------|--------|
| HIGH | Neither `require()` nor `import()` can load the package, or a direct `js/require` probe fails | Replace the package or load mechanism |
| MEDIUM | `import()` works but `require()` fails; shadow-cljs `require()` shims can break | Prefer `dynamic-import` or a CJS-compatible package |
| OK | `require()` succeeds, the package is a Node builtin, or the usage is otherwise loadable | No action needed |
| INFO | Relative or non-package usage | Informational only |

Node 22+ can often `require()` ESM when the package exports allow it, so `"type": "module"` alone is not a failure. Treat probe results as more authoritative than package metadata.

## Probe model

The scanner probes package loading from the owning package directories (`deps/db-sync`, `deps/publish`, `deps/db`, `deps/graph-parser`, `scripts`) and the repository root. `MODULE_NOT_FOUND` in a non-owning directory is neutral; real load errors such as `ERR_REQUIRE_ESM`, `ERR_PACKAGE_PATH_NOT_EXPORTED`, or syntax failures are significant when they occur in the owning directory.

Because probes run in plain Node, they are a pre-build approximation. For a high-risk result, confirm against the relevant shadow-cljs release output or runtime test before changing production code.

## Recommended fixes

- Use `(shadow.esm/dynamic-import "pkg")` for genuinely ESM-only packages.
- Use a CJS-compatible subpath or version when synchronous loading is required.
- Move dependency ownership into the package that actually imports it, then rerun the scanner.
- Keep Node builtins as builtins; do not add npm polyfill packages for `fs`, `path`, `url`, `util`, or `buffer` in Node targets.

## Script

- Main script: [scan_esm_cjs_risk.mjs](./scripts/scan_esm_cjs_risk.mjs)
