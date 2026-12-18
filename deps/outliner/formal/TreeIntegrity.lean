namespace Logseq.Outliner

variable {Block : Type} [DecidableEq Block]

-- A finite parent chain, including the starting block and the page root.
inductive Path (parent : Block → Block) (root : Block) : Block → List Block → Prop where
  | here : Path parent root root [root]
  | step {b rest} : b ≠ root → Path parent root (parent b) rest →
      Path parent root b (b :: rest)

def move (parent : Block → Block) (b destination : Block) : Block → Block :=
  fun x => if x = b then destination else parent x

variable {parent : Block → Block} {root b target x : Block} {nodes : List Block}

-- Only the moved block changes its parent edge.
theorem Path.unchanged (path : Path parent root x nodes) (outside : b ∉ nodes)
    (destination : Block) : Path (move parent b destination) root x nodes := by
  induction path with
  | here => exact .here
  | @step child rest nonroot _ ih =>
    simp only [List.mem_cons, not_or] at outside
    apply Path.step nonroot
    simpa [move, Ne.symm outside.1] using ih outside.2

-- move-blocks rejects a selected target or any selected ancestor of the
-- target. For a sibling move the destination is the target's parent.
theorem move_preserves_rooted (sibling : Bool) (nonroot : b ≠ root)
    (validTarget : sibling = true → target ≠ root)
    (targetPath : Path parent root target nodes) (guard : b ∉ nodes)
    {old : List Block} (path : Path parent root x old) :
    let destination := if sibling then parent target else target
    ∃ chain, Path (move parent b destination) root x chain := by
  intro destination
  have safe : ∃ chain, Path (move parent b destination) root destination chain := by
    cases sibling with
    | false => exact ⟨_, targetPath.unchanged guard destination⟩
    | true =>
      cases targetPath with
      | here => exact False.elim (validTarget rfl rfl)
      | step _ tail =>
        have outside := fun h => guard (List.mem_cons_of_mem target h)
        exact ⟨_, tail.unchanged outside destination⟩
  induction path with
  | here => exact ⟨_, .here⟩
  | @step child rest h _ ih =>
    by_cases moved : child = b
    · subst child
      obtain ⟨chain, newPath⟩ := safe
      exact ⟨b :: chain, .step nonroot (by simpa [move] using newPath)⟩
    · obtain ⟨chain, newPath⟩ := ih
      exact ⟨child :: chain, .step h (by simpa [move, moved] using newPath)⟩

end Logseq.Outliner
