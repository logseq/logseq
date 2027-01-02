module Json = Yojson.Basic.Util

let text name value = Json.member name value |> Json.to_string
let mutex = Mutex.create ()
let locked f = Mutex.lock mutex; Fun.protect ~finally:(fun () -> Mutex.unlock mutex) f
let rec mkdir path =
  if not (Sys.file_exists path) then (mkdir (Filename.dirname path); Unix.mkdir path 0o700)
  else if (Unix.lstat path).Unix.st_kind <> Unix.S_DIR then failwith "Expected a native graph directory"

let root () = match Sys.getenv_opt "LOGSEQ_WEB_DESKTOP_ROOT" with
  | Some root when not (Filename.is_relative root) -> root
  | Some _ -> invalid_arg "LOGSEQ_WEB_DESKTOP_ROOT must be absolute"
  | None when Sys.win32 -> Filename.concat (Sys.getenv "USERPROFILE") "logseq"
  | None -> Filename.concat (Sys.getenv "HOME") "Library/Application Support/com.logseq.desktop.web/native"
let graphs () = Filename.concat (root ()) "graphs"
let graph_key repo =
  match Graph_dir.repo_to_encoded_graph_dir_name repo with
  | Some key when key <> "." && key <> ".." && key <> "backup" && key <> "Unlinked graphs" -> key
  | Some _ | None -> invalid_arg "Invalid native graph name"
let graph_path repo = Filename.concat (graphs ()) (graph_key repo)

let uuid () =
  let bytes = Mirage_crypto_rng.generate 16 |> Ohex.encode in
  String.sub bytes 0 8 ^ "-" ^ String.sub bytes 8 4 ^ "-" ^ String.sub bytes 12 4
  ^ "-" ^ String.sub bytes 16 4 ^ "-" ^ String.sub bytes 20 12

