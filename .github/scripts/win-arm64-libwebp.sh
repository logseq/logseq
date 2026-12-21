#!/bin/sh
# Build libwebp for aarch64-pc-windows with MSVC inside the arm64 opam
# switch environment. Static libs only — the ocaml_host dune files link
# webp statically on Windows. Installed in the mingw-compatible layout
# that build.py expects (lib/pkgconfig/libwebp.pc et al.).
set -eu

PREFIX=D:/libwebp-arm64
VERSION=1.6.0
SHA256=93a852c2b3efafee3723efd4636de855b46f9fe1efddd607e1f42f60fc8f2136

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"

curl -fsSL -o libwebp.tgz "https://github.com/webmproject/libwebp/archive/refs/tags/v$VERSION.tar.gz"
echo "$SHA256  libwebp.tgz" | sha256sum -c -
mkdir src && tar xzf libwebp.tgz -C src --strip-components=1

# libwebp only treats the Microsoft cl driver as MSVC. clang-cl therefore
# falls into the GNU flag table and NEON objects receive -mfpu=neon, which
# does not exist for aarch64-pc-windows-msvc (NEON is baseline there).
# Treat every MSVC-driver compiler alike; detected SIMD then uses no flag.
sed -i 's/if(MSVC AND CMAKE_C_COMPILER_ID STREQUAL "MSVC")/if(MSVC)/' \
  src/cmake/cpu.cmake

opam exec --switch=arm64 -- env bash -c '
  set -eu
  cd "$1"
  cmake -S src -B build -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER=clang-cl \
    -DCMAKE_C_COMPILER_TARGET=aarch64-pc-windows-msvc \
    -DCMAKE_CXX_COMPILER=clang-cl \
    -DCMAKE_CXX_COMPILER_TARGET=aarch64-pc-windows-msvc \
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

# build.py uses the mingw SDK layout, including the license payload that
# CMake does not install.
mkdir -p "$PREFIX/share/licenses/libwebp"
cp src/COPYING "$PREFIX/share/licenses/libwebp/COPYING"

ls "$PREFIX/lib" | head -10
echo "libwebp arm64 installed"
