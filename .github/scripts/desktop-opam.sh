#!/usr/bin/env bash
set -euo pipefail

: "${OCAML_VERSION:?Missing OCAML_VERSION}"
: "${OPAM_VERSION:=2.6.1}"

# Install only the approved opam CLI. All project pins use Git, so macOS runners do not need
# to build secondary version control systems from source.
case "$RUNNER_OS-$RUNNER_ARCH" in
  Linux-X64)
    platform=x86_64-linux
    sha=b533d393a6967150d6ef41cb3d71e147e93ecbabeb59e921aa412c0ae79ebe3d ;;
  Linux-ARM64)
    platform=arm64-linux
    sha=8b24ef2f3f44a31763f54878454fb52afa1f2db7e00abed58b8d4e7ee7e290a6 ;;
  macOS-ARM64)
    platform=arm64-macos
    sha=3e7f67bda3ba0bf72f597917b17dc337ed5a1bd48224df8b747bb35ce05c569e ;;
  macOS-X64)
    platform=x86_64-macos
    sha=c5bb19c813ae9a4317b5ff2845ba52a51c96648c08faa0ecc14900fb61b198c7 ;;
  Windows-X64)
    platform=x86_64-windows.exe
    sha=2548f0592abfa728432c85ef6d08bf97c295c1859ddca61876e33884336c130c
    export OPAMROOT='C:\.opam'
    echo "OPAMROOT=$OPAMROOT" >> "$GITHUB_ENV" ;;
  *) exit 1 ;;
esac

bin="$RUNNER_TEMP/opam-bin"
mkdir -p "$bin"
file=opam
if [[ "$RUNNER_OS" == Windows ]]; then file=opam.exe; fi
(
  cd "$bin"
  curl -fsSL --retry 3 "https://github.com/ocaml/opam/releases/download/${OPAM_VERSION}/opam-${OPAM_VERSION}-${platform}" -o "$file"
  if [[ "$RUNNER_OS" == Windows ]]; then
    echo "$sha  $file" | sha256sum -c -
  else
    echo "$sha  $file" | shasum -a 256 -c -
  fi
  chmod +x "$file"
)
echo "$bin" >> "$GITHUB_PATH"
if [[ "$CACHE_HIT" != true ]]; then
  "$bin/$file" init --bare --no-setup --disable-sandboxing -y
  "$bin/$file" switch create . "ocaml-base-compiler.$OCAML_VERSION" -y
fi
test "$("$bin/$file" --version)" = "$OPAM_VERSION"
test "$("$bin/$file" exec -- ocamlc -version)" = "$OCAML_VERSION"
