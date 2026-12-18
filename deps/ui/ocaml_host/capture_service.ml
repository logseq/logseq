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
  | Some repo -> repo
  | None ->
      match repos with
      | first :: _ -> first
      | [] -> failwith "Quick capture requires a local graph"

external configure : string -> int -> string -> int = "logseq_native_configure_capture"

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

let install () =
  let directory = Platform_native.app_support_dir () in
  Platform_native.mkdir_p directory;
  let name = "com.logseq.capture." ^ Daemon_client.sha256_hex (Unix.realpath directory) in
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
        Platform_native.with_state_lock Platform_native.reload_state_unlocked;
        Keymap_data.reload_shortcuts ();
        reload ())
    end
  in
  let started = ref false and pending = ref false in
  let start () =
    let executable, editor = executables () in
    let env = Unix.environment () |> Array.to_list
      |> List.filter (fun value -> not (String.starts_with ~prefix:"LOGSEQ_NATIVE_INPUT_FIFO=" value))
      |> Array.of_list in
    let pid = Host_requests.spawn_native_window ~env executable [name; editor] in
    started := true;
    ignore (Thread.create (fun () ->
      ignore (Unix.waitpid [] pid);
      Host.enqueue (fun () -> started := false; pending := true)) ())
  in
  let next_poll = ref 0. and last = ref None and failure = ref None in
  let update ~recording now =
    let poll = now >= !next_poll in
    if poll then begin next_poll := now +. 0.5; refresh () end;
    if !owner then begin
      let target = match Atomic.get desired with
        | None -> Disabled
        | Some _ when recording -> Recording
        | Some binding -> Shortcut binding in
      if Some target <> !last || (poll && (!failure <> None || !pending)) then begin
        last := Some target;
        let result = match target with
          | Disabled -> configure name (-1) ""
          | Recording -> configure name 0 ""
          | Shortcut hotkey -> configure name hotkey.modifiers hotkey.key in
        pending := false;
        match result, target with
        | -1, Shortcut _ ->
            if not !started then start ();
            next_poll := now +. 0.1;
            pending := true
        | 0, Shortcut hotkey ->
            if !failure <> Some target then begin
              Host.enqueue (fun () ->
                Toast.error (I18n.t "keymap/global-shortcut-unavailable");
                Settings_state.note_quick_capture_failure hotkey)
            end;
            failure := Some target
        | _ ->
            if !failure <> None then Host.enqueue Settings_state.clear_quick_capture_failure;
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
