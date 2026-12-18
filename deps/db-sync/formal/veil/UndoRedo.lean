import Veil

/- One compensating title write, after an acknowledged edit or undo.
   The title starts at 1. The compensation requests 0. A peer can write
   2 and then 1 again. A journal receipt can arrive after a restart.
   The client may only prepare a request against its applied prefix. -/
veil module UndoRedo

immutable individual checkForeignWrites : Bool
immutable individual checkValueOnly : Bool

individual peerWrites : Nat
individual title : Nat
individual pulled : Nat
individual pending : Bool
individual archived : Bool
individual accepted : Bool
individual receipt : Bool
individual connected : Bool
individual prepared : Bool
individual duplicate : Bool

after_init {
  peerWrites := 0
  title := 1
  pulled := 0
  pending := true
  archived := false
  accepted := false
  receipt := false
  connected := false
  prepared := false
  duplicate := false
}

action reconnect {
  require !connected
  connected := true
}

action restart {
  require connected
  connected := false
  prepared := false
}

action peerEdit {
  require peerWrites < 2
  title := if peerWrites = 0 then 2 else 1
  peerWrites := peerWrites + 1
}

-- A single durable prefix includes the receipt of any earlier acceptance.
action pull {
  require connected && !prepared
  pulled := peerWrites
  receipt := accepted
}

action settle {
  require connected && pending && receipt
  pending := false
}

action prepare {
  require connected && pending && !receipt && !prepared
  if (checkForeignWrites && pulled > 0) || (checkValueOnly && pulled = 1) then
    archived := true
    pending := false
  else
    prepared := true
}

-- t-before rejects a stale prefix, including a retry before receipt.
action send {
  require prepared
  prepared := false
  if pulled = peerWrites && (!accepted || receipt) then
    duplicate := accepted
    accepted := true
    title := 0
}

safety [first_peer_title] peerWrites = 1 → title = 2
safety [same_value_new_author] peerWrites = 2 → title = 1
safety [retained] pending || archived || accepted
safety [receipt_precedes_retirement] !pending → archived || receipt
safety [no_double_application] !duplicate
safety [no_false_conflict] archived → !accepted && peerWrites > 0

#gen_spec

#model_check interpreted {} { checkForeignWrites := true, checkValueOnly := false } (sequential := true)

def runSchedule (options : Theory) (steps : List Label) :=
  let system := enumerableTransitionSystem options
  system.initStates.head?.bind fun start =>
    steps.foldlM (m := Option) (fun current step =>
      ((system.tr options current).successes.find? (fun edge => decide (edge.1 = step))).map Prod.snd) start

def guarded : Theory := { checkForeignWrites := true, checkValueOnly := false }

-- Executable negative controls. A current cursor alone does not protect
-- the original change. Comparing only the visible title still misses ABA.
#guard (runSchedule { checkForeignWrites := false, checkValueOnly := false }
  [.peerEdit, .reconnect, .pull, .prepare, .send]).any (fun s => s.title == 0)
#guard (runSchedule { checkForeignWrites := false, checkValueOnly := true }
  [.peerEdit, .peerEdit, .reconnect, .pull, .prepare, .send]).any (fun s => s.title == 0)

#guard (runSchedule guarded [.reconnect, .prepare, .send, .restart, .reconnect,
  .prepare, .send, .pull, .settle]).any (fun s => s.title == 0 && !s.pending && !s.duplicate)
#guard (runSchedule guarded [.reconnect, .prepare, .peerEdit, .send, .pull, .prepare]).any
  (fun s => s.archived && s.title == 2)

end UndoRedo

/- Undo of one insertion can cause a cascading deletion. A reference to
   the inserted block as a parent matters even when its title is unchanged.
   A peer edit to a sibling advances the cursor but permits a fresh attempt. -/
veil module InsertUndo

immutable individual protectChildren : Bool
individual head : Nat
individual cursor : Nat
individual parentLive : Bool
individual childAdded : Bool
individual childLive : Bool
individual siblingEdited : Bool
individual sawChild : Bool
individual pending : Bool
individual prepared : Bool

after_init {
  head := 0
  cursor := 0
  parentLive := true
  childAdded := false
  childLive := false
  siblingEdited := false
  sawChild := false
  pending := true
  prepared := false
}

action addChild {
  require parentLive && !childAdded
  childAdded := true
  childLive := true
  head := head + 1
}

action editSibling {
  require !siblingEdited
  siblingEdited := true
  head := head + 1
}

action pull {
  require !prepared && cursor < head
  cursor := head
  sawChild := childLive
}

action prepare {
  require pending && !prepared
  if protectChildren && sawChild then
    pending := false
  else
    prepared := true
}

action send {
  require prepared
  prepared := false
  if cursor = head then
    parentLive := false
    childLive := false
    pending := false
}

