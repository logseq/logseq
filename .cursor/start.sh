#!/usr/bin/env bash
# Per-boot watcher. Master compiles CLJS; refactor/lui compiles LUI via dune/vite.
set -euo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/ocaml-env.sh"
if [ ! -f static/js/db-worker.js ]; then
  bash "$(dirname "$0")/build-browser-worker.sh"
fi
exec pnpm watch
