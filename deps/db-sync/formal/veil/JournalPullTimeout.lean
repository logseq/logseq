import Veil

/- A journal reply can be lost or wait for decryption while the same
   socket receives other traffic. The deadline covers the durable apply. -/
veil module JournalPullTimeout

immutable individual usesPullDeadline : Bool
immutable individual clearOnReceipt : Bool

individual requested : Bool
individual pending : Bool
individual received : Bool
individual applied : Bool
individual pastDeadline : Bool
individual connectionQuiet : Bool
individual checked : Bool
individual reconnecting : Bool

after_init {
  requested := false
  pending := false
  received := false
  applied := false
  pastDeadline := false
  connectionQuiet := false
  checked := false
  reconnecting := false
}

action requestPage {
  require !requested
  requested := true
  pending := true
}

action timePasses {
  require requested && !checked
  pastDeadline := true
  connectionQuiet := true
}

action receiveUnrelatedMessage {
  require !checked
  connectionQuiet := false
}

action receivePage {
  require requested && !received && !checked
  received := true
  if clearOnReceipt then {
    pending := false
  }
  connectionQuiet := false
}

action applyPage {
  require received && !applied && !checked
  applied := true
  pending := false
}

action checkWatchdog {
  require pastDeadline && !checked
  checked := true
  reconnecting := connectionQuiet || (usesPullDeadline && pending)
}

safety [an_expired_unapplied_pull_reconnects]
  !(checked && requested && !applied) || reconnecting
safety [an_applied_page_keeps_the_live_socket]
  !(checked && applied && !connectionQuiet) || !reconnecting

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { usesPullDeadline := false, clearOnReceipt := false } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { usesPullDeadline := true, clearOnReceipt := true } (sequential := true)

#model_check interpreted {} { usesPullDeadline := true, clearOnReceipt := false } (sequential := true)

end JournalPullTimeout
