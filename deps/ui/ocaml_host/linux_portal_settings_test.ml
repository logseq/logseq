(* End-to-end tests for the Linux XDG Desktop Portal org.freedesktop.portal.Settings
   client over dynamically loaded libdbus-1.so.3. *)

external pump_settings : bool -> unit = "logseq_pump_settings"

let check message condition =
  if not condition then failwith message

let sdl_ok = function
  | Ok x -> x
  | Error (`Msg msg) -> failwith ("SDL error: " ^ msg)

let drain_theme_events () =
  let event = Lui_sdl3.Event.create () in
  let count = ref 0 in
  while Lui_sdl3.poll_event (Some event) do
    match (Lui_sdl3.Event.value event).kind with
    | Lui_sdl3.Event.Other kind when kind = Sdl3.Sdl.event_system_theme_changed ->
        incr count
    | _ -> ()
  done;
  !count

let wait_until ?(pump = Host_platform.Shell.pump) ?(timeout_s = 1.0) pred =
  let deadline = Unix.gettimeofday () +. timeout_s in
  let theme_events = ref 0 in
  let rec loop () =
    pump ();
    theme_events := !theme_events + drain_theme_events ();
    if pred !theme_events then true
    else if Unix.gettimeofday () >= deadline then false
    else begin
      Unix.sleepf 0.005;
      loop ()
    end
  in
  loop ()

let pump_for duration_s =
  let deadline = Unix.gettimeofday () +. duration_s in
  let theme_events = ref 0 in
  while Unix.gettimeofday () < deadline do
    Host_platform.Shell.pump ();
    theme_events := !theme_events + drain_theme_events ();
    Unix.sleepf 0.005
  done;
  !theme_events

let sync_step () =
  print_endline "NEXT";
  flush stdout;
  match input_line stdin with
  | "GO" -> ()
  | line -> failwith ("Unexpected sync token: " ^ line)

let run_probe = function
  | "headless" ->
      let t0 = Unix.gettimeofday () in
      check "Headless portal_prefers_dark must return None"
        (Native_window.portal_prefers_dark () = None);
      check "Headless reduced_motion must return false"
        (not (Native_window.reduced_motion ()));
      let elapsed = Unix.gettimeofday () -. t0 in
      check (Printf.sprintf "Headless probe took too long: %.3fs" elapsed)
        (elapsed < 0.5)

  | "no-portal" ->
      let t0 = Unix.gettimeofday () in
      check "Missing portal service must return None for color-scheme"
        (Native_window.portal_prefers_dark () = None);
      check "Missing portal service must return false for reduced-motion"
        (not (Native_window.reduced_motion ()));
      let elapsed = Unix.gettimeofday () -. t0 in
      check (Printf.sprintf "Missing portal probe took too long: %.3fs" elapsed)
        (elapsed < 0.5)

  | "v2" ->
      sdl_ok (Lui_sdl3.init Lui_sdl3.Init.events);
      Fun.protect ~finally:Lui_sdl3.quit (fun () ->
        check "v2 ReadOne initial color-scheme must be dark"
          (Native_window.portal_prefers_dark () = Some true);
        check "v2 ReadOne initial reduced-motion must be true"
          (Native_window.reduced_motion ());
        ignore (drain_theme_events ());

        (* Live color-scheme dark -> light *)
        sync_step ();
        check "v2 SettingChanged dark -> light updates cache and pushes SDL theme event"
          (wait_until (fun events ->
             Native_window.portal_prefers_dark () = Some false && events >= 1));

        (* Duplicate value must not push another SDL theme event *)
        sync_step ();
        let dup_events = pump_for 0.04 in
        check "v2 duplicate color-scheme must not push spurious SDL theme events"
          (Native_window.portal_prefers_dark () = Some false && dup_events = 0);

        (* Live color-scheme light -> no preference (0) *)
        sync_step ();
        check "v2 SettingChanged light -> no-preference resets to None and pushes SDL event"
          (wait_until (fun events ->
             Native_window.portal_prefers_dark () = None && events >= 1));

        (* Unrelated namespace must be ignored *)
        sync_step ();
        let ns_events = pump_for 0.04 in
        check "v2 unrelated namespace SettingChanged must be ignored"
          (Native_window.portal_prefers_dark () = None && ns_events = 0);

        (* Non-uint32 variant payload must be ignored cleanly *)
        sync_step ();
        let type_events = pump_for 0.04 in
        check "v2 non-uint32 variant SettingChanged must be ignored"
          (Native_window.portal_prefers_dark () = None && type_events = 0);

        (* Live color-scheme no preference -> dark *)
        sync_step ();
        check "v2 SettingChanged no-preference -> dark updates cache and pushes SDL event"
          (wait_until (fun events ->
             Native_window.portal_prefers_dark () = Some true && events >= 1));

        (* Live reduced-motion 1 -> 0 *)
        sync_step ();
        check "v2 SettingChanged reduced-motion 1 -> 0 updates cache"
          (wait_until (fun events ->
             not (Native_window.reduced_motion ()) && events = 0));

        (* Live reduced-motion 0 -> 1 *)
        sync_step ();
        check "v2 SettingChanged reduced-motion 0 -> 1 updates cache"
          (wait_until (fun events ->
             Native_window.reduced_motion () && events = 0));

        (* Unknown reduced-motion uint32 -> false *)
        sync_step ();
        check "v2 SettingChanged reduced-motion unknown value resolves to false"
          (wait_until (fun _ -> not (Native_window.reduced_motion ()))))

  | "v1" ->
      sdl_ok (Lui_sdl3.init Lui_sdl3.Init.events);
      Fun.protect ~finally:Lui_sdl3.quit (fun () ->
        check "v1 Read fallback unwraps double variant v(v(2u)) to light"
          (Native_window.portal_prefers_dark () = Some false);
        check "v1 missing reduced-motion NotFound resolves to false"
          (not (Native_window.reduced_motion ()));
        ignore (drain_theme_events ());

        (* Live SettingChanged color-scheme light -> dark *)
        sync_step ();
        check "v1 SettingChanged light -> dark updates cache and pushes SDL event"
          (wait_until (fun events ->
             Native_window.portal_prefers_dark () = Some true && events >= 1));

        (* Live SettingChanged reduced-motion -> true *)
        sync_step ();
        check "v1 SettingChanged reduced-motion -> true updates cache"
          (wait_until (fun _ -> Native_window.reduced_motion ())))

  | "hang" ->
      let t0 = Unix.gettimeofday () in
      check "Hanging portal must return None for color-scheme after bounded timeout"
        (Native_window.portal_prefers_dark () = None);
      check "Hanging portal must return false for reduced-motion without stacking timeouts"
        (not (Native_window.reduced_motion ()));
      let elapsed = Unix.gettimeofday () -. t0 in
      check (Printf.sprintf "Hanging portal timeout out of bounds: %.3fs" elapsed)
        (elapsed >= 0.15 && elapsed < 1.0)

  | "pump-no-glib" ->
      sdl_ok (Lui_sdl3.init Lui_sdl3.Init.events);
      Fun.protect ~finally:Lui_sdl3.quit (fun () ->
        check "pump-no-glib initial color-scheme must be light"
          (Native_window.portal_prefers_dark () = Some false);
        check "pump-no-glib initial reduced-motion must be false"
          (not (Native_window.reduced_motion ()));
        ignore (drain_theme_events ());
        (* Matches Host_platform.Shell.pump when GTK is initialized (pump_glib=false). *)
        let pump () = pump_settings false in
        sync_step ();
        check "pump_settings false must still pump portal color-scheme SettingChanged"
          (wait_until ~pump (fun events ->
             Native_window.portal_prefers_dark () = Some true && events >= 1));
        sync_step ();
        check "pump_settings false must still pump portal reduced-motion SettingChanged"
          (wait_until ~pump (fun _ -> Native_window.reduced_motion ())))

  | "owner-and-spoof" ->
      sdl_ok (Lui_sdl3.init Lui_sdl3.Init.events);
      Fun.protect ~finally:Lui_sdl3.quit (fun () ->
        check "owner-and-spoof initial color-scheme must be dark"
          (Native_window.portal_prefers_dark () = Some true);
        check "owner-and-spoof initial reduced-motion must be true"
          (Native_window.reduced_motion ());
        ignore (drain_theme_events ());

        (* Step 1: spoofed unicast NameOwnerChanged + SettingChanged while portal runs *)
        sync_step ();
        let spoof_events_1 = pump_for 0.05 in
        check "Spoofed SettingChanged from non-portal connection must be ignored"
          (Native_window.portal_prefers_dark () = Some true
           && Native_window.reduced_motion ()
           && spoof_events_1 = 0);

        (* Step 2: portal exits (owner cleared) and peer spoofs while unowned *)
        sync_step ();
        let spoof_events_2 = pump_for 0.05 in
        check "Spoofed SettingChanged while portal has no owner must be ignored"
          (Native_window.portal_prefers_dark () = Some true
           && Native_window.reduced_motion ()
           && spoof_events_2 = 0);

        (* Step 3: new portal owner starts (NameOwnerChanged) and emits real SettingChanged *)
        sync_step ();
        check "Restarted portal owner updates color-scheme and pushes SDL theme event"
          (wait_until (fun events ->
             Native_window.portal_prefers_dark () = Some false
             && not (Native_window.reduced_motion ())
             && events >= 1));

        (* Step 4: peer spoofs again after portal restart; must still be rejected *)
        sync_step ();
        let spoof_events_3 = pump_for 0.05 in
        check "Spoofed SettingChanged after portal restart must be ignored"
          (Native_window.portal_prefers_dark () = Some false
           && not (Native_window.reduced_motion ())
           && spoof_events_3 = 0))

  | "disconnect" ->
      check "Disconnect probe initial color-scheme must be dark"
        (Native_window.portal_prefers_dark () = Some true);
      check "Disconnect probe initial reduced-motion must be true"
        (Native_window.reduced_motion ());
      sync_step ();
      (* Pump after the session bus terminates; process must stay alive and keep cached state. *)
      for _ = 1 to 10 do
        Host_platform.Shell.pump ();
        Unix.sleepf 0.005
      done;
      check "Disconnect must preserve cached color-scheme without crashing"
        (Native_window.portal_prefers_dark () = Some true);
      check "Disconnect must preserve cached reduced-motion without crashing"
        (Native_window.reduced_motion ())

  | mode -> failwith ("Unknown probe mode: " ^ mode)

(* Parent driver helpers *)

let env_with overrides =
  let keys = List.map fst overrides in
  let base =
    Unix.environment ()
    |> Array.to_list
    |> List.filter (fun entry ->
         match String.index_opt entry '=' with
         | Some idx -> not (List.mem (String.sub entry 0 idx) keys)
         | None -> true)
  in
  let extra =
    List.filter_map
      (fun (k, v) -> Option.map (fun value -> k ^ "=" ^ value) v)
      overrides
  in
  Array.of_list (base @ extra)

let kill_and_reap pid =
  (try Unix.kill pid Sys.sigterm with Unix.Unix_error _ -> ());
  let rec wait () =
    try ignore (Unix.waitpid [] pid)
    with Unix.Unix_error (Unix.EINTR, _, _) -> wait ()
       | Unix.Unix_error (Unix.ECHILD, _, _) -> ()
  in
  wait ()

let with_dbus_daemon f =
  let r_out, w_out = Unix.pipe () in
  let devnull = Unix.openfile "/dev/null" [Unix.O_RDWR] 0 in
  let pid =
    Fun.protect ~finally:(fun () ->
      Unix.close w_out;
      Unix.close devnull) (fun () ->
      Unix.create_process "dbus-daemon"
        [| "dbus-daemon"; "--session"; "--nofork"; "--nopidfile"; "--print-address=1" |]
        devnull w_out Unix.stderr)
  in
  let ic = Unix.in_channel_of_descr r_out in
  Fun.protect ~finally:(fun () ->
    close_in_noerr ic;
    kill_and_reap pid) (fun () ->
    let addr = String.trim (input_line ic) in
    check "dbus-daemon printed empty address" (addr <> "");
    f addr)

let run_spoof ~mock_exe ~addr ~color ~reduced =
  let env = env_with [ "DBUS_SESSION_BUS_ADDRESS", Some addr ] in
  let pid =
    Unix.create_process_env mock_exe
      [| mock_exe; "spoof"; string_of_int color; string_of_int reduced |]
      env Unix.stdin Unix.stdout Unix.stderr
  in
  match Unix.waitpid [] pid with
  | _, Unix.WEXITED 0 -> ()
  | _, Unix.WEXITED code ->
      failwith (Printf.sprintf "Mock spoof helper exited with code %d" code)
  | _, Unix.WSIGNALED sig_ ->
      failwith (Printf.sprintf "Mock spoof helper killed by signal %d" sig_)
  | _, Unix.WSTOPPED sig_ ->
      failwith (Printf.sprintf "Mock spoof helper stopped by signal %d" sig_)

type mock_portal = {
  pid : int;
  oc : out_channel;
  ic : in_channel;
  mutable stopped : bool;
}

let start_mock_portal ~mock_exe ~addr ~mode ~color ~reduced =
  let p_in_r, p_in_w = Unix.pipe () in
  let p_out_r, p_out_w = Unix.pipe () in
  let env = env_with [ "DBUS_SESSION_BUS_ADDRESS", Some addr ] in
  let pid =
    Fun.protect ~finally:(fun () ->
      Unix.close p_in_r;
      Unix.close p_out_w) (fun () ->
      Unix.create_process_env mock_exe
        [| mock_exe; mode; string_of_int color; string_of_int reduced |]
        env p_in_r p_out_w Unix.stderr)
  in
  let oc = Unix.out_channel_of_descr p_in_w in
  let ic = Unix.in_channel_of_descr p_out_r in
  let mock = { pid; oc; ic; stopped = false } in
  (try
     check "Mock portal did not become ready" (String.trim (input_line ic) = "READY")
   with exn ->
     close_out_noerr oc;
     close_in_noerr ic;
     kill_and_reap pid;
     raise exn);
  mock

let emit_mock_portal mock cmd =
  output_string mock.oc (cmd ^ "\n");
  flush mock.oc;
  check ("Mock portal did not confirm emit: " ^ cmd)
    (String.trim (input_line mock.ic) = "EMITTED")

let stop_mock_portal mock =
  if not mock.stopped then begin
    mock.stopped <- true;
    (try output_string mock.oc "quit\n"; flush mock.oc with _ -> ());
    close_out_noerr mock.oc;
    close_in_noerr mock.ic;
    kill_and_reap mock.pid
  end

let with_mock_portal ~mock_exe ~addr ~mode ~color ~reduced f =
  let mock = start_mock_portal ~mock_exe ~addr ~mode ~color ~reduced in
  Fun.protect ~finally:(fun () -> stop_mock_portal mock) (fun () ->
    f (emit_mock_portal mock))

let run_child ~self ~env ~scenario ~steps =
  let c_in_r, c_in_w = Unix.pipe () in
  let c_out_r, c_out_w = Unix.pipe () in
  let pid =
    Fun.protect ~finally:(fun () ->
      Unix.close c_in_r;
      Unix.close c_out_w) (fun () ->
      Unix.create_process_env self
        [| self; "--probe"; scenario |]
        env c_in_r c_out_w Unix.stderr)
  in
  let oc = Unix.out_channel_of_descr c_in_w in
  let ic = Unix.in_channel_of_descr c_out_r in
  let reaped = ref false in
  Fun.protect ~finally:(fun () ->
    close_out_noerr oc;
    close_in_noerr ic;
    if not !reaped then kill_and_reap pid) (fun () ->
    List.iter (fun step_fn ->
      let token = String.trim (input_line ic) in
      check ("Expected NEXT from probe child, got: " ^ token) (token = "NEXT");
      step_fn ();
      output_string oc "GO\n";
      flush oc) steps;
    reaped := true;
    match Unix.waitpid [] pid with
    | _, Unix.WEXITED 0 -> ()
    | _, Unix.WEXITED code ->
        failwith (Printf.sprintf "Probe %s exited with code %d" scenario code)
    | _, Unix.WSIGNALED sig_ ->
        failwith (Printf.sprintf "Probe %s killed by signal %d" scenario sig_)
    | _, Unix.WSTOPPED sig_ ->
        failwith (Printf.sprintf "Probe %s stopped by signal %d" scenario sig_))

let run_all ~mock_exe =
  Sys.set_signal Sys.sigpipe Sys.Signal_ignore;
  let self = Sys.executable_name in

  (* 1. Headless: empty DBUS_SESSION_BUS_ADDRESS must not autolaunch or hang. *)
  let headless_env =
    env_with
      [ "DBUS_SESSION_BUS_ADDRESS", Some ""
      ; "DISPLAY", None
      ; "WAYLAND_DISPLAY", None ]
  in
  run_child ~self ~env:headless_env ~scenario:"headless" ~steps:[];
  print_endline "linux portal settings (headless): OK";

  (* 2. Session bus running with no portal owner. *)
  with_dbus_daemon (fun addr ->
    let env =
      env_with
        [ "DBUS_SESSION_BUS_ADDRESS", Some addr
        ; "DISPLAY", None
        ; "WAYLAND_DISPLAY", None ]
    in
    run_child ~self ~env ~scenario:"no-portal" ~steps:[]);
  print_endline "linux portal settings (no portal service): OK";

  (* 3. Modern v2 portal (ReadOne + SettingChanged + SDL theme event). *)
  with_dbus_daemon (fun addr ->
    with_mock_portal ~mock_exe ~addr ~mode:"v2" ~color:1 ~reduced:1 (fun emit ->
      let env =
        env_with
          [ "DBUS_SESSION_BUS_ADDRESS", Some addr
          ; "DISPLAY", None
          ; "WAYLAND_DISPLAY", None ]
      in
      run_child ~self ~env ~scenario:"v2" ~steps:
        [ (fun () -> emit "emit org.freedesktop.appearance color-scheme u 2")
        ; (fun () -> emit "emit org.freedesktop.appearance color-scheme u 2")
        ; (fun () -> emit "emit org.freedesktop.appearance color-scheme u 0")
        ; (fun () -> emit "emit org.example.other color-scheme u 1")
        ; (fun () -> emit "emit org.freedesktop.appearance color-scheme s dark")
        ; (fun () -> emit "emit org.freedesktop.appearance color-scheme u 1")
        ; (fun () -> emit "emit org.freedesktop.appearance reduced-motion u 0")
        ; (fun () -> emit "emit org.freedesktop.appearance reduced-motion u 1")
        ; (fun () -> emit "emit org.freedesktop.appearance reduced-motion u 99") ]));
  print_endline "linux portal settings (v2 ReadOne + live SettingChanged): OK";

  (* 4. Legacy v1 portal (ReadOne -> UnknownMethod -> Read v(v(u)) + NotFound + live SettingChanged). *)
  with_dbus_daemon (fun addr ->
    with_mock_portal ~mock_exe ~addr ~mode:"v1" ~color:2 ~reduced:(-1) (fun emit ->
      let env =
        env_with
          [ "DBUS_SESSION_BUS_ADDRESS", Some addr
          ; "DISPLAY", None
          ; "WAYLAND_DISPLAY", None ]
      in
      run_child ~self ~env ~scenario:"v1" ~steps:
        [ (fun () -> emit "emit org.freedesktop.appearance color-scheme u 1")
        ; (fun () -> emit "emit org.freedesktop.appearance reduced-motion u 1") ]));
  print_endline "linux portal settings (v1 Read double-variant fallback): OK";

  (* 5. Hanging portal must fail fast within bounded timeout. *)
  with_dbus_daemon (fun addr ->
    with_mock_portal ~mock_exe ~addr ~mode:"hang" ~color:1 ~reduced:1 (fun _emit ->
      let env =
        env_with
          [ "DBUS_SESSION_BUS_ADDRESS", Some addr
          ; "DISPLAY", None
          ; "WAYLAND_DISPLAY", None ]
      in
      run_child ~self ~env ~scenario:"hang" ~steps:[]));
  print_endline "linux portal settings (bounded timeout): OK";

  (* 6. Bus disconnect must not exit the process. *)
  let r_out, w_out = Unix.pipe () in
  let devnull = Unix.openfile "/dev/null" [Unix.O_RDWR] 0 in
  let bus_pid =
    Fun.protect ~finally:(fun () ->
      Unix.close w_out;
      Unix.close devnull) (fun () ->
      Unix.create_process "dbus-daemon"
        [| "dbus-daemon"; "--session"; "--nofork"; "--nopidfile"; "--print-address=1" |]
        devnull w_out Unix.stderr)
  in
  let bus_ic = Unix.in_channel_of_descr r_out in
  Fun.protect ~finally:(fun () ->
    close_in_noerr bus_ic;
    kill_and_reap bus_pid) (fun () ->
    let addr = String.trim (input_line bus_ic) in
    with_mock_portal ~mock_exe ~addr ~mode:"v2" ~color:1 ~reduced:1 (fun _emit ->
      let env =
        env_with
          [ "DBUS_SESSION_BUS_ADDRESS", Some addr
          ; "DISPLAY", None
          ; "WAYLAND_DISPLAY", None ]
      in
      run_child ~self ~env ~scenario:"disconnect" ~steps:
        [ (fun () -> kill_and_reap bus_pid) ]));
  print_endline "linux portal settings (bus disconnect resilience): OK";

  (* 7. Verify portal D-Bus pumping runs even when GLib pumping is disabled
        (as in Host_platform.Shell.pump when GTK is initialized). *)
  with_dbus_daemon (fun addr ->
    with_mock_portal ~mock_exe ~addr ~mode:"v2" ~color:2 ~reduced:0 (fun emit ->
      let env =
        env_with
          [ "DBUS_SESSION_BUS_ADDRESS", Some addr
          ; "DISPLAY", None
          ; "WAYLAND_DISPLAY", None ]
      in
      run_child ~self ~env ~scenario:"pump-no-glib" ~steps:
        [ (fun () -> emit "emit org.freedesktop.appearance color-scheme u 1")
        ; (fun () -> emit "emit org.freedesktop.appearance reduced-motion u 1") ]));
  print_endline "linux portal settings (pump with pump_glib=false): OK";

  (* 8. Verify sender verification: spoofed unicast/broadcast SettingChanged and
        spoofed NameOwnerChanged from non-portal connections are rejected, while
        legitimate portal restarts (via org.freedesktop.DBus NameOwnerChanged) work. *)
  with_dbus_daemon (fun addr ->
    let mock1 = start_mock_portal ~mock_exe ~addr ~mode:"v2" ~color:1 ~reduced:1 in
    let mock2 = ref None in
    Fun.protect ~finally:(fun () ->
      stop_mock_portal mock1;
      Option.iter stop_mock_portal !mock2) (fun () ->
      let env =
        env_with
          [ "DBUS_SESSION_BUS_ADDRESS", Some addr
          ; "DISPLAY", None
          ; "WAYLAND_DISPLAY", None ]
      in
      run_child ~self ~env ~scenario:"owner-and-spoof" ~steps:
        [ (fun () -> run_spoof ~mock_exe ~addr ~color:2 ~reduced:0)
        ; (fun () ->
             stop_mock_portal mock1;
             run_spoof ~mock_exe ~addr ~color:2 ~reduced:0)
        ; (fun () ->
             let m2 = start_mock_portal ~mock_exe ~addr ~mode:"v2" ~color:2 ~reduced:0 in
             mock2 := Some m2;
             emit_mock_portal m2 "emit org.freedesktop.appearance color-scheme u 2";
             emit_mock_portal m2 "emit org.freedesktop.appearance reduced-motion u 0")
        ; (fun () -> run_spoof ~mock_exe ~addr ~color:1 ~reduced:1) ]));
  print_endline "linux portal settings (sender verification + portal restart): OK"

let () =
  match Array.to_list Sys.argv with
  | [ _; "--probe"; scenario ] -> run_probe scenario
  | [ _; mock_exe ] -> run_all ~mock_exe
  | _ -> failwith "Usage: linux_portal_settings_test <mock_exe> | --probe <scenario>"
