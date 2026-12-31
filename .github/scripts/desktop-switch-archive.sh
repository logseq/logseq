#!/usr/bin/env bash
set -euo pipefail

# Keep the two roots separate. Windows uses a short C: root and a D: checkout.
root="$HOME/.opam"
archive="$RUNNER_TEMP/desktop-switch"
if [[ "$RUNNER_OS" == Windows ]]; then
  # setup-ocaml puts Cygwin ahead of Git Bash on a fresh runner. Their
  # Unix drive prefixes differ, even for the same Windows directory.
  root=$(cygpath -u 'C:\.opam')
  archive=$(cygpath -u "$archive")
fi
mkdir -p "$archive"
case "${1:?Missing archive operation}" in
  save)
    tar -C "$root" -cf - . | zstd -T0 -1 -f -o "$archive/root.tar.zst"
    tar -C _opam -cf - . | zstd -T0 -1 -f -o "$archive/switch.tar.zst"
    ;;
  restore)
    # Stage beside each destination so moves stay on the same volume.
    if [[ -e "$root" || -L "$root" || -e _opam || -L _opam ]]; then
      echo "Cannot unpack a toolchain over an existing opam root or switch" >&2
      exit 1
    fi
    staged_root=$(mktemp -d "$root.XXXXXX")
    trap 'rm -rf "$staged_root" "${staged_switch:-}"' EXIT
    staged_switch=$(mktemp -d _opam.XXXXXX)
    (zstd -dc "$archive/root.tar.zst" | tar -C "$staged_root" -xf -) &
    root_pid=$!
    switch_args=(-C "$staged_switch" -xf -)
    if [[ "${OMIT_OPAM_SOURCES:-}" == true ]]; then
      switch_args+=(--exclude=./.opam-switch/sources)
    fi
    (zstd -dc "$archive/switch.tar.zst" | tar "${switch_args[@]}") &
    switch_pid=$!
    # Wait for both extractions before cleanup or publication.
    status=0
    wait "$root_pid" || status=$?
    wait "$switch_pid" || status=$?
    if ((status)); then exit "$status"; fi
    mv "$staged_root" "$root"
    if ! mv "$staged_switch" _opam; then
      mv "$root" "$staged_root"
      exit 1
    fi
    ;;
  *) exit 2 ;;
esac
