#!/bin/sh
# Build libwebp for aarch64-pc-windows with MSVC inside the arm64 opam
# switch environment. Static libs only — the ocaml_host dune files link
# webp statically on Windows. Installed in the mingw-compatible layout
# that build.py expects (lib/pkgconfig/libwebp.pc et al.).
set -eu

PREFIX=D:/libwebp-arm64
VERSION=1.4.0
SHA256=12af50c45530f0a292d39a88d952637e43fb2d4ab1883c44ae729840f7273381

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"

curl -fsSL -o libwebp.tgz "https://github.com/webmproject/libwebp/archive/refs/tags/v$VERSION.tar.gz"
echo "$SHA256  libwebp.tgz" | sha256sum -c -
mkdir src && tar xzf libwebp.tgz -C src --strip-components=1

opam exec --switch=arm64 -- env bash -c '
  set -eu
  cd "$1"
  cmake -S src -B build -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER=clang-cl \
    -DCMAKE_C_COMPILER_TARGET=aarch64-pc-windows-msvc \
    -DBUILD_SHARED_LIBS=OFF \
    -DWEBP_BUILD_ANIM_UTILS=OFF -DWEBP_BUILD_CWEBP=OFF -DWEBP_BUILD_DWEBP=OFF \
    -DWEBP_BUILD_GIF2WEBP=OFF -DWEBP_BUILD_IMG2WEBP=OFF -DWEBP_BUILD_VWEBP=OFF \
    -DWEBP_BUILD_WEBPINFO=OFF -DWEBP_BUILD_WEBPMUX=OFF -DWEBP_BUILD_EXTRAS=OFF \
    -DCMAKE_INSTALL_PREFIX="D:/libwebp-arm64"
  cmake --build build --parallel
  cmake --install build
' -- "$work"

# ocaml_host/dune links with GNU exact-file syntax (-l:libwebp.a). flexlink
# resolves the exact name verbatim, so ship GNU-style copies alongside the
# MSVC-named archives — identical COFF content, zero dune changes needed.
for pair in "webp.lib libwebp.a" "webpdemux.lib libwebpdemux.a" "sharpyuv.lib libsharpyuv.a"; do
  set -- $pair
  [ -f "$PREFIX/lib/$1" ] && cp "$PREFIX/lib/$1" "$PREFIX/lib/$2"
done

ls "$PREFIX/lib" | head -10
echo "libwebp arm64 installed"
