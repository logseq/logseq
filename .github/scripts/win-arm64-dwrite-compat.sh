#!/bin/sh
# Stage mingw-w64's C-compatible DirectWrite declarations for MSVC clang-cl.
# MSVC's DirectWrite SDK headers are C++-only, while LUI's DirectWrite backend
# is written against the C COM ABI. The declarations are pinned upstream
# inputs, patched only for compiler-specific anonymous-union and WINBOOL
# spellings, and copied into the OCaml include directory used by foreign stubs.
set -eu

commit=6163d8d39cb3b36e6fd4e2dd95cd80745140f0af
base="https://raw.githubusercontent.com/mingw-w64/mingw-w64/$commit/mingw-w64-headers/include"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fetch() {
  file=$1
  sha=$2
  curl -fsSL --retry 3 "$base/$file" -o "$work/$file"
  echo "$sha  $work/$file" | sha256sum -c - >/dev/null
}

fetch dcommon.h 651b1fd96f699a7080502c5c417b95473eb3c925c75fe53ec48b53358cc956aa
fetch dwrite.h 93e426e573c65ee606bbf07a6cd4a543aa65ae8b4b9502c9574859f33137a81c
fetch dwrite_1.h 967bbeaa75634306df86695c340fea2ba9a751d830306e817330643b945cc0d8
fetch dwrite_2.h 43f6c354fec94f775519f55146766ee1b67e774897d61bae6cf28e93f1779ed5
fetch dwrite_3.h da52b3b43c6723ec96f935989b44c5a76a25f838d1fbec9bc61a1fa0ff6991b8

python_path=$work/dwrite.h
if command -v cygpath >/dev/null 2>&1; then
  python_path=$(cygpath -w "$python_path")
fi
python3 - "$python_path" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
marker = "#define __dwrite_h__\n"
compat = r'''

/* clang-cl/MSVC compatibility for the WIDL C COM declarations. */
#ifndef __C89_NAMELESS
#if defined(__clang__) || defined(__GNUC__)
#define __C89_NAMELESS __extension__
#else
#define __C89_NAMELESS
#endif
#define __C89_NAMELESSSTRUCTNAME
#define __C89_NAMELESSSTRUCTNAME1
#define __C89_NAMELESSSTRUCTNAME2
#define __C89_NAMELESSSTRUCTNAME3
#define __C89_NAMELESSSTRUCTNAME4
#define __C89_NAMELESSSTRUCTNAME5
#define __C89_NAMELESSUNIONNAME
#define __C89_NAMELESSUNIONNAME1
#define __C89_NAMELESSUNIONNAME2
#define __C89_NAMELESSUNIONNAME3
#define __C89_NAMELESSUNIONNAME4
#define __C89_NAMELESSUNIONNAME5
#define __C89_NAMELESSUNIONNAME6
#define __C89_NAMELESSUNIONNAME7
#define __C89_NAMELESSUNIONNAME8
#endif

#if defined(_MSC_VER) && !defined(__MINGW32__)
typedef int WINBOOL;
#endif
'''
if compat in text:
    raise SystemExit(0)
if marker not in text:
    raise SystemExit("dwrite.h include guard marker not found")
path.write_text(text.replace(marker, marker + compat, 1), encoding="utf-8")
PY

stdlib=$(opam var lib | tr -d '\r')/ocaml
if command -v cygpath >/dev/null 2>&1; then
  stdlib=$(cygpath -u "$stdlib")
fi
cp "$work"/dcommon.h "$work"/dwrite.h "$work"/dwrite_1.h "$work"/dwrite_2.h "$work"/dwrite_3.h "$stdlib/"
echo "staged DirectWrite C compatibility headers in $stdlib"
