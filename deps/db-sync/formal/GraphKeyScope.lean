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

/- A connection generation owns the shared local asset path. Downloading
   bytes does not reserve it. An admitted local write stays counted until
   storage completes, so any number of writes can drain before handoff. -/
structure AssetPath where
  owner : Nat
  openForWrites : Bool := true
  pending : List Nat := []

inductive AssetEvent where
  | admitWrite (source : Nat)
  | finishWrite
  | close
  | replace (generation : Nat)

def assetStep (state : AssetPath) : AssetEvent → AssetPath
  | .admitWrite source =>
      if state.openForWrites = true ∧ source = state.owner then
        { state with pending := source :: state.pending }
      else state
  | .finishWrite => { state with pending := state.pending.tail }
  | .close => { state with openForWrites := false }
  | .replace generation =>
      if state.pending = [] then { owner := generation } else state

def WritesBelongToOwner (state : AssetPath) : Prop :=
  ∀ source ∈ state.pending, source = state.owner

theorem asset_step_preserves_owner (state : AssetPath) (event : AssetEvent)
    (safe : WritesBelongToOwner state) : WritesBelongToOwner (assetStep state event) := by
  cases event with
  | admitWrite source =>
    by_cases valid : state.openForWrites = true ∧ source = state.owner
    · intro written member
      simp only [assetStep, if_pos valid, List.mem_cons] at member
      simp only [assetStep, if_pos valid]
      rcases member with rfl | prior
      · exact valid.2
      · exact safe _ prior
    · simpa [assetStep, valid] using safe
  | finishWrite =>
    intro source member
    exact safe source (List.mem_of_mem_tail member)
  | close => exact safe
  | replace generation =>
    by_cases drained : state.pending = []
    · simp [assetStep, drained, WritesBelongToOwner]
    · simpa [assetStep, drained] using safe

theorem all_admitted_writes_belong_to_the_opening_that_owns_the_path
    (events : List AssetEvent) (state : AssetPath) (safe : WritesBelongToOwner state) :
    WritesBelongToOwner (events.foldl assetStep state) := by
  induction events generalizing state with
  | nil => exact safe
  | cons event rest ih => exact ih _ (asset_step_preserves_owner state event safe)

end Logseq.GraphKeyScope
