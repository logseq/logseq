import Veil

/- A snapshot pins a journal prefix. The graph transaction installs its
   contents and receipts together. The separate client-ops transaction
   settles those receipts before the graph can reopen at its new cursor. -/
veil module SnapshotRepairOutbox

immutable individual discardOutbox : Bool
immutable individual useReceipts : Bool
immutable individual bindReceiptsToSnapshot : Bool
individual accepted : Bool
individual newerValue : Bool
individual pinned : Bool
individual pinnedAccepted : Bool
individual graphCommitted : Bool
individual receiptRecorded : Bool
individual clientOpsCommitted : Bool
individual reopened : Bool
individual crashed : Bool
individual caughtUp : Bool
individual uploadPending : Bool
individual unsentPending : Bool
individual newerValueOverwritten : Bool
individual retirementWithoutCoverage : Bool

after_init {
  accepted := false
  newerValue := false
  pinned := false
  pinnedAccepted := false
  graphCommitted := false
  receiptRecorded := false
  clientOpsCommitted := false
  reopened := false
  crashed := false
  caughtUp := false
  uploadPending := true
  unsentPending := true
  newerValueOverwritten := false
  retirementWithoutCoverage := false
}

action acceptUploadAndLoseReply {
  require !accepted && !caughtUp
  accepted := true
}

action acceptNewerEdit {
  require accepted
  newerValue := true
}

action pinSnapshot {
  require !pinned
  pinned := true
  pinnedAccepted := accepted
}

action installGraph {
  require pinned && !graphCommitted
  graphCommitted := true
  receiptRecorded := useReceipts && (if bindReceiptsToSnapshot then pinnedAccepted else accepted)
}

action crashDuringInstall {
  require graphCommitted && !reopened && !crashed
  crashed := true
}

action installClientOps {
  require graphCommitted && !clientOpsCommitted
  clientOpsCommitted := true
  unsentPending := !discardOutbox
  uploadPending := !discardOutbox && !receiptRecorded
  retirementWithoutCoverage := !pinnedAccepted && !uploadPending
}

action reopen {
  require clientOpsCommitted
  reopened := true
}

action replayTail {
  require reopened && !caughtUp
  caughtUp := true
  if accepted && !pinnedAccepted then
    uploadPending := false
}

action sendPendingUpload {
  require caughtUp && uploadPending
  uploadPending := false
  newerValueOverwritten := newerValue
}

safety [unsent_edits_stay_pending] unsentPending
safety [superseded_upload_cannot_overwrite_a_newer_edit] !newerValueOverwritten
safety [retirement_requires_snapshot_coverage] !retirementWithoutCoverage
safety [reopened_cursor_requires_the_client_ops_commit] !reopened || clientOpsCommitted

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { discardOutbox := true, useReceipts := false, bindReceiptsToSnapshot := false } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { discardOutbox := false, useReceipts := false, bindReceiptsToSnapshot := false } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { discardOutbox := false, useReceipts := true, bindReceiptsToSnapshot := false } (sequential := true)

#model_check interpreted {} { discardOutbox := false, useReceipts := true, bindReceiptsToSnapshot := true } (sequential := true)

end SnapshotRepairOutbox
