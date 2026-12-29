(* cljs -> ocaml translation, 1:1:

   - src/test/frontend/worker/platform_test.cljs
   - src/test/frontend/worker/platform_node_test.cljs
   - src/test/frontend/worker/platform_browser_test.cljs (1 deftest,
     dropped)

   The cljs tests exercise the node/browser "platform" record the
   worker is assembled from; the OCaml port's equivalent is the
   spec/platform/* capability surface with its runtime/native
   implementation. Tests that depend on JS-only seams (js/undefined
   normalization, keytar, js/fetch rebinding, OPFS pools, pfs) cannot
   run natively; each dropped deftest is listed below with the reason.

   Dropped from platform_test.cljs:
   - browser-platform-mirror-storage-is-unsupported-test — the
     :platform/:feature ex-data throw is the browser platform's
     markdown-mirror stub; native File_sys has no mirror ops.

   Dropped from platform_node_test.cljs:
   - node-platform-embedding-backend-calls-local-server — the cljs
     test rebinds js/fetch; the HTTP call is the melange embedding
     impl (native has no embedding capability).
   - exec-accepts-dollar-and-colon-bind-key-styles — $addr/:addr named
     binds are the JS sqlite API's bind-object shape; the OCaml
     Sqlite.exec surface takes positional binds.
   - draining-platform-waits-for-file-writes-and-rejects-late-background-work
     — exercises the async write-guard promise queue; native writes are
     synchronous so there is no pending-write backlog to drain.

   Dropped from platform_browser_test.cljs:
   - browser-platform-asset-read-uses-renderer-memory-path-test —
     reads via the browser's pfs in-memory fs seam; the native asset
     store is file-backed.

   The CLJS keytar cases are represented by a native test for the
   worker's kv fallback when Linux Secret Service is unavailable. Native
   host keychain requests are exercised in the UI host suite. *)

let check (name : string) (ok : bool) =
  Alcotest.(check bool) name true ok

let await (t : 'a Db_worker_effect.t) : 'a =
  let result = ref None in
  Db_worker_effect.on_any t
    (fun v -> result := Some (Ok v))
    (fun e -> result := Some (Error e));
  match !result with
  | Some (Ok v) -> v
  | Some (Error e) -> raise e
  | None -> failwith "task still pending"

let kw s = Wire.Keyword s

let () = Worker_core.init ()

(* ---------- env helpers ---------- *)

let with_env name value_opt f =
  let prev = Sys.getenv_opt name in
  (match value_opt with
   | Some v -> Unix.putenv name v
   | None -> Unix.putenv name "");
  Fun.protect f
    ~finally:(fun () ->
      match prev with
      | Some v -> Unix.putenv name v
      | None -> Unix.putenv name "")

let with_tmp_dir f =
  let dir = Filename.temp_dir "logseq-platform" "" in
  Fun.protect (fun () -> f dir)
    ~finally:(fun () -> ignore (File_sys.remove dir |> await))

(* ---------- platform_test.cljs ---------- *)

(* (deftest kv-get-normalizes-undefined-to-nil-test ...) — js/undefined
   does not exist; the port's normalize step is Idb.get's string
   option: a missing key is None. *)
let test_kv_get_normalizes_undefined_to_nil () =
  check "missing key is None"
    (await (Idb.get "test-only-missing-key") = None)

let with_unavailable_secret_service kv_dir f =
  with_env "LOGSEQ_WORKER_KV_DIR" (Some kv_dir) (fun () ->
      with_env "DBUS_SESSION_BUS_ADDRESS" None f)

let test_native_secret_store_falls_back_to_kv () =
  let key = "secret-store-fallback-key" in
  with_tmp_dir (fun kv_dir ->
      with_unavailable_secret_service kv_dir (fun () ->
          await (Secret_store.save ~key "secret-value");
          check "fallback read returns the saved secret"
            (await (Secret_store.read ~key) = Some "secret-value");
          await (Secret_store.delete ~key);
          check "fallback delete removes the secret"
            (await (Secret_store.read ~key) = None)))

(* ---------- platform_node_test.cljs ---------- *)

(* (deftest node-platform-disables-vector-embedding-off-macos ...) —
   cljs redefines process.platform/arch to linux/x64; on native the
   vector/embedding capabilities are absent on every platform. *)
let test_node_platform_disables_vector_embedding_off_macos () =
  check "no embedding capability" (not (Embedding.enabled ()));
  check "no vector index"
    (await (Vector_index.open_index ~path:"/tmp/x" ~dimension:384) = None)

(* (deftest node-platform-disables-vector-embedding-on-macos-x64 ...) —
   same observable contract: the capability stays absent. *)
let test_node_platform_disables_vector_embedding_on_macos_x64 () =
  check "no embedding capability" (not (Embedding.enabled ()));
  check "no vector index"
    (await (Vector_index.open_index ~path:"/tmp/x" ~dimension:384) = None)

(* (deftest node-platform-vector-page-query-topks-expand-adaptively ...) *)
let test_node_platform_vector_page_query_topks_expand_adaptively () =
  check "no page filter -> [limit]"
    (Vector_index.vector_query_topks 10 None = [ 10 ]);
  check "page filter -> widened topks"
    (Vector_index.vector_query_topks 10 (Some "page-1")
     = [ 40; 160; 640 ])

(* (deftest node-platform-env-owner-source-is-propagated ...) — cljs
   {:owner-source :cli} vs default :unknown; the native worker is the
   CLI daemon, so the default is "cli" (runtime_env.ml). *)
let test_node_platform_env_owner_source_is_propagated () =
  (* the default branch is only observable while the var is genuinely
     unset (there is no unsetenv under Unix), so check it first *)
  if Sys.getenv_opt "LOGSEQ_OWNER_SOURCE" = None then
    check "owner-source default" (Runtime_env.owner_source () = "cli");
  with_env "LOGSEQ_OWNER_SOURCE" (Some "cli") (fun () ->
      check "owner-source cli" (Runtime_env.owner_source () = "cli"));
  with_env "LOGSEQ_OWNER_SOURCE" (Some "electron") (fun () ->
      check "owner-source electron"
        (Runtime_env.owner_source () = "electron"))

(* (deftest node-platform-writes-text-atomically-and-deletes-files ...) *)
let test_node_platform_writes_text_atomically_and_deletes_files () =
  with_tmp_dir (fun root ->
      let path =
        Filename.concat root
          "graph-a/mirror/markdown/pages/page.md"
      in
      await (File_sys.write_text_atomic path "mirror");
      check "read back written text" (await (File_sys.read_text path) = "mirror");
      await (File_sys.remove path);
      check "deleted"
        (match await (File_sys.stat path) with
         | None -> true
         | Some _ -> false);
      let leftovers =
        await
          (File_sys.readdir
             (Filename.concat root "graph-a/mirror/markdown/pages"))
        |> List.filter (fun f ->
               let rec contains i =
                 i + 5 <= String.length f
                 && (String.sub f i 5 = ".tmp-" || contains (i + 1))
               in
               contains 0)
      in
      check "no .tmp- leftovers" (leftovers = []))

(* (deftest kv-store-preserves-uint8array-values-across-reloads-test ...)
   — Uint8Array <-> raw bytes; switching roots exercises reload and
   checks that updates in one root leave the other root's values alone. *)
let test_kv_store_preserves_uint8array_values_across_reloads () =
  with_tmp_dir (fun kv_dir ->
      with_env "LOGSEQ_WORKER_KV_DIR" (Some kv_dir) (fun () ->
          let key = "rtc-encrypted-aes-key###graph-1" in
          let value = "\001\002\003\255" in
          await (Idb.set_binary key value);
          let loaded_a = await (Idb.get_binary key) in
          with_tmp_dir (fun other_dir ->
              with_env "LOGSEQ_WORKER_KV_DIR" (Some other_dir) (fun () ->
                  check "other root starts without the key"
                    (await (Idb.get_binary key) = None);
                  let other_value = "\004\005" in
                  await (Idb.set_binary key other_value);
                  check "other root has its own value"
                    (await (Idb.get_binary key) = Some other_value)));
          let loaded_b = await (Idb.get_binary key) in
          check "loaded a" (loaded_a = Some value);
          check "loaded b" (loaded_b = Some value)))

(* The string-typed [get] must stay usable on keys holding binaries:
   the value comes back b64:-wrapped so kv_get_impl can decode it into
   Wire.Binary instead of mistyping the bytes as a string. *)
let test_get_on_binary_key_returns_b64_wrapped () =
  with_tmp_dir (fun kv_dir ->
      with_env "LOGSEQ_WORKER_KV_DIR" (Some kv_dir) (fun () ->
          let key = "rtc-encrypted-aes-key###graph-1" in
          let value = "\001\002\003\255" in
          await (Idb.set_binary key value);
          let loaded = await (Idb.get key) in
          match loaded with
          | Some s when String.length s > 4 && String.sub s 0 4 = "b64:" ->
              check "b64 prefix" true;
              check "round-trip" (await (Idb.get_binary key) = Some value)
          | _ -> check "b64-wrapped binary" false))

let test_kv_update_preserves_unreadable_state () =
  with_tmp_dir (fun kv_dir ->
      with_env "LOGSEQ_WORKER_KV_DIR" (Some kv_dir) (fun () ->
          let path = Filename.concat kv_dir "kv-store.json" in
          let invalid_transit = "not transit JSON" in
          await (File_sys.write_text path invalid_transit);
          let outcome =
            Db_worker_effect.catch
              (Db_worker_effect.map (fun () -> Ok ()) (Idb.set "new-key" "value"))
              (fun exn -> Db_worker_effect.pure (Error exn))
          in
          check "update rejects existing invalid data" (Result.is_error (await outcome));
          check "existing bytes survive the failed update"
            (await (File_sys.read_text path) = invalid_transit)))

let test_kv_write_waits_for_sqlite_lock_and_serializes_writers () =
  with_tmp_dir (fun kv_dir ->
      with_env "LOGSEQ_WORKER_KV_DIR" (Some kv_dir) (fun () ->
          let lock_db =
            Sqlite.open_db ~path:(Filename.concat kv_dir ".kv-store-write.sqlite")
          in
          Sqlite.exec lock_db ~sql:"begin immediate" ~bind:[||];
          let started = Atomic.make false in
          let completed = Atomic.make false in
          let writer =
            Thread.create
              (fun () ->
                Atomic.set started true;
                await (Idb.set "first" "a");
                Atomic.set completed true)
              ()
          in
          let deadline = Unix.gettimeofday () +. 1.0 in
          while (not (Atomic.get started)) && Unix.gettimeofday () < deadline do
            Thread.yield ()
          done;
          Unix.sleepf 0.05;
          let waited_for_lock = Atomic.get started && not (Atomic.get completed) in
          (try Sqlite.exec lock_db ~sql:"rollback" ~bind:[||] with _ -> ());
          Sqlite.close lock_db;
          Thread.join writer;
          check "kv write waits for sqlite lock" waited_for_lock;
          check "kv write completes after lock release"
            (await (Idb.get "first") = Some "a");
          let writers =
            List.init 4 (fun writer_id ->
                Thread.create
                  (fun () ->
                    for key_id = 0 to 4 do
                      await
                        (Idb.set
                           (Printf.sprintf "writer-%d-key-%d" writer_id key_id)
                           "value")
                    done)
                  ())
          in
          List.iter Thread.join writers;
          List.iter
            (fun writer_id ->
               for key_id = 0 to 4 do
                 let key = Printf.sprintf "writer-%d-key-%d" writer_id key_id in
                 check ("concurrent write preserved " ^ key)
                   (await (Idb.get key) = Some "value")
               done)
            [ 0; 1; 2; 3 ]))

(* ---------- platform_node_kv_store_test.cljs ----------
   cljs gives each graph worker its own kv object over the shared
   kv-store.json; the native Idb is a single module whose every write
   re-reads the file under the sqlite write lock, so the "two workers"
   oracle is the same read-modify-write semantics driven sequentially
   or from concurrent threads. *)

(* (deftest kv-store-keeps-keys-set-by-two-graph-workers-test ...) *)
let test_kv_store_keeps_keys_set_by_two_graph_workers () =
  with_tmp_dir (fun kv_dir ->
      with_env "LOGSEQ_WORKER_KV_DIR" (Some kv_dir) (fun () ->
          (* both workers have read the file before either writes *)
          check "initial miss for x" (await (Idb.get "any") = None);
          await (Idb.set "e2ee-password" "pw");
          await (Idb.set "aes-key###graph-y" "aes-y");
          check "Graph Y's write keeps the password graph X saved"
            (await (Idb.get "e2ee-password") = Some "pw");
          check "aes key survives the password write"
            (await (Idb.get "aes-key###graph-y") = Some "aes-y")))

(* (deftest kv-store-keeps-every-key-of-concurrent-writes-test ...) —
   cljs races one writer's promises; native writes are synchronous, so
   the race is driven from concurrent threads against the shared lock. *)
let test_kv_store_keeps_every_key_of_concurrent_writes () =
  with_tmp_dir (fun kv_dir ->
      with_env "LOGSEQ_WORKER_KV_DIR" (Some kv_dir) (fun () ->
          let writers =
            List.init 10 (fun key_id ->
                Thread.create
                  (fun () ->
                    await
                      (Idb.set (Printf.sprintf "key-%d" key_id)
                         (string_of_int key_id)))
                  ())
          in
          List.iter Thread.join writers;
          for key_id = 0 to 9 do
            check (Printf.sprintf "concurrent write preserved key-%d" key_id)
              (await (Idb.get (Printf.sprintf "key-%d" key_id))
               = Some (string_of_int key_id))
          done))

(* (deftest kv-store-write-leaves-no-temp-files-test ...) *)
let test_kv_store_write_leaves_no_temp_files () =
  with_tmp_dir (fun kv_dir ->
      with_env "LOGSEQ_WORKER_KV_DIR" (Some kv_dir) (fun () ->
          let kv_path = Filename.concat kv_dir "kv-store.json" in
          let posix = Sys.os_type <> "Win32" in
          await (Idb.set "k" "v");
          if posix then Unix.chmod kv_path 0o600;
          await (Idb.set "k" "updated");
          let leftovers =
            await (File_sys.readdir kv_dir)
            |> List.filter (fun name ->
                   let len = String.length name in
                   len >= 14
                   && String.sub name 0 10 = ".kv-store-"
                   && String.sub name (len - 4) 4 = ".tmp")
          in
          check "the write replaced kv-store.json and left no temp file"
            (leftovers = []);
          check "kv-store.json exists" (Sys.file_exists kv_path);
          check "value updated" (await (Idb.get "k") = Some "updated");
          if posix then
            check "replacing a credentials file keeps it owner-only"
              ((Unix.stat kv_path).Unix.st_perm land 0o077 = 0)))

(* ---------- logseq.db-worker.daemon-test ---------- *)

let test_daemon_pid_status () =
  check "current worker is alive"
    (Db_worker_daemon.pid_status (Node_process.pid ()) = Node_process.Alive);
  check "an unused PID is not a live worker"
    (Db_worker_daemon.pid_status 0x3fff_ffff = Node_process.Not_found)

(* (deftest ready-uses-healthz-200-only ...) — cljs rebinds
   daemon/http-request; the native seam is Native_test_hooks.install_http. *)
let test_ready_uses_healthz_200_only () =
  let requested_paths = ref [] in
  let status = ref 200 in
  let send (req : Native_test_hooks.http_req) =
    requested_paths := !requested_paths @ [ req.url ];
    Db_worker_effect.pure
      { Native_test_hooks.status = !status
      ; headers = []
      ; body = {|{"status":"ready"}|} }
  in
  let send_binary _ = Db_worker_effect.pure "" in
  Native_test_hooks.install_http ~send ~send_binary;
  Fun.protect
    (fun () ->
       check "healthz 200 means ready"
         (await (Db_worker_daemon.ready ~host:"127.0.0.1" ~port:7001));
       check "the probe hits /healthz"
         (List.exists
            (fun url ->
              let len = String.length url in
              len >= 8 && String.sub url (len - 8) 8 = "/healthz")
            !requested_paths);
       status := 500;
       check "non-200 is not ready"
         (not (await (Db_worker_daemon.ready ~host:"127.0.0.1" ~port:7001)));
       status := 204;
       check "204 is not ready either"
         (not (await (Db_worker_daemon.ready ~host:"127.0.0.1" ~port:7001))))
    ~finally:(fun () -> Native_test_hooks.restore_http ())

(* ---------- sqlite ops ---------- *)

let open_test_db name =
  let dir = Filename.temp_dir "platform-node" "" in
  let path = Filename.concat dir name in
  (Sqlite.open_db ~path, path)

let rows_as_strings rows =
  List.map
    (fun (row : Sqlite.row) ->
       Array.to_list row
       |> List.map (function
              | Sqlite.Text s -> s
              | Sqlite.Integer n -> Int64.to_string n
              | Sqlite.Float f -> string_of_float f
              | Sqlite.Null -> "<null>"
              | Sqlite.Blob b -> b))
    rows

(* (deftest exec-sql-string-creates-schema-and-writes-data ...) *)
let test_exec_sql_string_creates_schema_and_writes_data () =
  let db, _ = open_test_db "db.sqlite" in
  Fun.protect
    ~finally:(fun () -> Sqlite.close db)
    (fun () ->
      Sqlite.exec db
        ~sql:"create table kvs (addr text primary key, content text)"
        ~bind:[||];
      Sqlite.exec db
        ~sql:"insert into kvs (addr, content) values ('a', 'payload')"
        ~bind:[||];
      let rows =
        Sqlite.query db ~sql:"select addr, content from kvs order by addr"
          ~bind:[||]
      in
      check "rows" (rows_as_strings rows = [ [ "a"; "payload" ] ]))

(* (deftest exec-row-mode-array-returns-index-addressable-rows ...) *)
let test_exec_row_mode_array_returns_index_addressable_rows () =
  let db, _ = open_test_db "db.sqlite" in
  Fun.protect
    ~finally:(fun () -> Sqlite.close db)
    (fun () ->
      Sqlite.exec db
        ~sql:
          "create table kvs (addr text primary key, content text, \
           addresses text)"
        ~bind:[||];
      Sqlite.exec db
        ~sql:"insert into kvs (addr, content, addresses) values (?, ?, ?)"
        ~bind:
          [| Sqlite.Text "a"; Sqlite.Text "alpha"
           ; Sqlite.Text "[\"x\",\"y\"]" |];
      let rows =
        Sqlite.query db
          ~sql:"select content, addresses from kvs where addr = ?"
          ~bind:[| Sqlite.Text "a" |]
      in
      check "rows are index-addressable arrays"
        (match rows with
         | [ row ] ->
             Array.length row = 2
             && rows_as_strings rows
                = [ [ "alpha"; "[\"x\",\"y\"]" ] ]
         | _ -> false))

(* (deftest transaction-commits-on-success ...) *)
let test_transaction_commits_on_success () =
  let db, _ = open_test_db "db.sqlite" in
  Fun.protect
    ~finally:(fun () -> Sqlite.close db)
    (fun () ->
      Sqlite.exec db ~sql:"create table tx_log (value integer)" ~bind:[||];
      Sqlite.transaction db (fun () ->
          Sqlite.exec db
            ~sql:"insert into tx_log (value) values (?)"
            ~bind:[| Sqlite.Integer 1L |]);
      let rows =
        Sqlite.query db ~sql:"select value from tx_log order by value"
          ~bind:[||]
      in
      check "rows" (rows_as_strings rows = [ [ "1" ] ]))

(* (deftest transaction-rolls-back-when-callback-throws ...) *)
let test_transaction_rolls_back_when_callback_throws () =
  let db, _ = open_test_db "db.sqlite" in
  Fun.protect
    ~finally:(fun () -> Sqlite.close db)
    (fun () ->
      Sqlite.exec db ~sql:"create table tx_log (value integer)" ~bind:[||];
      (try
         Sqlite.transaction db (fun () ->
             Sqlite.exec db
               ~sql:"insert into tx_log (value) values (?)"
               ~bind:[| Sqlite.Integer 1L |];
             failwith "rollback")
       with _ -> ());
      let rows =
        Sqlite.query db ~sql:"select count(*) from tx_log" ~bind:[||]
      in
      check "count 0" (rows_as_strings rows = [ [ "0" ] ]))

(* (deftest nested-transactions-keep-outer-writes-after-inner-rollback ...) *)
let test_nested_transactions_keep_outer_writes_after_inner_rollback () =
  let db, _ = open_test_db "db.sqlite" in
  Fun.protect
    ~finally:(fun () -> Sqlite.close db)
    (fun () ->
      Sqlite.exec db ~sql:"create table tx_log (value integer)" ~bind:[||];
      Sqlite.transaction db (fun () ->
          Sqlite.exec db
            ~sql:"insert into tx_log (value) values (?)"
            ~bind:[| Sqlite.Integer 1L |];
          (try
             Sqlite.transaction db (fun () ->
                 Sqlite.exec db
                   ~sql:"insert into tx_log (value) values (?)"
                   ~bind:[| Sqlite.Integer 2L |];
                 failwith "inner rollback")
           with _ -> ());
          Sqlite.exec db
            ~sql:"insert into tx_log (value) values (?)"
            ~bind:[| Sqlite.Integer 3L |]);
      let rows =
        Sqlite.query db ~sql:"select value from tx_log order by value"
          ~bind:[||]
      in
      check "inner rollback keeps outer writes"
        (rows_as_strings rows = [ [ "1" ]; [ "3" ] ]))

let test_transactions_are_exclusive_across_threads () =
  let db, _ = open_test_db "db.sqlite" in
  Fun.protect
    ~finally:(fun () -> Sqlite.close db)
    (fun () ->
      Sqlite.exec db ~sql:"create table tx_log (value integer)" ~bind:[||];
      let first_started = Atomic.make false in
      let first_open = Atomic.make false in
      let second_entered_while_first_open = Atomic.make false in
      let first_error = Atomic.make None in
      let second_error = Atomic.make None in
      let first = Thread.create (fun () ->
        try
          Sqlite.transaction db (fun () ->
            Atomic.set first_open true;
            Atomic.set first_started true;
            Unix.sleepf 0.15;
            Atomic.set first_open false)
        with exn -> Atomic.set first_error (Some (Printexc.to_string exn))) () in
      let deadline = Unix.gettimeofday () +. 2. in
      while not (Atomic.get first_started) && Unix.gettimeofday () < deadline do
        Unix.sleepf 0.005
      done;
      if not (Atomic.get first_started) then failwith "first transaction did not start";
      let second = Thread.create (fun () ->
        try
          Sqlite.transaction db (fun () ->
            if Atomic.get first_open then
              Atomic.set second_entered_while_first_open true)
        with exn -> Atomic.set second_error (Some (Printexc.to_string exn))) () in
      Thread.join first;
      Thread.join second;
      check "transaction threads completed"
        (Atomic.get first_error = None && Atomic.get second_error = None);
      check "a concurrent transaction waits for the open transaction"
        (not (Atomic.get second_entered_while_first_open)))

(* (deftest sqlite-backup-db-creates-importable-copy ...) *)
let test_sqlite_backup_db_creates_importable_copy () =
  let dir = Filename.temp_dir "platform-node-backup" "" in
  let db_path = Filename.concat dir "source.sqlite" in
  let backup_path = Filename.concat dir "backup/copy.sqlite" in
  let db = Sqlite.open_db ~path:db_path in
  Fun.protect
    ~finally:(fun () ->
      (try Sqlite.close db with _ -> ());
      ignore (File_sys.remove dir |> await))
    (fun () ->
      Sqlite.exec db
        ~sql:"create table kvs (addr text primary key, content text)"
        ~bind:[||];
      Sqlite.exec db
        ~sql:"insert into kvs (addr, content) values (?, ?)"
        ~bind:[| Sqlite.Text "a"; Sqlite.Text "alpha" |];
      ignore (File_sys.mkdir_p (Filename.dirname backup_path) |> await);
      Sqlite.backup db ~dst_path:backup_path;
      let backup_db = Sqlite.open_db ~path:backup_path in
      Fun.protect
        ~finally:(fun () -> Sqlite.close backup_db)
        (fun () ->
          let rows =
            Sqlite.query backup_db
              ~sql:"select addr, content from kvs order by addr" ~bind:[||]
          in
          check "backup rows"
            (rows_as_strings rows = [ [ "a"; "alpha" ] ])))

(* (deftest storage-list-graphs-ignores-backup-root ...) — cljs
   storage :list-graphs returns decoded graph dir names; the port's
   list path is :thread-api/list-db which returns [{:name
   "logseq_db_<decoded>"}]. Same filter contract. *)
let test_storage_list_graphs_ignores_backup_root () =
  with_tmp_dir (fun root ->
      with_env "LOGSEQ_WORKER_DB_DIR" (Some root) (fun () ->
          List.iter
            (fun d ->
               (* win32 cannot create a dir named only spaces; trailing
                  space/dot dirs also normalize away, but those land as
                  non-canonical names and still exercise the filter *)
               try
                 ignore
                   (File_sys.mkdir_p (Filename.concat root d) |> await)
               with
                 Unix.Unix_error (Unix.EEXIST, _, _)
                 when Sys.os_type = "Win32" -> ())
            [ "alpha"; "backup"; " alpha "; " padded-only "; "   "
            ; "~20encoded-leading"; "encoded-trailing~20" ];
          match await (Dispatcher.invoke "thread-api/list-db" []) with
          | Wire.Array [ Wire.Map kvs ] ->
              check "only alpha listed"
                (Wire.get "name" (Wire.Map kvs)
                 = Some (Wire.String "logseq_db_alpha"))
          | _ -> check "only alpha listed" false))

let test_list_db_filters_interrupted_file_graph_import () =
  with_tmp_dir (fun root ->
      with_env "LOGSEQ_WORKER_DB_DIR" (Some root) (fun () ->
          List.iter
            (fun d -> ignore (File_sys.mkdir_p (Filename.concat root d) |> await))
            [ "alpha"; "interrupted" ];
          let interrupted_dir = Filename.concat root "interrupted" in
          ignore
            (File_sys.write_text
               (Filename.concat interrupted_dir "file-graph-import-in-progress")
               "pending\n"
             |> await);
          ignore
            (File_sys.write_text
               (Filename.concat interrupted_dir "db.sqlite") "partial"
             |> await);
          let names =
            match await (Dispatcher.invoke "thread-api/list-db" []) with
            | Wire.Array rows ->
                List.filter_map
                  (fun row ->
                     match Wire.get "name" row with
                     | Some (Wire.String name) -> Some name
                     | _ -> None)
                  rows
            | _ -> []
          in
          check "interrupted import is not listed"
            (not (List.mem "logseq_db_interrupted" names));
          check "complete sibling graph remains listed"
            (List.mem "logseq_db_alpha" names);
          (* Native has no cross-process import lock in the platform
             interface, so filtering must not risk deleting storage under a
             separate live worker.  Browser reclamation is covered by the
             real-client interruption matrix. *)
          check "unprovable native storage is left untouched"
            (Sys.file_exists interrupted_dir)))

let test_import_reclaim_rechecks_pending_before_delete () =
  with_tmp_dir (fun root ->
      with_env "LOGSEQ_WORKER_DB_DIR" (Some root) (fun () ->
          let repo = "logseq_db_completed-before-reclaim" in
          let deleted = ref false in
          let delete_storage () =
            deleted := true;
            Db_worker_effect.pure ()
          in
          (* This is the state after a publishable import clears its marker
             and releases the lifecycle lock.  The locked reclamation helper
             must observe that terminal state instead of acting on the stale
             pre-lock pending check. *)
          check "cleared terminal marker stops reclamation"
            (not (await (Import_lifecycle.delete_if_still_pending repo delete_storage)));
          check "cleared terminal storage is not deleted" (not !deleted);
          await (Import_lifecycle.mark_pending repo);
          check "still-pending storage is reclaimed"
            (await (Import_lifecycle.delete_if_still_pending repo delete_storage));
          check "still-pending delete callback ran" !deleted;
          check "reclaimed marker is removed"
            (not (await (Import_lifecycle.pending repo)))))

let test_regular_graph_creation_excludes_and_releases_import_lock () =
  with_tmp_dir (fun root ->
      with_env "LOGSEQ_WORKER_DB_DIR" (Some root) (fun () ->
          let repo = "logseq_db_regular-lifecycle" in
          let create () =
            await
              (Dispatcher.invoke "thread-api/create-or-open-db"
                 [ Wire.String repo
                 ; Wire.Map [ Wire.Keyword "config", Wire.String "{}" ] ])
          in
          Fun.protect
            ~finally:(fun () ->
              (try ignore (await (Dispatcher.invoke "thread-api/close-db" [ Wire.String repo ]))
               with _ -> ());
              ignore (await (Import_lifecycle.release repo)))
            (fun () ->
              check "test acquires lifecycle lock"
                (await (Import_lifecycle.acquire repo));
              let rejected =
                try
                  ignore (create ());
                  false
                with
                | Failure message ->
                    message = "Graph creation is already in progress for this graph"
                | _ -> false
              in
              check "held lifecycle lock rejects regular creation" rejected;
              await (Import_lifecycle.release repo);
              ignore (create ());
              let reacquired = await (Import_lifecycle.acquire repo) in
              check "settled regular creation releases lifecycle lock" reacquired;
              if reacquired then await (Import_lifecycle.release repo))))

let test_regular_graph_creation_rejects_pending_marker_native () =
  with_tmp_dir (fun root ->
      with_env "LOGSEQ_WORKER_DB_DIR" (Some root) (fun () ->
          let repo = "logseq_db_regular-pending-native" in
          await (Import_lifecycle.mark_pending repo);
          let rejected =
            try
              ignore
                (await
                   (Dispatcher.invoke "thread-api/create-or-open-db"
                      [ Wire.String repo
                      ; Wire.Map [ Wire.Keyword "config", Wire.String "{}" ] ]));
              false
            with
            | Failure message ->
                message = "Cannot create a graph over an interrupted directory import"
            | _ -> false
          in
          check "pending marker rejects native regular creation" rejected;
          check "native pending marker is not cleared"
            (await (Import_lifecycle.pending repo));
          let graph_dir =
            match Graph_dir.repo_to_encoded_graph_dir_name repo with
            | Some dir -> Filename.concat root dir
            | None -> failwith "cannot encode repo"
          in
          check "rejected creation does not create the database"
            (not (Sys.file_exists (Filename.concat graph_dir "db.sqlite")));
          let reacquired = await (Import_lifecycle.acquire repo) in
          check "rejected creation releases lifecycle lock" reacquired;
          if reacquired then await (Import_lifecycle.release repo)))

(* (deftest remove-vfs-clears-graph-resources ...) — cljs installs an
   OPFS SAH pool and calls (:remove-vfs! storage) on it; the observable
   contract is "the repo dir's entries are gone". Native remove_vfs
   deletes every entry under <LOGSEQ_WORKER_DB_DIR>/<encoded-repo>. *)
(* Native assets must share the encoded graph directory with db.sqlite.
   The old path kept the logseq_db_ prefix, so a graph stored at
   docs-master1 grew a sibling logseq_db_docs-master1/assets that the
   desktop scanner listed again after the real graph was deleted. *)
let test_asset_path_uses_encoded_graph_dir () =
  with_tmp_dir (fun root ->
      with_env "LOGSEQ_WORKER_DB_DIR" (Some root) (fun () ->
          let repo = "logseq_db_docs-master1" in
          let path = Asset_store.path ~repo ~name:"pic.png" in
          let graph =
            match Graph_dir.repo_to_encoded_graph_dir_name repo with
            | Some dir -> dir
            | None -> failwith "cannot encode repo"
          in
          check "prefixed repo assets sit beside db.sqlite"
            (path
             = Filename.concat
                 (Filename.concat (Filename.concat root graph) "assets")
                 "pic.png");
          check "asset dir is not the prefixed sibling"
            (Filename.basename (Filename.dirname (Filename.dirname path))
             <> "logseq_db_docs-master1");
          let slash_repo = "logseq_db_foo/bar" in
          let slash_path = Asset_store.path ~repo:slash_repo ~name:"a.png" in
          let encoded =
            match Graph_dir.repo_to_encoded_graph_dir_name slash_repo with
            | Some dir -> dir
            | None -> failwith "cannot encode slash repo"
          in
          check "slash repo is encoded, not sanitized"
            (slash_path
             = Filename.concat
                 (Filename.concat (Filename.concat root encoded) "assets")
                 "a.png")))

let test_remove_vfs_clears_graph_resources () =
  let repo = "logseq_db_demo" in
  with_tmp_dir (fun root ->
      with_env "LOGSEQ_WORKER_DB_DIR" (Some root) (fun () ->
          let dir_name =
            match Graph_dir.repo_to_encoded_graph_dir_name repo with
            | Some d -> d
            | None -> failwith "cannot encode repo"
          in
          let repo_dir = Filename.concat root dir_name in
          let db_path = Filename.concat repo_dir "db.sqlite" in
          let nested = Filename.concat repo_dir "assets/file.bin" in
          await (File_sys.mkdir_p (Filename.concat repo_dir "assets"));
          await (File_sys.write_text db_path "db-bytes");
          await (File_sys.write_text nested "asset-bytes");
          await (Sqlite.remove_vfs ~repo);
          check "db.sqlite removed" (not (Sys.file_exists db_path));
          check "nested asset removed" (not (Sys.file_exists nested))))

let hex_encode payload =
  let buf = Buffer.create (String.length payload * 2) in
  String.iter (fun ch -> Buffer.add_string buf (Printf.sprintf "%02x" (Char.code ch))) payload;
  Buffer.contents buf

let test_pbkdf2_sha256_vectors_and_allocation () =
  let vectors =
    [ "password", "salt", 1, 32,
      "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b"
    ; "password", "salt", 2, 32,
      "ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43"
    ; String.make 100 'x', "salt", 3, 32,
      "59bfa49750dd5462ce38370a1e7abe0736ff334cf1c2f0d84f23a03435d660d1"
    ; "", "1234567890abcdef", 5, 32,
      "eac7f0a0195a21c3baa0007d5d1c14d1f45a6ca28b18b517da75384a16ae4e39" ]
  in
  List.iter
    (fun (password, salt, iterations, dk_len, expected) ->
       let derived = await (Crypto.Pbkdf2.derive_aes_gcm_256 ~password ~salt ~iterations) in
       check "pbkdf2 vector" (String.length derived = dk_len && hex_encode derived = expected))
    vectors;
  let before = Gc.allocated_bytes () in
  ignore
    (await
       (Crypto.Pbkdf2.derive_aes_gcm_256 ~password:"password" ~salt:"salt" ~iterations:4096));
  let allocated = Gc.allocated_bytes () -. before in
  check "pbkdf2 allocation stays bounded" (allocated < 1048576.0)

let test_transit_wire_writer_matches_tree_encoding () =
  let keyword name = Wire.Keyword name in
  let repeated = Wire.String "shared-cache-token" in
  let composite_key = Wire.Array [ keyword "key/first"; repeated ] in
  let value =
    Wire.Array
      [ Wire.Map
          [ Wire.Float 0.0, Wire.String "zero"
          ; Wire.Float (-0.0), Wire.String "negative-zero"
          ; keyword "color", keyword "color"
          ; keyword "escaped", Wire.String "quote\" slash\\ controls\n\t\x00\x1f\x7f unicode-中文"
          ; keyword "all-bytes", Wire.String (String.init 256 Char.chr)
          ; keyword "long/cache-key", Wire.Int 1
          ; keyword "long/cache-key", Wire.Int 2 ]
      ; Wire.Map [ composite_key, Wire.Set [ repeated; keyword "shared/tag" ] ]
      ; Wire.List [ Wire.Tagged ("point", Wire.Array [ Wire.Int 1; Wire.Int 2 ]) ]
      ; Wire.Array
          [ Wire.Map [ keyword "key/repeated", Wire.Int 1 ]
          ; Wire.Map [ keyword "key/repeated", Wire.Int 2 ] ]
      ; Wire.Array
          (List.init 1950 (fun index ->
               Wire.Map
                 [ keyword (Printf.sprintf "key/cache-%d" index), Wire.Int index ]))
      ]
  in
  List.iter
    (fun mode ->
      let transit_mode =
        match mode with Wire.Normal -> Transit_core.Json.Normal | Wire.Verbose -> Transit_core.Json.Verbose
      in
      let expected =
        Transit_native.Transit.Json.to_string ~mode:transit_mode
          (Wire_transit.to_transit value)
      in
      let actual = Wire_transit.to_string ~mode value in
      Alcotest.(check string) "wire writer matches tree writer" expected actual)
    [ Wire.Normal; Wire.Verbose ]

let cases =
  List.map
    (fun (n, f) -> Alcotest.test_case n `Quick f)
    [ "pbkdf2-sha256-vectors-and-allocation"
    , test_pbkdf2_sha256_vectors_and_allocation
    ; (* platform_test.cljs *)
      "kv-get-normalizes-undefined-to-nil-test"
    , test_kv_get_normalizes_undefined_to_nil
    ; "native-secret-store-falls-back-to-kv"
    , test_native_secret_store_falls_back_to_kv
    ; (* platform_node_test.cljs *)
      "node-platform-disables-vector-embedding-off-macos"
    , test_node_platform_disables_vector_embedding_off_macos
    ; "node-platform-disables-vector-embedding-on-macos-x64"
    , test_node_platform_disables_vector_embedding_on_macos_x64
    ; "node-platform-vector-page-query-topks-expand-adaptively"
    , test_node_platform_vector_page_query_topks_expand_adaptively
    ; "node-platform-env-owner-source-is-propagated"
    , test_node_platform_env_owner_source_is_propagated
    ; "node-platform-writes-text-atomically-and-deletes-files"
    , test_node_platform_writes_text_atomically_and_deletes_files
    ; "kv-store-preserves-uint8array-values-across-reloads-test"
    , test_kv_store_preserves_uint8array_values_across_reloads
    ; "kv-store-get-on-binary-key-returns-b64-wrapped"
    , test_get_on_binary_key_returns_b64_wrapped
    ; "exec-sql-string-creates-schema-and-writes-data"
    , test_exec_sql_string_creates_schema_and_writes_data
    ; "exec-row-mode-array-returns-index-addressable-rows"
    , test_exec_row_mode_array_returns_index_addressable_rows
    ; "transaction-commits-on-success", test_transaction_commits_on_success
    ; "transaction-rolls-back-when-callback-throws"
    , test_transaction_rolls_back_when_callback_throws
    ; "nested-transactions-keep-outer-writes-after-inner-rollback"
    , test_nested_transactions_keep_outer_writes_after_inner_rollback
    ; "transactions-are-exclusive-across-threads"
    , test_transactions_are_exclusive_across_threads
    ; "sqlite-backup-db-creates-importable-copy"
    , test_sqlite_backup_db_creates_importable_copy
    ; "storage-list-graphs-ignores-backup-root"
    , test_storage_list_graphs_ignores_backup_root
    ; "list-db-filters-interrupted-file-graph-import"
    , test_list_db_filters_interrupted_file_graph_import
    ; "import-reclaim-rechecks-pending-before-delete"
    , test_import_reclaim_rechecks_pending_before_delete
    ; "regular-graph-creation-excludes-and-releases-import-lock"
    , test_regular_graph_creation_excludes_and_releases_import_lock
    ; "regular-graph-creation-rejects-pending-marker-native"
    , test_regular_graph_creation_rejects_pending_marker_native
    ; "asset-path-uses-encoded-graph-dir"
    , test_asset_path_uses_encoded_graph_dir
    ; "remove-vfs-clears-graph-resources"
    , test_remove_vfs_clears_graph_resources
    ; "transit-wire-writer-matches-tree-encoding"
    , test_transit_wire_writer_matches_tree_encoding
    ; "kv-update-preserves-unreadable-state"
    , test_kv_update_preserves_unreadable_state
    ; "kv-write-waits-for-sqlite-lock-and-serializes-writers"
    , test_kv_write_waits_for_sqlite_lock_and_serializes_writers
    ; (* platform_node_kv_store_test.cljs *)
      "kv-store-keeps-keys-set-by-two-graph-workers-test"
    , test_kv_store_keeps_keys_set_by_two_graph_workers
    ; "kv-store-keeps-every-key-of-concurrent-writes-test"
    , test_kv_store_keeps_every_key_of_concurrent_writes
    ; "kv-store-write-leaves-no-temp-files-test"
    , test_kv_store_write_leaves_no_temp_files
    ; (* logseq.db-worker.daemon-test *)
      "daemon-pid-status", test_daemon_pid_status
    ; "daemon-ready-uses-healthz-200-only"
    , test_ready_uses_healthz_200_only ]
