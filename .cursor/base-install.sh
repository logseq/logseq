#!/usr/bin/env bash
# Ubuntu system tools for Grok Build Cloud Agent Builds (refactor/lui).
# The default image already ships Node.js (>=22), pnpm, Yarn, Python,
# Git, Chrome, OpenJDK 21, and a C toolchain. This script fills in Clojure CLI,
# babashka, and the OCaml 5.5.2 / opam switch used by LUI.
set -euo pipefail
cd /tmp

CLOJURE_VERSION="1.12.4.1618"
BABASHKA_VERSION="1.12.215"
OCAML_VERSION="5.5.2"
OPAM_VERSION="2.6.1"
OPAM_SHA256="b533d393a6967150d6ef41cb3d71e147e93ecbabeb59e921aa412c0ae79ebe3d"

if ! command -v java >/dev/null 2>&1; then
  sudo apt-get update
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    openjdk-21-jdk-headless rlwrap
fi

if ! command -v rlwrap >/dev/null 2>&1; then
  sudo apt-get update
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends rlwrap
fi

if ! command -v clojure >/dev/null 2>&1; then
  curl -fsSL -o /tmp/clojure-linux-install.sh \
    "https://github.com/clojure/brew-install/releases/download/${CLOJURE_VERSION}/linux-install.sh"
  chmod +x /tmp/clojure-linux-install.sh
  sudo /tmp/clojure-linux-install.sh
  rm -f /tmp/clojure-linux-install.sh
fi

if ! command -v bb >/dev/null 2>&1; then
  curl -fsSL -o /tmp/babashka.tar.gz \
    "https://github.com/babashka/babashka/releases/download/v${BABASHKA_VERSION}/babashka-${BABASHKA_VERSION}-linux-amd64-static.tar.gz"
  sudo tar -xzf /tmp/babashka.tar.gz -C /usr/local/bin bb
  rm -f /tmp/babashka.tar.gz
fi

# OCaml compiler + opam, plus LUI native system libs (see refactor-lui.yml).
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  m4 rsync unzip cmake pkg-config patchelf \
  libgmp-dev libffi-dev libsqlite3-dev \
  libpango1.0-dev libcairo2-dev libfontconfig1-dev fontconfig fonts-noto-cjk \
  libjpeg-dev libpng-dev liblcms2-dev libwebp-dev libgdk-pixbuf-2.0-0 \
  libgl1-mesa-dev libegl1-mesa-dev \
  libx11-dev libxext-dev libxrandr-dev libxcursor-dev libxi-dev libxfixes-dev \
  libxss-dev libxtst-dev libxkbcommon-dev \
  libwayland-dev wayland-protocols \
  libasound2-dev libpulse-dev libudev-dev \
  xvfb xauth xclip xdotool x11-utils

if ! command -v opam >/dev/null 2>&1; then
  curl -fsSL -o /tmp/opam \
    "https://github.com/ocaml/opam/releases/download/${OPAM_VERSION}/opam-${OPAM_VERSION}-x86_64-linux"
  echo "${OPAM_SHA256}  /tmp/opam" | sha256sum -c -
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

# Pinned SDL3 runtime used by LUI native (same archive as logseq/lui tooling/install_sdl3.py).
SDL3_VERSION="3.4.18"
SDL3_SHA256="9c75cf16330322c217dedd2e0609f1124f1b54b8633e763467b4684d0f4334a3"
SDL3_PREFIX="${HOME}/.local/sdl3"
if [ ! -f "${SDL3_PREFIX}/lib/libSDL3.so.0" ]; then
  curl -fsSL -o /tmp/SDL3.tar.gz \
    "https://github.com/libsdl-org/SDL/releases/download/release-${SDL3_VERSION}/SDL3-${SDL3_VERSION}.tar.gz"
  echo "${SDL3_SHA256}  /tmp/SDL3.tar.gz" | sha256sum -c -
  rm -rf /tmp/SDL3-src /tmp/SDL3-build
  mkdir -p /tmp/SDL3-src /tmp/SDL3-build
  tar -xzf /tmp/SDL3.tar.gz -C /tmp/SDL3-src --strip-components=1
  cmake -S /tmp/SDL3-src -B /tmp/SDL3-build \
    -DCMAKE_INSTALL_PREFIX="${SDL3_PREFIX}" \
    -DCMAKE_BUILD_TYPE=Release \
    -DSDL_SHARED=ON -DSDL_STATIC=OFF -DSDL_TESTS=OFF -DSDL_TEST_LIBRARY=OFF
  cmake --build /tmp/SDL3-build --config Release --parallel 2
  cmake --install /tmp/SDL3-build --config Release
  rm -rf /tmp/SDL3.tar.gz /tmp/SDL3-src /tmp/SDL3-build
fi

java -version
clojure --version
bb --version
node -v
pnpm -v
opam --version
eval "$(opam env --switch="${OCAML_VERSION}" --set-switch)"
ocaml -version
export PKG_CONFIG_PATH="${HOME}/.local/sdl3/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
pkg-config --modversion pangocairo
pkg-config --modversion sdl3
