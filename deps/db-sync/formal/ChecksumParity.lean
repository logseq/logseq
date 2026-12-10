import Std

/- Run with Lean 4.19.0: lean ChecksumParity.lean

   A digest is the two 32-bit sums used by db-sync. Each transaction
   partitions canonical tuple contributions into retained, removed, and
   added sums, with multiplicity. Runtime tests check the projection
   and digest encoding against the server. Equality assumes the same
   snapshot and a complete, faithfully replayed journal prefix.
-/
set_option autoImplicit false

namespace Logseq.ChecksumParity

abbrev Digest := BitVec 32 × BitVec 32

def plus (left right : Digest) : Digest :=
  (left.1 + right.1, left.2 + right.2)

def minus (left right : Digest) : Digest :=
  (left.1 - right.1, left.2 - right.2)

theorem contribution_order_independent (x y : Digest) : plus x y = plus y x := by
  simp [plus, BitVec.add_comm]

theorem fold_entity_buckets_preserves_checksum (seed : Digest) (buckets : List (List Digest)) :
    buckets.foldl (fun acc bucket => bucket.foldl plus acc) seed =
      buckets.flatten.foldl plus seed := by
  induction buckets generalizing seed with
  | nil => rfl
  | cons bucket rest ih =>
    simp [List.foldl_append, ih]

structure Delta where
  retained : Digest
  removed : Digest
  added : Digest

def before (delta : Delta) : Digest := plus delta.retained delta.removed
def after (delta : Delta) : Digest := plus delta.retained delta.added

def roll (checksum : Digest) (delta : Delta) : Digest :=
  plus (minus checksum delta.removed) delta.added

theorem rolling_matches_recompute (delta : Delta) :
    roll (before delta) delta = after delta := by
  simp [roll, before, after, plus, minus, BitVec.add_sub_cancel]

theorem noop_preserves_checksum (checksum : Digest) :
    roll checksum ⟨checksum, (0, 0), (0, 0)⟩ = checksum := by
  simp [roll, plus, minus]

def continuous (initial : Digest) : List Delta → Prop
  | [] => True
  | delta :: tail => initial = before delta ∧ continuous (after delta) tail

def recomputeFinal (initial : Digest) : List Delta → Digest
  | [] => initial
  | delta :: tail => recomputeFinal (after delta) tail

theorem confirmed_prefix_checksum (initial : Digest) (history : List Delta)
    (valid : continuous initial history) :
    history.foldl roll initial = recomputeFinal initial history := by
  induction history generalizing initial with
  | nil => rfl
  | cons delta tail ih =>
    obtain ⟨rfl, continued⟩ := valid
    simp only [List.foldl_cons, recomputeFinal, rolling_matches_recompute]
    exact ih (after delta) continued

/- Each server chunk produces one journal delta. SQLite commits the chunk
   writes, journal positions and checksum together for the whole entry. -/
structure StoredPrefix where
  cursor : Nat
  graphDigest : Digest
  checksum : Digest

def storeEntry (initial : StoredPrefix) (chunks : List Delta) (committed : Bool) :
    StoredPrefix :=
  if committed then
    ⟨initial.cursor + chunks.length,
      recomputeFinal initial.graphDigest chunks,
      chunks.foldl roll initial.checksum⟩
  else initial

theorem rolling_checksum_covers_each_committed_entry (initial : StoredPrefix)
    (chunks : List Delta) (committed : Bool)
    (anchored : initial.checksum = initial.graphDigest)
    (valid : continuous initial.graphDigest chunks) :
    (storeEntry initial chunks committed).checksum =
      (storeEntry initial chunks committed).graphDigest := by
  cases committed
  · exact anchored
  · simp [storeEntry, anchored, confirmed_prefix_checksum _ _ valid]

theorem entry_rollback_restores_the_previous_prefix (initial : StoredPrefix)
    (chunks : List Delta) : storeEntry initial chunks false = initial := rfl

theorem different_snapshot_can_share_transaction_number :
    recomputeFinal (0, 0) [] ≠ recomputeFinal (1, 0) [] := by decide

/- A server can acknowledge an empty transaction before there is a stored
   checksum. The receipt advances the journal but leaves the graph unchanged. -/
structure ReceiptPrefix where
  cursor : Nat
  graphDigest : Digest
  checksum : Option Digest

