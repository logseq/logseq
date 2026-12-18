import Veil

/- A full acceptance or the accepted prefix of a rejection can arrive before
   the client's journal contains the receipt for this edit. -/
veil module UploadJournalConfirmation

immutable individual clearOnAck : Bool
individual accepted : Bool
individual pending : Bool
individual displayed : Bool
individual installed : Bool

after_init {
  accepted := false
  pending := true
  displayed := true
  installed := false
}

action acceptUpload {
  require !accepted
  accepted := true
  if clearOnAck then {
    pending := false
  }
}

action replayPrefix {
  require accepted && !installed
  displayed := pending
}

action replayReceipt {
  require accepted && !installed
  installed := true
  pending := false
  displayed := true
}

safety [accepted_edit_stays_visible] displayed

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { clearOnAck := true } (sequential := true)

#model_check interpreted {} { clearOnAck := false } (sequential := true)

end UploadJournalConfirmation
