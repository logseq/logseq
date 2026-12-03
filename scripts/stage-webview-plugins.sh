#!/bin/sh
# Stage the webview-island reference plugins into static/plugins/<id>/.
# Plugin sources live in the logseq/plugin-demos repository; this script
# copies built artifacts from a local checkout (PLUGIN_DEMOS_DIR, default
# a sibling checkout) or builds them there first when missing.
set -eu
demos="${PLUGIN_DEMOS_DIR:-$(cd "$(dirname "$0")/../.." 2>/dev/null && pwd)/plugin-demos}"
if [ ! -d "$demos/excalidraw" ]; then
  # reproducible packaging: fetch the pinned plugin sources rather than
  # depending on a hand-maintained sibling checkout
  git clone --depth 1 https://github.com/logseq/plugin-demos "$demos"
fi
if [ ! -f "$demos/excalidraw/dist/index.html" ] || [ ! -f "$demos/tldraw/dist/index.html" ]; then
  (cd "$demos" && sh build-webview.sh)
fi
for plugin in excalidraw tldraw; do
  rm -rf "static/plugins/$plugin"
  mkdir -p "static/plugins/$plugin"
  cp -r "$demos/$plugin/dist/." "static/plugins/$plugin/"
done
echo "staged webview plugins into static/plugins/"