def confirmNoop (anchorChecksum : Bool) (state : ReceiptPrefix) : ReceiptPrefix :=
  { state with
    cursor := state.cursor + 1
    checksum := if anchorChecksum then
      state.checksum.or (some state.graphDigest)
    else state.checksum }

theorem legacy_first_noop_is_unanchored :
    let receipt := confirmNoop false ⟨0, (0, 0), none⟩
    receipt.cursor = 1 ∧ receipt.checksum = none := by decide

theorem noop_receipt_anchors_exact_graph (state : ReceiptPrefix)
    (consistent : state.checksum = none ∨ state.checksum = some state.graphDigest) :
    (confirmNoop true state).checksum = some state.graphDigest := by
  rcases consistent with missing | anchored
  · simp [confirmNoop, missing]
  · simp [confirmNoop, anchored]

theorem noop_receipt_preserves_the_graph (state : ReceiptPrefix) :
    (confirmNoop true state).graphDigest = state.graphDigest := rfl

theorem absent_digest_and_equal_cursor_do_not_identify_the_snapshot :
    ∃ emptyGraph publishedGraph : ReceiptPrefix,
      emptyGraph.cursor = publishedGraph.cursor ∧
      emptyGraph.checksum = publishedGraph.checksum ∧
      emptyGraph.graphDigest ≠ publishedGraph.graphDigest := by
  exact ⟨⟨0, (0, 0), none⟩, ⟨0, (1, 0), none⟩, rfl, rfl, by decide⟩

/- A cold stream of a complete published snapshot may be the first read
   of a legacy graph whose stored digest is missing. It can anchor the
   pinned image without advancing the journal. -/
def anchorPinnedSnapshot (state : ReceiptPrefix) : ReceiptPrefix :=
  { state with checksum := state.checksum.or (some state.graphDigest) }

theorem cold_snapshot_stream_anchors_its_existing_position (state : ReceiptPrefix)
    (consistent : state.checksum = none ∨ state.checksum = some state.graphDigest) :
    (anchorPinnedSnapshot state).cursor = state.cursor ∧
    (anchorPinnedSnapshot state).checksum = some state.graphDigest := by
  rcases consistent with missing | anchored
  · simp [anchorPinnedSnapshot, missing]
  · simp [anchorPinnedSnapshot, anchored]

/- E2EE digests exclude title and name tuples. The online client knows
   the graph's mode from binding. An empty server must learn the same mode
   from the graph index before applying the first journal batch. -/
def contentDigest (encrypted : Bool) (structureDigest textDigest : Digest) : Digest :=
  if encrypted then structureDigest else plus structureDigest textDigest

theorem encrypted_first_batch_previously_disagreed :
    contentDigest true (0, 0) (0, 0) ≠ contentDigest false (0, 0) (1, 0) := by decide

theorem encrypted_first_batch_has_one_checksum (structureDigest clearText cipherText : Digest) :
    contentDigest true structureDigest clearText =
      contentDigest true structureDigest cipherText := rfl

/- A historical repair scans one graph generation at one journal position.
   A replacement graph may reuse the same position. -/
abbrev RepairBasis := Nat × Nat

def finishModeRepair (captured current : RepairBasis) (scanned : Digest) : Option Digest :=
  if captured = current then some scanned else none

theorem mode_repair_cannot_install_a_stale_scan (captured current : RepairBasis)
    (scanned : Digest) (changed : captured ≠ current) :
    finishModeRepair captured current scanned = none := by
  simp [finishModeRepair, changed]

theorem mode_repair_can_only_install_its_captured_digest (captured current : RepairBasis)
    (scanned installed : Digest)
    (committed : finishModeRepair captured current scanned = some installed) :
    captured = current ∧ scanned = installed := by
  unfold finishModeRepair at committed
  split at committed
  · exact ⟨by assumption, Option.some.inj committed⟩
  · cases committed

/- The metadata request can precede a new write. The stream binds its
   pinned image's digest to its own journal position. -/
structure LocalSnapshot where
  head : Nat
  graphDigest : Digest
  outbox : List Nat

def acceptSnapshot (checkStream : Bool) (before : LocalSnapshot)
    (streamHead : Nat) (advertised rebuilt : Digest) : LocalSnapshot :=
  if !checkStream || advertised == rebuilt then
    ⟨streamHead, rebuilt, []⟩
  else before

