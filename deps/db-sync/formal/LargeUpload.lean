import Std

set_option autoImplicit false

namespace LargeUpload

-- Each acknowledged occurrence removes at most one equal prepared item.
def remaining {α : Type} [BEq α] (prepared acknowledged : List α) : List α :=
  acknowledged.foldl List.erase prepared

theorem remaining_count {α : Type} [BEq α] [LawfulBEq α]
    (prepared acknowledged : List α) (item : α) :
    (remaining prepared acknowledged).count item =
      prepared.count item - acknowledged.count item := by
  induction acknowledged generalizing prepared with
  | nil => simp [remaining]
  | cons first rest ih =>
    change (remaining (prepared.erase first) rest).count item =
      prepared.count item - (first :: rest).count item
    rw [ih]
    by_cases h : item = first
    · subst first
      simp
      omega
    · have h' : first ≠ item := Ne.symm h
      simp [List.count_erase_of_ne h, h', h]

def author : List Nat := [0, 1, 2, 3, 4, 5]
def edits : List Nat := [10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21]

def firstRequest : List Nat := (author ++ edits).take 6

-- The confirmed author drops out of the next preparation.
theorem old_offset_skips_unacknowledged_edits :
    firstRequest = author ∧
    edits.drop firstRequest.length = [16, 17, 18, 19, 20, 21] := by decide

theorem exact_acknowledgements_keep_every_edit :
    remaining edits firstRequest = edits := by decide

end LargeUpload
