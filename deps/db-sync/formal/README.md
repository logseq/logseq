# RTC verification

Run these commands from the Logseq repository root. Use the Lean 4.19.0 executable for the standalone proofs.

```sh
formal_dir="$PWD/deps/db-sync/formal"
lean_419=/path/to/lean-4.19.0/bin/lean
for proof in "$formal_dir"/*.lean; do
  "$lean_419" "$proof" || exit 1
done
```

The Veil models use Lean 4.35.0. Install the [Veil build prerequisites](https://github.com/verse-lab/veil/blob/00a1f980bd46bf3f039d355db141183d05797e9f/README.md#build), then build the pinned revision in a separate checkout. Elan selects the toolchain from Veil's `lean-toolchain` file.

```sh
veil_dir=/absolute/path/to/veil
git clone https://github.com/verse-lab/veil.git "$veil_dir"
git -C "$veil_dir" checkout --detach 00a1f980bd46bf3f039d355db141183d05797e9f
(
  cd "$veil_dir" && lake build Veil || exit 1
  for model in "$formal_dir"/veil/*.lean; do
    lake env lean "$model" || exit 1
  done
)
```

Model checks with `veil.violationIsError false` reproduce failures in earlier protocol variants. The other checks require the reachable states in each specified instance to satisfy its invariants.