let create_graph repo =
  mkdir (graphs ());
  let canonical = Unix.realpath (graphs ()) in
  let store = Digestif.SHA256.(to_hex (digest_string canonical)) in
  let lifecycle = Filename.concat (Filename.concat (root ()) ".graph-lifecycle") store in
  let state_dir = Filename.concat lifecycle (graph_key repo) in
  mkdir (graph_path repo); mkdir state_dir;
  let state = Filename.concat state_dir "state.json" in
  if not (Sys.file_exists state) then (
    let output = open_out_gen [Open_wronly; Open_creat; Open_excl] 0o600 state in
    Fun.protect ~finally:(fun () -> close_out output) (fun () ->
      output_string output (Yojson.Basic.to_string (`Assoc [
        "generation", `String (uuid ()); "phase", `String "available";
        "workers", `List []; "owner", `Null]))))

type worker = {pid : int; port : int}
let workers : (string, worker) Hashtbl.t = Hashtbl.create 4
let importing : (string, unit) Hashtbl.t = Hashtbl.create 4
let graph_db_exists repo = Sys.file_exists (Filename.concat (graph_path repo) "db.sqlite")
let release_import repo = locked (fun () -> Hashtbl.remove importing repo)
let events = Queue.create ()
let event_bytes = ref 0
let stream_error = ref None
let event_mutex = Mutex.create ()
let with_events f = Mutex.lock event_mutex; Fun.protect ~finally:(fun () -> Mutex.unlock event_mutex) f

let queue_event payload = with_events (fun () ->
  if Queue.length events >= 4096 || !event_bytes + String.length payload > 33_554_432 then
    stream_error := Some "Native database event queue exceeded its limit"
  else (Queue.add payload events; event_bytes := !event_bytes + String.length payload))

let connection ?(wait_for_result = false) port path method_ body =
  let fd = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.set_close_on_exec fd;
  if not wait_for_result then Unix.setsockopt_float fd Unix.SO_RCVTIMEO 60.;
  Unix.setsockopt_float fd Unix.SO_SNDTIMEO 15.;
  try
    Unix.connect fd (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
    let input = Unix.in_channel_of_descr fd in
    let output = Unix.out_channel_of_descr (Unix.dup fd) in
    Printf.fprintf output "%s %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
      method_ path port (String.length body) body;
    flush output;
    let status = match String.split_on_char ' ' (input_line input) with
      | _ :: status :: _ -> int_of_string status | _ -> failwith "Invalid native HTTP status" in
    let rec headers chunked =
      let line = input_line input |> String.trim |> String.lowercase_ascii in
      if line = "" then chunked else headers (chunked || line = "transfer-encoding: chunked") in
    let chunked = headers false in
    input, output, status, chunked
  with error -> Unix.close fd; raise error

let body ~limit input chunked =
  let buffer = Buffer.create 4096 in
  let add length =
    if length < 0 || length > limit - Buffer.length buffer then failwith "Native HTTP response is too large";
    Buffer.add_string buffer (really_input_string input length) in
  if chunked then (
    let rec chunks () =
      let line = input_line input |> String.trim |> String.split_on_char ';' |> List.hd in
      let length = int_of_string ("0x" ^ line) in
      if length > 0 then (add length; ignore (input_line input); chunks ()) in
    chunks ())
  else (
    let bytes = Bytes.create 65536 in
    let rec read () = let count = Stdlib.input input bytes 0 (Bytes.length bytes) in
      if count > 0 then (
        if count > limit - Buffer.length buffer then failwith "Native HTTP response is too large";
        Buffer.add_subbytes buffer bytes 0 count; read ()) in
    read ());
  Buffer.contents buffer

let request ?wait_for_result ?(limit = 16_777_216) port path method_ payload =
  let input, output, status, chunked = connection ?wait_for_result port path method_ payload in
  Fun.protect ~finally:(fun () -> close_in_noerr input; close_out_noerr output) (fun () ->
    let result = body ~limit input chunked in
    if status < 200 || status >= 300 then failwith ("Native worker HTTP " ^ string_of_int status ^ ": " ^ result);
    result)

type account_output = { output : out_channel; write_mutex : Mutex.t }
type reply_target = Scan of account_output | Graph of worker
let ui_requests : (string, reply_target) Hashtbl.t = Hashtbl.create 8
let request_mutex = Mutex.create ()
let with_requests f = Mutex.lock request_mutex; Fun.protect ~finally:(fun () -> Mutex.unlock request_mutex) f
let event_frame = function
  | Wire.Array (Wire.Keyword kind :: rest) | Wire.List (Wire.Keyword kind :: rest) ->
      let payload = match rest with [payload] -> payload | values -> Wire.Array values in
      Some (kind, payload)
  | _ -> None

let remember_request id target =
  with_requests (fun () -> Hashtbl.replace ui_requests id target)

let start_events worker =
  ignore (Thread.create (fun () ->
    try
      let input, output, status, _ = connection ~wait_for_result:true worker.port "/v1/events" "GET" "" in
      Fun.protect ~finally:(fun () -> close_in_noerr input; close_out_noerr output) (fun () ->
        if status <> 200 then failwith "Native event stream was refused";
        while true do
          let line = input_line input |> String.trim in
          if String.starts_with ~prefix:"data:" line then (
            let data = String.sub line 5 (String.length line - 5) |> String.trim |> Yojson.Basic.from_string in
            let frame = text "payload" data in
            if text "type" data = "db-worker/ui-request" then (
              match event_frame (Transit.of_string frame) with
              | Some (_, payload) ->
                  Option.iter (fun id -> remember_request id (Graph worker))
                    (Wire.map_get_string payload "request-id")
              | None -> ());
            queue_event frame)
        done)
    with error -> with_events (fun () -> stream_error := Some (Printexc.to_string error))) ())

let port_for_pid pid =
  let path = Filename.concat (root ()) "server-list" in
  if not (Sys.file_exists path) then None else
  let input = open_in path in
  Fun.protect ~finally:(fun () -> close_in input) (fun () ->
    let rec find () = match input_line input with
      | line -> (match String.split_on_char ' ' (String.trim line) with
          | [process; port] when int_of_string_opt process = Some pid -> int_of_string_opt port
          | _ -> find ())
      | exception End_of_file -> None in
    find ())

let worker_binary () =
  Filename.concat (Filename.dirname Sys.executable_name)
    (if Sys.win32 then "logseq-db-worker.exe" else "logseq-db-worker")

let spawn repo =
  let binary = worker_binary () in
  let log = Unix.openfile (Filename.concat (root ()) (graph_key repo ^ ".log"))
      [Unix.O_WRONLY; Unix.O_CREAT; Unix.O_APPEND] 0o600 in
  let null = Unix.openfile Filename.null [Unix.O_RDONLY] 0 in
  let pid = Fun.protect ~finally:(fun () -> Unix.close log; Unix.close null) (fun () ->
    Unix.create_process binary [|binary; "--root-dir"; root (); "--graphs-dir"; graphs ();
      "--repo"; repo; "--owner-source"; "electron"|] null log log) in
  let system_pid = Process_id.of_handle pid in
  let deadline = Unix.gettimeofday () +. 20. in
  let rec ready () =
    match Unix.waitpid [Unix.WNOHANG] pid with
    | 0, _ -> (match port_for_pid system_pid with
        | Some port ->
            let health = request port "/healthz" "GET" "" |> Yojson.Basic.from_string in
            if text "repo" health <> repo || text "status" health <> "ready" then failwith "Unexpected native worker identity";
            {pid; port}
        | None when Unix.gettimeofday () < deadline -> Thread.delay 0.01; ready ()
        | None -> failwith "Native database worker startup timed out")
    | _ -> failwith "Native database worker exited during startup" in
  try ready () with error -> (try Unix.kill pid (if Sys.win32 then Sys.sigkill else Sys.sigterm) with Unix.Unix_error _ -> ()); raise error

let open_graph encoded = locked (fun () ->
  let request = Yojson.Basic.from_string encoded in
  let repo = text "repo" request in
  let creating = Json.member "create" request |> Json.to_bool in
  let import_open = match Json.member "import" request with
    | `Bool value -> value
    | _ -> false in
  let target_existed = Sys.file_exists (graph_path repo) in
  if Hashtbl.mem importing repo || (creating && graph_db_exists repo)
     || (import_open && Graph_assets.occupied (graph_path repo)) then
    failwith "Native graph already exists";
  if import_open then Hashtbl.replace importing repo ();
  (try
    if creating || import_open then create_graph repo
    else if not (Sys.file_exists (graph_path repo)) then failwith "Native graph does not exist"
    else create_graph repo;
    if not (Hashtbl.mem workers repo) then (
      let worker = spawn repo in Hashtbl.add workers repo worker; start_events worker)
  with error ->
    if (creating || import_open) && not target_existed then
      Graph_assets.remove_unoccupied (graph_path repo);
    if import_open then Hashtbl.remove importing repo;
    raise error))

let url_encode s =
  let is_unreserved = function
    | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '_' | '.' | '~' -> true
    | _ -> false in
  let buf = Buffer.create (String.length s) in
  String.iter (fun c ->
    if is_unreserved c then Buffer.add_char buf c
    else Buffer.add_string buf (Printf.sprintf "%%%02X" (Char.code c))) s;
  Buffer.contents buf

let nil_transit = Transit.to_string Wire.Nil

let account_request_frame name args_transit =
  match Transit.of_string args_transit with
  | Wire.Array args -> Transit.to_string (Wire.Array [Wire.String name; Wire.Array args])
  | _ -> invalid_arg "Native account worker arguments must be a Transit array"

let write_account_output account frame =
  Mutex.lock account.write_mutex;
  Fun.protect ~finally:(fun () -> Mutex.unlock account.write_mutex) (fun () ->
    output_string account.output (frame ^ "\n");
    flush account.output)

let route_ui_reply method_ args_transit =
  if method_ <> "thread-api/resolve-ui-request" && method_ <> "thread-api/reject-ui-request" then None
  else
    match Transit.of_string args_transit with
    | Wire.Array (Wire.String id :: _) ->
        (match with_requests (fun () ->
           match Hashtbl.find_opt ui_requests id with
           | Some account -> Hashtbl.remove ui_requests id; Some account
           | None -> None) with
         | None -> None
         | Some (Graph worker) ->
             Some (request worker.port ("/v1/invoke?method=" ^ url_encode method_) "POST" args_transit)
         | Some (Scan account) ->
             write_account_output account (account_request_frame method_ args_transit);
             Some nil_transit)
    | _ -> None

let finish_ui_requests ids owner =
  let finished = with_requests (fun () ->
    List.filter_map (fun id ->
      match Hashtbl.find_opt ui_requests id with
      | Some (Scan existing) when existing == owner ->
          Hashtbl.remove ui_requests id;
          Some id
      | _ -> None) ids) in
  List.iter (fun id ->
    queue_event (Transit.to_string (Wire.Array [
      Wire.Keyword "db-worker/account-ui-request-ended"; Wire.String id]))) finished

let drain_errors input =
  ignore (Thread.create (fun () ->
    try while true do ignore (input_line input) done with _ -> ()) ())

let account_invoke method_ args_transit =
  let binary = worker_binary () in
  let mode =
    if method_ = "thread-api/scan-file-graph" || method_ = "thread-api/discard-file-graph-scan"
    then "--scan-file-graph" else "--account-auth" in
  let input, output, errors =
    Unix.open_process_args_full binary [|binary; mode|] (Unix.environment ()) in
  let account = { output; write_mutex = Mutex.create () } in
  let ids = ref [] in
  let cleaned = ref false in
  let cleanup () =
    if not !cleaned then begin
      cleaned := true;
      finish_ui_requests !ids account;
      (try ignore (Unix.close_process_full (input, output, errors)) with _ -> ())
    end in
  drain_errors errors;
  try
    write_account_output account (account_request_frame method_ args_transit);
    let rec read_result () =
      let line = input_line input in
      let wire = Transit.of_string line in
      match event_frame wire with
      | Some ("db-worker/ui-request", payload) ->
          (match Wire.map_get_string payload "request-id" with
           | Some id ->
               ids := id :: !ids;
               remember_request id (Scan account)
           | None -> ());
          queue_event line;
          read_result ()
      | Some (_kind, _payload) ->
          queue_event line;
          read_result ()
      | None ->
          if wire = Wire.Nil then failwith ("Native account worker does not support " ^ method_);
          line in
    let result = read_result () in
    cleanup ();
    result
  with error ->
    cleanup ();
    raise error

let invoke encoded =
  let input = Yojson.Basic.from_string encoded in
  let repo = text "repo" input and method_ = text "method" input in
  let args_transit = text "argsTransit" input in
  match route_ui_reply method_ args_transit with
  | Some result -> result
  | None when method_ = "thread-api/scan-file-graph" || method_ = "thread-api/discard-file-graph-scan"
      || method_ = "thread-api/validate-export" ->
      account_invoke method_ args_transit
  | None when method_ = "ui/finish-file-graph-import" ->
      release_import repo;
      nil_transit
  | None ->
      if not (String.starts_with ~prefix:"thread-api/" method_) then invalid_arg "Invalid native worker method";
      let worker = locked (fun () -> Hashtbl.find workers repo) in
      let snapshot_import = method_ = "thread-api/import-db-binary" || method_ = "thread-api/import-graph" in
      if snapshot_import && not (locked (fun () -> Hashtbl.mem importing repo)) then
        failwith "Graph import target is not reserved";
      let run () =
        (* the invoke wire speaks bare transit: the method travels as a
           percent-encoded query parameter, the body is exactly the argsTransit
           string, and a success body is exactly the result transit *)
        (* Transit encodes binary snapshots as base64. A graph can exceed
           the ordinary RPC response budget even before that expansion. *)
        let limit = if String.starts_with ~prefix:"thread-api/export-" method_
                       || method_ = "thread-api/build-publishing-html"
          then Sys.max_string_length else 16_777_216 in
        (* Folder progress and lazy reads use the event stream. The result
           connection stays idle until the worker finishes or is cancelled. *)
        let wait_for_result = snapshot_import || method_ = "thread-api/import-file-graph" in
        request ~wait_for_result ~limit worker.port ("/v1/invoke?method=" ^ url_encode method_) "POST" args_transit in
      if snapshot_import || method_ = "thread-api/unsafe-unlink-db" then
        Fun.protect ~finally:(fun () -> release_import repo) run
      else run ()

let list_graphs () =
  mkdir (graphs ());
  Sys.readdir (graphs ()) |> Array.to_list |> List.filter_map (fun name ->
    if (Unix.lstat (Filename.concat (graphs ()) name)).Unix.st_kind <> Unix.S_DIR then None
    else match Graph_dir.decode_canonical_graph_dir_key name with
      | Some decoded when decoded <> "backup" && decoded <> "Unlinked graphs"
                          && graph_db_exists ("logseq_db_" ^ decoded) -> Some (`String ("logseq_db_" ^ decoded))
      | Some _ | None -> None)
  |> fun names -> Yojson.Basic.to_string (`List names)

let poll_events () =
  let rec wait remaining =
    let ready = with_events (fun () -> not (Queue.is_empty events) || !stream_error <> None) in
    if not ready && remaining > 0 then (Thread.delay 0.02; wait (remaining - 1)) in
  wait 150;
  with_events (fun () ->
    Option.iter failwith !stream_error;
    let length = ref 0 and result = ref [] in
    while not (Queue.is_empty events) && !length < 400_000 do
      let frame = Queue.take events in
      length := !length + String.length frame; event_bytes := !event_bytes - String.length frame;
      result := `String frame :: !result
    done;
    Yojson.Basic.to_string (`List (List.rev !result)))

let graph_assets encoded =
  let dir repo =
    if not (locked (fun () -> Hashtbl.mem workers repo)) || not (graph_db_exists repo)
    then failwith "No attached native graph";
    Filename.concat (graph_path repo) "assets" in
  match Transit.of_string encoded with
  | Wire.Array [Wire.String repo; Wire.Array [Wire.String "list"]] ->
      Graph_assets.entries (dir repo)
      |> List.map (fun entry ->
             Wire.Array [Wire.String entry.Graph_assets.name; Wire.Float entry.Graph_assets.ctime_ms])
      |> fun entries -> Transit.to_string (Wire.Array entries)
  | Wire.Array [Wire.String _; Wire.Array paths] ->
      mkdir (graphs ());
      Graph_assets.validate_paths (graphs ()) (List.map (function
          | Wire.String path -> path
          | _ -> invalid_arg "Expected an asset path") paths);
      nil_transit
  | Wire.Array [Wire.String repo] ->
      Graph_assets.backup (dir repo)
      |> List.map (fun (name, data) -> Wire.Array [Wire.String name; Wire.Binary data])
      |> fun entries -> Transit.to_string (Wire.Array entries)
  | Wire.Array [Wire.String repo; Wire.String path] ->
      Transit.to_string (Wire.Binary (Graph_assets.read (dir repo) path))
  | Wire.Array [Wire.String repo; Wire.String path; Wire.String "delete"] ->
      Graph_assets.delete (dir repo) path;
      nil_transit
  | Wire.Array [Wire.String repo; Wire.String path; Wire.Binary data] ->
      Graph_assets.restore (dir repo) path data;
      nil_transit
  | _ -> invalid_arg "Invalid graph asset command"

let handler f request =
  try Ok (f request) with error ->
    Error (Lui_command.error Command_failed (Printexc.to_string error))

let commands () =
  mkdir (root ());
  at_exit (fun () -> Hashtbl.iter (fun _ worker ->
    (try Unix.kill worker.pid (if Sys.win32 then Sys.sigkill else Sys.sigterm) with Unix.Unix_error _ -> ());
    (try ignore (Unix.waitpid [] worker.pid) with Unix.Unix_error _ -> ())) workers);
  [ Lui_desktop_commands.handle Desktop_commands.list_graphs (handler list_graphs)
  ; Lui_desktop_commands.handle Desktop_commands.open_graph (handler open_graph)
  ; Lui_desktop_commands.handle Desktop_commands.invoke (handler invoke)
  ; Lui_desktop_commands.handle Desktop_commands.assets (handler graph_assets)
  ; Lui_desktop_commands.handle Desktop_commands.events (handler poll_events)
  ]
