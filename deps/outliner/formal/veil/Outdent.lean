import Veil

/- One indent_outdent_blocks command on ordinary blocks in document order.
   Page children are 1 and 6. Under 1, parent 2 contains 9, 3, 4, 5.
   Blocks 3 and 4 already have children 7 and 8. The native test
   outdent-selection-order replays the same selections and modes. -/
veil module Outdent

individual page : List Nat
individual outer : List Nat
individual inner : List Nat
individual firstKids : List Nat
individual secondKids : List Nat
individual selection : List Nat
individual logical : Bool

after_init {
  page := [1, 6]
  outer := [2]
  inner := [9, 3, 4, 5]
  firstKids := [7]
  secondKids := [8]
  selection := []
  logical := false
}

action outdent (mixed extend keepSiblings : Bool) {
  require selection = []
  let selected := if mixed then (if extend then [3, 4, 5, 6] else [3, 6])
                  else (if extend then [3, 4] else [3])
  selection := selected
  logical := keepSiblings
  let siblings := inner
  -- In this fixture a cross-level pair is consecutive only if the
  -- selected run reaches the last child of 2 (last_child_block).
  let consecutive := !mixed || siblings.getLast! ∈ selected
  let moving := if consecutive then selected.takeWhile (fun b => b ∈ siblings) else []
  let following := (siblings.dropWhile (fun b => some b != moving.getLast?)).drop 1
  let adopted := if keepSiblings then [] else following
  page := page.filter (fun b => b ∉ moving)
  outer := outer ++ moving
  inner := siblings.filter (fun b => b ∉ moving && b ∉ adopted)
  if moving.getLast? = some 3 then {
    firstKids := firstKids ++ adopted
  }
  if moving.getLast? = some 4 then {
    secondKids := secondKids ++ adopted
  }
}

safety [shallow_stays] page = [1, 6]
safety [gap_is_noop] selection = [3, 6] →
  outer = [2] ∧ inner = [9, 3, 4, 5] ∧ firstKids = [7] ∧ secondKids = [8]
safety [mixed_depth] selection = [3, 4, 5, 6] →
  outer = [2, 3, 4, 5] ∧ inner = [9] ∧ firstKids = [7] ∧ secondKids = [8]
safety [single] selection = [3] →
  outer = [2, 3] ∧ inner = (if logical then [9, 4, 5] else [9]) ∧
  firstKids = (if logical then [7] else [7, 4, 5]) ∧ secondKids = [8]
safety [pair] selection = [3, 4] →
  outer = [2, 3, 4] ∧ inner = (if logical then [9, 5] else [9]) ∧
  firstKids = [7] ∧ secondKids = (if logical then [8] else [8, 5])

#gen_spec
#model_check interpreted {} {} (sequential := true)

end Outdent
