let load ~exe_dir =
  let contents = Filename.dirname exe_dir in
  let path =
    if Filename.basename contents = "Contents"
       && List.mem (Filename.basename exe_dir) ["MacOS"; "Helpers"] then
      Filename.concat contents "Frameworks/logseq_mcp_plugin.cmxs"
    else
      Filename.concat exe_dir "../native/mcp/logseq_mcp_plugin.cmxs"
  in
  Dynlink.loadfile path
