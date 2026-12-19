#!/usr/bin/env bash
# macOS system tools for Grok Build Cloud Agent Builds (refactor/lui).
# Image already ships Homebrew, Node.js (pnpm/Yarn), Python, Java, and a C toolchain.
# Scripts run in /bin/bash 3.2 and do not read ~/.zshrc; keep PATH in this file.
set -euo pipefail
cd /tmp

CLOJURE_VERSION="1.12.4.1618"
BABASHKA_VERSION="1.12.215"
OCAML_VERSION="5.5.2"
OPAM_VERSION="2.6.1"
OPAM_SHA256="3e7f67bda3ba0bf72f597917b17dc337ed5a1bd48224df8b747bb35ce05c569e"
BB_SHA256="a7e791110f3f873e3e26264eb471701d0bb5d8e1d1377b7d3132559fc4296417"

if command -v brew >/dev/null 2>&1; then
  export PATH="$(brew --prefix)/bin:${PATH}"
fi

# LUI native deps. Match refactor-lui.yml macos job (unversioned brew formulae).
brew install pkg-config sqlite3 gmp libffi sdl3 webp cmake

if ! command -v rlwrap >/dev/null 2>&1; then
  brew install rlwrap
fi

if ! command -v clojure >/dev/null 2>&1; then
  curl -fsSL -o /tmp/clojure-posix-install.sh \
    "https://github.com/clojure/brew-install/releases/download/${CLOJURE_VERSION}/linux-install.sh"
  chmod +x /tmp/clojure-posix-install.sh
  sudo /tmp/clojure-posix-install.sh
  rm -f /tmp/clojure-posix-install.sh
fi

if ! command -v bb >/dev/null 2>&1; then
  curl -fsSL -o /tmp/babashka.tar.gz \
    "https://github.com/babashka/babashka/releases/download/v${BABASHKA_VERSION}/babashka-${BABASHKA_VERSION}-macos-aarch64.tar.gz"
  echo "${BB_SHA256}  /tmp/babashka.tar.gz" | shasum -a 256 -c -
  sudo tar -xzf /tmp/babashka.tar.gz -C /usr/local/bin bb
  rm -f /tmp/babashka.tar.gz
fi

if ! command -v opam >/dev/null 2>&1; then
  curl -fsSL -o /tmp/opam \
    "https://github.com/ocaml/opam/releases/download/${OPAM_VERSION}/opam-${OPAM_VERSION}-arm64-macos"
  echo "${OPAM_SHA256}  /tmp/opam" | shasum -a 256 -c -
  sudo install -m 0755 /tmp/opam /usr/local/bin/opam
  rm -f /tmp/opam
fi

if [ "$(opam --version 2>/dev/null || true)" != "${OPAM_VERSION}" ]; then
  echo "opam ${OPAM_VERSION} is required (found $(opam --version 2>/dev/null || echo missing))" >&2
  exit 1
fi
export OPAMYES=1
export OPAMCOLOR=never
if [ ! -f "${HOME}/.opam/config" ]; then
  opam init --bare --disable-sandboxing --no-setup --yes
fi
if ! opam switch list --short | grep -qx "${OCAML_VERSION}"; then
  opam switch create "${OCAML_VERSION}" "ocaml-base-compiler.${OCAML_VERSION}" --yes
fi
opam option --global 'wrap-build-commands=[]'
opam option --global 'wrap-install-commands=[]'
opam option --global 'wrap-remove-commands=[]'

java -version
clojure --version
bb --version
node -v
pnpm -v
opam --version
eval "$(opam env --switch="${OCAML_VERSION}" --set-switch)"
ocaml -version
export PKG_CONFIG_PATH="$(brew --prefix sdl3)/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
pkg-config --modversion sdl3
