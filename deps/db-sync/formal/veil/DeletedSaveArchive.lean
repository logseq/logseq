import Veil

/- The title remains pending when catch-up deletes the saved block and
   the paste target. A timestamp receipt is optional. Earlier replayed
   operations may create the save target again. If the target remains
   absent, rebase commits the failed save and the independent paste in
   one client-ops transaction. -/
veil module DeletedSaveArchive

immutable individual keepIndependentPaste : Bool
immutable individual requireTimestampReceipt : Bool

individual timestampCovered : Bool
individual savedBlockDeleted : Bool
individual targetDeleted : Bool
individual prepared : Bool
individual replayTargetExists : Bool
individual resolved : Bool
individual titlePending : Bool
individual titleArchived : Bool
individual titleUploaded : Bool
individual pastePending : Bool
individual pasted : Bool

after_init {
  timestampCovered := false
  savedBlockDeleted := false
  targetDeleted := false
  prepared := false
  replayTargetExists := false
  resolved := false
  titlePending := true
  titleArchived := false
  titleUploaded := false
  pastePending := true
  pasted := false
}

action coverTimestampReceipt {
  require !timestampCovered && !savedBlockDeleted
  timestampCovered := true
}

action applyDeletedBlocks {
  require !savedBlockDeleted
  savedBlockDeleted := true
  targetDeleted := true
}

action prepare (earlierOperationCreatedTarget : Bool) {
  require savedBlockDeleted && targetDeleted && !prepared && !resolved
  prepared := true
  replayTargetExists := earlierOperationCreatedTarget
}

action reopen {
  require prepared || resolved
  prepared := false
}

action commitRebase {
  require prepared && !resolved
  prepared := false
  resolved := true
  titlePending := replayTargetExists
  titleArchived := !replayTargetExists
  pastePending := replayTargetExists ||
    (keepIndependentPaste && (!requireTimestampReceipt || timestampCovered))
}

action uploadPaste {
  require resolved && pastePending && !pasted
  pastePending := false
  pasted := true
  titleUploaded := titlePending
  titlePending := false
}

safety [unconfirmed_text_survives_preparation_and_restart] titlePending || titleArchived || titleUploaded
safety [the_paste_remains_pending_until_it_uploads] pastePending || pasted
safety [split_commit_removes_the_title_from_upload]
  (resolved && !replayTargetExists) → (titleArchived && !titlePending && !titleUploaded)
safety [a_recreated_target_keeps_its_save] (resolved && replayTargetExists) → !titleArchived

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { keepIndependentPaste := false, requireTimestampReceipt := false } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { keepIndependentPaste := true, requireTimestampReceipt := true } (sequential := true)

#model_check interpreted {} { keepIndependentPaste := true, requireTimestampReceipt := false } (sequential := true)

end DeletedSaveArchive
