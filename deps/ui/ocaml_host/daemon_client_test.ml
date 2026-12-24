open Daemon_client

let wait_for message ready =
  let deadline = Unix.gettimeofday () +. 4. in
  while not (ready ()) do
    if Unix.gettimeofday () > deadline then failwith message;
    Host.drain ();
    Unix.sleepf 0.002
  done

let await p =
  wait_for "invoke did not settle" (fun () -> p.Js.Promise.state <> Pending);
  match p.Js.Promise.state with
  | Resolved v -> v
  | Rejected exn -> raise exn
  | Pending -> assert false

let with_daemon test =
  let listener = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Fun.protect ~finally:(fun () -> Unix.close listener) (fun () ->
    Unix.bind listener (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
    Unix.listen listener 8;
    match Unix.getsockname listener with
    | Unix.ADDR_INET (_, port) ->
        test listener port ("http://127.0.0.1:" ^ string_of_int port)
    | _ -> assert false)

let readable fd =
  if Unix.select [fd] [] [] 4. = ([], [], []) then
    failwith "timed out waiting for a request or connection close"

let accept listener =
  readable listener;
  let fd, _ = Unix.accept listener in
  Unix.setsockopt_float fd Unix.SO_RCVTIMEO 4.;
  Unix.in_channel_of_descr fd, Unix.out_channel_of_descr fd

let request (ic, _) =
  let rec headers () = if input_line ic <> "\r" then headers () in
  let line = input_line ic in
  headers ();
  if really_input_string ic 2 <> "[]" then failwith "expected empty argument vector";
  line

let send (_, oc) body =
  Printf.fprintf oc "HTTP/1.1 200 OK\r\n%s%!" body

let check_closed (ic, _) =
  readable (Unix.descr_of_in_channel ic);
  match input_char ic with
  | exception End_of_file -> ()
  | _ -> failwith "unexpected replay"

let check_failure body =
  with_daemon (fun listener _ base ->
    let call = post_request base "thread-api/import-db-binary" [] in
    let ((ic, _) as socket) = accept listener in
    ignore (request socket);
    send socket body;
    Unix.shutdown (Unix.descr_of_in_channel ic) Unix.SHUTDOWN_SEND;
    wait_for "broken response left invoke pending" (fun () -> call.state <> Pending);
    (match call.state with
     | Rejected _ -> ()
     | _ -> failwith "broken response reported success");
    check_closed socket;
    close_in ic)

(* Lifecycle-orchestration tests use an isolated root and a real loopback
   HTTP/SSE endpoint. The endpoint is only a wire-compatible worker: all
   attach, reuse, release, and subscription decisions under test are made by
   the actual Daemon_client code. *)
let rec remove_tree path =
  if Sys.file_exists path then begin
    if Sys.is_directory path then begin
      Sys.readdir path
      |> Array.iter (fun entry -> remove_tree (Filename.concat path entry));
      Unix.rmdir path
    end else
      Sys.remove path
  end

let daemon_test_base = Filename.temp_file "daemon-client-lifecycle" ""
let () = Sys.remove daemon_test_base
let daemon_test_root = Filename.concat daemon_test_base "root"
let daemon_test_graphs = Filename.concat daemon_test_root "graphs"
let () =
  Unix.mkdir daemon_test_base 0o700;
  Unix.mkdir daemon_test_root 0o700;
  Unix.mkdir daemon_test_graphs 0o700;
  Unix.putenv "LOGSEQ_ROOT_DIR" daemon_test_root;
  Unix.putenv "LOGSEQ_GRAPHS_DIR" daemon_test_graphs;
  (* Embedding configuration is process-wide. Make the expected health
     fingerprint independent of the developer machine running this test. *)
  Unix.putenv "LOGSEQ_EMBEDDINGS_URL" "";
  Unix.putenv "LOGSEQ_EMBEDDING_MODEL" ""

let daemon_test_lifecycle = lifecycle_dir ()
let () =
  mkdir_p daemon_test_lifecycle;
  at_exit (fun () -> remove_tree daemon_test_base)

let json_quote s =
  let b = Buffer.create (String.length s + 2) in
  Buffer.add_char b '"';
  String.iter
    (fun c ->
       match c with
       | '"' -> Buffer.add_string b "\\\""
       | '\\' -> Buffer.add_string b "\\\\"
       | '\n' -> Buffer.add_string b "\\n"
       | '\r' -> Buffer.add_string b "\\r"
       | '\t' -> Buffer.add_string b "\\t"
       | c when Char.code c < 0x20 ->
           Buffer.add_string b (Printf.sprintf "\\u%04x" (Char.code c))
       | c -> Buffer.add_char b c)
    s;
  Buffer.add_char b '"';
  Buffer.contents b

let write_all fd s =
  let rec loop offset =
    if offset < String.length s then begin
      let written = Unix.write_substring fd s offset (String.length s - offset) in
      loop (offset + written)
    end
  in
  loop 0

type fake_daemon =
  { fake_listener : Unix.file_descr
  ; fake_port : int
  ; fake_base : string
  ; fake_repo : string
  ; fake_mutex : Mutex.t
  ; mutable fake_stopped : bool
  ; mutable fake_listener_open : bool
  ; mutable fake_accept_thread : Thread.t option
  ; mutable fake_health_requests : int
  ; mutable fake_invoke_requests : string list
  ; mutable fake_shutdown_posts : int
  ; mutable fake_unavailable : bool
  ; mutable fake_sse_opens : int
  ; mutable fake_sse_closes : int
  ; mutable fake_sse_fds : Unix.file_descr list
  }

let fake_mutate d f = Mutex.protect d.fake_mutex f

let fake_counts d =
  fake_mutate d (fun () ->
      ( d.fake_health_requests
      , List.length d.fake_invoke_requests
      , d.fake_shutdown_posts
      , d.fake_sse_opens
      , d.fake_sse_closes ))

let fake_close_sse d fd =
  let present =
    fake_mutate d (fun () ->
        if List.exists ((=) fd) d.fake_sse_fds then begin
          d.fake_sse_fds <- List.filter ((<>) fd) d.fake_sse_fds;
          d.fake_sse_closes <- d.fake_sse_closes + 1;
          true
        end else
          false)
  in
  if present then begin
    (try Unix.shutdown fd Unix.SHUTDOWN_ALL with Unix.Unix_error _ -> ());
    (try Unix.close fd with Unix.Unix_error _ -> ())
  end

let strip_cr s =
  if s <> "" && s.[String.length s - 1] = '\r' then
    String.sub s 0 (String.length s - 1)
  else s

let read_fake_request ic =
  let request_line = strip_cr (input_line ic) in
  let rec headers length =
    let line = strip_cr (input_line ic) in
    if line = "" then length
    else
      match String.index_opt line ':' with
      | Some i
        when String.lowercase_ascii (String.sub line 0 i) = "content-length" ->
          headers (int_of_string_opt (String.trim (String.sub line (i + 1) (String.length line - i - 1))))
      | _ -> headers length
  in
  let body =
    match headers None with
    | Some n when n > 0 -> really_input_string ic n
    | _ -> ""
  in
  request_line, body

let send_chunked_json fd status body =
  write_all fd
    (Printf.sprintf
       "HTTP/1.1 %d status\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n%X\r\n%s\r\n0\r\n\r\n"
       status (String.length body) body)

let fake_health_json d =
  let fingerprint = sha256_hex "0:0:" in
  let root = Unix.realpath daemon_test_root in
  let graphs = Unix.realpath daemon_test_graphs in
  let lifecycle = Unix.realpath daemon_test_lifecycle in
  let q = json_quote in
  "{"
  ^ "\"repo\":" ^ q d.fake_repo
  ^ ",\"status\":\"ready\""
  ^ ",\"host\":\"127.0.0.1\""
  ^ ",\"port\":" ^ string_of_int d.fake_port
  ^ ",\"pid\":" ^ string_of_int (Unix.getpid ())
  ^ ",\"owner-source\":\"electron\""
  ^ ",\"ownership-protocol\":\"sqlite-v1\""
  ^ ",\"invoke-protocol\":\"bare-transit-v1\""
  ^ ",\"native-shutdown-guard\":true"
  ^ ",\"generation\":\"daemon-client-test-generation\""
  ^ ",\"root-dir\":" ^ q root
  ^ ",\"storage\":{\"root\":" ^ q root
  ^ ",\"graphsDir\":" ^ q graphs
  ^ ",\"lifecycleDir\":" ^ q lifecycle ^ "}"
  ^ ",\"embedding-config-fingerprint\":" ^ q fingerprint
  ^ ",\"revision\":\"daemon-client-test\"}"

let monitor_sse_close d fd =
  ignore
    (Thread.create
       (fun () ->
          let bytes = Bytes.create 128 in
          let rec drain () =
            match Unix.read fd bytes 0 (Bytes.length bytes) with
            | 0 -> fake_close_sse d fd
            | _ -> drain ()
          in
          (try drain () with _ -> fake_close_sse d fd))
       ())

let rec serve_fake_connection d fd =
  let ic = Unix.in_channel_of_descr fd in
  let rec loop () =
    match read_fake_request ic with
    | exception End_of_file -> ()
    | request_line, _body ->
        let method_, path =
          match String.split_on_char ' ' request_line with
          | method_ :: path :: _ -> method_, path
          | _ -> "", ""
        in
        if method_ = "GET" && path = "/healthz" then begin
          let unavailable =
            fake_mutate d (fun () ->
                d.fake_health_requests <- d.fake_health_requests + 1;
                d.fake_unavailable)
          in
          send_chunked_json fd (if unavailable then 503 else 200) (fake_health_json d);
          loop ()
        end
        else if method_ = "GET" && String.starts_with ~prefix:"/v1/events" path then begin
          write_all fd
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n\n";
          fake_mutate d (fun () ->
              d.fake_sse_opens <- d.fake_sse_opens + 1;
              d.fake_sse_fds <- fd :: d.fake_sse_fds);
          monitor_sse_close d fd
        end
        else if method_ = "POST" && String.starts_with ~prefix:"/v1/invoke" path then begin
          fake_mutate d (fun () ->
              d.fake_invoke_requests <- path :: d.fake_invoke_requests);
          write_all fd "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\ntrue";
          loop ()
        end
        else if method_ = "POST" && path = "/v1/shutdown" then begin
          fake_mutate d (fun () ->
              d.fake_shutdown_posts <- d.fake_shutdown_posts + 1);
          write_all fd "HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\n{\"ok\":true}";
          loop ()
        end
        else begin
          write_all fd "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n";
          loop ()
        end
  in
  (try loop () with End_of_file -> () | Unix.Unix_error _ -> () | Sys_error _ -> ());
  fake_mutate d (fun () ->
      if not (List.exists ((=) fd) d.fake_sse_fds) then
        (try Unix.close fd with Unix.Unix_error _ -> ()))

let start_fake_daemon repo =
  let listener = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.setsockopt listener Unix.SO_REUSEADDR true;
  Unix.bind listener (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  Unix.listen listener 16;
  let port =
    match Unix.getsockname listener with
    | Unix.ADDR_INET (_, port) -> port
    | _ -> assert false
  in
  let d =
    { fake_listener = listener
    ; fake_port = port
    ; fake_base = "http://127.0.0.1:" ^ string_of_int port
    ; fake_repo = repo
    ; fake_mutex = Mutex.create ()
    ; fake_stopped = false
    ; fake_listener_open = true
    ; fake_accept_thread = None
    ; fake_health_requests = 0
    ; fake_invoke_requests = []
    ; fake_shutdown_posts = 0
    ; fake_unavailable = false
    ; fake_sse_opens = 0
    ; fake_sse_closes = 0
    ; fake_sse_fds = [] }
  in
  let rec accept_loop () =
    if not (fake_mutate d (fun () -> d.fake_stopped)) then begin
      match Unix.select [ listener ] [] [] 0.02 with
      | [], _, _ -> accept_loop ()
      | _ ->
          (match Unix.accept listener with
           | fd, _ ->
               ignore (Thread.create (fun () -> serve_fake_connection d fd) ());
               accept_loop ()
           | exception Unix.Unix_error _ -> ())
    end
  in
  let thread = Thread.create accept_loop () in
  d.fake_accept_thread <- Some thread;
  d

let stop_fake_daemon d =
  let close_listener, sockets =
    fake_mutate d (fun () ->
        if d.fake_stopped then false, []
        else begin
          d.fake_stopped <- true;
          let close_listener = d.fake_listener_open in
          d.fake_listener_open <- false;
          let sockets = d.fake_sse_fds in
          d.fake_sse_fds <- [];
          close_listener, sockets
        end)
  in
  if close_listener then begin
    Option.iter Thread.join d.fake_accept_thread;
    (try Unix.close d.fake_listener with Unix.Unix_error _ -> ())
  end;
  List.iter
    (fun fd ->
       (try Unix.shutdown fd Unix.SHUTDOWN_ALL with Unix.Unix_error _ -> ());
       (try Unix.close fd with Unix.Unix_error _ -> ()))
    sockets

let write_server_list entries =
  Out_channel.with_open_bin (Filename.concat daemon_test_root "server-list")
    (fun oc ->
       List.iter
         (fun (pid, port) -> Printf.fprintf oc "%d %d\n" pid port)
         entries)

let register_fake_daemons daemons =
  write_server_list
    (List.map (fun d -> (Unix.getpid (), d.fake_port)) daemons)

let runtime_base repo =
  let result =
    await
      (ipc
         [ Wire.String "db-worker-runtime"; Wire.String repo; Wire.Map [] ])
  in
  match Wire.map_get_string result "base-url" with
  | Some base -> base
  | None -> failwith "db-worker-runtime did not return a base-url"

let release_runtime repo =
  ignore
    (await
       (ipc [ Wire.String "releaseDbWorkerRuntime"; Wire.String repo ]))

let open_graph t repo =
  match await (invoke t "thread-api/create-or-open-db" [ Wire.String repo; Wire.Map [] ]) with
  | Wire.Bool true -> t.base_url
  | _ -> failwith "create-or-open-db did not complete"

let local_graph_gone_frame repo =
  let payload =
    Transit.to_string
      (Wire.Array
         [ Wire.Keyword "local-graph-gone"
         ; Wire.Map [ Wire.Keyword "repo", Wire.String repo ] ])
  in
  "{\"type\":\"local-graph-gone\",\"payload\":" ^ json_quote payload ^ "}"

let send_fake_sse d event_json =
  let sockets = fake_mutate d (fun () -> d.fake_sse_fds) in
  List.iter
    (fun fd ->
       try write_all fd ("data: " ^ event_json ^ "\n\n")
       with Unix.Unix_error _ -> fake_close_sse d fd)
    sockets

let with_lifecycle_test daemons test =
  register_fake_daemons daemons;
  Fun.protect
    ~finally:(fun () ->
      dispose ();
      List.iter stop_fake_daemon daemons;
      write_server_list [])
    test

let check_discovered_runtime_is_reused_and_released_without_shutdown () =
  let repo = "logseq_db_daemon_client_reuse" in
  let daemon = start_fake_daemon repo in
  with_lifecycle_test [ daemon ] (fun () ->
      let first = runtime_base repo in
      if first <> daemon.fake_base then failwith "runtime did not reuse the discovered daemon";
      let key = attachment_key repo in
      (match Hashtbl.find_opt attached key with
       | Some attachment when attachment.lifetime = None -> ()
       | _ -> failwith "a server-list daemon was treated as host-owned");
      let second = runtime_base repo in
      if second <> first then failwith "reopening the same graph changed its runtime";
      release_runtime repo;
      if Hashtbl.mem attached key then failwith "release kept the runtime attachment";
      Unix.sleepf 0.02;
      let _, _, shutdowns, _, _ = fake_counts daemon in
      if shutdowns <> 0 then
        failwith "releasing a reused external runtime sent an explicit shutdown")

let check_graph_switch_releases_previous_pin_without_shutdown () =
  let repo_a = "logseq_db_daemon_client_switch_a" in
  let repo_b = "logseq_db_daemon_client_switch_b" in
  let daemon_a = start_fake_daemon repo_a in
  let daemon_b = start_fake_daemon repo_b in
  with_lifecycle_test [ daemon_a; daemon_b ] (fun () ->
      let transport = create_transport () in
      let base_a = open_graph transport repo_a in
      if base_a <> daemon_a.fake_base then failwith "graph A attached to the wrong daemon";
      let base_b = open_graph transport repo_b in
      if base_b <> daemon_b.fake_base then failwith "graph B attached to the wrong daemon";
      wait_for "graph switch kept the previous attachment"
        (fun () -> not (Hashtbl.mem attached (attachment_key repo_a)));
      if not (Hashtbl.mem attached (attachment_key repo_b)) then
        failwith "graph switch lost the current attachment";
      wait_for "graph switch kept the previous native SSE pin"
        (fun () ->
           let _, _, _, _, closes_a = fake_counts daemon_a in
           closes_a = 1);
      let _, _, shutdowns_a, _, _ = fake_counts daemon_a in
      let _, _, shutdowns_b, _, _ = fake_counts daemon_b in
      if shutdowns_a <> 0 || shutdowns_b <> 0 then
        failwith "graph switch sent an explicit shutdown")

let check_unhealthy_attachment_rediscovers_compatible_worker () =
  let repo = "logseq_db_daemon_client_recovery" in
  let stale = start_fake_daemon repo in
  let replacement = start_fake_daemon repo in
  with_lifecycle_test [ stale; replacement ] (fun () ->
      let first = runtime_base repo in
      if first <> stale.fake_base then failwith "initial runtime did not use the first healthy daemon";
      stop_fake_daemon stale;
      let recovered = runtime_base repo in
      if recovered <> replacement.fake_base then
        failwith "an unreachable cached runtime was not replaced by the compatible daemon";
      match Hashtbl.find_opt attached (attachment_key repo) with
      | Some attachment when attachment.port = replacement.fake_port -> ()
      | _ -> failwith "recovery did not install the replacement attachment")

let check_attach_waits_for_unavailable_worker_to_become_ready () =
  let repo = "logseq_db_daemon_client_open_race" in
  let daemon = start_fake_daemon repo in
  fake_mutate daemon (fun () -> daemon.fake_unavailable <- true);
  with_lifecycle_test [ daemon ] (fun () ->
      let ready_timer =
        Thread.create
          (fun () ->
             let deadline = Unix.gettimeofday () +. 4. in
             let rec wait_for_probe () =
               let probes, _, _, _, _ = fake_counts daemon in
               if probes = 0 then begin
                 if Unix.gettimeofday () > deadline then
                   failwith "unavailable worker was not probed";
                 Unix.sleepf 0.002;
                 wait_for_probe ()
               end
             in
             wait_for_probe ();
             fake_mutate daemon (fun () -> daemon.fake_unavailable <- false))
          ()
      in
      let base = runtime_base repo in
      Thread.join ready_timer;
      if base <> daemon.fake_base then failwith "attach did not use the newly ready daemon";
      let health_requests, _, _, _, _ = fake_counts daemon in
      if health_requests < 2 then
        failwith "attach did not wait across the worker's unavailable response")

let check_local_graph_gone_detaches_cached_runtime () =
  let repo = "logseq_db_daemon_client_deleted" in
  let daemon = start_fake_daemon repo in
  with_lifecycle_test [ daemon ] (fun () ->
      let transport = create_transport () in
      let events = ref [] in
      transport.sink <- (fun kind payload -> events := (kind, payload) :: !events);
      ignore (open_graph transport repo);
      send_fake_sse daemon (local_graph_gone_frame repo);
      wait_for "local graph deletion kept the cached runtime"
        (fun () -> not (Hashtbl.mem attached (attachment_key repo)));
      wait_for "local graph deletion event did not reach the transport"
        (fun () -> List.exists (fun (kind, _) -> kind = "local-graph-gone") !events);
      let _, _, shutdowns, _, _ = fake_counts daemon in
      if shutdowns <> 0 then failwith "deletion sent an explicit shutdown from the host")

let check_dispose_releases_graph_pin_without_shutdown () =
  let repo = "logseq_db_daemon_client_dispose" in
  let daemon = start_fake_daemon repo in
  with_lifecycle_test [ daemon ] (fun () ->
      let transport = create_transport () in
      ignore (open_graph transport repo);
      dispose ();
      wait_for "disposing the renderer kept the native SSE pin"
        (fun () ->
           let _, _, _, _, closes = fake_counts daemon in
           closes = 1);
      if Hashtbl.length attached <> 0 then failwith "dispose kept runtime attachments";
      let _, _, shutdowns, _, _ = fake_counts daemon in
      if shutdowns <> 0 then failwith "dispose sent an explicit shutdown")

let check_asset_restore () =
  let root = Filename.temp_file "graph-assets" "" in
  Sys.remove root;
  let file = "中+😀.bin" and payload = "\000\128\255" in
  let paths = ["a/" ^ file; "b/" ^ file] in
  Fun.protect ~finally:(fun () ->
    List.iter (fun path -> Sys.remove (Filename.concat root path)) paths;
    List.iter (fun name -> Unix.rmdir (Filename.concat root name)) ["a"; "b"];
    Unix.rmdir root) (fun () ->
    assert (Graph_assets.backup root = []);
    List.iter (fun path -> Graph_assets.restore root path payload) paths;
    Graph_assets.validate_paths root paths;
    let case_insensitive = Sys.file_exists (Filename.concat root "A") in
    let rejected paths =
      try Graph_assets.validate_paths root paths; false
      with Unix.Unix_error (Unix.EEXIST, _, _) -> true in
    assert (rejected ["x/item"; "x/ITEM"] = case_insensitive);
    assert (rejected ["x"; "X/item"] = case_insensitive);
    assert (rejected ["x"; "x/item"]);
    (match Graph_assets.restore root (List.hd paths) "replacement" with
     | exception Sys_error _ -> ()
     | () -> failwith "restore overwrote a file");
    List.iter (fun path -> assert (Graph_assets.read root path = payload)) paths;
    assert (Graph_assets.backup root = List.map (fun path -> "assets/" ^ path, payload) paths);
    let empty = Filename.temp_file "graph-create-cleanup" "" in
    Sys.remove empty;
    Unix.mkdir empty 0o700;
    Unix.mkdir (Filename.concat empty "log") 0o700;
    Graph_assets.remove_unoccupied empty;
    assert (not (Sys.file_exists empty));
    let occupied = Filename.temp_file "graph-create-cleanup" "" in
    Sys.remove occupied;
    Unix.mkdir occupied 0o700;
    Out_channel.with_open_bin (Filename.concat occupied "db.sqlite")
      (fun output -> output_string output "foreign");
    Graph_assets.remove_unoccupied occupied;
    assert (Sys.file_exists (Filename.concat occupied "db.sqlite"));
    Sys.remove (Filename.concat occupied "db.sqlite");
    Unix.rmdir occupied)

let check_import_registration_gate () =
  let transport = create_transport () in
  let repo = "logseq_db_import-registration-check" in
  let options = Wire.Map [ Wire.kw "background?", Wire.Bool true ] in
  Hashtbl.replace transport.importing repo None;
  (match (invoke transport "thread-api/create-or-open-db" [ Wire.String repo; options ]).state with
   | Rejected _ -> ()
   | _ -> failwith "background create opened a target registered to another import");
  match (invoke transport "thread-api/unsafe-unlink-db" [ Wire.String repo; options ]).state with
  | Resolved Wire.Nil ->
      if Hashtbl.mem transport.importing repo then
        failwith "rollback without a worker base kept the import registration"
  | _ -> failwith "rollback without a worker base was not a no-op"

let () =
  check_discovered_runtime_is_reused_and_released_without_shutdown ();
  check_graph_switch_releases_previous_pin_without_shutdown ();
  check_unhealthy_attachment_rediscovers_compatible_worker ();
  check_attach_waits_for_unavailable_worker_to_become_ready ();
  check_local_graph_gone_detaches_cached_runtime ();
  check_dispose_releases_graph_pin_without_shutdown ();
  check_asset_restore ();
  check_import_registration_gate ();
  check_failure "Transfer-Encoding: chunked\r\n\r\na\r\n[";
  check_failure "Transfer-Encoding: chunked\r\n\r\n4\r\nnull\r\n";
  check_failure "Content-Length: 1\r\n\r\n[";
  with_daemon (fun listener port base ->
    let repo = "logseq_db_pool_test" in
    Hashtbl.add attached (attachment_key repo) { pid = Unix.getpid (); port; base; lifetime = None };
    let query () = post_request base "thread-api/q" [] in
    let held = List.init invoke_worker_count (fun _ ->
      let call = query () in
      let socket = accept listener in
      ignore (request socket);
      socket, call)
    in
    let logout = post_request ~timeout:1. base "thread-api/db-sync-logout" [] in
    let control = accept listener in
    let line = request control in
    if not (String.starts_with ~prefix:"POST /v1/invoke?method=thread-api%2Fdb-sync-logout " line) then
      failwith "expected logout while queries were in flight";
    send control "Content-Length: 4\r\n\r\ntrue";
    if await logout <> Wire.Bool true then failwith "logout failed";
    check_closed control;
    close_in (fst control);
    let queued = query () in
    let release () =
      ignore (await (ipc [Wire.String "releaseDbWorkerRuntime"; Wire.String repo]))
    in
    release ();
    let first, first_call = List.hd held in
    send first "Transfer-Encoding: chunked\r\n\r\n4\r\nnull\r\n0\r\n\r\n";
    if await first_call <> Wire.Nil then failwith "valid nil failed";
    ignore (request first);
    List.iter (fun (socket, call) ->
      send socket "Content-Length: 4\r\n\r\ntrue";
      if await call <> Wire.Bool true then failwith "release lost an accepted request";
      check_closed socket;
      close_in (fst socket)) ((first, queued) :: List.tl held);
    Hashtbl.add attached (attachment_key repo) { pid = Unix.getpid (); port; base; lifetime = None };
    let next = query () in
    let fresh = accept listener in
    ignore (request fresh);
    send fresh "Content-Length: 4\r\n\r\ntrue";
    if await next <> Wire.Bool true then failwith "reopening a released endpoint failed";
    release ();
    check_closed fresh;
    close_in (fst fresh))
