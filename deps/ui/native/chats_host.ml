(* Preserve ask/cancel ordering without blocking the render thread on a full pipe. *)
let writer output =
  let queue = Queue.create () and lock = Mutex.create () and ready = Condition.create () in
  let rec loop () =
    let next = Mutex.protect lock (fun () ->
      while Queue.is_empty queue do Condition.wait ready lock done;
      Queue.take queue) in
    match next with
    | None -> ()
    | Some line -> output_string output line; flush output; loop () in
  ignore (Thread.create (fun () ->
    (try loop () with Sys_error _ -> ());
    close_out_noerr output) ());
  fun line -> Mutex.protect lock (fun () -> Queue.add line queue; Condition.signal ready)

let regular_file path =
  match Unix.stat path with
  | stat -> stat.Unix.st_kind = Unix.S_REG
  | exception Unix.Unix_error _ -> false

let node_version path =
  try
    let channel = Unix.open_process_args_in path [|path; "--version"|] in
    let line = try input_line channel with End_of_file -> "" in
    match Unix.close_process_in channel, String.split_on_char '.' line with
    | Unix.WEXITED 0, major :: _
      when String.length major > 1 && major.[0] = 'v' ->
        int_of_string_opt (String.sub major 1 (String.length major - 1))
    | _ -> None
  with Unix.Unix_error _ | Sys_error _ -> None

let path_environment () =
  match Sys.getenv_opt "PATH" with
  | Some path -> Some path
  | None when Sys.win32 ->
      Unix.environment ()
      |> Array.to_list
      |> List.find_map (fun entry ->
           if String.length entry > 5
              && String.lowercase_ascii (String.sub entry 0 5) = "path="
           then Some (String.sub entry 5 (String.length entry - 5))
           else None)
  | None -> None

let find_node () =
  let separator = if Sys.win32 then ';' else ':' in
  let executable = if Sys.win32 then "node.exe" else "node" in
  path_environment ()
  |> Option.value ~default:""
  |> String.split_on_char separator
  |> List.filter_map (fun dir ->
       if dir = "" then None
       else
         let path = Filename.concat dir executable in
         if regular_file path then Some path else None)
  |> List.find_map (fun path ->
       match node_version path with
       | Some major when major >= 22 -> Some path
       | _ -> None)

let open_channel provider receive =
  let input, output = Unix.pipe ~cloexec:true () in
  let reader, child = Unix.pipe ~cloexec:true () in
  let write = writer (Unix.out_channel_of_descr output) in
  let close_fd fd = try Unix.close fd with Unix.Unix_error _ -> () in
  let fail () =
    write None;
    List.iter close_fd [reader; child];
    (* Keep the stdin pipe open while the writer drains, then close it only
       after output reaches end-of-file. Closing it first can make a queued
       write raise SIGPIPE and terminate the native process. *)
    let drain = Unix.in_channel_of_descr input in
    (try
       while true do ignore (input_byte drain) done
     with End_of_file | Sys_error _ -> ());
    close_in_noerr drain;
    Host.enqueue (fun () -> receive None)
  in
  (* Version managers can do real work before answering --version. Resolve
     and spawn off the render thread; queued input is still ordered. *)
  ignore (Thread.create (fun () ->
    match find_node () with
    | None -> fail ()
    | Some node ->
        let extra = match provider with
          | "claude" -> ["LOGSEQ_CLAUDE_BIN"; "XDG_RUNTIME_DIR"; "DISPLAY"; "DBUS_SESSION_BUS_ADDRESS"]
          | "anthropic" -> ["ANTHROPIC_API_KEY"]
          | _ -> [] in
        let env = (extra @ ["HOME"; "USERPROFILE"; "PATH"; "SystemRoot"; "TEMP"; "TMPDIR"; "LANG"]) |> List.filter_map (fun key ->
          let value = if key = "PATH" then path_environment () else Sys.getenv_opt key in
          Option.map (fun v -> key ^ "=" ^ v) value) |> Array.of_list in
        try
          let pid = Unix.create_process_env node
            [|node; "--input-type=module"; "--eval"; Chats_worker.source; "--"; "--logseq-chats"|]
            env input child Unix.stderr in
          Unix.close input;
          Unix.close child;
          let channel = Unix.in_channel_of_descr reader in
          ignore (Thread.create (fun () ->
            (try
               while true do
                 let data = Js.Json.parseExn (input_line channel) in
                 Host.enqueue (fun () -> receive (Some data))
               done
             with End_of_file | Sys_error _ | Yojson.Json_error _ -> ());
            close_in_noerr channel;
            Host.enqueue (fun () -> receive None);
            ignore (Unix.waitpid [] pid)) ())
        with _ -> fail ()) ());
  write
