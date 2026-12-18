import Veil

/- A checksum scan can span multiple events. Repair may replace the mode
   and digest only together, and only for the graph revision it scanned. -/
veil module LegacyE2eeModeRepair

immutable individual checkScanBasis : Bool
immutable individual commitTogether : Bool

individual graphExists : Bool
individual advanced : Bool
individual encryptedMode : Bool
individual structuralDigest : Bool
individual digestHead : Bool
individual repairing : Bool
individual scannedHead : Bool

after_init {
  graphExists := true
  advanced := false
  encryptedMode := false
  structuralDigest := false
  digestHead := false
  repairing := false
  scannedHead := false
}

action beginScan {
  require graphExists && !encryptedMode && !repairing
  repairing := true
  scannedHead := advanced
}

action acceptEdit {
  require graphExists && !advanced
  advanced := true
  digestHead := true
  structuralDigest := encryptedMode
}

action deleteGraph {
  graphExists := false
  encryptedMode := false
  structuralDigest := false
}

action reconcile {
  require repairing && (!checkScanBasis || (graphExists && scannedHead == advanced))
  repairing := false
  encryptedMode := true
  structuralDigest := commitTogether
  digestHead := scannedHead
}

safety [a_repaired_digest_covers_the_current_graph]
  !encryptedMode || (graphExists && structuralDigest && digestHead == advanced)

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { checkScanBasis := false, commitTogether := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { checkScanBasis := true, commitTogether := false } (sequential := true)

#model_check interpreted {} { checkScanBasis := true, commitTogether := true } (sequential := true)

end LegacyE2eeModeRepair
