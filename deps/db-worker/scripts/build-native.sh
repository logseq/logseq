#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
python3 scripts/build_metadata.py --repo-root ../.. bin/build_metadata.ml
opam exec -- dune build bin/main.exe
