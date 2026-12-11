import Veil

/- After validation, SQLite records the receipt before the D1 readiness
   update. The same empty POST can finish publication or confirm it.
   A retry may arrive after normal writes advance the current digest. -/
veil module SnapshotFinalizationRetry

immutable individual acceptsVerifiedRetry : Bool

individual verified : Bool
individual d1Ready : Bool
individual published : Bool
individual resetSeen : Bool
individual journalHead : Nat
individual digest : Nat
individual readingRetry : Bool
individual exactEmptyRetry : Bool
individual retryReturned : Bool
individual retryShouldSucceed : Bool
individual retryAcknowledged : Bool

after_init {
  verified := false
  d1Ready := false
  published := false
  resetSeen := false
  journalHead := 0
  digest := 0
  readingRetry := false
  exactEmptyRetry := false
  retryReturned := false
  retryShouldSucceed := false
  retryAcknowledged := false
}

action verifySnapshot {
  require !verified && !resetSeen
  verified := true
  digest := 1
}

action beginRetry (sameReceipt : Bool) (emptyBody : Bool) {
  require verified && !readingRetry && !retryReturned
  readingRetry := true
  exactEmptyRetry := sameReceipt && emptyBody
}

action commitD1 {
  require verified && !d1Ready
  d1Ready := true
}

action markPublished {
  require verified && d1Ready && !published
  published := true
}

action advanceJournal {
  require published && journalHead = 0
  journalHead := 1
  digest := 2
}

action resetGraph {
  require verified && !resetSeen && !retryReturned
  resetSeen := true
  verified := false
  d1Ready := false
  published := false
  journalHead := 0
  digest := 0
}

action returnRetry {
  require readingRetry && (!exactEmptyRetry || !verified || d1Ready)
  readingRetry := false
  retryReturned := true
  retryShouldSucceed := exactEmptyRetry && verified && d1Ready
  retryAcknowledged := acceptsVerifiedRetry && retryShouldSucceed
  published := published || retryAcknowledged
}

safety [exact_retry_finishes_verified_publication] retryShouldSucceed → retryAcknowledged
safety [success_requires_a_current_exact_receipt_and_d1] retryAcknowledged →
  (exactEmptyRetry ∧ verified ∧ d1Ready ∧ published)
safety [a_later_journal_digest_is_preserved] journalHead = 1 → digest = 2

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { acceptsVerifiedRetry := false } (sequential := true)

#model_check interpreted {} { acceptsVerifiedRetry := true } (sequential := true)

def acknowledgesAfterAJournalWrite : Bool :=
  let options : Theory := { acceptsVerifiedRetry := true }
  let system := enumerableTransitionSystem options
  let schedule := [Label.verifySnapshot, .commitD1, .markPublished, .advanceJournal,
    .beginRetry true true, .returnRetry]
  let result := system.initStates.head?.bind fun initial =>
    schedule.foldlM (m := Option) (fun current step =>
      ((system.tr options current).successes.find? (fun edge => decide (edge.1 = step))).map Prod.snd) initial
  result.any fun final => final.retryAcknowledged && final.journalHead == 1 && final.digest == 2

#guard acknowledgesAfterAJournalWrite

end SnapshotFinalizationRetry
