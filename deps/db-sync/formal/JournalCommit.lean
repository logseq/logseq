/- Run with Lean 4.19.0: lean JournalCommit.lean

   The graph SQLite transaction and the outbox SQLite transaction can
   commit independently. A crash discards work in flight but preserves
   committed writes. Positions denote prefixes of one validated journal.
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

#print axioms trace_safe
#print axioms recovery_never_replays_an_applied_row

end Logseq.JournalCommit
