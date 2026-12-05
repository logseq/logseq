(* Native portable plugin package store and hot lifecycle.

   Layout under <LOGSEQ_ROOT_DIR>/plugins:
     <id>/manifest.json   — validated by Plugin_manifest (contracts)
     <id>/<main>          — the DOM-free ESM bundle (default main.js)
     preferences.json     — {"disabled": [<id>, ...]}

   Install/uninstall/enable/disable are hot operations: loading creates a
   fresh QuickJS runtime through Plugin_host, unloading closes it and
   invalidates every registration. Graph data a plugin already wrote is
   never rolled back. *)

type loaded =
  | Command of Plugin_host.command_plugin
  | Read of Plugin_host.read_plugin

type package = {
  mutable manifest : Plugin_manifest.t;
  mutable dir : string;
  mutable loaded : loaded option;
  mutable load_error : string option;
  (* stamp of the main file at the last load attempt (mtime, size);
     hot reload compares the on-disk stamp against this and reloads
     when it diverges — including retrying after a load error once the
     file is rewritten *)
  mutable attempted_stamp : (float * int) option;
}

type scan_error = {
  scan_dir : string;
  scan_error : string;
}

let plugins_dir () = Filename.concat (Daemon_client.root_dir ()) "plugins"
let prefs_path () = Filename.concat (plugins_dir ()) "preferences.json"

let mkdir_p path =
  let rec loop path =
    if not (Sys.file_exists path) then begin
      loop (Filename.dirname path);
      (try Unix.mkdir path 0o755 with Unix.Unix_error (Unix.EEXIST, _, _) -> ())
    end
  in
  loop path

let read_file path =
  let ic = open_in_bin path in
  Fun.protect ~finally:(fun () -> close_in_noerr ic)
    (fun () -> really_input_string ic (in_channel_length ic))

let write_file path contents =
  mkdir_p (Filename.dirname path);
  let oc = open_out_bin path in
  Fun.protect ~finally:(fun () -> close_out_noerr oc)
    (fun () -> output_string oc contents)

(* ---------- preferences (disabled list) ---------- *)

let read_prefs () =
  if not (Sys.file_exists (prefs_path ())) then []
  else
    try
      match Js.Json.parseExn (read_file (prefs_path ())) with
      | Js.Json.JObject kvs -> (
          match List.assoc_opt "disabled" kvs with
          | Some (Js.Json.JArray ids) ->
              Array.to_list ids
              |> List.filter_map (fun (v : Js.Json.t) ->
                     match v with
                     | Js.Json.JString s when Plugin_manifest.valid_id s -> Some s
                     | _ -> None)
          | _ -> [])
      | _ -> []
    with _ -> []

let write_prefs disabled =
  let json =
    Js.Json.JObject
      [ ( "disabled"
        , Js.Json.JArray
            (Array.of_list (List.map (fun id -> Js.Json.JString id) disabled)) )
      ]
  in
  write_file (prefs_path ()) (Js.Json.stringify json)

(* ---------- settings persistence ---------- *)

let settings_path id =
  Filename.concat (plugins_dir ()) ("settings-" ^ Plugin_protocol.plugin_id_value id ^ ".json")

let persist_settings id values =
  (* atomic through write-temp-then-rename: a failure mid-write must not
     truncate the previous snapshot, or the next launch silently falls
     back to defaults for every setting *)
  try
    mkdir_p (plugins_dir ());
    let target = settings_path id in
    let temp = target ^ ".tmp" in
    write_file temp (Json.stringify (Json.Object values));
    (try Unix.rename temp target with Unix.Unix_error _ -> ())
  with _ -> ()

let load_persisted_settings id =
  let path = settings_path id in
  if not (Sys.file_exists path) then []
  else
    try
      match Sdk_json.of_js (Js.Json.parseExn (read_file path)) with
      | Json.Object values ->
          (* keep only scalar values: anything else cannot have come from
             a validated write and must not reenter the session *)
          List.filter (fun (_, value) ->
            match value with
            | Json.Bool _ | Json.Number _ | Json.String _ -> true
            | _ -> false) values
      | _ -> []
    with _ -> []

let () =
  Plugin_broker.settings_load_hook := load_persisted_settings;
  Plugin_broker.settings_persist_hook := persist_settings

(* ---------- scanning ---------- *)

let packages = Hashtbl.create 8
let scan_errors : scan_error list ref = ref []

(* ---------- lifecycle ---------- *)

