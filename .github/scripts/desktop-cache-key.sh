#!/usr/bin/env bash
set -euo pipefail

# Match the existing refactor/lui CI switch keys on the two shared runners.
# A compatible toolchain with different pins must run both installers.
# Preserve the literal path used in the shared actions/cache archive version.
# shellcheck disable=SC2088
root='~/.opam'
: "${ImageOS:?Missing runner image name}"
case "$RUNNER_OS-$RUNNER_ARCH" in
  Linux-X64)
    key="Linux-opam-rlui-$OCAML_VERSION-$(git -C .release-lui rev-parse HEAD)-$PIN_HASH-$RECIPES"
    ;;
  macOS-ARM64)
    compatibility=$(
      {
        printf '%s\n' "$ImageOS"
        xcodebuild -version
        xcrun --show-sdk-version
        brew list --versions pkg-config sqlite3 gmp libffi dylibbundler sdl3 webp | sort
        cat .release-lui/lui.opam deps/db-worker/logseq-db-worker.opam deps/ui/dune-project
        sed -E 's/^[[:space:]]*(opam pin add -y -n lui )/  \1/; s/#[0-9a-f]{40}([^0-9a-f]|$)/#<commit>\1/g; s/^(DATASCRIPT_SHA=)[0-9a-f]{40}$/\1<commit>/' \
          deps/db-worker/dune-project deps/db-worker/scripts/install-opam-deps.sh deps/ui/scripts/install-opam-deps.sh
      } | shasum -a 256 | awk '{print $1}'
    )
    key="macOS-ARM64-opam-rlui-v2-$OCAML_VERSION-$compatibility-$PIN_HASH-$RECIPES"
    ;;
  *)
    prefix="desktop-opam-v1-$ImageOS-$RUNNER_ARCH-$OCAML_VERSION-"
    if [[ "$RUNNER_OS" == macOS ]]; then
      # Intel switches built against Homebrew libffi cannot use the SDK library.
      prefix="${prefix}sdk-ffi-$(pkg-config --modversion libffi)-"
    fi
    key="$prefix$PIN_HASH-$RECIPES"
    if [[ "$RUNNER_OS" == Windows || "$RUNNER_OS" == macOS ]]; then
      # Allow revision bumps, but never carry removed pins or a different
      # compiler, SDK or installation recipe into the next switch.
      compatibility=$(
        {
          printf '%s\n' "$prefix"
          if [[ "$RUNNER_OS" == Windows ]]; then
            cat "$SDL3_DIR/include/SDL3/SDL_version.h" "$LIBWEBP_DIR/lib/pkgconfig/libwebp.pc"
          else
            xcodebuild -version
            xcrun --show-sdk-version
            pkg-config --modversion sdl3 libwebp
          fi
          sed -E 's/^[[:space:]]*(opam pin add -y -n lui )/  \1/; s/#[0-9a-f]{40}([^0-9a-f]|$)/#<commit>\1/g; s/^(DATASCRIPT_SHA=)[0-9a-f]{40}$/\1<commit>/' \
            deps/db-worker/dune-project deps/db-worker/logseq-db-worker.opam deps/ui/dune-project \
            deps/db-worker/scripts/install-opam-deps.sh deps/ui/scripts/install-opam-deps.sh
        } | python3 -c 'import hashlib, sys; sys.stdout.write(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:24])'
      )
      echo "family=$compatibility-"
    fi
    echo "prefix=$prefix"
    if [[ "$RUNNER_OS" == Windows ]]; then
      root=C:/.opam
      echo "restore=worker-$key"
    else
      echo "restore=$prefix"
    fi
    ;;
esac
echo "sdk=${compatibility:-}"
echo "key=$key"
echo "root=$root"
