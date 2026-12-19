#!/usr/bin/env bash
# Source from install/start after checkout. Safe when opam/SDL3 are absent.
export OPAMYES=1
export OPAMCOLOR=never

os=$(uname -s 2>/dev/null || echo unknown)
export PATH="${HOME}/bin:${PATH}"

if [ "${OS:-}" = Windows_NT ] || echo "$os" | grep -qiE 'MINGW|MSYS|CYGWIN'; then
  export OPAMROOT="${OPAMROOT:-C:/.opam}"
  # pnpm otherwise launches package scripts via cmd.exe, which cannot run
  # POSIX paths such as ../../node_modules/.bin/vite in ui:vite-watch.
  if command -v cygpath >/dev/null 2>&1 && command -v bash >/dev/null 2>&1; then
    export npm_config_script_shell
    npm_config_script_shell=$(cygpath -w "$(command -v bash)")
  elif command -v bash >/dev/null 2>&1; then
    export npm_config_script_shell
    npm_config_script_shell=$(command -v bash)
  fi
  if [ -d /c/msys64/mingw64/bin ]; then
    export PATH="/c/msys64/mingw64/bin:${PATH}"
  fi
  if [ -d /c/sdl3/x86_64-w64-mingw32 ]; then
    export SDL3_DIR="${SDL3_DIR:-C:/sdl3/x86_64-w64-mingw32}"
    export PATH="/c/sdl3/x86_64-w64-mingw32/bin:${PATH}"
  fi
  if [ -d /c/msys64/mingw64 ]; then
    export LIBWEBP_DIR="${LIBWEBP_DIR:-C:/msys64/mingw64}"
    if [ -d /c/msys64/mingw64/lib/pkgconfig ]; then
      export PKG_CONFIG_PATH="/c/msys64/mingw64/lib/pkgconfig${PKG_CONFIG_PATH:+;$PKG_CONFIG_PATH}"
    fi
  fi
fi

if [ "$os" = Darwin ] && command -v brew >/dev/null 2>&1; then
  brew_prefix=$(brew --prefix)
  export PATH="${brew_prefix}/bin:${PATH}"
  sdl3_prefix=$(brew --prefix sdl3 2>/dev/null || true)
  if [ -n "${sdl3_prefix}" ] && [ -d "${sdl3_prefix}/lib/pkgconfig" ]; then
    export PKG_CONFIG_PATH="${sdl3_prefix}/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
    export SDL3_LIBRARY="${sdl3_prefix}/lib/libSDL3.dylib"
  fi
  for formula in sqlite3 gmp libffi webp; do
    p=$(brew --prefix "${formula}" 2>/dev/null || true)
    if [ -n "${p}" ] && [ -d "${p}/lib/pkgconfig" ]; then
      export PKG_CONFIG_PATH="${p}/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
    fi
  done
fi

if command -v opam >/dev/null 2>&1; then
  eval "$(opam env --switch=5.5.1 --set-switch 2>/dev/null || opam env 2>/dev/null || true)"
fi

if [ -d "${HOME}/.local/sdl3/lib/pkgconfig" ]; then
  export PKG_CONFIG_PATH="${HOME}/.local/sdl3/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
  export LD_LIBRARY_PATH="${HOME}/.local/sdl3/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  if [ -f "${HOME}/.local/sdl3/lib/libSDL3.so.0" ]; then
    export SDL3_LIBRARY="${HOME}/.local/sdl3/lib/libSDL3.so.0"
  fi
fi
