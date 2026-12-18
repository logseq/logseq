import Veil

/- Before a newly created local graph has an ID, a graph in the remote list
   can share its name. Starting RTC must wait for a confirmed local binding. -/
veil module GraphSyncTarget

immutable individual usesNameFallback : Bool

individual sameNameVisible : Bool
individual bound : Bool
individual wrongTarget : Bool

after_init {
  sameNameVisible := false
  bound := false
  wrongTarget := false
}

action listOtherGraph {
  sameNameVisible := true
}

action attachOwnGraph {
  bound := true
}

action startSync {
  wrongTarget := wrongTarget || (!bound && sameNameVisible && usesNameFallback)
}

safety [sync_never_claims_a_graph_by_name] !wrongTarget

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { usesNameFallback := true } (sequential := true)

#model_check interpreted {} { usesNameFallback := false } (sequential := true)

end GraphSyncTarget
