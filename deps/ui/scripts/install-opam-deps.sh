#!/bin/sh
# Minimal OCaml dependencies for the Web UI and native application library.
# Run after deps/db-worker/scripts/install-opam-deps.sh in the selected switch.
set -eu
# Native Windows opam cannot resolve Cygwin's absolute /cygdrive paths.
(
  CDPATH='' cd -- "$(dirname -- "$0")/.."
  opam pin add -y -n logseq-native-http ../native-http
)
# Native Windows builds compile inside the opam root. Keep it short enough
# that package build paths stay within the Win32 MAX_PATH limit.
if [ "${OS:-}" = "Windows_NT" ] || uname -s 2>/dev/null | grep -qiE 'mingw|msys|cygwin_nt'; then
  opam_root=$(opam var root)
  case "$opam_root" in
    /*) opam_root=$(cygpath -w "$opam_root" 2>/dev/null || printf '%s' "$opam_root") ;;
  esac
  if [ "${#opam_root}" -gt 48 ] && [ "${LOGSEQ_ALLOW_LONG_OPAM_ROOT:-}" != 1 ]; then
    echo "opam root is too long for reliable native Windows builds: $opam_root" >&2
    echo "Create the switch under a short root such as C:\\opamroot, or set LOGSEQ_ALLOW_LONG_OPAM_ROOT=1 to override." >&2
    exit 1
  fi
fi
# The Windows LUI WebView backend needs SDL3 headers at SDK build time.
if [ "${OS:-}" = Windows_NT ] && [ -n "${SDL3_DIR:-}" ]; then
  sdl_pkg_config_path=$(python3 ocaml_host/build.py --windows-sdl-pkg-config-path)
  export PKG_CONFIG_PATH="$sdl_pkg_config_path${PKG_CONFIG_PATH:+;$PKG_CONFIG_PATH}"
  pkg-config --exists sdl3
fi
# CI can provide OPAM_PIN_LOCK with "repo ref sha" lines so the cache key
# and the pins installed in the switch describe the same upstream revisions.
pin_git() {
  package=$1
  pin=$2
  shift 2
  repo_ref=${pin#git+https://github.com/}
  repo=${repo_ref%%#*}
  ref=${repo_ref##*#}
  locked_ref=
  if [ -n "${OPAM_PIN_LOCK:-}" ]; then
    if [ ! -f "$OPAM_PIN_LOCK" ]; then
      echo "OPAM_PIN_LOCK file not found: $OPAM_PIN_LOCK" >&2
      exit 1
    fi
    locked_ref=$(awk -v repo="$repo" -v ref="$ref" '$1 == repo && $2 == ref { print $3; exit }' "$OPAM_PIN_LOCK")
    if [ -z "$locked_ref" ]; then
      echo "Missing pin lock entry for $repo#$ref in $OPAM_PIN_LOCK" >&2
      exit 1
    fi
  fi
  opam pin add -y -n "$@" "$package" "git+https://github.com/$repo#${locked_ref:-$ref}"
}
# Set LUI_SOURCE to a local Git checkout when validating a LUI update.
# Commit the source changes first. Git pinning excludes ignored build output;
# path pinning would copy native and browser build caches into the switch.
if [ -n "${LUI_SOURCE:-}" ]; then
  opam pin add --kind=git -y -n lui "$LUI_SOURCE"
else
  opam pin add -y -n lui git+https://github.com/logseq/lui.git#f49309a5ddf9e764a833c5d2b566c9841fb13721
fi
moji_source=git+https://github.com/logseq/moji.git#a682256998f51d977e37d91300de6091c6e5fde8
pin_git moji "$moji_source"
pin_git moji-melange "$moji_source"
codemirror_source=git+https://github.com/logseq/codemirror-ml.git#a273b6e10706a8bf9620f2eb620af2ccf34f33ac
pin_git codemirror-ml "$codemirror_source"
pin_git logseq-native-modes "$codemirror_source" --subpath=integrations/logseq-native-modes
opam pin add -y -n ocaml-signal git+https://github.com/logseq/ocaml-signal.git#02e18cdc5e0ad672aa223f638eaa3ba52fc9421e
pin_git rrbvec git+https://github.com/logseq/rrbvec.git#main
pin_git melange-transit-core git+https://github.com/logseq/melange-transit.git#40573ed93df3b2c854d0bd887c2f8a8e90225df2
pin_git melange-transit-melange git+https://github.com/logseq/melange-transit.git#40573ed93df3b2c854d0bd887c2f8a8e90225df2
pin_git melange-transit-native git+https://github.com/logseq/melange-transit.git#40573ed93df3b2c854d0bd887c2f8a8e90225df2
pin_git melange-edn-core git+https://github.com/logseq/melange-edn.git#8a0a320d7baa6564d1d9c717988e7eea799b766b
pin_git melange-edn-melange git+https://github.com/logseq/melange-edn.git#8a0a320d7baa6564d1d9c717988e7eea799b766b
pin_git melange-edn-native git+https://github.com/logseq/melange-edn.git#8a0a320d7baa6564d1d9c717988e7eea799b766b
if [ "${OPAM_INSTALL_LOCKED_PINS:-}" = 1 ]; then
  : "${OPAM_PIN_LOCK:?OPAM_INSTALL_LOCKED_PINS requires OPAM_PIN_LOCK}"
else
  opam update lui ocaml-signal rrbvec melange-transit-core melange-transit-melange melange-transit-native melange-edn-core melange-edn-melange melange-edn-native
  opam upgrade -y lui ocaml-signal rrbvec melange-transit-core melange-transit-melange melange-transit-native melange-edn-core melange-edn-melange melange-edn-native
fi
# Desktop builds compile the checked-out SDK in the cached Dune tree.
if [ "${LUI_DEPS_ONLY:-}" = 1 ]; then
  opam install -y --deps-only lui
  set --
else
  set -- lui
fi
opam install -y logseq-native-http mcp-kit.0.2.0 "$@" moji moji-melange codemirror-ml logseq-native-modes ocaml-signal rrbvec melange-webapi melange-fetch \
  melange-transit-core melange-transit-melange melange-transit-native \
  melange-edn-core melange-edn-melange melange-edn-native \
  yojson ptime uri digestif spawn eqaf mtime markup base64 bigstringaf httpun httpun-ws ca-certs-nss domain-name tls mirage-crypto-pk
# Path and git pins keep the same package version, so a switch restored
# through the cache fallback keys would otherwise keep the previously
# compiled artifacts even after the pin target changed (`opam install` is a
# no-op for already-installed packages, and locked-pin mode deliberately
# skips update/upgrade). Reinstall them after the dependency solve so
# dependents always compile against this checkout.
opam reinstall -y logseq-native-http "$@" moji moji-melange codemirror-ml logseq-native-modes
