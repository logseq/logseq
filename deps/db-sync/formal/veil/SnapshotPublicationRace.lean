import Veil

/- Check with Veil v4.35.0 via `lake env lean SnapshotPublicationRace.lean`.
   One request validates a complete index before waiting for D1. A second
   request may reset it before D1 returns unless admission is exclusive.
   The model begins with the first upload's index stored but unavailable.
-/
veil module SnapshotPublicationRace

immutable individual exclusiveRequest : Bool

individual complete : Bool
individual published : Bool
individual validating : Bool
individual resetting : Bool

after_init {
  complete := true
  published := false
  validating := false
  resetting := false
}

action startPublication {
  require complete && !published && !validating
  require !exclusiveRequest || !resetting
  validating := true
}

action startReset {
  require !resetting
  require !exclusiveRequest || !validating
  published := false
  resetting := true
}

action changeIndex (hasAllNodes : Bool) {
  require resetting
  complete := hasAllNodes
}

action finishReset {
  require resetting
  resetting := false
}

action finishPublication {
  require validating
  validating := false
  published := true
}

action abortPublication {
  require validating
  validating := false
}

safety [published_index_is_complete] !published || complete

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { exclusiveRequest := false } (sequential := true)

#model_check interpreted {} { exclusiveRequest := true } (sequential := true)

end SnapshotPublicationRace
