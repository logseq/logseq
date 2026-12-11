/- Run with Lean 4.19.0: lean UploadDeleteBoundary.lean

   Models UUID availability between upload entries. The server expands a
   deletion against its current graph. The client's normalized transaction
   can name fewer deletions than the server's journal will report.
   "requires" describes successful lookup refs within an entry; ordering
   inside a DataScript transaction is outside this model.
-/
set_option autoImplicit false

namespace Logseq.UploadDeleteBoundary

abbrev Blocks := List Nat

structure Entry where
  requires : Blocks
  creates : Blocks := []
  deleteRoots : Blocks := []
  deriving DecidableEq

def hasRefs (live : Blocks) (entry : Entry) : Bool :=
  entry.requires.all live.contains

def predicted (live : Blocks) (entry : Entry) : Blocks :=
  entry.creates ++ live.filter (fun uuid => !entry.deleteRoots.contains uuid)

/-- The authoritative graph carries the descendants of the roots on this version. -/
def applied (descendants : Nat → Blocks) (live : Blocks) (entry : Entry) : Blocks :=
  entry.creates ++ live.filter (fun uuid =>
    !(entry.deleteRoots.any (fun root => root == uuid || (descendants root).contains uuid)))

def applyBatch (descendants : Nat → Blocks) (live : Blocks) : List Entry → Option Blocks
  | [] => some live
  | entry :: rest =>
    if hasRefs live entry then applyBatch descendants (applied descendants live entry) rest
    else none

def legacyCheck (live : Blocks) : List Entry → Bool
  | [] => true
  | entry :: rest => hasRefs live entry && legacyCheck (predicted live entry) rest

def preparePrefix (live : Blocks) : List Entry → List Entry
  | [] => []
  | entry :: rest =>
    if hasRefs live entry then
      entry :: (if entry.deleteRoots.isEmpty then preparePrefix (predicted live entry) rest else [])
    else []

def checkPrefix (live : Blocks) : List Entry → Bool
  | [] => true
  | entry :: rest =>
    hasRefs live entry &&
    (if entry.deleteRoots.isEmpty then checkPrefix (predicted live entry) rest else rest.isEmpty)

theorem prepare_checks (live : Blocks) (pending : List Entry) :
    checkPrefix live (preparePrefix live pending) = true := by
  induction pending generalizing live with
  | nil => rfl
  | cons entry rest ih =>
    simp only [preparePrefix]
    split
    · rename_i refs
      cases h : entry.deleteRoots <;>
        simp [checkPrefix, refs, h, ih]
    · rfl

theorem check_implies_applies (descendants : Nat → Blocks) (live : Blocks)
    (batch : List Entry) (h : checkPrefix live batch = true) :
    ∃ after, applyBatch descendants live batch = some after := by
  induction batch generalizing live with
  | nil => exact ⟨live, rfl⟩
  | cons entry rest ih =>
    have refs : hasRefs live entry = true := by
      simp only [checkPrefix, Bool.and_eq_true] at h
      exact h.1
    cases roots : entry.deleteRoots with
    | nil =>
      have next : checkPrefix (predicted live entry) rest = true := by
        simpa [checkPrefix, refs, roots] using h
      have effect : applied descendants live entry = predicted live entry := by
        simp [applied, predicted, roots]
      simpa [applyBatch, refs, effect] using ih (predicted live entry) next
    | cons root roots' =>
      have empty : rest = [] := by
        simpa [checkPrefix, refs, roots, List.isEmpty_iff] using h
      exact ⟨applied descendants live entry, by simp [applyBatch, refs, empty]⟩

theorem prepared_prefix_does_not_fail_lookup (descendants : Nat → Blocks)
    (confirmed : Blocks) (pending : List Entry) :
    ∃ after, applyBatch descendants confirmed (preparePrefix confirmed pending) = some after :=
  check_implies_applies descendants confirmed _ (prepare_checks confirmed pending)

def deleteParent : Entry := { requires := [], deleteRoots := [1] }
def insertUnderMovedBlock : Entry := { requires := [2], creates := [3] }
def moved : Nat → Blocks := fun root => if root == 1 then [2] else []

theorem old_batch_fails_after_move_at_the_accepted_version :
    let confirmed := [1, 2]
    let queue := [deleteParent, insertUnderMovedBlock]
    legacyCheck confirmed queue = true ∧ applyBatch moved confirmed queue = none := by decide

