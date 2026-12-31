#!/bin/sh
set -eu

ui=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
root=$(CDPATH= cd -- "$ui/../.." && pwd)
worker="$root/deps/db-worker"
switch=$(opam switch show)
prefix=$(opam var prefix)
opam_root=$(opam var root)
run=$(mktemp -d "${TMPDIR:-/tmp}/quickjs-sdk.XXXXXX")
trap 'rm -rf "$run"' EXIT HUP INT TERM
mkdir -p "$ui/_build" "$worker/_build" "$run/state"
touch "$run/state/.quickjs-sdk-probe"

dune_in() (
  project=$1
  shift
  cd "$project"
  env -i HOME="$HOME" PATH="$prefix/bin:$PATH" OPAMROOT="$opam_root" OPAMSWITCH="$switch" \
    LOGSEQ_SHARED_QUERY_SCI="${LOGSEQ_SHARED_QUERY_SCI:-0}" dune "$@"
)

dune_in "$worker" build --build-dir="$worker/_build/quickjs-sdk" bin/main.exe &
worker_pid=$!
pnpm --dir "$root/libs" run typecheck:quickjs &
types_pid=$!
dune_in "$ui" build --build-dir="$ui/_build/quickjs-sdk" \
  native/logseq_ui_native.cmxa js_app test/quickjs/sdk_read_probe.exe \
  test/quickjs/sdk_command_probe.exe test/quickjs/package_probe.exe test/quickjs/ui_probe.exe \
  core_plugins/browser/test/browser_probe.exe core_plugins/chats/test/chats_probe.exe test/quickjs/local_services_probe.exe
wait "$worker_pid"
wait "$types_pid"
node "$ui/test/quickjs/local_services_probe.mjs" "$ui/_build/quickjs-sdk/default/test/quickjs/local_services_probe.exe"
dune_in "$ui" runtest --force --build-dir="$ui/_build/quickjs-sdk" test/quickjs core_plugins/layout/test core_plugins/flashcards/test
sh "$ui/test/quickjs/melange/run.sh" "$ui/_build/quickjs-sdk"
pnpm --dir "$root/libs" run build:quickjs \
  --env "plugin=$ui/test/quickjs/read_plugin.ts" --env "output=$run/plugin.mjs"
env -i HOME="$run/state" PATH="$prefix/bin:$PATH" \
  LOGSEQ_ROOT_DIR="$run/state" LOGSEQ_GRAPHS_DIR="$run/graphs" \
  LOGSEQ_UI_STATE_DIR="$run/ui" LOGSEQ_NO_LOGIN_DAEMON=1 \
  LOGSEQ_DB_WORKER_BIN="$worker/_build/quickjs-sdk/default/bin/main.exe" \
  "$ui/_build/quickjs-sdk/default/test/quickjs/sdk_read_probe.exe" "$run/plugin.mjs"
pnpm --dir "$root/libs" run build:quickjs \
  --env "plugin=$ui/test/quickjs/command_plugin.ts" --env "output=$run/command.mjs"
mkdir -p "$run/command-state"
touch "$run/command-state/.quickjs-sdk-probe"
env -i HOME="$run" PATH="$prefix/bin:$PATH" \
  LOGSEQ_ROOT_DIR="$run/command-state" LOGSEQ_GRAPHS_DIR="$run/command-graphs" \
  LOGSEQ_UI_STATE_DIR="$run/command-ui" LOGSEQ_NO_LOGIN_DAEMON=1 \
  LOGSEQ_DB_WORKER_BIN="$worker/_build/quickjs-sdk/default/bin/main.exe" \
  "$ui/_build/quickjs-sdk/default/test/quickjs/sdk_command_probe.exe" "$run/command.mjs"

pnpm --dir "$root/libs" run build:quickjs \
  --env "plugin=$ui/test/quickjs/ui_plugin.ts" --env "output=$run/ui.mjs"
for probe in ui browser chats; do
  probe_dir="core_plugins/$probe/test"
  if [ "$probe" = ui ]; then probe_dir=test/quickjs; fi
  mkdir -p "$run/$probe-state"
  touch "$run/$probe-state/.quickjs-sdk-probe"
  env -i HOME="$run" PATH="$prefix/bin:$PATH" \
    LOGSEQ_ROOT_DIR="$run/$probe-state" LOGSEQ_GRAPHS_DIR="$run/$probe-graphs" \
    LOGSEQ_UI_STATE_DIR="$run/$probe-ui" LOGSEQ_NO_LOGIN_DAEMON=1 \
    LOGSEQ_DB_WORKER_BIN="$worker/_build/quickjs-sdk/default/bin/main.exe" \
    "$ui/_build/quickjs-sdk/default/$probe_dir/${probe}_probe.exe" "$run/ui.mjs"
done

pnpm --dir "$root/libs" run build:quickjs \
  --env "plugin=$ui/test/quickjs/lifecycle_plugin.ts" --env "output=$run/lifecycle.mjs"
pnpm --dir "$root/libs" run build:quickjs \
  --env "plugin=$ui/test/quickjs/empty_read_plugin.ts" --env "output=$run/empty-read.mjs"
mkdir -p "$run/package-state" "$run/www"
touch "$run/package-state/.quickjs-sdk-probe"
printf '%s' '{"id": "lifecycle-probe", "name": "Lifecycle probe", "version": "0.0.1", "main": "main.mjs", "capabilities": ["editor-command", "editor-read"]}' > "$run/www/manifest.json"
cp "$run/lifecycle.mjs" "$run/www/main.mjs"
port=$((20000 + $$ % 20000))
python3 -m http.server "$port" --directory "$run/www" >/dev/null 2>&1 &
www_pid=$!
for i in 1 2 3 4 5 6 7 8 9 10; do
  curl -sf -o /dev/null "http://127.0.0.1:$port/manifest.json" && break
  sleep 0.2
done
trap 'rm -rf "$run"; kill $www_pid 2>/dev/null || true' EXIT HUP INT TERM
env -i HOME="$run/package-state" PATH="$prefix/bin:$PATH" \
  LOGSEQ_ROOT_DIR="$run/package-state" LOGSEQ_GRAPHS_DIR="$run/package-graphs" \
  LOGSEQ_UI_STATE_DIR="$run/package-ui" LOGSEQ_NO_LOGIN_DAEMON=1 \
  LOGSEQ_DB_WORKER_BIN="$worker/_build/quickjs-sdk/default/bin/main.exe" \
  "$ui/_build/quickjs-sdk/default/test/quickjs/package_probe.exe" \
  "$run/lifecycle.mjs" "$run/empty-read.mjs" "http://127.0.0.1:$port"
