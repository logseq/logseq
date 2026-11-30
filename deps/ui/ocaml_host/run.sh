#!/usr/bin/env bash
set -euo pipefail
host_root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
output="$host_root/../_build/native-experimental"
python=python3
case $(uname -s) in
  Darwin) binary="$output/LogseqNative.app/Contents/MacOS/LogseqNative" ;;
  Linux) binary="$output/logseq-native/bin/LogseqNative" ;;
  MINGW*|MSYS*|CYGWIN*) binary="$output/logseq-native/bin/LogseqNative.exe"; python=python ;;
  *) printf 'The experimental native host supports macOS, Linux and Windows.\n' >&2; exit 1 ;;
esac
if [[ ! -f $binary ]]; then
  "$python" "$host_root/build.py"
fi
export LOGSEQ_NO_LOGIN_DAEMON=1
export MallocSpaceEfficient=1
exec "$binary" "$@"