safety [protect_child_and_parent] childAdded → childLive && parentLive
safety [only_related_writes_can_block] (!pending && parentLive) → childAdded

#gen_spec

#model_check interpreted {} { protectChildren := true } (sequential := true)

def runSchedule (options : Theory) (steps : List Label) :=
  let system := enumerableTransitionSystem options
  system.initStates.head?.bind fun start =>
    steps.foldlM (m := Option) (fun current step =>
      ((system.tr options current).successes.find? (fun edge => decide (edge.1 = step))).map Prod.snd) start

#guard (runSchedule { protectChildren := false } [.addChild, .pull, .prepare, .send]).any
  (fun s => s.childAdded && !s.childLive)
#guard (runSchedule { protectChildren := true }
  [.prepare, .editSibling, .send, .pull, .prepare, .send]).any
  (fun s => !s.parentLive && s.siblingEdited)

end InsertUndo

/- At a complete journal prefix, decide which of three independent
   compensations can run. An old property identity may be replaced under
   the same name. A schema may migrate back to its original cardinality.
   Compare the observed changes with the final graph at admission. -/
veil module HistoryDependencies

individual blockLive : Bool
individual moved : Bool
individual propertyLive : Bool
individual replaced : Bool
individual schemaChanges : Nat
individual invalidPlacement : Bool
individual invalidProperty : Bool

after_init {
  blockLive := true
  moved := false
  propertyLive := true
  replaced := false
  schemaChanges := 0
  invalidPlacement := false
  invalidProperty := false
}

action deleteBlock {
  require blockLive
  blockLive := false
}

action moveBlock {
  require blockLive && !moved
  moved := true
  invalidPlacement := true
}

action deleteProperty {
  require propertyLive
  propertyLive := false
  invalidProperty := true
}

action reuseName {
  require !propertyLive && !replaced
  propertyLive := true
  replaced := true
}

action changeCardinality {
  require propertyLive && schemaChanges < 2
  schemaChanges := schemaChanges + 1
  invalidProperty := true
}

-- No peer title edits in this instance. Moves leave the title eligible.
safety [placement_eligibility]
  (blockLive && !invalidPlacement) = (blockLive && !moved)
safety [property_eligibility]
  (blockLive && !invalidProperty) = (blockLive && propertyLive && !replaced && schemaChanges == 0)

#gen_spec

#model_check interpreted {} {} (sequential := true)

end HistoryDependencies

/- One accepted fragment, one unsent field, one possible peer write.
   Graph checkpoint, outbox decision and processed cursor commit separately.
   Crashes discard volatile observations at each boundary. -/
veil module HistoryReceipt

individual accepted : Bool
individual peer : Bool
individual title : Nat
individual graph : Nat
individual processed : Nat
individual observed : Nat
individual savedReceipt : Bool
individual archived : Bool
individual sentTail : Bool
individual pending : Bool
individual duplicate : Bool

after_init {
  accepted := false
  peer := false
  title := 1
  graph := 0
  processed := 0
  observed := 0
  savedReceipt := false
  archived := false
  sentTail := false
  pending := true
  duplicate := false
}

action firstFragment {
  require !accepted
  accepted := true
}

action edit {
  require accepted && !peer
  peer := true
  title := 2
}

action pull {
  require accepted
  observed := if peer then 2 else 1
}

action checkpoint {
  require observed > graph
  graph := observed
}

action settle {
  require observed > processed && observed = graph
  savedReceipt := true
  if observed = 2 && pending then
    pending := false
    archived := true
}

action advance {
  require observed > processed && observed = graph && savedReceipt
  require observed = 1 || !pending
  processed := observed
}

action crash {
  observed := 0
}

-- Sending is conditional on a matching server prefix. A stale retry
-- cannot publish a compensation, even before a journal page is applied.
action retry {
  require pending && processed = 1 && !peer
  duplicate := sentTail
  sentTail := true
  title := 0
  pending := false
}

safety [preserve_peer] peer → title = 2
safety [no_partial_loss] pending || archived || sentTail
safety [retain_receipt] archived → savedReceipt && !sentTail
safety [no_duplicate] !duplicate
safety [cursor_safe] processed ≤ graph && (processed = 2 → !pending)

#gen_spec
#model_check interpreted {} {} (sequential := true)

def schedule (steps : List Label) :=
  let options : Theory := {}
  let system := enumerableTransitionSystem options
  system.initStates.head?.bind fun start =>
    steps.foldlM (m := Option) (fun current step =>
      ((system.tr options current).successes.find? (fun edge => decide (edge.1 = step))).map Prod.snd) start

#guard (schedule [.firstFragment, .crash, .edit, .pull, .checkpoint, .crash,
  .pull, .settle, .crash, .pull, .advance]).any (fun s => s.archived && s.savedReceipt && s.title == 2)
