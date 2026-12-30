(* Package store lifecycle probe: install -> scan -> autoload ->
   disable/enable -> uninstall, plus manifest rejection cases.
   Runs without a db worker because activation only registers commands;
   invocation paths are covered by sdk_command_probe. *)

let check name value = if not value then failwith name

let error_is prefix result =
  match result with
  | Error error -> String.length error >= String.length prefix && String.sub error 0 (String.length prefix) = prefix
  | Ok _ -> false

let spin ready =
  let deadline = Unix.gettimeofday () +. 10. in
  let rec loop () =
    Host.drain ();
    if not (ready ()) then begin
      if Unix.gettimeofday () > deadline then failwith "package probe deadline";
      Thread.delay 0.001;
      loop ()
    end
  in
  loop ()

let observe task =
  let result = ref None in
  ignore
    (Ui_task.catch
       (Ui_task.bind task (fun value -> result := Some (Ok value); Ui_task.resolve ()))
       (fun error -> result := Some (Error error); Ui_task.resolve ()));
  result

let await result =
  spin (fun () -> Option.is_some !result);
  match Option.get !result with
  | Ok value -> value
  | Error error -> raise error

let task pending = await (observe pending)

let read_file path =
  let ic = open_in_bin path in
  Fun.protect ~finally:(fun () -> close_in ic)
    (fun () -> really_input_string ic (in_channel_length ic))

let write_file path contents =
  let oc = open_out_bin path in
  Fun.protect ~finally:(fun () -> close_out_noerr oc)
    (fun () -> output_string oc contents)

let manifest ?(id = "lifecycle-probe") ?(caps = [ "editor-command"; "editor-read" ]) () =
  let caps = String.concat "," (List.map (fun c -> "\"" ^ c ^ "\"") caps) in
  Printf.sprintf
    {|{"id": "%s", "name": "Lifecycle probe", "version": "0.0.1", "main": "main.mjs", "capabilities": [%s]}|}
    id caps

let portable_command_keys () =
  List.map
    (fun handle -> Plugin_protocol.command_key (Plugin_protocol.command_metadata handle))
    (Plugin_host.portable_commands ())

let loaded () =
  match Plugin_packages.find "lifecycle-probe" with
  | Some package -> (Plugin_packages.info_of_package [] package).info_loaded
  | None -> false

let check_shared_settings () =
  let open Plugin_protocol in
  let success = function Ok value -> value | Error e -> failwith (error_name e) in
  let plugin = success (plugin_id "settings-probe") in
  let entry key = Json.Object ["key", Json.String key; "type", Json.String "boolean";
                               "default", Json.Bool false] in
  let schema = success (decode_request ~operation:38
    (Json.Array [|Json.Array [|entry "disabled"; entry "first"; entry "second"|]|])) in
  let session ?(fail_read = false) () =
    let broker = Plugin_broker.create () in
    let current = Plugin_broker.open_session broker plugin [] in
    let invocation = Plugin_broker.begin_invocation broker current
      { get_editing_context = (fun () -> Ui_task.resolve (Error Unsupported));
        current = (fun () -> true) } in
    let call request = success (task (Plugin_broker.dispatch broker current invocation request)) in
    if fail_read then begin
      let load = !Plugin_broker.settings_load_hook in
      Fun.protect ~finally:(fun () -> Plugin_broker.settings_load_hook := load) (fun () ->
        Plugin_broker.settings_load_hook := (fun _ -> raise (Sys_error "read interrupted"));
        check "a failed settings read leaves registration retryable"
          (task (Plugin_broker.dispatch broker current invocation schema) = Error Runtime_failure
           && Plugin_broker.settings_snapshot broker current = []))
    end;
    ignore (call schema);
    let set key value = ignore (success (Plugin_broker.write_setting_host broker current key (Json.Bool value))) in
    let enabled key = match call Get_settings with
      | Settings values -> Json.get key values = Some (Json.Bool true)
      | _ -> failwith "expected plugin settings" in
    set, enabled in
  let set, _ = session () in
  set "disabled" true;
  set "first" true;
  let set_other, enabled = session ~fail_read:true () in
  check "plugin disabled value survives reopening" (enabled "disabled");
  set "first" false;
  set_other "second" true;
  let _, read = session () in
  check "editing another field preserves the latest value" (not (read "first") && read "second");
  Plugin_packages.set_disabled "settings-probe" false;
  check "changing the host flag preserves the plugin's disabled value" ((snd (session ())) "disabled")

