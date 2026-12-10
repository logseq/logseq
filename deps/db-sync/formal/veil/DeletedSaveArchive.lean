import Veil

/- A timestamp fragment has a journal receipt, while the save's title
   is still in the outbox. Catch-up applies deletion of both the saved
   block and the paste target. A successful rebase commits the failed
   save and the uploadable paste in one client-ops transaction. -/
veil module DeletedSaveArchive

immutable individual keepIndependentPaste : Bool

individual timestampCovered : Bool
individual savedBlockDeleted : Bool
individual targetDeleted : Bool
individual prepared : Bool
individual resolved : Bool
individual titlePending : Bool
individual titleArchived : Bool
individual pastePending : Bool
individual pasted : Bool

after_init {
  timestampCovered := false
  savedBlockDeleted := false
  targetDeleted := false
  prepared := false
  resolved := false
  titlePending := true
  titleArchived := false
  pastePending := true
  pasted := false
}

action coverTimestampReceipt {
  require !timestampCovered
  timestampCovered := true
}

action applyDeletedBlocks {
  require timestampCovered && !savedBlockDeleted
  savedBlockDeleted := true
  targetDeleted := true
}

action prepare {
  require timestampCovered && savedBlockDeleted && targetDeleted && !prepared && !resolved
  prepared := true
}

action reopen {
  require prepared || resolved
  prepared := false
}

action commitRebase {
  require prepared && !resolved
  prepared := false
  resolved := true
  titlePending := false
  titleArchived := true
  pastePending := keepIndependentPaste
}

action uploadPaste {
  require resolved && pastePending && !pasted
  pastePending := false
  pasted := true
}

safety [unconfirmed_text_survives_preparation_and_restart] titlePending || titleArchived
safety [the_paste_remains_pending_until_it_uploads] pastePending || pasted
safety [split_commit_removes_the_title_from_upload] resolved → (titleArchived && !titlePending)

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { keepIndependentPaste := false } (sequential := true)

#model_check interpreted {} { keepIndependentPaste := true } (sequential := true)

end DeletedSaveArchive
