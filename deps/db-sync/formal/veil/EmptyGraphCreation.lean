import Veil

/- A ready cloud graph can be created before its local client knows its ID.
   Reopening keeps the outbox and commits the graph binding before RTC starts. -/
veil module EmptyGraphCreation

immutable individual durableCreation : Bool

individual reserved : Bool
individual remoteReady : Bool
individual reopened : Bool
individual triedRecovery : Bool
individual graphStored : Bool
individual bindingStored : Bool
individual localEdit : Bool
individual sentEdit : Bool

after_init {
  reserved := false
  remoteReady := false
  reopened := false
  triedRecovery := false
  graphStored := false
  bindingStored := false
  localEdit := false
  sentEdit := false
}

action reserve {
  require !remoteReady
  reserved := durableCreation
}

action receiveCreateAndLoseResponse {
  require !remoteReady && (reserved || !durableCreation)
  remoteReady := true
}

action reopenClient {
  require remoteReady
  reopened := true
}

action editLocally {
  require remoteReady
  localEdit := true
}

action deliverRetry {
  require reopened
  triedRecovery := true
  graphStored := graphStored || reserved
}

action commitBinding {
  require graphStored
  bindingStored := true
}

action flushEdit {
  require bindingStored && localEdit
  sentEdit := true
}

safety [a_delivered_retry_can_restore_the_graph] !triedRecovery || graphStored
safety [an_edit_requires_a_confirmed_binding] !sentEdit || (bindingStored && remoteReady)

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { durableCreation := false } (sequential := true)

#model_check interpreted {} { durableCreation := true } (sequential := true)

end EmptyGraphCreation
