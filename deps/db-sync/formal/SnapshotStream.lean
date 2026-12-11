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

def publish (download : Download) (expected : Nat) (hasRoot : Bool) (replacement : LocalGraph) : Download :=
  if download.stagedRows = expected ∧ hasRoot = true then ⟨replacement, 0⟩ else discard download

theorem interrupted_transfer_preserves_local_state (initial : LocalGraph) (batches : List Nat) :
    discard (batches.foldl receive ⟨initial, 0⟩) = ⟨initial, 0⟩ := by
  have local_unchanged (state : Download) (batches : List Nat) :
      (batches.foldl receive state).localGraph = state.localGraph := by
    induction batches generalizing state with
    | nil => rfl
    | cons rows rest ih => exact ih (receive state rows)
  simp [discard, local_unchanged]

theorem short_transfer_does_not_replace_local_graph (initial replacement : LocalGraph)
    (received expected : Nat) (hasRoot : Bool) (short : received < expected) :
    publish ⟨initial, received⟩ expected hasRoot replacement = ⟨initial, 0⟩ := by
  have different : received ≠ expected := by omega
  simp [publish, discard, different]

theorem exact_row_count_cannot_replace_graph_without_root (initial replacement : LocalGraph) (rows : Nat) :
    publish ⟨initial, rows⟩ rows false replacement = ⟨initial, 0⟩ := by
  simp [publish, discard]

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

/- The graph transaction commits its new rows and a recovery marker together.
   The client-ops transaction installs the marker's generation and cursor.
   Reopening completes the marker before making the graph available. -/
structure Publication where
  graphGeneration : Nat
  graphCursor : Nat
  graphChecksum : Nat
  clientGeneration : Nat
  clientCursor : Nat
  outbox : Nat
  pending : Bool
deriving DecidableEq

inductive InstallEvent where
  | rollback
  | commitGraph (generation cursor checksum : Nat)
  | resetClientOps
  | clearMarker

def installStep (s : Publication) : InstallEvent → Publication
  | .rollback => s
  | .commitGraph generation cursor checksum =>
      if generation = s.clientGeneration then s
      else
        { s with
          graphGeneration := generation
          graphCursor := cursor
          graphChecksum := checksum
          pending := true }
  | .resetClientOps =>
      if s.clientGeneration = s.graphGeneration then s
      else { s with clientGeneration := s.graphGeneration, clientCursor := s.graphCursor, outbox := 0 }
  | .clearMarker =>
      if s.clientGeneration = s.graphGeneration then { s with pending := false } else s

def safeInstallation (s : Publication) : Prop :=
  (s.clientGeneration = s.graphGeneration → s.clientCursor = s.graphCursor) ∧
  (s.pending = false → s.clientGeneration = s.graphGeneration)

theorem install_step_preserves_safety (s : Publication) (event : InstallEvent)
    (safe : safeInstallation s) : safeInstallation (installStep s event) := by
  cases event with
  | rollback => exact safe
  | commitGraph generation cursor checksum =>
    by_cases same : generation = s.clientGeneration
    · simpa [installStep, same] using safe
    · simp [installStep, same, safeInstallation, Ne.symm same]
  | resetClientOps =>
    by_cases same : s.clientGeneration = s.graphGeneration
    · simpa [installStep, same] using safe
    · simp [installStep, same, safeInstallation]
  | clearMarker =>
    by_cases same : s.clientGeneration = s.graphGeneration
    · simp [installStep, same, safeInstallation, safe.1 same]
    · simpa [installStep, same] using safe

theorem open_after_any_install_trace_has_matching_cursor (generation cursor checksum outbox : Nat)
    (events : List InstallEvent)
    (ready : (events.foldl installStep
      ⟨generation, cursor, checksum, generation, cursor, outbox, false⟩).pending = false) :
    let result := events.foldl installStep
      ⟨generation, cursor, checksum, generation, cursor, outbox, false⟩
    result.clientCursor = result.graphCursor := by
  have traceSafe (initial : Publication) (steps : List InstallEvent) (safe : safeInstallation initial) :
      safeInstallation (steps.foldl installStep initial) := by
    induction steps generalizing initial with
    | nil => exact safe
    | cons event rest ih => exact ih (installStep initial event) (install_step_preserves_safety _ _ safe)
  have invariant := traceSafe ⟨generation, cursor, checksum, generation, cursor, outbox, false⟩
    events (by simp [safeInstallation])
  exact invariant.1 (invariant.2 ready)

theorem repeated_recovery_keeps_current_outbox (s : Publication)
    (same : s.clientGeneration = s.graphGeneration) : installStep s .resetClientOps = s := by
  simp [installStep, same]

def importReady (graphSaved cursorSaved : Bool) : Bool := graphSaved && cursorSaved

theorem readiness_requires_both_durable_writes (graphSaved cursorSaved : Bool)
    (ready : importReady graphSaved cursorSaved = true) :
    graphSaved = true ∧ cursorSaved = true := by
  simpa [importReady, Bool.and_eq_true] using ready

/- Native inflate treats zero input bytes as EOF. The first gzip input
   must include the header and at least one compressed byte. -/
def gzipInputReady (headerBytes : Nat) (chunks : List (List Nat)) : Prop :=
  headerBytes < chunks.flatten.length

theorem gzip_header_alone_cannot_start_inflate (header : List Nat) :
    ¬ gzipInputReady header.length [header] := by
  simp [gzipInputReady]

theorem gzip_start_is_independent_of_header_fragmentation (left right : List Nat) (byte : Nat) :
    gzipInputReady (left ++ right).length [left, right, [byte]] := by
  simp [gzipInputReady, List.length_append, Nat.add_assoc]

/- The write transaction checks the opened target after the preflight
   check and any intervening local create. An occupied target aborts. -/
def freshInstall {Image : Type} (opened : Option Image) (snapshot : Image) : Option Image :=
  if opened.isNone then some snapshot else none

theorem fresh_install_rejects_an_intervening_create {Image : Type} (existing snapshot : Image) :
    freshInstall (some existing) snapshot = none := rfl

theorem fresh_install_publishes_into_an_empty_target {Image : Type} (snapshot : Image) :
    freshInstall none snapshot = some snapshot := rfl

/- The metadata request locates the stream. Only the response with the
   pinned rows can supply the replacement cursor. -/
def bindStreamHead (candidate : LocalGraph) (head : Option Nat) : Option LocalGraph :=
  head.map (fun cursor => { candidate with cursor })

theorem missing_stream_head_cannot_publish (candidate : LocalGraph) :
    bindStreamHead candidate none = none := rfl

theorem installed_cursor_is_the_stream_head (candidate installed : LocalGraph) (head : Nat)
    (published : bindStreamHead candidate (some head) = some installed) : installed.cursor = head := by
  cases published
  rfl

end Logseq.SnapshotStream
