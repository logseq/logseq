import Veil

/- The create response may vanish after the server reserves the name.
   Resending a locally persisted identity can recover the original reservation. -/
veil module SnapshotGraphReservation

immutable individual remembersIdentity : Bool

individual intent : Bool
individual createPrepared : Bool
individual remoteCreated : Bool
individual reopened : Bool
individual retried : Bool
individual recovered : Bool

after_init {
  intent := false
  createPrepared := false
  remoteCreated := false
  reopened := false
  retried := false
  recovered := false
}

action prepareCreate {
  require !createPrepared
  intent := remembersIdentity
  createPrepared := true
}

action receiveOriginalCreate {
  require createPrepared && !remoteCreated
  remoteCreated := true
}

action reopen {
  require createPrepared
  reopened := true
}

action retryWithDelivery {
  require reopened && !retried
  retried := true
  recovered := intent || !remoteCreated
  remoteCreated := true
}

safety [lost_response_does_not_strand_the_graph] !retried || recovered

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { remembersIdentity := false } (sequential := true)

#model_check interpreted {} { remembersIdentity := true } (sequential := true)

end SnapshotGraphReservation
