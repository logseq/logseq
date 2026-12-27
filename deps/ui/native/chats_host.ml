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

let open_channel provider receive =
  let candidates =
    if Sys.win32 then [Filename.concat (Sys.getenv "ProgramFiles") "nodejs/node.exe"]
    else ["/opt/homebrew/bin/node"; "/usr/local/bin/node"; "/usr/bin/node"] in
  let node = List.find Sys.file_exists candidates in
  let input, output = Unix.pipe ~cloexec:true () in
  let reader, child = Unix.pipe ~cloexec:true () in
  let extra = match provider with
    | "claude" -> ["HOME"; "PATH"; "USERPROFILE"; "LOGSEQ_CLAUDE_BIN"; "XDG_RUNTIME_DIR"; "DISPLAY"; "DBUS_SESSION_BUS_ADDRESS"]
    | "anthropic" -> ["ANTHROPIC_API_KEY"]
    | _ -> [] in
  let env = (extra @ ["SystemRoot"; "TEMP"; "TMPDIR"; "LANG"]) |> List.filter_map (fun key ->
    Option.map (fun v -> key ^ "=" ^ v) (Sys.getenv_opt key)) |> Array.of_list in
  let pid =
    try Unix.create_process_env node
      [|node; "--input-type=module"; "--eval"; Chats_worker.source; "--"; "--logseq-chats"|]
      env input child Unix.stderr
    with e -> List.iter Unix.close [input; output; reader; child]; raise e in
  Unix.close input;
  Unix.close child;
  let write = writer (Unix.out_channel_of_descr output) in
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
    ignore (Unix.waitpid [] pid)) ());
  write
let base64 = Platform.base64_encode
let pairing = None
let unavailable = "node"

type grant = Agent_host.session
let principal id = Agent_access.Chats id
let grant id = List.nth_opt (Agent_host.for_caller (principal id)) 0
let observe = Agent_host.observe
let finish id =
  Option.iter (fun (s:grant) ->
    Agent_host.cancel_pending s;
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
let deliver id files =
  Option.iter (fun f -> f (List.map Ui_dom_native.file_of_json files); Runtime.flush ())
    (Hashtbl.find_opt receivers id)

let command () = ""
