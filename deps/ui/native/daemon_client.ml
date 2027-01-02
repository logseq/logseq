(* Native twin of core/daemon_client.ml.

   Same contract, different transport plumbing: instead of fetch +
   EventSource + window.apis.doAction, we spawn the OCaml daemon
   (deps/db-worker/bin/main.exe) ourselves, discover its port via
   <root>/server-list, POST /v1/invoke over a plain socket, and read
   /v1/events on a systhread. All cross-thread delivery goes through
   Host.enqueue so promises always settle on the app thread. *)

open Promise_ext

exception Validation_error of string

(* ---------- paths ---------- *)

let home () =
  let variable = if Sys.win32 then "USERPROFILE" else "HOME" in
  match Sys.getenv_opt variable with
  | Some h -> h
  | None -> failwith (variable ^ " not set")

let root_dir () =
  match Sys.getenv_opt "LOGSEQ_ROOT_DIR" with
  | Some d -> d
  | None -> Filename.concat (home ()) "logseq"

let realpath p = try Unix.realpath p with _ -> p

let graphs_dir () =
  let path =
    match Sys.getenv_opt "LOGSEQ_GRAPHS_DIR" with
    | Some dir -> dir
    | None -> Filename.concat (root_dir ()) "graphs"
  in
  let path =
    if String.starts_with ~prefix:"~" path then
      Filename.concat (home ()) (String.sub path 1 (String.length path - 1))
    else path
  in
  realpath
    (if Filename.is_relative path then Filename.concat (Sys.getcwd ()) path
     else path)

let server_list_path () = Filename.concat (root_dir ()) "server-list"

let rec mkdir_p path =
  if path <> "" && path <> "/" && not (Sys.file_exists path) then begin
    mkdir_p (Filename.dirname path);
    (try Unix.mkdir path 0o755 with _ -> ())
  end

let daemon_bin () =
  let candidates =
    (match Sys.getenv_opt "LOGSEQ_DB_WORKER_BIN" with
     | Some p -> [ p ]
     | None -> [])
    @ [ Filename.concat (Filename.dirname Sys.executable_name)
          (if Sys.win32 then "logseq-db-worker.exe" else "logseq-db-worker")
      ; Filename.concat (Filename.dirname Sys.executable_name)
          "../Resources/logseq-db-worker"
      (* in-tree dune build: <root>/deps/ui/_build/default/ocaml_host/
         -> <root>/deps/db-worker/_build/default/bin/main.exe *)
      ; Filename.concat (Filename.dirname Sys.executable_name)
          "../../../../db-worker/_build/default/bin/main.exe"
      (* launched with the repo root as CWD (e.g. dune exec at root) *)
      ; Filename.concat (Sys.getcwd ())
          "deps/db-worker/_build/default/bin/main.exe" ]
  in
  match List.find_opt Sys.file_exists candidates with
  | Some p -> p
  | None ->
      failwith
        ("logseq-db-worker binary not found; set LOGSEQ_DB_WORKER_BIN \
          (searched: " ^ String.concat ", " candidates ^ ")")

(* ---------- server-list ---------- *)

(* The worker atomically replaces these files during publication. Allow
   replacement while reading, and retry transient Windows sharing errors. *)
let read_registry_file path ~missing read =
  let rec open_file retries =
    try Unix.openfile path [Unix.O_RDONLY; Unix.O_CLOEXEC; Unix.O_SHARE_DELETE] 0
    with Unix.Unix_error (Unix.EACCES, _, _) when Sys.win32 && retries > 0 ->
      Unix.sleepf 0.01;
      open_file (retries - 1)
  in
  match open_file 25 with
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> missing
  | fd ->
      let ic = Unix.in_channel_of_descr fd in
      Fun.protect ~finally:(fun () -> close_in_noerr ic) (fun () -> read ic)

(* server-list lines: "<pid> <port>" *)
let server_entries ?(on_invalid = ignore) () =
  let parse line =
    match String.split_on_char ' ' (String.trim line) |> List.filter ((<>) "") with
    | [ pid; port ] -> (
        match int_of_string_opt pid, int_of_string_opt port with
        | Some pid, Some port when pid > 0 && port > 0 -> Some (pid, port)
        | _ -> on_invalid (); None)
    | [] -> None
    | _ -> on_invalid (); None
  in
  read_registry_file (server_list_path ()) ~missing:[] (fun ic ->
      In_channel.input_lines ic |> List.filter_map parse)

let read_server_list () =
  try server_entries () with _ -> []

let port_for_pid pid =
  match
    List.find_opt (fun (p, _port) -> p = pid) (read_server_list ())
  with
  | Some (_, port) -> Some port
  | None -> None

(* ---------- graph lifecycle (owner side) ---------- *)

(* The daemon's admission check refuses to start unless the lifecycle
   state says phase=available and the graph dir exists. Creation must go
   through the canonical lifecycle implementation in the db-worker binary;
   this host only resolves the same encoded paths used for attachment. *)

let graph_name repo =
  let prefix = "logseq_db_" in
  let trimmed = String.trim repo in
  let name =
    if String.length trimmed >= String.length prefix
       && String.sub trimmed 0 (String.length prefix) = prefix
    then
      String.sub trimmed (String.length prefix)
        (String.length trimmed - String.length prefix)
    else trimmed
  in
  let name = String.trim name in
  if name = "" then failwith "repo is required";
  name

let encode_graph repo = Graph_dir.encode_graph_dir_name (graph_name repo)

(* The worker owns its daily file even when another window started it. *)
let read_worker_log repo =
  let directory = Filename.concat (Filename.concat (graphs_dir ()) (encode_graph repo)) "log" in
  let daily = Regexp.compile {|^db-worker-node-[0-9]{8}\.log$|} in
  match Sys.readdir directory with
  | exception Sys_error _ -> Error ()
  | files ->
      let latest = Array.fold_left (fun latest name ->
        if Regexp.test daily name then max latest (Some name) else latest)
        None files in
      match latest with
      | None -> Error ()
      | Some name -> Native_log_tail.read (Filename.concat directory name)

let graph_db_exists repo =
  Filename.concat (Filename.concat (graphs_dir ()) (encode_graph repo)) "db.sqlite"
  |> Sys.file_exists

let listed_graph_name entry =
  if entry = "" || entry.[0] = '.' then None
  else
    match Graph_dir.decode_canonical_graph_dir_key entry with
    | Some ("Unlinked graphs" | "backup") -> None
    | name -> name

let open_graph_folder repo =
  let dir = Filename.concat (graphs_dir ()) (encode_graph repo) in
  Host.open_url (Platform_native.resource_url dir)

let sha256_hex s =
  Digestif.SHA256.(to_hex (digest_string s))

(* Diagnostic log names stay within the 255-byte filesystem component
   limit even when the graph name itself nearly reaches that limit. *)
let bounded_log_filename prefix encoded_graph =
  let plain = prefix ^ encoded_graph ^ ".log" in
  if String.length plain <= 255 then plain
  else
    let prefix_len = min 64 (String.length encoded_graph) in
    Printf.sprintf "%s%s-%s.log" prefix
      (String.sub encoded_graph 0 prefix_len)
      (sha256_hex encoded_graph)

let lifecycle_dir () =
  let graphs = realpath (graphs_dir ()) in
  let store_id = sha256_hex graphs in
  Filename.concat
    (Filename.concat (Filename.dirname graphs) ".graph-lifecycle")
    store_id

let jobj (kvs : (string * Js.Json.t) list) : Js.Json.t =
  Js.Json.JObject kvs

let json_stringify (j : Js.Json.t) : string = Js.Json.stringify j

(* Run the canonical graph-lifecycle createGraph implementation once and
   wait for it. This intentionally costs a short helper process only on
   graph creation/import; open and prewarm paths never recreate a deleted
   graph as a side effect. *)
let run_lifecycle_create_graph (repo : string) : unit =
  mkdir_p (root_dir ());
  let bin = daemon_bin () in
  let log_path =
    Filename.concat (root_dir ())
      (bounded_log_filename "db-worker-lifecycle-" (encode_graph repo))
  in
  let devnull =
    Unix.openfile (if Sys.win32 then "NUL" else "/dev/null") [ Unix.O_RDONLY ] 0
  in
  let log_fd =
    Unix.openfile log_path
      [ Unix.O_CREAT; Unix.O_WRONLY; Unix.O_TRUNC ] 0o644
  in
  let pid =
    try
      Unix.create_process bin
        [| bin
         ; "--create-graph"
         ; "--root-dir"
         ; root_dir ()
         ; "--graphs-dir"
         ; graphs_dir ()
         ; "--repo"
         ; repo |]
        devnull log_fd log_fd
    with exn ->
      (try Unix.close devnull with _ -> ());
      (try Unix.close log_fd with _ -> ());
      raise exn
  in
  Unix.close devnull;
  Unix.close log_fd;
  let rec wait () =
    try Unix.waitpid [] pid
    with Unix.Unix_error (Unix.EINTR, _, _) -> wait ()
  in
  match snd (wait ()) with
  | Unix.WEXITED 0 -> ()
  | Unix.WEXITED code ->
      failwith
        ("graph lifecycle creation exited with code " ^ string_of_int code
         ^ "; see " ^ log_path)
  | Unix.WSIGNALED signal ->
      failwith
        ("graph lifecycle creation was killed by signal " ^ string_of_int signal
         ^ "; see " ^ log_path)
  | Unix.WSTOPPED signal ->
      failwith
        ("graph lifecycle creation stopped on signal " ^ string_of_int signal
         ^ "; see " ^ log_path)

(* ---------- daemon spawn ---------- *)

let canonical_attachment_repo repo =
  (* logout_targets uses an empty repo solely to recover the storage triple. *)
  if repo = "" then "" else graph_name repo

