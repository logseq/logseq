import Veil

/- A user applies a template beside a block while offline. The copy is
   recorded with its own block UUIDs. The destination sibling can be
   deleted, and the source template can be deleted independently. -/
veil module TemplateCopyReplay

immutable individual rememberPlacement : Bool
immutable individual replayCapturedCopy : Bool
immutable individual deleteSource : Bool
individual queued : Bool
individual siblingLive : Bool
individual pageLive : Bool
individual sourceLive : Bool
individual beforeImage : Bool
individual prepared : Bool
individual sendsCopy : Bool
individual sendsTemplateLink : Bool

after_init {
  queued := false
  siblingLive := true
  pageLive := true
  sourceLive := true
  beforeImage := false
  prepared := false
  sendsCopy := false
  sendsTemplateLink := false
}

action applyTemplateOffline {
  require !queued && siblingLive && pageLive && sourceLive
  queued := true
}

action deleteSiblingAndParent {
  require queued && siblingLive && !prepared
  siblingLive := false
  beforeImage := true
}

action deleteTemplate {
  require deleteSource && queued && !prepared
  sourceLive := false
}

action deletePage {
  require !prepared
  pageLive := false
}

action reopen {
  require beforeImage && !prepared
  beforeImage := false
}

action prepareCopy {
  require queued && !prepared
  prepared := true
  sendsCopy := pageLive && (siblingLive || beforeImage || rememberPlacement) &&
    (sourceLive || replayCapturedCopy)
  sendsTemplateLink := sendsCopy && sourceLive
}

safety [a_surviving_page_preserves_the_applied_copy] !(prepared && pageLive) || sendsCopy
safety [a_prepared_template_link_has_a_live_source] !sendsTemplateLink || sourceLive
safety [a_surviving_source_keeps_its_template_link] !sendsCopy || !sourceLive || sendsTemplateLink

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { rememberPlacement := false, replayCapturedCopy := false, deleteSource := false } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { rememberPlacement := true, replayCapturedCopy := false, deleteSource := true } (sequential := true)

#model_check interpreted {} { rememberPlacement := true, replayCapturedCopy := true, deleteSource := true } (sequential := true)

end TemplateCopyReplay
