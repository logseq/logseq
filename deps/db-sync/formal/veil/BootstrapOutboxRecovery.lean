import Veil

/- The graph SQLite commit persists the seed and its outbox intent.
   The client-ops SQLite commit uses the same transaction ID after a restart. -/
veil module BootstrapOutboxRecovery

immutable individual durableIntent : Bool
immutable individual stableTxId : Bool

individual seeded : Bool
individual opening : Bool
individual freshOpen : Bool
individual queuedDuringOpen : Bool
individual intent : Bool
individual queued : Bool
individual duplicate : Bool
individual ready : Bool

after_init {
  seeded := false
  opening := false
  freshOpen := false
  queuedDuringOpen := false
  intent := false
  queued := false
  duplicate := false
  ready := false
}

action commitSeed {
  require !seeded
  seeded := true
  opening := true
  freshOpen := true
  intent := durableIntent
}

action queueBootstrap {
  require opening && !queuedDuringOpen && (intent || freshOpen)
  queuedDuringOpen := true
  duplicate := duplicate || (queued && !stableTxId)
  queued := true
}

action clearIntent {
  require opening && intent && queuedDuringOpen
  intent := false
}

action crash {
  require opening
  opening := false
  freshOpen := false
  queuedDuringOpen := false
}

action reopen {
  require seeded && !opening && !ready
  opening := true
}

action finishOpen {
  require opening && !intent && (!freshOpen || queued)
  ready := true
  opening := false
}

safety [a_seeded_graph_needs_a_bootstrap_before_it_opens] !ready || queued
safety [recovery_does_not_duplicate_bootstrap] !duplicate

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { durableIntent := false, stableTxId := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { durableIntent := true, stableTxId := false } (sequential := true)

#model_check interpreted {} { durableIntent := true, stableTxId := true } (sequential := true)

end BootstrapOutboxRecovery
