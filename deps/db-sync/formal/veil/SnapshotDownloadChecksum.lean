import Veil

/- Two journal positions with distinct digests suffice to explore a stale
   metadata reply and a well-framed stream carrying the wrong graph. -/
veil module SnapshotDownloadChecksum

immutable individual verifyDigest : Bool
immutable individual requireStreamHead : Bool

individual serverHead : Bool
individual haveMetadata : Bool
individual metadataHead : Bool
individual haveStream : Bool
individual hasStreamHead : Bool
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
  hasStreamHead := false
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

action openStream (headersPresent : Bool) {
  require haveMetadata && !haveStream
  haveStream := true
  hasStreamHead := headersPresent
  streamHead := serverHead
}

action install (rebuilt : Bool) {
  require haveStream && !installed
  require !requireStreamHead || hasStreamHead
  -- Without position headers, consider an intact snapshot whose metadata is stale.
  require (!verifyDigest && hasStreamHead) || rebuilt == streamHead
  installed := true
  clientHead := if hasStreamHead then streamHead else metadataHead
  clientGraph := rebuilt
  outboxPending := false
}

safety [installed_graph_covers_its_cursor]
  !installed || (clientHead == streamHead && clientGraph == streamHead)
safety [uninstalled_snapshot_preserves_outbox]
  installed || outboxPending

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { verifyDigest := false, requireStreamHead := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { verifyDigest := true, requireStreamHead := false } (sequential := true)

#model_check interpreted {} { verifyDigest := true, requireStreamHead := true } (sequential := true)

end SnapshotDownloadChecksum