theorem acknowledging_delete_reveals_the_missing_parent :
    let confirmed := [1, 2]
    let queue := [deleteParent, insertUnderMovedBlock]
    preparePrefix confirmed queue = [deleteParent] ∧
    applyBatch moved confirmed [deleteParent] = some [] ∧
    hasRefs [] insertUnderMovedBlock = false := by decide

def rememberedParent (display confirmed : Nat → Option Nat) (uuid : Nat) : Option Nat :=
  (display uuid).orElse (fun _ => confirmed uuid)

def resolveAncestor (live : Blocks) (parent : Nat → Option Nat) :
    Nat → Nat → Option Nat
  | 0, _ => none
  | fuel + 1, uuid =>
    if live.contains uuid then some uuid
    else (parent uuid).bind (resolveAncestor live parent fuel)

theorem resolved_ancestor_is_live (live : Blocks) (parent : Nat → Option Nat)
    (fuel uuid anchor : Nat) (h : resolveAncestor live parent fuel uuid = some anchor) :
    live.contains anchor = true := by
  induction fuel generalizing uuid with
  | zero => simp [resolveAncestor] at h
  | succ fuel ih =>
    cases liveHere : live.contains uuid with
    | false =>
      rw [resolveAncestor, liveHere] at h
      cases found : parent uuid with
      | none => simp [found] at h
      | some next => exact ih next (by simpa [found] using h)
    | true =>
      rw [resolveAncestor, liveHere] at h
      have same : uuid = anchor := by simpa using h
      subst anchor
      exact liveHere

theorem confirmed_chain_recovers_the_insert_anchor :
    let display := fun (_ : Nat) => (none : Option Nat)
    let confirmed := fun uuid => if uuid == 2 then some 1 else if uuid == 1 then some 0 else none
    resolveAncestor [0] display 3 2 = none ∧
    resolveAncestor [0] (rememberedParent display confirmed) 3 2 = some 0 := by decide

/- Pending inserts keep their originally observed ancestors, ordered
   nearest first. The recorded placement governs after the target is gone. -/
def recordedInsertParent (live ancestors : Blocks) : Option Nat :=
  ancestors.find? live.contains

theorem recorded_insert_parent_is_nearest_survivor
    (live absent rest : Blocks) (ancestor : Nat)
    (dead : absent.all (fun uuid => !live.contains uuid) = true)
    (present : live.contains ancestor = true) :
    recordedInsertParent live (absent ++ ancestor :: rest) = some ancestor := by
  induction absent with
  | nil =>
    unfold recordedInsertParent
    rw [List.nil_append, List.find?_cons, present]
  | cons uuid tail ih =>
    simp only [List.all_cons, Bool.and_eq_true, Bool.not_eq_true] at dead
    have missing : live.contains uuid = false := by
      cases h : live.contains uuid with
      | false => rfl
      | true => rw [h] at dead; exact dead.1.symm
    unfold recordedInsertParent
    rw [List.cons_append, List.find?_cons, missing]
    exact ih dead.2

theorem preserved_pending_placement_after_restart :
    let live := [0, 1]
    let recorded := [1, 0]
    resolveAncestor live (fun _ => none) 3 2 = none ∧
      recordedInsertParent live recorded = some 1 := by decide

inductive UploadDecision where
  | catchUp
  | repair
  | prepare (entries : List Entry)

def decideUpload (localCursor remoteCursor : Nat) (checksumMatches : Bool)
    (confirmed : Blocks) (pending : List Entry) : UploadDecision :=
  if localCursor ≠ remoteCursor then .catchUp
  else if !checksumMatches then .repair
  else .prepare (preparePrefix confirmed pending)

theorem same_cursor_with_different_checksum_defers_preparation
    (cursor : Nat) (confirmed : Blocks) (pending : List Entry) :
    decideUpload cursor cursor false confirmed pending = .repair := by
  simp [decideUpload]

theorem verified_replacement_resumes_the_upload
    (cursor : Nat) (serverBlocks : Blocks) (pending : List Entry)
    (descendants : Nat → Blocks) :
    ∃ entries after,
      decideUpload cursor cursor true serverBlocks pending = .prepare entries ∧
      applyBatch descendants serverBlocks entries = some after := by
  obtain ⟨after, applied⟩ := prepared_prefix_does_not_fail_lookup descendants serverBlocks pending
  exact ⟨preparePrefix serverBlocks pending, after, by simp [decideUpload], applied⟩

