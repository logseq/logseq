import Std

set_option autoImplicit false

namespace ServerChunking

structure Span where
  first : Nat
  last : Nat

-- A cut is the index where the next independently applied transaction
-- begins. A tempid does not carry over that boundary.
def clears (cut : Nat) (s : Span) : Prop :=
  cut ≤ s.first ∨ s.last < cut

theorem same_side {cut use creator : Nat} {group : Span}
    (valid : clears cut group)
    (useInside : group.first ≤ use ∧ use ≤ group.last)
    (creatorInside : group.first ≤ creator ∧ creator ≤ group.last) :
    (use < cut ↔ creator < cut) := by
  rcases valid with left | right <;> omega

def merge (a b : Span) : Span :=
  ⟨min a.first b.first, max a.last b.last⟩

theorem merged_cut_preserves_both {cut : Nat} {a b : Span}
    (valid : clears cut (merge a b)) : clears cut a ∧ clears cut b := by
  simp only [clears, merge] at *
  omega

def recognizedRef (inSchema onEntity : Bool) : Bool :=
  inSchema || onEntity

-- The server used the entity flag alone. For :block/parent it missed
-- the group linking a child to the parent created later in the entry.
def oldSubjectSpans : List Span := [⟨0, 6⟩, ⟨511, 517⟩]
def parentDependency : Span := ⟨2, 517⟩

theorem old_cut_divides_forward_parent :
    (∀ s ∈ oldSubjectSpans, clears 497 s) ∧ ¬ clears 497 parentDependency := by
  simp [oldSubjectSpans, clears, parentDependency]

theorem static_schema_adds_the_required_span :
    recognizedRef true false = true ∧
      ¬ clears 497 (merge parentDependency ⟨0, 6⟩) := by
  simp [recognizedRef, clears, merge, parentDependency] <;> omega

-- A declaration can land in an earlier chunk of the same entry.
-- The planner must recognize the ref before that chunk executes.
def refDuringEntry (inSchema onEntity declaredHere : Bool) : Bool :=
  recognizedRef inSchema onEntity || declaredHere

theorem same_entry_reference_is_recognized (inSchema onEntity : Bool) :
    refDuringEntry inSchema onEntity true = true := by
  simp [refDuringEntry]

theorem newly_declared_reference_has_no_internal_cut {c : Nat}
    (valid : clears c ⟨1, 512⟩) : (1 < c ↔ 506 < c) :=
  same_side valid (by decide) (by decide)

end ServerChunking
