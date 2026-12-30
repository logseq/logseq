(* Desktop API/MCP server lifecycle and settings state.

   The HTTP transport runs on connection threads, but every operation
   exposed here is main-thread UI control. State changes are broadcast
   through the Ui_services desktop-server hook so settings and chrome
   observe one source of truth. *)

type control =
  { server : Native_desktop_server.t
  ; mutex : Mutex.t
  ; mutable state : Ui_services.server_state
  ; mutable listeners : (Ui_services.server_state -> unit) list
  }

let control : control option ref = ref None

let token_of_config (token : Native_server_config.token) : Ui_services.server_token =
  { server_token_name = token.server_token_name
  ; server_token_value = token.server_token_value
  }

let token_to_config (token : Ui_services.server_token) : Native_server_config.token =
  { server_token_name = token.server_token_name
  ; server_token_value = token.server_token_value
  }

let storage_feature_enabled () =
  match Platform_native.local_storage_get "http-server-enabled" with
  | Some "true" | Some "\"true\"" -> true
  | _ -> false

let state_of_config status error (config : Native_server_config.config) : Ui_services.server_state =
  { server_status = status
  ; server_error = error
  ; server_host = config.host
  ; server_port = config.port
  ; server_tokens = List.map token_of_config config.tokens
  ; server_autostart = config.autostart
  ; server_mcp_enabled = config.mcp_enabled
  ; server_feature_enabled = storage_feature_enabled ()
  }

let config_of_state (state : Ui_services.server_state) : Native_server_config.config =
  { host = state.server_host
  ; port = state.server_port
  ; tokens = List.map token_to_config state.server_tokens
  ; autostart = state.server_autostart
  ; mcp_enabled = state.server_mcp_enabled
  }

let initial_state () =
  match Native_server_config.load () with
  | config -> state_of_config "stopped" None config
  | exception exn ->
      state_of_config "error" (Some (Printexc.to_string exn)) Native_server_config.default

let publish t =
  let listeners =
    Mutex.lock t.mutex;
    let listeners = t.listeners in
    Mutex.unlock t.mutex;
    listeners
  in
  List.iter (fun listener -> try listener t.state with _ -> ()) listeners

let replace_state ?bound_port t status error =
  Mutex.lock t.mutex;
  t.state <-
    { t.state with
      server_status = status
    ; server_error = error
    ; server_port = Option.value bound_port ~default:t.state.server_port
    };
  Mutex.unlock t.mutex;
  publish t

let get_state t =
  Mutex.lock t.mutex;
  let state = t.state in
  Mutex.unlock t.mutex;
  state

let subscribe t listener =
  Mutex.lock t.mutex;
  t.listeners <- listener :: t.listeners;
  Mutex.unlock t.mutex;
  listener (get_state t);
  fun () ->
    Mutex.lock t.mutex;
    t.listeners <- List.filter (fun existing -> existing != listener) t.listeners;
    Mutex.unlock t.mutex

let current_config t = config_of_state (get_state t)

let result_of_error error = match error with Some error -> Error error | None -> Ok ()

let start t =
  let state = get_state t in
  match state.server_status with
  | "running" | "starting" -> Ok ()
  | _ ->
      replace_state t "starting" None;
      let config = current_config t in
      (match Native_desktop_server.start t.server config with
       | Ok port -> replace_state ~bound_port:port t "running" None
       | Error error -> replace_state t "error" (Some error));
      result_of_error (get_state t).server_error

let stop t =
  let state = get_state t in
  if state.server_status = "stopped" || state.server_status = "closed" then Ok ()
  else begin
    replace_state t "closing" None;
    Native_desktop_server.stop t.server;
    replace_state t "closed" None;
    Ok ()
  end

let restart t =
  ignore (stop t);
  start t

let set_config t (patch : Ui_services.server_config_patch) =
  try
    let updated =
      Native_server_config.save_patch
        { Native_server_config.patch_host = patch.patch_host
        ; patch_port = patch.patch_port
        ; patch_tokens =
            Option.map (fun tokens -> List.map token_to_config tokens) patch.patch_tokens
        ; patch_autostart = patch.patch_autostart
        ; patch_mcp_enabled = patch.patch_mcp_enabled
        }
    in
    Native_desktop_server.update_config t.server updated;
    let status = (get_state t).server_status in
    Mutex.lock t.mutex;
    t.state <- state_of_config status None updated;
    Mutex.unlock t.mutex;
    publish t;
    Ok ()
  with exn -> Error (Printexc.to_string exn)

let empty_patch : Ui_services.server_config_patch =
  { patch_host = None
  ; patch_port = None
  ; patch_tokens = None
  ; patch_autostart = None
  ; patch_mcp_enabled = None
  }

let save_feature_enabled t enabled =
  Platform_native.local_storage_set "http-server-enabled"
    (if enabled then "\"true\"" else "\"false\"");
  Mutex.lock t.mutex;
  t.state <- { t.state with server_feature_enabled = enabled };
  Mutex.unlock t.mutex;
  publish t

let set_mcp_enabled t enabled =
  match set_config t {empty_patch with patch_mcp_enabled = Some enabled} with
  | Error _ as error -> error
  | Ok () ->
      let state = get_state t in
      if enabled && not state.server_feature_enabled then save_feature_enabled t true;
      if state.server_status = "running" then restart t
      else if enabled then start t
      else Ok ()

(* Only status and switch values cross the Settings pipe. Server credentials
   and listener lifecycle stay with the owning window. *)
let receive_switches t ~http ~mcp ~status =
  Mutex.protect t.mutex (fun () ->
    t.state <- {t.state with server_feature_enabled = http; server_mcp_enabled = mcp; server_status = status});
  publish t

let init ?loopback ~lifecycle invoke =
  match !control with
  | Some t -> t
  | None ->
      let t =
        { server = Native_desktop_server.create ?loopback ~lifecycle invoke
        ; mutex = Mutex.create ()
        ; state = initial_state ()
        ; listeners = []
        }
      in
      control := Some t;
      Ui_services.register_desktop_server
        { server_get_state = (fun () -> get_state t)
        ; server_subscribe = (fun listener -> subscribe t listener)
        ; server_start = (fun () -> start t)
        ; server_stop = (fun () -> stop t)
        ; server_restart = (fun () -> restart t)
        ; server_set_config = (fun patch -> set_config t patch)
        ; server_set_feature_enabled = (fun enabled ->
            save_feature_enabled t enabled;
            ignore (if enabled then start t else stop t))
        ; server_set_mcp_enabled = set_mcp_enabled t
        };
      t

let autostart t =
  let state = get_state t in
  if state.server_autostart && state.server_feature_enabled then ignore (start t)

let shutdown () =
  match !control with
  | Some t -> Native_desktop_server.stop t.server
  | None -> ()

let register_agent ~live ~create_transport =
  match !control with
  | None -> Error "Desktop server unavailable"
  | Some t -> Native_desktop_server.register_agent t.server ~live ~create_transport
