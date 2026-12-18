import Veil

/- The confirmed copy preserves an expired page for a journal restore.
   A fresh create by title may reuse a recent recycle entry. Once it
   expires, a fresh create must allocate a different identity. -/
veil module RecycleNameRetention

immutable individual hideExpiredNames : Bool

individual expired : Bool
individual originalRecycled : Bool
individual replacementExists : Bool
individual journalRestoredOriginal : Bool

after_init {
  expired := false
  originalRecycled := true
  replacementExists := false
  journalRestoredOriginal := false
}

action expire {
  require originalRecycled && !expired
  expired := true
}

action createByName {
  require originalRecycled && !replacementExists
  replacementExists := expired && hideExpiredNames
  originalRecycled := replacementExists
}

action replayRestoreByIdentity {
  require originalRecycled
  originalRecycled := false
  journalRestoredOriginal := true
}

safety [expired_original_stays_recycled_until_an_identity_restore]
  !expired || originalRecycled || journalRestoredOriginal

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { hideExpiredNames := false } (sequential := true)

#model_check interpreted {} { hideExpiredNames := true } (sequential := true)

end RecycleNameRetention
