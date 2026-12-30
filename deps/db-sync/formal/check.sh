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
    case "${3:-}" in
      db-sync|db-sync-1|db-sync-2)
        files=("$rtc"/veil/*.lean)
        half=$(( (${#files[@]} + 1) / 2 ))
        case "$3" in
          db-sync-1) files=("${files[@]:0:half}") ;;
          db-sync-2) files=("${files[@]:half}") ;;
        esac
        ;;
      outliner)
        files=("$outliner"/veil/*.lean)
        ;;
      "")
        files=("$rtc"/veil/*.lean "$outliner"/veil/*.lean)
        ;;
      *)
        echo "Usage: bash $0 Lean | Veil <veil-directory> [db-sync|db-sync-1|db-sync-2|outliner]" >&2
        exit 2
        ;;
    esac
    cd "${2:?Expected a Veil checkout}"
    lake build Veil
    run=(lake env)
    ;;
  *)
    echo "Usage: bash $0 Lean | Veil <veil-directory> [db-sync|outliner]" >&2
    exit 2
    ;;
esac

# Load the Lake environment once. Each model still runs in its own Lean process.
echo "Checking ${#files[@]} $1 files"
printf '%s\0' "${files[@]}" | "${run[@]}" xargs -0 -P 3 -n 1 -t lean
