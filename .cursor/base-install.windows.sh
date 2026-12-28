#!/usr/bin/env bash
# Windows (Git Bash) system tools for Grok Build Cloud Agent Builds (refactor/lui).
# Image already ships Git for Windows, winget, Node.js (pnpm/Yarn), Python 3,
# CMake, GNU make, and Java 21. Native LUI needs MSYS2 MinGW, a short opam root,
# and the SDL3 MinGW SDK (see build-desktop-release.yml).
set -euo pipefail
cd /tmp

BABASHKA_VERSION="1.12.215"
CLOJURE_VERSION="1.12.4.1618"
CLOJURE_SHA256="4226e2570f7f32d925b34808e738ace8fd4f90af9b921b61dcb87ebc1ca9f2d5"
OCAML_VERSION="5.5.2"
OPAM_VERSION="2.6.1"
OPAM_SHA256="2548f0592abfa728432c85ef6d08bf97c295c1859ddca61876e33884336c130c"
BB_SHA256="66ab1f79956482475c676f8baf451bffcb953d4e50b027577ef57835dd783840"
SDL3_VERSION="3.4.18"
SDL3_SHA256="049b9dd711e3fb3f8d84feb998dfec54a75e17cf539c4a80ff4d058d839771cf"

export OPAMYES=1
export OPAMCOLOR=never
# Native Windows package builds exceed MAX_PATH under a default user .opam.
export OPAMROOT="${OPAMROOT:-C:/.opam}"
mkdir -p "${HOME}/bin"
export PATH="${HOME}/bin:/c/msys64/mingw64/bin:/c/msys64/usr/bin:${PATH}"

if ! command -v bb >/dev/null 2>&1 && ! command -v bb.exe >/dev/null 2>&1; then
  curl -fsSL -o /tmp/babashka.zip \
    "https://github.com/babashka/babashka/releases/download/v${BABASHKA_VERSION}/babashka-${BABASHKA_VERSION}-windows-amd64.zip"
  echo "${BB_SHA256}  /tmp/babashka.zip" | sha256sum -c -
  unzip -o /tmp/babashka.zip -d "${HOME}/bin"
  rm -f /tmp/babashka.zip
fi

# Dune needs an executable on PATH, not a PowerShell alias.
if ! command -v clojure.exe >/dev/null 2>&1; then
  curl -fsSL -o /tmp/deps.clj.zip \
    "https://github.com/borkdude/deps.clj/releases/download/v${CLOJURE_VERSION}/deps.clj-${CLOJURE_VERSION}-windows-amd64.zip"
  echo "${CLOJURE_SHA256}  /tmp/deps.clj.zip" | sha256sum -c -
  unzip -p /tmp/deps.clj.zip deps.exe > "${HOME}/bin/clojure.exe"
  chmod +x "${HOME}/bin/clojure.exe"
  rm -f /tmp/deps.clj.zip
fi

if [ ! -x /c/msys64/usr/bin/pacman.exe ]; then
  winget.exe install --id MSYS2.MSYS2 -e --accept-package-agreements --accept-source-agreements
fi
/c/msys64/usr/bin/pacman.exe -S --noconfirm --needed \
  mingw-w64-x86_64-gcc \
  mingw-w64-x86_64-pkgconf \
  mingw-w64-x86_64-libwebp \
  mingw-w64-x86_64-cmake

if [ ! -f /c/sdl3/x86_64-w64-mingw32/bin/SDL3.dll ]; then
  curl -fsSL -o /tmp/SDL3-devel-mingw.tar.gz \
    "https://github.com/libsdl-org/SDL/releases/download/release-${SDL3_VERSION}/SDL3-devel-${SDL3_VERSION}-mingw.tar.gz"
  echo "${SDL3_SHA256}  /tmp/SDL3-devel-mingw.tar.gz" | sha256sum -c -
  rm -rf /tmp/SDL3-mingw
  mkdir -p /tmp/SDL3-mingw /c/sdl3
  tar -xzf /tmp/SDL3-devel-mingw.tar.gz -C /tmp/SDL3-mingw
  rm -rf /c/sdl3/x86_64-w64-mingw32
  mv "/tmp/SDL3-mingw/SDL3-${SDL3_VERSION}/x86_64-w64-mingw32" /c/sdl3/
  rm -rf /tmp/SDL3-devel-mingw.tar.gz /tmp/SDL3-mingw
fi
export SDL3_DIR="C:/sdl3/x86_64-w64-mingw32"
export LIBWEBP_DIR="C:/msys64/mingw64"

if ! command -v opam >/dev/null 2>&1 && ! command -v opam.exe >/dev/null 2>&1; then
  curl -fsSL -o "${HOME}/bin/opam.exe" \
    "https://github.com/ocaml/opam/releases/download/${OPAM_VERSION}/opam-${OPAM_VERSION}-x86_64-windows.exe"
  echo "${OPAM_SHA256}  ${HOME}/bin/opam.exe" | sha256sum -c -
  chmod +x "${HOME}/bin/opam.exe"
fi

if [ ! -f "${OPAMROOT}/config" ] && [ ! -f /c/.opam/config ]; then
  opam init --bare --disable-sandboxing --no-setup --yes
fi
if ! opam switch list --short | grep -qx "${OCAML_VERSION}"; then
  opam switch create "${OCAML_VERSION}" "ocaml-base-compiler.${OCAML_VERSION}" --yes
fi
opam option --global 'wrap-build-commands=[]'
opam option --global 'wrap-install-commands=[]'
opam option --global 'wrap-remove-commands=[]'

clojure -Srepro -Sdescribe
bb --version
node -v
pnpm -v
opam --version
eval "$(opam env --switch="${OCAML_VERSION}" --set-switch)"
ocaml -version
test -f /c/sdl3/x86_64-w64-mingw32/bin/SDL3.dll
pkg-config --modversion sdl3 || true
