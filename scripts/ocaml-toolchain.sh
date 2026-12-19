#!/usr/bin/env bash
# Approved Logseq OCaml build toolchain for the CLI and its Melange/js_of_ocaml dependencies.
# These versions are tested together; do not upgrade one package independently.
set -euo pipefail

OCAML_VERSION="5.5.2"
OPAM_VERSION="2.6.1"
DUNE_VERSION="3.24.2"
MELANGE_VERSION="7.0.1-55"
JS_OF_OCAML_VERSION="6.5.0"
MELANGE_FEST_PIN="0.2.0"

TOOLCHAIN_PACKAGES=(
  "dune:${DUNE_VERSION}"
  "dune-build-info:${DUNE_VERSION}"
  "melange:${MELANGE_VERSION}"
  "js_of_ocaml:${JS_OF_OCAML_VERSION}"
  "js_of_ocaml-compiler:${JS_OF_OCAML_VERSION}"
  "melange-fest:${MELANGE_FEST_PIN}"
)

fail() {
  echo "ocaml-toolchain: $*" >&2
  exit 1
}

check_version() {
  local label=$1 expected=$2 actual=$3
  [ "$actual" = "$expected" ] || fail "expected $label $expected, got ${actual:-<missing>}"
}

installed_version() {
  opam list --color=never --installed --short --columns=version "$1" 2>/dev/null | head -n 1
}

pin_toolchain() {
  check_version opam "$OPAM_VERSION" "$(opam --version 2>/dev/null || true)"
  check_version ocamlc "$OCAML_VERSION" "$(opam exec -- ocamlc -version 2>/dev/null || true)"
  local spec package version
  for spec in "${TOOLCHAIN_PACKAGES[@]}"; do
    package=${spec%%:*}
    version=${spec##*:}
    opam pin add -y -n "$package" "$version" >/dev/null
  done
  opam install -y dune dune-build-info melange js_of_ocaml js_of_ocaml-compiler melange-fest
}

check_toolchain() {
  check_version opam "$OPAM_VERSION" "$(opam --version 2>/dev/null || true)"
  check_version ocamlc "$OCAML_VERSION" "$(opam exec -- ocamlc -version 2>/dev/null || true)"
  check_version ocamlopt "$OCAML_VERSION" "$(opam exec -- ocamlopt -version 2>/dev/null || true)"
  check_version dune "$DUNE_VERSION" "$(opam exec -- dune --version 2>/dev/null || true)"
  local spec package version
  for spec in "${TOOLCHAIN_PACKAGES[@]}"; do
    package=${spec%%:*}
    version=${spec##*:}
    check_version "$package" "$version" "$(installed_version "$package")"
  done
  echo "ocaml-toolchain: verified opam ${OPAM_VERSION}, OCaml ${OCAML_VERSION}, Dune ${DUNE_VERSION}, Melange ${MELANGE_VERSION}, js_of_ocaml ${JS_OF_OCAML_VERSION}, melange-fest ${MELANGE_FEST_PIN}"
}

case "${1:-check}" in
  install) pin_toolchain ;;
  check) check_toolchain ;;
  *) fail "usage: $0 [install|check]" ;;
esac
