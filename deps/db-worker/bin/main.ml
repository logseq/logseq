(* db-worker-node native daemon entrypoint.

   Runs the OCaml worker directly instead of the node
   db-worker-node.js bundle. The cljs daemon is
   single-threaded; here request handlers run on connection threads,
   so worker invocations use a condition gate until the returned E.t
   settles. Completion may run on another thread; no OS mutex stays
   owned across that asynchronous boundary. *)

module E = Db_worker_effect

external malloc_trim : unit -> bool = "caml_logseq_malloc_trim"

let invoke_mu = Mutex.create ()
let invoke_available = Condition.create ()
let invoke_busy = ref false
let invoke_waiting_for_sync = ref false
let graph_access_mu = Mutex.create ()
let graph_access_owner = Atomic.make None

(* Native RTC continuations run on socket and HTTP threads. Keep their
   synchronous graph mutations exclusive with the synchronous part of
   worker invokes. Release this lock before waiting for an effect. *)
let with_graph_access f =
  let owner = Some (Thread.id (Thread.self ())) in
  if Atomic.get graph_access_owner = owner then f ()
  else
    Mutex.protect graph_access_mu (fun () ->
        Atomic.set graph_access_owner owner;
        Fun.protect ~finally:(fun () -> Atomic.set graph_access_owner None) f)

let last_activity = ref (Time.monotonic_now ())
let released_major_words = ref (Gc.quick_stat ()).major_words

let finish_invocation () =
  Mutex.lock invoke_mu;
  last_activity := Time.monotonic_now ();
  invoke_busy := false;
  invoke_waiting_for_sync := false;
  Condition.broadcast invoke_available;
  Mutex.unlock invoke_mu

(* OCaml 5 keeps swept pools mapped until compaction, while glibc keeps
   free memory in per-thread arenas after native allocation bursts. Return
   both kinds of burst capacity after five idle seconds and at least 32 MiB
   of major allocations since the last release. Check inactivity under the
   invoke mutex, then release it before compacting so signal handlers can
   still close the graph. *)
let release_idle_heap () =
  let candidate =
    if Mutex.try_lock invoke_mu then
      Fun.protect ~finally:(fun () -> Mutex.unlock invoke_mu) (fun () ->
          let stats = Gc.quick_stat () in
          if not !invoke_busy && Time.diff_monotonic_ms !last_activity (Time.monotonic_now ()) >= 5000.
             && stats.major_words -. !released_major_words >= 4_194_304.
          then Some stats else None)
    else None
  in
  match candidate with
  | None -> ()
  | Some stats ->
      let started = Time.monotonic_now () in
      Gc.compact ();
      let malloc_trimmed = malloc_trim () in
      let after = Gc.quick_stat () in
      released_major_words := stats.major_words;
      Worker_log.debug "native/idle-heap-release"
        [ "heap-words-before", string_of_int stats.heap_words
        ; "heap-words-after", string_of_int after.heap_words
        ; "malloc-trimmed", string_of_bool malloc_trimmed
        ; "duration-ms", string_of_float
            (Time.diff_monotonic_ms started (Time.monotonic_now ())) ]

let serialize ?(local_read = false) ?(sync_wait = fun _ -> false)
    (f : 'a -> 'b E.t) : 'a -> 'b E.t =
  fun arg ->
    Mutex.lock invoke_mu;
    while !invoke_busy && not (local_read && !invoke_waiting_for_sync) do
      Condition.wait invoke_available invoke_mu
    done;
    let exclusive = not !invoke_busy in
    if exclusive then invoke_busy := true;
    Mutex.unlock invoke_mu;
    if not exclusive then with_graph_access (fun () -> f arg)
    else
      match with_graph_access (fun () ->
          let yields_to_reads = sync_wait arg in
          f arg, yields_to_reads) with
      | task, yields_to_reads ->
          if yields_to_reads && E.is_pending task then begin
            Mutex.protect invoke_mu (fun () ->
                invoke_waiting_for_sync := true;
                Condition.broadcast invoke_available)
          end;
          E.finally task (fun () -> finish_invocation (); E.pure ())
      | exception exn -> finish_invocation (); raise exn

(* These navigation endpoints read the committed graph. Let them acquire
   graph access while sync waits for the network, without admitting edits
   or lifecycle calls into an unfinished operation. *)
