import Veil

/- Check with Veil v4.35.0 via `lake env lean SnapshotPublicationRecovery.lean`.
   A complete SQLite snapshot can survive the request being interrupted
   before the D1 update or after it commits without a response. -/
veil module SnapshotPublicationRecovery

immutable individual recordIntent : Bool

individual verified : Bool
individual intent : Bool
individual publishing : Bool
individual indexReady : Bool
individual syncReady : Bool

after_init {
  verified := false
  intent := false
  publishing := false
  indexReady := false
  syncReady := false
}

action finishValidation {
  require !verified
  verified := true
  intent := recordIntent
  publishing := true
}

action updateIndex {
  require publishing
  indexReady := true
}

action stopRequest {
  require publishing
  publishing := false
}

action resumeOnSync {
  require intent && !publishing
  publishing := true
}

action acknowledgeIndex {
  require publishing && indexReady
  publishing := false
  intent := false
  syncReady := true
}

safety [verified_upload_can_resume] !verified || publishing || syncReady || intent
safety [sync_ready_requires_both_writes] !syncReady || (verified && indexReady)

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { recordIntent := false } (sequential := true)

#model_check interpreted {} { recordIntent := true } (sequential := true)

end SnapshotPublicationRecovery
