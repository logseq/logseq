/- Run with Lean 4.19.0: lean JournalPrefix.lean

   The client has already replayed its current prefix. The inputs here
   are the new row positions after dropping overlap at that cursor.
   This checks the journal envelope. Payload correctness and the
   durability of replay must be established independently.
-/
set_option autoImplicit false

namespace Logseq.JournalPrefix

def consecutive (start : Nat) : Nat → List Nat
  | 0 => []
  | n + 1 => start :: consecutive (start + 1) n

def complete (cursor watermark : Nat) : List Nat → Bool
  | [] => cursor == watermark
  | position :: rows =>
      (position == cursor + 1) && (position ≤ watermark) &&
        complete position watermark rows

def legacyCursor (cursor watermark : Nat) : Nat := max cursor watermark

def cursorAfterReplay (cursor watermark : Nat) (rows : List Nat)
    (replayed : Bool) : Nat :=
  if complete cursor watermark rows && replayed then watermark else cursor

theorem legacy_empty_window_skips_transactions :
    legacyCursor 9 11 = 11 ∧ complete 9 11 [] = false := by decide

theorem complete_window_is_exact (cursor watermark : Nat) (rows : List Nat)
    (h : complete cursor watermark rows = true) :
    rows = consecutive (cursor + 1) rows.length ∧
      watermark = cursor + rows.length := by
  induction rows generalizing cursor with
  | nil =>
    have same : cursor = watermark := by simpa [complete] using h
    exact ⟨rfl, same.symm⟩
  | cons position rows ih =>
    simp only [complete, Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq] at h
    obtain ⟨⟨rfl, _⟩, tailComplete⟩ := h
    obtain ⟨tailExact, endExact⟩ := ih (cursor + 1) tailComplete
    constructor
    · simp only [List.length_cons, consecutive, List.cons.injEq, true_and]
      exact tailExact
    · simp only [List.length_cons]
      omega

theorem cursor_advance_requires_exact_replayed_suffix
    (cursor watermark : Nat) (rows : List Nat) (replayed : Bool)
    (advanced : cursor < cursorAfterReplay cursor watermark rows replayed) :
    rows = consecutive (cursor + 1) rows.length ∧
      watermark = cursor + rows.length ∧ replayed = true := by
  cases valid : complete cursor watermark rows <;>
    cases replay : replayed <;>
    simp_all [cursorAfterReplay]
  exact complete_window_is_exact cursor watermark rows valid

#print axioms complete_window_is_exact
#print axioms cursor_advance_requires_exact_replayed_suffix

end Logseq.JournalPrefix