def afterMissingBlockReject (localCursor rejectCursor : Nat)
    (rejected : Entry) (pending : List Entry) : List Entry :=
  if localCursor < rejectCursor then pending else pending.filter (· != rejected)

theorem a_rejection_beyond_the_cursor_keeps_the_pending_queue
    (localCursor rejectCursor : Nat) (rejected : Entry) (pending : List Entry)
    (h : localCursor < rejectCursor) :
    afterMissingBlockReject localCursor rejectCursor rejected pending = pending := by
  simp [afterMissingBlockReject, h]

theorem an_insert_can_resume_with_a_surviving_ancestor :
    let insert := { requires := [2], creates := [3] : Entry }
    afterMissingBlockReject 1 2 insert [insert] = [insert] ∧
    recordedInsertParent [0, 1] [2, 1, 0] = some 1 ∧
    applyBatch (fun _ => []) [0, 1] [{ insert with requires := [1] }] = some [3, 0, 1] :=
  by decide

def recordedMove (live : Blocks) (source : Nat) (ancestors : Blocks) : Option Entry :=
  if live.contains source then
    (recordedInsertParent live ancestors).map (fun parent => { requires := [source, parent] })
  else none

theorem recorded_move_requires_only_live_blocks (live : Blocks) (source : Nat)
    (ancestors : Blocks) (move : Entry) (h : recordedMove live source ancestors = some move) :
    hasRefs live move = true := by
  unfold recordedMove at h
  split at h
  · rename_i sourceLive
    cases anchor : recordedInsertParent live ancestors with
    | none => simp [anchor] at h
    | some parent =>
      simp [anchor] at h
      subst move
      have parentLive : live.contains parent = true := List.find?_some anchor
      have sourceMember : source ∈ live := by simpa using sourceLive
      have parentMember : parent ∈ live := by simpa using parentLive
      simp [hasRefs, sourceMember, parentMember]
  · simp at h

theorem cross_page_move_preserves_placement_after_reopen :
    recordedMove [0, 1, 2] 2 [3, 1] = some { requires := [2, 1] } := by decide

def deletedTargetPlacement (live ancestors : Blocks) (beforeImage : Option Nat) : Option Nat :=
  match ancestors with
  | [] => beforeImage
  | _ :: _ => recordedInsertParent live ancestors

theorem a_queued_placement_is_independent_of_reopen
    (live tail : Blocks) (parent : Nat) (beforeReopen afterReopen : Option Nat) :
    deletedTargetPlacement live (parent :: tail) beforeReopen =
      deletedTargetPlacement live (parent :: tail) afterReopen := by
  rfl

theorem a_relocated_and_deleted_sibling_keeps_the_original_page :
    deletedTargetPlacement [0, 1, 2] [3, 1] (some 0) = some 1 ∧
      deletedTargetPlacement [0, 1, 2] [3, 1] none = some 1 := by decide

/- The worker searches the original parent's children from the recorded
   order toward the left, excluding the blocks being moved. -/
def recordedLeftSibling (orderedChildren : List (Nat × Nat))
    (moved : Blocks) (order : Nat) : Option (Nat × Nat) :=
  orderedChildren.find? (fun child => decide (child.2 < order) && !moved.contains child.1)

theorem recorded_left_sibling_precedes_the_anchor_and_is_not_moved
    (children : List (Nat × Nat)) (moved : Blocks) (order : Nat) (sibling : Nat × Nat)
    (chosen : recordedLeftSibling children moved order = some sibling) :
    sibling.2 < order ∧ moved.contains sibling.1 = false := by
  unfold recordedLeftSibling at chosen
  simpa [Bool.and_eq_true] using List.find?_some chosen

def recordedTemplateCopy (live ancestors copied : Blocks) : Option Entry :=
  (recordedInsertParent live ancestors).map (fun parent =>
    { requires := [parent], creates := copied })

theorem recorded_template_placement_keeps_the_copy
    (live ancestors copied : Blocks) (entry : Entry)
    (placed : recordedTemplateCopy live ancestors copied = some entry) :
    hasRefs live entry = true ∧ entry.creates = copied := by
  unfold recordedTemplateCopy at placed
  cases anchor : recordedInsertParent live ancestors with
  | none => simp [anchor] at placed
  | some parent =>
    simp [anchor] at placed
    subst entry
    have parentLive : live.contains parent = true := List.find?_some anchor
    have parentMember : parent ∈ live := by simpa using parentLive
    simp [hasRefs, parentMember]

