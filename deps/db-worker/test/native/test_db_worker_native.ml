(* 1:1 OCaml translation of
   src/test/frontend/worker/db_worker_test.cljs (19 deftests).
   cljs deftest names are kept as OCaml test names.

   Route: endpoints are invoked through Dispatcher.invoke "thread-api/..."
   (= cljs `(get @thread-api/*thread-apis k)`), state goes through the same
   Worker_state / Sync_state tables, and cljs `p/with-redefs` seams map to
   the port's injection points:
     thread-api table rebinding      -> Sync_deps.* option-refs
     rtc-log / broadcast-to-clients! -> Broadcast.set_post_fn
     fetch-json / js/fetch           -> Sync_deps.fetch_json /
                                      Sync_deps.http_send_stream
     sync-crypt fns                  -> Sync_crypt.*_fn refs

   Divergences (asserted where observable, documented where not):
   - cljs tracks sqlite close/exec calls on fake #js dbs; on native the
     conns are real sqlite handles, so "closed" is asserted by a
     subsequent exec raising, and wal_checkpoint by the -wal sidecar
     being truncated/absent.
   - cljs observes the OPFS pool's pauseVfs and js/setInterval js
     handles; on native there are no pools and Timers.set_interval is a
     real thread-backed timer, so the assertions translate to the
     client_ops_cleanup_timers table contents.
   - cljs delegating-wrapper tests rebind the impl fns and record calls;
     OCaml endpoints call impls directly (no rebindable layer), so the
     assertions exercise the real impls where they terminate without a
     network, and assert hook-observable calls where the port has hooks.
   - db-sync-start in cljs delegates to db-sync/start!; in OCaml the
     endpoint opens the db (cljs start-db! delegates to
     <create-or-open-db!), asserted via Worker_state tables. *)

open Datascript
open Db_worker_effect.Infix
open Test_shared

let () = Worker_core.init ()

(* ---------- helpers ---------- *)

let await task =
  let result = ref None in
  Db_worker_effect.on_any task (fun v -> result := Some (Ok v))
    (fun e -> result := Some (Error e));
  match !result with
  | Some (Ok v) -> v
  | Some (Error e) -> raise e
  | None -> failwith "task still pending"

let await_error task =
  let result = ref None in
  Db_worker_effect.on_any task (fun v -> result := Some (Ok v))
    (fun e -> result := Some (Error e));
  match !result with
  | Some (Ok _) -> failwith "expected error, got success"
  | Some (Error e) -> e
  | None -> failwith "task still pending"

let invoke name args = await (Dispatcher.invoke name args)

let kw s = Wire.Keyword s

let last_rsa_opts = ref Wire.Nil

(* fresh LOGSEQ_WORKER_DB_DIR + reset of every seam/state table a test
   can touch (cljs restoring-worker-state). *)
let with_repo_env ?(prefix = "logseq-db-worker-test") f =
  let dir = Filename.temp_dir prefix "" in
  Unix.putenv "LOGSEQ_WORKER_DB_DIR" dir;
  let prev_close = !Sync_deps.close_db in
  let prev_unlink = !Sync_deps.unlink_db in
  let prev_invalidate = !Sync_deps.invalidate_search_db in
  let prev_create = !Sync_deps.create_or_open_db in
  let prev_rehydrate = !Sync_deps.rehydrate_large_titles in
  let prev_fetch = !Sync_deps.fetch_json in
  let prev_stream = !Sync_deps.http_send_stream in
  let prev_truncate = !Sync_deps.search_truncate_table in
  let prev_aes = !Sync_deps.fetch_graph_aes_key_for_download in
  let prev_decrypt = !Sync_deps.decrypt_snapshot_datoms_batch in
  let prev_grant = !Sync_crypt.grant_graph_access_fn in
  let prev_rsa = !Sync_crypt.ensure_user_rsa_keys_fn in
  let prev_deps_rsa = !Sync_deps.ensure_user_rsa_keys in
  let prev_config = Worker_state.db_sync_config () in
  Fun.protect f
    ~finally:(fun () ->
      Sync_deps.close_db := prev_close;
      Sync_deps.unlink_db := prev_unlink;
      Sync_deps.invalidate_search_db := prev_invalidate;
      Sync_deps.create_or_open_db := prev_create;
      Sync_deps.rehydrate_large_titles := prev_rehydrate;
      Sync_deps.fetch_json := prev_fetch;
      Sync_deps.http_send_stream := prev_stream;
      Sync_deps.search_truncate_table := prev_truncate;
      Sync_deps.fetch_graph_aes_key_for_download := prev_aes;
      Sync_deps.decrypt_snapshot_datoms_batch := prev_decrypt;
      Sync_crypt.grant_graph_access_fn := prev_grant;
      Sync_crypt.ensure_user_rsa_keys_fn := prev_rsa;
      Sync_deps.ensure_user_rsa_keys := prev_deps_rsa;
      Worker_state.set_db_sync_config prev_config;
      Broadcast.set_post_fn (fun ~kind:_ ~payload:_ -> ());
      Sync_download.import_state := None;
      Hashtbl.iter
        (fun _ t -> Timers.clear t)
        Endpoint_lifecycle.client_ops_cleanup_timers;
      Hashtbl.clear Endpoint_lifecycle.client_ops_cleanup_timers;
      List.iter
        (fun repo ->
           List.iter
             (fun kind ->
                (match Worker_state.sqlite_conn_of repo kind with
                 | Some db -> (try Sqlite.close db with _ -> ())
                 | None -> ());
                Worker_state.drop_sqlite_conn_of repo kind)
             [ Worker_state.Db; Worker_state.Search
             ; Worker_state.Client_ops ];
           Worker_state.drop_datascript_conn repo;
           Worker_state.drop_pending_local_tx_count repo)
        (Worker_state.repos ());
      Hashtbl.iter
        (fun _ db -> (try Sqlite.close db with _ -> ()))
        Sync_state.client_ops_conns;
      Hashtbl.clear Sync_state.client_ops_conns)

let closed db =
  try
    ignore (Sqlite.exec db ~sql:"select 1" ~bind:[||]);
    false
  with _ -> true

let open_file_db name =
  let dir = Filename.temp_dir "logseq-db-file" "" in
  let path = Filename.concat dir name in
  (Sqlite.open_db ~path, path)

let wal_cleaned path =
  let wal = path ^ "-wal" in
  (not (Sys.file_exists wal))
  || (Unix.stat wal).Unix.st_size = 0

let with_checkpoint_timers f =
  let timers = ref [] in
  let timer () = { Native_test_hooks.cancelled = false } in
  Native_test_hooks.install_timers
    ~set_timeout:(fun ms callback ->
      let handle = timer () in
      if ms = 2000 then timers := (handle, callback) :: !timers;
      handle)
    ~set_interval:(fun _ _ -> timer ());
  Fun.protect ~finally:Native_test_hooks.restore_timers (fun () -> f timers)

(* wire a sql file at <db_dir repo>/<path> and return expected bytes.
   For the real client-ops path the already-open client-ops conn is used:
   it holds locking_mode=exclusive, so a second Sqlite.open_db would BUSY.
   Alternative candidate paths get their own conn. *)
let place_client_ops_file repo path =
  let dir = Endpoint_lifecycle.db_dir repo in
  (match Filename.dirname path with
   | "." -> ignore (File_sys.mkdir_p dir |> await)
   | sub ->
       ignore
         (File_sys.mkdir_p (Filename.concat dir sub) |> await));
  let full = Filename.concat dir path in
  let is_ops_path =
    (try
       Unix.realpath full = Unix.realpath (Sync_state.client_ops_path repo)
     with _ -> false)
  in
  let db =
    if is_ops_path then Sync_state.client_ops_conn repo
    else Sqlite.open_db ~path:full
  in
  ignore (Sqlite.exec db ~sql:"create table if not exists t_placed (x)" ~bind:[||]);
  ignore (Sqlite.exec db ~sql:"insert into t_placed values (1)" ~bind:[||]);
  ignore (Sqlite.exec db ~sql:"PRAGMA wal_checkpoint(TRUNCATE)" ~bind:[||]);
  if not is_ops_path then Sqlite.close db;
  let ic = open_in_bin full in
  Fun.protect
    ~finally:(fun () -> close_in_noerr ic)
    (fun () -> In_channel.input_all ic)

(* serialize a conn's db through Graph_store kvs and return the wire
   [addr content addresses] rows a snapshot stream would carry *)
let kvs_wire_rows_of_conn conn =
  let path = Filename.temp_file "logseq-import-src" ".sqlite" in
  let db = Sqlite.open_db ~path in
  Fun.protect
    ~finally:(fun () ->
      (try Sqlite.close db with _ -> ());
      (try Sys.remove path with _ -> ()))
    (fun () ->
      Graph_store.create_kvs_table db;
      ignore
        (Datascript.store ~storage:(Graph_store.storage db)
           (Datascript.Conn.db conn));
      List.map
        (fun (row : Sqlite.row) ->
           let addr =
             match row.(0) with
             | Sqlite.Integer n -> Wire.Int (Int64.to_int n)
             | _ -> Wire.Nil
           and content =
             match row.(1) with
             | Sqlite.Text s -> Wire.String s
             | _ -> Wire.Nil
           and addresses =
             match row.(2) with
             | Sqlite.Text s -> Some (Wire.String s)
             | _ -> None
           in
           match addresses with
           | Some a -> Wire.Array [ addr; content; a ]
           | None -> Wire.Array [ addr; content ])
        (Sqlite.query db
           ~sql:"select addr, content, addresses from kvs order by addr"
           ~bind:[||]))

(* ---------- close-db! ---------- *)

let test_detached_graph_ownership () =
  with_repo_env (fun () ->
      let repo = "logseq_db_é" in
      let dir = Endpoint_lifecycle.db_dir repo in
      Unix.mkdir dir 0o700;
      let file = Filename.concat dir "db.sqlite" in
      Out_channel.with_open_bin file (fun out -> output_string out "original");
      let blocked operation args =
        match invoke ("thread-api/" ^ operation) (Wire.String repo :: args) with
        | _ -> false
        | exception Failure message -> String.starts_with ~prefix:"Ambiguous graph storage" message
      in
      check "refuse detached ambiguous database" (blocked "create-or-open-db" []);
      check "do not delete a detached database" (blocked "unsafe-unlink-db" []);
      check "do not overwrite a detached database" (blocked "import-db-binary" [Wire.Binary "other"]);
      check "preserve original and sidecars"
        (Sys.readdir dir = [|"db.sqlite"|] && In_channel.with_open_bin file In_channel.input_all = "original"))

let test_unicode_graph_lifecycle () =
  with_repo_env ~prefix:"logseq-图😀-" (fun () ->
      let repo name = "logseq_db_图😀 " ^ name in
      let spaced = repo "A B" and escaped = repo "A%20B" in
      let open_graph name =
        ignore (invoke "thread-api/create-or-open-db" [Wire.String name]);
        Option.get (Worker_state.datascript_conn name)
      in
      let close name = ignore (invoke "thread-api/close-db" [Wire.String name]) in
      let uuid = Uuid_gen.uuid () in
      let write name title =
        let conn = open_graph name in
        ignore (transact_conn conn
          [ Add (Temp_id "page", "block/uuid", Uuid uuid)
          ; Add (Temp_id "page", "block/name", String title)
          ; Add (Temp_id "page", "block/title", String title) ]);
        close name
      in
      let read name =
        let conn = open_graph name in
        let title =
          Option.bind (entity (Conn.db conn) (Lookup_ref ("block/uuid", Uuid uuid)))
            (fun block -> Ldb.string_value block "block/title")
        in
        close name;
        title
      in
      check "literal percent and space use distinct directories"
        (Endpoint_lifecycle.db_dir spaced <> Endpoint_lifecycle.db_dir escaped);
      check "literal mojibake and accented names stay distinct"
        (Endpoint_lifecycle.db_dir (repo "Ã©") <> Endpoint_lifecycle.db_dir (repo "é"));
      let a = Uuid_gen.uuid () and b = Uuid_gen.uuid () in
      let link = Db_content.replace_page_ref "[[Notes]] [[Noteſ]]" "Notes" a in
      let link = Db_content.replace_page_ref link "Noteſ" b in
      write (repo "refs") link;
      check "save and reopen preserves both page targets"
        (read (repo "refs") = Some ("[[" ^ a ^ "]] [[" ^ b ^ "]]"));
      write spaced "一😀";
      write escaped ("二" ^ (Db_test_util.unicode_sample "e_nfd"));
      check "reopen preserves the original title" (read spaced = Some "一😀");
      ignore (invoke "thread-api/unsafe-unlink-db"
                [Wire.String spaced; Wire.Map [kw "broadcast?", Wire.Bool true]]);
      check "deleted graph directory is gone" (not (Sys.file_exists (Endpoint_lifecycle.db_dir spaced)));
      check "recreated graph starts empty" (read spaced = None);
      check "the other graph keeps its exact decomposed text" (read escaped = Some ("二" ^ (Db_test_util.unicode_sample "e_nfd"))))

let test_delete_graph_directory () =
  with_repo_env (fun () ->
      let repo = "logseq_db_Delete Me" in
      let dir = Endpoint_lifecycle.db_dir repo in
      let seed () =
        Unix.mkdir dir 0o700;
        Out_channel.with_open_bin (Filename.concat dir "db.sqlite")
          (fun ch -> output_string ch "old graph")
      in
      seed ();
      ignore (invoke "thread-api/unsafe-unlink-db" [Wire.String repo]);
      check "Replacement retains an empty graph directory" (Sys.readdir dir = [||]);
      let sibling = Endpoint_lifecycle.db_dir "logseq_db_Sibling" in
      Unix.mkdir sibling 0o700;
      let sentinel = Filename.concat sibling "keep" in
      Out_channel.with_open_bin sentinel (fun ch -> output_string ch "other graph");
      if not Sys.win32 then (
        Unix.symlink "missing" (Filename.concat dir "dangling");
        Unix.symlink sibling (Filename.concat dir "link"));
      ignore (invoke "thread-api/unsafe-unlink-db"
                [Wire.String repo; Wire.Map [kw "broadcast?", Wire.Bool true]]);
      check "Explicit deletion removes the graph directory" (not (Sys.file_exists dir));
      check "Deletion never follows links into another graph" (Sys.file_exists sentinel);
      seed ())

(* (deftest close-db-clears-worker-state-test ...) *)
let test_close_db_clears_worker_state () =
  with_repo_env (fun () ->
      let repo = "test-db-worker-repo" in
      let db_db, _ = open_file_db "cw-db.sqlite" in
      let search_db, _ = open_file_db "cw-search.sqlite" in
      let ops_db, _ = open_file_db "cw-ops.sqlite" in
      Worker_state.set_sqlite_conn_of repo Worker_state.Db db_db;
      Worker_state.set_sqlite_conn_of repo Worker_state.Search search_db;
      Worker_state.set_sqlite_conn_of repo Worker_state.Client_ops ops_db;
      Worker_state.set_datascript_conn repo (Db_test_util.create_conn_bare ());
      let co_db = Sync_state.client_ops_conn repo in
      Worker_state.set_pending_local_tx_count repo 9;
      Worker_state.set_search_index_build_id repo "build-1";
      ignore (invoke "thread-api/close-db" [ Wire.String repo ]);
      check "close-db closed db conn" (closed db_db);
      check "close-db closed search conn" (closed search_db);
      check "close-db closed client-ops conn" (closed ops_db);
      check "close-db closed client-ops-conns db" (closed co_db);
      check "close-db dropped sqlite-conns"
        (Worker_state.sqlite_conn_of repo Worker_state.Db = None
         && Worker_state.sqlite_conn_of repo Worker_state.Search = None
         && Worker_state.sqlite_conn_of repo Worker_state.Client_ops = None);
      check "close-db dropped datascript conn"
        (Worker_state.datascript_conn repo = None);
      check "close-db dropped client-ops conn"
        (not (Sync_state.has_client_ops_conn repo));
      check "close-db cleared pending tx count"
        (Worker_state.pending_local_tx_count repo = None);
      check "close-db cleared search index build"
        (Worker_state.search_index_build_id repo = None))

(* (deftest close-db-checkpoints-wal-before-closing-test ...) — cljs
   records exec calls on fake dbs; on native the checkpoint is asserted
   by the -wal sidecar being truncated before close. *)
let test_close_db_checkpoints_wal_before_closing () =
  with_repo_env (fun () ->
      let repo = "test-db-worker-repo" in
      let db1, p1 = open_file_db "w-db.sqlite" in
      let db2, p2 = open_file_db "w-search.sqlite" in
      let db3, p3 = open_file_db "w-ops.sqlite" in
      List.iter
        (fun db ->
           ignore (Sqlite.exec db ~sql:"pragma journal_mode=WAL" ~bind:[||]);
           ignore (Sqlite.exec db ~sql:"create table t (x)" ~bind:[||]);
           ignore (Sqlite.exec db ~sql:"insert into t values (1)" ~bind:[||]))
        [ db1; db2; db3 ];
      check "wal files exist before close"
        (Sys.file_exists (p1 ^ "-wal") && Sys.file_exists (p2 ^ "-wal")
         && Sys.file_exists (p3 ^ "-wal"));
      Worker_state.set_sqlite_conn_of repo Worker_state.Db db1;
      Worker_state.set_sqlite_conn_of repo Worker_state.Search db2;
      Worker_state.set_sqlite_conn_of repo Worker_state.Client_ops db3;
      ignore (invoke "thread-api/close-db" [ Wire.String repo ]);
      check "close-db checkpointed db wal" (wal_cleaned p1);
      check "close-db checkpointed search wal" (wal_cleaned p2);
      check "close-db checkpointed client-ops wal" (wal_cleaned p3);
      check "close-db closed all"
        (closed db1 && closed db2 && closed db3))

