(* The native listener knows only a shortcut. Resolve the destination in
   the editor process, from the current profile and local graph list. *)
let preferred_repo () =
  let repos = Daemon_client.list_repo_names ()
    |> List.filter_map (function Wire.String repo when repo <> "logseq_db_upload-temp" -> Some repo | _ -> None)
    |> List.sort String.compare in
  match List.find_map (fun key ->
    Option.bind (Platform_native.local_storage_get key)
      (fun repo -> if List.mem repo repos then Some repo else None))
      [Boot.capture_preference; "ls-last-repo"] with
  | Some _ as preferred -> preferred
  | None -> List.nth_opt repos 0

external keycode : string -> int = "logseq_native_quick_capture_keycode"
let supports_key key = keycode key >= 0
external configure : string -> int -> int = "logseq_native_configure_capture"

type binding = Disabled | Recording | Shortcut of Keymap_data.global_hotkey

let executables () =
  let host = Unix.realpath Sys.executable_name in
  let dir = Filename.dirname host in
  if Filename.basename dir = "MacOS" then
    let helpers = Filename.concat (Filename.dirname dir) "Helpers" in
    Filename.concat helpers "LogseqCapture", Filename.concat helpers "LogseqQuickAdd"
  else Filename.concat dir "LogseqCapture", host

let launch_editor () =
  let _, editor = executables () in
  if editor <> Unix.realpath Sys.executable_name then begin
    let args = Array.copy Sys.argv in
    args.(0) <- editor;
    Unix.execv editor args
  end

(* The standalone panel can switch graphs, so both entry points claim
   the profile before reading any draft. *)
let try_lock_editor () =
  let directory = Platform_native.app_support_dir () in
  Platform_native.mkdir_p directory;
  let fd = Unix.openfile (Filename.concat directory "quick-capture-editor.lock")
    [Unix.O_RDWR; Unix.O_CREAT; Unix.O_CLOEXEC] 0o600 in
  match Unix.lockf fd Unix.F_TLOCK 0 with
  | () -> Some (fun () -> Unix.close fd)
  | exception Unix.Unix_error ((Unix.EACCES | Unix.EAGAIN), _, _) ->
      Unix.close fd;
      None
  | exception error -> Unix.close fd; raise error

let install () =
  let directory = Platform_native.app_support_dir () in
  Platform_native.mkdir_p directory;
  let name = "com.logseq.capture." ^ Daemon_client.sha256_hex (Unix.realpath directory) in
  let executable, editor = executables () in
  let login = Capture_login.create ~listener:executable ~editor ~name ~directory in
  let lock = Unix.openfile (Filename.concat directory "quick-capture.lock")
    [Unix.O_RDWR; Unix.O_CREAT; Unix.O_CLOEXEC] 0o600 in
  let owner = ref false in
  let desired = Atomic.make None in
  let reload () = Atomic.set desired (Keymap_data.effective_quick_capture_hotkey ()) in
  Keymap_data.on_shortcuts_changed (fun _ -> reload (); Bridge.wakeup ());
  let preferences = ref None in
  let stamp path =
    match Unix.stat path with
    | state -> Some state.Unix.st_ino
    | exception Unix.Unix_error (Unix.ENOENT, _, _) -> None in
  let refresh () =
    if not !owner then begin
      match Unix.lockf lock Unix.F_TLOCK 0 with
      | () -> owner := true
      | exception Unix.Unix_error ((Unix.EACCES | Unix.EAGAIN), _, _) -> ()
    end;
    let files = Some (stamp (Platform_native.state_file ()),
                      stamp (Platform_native.deferred_preferences_file ())) in
    if files <> !preferences then begin
      preferences := files;
      Native_embed.with_entry_lock (fun () ->
        let backups = Settings_state.automatic_backups () in
        Platform_native.with_state_lock Platform_native.reload_state_unlocked;
        if backups <> Settings_state.automatic_backups () then
          Host.enqueue Settings_state.poke;
        Keymap_data.reload_shortcuts ();
        reload ())
    end
  in
  let started = ref false and pending = ref false in
  let start () =
    let env = Unix.environment () |> Array.to_list
      |> List.filter (fun value -> not (String.starts_with ~prefix:"LOGSEQ_NATIVE_INPUT_FIFO=" value))
      |> Array.of_list in
    let pid = Host_requests.spawn_native_window ~env executable [name; editor] in
    started := true;
    ignore (Thread.create (fun () ->
      ignore (Unix.waitpid [] pid);
      Host.enqueue (fun () -> started := false; pending := true)) ())
  in
  let managed = ref false in
  let apply = function
    | Disabled ->
        Option.iter Capture_login.disable login;
        managed := false;
        configure name (-1)
    | Recording -> configure name 0
    | Shortcut hotkey ->
        let code = (hotkey.modifiers lsl 8) lor keycode hotkey.key in
        Option.iter (fun (job : Capture_login.t) ->
          if not !managed then begin
            (* Retire the session-only listener on the first installed launch. *)
            if not (Sys.file_exists job.plist) then ignore (configure name (-1));
            Capture_login.start job code;
            managed := true
          end) login;
        let result = configure name code in
        if result = 1 then Option.iter (fun job -> Capture_login.remember job code) login;
        result
  in
  let failure_key = "quick-capture-registration" in
  let next_poll = ref 0. and last = ref None and failure = ref None in
  let update ~recording now =
    let poll = now >= !next_poll in
    if poll then begin next_poll := now +. 0.5; refresh () end;
    if !owner then begin
      let target = match Atomic.get desired with
        | None -> Disabled
        | Some _ when recording -> Recording
        | Some binding -> Shortcut binding in
      if Some target <> !last || (poll && !pending) then begin
        last := Some target;
        let result =
          try apply target with
          | (Failure _ | Sys_error _ | Unix.Unix_error _) as exn ->
              if !failure <> Some (target, 0) then
                Printf.eprintf "Quick Capture configuration failed: %s\n%!" (Printexc.to_string exn);
              managed := false;
              0 in
        pending := false;
        match result, target with
        | -1, Shortcut _ ->
            if Option.is_none login && not !started then start ();
            next_poll := now +. 0.1;
            pending := true
        | (0 | 2), Shortcut hotkey ->
            if !failure <> Some (target, result) then begin
              Host.enqueue (fun () ->
                if Keymap_data.effective_quick_capture_hotkey () = Some hotkey then begin
                  let keys = Keymap_data.tooltip_keys Keymap_data.quick_capture_id in
                  let message =
                    if result = 2 then I18n.t1 "keymap/quick-capture-shortcut-in-use" keys
                    else String.concat " " [I18n.t "command.window/quick-capture"; keys;
                                            I18n.t "keymap/global-shortcut-unavailable"] in
                  Toast.show ~key:failure_key ~kind:"error" message;
                  Settings_state.note_quick_capture_failure hotkey
                end)
            end;
            (* Retry a busy hotkey, but do not repeatedly bootstrap a blocked job. *)
            pending := Option.is_none login || !managed;
            failure := Some (target, result)
        | _ ->
            if !failure <> None then Host.enqueue (fun () ->
              Runtime.send (Action.Toast_dismiss_key failure_key);
              Runtime.flush ();
              Settings_state.clear_quick_capture_failure ());
            failure := None;
            if result = 1 && target <> Recording && target <> Disabled then
              Daemon_client.boot_mark "Quick capture hotkey registered"
      end
    end
  in
  let close () =
    if !last = Some Recording then update ~recording:false 0.;
    Unix.close lock
  in
  update, close
