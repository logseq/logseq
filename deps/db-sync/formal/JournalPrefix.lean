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

/- The native client formerly narrowed raw 64-bit JSON positions to
   machine ints before checking this predicate. This is the modulo part
   of that narrowing, valid for this counterexample's small result. -/
def narrowedPosition (wire : Int) : Nat := (wire % (2 ^ 63)).toNat

def checkedPosition (limit : Nat) (wire : Int) : Option Nat :=
  if 0 ≤ wire ∧ wire ≤ Int.ofNat limit then some wire.toNat else none

theorem unchecked_integer_narrowing_can_supply_a_missing_row :
    let invalid : Int := -(2 ^ 63) + 10
    complete 9 11 [narrowedPosition invalid, 11] = true ∧
      checkedPosition 9007199254740991 invalid = none := by decide

theorem checked_position_preserves_value (limit : Nat) (wire : Int) (position : Nat)
    (accepted : checkedPosition limit wire = some position) :
    wire = Int.ofNat position := by
  unfold checkedPosition at accepted
  split at accepted
  · rename_i bounds
    cases accepted
    exact (Int.toNat_of_nonneg bounds.1).symm
  · contradiction

/- The server head is a bound for catch-up. The page boundary is the row
   applied by the graph transaction. Processing its receipts and saving the
   cursor can be interrupted after the graph transaction commits. -/
structure Catchup where
  processed : Nat
  applied : Nat
deriving DecidableEq

def applyPage (state : Catchup) (boundary head : Nat) (rows : List Nat)
    (processedReceipts : Bool) : Catchup :=
  if state.processed < boundary ∧ boundary ≤ head ∧ state.applied ≤ head ∧
      complete state.processed boundary rows = true then
    ⟨if processedReceipts then boundary else state.processed, max state.applied boundary⟩
  else state

theorem apply_page_preserves_cursor_coverage (s : Catchup) (boundary head : Nat)
    (rows : List Nat) (processedReceipts : Bool) (covered : s.processed ≤ s.applied) :
    (applyPage s boundary head rows processedReceipts).processed ≤
      (applyPage s boundary head rows processedReceipts).applied := by
  unfold applyPage
  split
  · cases processedReceipts <;> simp <;> omega
  · exact covered

theorem partial_page_only_advances_to_its_boundary (s : Catchup) (boundary head : Nat)
    (rows : List Nat) (advance : s.processed < boundary) (beforeHead : boundary < head)
    (covered : s.applied ≤ head) (exactRows : complete s.processed boundary rows = true) :
    (applyPage s boundary head rows true).processed = boundary := by
  simp [applyPage, advance, Nat.le_of_lt beforeHead, covered, exactRows]

theorem recover_durable_page_without_reapplying (s : Catchup) (boundary head : Nat)
    (rows : List Nat) (advance : s.processed < boundary)
    (durable : boundary ≤ s.applied) (beforeHead : s.applied ≤ head)
    (exactRows : complete s.processed boundary rows = true) :
    applyPage s boundary head rows true = ⟨boundary, s.applied⟩ := by
  simp [applyPage, advance, Nat.le_trans durable beforeHead, beforeHead, exactRows,
    Nat.max_eq_left durable]

theorem successful_page_reduces_distance_to_fixed_head (start boundary head : Nat)
    (advance : start < boundary) (bounded : boundary ≤ head) :
    head - boundary < head - start := by omega

/- One accepted upload can have several consecutive positions. Its ID is
   visible on a page only once all positions of that run are covered. -/
def pageHasReceipt (start boundary lastPart : Nat) : Bool :=
  decide (start < lastPart ∧ lastPart ≤ boundary)

def discardAttempt (sentAt boundary head : Nat) (receiptPresent : Bool) : Bool :=
  decide (sentAt < boundary ∧ boundary = head) && !receiptPresent

theorem split_upload_neither_confirmed_nor_discarded (start boundary lastPart head : Nat)
    (sentAt : Nat) (unfinished : boundary < lastPart) (bounded : lastPart ≤ head) :
    pageHasReceipt start boundary lastPart = false ∧
      discardAttempt sentAt boundary head false = false := by
  have noReceipt : ¬ (start < lastPart ∧ lastPart ≤ boundary) := by omega
  have beforeHead : boundary ≠ head := by omega
  simp [pageHasReceipt, discardAttempt, noReceipt, beforeHead]

theorem terminal_run_can_confirm_after_reconnect (start boundary lastPart : Nat)
    (remaining : start < lastPart) (finished : lastPart ≤ boundary) :
    pageHasReceipt start boundary lastPart = true := by
  simp [pageHasReceipt, remaining, finished]

theorem old_receipt_pruning_discards_an_accepted_split_upload :
    (decide (0 < 1) && !pageHasReceipt 0 1 2) = true ∧
      discardAttempt 0 1 2 (pageHasReceipt 0 1 2) = false := by decide

theorem acceptance_without_journal_does_not_advance_cursor (cursor head : Nat) :
    cursorAfterReplay cursor head [] true = cursor := by
  by_cases same : cursor = head
  · simp [cursorAfterReplay, complete, same]
  · simp [cursorAfterReplay, complete, same]

#print axioms complete_window_is_exact
#print axioms cursor_advance_requires_exact_replayed_suffix
#print axioms checked_position_preserves_value

end Logseq.JournalPrefix
