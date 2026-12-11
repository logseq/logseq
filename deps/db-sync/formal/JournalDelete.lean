/- Run with Lean 4.19.0: lean JournalDelete.lean

   One block, a local pending status update, and one remote journal entry
   that hard-deletes the block. Cursor zero refers to the common base
   before deletion. This models a persistence requirement and abstracts
   actual SQLite durability and the rest of the graph.
-/
set_option autoImplicit false

namespace Logseq.JournalDelete

structure Client where
  hasBlock : Bool
  cursorCoversDelete : Bool
  pendingDone : Bool
  deriving DecidableEq

def initial : Client := ⟨true, false, false⟩

inductive Event where
  | editOffline
  | persistDelete
  | advanceCursor
  | rebase
  | restart

def step (client : Client) : Event → Client
  | .editOffline => { client with pendingDone := client.hasBlock }
  | .persistDelete => { client with hasBlock := false }
  | .advanceCursor => { client with cursorCoversDelete := !client.hasBlock }
  | .rebase => { client with pendingDone := client.pendingDone && client.hasBlock }
  | .restart => client

def showsDone (client : Client) : Bool := client.hasBlock && client.pendingDone

theorem cursor_before_delete_can_skip_delete_after_restart :
    let client := { (step initial .editOffline) with cursorCoversDelete := true }
    let restarted := step client .restart
    restarted.cursorCoversDelete = true ∧ restarted.hasBlock = true := by decide

def Safe (client : Client) : Prop :=
  client.cursorCoversDelete = true → client.hasBlock = false

theorem step_preserves_cursor_coverage (client : Client) (event : Event)
    (h : Safe client) : Safe (step client event) := by
  cases client with
  | mk hasBlock cursor pending =>
    cases event <;> cases hasBlock <;> simp_all [Safe, step]

theorem trace_preserves_cursor_coverage (events : List Event) (client : Client)
    (h : Safe client) : Safe (events.foldl step client) := by
  induction events generalizing client with
  | nil => exact h
  | cons event events ih =>
    exact ih (step client event) (step_preserves_cursor_coverage client event h)

theorem deleted_block_cannot_reappear (events : List Event) (client : Client)
    (h : client.hasBlock = false) : (events.foldl step client).hasBlock = false := by
  induction events generalizing client with
  | nil => exact h
  | cons event events ih =>
    apply ih
    cases event <;> simp_all [step]

theorem offline_status_then_remote_delete_converges :
    let client := [.editOffline, .persistDelete, .restart, .rebase, .advanceCursor].foldl
      step initial
    client.cursorCoversDelete = true ∧ client.hasBlock = false ∧
      client.pendingDone = false ∧ showsDone client = false := by decide

/- An inserted note is a separate entity from the old block it references.
   Its contents and location do not require that reference to survive.
   Location flags describe the upload after any hierarchy repair. -/
structure PendingInsert where
  parentLive : Bool
  pageLive : Bool
  referencedBlockLive : Bool
  title : String

structure UploadInsert where
  title : String
  includeReference : Bool
  deriving DecidableEq

def prepareInsert (requireReference : Bool) (edit : PendingInsert) : Option UploadInsert :=
  if edit.parentLive && edit.pageLive && (!requireReference || edit.referencedBlockLive) then
    some ⟨edit.title, edit.referencedBlockLive⟩
  else none

theorem old_prepare_loses_a_valid_insert :
    prepareInsert true ⟨true, true, false, "new note"⟩ = none := by decide

theorem deleted_reference_does_not_lose_the_note (title : String) :
    prepareInsert false ⟨true, true, false, title⟩ = some ⟨title, false⟩ := by rfl

theorem insert_still_requires_its_location (edit : PendingInsert)
    (lostLocation : edit.parentLive = false ∨ edit.pageLive = false) :
    prepareInsert false edit = none := by
  rcases lostLocation with h | h <;> simp [prepareInsert, h]

/- Recycle expiry is a view decision. Only a journal row can remove a
   block from the confirmed graph of a replica that has reached a cursor. -/
structure RecycledReplica where
  cursor : Nat
  confirmedBlock : Bool
  expiredInView : Bool
  deriving DecidableEq

def hideExpired (s : RecycledReplica) : RecycledReplica :=
  { s with expiredInView := true }

def replayRestore (s : RecycledReplica) : Option RecycledReplica :=
  if s.confirmedBlock then some { s with cursor := s.cursor + 1, expiredInView := false }
  else none

theorem recycle_expiry_preserves_the_confirmed_prefix (s : RecycledReplica) :
    (hideExpired s).cursor = s.cursor ∧ (hideExpired s).confirmedBlock = s.confirmedBlock :=
  ⟨rfl, rfl⟩

theorem expired_entry_can_replay_a_later_restore (cursor : Nat) :
    replayRestore (hideExpired ⟨cursor, true, false⟩) = some ⟨cursor + 1, true, false⟩ := by
  rfl

theorem local_purge_left_the_cursor_unable_to_replay_restore (cursor : Nat) :
    replayRestore ⟨cursor, false, true⟩ = none := rfl

#print axioms trace_preserves_cursor_coverage
#print axioms deleted_block_cannot_reappear

end Logseq.JournalDelete
