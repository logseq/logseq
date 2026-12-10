import Veil

/- Validation can yield between checksum batches. Snapshot requests are
   exclusive, and a graph reset can cancel the active validation. -/
veil module SnapshotChecksumAdmission

immutable individual verifyClaim : Bool
immutable individual cancelOnReset : Bool

individual staged : Bool
individual validating : Bool
individual claimedMatches : Bool
individual prepared : Bool
individual published : Bool

after_init {
  staged := true
  validating := false
  claimedMatches := false
  prepared := false
  published := false
}

action beginValidation (digestAgrees : Bool) {
  require staged && !validating && !prepared
  validating := true
  claimedMatches := digestAgrees
}

action adminReset {
  staged := false
  validating := validating && !cancelOnReset
  prepared := false
  published := false
}

action finishValidation {
  require validating
  prepared := !verifyClaim || claimedMatches
  validating := false
}

action publish {
  require prepared
  published := true
}

safety [publication_requires_the_current_graph] !published || staged
safety [publication_requires_the_right_checksum] !published || claimedMatches

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { verifyClaim := false, cancelOnReset := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { verifyClaim := true, cancelOnReset := false } (sequential := true)

#model_check interpreted {} { verifyClaim := true, cancelOnReset := true } (sequential := true)

end SnapshotChecksumAdmission
