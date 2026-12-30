#!/usr/bin/env bash
set -euo pipefail

melange=$(sed -n 's/^  "melange" {= "\([^"]*\)"}$/\1/p' deps/db-worker/logseq-db-worker.opam)
: "${melange:?Missing exact Melange version}"
fingerprint=$(
  {
    cat .github/scripts/desktop-opam.sh .github/actions/setup-desktop-compiler/action.yml
    if [[ "$RUNNER_OS" == macOS ]]; then
      xcodebuild -version
      xcrun --show-sdk-version
    fi
  } | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:24])'
)
echo "key=compiler-${ImageOS:?}-$RUNNER_ARCH-$OCAML_VERSION-$melange-$fingerprint"
echo "melange=$melange"
