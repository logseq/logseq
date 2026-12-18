import Veil

/- A legacy checksum can have the right cursor and a different encoding.
   Admission scans the stored graph before advertising its digest. A
   concurrent edit or reset can invalidate the scan while it yields. -/
veil module LegacyChecksumAdmission

immutable individual requireVerified : Bool
immutable individual checkBasis : Bool

individual epoch : Bool
individual head : Bool
individual digestEpoch : Bool
individual digestHead : Bool
individual verified : Bool
individual scanning : Bool
individual scanEpoch : Bool
individual scanHead : Bool
individual advertisedWrongDigest : Bool

after_init {
  epoch := false
  head := false
  digestEpoch := false
  digestHead := false
  verified := false
  scanning := false
  scanEpoch := false
  scanHead := false
  advertisedWrongDigest := false
}

action scan {
  require !verified && !scanning
  scanning := true
  scanEpoch := epoch
  scanHead := head
}

action applyConcurrentEdit {
  require !head
  head := true
  digestHead := true
}

action replaceGraph {
  require !epoch
  epoch := true
  head := false
  digestEpoch := true
  digestHead := false
  verified := true
}

action finishScan {
  require scanning && (!checkBasis || (scanEpoch == epoch && scanHead == head))
  scanning := false
  digestEpoch := scanEpoch
  digestHead := scanHead
  verified := true
}

action discardStaleScan {
  require scanning && checkBasis && (scanEpoch != epoch || scanHead != head)
  scanning := false
}

action advertiseDigest {
  require !requireVerified || verified
  advertisedWrongDigest := !verified || digestEpoch != epoch || digestHead != head
}

safety [verified_digest_covers_the_current_graph] !verified || (digestEpoch == epoch && digestHead == head)
safety [only_a_canonical_digest_is_advertised] !advertisedWrongDigest

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { requireVerified := false, checkBasis := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { requireVerified := true, checkBasis := false } (sequential := true)

#model_check interpreted {} { requireVerified := true, checkBasis := true } (sequential := true)

end LegacyChecksumAdmission
