import Veil

/- The cached head matches the local cursor from the previous connection.
   Only a reply on the new connection establishes its journal position. -/
veil module JournalHello

immutable individual hasHelloDeadline : Bool
immutable individual requireHelloForUpload : Bool

individual waiting : Bool
individual confirmed : Bool
individual deadlineDue : Bool
individual idle : Bool
individual checked : Bool
individual reconnecting : Bool
individual uploaded : Bool

after_init {
  waiting := true
  confirmed := false
  deadlineDue := false
  idle := false
  checked := false
  reconnecting := false
  uploaded := false
}

action timePasses {
  require waiting && !checked
  deadlineDue := true
  idle := true
}

action receivePresence {
  require !checked
  idle := false
}

action receiveHello {
  require waiting && !reconnecting
  waiting := false
  confirmed := true
}

action uploadAtCachedHead {
  require !reconnecting && (!requireHelloForUpload || confirmed)
  uploaded := true
}

action checkWatchdog {
  require deadlineDue && !checked
  checked := true
  reconnecting := idle || (hasHelloDeadline && waiting)
}

safety [an_expired_handshake_reconnects]
  !(waiting && deadlineDue && checked) || reconnecting
safety [an_upload_requires_a_confirmed_head] !uploaded || confirmed

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { hasHelloDeadline := false, requireHelloForUpload := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { hasHelloDeadline := true, requireHelloForUpload := false } (sequential := true)

#model_check interpreted {} { hasHelloDeadline := true, requireHelloForUpload := true } (sequential := true)

end JournalHello
