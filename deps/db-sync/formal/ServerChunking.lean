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

-- A map can refer to another temporary entity, create one inside a ref
-- field, or do both through a many-valued ref. Literal and lookup values
-- have no tempid dependency. The scanner collects both uses and creators.
inductive MapDeps where
  | none
  | temp (id : Nat)
  | both (left right : MapDeps)

def collectTempids (deps : MapDeps) : List Nat :=
  match deps with
  | .none => []
  | .temp id => [id]
  | .both left right => collectTempids left ++ collectTempids right

inductive Needs (id : Nat) : MapDeps → Prop where
  | here : Needs id (.temp id)
  | left {l r : MapDeps} : Needs id l → Needs id (.both l r)
  | right {l r : MapDeps} : Needs id r → Needs id (.both l r)

theorem collect_includes_dependency {id : Nat} {deps : MapDeps}
    (use : Needs id deps) : id ∈ collectTempids deps := by
  induction use with
  | here => simp [collectTempids]
  | left _ ih => exact List.mem_append_left _ ih
  | right _ ih => exact List.mem_append_right _ ih

theorem map_use_and_creator_have_same_side {cut : Nat}
    (valid : clears cut ⟨0, 505⟩) : (0 < cut ↔ 505 < cut) :=
  same_side valid (by decide) (by decide)

-- A retract of a required field must never be observed without the
-- replacement. The claim depends on the affected entity/attribute pair,
-- independent of whether the replacement is a datom, CAS, or map field.
theorem required_value_is_present_at_cut {cut removed written : Nat} {pair : Span}
    (valid : clears cut pair)
    (removeInside : pair.first ≤ removed ∧ removed ≤ pair.last)
    (writeInside : pair.first ≤ written ∧ written ≤ pair.last)
    (removedBeforeCut : removed < cut) :
    written < cut :=
  (same_side valid removeInside writeInside).mp removedBeforeCut

-- Deleting a page removes the page references of surviving descendants.
-- The server appends the replacement page references after the input ops.
def deleteAndMove : Span := ⟨0, 505⟩
def deleteAndRepairPage : Span := ⟨0, 507⟩

theorem parent_group_alone_allows_a_cut_before_page_repairs :
    clears 506 deleteAndMove ∧ ¬ clears 506 deleteAndRepairPage := by
  simp [clears, deleteAndMove, deleteAndRepairPage]

theorem delete_and_page_repair_land_on_the_same_side {cut : Nat}
    (valid : clears cut deleteAndRepairPage) : 0 < cut ↔ 507 < cut :=
  same_side valid (by decide) (by decide)

-- For a pure delete, `depends` includes both a block's parent and its page.
-- A valid prefix can erase a dependency only if it erases its dependents.
def attached (depends : Nat → Nat → Prop) (live : Nat → Prop) : Prop :=
  ∀ child root, live child → depends child root → live root

def afterDelete (live erased : Nat → Prop) : Nat → Prop :=
  fun id => live id ∧ ¬ erased id

theorem delete_chunk_preserves_attachment {depends : Nat → Nat → Prop}
    {live erased : Nat → Prop} (before : attached depends live)
    (ordered : ∀ child root, live child → depends child root → erased root → erased child) :
    attached depends (afterDelete live erased) := by
  intro child root childLive edge
  exact ⟨before child root childLive.1 edge,
    fun erasedRoot => childLive.2 (ordered child root childLive.1 edge erasedRoot)⟩

theorem dependent_first_preserves_every_cut {depends : Nat → Nat → Prop}
    {live selected : Nat → Prop} (before : attached depends live)
    (position : Nat → Nat)
    (ordered : ∀ child root, live child → depends child root → selected root →
      selected child ∧ position child < position root)
    (cut : Nat) :
    attached depends (afterDelete live (fun id => selected id ∧ position id < cut)) := by
  apply delete_chunk_preserves_attachment before
  intro child root childLive edge erasedRoot
  obtain ⟨selectedChild, lower⟩ := ordered child root childLive edge erasedRoot.1
  exact ⟨selectedChild, Nat.lt_trans lower erasedRoot.2⟩

theorem root_first_cut_leaves_a_child_without_its_page :
    ¬ attached (fun child root => child = 1 ∧ root = 0)
      (afterDelete (fun id => id ≤ 1) (fun id => id < 1)) := by
  intro h
  have childLive : afterDelete (fun id => id ≤ 1) (fun id => id < 1) 1 :=
    ⟨by decide, by decide⟩
  exact absurd (show 0 < 1 by decide) (h 1 0 childLive ⟨rfl, rfl⟩).2

end ServerChunking
