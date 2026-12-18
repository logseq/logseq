import Veil

/- A download checks the graph and asset at write admission. Browser
   storage can complete that write later, so reopening the same path
   must wait for an admitted write, independent of outstanding HTTP. -/
veil module AssetDownloadTarget

immutable individual checkTarget : Bool
immutable individual waitForWrite : Bool

individual currentGraph : Bool
individual openGraph : Bool
individual replacing : Bool
individual assetExists : Bool
individual downloading : Bool
individual downloadGraph : Bool
individual received : Bool
individual checksumMatches : Bool
individual writing : Bool
individual invalidAdmission : Bool
individual wroteIntoReplacement : Bool

after_init {
  currentGraph := false
  openGraph := true
  replacing := false
  assetExists := true
  downloading := false
  downloadGraph := false
  received := false
  checksumMatches := false
  writing := false
  invalidAdmission := false
  wroteIntoReplacement := false
}

action startDownload {
  require openGraph && assetExists && !downloading
  downloading := true
  received := false
  downloadGraph := currentGraph
}

action receiveResponse (bodyVerified : Bool) {
  require downloading && !received
  received := true
  checksumMatches := bodyVerified
}

action removeAsset {
  require openGraph && assetExists
  assetExists := false
}

action closeGraph {
  require openGraph && !currentGraph
  openGraph := false
  replacing := true
}

action openReplacement (replacementHasAsset : Bool) {
  require replacing && (!waitForWrite || !writing)
  currentGraph := true
  openGraph := true
  assetExists := replacementHasAsset
  replacing := false
}

action admitWrite {
  require received && downloading && !writing
  let valid := openGraph && downloadGraph == currentGraph && assetExists && checksumMatches
  require if checkTarget then valid else !openGraph || !assetExists || checksumMatches
  invalidAdmission := invalidAdmission || !valid
  writing := true
}

action abandonDownload {
  require received && downloading && !writing
  downloading := false
}

action finishWrite {
  require writing
  wroteIntoReplacement := wroteIntoReplacement || downloadGraph != currentGraph
  writing := false
  downloading := false
}

safety [a_write_requires_the_current_asset] !invalidAdmission
safety [a_late_write_stays_on_its_original_graph] !wroteIntoReplacement

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { checkTarget := false, waitForWrite := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { checkTarget := true, waitForWrite := false } (sequential := true)

#model_check interpreted {} { checkTarget := true, waitForWrite := true } (sequential := true)

end AssetDownloadTarget