let local_page_read = function
  | "thread-api/get-page-route-info" | "thread-api/get-block-page-info"
  | "thread-api/get-page-blocks-tree" | "thread-api/get-blocks"
  | "thread-api/get-case-page" | "thread-api/get-block-parents"
  | "thread-api/get-block-property-areas" | "thread-api/get-display-properties"
  | "thread-api/get-bidirectional-properties" | "thread-api/get-render-snapshots"
  | "thread-api/get-recent-pages" | "thread-api/get-favorite-pages"
  | "thread-api/get-all-properties" | "thread-api/get-class-properties"
  | "thread-api/get-latest-journals" | "thread-api/get-view-data"
  | "thread-api/get-date-scheduled-or-deadlines"
  | "thread-api/get-file-content" | "thread-api/pull" | "thread-api/pull-many" -> true
  | _ -> false

let sync_can_yield (meth, args) =
  match meth with
  | "thread-api/ensure-id&access-token" | "thread-api/db-sync-list-remote-graphs" -> true
  | "thread-api/db-sync-start" -> (
      match Transit_codec.of_string args with
      | Wire.Array (Wire.String repo :: _) | Wire.List (Wire.String repo :: _) ->
          Endpoint_lifecycle.graph_ready repo
      | _ -> false)
  | _ -> false

let with_download_lock run =
  (* The worker can outlive its window. Hold the lock here until replay and
     cleanup finish, and let the OS release it if the worker exits. Keep the
     lock file so concurrent workers always lock the same inode. *)
  let path = Filename.concat (Root_dir.worker_db_dir ()) ".graph-download.lock" in
  let fd = Unix.openfile path [Unix.O_CREAT; Unix.O_RDWR; Unix.O_CLOEXEC] 0o600 in
  let task =
    try
      (try Unix.lockf fd Unix.F_TLOCK 1 with
       | Unix.Unix_error ((Unix.EACCES | Unix.EAGAIN), _, _) ->
           raise (Dispatcher.Exn_info
             ("A graph download is already in progress",
              [ Wire.Keyword "code", Wire.Keyword "graph-download-in-progress"
              ; Wire.Keyword "status", Wire.Int 409 ])));
      run ()
    with error -> E.error error
  in
  E.finally task (fun () -> Unix.close fd; E.pure ())

(* One-shot canonical lifecycle creation for native hosts. The host must
   not write lifecycle state itself; this mode uses the same implementation
   the daemon uses for admission, then exits before opening a graph or port. *)
let run_create_graph_mode root_dir graphs_dir repo =
  let storage = Graph_lifecycle.resolve_storage ~root:root_dir ~graphs_dir in
  let settled = ref None in
  E.on_any
    (Graph_lifecycle.create_graph ~storage ~repo)
    (fun () -> settled := Some (Ok ()))
    (fun error -> settled := Some (Error error));
  match !settled with
  | Some (Ok ()) -> exit 0
  | Some (Error error) ->
      prerr_endline (Printexc.to_string error);
      exit 1
  | None ->
      prerr_endline "graph lifecycle creation did not settle";
      exit 1

(* The desktop host uses a private pipe for account requests without a
   graph daemon. This process opens no graph or port. *)
let run_account_auth ?(scan=false) keys_root =
  let interactive = Option.is_some keys_root in
  Worker_core.init ();
  let read_frame () = Transit_codec.of_string (input_line stdin) in
  let rec read_ui_replies () =
    match read_frame () with
    | Wire.Array
        [ Wire.String (("thread-api/resolve-ui-request" | "thread-api/reject-ui-request") as name)
        ; Wire.Array [ (Wire.String _ as id); response ] ] ->
        ignore (Dispatcher.invoke name [id; response]);
        read_ui_replies ()
    | _ | exception End_of_file -> exit 1
  in
  if interactive || scan then begin
    (* The UI handles interactive prompts and lazy directory reads. *)
    Unix.putenv "LOGSEQ_OWNER_SOURCE" "electron";
    Sync_platform.post_message_fn := print_endline
  end;
  let invoke = function
    | Wire.Array
        [ Wire.String ("thread-api/db-sync-prepare-user-rsa-keys" as name); Wire.Array args ]
      when interactive ->
        E.catch (Dispatcher.invoke name args)
          (fun error -> E.pure (Dispatcher.encode_error name error))
    | Wire.Array
        [ Wire.String (("thread-api/ensure-id&access-token"
                        | "thread-api/db-sync-list-remote-graphs") as name)
        ; Wire.Array args ] when not interactive ->
        E.timeout (Dispatcher.invoke name args) 10000.
    | Wire.Array
        [ Wire.String (("thread-api/scan-file-graph"
                        | "thread-api/discard-file-graph-scan") as name); Wire.Array args ]
      when not interactive ->
        Worker_core.invoke name (Transit_codec.to_string (Wire.Array args))
        |> E.map Transit_codec.of_string
    | Wire.Array
        [ Wire.String ("thread-api/validate-export" as name); Wire.Array args ]
      when not interactive ->
        E.catch (Dispatcher.invoke name args)
          (fun error -> E.pure (Dispatcher.encode_error name error))
    | _ -> E.pure Wire.Nil
  in
  let rec serve () =
    match read_frame () with
    | exception End_of_file -> ()
    | request ->
        (* Only the reply reader uses stdin until this one-shot worker exits. *)
        if interactive || scan then ignore (Thread.create read_ui_replies ());
        let ready = Semaphore.Binary.make false in
        let result = ref Wire.Nil in
        let complete value =
          result := value;
          Semaphore.Binary.release ready
        in
        let respond () =
          E.on_any (invoke request) complete (fun _ -> complete Wire.Nil);
          Semaphore.Binary.acquire ready;
          print_endline (Transit_codec.to_string !result)
        in
        match keys_root with
        | None -> respond (); if not scan then serve ()
        | Some root ->
            (* Native windows have separate processes. Keep the lock through the
               initial server check, password prompt, and upload so the next
               worker discovers the existing key pair. Keep the file in place
               so a waiting worker and a new worker always lock the same inode. *)
            let path = Filename.concat root ".account-keys.lock" in
            let fd = Unix.openfile path [Unix.O_CREAT; Unix.O_RDWR; Unix.O_CLOEXEC] 0o600 in
            Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
              Unix.lockf fd Unix.F_LOCK 1;
              respond ())
  in
  serve ()

