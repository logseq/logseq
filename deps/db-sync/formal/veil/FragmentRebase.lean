import Veil

/- The first fragment saves a title. The pending tail pastes into an
   empty target. Journal catch-up sees both a later title and deletion
   of the paste target. Rebasing must keep the paste without saving a
   title whose own fragment is already covered. -/
veil module FragmentRebase

immutable individual protectSettledFields : Bool

individual attempted : Bool
individual accepted : Bool
individual connected : Bool
individual covered : Bool
individual receipt : Bool
individual laterTitle : Bool
individual targetDeleted : Bool
individual rebased : Bool
individual pendingTitle : Bool
individual pasted : Bool
individual overwritten : Bool

after_init {
  attempted := false
  accepted := false
  connected := true
  covered := false
  receipt := false
  laterTitle := false
  targetDeleted := false
  rebased := false
  pendingTitle := true
  pasted := false
  overwritten := false
}

action sendFragment {
  require connected && !attempted
  attempted := true
}

action commitFragment {
  require attempted && !accepted && !targetDeleted
  accepted := true
}

action disconnect {
  require attempted && connected && !covered
  connected := false
}

action editTitle {
  require !connected && !laterTitle
  laterTitle := true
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
  pendingTitle := !protectSettledFields || !receipt
}

action uploadTail {
  require rebased && !pasted
  pasted := true
  overwritten := pendingTitle && receipt && laterTitle
}

safety [the_tail_never_overwrites_a_later_title_after_its_receipt] !overwritten
safety [an_unconfirmed_title_remains_uploadable_with_the_paste] (rebased && !receipt) → pendingTitle

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { protectSettledFields := false } (sequential := true)

#model_check interpreted {} { protectSettledFields := true } (sequential := true)

end FragmentRebase