def replayRecordedTemplate (live ancestors copied : Blocks) (source : Nat) :
    Option (Entry × Option Nat) :=
  (recordedTemplateCopy live ancestors copied).map (fun entry =>
    (entry, if live.contains source then some source else none))

theorem a_deleted_source_removes_only_the_template_link
    (live ancestors copied : Blocks) (source : Nat)
    (deleted : live.contains source = false) :
    replayRecordedTemplate live ancestors copied source =
      (recordedTemplateCopy live ancestors copied).map (fun entry => (entry, none)) := by
  have missing : source ∉ live := by simpa using deleted
  simp [replayRecordedTemplate, missing]

def replayTemplateReplacement (live : Blocks) (target : Nat) (ancestors copied : Blocks) :
    Option (Option Nat × Entry) :=
  if live.contains target then
    some (some target, { requires := [target], creates := copied })
  else
    (recordedTemplateCopy live ancestors copied).map (fun entry => (none, entry))

theorem replacement_does_not_overwrite_its_fallback
    (live ancestors copied : Blocks) (target destination : Nat)
    (deleted : target ∉ live)
    (placed : recordedInsertParent live ancestors = some destination) :
    replayTemplateReplacement live target ancestors copied =
      some (none, { requires := [destination], creates := copied }) := by
  simp [replayTemplateReplacement, recordedTemplateCopy, deleted, placed]

theorem paste_replays_only_independent_copies
    (live ancestors copied : Blocks) (target destination : Nat)
    (deleted : target ∉ live)
    (placed : recordedInsertParent live ancestors = some destination)
    (independent : target ∉ copied) :
    ∃ entry, replayTemplateReplacement live target ancestors copied = some (none, entry) ∧
      target ∉ entry.creates := by
  exact ⟨{ requires := [destination], creates := copied },
    replacement_does_not_overwrite_its_fallback live ancestors copied target destination deleted placed,
    independent⟩

def pasteAfterReplacementDelete (target : Nat) (blocks : Blocks) : Blocks :=
  match blocks with
  | [] => []
  | first :: rest => if first = target then rest else blocks

theorem paste_keeps_an_independent_first_block (target first : Nat) (rest : Blocks)
    (independent : first ≠ target) :
    pasteAfterReplacementDelete target (first :: rest) = first :: rest := by
  simp [pasteAfterReplacementDelete, independent]

theorem paste_drops_the_deleted_replacement (target : Nat) (rest : Blocks) :
    pasteAfterReplacementDelete target (target :: rest) = rest := by
  simp [pasteAfterReplacementDelete]

theorem a_deleted_buffer_save_cannot_block_a_template_fallback
    (descendants : Nat → Blocks) (live : Blocks) (target destination : Nat) (copied : Blocks)
    (deleted : target ∉ live) (survives : destination ∈ live) :
    let save : Entry := { requires := [target] }
    let insert : Entry := { requires := [destination], creates := copied }
    applyBatch descendants live [save, insert] = none ∧
    applyBatch descendants live [insert] = some (copied ++ live) := by
  simp [applyBatch, hasRefs, applied, deleted, survives]

theorem accepted_create_makes_its_new_target_available
    (descendants : Nat → Blocks) (confirmed : Blocks) (create : Entry) (copy : Nat)
    (ready : hasRefs confirmed create = true) (created : copy ∈ create.creates) :
    ∃ after, applyBatch descendants confirmed [create] = some after ∧ copy ∈ after := by
  exact ⟨applied descendants confirmed create, by simp [applyBatch, ready],
    List.mem_append_left _ created⟩

theorem an_edit_of_a_recovered_copy_can_rebase_after_confirmation :
    let confirmed := [1]
    let create : Entry := { requires := [1], creates := [3] }
    let edit : Entry := { requires := [3, 2] }
    hasRefs (predicted confirmed create) edit = false ∧
    applyBatch (fun _ => []) confirmed [create] = some [3, 1] ∧
    applyBatch (fun _ => []) [3, 1] [{ edit with requires := [3] }] = some [3, 1] ∧
    applyBatch (fun _ => []) [3, 1] [{ requires := [3], creates := [2] }] = some [2, 3, 1] :=
  by decide

#print axioms prepared_prefix_does_not_fail_lookup
#print axioms resolved_ancestor_is_live
#print axioms recorded_insert_parent_is_nearest_survivor

end Logseq.UploadDeleteBoundary
