import Veil

/- A browser's graph list can predate a graph created on the same origin.
   The normal cloud download has permission to create a local graph. -/
veil module SnapshotDownloadTarget

immutable individual requireFreshTarget : Bool
immutable individual verifyOpenedTarget : Bool
individual localGraphExists : Bool
individual localEditsExist : Bool
individual downloading : Bool
individual readyToInstall : Bool
individual installed : Bool
individual lostLocalEdits : Bool

after_init {
  localGraphExists := false
  localEditsExist := false
  downloading := false
  readyToInstall := false
  installed := false
  lostLocalEdits := false
}

action startDownload {
  require !installed && !downloading
  require !requireFreshTarget || !localGraphExists
  downloading := true
}

action createAndEditLocalGraph {
  require !localGraphExists
  localGraphExists := true
  localEditsExist := true
}

action checkTargetAfterTransfer {
  require downloading && !readyToInstall
  require !requireFreshTarget || !localGraphExists
  readyToInstall := true
}

action install {
  require readyToInstall && !installed
  require !verifyOpenedTarget || !localGraphExists
  lostLocalEdits := localEditsExist
  localEditsExist := false
  localGraphExists := true
  downloading := false
  installed := true
}

safety [ordinary_download_preserves_existing_local_edits] !lostLocalEdits

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} {
  requireFreshTarget := false, verifyOpenedTarget := false
} (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} {
  requireFreshTarget := true, verifyOpenedTarget := false
} (sequential := true)

#model_check interpreted {} {
  requireFreshTarget := true, verifyOpenedTarget := true
} (sequential := true)

end SnapshotDownloadTarget
