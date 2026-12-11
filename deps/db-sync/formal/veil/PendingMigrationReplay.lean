import Veil

/- Opening an old graph can queue a schema migration. The display is
   discarded at close, while the confirmed graph and outbox survive. -/
veil module PendingMigrationReplay

immutable individual migrateConfirmedGraph : Bool
immutable individual replayWithMigrationFlags : Bool

individual confirmedMigrated : Bool
individual serverAccepted : Bool
individual displayMigrated : Bool
individual pending : Bool
individual duplicate : Bool
individual ready : Bool

after_init {
  confirmedMigrated := false
  serverAccepted := false
  displayMigrated := false
  pending := false
  duplicate := false
  ready := false
}

action openGraph {
  require !ready
  displayMigrated := confirmedMigrated || (pending && replayWithMigrationFlags)
  if !displayMigrated then
    duplicate := pending
    pending := true
    displayMigrated := true
    if migrateConfirmedGraph then
      confirmedMigrated := true
  ready := true
}

action closeGraph {
  require ready
  ready := false
  displayMigrated := false
}

action applyJournalReceipt {
  require ready && pending
  serverAccepted := true
  confirmedMigrated := true
  pending := false
}

safety [confirmed_state_tracks_the_journal] confirmedMigrated = serverAccepted
safety [reopening_does_not_queue_the_migration_again] !duplicate
safety [open_graph_shows_the_migration] !ready || displayMigrated

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { migrateConfirmedGraph := true, replayWithMigrationFlags := true }
  (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { migrateConfirmedGraph := false, replayWithMigrationFlags := false }
  (sequential := true)

#model_check interpreted {} { migrateConfirmedGraph := false, replayWithMigrationFlags := true }
  (sequential := true)

end PendingMigrationReplay
