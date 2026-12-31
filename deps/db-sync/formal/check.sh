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
      db-sync)
        files=("$rtc"/veil/*.lean)
        ;;
      outliner)
        files=("$outliner"/veil/*.lean)
        ;;
      ci-db-sync|ci-outliner)
        # Fill idle slots beside the long outliner checks with a fifth of the sync models.
        LC_COLLATE=C
        models=("$rtc"/veil/*.lean)
        split=$(( ${#models[@]} / 5 ))
        if [[ $3 == ci-outliner ]]; then
          files=("$outliner"/veil/*.lean "${models[@]:0:split}")
        else
          files=("${models[@]:split}")
        fi
        ;;
      "")
        files=("$rtc"/veil/*.lean "$outliner"/veil/*.lean)
        ;;
      *)
        echo "Usage: bash $0 Lean | Veil <veil-directory> [db-sync|outliner|ci-db-sync|ci-outliner]" >&2
        exit 2
        ;;
    esac
    cd "${2:?Expected a Veil checkout}"
    lake build Veil
    run=(lake env)
    ;;
  *)
    echo "Usage: bash $0 Lean | Veil <veil-directory> [db-sync|outliner|ci-db-sync|ci-outliner]" >&2
    exit 2
    ;;
esac

# Load the Lake environment once. Each model still runs in its own Lean process.
echo "Checking ${#files[@]} $1 files"
printf '%s\0' "${files[@]}" | "${run[@]}" xargs -0 -P 3 -n 1 -t lean
