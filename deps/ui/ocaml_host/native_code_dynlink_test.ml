let () =
  let exe_dir = Filename.dirname (Unix.realpath Sys.executable_name) in
  Native_code_backend.set_loader (fun () -> Native_code_dynlink.load ~exe_dir);
  if Option.is_some (Native_code_backend.current ()) then
    failwith "CodeMirror was loaded before opening the language picker";
  let names = List.map String.lowercase_ascii (Native_code_backend.languages ()) in
  List.iter (fun name ->
    if not (List.mem name names) then
      failwith ("Missing native code language " ^ name))
    ["rust"; "go"; "clojure"; "slim"];
  if Option.is_none (Native_code_backend.current ()) then
    failwith "The native code editor did not register its backend"
