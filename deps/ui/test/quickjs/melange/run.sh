#!/bin/sh
# From a configured deps/ui switch with libs dependencies installed.
set -eu
cd "$(dirname "$0")/../../.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
opam exec -- dune build @test/quickjs/melange/melange test/quickjs/melange/probe.exe
entry="$PWD/_build/default/test/quickjs/melange/js/test/quickjs/melange"
(
  cd ../../libs
  for plugin in layout flashcards navigation; do
    ./node_modules/.bin/webpack --config webpack.config.quickjs.js --stats errors-warnings \
      --env plugin="$entry/$plugin.js" --env output="$out/$plugin.mjs"
  done
)
_build/default/test/quickjs/melange/probe.exe "$out/layout.mjs" "$out/flashcards.mjs" "$out/navigation.mjs"
