import Veil

/- One user inserts a parent then expands a template inside it. The
   command owns a property value and a generated subtree. The first
   accepted fragment changes the value, the tail changes the tree.
   An independently queued ancestor removal may cascade through it.
   Journal stages 0..4: behind, pulled, graph committed, outbox settled,
   cursor advanced. Upload stages 0..6: idle, queued, prepared, first
   fragment accepted, receipt saved, tail prepared, tail accepted. -/
veil module JointHistory

immutable individual guardAncestors : Bool
immutable individual guardSchema : Bool
individual parentLive : Bool
individual copyLive : Bool
individual valueSet : Bool
individual peerWrites : Nat
individual peerChild : Bool
individual moved : Bool
individual deleted : Bool
individual propertyLife : Nat
individual schema : Nat
individual pluginChild : Bool
individual online : Bool
individual journal : Nat
individual upload : Nat
individual parentQueued : Bool
individual oppositeQueued : Bool
individual blocked : Bool
individual archived : Bool
individual acceptedPrefix : Bool
individual receipt : Bool
individual staleWrite : Bool
individual duplicate : Bool

after_init {
  parentLive := true
  copyLive := true
  valueSet := true
  peerWrites := 0
  peerChild := false
  moved := false
  deleted := false
  propertyLife := 0
  schema := 0
  pluginChild := false
  online := true
  journal := 4
  upload := 0
  parentQueued := false
  oppositeQueued := false
  blocked := false
  archived := false
  acceptedPrefix := false
  receipt := false
  staleWrite := false
  duplicate := false
}

action peerTitle {
  require parentLive && peerWrites < 2
  peerWrites := peerWrites + 1
  journal := 0
}
action addChild {
  require copyLive && !peerChild
  peerChild := true
  journal := 0
}
action moveCopy {
  require copyLive && !moved
  moved := true
  journal := 0
}
action deleteCopy {
  require copyLive
  deleted := true
  copyLive := false
  journal := 0
}
action dropProperty {
  require propertyLife = 0
  propertyLife := 1
  valueSet := false
  journal := 0
}
action recreateProperty {
  require propertyLife = 1
  propertyLife := 2
  journal := 0
}
action changeSchema {
  require propertyLife ≠ 1 && schema < 2
  schema := schema + 1
  journal := 0
}
action editSibling {
  require journal ≠ 0
  journal := 0
}
-- An automatic plugin write bypasses the user stack.
action pluginExpansion {
  require parentLive && copyLive && !pluginChild
  pluginChild := true
  blocked := true
  journal := 0
}

action undoTemplate {
  require parentLive && copyLive && upload = 0 && !blocked && !parentQueued
  upload := 1
}
action redoTemplate {
  require parentLive && !copyLive && upload = 0 && !blocked && !parentQueued
  upload := 1
}
-- An undo can still be in flight when the user requests redo.
action queueOpposite {
  require upload > 0 && !parentQueued && !oppositeQueued && !blocked
  oppositeQueued := true
}
action undoParent {
  require parentLive && !parentQueued && !oppositeQueued && (blocked || !copyLive || upload > 0)
  parentQueued := true
}
action redoParent {
  require !parentLive && !blocked && journal = 4 && online
  parentLive := true
}
action flushParent {
  require parentQueued && online && journal = 4 && upload = 0
  parentQueued := false
  if !guardAncestors || (!blocked && !copyLive) then
    parentLive := false
    copyLive := false
}

action crash {
  require online
  online := false
  if journal = 1 then journal := 0
  if upload = 2 then upload := 1
  if upload = 5 then upload := 4
}
action reconnect {
  require !online
  online := true
}
action pull {
  require online && journal = 0
  journal := 1
}
action checkpoint {
  require online && journal = 1
  journal := 2
}
action settle {
  require online && journal = 2
  journal := 3
  if acceptedPrefix then receipt := true
  if peerWrites > 0 || moved || deleted || peerChild || pluginChild ||
      propertyLife > 0 || (guardSchema && schema > 0) then
    blocked := true
    if upload > 0 && (upload < 6 || oppositeQueued) then
      archived := true
      oppositeQueued := false
      upload := 0
  if upload = 6 then
    upload := if oppositeQueued then 1 else 0
    oppositeQueued := false
    acceptedPrefix := false
    receipt := false
  if upload = 3 then upload := 4
}
action advance {
  require online && journal = 3
  journal := 4
}

