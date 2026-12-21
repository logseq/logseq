#!/bin/sh
# Build SDL3 for aarch64-pc-windows with MSVC inside the arm64 opam switch
# environment and install it in the MinGW-SDK-compatible layout that
# ocaml_host/build.py expects (bin/SDL3.dll, lib, include, lib/pkgconfig).
# Version matches the x64 desktop build (SDL3-devel-3.4.18-mingw). SDL3
# upstream supports MSVC arm64 officially; the build uses the Ninja
# generator and clang-cl from the VS2026 LLVM directory, both present in
# the switch environment.
set -eu

PREFIX=D:/sdl3-arm64
SDL_VERSION=3.4.18
SHA256=9c75cf16330322c217dedd2e0609f1124f1b54b8633e763467b4684d0f4334a3

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"

curl -fsSL -o sdl3.tgz "https://github.com/libsdl-org/SDL/releases/download/release-$SDL_VERSION/SDL3-$SDL_VERSION.tar.gz"
echo "$SHA256  sdl3.tgz" | sha256sum -c -
mkdir src && tar xzf sdl3.tgz -C src --strip-components=1

opam exec --switch=arm64 -- env bash -c '
  set -eu
  cd "$1"
  cmake -S src -B build -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER=clang-cl \
    -DCMAKE_C_COMPILER_TARGET=aarch64-pc-windows-msvc \
    -DCMAKE_CXX_COMPILER=clang-cl \
    -DCMAKE_CXX_COMPILER_TARGET=aarch64-pc-windows-msvc \
    -DSDL_SHARED=ON -DSDL_STATIC=OFF \
    -DCMAKE_INSTALL_PREFIX="D:/sdl3-arm64"
  cmake --build build --parallel
  cmake --install build
' -- "$work"

# build.py expects the mingw layout (bin/SDL3.dll) and a pkg-config file;
# cmake installs lib/SDL3.lib + bin/SDL3.dll already, the .pc is generated
# here because the MSVC build does not emit one.
mkdir -p "$PREFIX/lib/pkgconfig"
{
  echo 'prefix=D:/sdl3-arm64'
  echo 'exec_prefix=${prefix}'
  echo 'libdir=${prefix}/lib'
  echo 'includedir=${prefix}/include'
  echo ''
  echo 'Name: SDL3'
  echo 'Description: Simple DirectMedia Layer 3 (arm64 MSVC build)'
  echo "Version: $SDL_VERSION"
  echo 'Libs: -L${libdir} -lSDL3'
  echo 'Cflags: -I${includedir}'
} > "$PREFIX/lib/pkgconfig/sdl3.pc"

ls -la "$PREFIX/bin" "$PREFIX/lib" | head -10
echo "SDL3 arm64 installed"
