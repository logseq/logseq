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
# Tarball pins share no mutable git-cache state; same-repo multi-pins and
# parallel object migration corrupt opam's git download cache when driven
# by git-for-windows, so every pin below goes by tarball.
pin_tar() {
  opam pin add -y -n "$1" "$2"
}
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
DATASCRIPT_SHA=42e830657181f49eb5d8cbeac20460c9c7726293
pin_datascript() {
  # The explicit pins below cover DataScript's pin-depends. With a lock,
  # let those pins select the revisions without fetching a floating
  # ref first or replacing a restored switch's immutable pins.
  if [ -n "${OPAM_PIN_LOCK:-}" ]; then
    set -- --ignore-pin-depends "$@"
  fi
  opam pin add -y -n "$@" "https://github.com/logseq/datascript-ocaml/archive/${DATASCRIPT_SHA}.tar.gz"
}
pin_datascript datascript_ocaml.dev
pin_datascript datascript-ocaml-melange.dev
pin_datascript datascript-ocaml-native.dev
# Native DataScript uses strong references for restored index nodes.
# Pin the bounded LRU implementation so a graph scan cannot retain every node.
pin_tar persistent_sorted_set_ocaml https://github.com/logseq/persistent-sorted-set-ocaml/archive/22c94d410ab97a5ca04fa67d7857d3d07ab02f1f.tar.gz
# Pin the revision whose opam metadata no longer conflicts with dune 3.25;
# the 0.2.0 release is unbuildable in a fresh current switch.
pin_tar melange-fest https://github.com/ahrefs/melange-fest/archive/d12e265cd22e9b2d6c3f56e118853239b226a3bb.tar.gz
pin_tar melange-edn-core https://github.com/logseq/melange-edn/archive/refs/heads/main.tar.gz
pin_tar melange-edn-melange https://github.com/logseq/melange-edn/archive/refs/heads/main.tar.gz
pin_tar melange-edn-native https://github.com/logseq/melange-edn/archive/refs/heads/main.tar.gz
pin_tar melange-transit-core https://github.com/logseq/melange-transit/archive/refs/heads/main.tar.gz
pin_tar melange-transit-melange https://github.com/logseq/melange-transit/archive/refs/heads/main.tar.gz
pin_tar melange-transit-native https://github.com/logseq/melange-transit/archive/refs/heads/main.tar.gz
pin_tar rrbvec https://github.com/logseq/rrbvec/archive/refs/heads/main.tar.gz
# mirage-crypto fork: x86 intrinsics guarded for MSVC arm64. Four same-repo
# packages — tarball pins, zero shared git-cache state.
MC_SHA=cf6d1acf7ba5d32721de194ee6f7e6a3c73c3725
pin_tar mirage-crypto.2.4.1 https://github.com/logseq/mirage-crypto/archive/${MC_SHA}.tar.gz
pin_tar mirage-crypto-rng.2.4.1 https://github.com/logseq/mirage-crypto/archive/${MC_SHA}.tar.gz
pin_tar mirage-crypto-pk.2.4.1 https://github.com/logseq/mirage-crypto/archive/${MC_SHA}.tar.gz
pin_tar mirage-crypto-ec.2.4.1 https://github.com/logseq/mirage-crypto/archive/${MC_SHA}.tar.gz
# alcotest fork: MSVC underscore fd duplication calls
# single-pin repo: no cache race, and git pins keep dune subst working
opam pin add -y -n alcotest.1.10.2 git+https://github.com/logseq/alcotest-1#e5f94227083f817f32c0f82652ffa4837c1e20f5
opam pin add -y -n eio.1.7 git+https://github.com/logseq/eio#msvc-shims-1.7
# eio_windows lives in the same repo but must be pinned separately to receive
# the fork's MSVC fixes; tarball pin avoids the same-repo git cache race.
EIO_SHA=1abd3ff299d2d57293d0bea09612d2fbfa3d0a56
pin_tar eio_windows.1.7 https://github.com/logseq/eio/archive/${EIO_SHA}.tar.gz

if [ "${OPAM_INSTALL_LOCKED_PINS:-}" != 1 ]; then
  pin_tar angstrom https://github.com/logseq/angstrom/archive/refs/heads/fork.tar.gz
  pin_tar xmlm https://github.com/logseq/xmlm/archive/refs/heads/master.tar.gz
fi
opam pin add -y -n mldoc git+https://github.com/logseq/mldoc#bc0e57e8c0ef25080b97b96174274d1dc4f5f3d4
if [ "${OPAM_INSTALL_LOCKED_PINS:-}" = 1 ]; then
  : "${OPAM_PIN_LOCK:?OPAM_INSTALL_LOCKED_PINS requires OPAM_PIN_LOCK}"
  # Apply the locked parser revisions after mldoc's pin-depends.
  pin_tar angstrom.dev https://github.com/logseq/angstrom/archive/refs/heads/fork.tar.gz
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
opam reinstall -y logseq-native-http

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
