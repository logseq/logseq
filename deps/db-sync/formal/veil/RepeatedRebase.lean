import Veil

/- An offline paste records the placement chain anchor, parent, grandparent,
   page. Two foreign journal entries delete the first two members.
   The first upload preparation persists a new transaction, but its batch
   never commits. A save in the same outbox row may already have a receipt
   and a later foreign title. Model only committed prefixes; a stale
   request cannot advance the journal. -/
veil module RepeatedRebase

immutable individual retainIntent : Bool
immutable individual protectReceiptedFields : Bool

individual serverPrefix : Nat
individual coveredPrefix : Nat
individual preparedPrefix : Nat
individual persistedIntent : Bool
individual loadedIntent : Bool
individual openGraph : Bool
individual parent : Nat
individual titleReceipt : Bool
individual pendingTitle : Bool
individual uploaded : Bool
individual overwritten : Bool

after_init {
  serverPrefix := 0
  coveredPrefix := 0
  preparedPrefix := 0
  persistedIntent := true
  loadedIntent := true
  openGraph := true
  parent := 0
  titleReceipt := false
  pendingTitle := true
  uploaded := false
  overwritten := false
}

action settleTitleFragment {
  require serverPrefix = 0 && !titleReceipt
  titleReceipt := true
}

action deletePlacement {
  require serverPrefix < 2 && !uploaded
  serverPrefix := serverPrefix + 1
}

action pullJournal {
  require openGraph && coveredPrefix < serverPrefix
  coveredPrefix := serverPrefix
}

action prepareUpload {
  require openGraph && !uploaded && preparedPrefix < coveredPrefix
  -- The later title is in the prefix with the first deletion if the save
  -- has a receipt. Both the resolved payload and the intent are durable.
  pendingTitle := if loadedIntent then
    !titleReceipt || (!protectReceiptedFields && !pendingTitle)
    else pendingTitle
  parent := if loadedIntent then coveredPrefix else 3
  preparedPrefix := coveredPrefix
  persistedIntent := loadedIntent && retainIntent
  loadedIntent := persistedIntent
}

action closeGraph {
  require openGraph
  openGraph := false
  loadedIntent := false
}

action reopenGraph {
  require !openGraph
  openGraph := true
  loadedIntent := persistedIntent
}

action uploadTail {
  require openGraph && preparedPrefix = 2 && preparedPrefix = serverPrefix && !uploaded
  overwritten := titleReceipt && pendingTitle
  uploaded := true
  persistedIntent := false
  loadedIntent := false
}

safety [paste_lands_under_the_nearest_survivor] uploaded → parent = 2
safety [later_title_stays_after_the_first_resolution] !overwritten
safety [unconfirmed_title_remains_pending] (uploaded && !titleReceipt) → pendingTitle
safety [settlement_clears_intent] uploaded → !persistedIntent

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { retainIntent := false, protectReceiptedFields := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { retainIntent := true, protectReceiptedFields := false } (sequential := true)

#model_check interpreted {} { retainIntent := true, protectReceiptedFields := true } (sequential := true)

-- Exercise a successful execution through the same generated transitions
-- used by model_check, including a restart between preparations.
def commitsAfterReopeningWithAReceipt : Bool :=
  let options : Theory := { retainIntent := true, protectReceiptedFields := true }
  let system := enumerableTransitionSystem options
  let schedule := [Label.settleTitleFragment, .deletePlacement, .pullJournal, .prepareUpload,
    .closeGraph, .deletePlacement, .reopenGraph, .pullJournal, .prepareUpload, .uploadTail]
  let result := system.initStates.head?.bind fun initial =>
    schedule.foldlM (m := Option) (fun current step =>
      ((system.tr options current).successes.find? (fun edge => decide (edge.1 = step))).map Prod.snd) initial
  result.any fun final => final.uploaded && final.parent == 2 && !final.overwritten

#guard commitsAfterReopeningWithAReceipt

end RepeatedRebase
