(* Keep implementations imported by the plugin in the host even when the
   host itself has no static calls to them. *)
let () =
  ignore (Sys.opaque_identity
    (Type.Id.make, Unit.equal, Codemirror_unicode.Grapheme.find_cluster_break,
     Codemirror_unicode.Column.count_column))

let load ~exe_dir =
  let contents = Filename.dirname exe_dir in
  let path =
    if Filename.basename contents = "Contents"
       && List.mem (Filename.basename exe_dir) ["MacOS"; "Helpers"] then
      Filename.concat contents "Frameworks/logseq_code_editor.cmxs"
    else
      Filename.concat exe_dir "../native/code_editor/logseq_code_editor.cmxs"
  in
  Dynlink.loadfile path