let attachment_key repo =
  ( realpath (root_dir ())
  , graphs_dir ()
  , realpath (lifecycle_dir ())
  , canonical_attachment_repo repo )

let lifecycle_state_generation (lifecycle_dir : string) (repo : string) =
  let state_path =
    Filename.concat
      (Filename.concat lifecycle_dir (encode_graph repo))
      "state.json"
  in
  read_registry_file state_path ~missing:None (fun ic ->
    let open Yojson.Safe.Util in
    let state = Yojson.Safe.from_channel ic in
    match member "generation" state, member "phase" state with
    | `String generation, `String phase ->
        if phase = "available" then Some generation else None
    | _ -> failwith ("Invalid lifecycle state: " ^ state_path))

(* Only workers spawned by this window have a lifetime pipe. *)
type attachment =
  { pid : int
  ; port : int
  ; base : string
  ; lifetime : Unix.file_descr option
  }

let attached : (string * string * string * string, attachment) Hashtbl.t =
  Hashtbl.create 4

(* boot timing: stderr marks carry seconds since module init so launch
   profiling needs no external stopwatch *)
let boot_t0 = Unix.gettimeofday ()

let boot_trace =
  match Sys.getenv_opt "LOGSEQ_BOOT_TRACE" with
  | Some ("" | "0") | None -> false
  | Some _ -> true

let boot_mark msg =
  if boot_trace then
  Printf.eprintf "[boot +%.3fs u=%.3f] %s\n%!"
    (Unix.gettimeofday () -. boot_t0) (Unix.gettimeofday ()) msg

let non_empty_env name =
  match Sys.getenv_opt name with
  | Some value when String.trim value <> "" -> Some value
  | _ -> None

let embedding_config_fingerprint () =
  let endpoint, model =
    match non_empty_env "LOGSEQ_EMBEDDINGS_URL" with
    | Some endpoint ->
        ( endpoint
        , Option.value (non_empty_env "LOGSEQ_EMBEDDING_MODEL")
            ~default:"all-MiniLM-L6-v2" )
    | None -> ("", "")
  in
  (* Length-prefix both fields so concatenation cannot make distinct
     endpoint/model pairs collide. The hash is only a compatibility token;
     the endpoint itself is never exposed through healthz. *)
  sha256_hex
    (Printf.sprintf "%d:%s%d:%s" (String.length endpoint) endpoint
       (String.length model) model)

let embedding_daemon_args () =
  (match non_empty_env "LOGSEQ_EMBEDDINGS_URL" with
   | Some endpoint -> [ "--embedding-endpoint"; endpoint ]
   | None -> [])
  @ (match non_empty_env "LOGSEQ_EMBEDDING_MODEL" with
     | Some model -> [ "--embedding-model-id"; model ]
     | None -> [])

(* Closing the graph or exiting the host releases the writer, including
   when the host exits during prewarm. Other windows pin the graph via SSE. *)
let spawn_daemon ?generation (repo : string) =
  boot_mark ("spawn_daemon " ^ repo);
  mkdir_p (root_dir ());
  mkdir_p (graphs_dir ());
  let bin = daemon_bin () in
  let log_path =
    Filename.concat (root_dir ())
      (bounded_log_filename "db-worker-" (Graph_dir.encode_graph_dir_name repo))
  in
  let log_fd =
    Unix.openfile log_path [ Unix.O_CREAT; Unix.O_WRONLY; Unix.O_APPEND ]
      0o644
  in
  let args =
    [ "--parent-pipe"; "--root-dir"; root_dir (); "--graphs-dir"; graphs_dir (); "--repo"; repo
    ; "--owner-source"; "electron"; "--shutdown-on-graph-delete" ]
    @ (match generation with
       | Some generation -> [ "--graph-generation"; generation ]
       | None -> [])
    @ embedding_daemon_args ()
  in
  let process, lifetime =
    Fun.protect ~finally:(fun () -> Unix.close log_fd) (fun () ->
        let input, writer = Unix.pipe ~cloexec:true () in
        Fun.protect ~finally:(fun () -> Unix.close input) (fun () ->
            match Unix.create_process bin (Array.of_list (bin :: args)) input log_fd log_fd with
            | process -> process, writer
            | exception error -> Unix.close writer; raise error))
  in
  let pid = Platform_native.process_id process in
  boot_mark ("daemon spawned pid=" ^ string_of_int pid);
  let exited = Atomic.make false in
  (* Reap daemon children that exit while this host is still running. *)
  ignore
    (Thread.create
       (fun () ->
          let rec reap () =
            try
              ignore (Unix.waitpid [] process);
              Atomic.set exited true
            with
            | Unix.Unix_error (Unix.EINTR, _, _) -> reap ()
            | Unix.Unix_error (Unix.ECHILD, _, _) -> Atomic.set exited true
          in
          reap ())
       ());
  (* A first Windows launch can spend over 15 seconds before the worker
     opens the graph and publishes its port. Reuse the live child during
     that startup window, and report early process exits immediately. *)
  let timeout_s = if Sys.win32 then 30 else 15 in
  let elapsed_since_spawn = Mtime_clock.elapsed_ns () in
  let deadline =
    Int64.add elapsed_since_spawn (Int64.mul (Int64.of_int timeout_s) 1_000_000_000L)
  in
  let fail_startup reason =
    failwith
      ("db-worker daemon " ^ reason ^ " (pid " ^ string_of_int pid
       ^ "); see " ^ log_path)
  in
  let rec poll () =
    match port_for_pid pid with
    | Some port ->
        boot_mark
          ("daemon up pid=" ^ string_of_int pid ^ " port="
           ^ string_of_int port);
        { pid; port; base = "http://127.0.0.1:" ^ string_of_int port; lifetime = Some lifetime }
    | None when Atomic.get exited -> fail_startup "exited before publishing a port"
    | None when Mtime_clock.elapsed_ns () >= deadline ->
        fail_startup ("did not publish a port within " ^ string_of_int timeout_s ^ "s")
    | None ->
        Unix.sleepf 0.002;
        poll ()
  in
  match poll () with
  | daemon -> daemon, exited
  | exception error -> Unix.close lifetime; raise error

(* ---------- daemon reuse ---------- *)

external prepare_worker_probe : Unix.file_descr -> unit = "logseq_native_prepare_worker_probe"

(* blocking GET with a short socket timeout; returns (status, body).
   Used only to probe /healthz — stale server-list entries (dead pids,
   reused ports) fail fast instead of hanging the boot chain. *)