let check_activation_races command_source read_source =
  let install id caps main_text =
    let manifest_text = manifest ~id ~caps () in
    check "race fixture installed"
      (Plugin_packages.install_files ~theme_text:None ~manifest_text ~main_text = Ok id);
    Option.get (Plugin_packages.find id) in
  let live id =
    let found = ref false in
    Plugin_runner.iter_instances (fun key _ -> if key = id then found := true);
    !found in
  let id = "activation" in
  let install_command () = install id ["editor-command"] command_source in
  let command () = List.mem "lifecycle-echo" (portable_command_keys ()) in
  let cancelled = Error (Plugin_protocol.error_name Plugin_protocol.Cancelled) in
  let pkg = install_command () in
  let pending = Plugin_packages.load_package pkg in
  let concurrent = Plugin_packages.load_package pkg in
  Package_host.set_disabled id true;
  check "disabled activation releases its reservation immediately" (not (live id));
  check "both callers observe cancellation"
    (task pending = cancelled && task concurrent = cancelled && not (command ()));
  let settings_path = Global_files.dot_path "settings/activation.json" in
  let previous_send = !Runtime.app_send and errors = ref 0 in
  Runtime.app_send := (function
    | Action.Toast_push { toast_kind = "error"; _ } -> incr errors; true
    | action -> previous_send action);
  Fun.protect ~finally:(fun () -> Runtime.app_send := previous_send) (fun () ->
    write_file settings_path "{";
    Package_host.set_disabled id false;
    check "a malformed settings file is preserved" (read_file settings_path = "{" && not (live id));
    Sys.remove settings_path;
    Unix.mkdir settings_path 0o700;
    Package_host.set_disabled id false;
    check "settings failures notify without launching" (!errors = 2 && not (live id));
    Unix.rmdir settings_path);
  Package_host.set_disabled id false;
  spin command;
  Package_host.uninstall id;
  let old = install_command () in
  let pending = Plugin_packages.load_package old in
  Package_host.uninstall id;
  let fresh = install_command () in
  let abandoned = Plugin_packages.load_package fresh in
  let replacement = Plugin_packages.load_package fresh in
  Ui_task.cancel abandoned;
  check "replacement owns the command"
    (task pending = cancelled && task replacement = Ok () && portable_command_keys () = ["lifecycle-echo"]);
  check "stale references cannot reactivate" (task (Plugin_packages.load_package old) = cancelled);
  Package_host.uninstall id;
  check "replacement fully uninstalled" (not (command ()) && not (live id));
  let first = install_command () in
  let read_id = "queued-read" in
  let reader = install read_id ["graph-read"] read_source in
  let loading = Plugin_packages.autoload () in
  Package_host.set_disabled read_id true;
  check "autoload rechecks disabled packages at their turn"
    (task loading = [] && (Plugin_packages.info_of_package [] first).info_loaded && not (live read_id));
  Package_host.set_disabled read_id false;
  let pending = Plugin_packages.load_package reader in
  Package_host.uninstall read_id;
  check "uninstall during read activation" (task pending = cancelled && not (live read_id));
  Package_host.uninstall id

let check_theme_cleanup_failure command_source =
  let id = "startup" in
  check "install startup fixture"
    (Plugin_packages.install_files ~theme_text:None ~manifest_text:(manifest ~id ())
       ~main_text:command_source = Ok id);
  Hashtbl.remove Plugin_packages.packages id;
  Plugin_packages.write_active_theme_pref (Some "missing-theme");
  (* A directory at the lock path prevents updates even as root. *)
  let lock = Plugin_packages.prefs_path () ^ ".lock" in
  Sys.remove lock;
  Unix.mkdir lock 0o700;
  Fun.protect ~finally:(fun () -> Unix.rmdir lock) (fun () ->
    check "failed theme cleanup does not interrupt cold startup"
      (task (Plugin_packages.autoload ()) = []
       && List.mem "lifecycle-echo" (portable_command_keys ())
       && Ui_theme.active_theme_id () = None
       && Plugin_packages.active_theme_pref () = Some "missing-theme"));
  ignore (Plugin_packages.scan ());
  check "the next scan retries cleanup" (Plugin_packages.active_theme_pref () = None);
  Plugin_packages.uninstall id

