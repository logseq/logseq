import Veil

/- A graph can be reserved and partially uploaded before the client creates
   a finalization receipt. Restart must permit staging again on that graph. -/
veil module SnapshotStagingRecovery

immutable individual canRestage : Bool

individual reserved : Bool
individual incomplete : Bool
individual restarted : Bool
individual recoveryAttempted : Bool
individual published : Bool
individual localEditQueued : Bool

after_init {
  reserved := false
  incomplete := false
  restarted := false
  recoveryAttempted := false
  published := false
  localEditQueued := false
}

action reserveGraph {
  require !reserved
  reserved := true
}

action dropAfterFirstBatch {
  require reserved && !published && !restarted
  incomplete := true
}

action makeLocalEdit {
  require reserved
  localEditQueued := true
}

action reopenClient {
  require incomplete
  restarted := true
}

action recoverWithDelivery {
  require restarted
  recoveryAttempted := true
  incomplete := incomplete && !canRestage
  published := published || canRestage
}

safety [reopen_can_publish_the_reserved_graph] !recoveryAttempted || (reserved && published && !incomplete)

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { canRestage := false } (sequential := true)

#model_check interpreted {} { canRestage := true } (sequential := true)

end SnapshotStagingRecovery
