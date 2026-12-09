import Veil

/- Run with Veil v4.35.0 via `lake env lean UploadRejection.lean`.
   A large edit can already have a committed fragment when the server
   rejects a later fragment under its distinct wire ID. -/
veil module UploadRejection

immutable individual resolveFragmentId : Bool

individual prefixCommitted : Bool
individual pending : Bool
individual uploading : Bool
individual terminalReject : Bool
individual retryableReject : Bool

after_init {
  prefixCommitted := false
  pending := true
  uploading := false
  terminalReject := false
  retryableReject := false
}

action commitPrefix {
  require !prefixCommitted
  prefixCommitted := true
}

action sendFragment {
  require prefixCommitted && pending && !uploading
  uploading := true
  retryableReject := false
}

action permanentlyRejectFragment {
  require uploading
  terminalReject := true
  uploading := false
  if resolveFragmentId then {
    pending := false
  }
}

action temporarilyRejectFragment {
  require uploading
  retryableReject := true
  uploading := false
}

safety [terminal_reject_settles_edit] !terminalReject || !pending
safety [temporary_reject_preserves_edit] !retryableReject || pending
safety [reject_preserves_committed_prefix] !(terminalReject || retryableReject) || prefixCommitted

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { resolveFragmentId := false } (sequential := true)

#model_check interpreted {} { resolveFragmentId := true } (sequential := true)

end UploadRejection
