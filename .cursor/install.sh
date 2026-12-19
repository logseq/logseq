#!/usr/bin/env bash
# Idempotent repo bootstrap for Grok Build Cloud Agent Builds.
# Run from the logseq repository root after checkout.
# Covers master (ClojureScript) and refactor/lui (OCaml / Melange / LUI).
set -euo pipefail

# shellcheck source=/dev/null
source "$(dirname "$0")/ocaml-env.sh"

pnpm install --frozen-lockfile

if [ -f deps.edn ]; then
  clojure -P -M:cljs
  clojure -P -M:test
fi

if [ -f bb.edn ]; then
  bb tasks >/dev/null
fi

# Master UX E2E: Java Playwright Chromium.
if [ -f clj-e2e/deps.edn ]; then
  (
    cd clj-e2e
    clojure -P -M:test
    java -cp "$(clojure -Spath -M:test)" com.microsoft.playwright.CLI install chromium
  )
fi

# refactor/lui: opam deps for db-worker + LUI, plus per-package npm extras.
if [ -f deps/db-worker/scripts/install-opam-deps.sh ]; then
  if [ -f deps/db-worker/pnpm-lock.yaml ]; then
    pnpm --dir deps/db-worker install --ignore-workspace --frozen-lockfile
  fi
  (
    cd deps/db-worker
    sh scripts/install-opam-deps.sh
  )
fi

if [ -f deps/ui/scripts/install-opam-deps.sh ]; then
  if [ -f deps/ui/pnpm-lock.yaml ]; then
    pnpm --dir deps/ui install --ignore-workspace --frozen-lockfile
  fi
  (
    cd deps/ui
    sh scripts/install-opam-deps.sh
  )
fi

if [ -f scripts/ocaml-toolchain.sh ] && command -v opam >/dev/null 2>&1; then
  bash scripts/ocaml-toolchain.sh check
fi

if [ -x node_modules/.bin/playwright ] || [ -f node_modules/.bin/playwright.cmd ]; then
  pnpm exec playwright install chromium
fi

# Browser db-worker the LUI UI loads as js/db-worker.js.
bash "$(dirname "$0")/build-browser-worker.sh"
