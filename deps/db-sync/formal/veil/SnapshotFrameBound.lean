import Veil

/- Check with Veil v4.35.0 via `lake env lean SnapshotFrameBound.lean`.
   Model a stream with one-unit chunks and a two-unit payload budget.
   Header parsing is verified separately in SnapshotFraming.lean. -/
veil module SnapshotFrameBound

immutable individual checkHeaderLimit : Bool

individual claimed : Nat
individual received : Nat
individual delivered : Nat
individual invalid : Bool

after_init {
  claimed := 0
  received := 0
  delivered := 0
  invalid := false
}

action readHeader (oversized : Bool) {
  require claimed == 0 && !invalid
  if checkHeaderLimit && oversized then {
    invalid := true
  } else {
    claimed := if oversized then 3 else 2
  }
}

action readPayload {
  require received < claimed
  received := received + 1
}

action deliverFrame {
  require claimed > 0 && received == claimed
  delivered := received
  received := 0
  claimed := 0
}

safety [buffered_payload_is_bounded] received <= 2
safety [delivered_payload_is_bounded] delivered <= 2

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { checkHeaderLimit := false } (sequential := true)

#model_check interpreted {} { checkHeaderLimit := true } (sequential := true)

end SnapshotFrameBound
