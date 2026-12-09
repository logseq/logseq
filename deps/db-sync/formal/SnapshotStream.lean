import Std

/- A snapshot pins the ordered addresses of its immutable graph nodes. Each
   read selects a prefix using the UTF-8 payload sizes of its SQLite rows.
   The first node may be larger than the budget and must travel alone.
   This model covers source bytes and row coverage before Transit encoding. -/
set_option autoImplicit false

namespace Logseq.SnapshotStream

def fitting (budget : Nat) : List Nat → Nat
  | [] => 0
  | size :: rest => if size ≤ budget then Nat.succ (fitting (budget - size) rest) else 0

def pageLength (budget : Nat) : List Nat → Nat
  | [] => 0
  | size :: rest => Nat.succ (if size ≤ budget then fitting (budget - size) rest else 0)

def page (budget : Nat) (sizes : List Nat) : List Nat := sizes.take (pageLength budget sizes)
def remaining (budget : Nat) (sizes : List Nat) : List Nat := sizes.drop (pageLength budget sizes)

theorem page_and_remainder_preserve_order (budget : Nat) (sizes : List Nat) :
    page budget sizes ++ remaining budget sizes = sizes := by
  exact List.take_append_drop _ _

theorem source_bytes_fit (budget : Nat) (sizes : List Nat) :
    (sizes.take (fitting budget sizes)).sum ≤ budget := by
  induction sizes generalizing budget with
  | nil => simp [fitting]
  | cons size rest ih =>
    by_cases fits : size ≤ budget
    · have bound := ih (budget - size)
      simp [fitting, fits]
      omega
    · simp [fitting, fits]

theorem page_fits_or_carries_one_oversized_row (budget : Nat) (sizes : List Nat) :
    (page budget sizes).sum ≤ budget ∨ (page budget sizes).length = 1 := by
  cases sizes with
  | nil => simp [page, pageLength]
  | cons size rest =>
    by_cases fits : size ≤ budget
    · have bound := source_bytes_fit (budget - size) rest
      left
      simp [page, pageLength, fits]
      omega
    · right
      simp [page, pageLength, fits]

theorem each_nonempty_read_reduces_remaining_rows (budget size : Nat) (rest : List Nat) :
    (remaining budget (size :: rest)).length < (size :: rest).length := by
  simp [remaining, pageLength]
  omega

def snapshotCursor (previous advertised expected received : Nat) (atFrameEnd : Bool) : Nat :=
  if atFrameEnd && expected == received then advertised else previous

theorem short_stream_at_frame_boundary_cannot_advance_cursor
    (previous advertised expected received : Nat) (short : received < expected) :
    snapshotCursor previous advertised expected received true = previous := by
  have different : expected ≠ received := by omega
  simp [snapshotCursor, different]

theorem exact_stream_can_publish_snapshot (previous advertised count : Nat) :
    snapshotCursor previous advertised count count true = advertised := by
  simp [snapshotCursor]

structure LocalGraph where
  graph : Nat
  outbox : Nat
  cursor : Nat
  checksum : Nat
deriving DecidableEq

structure Download where
  localGraph : LocalGraph
  stagedRows : Nat
deriving DecidableEq

def receive (download : Download) (rows : Nat) : Download :=
  { download with stagedRows := download.stagedRows + rows }

def discard (download : Download) : Download :=
  { download with stagedRows := 0 }

def publish (download : Download) (expected : Nat) (replacement : LocalGraph) : Download :=
  if download.stagedRows = expected then ⟨replacement, 0⟩ else discard download

theorem interrupted_transfer_preserves_local_state (initial : LocalGraph) (batches : List Nat) :
    discard (batches.foldl receive ⟨initial, 0⟩) = ⟨initial, 0⟩ := by
  have local_unchanged (state : Download) (batches : List Nat) :
      (batches.foldl receive state).localGraph = state.localGraph := by
    induction batches generalizing state with
    | nil => rfl
    | cons rows rest ih => exact ih (receive state rows)
  simp [discard, local_unchanged]

theorem short_transfer_does_not_replace_local_graph (initial replacement : LocalGraph)
    (received expected : Nat) (short : received < expected) :
    publish ⟨initial, received⟩ expected replacement = ⟨initial, 0⟩ := by
  have different : received ≠ expected := by omega
  simp [publish, discard, different]

/- After the final frame, the client still has to decode, decrypt and build
   the replacement. These steps can fail independently of the stream. -/
structure Materialization where
  committed : Option LocalGraph
  builtDatoms : Nat
deriving DecidableEq

inductive BuildEvent where
  | start
  | batch (datoms : Nat)
  | abort

def buildStep (eraseOnStart : Bool) (state : Materialization) : BuildEvent → Materialization
  | .start => ⟨if eraseOnStart then none else state.committed, 0⟩
  | .batch datoms => { state with builtDatoms := state.builtDatoms + datoms }
  | .abort => { state with builtDatoms := 0 }

theorem full_stream_then_in_place_build_failure_loses_graph (initial : LocalGraph) :
    ([.start, .batch 1, .abort].foldl (buildStep true) ⟨some initial, 0⟩).committed = none := by
  rfl

theorem detached_build_preserves_committed_graph (initial : Materialization) (events : List BuildEvent) :
    (events.foldl (buildStep false) initial).committed = initial.committed := by
  induction events generalizing initial with
  | nil => rfl
  | cons event rest ih =>
    have tail := ih (buildStep false initial event)
    cases event <;> simpa [List.foldl, buildStep] using tail

def importReady (graphSaved cursorSaved : Bool) : Bool := graphSaved && cursorSaved

theorem readiness_requires_both_durable_writes (graphSaved cursorSaved : Bool)
    (ready : importReady graphSaved cursorSaved = true) :
    graphSaved = true ∧ cursorSaved = true := by
  simpa [importReady, Bool.and_eq_true] using ready

end Logseq.SnapshotStream
