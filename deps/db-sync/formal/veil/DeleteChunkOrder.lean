import Veil

/- A stale delete expands to the current subtree. Two independently
   validated journal chunks delete a page, a parent, and a child. -/
veil module DeleteChunkOrder

immutable individual dependentsFirst : Bool
individual firstApplied : Bool
individual page : Bool
individual parent : Bool
individual child : Bool

after_init {
  firstApplied := false
  page := true
  parent := true
  child := true
}

action firstChunk {
  require !firstApplied
  firstApplied := true
  page := dependentsFirst
  parent := dependentsFirst
  child := !dependentsFirst
}

action lastChunk {
  require firstApplied
  page := false
  parent := false
  child := false
}

safety [live_blocks_keep_their_dependencies]
  (!child || (parent && page)) && (!parent || page)

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { dependentsFirst := false } (sequential := true)

#model_check interpreted {} { dependentsFirst := true } (sequential := true)

end DeleteChunkOrder
