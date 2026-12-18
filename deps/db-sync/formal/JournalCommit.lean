/- Run with Lean 4.19.0: lean JournalCommit.lean

   The graph SQLite transaction and the outbox SQLite transaction can
   commit independently. A process crash preserves committed writes.
   After a power loss each WAL can retain a different committed prefix.
   Positions denote prefixes of one validated journal generation.
-/
set_option autoImplicit false

namespace Logseq.JournalCommit

inductive Edit where
  | setTitle
  | deleteBlock
  deriving DecidableEq

def applyEdit (hasBlock : Bool) : Edit → Option Bool
  | .setTitle => if hasBlock then some true else none
  | .deleteBlock => some false

def replay (hasBlock : Bool) : List Edit → Option Bool
  | [] => some hasBlock
  | edit :: rest => (applyEdit hasBlock edit).bind (fun next => replay next rest)

def journal : List Edit := [.setTitle, .deleteBlock]

theorem old_cursor_replays_update_after_durable_delete :
    replay true journal = some false ∧ replay false (journal.drop 0) = none := by decide

structure Durable where
  graphPrefix : Nat
  appliedPrefix : Nat
  processedPrefix : Nat
  deriving DecidableEq

inductive Event where
  | commitGraph (remote : Nat)
  | finishOutbox (remote : Nat)
  | crash
  deriving DecidableEq

def initial : Durable := ⟨0, 0, 0⟩

def Safe (s : Durable) : Prop :=
  s.graphPrefix = s.appliedPrefix ∧ s.processedPrefix ≤ s.appliedPrefix

def step (s : Durable) : Event → Durable
  | .commitGraph remote =>
    if s.appliedPrefix ≤ remote then { s with graphPrefix := remote, appliedPrefix := remote }
    else s
  | .finishOutbox remote =>
    if s.processedPrefix ≤ remote ∧ remote ≤ s.appliedPrefix then
      { s with processedPrefix := remote }
    else s
  | .crash => s

theorem initial_safe : Safe initial := by simp [Safe, initial]

theorem step_preserves_safe (s : Durable) (e : Event) (h : Safe s) : Safe (step s e) := by
  cases e with
  | commitGraph remote =>
    simp only [step]
    split
    · rename_i grows
      exact ⟨rfl, Nat.le_trans h.2 grows⟩
    · exact h
  | finishOutbox remote =>
    simp only [step]
    split
    · rename_i processed
      exact ⟨h.1, processed.2⟩
    · exact h
  | crash => exact h

theorem trace_safe (s : Durable) (events : List Event) (h : Safe s) :
    Safe (events.foldl step s) := by
  induction events generalizing s with
  | nil => exact h
  | cons event rest ih => exact ih (step s event) (step_preserves_safe s event h)

def pendingGraphRows (s : Durable) (rows : List Edit) : List Edit :=
  rows.drop (s.appliedPrefix - s.processedPrefix)

theorem recovery_never_replays_an_applied_row (s : Durable) (rows : List Edit)
    (h : Safe s) :
    s.processedPrefix + (s.appliedPrefix - s.processedPrefix) = s.graphPrefix ∧
    pendingGraphRows s rows = rows.drop (s.graphPrefix - s.processedPrefix) := by
  constructor
  · rw [Nat.add_sub_of_le h.2, h.1]
  · simp [pendingGraphRows, h.1]

theorem restart_after_graph_commit_can_finish_outbox :
    let reopened := [Event.commitGraph 2, .crash].foldl step initial
    pendingGraphRows reopened journal = [] ∧
    replay false (pendingGraphRows reopened journal) = some false ∧
    (step reopened (.finishOutbox 2)).processedPrefix = 2 := by decide

/- A failed read changes neither durable prefix. A live socket can be
   replaced and the next handshake starts from the processed prefix. -/
def recoveryPull (sameSocket : Bool) (s : Durable) : Option Nat :=
  if sameSocket then some s.processedPrefix else none

theorem live_pull_failure_retries_from_the_processed_prefix (s : Durable) :
    recoveryPull true s = some s.processedPrefix := by rfl

theorem stale_pull_failure_does_not_retry_on_the_replacement (s : Durable) :
    recoveryPull false s = none := by rfl

