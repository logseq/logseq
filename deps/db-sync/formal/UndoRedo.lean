/- One field of a graph. revision counts intervening writes from outside
   the current history, even if they restore a prior value. It abstracts
   invalidation from a complete journal, not a DataScript transaction id. -/
set_option autoImplicit false

namespace Logseq.UndoRedo

structure Field where
  value : Nat
  revision : Nat
  deriving DecidableEq

structure Change where
  before : Nat
  after : Nat
  revision : Nat
  deriving DecidableEq

def commit (s : Field) (value : Nat) : Field × Change :=
  ({ s with value }, ⟨s.value, value, s.revision⟩)

def compensate (s : Field) (c : Change) : Option (Field × Change) :=
  if s.revision = c.revision ∧ s.value = c.after then some (commit s c.before)
  else none

theorem undoRestores (s : Field) (v : Nat) :
    let (edited, c) := commit s v
    (compensate edited c).map Prod.fst = some s := by
  simp [compensate, commit]

-- Redo consumes the actual result of undo, with the same operation in both directions.
theorem roundTrip (s : Field) (v : Nat) :
    let (edited, c) := commit s v
    (compensate edited c).bind (fun (restored, opposite) =>
      compensate restored opposite) = some (edited, c) := by
  simp [commit, compensate]

def peer (s : Field) (value : Nat) : Field := ⟨value, s.revision + 1⟩

-- A value-only guard permits a stale inverse after another writer restored 1.
example : let old := (commit ⟨0, 0⟩ 1).2
          let now := peer (peer ⟨1, 0⟩ 2) 1
          now.value = old.after ∧ old.before ≠ now.value ∧ compensate now old = none := by
  decide

-- Interleave any stale undo, redo or retry with more peer writes.
-- Removing those attempts from the trace must give the same final field.
inductive Event where
  | write (value : Nat)
  | replay (change : Change)

def run (s : Field) : List Event → Field
  | [] => s
  | .write v :: rest => run (peer s v) rest
  | .replay c :: rest =>
      let next := match compensate s c with
        | some (changed, _) => changed
        | none => s
      run next rest

def peerWrites : List Event → List Event
  | [] => []
  | .write v :: rest => .write v :: peerWrites rest
  | .replay _ :: rest => peerWrites rest

theorem staleHistory (events : List Event) (s : Field)
    (old : ∀ c, Event.replay c ∈ events → c.revision < s.revision) :
    run s events = run s (peerWrites events) := by
  induction events generalizing s with
  | nil => rfl
  | cons event rest ih =>
    cases event with
    | write v =>
      exact ih (peer s v) (fun c h =>
        Nat.lt_trans (old c (by simp [h])) (Nat.lt_succ_self _))
    | replay c =>
      have stale := Nat.ne_of_gt (old c (by simp))
      have skip : compensate s c = none := by simp [compensate, stale]
      simp only [run, peerWrites, skip]
      exact ih s (fun item h => old item (by simp [h]))

-- A scalar write cannot change a different field, including another tag membership.
def applyAt (graph : Nat → Field) (key : Nat) (c : Change) (i : Nat) : Field :=
  if i = key then ((compensate (graph i) c).map Prod.fst).getD (graph i)
  else graph i

theorem unrelated (g : Nat → Field) (k i : Nat) (c : Change) (other : i ≠ k) :
    applyAt g k c i = g i := by simp [applyAt, other]

end Logseq.UndoRedo

namespace Logseq.UndoRedo

-- Distinct addressed fields in one immutable snapshot. Nothing is
-- published unless the entire list yields a compensation.
def preflight : List (Field × Change) → Option (List (Field × Change))
  | [] => some []
  | (s, c) :: rest => do
    let head ← compensate s c
    let tail ← preflight rest
    pure (head :: tail)

theorem staleMember {s : Field} {c : Change}
    (bad : s.revision ≠ c.revision ∨ s.value ≠ c.after)
    (batch : List (Field × Change)) (member : (s, c) ∈ batch) :
    preflight batch = none := by
  induction batch with
  | nil => simp at member
  | cons pair tail ih =>
    rcases List.mem_cons.mp member with h | h
    · subst pair
      have miss : compensate s c = none := by
        rcases bad with h | h <;> simp [compensate, h]
      simp [preflight, miss]
    · rcases pair with ⟨field, change⟩
      cases hc : compensate field change <;> simp [preflight, hc, ih h]

