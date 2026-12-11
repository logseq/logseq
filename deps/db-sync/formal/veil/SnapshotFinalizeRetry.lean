import Veil

/- A client can persist its publication intent and then go offline before
   sending it. The empty final request is repeatable once all rows are staged. -/
veil module SnapshotFinalizeRetry

immutable individual retryFinalization : Bool

individual staged : Bool
individual intent : Bool
individual restarted : Bool
individual online : Bool
individual attemptedRecovery : Bool
individual published : Bool
individual settled : Bool

after_init {
  staged := false
  intent := false
  restarted := false
  online := false
  attemptedRecovery := false
  published := false
  settled := false
}

action stageRows {
  require !staged
  staged := true
}

action recordIntent {
  require staged && !intent
  intent := true
}

action receiveOriginalFinal {
  require intent && !restarted
  published := true
}

action reopenAfterDisconnect {
  require intent && !restarted
  restarted := true
}

action restoreNetwork {
  require restarted
  online := true
}

action recoverWithDelivery {
  require online
  if retryFinalization && intent && !published then {
    published := true
  }
  settled := intent && published
  attemptedRecovery := true
}

safety [publication_requires_staged_rows] !published || staged
safety [settlement_requires_publication] !settled || published
safety [online_recovery_can_finish] !attemptedRecovery || settled

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { retryFinalization := false } (sequential := true)

#model_check interpreted {} { retryFinalization := true } (sequential := true)

end SnapshotFinalizeRetry
