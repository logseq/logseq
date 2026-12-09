import Veil

/- Check with Veil v4.35.0 via `lake env lean SnapshotClientRestart.lean`.
   A captured edit is already in the local graph. Reopen normally
   unapplies pending edits before it builds the confirmed connection.
   Before sending the final upload, the client durably holds its
   captured edits and records the receipt needed to retire them. -/
veil module SnapshotClientRestart

immutable individual holdCaptured : Bool

individual baseHasEdit : Bool
individual held : Bool
individual finalSent : Bool
individual published : Bool
individual restarted : Bool
individual receiptChecked : Bool
individual retired : Bool
individual laterPending : Bool

after_init {
  baseHasEdit := true
  held := false
  finalSent := false
  published := false
  restarted := false
  receiptChecked := false
  retired := false
  laterPending := false
}

action sendFinal {
  require !finalSent
  held := holdCaptured
  finalSent := true
}

action publishSnapshot {
  require finalSent
  published := true
}

action addLaterEdit {
  require finalSent
  laterPending := true
}

action reopenClient {
  require published
  restarted := true
  if !held && !retired then {
    baseHasEdit := false
  }
}

action confirmReceipt {
  require published && held
  receiptChecked := true
  retired := true
  held := false
}

safety [reopen_keeps_the_snapshot_base] !(published && restarted) || baseHasEdit
safety [retirement_requires_receipt] !retired || receiptChecked

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { holdCaptured := false } (sequential := true)

#model_check interpreted {} { holdCaptured := true } (sequential := true)

end SnapshotClientRestart
