import Veil

/- A sibling move targets a block under a parent on another page. The
   server deletes both anchors. Reopen clears the in-memory graph from
   before the deletion, while the source and destination page can survive. -/
veil module PendingMovePlacement

immutable individual rememberAncestor : Bool
individual queued : Bool
individual destinationDeleted : Bool
individual beforeImage : Bool
individual ancestorRecorded : Bool
individual sourceLive : Bool
individual pageLive : Bool
individual prepared : Bool
individual sendsMove : Bool

after_init {
  queued := false
  destinationDeleted := false
  beforeImage := false
  ancestorRecorded := false
  sourceLive := true
  pageLive := true
  prepared := false
  sendsMove := false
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
  sendsMove := sourceLive && pageLive && (beforeImage || ancestorRecorded)
}

safety [a_live_destination_survives_reopen] !(prepared && sourceLive && pageLive) || sendsMove
safety [move_keeps_both_dependencies_live] !sendsMove || (sourceLive && pageLive)

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { rememberAncestor := false } (sequential := true)

#model_check interpreted {} { rememberAncestor := true } (sequential := true)

end PendingMovePlacement
