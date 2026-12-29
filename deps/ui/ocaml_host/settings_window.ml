(* The parent owns the desktop server. Only status, switch values
   and commands cross the pipe. Preferences stay in the locked profile. *)

type child = { pid : int; repo : string; control : Unix.file_descr; mutable presented : bool }

type status = Closed | Open of { pid : int; repo : string; presented : bool }

let current : child option ref = ref None

let status () =
  match !current with
  | Some child -> Open { pid = child.pid; repo = child.repo; presented = child.presented }
  | None -> Closed

let repo =
  match Array.find_index (( = ) "--settings-window") Sys.argv with
  | None -> None
  | Some i when i + 1 < Array.length Sys.argv && Sys.argv.(i+1) <> "" ->
      Some Sys.argv.(i+1)
  | Some _ -> invalid_arg "A settings window requires a graph"

let is_child = Option.is_some repo
let accessory = is_child && Host_platform.is_macos

let read_lines channel ~line ~closed =
  ignore (Thread.create (fun () ->
    Fun.protect ~finally:(fun () -> close_in_noerr channel; Host.enqueue closed)
      (fun () -> try while true do
        let value = input_line channel in
        (* Windows text-mode writers terminate pipe messages with CRLF. *)
        let value =
          if String.ends_with ~suffix:"\r" value then String.sub value 0 (String.length value - 1)
          else value in
        Host.enqueue (fun () -> line value)
      done with End_of_file -> ())) ())

let reload_profile () =
  Platform_native.with_state_lock Platform_native.reload_state_unlocked;
  let changed = !Platform_native.lang <> Platform_native.preferred_lang () in
  if changed then Native_embed.load_dictionary ();
  changed

let refresh_preferences () =
  let new_language = reload_profile () in
  Boot.apply_storage_env ();
  if new_language then Platform_native.doc_reload ();
  Settings_state.poke ()

let refresh_config repo =
  if Runtime.repo () = repo then
    ignore (Sdk_config.read_config repo
      |> Js.Promise.then_ (fun config ->
        Runtime.send (Action.Graph_config_loaded (repo, config));
        Js.Promise.resolve ())
      |> Js.Promise.catch (fun error ->
        Ui_services.log_error ("Settings refresh failed", error);
        Toast.error (I18n.t "ui/save-changes-error");
        Js.Promise.resolve ()))

let notify event = Printf.printf "settings:%s\n%!" event
let recording = ref false
let last_frame = ref 0
let activation_frame = ref None
let presented_reported = ref false

let report_recording ~focused =
  let active = focused && Keyboard_capture.active () in
  if active <> !recording then begin
    recording := active;
    notify ("recording:" ^ string_of_bool active)
  end

let report_frame ~focused ~frame =
  report_recording ~focused;
  last_frame := frame;
  match !activation_frame with
  | Some start when is_child && frame >= start + 2 && not !presented_reported ->
      presented_reported := true;
      notify "presented"
  | _ -> ()

let disconnect child =
  if !current = Some child then begin
    current := None;
    recording := false;
    Unix.close child.control
  end

let close () = Option.iter disconnect !current

let send child command =
  let message = command ^ "\n" in
  let len = String.length message in
  if Unix.write_substring child.control message 0 len <> len then
    failwith "Incomplete settings command"

let update_window command =
  match !current with
  | Some child ->
      (try send child command with Unix.Unix_error (Unix.EPIPE, _, _) -> disconnect child)
  | _ -> ()

let switch_state (state : Ui_services.server_state) =
  Printf.sprintf "@server:%b:%b:%s" state.server_feature_enabled state.server_mcp_enabled state.server_status

let server () = Option.get (Ui_services.desktop_server ())

