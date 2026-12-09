/- Run with Lean 4.19.0: lean SnapshotFraming.lean

   Models a Uint8Array view over the packet's backing buffer. A frame
   starts at a position relative to the view.
-/
set_option autoImplicit false

namespace Logseq.SnapshotFraming

abbrev Bytes := List Nat

def readHeader (backing : Bytes) (start : Nat) : Bytes :=
  (backing.drop start).take 4

theorem header_is_relative_to_the_view (padding packet : Bytes) (offset : Nat) :
    readHeader (padding ++ packet) (padding.length + offset) =
    readHeader packet offset := by
  simp [readHeader, List.drop_append, Nat.add_sub_cancel_left]

theorem ignoring_byte_offset_reads_outside_the_view :
    let padding := [0, 0, 0, 1]
    let packet := [0, 0, 0, 7, 91]
    readHeader (padding ++ packet) 0 ≠ readHeader packet 0 := by decide

end Logseq.SnapshotFraming