theorem retry_after_pull_failure_applies_the_uncovered_row :
    let before := Durable.mk 1 1 1
    let after := [Event.commitGraph 2, .finishOutbox 2].foldl step before
    recoveryPull true before = some 1 ∧
    pendingGraphRows before (journal.drop 1) = [.deleteBlock] ∧
    after.graphPrefix = 2 ∧ after.processedPrefix = 2 := by decide

/- The connection watchdog and the request deadline measure different
   events. Unrelated messages refresh only the connection clock. -/
def pullExpired (sentAt : Option Nat) (now timeout : Nat) : Bool :=
  match sentAt with
  | none => false
  | some sent => decide (sent + timeout ≤ now)

def shouldReconnect (sentAt : Option Nat) (lastMessage now idleLimit pullLimit : Nat) : Bool :=
  decide (lastMessage + idleLimit ≤ now) || pullExpired sentAt now pullLimit

theorem unrelated_message_does_not_hide_an_expired_pull (sent lastMessage now idleLimit pullLimit : Nat)
    (expired : sent + pullLimit ≤ now) :
    shouldReconnect (some sent) lastMessage now idleLimit pullLimit = true := by
  simp [shouldReconnect, pullExpired, expired]

def receivePage (clearOnReceipt : Bool) (pending : Option Nat) : Option Nat :=
  if clearOnReceipt then none else pending

theorem receipt_alone_can_disable_recovery :
    shouldReconnect (receivePage true (some 0)) 119 120 600 120 = false := by decide

theorem unapplied_page_keeps_the_original_deadline
    (sent lastMessage now idleLimit pullLimit : Nat) (expired : sent + pullLimit ≤ now) :
    shouldReconnect (receivePage false (some sent)) lastMessage now idleLimit pullLimit = true :=
  unrelated_message_does_not_hide_an_expired_pull sent lastMessage now idleLimit pullLimit expired

theorem an_applied_page_clears_the_pull_deadline (now idleLimit pullLimit : Nat)
    (positive : 0 < idleLimit) :
    shouldReconnect none now now idleLimit pullLimit = false := by
  simp only [shouldReconnect, pullExpired, Bool.or_false, decide_eq_false_iff_not]
  omega

/- An inline echo shares the upload's deadline. The other branch models
   dispatching a pull from the durable prefix for an unusable range. -/
def afterUploadAck (clearOnReceipt inlineEcho : Bool) (sent pullStart : Nat) :
    Option Nat × Option Nat :=
  if inlineEcho then (receivePage clearOnReceipt (some sent), none)
  else (none, some pullStart)

theorem legacy_inline_echo_can_remove_both_deadlines (sent pullStart : Nat) :
    afterUploadAck true true sent pullStart = (none, none) := rfl

theorem inline_echo_or_dispatched_pull_has_a_recovery_deadline
    (inlineEcho : Bool) (sent pullStart : Nat) :
    let active := afterUploadAck false inlineEcho sent pullStart
    active.1 = some sent ∨ active.2 = some pullStart := by
  cases inlineEcho <;> simp [afterUploadAck, receivePage]

/- Native retries and journal timeouts use elapsed time. The real-time clock
   may receive a signed correction while a request is pending. -/
def calendarDeadlineReached (elapsed timeout : Nat) (calendarCorrection : Int) : Bool :=
  decide ((elapsed : Int) + calendarCorrection ≥ (timeout : Int))

theorem calendar_backstep_can_hide_timeout :
    pullExpired (some 0) 120 120 = true ∧
    calendarDeadlineReached 120 120 (-3600000) = false := by decide

theorem calendar_forward_step_can_expire_early :
    pullExpired (some 0) 35 120 = false ∧
    calendarDeadlineReached 35 120 3600000 = true := by decide

theorem elapsed_time_decides_timeout (start now timeout : Nat) :
    pullExpired (some start) now timeout = true ↔ start + timeout ≤ now := by
  simp [pullExpired]

/- An open socket can receive presence before its journal handshake. Only
   the hello establishes the head used to decide whether a client may upload. -/
def mayUpload (confirmedHello : Bool) (localCursor remoteCursor : Nat) : Bool :=
  confirmedHello && decide (localCursor = remoteCursor)

theorem cached_position_does_not_authorize_an_upload (t : Nat) :
    mayUpload false t t = false := by rfl

theorem successful_handshake_allows_upload_at_the_confirmed_head (t : Nat) :
    mayUpload true t t = true := by simp [mayUpload]