def edits (inputs : List (Field × Nat)) := inputs.map (fun (s, v) => commit s v)
def inverses (inputs : List (Field × Nat)) :=
  inputs.map fun (s, v) => commit (commit s v).1 s.value

theorem batchRoundTrip (inputs : List (Field × Nat)) :
    preflight (edits inputs) = some (inverses inputs) ∧
    preflight (inverses inputs) = some (edits inputs) := by
  induction inputs with
  | nil => simp [preflight, edits, inverses]
  | cons pair tail ih =>
    rcases pair with ⟨s, v⟩
    simp only [edits, inverses, List.map_cons] at *
    simp only [preflight, ih.1, ih.2]
    simp [compensate, commit]

-- Each step receives only the last committed batch, including its actual
-- before images. No original command or separate redo payload is available.
def alternate : Nat → List (Field × Change) → Option (List (Field × Change))
  | 0, batch => some batch
  | n + 1, batch => (preflight batch).bind (alternate n)

theorem repeatedBatchRoundTrip (n : Nat) (inputs : List (Field × Nat)) :
    alternate (2 * n) (edits inputs) = some (edits inputs) ∧
    alternate (2 * n + 1) (edits inputs) = some (inverses inputs) := by
  obtain ⟨undo, redo⟩ := batchRoundTrip inputs
  induction n with
  | zero => simp [alternate, undo]
  | succ n ih =>
    rw [Nat.mul_succ]
    simp only [alternate, undo, redo, Option.bind_some, Option.some_bind] at *
    exact ih

-- Acknowledged items form a covered prefix in these batch theorems.
def remaining {Item : Type} [BEq Item] (original acknowledged : List Item) : List Item :=
  acknowledged.foldl List.erase original

theorem remaining_confirmed_prefix {Item : Type} [BEq Item] [LawfulBEq Item]
    (confirmed tail : List Item) :
    remaining (confirmed ++ tail) confirmed = tail := by
  induction confirmed generalizing tail with
  | nil => rfl
  | cons first rest ih =>
      simp only [List.cons_append, remaining, List.foldl_cons, List.erase_cons_head]
      exact ih tail

structure AtomicBatchPlan (Item : Type) where
  replay : List Item
  archivedTail : List Item
  archivedOriginal : List Item
  archivedReceipts : List Item
  deriving DecidableEq

def atomicPreflight {Item Key : Type} [BEq Item]
    (key : Item → Key) (peerTouched : Key → Bool)
    (original acknowledged : List Item) : AtomicBatchPlan Item :=
  let tail := remaining original acknowledged
  if tail.any (fun item => peerTouched (key item)) then
    ⟨[], tail, original, acknowledged⟩
  else
    ⟨tail, [], [], []⟩

theorem atomic_batch_preflight_never_replays_over_peer_write
    {Item Key : Type} [BEq Item]
    (key : Item → Key) (peerTouched : Key → Bool)
    (original acknowledged : List Item) (item : Item)
    (chosen : item ∈ (atomicPreflight key peerTouched original acknowledged).replay) :
    peerTouched (key item) = false := by
  unfold atomicPreflight at chosen
  by_cases conflict : (remaining original acknowledged).any
      (fun candidate => peerTouched (key candidate)) = true
  · simp [conflict] at chosen
  · have noConflict : (remaining original acknowledged).any
        (fun candidate => peerTouched (key candidate)) = false :=
      eq_false_of_ne_true conflict
    have replayMembership : item ∈ remaining original acknowledged := by
      simpa [noConflict] using chosen
    exact eq_false_of_ne_true ((List.any_eq_false.mp noConflict) item replayMembership)

theorem conflicting_atomic_batch_is_archived_with_original
    {Item Key : Type} [BEq Item] [LawfulBEq Item]
    (key : Item → Key) (peerTouched : Key → Bool)
    (confirmed tail : List Item)
    (conflict : tail.any (fun item => peerTouched (key item)) = true) :
    let original := confirmed ++ tail
    let plan := atomicPreflight key peerTouched original confirmed
    plan.replay = [] ∧ plan.archivedTail = tail ∧
      plan.archivedOriginal = original ∧ plan.archivedReceipts = confirmed := by
  simp [atomicPreflight, remaining_confirmed_prefix, conflict]