let run command_source read_source url_base =
  check "owned plugin home" (Daemon_client.home () = Sys.getenv "LOGSEQ_ROOT_DIR");
  check "owned graph root"
    (Sys.file_exists (Filename.concat (Sys.getenv "LOGSEQ_ROOT_DIR") ".quickjs-sdk-probe"));
  let owner = Thread.id (Thread.self ()) in
  Platform.install_ui_services ~paints_caret:true
    ~assert_owner:(fun () -> check "owner thread" (Thread.id (Thread.self ()) = owner))
    ~request_flush:(fun () -> ()) ~dom:Ui_dom_native.ops ~timers:Ui_dom_native.timers
    ~files:Ui_dom_native.files;
  Runtime.read_model := (fun () -> Model.initial);
  check_shared_settings ();
  write_file (Plugin_packages.prefs_path ()) "";
  Plugin_packages.write_active_theme_pref (Some "night-owl-test");
  check "Electron blank preferences accept a theme" (Plugin_packages.active_theme_pref () = Some "night-owl-test");
  Plugin_packages.write_active_theme_pref None;
  let command_source = read_file command_source in
  check_theme_cleanup_failure command_source;
  check_activation_races command_source (read_file read_source);

  let contribute id broken =
    let main_text = Printf.sprintf {|export async function run(host) {
      await host.registerSurface({key:"notes", title:"Notes", kind:"sidebar-widget"});
      await host.setUiTree("notes", {type:"text", content:"Notes"});
      await host.registerSurface({key:"review", title:"Study", kind:"review-widget"});
      %s
      return [];
    }|} (if broken then "" else
       {|await host.setUiTree("review", {type:"text", content:"Study"});|}) in
    ignore (Result.get_ok (Plugin_packages.install_files ~theme_text:None
      ~manifest_text:(manifest ~id ~caps:["editor-command"] ()) ~main_text));
    ignore (Plugin_packages.scan ());
    task (Plugin_packages.load_package (Option.get (Plugin_packages.find id))) in
  let count id =
    Plugin_host.portable_surfaces ()
    |> List.filter (fun s -> s.Plugin_host.surface_id = id && s.surface_tree <> None)
    |> List.length in
  let a = "widget-a" and b = "widget-b" and faulty = "widget-faulty" in
  check "independent widget owners" (contribute a false = Ok () && contribute b false = Ok ());
  check "incomplete activation rolls back only its own widgets"
    (Result.is_error (contribute faulty true) && count faulty = 0 && count a = 2 && count b = 2);
  Plugin_packages.uninstall faulty;
  check "a failed activation leaves no runner after uninstall"
    (not (List.exists (fun info -> info.Plugin_host.info_id = faulty) (Plugin_host.portable_plugin_infos ())));
  Plugin_packages.set_disabled a true;
  check "first widget owner disabled" (count a = 0 && count b = 2);
  Plugin_packages.set_disabled a false;
  spin (fun () -> count a = 2);
  Plugin_packages.uninstall b;
  check "removing second widget owner preserves first" (count a = 2 && count b = 0);
  Plugin_packages.uninstall a;
  check "no widgets left behind" (count a = 0);

  (* install validation failures *)
  check "invalid json rejected"
    (error_is "manifest:invalid-json"
       (Plugin_packages.install_files ~theme_text:None ~manifest_text:"{" ~main_text:command_source));
  check "unknown capability rejected"
    (error_is "manifest:unknown-capability"
       (Plugin_packages.install_files ~theme_text:None
          ~manifest_text:(manifest ~caps:[ "write-everything" ] ())
          ~main_text:command_source));
  check "unknown key rejected"
    (error_is "manifest:unknown-keys"
       (Plugin_packages.install_files ~theme_text:None
          ~manifest_text:
            {|{"id": "lifecycle-probe", "name": "x", "version": "1", "capabilities": ["editor-command"], "sandbox": "off"}|}
          ~main_text:command_source));
  check "bad id rejected"
    (error_is "manifest:invalid-id"
       (Plugin_packages.install_files ~theme_text:None
          ~manifest_text:(manifest ~id:"../evil" ())
          ~main_text:command_source));
  check "graph-write without editor-command rejected at load time"
    (match
       Plugin_packages.install_files ~theme_text:None
         ~manifest_text:(manifest ~caps:[ "graph-write" ] ())
         ~main_text:command_source
     with
     | Error _ -> false
     | Ok id ->
         ignore (Plugin_packages.scan ());
         let result =
           match Plugin_packages.find id with
           | Some package -> (match task (Plugin_packages.load_package package) with Ok () -> false | Error _ -> true)
           | None -> false
         in
         Plugin_packages.uninstall id;
         result);

  (* happy path: install, scan, autoload *)
  check "install succeeds"
    (Plugin_packages.install_files ~theme_text:None ~manifest_text:(manifest ()) ~main_text:command_source
     = Ok "lifecycle-probe");
  let scanned = Plugin_packages.scan () in
  check "scan finds one package" (List.length scanned = 1);
  check "scan errors empty" (!Plugin_packages.scan_errors = []);
  check "no errors loading" (task (Plugin_packages.autoload ()) = []);
  check "package loaded" (loaded ());
  check "command registered" (List.mem "lifecycle-echo" (portable_command_keys ()));

  (* autoload is idempotent for already-loaded packages *)
  check "autoload idempotent" (task (Plugin_packages.autoload ()) = []);

  (* disable hot-unloads and persists *)
  Plugin_packages.set_disabled "lifecycle-probe" true;
  check "disable unloads" (not (loaded ()));
  check "commands revoked" (not (List.mem "lifecycle-echo" (portable_command_keys ())));
  let settings = Filename.concat (Sys.getenv "HOME") ".logseq/settings/lifecycle-probe.json" in
  check "disabled persisted"
    (Json.get "disabled" (Sdk_json.of_js (Js.Json.parseExn (read_file settings)))
     = Some (Json.Bool true));
  check "autoload skips disabled" (task (Plugin_packages.autoload ()) = [] && not (loaded ()));

  if Unix.geteuid () <> 0 then begin
    let dir = Filename.concat (Plugin_packages.plugins_dir ()) "lifecycle-probe" in
    Unix.chmod dir 0o555;
    Fun.protect ~finally:(fun () -> Unix.chmod dir 0o755) (fun () ->
      match Plugin_packages.uninstall "lifecycle-probe" with
      | () -> failwith "expected read-only uninstall to fail"
      | exception Unix.Unix_error (Unix.EACCES, _, _) -> ());
    check "failed removal keeps the package disabled"
      (Sys.file_exists settings && task (Plugin_packages.autoload ()) = [] && not (loaded ()))
  end;
  (* re-enable hot-loads without restart *)
  Plugin_packages.set_disabled "lifecycle-probe" false;
  spin (fun () -> List.mem "lifecycle-echo" (portable_command_keys ()));
  check "enable reloads" (loaded ());

  (* hot reload: rewriting the bundle swaps the runtime without restart *)
  let write_file path contents =
    let oc = open_out_bin path in
    Fun.protect ~finally:(fun () -> close_out_noerr oc)
      (fun () -> output_string oc contents)
  in
  let main_path =
    Filename.concat
      (Filename.concat (Plugin_packages.plugins_dir ()) "lifecycle-probe")
      "main.mjs"
  in
  let replace_first text pattern target =
    let plen = String.length pattern in
    let rec find i =
      if i + plen > String.length text then None
      else if String.sub text i plen = pattern then Some i
      else find (i + 1)
    in
    match find 0 with
    | None -> text
    | Some i ->
        String.sub text 0 i ^ target
        ^ String.sub text (i + plen) (String.length text - i - plen)
  in
  let future = replace_first (manifest ()) "{"
    {|{"minHostVersion":"9999.0.0",|} in
  check "incompatible update cannot replace a running package"
    (error_is "manifest:version-not-supported"
       (Plugin_packages.install_files ~theme_text:None ~manifest_text:future ~main_text:"throw 0")
     && loaded () && read_file main_path = command_source
     && List.mem "lifecycle-echo" (portable_command_keys ()));
  let manifest_path = Filename.concat (Filename.dirname main_path) "manifest.json" in
  let pending () = List.find (fun p -> p.Package_host.id = "lifecycle-probe") (Package_host.list ()) in
  write_file manifest_path (manifest ~caps:["editor-command"] ());
  let changed = pending () in
  check "scanning a reduced grant shows both the active and pending access"
    (changed.capabilities = [Plugin_protocol.Editor_command] &&
     changed.running = Some ("0.0.1", [Plugin_protocol.Editor_command; Plugin_protocol.Editor_read]));
  write_file manifest_path (manifest ());
  check "reverting a pending manifest clears the restart prompt without reload"
    ((pending ()).running = None && loaded ());
  write_file manifest_path (manifest ~caps:["editor-command"] ());
  check "manifest-only update reloads" (task (Plugin_packages.check_reload ()) = [] &&
     (pending ()).running = None);
  write_file manifest_path (manifest ());
  check "restoring requested access leaves running permissions alone"
    ((pending ()).running = Some ("0.0.1", [Plugin_protocol.Editor_command]));
  check "restore manifest" (task (Plugin_packages.check_reload ()) = []);
  write_file manifest_path (manifest ~caps:["graph-write"] ());
  check "invalid capability combination unloads the running command"
    (List.length (task (Plugin_packages.check_reload ())) = 1 &&
     not (loaded ()) && not (List.mem "lifecycle-echo" (portable_command_keys ())));
  check "unchanged invalid grants are attempted once"
    (task (Plugin_packages.check_reload ()) = [] && not (loaded ()));
  write_file manifest_path (manifest ());
  check "restoring the exact manifest reloads its command"
    (task (Plugin_packages.check_reload ()) = [] && loaded () &&
     List.mem "lifecycle-echo" (portable_command_keys ()));
  let swapped = replace_first command_source "lifecycle-echo" "lifecycle-echO2" in
  check "rewrite actually differs" (swapped <> command_source);
  write_file main_path swapped;
  check "reload reports no errors" (task (Plugin_packages.check_reload ()) = []);
  check "old command revoked after reload"
    (not (List.mem "lifecycle-echo" (portable_command_keys ())));
  check "new command live after reload"
    (List.mem "lifecycle-echO2" (portable_command_keys ()));
  (* unchanged files are not reloaded again; rewriting back is *)
  write_file main_path command_source;
  check "second reload clean" (task (Plugin_packages.check_reload ()) = []);
  check "original command restored"
    (List.mem "lifecycle-echo" (portable_command_keys ()));

  (* read-only package load path *)
  let read_manifest =
    Printf.sprintf
      {|{"id": "read-probe", "name": "Read probe", "version": "0.0.1", "main": "main.mjs", "capabilities": ["graph-read"]}|}
  in
  check "read install succeeds"
    (Plugin_packages.install_files ~theme_text:None ~manifest_text:read_manifest ~main_text:(read_file read_source)
     = Ok "read-probe");
  ignore (Plugin_packages.scan ());
  check "read package loads" (task (Plugin_packages.autoload ()) = []);
  (match Plugin_packages.find "read-probe" with
   | Some package -> check "read package loaded" ((Plugin_packages.info_of_package [] package).info_loaded)
   | None -> failwith "read package missing");

  (* missing main file surfaces as load error, not crash *)
  check "missing main tolerated"
    (match
       Plugin_packages.install_files ~theme_text:None
         ~manifest_text:
           {|{"id": "broken-probe", "name": "Broken", "version": "1", "main": "missing.mjs", "capabilities": ["editor-command"]}|}
         ~main_text:command_source
     with
     | Ok id ->
         (* install writes the declared main file; remove it to simulate a
            broken package download *)
         Sys.remove
           (Filename.concat
              (Filename.concat (Plugin_packages.plugins_dir ()) id)
              "missing.mjs");
         ignore (Plugin_packages.scan ());
         let errors = task (Plugin_packages.autoload ()) in
         Plugin_packages.uninstall id;
         List.mem_assoc id errors
     | Error _ -> false);

  (* a directory in place of the main module is a load error, never a
     boot-breaking exception *)
  (match
     Plugin_packages.install_files ~theme_text:None
       ~manifest_text:
         {|{"id": "dir-probe", "name": "Dir", "version": "1", "main": "adir.mjs", "capabilities": ["editor-command"]}|}
       ~main_text:command_source
   with
   | Ok id ->
       let dir = Filename.concat (Plugin_packages.plugins_dir ()) id in
       Sys.remove (Filename.concat dir "adir.mjs");
       Unix.mkdir (Filename.concat dir "adir.mjs") 0o755;
       ignore (Plugin_packages.scan ());
       let errors = task (Plugin_packages.autoload ()) in
       check "directory main surfaces as load error" (List.mem_assoc id errors);
       Plugin_packages.uninstall id
   | Error _ -> failwith "dir install should succeed");

  (* theme packages are data-only: the entry document is validated and
     cataloged without creating a QuickJS runtime, activation swaps the
     host token generation, and uninstall returns to the built-in theme. *)
  let theme_manifest =
    {|{"id":"night-owl-test","name":"Night Owl Test","version":"1.0.0","kind":"theme"}|}
  in
  let theme_document =
    {|{"specVersion":1,"appearance":"adaptive","shared":{"colors":{"text":{"primary":"#403f53"}}},"modes":{"dark":{"colors":{"text":{"primary":"#d6deeb"},"editor":{"link":"#82AAFF"}}}}}|}
  in
  check "theme install succeeds"
    (Plugin_packages.install_files ~theme_text:(Some theme_document)
       ~manifest_text:theme_manifest ~main_text:""
     = Ok "night-owl-test");
  (* The sibling Settings process installed and selected this package.
     The main window only has the on-disk preference and its old catalog. *)
  Hashtbl.remove Plugin_packages.packages "night-owl-test";
  Plugin_packages.write_active_theme_pref (Some "night-owl-test");
  Plugin_packages.refresh_active_theme ();
  check "external activation discovers and applies the installed theme"
    (Ui_theme.active_theme_id () = Some "night-owl-test"
     && Plugin_packages.active_theme_pref () = Some "night-owl-test");
  check "theme autoload clean" (task (Plugin_packages.autoload ()) = []);
  (match Plugin_packages.find "night-owl-test" with
   | Some package ->
       check "theme cataloged without runtime"
         ((Plugin_packages.info_of_package [] package).info_loaded)
   | None -> failwith "theme package missing");
  check "theme activation succeeds" (Plugin_packages.activate_theme "night-owl-test");
  check "theme active generation" (Ui_theme.active_theme_id () = Some "night-owl-test");
  check "theme snapshot applied" ((Ui_theme.snapshot Ui_theme.Dark).colors.foreground = "#d6deeb");
  let theme_manifest_path = Filename.concat (Plugin_packages.plugins_dir ()) "night-owl-test/manifest.json" in
  write_file theme_manifest_path "{";
  check "a broken manifest releases the theme but preserves its selection"
    (task (Plugin_packages.autoload ()) = [] && Ui_theme.active_theme_id () = None
     && Plugin_packages.active_theme_pref () = Some "night-owl-test");
  check "cold scans preserve the broken theme preference"
    (task (Plugin_packages.autoload ()) = [] && Plugin_packages.active_theme_pref () = Some "night-owl-test");
  write_file theme_manifest_path theme_manifest;
  check "repair restores the selected theme"
    (task (Plugin_packages.check_reload ()) = [] && Ui_theme.active_theme_id () = Some "night-owl-test");
  let updated_theme_document =
    {|{"specVersion":1,"appearance":"adaptive","shared":{"colors":{"text":{"primary":"#403f53"}}},"modes":{"dark":{"colors":{"text":{"primary":"#ffffff"}}}}}|}
  in
  check "theme update install succeeds"
    (Plugin_packages.install_files ~theme_text:(Some updated_theme_document)
       ~manifest_text:theme_manifest ~main_text:""
     = Ok "night-owl-test");
  check "theme update autoload clean" (task (Plugin_packages.autoload ()) = []);
  check "active theme update swaps generation"
    ((Ui_theme.snapshot Ui_theme.Dark).colors.foreground = "#ffffff");
  let theme_path =
    Filename.concat
      (Filename.concat (Plugin_packages.plugins_dir ()) "night-owl-test")
      "theme.json"
  in
  write_file theme_path {|{"specVersion":1,"shared":{"colors":{"text":{"invented":"#fff"}}}}|};
  let reload_errors = task (Plugin_packages.check_reload ()) in
  check "invalid theme update reported"
    (List.exists (fun (id, _) -> id = "night-owl-test") reload_errors);
  check "invalid theme update keeps previous generation"
    ((Ui_theme.snapshot Ui_theme.Dark).colors.foreground = "#ffffff");
  check "invalid theme error carries validation detail"
    (match List.assoc_opt "night-owl-test" reload_errors with
     | Some error ->
         let rec contains i =
           let needle = "unknown token" in
           let n = String.length needle in
           if i + n > String.length error then false
           else if String.sub error i n = needle then true
           else contains (i + 1)
         in
         contains 0
     | None -> false);
  Plugin_packages.uninstall "night-owl-test";
  check "theme uninstall restores builtin" (Ui_theme.active_theme_id () = None);
  check "theme uninstall clears preference"
    (Plugin_packages.active_theme_pref () = None);

  (* out-of-band directory removal is an uninstall: the active theme
     reverts to built-in and the preference is cleared, so restoring the
     directory later cannot silently reactivate it *)
  check "theme reinstall succeeds"
    (Plugin_packages.install_files ~theme_text:(Some theme_document)
       ~manifest_text:theme_manifest ~main_text:""
     = Ok "night-owl-test");
  check "theme re-autoload clean" (task (Plugin_packages.autoload ()) = []);
  check "theme reactivation succeeds" (Plugin_packages.activate_theme "night-owl-test");
  let theme_dir =
    Filename.concat (Plugin_packages.plugins_dir ()) "night-owl-test"
  in
  let rec rm_rf path =
    if Sys.file_exists path then begin
      if Sys.is_directory path then begin
        Array.iter (fun entry -> rm_rf (Filename.concat path entry)) (Sys.readdir path);
        Unix.rmdir path
      end else Sys.remove path
    end
  in
  rm_rf theme_dir;
  ignore (task (Plugin_packages.check_reload ()));
  check "hot removal reverts active theme" (Ui_theme.active_theme_id () = None);
  check "hot removal clears preference" (Plugin_packages.active_theme_pref () = None);
  check "hot removal drops package" (Plugin_packages.find "night-owl-test" = None);

  check "reinstall after removal"
    (Plugin_packages.install_files ~theme_text:(Some theme_document) ~manifest_text:theme_manifest
       ~main_text:"" = Ok "night-owl-test");
  ignore (task (Plugin_packages.autoload ()));
  check "select before manifest breaks" (Plugin_packages.activate_theme "night-owl-test");
  write_file theme_manifest_path "{";
  ignore (task (Plugin_packages.check_reload ()));
  rm_rf theme_dir;
  ignore (task (Plugin_packages.check_reload ()));
  check "removing an already broken theme clears selection" (Plugin_packages.active_theme_pref () = None);

  (* install_from_url downloads the two package files and hot-loads *)
  Plugin_packages.uninstall "lifecycle-probe";
  (match task (Plugin_packages.install_from_url url_base) with
   | Ok "lifecycle-probe" -> ()
   | Ok other -> failwith ("url install wrong id: " ^ other)
   | Error error -> failwith ("url install: " ^ error));
  check "url install hot-loads" (List.mem "lifecycle-echo" (portable_command_keys ()));
  check "url bad base fails closed"
    (match task (Plugin_packages.install_from_url (url_base ^ "/missing")) with
     | Error _ -> true
     | Ok _ -> false);

  (* uninstall removes files and registrations *)
  Plugin_packages.uninstall "lifecycle-probe";
  Plugin_packages.uninstall "read-probe";
  check "commands gone after uninstall"
    (not (List.mem "lifecycle-echo" (portable_command_keys ())));
  check "scan empty after uninstall" (Plugin_packages.scan () = []);
  check "plugin dir removed"
    (not (Sys.file_exists (Filename.concat (Plugin_packages.plugins_dir ()) "lifecycle-probe")));

  (* uninstall must remove only the package symlink, never its target *)
  let outside = Filename.concat (Sys.getenv "LOGSEQ_ROOT_DIR") "symlink-target" in
  (try Unix.mkdir outside 0o755 with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
  let kept = Filename.concat outside "keep.txt" in
  write_file kept "keep";
  let plugins_dir = Plugin_packages.plugins_dir () in
  (try Unix.mkdir plugins_dir 0o755 with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
  let link = Filename.concat plugins_dir "symlink-probe" in
  Unix.symlink outside link;
  Plugin_packages.uninstall "symlink-probe";
  check "uninstall preserves symlink target" (Sys.file_exists kept);
  check "uninstall removes package symlink" (not (Sys.file_exists link));
  Unix.unlink kept;
  Unix.rmdir outside;
  Printf.printf "package probe ok\n%!"

let () =
  match Sys.argv with
  | [| _; command_source; read_source; url_base |] -> run command_source read_source url_base
  | _ ->
      prerr_endline "usage: package_probe <command.mjs> <read.mjs> <url-base>";
      exit 2
