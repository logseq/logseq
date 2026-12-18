(* Native windows have independent UI runtimes and share the graph daemon.
   The parent sends a tab name (or an empty line to raise the window).
   Notifications carry no preferences: the locked profile and graph remain
   the source of truth. Closing the parent pipe also closes the window. *)

type child = { pid : int; repo : string; control : Unix.file_descr }
let current : child option ref = ref None

let repo =
  match Array.find_index (( = ) "--settings-window") Sys.argv with
  | None -> None
  | Some i when i + 1 < Array.length Sys.argv && Sys.argv.(i+1) <> "" ->
      Some Sys.argv.(i+1)
  | Some _ -> invalid_arg "A settings window requires a graph"

let is_child = Option.is_some repo

let read_lines channel ~line ~closed =
  ignore (Thread.create (fun () ->
    Fun.protect ~finally:(fun () -> close_in_noerr channel; Host.enqueue closed)
      (fun () -> try while true do
        let value = input_line channel in
        Host.enqueue (fun () -> line value)
      done with End_of_file -> ())) ())

let refresh_preferences () =
  Platform_native.with_state_lock Platform_native.reload_state_unlocked;
  Boot.apply_storage_env ();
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

let disconnect child =
  if !current = Some child then begin
    current := None;
    Unix.close child.control
  end

let close () = Option.iter disconnect !current

let spawn ~activate ~prepare_pipe repo =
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
          ["--settings-window"; repo])
    with error -> Unix.close notifications; Unix.close control; raise error
  in
  let child = {pid; repo; control} in
  current := Some child;
  read_lines (Unix.in_channel_of_descr notifications)
    ~line:(function
      | "settings:config-file" -> open_file `Config
      | "settings:css-file" -> open_file `Css
      | "settings:preferences" -> refresh_preferences ()
      | "settings:config" -> refresh_config repo
      | "settings:theme" ->
          Plugin_packages.restore_active_theme ();
          Plugin_packages.reapply_theme ()
      | _ -> ())
    ~closed:(fun () -> disconnect child);
  ignore (Thread.create (fun () -> ignore (Unix.waitpid [] pid)) ());
  child

let show ~activate ~prepare_pipe tab =
  let graph = Runtime.repo () in
  let send child =
    let message = Option.value tab ~default:"" ^ "\n" in
    let len = String.length message in
    if Unix.write_substring child.control message 0 len <> len then failwith "Incomplete settings command"
  in
  let launch () = send (spawn ~activate ~prepare_pipe graph) in
  match !current with
  | Some child when graph = child.repo ->
      (try send child with Unix.Unix_error (Unix.EPIPE, _, _) -> close (); launch ())
  | _ -> close (); launch ()

let install ~prepare_pipe ~raise_window ~quit =
  if is_child then begin
    let notify event = Printf.printf "settings:%s\n%!" event in
    Settings_state.open_file := (function `Config -> notify "config-file" | `Css -> notify "css-file");
    Platform_native.preferences_changed := (fun () -> notify "preferences");
    Plugin_packages.theme_changed := (fun () -> notify "theme");
    Native_embed.config_changed := (fun () -> notify "config");
    let visit tab =
      Option.iter (fun name ->
        if (Runtime.model ()).Model.phase = Model.Ready then Settings_state.set_tab name
        else Settings_state.open_at name) tab;
      raise_window ()
    in
    Settings_state.open_window := Some visit;
    read_lines stdin ~closed:quit ~line:(function "" -> visit None | tab -> visit (Some tab))
  end else begin
    Settings_state.open_window := Some (show ~activate:raise_window ~prepare_pipe)
  end
