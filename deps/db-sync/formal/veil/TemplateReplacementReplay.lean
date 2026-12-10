import Veil

/- The first block of a template or paste fills an existing empty target. The later blocks
   have independent identities. A remote deletion can remove only the
   first of those edits while leaving a valid placement for the copies. -/
veil module TemplateReplacementReplay

immutable individual rememberPlacement : Bool
immutable individual separateReplacement : Bool
immutable individual paste : Bool
immutable individual abortOnDeletedBufferSave : Bool
individual queued : Bool
individual targetLive : Bool
individual pageLive : Bool
individual beforeImage : Bool
individual prepared : Bool
individual writesTarget : Bool
individual writesPage : Bool
individual copiesReplacement : Bool
individual sendsCopies : Bool

after_init {
  queued := false
  targetLive := true
  pageLive := true
  beforeImage := false
  prepared := false
  writesTarget := false
  writesPage := false
  copiesReplacement := false
  sendsCopies := false
}

action applyOffline {
  require !queued && targetLive && pageLive
  queued := true
}

action deleteTarget {
  require queued && targetLive && !prepared
  targetLive := false
  beforeImage := true
}

action deletePage {
  require queued && !prepared
  pageLive := false
  targetLive := false
}

action reopen {
  require beforeImage && !prepared
  beforeImage := false
}

action prepare {
  require queued && !prepared
  prepared := true
  writesTarget := targetLive
  writesPage := !paste && !targetLive && pageLive && (beforeImage || rememberPlacement) && !separateReplacement
  copiesReplacement := paste && !targetLive && pageLive && (beforeImage || rememberPlacement) && !separateReplacement
  sendsCopies := targetLive ||
    (pageLive && (beforeImage || rememberPlacement) && !abortOnDeletedBufferSave)
}

safety [delete_wins_for_the_replaced_block] targetLive || !writesTarget
safety [fallback_preserves_the_destination_page] !writesPage
safety [fallback_does_not_copy_the_deleted_replacement] !copiesReplacement
safety [independent_copies_keep_a_surviving_placement] !prepared || !pageLive || sendsCopies

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { rememberPlacement := false, separateReplacement := false, paste := false, abortOnDeletedBufferSave := false } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { rememberPlacement := false, separateReplacement := true, paste := false, abortOnDeletedBufferSave := false } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { rememberPlacement := true, separateReplacement := false, paste := true, abortOnDeletedBufferSave := false } (sequential := true)

-- The preparatory editor save used to abort before applying the fallback.
set_option veil.violationIsError false in
#model_check interpreted {} { rememberPlacement := true, separateReplacement := true, paste := false, abortOnDeletedBufferSave := true } (sequential := true)

#model_check interpreted {} { rememberPlacement := true, separateReplacement := true, paste := false, abortOnDeletedBufferSave := false } (sequential := true)

#model_check interpreted {} { rememberPlacement := true, separateReplacement := true, paste := true, abortOnDeletedBufferSave := false } (sequential := true)

end TemplateReplacementReplay
