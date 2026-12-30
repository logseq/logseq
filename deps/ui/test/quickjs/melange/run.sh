#!/bin/sh
# From a configured deps/ui switch with libs dependencies installed.
set -eu
cd "$(dirname "$0")/../../.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
build_dir=${1:-"$PWD/_build"}
opam exec -- dune build --build-dir="$build_dir" @test/quickjs/melange/melange test/quickjs/melange/probe.exe
entry="$build_dir/default/test/quickjs/melange/js/test/quickjs/melange"
(
  cd ../../libs
  for plugin in layout flashcards navigation; do
    ./node_modules/.bin/webpack --config webpack.config.quickjs.js --stats errors-warnings \
      --env plugin="$entry/$plugin.js" --env output="$out/$plugin.mjs"
  done
)
"$build_dir/default/test/quickjs/melange/probe.exe" "$out/layout.mjs" "$out/flashcards.mjs" "$out/navigation.mjs"
