import Veil

/- The server has a row that references a block the legacy replica purged.
   Reconnecting repeats the same strict transaction on the same basis.
   Snapshot repair covers the failed window through a verified image. -/
veil module JournalMissingBlockRepair

immutable individual attemptRepair : Bool
immutable individual requireCoverage : Bool
immutable individual checkBasis : Bool
immutable individual finishPullBeforeRepair : Bool

individual failed : Bool
individual retried : Bool
individual repairing : Bool
individual attempted : Bool
individual pullDeadlineArmed : Bool
individual staged : Bool
individual verifiedAndCovering : Bool
individual basisReplaced : Bool
individual installed : Bool

after_init {
  failed := false
  retried := false
  repairing := false
  attempted := false
  pullDeadlineArmed := false
  staged := false
  verifiedAndCovering := false
  basisReplaced := false
  installed := false
}

action applyMissingBlock {
  require !failed && !basisReplaced && !installed
  failed := true
  repairing := attemptRepair
  attempted := attemptRepair
  pullDeadlineArmed := attemptRepair && !finishPullBeforeRepair
}

action reconnect {
  require failed && !repairing && !basisReplaced && !installed
  retried := true
  failed := false
}

action stageSnapshot (verified : Bool) (coversFailedWindow : Bool) {
  require repairing && !staged
  staged := true
  verifiedAndCovering := verified && coversFailedWindow
}

action replaceBasis {
  require staged && repairing && !basisReplaced
  basisReplaced := true
}

action installSnapshot {
  require staged && repairing
    && (!requireCoverage || verifiedAndCovering) && (!checkBasis || !basisReplaced)
  installed := true
  repairing := false
}

action abandonSnapshot {
  require staged && repairing
  staged := false
  repairing := false
}

safety [repeat_failure_attempts_repair] !(retried && failed) || attempted
safety [installation_requires_verified_window_coverage] !installed || verifiedAndCovering
safety [late_repair_cannot_replace_the_current_graph] !installed || !basisReplaced
safety [the_pull_deadline_ends_before_snapshot_repair] !repairing || !pullDeadlineArmed

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { attemptRepair := false, requireCoverage := true, checkBasis := true, finishPullBeforeRepair := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { attemptRepair := true, requireCoverage := false, checkBasis := true, finishPullBeforeRepair := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { attemptRepair := true, requireCoverage := true, checkBasis := false, finishPullBeforeRepair := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { attemptRepair := true, requireCoverage := true, checkBasis := true, finishPullBeforeRepair := false } (sequential := true)

#model_check interpreted {} { attemptRepair := true, requireCoverage := true, checkBasis := true, finishPullBeforeRepair := true } (sequential := true)

end JournalMissingBlockRepair
