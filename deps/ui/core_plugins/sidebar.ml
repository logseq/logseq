let () =
  Logseq.register_sidebar "logseq.sidebar"
    (Logseq.sidebar ~header:[|"graph"; "navigation"|] ~body:[|"favorites"; "recents"|])
