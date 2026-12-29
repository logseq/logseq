#!/bin/sh
# Pin the git-based opam deps declared by the (pin ...) stanzas in
# dune-project, then install the rest from the generated opam file.
# The pins live here rather than in logseq-db-worker.opam pin-depends
# because dune regenerates that file from dune-project
# (generate_opam_files) and the runtest diff check rejects hand edits.
set -eu
# Native Windows opam cannot resolve Cygwin's absolute /cygdrive paths.
(
  CDPATH='' cd -- "$(dirname -- "$0")/.."
  opam pin add -y -n logseq-native-http ../native-http
)
# Native Windows builds compile inside the opam root. Keep it short enough
# that package build paths stay within the Win32 MAX_PATH limit.
if [ "${OS:-}" = "Windows_NT" ] || uname -s 2>/dev/null | grep -qiE 'mingw|msys|cygwin_nt'; then
  opam_root=$(opam var root | tr -d '\r')
  case "$opam_root" in
    /*) opam_root=$(cygpath -w "$opam_root" 2>/dev/null || printf '%s' "$opam_root") ;;
  esac
  if [ "${#opam_root}" -gt 48 ] && [ "${LOGSEQ_ALLOW_LONG_OPAM_ROOT:-}" != 1 ]; then
    echo "opam root is too long for reliable native Windows builds: $opam_root" >&2
    echo "Create the switch under a short root such as C:\\opamroot, or set LOGSEQ_ALLOW_LONG_OPAM_ROOT=1 to override." >&2
    exit 1
  fi
fi
# GitHub-hosted runners disallow creating the loopback address inside
# bwrap (RTM_NEWADDR: Operation not permitted), which makes every sandboxed
# opam build fail. Clear the sandbox wrappers; CI runners are disposable.
opam option --global 'wrap-build-commands=[]'
opam option --global 'wrap-install-commands=[]'
opam option --global 'wrap-remove-commands=[]'
# CI can provide OPAM_PIN_LOCK with "repo ref sha" lines so the cache key
# and the pins installed in the switch describe the same upstream revisions.
pin_git() {
  package=$1
  pin=$2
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
  opam pin add -y -n "$package" "git+https://github.com/$repo#${locked_ref:-$ref}"
}
# Pin all three datascript packages at the same explicit version: the
# melange/native opam files constrain datascript_ocaml with {= version},
# and opam resolves unpinned versions inconsistently (~dev vs dev).
# Pin an explicit SHA, never a floating ref like #main: upstream commits
# would leak into CI builds untested, and Melange can only run datascript
# code free of native-only externals such as Marshal.*. Bump deliberately
# when upstream lands wanted changes.
DATASCRIPT_SHA=3c0db17ee4a1ef7303ae575a1484d220fc1b3642
pin_datascript() {
  # The explicit pins below cover DataScript's pin-depends. With a lock,
  # let those pins select the revisions without fetching a floating
  # ref first or replacing a restored switch's immutable pins.
  if [ -n "${OPAM_PIN_LOCK:-}" ]; then
    set -- --ignore-pin-depends "$@"
  fi
  opam pin add -y -n "$@" "git+https://github.com/logseq/datascript-ocaml.git#${DATASCRIPT_SHA}"
}
pin_datascript datascript_ocaml.dev
pin_datascript datascript-ocaml-melange.dev
pin_datascript datascript-ocaml-native.dev
# Collapse single-child roots after bulk retractions so CLJS can rebalance
# the index on its next deletion.
pin_git persistent_sorted_set_ocaml git+https://github.com/logseq/persistent-sorted-set-ocaml.git#82c3a28f9a330bd8417c6d10e5860b38b08ba099
# Pin the revision whose opam metadata no longer conflicts with dune 3.25;
# the 0.2.0 release is unbuildable in a fresh current switch.
pin_git melange-fest git+https://github.com/ahrefs/melange-fest.git#d12e265cd22e9b2d6c3f56e118853239b226a3bb
pin_git melange-edn-core git+https://github.com/logseq/melange-edn.git#8a0a320d7baa6564d1d9c717988e7eea799b766b
pin_git melange-edn-melange git+https://github.com/logseq/melange-edn.git#8a0a320d7baa6564d1d9c717988e7eea799b766b
pin_git melange-edn-native git+https://github.com/logseq/melange-edn.git#8a0a320d7baa6564d1d9c717988e7eea799b766b
pin_git melange-transit-core git+https://github.com/logseq/melange-transit.git#40573ed93df3b2c854d0bd887c2f8a8e90225df2
pin_git melange-transit-melange git+https://github.com/logseq/melange-transit.git#40573ed93df3b2c854d0bd887c2f8a8e90225df2
pin_git melange-transit-native git+https://github.com/logseq/melange-transit.git#40573ed93df3b2c854d0bd887c2f8a8e90225df2
pin_git codemirror-ml git+https://github.com/logseq/codemirror-ml.git#a273b6e10706a8bf9620f2eb620af2ccf34f33ac
moji_source=git+https://github.com/logseq/moji.git#a682256998f51d977e37d91300de6091c6e5fde8
pin_git moji "$moji_source"
pin_git moji-melange "$moji_source"
pin_git rrbvec git+https://github.com/logseq/rrbvec.git#main
if [ "${OPAM_INSTALL_LOCKED_PINS:-}" != 1 ]; then
  pin_git angstrom git+https://github.com/logseq/angstrom#fork
  pin_git xmlm git+https://github.com/logseq/xmlm#master
fi
opam pin add -y -n mldoc git+https://github.com/logseq/mldoc#bc0e57e8c0ef25080b97b96174274d1dc4f5f3d4
if [ "${OPAM_INSTALL_LOCKED_PINS:-}" = 1 ]; then
  : "${OPAM_PIN_LOCK:?OPAM_INSTALL_LOCKED_PINS requires OPAM_PIN_LOCK}"
  # Apply the locked parser revisions after mldoc's pin-depends.
  pin_git angstrom.dev git+https://github.com/logseq/angstrom#fork
  pin_git xmlm.dev git+https://github.com/logseq/xmlm#master
  # The dependency install below solves the full worker constraints once.
else
  # Floating pins need a refresh to detect moves at the same URL.
  opam update
  opam upgrade -y datascript_ocaml datascript-ocaml-melange datascript-ocaml-native persistent_sorted_set_ocaml melange-edn-core melange-edn-melange melange-edn-native melange-transit-core melange-transit-melange melange-transit-native rrbvec angstrom xmlm mldoc
fi
opam install . --deps-only --with-test --yes
# Path pins keep the same package version, so a restored cached switch would
# otherwise keep the previously compiled transport. Reinstall it after the
# dependency solve so dependents always compile against this checkout.
if [ "${OPAM_INSTALL_LOCKED_PINS:-}" = 1 ]; then
  # A partial switch cache can contain the previous revisions at the
  # same package versions. Rebuild their dependents in the same solve.
  opam reinstall -y logseq-native-http moji moji-melange \
    datascript_ocaml datascript-ocaml-native datascript-ocaml-melange \
    melange-edn-core melange-edn-melange melange-edn-native \
    melange-transit-core melange-transit-melange melange-transit-native
else
  opam reinstall -y logseq-native-http
fi

# Windows: the libsqlite3-0.dll bundled with the opam cygwin sysroot is
# built without JSON1/FTS5 (blocks_fts + json_each fail), so swap in the
# upstream prebuilt DLL — same soname and export set, pinned + hashed.
# `opam exec` puts this dir on PATH, so dune-built exes pick it up, and
# the release job also copies it next to main.exe for packaging.
if [ "${OS:-}" = "Windows_NT" ] || uname -s 2>/dev/null | grep -qiE 'mingw|msys|cygwin_nt'; then
  SQLITE_ZIP=sqlite-dll-win-x64-3500400.zip
  SQLITE_SHA256=56b8751cdbf6dcd8ac9a35508039e456692a402bc5ddf576c2b0eddb0fed8536
  SQLITE_BIN="$opam_root/.cygwin/root/usr/x86_64-w64-mingw32/sys-root/mingw/bin"
  if [ -d "$SQLITE_BIN" ]; then
    SQLITE_TMP="$(mktemp -d)"
    (
      cd "$SQLITE_TMP"
      curl -fsSL -o "$SQLITE_ZIP" "https://sqlite.org/2025/$SQLITE_ZIP"
      echo "$SQLITE_SHA256  $SQLITE_ZIP" | sha256sum -c -
      python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall()' "$SQLITE_ZIP"
    )
    cp "$SQLITE_TMP/sqlite3.dll" "$SQLITE_BIN/libsqlite3-0.dll"
    rm -rf "$SQLITE_TMP"
  fi
fi
