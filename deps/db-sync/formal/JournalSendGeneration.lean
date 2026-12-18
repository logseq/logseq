/- Upload preparation can suspend for key retrieval, encryption or title
   storage. The resulting batch is based on a specific socket and journal
   position. Only submission changes the connection's in-flight state. -/
set_option autoImplicit false

namespace Logseq.JournalSendGeneration

structure Upload where
  generation : Nat
  cursor : Nat
  deriving DecidableEq

structure State where
  generation : Nat := 0
  localCursor : Nat := 0
  remoteCursor : Nat := 0
  sent : List (Upload × Nat × Nat × Nat) := []

inductive Event where
  | reconnect
  | advanceLocal (position : Nat)
  | learnRemote (position : Nat)
  | finish (upload : Upload)

def canSend (state : State) (upload : Upload) : Prop :=
  upload.generation = state.generation ∧ upload.cursor = state.localCursor ∧
    upload.cursor = state.remoteCursor

def step (state : State) : Event → State
  | .reconnect => { state with generation := state.generation + 1 }
  | .advanceLocal position => { state with localCursor := position }
  | .learnRemote position => { state with remoteCursor := position }
  | .finish upload =>
    if upload.generation = state.generation ∧ upload.cursor = state.localCursor ∧
        upload.cursor = state.remoteCursor then
      { state with sent := (upload, state.generation, state.localCursor, state.remoteCursor) :: state.sent }
    else state

def Safe (state : State) : Prop :=
  ∀ upload generation localCursor remoteCursor,
    (upload, generation, localCursor, remoteCursor) ∈ state.sent →
      canSend { generation, localCursor, remoteCursor } upload

theorem initial_safe : Safe {} := by simp [Safe]

theorem step_safe (state : State) (event : Event) (safe : Safe state) :
    Safe (step state event) := by
  cases event with
  | reconnect | advanceLocal _ | learnRemote _ => exact safe
  | finish prepared =>
    simp only [step]
    split
    · rename_i current
      intro upload generation localCursor remoteCursor member
      rcases List.mem_cons.mp member with same | old
      · cases same
        exact current
      · exact safe upload generation localCursor remoteCursor old
    · exact safe

theorem trace_safe (state : State) (events : List Event) (safe : Safe state) :
    Safe (events.foldl step state) := by
  induction events generalizing state with
  | nil => exact safe
  | cons event rest ih => exact ih (step state event) (step_safe state event safe)

theorem same_cursor_does_not_authorize_old_socket :
    ([Event.reconnect, .finish ⟨1, 0⟩, .finish ⟨0, 0⟩].foldl step {}).sent =
      [(⟨1, 0⟩, 1, 0, 0)] := by decide

end Logseq.JournalSendGeneration
