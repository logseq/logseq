#!/usr/bin/env bash
set -euo pipefail

temp=$RUNNER_TEMP
if [[ "$RUNNER_OS" == Windows ]]; then temp=$(cygpath -u "$temp"); fi
cd "$temp"
case "${1:?Missing archive operation}" in
  save)
    echo "${SDK?}" > native-build.sdk
    paths=(native-build native-build.sdk)
    if [[ -d sdl3 ]]; then paths+=(sdl3); fi
    tar -cf - "${paths[@]}" | zstd -T0 -1 -f -o native-tree.tar.zst
    ;;
  restore)
    # Do not let a broken download leave a partial build tree or SDK.
    staging=$(mktemp -d ./native-tree.XXXXXX)
    trap 'rm -rf "$staging"' EXIT
    zstd -dc native-tree.tar.zst | tar -C "$staging" -xf -
    test ! -e native-build && test ! -e sdl3 || exit 1
    mv "$staging" native-candidate
    if [[ -d native-candidate/sdl3 ]]; then mv native-candidate/sdl3 .; fi
    ;;
  activate)
    # SDK discovery needs the restored SDL3. Dune caches pkg-config output.
    if [[ -f native-candidate/native-build.sdk && "$(< native-candidate/native-build.sdk)" == "${SDK?}" ]]; then
      mv native-candidate/native-build .
      echo "hit=true"
    else
      echo "SDK changed, rebuilding native targets" >&2
    fi
    ;;
  *) exit 2 ;;
esac
