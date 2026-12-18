import Veil

/- The server committed an upload. Receipt of an inline echo and its
   application are separate steps. For a deferred echo, the pull
   begins its own deadline when dispatched. -/
veil module InlineUploadDeadline

immutable individual clearOnReceipt : Bool
individual accepted : Bool
individual uploadPending : Bool
individual pullPending : Bool
individual applied : Bool
individual timedOut : Bool

after_init {
  accepted := false
  uploadPending := true
  pullPending := false
  applied := false
  timedOut := false
}

action receiveInlineEcho {
  require !accepted && !timedOut
  accepted := true
  if clearOnReceipt then {
    uploadPending := false
  }
}

action requestMissingJournal {
  require !applied && !pullPending && !timedOut
  accepted := true
  uploadPending := false
  pullPending := true
}

action applyReceipt {
  require accepted && !applied && !timedOut
  applied := true
  uploadPending := false
  pullPending := false
}

action expire {
  require uploadPending || pullPending
  timedOut := true
}

safety [unapplied_acceptance_keeps_recovery]
  !accepted || applied || timedOut || uploadPending || pullPending

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { clearOnReceipt := true } (sequential := true)

#model_check interpreted {} { clearOnReceipt := false } (sequential := true)

end InlineUploadDeadline
