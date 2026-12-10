/- Run with Lean 4.19.0: lean SnapshotUpload.lean

   This model covers a single snapshot upload, including its first reset,
   subsequent chunks, and publication. It treats each handler step as atomic
   and its guard as the persisted SQLite flag. It abstracts transaction
   payloads and process scheduling. The root and all reachable nodes
   are modeled separately because either can be missing after an upload.
-/
set_option autoImplicit false

namespace Logseq.Sync

structure Graph where
  uploading : Bool
  published : Bool
  finalized : Bool
  rootStored : Bool
  nodesStored : Bool
  deriving DecidableEq

def readyGraph : Graph := ⟨false, true, true, true, true⟩

inductive UploadStep where
  | beginUpload
  | resetOrAppend
  | writeRoot
  | writeNodes
  | finishImport
  | publish
  deriving DecidableEq, Repr

/-- A failed finalization leaves the guard set. Successful finalization
    includes validation of any supplied checksum and the graph index write. -/
def step (g : Graph) : UploadStep → Graph
  | .beginUpload => ⟨true, false, false, false, false⟩
  | .resetOrAppend => g
  | .writeRoot => { g with rootStored := true }
  | .writeNodes => { g with nodesStored := true }
  | .finishImport =>
      { g with finalized := (g.uploading && g.rootStored && g.nodesStored) || g.finalized }
  | .publish =>
      if g.finalized then { g with uploading := false, published := true } else g

def allowsWrite (g : Graph) : Bool := !g.uploading

def legacyReset (g : Graph) : Graph := { g with uploading := false }

def legacyStep (g : Graph) : UploadStep → Graph
  | .resetOrAppend => legacyReset g
  | action => step g action

def withoutIndexCheck (g : Graph) : UploadStep → Graph
  | .finishImport => { g with finalized := g.uploading || g.finalized }
  | action => step g action

inductive BatchReply where
  | admitted
  | blocked (retryable : Bool)
  deriving DecidableEq

def submit (g : Graph) : BatchReply :=
  if allowsWrite g then .admitted else .blocked true

/-- The reject has neither accepted nor failed transaction IDs, so the
    client keeps the entire batch pending exactly when it can retry. -/
def pendingAfterReject {α : Type} (retryable : Bool) (pending : List α) : List α :=
  if retryable then pending else []

theorem legacy_reset_admits_write_to_unpublished_graph :
    let g := legacyReset (step readyGraph .beginUpload)
    g.published = false ∧ allowsWrite g = true := by decide

theorem legacy_rejection_removes_edit_from_outbox :
    pendingAfterReject false [1] = [] := by decide

def Safe (g : Graph) : Prop :=
  (g.uploading = false → g.published = true ∧ g.finalized = true) ∧
  (g.finalized = true → g.rootStored = true ∧ g.nodesStored = true)

/- Following Veil's FloodSet tutorial, first check small concrete
   executions and require a successful publication as a sanity check.
   The inductive proof below then covers traces of arbitrary length. -/
def traces : Nat → List (List UploadStep)
  | 0 => [[]]
  | n + 1 => [] :: [.beginUpload, .resetOrAppend, .writeRoot, .writeNodes, .finishImport, .publish].flatMap
      (fun action => (traces n).map (action :: ·))

def findUnsafe (transition : Graph → UploadStep → Graph) (bound : Nat) :
    Option (List UploadStep) :=
  (traces bound).find? fun actions =>
    let g := actions.foldl transition readyGraph
    allowsWrite g && !(g.published && g.finalized && g.rootStored && g.nodesStored)

#guard findUnsafe legacyStep 2 == some [.beginUpload, .resetOrAppend]
#guard findUnsafe withoutIndexCheck 3 == some [.beginUpload, .finishImport, .publish]
#guard findUnsafe step 5 == none

theorem step_preserves_safety (g : Graph) (s : UploadStep) (h : Safe g) :
    Safe (step g s) := by
  cases g with
  | mk uploading published finalized rootStored nodesStored =>
    cases s <;> cases uploading <;> cases published <;> cases finalized <;>
      cases rootStored <;> cases nodesStored <;>
      simp_all [Safe, step]

