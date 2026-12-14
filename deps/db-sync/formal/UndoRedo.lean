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
