module U = Unicode_samples

open Daemon_client

let () =
  if not (Graphs_ops.invalid_name "logseq_db_notes") then
    failwith "native graph validation accepted a leading db storage prefix";
  if Graphs_ops.invalid_name "notes-logseq_db_suffix" then
    failwith "native graph validation rejected an embedded db storage prefix";
  if Platform.validate_graph_name "logseq_db_notes" <> Some Platform.Reserved_name then
    failwith "native graph validation did not report a leading db storage prefix as reserved";
  if Platform.validate_graph_name "notes-logseq_db_suffix" <> None then
    failwith "native graph validation rejected an embedded db storage prefix"

let () = if Array.mem "--exit-immediately" Sys.argv then exit 0

let test_pid = Platform_native.process_id (Unix.getpid ())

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

let expect_rejected message p =
  if (try ignore (await p); false with _ -> true) then ()
  else failwith message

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
   the actual Daemon_client code.

   Master Electron db-worker-manager cases with no exact daemon_client
   counterpart (the adapted cases name their master test in nearby comments):
   - ensure-stopped-stops-only-on-last-window: native windows are separate
     processes; cross-window use is represented inside the worker by native
     SSE pins and its parent-pipe watcher, not by an in-process window->repo
     refcount in daemon_client.
   - ensure-repo-stopped-detaches-all-windows-and-stops-runtime-once: a
     repo-wide stop spans independent native window processes and belongs to
     graph-lifecycle/worker ownership; daemon_client exposes only this
     process's exact-repo release.
   - managed-daemon-start-uses-cli-shared-server-path-with-electron-owner:
     native intentionally spawns the OCaml db-worker directly instead of
     entering Electron's cljs cli-server ensure-server path.
   - failed-repo-stop-retains-manager-record: native release closes a
     lifetime pipe and has no boolean stop acknowledgement, failure result,
     or manager record to retain.
   - deletion-invalidates-pending-window-start: native attach/spawn is
     serialized behind attach_mu rather than represented as a pending
     window-start epoch. Post-attach deletion is covered by
     check_local_graph_gone_detaches_cached_runtime, and generation fencing
     (including an in-flight generation change) is covered by the generation
     tests below.
   - concurrent-window-release-stops-last-worker-once: the last-user
     decision is cross-process worker state, not shared memory in one
     daemon_client process. The in-process serialized release primitive is
     covered by check_concurrent_owned_releases_close_lifetime_pipe_once.
   - failed-last-window-stop-retains-runtime-for-retry: closing the native
     lifetime pipe cannot return false, so there is no failed-stop retry
     state machine in this client.
   - concurrent-window-release-stops-real-worker-and-reopens: that master
     case is a real-worker Electron manager integration test; this file is
     scoped to daemon_client with a wire-compatible fake worker.
   - concurrent-starts-retain-options-while-switching-graphs: native has no
     per-window manager retaining independent start options; each process has
     one active graph transport and options are call-scoped. The underlying
     serialized attach race is covered by
     check_concurrent_runtime_requests_share_one_attachment.
   - invalidated-recovery-closes-only-its-uninstalled-observer and
     invalidated-initial-start-retires-its-observer: daemon_client has no
     recovery/start future, manager epoch, or observer installed before
     attachment; generation mismatches are rejected before reuse instead.
   - stop-all-preserves-failed-runtime-and-closes-successful-observers:
     dispose detaches every local attachment without per-daemon shutdown
     requests, so partial stop failure and failed-runtime retention do not
     exist in this design. *)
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
  Unix.putenv "LOGSEQ_EMBEDDING_MODEL" "";
  (* These tests never intentionally launch a real worker. Make an unexpected
     spawn fail immediately and independently of the developer machine. *)
  Unix.putenv "LOGSEQ_DB_WORKER_BIN"
    (Filename.concat daemon_test_base "missing-db-worker")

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

let fake_default_generation = "daemon-client-test-generation"

let write_fake_lifecycle_state ?(generation = fake_default_generation)
    ?(phase = "available") repo =
  let dir =
    Filename.concat daemon_test_lifecycle (encode_graph repo)
  in
  mkdir_p dir;
  Out_channel.with_open_bin (Filename.concat dir "state.json") (fun oc ->
      Printf.fprintf oc
        "{\"generation\":%s,\"phase\":%s,\"workers\":[]}\n"
        (json_quote generation) (json_quote phase))