let http_get ~(port : int) ~(path : string) =
  let addr =
    Unix.ADDR_INET (Unix.inet_addr_of_string "127.0.0.1", port)
  in
  let fd = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  let connected = ref false in
  try
    if Sys.win32 then
      (try prepare_worker_probe fd with Unix.Unix_error (error, _, _) ->
         boot_mark ("worker probe socket option: " ^ Unix.error_message error));
    Unix.setsockopt_float fd Unix.SO_RCVTIMEO 0.5;
    Unix.setsockopt_float fd Unix.SO_SNDTIMEO 0.5;
    Unix.connect fd addr;
    connected := true;
    let oc = Unix.out_channel_of_descr fd in
    Printf.fprintf oc "GET %s HTTP/1.0\r\nHost: 127.0.0.1:%d\r\n\r\n"
      path port;
    flush oc;
    let ic = Unix.in_channel_of_descr fd in
    let status_line = input_line ic in
    let status =
      match String.split_on_char ' ' status_line with
      | _ :: code :: _ ->
          Option.value (int_of_string_opt code) ~default:0
      | _ -> 0
    in
    let strip_cr s =
      if s <> "" && s.[String.length s - 1] = '\r' then
        String.sub s 0 (String.length s - 1)
      else s
    in
    let rec headers length chunked =
      let line = strip_cr (input_line ic) in
      if line = "" then length, chunked
      else
        match String.index_opt line ':' with
        | None -> headers length chunked
        | Some colon ->
            let key = String.lowercase_ascii (String.sub line 0 colon) in
            let value =
              String.trim
                (String.sub line (colon + 1) (String.length line - colon - 1))
            in
            (match key with
             | "content-length" -> headers (int_of_string_opt value) chunked
             | "transfer-encoding" -> headers length (String.lowercase_ascii value = "chunked")
             | _ -> headers length chunked)
    in
    let length, chunked = headers None false in
    let buf = Buffer.create 2048 in
    if chunked then begin
      (try
         while true do
           let size_line = String.trim (input_line ic) in
           match int_of_string_opt ("0x" ^ size_line) with
           | Some 0 ->
               (* consume the terminal CRLF, then stop — the daemon may
                  keep the connection alive, so do NOT read past the last
                  chunk (a timeout raises EAGAIN, not End_of_file, and
                  would discard the body via the outer catch) *)
               ignore (input_line ic);
               raise Exit
           | Some n ->
               Buffer.add_channel buf ic n;
               ignore (input_line ic)
           | None -> raise Exit
         done
       with End_of_file | Exit -> ())
    end else begin
      match length with
      | Some n -> Buffer.add_channel buf ic n
      | None -> failwith "Missing HTTP response length"
    end;
    Unix.close fd;
    `Response (status, Buffer.contents buf)
  with _ ->
    (try Unix.close fd with _ -> ());
    if !connected then `No_response else `Unreachable

(* /healthz identifies the ready worker and its canonical storage. *)
type daemon_probe =
  | Probe_missing
  | Probe_reusable
  | Probe_embedding_mismatch
  | Probe_unresponsive

let daemon_health ~pid ~port =
  (* A stopped worker can remain in server-list until the next graph open.
     Its port may already belong to an unrelated process. *)
  if Platform_native.process_exited pid then `Unreachable
  else match http_get ~port ~path:"/healthz" with
  | `Unreachable -> `Unreachable
  | `No_response -> `No_response
  | `Response (status, body) when status = 200 || status = 503 -> (
      try
        let open Yojson.Safe.Util in
        let health = Yojson.Safe.from_string body in
        let storage = member "storage" health in
        let path name =
          let p = member name storage |> to_string in
          if p = "" || Filename.is_relative p then invalid_arg "daemon storage";
          Unix.realpath p
        in
        (* A protocol mismatch (a pre-upgrade daemon still
           running) is reported through the same fingerprint slot so the
           caller recycles the incompatible daemon and spawns a fresh one *)
        let compatible =
          member "invoke-protocol" health = `String "bare-transit-v1"
          && member "native-shutdown-guard" health = `Bool true
        in
        if (status = 503 || member "status" health = `String "ready")
           && member "pid" health = `Int pid && member "port" health = `Int port
        then begin
          let fingerprint =
            match member "embedding-config-fingerprint" health with
            | `String fingerprint when compatible -> Some fingerprint
            | _ -> None
          in
          let repo =
            let repo = member "repo" health |> to_string in
            try graph_name repo with _ -> repo
          in
          let generation =
            match member "generation" health with
            | `String generation -> Some generation
            | _ -> None
          in
          `Health
            (( path "root"
             , path "graphsDir"
             , path "lifecycleDir"
             , repo )
            , if status = 503 then `Unavailable generation
              else `Ready (fingerprint, generation))
        end
        else `Unreachable
      with _ -> `Unreachable)
  | `Response _ -> `Unreachable

let daemon_identity ~pid ~port =
  match daemon_health ~pid ~port with
  | `Health (identity, `Ready _) -> Some identity
  | _ -> None

let probe_daemon ~pid ~port ~key =
  (* A closing worker returns 503 before it releases SQLite ownership.
     Only wait for the exact graph and lifecycle generation, never an
     unrelated or deleted/recreated server-list entry. *)
  let deadline = Unix.gettimeofday () +. 15. in
  let generation_matches generation =
    let _, _, lifecycle_dir, repo = key in
    match generation, lifecycle_state_generation lifecycle_dir repo with
    | Some worker_generation, Some current_generation ->
        worker_generation = current_generation
    | _ -> false
  in
  let rec probe () =
    match daemon_health ~pid ~port with
    | `Health (identity, `Unavailable generation) when identity = key ->
        if not (generation_matches generation) then Probe_missing
        else begin
          if Unix.gettimeofday () >= deadline then
            failwith "Timed out waiting for the graph worker to become ready or stop";
          Unix.sleepf 0.05;
          probe ()
        end
    | `Health (identity, `Ready (fingerprint, generation)) when identity = key ->
        if not (generation_matches generation) then Probe_missing
        else if fingerprint = Some (embedding_config_fingerprint ()) then Probe_reusable
        else Probe_embedding_mismatch
    | `Health _ | `Unreachable -> Probe_missing
    | `No_response ->
        (* A connected but silent worker may be busy rather than dead. Its
           graph identity is unknown until health answers, so discovery
           defers it instead of either spawning a duplicate immediately or
           blocking unrelated healthy workers behind it. *)
        if Platform_native.process_exited pid then Probe_missing
        else Probe_unresponsive
  in
  probe ()

let wait_for_unresponsive_probe ~pid ~port ~key =
  let deadline = Unix.gettimeofday () +. 15. in
  let rec wait () =
    match probe_daemon ~pid ~port ~key with
    | Probe_unresponsive ->
        if Unix.gettimeofday () >= deadline then
          failwith "Timed out waiting for the graph worker to become ready or stop";
        Unix.sleepf 0.05;
        wait ()
    | result -> result
  in
  wait ()

let request_daemon_shutdown ~(port : int) : unit =
  try
    let addr =
      Unix.ADDR_INET (Unix.inet_addr_of_string "127.0.0.1", port)
    in
    let ic, oc = Unix.open_connection addr in
    Printf.fprintf oc
      "POST /v1/shutdown HTTP/1.0\r\nHost: 127.0.0.1:%d\r\nContent-Length: 0\r\n\r\n"
      port;
    flush oc;
    (try ignore (input_line ic) with _ -> ());
    (try Unix.close (Unix.descr_of_in_channel ic) with _ -> ())
  with _ -> ()

(* Embedding settings are process configuration. A live daemon with a
   different fingerprint cannot be reconfigured safely, so stop it before
   spawning its replacement. *)
let recycle_embedding_daemon ~(pid : int) ~(port : int) : unit =
  boot_mark
    ("recycle embedding-config daemon pid=" ^ string_of_int pid
     ^ " port=" ^ string_of_int port);
  request_daemon_shutdown ~port;
  let deadline = Unix.gettimeofday () +. 5. in
  let rec wait_exit () =
    if not (Platform_native.process_exited pid) && Unix.gettimeofday () < deadline then begin
      Unix.sleepf 0.01;
      wait_exit ()
    end
  in
  wait_exit ()

let find_live_daemon key : (int * int * string) option =
  let entries = read_server_list () in
  boot_mark ("probe server-list entries="
    ^ string_of_int (List.length entries));
  let mismatched = ref None in
  let unresponsive = ref [] in
  let base_of port = "http://127.0.0.1:" ^ string_of_int port in
  let note_probe = function
    | Probe_reusable -> "probe ok"
    | Probe_embedding_mismatch -> "probe embedding mismatch"
    | Probe_missing -> "probe fail"
    | Probe_unresponsive -> "probe unresponsive"
  in
  let probe_entry (pid, port) =
    let result = probe_daemon ~pid ~port ~key in
    boot_mark
      (note_probe result ^ " pid=" ^ string_of_int pid ^ " port="
       ^ string_of_int port);
    match result with
    | Probe_reusable -> Some (pid, port, base_of port)
    | Probe_embedding_mismatch ->
        if Option.is_none !mismatched then mismatched := Some (pid, port);
        None
    | Probe_unresponsive ->
        unresponsive := (pid, port) :: !unresponsive;
        None
    | Probe_missing -> None
  in
  let live = List.find_map probe_entry entries in
  let wait_for_unresponsive () =
    let deadline = Unix.gettimeofday () +. 15. in
    let rec wait candidates =
      if candidates = [] then None
      else if Unix.gettimeofday () >= deadline then
        failwith "Timed out waiting for the graph worker to become ready or stop"
      else begin
        let ready = ref None in
        let remaining =
          List.filter_map
            (fun (pid, port) ->
               match probe_daemon ~pid ~port ~key with
               | Probe_unresponsive -> Some (pid, port)
               | Probe_missing -> None
               | Probe_embedding_mismatch ->
                   if Option.is_none !mismatched then mismatched := Some (pid, port);
                   None
               | Probe_reusable ->
                   ready := Some (pid, port, base_of port);
                   None)
            candidates
        in
        match !ready with
        | Some _ as result -> result
        | None ->
            Unix.sleepf 0.05;
            wait remaining
      end
    in
    wait (List.rev !unresponsive)
  in
  let live =
    match live with
    | Some _ -> live
    | None -> wait_for_unresponsive ()
  in
  match live with
  | Some _ -> live
  | None ->
      Option.iter
        (fun (pid, port) -> recycle_embedding_daemon ~pid ~port)
        !mismatched;
      None

(* ---------- graph listing ---------- *)

let list_repo_names () : Wire.t list =
  let dir = graphs_dir () in
  if not (Sys.file_exists dir) then []
  else
    Sys.readdir dir |> Array.to_list
    |> List.filter_map (fun entry ->
        match listed_graph_name entry with
        | None -> None
        | Some name ->
            let path = Filename.concat dir entry in
            if Sys.is_directory path && Sys.file_exists (Filename.concat path "db.sqlite")
            then Some (Wire.String ("logseq_db_" ^ name))
            else None)

(* ---------- attach + prewarm ---------- *)

(* Serializes attach-or-spawn across the prewarm thread and ipc callers
   so only one daemon is spawned per storage/repo: a second waiter blocks
   on the mutex, then finds the freshly published daemon in
   server-list / `attached`. *)
let attach_mu = Mutex.create ()

let invoke_worker_count = 4
(* Retire idle pools before the Node daemon's 30-second keep-alive timeout. *)
let invoke_idle_ms = 20_000

type invoke_job =
  { job_method : string
  ; job_body : string
  ; job_respond : (int * Wire.t, exn) Result.t -> unit
  }

type invoke_endpoint =
  { ready : Condition.t
  ; jobs : invoke_job Queue.t
  ; mutable retired : bool
  ; mutable outstanding : int
  ; mutable idle_timer : int option
  }

(* Lookup and enqueue share the retirement lock. Once detached, the old
   workers drain only the requests already accepted by that endpoint. *)
let invoke_endpoints : (string * int, invoke_endpoint) Hashtbl.t = Hashtbl.create 4
let invoke_endpoints_mutex = Mutex.create ()

let retire_endpoint key ep =
  Hashtbl.remove invoke_endpoints key;
  ep.retired <- true;
  Option.iter Host.clear_timeout ep.idle_timer;
  Condition.broadcast ep.ready

let release_endpoint host port =
  let key = host, port in
  Mutex.protect invoke_endpoints_mutex (fun () ->
      Option.iter (retire_endpoint key) (Hashtbl.find_opt invoke_endpoints key))

let detach key =
  match Hashtbl.find_opt attached key with
  | None -> ()
  | Some { port; lifetime; _ } ->
      Hashtbl.remove attached key;
      Option.iter Unix.close lifetime;
      release_endpoint "127.0.0.1" port

let last_repo_path () = Filename.concat (root_dir ()) "last-repo"

let record_last_repo (repo : string) : unit =
  try
    let fd =
      Unix.openfile (last_repo_path ())
        [ Unix.O_CREAT; Unix.O_WRONLY; Unix.O_TRUNC ] 0o644
    in
    ignore (Unix.write fd (Bytes.of_string repo) 0 (String.length repo));
    Unix.close fd
  with _ -> ()

let ensure_attached ?generation (repo : string) =
  Mutex.lock attach_mu;
  Fun.protect ~finally:(fun () -> Mutex.unlock attach_mu) (fun () ->
      let key = attachment_key repo in
      let _, _, lifecycle_dir, canonical_repo = key in
      let assert_requested_generation () =
        match generation, lifecycle_state_generation lifecycle_dir canonical_repo with
        | Some requested, Some current when requested = current -> ()
        | Some _, _ -> failwith "graph-not-exists: Graph generation changed"
        | None, _ -> ()
      in
      assert_requested_generation ();
      let use_cached base =
        assert_requested_generation ();
        base, None
      in
      let rediscover () =
        detach key;
        let daemon, spawned =
          match find_live_daemon key with
          | Some (pid, port, base) ->
              boot_mark ("reuse daemon " ^ base);
              { pid; port; base; lifetime = None }, None
          | None ->
              let daemon, exited = spawn_daemon ?generation repo in
              daemon, Some exited
        in
        (try assert_requested_generation () with
         | exn ->
             Option.iter
               (fun lifetime ->
                  try Unix.close lifetime with Unix.Unix_error _ -> ())
               daemon.lifetime;
             raise exn);
        Hashtbl.replace attached key daemon;
        daemon.base, spawned
      in
      match Hashtbl.find_opt attached key with
      | Some { pid; port; base; lifetime = Some _ } -> (
          match probe_daemon ~pid ~port ~key with
          | Probe_reusable -> use_cached base
          | Probe_unresponsive -> (
              (* Closing the owned lifetime pipe before rediscovery can make
                 a prewarmed worker shut down while it is merely busy. Keep
                 ownership pinned while waiting for this exact worker. *)
              match wait_for_unresponsive_probe ~pid ~port ~key with
              | Probe_reusable -> use_cached base
              | _ -> rediscover ())
          | _ -> rediscover ())
      | Some { pid; port; base; _ }
        when probe_daemon ~pid ~port ~key = Probe_reusable ->
          use_cached base
      | _ -> rediscover ())

(* Cold-start overlap: spawn the graph's daemon on a background thread
   while the app is still booting, so the runtime ipc later attaches to
   an already-up daemon instead of paying spawn + graph open inline.
   Graph choice: the last attached repo (<root>/last-repo), else the
   single graph under graphs_dir; ambiguous cases skip prewarming —
   the ipc path spawns on demand as before. *)
let pick_prewarm_repo () : string option =
  let last =
    try
      match
        In_channel.with_open_bin (last_repo_path ())
          In_channel.input_all
      with
      | "" -> None
      | s -> Some (String.trim s)
    with _ -> None
  in
  match last with
  | Some r -> Some r
  | None -> (
      match list_repo_names () with
      | [ Wire.String r ] -> Some r
      | _ -> None)

let xml_escape s =
  let b = Buffer.create (String.length s) in
  String.iter
    (fun c ->
      match c with
      | '&' -> Buffer.add_string b "&amp;"
      | '<' -> Buffer.add_string b "&lt;"
      | '>' -> Buffer.add_string b "&gt;"
      | _ -> Buffer.add_char b c)
    s;
  Buffer.contents b

let prewarm target : unit =
  match (match target with Some _ -> target | None -> pick_prewarm_repo ()) with
  | None -> boot_mark "prewarm skipped (no repo)"
  | Some repo when graph_db_exists repo ->
      boot_mark ("prewarm " ^ repo);
      ignore (ensure_attached repo)
  | Some _ -> boot_mark "prewarm skipped (missing database)"

(* prewarm on a real domain, not a systhread: the OCaml thread
   scheduler cannot preempt long foreign calls (SDL window creation
   blocks ~100ms), so a systhread spawn stalls until the first yield
   and loses the whole point of overlapping the cold spawn. Start after
   embedded runtime startup restores the host signal mask, so neither
   the domain nor its worker process inherits the temporary mask. *)
let start_prewarm =
  let once = State_cell.Once.make () in
  fun target -> State_cell.Once.run once (fun () -> ignore (Domain.spawn (fun () -> prewarm target)))

(* ---------- ipc (was window.apis.doAction) ---------- *)

let ipc (args : Wire.t list) : Wire.t Js.Promise.t =
  let p, resolve, reject = Js.Promise.pending () in
  let run () =
    try
      match args with
      | [ Wire.String "getGraphs" ] ->
          boot_mark "ipc getGraphs";
          Host.enqueue (fun () ->
              resolve (Wire.Array (list_repo_names ())))
      | [ Wire.String "createGraph"; Wire.String repo ] ->
          boot_mark ("ipc createGraph " ^ repo);
          if Option.is_none (listed_graph_name (encode_graph repo)) then
            failwith "Graph name is reserved or hidden";
          run_lifecycle_create_graph repo;
          Host.enqueue (fun () -> resolve Wire.Nil)
      | [ Wire.String "db-worker-runtime"; Wire.String repo; options ] ->
          boot_mark ("ipc db-worker-runtime " ^ repo);
          let background = Wire.get options "background?" = Some (Wire.Bool true) in
          let generation = Wire.map_get_string options "generation" in
          let base, spawned = ensure_attached ?generation repo in
          if not background then record_last_repo repo;
          Host.enqueue (fun () ->
              resolve
                (Wire.Map
                   [ Wire.kw "base-url", Wire.String base
                   ; Wire.kw "spawned?", Wire.Bool (Option.is_some spawned) ]))
      | [ Wire.String "releaseDbWorkerRuntime"; Wire.String repo ] ->
          let key = attachment_key repo in
          Mutex.protect attach_mu (fun () -> detach key);
          Host.enqueue (fun () -> resolve Wire.Nil)
      | _ -> Host.enqueue (fun () -> resolve Wire.Nil)
    with e ->
      prerr_endline
        ("[daemon] ipc failed: " ^ Printexc.to_string e);
      Host.enqueue (fun () -> reject e)
  in
  ignore (Thread.create (fun () -> run ()) ());
  p

(* ---------- http ---------- *)

(* minimal blocking HTTP over a socket; localhost only *)
let read_response_head ic =
  let line () =
    let s = input_line ic in
    if not (String.ends_with ~suffix:"\r" s) then failwith "Invalid HTTP line";
    String.sub s 0 (String.length s - 1)
  in
  let status =
    match String.split_on_char ' ' (line ()) with
    | _ :: code :: _ -> int_of_string code
    | _ -> failwith "Invalid HTTP status"
  in
  let rec headers length chunked =
    match line () with
    | "" -> length, chunked
    | header ->
        let i = String.index header ':' in
        let key = String.lowercase_ascii (String.sub header 0 i) in
        let value = String.trim (String.sub header (i + 1) (String.length header - i - 1)) in
        match key with
        | "content-length" -> headers (Some (int_of_string value)) chunked
        | "transfer-encoding" ->
            if String.lowercase_ascii value <> "chunked" then
              failwith "Unsupported HTTP transfer encoding";
            headers length true
        | _ -> headers length chunked
  in
  let length, chunked = headers None false in
  status, line, length, chunked

let consume_valid_trailers line =
  let rec loop () =
    match line () with
    | "" -> ()
    | trailer ->
        ignore (String.index trailer ':');
        loop ()
  in
  loop ()

let read_post_response ic =
  let status, line, length, chunked = read_response_head ic in
  let body =
    if chunked then begin
      let buf = Buffer.create 4096 in
      let rec chunks () =
        let size = List.hd (String.split_on_char ';' (line ())) in
        match int_of_string ("0x" ^ size) with
        | 0 ->
            consume_valid_trailers line;
            Buffer.contents buf
        | n ->
            Buffer.add_channel buf ic n;
            if line () <> "" then failwith "Invalid HTTP chunk terminator";
            chunks ()
      in
      chunks ()
    end else
      match length with
      | Some n -> really_input_string ic n
      | None -> failwith "Missing HTTP response length"
  in
  status, body

let http_post ~timeout ~(host : string) ~(port : int) ~(path : string)
    ~(body : string) : (int * string) =
  let addr = Unix.ADDR_INET (Unix.inet_addr_of_string host, port) in
  let ic, oc = Unix.open_connection addr in
  let fd = Unix.descr_of_in_channel ic in
  Fun.protect ~finally:(fun () -> close_in_noerr ic) (fun () ->
      Unix.set_close_on_exec fd;
      Option.iter (fun seconds ->
          Unix.setsockopt_float fd Unix.SO_RCVTIMEO seconds;
          Unix.setsockopt_float fd Unix.SO_SNDTIMEO seconds) timeout;
      let req =
        Printf.sprintf
          "POST %s HTTP/1.1\r\nHost: %s:%d\r\nContent-Type: \
           application/json\r\nContent-Length: %d\r\nConnection: \
           close\r\n\r\n%s"
          path host port (String.length body) body
      in
      output_string oc req;
      flush oc;
      read_post_response ic)

(* ---------- persistent invoke transport ---------- *)

let url_encode s =
  let buf = Buffer.create (String.length s) in
  String.iter
    (fun c ->
       match c with
       | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '_' | '.' | '~' ->
           Buffer.add_char buf c
       | _ -> Buffer.add_string buf (Printf.sprintf "%%%02X" (Char.code c)))
    s;
  Buffer.contents buf

let invoke_write_request oc ~(host : string) ~(port : int) ~(method_ : string) body =
  let req =
    Printf.sprintf
      "POST /v1/invoke?method=%s HTTP/1.1\r\nHost: %s:%d\r\nContent-Type: \
       application/transit+json\r\nContent-Length: %d\r\n\r\n%s"
      (url_encode method_) host port (String.length body) body
  in
  output_string oc req;
  flush oc

let close_conn conn =
  Option.iter (fun (ic, _) -> close_in_noerr ic) !conn;
  conn := None

let invoke_serve ?timeout (host, port) conn job =
  let connect () =
    let addr = Unix.ADDR_INET (Unix.inet_addr_of_string host, port) in
    let ic, oc = Unix.open_connection addr in
    conn := Some (ic, oc);
    let fd = Unix.descr_of_in_channel ic in
    Unix.set_close_on_exec fd;
    (try Unix.setsockopt fd Unix.TCP_NODELAY true with Unix.Unix_error _ -> ());
    Option.iter (fun seconds ->
        Unix.setsockopt_float fd Unix.SO_RCVTIMEO seconds;
        Unix.setsockopt_float fd Unix.SO_SNDTIMEO seconds) timeout;
    ic, oc
  in
  let rec run retry =
    let ic, oc = match !conn with Some c -> c | None -> connect () in
    match invoke_write_request oc ~host ~port ~method_:job.job_method job.job_body with
    | exception _ when retry ->
        close_conn conn;
        run false
    | () ->
        (* Once written, a mutation may have committed. Never replay a read
           or decode failure, and never reuse a partially consumed stream. *)
        let status, body = read_post_response ic in
        status, Transit.of_string body
  in
  let result =
    try Ok (run true) with e -> close_conn conn; Error e
  in
  job.job_respond result

let invoke_worker key ep () =
  let conn = ref None in
  let rec loop () =
    let next =
      Mutex.protect invoke_endpoints_mutex (fun () ->
          while Queue.is_empty ep.jobs && not ep.retired do
            Condition.wait ep.ready invoke_endpoints_mutex
          done;
          Queue.take_opt ep.jobs)
    in
    match next with
    | None -> close_conn conn
    | Some job ->
        invoke_serve key conn job;
        Mutex.protect invoke_endpoints_mutex (fun () ->
            ep.outstanding <- ep.outstanding - 1;
            if ep.outstanding = 0 && not ep.retired then begin
              (* Background opens can have no matching foreground release. *)
              let expire () =
                Mutex.protect invoke_endpoints_mutex (fun () ->
                    if ep.outstanding = 0 && not ep.retired then retire_endpoint key ep)
              in
              ep.idle_timer <- Some (Host.set_timeout expire invoke_idle_ms)
            end);
        loop ()
  in
  loop ()

let endpoint_post key job =
  Mutex.protect invoke_endpoints_mutex (fun () ->
      let ep =
        match Hashtbl.find_opt invoke_endpoints key with
        | Some ep -> ep
        | None ->
            let ep =
              { ready = Condition.create (); jobs = Queue.create ()
              ; retired = false; outstanding = 0; idle_timer = None }
            in
            Hashtbl.add invoke_endpoints key ep;
            for _ = 1 to invoke_worker_count do
              ignore (Thread.create (invoke_worker key ep) ())
            done;
            ep
      in
      Option.iter Host.clear_timeout ep.idle_timer;
      ep.idle_timer <- None;
      ep.outstanding <- ep.outstanding + 1;
      Queue.add job ep.jobs;
      Condition.signal ep.ready)

type sse_state =
  { stopped : bool Atomic.t
  ; subscribed : unit Js.Promise.t
  ; mutex : Mutex.t
  ; mutable socket : Unix.file_descr option
  }

let stop_events state =
  Atomic.set state.stopped true;
  Js.Promise.unsafe_reject state.subscribed (Failure "Worker subscription superseded");
  Mutex.protect state.mutex (fun () ->
      Option.iter (fun fd ->
          try Unix.shutdown fd Unix.SHUTDOWN_ALL with Unix.Unix_error _ -> ())
        state.socket)

let http_get_stream ~(host : string) ~(port : int) ~(path : string)
    ~state ~on_ready ~(on_line : string -> unit) : unit =
  let addr = Unix.ADDR_INET (Unix.inet_addr_of_string host, port) in
  let fd = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Fun.protect ~finally:(fun () ->
      Mutex.protect state.mutex (fun () ->
          state.socket <- None;
          Unix.close fd)) (fun () ->
    Mutex.protect state.mutex (fun () -> state.socket <- Some fd);
    if not (Atomic.get state.stopped) then begin
     Unix.connect fd addr;
     let oc = Unix.out_channel_of_descr fd in
     Printf.fprintf oc
       "GET %s HTTP/1.1\r\nHost: %s:%d\r\nAccept: \
        text/event-stream\r\n\r\n"
       path host port;
     flush oc;
     let ic = Unix.in_channel_of_descr fd in
     (* consume status + headers *)
     let rec skip_headers () =
       let line = input_line ic in
       if line <> "" && line <> "\r" then skip_headers ()
     in
     (match String.split_on_char ' ' (input_line ic) with
      | _ :: "200" :: _ -> ()
      | _ -> failwith "Cannot subscribe to db-worker events");
     skip_headers ();
     let first_line = input_line ic in
     if String.trim first_line = "0" then raise End_of_file;
     on_ready ();
     on_line first_line;
     while not (Atomic.get state.stopped) do on_line (input_line ic) done
    end)

(* ---------- transport ---------- *)

type transport =
  { mutable base_url : string
  ; mutable repo : string
  ; mutable sse : sse_state option
  ; mutable sink : string -> Wire.t -> unit
  ; mutable write_tail : unit Js.Promise.t
  ; pending : (string * Wire.t list) Queue.t
  ; opening : (string, int) Hashtbl.t
  ; importing : (string, string option) Hashtbl.t
  ; mutable download_requests : (string, string) Hashtbl.t option
  ; account_requests : (string, string -> Wire.t list -> unit) Hashtbl.t
  ; dead : string Js.Promise.t
  }

let json_field (name : string) (j : Js.Json.t) : Js.Json.t option =
  match j with
  | Js.Json.JObject kvs -> (
      match List.assoc_opt name kvs with
      | Some v -> Some v
      | None -> None)
  | _ -> None

let host_port base_url =
  (* host:port from base-url like http://127.0.0.1:PORT *)
    match
      String.split_on_char '/'
        (String.sub base_url 7 (String.length base_url - 7))
    with
    | hp :: _ -> (
        match String.split_on_char ':' hp with
        | [ h; ps ] -> (h, Option.value (int_of_string_opt ps) ~default:0)
        | _ -> ("127.0.0.1", 0))
    | _ -> ("127.0.0.1", 0)

let download_error code =
  Wire.Tagged ("error", Wire.Map [ Wire.kw "code", Wire.kw code ])

let error_string name w =
  match Wire.get w name with
  | Some (Wire.String s) -> Some s
  | Some (Wire.Keyword s) -> Some s
  | _ -> None

let post_request ?timeout (base_url : string) (name : string) (args : Wire.t list)
    : Wire.t Js.Promise.t =
  let p, resolve, reject = Js.Promise.pending () in
  let host, port = host_port base_url in
  let body = Transit.to_string (Wire.Array args) in
  boot_mark ("invoke " ^ name);
  let respond result =
    match result with
    | Error e ->
        prerr_endline
          ("[daemon] invoke " ^ name ^ " transport error: "
          ^ Printexc.to_string e);
        Host.enqueue (fun () -> reject e)
    | Ok (status, value) ->
        boot_mark ("invoke " ^ name ^ " done");
        if status >= 200 && status < 300 then Host.enqueue (fun () -> resolve value)
        else
          let message = Option.value (error_string "message" value) ~default:(string_of_int status) in
          let detail = "db-worker daemon " ^ name ^ ": " ^ message in
          prerr_endline detail;
          Host.enqueue (fun () ->
              match error_string "code" value with
              | Some "validation-error" -> reject (Validation_error detail)
              | Some "graph-download-in-progress" ->
                  resolve (download_error "graph-download-in-progress")
              | _ -> reject (Failure detail))
  in
  let job = { job_method = name; job_body = body; job_respond = respond } in
  (match timeout with
   | None -> endpoint_post (host, port) job
   | Some seconds ->
       (* Logout must reach the daemon even if all pooled requests stall. *)
       ignore (Thread.create (fun () ->
           let conn = ref None in
           Fun.protect ~finally:(fun () -> close_conn conn) (fun () ->
               invoke_serve ~timeout:seconds (host, port) conn job)) ()));
  p

(* Stamp only native graph-worker auth publications. A refresh token is
   stable across worker-side renewal and desktop restarts. Logout sends
   only its fingerprint, never the credentials, to other daemons. *)
let desktop_session () =
  Option.map sha256_hex (Platform_native.local_storage_get "refresh-token")

let auth_write : [ `Login | `Logout ] option ref = ref None
let auth_posts = Hashtbl.create 4
let logout_timeout_seconds = 10

let post_invoke base name args =
  let publish state make_args =
    match state, Wire.map_get_string state "auth/refresh-token" with
    | Wire.Map fields, Some refresh when refresh <> "" ->
        if !auth_write = Some `Logout || Platform_native.local_storage_get "refresh-token" <> Some refresh
        then Js.Promise.reject (Failure "Desktop session changed")
        else begin
          let owner = Wire.kw "auth/desktop-session", Wire.String (sha256_hex refresh) in
          let request = post_request base name (make_args (Wire.Map (owner :: fields))) in
          let id = Host.random_uuid () in
          let finish _ = Hashtbl.remove auth_posts id; Js.Promise.resolve () in
          let settled = Js.Promise.chain request finish finish in
          Hashtbl.add auth_posts id settled;
          request
        end
    | _ -> post_request base name args
  in
  match name, args with
  | "thread-api/sync-app-state", [state] -> publish state (fun s -> [s])
  | "thread-api/ensure-id&access-token", [repo; state] -> publish state (fun s -> [repo; s])
  | "thread-api/db-sync-list-remote-graphs", [state; config] -> publish state (fun s -> [s; config])
  | _ -> post_request base name args

(* Scan the registry off the UI thread, including daemons detached by a
   graph switch. Only a definitively dead process is safe to skip on a
   failed probe. Never attach, spawn, or shut down a worker here. *)
let logout_targets () =
  let result, resolve, reject = Js.Promise.pending () in
  ignore (Thread.create (fun () ->
    try
      let root, graphs, lifecycle, _ = attachment_key "" in
      let complete = ref true in
      let entries = server_entries ~on_invalid:(fun () -> complete := false) () in
      let ports = entries |> List.filter_map (fun (pid, port) ->
        match daemon_identity ~pid ~port with
        | Some (r, g, l, _) ->
            if (r, g, l) = (root, graphs, lifecycle) then Some port else None
        | None ->
            if not (Platform_native.process_exited pid) then complete := false;
            None)
      in
      Host.enqueue (fun () -> resolve (ports, !complete))
    with e -> Host.enqueue (fun () -> reject e)) ());
  result

let logout session =
  let pending = Hashtbl.to_seq_values auth_posts |> Array.of_seq in
  (* A publication already sent over a different socket can arrive after
     logout. Drain these first, but still contact every worker on timeout. *)
  let deadline, expire, _ = Js.Promise.pending () in
  let timer = Host.set_timeout (fun () -> expire false) (1000 * logout_timeout_seconds) in
  let drained = Js.Promise.then_ (fun _ -> Js.Promise.resolve true) (Js.Promise.all pending) in
  let* settled = Js.Promise.race [|drained; deadline|] in
  Host.clear_timeout timer;
  let* ports, complete = logout_targets () in
  let invalidate port =
    let base = "http://127.0.0.1:" ^ string_of_int port in
    (let* ack = post_request ~timeout:(float_of_int logout_timeout_seconds)
         base "thread-api/db-sync-logout" [Wire.String session] in
     Js.Promise.resolve (Option.is_some (Wire.as_bool ack)))
    |> Js.Promise.catch (fun _ -> Js.Promise.resolve false)
  in
  let* results = Js.Promise.all (Array.map invalidate (Array.of_list ports)) in
  if settled && complete && Array.for_all Fun.id results then Js.Promise.resolve ()
  else Js.Promise.reject (Failure "Incomplete desktop logout")

let ordered_write_method = function
  | "thread-api/transact" | "thread-api/apply-outliner-ops"
  | "thread-api/undo-redo-undo" | "thread-api/undo-redo-redo" -> true
  | _ -> false

(* The browser worker receives postMessage calls in issue order. Native
   invokes run on different connections, so a later write can
   reach the daemon first and overwrite an earlier edit. Chain the write
   endpoints whose callers rely on that ordering; reads keep their
   concurrency, including the daemon's explicit sync-yield reads. *)
let post_ordered_invoke t base_url name args =
  if not (ordered_write_method name) then post_invoke base_url name args
  else begin
    let result =
      let* _ = t.write_tail in
      post_invoke base_url name args
    in
    t.write_tail <-
      (Js.Promise.then_ (fun _ -> Js.Promise.resolve ()) result
       |> Js.Promise.catch (fun _ -> Js.Promise.resolve ()));
    result
  end

let trim_bounds s start stop =
  let space c = c = ' ' || c = '\t' || c = '\r' || c = '\n' || c = '\012' in
  let last = ref stop in
  while !last > start && space s.[!last - 1] do
    decr last
  done;
  let first = ref start in
  while !first < !last && space s.[!first] do
    incr first
  done;
  (!first, !last)

(* SSE: lines "data: {json}"; payload is a transit string carrying
   [<kw> ...]. *)
let sse_thread ~host ~port ~path ~state ~on_ready ~emit =
  http_get_stream ~host ~port ~path ~state ~on_ready
    ~on_line:(fun line ->
      let line_start, line_stop = trim_bounds line 0 (String.length line) in
      if line_stop - line_start > 5 && Str_util.starts_at line line_start "data:" then
        let data_start, data_stop = trim_bounds line (line_start + 5) line_stop in
        let data = String.sub line data_start (data_stop - data_start) in
        (match (try Some (Js.Json.parseExn data) with _ -> None) with
         | Some j -> (
             match
               Option.bind (json_field "payload" j) Js.Json.decodeString
             with
             | Some s -> (
                 match
                   (try Some (Transit.of_string s) with _ -> None)
                 with
                 | Some (Wire.Array (Wire.Keyword kind :: rest))
                 | Some (Wire.List (Wire.Keyword kind :: rest)) ->
                     let payload =
                       match rest with
                       | [ p ] -> p
                       | _ -> Wire.Array rest
                     in
                     if kind = "local-graph-gone" then
                       (match Wire.get payload "repo" with
                        | Some (Wire.String deleted_repo) ->
                            Mutex.protect attach_mu (fun () ->
                                detach (attachment_key deleted_repo))
                        | _ -> ());
                     Host.enqueue (fun () ->
                         if not (Atomic.get state.stopped) then emit kind payload)
                 | _ -> ())
             | None -> ())
         | None -> ()))

let subscribe_events ?(on_loss = fun _ -> ()) ~active_graph base_url ~emit =
  let host, port = host_port base_url in
  let path = if active_graph then "/v1/events?client=native" else "/v1/events" in
  let ready, resolve, reject = Js.Promise.pending () in
  let state =
    { stopped = Atomic.make false; subscribed = ready; mutex = Mutex.create (); socket = None }
  in
  ignore (Thread.create (fun () ->
      try sse_thread ~host ~port ~path ~state ~emit
          ~on_ready:(fun () -> Host.enqueue (fun () -> resolve ()))
      with error ->
        if not (Atomic.get state.stopped) then begin
          prerr_endline ("[daemon] SSE stream ended: " ^ Printexc.to_string error);
          Host.enqueue (fun () ->
              reject error;
              if not (Atomic.exchange state.stopped true) then on_loss state)
        end) ());
  state, ready

let list_graphs t : Wire.t Js.Promise.t =
  let* graphs = ipc [ Wire.String "getGraphs" ] in
  let names =
    match graphs with
    | Wire.Array xs | Wire.List xs -> xs
    | _ -> []
  in
  Js.Promise.resolve
    (Wire.Array
       (List.filter_map (function
          | Wire.String repo when Hashtbl.mem t.importing repo -> None
          | w -> Some (Wire.Map [ (Wire.kw "name", w) ])) names))

let flush_pending (t : transport) : unit Js.Promise.t =
  let rec loop () =
    if Queue.is_empty t.pending then Js.Promise.resolve ()
    else
      let name, args = Queue.take t.pending in
      (* A login queued before the first attachment can outlive logout. *)
      match name, args with
      | "thread-api/sync-app-state", [state]
        when Wire.map_get_string state "auth/refresh-token"
             <> Platform_native.local_storage_get "refresh-token" -> loop ()
      | _ ->
          let* _ = post_invoke t.base_url name args in
          loop ()
  in
  loop ()

let runtime_base_with_spawn repo options =
  let* runtime = ipc [ Wire.String "db-worker-runtime"; Wire.String repo; options ] in
  match Wire.map_get_string runtime "base-url" with
  | Some base when base <> "" ->
      Js.Promise.resolve (base, Wire.get runtime "spawned?" = Some (Wire.Bool true))
  | _ -> Js.Promise.reject (Failure ("db-worker-runtime returned no base-url for " ^ repo))

let runtime_base repo options =
  let* base, _ = runtime_base_with_spawn repo options in
  Js.Promise.resolve base

let attach_staging_worker repo =
  let complete, resolve, reject = Js.Promise.pending () in
  ignore (Thread.create (fun () ->
      try
        run_lifecycle_create_graph repo;
        let worker = ensure_attached repo in
        Host.enqueue (fun () -> resolve worker)
      with error -> Host.enqueue (fun () -> reject error)) ());
  complete

let rec attach (t : transport) (repo : string) (base_url : string) : unit =
  let restoring = t.repo = repo in
  Option.iter stop_events t.sse;
  t.base_url <- base_url;
  t.repo <- repo;
  boot_mark ("sse attach " ^ repo);
  let state, ready =
    subscribe_events ~active_graph:true base_url ~emit:(fun kind payload -> t.sink kind payload)
      ~on_loss:(reconnect t repo)
  in
  t.sse <- Some state;
  if restoring then
    ignore (let* () = ready in
      if not (Atomic.get state.stopped) then
        t.sink "daemon-stream-restored" (Wire.String repo);
      Js.Promise.resolve ())

and reconnect t repo lost =
  (* An explicit open can supersede us during either the delay or the probe. *)
  let current () = Option.exists (fun state -> state == lost) t.sse in
  let rec retry () =
    if current () && graph_db_exists repo then begin
      let background = Wire.Map [Wire.kw "background?", Wire.Bool true] in
      ignore
        (Js.Promise.chain (runtime_base repo background)
           (fun base ->
             if current () then attach t repo base;
             Js.Promise.resolve ())
           (fun _ ->
             if current () then ignore (Host.set_timeout retry 5000);
             Js.Promise.resolve ()))
    end
  in
  ignore (Host.set_timeout retry 1000)

let account_auth_worker = ref None
let account_auth_lock = Mutex.create ()
let account_keys_lock = Mutex.create ()

let write_account_frame output name args =
  let request = Wire.Array [Wire.String name; Wire.Array args] in
  output_string output (Transit.to_string request ^ "\n");
  flush output

let post_account_request ?(interactive = false) t name args =
  let handle, resolve, reject = Js.Promise.pending () in
  (* A password dialog can stay open while other windows need account calls. *)
  let lock = if interactive then account_keys_lock else account_auth_lock in
  ignore
    (Thread.create
       (fun () ->
         let ids = ref [] in
         let finish f = Host.enqueue (fun () ->
             List.iter (fun id ->
               if Hashtbl.mem t.account_requests id then begin
                 Hashtbl.remove t.account_requests id;
                 t.sink "db-worker/account-ui-request-ended" (Wire.String id)
               end) !ids;
             f ()) in
         try
           (* Handle a closed child pipe as EPIPE in this thread. *)
           if not Sys.win32 then ignore (Thread.sigmask Unix.SIG_BLOCK [Sys.sigpipe]);
           let reply =
             Mutex.protect lock (fun () ->
                 let channels =
                   match if interactive then None else !account_auth_worker with
                   | Some channels -> channels
                   | None ->
                       let bin = daemon_bin () in
                       let argv =
                         if interactive then begin
                           let root = root_dir () in
                           mkdir_p root;
                           [|bin; "--account-keys"; root|]
                         end else [|bin; "--account-auth"|]
                       in
                       let channels = Unix.open_process_args bin argv in
                       if not interactive then account_auth_worker := Some channels;
                       channels
                 in
                 let input, output = channels in
                 let output_lock = Mutex.create () in
                 let writable = ref true in
                 let reply name args =
                   ignore (Thread.create (fun () ->
                     if not Sys.win32 then ignore (Thread.sigmask Unix.SIG_BLOCK [Sys.sigpipe]);
                     try
                       Mutex.protect output_lock (fun () ->
                         if !writable then write_account_frame output name args)
                     with _ -> prerr_endline "[daemon] Could not reply to detached account worker") ())
                 in
                 let rec read () =
                   match Transit.of_string (input_line input) with
                   | Wire.Array [Wire.Keyword "db-worker/ui-request"; payload] ->
                       let id = match Wire.map_get_string payload "request-id" with
                         | Some id -> id
                         | None -> failwith "Missing detached UI request ID" in
                       ids := id :: !ids;
                       Host.enqueue (fun () ->
                         Hashtbl.replace t.account_requests id reply;
                         t.sink "db-worker/ui-request" payload);
                       read ()
                   | result -> result
                 in
                 try
                   let result =
                     Fun.protect
                       ~finally:(fun () -> Mutex.protect output_lock (fun () -> writable := false))
                       (fun () -> write_account_frame output name args; read ())
                   in
                   if interactive then ignore (Unix.close_process channels);
                   result
                 with error ->
                   if not interactive then account_auth_worker := None;
                   (try ignore (Unix.close_process channels) with _ -> ());
                   raise error)
           in
           finish (fun () ->
               match reply with
               | Wire.Nil -> reject (Failure ("Detached account worker failed: " ^ name))
               | _ -> resolve reply)
         with error ->
           finish (fun () -> reject error))
       ());
  handle

let shutdown_staging_worker base exited =
  let complete, resolve, reject = Js.Promise.pending () in
  let host, port = host_port base in
  ignore (Thread.create (fun () ->
      try
        release_endpoint host port;
        let status, _ = http_post ~timeout:None ~host ~port ~path:"/v1/shutdown" ~body:"" in
        if status <> 200 then failwith "Download worker shutdown rejected";
        (* Shutdown acknowledges before releasing graph ownership. Keep
           the download reserved until the owned child has exited. *)
        let deadline = Unix.gettimeofday () +. 15. in
        while not (Atomic.get exited) do
          if Unix.gettimeofday () > deadline then
            failwith "Download worker did not exit after shutdown";
          Unix.sleepf 0.01
        done;
        Host.enqueue (fun () -> resolve ())
      with error -> Host.enqueue (fun () -> reject error)) ());
  Js.Promise.catch (fun error ->
      prerr_endline ("[daemon] staging worker cleanup failed: " ^ Printexc.to_string error);
      Js.Promise.resolve ()) complete

let cleanup_staging_worker repo = function
  | Some (base, exited) when not (graph_db_exists repo) ->
      shutdown_staging_worker base exited
  | _ -> Js.Promise.resolve ()

let import_graph t repo method_name args =
  if Option.is_none (listed_graph_name (encode_graph repo)) then
    Js.Promise.reject (Failure "Graph name is reserved or hidden")
  else if Hashtbl.mem t.opening repo || Hashtbl.mem t.importing repo || graph_db_exists repo then
    Js.Promise.reject (Failure ("Import target is already in use: " ^ repo))
  else begin
    let spawned = ref None in
    (* Keep the current graph's worker attached until the imported graph opens. *)
    Hashtbl.add t.importing repo None;
    (let* base, exited = attach_staging_worker repo in
     spawned := Option.map (fun flag -> base, flag) exited;
     if graph_db_exists repo then failwith ("Import target is already in use: " ^ repo);
     Hashtbl.replace t.importing repo (Some base);
     let* result = post_invoke base method_name args in
     (match result with
      | Wire.Tagged (("error" | "js/Error"), _) -> failwith "Could not import graph"
      | _ -> ());
     Hashtbl.remove t.importing repo;
     Js.Promise.resolve result)
    |> Js.Promise.catch (fun error ->
           let* () = cleanup_staging_worker repo !spawned in
           Hashtbl.remove t.importing repo;
           Js.Promise.reject error)
  end

let download_remote_graph t repo uuid e2ee app_state config schema =
  if Option.is_some t.download_requests then
    Js.Promise.resolve (download_error "graph-download-in-progress")
  else if Hashtbl.mem t.opening repo || Hashtbl.mem t.importing repo
          || graph_db_exists repo then
    Js.Promise.resolve (download_error "graph-download-target-exists")
  else begin
    let requests = Hashtbl.create 4 in
    t.download_requests <- Some requests;
    Hashtbl.replace t.importing repo None;
    let events = ref None in
    let spawned_worker = ref None in
    let waiting_for_completion = ref false in
    let finish () =
      Option.iter stop_events !events;
      Hashtbl.remove t.importing repo;
      t.download_requests <- None;
      (* The invoke response may arrive ahead of the final SSE log. *)
      if !waiting_for_completion then
        t.sink "rtc-log"
          (Wire.Map
             [ Wire.kw "type", Wire.kw "rtc.log/download"
             ; Wire.kw "sub-type", Wire.kw "download-completed" ])
    in
    let cleanup_failed_worker () =
      Option.iter stop_events !events;
      cleanup_staging_worker repo !spawned_worker
    in
    (let* base, exited = attach_staging_worker repo in
     spawned_worker := Option.map (fun exited -> base, exited) exited;
     (* The active graph keeps its event stream. Replies to password
        and Keychain requests go back to the daemon that asked. *)
     let emit kind payload =
       match kind with
       | "db-worker/ui-request" ->
           Option.iter (fun id -> Hashtbl.replace requests id base)
             (Wire.map_get_string payload "request-id");
           t.sink kind payload
       | "rtc-log" ->
           (match Wire.get payload "type", Wire.get payload "sub-type" with
            | Some (Wire.Keyword "rtc.log/download"), Some (Wire.Keyword sub_type) ->
                waiting_for_completion := sub_type <> "download-completed"
            | _ -> ());
           t.sink kind payload
       | _ -> ()
     in
     let state, ready = subscribe_events ~active_graph:false base ~emit in
     events := Some state;
     let* () = ready in
     (* Apply and renew the login on the daemon that will fetch the snapshot. *)
     let* auth =
       post_invoke base "thread-api/ensure-id&access-token"
         [ Wire.String repo; app_state ]
     in
     let* () =
       match Wire.get auth "id-token" with
       | Some (Wire.String token) when token <> "" -> Js.Promise.resolve ()
       | _ -> Js.Promise.reject (Failure "Could not renew sync session")
     in
     let* _ = post_invoke base "thread-api/set-db-sync-config" [ config ] in
     let* snapshot =
       post_invoke base "thread-api/db-sync-download-graph-by-id"
         [ Wire.String repo; uuid; e2ee; Wire.Bool true; schema ]
     in
     (* Worker operation failures can arrive as error transit in an HTTP 200. *)
     let* result =
       match snapshot with
       | Wire.Tagged (("error" | "js/Error"), _) ->
           let* () = cleanup_failed_worker () in
           Js.Promise.resolve snapshot
       | _ -> Js.Promise.resolve snapshot
     in
     finish ();
     Js.Promise.resolve result)
    |> Js.Promise.catch (fun error ->
           let* () = cleanup_failed_worker () in
           finish ();
           Js.Promise.reject error)
  end

let release_runtime_after_writes t repo =
  let writes = t.write_tail in
  ignore
    ((let* _ = writes in
      let* _ = ipc [ Wire.String "releaseDbWorkerRuntime"; Wire.String repo ] in
      Js.Promise.resolve ())
     |> Js.Promise.catch (fun _ -> Js.Promise.resolve ()))

(* Discovery does not pin a shared worker. If its owner exits before
   subscription, rediscover once before sending any graph operations. *)
let open_runtime t repo =
  let current state = Option.exists (fun active -> active == state) t.sse in
  let rec connect ~retry base =
    (match t.sse with
     | Some state when base = t.base_url && repo = t.repo && not (Atomic.get state.stopped) -> ()
     | _ ->
         if t.repo <> "" && t.repo <> repo then release_runtime_after_writes t t.repo;
         attach t repo base);
    let state = Option.get t.sse in
    Js.Promise.chain state.subscribed
        (fun () -> Js.Promise.resolve base)
        (fun error ->
           if retry && current state && not (Atomic.exchange state.stopped true) then
             (* Own this retry instead of scheduling a second background reconnect. *)
             let* replacement = runtime_base repo (Wire.Map []) in
             if current state then connect ~retry:false replacement
             else Js.Promise.reject error
           else Js.Promise.reject error)
  in
  let* base =
    runtime_base repo (Wire.Map [])
    |> Js.Promise.catch (fun error ->
        (* A failed runtime rediscovery for the current graph means the
           cached worker was unhealthy or generation-stale. Its active SSE
           connection is the old observer/pin: retire it even when no
           replacement could be started, or that pin can keep the old worker
           alive and block the replacement's ownership admission. *)
        (match t.sse with
         | Some state when t.repo = repo && not (Atomic.get state.stopped) ->
             stop_events state
         | _ -> ());
        Js.Promise.reject error)
  in
  connect ~retry:true base

let invoke (t : transport) (name : string) (args : Wire.t list) :
    Wire.t Js.Promise.t =
  let account_reply =
    match name, args with
    | ("thread-api/resolve-ui-request" | "thread-api/reject-ui-request"), Wire.String id :: _ ->
        Option.map (fun reply ->
          Hashtbl.remove t.account_requests id;
          reply name args) (Hashtbl.find_opt t.account_requests id)
    | _ -> None
  in
  let reply_route =
    match name, args with
    | ("thread-api/resolve-ui-request" | "thread-api/reject-ui-request"),
      Wire.String id :: _ ->
        Option.bind t.download_requests (fun requests -> Hashtbl.find_opt requests id)
    | _ -> None
  in
  if Option.is_some account_reply then Js.Promise.resolve Wire.Nil
  else match reply_route, name, args with
  | None, ("thread-api/resolve-ui-request" | "thread-api/reject-ui-request"), _
    when t.base_url = "" ->
      Js.Promise.resolve Wire.Nil
  | Some base, _, _ -> post_invoke base name args
  | None, "ui/download-remote-graph",
    [ Wire.String repo; (Wire.String _ as uuid); (Wire.Bool _ as e2ee)
    ; app_state; config; schema ] ->
      download_remote_graph t repo uuid e2ee app_state config schema
  | None, "thread-api/init", _ -> Js.Promise.resolve Wire.Nil
  | None, "thread-api/ensure-id&access-token", [auth] ->
      if t.base_url = "" || not (graph_db_exists t.repo) then post_account_request t name args
      else post_invoke t.base_url name [Wire.String t.repo; auth]
  | None, "thread-api/db-sync-prepare-user-rsa-keys", [_; _] ->
      post_account_request ~interactive:true t name args
  | None, "thread-api/db-sync-list-remote-graphs", [_; _] ->
      if t.base_url = "" || not (graph_db_exists t.repo) then post_account_request t name args
      else post_invoke t.base_url name args
  | None, ("thread-api/db-sync-start" | "thread-api/db-sync-stop"), _
    when t.base_url = "" ->
      (* The generic startup queue resolves immediately and flushes during
         graph opening. RTC transitions must either reach the attached worker
         or fail explicitly; otherwise callers cannot observe their outcome. *)
      Js.Promise.reject (Failure "RTC control requires an attached graph worker")
  | None, "thread-api/validate-export", [_] -> post_account_request t name args
  | None, ("thread-api/scan-file-graph" | "thread-api/discard-file-graph-scan"), _ ->
      post_account_request t name args
  | None, "thread-api/list-db", _ -> list_graphs t
  | None, "thread-api/import-db-binary", [Wire.String repo; Wire.Binary _; Wire.Map _] ->
      import_graph t repo name args
  | None, "thread-api/import-graph", [Wire.String repo; Wire.Map _] ->
      import_graph t repo name args
  | None, "thread-api/create-or-open-db", Wire.String repo :: options :: _
    when Wire.get options "background?" = Some (Wire.Bool true) ->
        let target_dir = Filename.concat (graphs_dir ()) (encode_graph repo) in
        let target_existed = Sys.file_exists target_dir in
        if Hashtbl.mem t.opening repo || Hashtbl.mem t.importing repo
           || Graph_assets.occupied target_dir
        then Js.Promise.reject (Failure ("Import target is already in use: " ^ repo))
        else begin
          (* Only import and rollback use this worker until normal activation.
             Keep the current graph's invokes and event stream attached. *)
          Hashtbl.replace t.importing repo None;
          (let* _ = ipc [ Wire.String "createGraph"; Wire.String repo ] in
           let* base = runtime_base repo options in
           Hashtbl.replace t.importing repo (Some base);
           post_invoke base name args)
          |> Js.Promise.catch (fun error ->
                 (* The importer only rolls back after a successful creation,
                    so no cleanup call follows a rejected one. Release the
                    reservation here or every retry stays "already in use". *)
                 if not target_existed then Graph_assets.remove_unoccupied target_dir;
                 Hashtbl.remove t.importing repo;
                 Js.Promise.reject error)
        end
  | None, "thread-api/create-or-open-db", Wire.String repo :: options :: _ ->
        if Hashtbl.mem t.importing repo then
          Js.Promise.reject (Failure ("Graph import is in progress: " ^ repo))
        else begin
          let count = Option.value (Hashtbl.find_opt t.opening repo) ~default:0 in
          Hashtbl.replace t.opening repo (count + 1);
          let release () =
            match Hashtbl.find t.opening repo with
            | 1 -> Hashtbl.remove t.opening repo
            | count -> Hashtbl.replace t.opening repo (count - 1)
          in
          (let* result =
            (* Plain open passes an empty options map. Creation/import
               requests carry initial data or config and need lifecycle
               creation before the daemon can be admitted. *)
            let creating =
              Wire.get options "config" <> None
              || Wire.get options "datoms" <> None
              || Wire.get options "debug-transit-raw" <> None
              || Wire.get options "import-type" <> None
            in
            let* _ =
              if creating then ipc [ Wire.String "createGraph"; Wire.String repo ]
              else Js.Promise.resolve Wire.Nil
            in
            let* base = open_runtime t repo in
            let* _ = flush_pending t in
            post_invoke base name args
          in
          release ();
          Js.Promise.resolve result)
          |> Js.Promise.catch (fun error ->
                 release ();
                 Js.Promise.reject error)
        end
  | None, "thread-api/create-or-open-db", _ ->
      Js.Promise.reject (Failure "create-or-open-db: bad args")
  | None, ("thread-api/import-file-graph" | "thread-api/cancel-import-file-graph"),
    Wire.String repo :: _
    when Hashtbl.mem t.importing repo ->
      (match Hashtbl.find t.importing repo with
       | Some base -> post_invoke base name args
       | None -> Js.Promise.reject (Failure ("Import worker is not ready for " ^ repo)))
  | None, "ui/finish-file-graph-import", [ Wire.String repo ] ->
      Hashtbl.remove t.importing repo;
      Js.Promise.resolve Wire.Nil
  | None, "thread-api/unsafe-unlink-db", Wire.String repo :: options :: _
    when Wire.get options "background?" = Some (Wire.Bool true) ->
      (match Hashtbl.find_opt t.importing repo with
       | None | Some None ->
           Hashtbl.remove t.importing repo;
           Js.Promise.resolve Wire.Nil
       | Some (Some base) ->
           (let* result = post_invoke base name args in
            Hashtbl.remove t.importing repo;
            Js.Promise.resolve result)
           |> Js.Promise.catch (fun error ->
                  Hashtbl.remove t.importing repo;
                  Js.Promise.reject error))
  | None, "thread-api/unsafe-unlink-db", Wire.String repo :: _
    when not (Graph_dir.same_repo t.repo repo) ->
      let background = Wire.Map [Wire.kw "background?", Wire.Bool true] in
      let* base = runtime_base repo background in
      post_invoke base name args
  | None, "thread-api/db-sync-remote-graph-deleted", Wire.String repo :: _
    when not (Graph_dir.same_repo t.repo repo) ->
      let background = Wire.Map [Wire.kw "background?", Wire.Bool true] in
      let release spawned () =
        if spawned && not (Graph_dir.same_repo t.repo repo)
           && not (Hashtbl.mem t.opening repo)
        then
          ipc [ Wire.String "releaseDbWorkerRuntime"; Wire.String repo ]
          |> Js.Promise.catch (fun _ -> Js.Promise.resolve Wire.Nil)
        else Js.Promise.resolve Wire.Nil
      in
      let* base, spawned = runtime_base_with_spawn repo background in
      post_invoke base name args
      |> Js.Promise.then_ (fun result ->
          Js.Promise.then_ (fun _ -> Js.Promise.resolve result) (release spawned ()))
      |> Js.Promise.catch (fun error ->
          Js.Promise.then_ (fun _ -> Js.Promise.reject error) (release spawned ()))
  | _ ->
      if t.base_url = "" then (
        Queue.add (name, args) t.pending;
        Js.Promise.resolve Wire.Nil)
      else post_ordered_invoke t t.base_url name args

(* Each native renderer owns one transport, including on macOS where
   the shortcut listener can remain running without a graph window. *)
let window_transport : transport option ref = ref None

let dispose () =
  Option.iter (fun t ->
      let events = t.sse in
      t.sse <- None;
      Option.iter stop_events events) !window_transport;
  window_transport := None;
  Mutex.protect attach_mu (fun () ->
      List.iter detach (List.of_seq (Hashtbl.to_seq_keys attached)))

let create_transport () : transport =
  let t =
    { base_url = ""
    ; repo = ""
    ; sse = None
    ; sink = (fun _ _ -> ())
    ; write_tail = Js.Promise.resolve ()
    ; pending = Queue.create ()
    ; opening = Hashtbl.create 4
    ; importing = Hashtbl.create 4
    ; download_requests = None
    ; account_requests = Hashtbl.create 4
    ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())
    }
  in
  window_transport := Some t;
  t

let is_electron () = true