theorem legacy_snapshot_can_claim_an_unverified_head :
    let installed := acceptSnapshot false ⟨0, (0, 0), [1]⟩ 2 (1, 0) (0, 0)
    installed.head = 2 ∧ installed.graphDigest ≠ (1, 0) := by decide

theorem mismatched_snapshot_keeps_the_graph_cursor_and_outbox
    (before : LocalSnapshot) (streamHead : Nat) (advertised rebuilt : Digest) (h : advertised ≠ rebuilt) :
    acceptSnapshot true before streamHead advertised rebuilt = before := by
  simp [acceptSnapshot, h]

theorem verified_snapshot_uses_its_bound_head
    (before : LocalSnapshot) (streamHead : Nat) (checksum : Digest) :
    let installed := acceptSnapshot true before streamHead checksum checksum
    installed.head = streamHead ∧ installed.graphDigest = checksum := by
  simp [acceptSnapshot]

def publishDigest (current : Nat) (cached : Option Digest) (observed : Nat)
    (incoming : Option Digest) : Option Digest :=
  match incoming with
  | some digest => some digest
  | none => if current = observed then cached else none

theorem notification_without_digest_clears_previous_revision
    (current observed : Nat) (cached : Option Digest) (changed : current ≠ observed) :
    publishDigest current cached observed none = none := by
  simp [publishDigest, changed]

/- The legacy recycle purge kept the removed contributions in the cached
   digest even when it labelled that digest with the current local commit. -/
def reopenDigest (legacy : Bool) (graph cached : Nat × Digest) : Nat × Digest :=
  if legacy || graph.1 != cached.1 then graph else cached

theorem legacy_digest_can_cover_current_commit_but_disagree :
    let graph : Nat × Digest := (3, (0, 0))
    let legacyCached : Nat × Digest := (3, (1, 0))
    legacyCached.1 = graph.1 ∧ legacyCached.2 ≠ graph.2 := by decide

theorem repair_uses_actual_graph_even_with_current_commit (graph cached : Nat × Digest) :
    reopenDigest true graph cached = graph := rfl

theorem trusted_digest_tracks_graph_on_reopen (legacy : Bool) (graph cached : Nat × Digest)
    (anchored : legacy = false → graph.1 = cached.1 → graph = cached) :
    reopenDigest legacy graph cached = graph := by
  cases legacy with
  | true => rfl
  | false =>
    by_cases current : graph.1 = cached.1
    · simpa [reopenDigest, current] using (anchored rfl current).symm
    · simp [reopenDigest, current]

structure ChecksumBasis where
  generation : Nat
  head : Nat
  deriving DecidableEq

def installVerifiedDigest (current scanned : ChecksumBasis) (previous : Option Digest)
    (computed : Digest) : Option Digest :=
  if current = scanned then some computed else previous

theorem a_scan_of_the_current_basis_replaces_a_legacy_digest (basis : ChecksumBasis)
    (previous : Option Digest) (computed : Digest) :
    installVerifiedDigest basis basis previous computed = some computed := by
  simp [installVerifiedDigest]

theorem a_scan_of_another_basis_preserves_the_current_digest (current scanned : ChecksumBasis)
    (previous : Option Digest) (computed : Digest) (stale : current ≠ scanned) :
    installVerifiedDigest current scanned previous computed = previous := by
  simp [installVerifiedDigest, stale]

/- A reference's numeric entity ID is scoped to one replica. The journal
   must carry the target's identity, even for refs defined only in schema. -/
def replayReference (usesSchema : Bool) (sourceEid target : Nat)
    (uuidAt : Nat → Option Nat) (eidOf : Nat → Nat) : Option Nat :=
  uuidAt (if usesSchema then eidOf target else sourceEid)

theorem legacy_reference_can_lose_the_target_at_the_same_cursor :
    let uuidAt := fun eid => if eid = 3 then some 11 else none
    replayReference false 2 11 uuidAt (fun _ => 3) = none ∧
      replayReference true 2 11 uuidAt (fun _ => 3) = some 11 := by decide

theorem portable_reference_preserves_the_checksum_input
    (sourceEid target : Nat) (uuidAt : Nat → Option Nat) (eidOf : Nat → Nat)
    (resolves : uuidAt (eidOf target) = some target) :
    replayReference true sourceEid target uuidAt eidOf = some target := by
  simpa [replayReference] using resolves

#print axioms confirmed_prefix_checksum
#print axioms noop_preserves_checksum

end Logseq.ChecksumParity
