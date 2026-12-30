#!/usr/bin/env bash
set -euo pipefail

# The host builds LUI from the checked-out source. Its manifest is in RECIPES.
# Keep every other lock entry and installer command in the dependency identity.
digest=$(
  {
    printf '%s\n' "${RECIPES:?}"
    sed '/^logseq\/lui\.git /d' release-pins.txt
    sed -E 's|^[[:space:]]*opam pin add -y -n lui git\+https://github\.com/logseq/lui\.git#[0-9a-f]{40}[[:space:]]*$|lui-source|' \
      deps/ui/scripts/install-opam-deps.sh
  } | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'
)
echo "key=${ImageOS:?}-$RUNNER_ARCH-$OCAML_VERSION-$digest"
