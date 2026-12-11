import Veil

/- The placeholder title and its object reference have the same checksum
   projection as the hydrated title on a native client. An API save can
   write that exact text inline to both replicas at the next cursor. -/
veil module InlineTitleReplacement

immutable individual clearsObject : Bool
immutable individual encrypted : Bool

individual serverInline : Bool
individual clientInline : Bool
individual hasObject : Bool
individual waitingForReplay : Bool

after_init {
  serverInline := false
  clientInline := true
  hasObject := true
  waitingForReplay := false
}

action saveSameTitleInline {
  require !serverInline
  serverInline := true
  hasObject := !clearsObject
  waitingForReplay := true
}

action replaySave {
  require waitingForReplay
  clientInline := true
  waitingForReplay := false
}

-- The server uses the object's digest only for a placeholder. A native
-- long title with matching object metadata also uses the object's digest.
safety [same_cursor_implies_same_checksum_projection]
  waitingForReplay || encrypted || ((!serverInline && hasObject) = (clientInline && hasObject))

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { clearsObject := false, encrypted := false } (sequential := true)

#model_check interpreted {} { clearsObject := true, encrypted := false } (sequential := true)

#model_check interpreted {} { clearsObject := true, encrypted := true } (sequential := true)

end InlineTitleReplacement
