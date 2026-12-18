import Veil

/- The first local transaction provides the graph schema. It is queued for
   the new server, but undoing it on the local base breaks the next open. -/
veil module NewGraphBootstrap

immutable individual retainBootstrap : Bool

individual initialized : Bool
individual completeSchema : Bool
individual queued : Bool
individual keepLocalSeed : Bool
individual split : Bool
individual reopened : Bool

after_init {
  initialized := false
  completeSchema := false
  queued := false
  keepLocalSeed := false
  split := false
  reopened := false
}

action commitLocalSeed {
  require !initialized
  initialized := true
  completeSchema := true
}

action queueBootstrap {
  require initialized && !queued
  queued := true
  keepLocalSeed := retainBootstrap
}

action splitConnections {
  require queued && !split
  completeSchema := completeSchema && keepLocalSeed
  split := true
}

action reopen {
  require split
  reopened := true
}

safety [reopening_preserves_the_initialized_schema] !reopened || completeSchema

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { retainBootstrap := false } (sequential := true)

#model_check interpreted {} { retainBootstrap := true } (sequential := true)

end NewGraphBootstrap
