import Veil

/- After the first journal page is durable, the server has another page
   available while the first page's title download is still in flight. -/
veil module JournalTitleHydration

immutable individual waitForDownload : Bool
immutable individual retryOnHello : Bool
individual firstPage : Bool
individual titleReady : Bool
individual connected : Bool
individual fetching : Bool
individual receivedHello : Bool
individual tested : Bool
individual secondPage : Bool

after_init {
  firstPage := false
  titleReady := false
  connected := true
  fetching := false
  receivedHello := false
  tested := false
  secondPage := false
}

action installFirstPage {
  require connected && !firstPage
  firstPage := true
  fetching := true
}

action finishDownload {
  require connected && fetching
  fetching := false
  titleReady := true
}

action disconnect {
  require connected
  connected := false
  fetching := false
}

action reconnect {
  require !connected
  connected := true
  receivedHello := firstPage
  fetching := firstPage && !titleReady && retryOnHello
}

action serverHasAnotherPage {
  require connected && firstPage && !tested
  tested := true
  secondPage := titleReady || !waitForDownload
}

safety [available_journal_can_advance] !tested || secondPage
safety [hello_resumes_an_unfinished_title] !connected || !receivedHello || titleReady || fetching

#gen_spec

set_option veil.violationIsError false in
#model_check interpreted {} { waitForDownload := true, retryOnHello := true } (sequential := true)

set_option veil.violationIsError false in
#model_check interpreted {} { waitForDownload := false, retryOnHello := false } (sequential := true)

#model_check interpreted {} { waitForDownload := false, retryOnHello := true } (sequential := true)

end JournalTitleHydration
