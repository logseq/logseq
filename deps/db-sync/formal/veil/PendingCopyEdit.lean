import Veil

/- A recovered paste or template creates a copy. A later edit of that
   copy also refers to a remotely deleted block. The scratch graph for
   semantic rebase can see the copy only after journal application. -/
veil module PendingCopyEdit

immutable individual waitForCreate : Bool
individual creatorPending : Bool
individual editPending : Bool
individual deleted : Bool
individual prepared : Bool
individual serverHasCopy : Bool
individual confirmedHasCopy : Bool
individual editApplied : Bool

after_init {
  creatorPending := false
  editPending := false
  deleted := false
  prepared := false
  serverHasCopy := false
  confirmedHasCopy := false
  editApplied := false
}

action createOffline {
  require !creatorPending && !serverHasCopy
  creatorPending := true
}

action editOffline {
  require creatorPending && !deleted
  editPending := true
}

action deleteReferencedBlock {
  require editPending && !deleted
  deleted := true
}

action prepareRecoveredCreate {
  require creatorPending && deleted && !prepared
  prepared := true
  editPending := editPending && waitForCreate
}

action acceptCreate {
  require prepared && !serverHasCopy
  serverHasCopy := true
}

action applyCreateReceipt {
  require serverHasCopy && !confirmedHasCopy
  creatorPending := false
  confirmedHasCopy := true
}

action rebaseAndApplyEdit {
  require confirmedHasCopy && editPending
  editPending := false
  editApplied := true
}

safety [the_linked_edit_is_preserved] !deleted || editPending || editApplied
safety [the_edit_uses_a_confirmed_copy] !editApplied || confirmedHasCopy

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { waitForCreate := false } (sequential := true)

#model_check interpreted {} { waitForCreate := true } (sequential := true)

end PendingCopyEdit
