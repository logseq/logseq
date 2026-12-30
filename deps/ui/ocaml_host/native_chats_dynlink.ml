let load ~exe_dir =
  let contents = Filename.dirname exe_dir in
  let path =
    if Filename.basename contents = "Contents"
       && List.mem (Filename.basename exe_dir) ["MacOS"; "Helpers"] then
      Filename.concat contents "Frameworks/logseq_chats_plugin.cmxs"
    else
      Filename.concat exe_dir "../core_plugins/chats/plugin/logseq_chats_plugin.cmxs"
  in
  Dynlink.loadfile path
