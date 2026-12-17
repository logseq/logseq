# Outliner verification

The [refactor/lui workflow](../../../.github/workflows/refactor-lui.yml) checks
these files alongside the RTC proofs and models. Follow the
[shared setup and CI commands](../../db-sync/formal/README.md#rtc-verification)
for Elan and Veil v4.35.0. To run only the outliner checks from the repository
root, set `veil_dir` to the absolute path of that checkout.

```sh
formal="$PWD/deps/outliner/formal"
for proof in "$formal"/*.lean; do
  ELAN_TOOLCHAIN=leanprover/lean4:v4.19.0 lean "$proof" || exit 1
done
cd "$veil_dir" || exit 1
lake build Veil || exit 1
for model in "$formal"/veil/*.lean; do
  lake env lean "$model" || exit 1
done
```

## What the checks cover

The models follow [core.cljs](../src/logseq/outliner/core.cljs) and
[outliner_core.ml](../../db-worker/lib/outliner_core.ml). Veil explores reachable
states over finite block identities. Parent walks have eight steps of fuel,
enough for the instances below. The models abstract away fractional order keys,
property values, links and persistence.

The standalone [tree proof](TreeIntegrity.lean) has no size bound. If the
target's path to the root excludes the moving block, moving that block under
or beside the target preserves a path to the root for every previously rooted
node. A sibling target must have a parent.

The [outdent proof](Outdent.lean) covers normalized selections of any length
after the worker accepts them as consecutive.
The initial move takes the leading run of blocks with the same parent in
selection order. It preserves the parent of every block outside that parent
group. The Veil fixture also checks the second move in direct outdent mode.

| Model | Instance | Checks |
| --- | --- | --- |
| [TreeIntegrity](veil/TreeIntegrity.lean) | One root and up to five blocks | Insert, move, indent, outdent and subtree deletion preserve live parent chains to the root. |
| [OrderedTree](veil/OrderedTree.lean) | One root and up to four expanded blocks | Single-block edits preserve unique child membership, parent agreement and root reachability. Two Lean examples check move-up targets. |
| [PageConsistency](veil/PageConsistency.lean) | Two root pages and up to four content blocks or nested pages | Given a resolved destination, moving a subtree updates content ownership up to each nested page boundary. |
| [Outdent](veil/Outdent.lean) | Single, paired, mixed-depth and nonconsecutive selections in both modes | Gaps prevent the move. Shallower blocks stay put and lifted blocks retain their order. Only direct mode appends following siblings after existing children of the last lifted block. |

Two negative controls intentionally print violations. With `guarded := false`,
moving a parent beside its direct child creates a self-parent. With
`skipNestedContent := false`, a cross-page move overwrites the page of content
inside a nested page. Only the negative controls disable violation errors.

The [native outliner tests](../../db-worker/test/native/test_outliner_native.ml)
exercise the direct-child move guard, a valid move beside the same child,
mixed-depth selections and both outdent modes. The
[db-core tests](../../db-worker/test/native/test_db_core_native.ml) exercise the
nested-page boundary against the worker. The Lean checks do not execute worker code.
