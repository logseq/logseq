#!/usr/bin/env bash
set -euo pipefail

source_url=$(sed -n 's/^moji_source=//p' deps/ui/scripts/install-opam-deps.sh)
test -n "$source_url"
grep -Fq "$source_url" deps/db-worker/dune-project
grep -Fq "$source_url" cli/dune-project
opam pin add -yn moji "$source_url"
opam pin add -yn moji-melange "$source_url"
opam install -y dune.3.24.2 ocamlfind melange.7.0.1-55 moji moji-melange