let spawn ?(prepare = false) ~activate ~prepare_pipe repo =
  let open_file file =
    if Runtime.repo () = repo then begin
      Settings_state.navigate_file file;
      activate ()
    end
  in
  let input, control = Unix.pipe ~cloexec:true () in
  let notifications, output = Unix.pipe ~cloexec:true () in
  let pid =
    try Fun.protect ~finally:(fun () -> Unix.close output; Unix.close input)
      (fun () ->
        prepare_pipe control;
        Host_requests.spawn_auxiliary_window ~stdin:input ~stdout:output
          (["--settings-window"; repo] @ if prepare then ["--prepare-settings"] else []))
    with error -> Unix.close notifications; Unix.close control; raise error
  in
  let child = {pid; repo; control; presented = false} in
  current := Some child;
  read_lines (Unix.in_channel_of_descr notifications)
    ~line:(function
      | "settings:config-file" -> open_file `Config
      | "settings:css-file" -> open_file `Css
      | "settings:preferences" -> refresh_preferences ()
      | "settings:config" -> refresh_config repo
      | "settings:theme" -> Plugin_packages.refresh_active_theme ()
      | command when !current = Some child ->
          (match String.split_on_char ':' command with
           | ["settings"; "presented"] -> child.presented <- true
           | ["settings"; "recording"; active] -> recording := bool_of_string active
           | ["settings"; "http"; value] ->
               let service = server () in
               service.server_set_feature_enabled (bool_of_string value);
               Option.iter Settings_server_view.notify_error (service.server_get_state ()).server_error
           | ["settings"; "mcp"; value] ->
               (match (server ()).server_set_mcp_enabled (bool_of_string value) with
                | Ok () -> ()
                | Error error ->
                    Ui_services.log_error_message error;
                    update_window (switch_state ((server ()).server_get_state ()));
                    update_window "@server-error")
           | _ -> ())
      | _ -> ())
    ~closed:(fun () -> disconnect child);
  ignore (Thread.create (fun () -> ignore (Unix.waitpid [] pid)) ());
  child

let show ~activate ~prepare_pipe tab =
  let graph = Runtime.repo () in
  let request child =
    send child (switch_state ((server ()).server_get_state ()));
    send child (Option.value tab ~default:"")
  in
  let launch () = request (spawn ~activate ~prepare_pipe graph) in
  match !current with
  | Some child when graph = child.repo ->
      (try request child with Unix.Unix_error (Unix.EPIPE, _, _) -> close (); launch ())
  | _ -> close (); launch ()

let install ~accessory_enabled ~prepare_pipe ~raise_window ~quit ~control =
  Keymap_data.update_storage := (fun ~restore ~on_saved compute ->
    Native_shortcuts.update ~restore compute ~on_saved:(fun snapshot ->
      if not is_child then update_window "@shortcuts";
      on_saved snapshot));
  if is_child then begin
    let request key value = notify (key ^ ":" ^ string_of_bool value) in
    Ui_services.register_desktop_server
      { (server ()) with
        server_set_feature_enabled = request "http";
        server_set_mcp_enabled = (fun enabled -> request "mcp" enabled; Ok ()) };
    Settings_state.open_file := (fun file ->
      notify (match file with `Config -> "config-file" | `Css -> "css-file");
      quit ());
    Platform_native.preferences_changed := (fun () -> notify "preferences");
    Plugin_packages.theme_changed := (fun () -> notify "theme");
    Native_embed.config_changed := (fun () -> notify "config");
    (* Native menu tracking can block the parent event loop. Bound
       speculative startup in the child that owns the resources. *)
    let expiry =
      if Array.mem "--prepare-settings" Sys.argv then Some (Host.set_timeout quit 4000)
      else None in
    let visit tab =
      Option.iter Host.clear_timeout expiry;
      activation_frame := Some !last_frame;
      Daemon_client.boot_mark "settings requested";
      Option.iter (fun name ->
        if (Runtime.model ()).Model.phase = Model.Ready then Settings_state.set_tab name
        else Settings_state.open_at name) tab;
      raise_window ()
    in
    Settings_state.open_window := Some visit;
    read_lines stdin ~closed:quit ~line:(fun command ->
      match String.split_on_char ':' command with
      | ["@server"; http; mcp; status] ->
          Native_server_control.receive_switches control
            ~http:(bool_of_string http) ~mcp:(bool_of_string mcp) ~status
      | ["@server-error"] -> Toast.error (I18n.t "ui/save-changes-error")
      | ["@shortcuts"] ->
          Platform_native.with_state_lock Platform_native.reload_state_unlocked;
          Keymap_data.reload_shortcuts ();
          refresh_config (Runtime.repo ())
      | [""] -> visit None
      | _ -> visit (Some command))
  end else begin
    let _unsubscribe = (server ()).server_subscribe
      (fun state -> update_window (switch_state state)) in
    (* Give the menu-to-click interval to AppKit. Expire the unused
       window even if the user leaves the menu open. *)
    if accessory_enabled then
      Settings_state.prepare_window := (fun () ->
        let repo = Runtime.repo () in
        if repo <> "" && Option.is_none !current then
          try
            ignore (spawn ~prepare:true ~activate:raise_window ~prepare_pipe repo)
          with Unix.Unix_error (error, op, _) ->
            Printf.eprintf "Settings preparation failed in %s: %s\n%!" op (Unix.error_message error));
    Settings_state.open_window := Some (show ~activate:raise_window ~prepare_pipe)
  end
