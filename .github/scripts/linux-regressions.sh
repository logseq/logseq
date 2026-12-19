#!/usr/bin/env bash
set -euo pipefail

browser() {
  cd ocaml-e2e
  tests=_build/default/test/test_node/test
  timeout 5m node --test "$tests/test_undo_redo.js"
  node --test --test-name-pattern fast-enter-creates-and-continues-numbered-lists "$tests/test_editor_basic.js"
  node --test "$tests/test_shared_editor_basic.js"
}

native_and_rtc() {
  xvfb-run -a -s '-screen 0 1440x1000x24' node --test ocaml-e2e/_build/default/native/test_native/native/test_shared_editor_native.js
  xvfb-run -a -s '-screen 0 1440x1000x24' node ocaml-e2e/native/run-rtc-linux.cjs
}

web_rtc() {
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
  _build/default/test/native/test_db_sync_sim_native.exe test 'history-'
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
# Each runner owns its adapter and reports both processes even on failure.
case "${1:?Expected web or native}" in
  web)
    browser > "$RUNNER_TEMP/browser.log" 2>&1 &
    browser_pid=$!
    web_rtc > "$RUNNER_TEMP/web_rtc.log" 2>&1 &
    rtc_pid=$!
    report "$browser_pid" browser
    report "$rtc_pid" web_rtc
    ;;
  native)
    native_and_rtc > "$RUNNER_TEMP/native.log" 2>&1 &
    native_pid=$!
    worker > "$RUNNER_TEMP/worker.log" 2>&1 &
    worker_pid=$!
    report "$native_pid" native
    report "$worker_pid" worker
    ;;
  *) exit 2 ;;
esac
exit "$status"
