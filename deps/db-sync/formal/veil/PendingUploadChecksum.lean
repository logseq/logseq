import Veil

/- An offline edit has a target in the original graph. A legacy purge can
   remove the target locally without a journal write. A server delete,
   by contrast, changes the head and must be applied before deciding
   whether the edit still has a target. -/
veil module PendingUploadChecksum

immutable individual checkBase : Bool
individual localTarget : Bool
individual serverTarget : Bool
individual pendingEdit : Bool
individual madeEdit : Bool
individual serverAhead : Bool
individual observed : Bool
individual mismatch : Bool
individual repaired : Bool
individual sent : Bool
individual lost : Bool

after_init {
  localTarget := true
  serverTarget := true
  pendingEdit := false
  madeEdit := false
  serverAhead := false
  observed := false
  mismatch := false
  repaired := false
  sent := false
  lost := false
}

action queueOfflineEdit {
  require localTarget && !madeEdit && !observed
  madeEdit := true
  pendingEdit := true
}

action reopenAfterLegacyPurge {
  require pendingEdit && !observed && !repaired
  localTarget := false
}

action deleteOnServer {
  require serverTarget
  serverTarget := false
  serverAhead := true
  observed := false
}

action applyDeleteJournal {
  require serverAhead
  serverAhead := false
  localTarget := serverTarget
}

action seeChecksum {
  require !serverAhead
  observed := true
  mismatch := localTarget != serverTarget
}

action repairFromSnapshot {
  require observed && mismatch && pendingEdit && !serverAhead
  localTarget := serverTarget
  repaired := true
  observed := false
}

action decidePendingEdit {
  require observed && !serverAhead && pendingEdit && (!checkBase || !mismatch)
  pendingEdit := false
  sent := localTarget
  lost := !localTarget && serverTarget
}

safety [client_purge_does_not_discard_an_edit_to_a_live_target] !lost
safety [server_delete_is_applied_before_sending] !sent || !observed || !mismatch

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { checkBase := false } (sequential := true)

#model_check interpreted {} { checkBase := true } (sequential := true)

end PendingUploadChecksum
