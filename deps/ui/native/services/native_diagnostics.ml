(* The host, the platform logger and the viewer share one process-local file. *)
let default_path = Lazy.Mutexed.from_fun (fun () ->
  try
    let file = Filename.temp_file "logseq_native_host-" ".log" in
    at_exit (fun () -> try Sys.remove file with Sys_error _ -> ());
    Some file
  with Sys_error _ -> None)

let path () =
  match Sys.getenv_opt "LOGSEQ_NATIVE_DEBUG_LOG" with
  | Some file when file <> "" -> Some file
  | _ -> Lazy.Mutexed.force default_path

let open_log () =
  Option.bind (path ()) (fun file ->
    try
      let fd = Unix.openfile file
        [Unix.O_WRONLY; Unix.O_APPEND; Unix.O_CREAT; Unix.O_NONBLOCK; Unix.O_CLOEXEC] 0o600 in
      match (Unix.fstat fd).st_kind with
      | Unix.S_REG -> Some (Unix.out_channel_of_descr fd)
      | _ | exception Unix.Unix_error _ -> Unix.close fd; None
    with Unix.Unix_error _ -> None)

let append message =
  Option.iter (fun oc ->
    Fun.protect ~finally:(fun () -> close_out_noerr oc) (fun () ->
      try Printf.fprintf oc "%s\n" message with Sys_error _ -> ())) (open_log ())

let error message =
  Printf.eprintf "%s\n%!" message;
  append message