theorem expired_hello_is_independent_of_other_traffic
    (sent lastMessage now idleLimit helloLimit : Nat)
    (expired : sent + helloLimit ≤ now) :
    shouldReconnect (some sent) lastMessage now idleLimit helloLimit = true :=
  unrelated_message_does_not_hide_an_expired_pull sent lastMessage now idleLimit helloLimit expired

/- A journal page can finish decryption after the socket that fetched
   it closes. The replacement socket can already have committed a newer page
   for the same graph. Only the active connection may commit a page. -/
def applyFromConnection (connection current : Nat) (before next : Durable) : Durable :=
  if connection = current then next else before

theorem old_connection_cannot_overwrite_a_replacement (old current : Nat)
    (before next : Durable) (h : old ≠ current) :
    applyFromConnection old current before next = before := by
  simp [applyFromConnection, h]

theorem active_connection_can_commit_its_page (generation : Nat) (before next : Durable) :
    applyFromConnection generation generation before next = next := by
  simp [applyFromConnection]

namespace PowerLoss

structure State where
  anchor : Nat
  live : Durable
  deriving DecidableEq

def powerLoss (s : State) (graph outbox : Nat) : Durable :=
  if s.anchor ≤ graph ∧ graph ≤ s.live.appliedPrefix ∧ outbox ≤ s.live.processedPrefix then
    ⟨graph, graph, outbox⟩
  else s.live

def resume (recovered : Durable) : Durable :=
  { recovered with processedPrefix := min recovered.processedPrefix recovered.appliedPrefix }

theorem old_cursor_can_outlive_graph :
    let recovered := powerLoss ⟨0, ⟨2, 2, 2⟩⟩ 1 2
    recovered.graphPrefix = 1 ∧ recovered.processedPrefix = 2 ∧
    replay true (journal.drop recovered.processedPrefix) = some true := by decide

theorem resume_recovers_missing_delete :
    let recovered := resume (powerLoss ⟨0, ⟨2, 2, 2⟩⟩ 1 2)
    recovered.processedPrefix = 1 ∧
    replay true (journal.drop recovered.processedPrefix) = some false := by decide

def SafeState (s : State) : Prop :=
  Safe s.live ∧ s.anchor ≤ s.live.appliedPrefix

def establish (t : Nat) : State := ⟨t, ⟨t, t, t⟩⟩

theorem initial_safe (t : Nat) : SafeState (establish t) :=
  ⟨⟨rfl, Nat.le_refl _⟩, Nat.le_refl _⟩

inductive Event where
  | running (event : JournalCommit.Event)
  | restartAfterLoss (graph outbox : Nat)

def step (s : State) : Event → State
  | .running event => { s with live := JournalCommit.step s.live event }
  | .restartAfterLoss graph outbox => { s with live := resume (powerLoss s graph outbox) }

theorem step_safe (s : State) (e : Event) (h : SafeState s) : SafeState (step s e) := by
  cases e with
  | running event =>
    refine ⟨step_preserves_safe s.live event h.1, ?_⟩
    cases event with
    | commitGraph remote =>
      simp only [step, JournalCommit.step]
      split
      · exact Nat.le_trans h.2 (by assumption)
      · exact h.2
    | finishOutbox remote => simp [step, JournalCommit.step]; split <;> exact h.2
    | crash => exact h.2
  | restartAfterLoss graph outbox =>
    simp only [step, SafeState, Safe, powerLoss]
    split
    · rename_i retained
      exact ⟨⟨rfl, Nat.min_le_right _ _⟩, retained.1⟩
    · exact ⟨⟨h.1.1, Nat.min_le_right _ _⟩, h.2⟩

theorem trace_safe (s : State) (events : List Event) (h : SafeState s) :
    SafeState (events.foldl step s) := by
  induction events generalizing s with
  | nil => exact h
  | cons event rest ih => exact ih (step s event) (step_safe s event h)

theorem cold_reopen_never_requests_ahead (t : Nat) (events : List Event) :
    let after := events.foldl step (establish t)
    after.live.processedPrefix ≤ after.live.graphPrefix := by
  have safety := (trace_safe (establish t) events (initial_safe t)).1
  dsimp
  rw [safety.1]
  exact safety.2

#print axioms cold_reopen_never_requests_ahead

end PowerLoss

namespace Replacement

structure OpenGraph where
  connection : Nat
  applied : Nat
  cursor : Nat
deriving DecidableEq

def safe (g : OpenGraph) : Prop := g.cursor ≤ g.applied