let watch_parent stop =
  if Array.length Sys.argv > 1 && Sys.argv.(1) = "--parent-pipe" then
    ignore (Thread.create (fun () ->
        while In_channel.input_char stdin <> None do () done;
        (* Other native windows can still be using this graph. *)
        while not (Db_worker_node.begin_parent_shutdown ()) do Thread.delay 0.25 done;
        stop ()) ())

let () =
  Common_version.set_defaults
    ~build_time:Build_metadata.build_time
    ~revision:Build_metadata.revision;
  (match Array.to_list Sys.argv with
   | [_; "--create-graph"; "--root-dir"; root_dir; "--graphs-dir"; graphs_dir; "--repo"; repo] ->
       run_create_graph_mode root_dir graphs_dir repo
   | [_; "--scan-file-graph"] -> run_account_auth ~scan:true None; exit 0
   | [_; "--account-auth"] -> run_account_auth None; exit 0
   | [_; "--account-keys"; root] -> run_account_auth (Some root); exit 0
   | _ -> ());
  (* Bursty graph reads allocate temporary index and wire data. Keep the
     major heap closer to its live size while the worker is busy. *)
  Gc.set { (Gc.get ()) with space_overhead = 20 };
  Ds_wire.set_serializable_db_writer
    (Wire_transit.write_serializable_db
       ~transit_of_schema:Ds_wire.transit_of_schema
       ~transit_of_datom:Ds_wire.transit_of_datom);
  Sync_state.graph_access := { run = with_graph_access };
  (* parse_argv expects JS argv ([runtime, script, ...args]); native
     argv only has the executable name, so pad one slot. *)
  Db_worker_node.argv_fn :=
    (fun () ->
       match Node_process.argv () with
       | exe :: args -> exe :: "db-worker-node" :: args
       | args -> "db-worker-node" :: "db-worker-node" :: args);
  Db_worker_node.remote_invoke_fn :=
    (fun method_str args_transit ->
       match method_str with
       | "thread-api/resolve-ui-request"
       | "thread-api/reject-ui-request"
       | "thread-api/cancel-ui-requests"
       | "thread-api/cancel-import-file-graph" ->
           (* The invocation holding the gate may be waiting for one of these
              replies or cancellation requests. *)
           Worker_core.invoke method_str args_transit
       | "thread-api/db-sync-download-graph-by-id" ->
           serialize
             (fun args -> with_download_lock (fun () -> Worker_core.invoke method_str args))
             args_transit
       | _ ->
           serialize ~local_read:(local_page_read method_str) ~sync_wait:sync_can_yield
             (fun (m, a) -> Worker_core.invoke m a)
             (method_str, args_transit));
  Db_worker_node.remote_invoke_binary_fn :=
    (fun method_str repo payload ->
       serialize
         (fun (m, r, p) ->
            Dispatcher.invoke m [ Wire.String r; Wire.Binary p ])
         (method_str, repo, payload));
  let clients_mutex = Mutex.create () in
  Db_worker_node.with_clients := Mutex.protect clients_mutex;
  Db_worker_node.main ~on_ready:watch_parent ();
  (* Keep the daemon alive and maintain its native heap while idle. *)
  while true do
    Thread.delay 1.0;
    release_idle_heap ()
  done
