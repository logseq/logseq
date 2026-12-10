import Veil

/- Run with Veil v4.35.0: copy to the root of a built Veil checkout and run
   `lake env lean TreeIntegrity.lean` there.

   Structural audit of the outliner tree operations in
   deps/outliner/src/logseq/outliner/core.cljs (and the OCaml port in
   deps/db-worker/lib/outliner_core.ml).

   Model: one page (the `root` block). Blocks are inserted as children or
   siblings, moved as child/sibling of a target, deleted with their subtree,
   indented and outdented. Order keys are abstracted away; this model audits
   the parent relation only.

   Checked invariants:
   - every live block descends from the root (no orphans, no cycles)
   - no block is its own parent

   The `guarded` interpretation encodes the implementation's cycle guard
   (`move-parents-to-child?`); the unguarded one drops it, to document what
   the guard prevents. -/
veil module TreeIntegrity

type blk

immutable individual root : blk
immutable individual guarded : Bool

individual live : List blk
function parentOf : blk → blk

after_init {
  live := [root]
  parentOf root := root
}

-- Strict-ancestor test with fuel: does the parent chain of `b` pass
-- through `a` before reaching `root`?
def isAncestor {α : Type} [DecidableEq α] (root : α) (parentOf : α → α) (a b : α) (fuel : Nat) : Bool :=
  match fuel with
  | 0 => false
  | fuel + 1 =>
    let p := parentOf b
    if p = b then false
    else if p = a then true
    else if p = root then false
    else isAncestor root parentOf a p fuel

-- Does the parent chain of `b` reach `root` within `fuel` steps?
def reachesRoot {α : Type} [DecidableEq α] (root : α) (parentOf : α → α) (b : α) (fuel : Nat) : Bool :=
  match fuel with
  | 0 => b = root
  | fuel + 1 =>
    if b = root then true
    else
      let p := parentOf b
      if p = b then false
      else reachesRoot root parentOf p fuel

-- All strict descendants of `b` among `candidates`, with fuel.
def descendants {α : Type} [DecidableEq α] (root : α) (parentOf : α → α) (b : α) (candidates : List α) (fuel : Nat) : List α :=
  candidates.filter (fun c => isAncestor root parentOf b c fuel)

-- fuel 8 covers any chain over instances up to Fin 8.
def fuel : Nat := 8

action insertChild (t : blk) {
  require t ∈ live
  let b :| b ∉ live
  live := b :: live
  parentOf b := t
}

action insertSibling (t : blk) {
  require t ∈ live
  require t ≠ root
  let b :| b ∉ live
  live := b :: live
  parentOf b := parentOf t
}

-- The implementation's move: retarget `b` under `parentOf t` (sibling) or
-- under `t` (child). The cycle guard inspects the target's ancestors and
-- silently skips the move when any of them is being moved.
action moveBlock (b t : blk) (sibling : Bool) {
  require b ∈ live
  require t ∈ live
  require b ≠ root
  require t ≠ b
  let newParent := if sibling then parentOf t else t
  -- the implementation's guard, movable to interpretation: skip when the
  -- new parent sits inside the moving block's own subtree
  if !guarded || !(isAncestor root parentOf b newParent fuel) then {
    parentOf b := newParent
  }
}

-- Delete a block with its whole subtree (implementation cascades children).
action deleteBlock (b : blk) {
  require b ∈ live
  require b ≠ root
  let ls := live
  let doomed := b :: descendants root parentOf b ls fuel
  live := ls.filter (fun x => x ∉ doomed)
}

-- Indent: reparent under a live sibling sharing the same parent.
action indentBlock (b s : blk) {
  require b ∈ live
  require s ∈ live
  require b ≠ root
  require s ≠ root
  require s ≠ b
  require parentOf s = parentOf b
  require !(isAncestor root parentOf b s fuel)
  parentOf b := s
}

-- Outdent: block becomes a sibling of its parent.
action outdentBlock (b : blk) {
  require b ∈ live
  require b ≠ root
  let p := parentOf b
  require p ≠ root
  parentOf b := parentOf p
}

safety [no_orphans] B ∈ live → reachesRoot root parentOf B fuel
safety [no_self_parent] B ∈ live → B ≠ root → parentOf B ≠ B

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted { blk := Fin 6 } { root := 0, guarded := false } (sequential := true)

#model_check interpreted { blk := Fin 6 } { root := 0, guarded := true } (sequential := true)

end TreeIntegrity
