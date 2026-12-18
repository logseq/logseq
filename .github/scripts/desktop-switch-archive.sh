#!/usr/bin/env bash
set -euo pipefail

# Keep the two roots separate. Windows uses a short C: root and a D: checkout.
root="$HOME/.opam"
if [[ "$RUNNER_OS" == Windows ]]; then root=/c/.opam; fi
archive="$RUNNER_TEMP/desktop-switch"
mkdir -p "$archive"
transfer() {
  local dir=$1 file="$archive/$2.tar.zst"
  case "$mode" in
    save) tar -C "$dir" -cf - . | zstd -T0 -1 -o "$file" ;;
    restore)
      mkdir -p "$dir"
      zstd -dc "$file" | tar -C "$dir" -xf -
      ;;
  esac
}
mode=${1:?Missing archive operation}
case "$mode" in save|restore) ;; *) exit 2 ;; esac
transfer "$root" root
transfer _opam switch