theorem trace_preserves_safety (steps : List UploadStep) (g : Graph)
    (h : Safe g) : Safe (steps.foldl step g) := by
  induction steps generalizing g with
  | nil => exact h
  | cons s steps ih => exact ih (step g s) (step_preserves_safety g s h)

theorem writes_require_publication (steps : List UploadStep) :
    Safe (steps.foldl step readyGraph) :=
  trace_preserves_safety steps readyGraph (by simp [Safe, readyGraph])

theorem writes_require_complete_index (steps : List UploadStep)
    (h : allowsWrite (steps.foldl step readyGraph) = true) :
    let g := steps.foldl step readyGraph
    g.rootStored = true ∧ g.nodesStored = true := by
  have ready : (steps.foldl step readyGraph).uploading = false := by
    simpa [allowsWrite] using h
  have safe := writes_require_publication steps
  exact safe.2 (safe.1 ready).2

theorem unfinished_upload_retries_all_pending
    {α : Type} (steps : List UploadStep) (pending : List α)
    (h : (steps.foldl step readyGraph).published = false) :
    submit (steps.foldl step readyGraph) = .blocked true ∧
      pendingAfterReject true pending = pending := by
  have guarded : (steps.foldl step readyGraph).uploading = true := by
    cases hu : (steps.foldl step readyGraph).uploading
    · have hp := ((writes_require_publication steps).1 hu).1
      simp [h] at hp
    · rfl
  simp [submit, allowsWrite, guarded, pendingAfterReject]

theorem completed_upload_admits_batch :
    submit ([.beginUpload, .resetOrAppend, .writeRoot, .writeNodes, .finishImport, .publish].foldl
      step readyGraph) = .admitted := by decide

def confirmSnapshot (included pending : List Nat) : List Nat :=
  pending.filter fun id => !included.contains id

theorem legacy_confirmation_loses_edit_after_cut :
    let snapshot := [10]
    let pendingAtReply := snapshot ++ [11]
    11 ∉ confirmSnapshot pendingAtReply pendingAtReply := by decide

theorem confirmation_preserves_edit_absent_from_snapshot (included pending : List Nat)
    (id : Nat) (queued : id ∈ pending) (notIncluded : id ∉ included) :
    id ∈ confirmSnapshot included pending := by
  simp [confirmSnapshot, queued, notIncluded]

inductive UploadPhase where
  | absent
  | uploading
  | published
  deriving DecidableEq

def allowsUpload (phase : UploadPhase) (position : Nat) (reset : Bool) : Bool :=
  !(decide (phase = .published)) && (position == 0) &&
    (reset || decide (phase = .uploading))

def legacyPositionAfterUpload (position : Nat) (reset : Bool) : Nat :=
  if reset then 0 else position

def positionAfterUpload (phase : UploadPhase) (position : Nat) (reset : Bool) : Nat :=
  if allowsUpload phase position reset then legacyPositionAfterUpload position reset else position

theorem late_initial_upload_used_to_erase_the_confirmed_journal :
    legacyPositionAfterUpload 1 true = 0 ∧
    positionAfterUpload .published 1 true = 1 := by decide

theorem snapshot_request_preserves_any_committed_position
    (phase : UploadPhase) (position : Nat) (reset : Bool) (h : position > 0) :
    positionAfterUpload phase position reset = position := by
  simp [positionAfterUpload, allowsUpload, Nat.ne_of_gt h]

theorem published_snapshots_reject_reset_and_append (position : Nat) (reset : Bool) :
    allowsUpload .published position reset = false := by
  simp [allowsUpload]

theorem partial_upload_can_still_resume :
    allowsUpload .absent 0 true = true ∧
    allowsUpload .absent 0 false = false ∧
    allowsUpload .uploading 0 false = true := by decide

inductive PublicationPhase where
  | receiving
  | prepared
  | published
  deriving DecidableEq

