# avet index corruption repro

Deterministic reproduction of the datascript-ocaml avet index corruption:
datoms physically present in the avet index become unreachable through
slice-based lookup (`entid`, lookup refs), dependent on sqlite storage
round-trips and tree shape.

## Run

```
cd deps/db-sync-server
eval "$(opam env --switch=5.5.0 --set-switch)"
dune build ./probe

# minimal: exact datom replay, no server pipeline. sqlite storage -> corrupt.
node _build/default/probe/avet_probe_melange/probe/avet_probe.js replay
# same replay against in-memory storage -> clean.
node _build/default/probe/avet_probe_melange/probe/avet_probe.js replaymem

# full pipeline variant (semantic ops + actor ops), fixed page uuid:
node _build/default/probe/avet_probe_melange/probe/avet_probe.js minseed b8db08fc-4ee4-493f-aa42-ba81e0cb7f66
```

Expected corrupt output (replay mode): `final 8c779e6e MISSING`,
`final a5ad0d5f MISSING`, while full avet iteration still lists both datoms.

## Mechanism evidence

In-order avet traversal of `block/uuid` after the corrupting run shows a
`00000000-0000-0000-0000-000000000000` uuid that was never inserted, in a
position that violates the index ordering (`UNSORTED` marker in probe output).
Hypothesis: `Util.uuid_canonicalize` in the storage decode path maps the
invalid actor uuid `u1` to the zero uuid, so reloaded tree nodes no longer
match the keys the tree structure was built with; comparisons become
inconsistent and slice navigation fails while iteration still finds the datoms.

Storage round-trip is required: memory storage never serializes nodes, so the
keys never get canonicalized and the tree stays consistent.

The upstream CLJS datascript fork used by logseq master
(github.com/logseq/datascript b08f3a38) does not have this problem.
