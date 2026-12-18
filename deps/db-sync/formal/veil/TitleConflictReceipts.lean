import Veil

/- One logical upload writes two titles. The server journals an initial
   fragment for the first block and then a foreign edit of both titles.
   The other title stays pending. The client may queue a newer edit of
   the first title and pull both journal rows together or separately.
   The graph checkpoint is durable before the client settles receipts
   and looks for conflicts. -/
veil module TitleConflictReceipts

immutable individual useCoveredReceipts : Bool
immutable individual ignoreOwnEcho : Bool

individual journalHead : Nat
individual storedPrefix : Nat
individual processedPrefix : Nat
individual openGraph : Bool
individual newerLocalTitle : Bool
individual ownTitleConflict : Bool
individual firstTitleConflict : Bool
individual secondTitleConflict : Bool

after_init {
  journalHead := 0
  storedPrefix := 0
  processedPrefix := 0
  openGraph := true
  newerLocalTitle := false
  ownTitleConflict := false
  firstTitleConflict := false
  secondTitleConflict := false
}

action appendOwnFragment {
  require journalHead = 0
  journalHead := 1
}

action appendForeignEdit {
  require journalHead = 1
  journalHead := 2
}

action editFirstTitleAgain {
  require openGraph && processedPrefix < 2 && !newerLocalTitle
  newerLocalTitle := true
}

action storeJournalPage (whole : Bool) {
  require openGraph && processedPrefix = storedPrefix && storedPrefix < journalHead
  storedPrefix := if whole then journalHead else storedPrefix + 1
}

action closeGraph {
  require openGraph
  openGraph := false
}

action reopenGraph {
  require !openGraph
  openGraph := true
}

action settlePageAndDetectConflicts {
  require openGraph && processedPrefix < storedPrefix
  if processedPrefix = 0 then
    ownTitleConflict := !ignoreOwnEcho && newerLocalTitle
  if storedPrefix = 2 then
    firstTitleConflict := !useCoveredReceipts || newerLocalTitle
    secondTitleConflict := true
  processedPrefix := storedPrefix
}

safety [own_fragment_is_not_a_conflict] !ownTitleConflict
safety [foreign_title_conflicts_only_with_an_unsent_title]
  processedPrefix = 2 → firstTitleConflict = newerLocalTitle
safety [the_unacknowledged_tail_still_conflicts]
  processedPrefix = 2 → secondTitleConflict
safety [conflicts_require_a_committed_prefix]
  (firstTitleConflict ∨ secondTitleConflict) → storedPrefix = 2

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { useCoveredReceipts := false, ignoreOwnEcho := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { useCoveredReceipts := true, ignoreOwnEcho := false } (sequential := true)

#model_check interpreted {} { useCoveredReceipts := true, ignoreOwnEcho := true } (sequential := true)

-- Reach conflict detection after a restart with a committed graph page
-- whose receipt has yet to settle. Also exercise a true tail conflict.
def appliesAfterRestart : Bool :=
  let options : Theory := { useCoveredReceipts := true, ignoreOwnEcho := true }
  let system := enumerableTransitionSystem options
  let schedule := [Label.appendOwnFragment, .appendForeignEdit, .storeJournalPage true,
    .closeGraph, .reopenGraph, .settlePageAndDetectConflicts]
  let result := system.initStates.head?.bind fun initial =>
    schedule.foldlM (m := Option) (fun current step =>
      ((system.tr options current).successes.find? (fun edge => decide (edge.1 = step))).map Prod.snd) initial
  result.any fun final =>
    final.processedPrefix == 2 && !final.firstTitleConflict && final.secondTitleConflict

#guard appliesAfterRestart

end TitleConflictReceipts

/- A foreign title first disagrees with a pending local title and then
   matches it. The journal can deliver both writes in one page or let
   the first page persist a conflict before the second page clears it. -/
veil module LatestForeignTitle

immutable individual compareLatest : Bool

individual head : Nat
individual covered : Nat
individual conflict : Bool

after_init {
  head := 0
  covered := 0
  conflict := false
}

action appendForeignEdit {
  require head < 2
  head := head + 1
}

action applyPage (whole : Bool) {
  require covered < head
  let last := if whole then head else covered + 1
  conflict := if compareLatest then last = 1 else covered = 0 || conflict
  covered := last
}

safety [a_different_current_title_still_conflicts] covered = 1 → conflict
safety [matching_current_titles_clear_the_conflict] covered = 2 → !conflict

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { compareLatest := false } (sequential := true)

#model_check interpreted {} { compareLatest := true } (sequential := true)

end LatestForeignTitle
