#!/usr/bin/env bash
set -euo pipefail

temp=$RUNNER_TEMP
if [[ "$RUNNER_OS" == Windows ]]; then temp=$(cygpath -u "$temp"); fi
cd "$temp"
case "${1:?Missing archive operation}" in
  save)
    paths=(native-build)
    if [[ -d sdl3 ]]; then paths+=(sdl3); fi
    tar -cf - "${paths[@]}" | zstd -T0 -1 -f -o native-tree.tar.zst
    ;;
  restore)
    # Do not let a broken download leave a partial build tree or SDK.
    staging=$(mktemp -d ./native-tree.XXXXXX)
    trap 'rm -rf "$staging"' EXIT
    zstd -dc native-tree.tar.zst | tar -C "$staging" -xf -
    test ! -e native-build && test ! -e sdl3 || exit 1
    mv "$staging/native-build" .
    if [[ -d "$staging/sdl3" ]]; then mv "$staging/sdl3" .; fi
    ;;
  *) exit 2 ;;
esac