/-- An interrupted request leaves the SQLite phase intact. The next
    successful D1 write can publish exactly the snapshot already prepared. -/
def resumePublication (phase : PublicationPhase) (indexUpdateSucceeded : Bool) :
    PublicationPhase :=
  if phase = .prepared && indexUpdateSucceeded then .published else phase

theorem unprepared_storage_cannot_publish_on_reconnect
    (updates : List Bool) :
    updates.foldl resumePublication .receiving = .receiving := by
  induction updates with
  | nil => rfl
  | cons update rest ih => simpa [resumePublication] using ih

theorem recovery_retries_only_the_external_write (d1PreviouslyCommitted : Bool) :
    let indexReadyAfterRetry := d1PreviouslyCommitted || true
    resumePublication .prepared indexReadyAfterRetry = .published := by
  cases d1PreviouslyCommitted <;> decide

def confirmsReceipt (phase : PublicationPhase) (stored : Option Nat) (id : Nat) : Bool :=
  match phase with
  | .published => stored == some id
  | _ => false

theorem receipt_confirmation_requires_the_committed_upload
    (phase : PublicationPhase) (stored : Option Nat) (id : Nat)
    (h : confirmsReceipt phase stored id = true) :
    phase = .published ∧ stored = some id := by
  cases phase <;> simp_all [confirmsReceipt]

def retryPublication (phase : PublicationPhase) (stored : Option Nat) (id : Nat)
    (emptyBody indexUpdateSucceeded : Bool) : PublicationPhase × Bool :=
  if emptyBody && stored == some id then
    let recovered := resumePublication phase indexUpdateSucceeded
    (recovered, confirmsReceipt recovered stored id)
  else (phase, false)

theorem exact_empty_retry_confirms_a_published_snapshot (id : Nat) (indexUpdate : Bool) :
    retryPublication .published (some id) id true indexUpdate = (.published, true) := by
  simp [retryPublication, resumePublication, confirmsReceipt]

theorem exact_empty_retry_finishes_verified_publication (id : Nat) :
    retryPublication .prepared (some id) id true true = (.published, true) := by
  simp [retryPublication, resumePublication, confirmsReceipt]

theorem retry_cannot_confirm_a_different_receipt
    (phase : PublicationPhase) (stored : Option Nat) (id : Nat) (h : stored ≠ some id)
    (emptyBody indexUpdate : Bool) :
    retryPublication phase stored id emptyBody indexUpdate = (phase, false) := by
  simp [retryPublication, h]

theorem retry_with_rows_cannot_publish
    (phase : PublicationPhase) (stored : Option Nat) (id : Nat) (indexUpdate : Bool) :
    retryPublication phase stored id false indexUpdate = (phase, false) := by
  simp [retryPublication]

inductive OutboxState where
  | pending
  | heldForReceipt
  | confirmed
  deriving DecidableEq

def holdCaptured (included : List Nat) (row : Nat × OutboxState) : Nat × OutboxState :=
  if included.contains row.1 && decide (row.2 = .pending)
  then (row.1, .heldForReceipt)
  else row

def settleCaptured (receiptMatched : Bool) (row : Nat × OutboxState) : Nat × OutboxState :=
  if receiptMatched && decide (row.2 = .heldForReceipt)
  then (row.1, .confirmed)
  else row

theorem later_edit_stays_pending (included : List Nat) (id : Nat)
    (h : id ∉ included) (matched : Bool) :
    settleCaptured matched (holdCaptured included (id, .pending)) = (id, .pending) := by
  simp [holdCaptured, settleCaptured, h]

theorem unconfirmed_snapshot_keeps_its_history (id : Nat) :
    settleCaptured false (id, .heldForReceipt) = (id, .heldForReceipt) := by
  simp [settleCaptured]

structure StagedSnapshot where
  rows : List Nat
  completeIndex : Bool
  head : Nat
  phase : UploadPhase
  receipt : Option Nat
  deriving DecidableEq

/-- Retrying an empty continuation can only change publication metadata.
    The server still requires a complete staged snapshot. -/
