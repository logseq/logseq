(* Dynlink needs these standard library implementations even if the host
   has no static calls to them. *)
let () = ignore (Sys.opaque_identity (Type.Id.make, Unit.equal))

let load ~exe_dir =
  let contents = Filename.dirname exe_dir in
  let path =
    if Filename.basename exe_dir = "MacOS" && Filename.basename contents = "Contents" then
      Filename.concat contents "Frameworks/logseq_code_editor.cmxs"
    else
      Filename.concat exe_dir "../native/code_editor/logseq_code_editor.cmxs"
  in
  Dynlink.loadfile path
