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

/-- The bytes copied into a frame, regardless of the chunk boundaries. -/
def fillFrame (size : Nat) (packets : List Bytes) : Bytes :=
  match packets with
  | [] => []
  | packet :: rest => packet.take size ++ fillFrame (size - packet.length) rest

theorem fillFrame_matches_contiguous_input (packets : List Bytes) (size : Nat) :
    fillFrame size packets = packets.flatten.take size := by
  induction packets generalizing size with
  | nil => simp [fillFrame]
  | cons packet rest ih =>
    simp [fillFrame, List.take_append_eq_append_take, ih]

theorem fillFrame_never_copies_past_frame (packets : List Bytes) (size : Nat) :
    (fillFrame size packets).length ≤ size := by
  simpa [fillFrame_matches_contiguous_input] using
    (List.length_take_le (l := packets.flatten) (i := size))

end Logseq.SnapshotFraming
