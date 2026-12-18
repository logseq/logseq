import Veil

/- Position-level audit of the outliner operations in
   deps/outliner/src/logseq/outliner/core.cljs (and the OCaml port in
   deps/db-worker/lib/outliner_core.ml).

   Model: one page (root), expanded ordinary blocks and logical outdent.
   Every parent carries an ordered child list.
   moveUp/moveDown/indent/outdent encode the implementation's target
   computation (core.cljs move-blocks-up-down, indent-outdent-blocks,
   get-target-block incl. the get-last-child-or-self transform);
   moveAfter/moveAsFirstChild let the explorer compose arbitrary moves.

   Invariants: parent/children consistency, no duplicates, no phantom or
   lost blocks. -/
veil module OrderedTree

type blk

immutable individual root : blk

individual live : List blk
function parentOf : blk → blk
function childrenOf : blk → List blk

after_init {
  live := [root]
  parentOf root := root
  childrenOf root := []
}

def removeAll {α : Type} [DecidableEq α] (x : α) : List α → List α
  | [] => []
  | y :: rest => if x = y then removeAll x rest else y :: removeAll x rest

def insertAfter {α : Type} [DecidableEq α] (x after : α) : List α → List α
  | [] => []
  | y :: rest => if y = after then y :: x :: rest else y :: insertAfter x after rest

def idxOf {α : Type} [DecidableEq α] (x : α) : List α → Nat
  | [] => 0
  | y :: rest => if x = y then 0 else 1 + idxOf x rest

-- left sibling of b within its parent's child list
def leftSib {α : Type} [DecidableEq α] (childrenOf : α → List α) (parentOf : α → α) (b : α) : Option α :=
  let sibs := childrenOf (parentOf b)
  let i := idxOf b sibs
  if i == 0 then none
  else sibs[i - 1]?

-- right sibling of b within its parent's child list
def rightSib {α : Type} [DecidableEq α] (childrenOf : α → List α) (parentOf : α → α) (b : α) : Option α :=
  let sibs := childrenOf (parentOf b)
  let i := idxOf b sibs
  if i + 1 >= sibs.length then none
  else sibs[i + 1]?

-- get-last-child-or-self uses the last direct child even if it has children.
def lastChildOrSelf {α : Type} (childrenOf : α → List α) (b : α) : α × Bool :=
  match (childrenOf b).getLast? with
  | none => (b, false)
  | some last => (last, true)

def isDescOf {α : Type} [DecidableEq α] (parentOf : α → α) (a b : α) (fuel : Nat) : Bool :=
  match fuel with
  | 0 => false
  | fuel + 1 =>
    let p := parentOf b
    if p = b then false
    else if p = a then true
    else isDescOf parentOf a p fuel

def fuel : Nat := 8

-- move-up target computation, faithful to core.cljs move-blocks-up-down
-- (up branch) + the get-target-block up-down transform.
-- returns (target, sibling?) or none when the move is a no-op
def moveUpTarget {α : Type} [DecidableEq α] (childrenOf : α → List α) (parentOf : α → α) (b : α) : Option (α × Bool) :=
  let p := parentOf b
  match leftSib childrenOf parentOf b with
  | some l =>
    (match leftSib childrenOf parentOf l with
     | some ll => some (ll, true)
     | none =>
       -- no left-left: target is the parent itself, sibling?=false, and the
       -- up-transform does not apply (target IS the parent of b), so b
       -- becomes the first child of its own parent — unless it already is
       if idxOf b (childrenOf p) == 0 then none
       else some (p, false))
  | none =>
    -- b is first child: left-or-parent is the parent p; left-left is the
    -- left sibling of p
    if parentOf p = p then none
    else (leftSib childrenOf parentOf p).map (lastChildOrSelf childrenOf)

-- A well-formed tree alone does not guarantee the right landing position.
-- Root 0 has children 1 and 2, with chains 1 → 3 → 5 and 2 → 4.
-- Moving 4 up puts it beside 3, even though 3 itself has a child.
example : moveUpTarget (fun n => [[1, 2], [3], [4], [5]].getD n [])
    (fun n => [0, 0, 0, 1, 2, 3].getD n 0) (4 : Nat) = some (3, true) := by decide

example : moveUpTarget (fun n => if n = 0 then [1, 2] else [])
    (fun _ => 0) (1 : Nat) = none := by decide

-- move-down target computation, faithful to the down branch.
-- right = right sibling of b, else right sibling of the parent.
-- sibling? = parent-of-b == parent-of-right
def moveDownTarget {α : Type} [DecidableEq α] (childrenOf : α → List α) (parentOf : α → α) (b : α) : Option (α × Bool) :=
  let p := parentOf b
  match rightSib childrenOf parentOf b with
  | some r => some (r, true)
  | none =>
    (match rightSib childrenOf parentOf p with
     | some pr => some (pr, false)
     | none => none)

action insertChild (t : blk) {
  require t ∈ live
  let b :| b ∉ live
  live := b :: live
  parentOf b := t
  let cur := childrenOf t
  childrenOf t := b :: cur
}