inductive Event where
  | replace (connection position : Nat)
  | apply (connection last : Nat)
  | finishAssets

def step (g : OpenGraph) : Event → OpenGraph
  | .replace connection position => ⟨connection, position, position⟩
  | .apply connection last =>
      if connection = g.connection then
        { g with applied := max g.applied last, cursor := last }
      else g
  | .finishAssets => g

theorem late_asset_completion_used_to_skip_a_row :
    let oldReplyLast := 9
    let oldGraph := step ⟨1, 8, 8⟩ (.apply 1 oldReplyLast)
    let newGraph := step oldGraph (.replace 2 8)
    ¬ safe { newGraph with cursor := oldReplyLast } := by simp [step, safe]

theorem late_decryption_cannot_write_to_a_replacement (g : OpenGraph)
    (oldConnection last : Nat) (retired : oldConnection ≠ g.connection) :
    step g (.apply oldConnection last) = g := by
  simp [step, retired]

theorem step_safe (g : OpenGraph) (event : Event) (h : safe g) : safe (step g event) := by
  cases event with
  | replace connection position => simp [safe, step]
  | apply connection last =>
    rw [step]
    split
    · exact Nat.le_max_right _ _
    · exact h
  | finishAssets => exact h

theorem trace_safe (g : OpenGraph) (events : List Event) (h : safe g) :
    safe (events.foldl step g) := by
  induction events generalizing g with
  | nil => exact h
  | cons event rest ih => exact ih (step g event) (step_safe g event h)

end Replacement

namespace UploadReceipt

structure LocalEdit where
  pending : Bool
  installed : Bool

inductive Event where
  | acceptUpload
  | installPage (containsReceipt : Bool)

def step (e : LocalEdit) : Event → LocalEdit
  | .acceptUpload => e
  | .installPage true => ⟨false, true⟩
  | .installPage false => e

def Visible (e : LocalEdit) : Prop := e.pending || e.installed

theorem early_ack_can_hide_edit (e : LocalEdit) (missing : e.installed = false) :
    ¬ Visible (step { e with pending := false } (.installPage false)) := by
  simp [step, Visible, missing]

theorem accepted_edit_stays_visible (e : LocalEdit) (trace : List Event)
    (visible : Visible e) : Visible (trace.foldl step e) := by
  induction trace generalizing e with
  | nil => exact visible
  | cons event rest ih =>
    apply ih
    cases event with
    | acceptUpload => exact visible
    | installPage receipt =>
      cases receipt
      · exact visible
      · simp [step, Visible]

end UploadReceipt

namespace TitleHydration

structure State where
  cursor : Nat
  object : Nat
  hydrated : Bool

def nextPage (waitForDownload : Bool) (s : State) (object : Nat) : State :=
  if waitForDownload && !s.hydrated then s else ⟨s.cursor + 1, object, false⟩

def finishDownload (s : State) (object : Nat) : State :=
  if s.object = object then { s with hydrated := true } else s

theorem waiting_for_title_can_stall_journal :
    (nextPage true ⟨1, 1, false⟩ 2).cursor = 1 := by decide

theorem available_pages_advance_even_without_titles (s : State) (pages : List Nat) :
    (pages.foldl (nextPage false) s).cursor = s.cursor + pages.length := by
  induction pages generalizing s with
  | nil => simp
  | cons object rest ih =>
    rw [List.foldl_cons, ih]
    simp [nextPage, Nat.add_assoc, Nat.add_comm 1 rest.length]

theorem late_title_cannot_replace_new_object (s : State) (old replacement : Nat)
    (changed : old ≠ replacement) :
    finishDownload (nextPage false s replacement) old = nextPage false s replacement := by
  simp [nextPage, finishDownload, Ne.symm changed]

def resumeOnHello (s : State) : Option Nat :=
  if s.hydrated then none else some s.object

theorem hello_recovers_an_unfinished_title_at_the_same_cursor (s : State)
    (placeholder : s.hydrated = false) :
    ∃ object, resumeOnHello s = some object ∧
      (finishDownload s object).hydrated = true ∧ (finishDownload s object).cursor = s.cursor := by
  exact ⟨s.object, by simp [resumeOnHello, placeholder, finishDownload]⟩

end TitleHydration

#print axioms trace_safe
#print axioms recovery_never_replays_an_applied_row

end Logseq.JournalCommit