#guard (schedule [.firstFragment, .pull, .checkpoint, .settle, .advance, .retry]).any
  (fun s => s.sentTail && s.title == 0)

end HistoryReceipt

/- Two insertions in separate commands. The child can already be hidden
   on the display when the journal reports a write to it. The confirmed
   parent path still exists. Flush requires the current prefix. -/
veil module NestedUndo

immutable individual checkAncestors : Bool
individual childUndo : Bool
individual parentUndo : Bool
individual peerEdited : Bool
individual observed : Bool
individual parentLive : Bool
individual childLive : Bool

after_init {
  childUndo := false
  parentUndo := false
  peerEdited := false
  observed := false
  parentLive := true
  childLive := true
}

action undoChild {
  require !childUndo
  childUndo := true
}

action undoParent {
  require childUndo && !parentUndo
  parentUndo := true
}

action edit {
  require childLive && !peerEdited
  peerEdited := true
}

action pull {
  require peerEdited && !observed
  observed := true
}

action flush {
  require childUndo && peerEdited = observed
  if !observed then
    childLive := false
  if parentUndo && (!observed || !checkAncestors) then
    parentLive := false
    childLive := false
}

safety [edited_descendant_survives] peerEdited → childLive && parentLive
safety [attached] childLive → parentLive
#gen_spec
#model_check interpreted {} { checkAncestors := true } (sequential := true)

def runTrace (guarded : Bool) (steps : List Label) :=
  let options : Theory := { checkAncestors := guarded }
  let system := enumerableTransitionSystem options
  system.initStates.head?.bind fun start =>
    steps.foldlM (m := Option) (fun current step =>
      ((system.tr options current).successes.find? (fun edge => decide (edge.1 = step))).map Prod.snd) start

#guard (runTrace false [.edit, .pull, .undoChild, .undoParent, .flush]).any
  (fun s => !s.childLive && s.peerEdited)
#guard (runTrace true [.undoChild, .undoParent, .edit, .pull, .flush]).any
  (fun s => s.childLive && s.parentLive)
#guard (runTrace true [.undoChild, .undoParent, .flush]).any
  (fun s => !s.childLive && !s.parentLive)

end NestedUndo

/- A template copy has value 1. Its source can change independently.
   The opposite stack receives the value just replaced. A peer write to
   the copy invalidates the whole group, even when it restores that value.
   The two switches expose stale-command and value-only counterexamples. -/
veil module CommittedHistory

immutable individual useReceipt : Bool
immutable individual guardPeer : Bool

individual source : Nat
individual copyValue : Nat
individual previous : Nat
individual undone : Bool
individual changedByPeer : Bool
individual peerValue : Nat

after_init {
  source := 1
  copyValue := 1
  previous := 0
  undone := false
  changedByPeer := false
  peerValue := 0
}

action editSource {
  require source = 1
  source := 2
}

action peerWrite {
  require !changedByPeer
  changedByPeer := true
  peerValue := 3
  copyValue := 3
}

action peerRestore {
  require changedByPeer && peerValue = 3
  if undone then
    peerValue := 0
    copyValue := 0
  else
    peerValue := 1
    copyValue := 1
}

action compensate {
  require !guardPeer || !changedByPeer
  require (undone && copyValue = 0) || (!undone && copyValue = 1)
  if undone && !useReceipt then
    copyValue := source
  else
    copyValue := previous
  if undone then
    previous := 0
  else
    previous := 1
  undone := !undone
}

safety [peer_owns_copy] changedByPeer → copyValue = peerValue
safety [redo_keeps_copy] !changedByPeer && !undone → copyValue = 1 && previous = 0
safety [undo_keeps_receipt] !changedByPeer && undone → copyValue = 0 && previous = 1
#gen_spec
#model_check interpreted {} { useReceipt := true, guardPeer := true } (sequential := true)

def runTrace (options : Theory) (steps : List Label) :=
  let system := enumerableTransitionSystem options
  system.initStates.head?.bind fun start =>
    steps.foldlM (m := Option) (fun current step =>
      ((system.tr options current).successes.find? (fun edge => decide (edge.1 = step))).map Prod.snd) start

#guard (runTrace { useReceipt := false, guardPeer := true }
  [.compensate, .editSource, .compensate]).any (fun s => s.copyValue = 2)
#guard (runTrace { useReceipt := true, guardPeer := false }
  [.compensate, .peerWrite, .peerRestore, .compensate]).any (fun s => s.copyValue != s.peerValue)
#guard (runTrace { useReceipt := true, guardPeer := true }
  [.compensate, .editSource, .compensate, .compensate, .compensate]).any (fun s => s.copyValue = 1)

end CommittedHistory
