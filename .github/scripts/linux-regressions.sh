#!/usr/bin/env bash
set -euo pipefail

# Split shared editor cases across independent Chromium profiles and X displays.
page_tests='^shared-(saved-page-|pasted-image-|exports-|imports-|search-|tagged-block-)'
reference_tests='^shared-(page-reference-|history-restores-|block-reference-|query-|block-description-|link-form-)'
tests=_build/default/test/test_node/test
native_tests=ocaml-e2e/_build/default/native/test_native/native/test_shared_editor_native.js

browser() {
  cd ocaml-e2e
  local failed=0
  timeout 5m node --test "$tests/test_undo_redo.js" || failed=1
  node --test --test-name-pattern fast-enter-creates-and-continues-numbered-lists "$tests/test_editor_basic.js" || failed=1
  return "$failed"
}

browser_contracts() {
  node deps/ui/scripts/test-codemirror-ml-web.mjs
  LOGSEQ_UI_TEST_URL=http://localhost:3002 node --test \
    --test-name-pattern='Unicode page lookups|Zoom titles|editable title length|Only the zoomed' \
    deps/ui/test/graph_config_browser_test.mjs
}

pages() {
  cd ocaml-e2e
  node --test --test-name-pattern="$page_tests" "$tests/test_shared_editor_basic.js"
}

references() {
  cd ocaml-e2e
  node --test --test-name-pattern="$reference_tests" "$tests/test_shared_editor_basic.js"
}

shared_editor() {
  cd ocaml-e2e
  node --test --test-skip-pattern="$page_tests|$reference_tests" "$tests/test_shared_editor_basic.js"
}

native() {
  xvfb-run -a -s '-screen 0 1440x1000x24' node --test --test-skip-pattern="$page_tests|$reference_tests" "$native_tests"
}

native_pages() {
  xvfb-run -a -n 180 -s '-screen 0 1440x1000x24' node --test --test-name-pattern="$page_tests|$reference_tests" "$native_tests"
}

native_ui() {
  xvfb-run -a -n 140 -s '-screen 0 1600x1000x24' node --test ocaml-e2e/smoke/linux-x11.cjs
  xvfb-run -a -n 140 node --test --test-concurrency=1 \
    ocaml-e2e/native/test_sdk_panes.cjs ocaml-e2e/native/test_plugin_navigation.cjs ocaml-e2e/native/test_file_editor.cjs
}

native_panes() {
  local pane_tests='^(native workspace |native tab history |native split search |focused block navigation |switching between single and split tabs |tool focus |tool-only |native-(workspace-number|core-plugin-toggles-and-search|chats-|search-enter-after-restoring-split|split-(terminal-|search-|selects-in-any-pane)))'
  xvfb-run -a -n 160 node --test --test-name-pattern="$pane_tests" ocaml-e2e/native/test_cmdk.cjs
}

package_api() {
  xvfb-run -a -n 140 -s '-screen 0 1440x1000x24' node --test ocaml-e2e/native/test_http_api.cjs
}

package_editor() {
  local panes='^(pane shortcuts restore |block zoom, zoom out and history back |native-(split-(editor-focus-|divider-|wraps-|panes-|minimize-|keeps-|same-page-|create-page|nested-widths|repeat-right)|page-first-input|escape-clears-the-block-selection|journal-first-input))'
  xvfb-run -a -n 120 -s '-screen 0 1440x1000x24' node --test --test-name-pattern="$panes" ocaml-e2e/native/test_cmdk.cjs
}

package_graph() {
  xvfb-run -a -s '-screen 0 1440x1000x24' node --test --test-concurrency=1 \
    ocaml-e2e/native/test_code_table.cjs ocaml-e2e/native/test_templates.cjs
  LOGSEQ_BOOT_TRACE=1 LOGSEQ_NATIVE_E2E_SYNC_URL=http://127.0.0.1:0 \
    xvfb-run -a node --test ocaml-e2e/native/test_markdown_mirror.cjs
}

# Compile on a cache miss while the workflow builds the app.
if [[ $1 == adapter ]]; then
  cd deps/db-sync
  pnpm install --ignore-workspace --frozen-lockfile
  if [[ ${RTC_ADAPTER_CACHED:-false} != true ]]; then
    log="$RUNNER_TEMP/db-sync-deps.log"
    if ! clojure -P -M:cljs 2>&1 | tee "$log"; then
      grep -q 'status code: 429' "$log" || exit 1
      echo "Maven Central rate limited. Retrying dependency resolution via Google's Central mirror."
      clojure -Sforce -P -Sdeps '{:mvn/repos {"central" {:url "https://maven-central.storage-download.googleapis.com/maven2/"}}}' -M:cljs
    fi
    pnpm build:node-adapter
  fi
  test -s worker/dist/node-adapter.js
  exit 0
fi

wait_for_adapter() {
  local status
  read -r status < "$RUNNER_TEMP/rtc-status"
  cat "$RUNNER_TEMP/rtc-build.log"
  return "$status"
}

native_rtc() {
  wait_for_adapter
  node --test scripts/cli-concurrent-edit-stress.test.mjs scripts/cli-sync-stress-workflow.test.mjs
  # Keep the clipboard and display independent of the editor suite.
  xvfb-run -a -n 120 -s '-screen 0 1440x1000x24' node ocaml-e2e/native/run-rtc-linux.cjs
}

web_rtc() {
  wait_for_adapter
  # These suites each start an adapter on port 8787.
  cd ocaml-e2e
  node parallel-runner.mjs test_rtc_shared_basic --rtc-retries 0 --timeout 180 \
    --log-dir "$RUNNER_TEMP/web-shared-rtc"
  node parallel-runner.mjs --rtc-retries 0 --timeout 120 \
    --only-shard 'test_rtc_extra_part2.js#1/4' --log-dir "$RUNNER_TEMP/web-rtc"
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
case "${1:?Expected web, web-editor, native or package}" in
  web) lanes=(browser browser_contracts web_rtc) ;;
  web-editor) lanes=(pages references shared_editor) ;;
  native) lanes=(native native_pages native_ui native_panes native_rtc) ;;
  package) lanes=(package_api package_editor package_graph) ;;
  *) exit 2 ;;
esac
pids=()
for lane in "${lanes[@]}"; do
  "$lane" > "$RUNNER_TEMP/$lane.log" 2>&1 &
  pids+=("$!")
done
for i in "${!lanes[@]}"; do
  report "${pids[i]}" "${lanes[i]}"
done
exit "$status"