theorem independent_atomic_batch_tail_can_replay
    {Item Key : Type} [BEq Item] [LawfulBEq Item]
    (key : Item → Key) (peerTouched : Key → Bool)
    (confirmed tail : List Item)
    (independent : tail.any (fun item => peerTouched (key item)) = false) :
    let original := confirmed ++ tail
    let plan := atomicPreflight key peerTouched original confirmed
    plan.replay = tail ∧ plan.archivedTail = [] ∧
      plan.archivedOriginal = [] ∧ plan.archivedReceipts = [] := by
  simp [atomicPreflight, remaining_confirmed_prefix, independent]

theorem atomic_batch_conflict_blocks_an_independent_member
    {Item Key : Type} [BEq Item] [LawfulBEq Item]
    (key : Item → Key) (peerTouched : Key → Bool)
    (confirmed tail : List Item) (item : Item)
    (conflict : tail.any (fun entry => peerTouched (key entry)) = true)
    (member : item ∈ tail) :
    item ∉ (atomicPreflight key peerTouched (confirmed ++ tail) confirmed).replay ∧
      item ∈ (atomicPreflight key peerTouched (confirmed ++ tail) confirmed).archivedTail ∧
      item ∈ (atomicPreflight key peerTouched (confirmed ++ tail) confirmed).archivedOriginal := by
  have archived := conflicting_atomic_batch_is_archived_with_original
    key peerTouched confirmed tail conflict
  simp only [archived.1, List.not_mem_nil, not_false_eq_true, archived.2.1,
    archived.2.2.1, true_and]
  exact ⟨member, List.mem_append_right confirmed member⟩

end Logseq.UndoRedo

namespace Logseq.UndoRedo.Tree

abbrev Parents := Nat → Option Nat

-- A path witnesses all parent edges from a protected node to its root.
-- It may exist only on the confirmed graph after a local offline delete.
inductive Path (parents : Parents) (root : Nat) : Nat → List Nat → Prop where
  | here : parents root = none → Path parents root root [root]
  | step {child parent rest} : parents child = some parent →
      Path parents root parent rest → Path parents root child (child :: rest)

theorem Path.head_mem {parents root node nodes}
    (path : Path parents root node nodes) : node ∈ nodes := by
  cases path <;> simp

-- Removing a node cuts both its own edge and those of its immediate
-- children. A cascade into the protected subtree must cut such an edge.
def detach (parents : Parents) (victim : Nat) : Parents :=
  fun node =>
    if node = victim then none
    else match parents node with
      | some parent => if parent = victim then none else some parent
      | none => none

theorem detachOutside {parents root child nodes victim}
    (path : Path parents root child nodes) (outside : victim ∉ nodes) :
    Path (detach parents victim) root child nodes := by
  induction path with
  | here empty =>
      apply Path.here
      simp [detach, empty]
  | step edge tail ih =>
      rename_i child parent rest
      have different : child ≠ victim := by
        intro eq
        exact outside (by simp [eq])
      have absent : victim ∉ rest := fun h => outside (List.mem_cons_of_mem _ h)
      have kept : parent ≠ victim := fun eq => absent (eq ▸ tail.head_mem)
      apply Path.step (parent := parent)
      · simp [detach, different, edge, kept]
      · exact ih absent

def replayDeletes (parents : Parents) (protectedNodes : List Nat) : List Nat → Parents
  | [] => parents
  | victim :: rest =>
      let next := if victim ∈ protectedNodes then parents else detach parents victim
      replayDeletes next protectedNodes rest

-- The protected set may include additional paths from either projection.
-- No bound on tree depth, number of attempts, or repeated victims.
theorem preservePath {parents root child nodes protectedNodes}
    (path : Path parents root child nodes) (covered : nodes ⊆ protectedNodes)
    (attempts : List Nat) :
    Path (replayDeletes parents protectedNodes attempts) root child nodes := by
  induction attempts generalizing parents with
  | nil => exact path
  | cons victim rest ih =>
      simp only [replayDeletes]
      apply ih
      split
      · exact path
      · rename_i outside
        exact detachOutside path (fun h => outside (covered h))

theorem unrelatedDelete (parents : Parents) (protectedNodes : List Nat) (victim : Nat)
    (outside : victim ∉ protectedNodes) :
    replayDeletes parents protectedNodes [victim] = detach parents victim := by
  simp [replayDeletes, outside]

end Logseq.UndoRedo.Tree
