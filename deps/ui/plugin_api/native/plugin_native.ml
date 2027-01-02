let refresh_preferences () = Platform.with_state_lock Platform.reload_state_unlocked
let base64_encode = Platform.base64_encode
let enqueue = Host.enqueue
let js_of_yojson = Native_json.js_of_yojson
let yojson_of_js = Native_json.yojson_of_js
let file_of_json = Ui_dom_native.file_of_json
let display_clipboard_path = Asset_dom.display_clipboard_path
let endpoint ~path ~handle ~announce = Native_desktop_server.{ path; handle; announce }

module Agent = struct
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
end

module Entry = struct
  type installer = attach:(string -> string array -> unit) -> unit
  let entry : installer option ref = ref None
  let register install = entry := Some install
  let install ~attach =
    match !entry with
    | None -> invalid_arg "Native plugin did not register an entry point"
    | Some run -> run ~attach
end
