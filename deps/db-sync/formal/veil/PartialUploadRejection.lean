import Veil

/- The server accepts a save before rejecting an insert whose parent is
   gone. The client must catch up to the rejection's position before
   retrying the insert with its surviving ancestor. -/
veil module PartialUploadRejection

immutable individual catchUpBeforeRejecting : Bool
immutable individual ancestorSurvives : Bool
individual accepted : Bool
individual rejected : Bool
individual partialPage : Bool
individual covered : Bool
individual acceptedPending : Bool
individual insertPending : Bool
individual inserted : Bool

after_init {
  accepted := false
  rejected := false
  partialPage := false
  covered := false
  acceptedPending := true
  insertPending := true
  inserted := false
}

action acceptPrefix {
  require !accepted
  accepted := true
}

action rejectInsert {
  require accepted && !rejected
  rejected := true
  if !catchUpBeforeRejecting then {
    insertPending := false
  }
}

action applyPartialPage {
  require rejected && !partialPage
  partialPage := true
}

action finishPull {
  require partialPage && !covered
  covered := true
  acceptedPending := false
}

action prepareAfterPull {
  require covered && insertPending
  insertPending := false
  inserted := ancestorSurvives
}

safety [receipt_retires_prefix_only_after_coverage] covered || acceptedPending
safety [rejected_suffix_survives_catch_up] covered || insertPending
safety [a_recoverable_insert_stays_pending_or_syncs] !ancestorSurvives || insertPending || inserted
safety [recovery_applies_the_accepted_prefix_first] !inserted || covered

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { catchUpBeforeRejecting := false, ancestorSurvives := true } (sequential := true)

#model_check interpreted {} { catchUpBeforeRejecting := true, ancestorSurvives := true } (sequential := true)

#model_check interpreted {} { catchUpBeforeRejecting := true, ancestorSurvives := false } (sequential := true)

end PartialUploadRejection
