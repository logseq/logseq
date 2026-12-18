import Veil

/- One committed server row is enough to expose a failed pull on an idle
   graph. The failure can arrive after the socket has been replaced. -/
veil module JournalPullRecovery

immutable individual retryFailure : Bool
immutable individual protectReplacement : Bool

individual requested : Bool
individual awaitingKey : Bool
individual liveSocketReplaced : Bool
individual failed : Bool
individual reconnectScheduled : Bool
individual closedReplacement : Bool
individual graphApplied : Bool
individual cursorAdvanced : Bool

after_init {
  requested := false
  awaitingKey := false
  liveSocketReplaced := false
  failed := false
  reconnectScheduled := false
  closedReplacement := false
  graphApplied := false
  cursorAdvanced := false
}

action helloRequestsJournal {
  require !requested
  requested := true
  awaitingKey := true
}

action replaceSocket {
  require awaitingKey && !liveSocketReplaced
  liveSocketReplaced := true
}

action keyFetchFails {
  require awaitingKey
  awaitingKey := false
  failed := true
  reconnectScheduled := retryFailure && (!liveSocketReplaced || !protectReplacement)
  closedReplacement := retryFailure && liveSocketReplaced && !protectReplacement
}

action retryThroughHello {
  require failed && (liveSocketReplaced || reconnectScheduled)
  failed := false
  reconnectScheduled := false
  graphApplied := true
  cursorAdvanced := true
}

safety [failure_on_live_socket_schedules_recovery]
  !failed || liveSocketReplaced || reconnectScheduled
safety [late_failure_preserves_replacement_socket] !closedReplacement
safety [cursor_requires_applied_data] !cursorAdvanced || graphApplied

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { retryFailure := false, protectReplacement := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { retryFailure := true, protectReplacement := false } (sequential := true)

#model_check interpreted {} { retryFailure := true, protectReplacement := true } (sequential := true)

end JournalPullRecovery
