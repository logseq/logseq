#!/usr/bin/env bash
set -euo pipefail

rtc=$(cd "$(dirname "$0")" && pwd)
outliner=$(cd "$rtc/../../outliner/formal" && pwd)
case "${1:-}" in
  Lean)
    run=(env ELAN_TOOLCHAIN=leanprover/lean4:v4.19.0)
    "${run[@]}" lean --version
    files=("$rtc"/*.lean "$outliner"/*.lean)
    ;;
  Veil)
    cd "${2:?Expected a Veil checkout}"
    lake build Veil
    files=("$rtc"/veil/*.lean "$outliner"/veil/*.lean)
    run=(lake env)
    ;;
  *)
    echo "Usage: bash $0 Lean | Veil <veil-directory>" >&2
    exit 2
    ;;
esac

# Load the Lake environment once. Each model still runs in its own Lean process.
echo "Checking ${#files[@]} $1 files"
printf '%s\0' "${files[@]}" | "${run[@]}" xargs -0 -P 3 -n 1 -t lean