action insertSibling (t : blk) {
  require t ∈ live
  require t ≠ root
  let b :| b ∉ live
  let p := parentOf t
  live := b :: live
  parentOf b := p
  let cur := childrenOf p
  childrenOf p := insertAfter b t cur
}

-- primitive positional move: b right after t (t's parent becomes b's parent)
action moveAfter (b t : blk) {
  require b ∈ live
  require t ∈ live
  require b ≠ root
  require t ≠ root
  require t ≠ b
  require !(isDescOf parentOf b t fuel)
  let np := parentOf t
  require !(isDescOf parentOf b np fuel)
  let cur := childrenOf
  childrenOf := fun x => removeAll b (cur x)
  let cur2 := childrenOf
  childrenOf := fun x => if x = np then insertAfter b t (cur2 x) else cur2 x
  parentOf b := np
}

-- primitive positional move: b becomes first child of t
action moveAsFirstChild (b t : blk) {
  require b ∈ live
  require t ∈ live
  require b ≠ root
  require t ≠ b
  require !(isDescOf parentOf b t fuel)
  let cur := childrenOf
  childrenOf := fun x => removeAll b (cur x)
  let cur2 := childrenOf
  childrenOf := fun x => if x = t then b :: (cur2 x) else cur2 x
  parentOf b := t
}

-- faithful move-up: single block, implementation target computation
action moveUp (b : blk) {
  require b ∈ live
  require b ≠ root
  require parentOf b ≠ root ∨ childrenOf root ≠ [b]
  let res := moveUpTarget childrenOf parentOf b
  require res.isSome
  let tgt := res.getD (root, false)
  let t := tgt.1
  let sib := tgt.2
  require t ∈ live
  require t ≠ b
  require !(isDescOf parentOf b t fuel)
  let np := if sib then parentOf t else t
  require !(isDescOf parentOf b np fuel)
  let cur := childrenOf
  childrenOf := fun x => removeAll b (cur x)
  let cur2 := childrenOf
  childrenOf := fun x =>
    if x = np then
      (if sib then insertAfter b t (cur2 x) else b :: (cur2 x))
    else cur2 x
  parentOf b := np
}

-- faithful move-down
action moveDown (b : blk) {
  require b ∈ live
  require b ≠ root
  let res := moveDownTarget childrenOf parentOf b
  require res.isSome
  let tgt := res.getD (root, false)
  let t := tgt.1
  let sib := tgt.2
  require t ∈ live
  require t ≠ b
  require !(isDescOf parentOf b t fuel)
  let np := if sib then parentOf t else t
  require !(isDescOf parentOf b np fuel)
  let cur := childrenOf
  childrenOf := fun x => removeAll b (cur x)
  let cur2 := childrenOf
  childrenOf := fun x =>
    if x = np then
      (if sib then insertAfter b t (cur2 x) else b :: (cur2 x))
    else cur2 x
  parentOf b := np
}

-- faithful indent: target is the left sibling; after its last child when it
-- has children, first child of it otherwise
action indent (b : blk) {
  require b ∈ live
  require b ≠ root
  let lres := leftSib childrenOf parentOf b
  require lres.isSome
  let l := lres.getD root
  let kids := childrenOf l
  let cur := childrenOf
  childrenOf := fun x => removeAll b (cur x)
  let cur2 := childrenOf
  let last := kids.reverse.headD l
  if kids.isEmpty then {
    childrenOf := fun x => if x = l then b :: (cur2 x) else cur2 x
  } else {
    childrenOf := fun x => if x = l then insertAfter b last (cur2 x) else cur2 x
  }
  parentOf b := l
}

-- faithful outdent: right after the parent
action outdent (b : blk) {
  require b ∈ live
  require b ≠ root
  let p := parentOf b
  require p ≠ root
  let gp := parentOf p
  let cur := childrenOf
  childrenOf := fun x => removeAll b (cur x)
  let cur2 := childrenOf
  childrenOf := fun x => if x = gp then insertAfter b p (cur2 x) else cur2 x
  parentOf b := gp
}

-- delete b and all descendants
action deleteBlock (b : blk) {
  require b ∈ live
  require b ≠ root
  let ls := live
  let doomed := b :: ls.filter (fun c => isDescOf parentOf b c fuel)
  let curLive := live
  live := curLive.filter (fun x => x ∉ doomed)
  let curChildren := childrenOf
  childrenOf := fun p => (curChildren p).filter (fun x => x ∉ doomed)
}

safety [no_dup_children] B ∈ live → (childrenOf B).Nodup
safety [membership_consistent] B ∈ live → B ≠ root → B ∈ childrenOf (parentOf B)
safety [no_phantom_children] B ∈ live → C ∈ childrenOf B → C ∈ live
safety [children_match_parent] B ∈ live → C ∈ childrenOf B → parentOf C = B
safety [parent_not_self] B ∈ live → B ≠ root → parentOf B ≠ B
safety [live_parent] B ∈ live → parentOf B ∈ live
safety [rooted] B ∈ live → B ≠ root → isDescOf parentOf root B fuel

#gen_spec

#model_check interpreted { blk := Fin 5 } { root := 0 } (sequential := true)

end OrderedTree
