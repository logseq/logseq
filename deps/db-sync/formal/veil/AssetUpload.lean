import Veil

/- Run with Veil v4.35.0 via `lake env lean AssetUpload.lean` from a built Veil
   checkout containing a copy of this file.

   The asset queue keeps one row per UUID. A worker reads it before sending an
   upload, and confirms the operation only after the HTTP response. The row
   version may change during that interval. A new graph can also reuse a row ID. -/
veil module AssetUpload

immutable individual requireRow : Bool
immutable individual requireGraph : Bool
immutable individual downloadAcknowledgesUpload : Bool
immutable individual requireChecksum : Bool
immutable individual requireDownloadChecksum : Bool

individual graph : Bool
individual version : Bool
individual pending : Bool
individual metadata : Bool
individual uploading : Bool
individual sentGraph : Bool
individual sentVersion : Bool
individual foreignWrite : Bool
individual downloading : Bool
individual downloadVersion : Bool
individual staleDownload : Bool
individual sent : Bool
individual mismatchedBody : Bool

after_init {
  graph := false
  version := false
  pending := true
  metadata := false
  uploading := false
  sentGraph := false
  sentVersion := false
  foreignWrite := false
  downloading := false
  downloadVersion := false
  staleDownload := false
  sent := false
  mismatchedBody := false
}

action startUpload {
  require pending && !uploading
  sentGraph := graph
  sentVersion := version
  uploading := true
}

action updateAsset {
  require !version
  version := true
  pending := true
}

action replaceGraph {
  require !graph
  graph := true
  version := false
  metadata := false
  pending := true
}

action sendBody {
  require uploading && !sent
  let valid := !requireChecksum || sentVersion == version
  mismatchedBody := mismatchedBody || (valid && sentVersion != version)
  sent := valid
  uploading := valid
}

action finishUpload {
  require uploading && sent
  let accept := pending && (!requireRow || sentVersion == version) && (!requireGraph || sentGraph == graph)
  foreignWrite := foreignWrite || (accept && sentGraph != graph)
  metadata := if accept then sentVersion else metadata
  pending := pending && !accept
  uploading := false
  sent := false
}

action startDownload {
  require !downloading
  downloadVersion := version
  downloading := true
}

action finishDownload {
  require downloading
  let valid := !requireDownloadChecksum || downloadVersion == version
  staleDownload := staleDownload || (valid && downloadVersion != version)
  pending := pending && !(valid && downloadAcknowledgesUpload)
  downloading := false
}

safety [keeps_newer_operation] pending || metadata == version
safety [only_confirms_on_own_graph] !foreignWrite
safety [bytes_match_declared_checksum] !mismatchedBody
safety [download_matches_current_checksum] !staleDownload

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {}
  { requireRow := false, requireGraph := true, downloadAcknowledgesUpload := false, requireChecksum := true
    requireDownloadChecksum := true }
  (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {}
  { requireRow := true, requireGraph := false, downloadAcknowledgesUpload := false, requireChecksum := true
    requireDownloadChecksum := true }
  (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {}
  { requireRow := true, requireGraph := true, downloadAcknowledgesUpload := true, requireChecksum := true
    requireDownloadChecksum := true }
  (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {}
  { requireRow := true, requireGraph := true, downloadAcknowledgesUpload := false, requireChecksum := false
    requireDownloadChecksum := true }
  (sequential := true)

#model_check interpreted {}
  { requireRow := true, requireGraph := true, downloadAcknowledgesUpload := false, requireChecksum := true
    requireDownloadChecksum := true }
  (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {}
  { requireRow := true, requireGraph := true, downloadAcknowledgesUpload := false, requireChecksum := true
    requireDownloadChecksum := false }
  (sequential := true)

end AssetUpload
