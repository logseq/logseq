import Veil

/- A journal reply can be lost while the same socket receives presence
   updates or heartbeats. A watchdog tick occurs after the request deadline. -/
veil module JournalPullTimeout

immutable individual usesPullDeadline : Bool

individual requested : Bool
individual pending : Bool
individual pastDeadline : Bool
individual connectionQuiet : Bool
individual checked : Bool
individual reconnecting : Bool

after_init {
  requested := false
  pending := false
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
  require pending && !checked
  pastDeadline := true
  connectionQuiet := true
}

action receiveUnrelatedMessage {
  require !checked
  connectionQuiet := false
}

action receivePage {
  require pending && !checked
  pending := false
  connectionQuiet := false
}

action checkWatchdog {
  require pastDeadline && !checked
  checked := true
  reconnecting := connectionQuiet || (usesPullDeadline && pending)
}

safety [an_expired_pending_pull_reconnects]
  !(checked && pastDeadline && pending) || reconnecting
safety [a_delivered_page_keeps_the_live_socket]
  !(checked && !pending && !connectionQuiet) || !reconnecting

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { usesPullDeadline := false } (sequential := true)

#model_check interpreted {} { usesPullDeadline := true } (sequential := true)

end JournalPullTimeout
