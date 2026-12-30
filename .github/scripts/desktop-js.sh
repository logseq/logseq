#!/usr/bin/env bash
set -euo pipefail

# The core plugin symlink resolves Vite at the root. --dev skips Rolldown's platform binding.
pnpm install --ignore-scripts --frozen-lockfile &
root_install=$!
pnpm --dir deps/ui install --ignore-workspace --ignore-scripts --frozen-lockfile &
ui_install=$!
status=0
wait "$root_install" || status=$?
wait "$ui_install" || status=$?
exit "$status"
