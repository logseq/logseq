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
    if not (Sys.file_exists main_path) then begin
      pkg.load_error <- Some "manifest:missing-main";
      Ui_task.resolve (Error "manifest:missing-main")
    end
    else
      let source = read_file main_path in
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
                (Plugin_host.load_command_plugin ~id:pid ~grants:(grants pkg) ~source)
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
                     | Error error -> Error (Plugin_protocol.error_name error))))

let unload_package pkg =
  (match pkg.loaded with
   | Some (Command plugin) -> Plugin_host.unload_command_plugin plugin
   | Some (Read plugin) -> Plugin_host.unload_read_plugin plugin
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
                         { manifest; dir; loaded = None; load_error = None }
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