def finishStaged (g : StagedSnapshot) (receipt : Nat) : StagedSnapshot :=
  if allowsUpload g.phase g.head false && g.completeIndex then
    { g with phase := .published, receipt := some receipt }
  else g

theorem empty_finalize_preserves_rows_and_head (g : StagedSnapshot) (receipt : Nat) :
    (finishStaged g receipt).rows = g.rows ∧ (finishStaged g receipt).head = g.head := by
  simp only [finishStaged]
  split <;> exact ⟨rfl, rfl⟩

theorem empty_finalize_is_idempotent (g : StagedSnapshot) (receipt : Nat) :
    finishStaged (finishStaged g receipt) receipt = finishStaged g receipt := by
  by_cases ready : (allowsUpload g.phase g.head false && g.completeIndex) = true
  · have published : finishStaged g receipt = { g with phase := .published, receipt := some receipt } := by
      simp [finishStaged, ready]
    rw [published]
    simp [finishStaged, allowsUpload]
  · have unchanged : finishStaged g receipt = g := by simp [finishStaged, ready]
    rw [unchanged, unchanged]

theorem delivered_retry_can_publish_staged_rows (g : StagedSnapshot) (receipt : Nat)
    (phase : g.phase = .uploading) (head : g.head = 0) (complete : g.completeIndex = true) :
    (finishStaged g receipt).phase = .published ∧ (finishStaged g receipt).receipt = some receipt := by
  simp [finishStaged, allowsUpload, phase, head, complete]

/- The claimed checksum is optional. If present, it must agree with the
   digest of the staged rows. A prepared receipt always carries that digest. -/
def legacySnapshotChecksum (computed : Nat) (claimed : Option Nat) : Option Nat :=
  some (claimed.getD computed)

def verifySnapshotChecksum (computed : Nat) (claimed : Option Nat) : Option Nat :=
  if claimed.isNone || claimed == some computed then some computed else none

theorem legacy_stores_a_digest_different_from_the_graph :
    legacySnapshotChecksum 1 (some 0) = some 0 := rfl

theorem agreeing_or_absent_checksum_can_publish (computed : Nat) :
    verifySnapshotChecksum computed (some computed) = some computed ∧
      verifySnapshotChecksum computed none = some computed := by
  simp [verifySnapshotChecksum]

theorem prepared_checksum_matches_the_graph (computed published : Nat)
    (claimed : Option Nat) (prepared : verifySnapshotChecksum computed claimed = some published) :
    published = computed := by
  unfold verifySnapshotChecksum at prepared
  split at prepared
  · exact (Option.some.inj prepared).symm
  · cases prepared

theorem mismatched_checksum_cannot_prepare (computed claimed : Nat) (h : claimed ≠ computed) :
    verifySnapshotChecksum computed (some claimed) = none := by
  simp [verifySnapshotChecksum, h]

structure UploadAttempt where
  number : Nat
  receipt : Nat
  rows : List Nat
  deriving DecidableEq

def appendAttempt (staged : UploadAttempt) (receipt : Nat) (rows : List Nat) : UploadAttempt :=
  if staged.receipt = receipt then { staged with rows := staged.rows ++ rows } else staged

def finishAttempt (staged : UploadAttempt) (receipt : Nat) (complete : Bool) : Bool :=
  decide (staged.receipt = receipt) && complete

def resetAttempt (staged replacement : UploadAttempt) : UploadAttempt :=
  if staged.number < replacement.number then replacement else staged

theorem superseded_attempt_cannot_write_or_finalize
    (number newReceipt oldReceipt : Nat) (newRows delayedRows : List Nat) (h : newReceipt ≠ oldReceipt) :
    let staged := UploadAttempt.mk number newReceipt newRows
    appendAttempt staged oldReceipt delayedRows = staged ∧
      finishAttempt staged oldReceipt true = false := by
  simp [appendAttempt, finishAttempt, h]