let grants pkg = pkg.manifest.Plugin_manifest.capabilities

(* Writes only execute inside command invocations in the current
   protocol, so graph-write without editor-command is a manifest
   mistake, not a loadable plugin. *)
let valid_combination caps =
  not (List.mem Plugin_protocol.Graph_write caps)
  || List.mem Plugin_protocol.Editor_command caps

let main_stamp pkg =
  let path = Filename.concat pkg.dir pkg.manifest.Plugin_manifest.main in
  try
    let st = Unix.stat path in
    Some (st.Unix.st_mtime, st.Unix.st_size)
  with Unix.Unix_error _ -> None

let load_package pkg =
  let open Plugin_manifest in
  let manifest = pkg.manifest in
  if pkg.loaded <> None then Ui_task.resolve (Ok ())
  else if not (valid_combination manifest.capabilities) then begin
    pkg.load_error <- Some "manifest:graph-write-requires-editor-command";
    Ui_task.resolve (Error "manifest:graph-write-requires-editor-command")
  end
  else
    let main_path = Filename.concat pkg.dir manifest.main in
    pkg.attempted_stamp <- main_stamp pkg;
    if not (Sys.file_exists main_path) then begin
      pkg.load_error <- Some "manifest:missing-main";
      Ui_task.resolve (Error "manifest:missing-main")
    end
    else
      match (try Ok (read_file main_path) with _ -> Error "package:main-unreadable") with
      | Error error ->
          pkg.load_error <- Some error;
          Ui_task.resolve (Error error)
      | Ok source -> (
      match Plugin_protocol.plugin_id manifest.id with
      | Error error ->
          Ui_task.resolve (Error (Plugin_protocol.error_name error))
      | Ok pid -> (
          let finish loaded_or_error =
            match loaded_or_error with
            | Ok loaded ->
                pkg.loaded <- Some loaded;
                pkg.load_error <- None;
                Ui_task.resolve (Ok ())
            | Error error ->
                pkg.load_error <- Some error;
                Ui_task.resolve (Error error)
          in
          match load_mode manifest with
          | `commands ->
              Ui_task.bind
                (Plugin_host.load_command_plugin ~renderers:(Plugin_manifest.renderers manifest) ~id:pid ~grants:(grants pkg) ~source)
                (fun result ->
                  finish
                    (match result with
                     | Ok plugin -> Ok (Command plugin)
                     | Error error -> Error (Plugin_protocol.error_name error)))
          | `read_only ->
              Ui_task.bind
                (Plugin_host.load_read_plugin ~id:pid ~grants:(grants pkg) ~source)
                (fun result ->
                  finish
                    (match result with
                     | Ok plugin -> Ok (Read plugin)
                     | Error error -> Error (Plugin_protocol.error_name error)))))

let unload_package pkg =
  (* deliberate lifecycle unload: forget the instance so the manager does
     not show a dead card for a plugin the user disabled or removed —
     crash-close paths keep theirs for diagnostics *)
  (match pkg.loaded with
   | Some (Command plugin) ->
       Plugin_host.unload_command_plugin plugin;
       Plugin_runner.forget_instance plugin.Plugin_host.runner
   | Some (Read plugin) ->
       Plugin_host.unload_read_plugin plugin;
       Plugin_runner.forget_instance plugin
   | None -> ());
  pkg.loaded <- None

let parse_manifest dir =
  let path = Filename.concat dir "manifest.json" in
  if not (Sys.file_exists path) then Error "manifest:missing-file"
  else
    try
      let json = Sdk_json.of_js (Js.Json.parseExn (read_file path)) in
      match Plugin_manifest.validate json with
      | Ok manifest -> Ok manifest
      | Error error -> Error (Plugin_manifest.error_name error)
    with _ -> Error "manifest:invalid-json"

(* Rescanning must not forget the live state of packages that are still
   on disk: a naive reset would unload nothing yet lose the loaded runtime
   handles, and a following autoload would hit duplicate-id rejections. *)