type fake_daemon =
  { fake_listener : Unix.file_descr
  ; fake_port : int
  ; fake_base : string
  ; fake_repo : string
  ; fake_generation : string
  ; fake_health_chunked : bool
  ; fake_mutex : Mutex.t
  ; mutable fake_stopped : bool
  ; mutable fake_listener_open : bool
  ; mutable fake_accept_thread : Thread.t option
  ; mutable fake_health_requests : int
  ; mutable fake_invoke_requests : string list
  ; mutable fake_shutdown_posts : int
  ; mutable fake_unavailable : bool
  ; mutable fake_health_delay_s : float
  ; mutable fake_sse_opens : int
  ; mutable fake_sse_closes : int
  ; mutable fake_sse_paths : string list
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

let send_fixed_json fd status body =
  write_all fd
    (Printf.sprintf
       "HTTP/1.1 %d status\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s"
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
  ^ ",\"pid\":" ^ string_of_int test_pid
  ^ ",\"owner-source\":\"electron\""
  ^ ",\"ownership-protocol\":\"sqlite-v1\""
  ^ ",\"invoke-protocol\":\"bare-transit-v1\""
  ^ ",\"native-shutdown-guard\":true"
  ^ ",\"generation\":" ^ q d.fake_generation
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
          let unavailable, delay =
            fake_mutate d (fun () ->
                d.fake_health_requests <- d.fake_health_requests + 1;
                d.fake_unavailable, d.fake_health_delay_s)
          in
          if delay > 0.0 then Unix.sleepf delay;
          let status = if unavailable then 503 else 200 in
          let body = fake_health_json d in
          if d.fake_health_chunked then send_chunked_json fd status body
          else send_fixed_json fd status body;
          loop ()
        end
        else if method_ = "GET" && String.starts_with ~prefix:"/v1/events" path then begin
          write_all fd
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n\n";
          fake_mutate d (fun () ->
              d.fake_sse_opens <- d.fake_sse_opens + 1;
              d.fake_sse_paths <- path :: d.fake_sse_paths;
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

let start_fake_daemon ?(generation = fake_default_generation)
    ?(health_chunked = true) repo =
  write_fake_lifecycle_state ~generation repo;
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
    ; fake_generation = generation
    ; fake_health_chunked = health_chunked
    ; fake_mutex = Mutex.create ()
    ; fake_stopped = false
    ; fake_listener_open = true
    ; fake_accept_thread = None
    ; fake_health_requests = 0
    ; fake_invoke_requests = []
    ; fake_shutdown_posts = 0
    ; fake_unavailable = false
    ; fake_health_delay_s = 0.0
    ; fake_sse_opens = 0
    ; fake_sse_closes = 0
    ; fake_sse_paths = []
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
    (List.map (fun d -> (test_pid, d.fake_port)) daemons)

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

let send_fake_sse d line =
  let sockets = fake_mutate d (fun () -> d.fake_sse_fds) in
  List.iter
    (fun fd ->
       try write_all fd (line ^ "\n\n")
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

let install_owned_attachment daemon repo =
  let reader, writer = Unix.pipe ~cloexec:true () in
  Hashtbl.replace attached (attachment_key repo)
    { pid = test_pid
    ; port = daemon.fake_port
    ; base = daemon.fake_base
    ; lifetime = Some writer };
  reader

let pipe_closed reader =
  match Unix.select [ reader ] [] [] 0.2 with
  | [], _, _ -> false
  | _ ->
      (try Unix.read reader (Bytes.create 1) 0 1 = 0
       with Unix.Unix_error _ -> true)

let assert_no_shutdowns daemons =
  List.iter
    (fun daemon ->
       let _, _, shutdowns, _, _ = fake_counts daemon in
       if shutdowns <> 0 then
         failwith "native lifecycle release sent an explicit shutdown")
    daemons

(* Master: ensure-started-is-idempotent-for-same-window and
   duplicate-window-release-shares-the-last-stop. Native has one window per
   process, so the counterpart is the owned attachment/lifetime pipe: repeat
   attachment must not close it, and duplicate release must be a no-op. The
   macOS app may remain running after the graph window closes; closing this
   pipe is what allows the app-owned worker to exit without process exit. *)
let check_owned_runtime_attach_is_idempotent_and_duplicate_release_is_noop () =
  let repo = "logseq_db_daemon_client_owned_idempotent" in
  let daemon = start_fake_daemon ~health_chunked:false repo in
  with_lifecycle_test [ daemon ] (fun () ->
      let reader = install_owned_attachment daemon repo in
      Fun.protect ~finally:(fun () -> Unix.close reader) (fun () ->
          let first = runtime_base repo in
          let second = runtime_base repo in
          if first <> daemon.fake_base || second <> first then
            failwith "an owned runtime attachment was not idempotent";
          if pipe_closed reader then
            failwith "reusing an owned runtime closed its lifetime pipe";
          release_runtime repo;
          if not (pipe_closed reader) then
            failwith "releasing an owned runtime kept its lifetime pipe open";
          release_runtime repo;
          if Hashtbl.mem attached (attachment_key repo) then
            failwith "duplicate release resurrected the runtime attachment";
          assert_no_shutdowns [ daemon ]))

(* Master: ensure-started-reuses-prefix-equivalent-runtime. *)
let check_prefix_equivalent_runtime_is_reused () =
  let plain = "daemon_client_prefix_equivalent" in
  let prefixed = "logseq_db_" ^ plain in
  let daemon = start_fake_daemon plain in
  with_lifecycle_test [ daemon ] (fun () ->
      let first = runtime_base plain in
      let second = runtime_base prefixed in
      if first <> daemon.fake_base || second <> first then
        failwith "prefixed and plain graph names did not share a runtime";
      if attachment_key plain <> attachment_key prefixed then
        failwith "prefixed and plain graph names have different attachment keys";
      if Hashtbl.length attached <> 1 then
        failwith "prefix-equivalent graph names created duplicate attachments";
      assert_no_shutdowns [ daemon ])

(* Master: ensure-started-switches-window-repo-and-stops-previous-daemon.
   The native stop signal is closing the owning window's lifetime pipe; an
   explicit HTTP shutdown belongs to lifecycle management, not graph switch. *)
let check_owned_graph_switch_releases_lifetime_pipe () =
  let repo_a = "logseq_db_daemon_client_owned_switch_a" in
  let repo_b = "logseq_db_daemon_client_owned_switch_b" in
  let daemon_a = start_fake_daemon repo_a in
  let daemon_b = start_fake_daemon repo_b in
  with_lifecycle_test [ daemon_a; daemon_b ] (fun () ->
      let reader = install_owned_attachment daemon_a repo_a in
      Fun.protect ~finally:(fun () -> Unix.close reader) (fun () ->
          let transport = create_transport () in
          let base_a = open_graph transport repo_a in
          if base_a <> daemon_a.fake_base then failwith "graph A attached to the wrong daemon";
          let base_b = open_graph transport repo_b in
          if base_b <> daemon_b.fake_base then failwith "graph B attached to the wrong daemon";
          wait_for "graph switch kept the previous owned attachment"
            (fun () -> not (Hashtbl.mem attached (attachment_key repo_a)));
          if not (pipe_closed reader) then
            failwith "graph switch kept the previous owner's lifetime pipe open";
          wait_for "graph switch kept the previous native SSE pin"
            (fun () ->
               let _, _, _, _, closes_a = fake_counts daemon_a in
               closes_a = 1);
          assert_no_shutdowns [ daemon_a; daemon_b ]))

(* Master: release-runtime-detaches-only-requested-window-repo-association,
   ensure-stopped-stale-repo-does-not-clear-new-window-mapping, and
   ensure-stopped-stale-intermediate-repo-after-switch-back-keeps-current-repo.
   A native release names a graph, not a window; exact-key removal is the
   daemon_client counterpart of ignoring stale window cleanup. *)
let check_stale_releases_do_not_detach_current_graph () =
  let repo_a = "logseq_db_daemon_client_stale_release_a" in
  let repo_b = "logseq_db_daemon_client_stale_release_b" in
  let daemon_a = start_fake_daemon repo_a in
  let daemon_b = start_fake_daemon repo_b in
  with_lifecycle_test [ daemon_a; daemon_b ] (fun () ->
      let transport = create_transport () in
      ignore (open_graph transport repo_a);
      ignore (open_graph transport repo_b);
      wait_for "first graph switch kept graph A"
        (fun () -> not (Hashtbl.mem attached (attachment_key repo_a)));
      release_runtime repo_a;
      if not (Hashtbl.mem attached (attachment_key repo_b)) then
        failwith "a stale graph-A release detached current graph B";
      ignore (open_graph transport repo_a);
      wait_for "switchback kept graph B"
        (fun () -> not (Hashtbl.mem attached (attachment_key repo_b)));
      release_runtime repo_b;
      if not (Hashtbl.mem attached (attachment_key repo_a)) then
        failwith "a stale graph-B release detached current graph A";
      assert_no_shutdowns [ daemon_a; daemon_b ])

(* Master: stop-all-stops-every-active-graph and
   stop-all-skips-external-runtimes. Native dispose is the process-wide
   stop-all: owned workers receive EOF on their lifetime pipes while external
   workers are only unpinned. *)
let check_dispose_retires_owned_and_external_attachments () =
  let owned_repo = "logseq_db_daemon_client_dispose_owned" in
  let external_repo = "logseq_db_daemon_client_dispose_external" in
  let owned = start_fake_daemon owned_repo in
  let external_daemon = start_fake_daemon external_repo in
  with_lifecycle_test [ owned; external_daemon ] (fun () ->
      let reader = install_owned_attachment owned owned_repo in
      Fun.protect ~finally:(fun () -> Unix.close reader) (fun () ->
          let external_base = runtime_base external_repo in
          if external_base <> external_daemon.fake_base then
            failwith "external runtime attached to the wrong daemon";
          dispose ();
          if Hashtbl.length attached <> 0 then failwith "dispose kept runtime attachments";
          if not (pipe_closed reader) then
            failwith "dispose kept an owned lifetime pipe open";
          assert_no_shutdowns [ owned; external_daemon ]))

(* Master: cached-runtime-rejects-a-removed-generation. The health endpoint
   carries the worker's admission generation; reusing it after the lifecycle
   file advances would attach the new graph generation to its old worker. *)
let check_stale_generation_rediscovers_current_worker () =
  let repo = "logseq_db_daemon_client_generation_recovery" in
  let old_generation = "daemon-client-old-generation" in
  let new_generation = "daemon-client-new-generation" in
  let stale = start_fake_daemon ~generation:old_generation repo in
  let replacement = start_fake_daemon ~generation:new_generation repo in
  write_fake_lifecycle_state ~generation:old_generation repo;
  with_lifecycle_test [ stale; replacement ] (fun () ->
      let first = runtime_base repo in
      if first <> stale.fake_base then failwith "initial runtime did not use the current-generation daemon";
      write_fake_lifecycle_state ~generation:new_generation repo;
      let recovered = runtime_base repo in
      if recovered <> replacement.fake_base then
        failwith "a stale-generation runtime was reused instead of the current worker";
      match Hashtbl.find_opt attached (attachment_key repo) with
      | Some attachment when attachment.port = replacement.fake_port ->
          assert_no_shutdowns [ stale; replacement ]
      | _ -> failwith "generation recovery did not install the replacement attachment")

(* Master: cached-runtime-rejects-requested-old-generation. *)
let check_requested_old_generation_is_rejected () =
  let repo = "logseq_db_daemon_client_requested_generation" in
  let generation = "daemon-client-requested-generation" in
  let daemon = start_fake_daemon ~generation repo in
  with_lifecycle_test [ daemon ] (fun () ->
      let old_request =
        ipc
          [ Wire.String "db-worker-runtime"; Wire.String repo
          ; Wire.Map [ Wire.kw "generation", Wire.String "daemon-client-old-request" ] ]
      in
      expect_rejected "an old requested generation attached successfully" old_request;
      if Hashtbl.mem attached (attachment_key repo) then
        failwith "an old requested generation left a runtime attachment";
      let good_request =
        ipc
          [ Wire.String "db-worker-runtime"; Wire.String repo
          ; Wire.Map [ Wire.kw "generation", Wire.String generation ] ]
      in
      ignore (await good_request);
      if not (Hashtbl.mem attached (attachment_key repo)) then
        failwith "the current requested generation did not attach")

(* Generation-fenced native counterpart of master's
   deletion-invalidates-pending-window-start: once a lifecycle generation
   changes underneath an in-flight attach, that request must not install even
   a healthy worker for the replacement generation. Native has no window-start
   epoch, so this fencing applies to requests carrying an explicit generation. *)
let check_generation_change_invalidates_inflight_requested_attach () =
  let repo = "logseq_db_daemon_client_inflight_generation" in
  let old_generation = "daemon-client-inflight-old-generation" in
  let new_generation = "daemon-client-inflight-new-generation" in
  let stale = start_fake_daemon ~generation:old_generation repo in
  let replacement = start_fake_daemon ~generation:new_generation repo in
  write_fake_lifecycle_state ~generation:old_generation repo;
  fake_mutate stale (fun () -> stale.fake_unavailable <- true);
  with_lifecycle_test [ stale; replacement ] (fun () ->
      let request =
        ipc
          [ Wire.String "db-worker-runtime"; Wire.String repo
          ; Wire.Map [ Wire.kw "generation", Wire.String old_generation ] ]
      in
      wait_for "generation-fenced attach did not probe the draining worker"
        (fun () ->
           let probes, _, _, _, _ = fake_counts stale in
           probes > 0);
      write_fake_lifecycle_state ~generation:new_generation repo;
      expect_rejected
        "a generation-invalidated in-flight attach installed a runtime" request;
      if Hashtbl.mem attached (attachment_key repo) then
        failwith "a generation-invalidated in-flight attach left an attachment";
      assert_no_shutdowns [ stale; replacement ])

(* Master: recovery-and-stop-all-retire-owned-and-external-observers (the
   recovery half; the stop-all half is covered by the dispose tests).
   daemon_client's observer is the native SSE pin: after the worker is lost,
   recovery must replace that pin rather than reuse the dead subscription. *)
let check_recovery_replaces_sse_pin () =
  let repo = "logseq_db_daemon_client_sse_recovery" in
  let stale = start_fake_daemon repo in
  let replacement = start_fake_daemon repo in
  with_lifecycle_test [ stale; replacement ] (fun () ->
      let transport = create_transport () in
      let first = open_graph transport repo in
      if first <> stale.fake_base then failwith "initial graph open used the wrong daemon";
      if not (fake_mutate stale (fun () ->
          List.exists ((=) "/v1/events?client=native") stale.fake_sse_paths)) then
        failwith "active graph recovery did not establish a native ownership pin";
      let old_state = Option.get transport.sse in
      stop_fake_daemon stale;
      wait_for "client did not retire the lost SSE subscription"
        (fun () -> Atomic.get old_state.stopped);
      let recovered = open_graph transport repo in
      if recovered <> replacement.fake_base then
        failwith "SSE recovery did not use the replacement daemon";
      (match transport.sse with
       | Some state when state != old_state && not (Atomic.get state.stopped) -> ()
       | _ -> failwith "SSE recovery kept or stopped the old subscription");
      wait_for "replacement daemon did not receive a native SSE pin"
        (fun () ->
           let _, _, _, opens, _ = fake_counts replacement in
           opens = 1))

(* Master: failed-recovery-retires-the-old-observer. In native the observer
   is also a cross-window ownership pin. If a generation-stale worker cannot
   be replaced, failed recovery must still close that pin; otherwise this
   client itself can keep the stale worker alive and block the next owner. *)
let check_failed_generation_recovery_retires_sse_pin () =
  let repo = "logseq_db_daemon_client_failed_sse_recovery" in
  let old_generation = "daemon-client-failed-recovery-old-generation" in
  let new_generation = "daemon-client-failed-recovery-new-generation" in
  let stale = start_fake_daemon ~generation:old_generation repo in
  with_lifecycle_test [ stale ] (fun () ->
      let transport = create_transport () in
      let first = open_graph transport repo in
      if first <> stale.fake_base then failwith "initial graph open used the wrong daemon";
      let old_state = Option.get transport.sse in
      write_fake_lifecycle_state ~generation:new_generation repo;
      let retry =
        invoke transport "thread-api/create-or-open-db"
          [ Wire.String repo; Wire.Map [] ]
      in
      expect_rejected "generation-stale recovery unexpectedly succeeded" retry;
      if not (Atomic.get old_state.stopped) then
        failwith "failed recovery kept the stale observer state active";
      wait_for "failed recovery kept the stale native SSE pin"
        (fun () ->
           let _, _, _, _, closes = fake_counts stale in
           closes = 1);
      if Hashtbl.mem attached (attachment_key repo) then
        failwith "failed generation recovery kept a runtime attachment";
      assert_no_shutdowns [ stale ])

(* Concurrent releases exercise the native primitive underneath master's
   concurrent-window-release cases. Cross-window last-user ownership remains
   worker-side, but duplicate in-process release must still be serialized so
   exactly one detach closes the owned lifetime pipe. *)
let check_concurrent_owned_releases_close_lifetime_pipe_once () =
  let repo = "logseq_db_daemon_client_concurrent_release" in
  let daemon = start_fake_daemon repo in
  with_lifecycle_test [ daemon ] (fun () ->
      let reader = install_owned_attachment daemon repo in
      Fun.protect ~finally:(fun () -> Unix.close reader) (fun () ->
          let calls =
            List.init 6 (fun _ ->
                ipc [ Wire.String "releaseDbWorkerRuntime"; Wire.String repo ])
          in
          List.iter (fun call -> ignore (await call)) calls;
          if Hashtbl.mem attached (attachment_key repo) then
            failwith "concurrent releases left the runtime attached";
          if not (pipe_closed reader) then
            failwith "concurrent releases kept the owned lifetime pipe open";
          assert_no_shutdowns [ daemon ]))

(* Concurrent ipc callers exercise the same attach mutex used by prewarm and
   graph opens. This is the native primitive underneath the master concurrency
   cases; it intentionally has no window-manager option matrix. *)
let check_concurrent_runtime_requests_share_one_attachment () =
  let repo = "logseq_db_daemon_client_concurrent_attach" in
  let daemon = start_fake_daemon repo in
  with_lifecycle_test [ daemon ] (fun () ->
      let calls =
        List.init 6 (fun _ ->
            ipc [ Wire.String "db-worker-runtime"; Wire.String repo; Wire.Map [] ])
      in
      let bases =
        List.map
          (fun call ->
             match Wire.map_get_string (await call) "base-url" with
             | Some base -> base
             | None -> failwith "db-worker-runtime did not return a base-url")
          calls
      in
      if not (List.for_all ((=) daemon.fake_base) bases) then
        failwith "concurrent runtime requests returned different daemons";
      if Hashtbl.length attached <> 1 then
        failwith "concurrent runtime requests created duplicate attachments";
      assert_no_shutdowns [ daemon ])

let check_discovery_skips_exited_workers () =
  let child = Unix.create_process Sys.executable_name
      [| Sys.executable_name; "--exit-immediately" |] Unix.stdin Unix.stdout Unix.stderr in
  let exited_pid = Platform_native.process_id child in
  if snd (Unix.waitpid [] child) <> Unix.WEXITED 0 then failwith "test child failed";
  let repo = "logseq_db_daemon_client_stale_port" in
  let unrelated = start_fake_daemon "logseq_db_unrelated" in
  let live = start_fake_daemon repo in
  with_lifecycle_test [ unrelated; live ] (fun () ->
      write_server_list [ exited_pid, unrelated.fake_port; test_pid, live.fake_port ];
      if runtime_base repo <> live.fake_base then failwith "did not reuse the live worker";
      let probes, _, _, _, _ = fake_counts unrelated in
      if probes <> 0 then failwith "contacted a reused port belonging to an exited worker")

(* Master: ensure-started-reuses-daemon-across-windows,
   ensure-window-stopped-does-not-stop-external-runtime, and
   ensure-repo-stopped-skips-stop-for-external-runtime. server-list discovery
   is exactly how a later native window process reuses a worker owned or
   started elsewhere; lifetime=None marks that runtime as external here. *)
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

(* Master: ensure-started-switches-window-repo-and-stops-previous-daemon,
   external-runtime form. The owned lifetime-pipe form is covered above. *)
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

(* Master: ensure-started-restarts-unhealthy-cached-runtime. *)
let check_unhealthy_attachment_rediscovers_compatible_worker () =
  let repo = "logseq_db_daemon_client_recovery" in
  let stale = start_fake_daemon repo in
  let replacement = start_fake_daemon repo in
  with_lifecycle_test [ stale; replacement ] (fun () ->
      let reader = install_owned_attachment stale repo in
      Fun.protect ~finally:(fun () -> Unix.close reader) (fun () ->
          let first = runtime_base repo in
          if first <> stale.fake_base then failwith "initial runtime did not use the first healthy daemon";
          stop_fake_daemon stale;
          let recovered = runtime_base repo in
          if recovered <> replacement.fake_base then
            failwith "an unreachable cached runtime was not replaced by the compatible daemon";
          if not (pipe_closed reader) then
            failwith "recovery kept the unhealthy owned lifetime pipe open";
          match Hashtbl.find_opt attached (attachment_key repo) with
          | Some attachment when attachment.port = replacement.fake_port -> ()
          | _ -> failwith "recovery did not install the replacement attachment"))

(* Master: opening-during-last-window-stop-waits-for-a-new-runtime. A
   draining native worker answers 503 while it closes; attach must wait for
   either readiness or disappearance rather than reusing it optimistically. *)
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

(* A busy live worker can miss the short health socket timeout while still
   owning the graph. Treating that as absence spawns a second worker which
   then exits on the lifecycle repo lock. Discovery must keep probing the
   live server-list process until it answers or disappears. *)
let check_attach_retries_unresponsive_live_worker () =
  let repo = "logseq_db_daemon_client_unresponsive_probe" in
  let unrelated = start_fake_daemon "logseq_db_daemon_client_unresponsive_other" in
  let daemon = start_fake_daemon repo in
  fake_mutate unrelated (fun () -> unrelated.fake_health_delay_s <- 3.0);
  fake_mutate daemon (fun () -> daemon.fake_health_delay_s <- 0.8);
  with_lifecycle_test [ unrelated; daemon ] (fun () ->
      let ready_timer =
        Thread.create
          (fun () ->
             wait_for "unresponsive worker was not probed"
               (fun () ->
                  let probes, _, _, _, _ = fake_counts daemon in
                  probes > 0);
             fake_mutate daemon (fun () -> daemon.fake_health_delay_s <- 0.0))
          ()
      in
      let base = runtime_base repo in
      Thread.join ready_timer;
      if base <> daemon.fake_base then failwith "attach did not reuse the live worker after it answered";
      let probes, _, _, _, _ = fake_counts daemon in
      if probes < 2 then
        failwith "attach did not retry an unresponsive live worker";
      release_runtime repo;
      let reader = install_owned_attachment daemon repo in
      Fun.protect ~finally:(fun () -> Unix.close reader) (fun () ->
          let probes_before, _, _, _, _ = fake_counts daemon in
          fake_mutate daemon (fun () -> daemon.fake_health_delay_s <- 0.8);
          let owned_ready_timer =
            Thread.create
              (fun () ->
                 wait_for "owned unresponsive worker was not reprobed"
                   (fun () ->
                      let probes, _, _, _, _ = fake_counts daemon in
                      probes > probes_before);
                 fake_mutate daemon (fun () -> daemon.fake_health_delay_s <- 0.0))
              ()
          in
          let owned_base = runtime_base repo in
          Thread.join owned_ready_timer;
          if owned_base <> daemon.fake_base then
            failwith "owned attach did not reuse the live worker after it answered";
          if pipe_closed reader then
            failwith "an unresponsive probe closed the owned worker lifetime pipe"))

(* Post-attach deletion counterpart relevant to master's generation and
   invalidation cases: a worker-published local-graph-gone event invalidates
   this process's cached attachment immediately. *)
let check_local_graph_gone_detaches_cached_runtime padding =
  let repo = "logseq_db_daemon_client_deleted" in
  let daemon = start_fake_daemon repo in
  with_lifecycle_test [ daemon ] (fun () ->
      let transport = create_transport () in
      let events = ref [] in
      transport.sink <- (fun kind payload -> events := (kind, payload) :: !events);
      ignore (open_graph transport repo);
      send_fake_sse daemon
        (padding ^ "data: " ^ padding ^ local_graph_gone_frame repo ^ padding);
      wait_for "local graph deletion kept the cached runtime"
        (fun () -> not (Hashtbl.mem attached (attachment_key repo)));
      wait_for "local graph deletion event did not reach the transport"
        (fun () -> List.exists (fun (kind, _) -> kind = "local-graph-gone") !events);
      let _, _, shutdowns, _, _ = fake_counts daemon in
      if List.length (List.filter (fun (kind, _) -> kind = "local-graph-gone") !events) <> 1
      then failwith "duplicate graph deletion event";
      if shutdowns <> 0 then failwith "deletion sent an explicit shutdown from the host")

(* Master: ensure-window-stopped-releases-active-runtime-by-window. Native
   process/window disposal drops every local attachment but must never send a
   management shutdown to a reused external worker. *)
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

let check_asset_restore file =
  let root = Filename.temp_file "graph-assets" "" in
  Sys.remove root;
  let payload = "\000\128\255" in
  let paths = ["a/" ^ file; "b/" ^ file] in
  let interrupted = "interrupted.bin" in
  let interrupted_target = Filename.concat root interrupted in
  let copying_marker = Filename.concat root ("." ^ interrupted ^ ".repair-copying") in
  let complete_marker = Filename.concat root ("." ^ interrupted ^ ".repair-complete") in
  Fun.protect ~finally:(fun () ->
    List.iter (fun path -> Sys.remove (Filename.concat root path)) paths;
    List.iter (fun path -> if Sys.file_exists path then Sys.remove path)
      [interrupted_target; copying_marker; complete_marker];
    List.iter (fun name -> Unix.rmdir (Filename.concat root name)) ["a"; "b"];
    Unix.rmdir root) (fun () ->
    assert (Graph_assets.backup root = []);
    assert (Graph_assets.repair root file payload);
    assert (Graph_assets.repair root file payload);
    assert (not (Graph_assets.repair root file "replacement"));
    assert (Graph_assets.backup root = ["assets/" ^ file, payload]);
    Sys.remove (Filename.concat root file);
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
    Out_channel.with_open_bin interrupted_target (fun output -> output_string output "\000");
    Out_channel.with_open_bin copying_marker (fun output -> output_string output "copying");
    assert (Graph_assets.repair root interrupted payload);
    assert (Graph_assets.read root interrupted = payload);
    assert (not (Sys.file_exists copying_marker));
    assert (not (Sys.file_exists complete_marker));
    Out_channel.with_open_bin interrupted_target (fun output -> output_string output "local edit");
    Out_channel.with_open_bin copying_marker (fun output -> output_string output "copying");
    Out_channel.with_open_bin complete_marker (fun output -> output_string output "complete");
    assert (not (Graph_assets.repair root interrupted payload));
    assert (Graph_assets.read root interrupted = "local edit");
    Out_channel.with_open_bin copying_marker (fun output -> output_string output "copying");
    assert (not (Graph_assets.repair root interrupted payload));
    assert (Graph_assets.read root interrupted = "local edit");
    Sys.remove interrupted_target;
    List.iter (fun path -> if Sys.file_exists path then Sys.remove path) [copying_marker; complete_marker];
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

let check_worker_client_close_drain_read_and_write_failures () =
  let client invoke_fn =
    let dead, _, _ = Js.Promise.pending () in
    { Worker_client.invoke_fn; on_message = (fun _ _ -> ()); dead }
  in
  let run_rejected name error =
    let call, _, reject = Js.Promise.pending () in
    let t = client (fun _ _ -> call) in
    ignore (Worker_client.invoke t name []);
    let idle = Worker_client.await_idle () in
    if idle.Js.Promise.state <> Js.Promise.Pending then failwith ("close drain settled before " ^ name ^ " settled");
    reject error;
    idle
  in
  List.iter (fun name ->
      match (run_rejected name (Failure "read failed")).Js.Promise.state with
      | Resolved () -> ()
      | _ -> failwith ("close blocked on a failed read " ^ name))
    [ "thread-api/get-page-blocks-tree"; "thread-api/db-sync-list-remote-graphs"
    ; "thread-api/parse-content-ast" ];
  List.iter (fun name ->
      let error = Failure "write failed" in
      match (run_rejected name error).Js.Promise.state with
      | Rejected cause when cause == error -> ()
      | _ -> failwith ("close lost the original write failure " ^ name))
    [ "thread-api/set-page-favorite"; "thread-api/convert-page-to-tag"
    ; "thread-api/transact"; "thread-api/unknown" ]

let () =
  check_worker_client_close_drain_read_and_write_failures ();
  check_owned_runtime_attach_is_idempotent_and_duplicate_release_is_noop ();
  check_prefix_equivalent_runtime_is_reused ();
  check_owned_graph_switch_releases_lifetime_pipe ();
  check_stale_releases_do_not_detach_current_graph ();
  check_dispose_retires_owned_and_external_attachments ();
  check_stale_generation_rediscovers_current_worker ();
  check_requested_old_generation_is_rejected ();
  check_generation_change_invalidates_inflight_requested_attach ();
  check_recovery_replaces_sse_pin ();
  check_failed_generation_recovery_retires_sse_pin ();
  check_concurrent_owned_releases_close_lifetime_pipe_once ();
  check_concurrent_runtime_requests_share_one_attachment ();
  check_discovery_skips_exited_workers ();
  check_discovered_runtime_is_reused_and_released_without_shutdown ();
  check_graph_switch_releases_previous_pin_without_shutdown ();
  check_unhealthy_attachment_rediscovers_compatible_worker ();
  check_attach_waits_for_unavailable_worker_to_become_ready ();
  check_attach_retries_unresponsive_live_worker ();
  check_local_graph_gone_detaches_cached_runtime "";
  check_local_graph_gone_detaches_cached_runtime "\012 \t";
  check_dispose_releases_graph_pin_without_shutdown ();
  List.iter check_asset_restore [(U.han ^ "+😀.bin"); (U.rare_nfd_emoji ^ ".bin"); (U.rtl_spaced ^ " " ^ U.devanagari ^ " " ^ U.un_flag ^ ".bin")];
  check_import_registration_gate ();
  check_failure "Transfer-Encoding: chunked\r\n\r\na\r\n[";
  check_failure "Transfer-Encoding: chunked\r\n\r\n4\r\nnull\r\n";
  check_failure "Content-Length: 1\r\n\r\n[";
  with_daemon (fun listener port base ->
    let repo = "logseq_db_pool_test" in
    Hashtbl.add attached (attachment_key repo) { pid = test_pid; port; base; lifetime = None };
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
    Hashtbl.add attached (attachment_key repo) { pid = test_pid; port; base; lifetime = None };
    let next = query () in
    let fresh = accept listener in
    ignore (request fresh);
    send fresh "Content-Length: 4\r\n\r\ntrue";
    if await next <> Wire.Bool true then failwith "reopening a released endpoint failed";
    release ();
    check_closed fresh;
    close_in (fst fresh))

let check_native_log_tail () =
  let write_file path payload =
    Out_channel.with_open_bin path (fun output -> output_string output payload)
  in
  let read_ok label path =
    match Native_log_tail.read path with
    | Ok contents -> contents
    | Error () -> failwith (label ^ " was not readable")
  in
  let expect_error label path =
    match Native_log_tail.read path with
    | Error () -> ()
    | Ok _ -> failwith (label ^ " unexpectedly read successfully")
  in
  let with_temp_file payload test =
    let path = Filename.temp_file "native-log-tail" ".log" in
    Fun.protect ~finally:(fun () -> Sys.remove path) (fun () ->
      write_file path payload;
      test path)
  in
  expect_error "missing log tail" (Filename.concat daemon_test_base "missing-native-log-tail");
  expect_error "directory log tail" daemon_test_root;
  if not Sys.win32 then begin
    let pipe = Filename.concat daemon_test_base "native-log-tail.fifo" in
    Unix.mkfifo pipe 0o600;
    Fun.protect ~finally:(fun () -> Sys.remove pipe) (fun () ->
      expect_error "FIFO log tail" pipe)
  end;
  with_temp_file "" (fun path ->
    if read_ok "empty log tail" path <> "" then
      failwith "empty log tail was not empty");
  let small = "first\nsecond 中😀\n" in
  with_temp_file small (fun path ->
    if read_ok "small log tail" path <> small then
      failwith "small log tail changed its bytes");
  let tail = "tail-one\ntail-two\n" in
  let oversized = String.make (32 * 1024) 'x' ^ "\n" ^ tail in
  with_temp_file oversized (fun path ->
    if read_ok "oversized log tail" path <> tail then
      failwith "oversized log tail kept its partial first line");
  let huge_line =
    String.init ((32 * 1024) + 137) (fun index ->
      Char.chr (Char.code 'a' + (index mod 26)))
  in
  with_temp_file huge_line (fun path ->
    let expected =
      String.sub huge_line (String.length huge_line - (32 * 1024)) (32 * 1024)
    in
    if read_ok "single-line log tail" path <> expected then
      failwith "single-line log tail did not keep the bounded line tail");
  with_temp_file (huge_line ^ "\n") (fun path ->
    let expected = String.sub huge_line (String.length huge_line - 32767) 32767 ^ "\n" in
    if read_ok "terminated single-line log tail" path <> expected then
      failwith "a final newline hid the only log entry");
  let bounded_suffix =
    String.init (32 * 1024) (fun index ->
      if index mod 61 = 60 then '\n'
      else Char.chr (Char.code 'a' + (index mod 26)))
  in
  with_temp_file ("header\n" ^ bounded_suffix) (fun path ->
    if read_ok "line-aligned log tail" path <> bounded_suffix then
      failwith "line-aligned log tail dropped a complete first line");
  let malformed = "ok" ^ "\xFF" ^ "\xE4\xB8\xAD" in
  let repaired = "ok" ^ "\xEF\xBF\xBD" ^ "\xE4\xB8\xAD" in
  with_temp_file malformed (fun path ->
    if read_ok "malformed UTF-8 log tail" path <> repaired then
      failwith "malformed UTF-8 log tail was not replaced with U+FFFD")

let () = check_native_log_tail ()

let () =
  let repo = "logseq_db_Work/中" in
  let dir = Filename.concat (Filename.concat daemon_test_graphs (encode_graph repo)) "log" in
  mkdir_p dir;
  let write name message =
    Out_channel.with_open_bin (Filename.concat dir name) (fun out -> output_string out message)
  in
  write "db-worker-node-20261230.log" "previous";
  write "db-worker-node-20261231.log" "current";
  write "db-worker-node-20270101.log.bak" "unrelated";
  if read_worker_log repo <> Ok "current" then failwith "expected the latest daily graph log";
  if read_worker_log "logseq_db_Other" <> Error () then failwith "unexpected log for another graph"
