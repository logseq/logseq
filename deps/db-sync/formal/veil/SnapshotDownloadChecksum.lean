import Veil

/- Two journal positions with distinct digests suffice to explore a stale
   metadata reply and a well-framed stream carrying the wrong graph. -/
veil module SnapshotDownloadChecksum

immutable individual verifyDigest : Bool
immutable individual useStreamHead : Bool

individual serverHead : Bool
individual haveMetadata : Bool
individual metadataHead : Bool
individual haveStream : Bool
individual streamHead : Bool
individual installed : Bool
individual clientHead : Bool
individual clientGraph : Bool
individual outboxPending : Bool

after_init {
  serverHead := false
  haveMetadata := false
  metadataHead := false
  haveStream := false
  streamHead := false
  installed := false
  clientHead := false
  clientGraph := false
  outboxPending := true
}

action readMetadata {
  require !haveMetadata
  haveMetadata := true
  metadataHead := serverHead
}

action acceptServerEdit {
  serverHead := true
}

action openStream {
  require haveMetadata && !haveStream
  haveStream := true
  streamHead := serverHead
}

action install (rebuilt : Bool) {
  require haveStream && !installed
  require !verifyDigest || rebuilt == streamHead
  installed := true
  clientHead := if useStreamHead then streamHead else metadataHead
  clientGraph := rebuilt
  outboxPending := false
}

safety [installed_graph_covers_its_cursor]
  !installed || (clientHead == streamHead && clientGraph == streamHead)
safety [uninstalled_snapshot_preserves_outbox]
  installed || outboxPending

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { verifyDigest := false, useStreamHead := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { verifyDigest := true, useStreamHead := false } (sequential := true)

#model_check interpreted {} { verifyDigest := true, useStreamHead := true } (sequential := true)

end SnapshotDownloadChecksum