action prepare {
  require online && journal = 4 && !blocked && (upload = 1 || upload = 4)
  upload := upload + 1
}
action send {
  require online && journal = 4 && (upload = 2 || upload = 5)
  if peerWrites > 0 || peerChild || pluginChild || moved || deleted ||
      propertyLife > 0 || schema > 0 then staleWrite := true
  if upload = 2 then
    duplicate := acceptedPrefix
    acceptedPrefix := true
    valueSet := !valueSet
  else
    copyLive := !copyLive
  upload := upload + 1
  journal := 0
}

safety [preserve_foreign_writes] !staleWrite
safety [no_duplicate_fragment] !duplicate
safety [no_exposed_orphan] copyLive → parentLive
safety [preserve_subtree] (peerChild || pluginChild || moved) && !deleted → copyLive && parentLive
safety [preserve_title] peerWrites > 0 → parentLive
safety [no_resurrection] deleted → !copyLive
safety [no_stale_property] propertyLife > 0 → !valueSet
safety [partial_retention] acceptedPrefix → upload ≥ 3 || (archived && receipt)
safety [stable_batch] (upload = 0 && !archived && !deleted && propertyLife = 0) → copyLive = valueSet
safety [receipt_before_tail] upload ≥ 4 → receipt
safety [queued_opposite_has_source] oppositeQueued → upload > 0
safety [archive_stops_replay] archived → blocked && upload = 0 && !oppositeQueued
safety [cursor_safe] journal = 4 → upload ≠ 3 && upload ≠ 6

#gen_spec
#model_check interpreted {} { guardAncestors := true, guardSchema := true } (sequential := true)

def guarded : Theory := { guardAncestors := true, guardSchema := true }

-- Count the closure again with full states as keys. Hash collisions are
-- resolved by equality. Include self-loops in the labelled edge count.
def closure : IO (Nat × Nat × Nat) := do
  let system := enumerableTransitionSystem guarded
  let mut frontier := system.initStates
  let mut seen := Std.HashSet.ofList frontier
  let mut edges := 0
  let mut layers := 0
  while !frontier.isEmpty do
    let mut next := []
    for current in frontier do
      let results := system.tr guarded current
      unless results.failures.isEmpty do throw (IO.userError "action assertion failed")
      for (_, dest) in results.successes do
        edges := edges + 1
        if !seen.contains dest then
          seen := seen.insert dest
          next := dest :: next
    frontier := next
    layers := layers + 1
  return (seen.size, edges, layers - 1)

#eval closure


def replay (options : Theory) (steps : List Label) :=
  let system := enumerableTransitionSystem options
  system.initStates.head?.bind fun start =>
    steps.foldlM (m := Option) (fun current step =>
      ((system.tr options current).successes.find? (fun edge => decide (edge.1 = step))).map Prod.snd) start

def syncWindow : List Label := [.pull, .checkpoint, .settle, .advance]
def transfer : List Label := [.prepare, .send] ++ syncWindow ++ [.prepare, .send] ++ syncWindow

-- Negative controls must still reach the two unsafe outcomes when the
-- corresponding guard is disabled.
#guard (replay { guarded with guardAncestors := false }
  ([.undoTemplate, .undoParent, .crash, .pluginExpansion, .reconnect] ++ syncWindow ++ [.flushParent])).any
  (fun s => s.pluginChild && !s.parentLive)
#guard (replay { guarded with guardSchema := false }
  ([.undoTemplate, .changeSchema, .changeSchema] ++ syncWindow ++ [.prepare, .send])).any
  (fun s => s.staleWrite)

-- Positive traces catch a vacuous model that simply blocks every action.
#guard (replay guarded ([.undoTemplate, .queueOpposite] ++ transfer ++ transfer)).any
  (fun s => s.copyLive && s.valueSet && s.upload == 0 && !s.archived)
#guard (replay guarded ([.undoTemplate, .undoParent, .editSibling] ++ syncWindow ++ transfer ++ [.flushParent])).any
  (fun s => !s.parentLive && !s.copyLive && !s.archived)
#guard (replay guarded ([.undoTemplate, .prepare, .send, .crash, .peerTitle, .peerTitle,
                         .pluginExpansion, .reconnect] ++ syncWindow)).any
  (fun s => s.archived && s.receipt && s.parentLive && s.copyLive)
#guard (replay guarded ([.undoTemplate] ++ transfer ++
  [.redoTemplate, .dropProperty, .recreateProperty, .changeSchema, .changeSchema] ++ syncWindow)).any
  (fun s => s.archived && !s.copyLive && !s.valueSet)

end JointHistory
