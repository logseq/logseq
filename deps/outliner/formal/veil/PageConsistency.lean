import Veil

/- Run with Veil v4.35.0: copy to the root of a built Veil checkout and run
   `lake env lean PageConsistency.lean` there.

   Audit of cross-page move page reassignment in
   deps/outliner/src/logseq/outliner/core.cljs (move-block) and the OCaml
   port in deps/db-worker/lib/outliner_core.ml.

   Model: two pages P0 P1. Blocks carry a permanent isPage flag; page blocks
   are their own page, content blocks belong to exactly one page. The
   implementation, when a move crosses pages, reassigns :block/page of every
   non-page descendant returned by get-block-full-children-ids — which walks
   the :block/parent chain transitively THROUGH nested pages, while the
   reassignment only skips the nested page entities themselves, not the
   nested page's own content.

   Invariant: every non-page block's page equals the page at the root of its
   parent chain. The `skipNestedContent` interpretation models a corrected
   reassignment that stops at nested pages; the other documents the current
   behavior. -/
veil module PageConsistency

type blk

immutable individual root0 : blk
immutable individual root1 : blk
immutable individual skipNestedContent : Bool

individual live : List blk
function parentOf : blk → blk
function isPage : blk → Bool
function pageOf : blk → blk

after_init {
  live := [root0, root1]
  parentOf root0 := root0
  parentOf root1 := root1
  isPage root0 := true
  isPage root1 := true
  pageOf root0 := root0
  pageOf root1 := root1
}

def isAncestor {α : Type} [DecidableEq α] (parentOf : α → α) (a b : α) (fuel : Nat) : Bool :=
  match fuel with
  | 0 => false
  | fuel + 1 =>
    let p := parentOf b
    if p = b then false
    else if p = a then true
    else isAncestor parentOf a p fuel

-- The page at the root of b's parent chain: the first ancestor that is a
-- page. Content blocks sit under their home page either directly or through
-- other content blocks; nested pages restart the chain for their own content.
def chainPageOpt {α : Type} [DecidableEq α] (parentOf : α → α) (isPage : α → Bool) (b : α) (fuel : Nat) : Option α :=
  match fuel with
  | 0 => none
  | fuel + 1 =>
    if isPage b then some b
    else
      let p := parentOf b
      if p = b then none
      else chainPageOpt parentOf isPage p fuel

def chainPage {α : Type} [DecidableEq α] (parentOf : α → α) (isPage : α → Bool) (b : α) (fallback : α) (fuel : Nat) : α :=
  (chainPageOpt parentOf isPage b fuel).getD fallback

def descendants {α : Type} [DecidableEq α] (parentOf : α → α) (isPage : α → Bool) (skipNested : Bool) (b : α) (candidates : List α) (fuel : Nat) : List α :=
  if skipNested then
    -- corrected walk: descend through content children only, never into a
    -- nested page's own subtree
    let rec collect (x : α) (acc : List α) (f : Nat) : List α :=
      match f with
      | 0 => acc
      | f + 1 =>
        let kids := candidates.filter (fun c => parentOf c = x && c ≠ x && !(isPage c))
        kids.foldl (fun a k => collect k (k :: a) f) acc
    collect b [] fuel
  else
    candidates.filter (fun c => isAncestor parentOf b c fuel)

def fuel : Nat := 8

action insertContent (t : blk) {
  require t ∈ live
  let b :| b ∉ live
  live := b :: live
  parentOf b := t
  isPage b := false
  pageOf b := chainPage parentOf isPage t t fuel
}

-- A nested page appearing inside another page's tree: the page entity is a
-- child of some block but is its own page.
action insertNestedPage (t : blk) {
  require t ∈ live
  let b :| b ∉ live
  live := b :: live
  parentOf b := t
  isPage b := true
  pageOf b := b
}

-- The implementation's cross-page move, faithful to move-block: when the
-- move crosses pages, reassign :block/page of every non-page descendant
-- from get-block-full-children-ids, skipping only page entities themselves.
action moveBlock (b t : blk) (sibling : Bool) {
  require b ∈ live
  require t ∈ live
  require b ≠ root0
  require b ≠ root1
  require t ≠ b
  require !(isPage b)
  require !(isAncestor parentOf b t fuel)
  let newParent := if sibling then parentOf t else t
  let tp := chainPage parentOf isPage newParent newParent fuel
  let sp := chainPage parentOf isPage (parentOf b) (parentOf b) fuel
  let ls := live
  parentOf b := newParent
  let kids := descendants parentOf isPage skipNestedContent b ls fuel
  let cur := pageOf
  if sp ≠ tp then {
    -- implementation reassigns only non-page entities (pages keep own identity)
    pageOf := fun x => if (x = b || x ∈ kids) && !(isPage x) then tp else cur x
  }
}

safety [page_matches_chain] B ∈ live → !(isPage B) →
  chainPageOpt parentOf isPage B fuel = some (pageOf B)

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted { blk := Fin 6 } { root0 := 0, root1 := 1, skipNestedContent := false } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted { blk := Fin 6 } { root0 := 0, root1 := 1, skipNestedContent := true } (sequential := true)

end PageConsistency
