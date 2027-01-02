/- A request accumulates page chunks in memory. Only a complete page
   with all referenced entities can replace the durable publication.
   Generation identifies the graph connection and snapshot. -/
set_option autoImplicit false

namespace Logseq.HistoryPublication

structure Chunk where
  rows : List Nat
  refs : List Nat
  deriving DecidableEq

/-- Two response pages: the first carries rows 10 and 11 with a unique
    reference 77, the second carries row 12 with no new references. -/
def twoChunk : Nat → Option Chunk
  | 0 => some ⟨[10, 11], [77]⟩
  | 1 => some ⟨[12], []⟩
  | _ => none

namespace Legacy

/- The pre-fix implementation advanced the durable cursor inside the
   per-response loop while the reference UUIDs accumulated only in the
   memory of the in-flight task.  A response is keyed by the position
   it was requested for, so a delayed response rewrites that position's
   rows and cursor regardless of the current state. -/
structure State where
  cursor : Nat := 0
  rows : List Nat := []
  refs : List Nat := []
  accRefs : List Nat := []
  published : Option Nat := none

inductive Event where
  | response (position : Nat)
  | failure
  | finish
  | reset

def step (chunkAt : Nat → Option Chunk) (state : State) : Event → State
  | .response position =>
      match chunkAt position with
      | some chunk =>
          { state with rows := chunk.rows ++ state.rows,
                       accRefs := chunk.refs ++ state.accRefs,
                       cursor := position + 1 }
      | none => state
  | .failure => { state with accRefs := [] }
  | .finish =>
      { state with refs := state.accRefs ++ state.refs,
                   accRefs := [],
                   published := some state.cursor }
  | .reset => { cursor := 0, rows := [], refs := [], accRefs := [], published := none }

/- The recorded retry schedule: cursors 0, 1 and 1.  The first response
   commits its rows and advances the cursor, the second request fails
   and discards the accumulator, the retry resumes past the first chunk
   and the finish certifies a cursor whose reference was never stored. -/
theorem legacy_retry_certifies_incomplete_references :
    let state := [Event.response 0, .failure, .response 1, .finish].foldl (step twoChunk) {}
    state.published = some 2 ∧ state.rows = [12, 10, 11] ∧ 77 ∉ state.refs := by decide

/- The recorded reset schedule: the reset clears the cursor while the
   second request is pending, and releasing the delayed response writes
   its rows back and restores the cursor. -/
theorem legacy_reset_restores_stale_rows_and_cursor :
    let state := [Event.response 0, .reset, .response 1].foldl (step twoChunk) {}
    state.rows = [12] ∧ state.cursor = 2 := by decide

end Legacy

structure Batch where
  rows : List Nat := []
  refs : List Nat := []
  cursor : Nat := 0
  deriving DecidableEq

structure State where
  generation : Nat := 0
  journal : Nat := 0
  pending : Batch := {}
  published : Option Batch := none

inductive Event where
  | journalAdvance (position : Nat)
  | response (generation position : Nat)
  | publish (generation head : Nat) (hydrated : List Nat)
  | failure
  | reset

def step (chunkAt : Nat → Option Chunk) (state : State) : Event → State
  | .journalAdvance position => { state with journal := max state.journal position }
  | .response generation position =>
      if generation = state.generation ∧ position = state.pending.cursor then
        match chunkAt position with
        | some chunk =>
            { state with pending := ⟨chunk.rows ++ state.pending.rows,
              chunk.refs ++ state.pending.refs, state.pending.cursor + 1⟩ }
        | none => state
      else state
  | .publish generation head hydrated =>
      if generation = state.generation ∧ head = state.pending.cursor ∧
          chunkAt head = none ∧ state.pending.refs.all (· ∈ hydrated) then
        { state with published := some {state.pending with refs := hydrated}, pending := {} }
      else state
  | .failure => { state with pending := {} }
  | .reset => { generation := state.generation + 1, journal := state.journal }

def Covers (chunkAt : Nat → Option Chunk) (batch : Batch) : Prop :=
  ∀ i chunk, i < batch.cursor → chunkAt i = some chunk →
    (∀ x ∈ chunk.rows, x ∈ batch.rows) ∧ (∀ x ∈ chunk.refs, x ∈ batch.refs)

def Inv (chunkAt : Nat → Option Chunk) (state : State) : Prop :=
  Covers chunkAt state.pending ∧
    ∀ b, state.published = some b → Covers chunkAt b ∧ chunkAt b.cursor = none

theorem empty_covers (chunkAt : Nat → Option Chunk) : Covers chunkAt {} := by
  intro i _ bound _
  exact absurd bound (Nat.not_lt_zero i)