let scan () =
  scan_errors := [];
  let root = plugins_dir () in
  let present = Hashtbl.create 8 in
  if Sys.file_exists root then begin
    Sys.readdir root
    |> Array.iter (fun entry ->
           let dir = Filename.concat root entry in
           if Sys.is_directory dir then
             match parse_manifest dir with
             | Ok manifest ->
                 if manifest.Plugin_manifest.id <> entry then
                   scan_errors := { scan_dir = entry; scan_error = "manifest:id-mismatch" } :: !scan_errors
                 else begin
                   Hashtbl.replace present manifest.id ();
                   match Hashtbl.find_opt packages manifest.id with
                   | Some pkg ->
                       pkg.manifest <- manifest;
                       pkg.dir <- dir
                   | None ->
                       Hashtbl.replace packages manifest.id
                         { manifest; dir; loaded = None; load_error = None; attempted_stamp = None }
                 end
             | Error error ->
                 scan_errors := { scan_dir = entry; scan_error = error } :: !scan_errors)
  end;
  (* Packages whose directories disappeared are dropped here; their
     runtimes are unloaded by the caller path that removed them
     (uninstall) — a vanishing directory without uninstall is just a
     stale entry, so unload defensively. *)
  let stale =
    Hashtbl.fold
      (fun id _ acc -> if Hashtbl.mem present id then acc else id :: acc)
      packages []
  in
  List.iter
    (fun id ->
      match Hashtbl.find_opt packages id with
      | Some pkg ->
          unload_package pkg;
          Hashtbl.remove packages id
      | None -> ())
    stale;
  Hashtbl.fold (fun _ pkg acc -> pkg :: acc) packages []
  |> List.sort (fun a b -> String.compare a.manifest.Plugin_manifest.id b.manifest.Plugin_manifest.id)

let find id = Hashtbl.find_opt packages id


(* Sequential load so activation order is deterministic and startup does
   not stampede the editor services each command invocation captures. *)
let rec load_all pkgs errors =
  match pkgs with
  | [] -> Ui_task.resolve (List.rev errors)
  | pkg :: rest ->
      Ui_task.bind (load_package pkg) (fun result ->
          let errors =
            match result with
            | Ok () -> errors
            | Error error -> (pkg.manifest.Plugin_manifest.id, error) :: errors
          in
          load_all rest errors)

(* Startup entry: scan the store and hot-load every enabled package.
   Safe to call again after a manual rescan; already-loaded packages are
   skipped by load_package. *)
let autoload () =
  let scanned = scan () in
  let disabled = read_prefs () in
  let enabled =
    List.filter (fun pkg -> not (List.mem pkg.manifest.Plugin_manifest.id disabled)) scanned
  in
  load_all enabled []

(* Hot reload for local development: rescan the store, then for every
   enabled package compare the on-disk main stamp with the stamp at the
   last attempt. Divergence — a rebuilt bundle, a fixed syntax error, a
   new directory — triggers unload + reload with a completely fresh
   runtime. Plugin state does not survive a reload; this matches the
   stateless snapshot rendering model and keeps the semantics obvious.
   The host shell calls this on a timer; cheap because it is stat-only
   when nothing changed. *)
let check_reload () =
  let scanned = scan () in
  let disabled = read_prefs () in
  let rec loop pkgs errors =
    match pkgs with
    | [] -> Ui_task.resolve (List.rev errors)
    | pkg :: rest ->
        let id = pkg.manifest.Plugin_manifest.id in
        if List.mem id disabled then loop rest errors
        else if main_stamp pkg = pkg.attempted_stamp && pkg.loaded <> None then
          loop rest errors
        else if main_stamp pkg = pkg.attempted_stamp && pkg.attempted_stamp <> None then
          (* unchanged file that already failed — do not retry-loop *)
          loop rest errors
        else begin
          unload_package pkg;
          Ui_task.bind (load_package pkg) (fun result ->
              let errors =
                match result with
                | Ok () -> errors
                | Error error -> (id, error) :: errors
              in
              loop rest errors)
        end
  in
  loop scanned []

let set_disabled id disabled =
  let current = read_prefs () in
  let next =
    if disabled then
      if List.mem id current then current else current @ [ id ]
    else List.filter (fun x -> x <> id) current
  in
  write_prefs next;
  match find id with
  | None -> ()
  | Some pkg ->
      if disabled then unload_package pkg
      else ignore (load_package pkg)

(* ---------- install / uninstall ---------- *)

(* Install from already-downloaded manifest and bundle text (the
   marketplace/dev download step is the caller's job and owns its own
   integrity checks). The id directory is replaced atomically enough for
   a plugin store: previous runtime is unloaded first, then files are
   rewritten. *)
