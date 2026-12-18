#!/bin/sh
# Download the sqlite-vec 0.1.9 amalgamation and normalize the C source
# name for dune. Invoked by the dune rule in this directory so the
# amalgamation is a build artifact rather than vendored generated code.
set -eu

VERSION=0.1.9
ZIP=sqlite-vec-$VERSION-amalgamation.zip
URL=https://github.com/asg017/sqlite-vec/releases/download/v$VERSION/$ZIP
SHA256=b87cdda12112657ba5ab8842f0088a4090982eaf41f22b2bd6d495b81765a8c9

curl -fsSL -o "$ZIP" "$URL"
if command -v sha256sum >/dev/null 2>&1; then
  echo "$SHA256  $ZIP" | sha256sum -c -
else
  echo "$SHA256  $ZIP" | shasum -a 256 -c -
fi
bsdtar=tar
if [ "${OS:-}" = Windows_NT ]; then bsdtar="$SYSTEMROOT/System32/tar.exe"; fi
unzip -o -q "$ZIP" sqlite-vec.c sqlite-vec.h 2>/dev/null || \
  "$bsdtar" -xf "$ZIP" sqlite-vec.c sqlite-vec.h
mv sqlite-vec.c sqlite_vec.c
rm -f "$ZIP"