theorem step_inv (chunkAt : Nat → Option Chunk) (state : State) (event : Event)
    (inv : Inv chunkAt state) : Inv chunkAt (step chunkAt state event) := by
  cases event with
  | journalAdvance _ => exact inv
  | failure => exact ⟨empty_covers _, inv.2⟩
  | reset => exact ⟨empty_covers _, by intro _ h; cases h⟩
  | response generation position =>
      simp only [step]
      split
      · rename_i guard
        rw [guard.2]
        split
        · rename_i chunk atPosition
          refine ⟨?_, inv.2⟩
          · intro i chunk' bound atI
            rcases Nat.lt_or_eq_of_le (Nat.le_of_lt_succ bound) with before | rfl
            · have old := inv.1 i chunk' before atI
              exact ⟨fun x member => List.mem_append.mpr (Or.inr (old.1 x member)),
                fun x member => List.mem_append.mpr (Or.inr (old.2 x member))⟩
            · have sameChunk : chunk' = chunk := Option.some.inj (atI.symm.trans atPosition)
              subst sameChunk
              exact ⟨fun x member => List.mem_append.mpr (Or.inl member),
                fun x member => List.mem_append.mpr (Or.inl member)⟩
        · exact inv
      · exact inv
  | publish generation head hydrated =>
      simp only [step]
      split
      · rename_i guard
        obtain ⟨_, rfl, atNone, complete⟩ := guard
        refine ⟨empty_covers _, ?_⟩
        intro b published
        cases published
        refine ⟨?_, atNone⟩
        intro i c bound atI
        obtain ⟨rows, refs⟩ := inv.1 i c bound atI
        exact ⟨rows, fun x h => of_decide_eq_true (List.all_eq_true.mp complete x (refs x h))⟩
      · exact inv

theorem trace_inv (chunkAt : Nat → Option Chunk) (state : State) (events : List Event)
    (inv : Inv chunkAt state) : Inv chunkAt (events.foldl (step chunkAt) state) := by
  induction events generalizing state with
  | nil => exact inv
  | cons e es ih => exact ih _ (step_inv _ _ _ inv)

theorem trace_publication_complete (chunkAt : Nat → Option Chunk) (events : List Event)
    (batch : Batch) (h : (events.foldl (step chunkAt) {}).published = some batch) :
    Covers chunkAt batch ∧ chunkAt batch.cursor = none :=
  (trace_inv chunkAt {} events ⟨empty_covers _, by intro _ he; cases he⟩).2 batch h

/-- A response tagged with a replaced generation cannot write rows,
    references or the resume boundary. -/
theorem stale_generation_commit_rejected (chunkAt : Nat → Option Chunk) (state : State)
    (generation position : Nat) (stale : generation ≠ state.generation) :
    step chunkAt state (.response generation position) = state := by
  simp [step, stale]

/-- No history event moves the ordinary sync journal in either
    direction, so a failed, interrupted or reset hydration cannot block
    or rewind master client sync. -/
theorem history_event_preserves_journal (chunkAt : Nat → Option Chunk) (state : State)
    (event : Event) (notJournal : ∀ position, event ≠ .journalAdvance position) :
    (step chunkAt state event).journal = state.journal := by
  cases event with
  | journalAdvance position => exact absurd rfl (notJournal position)
  | response generation position =>
      simp only [step]
      split
      · split <;> rfl
      · rfl
  | publish generation head hydrated =>
      simp only [step]
      split <;> rfl
  | failure => rfl
  | reset => rfl

theorem failure_preserves_publication (chunks : Nat → Option Chunk) (s : State) :
    (step chunks s .failure).published = s.published := rfl

theorem incomplete_references_block_publication :
    ([Event.response 0 0, .response 0 1, .publish 0 2 []].foldl
      (step twoChunk) {}).published = none := by decide

theorem successful_retry :
    let s := [Event.response 0 0, .failure, .response 0 0, .response 0 1,
      .publish 0 2 [77]].foldl (step twoChunk) {}
    s.published.map Batch.cursor = some 2 ∧ s.published.map Batch.refs = some [77] := by decide

theorem reset_blocks_delayed_response :
    let s := [Event.response 0 0, .reset, .response 0 1, .publish 0 2 [77]].foldl
      (step twoChunk) {}
    s.pending.cursor = 0 ∧ s.published = none := by decide

theorem journal_progresses_through_history_failure_and_reset :
    ([Event.response 0 0, .journalAdvance 4, .failure, .journalAdvance 7,
      .reset, .publish 1 2 [], .journalAdvance 9].foldl (step twoChunk) {}).journal = 9 := by decide

end Logseq.HistoryPublication
