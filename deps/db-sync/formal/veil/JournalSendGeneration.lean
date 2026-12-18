import Veil

/- The first socket closes while upload preparation is suspended. The
   replacement sees the same server cursor and has a pending outbox. -/
veil module JournalSendGeneration

immutable individual isolatedQueue : Bool
immutable individual checkGeneration : Bool

individual preparingOld : Bool
individual replaced : Bool
individual attemptedNew : Bool
individual sentNew : Bool
individual sentOldOnReplacement : Bool

after_init {
  preparingOld := true
  replaced := false
  attemptedNew := false
  sentNew := false
  sentOldOnReplacement := false
}

action reconnect {
  require !replaced
  replaced := true
}

action flushReplacement {
  require replaced && !attemptedNew
  attemptedNew := true
  sentNew := isolatedQueue || !preparingOld
}

action finishOldPreparation {
  require preparingOld
  preparingOld := false
  if replaced && !checkGeneration then {
    sentOldOnReplacement := true
  }
}

safety [replacement_can_flush]
  !attemptedNew || sentNew

safety [replacement_never_sends_retired_upload]
  !sentOldOnReplacement

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { isolatedQueue := false, checkGeneration := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { isolatedQueue := true, checkGeneration := false } (sequential := true)

#model_check interpreted {} { isolatedQueue := true, checkGeneration := true } (sequential := true)

end JournalSendGeneration
