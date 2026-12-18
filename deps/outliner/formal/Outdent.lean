namespace Logseq.Outliner

variable {Block : Type} [DecidableEq Block]

-- indent-outdent-blocks receives a normalized selection. Only its leading
-- run under the first parent p goes into the initial move-blocks call.
def outdentRoots (parent : Block → Block) (p : Block) (selection : List Block) :=
  selection.takeWhile (fun b => decide (parent b = p))

-- A later sibling beyond the boundary must not join the move either.
theorem outdent_exact_run {parent : Block → Block} {p : Block}
    {run rest : List Block} (siblings : ∀ b ∈ run, parent b = p)
    (boundary : ∀ b ∈ rest.head?, parent b ≠ p) :
    outdentRoots parent p (run ++ rest) = run := by
  unfold outdentRoots
  rw [List.takeWhile_append_of_pos (by simpa using siblings)]
  cases rest with
  | nil => simp
  | cons b bs =>
    have stop : parent b ≠ p := boundary b (by simp)
    simp [List.takeWhile_cons, stop]

-- The first move reparents only those roots. Direct outdent may then
-- adopt their following siblings, which also have parent p.
theorem outdent_preserves_other_parents (parent : Block → Block)
    (p b : Block) (selection : List Block) (outside : parent b ≠ p) :
    (if b ∈ outdentRoots parent p selection then parent p else parent b) = parent b := by
  apply if_neg
  unfold outdentRoots
  induction selection with
  | nil => simp
  | cons a rest ih =>
    by_cases same : parent a = p
    · have different : b ≠ a := fun eq => outside (eq.symm ▸ same)
      simp [List.takeWhile_cons, same, different, ih]
    · simp [List.takeWhile_cons, same]

end Logseq.Outliner
