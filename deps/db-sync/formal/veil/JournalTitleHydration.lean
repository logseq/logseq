import Veil

/- After the first journal page is durable, the server has another page
   available while the first page's title download is still in flight. -/
veil module JournalTitleHydration

immutable individual waitForDownload : Bool
individual firstPage : Bool
individual titleReady : Bool
individual tested : Bool
individual secondPage : Bool

after_init {
  firstPage := false
  titleReady := false
  tested := false
  secondPage := false
}

action installFirstPage {
  require !firstPage
  firstPage := true
}

action finishDownload {
  require firstPage
  titleReady := true
}

action serverHasAnotherPage {
  require firstPage && !tested
  tested := true
  secondPage := titleReady || !waitForDownload
}

safety [available_journal_can_advance] !tested || secondPage

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { waitForDownload := true } (sequential := true)

#model_check interpreted {} { waitForDownload := false } (sequential := true)

end JournalTitleHydration