let base64 = Platform.base64_encode
let pairing = None
let unavailable = "node"

type grant = Agent_host.session
let principal id = Agent_access.Chats id
let grant id = List.nth_opt (Agent_host.for_caller (principal id)) 0
let observe = Agent_host.observe
let cancel_pending = Agent_host.cancel_pending
let finish id =
  Option.iter (fun (s:grant) ->
    cancel_pending s;
    if s.once then Agent_host.revoke s) (grant id)
let revoke id = List.iter Agent_host.revoke (Agent_host.for_caller (principal id))
let access id on_grant = Agent_controls.view (principal id) ~on_grant
let label id = Option.map (fun (s:grant) -> Agent_controls.pane_name s.access.source.id) (grant id)
let confirmation id = match grant id with
  | Some ({pending=Some approval; _} as s) -> Agent_controls.confirmation s approval
  | _ -> Lui_elements.spacer []
let tools s =
  try Some (List.map Js.Json.of_yojson (Agent_host.chat_tools s))
  with Agent_contract.Reject _ -> None
let invoke s ~valid name args reply =
  let args = Yojson.Safe.from_string (Js.Json.stringify args) in
  ignore (Js.Promise.then_ (fun result ->
    if valid () then reply (Js.Json.of_yojson result);
    Js.Promise.resolve ()) (Agent_host.invoke ~valid s name args))

let receivers : (int, Ui_services.file list -> unit) Hashtbl.t = Hashtbl.create 4
let listen scope id callback =
  Hashtbl.replace receivers id callback;
  Signal.on_dispose scope (fun () -> Hashtbl.remove receivers id)
let deliver_files id files =
  Option.iter (fun f -> f files; Runtime.flush ()) (Hashtbl.find_opt receivers id)
let deliver id files = deliver_files id (List.map Ui_dom_native.file_of_json files)

(* Reuse the editor's checked file opener. Read only after the composer has
   validated the file types and aggregate size and the user has confirmed. *)
let confirm_paths id ~open_file paths =
  let file path =
    let length = match Unix.stat path with
      | stat when stat.st_kind = Unix.S_REG -> stat.st_size
      | _ | exception Unix.Unix_error _ -> 0 in
    let read () =
      try
        match open_file path with
        | None -> Ui_task.reject (Failure "Cannot open clipboard file")
        | Some channel ->
            Fun.protect ~finally:(fun () -> close_in_noerr channel) (fun () ->
              if in_channel_length channel <> length then failwith "Clipboard file changed";
              Ui_task.resolve (really_input_string channel length))
      with error -> Ui_task.reject error in
    { Ui_services.file_name=Filename.basename path; file_parent_name=None;
      file_size=float length; file_relative_path=None; file_last_modified=None;
      file_fs_path=Some path; file_text=read; file_binary=read } in
  Option.iter (fun receiver ->
    Dialogs_state.ask ~title:(I18n.t "chats/paste-title") ~desc:(I18n.t "chats/paste-description")
      ~details:(String.concat "\n" (List.map Asset_dom.display_clipboard_path paths))
      ~destructive:false ~autofocus_confirm:false
      ~on_confirm:(fun () ->
        if Option.exists ((==) receiver) (Hashtbl.find_opt receivers id) then
          receiver (List.map file paths)) ()) (Hashtbl.find_opt receivers id)

let command () = ""
