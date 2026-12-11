import Veil

/- A sibling move targets a block under a parent on another page. The
   server deletes both anchors. Reopen clears the in-memory graph from
   before the deletion. If the sibling moved before it was deleted, the
   before-image points to a different page than the one in the outbox. -/
veil module PendingMovePlacement

immutable individual rememberAncestor : Bool
immutable individual preferRecordedAncestor : Bool
individual queued : Bool
individual destinationDeleted : Bool
individual siblingRelocated : Bool
individual beforeImage : Bool
individual ancestorRecorded : Bool
individual sourceLive : Bool
individual pageLive : Bool
individual prepared : Bool
individual sendsMove : Bool
individual landedOnOtherPage : Bool

after_init {
  queued := false
  destinationDeleted := false
  siblingRelocated := false
  beforeImage := false
  ancestorRecorded := false
  sourceLive := true
  pageLive := true
  prepared := false
  sendsMove := false
  landedOnOtherPage := false
}

action moveBesideSibling {
  require !queued && !destinationDeleted && sourceLive && pageLive
  queued := true
  ancestorRecorded := rememberAncestor
}

action applyRemoteDeletion {
  require queued && !destinationDeleted
  destinationDeleted := true
  beforeImage := true
}

action remotelyRelocateSibling {
  require queued && !destinationDeleted && !siblingRelocated
  siblingRelocated := true
}

action reopen {
  require !prepared && beforeImage
  beforeImage := false
}

action deleteSource {
  require !prepared
  sourceLive := false
}

action deleteDestinationPage {
  require !prepared
  pageLive := false
}

action prepareMove {
  require queued && destinationDeleted && !prepared
  prepared := true
  landedOnOtherPage := sourceLive && beforeImage && siblingRelocated
    && !(ancestorRecorded && preferRecordedAncestor)
  sendsMove := landedOnOtherPage || (sourceLive && pageLive && (beforeImage || ancestorRecorded))
}

safety [a_live_destination_survives_reopen] !(prepared && sourceLive && pageLive) || sendsMove
safety [move_keeps_both_dependencies_live] !sendsMove || (sourceLive && (landedOnOtherPage || pageLive))
safety [a_recorded_move_stays_on_its_intended_page] !ancestorRecorded || !landedOnOtherPage

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { rememberAncestor := false, preferRecordedAncestor := false } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { rememberAncestor := true, preferRecordedAncestor := false } (sequential := true)

#model_check interpreted {} { rememberAncestor := true, preferRecordedAncestor := true } (sequential := true)

end PendingMovePlacement