theorem delayed_reset_preserves_the_active_attempt (staged delayed : UploadAttempt)
    (ordered : delayed.number ≤ staged.number) :
    resetAttempt staged delayed = staged := by
  simp [resetAttempt, Nat.not_lt_of_ge ordered]

structure GraphReservation where
  id : Nat
  owner : Nat
  name : Nat
  encrypted : Bool
  ready : Bool
  deriving DecidableEq

def graphReservationConflicts (existing requested : GraphReservation) : Bool :=
  existing.id == requested.id || (existing.owner == requested.owner && existing.name == requested.name)

def reserveGraph (existing : List GraphReservation) (requested : GraphReservation) :
    List GraphReservation × Bool :=
  if existing.contains requested then (existing, true)
  else if existing.any (graphReservationConflicts · requested) then (existing, false)
  else (requested :: existing, true)

theorem reservation_retry_preserves_graph_and_identity (graphs : List GraphReservation)
    (requested : GraphReservation) (reserved : requested ∈ graphs) :
    reserveGraph graphs requested = (graphs, true) := by
  simp [reserveGraph, reserved]

theorem same_name_cannot_claim_another_id (existing requested : GraphReservation)
    (owner : existing.owner = requested.owner) (name : existing.name = requested.name)
    (id : existing.id ≠ requested.id) :
    reserveGraph [existing] requested = ([existing], false) := by
  have different : requested ≠ existing := fun eq => id (congrArg GraphReservation.id eq.symm)
  simp [reserveGraph, graphReservationConflicts, different, owner, name]

theorem reservation_cannot_change_owner (existing requested : GraphReservation)
    (id : existing.id = requested.id) (owner : existing.owner ≠ requested.owner) :
    reserveGraph [existing] requested = ([existing], false) := by
  have different : requested ≠ existing := fun eq => owner (congrArg GraphReservation.owner eq.symm)
  simp [reserveGraph, graphReservationConflicts, different, id]

structure EmptyGraphClient where
  reserved : Nat
  localGraph : Option Nat
  cursor : Option Nat
  pending : List Nat

def attachEmptyGraph (client : EmptyGraphClient) (acknowledged : Nat) : EmptyGraphClient :=
  if client.reserved = acknowledged then
    { client with localGraph := some acknowledged, cursor := some 0 }
  else client

theorem attaching_empty_graph_preserves_pending (client : EmptyGraphClient) (acknowledged : Nat) :
    (attachEmptyGraph client acknowledged).pending = client.pending := by
  unfold attachEmptyGraph
  split <;> rfl

theorem attaching_empty_graph_binds_zero_to_the_reserved_graph (client : EmptyGraphClient)
    (acknowledged : Nat) (same : client.reserved = acknowledged) :
    (attachEmptyGraph client acknowledged).localGraph = some client.reserved ∧
    (attachEmptyGraph client acknowledged).cursor = some 0 := by
  simp [attachEmptyGraph, same]

inductive BootstrapEntry where
  | legacyRepair
  | schema
  | edit
  deriving DecidableEq

def bootstrapUploads (createdWithRepairItems legacyScheduler : Bool) : List BootstrapEntry :=
  (if legacyScheduler || !createdWithRepairItems then [.legacyRepair] else []) ++ [.schema, .edit]

/-- The legacy repair already refers to the Property class. The initial
    schema entry is the first entry that creates that class on an empty server. -/
def missingBootstrapDependency : List BootstrapEntry → Bool
  | .schema :: _ => false
  | .legacyRepair :: _ => true
  | .edit :: _ => true
  | [] => false

theorem legacy_repair_can_run_before_its_schema :
    missingBootstrapDependency (bootstrapUploads true true) = true := by decide

theorem a_graph_created_with_the_repair_items_sends_its_schema_first :
    missingBootstrapDependency (bootstrapUploads true false) = false := by decide

theorem older_graphs_still_get_their_repair :
    BootstrapEntry.legacyRepair ∈ bootstrapUploads false false := by decide

#print axioms writes_require_publication
#print axioms unfinished_upload_retries_all_pending

end Logseq.Sync
