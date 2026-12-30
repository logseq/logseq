#!/usr/bin/env bash
set -euo pipefail

# A validated switch also contains UI pins. Keep their declarations and the
# native SDK in the compatibility check, even when only the UI solve changed.
worker_inputs() {
  printf '%s\n' "${ImageOS:?}" "${RUNNER_ARCH:?}" "${OCAML_VERSION:?}" "${WORKER_RECIPES:?}"
  case "$RUNNER_OS" in
    macOS)
      xcodebuild -version
      xcrun --show-sdk-version
      if [[ "$RUNNER_ARCH" == ARM64 ]]; then
        brew list --versions pkg-config sqlite3 gmp libffi dylibbundler sdl3 webp | sort
      else
        pkg-config --modversion libffi sqlite3 gmp sdl3 libwebp
      fi
      ;;
    Windows)
      cat "$SDL3_DIR/include/SDL3/SDL_version.h" "$LIBWEBP_DIR/lib/pkgconfig/libwebp.pc"
      ;;
    Linux) pkg-config --modversion libffi sqlite3 gmp sdl3 libwebp ;;
    *) exit 1 ;;
  esac
  sed -E '/^[[:space:]]*(opam pin |pin_git |[[:alnum:]_]+_source=)/!d; s/^[[:space:]]+//; s|(lui\.git#)[0-9a-f]{40}|\1<commit>|g' \
    deps/ui/scripts/install-opam-deps.sh
  grep -Eo 'git\+https://github\.com/[^"[:space:]]+#[a-zA-Z0-9._/-]+' \
    deps/db-worker/scripts/install-opam-deps.sh | sort -u |
    awk 'FILENAME != "-" { locked["git+https://github.com/" $1 "#" $2] = $3; next }
         !($0 in locked) { print "Missing worker pin " $0 > "/dev/stderr"; exit 1 }
         { print $0, locked[$0] }' release-pins.txt -
}
worker_inputs | python3 -c 'import hashlib, sys; print("worker=worker-" + hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:24])'
