let open_channel receive =
  let dispatch = Chats_channel.create (fun json ->
    Host.enqueue (fun () -> receive (Some (Native_json.js_of_yojson json)))) in
  fun cmd -> dispatch (Option.map Native_json.yojson_of_js cmd)

let base64 = Platform.base64_encode
let refresh_preferences () = Platform.with_state_lock Platform.reload_state_unlocked
let pairing = None
let unavailable = "network"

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
  try Some (List.map Native_json.js_of_yojson (Agent_host.chat_tools s))
  with Agent_contract.Reject _ -> None
let invoke s ~valid name args reply =
  let args = Native_json.yojson_of_js args in
  ignore (Js.Promise.then_ (fun result ->
    if valid () then reply (Native_json.js_of_yojson result);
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
