/- Key lookup starts synchronously, but an encrypted upload can hold its old
   worker-wide graph override while awaiting the key. Later lookups may belong
   to a different graph. Assume keys are indexed correctly by graph ID. -/
set_option autoImplicit false

namespace Logseq.GraphKeyScope

abbrev Graph := Nat

structure Lookup where
  repoGraph : Graph
  explicitGraph : Option Graph
  deriving DecidableEq

def target (lookup : Lookup) : Graph :=
  lookup.explicitGraph.getD lookup.repoGraph

inductive Event where
  | startUpload (graph : Graph)
  | finishUpload
  | lookup (request : Lookup)

structure State where
  override : Option Graph := none
  returned : List (Lookup × Graph) := []

def step (requestLocal : Bool) (state : State) : Event → State
  | .startUpload graph => { state with override := some graph }
  | .finishUpload => { state with override := none }
  | .lookup request =>
      let graph := if requestLocal then target request else state.override.getD request.repoGraph
      { state with returned := (request, graph) :: state.returned }

def Safe (state : State) : Prop :=
  ∀ result ∈ state.returned, result.2 = target result.1

theorem old_lookup_reads_other_graph :
    let pending := [Event.startUpload 1, Event.lookup ⟨2, none⟩]
    (pending.foldl (step false) {}).returned = [(⟨2, none⟩, 1)] := by decide

theorem initial_safe : Safe {} := by simp [Safe]

theorem step_safe (state : State) (event : Event) (safe : Safe state) :
    Safe (step true state event) := by
  cases event with
  | startUpload _ | finishUpload => exact safe
  | lookup request =>
      intro result member
      simp only [step, if_true, List.mem_cons] at member
      rcases member with rfl | prior
      · rfl
      · exact safe _ prior

theorem trace_safe (events : List Event) (state : State) (safe : Safe state) :
    Safe (events.foldl (step true) state) := by
  induction events generalizing state with
  | nil => exact safe
  | cons event rest ih => exact ih (step true state event) (step_safe state event safe)

end Logseq.GraphKeyScope
