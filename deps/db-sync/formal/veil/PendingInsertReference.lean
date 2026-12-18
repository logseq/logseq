import Veil

/- The parent and page have already been resolved when the upload is
   prepared. A separate block mentioned in the title can be deleted. -/
veil module PendingInsertReference

immutable individual requireReference : Bool

individual queued : Bool
individual referenceLive : Bool
individual locationLive : Bool
individual prepared : Bool
individual locationAtPrepare : Bool
individual referenceAtPrepare : Bool
individual sendsNote : Bool
individual sendsReference : Bool

after_init {
  queued := false
  referenceLive := true
  locationLive := true
  prepared := false
  locationAtPrepare := false
  referenceAtPrepare := false
  sendsNote := false
  sendsReference := false
}

action insertOffline {
  require !queued && referenceLive && locationLive
  queued := true
}

action deleteReferencedBlock {
  referenceLive := false
}

action deleteLocation {
  locationLive := false
}

action prepareUpload {
  require queued && !prepared
  prepared := true
  locationAtPrepare := locationLive
  referenceAtPrepare := referenceLive
  sendsNote := locationLive && (!requireReference || referenceLive)
  sendsReference := locationLive && referenceLive
}

safety [valid_location_preserves_the_note]
  !(prepared && locationAtPrepare) || sendsNote
safety [upload_requires_live_dependencies]
  (!sendsNote || locationAtPrepare) && (!sendsReference || referenceAtPrepare)

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { requireReference := true } (sequential := true)

#model_check interpreted {} { requireReference := false } (sequential := true)

end PendingInsertReference
