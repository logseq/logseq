import Veil

/- The old socket is decoding v1. The replacement socket can fetch the
   prefix through v2 before that decoding finishes. -/
veil module JournalReceiveGeneration

immutable individual isolatedQueue : Bool
immutable individual checkGeneration : Bool

individual oldPending : Bool
individual replaced : Bool
individual handledNewResponse : Bool
individual graphAtV2 : Bool

after_init {
  oldPending := true
  replaced := false
  handledNewResponse := false
  graphAtV2 := false
}

action reconnect {
  require !replaced
  replaced := true
}

action processNewResponse {
  require replaced && !handledNewResponse
  handledNewResponse := true
  graphAtV2 := isolatedQueue || !oldPending
}

action finishOldDecryption {
  require oldPending
  oldPending := false
  if !replaced || !checkGeneration then {
    graphAtV2 := false
  }
}

safety [the_replacement_reaches_and_keeps_v2]
  !handledNewResponse || graphAtV2

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { isolatedQueue := false, checkGeneration := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { isolatedQueue := true, checkGeneration := false } (sequential := true)

#model_check interpreted {} { isolatedQueue := true, checkGeneration := true } (sequential := true)

end JournalReceiveGeneration
