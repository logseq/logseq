import Veil

/- Two encrypted graphs share one worker. Only graph A's key load is pending.
   A lookup for graph B can start during that wait. -/
veil module GraphKeyScope

immutable individual requestLocal : Bool
individual pendingA : Bool
individual requestedB : Bool
individual selectedB : Bool

after_init {
  pendingA := false
  requestedB := false
  selectedB := false
}

action startUploadA {
  require !pendingA
  pendingA := true
}

action finishUploadA {
  require pendingA
  pendingA := false
}

action lookupB {
  requestedB := true
  selectedB := requestLocal || !pendingA
}

safety [lookup_b_selects_b]
  !requestedB || selectedB

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { requestLocal := false } (sequential := true)

#model_check interpreted {} { requestLocal := true } (sequential := true)

end GraphKeyScope