(* (deftest client-ops-cleanup-timer-starts-once-and-clears-on-close-test ...)
   cljs observes js/setInterval / js/clearInterval; the native port keeps
   the per-repo timer handle table, asserted here. *)
let test_client_ops_cleanup_timer_lifecycle () =
  with_repo_env (fun () ->
      let repo = "test-db-worker-repo" in
      Endpoint_lifecycle.ensure_client_ops_cleanup_timer repo;
      Endpoint_lifecycle.ensure_client_ops_cleanup_timer repo;
      check "cleanup timer scheduled once"
        (Hashtbl.length Endpoint_lifecycle.client_ops_cleanup_timers = 1
         && Hashtbl.mem Endpoint_lifecycle.client_ops_cleanup_timers repo);
      check "cleanup interval is 3h"
        (Endpoint_lifecycle.client_ops_cleanup_interval_ms
         = 3 * 60 * 60 * 1000);
      Endpoint_lifecycle.close_db_aux repo;
      check "cleanup timer cleared on close"
        (not
           (Hashtbl.mem Endpoint_lifecycle.client_ops_cleanup_timers repo)))

(* cljs db-wal-synchronous-normal-test — every WAL db the worker opens
   runs synchronous=NORMAL: per-commit fsyncs are skipped while WAL
   checkpoints still fsync. Native asserts the pragmas on the real
   sqlite handles that thread-api/create-or-open-db leaves behind. *)
let pragma_value (db : Sqlite.db) name =
  match Sqlite.query db ~sql:("pragma " ^ name) ~bind:[||] with
  | [ row ] -> (
      match row.(0) with
      | Sqlite.Integer n -> Int64.to_string n
      | Sqlite.Text s -> s
      | _ -> "")
  | _ -> ""

let test_db_wal_synchronous_normal () =
  with_repo_env (fun () ->
      let repo = "test-db-pragma-repo" in
      ignore (invoke "thread-api/create-or-open-db" [ Wire.String repo ]);
      let graph_db = Option.get (Worker_state.sqlite_conn repo) in
      let search_db = Option.get (Endpoint_search.get_search_db repo) in
      let ops_db = Sync_state.client_ops_conn repo in
      check "graph synchronous=NORMAL"
        (pragma_value graph_db "synchronous" = "1");
      check "graph locking_mode=exclusive"
        (pragma_value graph_db "locking_mode" = "exclusive");
      check "graph journal_mode=wal"
        (pragma_value graph_db "journal_mode" = "wal");
      check "search synchronous=NORMAL"
        (pragma_value search_db "synchronous" = "1");
      check "client-ops synchronous=NORMAL"
        (pragma_value ops_db "synchronous" = "1"))

let test_live_graph_wal_checkpoint_debounces_and_close_cancels () =
  with_repo_env (fun () ->
    with_checkpoint_timers (fun timers ->
      let repo = "live-wal-checkpoint" in
      ignore (invoke "thread-api/create-or-open-db" [ Wire.String repo ]);
      let conn = Option.get (Worker_state.datascript_conn repo) in
      let add_block title =
        ignore (transact_conn conn
          [ Add (Temp_id "wal-block", "block/uuid", Uuid (Uuid_gen.uuid ()))
          ; Add (Temp_id "wal-block", "block/name", String title)
          ; Add (Temp_id "wal-block", "block/title", String title) ])
      in
      let latest () =
        match !timers with
        | timer :: _ -> timer
        | [] -> Alcotest.fail "expected a 2s idle WAL checkpoint"
      in
      let first, stale = latest () in
      add_block "debounced";
      let current, checkpoint = latest () in
      check "a later commit replaces the idle checkpoint"
        (first.cancelled && not current.cancelled);
      let path = Endpoint_lifecycle.db_path repo in
      stale ();
      check "a superseded callback leaves the WAL intact" (not (wal_cleaned path));
      checkpoint ();
      check "the current checkpoint truncates the WAL" (wal_cleaned path);
      add_block "pending";
      let pending, _ = latest () in
      check "a new write schedules another checkpoint"
        (pending != current && not pending.cancelled);
      Endpoint_lifecycle.close_db_aux repo;
      check "close cancels the pending checkpoint" pending.cancelled))

let test_graph_import_reserves_a_fresh_target () =
  with_repo_env (fun () ->
    let source = "import-source" and target = "import-copy" in
    ignore (invoke "thread-api/create-or-open-db" [Wire.String source]);
    let original = Option.get (Worker_state.datascript_conn source) in
    let options = Wire.Map [kw "export-type", kw "graph"] in
    let export = invoke "thread-api/export-edn" [Wire.String source; options] in
    let args = [Wire.String target;
                Wire.Map [kw "edn", export; kw "config", Wire.String "{}"]] in
    let restore () = Dispatcher.invoke "thread-api/import-graph" args in
    check "fresh EDN import succeeds" (await (restore ()) = Wire.Bool true);
    let copy = Option.get (Worker_state.datascript_conn target) in
    check "import keeps source attached"
      (Option.get (Worker_state.datascript_conn source) == original);
    ignore (await_error (restore ()));
    check "second import leaves the existing connection alone"
      (Option.get (Worker_state.datascript_conn target) == copy);
    ignore (invoke "thread-api/close-db" [Wire.String target]);
    ignore (await_error (restore ()));
    check "closed target was not deleted" (await (Sqlite.db_exists ~repo:target));
    let fresh repo = Dispatcher.invoke "thread-api/import-db-binary"
      [Wire.String repo; Wire.Binary "bad"; Wire.Map [kw "fresh?", Wire.Bool true]] in
    let occupied = "assets-only" in
    let dir = Endpoint_lifecycle.db_dir occupied in
    Unix.mkdir dir 0o700;
    let asset = Filename.concat dir "assets" in
    Unix.mkdir asset 0o700;
    ignore (await_error (fresh occupied));
    check "preserve existing assets without a database" (Sys.file_exists asset);
    ignore (await_error (fresh "invalid-sqlite"));
    check "failed fresh SQLite import removes partial database"
      (not (await (Sqlite.db_exists ~repo:"invalid-sqlite")));
    let neighbor = "foo-search.sqlite" in
    ignore (invoke "thread-api/create-or-open-db"
      [Wire.String neighbor; Wire.Map [kw "close-other-db?", Wire.Bool false]]);
    ignore (invoke "thread-api/close-db" [Wire.String neighbor]);
    ignore (await_error (fresh "foo"));
    check "failed import leaves the neighboring graph intact"
      (await (Sqlite.db_exists ~repo:neighbor));
    let existing = Endpoint_search.search_db_path "existing" in
    await (File_sys.write_text existing "preserve");
    ignore (await_error (fresh "existing"));
    check "failed import leaves a pre-existing sibling file intact"
      (Sys.file_exists existing && await (File_sys.read_text existing) = "preserve");
    let broken = "logseq_db_" ^ String.make 243 't' in
    ignore (await_error (Dispatcher.invoke "thread-api/import-graph"
      [Wire.String broken; Wire.Map [kw "debug-transit-raw", Wire.String "bad"]]));
    check "failed import removes only its own database"
      (not (await (Sqlite.db_exists ~repo:broken))
       && Option.get (Worker_state.datascript_conn source) == original);
    check "failed long-name import can retry with the same name"
      (invoke "thread-api/import-graph"
        [Wire.String broken; Wire.Map [kw "edn", export; kw "config", Wire.String "{}"]]
       = Wire.Bool true))

let create_only_args repo =
  [ Wire.String repo
  ; Wire.Map [ kw "create-only?", Wire.Bool true ] ]

let test_create_only_create_or_open_protects_existing_graphs () =
  with_repo_env (fun () ->
      let hidden = "create-only-hidden" in
      ignore (invoke "thread-api/create-or-open-db" [ Wire.String hidden ]);
      ignore (invoke "thread-api/close-db" [ Wire.String hidden ]);
      ignore
        (await_error
           (Dispatcher.invoke "thread-api/create-or-open-db"
              (create_only_args hidden)));
      check "create-only reopen keeps a hidden existing graph"
        (await (Sqlite.db_exists ~repo:hidden));
      let fresh = "create-only-fresh" in
      ignore
        (Dispatcher.invoke "thread-api/create-or-open-db" (create_only_args fresh)
         |> await);
      check "create-only creates an empty target"
        (await (Sqlite.db_exists ~repo:fresh)
         && Worker_state.datascript_conn fresh <> None);
      ignore
        (await_error
           (Dispatcher.invoke "thread-api/create-or-open-db"
              (create_only_args fresh)));
      check "create-only rejects an already open target"
        (Worker_state.datascript_conn fresh <> None);
      ignore (invoke "thread-api/close-db" [ Wire.String fresh ]);
      ignore
        (await_error
           (Dispatcher.invoke "thread-api/create-or-open-db"
              (create_only_args fresh)));
      check "create-only rejects the closed graph without deleting it"
        (await (Sqlite.db_exists ~repo:fresh)))

let test_publish_with_lifecycle_state_reader () =
  with_repo_env (fun () ->
    let repo = "logseq_db_Main" in
    let graphs_dir = Root_dir.worker_db_dir () in
    let storage = Graph_lifecycle.resolve_storage ~root:graphs_dir ~graphs_dir in
    await (Graph_lifecycle.create_graph ~storage ~repo);
    let runtime = await (Graph_lifecycle.admit ~storage ~repo ~owner:"electron" ()) in
    Fun.protect ~finally:(fun () ->
      Graph_lifecycle.release_ownership runtime;
      Graph_lifecycle.record_stop runtime None) (fun () ->
        let path = Filename.concat storage.lifecycle_dir "Main/state.json" in
        (* Without O_SHARE_DELETE a Windows reader briefly prevents replacement. *)
        let reader = Unix.openfile path [Unix.O_RDONLY] 0 in
        let closer = Thread.create (fun () -> Thread.delay 0.05; Unix.close reader) () in
        let published = ref false in
        Fun.protect ~finally:(fun () -> Thread.join closer) (fun () ->
          await (Graph_lifecycle.publish runtime 12345 (fun () -> published := true)));
        check "worker published while a reader was closing" !published;
        Graph_lifecycle.check_admission runtime;
        Graph_lifecycle.assert_ownership runtime))

