#!/bin/sh
# Stage the webview-island reference plugins into static/plugins/<id>/.
# Plugin sources live in the logseq/plugin-demos repository; this script
# copies built artifacts from a local checkout (PLUGIN_DEMOS_DIR, default
# a sibling checkout) or builds them there first when missing.
set -eu
demos="${PLUGIN_DEMOS_DIR:-$(cd "$(dirname "$0")/../.." 2>/dev/null && pwd)/plugin-demos}"
if [ ! -d "$demos/.git" ]; then
  # reproducible packaging: fetch the pinned plugin sources rather than
  # depending on a hand-maintained sibling checkout
  git clone --depth 1 https://github.com/logseq/plugin-demos "$demos"
fi
# build whatever plugins the demos repo carries when artifacts are missing
if ! ls "$demos"/*/dist/index.html >/dev/null 2>&1; then
  (cd "$demos" && sh build-webview.sh)
fi
# the bundled set is just what the directory scan finds — the host
# learns everything else from the manifests at runtime
plugins=""
mkdir -p static/plugins
for dir in "$demos"/*/; do
  plugin="$(basename "$dir")"
  [ -f "$dir/manifest.json" ] || continue
  [ -f "$dir/dist/index.html" ] || continue
  rm -rf "static/plugins/$plugin"
  mkdir -p "static/plugins/$plugin"
  cp -r "$dir/dist/." "static/plugins/$plugin/"
  # Prebuilt bundles can contain only index.html.
  cp "$dir/manifest.json" "static/plugins/$plugin/manifest.json"
  plugins="$plugins\"$plugin\", "
done
printf '{ "plugins": [%s] }\n' "${plugins%, }" > static/plugins/index.json
echo "staged webview plugins into static/plugins/"
