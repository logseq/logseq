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

individual graph : Bool
individual version : Bool
individual pending : Bool
individual metadata : Bool
individual uploading : Bool
individual sentGraph : Bool
individual sentVersion : Bool
individual foreignWrite : Bool
individual downloading : Bool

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

action finishUpload {
  require uploading
  let accept := pending && (!requireRow || sentVersion == version) && (!requireGraph || sentGraph == graph)
  foreignWrite := foreignWrite || (accept && sentGraph != graph)
  metadata := if accept then sentVersion else metadata
  pending := pending && !accept
  uploading := false
}

action startDownload {
  require !downloading
  downloading := true
}

action finishDownload {
  require downloading
  pending := pending && !downloadAcknowledgesUpload
  downloading := false
}

safety [keeps_newer_operation] pending || metadata == version
safety [only_confirms_on_own_graph] !foreignWrite

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { requireRow := false, requireGraph := true, downloadAcknowledgesUpload := false }
  (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { requireRow := true, requireGraph := false, downloadAcknowledgesUpload := false }
  (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { requireRow := true, requireGraph := true, downloadAcknowledgesUpload := true }
  (sequential := true)

#model_check interpreted {} { requireRow := true, requireGraph := true, downloadAcknowledgesUpload := false }
  (sequential := true)

end AssetUpload