let test_admit_with_unrelated_system_pid () =
  (* System on Windows and init on Unix can deny process inspection. *)
  let pid = if Sys.win32 then 4 else 1 in
  if Node_process.kill0 pid <> Node_process.No_permission then Alcotest.skip ();
  with_repo_env (fun () ->
    let repo = "logseq_db_Main" in
    let graphs_dir = Root_dir.worker_db_dir () in
    let storage = Graph_lifecycle.resolve_storage ~root:graphs_dir ~graphs_dir in
    await (Graph_lifecycle.create_graph ~storage ~repo);
    let socket = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
    Fun.protect ~finally:(fun () -> Unix.close socket) (fun () ->
      Unix.bind socket (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
      let port = match Unix.getsockname socket with
        | Unix.ADDR_INET (_, port) -> port
        | Unix.ADDR_UNIX _ -> assert false in
      let path = Filename.concat storage.root "server-list" in
      let entry = Printf.sprintf "%d %d\n" pid port in
      Out_channel.with_open_bin path (fun ch -> output_string ch entry);
      let runtime = await (Graph_lifecycle.admit ~storage ~repo ~owner:"electron" ()) in
      Fun.protect ~finally:(fun () ->
        Graph_lifecycle.release_ownership runtime;
        Graph_lifecycle.record_stop runtime None) (fun () ->
          Graph_lifecycle.assert_ownership runtime;
          check "unrelated publication preserved"
            (In_channel.with_open_bin path In_channel.input_all = entry))))

let test_admit_graph_restored_after_missing_open () =
  with_repo_env (fun () ->
    let repo = "logseq_db_Main" in
    let graphs_dir = Root_dir.worker_db_dir () in
    let storage = Graph_lifecycle.resolve_storage ~root:graphs_dir ~graphs_dir in
    let admit ?generation () =
      Graph_lifecycle.admit ~storage ~repo ~owner:"electron" ?generation () in
    let missing task =
      check "worker must reject a missing or deleted graph"
        (String.starts_with ~prefix:"graph-not-exists:" (Printexc.to_string (await_error task))) in
    missing (admit ());
    let dir = Endpoint_lifecycle.db_dir repo in
    check "opening a missing graph does not create it" (not (Sys.file_exists dir));
    Unix.mkdir dir 0o700;
    missing (admit ());
    await (File_sys.write_text (Endpoint_lifecycle.db_path repo) "");
    missing (admit ());
    ignore (invoke "thread-api/create-or-open-db" [Wire.String repo]);
    ignore (invoke "thread-api/close-db" [Wire.String repo]);
    missing (admit ~generation:"stale" ());
    let runtime = await (admit ()) in
    Fun.protect ~finally:(fun () ->
      Graph_lifecycle.release_ownership runtime;
      Graph_lifecycle.record_stop runtime None) (fun () ->
        Graph_lifecycle.check_admission runtime;
        Graph_lifecycle.assert_ownership runtime);
    let path = Filename.concat storage.lifecycle_dir "Main/state.json" in
    List.iter (fun phase ->
      await (File_sys.write_text path
        (Printf.sprintf {|{"generation":"old","phase":"%s","workers":[]}|} phase));
      missing (admit ())) ["deleting"; "deleted"; "deletion-failed"])

let test_search_db_storage_budget () =
  with_repo_env (fun () ->
    List.iter (fun size ->
      let repo = "logseq_db_" ^ String.make size 's' in
      let path = Endpoint_search.search_db_path repo in
      check "search database and SQLite journal fit their directory"
        (String.length (Filename.basename path ^ "-journal") <= 255);
      check "keep a sibling search database whenever all SQLite files fit"
        ((Filename.dirname path = Root_dir.worker_db_dir ()) = (size <= 223));
      ignore (invoke "thread-api/create-or-open-db" [Wire.String repo]);
      check "search database was opened" (Sys.file_exists path);
      ignore (invoke "thread-api/close-db" [Wire.String repo]))
      [223; 224; 228; 231; 255])

let test_create_or_open_rejects_overlong_graph_name () =
  with_repo_env (fun () ->
      let native_boundary_repo = "logseq_db_" ^ String.make 243 'b' in
      ignore
        (invoke "thread-api/create-or-open-db"
           [ Wire.String native_boundary_repo ]);
      check "native graph uses the graph-directory limit"
        (await (Sqlite.db_exists ~repo:native_boundary_repo));
      ignore (invoke "thread-api/close-db" [ Wire.String native_boundary_repo ]);
      let repo = "logseq_db_" ^ String.make 300 'a' in
      let error =
        await_error
          (Dispatcher.invoke "thread-api/create-or-open-db" [ Wire.String repo ])
      in
      check "overlong graph name rejected before storage"
        (Dispatcher.exn_message error
         = "Graph name is too long for graph storage");
      check "overlong graph name creates no database"
        (not (await (Sqlite.db_exists ~repo))))

let test_create_only_initialization_failure_removes_only_created_storage () =
  with_repo_env (fun () ->
      let repo = "create-only-partial" in
      let dir = Endpoint_lifecycle.db_dir repo in
      Unix.mkdir dir 0o700;
      let worker_log = Filename.concat dir "log" in
      Unix.mkdir worker_log 0o700;
      ignore
        (await_error
           (Dispatcher.invoke "thread-api/create-or-open-db"
              [ Wire.String repo
              ; Wire.Map
                  [ kw "create-only?", Wire.Bool true
                  ; kw "datoms", Wire.String "bad transit" ] ]));
      check "failed creation removes the database it created"
        (not (Sys.file_exists (Endpoint_lifecycle.db_path repo)));
      check "failed creation removes generated storage but keeps the worker log"
        (Sys.file_exists worker_log
         && List.sort String.compare (Array.to_list (Sys.readdir dir)) = [ "log" ]);
      let search_db = Endpoint_search.search_db_path repo in
      check "failed creation removes the search database sidecar"
        (not (Sys.file_exists search_db)
         && not (Sys.file_exists (search_db ^ "-wal"))
         && not (Sys.file_exists (search_db ^ "-shm"))))

let test_create_only_preserves_existing_search_database () =
  with_repo_env (fun () ->
      let repo = "create-only-existing-search" in
      let path = Endpoint_search.search_db_path repo in
      let with_search f =
        let db = Sqlite.open_db ~path in
        Fun.protect ~finally:(fun () -> Sqlite.close db) (fun () -> f db)
      in
      with_search (fun db ->
          ignore (Sqlite.exec db ~sql:"create table sentinel as select 42 as value" ~bind:[||]));
      ignore
        (await_error
           (Dispatcher.invoke "thread-api/create-or-open-db"
              [ Wire.String repo
              ; Wire.Map
                  [ kw "create-only?", Wire.Bool true
                  ; kw "datoms", Wire.String "bad transit" ] ]));
      check "failed creation removes only the new graph database"
        (not (Sys.file_exists (Endpoint_lifecycle.db_path repo)));
      check "failed creation preserves the existing search database"
        (Sys.file_exists path && with_search (fun db ->
             Sqlite.query db ~sql:"select name from sqlite_master where type='table'" ~bind:[||]
             = [ [| Sqlite.Text "sentinel" |] ]
             && Sqlite.query db ~sql:"select value from sentinel" ~bind:[||]
             = [ [| Sqlite.Integer 42L |] ])))

let test_create_only_foreign_data_during_open_is_preserved () =
  with_repo_env (fun () ->
      let repo = "create-only-foreign-race" in
      let before_restore db =
        let foreign = Db_test_util.create_conn_bare () in
        ignore
          (transact_conn foreign
             (Sqlite_create_graph.initial_tx_data ~db:(Conn.db foreign)
                ~config_content:Templates.config_edn ()));
        ignore
          (Datascript.store ~storage:(Graph_store.storage db)
             (Conn.db foreign));
        None
      in
      let error =
        await_error
          (Endpoint_lifecycle.create_or_open_db ~before_restore
             (create_only_args repo))
      in
      check "foreign data appearing during open rejects creation"
        (error = Failure "Import target is already in use");
      check "foreign data appearing during open is not deleted"
        (await (Sqlite.db_exists ~repo));
      ignore (invoke "thread-api/create-or-open-db" [ Wire.String repo ]);
      let conn = Option.get (Worker_state.datascript_conn repo) in
      let stored = Conn.db conn in
      check "the foreign graph can still be opened after the rejected create"
        (Ldb.ent_of_ref stored (Datascript.Ident "logseq.class/Root") <> None
         && Ldb.ent_of_ref stored (Datascript.Ident "logseq.kv/db-type") <> None))

let test_binary_import_requires_graph_root () =
  with_repo_env (fun () ->
      let repo = "empty-import" in
      ignore (await_error (Dispatcher.invoke "thread-api/import-db-binary"
          [ Wire.String repo; Wire.Binary "" ]));
      check "failed import did not open a fresh graph"
        (Worker_state.datascript_conn repo = None))

let test_binary_import_preserves_existing_graph_on_invalid_payload () =
  with_repo_env (fun () ->
      let repo = "preserve-on-invalid-import" in
      ignore (invoke "thread-api/create-or-open-db" [ Wire.String repo ]);
      let exported = invoke "thread-api/export-db-binary" [ Wire.String repo ] in
      let before =
        match exported with
        | Wire.Binary bytes -> bytes
        | _ -> failwith "expected binary export"
      in
      ignore (await_error (Dispatcher.invoke "thread-api/import-db-binary"
          [ Wire.String repo; Wire.Binary "bad" ]));
      let path = Endpoint_lifecycle.db_path repo in
      let ic = open_in_bin path in
      let after = Fun.protect
          ~finally:(fun () -> close_in_noerr ic)
          (fun () -> In_channel.input_all ic) in
      check "invalid import leaves the existing database untouched" (after = before))

let test_file_import_uses_staged_copy () =
  with_repo_env (fun () ->
      let repo = "file-import-target" in
      ignore (invoke "thread-api/create-or-open-db" [ Wire.String repo ]);
      let payload = match invoke "thread-api/export-db-binary" [ Wire.String repo ] with
        | Wire.Binary bytes -> bytes
        | _ -> failwith "expected binary export"
      in
      let import id = Dispatcher.invoke "thread-api/import-db-file"
          [ Wire.String repo; Wire.String id ] in
      let id = String.make 32 'a' in
      let dir = Filename.concat (Endpoint_lifecycle.db_dir repo) (".sqlite-import-" ^ id) in
      let path = Filename.concat dir "db.sqlite" in
      ignore (await (File_sys.mkdir_p dir));
      ignore (await (File_sys.write_binary path payload));
      check "a filesystem path is not an import id"
        (match await_error (import path) with Invalid_argument _ -> true | _ -> false);
      ignore (await (import id));
      check "the staged copy was consumed" (not (Sys.file_exists path));
      check "file import opens the installed graph"
        (Option.is_some (Worker_state.datascript_conn repo)))

(* (deftest complete-datoms-import-invalidates-existing-search-db-test ...) *)
let test_complete_datoms_import () =
  with_repo_env (fun () ->
      let repo = "test-db-worker-repo" in
      let rtc_logs = ref [] in
      Broadcast.set_post_fn (fun ~kind ~payload ->
          rtc_logs := (kind, payload) :: !rtc_logs);
      Sync_deps.rehydrate_large_titles :=
        Some (fun _repo _graph_id -> Db_worker_effect.pure ());
      await (Sync_download.complete_datoms_import repo "graph-1" 42);
      check "complete-datoms-import resolved" true;
      check "rtc download logs emitted"
        (List.exists
           (fun (kind, _) -> kind = "rtc-log")
           !rtc_logs);
      check "local-tx updated to remote-tx"
        (Sync_client_op.get_local_tx repo = Some 42);
      check "add-repo broadcast"
        (List.exists
           (fun (kind, _) -> kind = "add-repo")
           !rtc_logs))

let test_snapshot_cursor_write_failure_is_not_success () =
  with_repo_env (fun () ->
      let repo = "snapshot-cursor-write" in
      Sync_client_op.update_local_tx repo 9;
      let ops = Sync_state.client_ops_conn repo in
      Sqlite.exec ops ~bind:[||]
        ~sql:{|create trigger reject_snapshot_cursor
          before update on sync_meta when new.key = 'local-tx'
          begin select raise(abort, 'injected snapshot cursor failure'); end|};
      let ready = ref false in
      let added_repo = ref false in
      Broadcast.set_post_fn (fun ~kind ~payload ->
          if kind = "add-repo" then added_repo := true;
          if kind = "rtc-log" then
            match Transit_codec.of_string payload with
            | Wire.Array [ _; entry ]
              when Wire.get "message" entry = Some (Wire.String "Graph is ready!") ->
                ready := true
            | _ -> ());
      Sync_deps.rehydrate_large_titles :=
        Some (fun _ _ -> Db_worker_effect.pure ());
      let outcome = Sync_download.complete_datoms_import repo "graph-1" 11 in
      let did_fail = ref false in
      Db_worker_effect.on_any outcome (fun () -> ()) (fun _ -> did_fail := true);
      check "failed snapshot cursor write rejects import completion" !did_fail;
      check "failed publication preserves the previous cursor"
        (Sync_client_op.get_local_tx repo = Some 9);
      check "failed publication advertises no graph readiness" (not !ready && not !added_repo))

(* ---------- import prepare / finalize ---------- *)

(* cljs with-fake-create-or-open-db: thread-api fns swapped for
   recording stubs. The port's seam is Sync_deps — prepare-import calls
   the refs. [calls] records (label, repo) in order. *)
let wire_import_hooks repo conn calls =
  Sync_deps.close_db :=
    Some (fun r ->
        calls := "close" :: !calls;
        Db_worker_effect.pure ());
  Sync_deps.unlink_db :=
    Some (fun r ->
        calls := "unlink" :: !calls;
        Db_worker_effect.pure ());
  Sync_deps.invalidate_search_db :=
    Some (fun r ->
        calls := "invalidate-search" :: !calls;
        Db_worker_effect.pure ());
  Sync_deps.create_or_open_db :=
    Some (fun r _opts ->
        calls := "create-or-open" :: !calls;
        Worker_state.set_datascript_conn r conn;
        Db_worker_effect.pure Wire.Nil);
  ignore repo

(* (deftest db-sync-import-prepare-replaces-active-import-state-test ...) *)
let test_import_prepare_replaces_state () =
  with_repo_env (fun () ->
      let repo = "test-db-worker-repo" in
      let calls = ref [] in
      let conn_a = Db_test_util.create_conn_bare () in
      let conn_b = Db_test_util.create_conn_bare () in
      wire_import_hooks repo conn_a calls;
      let first =
        invoke "thread-api/db-sync-import-prepare"
          [ Wire.String repo; Wire.Bool true; Wire.String "graph-1"
          ; Wire.Bool false ]
      in
      Worker_state.set_datascript_conn repo conn_b;
      let second =
        invoke "thread-api/db-sync-import-prepare"
          [ Wire.String repo; Wire.Bool true; Wire.String "graph-1"
          ; Wire.Bool false ]
      in
      let import_id_of w =
        match Wire.get "import-id" w with
        | Some (Wire.String s) -> s
        | _ -> ""
      in
      check "prepare returns map" (import_id_of first <> "");
      check "prepare returns map 2" (import_id_of second <> "");
      check "import-ids differ"
        (import_id_of first <> import_id_of second))

(* (deftest db-sync-import-prepare-reset-unlinks-db-before-reopen-test ...) *)
let test_import_prepare_reset_order () =
  with_repo_env (fun () ->
      let repo = "test-db-worker-repo" in
      let calls = ref [] in
      let conn = Db_test_util.create_conn_bare () in
      wire_import_hooks repo conn calls;
      ignore
        (invoke "thread-api/db-sync-import-prepare"
           [ Wire.String repo; Wire.Bool true; Wire.String "graph-1"
           ; Wire.Bool false ]);
      (* reverse: calls were prepended *)
      let ops = List.rev !calls in
      let idx op =
        let rec go i = function
          | [] -> -1
          | x :: xs -> if x = op then i else go (i + 1) xs
        in
        go 0 ops
      in
      check "close ran" (idx "close" >= 0);
      check "unlink ran" (idx "unlink" >= 0);
      check "invalidate-search ran" (idx "invalidate-search" >= 0);
      check "create-or-open ran" (idx "create-or-open" >= 0);
      check "close before unlink" (idx "close" < idx "unlink");
      check "unlink before invalidate"
        (idx "unlink" < idx "invalidate-search");
      check "invalidate before create-or-open"
        (idx "invalidate-search" < idx "create-or-open"))

(* (deftest db-sync-import-finalize-rejects-stale-import-id-test ...) *)
let test_import_finalize_rejects_stale () =
  with_repo_env (fun () ->
      let repo = "test-db-worker-repo" in
      let calls = ref [] in
      let conn = Db_test_util.create_conn_bare () in
      wire_import_hooks repo conn calls;
      Sync_deps.rehydrate_large_titles :=
        Some (fun _ _ -> Db_worker_effect.pure ());
      let import_id_of w =
        match Wire.get "import-id" w with
        | Some (Wire.String s) -> s
        | _ -> ""
      in
      let first =
        import_id_of
          (invoke "thread-api/db-sync-import-prepare"
             [ Wire.String repo; Wire.Bool true; Wire.String "graph-1"
             ; Wire.Bool false ])
      in
      let second =
        import_id_of
          (invoke "thread-api/db-sync-import-prepare"
             [ Wire.String repo; Wire.Bool true; Wire.String "graph-1"
             ; Wire.Bool false ])
      in
      let stale_err =
        await_error
          (Dispatcher.invoke "thread-api/db-sync-import-finalize"
             [ Wire.String repo; Wire.String "graph-1"; Wire.Int 42
             ; Wire.String first ])
      in
      check "stale import rejected"
        (Sync_download.is_stale_import stale_err);
      ignore
        (invoke "thread-api/db-sync-import-finalize"
           [ Wire.String repo; Wire.String "graph-1"; Wire.Int 42
           ; Wire.String second ]);
      check "fresh import finalizes" true)

let store_legacy_closed_value_schema_snapshot rows =
  let snapshot = Db_test_util.create_conn_bare () in
  ignore
    (transact_conn snapshot
       (Sqlite_create_graph.initial_tx_data ~db:(Conn.db snapshot)
          ~config_content:Templates.config_edn ()));
  ignore
    (transact_conn snapshot
       [ Entity
           { db_id = None
           ; attrs =
               [ "db/ident", One_value (Keyword "block/closed-value-property")
               ; "db/cardinality", One_value (Keyword "db.cardinality/one") ] } ]);
  ignore (Datascript.store ~storage:(Graph_store.storage rows) (Conn.db snapshot))

let closed_value_cardinality db =
  match Datascript.entity db (Ident "block/closed-value-property") with
  | Some e -> Ldb.value e "db/cardinality"
  | None -> None

(* (deftest db-sync-import-finalize-cleans-temp-pool-on-success-test ...)
   cljs uses a fake rows-db + fake pool; the port uses a real sqlite rows
   file, asserting close + removal + cleared state. *)
let test_import_finalize_cleans_temp_state () =
  with_repo_env (fun () ->
      let repo = "test-db-worker-repo" in
      let graph_id = "graph-success-1" in
      let import_id = "import-success-1" in
      Sync_deps.rehydrate_large_titles :=
        Some (fun _ _ -> Db_worker_effect.pure ());
      ignore
        (File_sys.mkdir_p (Sync_download.import_temp_dir repo) |> await);
      let rows_db =
        Sqlite.open_db ~path:(Sync_download.import_rows_path repo)
      in
      Graph_store.create_kvs_table rows_db;
      store_legacy_closed_value_schema_snapshot rows_db;
      let conn = Db_test_util.create_conn_bare () in
      Sync_download.import_state :=
        Some
          { Sync_download.aes_key = Wire.Nil
          ; conn
          ; graph_e2ee = false
          ; graph_id
          ; import_id
          ; rows_db = Some rows_db
          ; rows_opening = None
          ; repo
          ; total_datoms = None };
      ignore
        (invoke "thread-api/db-sync-import-finalize"
           [ Wire.String repo; Wire.String graph_id; Wire.Int 42
           ; Wire.String import_id ]);
      check "import state cleared" (!Sync_download.import_state = None);
      check "rows db closed" (closed rows_db);
      check "rows file removed"
        (not (Sys.file_exists (Sync_download.import_rows_path repo)));
      check "final import repairs legacy closed-value cardinality"
        (closed_value_cardinality (Conn.db conn)
         = Some (Keyword "db.cardinality/many")))

(* (deftest cancelled-import-closes-a-pool-that-is-still-opening ...)
   cljs rebinds <create-temp-sqlite-db! to a deferred pool opening and
   platform/remove-storage-pool! to record [:closed :removed]; on native
   the rows "pool" is a plain file, so the port drives the same race
   through rows_opening directly: close-import-state-for-repo! must wait
   for the still-opening rows db, then close it and remove its file, and
   the in-flight chunk import must turn stale. *)
let test_cancelled_import_closes_rows_db_still_opening () =
  with_repo_env (fun () ->
      let repo = "test-db-worker-repo" in
      let graph_id = "graph" in
      let import_id = "import" in
      ignore
        (File_sys.mkdir_p (Sync_download.import_temp_dir repo) |> await);
      let opening, finish_opening = Db_worker_effect.wait () in
      Sync_download.import_state :=
        Some
          { Sync_download.aes_key = Wire.Nil
          ; conn = Db_test_util.create_conn_bare ()
          ; graph_e2ee = false
          ; graph_id
          ; import_id
          ; rows_db = None
          ; rows_opening = Some opening
          ; repo
          ; total_datoms = None };
      let closing = Sync_download.close_import_state_for_repo repo in
      check "import state cleared before the open settles"
        (!Sync_download.import_state = None);
      check "close waits for the still-opening rows db"
        (Db_worker_effect.is_pending closing);
      let rows_db =
        Sqlite.open_db ~path:(Sync_download.import_rows_path repo)
      in
      Db_worker_effect.wakeup finish_opening rows_db;
      await closing;
      check "rows db closed after the open settles" (closed rows_db);
      check "rows file removed"
        (not (Sys.file_exists (Sync_download.import_rows_path repo)));
      let stale =
        try
          ignore (Sync_download.import_rows_chunk [] graph_id import_id);
          None
        with e -> Some e
      in
      match stale with
      | Some e ->
          check "import rows chunk is stale after close"
            (Sync_download.is_stale_import e)
      | None -> check "import rows chunk is stale after close" false)

(* (deftest db-sync-download-graph-by-id-cleans-temp-pool-on-failure-test ...)
   cljs mocks js/fetch + stream; the port drives Sync_deps.fetch_json /
   Sync_deps.http_send_stream: one framed row batch then a stream error. *)
let test_download_graph_by_id_cleans_on_failure () =
  with_repo_env (fun () ->
      let repo = "test-db-worker-repo" in
      let graph_id = "graph-failure-1" in
      let calls = ref [] in
      let conn = Db_test_util.create_conn_bare () in
      wire_import_hooks repo conn calls;
      Sync_deps.rehydrate_large_titles :=
        Some (fun _ _ -> Db_worker_effect.pure ());
      Worker_state.set_db_sync_config
        (Wire.Map
           [ kw "http-base", Wire.String "https://sync.example.test" ]);
      Sync_deps.fetch_json :=
        Some
          (fun _url ?meth:_ ?headers:_ ?body:_ ?response_schema
               ?error_schema:_ () ->
            match response_schema with
            | Some "sync/pull" ->
                Db_worker_effect.pure (Wire.Map [ kw "t", Wire.Int 77 ])
            | Some "sync/snapshot-download" ->
                Db_worker_effect.pure
                  (Wire.Map
                     [ kw "t", Wire.Int 77
                     ; kw "url", Wire.String "https://snapshot.example.test" ])
            | _ ->
                Db_worker_effect.error
                  (Dispatcher.Exn_info
                     ("unexpected schema", [])));
      (* one framed row [1 "content" nil], then a stream failure *)
      let row_payload =
        Transit_codec.to_string
          (Wire.Array [ Wire.Array [ Wire.Int 1; Wire.String "content"
                                   ; Wire.Nil ] ])
      in
      let len = String.length row_payload in
      let frame = Bytes.create (4 + len) in
      Bytes.set frame 0 (Char.chr (len lsr 24 land 0xff));
      Bytes.set frame 1 (Char.chr (len lsr 16 land 0xff));
      Bytes.set frame 2 (Char.chr (len lsr 8 land 0xff));
      Bytes.set frame 3 (Char.chr (len land 0xff));
      Bytes.blit_string row_payload 0 frame 4 len;
      let chunk_sent = ref false in
      Sync_deps.http_send_stream :=
        Some
          (fun _req on_response ->
             on_response 200 [ "x-snapshot-t", "77" ] (fun () ->
                 if !chunk_sent then
                   Db_worker_effect.error
                     (Failure "stream failed")
                 else begin
                   chunk_sent := true;
                   Db_worker_effect.pure (Some (Bytes.to_string frame))
                 end));
      let err =
        await_error
          (Sync_download.download_graph_by_id repo graph_id false)
      in
      let msg =
        match err with
        | Dispatcher.Exn_info (m, _) -> m
        | e -> Printexc.to_string e
      in
      check "download failed with db-sync error"
        (msg = "db-sync download failed");
      check "import state cleared on failure"
        (!Sync_download.import_state = None);
      check "rows file removed on failure"
        (not (Sys.file_exists (Sync_download.import_rows_path repo))))

let test_fresh_download_releases_target_ownership () =
  with_repo_env (fun () ->
      let repo = "fresh-download-handoff" in
      let graph_id = "fresh-download-graph" in
      let block_id = "0180a55d-0000-7000-0000-0000000000aa" in
      let snapshot = Db_test_util.create_conn_bare () in
      ignore (transact_conn snapshot
        (Sqlite_create_graph.initial_tx_data ~db:(Conn.db snapshot)
           ~config_content:Templates.config_edn ()));
      ignore (transact_conn snapshot
        [ Add (Temp_id "block", "block/uuid", Uuid block_id)
        ; Add (Temp_id "block", "block/title", String "Handoff block") ]);
      let snapshot_rows =
        List.map
          (function
            | Wire.Array [ addr; content ] -> Wire.Array [ addr; content; Wire.Nil ]
            | row -> row)
          (kvs_wire_rows_of_conn snapshot)
      in
      let payload = Db_sync_snapshot.encode_rows (Wire.Array snapshot_rows) in
      let header = Bytes.create 4 in
      Bytes.set_int32_be header 0 (Int32.of_int (String.length payload));
      Worker_state.set_db_sync_config
        (Wire.Map [ kw "http-base", Wire.String "https://sync.example.test" ]);
      Worker_state.merge_state (Wire.Map [ kw "auth/id-token", Wire.String "test-token" ]);
      Sync_deps.fetch_json :=
        Some (fun _ ?meth:_ ?headers:_ ?body:_ ?response_schema:_ ?error_schema:_ () ->
          Db_worker_effect.pure (Wire.Map
            [ kw "t", Wire.Int 8; kw "url", Wire.String "https://sync.example.test/snapshot" ]));
      Sync_deps.http_send_stream :=
        Some (fun _ on_response ->
          let unread = ref (Some (Bytes.to_string header ^ payload)) in
          on_response 200
            [ "x-snapshot-t", "8"
            ; "x-snapshot-row-count", string_of_int (List.length snapshot_rows) ]
            (fun () ->
               let chunk = !unread in
               unread := None;
               Db_worker_effect.pure chunk));
      ignore (await (Sync_download.download_graph_by_id ~fresh:true repo graph_id false));
      check "fresh download releases target ownership"
        (Worker_state.datascript_conn repo = None
         && Worker_state.sqlite_conn repo = None
         && not (Sync_state.has_client_ops_conn repo));
      check "fresh download leaves durable graph storage"
        (await (Sqlite.db_exists ~repo));
      ignore
        (invoke "thread-api/create-or-open-db"
           [ Wire.String repo
           ; Wire.Map [ kw "close-other-db?", Wire.Bool false ] ]);
      let conn = Option.get (Worker_state.datascript_conn repo) in
      let title =
        Option.bind (entity (Conn.db conn) (Lookup_ref ("block/uuid", Uuid block_id)))
          (fun block -> Ldb.string_value block "block/title")
      in
      check "a new owner can reopen the downloaded graph"
        (title = Some "Handoff block"))

let test_snapshot_candidate_does_not_schedule_wal_checkpoint () =
  let with_temp_db f =
    let db = await (Sync_download.create_import_rows_db "snapshot-checkpoint") in
    Fun.protect ~finally:(fun () -> Sqlite.close db) (fun () -> f db)
  in
  with_checkpoint_timers (fun timers ->
    with_temp_db (fun rows ->
      let snapshot = Db_test_util.create_conn_bare () in
      ignore (transact_conn snapshot
        (Sqlite_create_graph.initial_tx_data ~db:(Conn.db snapshot)
           ~config_content:Templates.config_edn ()));
      ignore (Datascript.store ~storage:(Graph_store.storage rows) (Conn.db snapshot));
      with_temp_db (fun candidate ->
        ignore (await (Sync_download.build_downloaded_graph
          "0180a55d-0000-7000-0000-0000000000aa" false Wire.Nil rows candidate))));
    check "temporary snapshot has no idle checkpoint" (!timers = []))

let test_snapshot_candidate_repairs_schema () =
  let with_temp_db f =
    let db = await (Sync_download.create_import_rows_db "snapshot-schema-repair") in
    Fun.protect ~finally:(fun () -> Sqlite.close db) (fun () -> f db)
  in
  with_temp_db (fun rows ->
      (* Legacy snapshots can carry schema datoms that contradict the
         canonical schema; new imports must repair them before install. *)
      store_legacy_closed_value_schema_snapshot rows;
      with_temp_db (fun candidate ->
          let downloaded =
            await
              (Sync_download.build_downloaded_graph
                 "0180a55d-0000-7000-0000-0000000000aa" false Wire.Nil rows candidate)
          in
          let cardinality = closed_value_cardinality downloaded in
          if cardinality <> Some (Keyword "db.cardinality/many") then
            Alcotest.fail "snapshot candidate keeps a non-canonical cardinality"))

let test_redownload_preserves_existing_graph failure () =
  with_repo_env (fun () ->
      let interrupted = failure = `Interrupted in
      let encrypted = failure = `Decrypt in
      let target_taken_during_open = failure = `Fresh_target in
      let repo = "interrupted-redownload" in
      let download_repo = if target_taken_during_open then "racing-download" else repo in
      let graph_id = "719a5d15-a215-4d20-a012-f932a02e7e1b" in
      let page_uuid = "0180a55d-0000-7000-0000-000000000001" in
      let tx_id = "0180a55d-0000-7000-0000-000000000002" in
      ignore (invoke "thread-api/create-or-open-db" [ Wire.String repo ]);
      let conn = Option.get (Worker_state.datascript_conn repo) in
      let open Datascript in
      ignore (transact_conn conn
        [ Add (Temp_id "retained", "block/uuid", Uuid page_uuid)
        ; Add (Temp_id "retained", "block/name", String "retained")
        ; Add (Temp_id "retained", "block/title", String "Offline title") ]);
      Sync_client_op.update_local_tx repo 9;
      let offline_edit =
        Wire.Array
          [ Wire.Array [ kw "db/add"; Wire.Array [ kw "block/uuid"; Wire.Uuid page_uuid ]
                       ; kw "block/title"; Wire.String "Offline title" ] ]
      in
      let enqueue_edit tx_id tx_data =
        ignore (Sync_client_op.upsert_local_tx_entry repo ~tx_id
          ~outliner_op:None ~undo_redo:None ~forward_outliner_ops:[]
          ~inferred_outliner_ops:false
          ~normalized_tx_data:tx_data
          ~reversed_tx_data:(Wire.Array []) ())
      in
      enqueue_edit tx_id offline_edit;
      let check_offline_edit () =
        check "reopen preserves the offline outbox"
          (List.mem tx_id (Sync_client_op.get_pending_local_tx_ids repo ())
           && Option.map (fun (entry : Sync_client_op.local_tx_entry) -> entry.tx)
                (Sync_client_op.get_local_tx_entry repo tx_id) = Some offline_edit)
      in
      let checksum = Db_sync_checksum.recompute_checksum (Conn.db conn) in
      Sync_client_op.update_local_checksum repo checksum (Conn.db conn).max_tx;
      Worker_state.set_db_sync_config
        (Wire.Map [ kw "http-base", Wire.String "https://sync.example.test" ]);
      Sync_deps.fetch_json :=
        Some (fun _ ?meth:_ ?headers:_ ?body:_ ?response_schema:_ ?error_schema:_ () ->
          Db_worker_effect.pure (Wire.Map
            [ kw "t", Wire.Int 10; kw "url", Wire.String "https://sync.example.test/snapshot" ]));
      let frame rows =
        let payload = Db_sync_snapshot.encode_rows (Wire.Array rows) in
        let header = Bytes.create 4 in
        Bytes.set_int32_be header 0 (Int32.of_int (String.length payload));
        Db_worker_effect.pure (Some (Bytes.to_string header ^ payload))
      in
      let received = ref 0 and eof = ref false in
      let replacement_checksum = ref None in
      let snapshot_rows =
        if interrupted || failure = `Zero_rows then []
        else begin
          let snapshot = Db_test_util.create_conn_bare () in
          ignore (transact_conn snapshot
            (Sqlite_create_graph.initial_tx_data ~db:(Conn.db snapshot)
               ~config_content:Templates.config_edn ()));
          let blocks = if encrypted then 3500 else 1 in
          let datoms =
            List.init blocks (fun i ->
                let block = Temp_id (string_of_int i) in
                [ Add (block, "block/uuid", Uuid (Printf.sprintf "0180a55d-0000-7000-0001-%012x" i))
                ; Add (block, "block/title", String "Snapshot block")
                ; Add (block, "block/name", String (Printf.sprintf "snapshot-%d" i)) ])
            |> List.concat
          in
          ignore (transact_conn snapshot datoms);
          replacement_checksum := Some (Db_sync_checksum.recompute_checksum (Conn.db snapshot));
          List.filter_map (function
              | Wire.Array (Wire.Int 0 :: _) when failure = `Missing_root -> None
              | Wire.Array [ addr; content ] -> Some (Wire.Array [ addr; content; Wire.Nil ])
              | row -> Some row) (kvs_wire_rows_of_conn snapshot)
        end
      in
      let expected_rows = if interrupted then 25001 else List.length snapshot_rows in
      Sync_deps.http_send_stream :=
        Some (fun _ on_response ->
          let count_header = [ "x-snapshot-row-count", string_of_int expected_rows ] in
          let headers = if failure = `Missing_position then count_header
            else ("x-snapshot-t", "11") :: count_header in
          on_response 200 headers
            (fun () ->
              let finish () =
                eof := true;
                Db_worker_effect.pure None
              in
              if not interrupted then
                if !received = expected_rows then finish ()
                else begin
                  received := expected_rows;
                  frame snapshot_rows
                end
              else if !received = 25000 then finish ()
              else
                let rows = List.init 500 (fun i ->
                    Wire.Array [ Wire.Int (!received + i); Wire.String "content"; Wire.Nil ]) in
                received := !received + 500;
                frame rows));
      let decrypted_batches = ref 0 in
      Sync_deps.fetch_graph_aes_key_for_download :=
        Some (fun _ _ -> Db_worker_effect.pure (Wire.String "key"));
      Sync_deps.decrypt_snapshot_datoms_batch :=
        Some (fun _ datoms ->
          incr decrypted_batches;
          if !decrypted_batches = 1 then Db_worker_effect.pure datoms
          else Db_worker_effect.error (Failure "snapshot decryption failed"));
      (if failure = `Install then begin
         let db = Option.get (Worker_state.sqlite_conn repo) in
         Sqlite.exec db ~bind:[||]
           ~sql:{|create trigger reject_snapshot_replace before insert on kvs
                 begin select raise(abort, 'snapshot replacement failed'); end|}
       end);
      (if failure = `Client_ops then
         Sqlite.exec (Sync_state.client_ops_conn repo) ~bind:[||]
           ~sql:{|create trigger reject_snapshot_cursor before delete on sync_meta
                 begin select raise(abort, 'snapshot cursor reset failed'); end|});
      let previous_token = Option.value (Worker_state.state_get "auth/id-token") ~default:Wire.Nil in
      Worker_state.merge_state (Wire.Map [ kw "auth/id-token", Wire.String "test-token" ]);
      let open_snapshot = !Sync_deps.open_snapshot in
      let unlink_db = !Sync_deps.unlink_db in
      let cleanup_attempted = ref false in
      let error =
        Fun.protect
          (fun () ->
             if target_taken_during_open then begin
               (* Preflight sees a free name. Opening finds the existing graph. *)
               Sync_deps.open_snapshot := Option.map (fun open_ _ install -> open_ repo install) open_snapshot;
               Sync_deps.unlink_db := Some (fun _ ->
                   cleanup_attempted := true;
                   Db_worker_effect.pure ())
             end;
             await_error (Sync_download.download_graph_by_id ~fresh:target_taken_during_open
                            download_repo graph_id encrypted))
          ~finally:(fun () ->
             Sync_deps.open_snapshot := open_snapshot;
             Sync_deps.unlink_db := unlink_db;
             Worker_state.merge_state (Wire.Map [ kw "auth/id-token", previous_token ]))
      in
      check "only streams with a journal position are read" (!eof = (failure <> `Missing_position));
      let message = Wire.get "error-message" (Sync_util.ex_data error) in
      (match failure with
       | `Interrupted ->
           check "one full staging batch arrived before EOF"
             (!received = 25000 && message = Some (Wire.String "snapshot stream row count mismatch"))
       | `Decrypt ->
           check "decryption failed after the first batch was materialized"
             (!decrypted_batches = 2 && !received = expected_rows
              && message = Some (Wire.String "snapshot decryption failed"))
       | `Missing_root | `Zero_rows ->
           check "a complete response still needs a DataScript root"
             (!received = expected_rows
              && message = Some (Wire.String "snapshot is missing its DataScript root"))
       | `Missing_position ->
           check "a valid snapshot needs its own position"
             (message = Some (Wire.String "missing snapshot stream journal position"));
       | `Fresh_target ->
           check "opening an occupied target returns a conflict without deleting it"
             (Wire.get "code" (Sync_util.ex_data error) = Some (kw "graph-download-target-exists")
              && not !cleanup_attempted)
       | `Install ->
           check "SQLite rejected the graph replacement"
             (Wire.get "stage" (Sync_util.ex_data error) = Some (Wire.String "install-snapshot")
              && match message with
              | Some (Wire.String s) -> Graph_dir.contains_substring s "CONSTRAINT"
              | _ -> false);
           check "the original graph is available without a manual reopen"
             (Option.exists (fun live -> Db_sync_checksum.recompute_checksum (Conn.db live) = checksum)
                (Worker_state.datascript_conn repo));
           Sqlite.exec (Option.get (Worker_state.sqlite_conn repo))
             ~sql:"drop trigger reject_snapshot_replace" ~bind:[||]
       | `Client_ops ->
           check "failed recovery never exposes the new graph with the old cursor"
             (Worker_state.datascript_conn repo = None);
           check "failed recovery rolls back the outbox and cursor reset"
             (Sync_client_op.get_local_tx repo = Some 9);
           check_offline_edit ());
      let reopen () =
        ignore (invoke "thread-api/close-db" [ Wire.String repo ]);
        ignore (invoke "thread-api/create-or-open-db" [ Wire.String repo ])
      in
      if failure = `Client_ops then begin
        Sqlite.exec (Sync_state.client_ops_conn repo) ~sql:"drop trigger reject_snapshot_cursor" ~bind:[||];
        reopen ();
        let db = Conn.db (Option.get (Sync_state.confirmed_conn repo)) in
        check "recovery opens the complete replacement at its snapshot cursor"
          (Some (Db_sync_checksum.recompute_checksum db) = !replacement_checksum
           && Sync_client_op.get_local_tx repo = Some 11);
        check "recovery completes the old outbox reset"
          (Sync_client_op.get_local_tx_entry repo tx_id = None);
        let graph_sqlite = Option.get (Worker_state.sqlite_conn repo) in
        let generation = Sync_client_op.journal_generation repo in
        check "recovery anchors the cursor to the installed SQLite graph"
          (Sync_journal_store.checkpoint graph_sqlite ~graph_id ~generation = Some 11);
        let new_tx_id = "0180a55d-0000-7000-0000-000000000003" in
        enqueue_edit new_tx_id
          (Wire.Array [ Wire.Array [ kw "db/add"
                        ; Wire.Array [ kw "block/uuid"; Wire.Uuid "0180a55d-0000-7000-0001-000000000000" ]
                        ; kw "block/title"; Wire.String "New offline edit" ] ]);
        Sync_journal_store.mark_snapshot_install graph_sqlite ~graph_id ~generation ~t:11;
        reopen ();
        check "replaying the install marker keeps the new outbox"
          (List.mem new_tx_id (Sync_client_op.get_pending_local_tx_ids repo ()))
      end else begin
        reopen ();
        let db = Conn.db (Option.get (Worker_state.datascript_conn repo)) in
        check "reopen preserves the existing graph"
          (Db_sync_checksum.recompute_checksum db = checksum);
        check "the snapshot never advances the existing cursor"
          (Sync_client_op.get_local_tx repo = Some 9);
        check_offline_edit ();
        check "reopen preserves the checksum checkpoint"
          (Sync_client_op.get_local_checksum repo = Some checksum)
      end)

let test_repair_preserves_unsent_edits ?(trigger = `Manual) ?(snapshot_position = 3)
    ?(concurrent_change = false) ~encrypted ~fail_client_ops () =
  with_repo_env (fun () ->
      let repo = "snapshot-repair-" ^ Uuid_gen.uuid () in
      let graph_id = Uuid_gen.uuid () in
      let settled_page = Uuid_gen.uuid () and queued_page = Uuid_gen.uuid () in
      let tail_page = Uuid_gen.uuid () in
      let accepted_id = Uuid_gen.uuid () and queued_id = Uuid_gen.uuid () in
      let split_id = Uuid_gen.uuid () in
      let open Datascript in
      let open_graph () = ignore (invoke "thread-api/create-or-open-db" [ Wire.String repo ]) in
      open_graph ();
      let conn = Option.get (Worker_state.datascript_conn repo) in
      let base_blocks = Printf.sprintf
        {|[{:db/id "page" :block/uuid #uuid "%s" :block/name "repair" :block/title "Repair"
             :block/created-at 1 :block/updated-at 1}
            {:block/uuid #uuid "%s" :block/title "Initial" :block/page "page" :block/parent "page"
             :block/order "a0" :block/created-at 1 :block/updated-at 1}
            {:block/uuid #uuid "%s" :block/title "Other" :block/page "page" :block/parent "page"
             :block/order "a1" :block/created-at 1 :block/updated-at 1}
            {:block/uuid #uuid "%s" :block/title "Split" :block/page "page" :block/parent "page"
             :block/order "a2" :block/created-at 1 :block/updated-at 1}]|}
        (Uuid_gen.uuid ()) settled_page queued_page tail_page in
      ignore (transact_conn_string conn base_blocks);
      Sync_download.set_graph_sync_metadata conn graph_id encrypted;
      ignore (Sync_client_op.mark_pending_txs_false repo (Sync_client_op.get_pending_local_tx_ids repo ()));
      Sync_client_op.update_graph_uuid repo (Some graph_id);
      Sync_client_op.update_local_tx repo 1;
      Sync_replay.split_off_server_if_remote repo;
      let edit uuid attr value =
        Wire.Array [ kw "db/add"; Wire.Array [ kw "block/uuid"; Wire.Uuid uuid ]; kw attr; Wire.String value ]
      in
      let enqueue id items =
        ignore (Sync_client_op.upsert_local_tx_entry repo ~tx_id:id ~outliner_op:None ~undo_redo:None
          ~forward_outliner_ops:[] ~inferred_outliner_ops:false
          ~normalized_tx_data:(Wire.Array items) ~reversed_tx_data:(Wire.Array []) ())
      in
      let fragment = edit tail_page "block/title" "Committed fragment" in
      let remaining = edit tail_page "block/order" "a3" in
      enqueue accepted_id [ edit settled_page "block/title" "Accepted with lost reply" ];
      enqueue queued_id [ edit queued_page "block/title" "Still offline" ];
      enqueue split_id [ fragment; remaining ];
      let fragment_id = Sync_client_op.register_upload_fragment repo ~parent_id:split_id ~sent_after:1 [ fragment ] in
      Sync_replay.rebuild_display repo ~jump_tx_data:[];
      let candidate = Db_test_util.create_conn_bare () in
      ignore (transact_conn candidate
        (Sqlite_create_graph.initial_tx_data ~db:(Conn.db candidate) ~config_content:Templates.config_edn ()));
      ignore (transact_conn_string candidate base_blocks);
      Sync_download.set_graph_sync_metadata candidate graph_id encrypted;
      let key = Wire.Binary (String.make 32 'k') in
      let snapshot_title title =
        String (if encrypted then await (Sync_crypt.encrypt_text_value_impl key title) else title) in
      ignore (transact_conn candidate
        [ Add (Lookup_ref ("block/uuid", Uuid settled_page), "block/title", snapshot_title "Newer server edit")
        ; Add (Lookup_ref ("block/uuid", Uuid settled_page), "block/order", String "a4")
        ; Add (Lookup_ref ("block/uuid", Uuid tail_page), "block/title", snapshot_title "After the fragment") ]);
      let digest = Db_sync_checksum.recompute_checksum (Conn.db candidate) in
      let rows =
        kvs_wire_rows_of_conn candidate
        |> List.map (function
             | Wire.Array [ addr; content ] -> Wire.Array [ addr; content; Wire.Nil ]
             | row -> row)
      in
      let payload = Db_sync_snapshot.encode_rows (Wire.Array rows) in
      let header = Bytes.create 4 in
      Bytes.set_int32_be header 0 (Int32.of_int (String.length payload));
      let frame = Bytes.to_string header ^ payload in
      let base = "https://sync.example.test" in
      Worker_state.set_db_sync_config (Wire.kw_map [ "http-base", Wire.String base ]);
      let receipt_requests = ref 0 in
      let snapshot_requests = ref 0 in
      Sync_deps.fetch_json := Some (fun url ?meth:_ ?headers:_ ?body:_ ?response_schema:_ ?error_schema:_ () ->
          if url = base ^ "/sync/" ^ graph_id ^ "/snapshot/download" then
            Db_worker_effect.pure (Wire.kw_map [ "t", Wire.Int 2; "url", Wire.String (base ^ "/fixture") ])
          else if url = base ^ "/sync/" ^ graph_id ^ "/checksum/verify" then
            Db_worker_effect.pure (Wire.kw_map [ "t", Wire.Int 1; "checksum", Wire.String digest ])
          else begin
            incr receipt_requests;
            let expected = List.sort_uniq String.compare [ accepted_id; queued_id; split_id; fragment_id ] in
            Alcotest.(check string) "receipt request uses the stream position and known pending IDs"
              (base ^ "/sync/" ^ graph_id ^ "/tx/receipts?through=3"
                 ^ String.concat "" (List.map (fun id -> "&tx-id=" ^ id) expected)) url;
            let receipt id = Wire.kw_map [ "tx-id", Wire.String id; "t", Wire.Int 2 ] in
            Db_worker_effect.pure (Wire.kw_map [ "through", Wire.Int 3
              ; "receipts", Wire.Array [ receipt accepted_id; receipt fragment_id ] ])
          end);
      Sync_deps.http_send_stream := Some (fun _ on_response ->
          incr snapshot_requests;
          let first_snapshot = !snapshot_requests = 1 in
          if trigger = `Journal then
            check "the failed pull's deadline has ended before the repair stream"
              (Option.exists (fun client -> Sync_state.pending_pull_since client = None)
                 !Sync_state.db_sync_client);
          let next = ref (Some frame) in
          on_response 200 [ "x-snapshot-t", string_of_int snapshot_position; "x-snapshot-checksum", digest;
                            "x-snapshot-row-count", string_of_int (List.length rows) ]
            (fun () ->
               let chunk = !next in
               next := None;
               if concurrent_change && first_snapshot && chunk <> None then
                 Sync_client_op.update_local_tx repo 2;
               Db_worker_effect.pure chunk));
      Sync_deps.fetch_graph_aes_key_for_download := Some (fun _ _ -> Db_worker_effect.pure key);
      let before_token = Option.value (Worker_state.state_get "auth/id-token") ~default:Wire.Nil in
      Worker_state.merge_state (Wire.kw_map [ "auth/id-token", Wire.String "test-token" ]);
      Fun.protect ~finally:(fun () -> Worker_state.merge_state (Wire.kw_map [ "auth/id-token", before_token ]))
        (fun () ->
           let repair () = Dispatcher.invoke "thread-api/db-sync-repair-graph" [ Wire.String repo ] in
           if fail_client_ops then begin
             let ops () = Sync_client_op.store repo in
             Sqlite.exec (ops ()) ~bind:[||]
               ~sql:{|create trigger repair_failed before update of pending on client_ops
                      begin select raise(abort, 'snapshot repair interrupted'); end|};
             let error = await_error (repair ()) in
             check "the repair fails after graph installation at the client-ops write"
               (Wire.get "stage" (Sync_util.ex_data error) = Some (Wire.String "install-snapshot"));
             check "failed outbox commit leaves the old cursor and all pending entries"
               (Sync_client_op.get_local_tx repo = Some 1
                && List.length (Sync_client_op.get_pending_local_tx_ids repo ()) = 3);
             Sqlite.exec (ops ()) ~bind:[||] ~sql:"drop trigger repair_failed";
             open_graph ()
           end else if trigger <> `Manual then begin
             if trigger = `Upload then begin
               Endpoint_lifecycle.close_db_aux repo;
               open_graph ()
             end;
             let announced_download = ref false in
             Broadcast.set_post_fn (fun ~kind ~payload ->
                 if kind = "rtc-log" then
                   match Transit_codec.of_string payload with
                   | Wire.Array [ _; entry ] when Wire.get "type" entry = Some (kw "rtc.log/download") ->
                       announced_download := true
                   | _ -> ());
             let client = Sync_state.new_client repo in
             client.graph_id <- Some graph_id;
             client.ws <- Some (Sync_state.fake_ws ~ready_state:1
               ~on_send:(fun message -> Alcotest.fail ("unexpected socket send: " ^ message))
               ~on_close:(fun () -> ()) ());
             let previous_client = !Sync_state.db_sync_client in
             let previous_key = !Sync_deps.ensure_graph_aes_key in
             let retry_timers = ref [] in
             if concurrent_change then
               Native_test_hooks.install_timers
                 ~set_timeout:(fun ms callback ->
                   retry_timers := (ms, callback) :: !retry_timers;
                   { Native_test_hooks.cancelled = false })
                 ~set_interval:(fun _ _ -> { Native_test_hooks.cancelled = false });
             Fun.protect ~finally:(fun () ->
                 if concurrent_change then Native_test_hooks.restore_timers ();
                 Sync_state.db_sync_client := previous_client;
                 Sync_deps.ensure_graph_aes_key := previous_key)
               (fun () ->
                  Sync_state.db_sync_client := Some client;
                  let message =
                    match trigger with
                    | `Upload ->
                        Wire.kw_map [ "type", Wire.String "hello"; "t", Wire.Int 1;
                                      "checksum", Wire.String digest ]
                    | `Journal ->
                        Sync_state.note_journal_request client (Pull 1);
                        let confirmed = Option.get (Sync_state.server_conn repo) in
                        let target = Option.get (entity (Conn.db confirmed)
                          (Lookup_ref ("block/uuid", Uuid settled_page))) in
                        ignore (Db_tx.transact confirmed (Outliner_recycle.recycle_blocks_tx_data
                          (Conn.db confirmed) [ target ] ~now_ms:(Time.epoch_ms 1L) ()));
                        check "the legacy purge removes the block from the confirmed graph"
                          (Outliner_recycle.gc confirmed ());
                        Sync_deps.ensure_graph_aes_key := Some (fun _ _ ->
                            Db_worker_effect.pure (if encrypted then key else Wire.Nil));
                        let tx = Wire.Array [ Wire.Array
                          [ kw "db/add"; Wire.Array [ kw "block/uuid"; Wire.Uuid settled_page ];
                            kw "block/title"; Wire.String "Newer server edit"; Wire.Int 536870913 ] ] in
                        let tx = if encrypted then await (Sync_crypt.encrypt_tx_data key tx) else tx in
                        let row = Wire.kw_map [ "t", Wire.Int 2;
                            "tx", Wire.String (Transit_codec.to_string tx) ] in
                        Wire.kw_map [ "type", Wire.String "pull/ok"; "t", Wire.Int 2;
                                      "head-t", Wire.Int 3; "txs", Wire.Array [ row ] ]
                    | `Manual -> assert false
                  in
                  await (Sync_handle_message.handle_message_effect repo client
                    (Json_codec.encode message));
                  await !(client.send_queue);
                  if concurrent_change then begin
                    check "the first repair is interrupted by the concurrent cursor change"
                      (!snapshot_requests = 1);
                    match !retry_timers with
                    | (_, retry) :: _ ->
                        retry ();
                        check "the retry downloads against the changed graph basis"
                          (!snapshot_requests = 2)
                    | [] -> Alcotest.fail "missing snapshot repair retry timer"
                  end);
             check "sync repair does not announce a separate graph download" (not !announced_download)
           end else ignore (await (repair ()));
           let reopen () = Endpoint_lifecycle.close_db_aux repo; open_graph () in
           let assert_repaired () =
             let display = Option.get (Worker_state.datascript_conn repo) in
             let confirmed = Option.get (Sync_state.confirmed_conn repo) in
             let title graph uuid =
               Option.bind (entity (Conn.db graph) (Lookup_ref ("block/uuid", Uuid uuid)))
                 (fun block -> Ldb.string_value block "block/title") in
             check "the displayed graph keeps the newer server edit and the unsent local edit"
               (title display settled_page = Some "Newer server edit"
                && title display queued_page = Some "Still offline"
                && title display tail_page = Some "After the fragment");
             let tail = Option.get (entity (Conn.db display) (Lookup_ref ("block/uuid", Uuid tail_page))) in
             check "the unaccepted fragment remainder is still displayed"
               (Ldb.string_value tail "block/order" = Some "a3");
             check "only the accepted full upload leaves the outbox"
               (List.sort String.compare (Sync_client_op.get_pending_local_tx_ids repo ())
                = List.sort String.compare [ queued_id; split_id ]);
             check "the accepted chunk stays confirmed across repair"
               (Hashtbl.find_opt (Sync_client_op.acknowledged_upload_fragments repo).by_parent split_id
                = Some [ [ fragment ] ]);
             check "the snapshot cursor and checksum agree with the confirmed graph"
               (Sync_client_op.get_local_tx repo = Some 3
                && Sync_client_op.get_local_checksum repo = Some digest
                && Db_sync_checksum.recompute_checksum (Conn.db confirmed) = digest)
           in
           if snapshot_position = 1 then begin
             check "an older snapshot does not replace the confirmed graph"
               (Option.exists (fun live -> entity (Conn.db live)
                  (Lookup_ref ("block/uuid", Uuid settled_page)) = None) (Sync_state.server_conn repo));
             check "an older snapshot leaves the cursor and outbox in place"
               (Sync_client_op.get_local_tx repo = Some 1
                && List.length (Sync_client_op.get_pending_local_tx_ids repo ()) = 3);
             check "the older snapshot is fetched but its receipts are not"
               (!snapshot_requests = 1 && !receipt_requests = 0)
           end else begin
             assert_repaired ();
             reopen ();
             assert_repaired ();
             check "reopen finishes from the durable receipt record" (!receipt_requests = 1)
           end))

let test_redownload_ignores_inflight_journal ~before_commit () =
  with_repo_env (fun () ->
      let repo = if before_commit then "redownload-decrypting" else "redownload-hydrating" in
      let graph_id = "719a5d15-a215-4d20-a012-f932a02e7e1b" in
      let block_id = "0180a55d-0000-7000-0000-000000000002" in
      let open Datascript in
      let snapshot = Db_test_util.create_conn_bare () in
      ignore (transact_conn snapshot
        (Sqlite_create_graph.initial_tx_data ~db:(Conn.db snapshot) ~config_content:Templates.config_edn ()));
      ignore (transact_conn_string snapshot
        "[{:db/id \"page\" :block/uuid #uuid \"0180a55d-0000-7000-0000-000000000001\"
           :block/name \"journal test\" :block/title \"Journal Test\"
           :block/created-at 1 :block/updated-at 1}
          {:block/uuid #uuid \"0180a55d-0000-7000-0000-000000000002\"
           :block/title \"Snapshot title\" :block/page \"page\" :block/parent \"page\" :block/order \"a0\"
           :block/created-at 1 :block/updated-at 1}]");
      let rows =
        kvs_wire_rows_of_conn snapshot
        |> List.map (function
             | Wire.Array [ addr; content ] -> Wire.Array [ addr; content; Wire.Nil ]
             | row -> row)
      in
      let payload = Db_sync_snapshot.encode_rows (Wire.Array rows) in
      let header = Bytes.create 4 in
      Bytes.set_int32_be header 0 (Int32.of_int (String.length payload));
      Worker_state.set_db_sync_config
        (Wire.Map [ kw "http-base", Wire.String "https://sync.example.test" ]);
      Sync_deps.fetch_json := Some (fun _ ?meth:_ ?headers:_ ?body:_ ?response_schema:_ ?error_schema:_ () ->
          Db_worker_effect.pure (Wire.Map
            [ kw "t", Wire.Int 8; kw "url", Wire.String "https://sync.example.test/snapshot" ]));
      Sync_deps.http_send_stream := Some (fun _ on_response ->
          let unread = ref (Some (Bytes.to_string header ^ payload)) in
          on_response 200 [ "x-snapshot-t", "8"; "x-snapshot-row-count", string_of_int (List.length rows) ]
            (fun () ->
               let chunk = !unread in
               unread := None;
               Db_worker_effect.pure chunk));
      Sync_deps.fetch_graph_aes_key_for_download := Some (fun _ _ -> Db_worker_effect.pure (Wire.String "key"));
      Sync_deps.decrypt_snapshot_datoms_batch := Some (fun _ datoms -> Db_worker_effect.pure datoms);
      let previous_key = !Sync_deps.ensure_graph_aes_key in
      let previous_decrypt = !Sync_deps.decrypt_tx_data in
      let previous_client = !Sync_state.db_sync_client in
      let previous_token = Option.value (Worker_state.state_get "auth/id-token") ~default:Wire.Nil in
      Worker_state.merge_state (Wire.Map [ kw "auth/id-token", Wire.String "test-token" ]);
      Fun.protect
        ~finally:(fun () ->
          Sync_deps.ensure_graph_aes_key := previous_key;
          Sync_deps.decrypt_tx_data := previous_decrypt;
          Sync_state.db_sync_client := previous_client;
          Worker_state.merge_state (Wire.Map [ kw "auth/id-token", previous_token ]))
        (fun () ->
           ignore (await (Sync_download.download_graph_by_id ~fresh:true repo graph_id true));
           ignore
             (invoke "thread-api/create-or-open-db"
                [ Wire.String repo
                ; Wire.Map [ kw "close-other-db?", Wire.Bool false ] ]);
           let checksum () =
             let conn = Option.get (Sync_state.confirmed_conn repo) in
             Db_sync_checksum.recompute_checksum (Conn.db conn)
           in
           let snapshot_checksum = checksum () in
           let client = { (Sync_state.new_client repo) with graph_id = Some graph_id } in
           let old_socket_closed = ref false in
           client.ws <- Some (Sync_state.fake_ws ~ready_state:1 ~on_send:ignore
               ~on_close:(fun () -> old_socket_closed := true) ());
           Sync_state.db_sync_client := Some client;
           let decrypt, finish_decrypt = Db_worker_effect.wait () in
           let hydrate_key, finish_hydration = Db_worker_effect.wait () in
           let key_requests = ref 0 in
           Sync_deps.ensure_graph_aes_key := Some (fun _ _ ->
               incr key_requests;
               if !key_requests = 1 || before_commit then Db_worker_effect.pure (Wire.String "key")
               else hydrate_key);
           Sync_deps.decrypt_tx_data := Some (fun _ data ->
               if before_commit then decrypt else Db_worker_effect.pure data);
           let add attr value =
             Wire.Array [ kw "db/add"; Wire.Array [ kw "block/uuid"; Wire.Uuid block_id ]; kw attr; value ]
           in
           let edits =
             if before_commit then [ add "block/title" (Wire.String "Journal title") ]
             else
               [ add "block/title" (Wire.String "")
               ; add Sync_large_title.large_title_object_attr
                   (Sync_large_title.large_title_object_wire block_id Sync_large_title.large_title_asset_type) ]
           in
           let message = Yojson.Safe.to_string
               (`Assoc [ "type", `String "pull/ok"; "t", `Int 9;
                         "txs", `List [ `Assoc [ "t", `Int 9;
                             "tx", `String (Transit_codec.to_string (Wire.Array edits)) ] ] ]) in
           let replay = Sync_handle_message.handle_message_effect repo client message in
           let pending =
             if before_commit then replay
             else begin
               await replay;
               !(client.asset_queue)
             end
           in
           check "journal replay or title hydration is suspended at the selected IO boundary"
             (Db_worker_effect.is_pending pending
              && !key_requests = (if before_commit then 1 else 2));
           check "only the already-applied journal covers v9"
             (Sync_client_op.get_local_tx repo = Some (if before_commit then 8 else 9));
           ignore (await (Sync_download.download_graph_by_id repo graph_id true));
           check "install closes the socket associated with the previous graph"
             (!old_socket_closed && !Sync_state.db_sync_client = None);
           check "replacement starts with its snapshot checksum and cursor"
             (checksum () = snapshot_checksum && Sync_client_op.get_local_tx repo = Some 8);
           (if before_commit then Db_worker_effect.wakeup finish_decrypt edits
            else Db_worker_effect.wakeup finish_hydration (Wire.String "key"));
           await pending;
           check "retired replay does not record a sync failure" (!(client.last_sync_error) = None);
           check "old journal does not write into the replacement" (checksum () = snapshot_checksum);
           check "old journal does not advance the replacement cursor"
             (Sync_client_op.get_local_tx repo = Some 8);
           ignore (invoke "thread-api/close-db" [ Wire.String repo ]);
           ignore (invoke "thread-api/create-or-open-db" [ Wire.String repo ]);
           check "reopen keeps the replacement journal prefix"
             (checksum () = snapshot_checksum && Sync_client_op.get_local_tx repo = Some 8)))

(* ---------- snapshot / datom batching ---------- *)

(* (deftest snapshot-datoms-in-import-order-puts-schema-before-data-test ...) *)
let test_snapshot_datoms_import_order () =
  let conn = Db_test_util.create_conn_bare () in
  ignore
    (Datascript.transact_conn_string conn
       "[{:db/ident :logseq.kv/schema-version :kv/value {:major 65 :minor 0}}
         {:db/ident :user.test/attr :db/valueType :db.type/string
          :db/cardinality :db.cardinality/one}
         {:db/id 100 :user.test/attr \"hello\"}]");
  let ordered = List.of_seq (Sync_download.snapshot_datoms_in_import_order conn) in
  let idx_where f =
    let rec go i = function
      | [] -> None
      | d :: rest -> if f d then Some i else go (i + 1) rest
    in
    go 0 ordered
  in
  let db = Conn.db conn in
  let attr_eid =
    match Ldb.ent_of_ref db (Datascript.Ident "user.test/attr") with
    | Some e -> e.id
    | None -> -1
  in
  let schema_version_eid =
    match Ldb.ent_of_ref db (Datascript.Ident "logseq.kv/schema-version") with
    | Some e -> e.id
    | None -> -1
  in
  let data_idx = idx_where (fun (d : datom) -> d.e = 100 && d.a = "user.test/attr") in
  let ident_idx = idx_where (fun (d : datom) -> d.e = attr_eid && d.a = "db/ident") in
  let card_idx = idx_where (fun (d : datom) -> d.e = attr_eid && d.a = "db/cardinality") in
  let sv_idx = idx_where (fun (d : datom) -> d.e = schema_version_eid && d.a = "db/ident") in
  check "data datom found" (Option.is_some data_idx);
  check "ident datom found" (Option.is_some ident_idx);
  check "cardinality datom found" (Option.is_some card_idx);
  check "schema-version datom found" (Option.is_some sv_idx);
  check "schema-version before data"
    (Option.get sv_idx < Option.get data_idx);
  check "ident before data"
    (Option.get ident_idx < Option.get data_idx);
  check "cardinality before data"
    (Option.get card_idx < Option.get data_idx)

(* cljs snapshot datom -> wire row for import-datoms-batch *)
let wire_datom e a v tx =
  Wire.Array [ Wire.Int e; Wire.Keyword a; v; Wire.Int tx ]

(* (deftest import-datoms-batch-transacts-all-db-schema-before-data-test ...) *)
let test_import_datoms_batch_schema_before_data () =
  let conn = Db_test_util.create_conn_bare () in
  let attr_eid = 8001 in
  let datoms =
    [ wire_datom attr_eid "db/ident" (Wire.Keyword "user.test/indexed") 1
    ; wire_datom 100 "user.test/indexed" (Wire.String "hello") 1
    ; wire_datom attr_eid "db/valueType" (Wire.Keyword "db.type/string") 1
    ; wire_datom attr_eid "db/cardinality" (Wire.Keyword "db.cardinality/one") 1
    ; wire_datom attr_eid "db/index" (Wire.Bool true) 1 ]
  in
  await (Sync_download.import_datoms_batch conn Wire.Nil false datoms);
  let db = Conn.db conn in
  let n =
    Datascript.datoms db Eavt ()
    |> Seq.filter (fun (d : datom) ->
           d.a = "user.test/indexed" && d.v = String "hello")
    |> List.of_seq |> List.length
  in
  check "user.test/indexed hello transacted" (n = 1)

(* (deftest imported-snapshot-blocks-receive-local-revisions-test ...) *)
let test_imported_snapshot_blocks_local_revisions () =
  let conn = Db_test_util.create_conn_bare () in
  let block_uuid = "11111111-2222-3333-4444-555555555555" in
  let datoms =
    [ wire_datom 100 "block/uuid" (Wire.Uuid block_uuid) 1
    ; wire_datom 100 "block/title" (Wire.String "downloaded") 1
    ; wire_datom 100 "block/tx-id" (Wire.Int 42) 1 ]
  in
  await (Sync_download.import_datoms_batch conn Wire.Nil false datoms);
  let db = Conn.db conn in
  let block =
    match Datascript.entity db (Lookup_ref ("block/uuid", Uuid block_uuid)) with
    | Some e -> e
    | None -> failwith "imported block not found"
  in
  check "block title"
    (Ldb.string_value block "block/title" = Some "downloaded");
  let tx_id =
    match Ldb.value block "block/tx-id" with
    | Some (Int64 n) -> n
    | _ -> -1L
  in
  check "remote tx-id not retained" (not (Int64.equal tx_id 42L));
  check "local tx stamped" (Int64.equal tx_id (Int64.of_int db.max_tx))

(* ---------- export-client-ops-db-binary ---------- *)

(* (deftest thread-api-export-client-ops-db-binary-checkpoints-and-exports-client-ops-file-test ...)
   cljs records wal_checkpoint execs + export-file path attempts; on
   native the checkpoint is asserted via the conn's -wal sidecar and the
   export path by which candidate file's bytes come back. *)
let test_export_client_ops_binary () =
  with_repo_env (fun () ->
      let repo = "test-db-worker-repo" in
      let ops = Sync_state.client_ops_conn repo in
      ignore (Sqlite.exec ops ~sql:"pragma journal_mode=WAL" ~bind:[||]);
      ignore (Sqlite.exec ops ~sql:"create table t (x)" ~bind:[||]);
      ignore (Sqlite.exec ops ~sql:"insert into t values (1)" ~bind:[||]);
      let ops_path = Sync_state.client_ops_path repo in
      check "client-ops wal exists" (Sys.file_exists (ops_path ^ "-wal"));
      ignore (place_client_ops_file repo "db.sqlite");
      let expected = place_client_ops_file repo "client-ops-/db.sqlite" in
      let result =
        invoke "thread-api/export-client-ops-db-binary" [ Wire.String repo ]
      in
      (match result with
       | Wire.Binary data ->
           check "exported bytes match candidate file" (data = expected);
           check "client-ops conn checkpointed" (wal_cleaned ops_path)
       | _ -> check "export returned binary" false))

(* (deftest thread-api-export-client-ops-db-binary-supports-flat-client-ops-filename-test ...) *)
let test_export_client_ops_flat_filename () =
  with_repo_env (fun () ->
      let repo = "test-db-worker-repo" in
      let expected = place_client_ops_file repo "client-ops-db.sqlite" in
      let result =
        invoke "thread-api/export-client-ops-db-binary" [ Wire.String repo ]
      in
      match result with
      | Wire.Binary data ->
          check "flat client-ops-db.sqlite exported" (data = expected)
      | _ -> check "export returned binary" false)

(* (deftest thread-api-export-client-ops-db-binary-supports-normalized-browser-client-ops-path-test ...)
   cljs exercises the "/client-ops-/db.sqlite" pool path; on native the
   leading-slash candidate strips to the same file under db_dir. *)
let test_export_client_ops_normalized_path () =
  with_repo_env (fun () ->
      let repo = "test-db-worker-repo" in
      let expected = place_client_ops_file repo "client-ops-/db.sqlite" in
      let result =
        invoke "thread-api/export-client-ops-db-binary" [ Wire.String repo ]
      in
      match result with
      | Wire.Binary data ->
          check "client-ops-/db.sqlite exported" (data = expected)
      | _ -> check "export returned binary" false)

(* ---------- thread-api registry ---------- *)

(* cljs db-worker-test/expected-db-core-thread-apis — full 128-name set. *)
let expected_db_core_thread_apis =
  [ "thread-api/list-db"; "thread-api/init"; "thread-api/set-db-sync-config"
  ; "thread-api/get-db-sync-config"; "thread-api/get-key-value"
  ; "thread-api/db-sync-status"; "thread-api/db-sync-start"
  ; "thread-api/db-sync-stop"; "thread-api/db-sync-update-presence"
  ; "thread-api/db-sync-request-asset-download"
  ; "thread-api/db-sync-download-missing-assets"
  ; "thread-api/db-sync-grant-graph-access"
  ; "thread-api/db-sync-ensure-user-rsa-keys"
  ; "thread-api/db-sync-list-remote-graphs"
  ; "thread-api/db-sync-upload-graph"
  ; "thread-api/db-sync-create-remote-graph"
  ; "thread-api/db-sync-stop-upload"; "thread-api/db-sync-resume-upload"
  ; "thread-api/db-sync-upload-stopped?"
  ; "thread-api/db-sync-get-all-block-conflicts"
  ; "thread-api/db-sync-clear-block-conflicts"
  ; "thread-api/db-sync-download-graph-by-id"
  ; "thread-api/create-or-open-db"; "thread-api/q"; "thread-api/datoms"
  ; "thread-api/pull"; "thread-api/task-spent-time"; "thread-api/get-blocks"
  ; "thread-api/get-block-refs"; "thread-api/get-block-source"
  ; "thread-api/get-block-parents"; "thread-api/set-context"
  ; "thread-api/transact"; "thread-api/undo-redo-set-pending-editor-info"
  ; "thread-api/undo-redo-record-editor-info"
  ; "thread-api/undo-redo-record-ui-state"; "thread-api/undo-redo-undo"
  ; "thread-api/undo-redo-redo"; "thread-api/undo-redo-clear-history"
  ; "thread-api/undo-redo-get-debug-state"; "thread-api/reset-db"
  ; "thread-api/get-file-content"; "thread-api/get-all-properties"
  ; "thread-api/get-date-scheduled-or-deadlines"
  ; "thread-api/unsafe-unlink-db"; "thread-api/close-db"
  ; "thread-api/db-sync-close-db"; "thread-api/db-sync-invalidate-search-db"
  ; "thread-api/db-sync-rehydrate-large-titles"
  ; "thread-api/db-sync-import-prepare"; "thread-api/db-sync-import-rows-chunk"
  ; "thread-api/db-sync-import-finalize"; "thread-api/release-access-handles"
  ; "thread-api/db-exists"; "thread-api/export-db-binary"; "thread-api/export-zip-snapshot"
  ; "thread-api/import-file-graph"; "thread-api/cancel-import-file-graph"
  ; "thread-api/export-client-ops-db-binary"
  ; "thread-api/backup-db-sqlite"; "thread-api/import-db-binary"
  ; "thread-api/search-blocks"; "thread-api/search-upsert-blocks"
  ; "thread-api/search-delete-blocks"; "thread-api/search-truncate-tables"
  ; "thread-api/search-build-blocks-indice"
  ; "thread-api/search-build-blocks-indice-in-worker"
  ; "thread-api/search-build-pages-indice"; "thread-api/apply-outliner-ops"
  ; "thread-api/sync-app-state"; "thread-api/markdown-mirror-set-enabled"
  ; "thread-api/markdown-mirror-regenerate"
  ; "thread-api/export-get-debug-datoms"
  ; "thread-api/export-get-all-page->content"; "thread-api/validate-db"
  ; "thread-api/recompute-checksum-diagnostics"; "thread-api/export-edn"
  ; "thread-api/validate-export"; "thread-api/import-edn"; "thread-api/import-graph"
  ; "thread-api/get-fsrs-due-card-block-ids"
  ; "thread-api/get-fsrs-card-block-ids"; "thread-api/get-view-data"; "thread-api/get-class-objects"
  ; "thread-api/validate-block-tag"; "thread-api/convert-tag-to-page"
  ; "thread-api/convert-page-to-tag"; "thread-api/set-page-favorite"
  ; "thread-api/reorder-favorites"; "thread-api/get-page-route-info"
  ; "thread-api/query-custom"; "thread-api/query-dsl-query"
  ; "thread-api/query-dsl-custom-query"; "thread-api/get-journal-page-by-day"
  ; "thread-api/get-latest-journals"; "thread-api/page-exists?"
  ; "thread-api/get-case-page"; "thread-api/get-tags-by-name"
  ; "thread-api/resolve-query-inputs"; "thread-api/get-block-parent"
  ; "thread-api/get-block-page-info"; "thread-api/get-block-immediate-children"
  ; "thread-api/get-block-sibling"; "thread-api/get-page-blocks-tree"
  ; "thread-api/get-block-class-default-properties"
  ; "thread-api/get-all-classes"; "thread-api/get-structured-children"
  ; "thread-api/get-class-extends-children-tree"
  ; "thread-api/get-alias-source-page"
  ; "thread-api/get-property-closed-values"
  ; "thread-api/get-first-url-property-value"
  ; "thread-api/get-display-properties"; "thread-api/reorder-display-property"
  ; "thread-api/get-property-values"; "thread-api/get-bidirectional-properties"
  ; "thread-api/get-all-page-titles"
  ; "thread-api/gc-graph"; "thread-api/mobile-logs"
  ; "thread-api/get-graph-uuid"; "thread-api/get-rtc-graph-uuid"
  ; "thread-api/ensure-local-graph-uuid"; "thread-api/cli-list-properties"
  ; "thread-api/cli-list-tags"; "thread-api/cli-list-pages"
  ; "thread-api/cli-list-tasks"; "thread-api/cli-list-nodes"
  ; "thread-api/api-get-page-data"; "thread-api/api-list-properties"
  ; "thread-api/api-list-tags"; "thread-api/api-list-pages"
  ; "thread-api/api-build-upsert-nodes-edn" ]

(* (deftest thread-api-db-core-registers-all-thread-apis-test ...) *)
let test_registers_all_thread_apis () =
  let registered = Dispatcher.registered_names () in
  List.iter
    (fun n ->
       check ("registered " ^ n) (List.mem n registered))
    expected_db_core_thread_apis

let test_validate_export_graph_independent () =
  check "validate-export transport does not require a repo arg"
    (Db_worker_node.repo_error ~method_str:"thread-api/validate-export"
       (Wire.Array [ Wire.Map [] ]) "bound-repo"
     = None);
  let export_conn = Sqlite_export.create_conn () in
  let export_edn =
    Ds_wire.transit_of_value
      (Sqlite_export.build_export (Datascript.db export_conn)
         (Map [ Keyword "export-type", Keyword "graph" ]))
  in
  match invoke "thread-api/validate-export" [ export_edn ] with
  | Wire.Map _ as result ->
      check "validate-export runs without an open graph"
        (Wire.get "error" result = None)
  | _ -> check "validate-export returns a result map" false

(* ---------- db-sync thread-api delegation ---------- *)

(* (deftest thread-api-db-sync-wrappers-delegate-core-ops-test ...)
   cljs rebinds every impl fn and asserts arg forwarding + result
   passthrough. The OCaml endpoints call impls directly, so each endpoint
   is exercised against its real impl: state-observable ops assert their
   effects, crypt ops go through the *_fn refs, and network ops go
   through Sync_deps.fetch_json. *)
let test_db_sync_delegate_core_ops () =
  with_repo_env (fun () ->
      let repo = "graph-a" in
      let graph_id = "remote-graph-id" in
      let calls = ref [] in
      Worker_state.set_datascript_conn repo
        (Db_test_util.create_conn_bare ());
      Worker_state.set_db_sync_config
        (Wire.Map
           [ kw "http-base", Wire.String "https://sync.example.test"
           ; kw "auth-token", Wire.String "tok" ]);
      Sync_crypt.grant_graph_access_fn :=
        (fun r gid email ->
           calls := ("grant-graph-access", r, gid, email) :: !calls;
           Db_worker_effect.pure ());
      Sync_crypt.ensure_user_rsa_keys_fn :=
        (fun opts ->
           calls :=
             ("ensure-user-rsa-keys", "", None, "") :: !calls;
           last_rsa_opts := opts;
           Db_worker_effect.pure (Wire.Map [ kw "ok", Wire.Bool true ]));
      let list_rsa_calls = ref [] in
      Sync_deps.ensure_user_rsa_keys :=
        Some
          (fun opts ->
            list_rsa_calls := opts :: !list_rsa_calls;
            Db_worker_effect.pure Wire.Nil);
      Sync_deps.fetch_json :=
        Some
          (fun _url ?meth:_ ?headers:_ ?body:_ ?response_schema
               ?error_schema:_ () ->
            match response_schema with
            | Some "graphs/list" ->
                Db_worker_effect.pure
                  (Wire.Map
                     [ kw "graphs"
                     , Wire.Array [ Wire.Map [ kw "graph-id", Wire.String "g1" ] ]
                     ; kw "user-rsa-keys-exists?", Wire.Bool false ])
            | _ -> Db_worker_effect.pure (Wire.Map []));
      (* status: conn present -> sync_counts map (cljs forwards the
         db-sync/status result) *)
      (match
         invoke "thread-api/db-sync-status" [ Wire.String repo ]
       with
       | Wire.Map _ -> check "status map" true
       | _ -> check "status map" false);
      (* stop: no client -> nil *)
      check "stop nil"
        (invoke "thread-api/db-sync-stop" [] = Wire.Nil);
      (* update-presence: no client -> nil *)
      check "update-presence nil"
        (invoke "thread-api/db-sync-update-presence"
           [ Wire.String "block-1" ] = Wire.Nil);
      (* request-asset-download: no client -> nil *)
      check "request-asset-download nil"
        (invoke "thread-api/db-sync-request-asset-download"
           [ Wire.String repo; Wire.String "asset-1" ] = Wire.Nil);
      (* download-missing-assets: empty db -> zero counts map *)
      (match
         invoke "thread-api/db-sync-download-missing-assets"
           [ Wire.String repo; Wire.String graph_id ]
       with
       | Wire.Map kvs ->
           check "download-missing-assets total"
             (Wire.get "total" (Wire.Map kvs) = Some (Wire.Int 0))
       | _ -> check "download-missing-assets returned map" false);
      (* grant-graph-access via the fn hook *)
      check "grant-graph-access nil"
        (invoke "thread-api/db-sync-grant-graph-access"
           [ Wire.String repo; Wire.String graph_id
           ; Wire.String "user@example.com" ] = Wire.Nil);
      check "grant-graph-access forwarded args"
        (List.mem
           ("grant-graph-access", repo, Some graph_id, "user@example.com")
           !calls);
      (* ensure-user-rsa-keys via the fn hook, with and without opts *)
      check "ensure-user-rsa-keys returns impl result"
        (invoke "thread-api/db-sync-ensure-user-rsa-keys"
           [ Wire.Map [ kw "force?", Wire.Bool true ] ]
         = Wire.Map [ kw "ok", Wire.Bool true ]);
      check "ensure-user-rsa-keys no-arg forwards nil"
        (invoke "thread-api/db-sync-ensure-user-rsa-keys" []
         = Wire.Map [ kw "ok", Wire.Bool true ]
         && !last_rsa_opts = Wire.Nil);
      (* list-remote-graphs through fetch_json hook; cljs requires an
         auth token, which lives in worker-state/*state *)
      Worker_state.merge_state
        (Wire.Map [ kw "auth/id-token", Wire.String "tok" ]);
      check "list-remote-graphs forwards result"
        (invoke "thread-api/db-sync-list-remote-graphs" []
         = Wire.Array
             [ Wire.Map [ kw "graph-id", Wire.String "g1" ] ]);
      (* frontend.handler.db-based.sync-test expects the remote-graph listing
         flow to repair missing server RSA keys. The OCaml worker owns that
         HTTP flow now, so the same contract belongs inside this endpoint. *)
      (match !list_rsa_calls with
       | [ opts ] ->
           check "list-remote-graphs ensures missing server RSA keys"
             (Wire.get "ensure-server?" opts = Some (Wire.Bool true)
              && Wire.get "server-rsa-keys-exists?" opts = Some (Wire.Bool false))
       | _ -> check "list-remote-graphs ensures missing server RSA keys once" false);
      Worker_state.merge_state
        (Wire.Map [ kw "auth/id-token", Wire.Nil ]);
      (* upload lifecycle: local repo_upload_stopped flag *)
      check "stop-upload nil"
        (invoke "thread-api/db-sync-stop-upload" [ Wire.String repo ]
         = Wire.Nil);
      check "upload-stopped? true after stop"
        (invoke "thread-api/db-sync-upload-stopped?" [ Wire.String repo ]
         = Wire.Bool true);
      check "resume-upload nil"
        (invoke "thread-api/db-sync-resume-upload" [ Wire.String repo ]
         = Wire.Nil);
      check "upload-stopped? false after resume"
        (invoke "thread-api/db-sync-upload-stopped?" [ Wire.String repo ]
         = Wire.Bool false);
      (* clear-block-conflicts: real client-ops db + broadcast *)
      let broadcasts = ref [] in
      Broadcast.set_post_fn (fun ~kind ~payload ->
          broadcasts := (kind, payload) :: !broadcasts);
      ignore
        (invoke "thread-api/db-sync-clear-block-conflicts"
           [ Wire.String repo; Wire.String "block-1" ]);
      check "sync-conflicts-updated broadcast"
        (List.exists
           (fun (kind, payload) ->
              kind = "sync-conflicts-updated"
              && (match Transit_codec.of_string payload with
                  | Wire.Array [ _; data ] ->
                      Wire.get "repo" data = Some (Wire.String repo)
                      && Wire.get "block-uuid" data
                         = Some (Wire.Uuid "block-1")
                      && Wire.get "conflicts" data = Some (Wire.Array [])
                  | _ -> false))
           !broadcasts))

(* (deftest thread-api-db-sync-wrappers-delegate-import-ops-test ...)
   same rebind-mapping: the real endpoints drive prepare-import /
   import-rows-chunk / finalize-import / download-graph-by-id /
   rehydrate-large-titles through the Sync_deps seams. *)
let test_db_sync_delegate_import_ops () =
  with_repo_env (fun () ->
      let repo = "graph-a" in
      let graph_id = "remote-graph-id" in
      let calls = ref [] in
      let conn = Db_test_util.create_conn_bare () in
      wire_import_hooks repo conn calls;
      Sync_deps.rehydrate_large_titles :=
        Some (fun _ _ -> Db_worker_effect.pure ());
      let key_fetches = ref 0 in
      Sync_deps.fetch_graph_aes_key_for_download :=
        Some (fun _ _ ->
            incr key_fetches;
            if !key_fetches > 1 then Db_worker_effect.error (Failure "key service unavailable")
            else Db_worker_effect.pure (Wire.Map [ kw "aes-key", Wire.String "key" ]));
      Sync_deps.decrypt_snapshot_datoms_batch :=
        Some (fun _ ds -> Db_worker_effect.pure ds);
      (* import-prepare -> {:import-id} *)
      let prepared =
        invoke "thread-api/db-sync-import-prepare"
          [ Wire.String repo; Wire.Bool true; Wire.String graph_id
          ; Wire.Bool true ]
      in
      let import_id =
        match Wire.get "import-id" prepared with
        | Some (Wire.String s) -> s
        | _ -> ""
      in
      check "prepare returned import-id" (import_id <> "");
      (* import-rows-chunk -> Bool; rows are real kvs serializations so
         finalize can restore the source conn for replay *)
      let rows = kvs_wire_rows_of_conn (Db_test_util.create_conn ()) in
      check "import-rows-chunk true"
        (invoke "thread-api/db-sync-import-rows-chunk"
           [ Wire.Array rows; Wire.String graph_id; Wire.String import_id ]
         = Wire.Bool true);
      (* import-finalize -> nil *)
      check "import-finalize nil"
        (invoke "thread-api/db-sync-import-finalize"
           [ Wire.String repo; Wire.String graph_id; Wire.Int 77
           ; Wire.String import_id ] = Wire.Nil);
      check "import state cleared after finalize"
        (!Sync_download.import_state = None);
      (* rehydrate-large-titles -> nil (real impl via Sync_deps hook) *)
      check "rehydrate-large-titles nil"
        (invoke "thread-api/db-sync-rehydrate-large-titles"
           [ Wire.String repo; Wire.String graph_id ] = Wire.Nil);
      (* Simulate an edit between fetching metadata and opening the stream. *)
      Worker_state.set_db_sync_config
        (Wire.Map
           [ kw "http-base", Wire.String "https://sync.example.test" ]);
      Sync_deps.fetch_json :=
        Some
          (fun _url ?meth:_ ?headers:_ ?body:_ ?response_schema
               ?error_schema:_ () ->
            match response_schema with
            | Some "sync/pull" ->
                Db_worker_effect.pure (Wire.Map [ kw "t", Wire.Int 77 ])
            | Some "sync/snapshot-download" ->
                Db_worker_effect.pure
                  (Wire.Map
                     [ kw "t", Wire.Int 77
                     ; kw "url", Wire.String "https://snapshot.example.test" ])
            | _ -> Db_worker_effect.pure Wire.Nil);
      let stream_rows =
        List.map
          (function
            | Wire.Array [ addr; content ] -> Wire.Array [ addr; content; Wire.Nil ]
            | row -> row)
          rows
      in
      let sent = ref false in
      Sync_deps.http_send_stream :=
        Some
          (fun _req on_response ->
             on_response 200 [ "X-Snapshot-T", "79" ] (fun () ->
                 if !sent then Db_worker_effect.pure None
                 else begin
                   sent := true;
                   let payload = Db_sync_snapshot.encode_rows (Wire.Array stream_rows) in
                   let frame = Bytes.create 4 in
                   Bytes.set_int32_be frame 0 (Int32.of_int (String.length payload));
                   Db_worker_effect.pure (Some (Bytes.to_string frame ^ payload))
                 end));
      Worker_state.merge_state
        (Wire.Map [ kw "auth/id-token", Wire.String "tok" ]);
      key_fetches := 0;
      (match
         invoke "thread-api/db-sync-download-graph-by-id"
           [ Wire.String repo; Wire.String graph_id; Wire.Bool true ]
       with
       | Wire.Map kvs as w ->
           check "download result map"
             (Wire.get "repo" w = Some (Wire.String repo)
              && Wire.get "graph-id" w = Some (Wire.String graph_id)
              && Wire.get "remote-tx" w = Some (Wire.Int 79)
              && Wire.get "graph-e2ee?" w = Some (Wire.Bool true))
       | _ -> check "download returned map" false);
      check "download persists the stream journal position"
        (Sync_client_op.get_local_tx repo = Some 79);
      check "download reuses the key fetched before streaming" (!key_fetches = 1);
      Worker_state.merge_state
        (Wire.Map [ kw "auth/id-token", Wire.Nil ]))

(* (deftest thread-api-set-and-get-db-sync-config-uses-sanitized-config-test ...)
   cljs redefs non-auth-db-sync-config and records calls; the port asserts
   the same observable contract: stored + returned config is the sanitized
   map (auth fields dropped). *)
let test_db_sync_config_sanitized () =
  with_repo_env (fun () ->
      let input =
        Wire.Map
          [ kw "http-base", Wire.String "https://sync.example.test"
          ; kw "auth-token", Wire.String "secret" ]
      in
      check "set-db-sync-config nil"
        (invoke "thread-api/set-db-sync-config" [ input ] = Wire.Nil);
      let stored = Worker_state.db_sync_config () in
      check "stored config sanitized"
        (Wire.get "auth-token" stored = None
         && Wire.get "http-base" stored
            = Some (Wire.String "https://sync.example.test"));
      let got = invoke "thread-api/get-db-sync-config" [] in
      check "get-db-sync-config returns sanitized"
        (got = stored))

(* (deftest thread-api-release-access-handles-closes-import-state-and-pauses-vfs-test ...)
   cljs asserts close-import-state-for-repo! + pool.pauseVfs; on native
   there is no pool, so the import-state close is the whole assertion. *)
let test_release_access_handles () =
  with_repo_env (fun () ->
      let repo = "test-db-worker-repo" in
      Sync_download.import_state :=
        Some
          { Sync_download.aes_key = Wire.Nil
          ; conn = Db_test_util.create_conn_bare ()
          ; graph_e2ee = false
          ; graph_id = "g"
          ; import_id = "imp-1"
          ; rows_db = None
          ; rows_opening = None
          ; repo
          ; total_datoms = None };
      check "release-access-handles nil"
        (invoke "thread-api/release-access-handles" [ Wire.String repo ]
         = Wire.Nil);
      check "import state closed"
        (!Sync_download.import_state = None))

(* Regression coverage for the node-picker search contract: scoped pickers
   send their class scope through the generic search endpoint instead of
   filtering only the first local window. *)
let test_search_blocks_decodes_node_picker_scope () =
  let decoded =
    Endpoint_search.decode_search_opts
      (Wire.Map
         [ kw "limit", Wire.Int 20
         ; kw "node-picker?", Wire.Bool true
         ; kw "node-class-ids", Wire.Array [ Wire.Int 7; Wire.Int 11 ]
         ; kw "enable-snippet?", Wire.Bool false ])
  in
  check "node picker flag decoded" decoded.Search_index.opt_node_picker;
  check "node class scope decoded"
    (decoded.Search_index.opt_node_class_ids = Some [ 7; 11 ]);
  check "node picker snippet flag decoded"
    (not decoded.Search_index.opt_enable_snippet)


let test_import_normalizes_graph_identity () =
  with_repo_env (fun () ->
      let source = "identity-source" in
      ignore (invoke "thread-api/create-or-open-db" [ Wire.String source ]);
      let source_conn = Option.get (Worker_state.datascript_conn source) in
      ignore
        (Datascript.transact_conn_string source_conn
           "[{:db/ident :logseq.kv/graph-uuid :kv/value #uuid \"22222222-2222-2222-2222-222222222222\"}
             {:db/ident :logseq.kv/graph-local-tx :kv/value 7}
             {:db/ident :logseq.kv/remote-schema-version :kv/value \"1\"}
             {:db/ident :logseq.kv/graph-rtc-e2ee? :kv/value true}
             {:db/ident :logseq.kv/graph-remote? :kv/value true}]");
      let uuid_string = function
        | Some (Uuid u) -> Some u
        | _ -> None
      in
      let local_uuid repo =
        match Worker_state.datascript_conn repo with
        | Some conn -> uuid_string (Ldb.get_graph_local_uuid (Datascript.db conn))
        | None -> None
      in
      let source_uuid = Option.get (local_uuid source) in
      let remote_marker_present repo ident =
        match Worker_state.datascript_conn repo with
        | Some conn ->
            Ldb.ent_of_ref (Datascript.db conn) (Datascript.Ident ident) <> None
        | None -> false
      in
      let remote_markers =
        [ "logseq.kv/graph-uuid"; "logseq.kv/graph-local-tx"
        ; "logseq.kv/remote-schema-version"; "logseq.kv/graph-rtc-e2ee?"
        ; "logseq.kv/graph-remote?" ]
      in
      let no_remote_markers repo =
        not (List.exists (remote_marker_present repo) remote_markers)
      in
      let exported = invoke "thread-api/export-db-binary" [ Wire.String source ] in
      let payload =
        match exported with
        | Wire.Binary bytes -> bytes
        | _ -> failwith "expected binary export"
      in
      let binary_target = "identity-binary-copy" in
      ignore
        (await
           (Dispatcher.invoke "thread-api/import-db-binary"
              [ Wire.String binary_target; Wire.Binary payload ]));
      check "binary import mints a distinct local graph uuid"
        (match local_uuid binary_target with
         | Some u -> u <> source_uuid
         | None -> false);
      check "binary import drops remote graph identity"
        (no_remote_markers binary_target);
      let first_target_uuid = Option.get (local_uuid binary_target) in
      ignore (invoke "thread-api/close-db" [ Wire.String binary_target ]);
      ignore (invoke "thread-api/create-or-open-db" [ Wire.String binary_target ]);
      check "binary import identity survives reopen"
        (local_uuid binary_target = Some first_target_uuid
         && no_remote_markers binary_target);
      Sync_client_op.update_graph_uuid binary_target (Some "stale-remote-graph");
      Sync_client_op.update_local_tx binary_target 9;
      ignore
        (await
           (Dispatcher.invoke "thread-api/import-db-binary"
              [ Wire.String binary_target; Wire.Binary payload ]));
      check "reimporting over an open graph preserves its local graph uuid"
        (local_uuid binary_target = Some first_target_uuid);
      check "binary import clears stale sync state"
        (Sync_client_op.get_graph_uuid binary_target = None
         && Sync_client_op.get_local_tx binary_target = None);
      let edn_source = "identity-edn-source" in
      ignore (invoke "thread-api/create-or-open-db" [ Wire.String edn_source ]);
      let options = Wire.Map [ kw "export-type", kw "graph" ] in
      let export_edn = invoke "thread-api/export-edn" [ Wire.String edn_source; options ] in
      let edn_target = "identity-edn-copy" in
      let imported =
        await
          (Dispatcher.invoke "thread-api/import-graph"
             [ Wire.String edn_target
             ; Wire.Map [ kw "edn", export_edn; kw "config", Wire.String "{}" ] ])
      in
      check "EDN import succeeds" (imported = Wire.Bool true);
      check "EDN import keeps exactly one local graph uuid"
        (local_uuid edn_target <> None);
      let edn_existing = "identity-edn-existing" in
      ignore (invoke "thread-api/create-or-open-db" [ Wire.String edn_existing ]);
      let existing_uuid = local_uuid edn_existing in
      Sync_client_op.update_graph_uuid edn_existing (Some "stale-remote-graph");
      Sync_client_op.update_local_tx edn_existing 11;
      let result =
        invoke "thread-api/import-edn" [ Wire.String edn_existing; export_edn ]
      in
      check "whole-graph EDN import into an open graph succeeds"
        (Wire.get "error" result = None);
      check "whole-graph EDN import preserves the open graph uuid"
        (local_uuid edn_existing = existing_uuid);
      check "whole-graph EDN import clears stale sync state"
        (Sync_client_op.get_graph_uuid edn_existing = None
         && Sync_client_op.get_local_tx edn_existing = None);
      let edn_remote = "identity-edn-remote" in
      ignore (invoke "thread-api/create-or-open-db" [ Wire.String edn_remote ]);
      let remote_conn = Option.get (Worker_state.datascript_conn edn_remote) in
      ignore
        (Datascript.transact_conn_string remote_conn
           "[{:db/ident :logseq.kv/graph-remote? :kv/value true}]");
      let remote_uuid = local_uuid edn_remote in
      Sync_client_op.update_graph_uuid edn_remote (Some "live-remote-graph");
      Sync_client_op.update_local_tx edn_remote 13;
      let remote_result =
        invoke "thread-api/import-edn" [ Wire.String edn_remote; export_edn ]
      in
      check "whole-graph EDN import rejects a synced graph"
        (Wire.get "error" remote_result <> None);
      check "rejecting a synced import preserves graph and sync state"
        (local_uuid edn_remote = remote_uuid
         && Sync_client_op.get_graph_uuid edn_remote = Some "live-remote-graph"
         && Sync_client_op.get_local_tx edn_remote = Some 13))

let count_kvs_rows (db : Sqlite.db) =
  match Sqlite.query db ~sql:"select count(*) from kvs" ~bind:[||] with
  | [ [| Sqlite.Integer n |] ] -> Int64.to_int n
  | _ -> Alcotest.fail "expected a kvs row count"

let test_backup_undo_assets () =
  with_repo_env (fun () ->
    let repo = "backup-undo-assets" in
    let open Datascript in
    let open_graph () =
      ignore (invoke "thread-api/create-or-open-db" [ Wire.String repo ]);
      Option.get (Worker_state.datascript_conn repo)
    in
    let uuid = "0180a55d-0000-7000-0000-000000009911" in
    let add conn ext =
      ignore (transact_conn conn
        [ Add (Temp_id "image", "block/uuid", Uuid uuid)
        ; Add (Temp_id "image", "logseq.property.asset/type", String ext) ])
    in
    let remove conn =
      ignore (transact_conn conn [RetractEntity (Lookup_ref ("block/uuid", Uuid uuid))])
    in
    let options = Wire.Map [Wire.Keyword "asset-exclusions?", Wire.Bool true] in
    let excluded () =
      let result = invoke "thread-api/export-zip-snapshot" [Wire.String repo] in
      Wire.get "excluded-assets" result
    in
    let conn = open_graph () in
    add conn "png";
    remove conn;
    let deleted = Some (Wire.Array [Wire.String (uuid ^ ".png")]) in
    check "deleted file is excluded" (excluded () = deleted);
    ignore (invoke "thread-api/close-db" [Wire.String repo]);
    let conn = open_graph () in
    check "exclusion survives reopening" (excluded () = deleted);
    add conn "png";
    let restored = invoke "thread-api/export-zip-snapshot" [Wire.String repo] in
    check "undo restores file to backup" (Wire.get "excluded-assets" restored = Some (Wire.Array []));
    check "ZIP requires the restored local file" (Wire.get "required-assets" restored = deleted);
    let server = create_conn ~schema:(Db_schema.schema ()) () in
    Sync_state.set_server_conn repo server;
    Fun.protect ~finally:(fun () -> Sync_state.drop_server_conn repo) (fun () ->
        let blocked () =
          try ignore (excluded ()); false
          with Failure message -> message = "Asset changes must finish syncing before ZIP export"
        in
        check "pending undo cannot leak a file into the confirmed snapshot" (blocked ());
        add server "png";
        check "confirmed restore includes the file" (excluded () = Some (Wire.Array []));
        remove conn;
        check "pending deletion cannot leave a broken backup" (blocked ());
        add conn "png");
    remove conn;
    check "redo excludes file again" (excluded () = deleted);
    add conn "jpg";
    check "restoring a different extension does not expose the old file" (excluded () = deleted);
    let dst = Filename.concat (Filename.temp_dir "backup-undo" "") "db.sqlite" in
    let result = invoke "thread-api/backup-db-sqlite" [Wire.String repo; Wire.String dst; options] in
    check "streamed backup applies the same exclusions"
      (Wire.get "excluded-assets" result = deleted))

let test_backup_compacts_snapshot () =
  with_repo_env (fun () ->
    let repo = "backup-gc-graph" in
    ignore (invoke "thread-api/create-or-open-db" [ Wire.String repo ]);
    let conn = Option.get (Worker_state.datascript_conn repo) in
    let open Datascript in
    let tx_data =
      List.init 100 (fun i ->
        let uuid = Printf.sprintf "0180a55d-0000-7000-0000-%012d" i in
        uuid,
        [ Add (Temp_id ("backup-gc-" ^ string_of_int i), "block/uuid", Uuid uuid)
        ; Add (Temp_id ("backup-gc-" ^ string_of_int i), "block/name"
             , String ("backup gc " ^ string_of_int i))
        ; Add (Temp_id ("backup-gc-" ^ string_of_int i), "block/title"
             , String ("backup gc " ^ string_of_int i)) ])
    in
    List.iter (fun (_, tx) -> ignore (transact_conn conn tx)) tx_data;
    let retracts =
      tx_data
      |> List.filteri (fun i _ -> i < 80)
      |> List.map (fun (uuid, _) -> RetractEntity (Lookup_ref ("block/uuid", Uuid uuid)))
    in
    ignore (transact_conn conn retracts);
    let graph_db = Option.get (Worker_state.sqlite_conn repo) in
    let before = count_kvs_rows graph_db in
    let dst = Filename.concat (Filename.temp_dir "logseq-backup-gc" "") "db.sqlite" in
    ignore (invoke "thread-api/backup-db-sqlite" [ Wire.String repo; Wire.String dst ]);
    let after = count_kvs_rows graph_db in
    let snapshot_db = Sqlite.open_db ~path:dst in
    Fun.protect
      ~finally:(fun () -> Sqlite.close snapshot_db)
      (fun () ->
        check "backup compacts the snapshot without mutating live storage"
          (after = before && count_kvs_rows snapshot_db < before)))

let test_handle_event_does_not_block_on_slow_sse_write () =
  let previous_clients = !Db_worker_node.sse_clients in
  let release_write = Atomic.make false in
  let writes = Atomic.make [] in
  let write message =
    let deadline = Unix.gettimeofday () +. 0.1 in
    while (not (Atomic.get release_write)) && Unix.gettimeofday () < deadline do
      ignore (Unix.select [] [] [] 0.001)
    done;
    Atomic.set writes (Atomic.get writes @ [ message ])
  in
  Db_worker_node.sse_clients :=
    [ { Db_worker_node.sink_id = -4201
      ; native_graph = false
      ; write
      ; close = (fun () -> ())
      ; write_state = None } ];
  Fun.protect
    ~finally:(fun () ->
      Atomic.set release_write true;
      Db_worker_node.sse_clients := previous_clients)
    (fun () ->
      let started = Unix.gettimeofday () in
      Db_worker_node.handle_event "kind-one" "first";
      Db_worker_node.handle_event "kind-two" "second";
      let elapsed_ms = (Unix.gettimeofday () -. started) *. 1000. in
      Atomic.set release_write true;
      let wait_deadline = Unix.gettimeofday () +. 0.5 in
      while Atomic.get writes = [] && Unix.gettimeofday () < wait_deadline do
        ignore (Unix.select [] [] [] 0.001)
      done;
      Alcotest.(check bool) "slow SSE write stays off the producer" true (elapsed_ms < 50.);
      let expected kind payload =
        Printf.sprintf "data: {\"type\":\"%s\",\"payload\":\"%s\"}\n\n" kind payload
      in
      Alcotest.(check (list string)) "events are eventually written in order"
        [ expected "kind-one" "first"; expected "kind-two" "second" ]
        (Atomic.get writes))

(* ---------- case list ---------- *)

let cases : unit Alcotest.test_case list =
  [ Alcotest.test_case "delete-graph-directory" `Quick test_delete_graph_directory
  ; Alcotest.test_case "detached-graph-ownership" `Quick test_detached_graph_ownership
  ; Alcotest.test_case "unicode-graph-lifecycle" `Quick test_unicode_graph_lifecycle
  ; Alcotest.test_case "close-db-clears-worker-state-test" `Quick
      test_close_db_clears_worker_state
  ; Alcotest.test_case "close-db-checkpoints-wal-before-closing-test"
      `Quick test_close_db_checkpoints_wal_before_closing
  ; Alcotest.test_case
      "client-ops-cleanup-timer-starts-once-and-clears-on-close-test"
      `Quick test_client_ops_cleanup_timer_lifecycle
  ; Alcotest.test_case "db-wal-synchronous-normal-test" `Quick
      test_db_wal_synchronous_normal
  ; Alcotest.test_case
      "live-graph-wal-checkpoint-debounces-and-close-cancels" `Quick
      test_live_graph_wal_checkpoint_debounces_and_close_cancels
  ; Alcotest.test_case "graph-import-reserves-a-fresh-target" `Quick
      test_graph_import_reserves_a_fresh_target
  ; Alcotest.test_case "create-only-create-or-open-protects-existing-graphs" `Quick
      test_create_only_create_or_open_protects_existing_graphs
  ; Alcotest.test_case "create-only-initialization-failure-removes-created-storage" `Quick
      test_create_only_initialization_failure_removes_only_created_storage
  ; Alcotest.test_case "create-only-preserves-existing-search-database" `Quick
      test_create_only_preserves_existing_search_database
  ; Alcotest.test_case "create-only-foreign-data-during-open-is-preserved" `Quick
      test_create_only_foreign_data_during_open_is_preserved
  ; Alcotest.test_case "publish-with-lifecycle-state-reader" `Quick
      test_publish_with_lifecycle_state_reader
  ; Alcotest.test_case "admit-with-unrelated-system-pid" `Quick
      test_admit_with_unrelated_system_pid
  ; Alcotest.test_case "admit-graph-restored-after-missing-open" `Quick
      test_admit_graph_restored_after_missing_open
  ; Alcotest.test_case "search-db-storage-budget" `Quick test_search_db_storage_budget
  ; Alcotest.test_case "create-or-open-rejects-overlong-graph-name" `Quick
      test_create_or_open_rejects_overlong_graph_name
  ; Alcotest.test_case "binary-import-requires-graph-root" `Quick
      test_binary_import_requires_graph_root
  ; Alcotest.test_case "binary-import-preserves-existing-graph-on-invalid-payload" `Quick
      test_binary_import_preserves_existing_graph_on_invalid_payload
  ; Alcotest.test_case "file-import-uses-staged-copy" `Quick
      test_file_import_uses_staged_copy
  ; Alcotest.test_case "import-normalizes-graph-identity" `Quick
      test_import_normalizes_graph_identity
  ; Alcotest.test_case
      "complete-datoms-import-invalidates-existing-search-db-test"
      `Quick test_complete_datoms_import
  ; Alcotest.test_case "snapshot-cursor-write-failure-is-not-success" `Quick
      test_snapshot_cursor_write_failure_is_not_success
  ; Alcotest.test_case
      "db-sync-import-prepare-replaces-active-import-state-test"
      `Quick test_import_prepare_replaces_state
  ; Alcotest.test_case
      "db-sync-import-prepare-reset-unlinks-db-before-reopen-test"
      `Quick test_import_prepare_reset_order
  ; Alcotest.test_case
      "db-sync-import-finalize-rejects-stale-import-id-test"
      `Quick test_import_finalize_rejects_stale
  ; Alcotest.test_case
      "db-sync-import-finalize-cleans-temp-pool-on-success-test"
      `Quick test_import_finalize_cleans_temp_state
  ; Alcotest.test_case
      "cancelled-import-closes-a-pool-that-is-still-opening"
      `Quick test_cancelled_import_closes_rows_db_still_opening
  ; Alcotest.test_case
      "db-sync-download-graph-by-id-cleans-temp-pool-on-failure-test"
      `Quick test_download_graph_by_id_cleans_on_failure
  ; Alcotest.test_case "fresh-download-releases-target-ownership" `Quick
      test_fresh_download_releases_target_ownership
  ; Alcotest.test_case
      "snapshot-candidate-does-not-schedule-wal-checkpoint" `Quick
      test_snapshot_candidate_does_not_schedule_wal_checkpoint
  ; Alcotest.test_case "snapshot-candidate-repairs-schema" `Quick
      test_snapshot_candidate_repairs_schema
  ; Alcotest.test_case "interrupted-redownload-keeps-existing-graph" `Quick
      (test_redownload_preserves_existing_graph `Interrupted)
  ; Alcotest.test_case "failed-snapshot-decryption-keeps-existing-graph" `Quick
      (test_redownload_preserves_existing_graph `Decrypt)
  ; Alcotest.test_case "snapshot-without-root-keeps-existing-graph" `Quick
      (test_redownload_preserves_existing_graph `Missing_root)
  ; Alcotest.test_case "snapshot-without-stream-position-keeps-existing-graph" `Quick
      (test_redownload_preserves_existing_graph `Missing_position)
  ; Alcotest.test_case "empty-snapshot-stream-keeps-existing-graph" `Quick
      (test_redownload_preserves_existing_graph `Zero_rows)
  ; Alcotest.test_case "failed-snapshot-install-keeps-existing-graph" `Quick
      (test_redownload_preserves_existing_graph `Install)
  ; Alcotest.test_case "fresh-snapshot-refuses-target-taken-during-open" `Quick
      (test_redownload_preserves_existing_graph `Fresh_target)
  ; Alcotest.test_case "snapshot-reopen-resumes-interrupted-outbox-reset" `Quick
      (test_redownload_preserves_existing_graph `Client_ops)
  ; Alcotest.test_case "snapshot-repair-keeps-unsent-edits" `Quick
      (test_repair_preserves_unsent_edits ~encrypted:false ~fail_client_ops:false)
  ; Alcotest.test_case "encrypted-snapshot-repair-recovers-its-outbox-commit" `Quick
      (test_repair_preserves_unsent_edits ~encrypted:true ~fail_client_ops:true)
  ; Alcotest.test_case "divergent-upload-repairs-before-invalidating-the-outbox" `Quick
      (test_repair_preserves_unsent_edits ~trigger:`Upload ~encrypted:true ~fail_client_ops:false)
  ; Alcotest.test_case "snapshot-repair-retries-a-concurrent-change" `Quick
      (test_repair_preserves_unsent_edits ~trigger:`Upload ~concurrent_change:true
         ~encrypted:false ~fail_client_ops:false)
  ; Alcotest.test_case "missing-journal-block-repairs-while-server-is-ahead" `Quick
      (test_repair_preserves_unsent_edits ~trigger:`Journal ~encrypted:false ~fail_client_ops:false)
  ; Alcotest.test_case "encrypted-missing-journal-block-repairs-while-server-is-ahead" `Quick
      (test_repair_preserves_unsent_edits ~trigger:`Journal ~encrypted:true ~fail_client_ops:false)
  ; Alcotest.test_case "journal-repair-rejects-a-snapshot-before-the-failed-window" `Quick
      (test_repair_preserves_unsent_edits ~trigger:`Journal ~snapshot_position:1
         ~encrypted:false ~fail_client_ops:false)
  ; Alcotest.test_case "snapshot-replacement-fences-decrypting-journal" `Quick
      (test_redownload_ignores_inflight_journal ~before_commit:true)
  ; Alcotest.test_case "snapshot-replacement-fences-hydrating-journal" `Quick
      (test_redownload_ignores_inflight_journal ~before_commit:false)
  ; Alcotest.test_case
      "snapshot-datoms-in-import-order-puts-schema-before-data-test"
      `Quick test_snapshot_datoms_import_order
  ; Alcotest.test_case
      "import-datoms-batch-transacts-all-db-schema-before-data-test"
      `Quick test_import_datoms_batch_schema_before_data
  ; Alcotest.test_case
      "imported-snapshot-blocks-receive-local-revisions-test" `Quick
      test_imported_snapshot_blocks_local_revisions
  ; Alcotest.test_case
      "thread-api-export-client-ops-db-binary-checkpoints-and-exports-client-ops-file-test"
      `Quick test_export_client_ops_binary
  ; Alcotest.test_case
      "thread-api-export-client-ops-db-binary-supports-flat-client-ops-filename-test"
      `Quick test_export_client_ops_flat_filename
  ; Alcotest.test_case
      "thread-api-export-client-ops-db-binary-supports-normalized-browser-client-ops-path-test"
      `Quick test_export_client_ops_normalized_path
  ; Alcotest.test_case "backup-undo-assets" `Quick test_backup_undo_assets
  ; Alcotest.test_case "backup-db-sqlite-compacts-snapshot-test" `Quick
      test_backup_compacts_snapshot
  ; Alcotest.test_case "thread-api-db-core-registers-all-thread-apis-test"
      `Quick test_registers_all_thread_apis
  ; Alcotest.test_case "validate-export-is-graph-independent-test"
      `Quick test_validate_export_graph_independent
  ; Alcotest.test_case "thread-api-db-sync-wrappers-delegate-core-ops-test"
      `Quick test_db_sync_delegate_core_ops
  ; Alcotest.test_case
      "thread-api-db-sync-wrappers-delegate-import-ops-test" `Quick
      test_db_sync_delegate_import_ops
  ; Alcotest.test_case
      "thread-api-set-and-get-db-sync-config-uses-sanitized-config-test"
      `Quick test_db_sync_config_sanitized
  ; Alcotest.test_case
      "thread-api-release-access-handles-closes-import-state-and-pauses-vfs-test"
      `Quick test_release_access_handles
  ; Alcotest.test_case "search-blocks-decodes-node-picker-scope-test"
      `Quick test_search_blocks_decodes_node_picker_scope
  ; Alcotest.test_case "handle-event-does-not-block-on-slow-sse-write" `Quick
      test_handle_event_does_not_block_on_slow_sse_write ]
