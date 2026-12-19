#!/usr/bin/env bash
# Per-boot watcher. Master compiles CLJS; refactor/lui compiles LUI via dune/vite.
set -euo pipefail
# shellcheck source=/dev/null
source "$(dirname "$0")/ocaml-env.sh"
exec pnpm watch
