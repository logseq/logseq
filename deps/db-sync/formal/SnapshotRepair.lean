import Std

set_option autoImplicit false

namespace Logseq.SnapshotRepair

/- Each journal row can carry the same upload ID as an earlier chunk.
   Querying a snapshot's receipts must exclude rows beyond its position. -/
def latestReceipt (id through : Nat) : List (Nat × Nat) → Option Nat
  | [] => none
  | (tx, t) :: rest =>
      let tail := latestReceipt id through rest
      if tx = id ∧ t ≤ through then some (max t (tail.getD t)) else tail

theorem returned_receipt_is_covered (id through t : Nat) (journal : List (Nat × Nat))
    (found : latestReceipt id through journal = some t) : (id, t) ∈ journal ∧ t ≤ through := by
  induction journal generalizing t with
  | nil => simp [latestReceipt] at found
  | cons entry tail ih =>
    obtain ⟨tx, position⟩ := entry
    by_cases eligible : tx = id ∧ position ≤ through
    · obtain ⟨rfl, bounded⟩ := eligible
      cases receipt : latestReceipt tx through tail with
      | none =>
        simp [latestReceipt, bounded, receipt] at found
        subst t
        simp [bounded]
      | some earlier =>
        simp [latestReceipt, bounded, receipt] at found
        have ht : t = max position earlier := found.symm
        subst t
        have covered := ih earlier receipt
        rcases Nat.le_total position earlier with le | le
        · simp [Nat.max_eq_right le, covered.1, covered.2]
        · simp [Nat.max_eq_left le, bounded]
    · have covered := ih t (by simpa [latestReceipt, eligible] using found)
      exact ⟨List.mem_cons_of_mem _ covered.1, covered.2⟩

theorem latest_receipt_skips_a_post_snapshot_duplicate :
    latestReceipt 1 4 [(1, 3), (1, 4), (1, 5), (2, 4)] = some 4 := by decide

theorem latest_receipt_includes_each_covered_position
    (id through t : Nat) (journal : List (Nat × Nat))
    (present : (id, t) ∈ journal) (bounded : t ≤ through) :
    ∃ latest, latestReceipt id through journal = some latest ∧ t ≤ latest := by
  induction journal with
  | nil => simp at present
  | cons entry tail ih =>
    obtain ⟨tx, position⟩ := entry
    rcases List.mem_cons.mp present with same | later
    · cases same
      exact ⟨max t ((latestReceipt id through tail).getD t),
          by simp [latestReceipt, bounded], Nat.le_max_left _ _⟩
    · obtain ⟨latest, receipt, le⟩ := ih later
      by_cases eligible : tx = id ∧ position ≤ through
      · exact ⟨_, by simp [latestReceipt, eligible, receipt],
          Nat.le_trans le (Nat.le_max_right position latest)⟩
      · exact ⟨latest, by simp [latestReceipt, eligible, receipt], le⟩

/- The graph commit persists the pinned position and covered receipts.
   The client-ops commit settles only those receipts before exposing the
   snapshot cursor. A second open sees the installed generation. -/
def settleCovered (pending receipts : List Nat) : List Nat :=
  pending.filter (fun id => !(receipts.contains id))

theorem retains_each_unacknowledged_edit (pending receipts : List Nat) (id : Nat)
    (queued : id ∈ pending) (unacknowledged : id ∉ receipts) :
    id ∈ settleCovered pending receipts := by
  simp [settleCovered, queued, unacknowledged]

theorem retires_each_covered_edit (pending receipts : List Nat) (id : Nat)
    (accepted : id ∈ receipts) : id ∉ settleCovered pending receipts := by
  simp [settleCovered, accepted]

def settleOnOpen (installed target : Nat) (pending receipts : List Nat) : List Nat :=
  if installed = target then pending else settleCovered pending receipts

theorem restart_after_the_outbox_commit_preserves_new_edits
    (generation : Nat) (pending receipts : List Nat) :
    settleOnOpen generation generation pending receipts = pending := by
  simp [settleOnOpen]

/- The journal-triggered repair can advance the checkpoint only if the
   verified snapshot covers both the old cursor and the failed window. -/
def coversRepair (verified : Bool) (cursor failedThrough position : Nat) : Prop :=
  verified = true ∧ max cursor failedThrough ≤ position

theorem repair_covers_the_failed_window (verified : Bool)
    (cursor failedThrough position : Nat)
    (installable : coversRepair verified cursor failedThrough position) :
    verified = true ∧ cursor ≤ position ∧ failedThrough ≤ position := by
  exact ⟨installable.1, Nat.le_trans (Nat.le_max_left _ _) installable.2,
    Nat.le_trans (Nat.le_max_right _ _) installable.2⟩

theorem verified_covering_snapshot_can_repair (cursor failedThrough position : Nat)
    (coversCursor : cursor ≤ position) (coversWindow : failedThrough ≤ position) :
    coversRepair true cursor failedThrough position := by
  exact ⟨rfl, Nat.max_le.mpr ⟨coversCursor, coversWindow⟩⟩

end Logseq.SnapshotRepair
