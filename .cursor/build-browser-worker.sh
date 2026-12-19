#!/usr/bin/env bash
# Emit static/js/db-worker.js for LUI web. No-op on trees without the worker.
# Gulp watch does not clean static/, so this file survives pnpm watch.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cd "${root}"
if [ ! -f deps/db-worker/vite.config.mjs ]; then
  exit 0
fi
# shellcheck source=/dev/null
source "$(dirname "$0")/ocaml-env.sh"
(
  cd deps/db-worker
  opam exec -- dune build js_api
  pnpm exec vite build --mode browser
)
test -f "${root}/static/js/db-worker.js"