let install_files ~manifest_text ~main_text =
  match
    (try
       let json = Sdk_json.of_js (Js.Json.parseExn manifest_text) in
       Plugin_manifest.validate json
     with _ -> Error Plugin_manifest.(Invalid_field "json"))
  with
  | Error error -> Error (Plugin_manifest.error_name error)
  | Ok manifest ->
      if String.length main_text > 256 * 1024 then Error "package:main-too-large"
      else
        let dir = Filename.concat (plugins_dir ()) manifest.Plugin_manifest.id in
        (match find manifest.id with
         | Some pkg -> unload_package pkg
         | None -> ());
        mkdir_p dir;
        write_file (Filename.concat dir "manifest.json") manifest_text;
        write_file (Filename.concat dir manifest.main) main_text;
        ignore (scan ());
        Ok manifest.Plugin_manifest.id

(* Two-file download model: a portable package is served as a plain
   directory over HTTP(S) — <base>/manifest.json plus <base>/<main>.
   Fetch runs off the UI thread; install itself is a hot operation. *)
let task_of_promise promise =
  Ui_task.create (fun ~resolve ~reject ->
    ignore
      (Js.Promise.then_ (fun value -> resolve value; Js.Promise.resolve ()) promise
       |> Js.Promise.catch (fun error -> reject error; Js.Promise.resolve ())))

let install_from_url base_url =
  let base =
    if String.length base_url > 0 && base_url.[String.length base_url - 1] = '/' then base_url
    else base_url ^ "/"
  in
  let open Ui_task in
  let fetch_or_error url what =
    catch
      (bind (task_of_promise (Fetch.fetch url)) (fun response ->
         if Fetch.Response.ok response then resolve (Ok response)
         else resolve (Error what)))
      (fun _ -> resolve (Error what))
  in
  bind (fetch_or_error (base ^ "manifest.json") "package:manifest-fetch-failed") (fun manifest_result ->
    match manifest_result with
    | Error error -> resolve (Error error)
    | Ok response ->
        (match
           (try
              let json = Sdk_json.of_js (Js.Json.parseExn response.Fetch.Response.body) in
              Plugin_manifest.validate json
            with _ -> Error Plugin_manifest.(Invalid_field "json"))
         with
         | Error error -> resolve (Error (Plugin_manifest.error_name error))
         | Ok manifest ->
             bind (fetch_or_error (base ^ manifest.Plugin_manifest.main) "package:main-fetch-failed") (fun main_result ->
               match main_result with
               | Error error -> resolve (Error error)
               | Ok main_response ->
                   (match install_files ~manifest_text:response.body ~main_text:main_response.body with
                    | Error error -> resolve (Error error)
                    | Ok id ->
                        if List.mem id (read_prefs ()) then resolve (Ok id)
                        else
                          (match find id with
                           | None -> resolve (Ok id)
                           | Some package ->
                               (* a freshly installed package hot-loads; a load
                                  failure is reported in the store but does not
                                  fail the install itself *)
                               bind (load_package package) (fun _ -> resolve (Ok id)))))))

let uninstall id =
  (match find id with
   | Some pkg -> unload_package pkg
   | None -> ());
  write_prefs (List.filter (fun x -> x <> id) (read_prefs ()));
  let dir = Filename.concat (plugins_dir ()) id in
  let rec rm_rf path =
    if Sys.is_directory path then begin
      Array.iter (fun entry -> rm_rf (Filename.concat path entry)) (Sys.readdir path);
      (try Unix.rmdir path with _ -> ())
    end else (try Sys.remove path with _ -> ())
  in
  if Sys.file_exists dir then rm_rf dir;
  Hashtbl.remove packages id

(* ---------- view-facing queries ---------- *)

type info = {
  info_id : string;
  info_name : string;
  info_version : string;
  info_description : string;
  info_author : string;
  info_capabilities : string list;
  info_loaded : bool;
  info_disabled : bool;
  info_error : string option;
}

let info_of_package disabled pkg =
  let open Plugin_manifest in
  {
    info_id = pkg.manifest.id;
    info_name = pkg.manifest.name;
    info_version = pkg.manifest.version;
    info_description = Option.value ~default:"" pkg.manifest.description;
    info_author = Option.value ~default:"" pkg.manifest.author;
    info_capabilities = List.map capability_to_string pkg.manifest.capabilities;
    info_loaded = pkg.loaded <> None;
    info_disabled = List.mem pkg.manifest.id disabled;
    info_error = pkg.load_error;
  }

let installed_infos () =
  let disabled = read_prefs () in
  List.map (info_of_package disabled) (scan ())
