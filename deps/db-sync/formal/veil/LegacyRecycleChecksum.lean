import Veil

/- A legacy replica may have purged a recycled block without a journal
   row. A subsequent graph commit can survive without its checksum write. -/
veil module LegacyRecycleChecksum

immutable individual trustLegacyAnchor : Bool

individual hasRecycledBlock : Bool
individual hasNewEdit : Bool
individual checksumIncludesBlock : Bool
individual checksumIncludesEdit : Bool
individual reopened : Bool

after_init {
  hasRecycledBlock := true
  hasNewEdit := false
  checksumIncludesBlock := true
  checksumIncludesEdit := false
  reopened := false
}

action legacyPurge {
  require hasRecycledBlock && !reopened
  hasRecycledBlock := false
}

action loseChecksumWrite {
  require !hasNewEdit && !reopened
  hasNewEdit := true
}

action reopen {
  require !reopened
  reopened := true
  if hasRecycledBlock || !trustLegacyAnchor then
    checksumIncludesBlock := hasRecycledBlock
    checksumIncludesEdit := hasNewEdit
}

safety [reopen_checksum_describes_graph] !reopened ||
  ((checksumIncludesBlock = hasRecycledBlock) && (checksumIncludesEdit = hasNewEdit))

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { trustLegacyAnchor := true } (sequential := true)

#model_check interpreted {} { trustLegacyAnchor := false } (sequential := true)

end LegacyRecycleChecksum
