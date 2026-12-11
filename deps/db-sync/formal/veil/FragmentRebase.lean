import Veil

/- The first fragment saves a title. The pending tail pastes into an
   empty target. Catch-up sees a later edit or deletion of the saved
   block and deletion of the paste target. The paste can rebase even
   when the block saved by an accepted fragment no longer exists. -/
veil module FragmentRebase

immutable individual protectSettledFields : Bool
immutable individual skipSettledDeletedSave : Bool
immutable individual skipUnsentTimestamp : Bool

individual attempted : Bool
individual accepted : Bool
individual connected : Bool
individual covered : Bool
individual receipt : Bool
individual laterTitle : Bool
individual savedBlockDeleted : Bool
individual targetDeleted : Bool
individual rebased : Bool
individual tailDropped : Bool
individual pendingTitle : Bool
individual pendingTimestamp : Bool
individual pasted : Bool
individual overwritten : Bool

after_init {
  attempted := false
  accepted := false
  connected := true
  covered := false
  receipt := false
  laterTitle := false
  savedBlockDeleted := false
  targetDeleted := false
  rebased := false
  tailDropped := false
  pendingTitle := true
  pendingTimestamp := true
  pasted := false
  overwritten := false
}

action sendFragment (leaveTimestampPending : Bool) {
  require connected && !attempted
  attempted := true
  pendingTimestamp := leaveTimestampPending
}

action commitFragment {
  require attempted && !accepted && !targetDeleted
  accepted := true
}

action disconnect {
  require attempted && connected && !covered
  connected := false
}

action editSavedBlock (delete : Bool) {
  require !connected && !laterTitle
  laterTitle := true
  savedBlockDeleted := delete
}

action deletePasteTarget {
  require !connected && laterTitle && !targetDeleted
  targetDeleted := true
}

action pullAndReopen {
  require !connected && targetDeleted
  connected := true
  covered := true
  receipt := accepted
  pendingTitle := !accepted
}

action resolvePaste {
  require connected && covered && targetDeleted && !rebased
  rebased := true
  tailDropped := savedBlockDeleted &&
    !(skipSettledDeletedSave && receipt && (skipUnsentTimestamp || !pendingTimestamp))
  pendingTitle := !savedBlockDeleted && (!protectSettledFields || !receipt)
}

action uploadTail {
  require rebased && !tailDropped && !pasted
  pasted := true
  overwritten := pendingTitle && receipt && laterTitle
}

safety [the_tail_never_overwrites_a_later_title_after_its_receipt] !overwritten
safety [an_unconfirmed_live_title_remains_uploadable] (rebased && !receipt && !savedBlockDeleted) → pendingTitle
safety [a_deleted_settled_save_leaves_the_independent_paste_uploadable]
  (rebased && receipt && savedBlockDeleted) → !tailDropped
safety [an_unconfirmed_title_on_a_deleted_block_still_needs_the_failure_path]
  (rebased && !receipt && savedBlockDeleted) → tailDropped

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { protectSettledFields := false, skipSettledDeletedSave := true, skipUnsentTimestamp := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { protectSettledFields := true, skipSettledDeletedSave := false, skipUnsentTimestamp := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { protectSettledFields := true, skipSettledDeletedSave := true, skipUnsentTimestamp := false } (sequential := true)

#model_check interpreted {} { protectSettledFields := true, skipSettledDeletedSave := true, skipUnsentTimestamp := true } (sequential := true)

end FragmentRebase
