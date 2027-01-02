(* Native desktop snapshots use the graph backup layout read by the CLI.
   The worker owns the open SQLite connection, including its WAL. *)
open Promise_ext

let hour_ms = 60 * 60 * 1000
let keep = 12
let db dir = Filename.concat dir "db.sqlite"
let metadata dir = Filename.concat dir "metadata.edn"
let source = Wire.kw "native-auto"

let is_kind path kind =
  try (Unix.lstat path).st_kind = kind
  with Unix.Unix_error (Unix.ENOENT, _, _) -> false

let entries root repo =
  Sys.readdir root |> Array.to_list |> List.filter_map (fun name ->
    let dir = Filename.concat root name in
    if not (is_kind dir Unix.S_DIR
          && is_kind (metadata dir) Unix.S_REG && is_kind (db dir) Unix.S_REG)
    then None
    else
      let data = In_channel.with_open_bin (metadata dir) In_channel.input_all in
      match Edn.parse_exact data with
      | info when Wire.get info "source" = Some source
               && Wire.map_get_string info "repo" = Some repo
               && Option.map Graph_dir.encode_graph_dir_name (Wire.map_get_string info "name") = Some name ->
          Option.map (fun created -> created, dir) (Wire.map_get_int info "created-at-ms")
      | _ | exception Edn.Parse_error _ -> None)
  |> List.sort (fun (a, _) (b, _) -> Int.compare b a)

let remove_snapshot dir =
  (* Never recursively remove a user directory or unrelated files. *)
  if Array.for_all (function "db.sqlite" | "metadata.edn" -> true | _ -> false) (Sys.readdir dir) then begin
    List.iter (fun file -> if is_kind file Unix.S_REG then Unix.unlink file) [db dir; metadata dir];
    Unix.rmdir dir
  end

let name_at repo now =
  let t = Unix.gmtime (float_of_int now /. 1000.) in
  Printf.sprintf "%s-%04d%02d%02dT%02d%02d%02dZ"
    (Daemon_client.graph_name repo) (1900 + t.tm_year) (t.tm_mon + 1)
    t.tm_mday t.tm_hour t.tm_min t.tm_sec

let create ~snapshot ~root ~repo ~now previous =
  let base = name_at repo now in
  let rec available n =
    let name = if n = 0 then base else base ^ "-" ^ string_of_int n in
    let dir = Filename.concat root (Graph_dir.encode_graph_dir_name name) in
    if Sys.file_exists dir then available (n + 1) else name, dir in
  let name, dir = available 0 in
  let stage = Filename.temp_dir ~temp_dir:root ".tmp-" "" in
  (let* () = Js.Promise.resolve () in
   let* () = snapshot (db stage) in
   if not (is_kind (db stage) Unix.S_REG) || (Unix.stat (db stage)).st_size = 0 then
     failwith "Worker returned an empty database snapshot";
   let info = Wire.Map
     [ Wire.kw "schema-version", Wire.Int 1; Wire.kw "source", source;
       Wire.kw "name", Wire.String name; Wire.kw "repo", Wire.String repo;
       Wire.kw "created-at-ms", Wire.Int now; Wire.kw "db-path", Wire.String (db dir) ] in
   Out_channel.with_open_bin (metadata stage) (fun out -> output_string out (Edn.to_string info));
   Unix.rename stage dir;
   List.drop (keep - 1) previous |> List.iter (fun (_, path) -> remove_snapshot path);
   Js.Promise.resolve ())
  |> Js.Promise.catch (fun error ->
    if is_kind stage Unix.S_DIR then remove_snapshot stage;
    Js.Promise.reject error)

(* lockf coordinates separate windows. A second call in the same process
   must not close another descriptor for the locked file. *)
let running = Hashtbl.create 2

let run ~graphs_dir ~repo ~now ~snapshot ~defer =
  let* () = Js.Promise.resolve () in
  let encoded = Daemon_client.encode_graph repo in
  if encoded = "." || encoded = ".." then invalid_arg "Invalid graph directory";
  let root = Filename.concat (Filename.concat graphs_dir encoded) "backup" in
  if Hashtbl.mem running root then Js.Promise.resolve () else begin
    (try Unix.mkdir root 0o700 with Unix.Unix_error (Unix.EEXIST, _, _) when is_kind root Unix.S_DIR -> ());
    let fd = Unix.openfile (Filename.concat root ".native.lock") [Unix.O_CREAT; O_RDWR; O_CLOEXEC] 0o600 in
    let close () = Hashtbl.remove running root; Unix.close fd in
    match Unix.lockf fd Unix.F_TLOCK 1 with
    | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EACCES), _, _) -> close (); Js.Promise.resolve ()
    | exception error -> close (); Js.Promise.reject error
    | () ->
        Hashtbl.add running root ();
        let result =
          let* () = Js.Promise.resolve () in
          match entries root repo with
          | (latest, _) :: _ when now >= latest && now - latest < hour_ms ->
              defer (hour_ms - (now - latest));
              Js.Promise.resolve ()
          | previous -> create ~snapshot ~root ~repo ~now previous in
        Js.Promise.then_ (fun () -> close (); Js.Promise.resolve ()) result
        |> Js.Promise.catch (fun error ->
          if Hashtbl.mem running root then close ();
          Js.Promise.reject error)
  end

let timer = ref None
let preference_subscription = ref None

let cancel_timer () =
  Option.iter Host.clear_timeout !timer;
  timer := None

let stop () =
  Option.iter Signal.dispose_subscription !preference_subscription;
  preference_subscription := None;
  cancel_timer ()

let snapshot repo path =
  let* result = Runtime.invoke2 "thread-api/backup-db-sqlite" (Wire.String repo) (Wire.String path) in
  if Wire.map_get_string result "path" <> Some path then failwith "Database backup failed";
  Js.Promise.resolve ()

let start repo =
  stop ();
  let active () = Runtime.repo () = repo && Settings_state.automatic_backups () in
  let rec tick () =
    timer := None;
    if active () then begin
      let next = Host.set_timeout tick hour_ms in
      timer := Some next;
      let defer delay =
        if !timer = Some next then (
          Host.clear_timeout next;
          timer := Some (Host.set_timeout tick delay)) in
      let backup = run ~graphs_dir:(Daemon_client.graphs_dir ()) ~repo ~defer
          ~now:(int_of_float (Js.Date.now ())) ~snapshot:(snapshot repo) in
      ignore (Js.Promise.catch (fun error ->
        Ui_services.log_error ("Automatic graph backup failed", error);
        if active () then Toast.error (I18n.t "export.backup/automatic-error");
        Js.Promise.resolve ()) backup)
    end in
  let rec after_navigation remaining () =
    if remaining > 0 && Router.navigation_pending () then
      timer := Some (Host.set_timeout (after_navigation (remaining - 1)) 1000)
    else tick ()
  in
  let sync _ =
    if not (Settings_state.automatic_backups ()) then cancel_timer ()
    else if !timer = None then timer := Some (Host.set_timeout (after_navigation 30) 0)
  in
  preference_subscription := Some (Signal.subscribe (Settings_state.signal ()) sync)
