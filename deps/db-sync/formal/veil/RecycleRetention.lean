import Veil

/- A replica advances its confirmed cursor only through the journal. A
   second device can restore a recycled block while this replica is offline. -/
veil module RecycleRetention

immutable individual purgesConfirmed : Bool

individual expired : Bool
individual clientHasBlock : Bool
individual serverRestored : Bool
individual replayedRestore : Bool
individual missingOnReplay : Bool

after_init {
  expired := false
  clientHasBlock := true
  serverRestored := false
  replayedRestore := false
  missingOnReplay := false
}

action expireInLocalRecycle {
  require !expired && !replayedRestore
  expired := true
  clientHasBlock := !purgesConfirmed
}

action acceptOfflineRestore {
  serverRestored := true
}

action replayRestore {
  require serverRestored && !replayedRestore
  replayedRestore := true
  missingOnReplay := !clientHasBlock
}

safety [restore_lookup_resolves] !missingOnReplay

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { purgesConfirmed := true } (sequential := true)

#model_check interpreted {} { purgesConfirmed := false } (sequential := true)

end RecycleRetention
