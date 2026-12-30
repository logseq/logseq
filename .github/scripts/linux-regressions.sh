#!/usr/bin/env bash
set -euo pipefail

# Share the slow restart and import/export cases with the shorter browser
# suite. Complementary filters keep new shared editor scenarios covered.
page_tests='^shared-.*(survives-restart|page-edn)$'
tests=_build/default/test/test_node/test

browser() {
  cd ocaml-e2e
  local failed=0
  timeout 5m node --test "$tests/test_undo_redo.js" || failed=1
  node --test --test-name-pattern fast-enter-creates-and-continues-numbered-lists "$tests/test_editor_basic.js" || failed=1
  node --test --test-name-pattern="$page_tests" "$tests/test_shared_editor_basic.js" || failed=1
  return "$failed"
}

shared_editor() {
  cd ocaml-e2e
  node --test --test-skip-pattern="$page_tests" "$tests/test_shared_editor_basic.js"
}

native() {
  xvfb-run -a -s '-screen 0 1440x1000x24' node --test ocaml-e2e/_build/default/native/test_native/native/test_shared_editor_native.js
}

native_ui() {
  (cd deps/ui && node _build/default/test/ui_test/test/test_main.js)
  xvfb-run -a -n 140 -s '-screen 0 1600x1000x24' node --test ocaml-e2e/smoke/linux-x11.cjs
  xvfb-run -a -n 140 node --test --test-concurrency=1 \
    ocaml-e2e/native/test_sdk_panes.cjs ocaml-e2e/native/test_plugin_navigation.cjs ocaml-e2e/native/test_file_editor.cjs
  local api_tests='^(scoped MCP reads|split search previews|Flashcards |SDK tab badge)'
  local pane_tests='^(native workspace |native tab history |native split search |focused block navigation |switching between single and split tabs |tool focus |tool-only |native-(workspace-number|core-plugin-toggles-and-search|chats-|search-enter-after-restoring-split|split-(terminal-|search-|selects-in-any-pane)))'
  xvfb-run -a -n 140 node --test --test-name-pattern="$api_tests" ocaml-e2e/native/test_http_api.cjs
  xvfb-run -a -n 140 node --test --test-name-pattern="$pane_tests" ocaml-e2e/native/test_cmdk.cjs
  fc-match --format '%{family} | %{file}\n' 'sans:charset=4e2d'
  (cd deps/ui && SDL_VIDEO_DRIVER=x11 OCAMLRUNPARAM=b xvfb-run -a -n 140 opam exec -- dune runtest)
}

# Only RTC needs the adapter. Build it alongside the other test suites.
build_adapter() (
  cd deps/db-sync
  pnpm install --ignore-workspace --frozen-lockfile
  pnpm build:node-adapter
)

native_rtc() {
  build_adapter
  # Keep the clipboard and display independent of the editor suite.
  xvfb-run -a -n 120 -s '-screen 0 1440x1000x24' node ocaml-e2e/native/run-rtc-linux.cjs
}

web_rtc() {
  build_adapter
  # These suites each start an adapter on port 8787.
  cd ocaml-e2e
  node parallel-runner.mjs test_rtc_shared_basic --rtc-retries 0 --timeout 180 \
    --log-dir "$RUNNER_TEMP/web-shared-rtc"
  node parallel-runner.mjs --rtc-retries 0 --timeout 120 \
    --only-shard 'test_rtc_extra_part2.js#1/4' --log-dir "$RUNNER_TEMP/web-rtc"
}

worker() {
  cd deps/db-worker
  _build/default/test/native/test_db_native.exe test '^undo-redo$'
  _build/default/test/native/test_db_sync_sim_native.exe test 'history-|^editor-|^merge-node-reference$'
}

status=0
report() {
  if ! wait "$1"; then
    echo "::error::$2 failed"
    status=1
  fi
  echo "::group::$2"
  cat "$RUNNER_TEMP/$2.log"
  echo "::endgroup::"
}
# Report all suites even if one fails.
case "${1:?Expected web or native}" in
  web)
    browser > "$RUNNER_TEMP/browser.log" 2>&1 &
    browser_pid=$!
    shared_editor > "$RUNNER_TEMP/shared_editor.log" 2>&1 &
    shared_pid=$!
    web_rtc > "$RUNNER_TEMP/web_rtc.log" 2>&1 &
    rtc_pid=$!
    report "$browser_pid" browser
    report "$shared_pid" shared_editor
    report "$rtc_pid" web_rtc
    ;;
  native)
    native > "$RUNNER_TEMP/native.log" 2>&1 &
    native_pid=$!
    native_ui > "$RUNNER_TEMP/native_ui.log" 2>&1 &
    ui_pid=$!
    native_rtc > "$RUNNER_TEMP/native_rtc.log" 2>&1 &
    rtc_pid=$!
    worker > "$RUNNER_TEMP/worker.log" 2>&1 &
    worker_pid=$!
    report "$native_pid" native
    report "$ui_pid" native_ui
    report "$rtc_pid" native_rtc
    report "$worker_pid" worker
    ;;
  *) exit 2 ;;
esac
exit "$status"
