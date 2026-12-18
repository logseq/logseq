import Veil

/- A recovered paste or template creates a copy. A later edit of that
   copy also refers to a remotely deleted block. The scratch graph for
   semantic rebase can see the copy only after journal application.
   A split upload can first accept a fragment that does not create
   the copy, and the client can reopen before applying its receipt. -/
veil module PendingCopyEdit

immutable individual waitForCreate : Bool
immutable individual splitCreate : Bool
immutable individual recreateDeletedRef : Bool
individual connected : Bool
individual creatorPending : Bool
individual editPending : Bool
individual deleted : Bool
individual prepared : Bool
individual prefixAccepted : Bool
individual prefixConfirmed : Bool
individual serverHasCopy : Bool
individual confirmedHasCopy : Bool
individual editApplied : Bool
individual deletedRefRevived : Bool

after_init {
  connected := true
  creatorPending := false
  editPending := false
  deleted := false
  prepared := false
  prefixAccepted := false
  prefixConfirmed := false
  serverHasCopy := false
  confirmedHasCopy := false
  editApplied := false
  deletedRefRevived := false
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
  require connected && creatorPending && deleted && !prepared && !serverHasCopy
  require prefixAccepted == prefixConfirmed
  prepared := true
  editPending := editPending && waitForCreate
}

action acceptEarlierFragment {
  require connected && splitCreate && prepared && !prefixAccepted
  prepared := false
  prefixAccepted := true
}

action applyEarlierReceipt {
  require connected && prefixAccepted && !prefixConfirmed
  prefixConfirmed := true
}

action acceptCreate {
  require connected && prepared && (!splitCreate || prefixConfirmed)
  prepared := false
  serverHasCopy := true
}

action applyCreateReceipt {
  require connected && serverHasCopy && !confirmedHasCopy
  creatorPending := false
  confirmedHasCopy := true
}

action rebaseAndApplyEdit {
  require connected && confirmedHasCopy && editPending
  editPending := false
  editApplied := true
  deletedRefRevived := recreateDeletedRef
}

action disconnect {
  require connected
  connected := false
  prepared := false
}

action reconnect {
  require !connected
  connected := true
}

safety [the_linked_edit_is_preserved] !deleted || editPending || editApplied
safety [an_earlier_receipt_keeps_the_creation_pending] !prefixConfirmed || confirmedHasCopy || creatorPending
safety [confirming_the_copy_requires_its_journal_row] !confirmedHasCopy || serverHasCopy
safety [the_edit_uses_a_confirmed_copy] !editApplied || confirmedHasCopy
safety [a_rewritten_link_does_not_revive_its_deleted_block] !deletedRefRevived

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { waitForCreate := false, splitCreate := false, recreateDeletedRef := false } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { waitForCreate := true, splitCreate := false, recreateDeletedRef := true } (sequential := true)

#model_check interpreted {} { waitForCreate := true, splitCreate := false, recreateDeletedRef := false } (sequential := true)

#model_check interpreted {} { waitForCreate := true, splitCreate := true, recreateDeletedRef := false } (sequential := true)

end PendingCopyEdit
