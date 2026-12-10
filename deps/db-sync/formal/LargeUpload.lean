import Std

set_option autoImplicit false

namespace LargeUpload

-- Each acknowledged occurrence removes at most one equal prepared item.
def remaining {α : Type} [BEq α] (prepared acknowledged : List α) : List α :=
  acknowledged.foldl List.erase prepared

theorem remaining_count {α : Type} [BEq α] [LawfulBEq α]
    (prepared acknowledged : List α) (item : α) :
    (remaining prepared acknowledged).count item =
      prepared.count item - acknowledged.count item := by
  induction acknowledged generalizing prepared with
  | nil => simp [remaining]
  | cons first rest ih =>
    change (remaining (prepared.erase first) rest).count item =
      prepared.count item - (first :: rest).count item
    rw [ih]
    by_cases h : item = first
    · subst first
      simp
      omega
    · have h' : first ≠ item := Ne.symm h
      simp [List.count_erase_of_ne h, h', h]

-- A conflict candidate needs a remaining datom for its title. Coverage
-- on another title, or of fewer identical datoms, cannot settle it.
theorem a_receipted_title_has_no_pending_conflict_items
    {Edit : Type} [BEq Edit] [LawfulBEq Edit]
    (touchesTitle : Edit → Bool) (prepared receipts : List Edit)
    (covered : ∀ edit, touchesTitle edit = true → prepared.count edit ≤ receipts.count edit) :
    ((remaining prepared receipts).filter touchesTitle) = [] := by
  apply List.eq_nil_iff_forall_not_mem.mpr
  intro edit present
  obtain ⟨pending, titleEdit⟩ := List.mem_filter.mp present
  have outstanding := List.count_pos_iff.mpr pending
  rw [remaining_count, Nat.sub_eq_zero_of_le (covered edit titleEdit)] at outstanding
  exact (Nat.lt_irrefl 0) outstanding

-- The last foreign title supersedes earlier titles within a page. A
-- matching title also removes the conflict saved from a previous page.
def applyForeignTitles {Title : Type} [BEq Title]
    (current : Title) (conflict : Option Title) (foreign : List Title) : Option Title :=
  foreign.foldl (fun _ title => if title == current then none else some title) conflict

theorem later_matching_title_clears_conflict
    {Title : Type} [BEq Title] [LawfulBEq Title]
    (current : Title) (conflict : Option Title) (foreign : List Title) :
    applyForeignTitles current conflict (foreign ++ [current]) = none := by
  simp [applyForeignTitles, List.foldl_append]

theorem splitting_foreign_edits_into_pages_keeps_the_same_conflict
    {Title : Type} [BEq Title]
    (current : Title) (conflict : Option Title) (first second : List Title) :
    applyForeignTitles current conflict (first ++ second) =
      applyForeignTitles current (applyForeignTitles current conflict first) second := by
  simp [applyForeignTitles, List.foldl_append]

def author : List Nat := [0, 1, 2, 3, 4, 5]
def edits : List Nat := [10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21]

def firstRequest : List Nat := (author ++ edits).take 6

-- The confirmed author drops out of the next preparation.
theorem old_offset_skips_unacknowledged_edits :
    firstRequest = author ∧
    edits.drop firstRequest.length = [16, 17, 18, 19, 20, 21] := by decide

theorem exact_acknowledgements_keep_every_edit :
    remaining edits firstRequest = edits := by decide

-- A rebased cardinality-one slot can contain a new retract of the
-- current value. Its key omits the value and stamp, while determining
-- whether it is settled still consumes exact acknowledged occurrences.
-- Use the receipts as evidence even after a rewrite removes the slot.
def keepRebased {Key Edit : Type} [BEq Key] [BEq Edit] (key : Edit → Key)
    (original acknowledged rebased : List Edit) : List Edit :=
  let pendingKeys := (remaining original acknowledged).map key
  let receiptKeys := acknowledged.map key
  rebased.filter fun edit => !receiptKeys.contains (key edit) || pendingKeys.contains (key edit)

theorem settled_key_cannot_be_reissued
    {Key Edit : Type} [BEq Key] [LawfulBEq Key] [BEq Edit]
    (key : Edit → Key) (original acknowledged rebased : List Edit) (k : Key)
    (hasReceipt : k ∈ acknowledged.map key)
    (nothingPending : k ∉ (remaining original acknowledged).map key)
    (edit : Edit) (hasKey : key edit = k) :
    edit ∉ keepRebased key original acknowledged rebased := by
  simp [keepRebased, hasKey, hasReceipt, nothingPending]

theorem pending_key_can_be_reissued
    {Key Edit : Type} [BEq Key] [LawfulBEq Key] [BEq Edit]
    (key : Edit → Key) (original acknowledged rebased : List Edit) (edit : Edit)
    (stillPending : key edit ∈ (remaining original acknowledged).map key) :
    edit ∈ keepRebased key original acknowledged rebased ↔ edit ∈ rebased := by
  simp [keepRebased, stillPending]

theorem settled_key_stays_absent_on_a_second_rebase
    {Key Edit : Type} [BEq Key] [LawfulBEq Key] [BEq Edit]
    (key : Edit → Key) (original acknowledged first second : List Edit) (k : Key)
    (hasReceipt : k ∈ acknowledged.map key)
    (nothingPending : k ∉ (remaining original acknowledged).map key)
    (edit : Edit) (hasKey : key edit = k) :
    edit ∉ keepRebased key (keepRebased key original acknowledged first) acknowledged second := by
  apply settled_key_cannot_be_reissued _ _ _ _ _ hasReceipt _ edit hasKey
  intro remainingKey
  obtain ⟨previous, previousPending, previousKey⟩ := List.mem_map.mp remainingKey
  have remaining_subset (items receipts : List Edit) : remaining items receipts ⊆ items := by
    induction receipts generalizing items with
    | nil => exact fun _ h => h
    | cons first rest ih =>
      exact fun _ h => List.erase_sublist.subset (ih (items.erase first) h)
  have survived := remaining_subset (keepRebased key original acknowledged first) acknowledged previousPending
  exact settled_key_cannot_be_reissued _ _ _ _ _ hasReceipt nothingPending previous previousKey survived

def discardDeletedSave {Subject Edit : Type} [BEq Subject] [BEq Edit]
    (subject : Edit → Subject) (isContent : Edit → Bool) (original acknowledged : List Edit) (saved : Subject)
    (existsInConfirmed existsInReplay : Bool) : Bool :=
  let originalContent := original.filter isContent
  let pendingContent := (remaining original acknowledged).filter isContent
  !existsInConfirmed && !existsInReplay && (originalContent.map subject).contains saved &&
    !(pendingContent.map subject).contains saved

theorem a_save_with_pending_content_cannot_be_discarded
    {Subject Edit : Type} [BEq Subject] [LawfulBEq Subject] [BEq Edit]
    (subject : Edit → Subject) (isContent : Edit → Bool) (original acknowledged : List Edit)
    (saved : Subject)
    (stillPending : saved ∈ ((remaining original acknowledged).filter isContent).map subject)
    (existsInConfirmed existsInReplay : Bool) :
    discardDeletedSave subject isContent original acknowledged saved existsInConfirmed existsInReplay = false := by
  simp [discardDeletedSave, stillPending]

theorem a_deleted_save_with_only_a_timestamp_left_can_be_skipped
    {Subject Edit : Type} [BEq Subject] [LawfulBEq Subject] [BEq Edit]
    (subject : Edit → Subject) (isContent : Edit → Bool) (original acknowledged : List Edit)
    (saved : Subject)
    (wasEdited : saved ∈ (original.filter isContent).map subject)
    (noPendingContent : saved ∉ ((remaining original acknowledged).filter isContent).map subject) :
    discardDeletedSave subject isContent original acknowledged saved false false = true := by
  simp [discardDeletedSave, wasEdited, noPendingContent]

def archivedSaveItems {Edit : Type} [BEq Edit] (isDeletedContent : Edit → Bool)
    (original acknowledged : List Edit) : List Edit :=
  (remaining original acknowledged).filter isDeletedContent

theorem archived_save_contains_exactly_the_pending_content_of_deleted_blocks
    {Edit : Type} [BEq Edit] (isDeletedContent : Edit → Bool)
    (original acknowledged : List Edit) (edit : Edit) :
    edit ∈ archivedSaveItems isDeletedContent original acknowledged ↔
      edit ∈ remaining original acknowledged ∧ isDeletedContent edit = true := by
  simp [archivedSaveItems]

theorem archive_without_receipts_keeps_all_unresolved_content
    {Edit : Type} [BEq Edit] (isDeletedContent : Edit → Bool) (original : List Edit) :
    archivedSaveItems isDeletedContent original [] = original.filter isDeletedContent := by
  simp [archivedSaveItems, remaining]

-- One fragment with a recorded UUID and one later write to the same field.
-- "Caught up" means the cursor covers the complete server journal, so a
-- pull cannot miss the fragment's row, even when the ACK is lost.
structure Recovery where
  applied : Bool
  caughtUp : Bool
  receipt : Bool
  laterEdit : Bool
  title : Nat
  deriving DecidableEq

def initial : Recovery := ⟨false, true, false, false, 0⟩

def upload (s : Recovery) : Recovery :=
  { s with applied := true, caughtUp := false, title := 1 }

def editLater (s : Recovery) : Recovery :=
  { s with laterEdit := true, caughtUp := false, title := 2 }

def pull (s : Recovery) : Recovery :=
  { s with caughtUp := true, receipt := s.applied }

def canUpload (s : Recovery) : Prop := s.caughtUp = true ∧ s.receipt = false

inductive Step : Recovery → Recovery → Prop where
  | upload (s : Recovery) (h : canUpload s) : Step s (upload s)
  | editLater (s : Recovery) (h : s.applied = true) : Step s (editLater s)
  | disconnect (s : Recovery) : Step s s
  | pull (s : Recovery) : Step s (pull s)

def safe (s : Recovery) : Prop :=
  (s.applied = true → s.caughtUp = true → s.receipt = true) ∧
  (s.laterEdit = true → s.applied = true ∧ s.title = 2)

theorem initial_safe : safe initial := by simp [safe, initial]

theorem step_safe {s next : Recovery} (step : Step s next) (h : safe s) :
    safe next := by
  cases step with
  | upload enabled =>
    rcases h with ⟨hasReceipt, later⟩
    rcases enabled with ⟨caughtUp, noReceipt⟩
    refine ⟨by simp [upload], ?_⟩
    intro laterEdit
    have applied := (later laterEdit).1
    simp [hasReceipt applied caughtUp] at noReceipt
  | editLater applied => simp [safe, editLater, applied]
  | disconnect => exact h
  | pull => exact ⟨fun applied _ => applied, h.2⟩

inductive Reachable : Recovery → Prop where
  | initial : Reachable initial
  | step {s next : Recovery} : Reachable s → Step s next → Reachable next

theorem reachable_safe {s : Recovery} (run : Reachable s) : safe s := by
  induction run with
  | initial => exact initial_safe
  | step _ transition ih => exact step_safe transition ih

theorem later_edit_preserved {s : Recovery} (run : Reachable s) (later : s.laterEdit = true) :
    s.title = 2 :=
  ((reachable_safe run).2 later).2

-- An idless fragment does not produce a match in the local outbox.
-- Retrying the full edit afterward overwrites the already later title.
def oldPull (s : Recovery) : Recovery :=
  { s with caughtUp := true }

def oldAfterReconnect : Recovery := oldPull (editLater (upload initial))

theorem old_reconnect_can_overwrite_later_edit :
    canUpload oldAfterReconnect ∧ (upload oldAfterReconnect).title = 1 := by unfold canUpload; decide

-- Recording linked lookup refs in a set preserves group membership.
-- A tempid always belongs to its group. An existing entity joins only
-- when the item has a dependency and its lookup is linked.
theorem lookup_index_preserves_group_membership
    {α : Type} [BEq α] [EquivBEq α] [Hashable α] [LawfulHashable α]
    (linked : List α) (entity : α) (tempid needsExisting : Bool) :
    (tempid || (needsExisting && (Std.HashSet.ofList linked).contains entity)) =
    (tempid || (linked.contains entity && needsExisting)) := by
  rw [Std.HashSet.contains_ofList, Bool.and_comm]

end LargeUpload
