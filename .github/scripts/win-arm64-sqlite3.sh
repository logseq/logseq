#!/bin/sh
# Build the sqlite3 amalgamation for aarch64-pc-windows inside the arm64
# opam switch environment (clang-cl + MSVC arm64 libs) and install a
# pkg-config shim that conf-sqlite3/ocaml-sqlite3 consume. The db-worker
# build later overrides these symbols with its vendored copy, so the DLL
# is only needed by tooling that links the import lib directly.
set -eu

PREFIX=D:/sqlite3-arm64
VER=3500400
SHA256=1d3049dd0f830a025a53105fc79fd2ab9431aea99e137809d064d8ee8356b032

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"

curl -fsSL -o sqlite.zip "https://sqlite.org/2025/sqlite-amalgamation-$VER.zip"
echo "$SHA256  sqlite.zip" | sha256sum -c -
python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall()' sqlite.zip
cd "sqlite-amalgamation-$VER"

# opam exec supplies the MSVC environment (PATH/INCLUDE/LIB) injected by
# ocaml-env-msvcarm64; the compile must not rely on any mingw component.
opam exec --switch=arm64 -- env bash -c '
  set -eu
  clang-cl -O2 -DSQLITE_ENABLE_FTS5 -DSQLITE_ENABLE_JSON1 -DSQLITE_ENABLE_RTREE \
    -DSQLITE_ENABLE_COLUMN_METADATA -LD sqlite3.c -Fesqlite3.dll -link -implib:sqlite3.lib
'

mkdir -p "$PREFIX/bin" "$PREFIX/lib" "$PREFIX/include" "$PREFIX/lib/pkgconfig"
cp sqlite3.dll "$PREFIX/bin/"
cp sqlite3.lib "$PREFIX/lib/"
cp sqlite3.h sqlite3ext.h "$PREFIX/include/"

{
  echo 'prefix=D:/sqlite3-arm64'
  echo 'exec_prefix=${prefix}'
  echo 'libdir=${prefix}/lib'
  echo 'includedir=${prefix}/include'
  echo ''
  echo 'Name: SQLite'
  echo 'Description: SQL database engine (arm64 MSVC build)'
  echo 'Version: 3.50.4'
  echo 'Libs: -L${libdir} -lsqlite3'
  echo 'Cflags: -I${includedir}'
} > "$PREFIX/lib/pkgconfig/sqlite3.pc"

ls -la "$PREFIX/lib" "$PREFIX/bin"
echo "sqlite3 arm64 shim installed"
