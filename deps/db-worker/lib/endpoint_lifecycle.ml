(* Lifecycle endpoints. Faithful port of the conn-management parts of
   frontend.worker.db-core: open sqlite, create kvs table, restore or
   create the datascript conn, register per-repo state. *)


(* cljs thread-api/init -> init-sqlite-module!: read the publishing
   env flag, then load sqlite-wasm (no-op where opens are per-db). *)
let register_init () =
  Dispatcher.register "thread-api/init" (fun _ ->
      Worker_state.set_publishing (Runtime_env.publishing ());
      Db_worker_effect.map (fun () -> Wire.nil) (Sqlite.init ()))

(* cljs node storage keeps each graph at
   <graphs-dir>/<encoded-graph>/db.sqlite (platform/node.cljs repo-dir),
   where <encoded-graph> is graph-dir/repo->encoded-graph-dir-name. *)
let db_dir repo =
  let base = Root_dir.worker_db_dir () in
  match Graph_dir.repo_to_encoded_graph_dir_name repo with
  | Some dir -> Filename.concat base dir
  | None -> base

let db_path repo = Filename.concat (db_dir repo) "db.sqlite"

let graph_dir_too_long repo =
  match Graph_dir.repo_to_encoded_graph_dir_name repo with
  | Some encoded -> not (Common_sqlite.fits_storage_component encoded)
  | None -> false

(* Browser OPFS prefixes pool directories with one dot. *)
let pool_dir_too_long repo =
  not (Common_sqlite.fits_storage_component ("." ^ Graph_dir.pool_name repo))

(* Validate only the storage representation this runtime will create.
   Browser pool names and native graph-directory names have different
   prefixes/escaping, so either one can be a few bytes longer than the
   other for the same graph name. *)
let storage_name_too_long repo =
  if Sqlite.pooled_runtime () then pool_dir_too_long repo
  else graph_dir_too_long repo

let storage_name_error = "Graph name is too long for graph storage"

let validate_graph_storage_name repo =
  if storage_name_too_long repo then Db_worker_effect.error (Failure storage_name_error)
  else Db_worker_effect.pure ()

(* :thread-api/db-exists [repo] *)
let register_db_exists () =
  Dispatcher.register "thread-api/db-exists" (fun args ->
      let args =
        match args with
        | Wire.Nil :: rest -> Wire.String "" :: rest
        | _ -> args
      in
      match args with
      | Wire.String repo :: _ ->
          let exists = Option.is_some (Worker_state.sqlite_conn repo) in
          if exists then Db_worker_effect.pure (Wire.Bool true)
          else if Sqlite.pooled_runtime () then
            Db_worker_effect.map (fun e -> Wire.Bool e) (Sqlite.db_exists ~repo)
          else
            File_sys.exists (db_path repo)
            |> Db_worker_effect.map (fun e -> Wire.Bool e)
      | _ -> Db_worker_effect.pure (Wire.Bool false))

(* :thread-api/create-or-open-db [repo opts]
   Faithful core of <create-or-open-db!: on graph switch reset the
   deleted-block map, close other repos' dbs (unless :close-other-db?
   false), open sqlite, create kvs, restore or create the conn, and
   return {:schema ...}. *)
let opt_bool name default t =
  match Wire.get name t with
  | Some (Wire.Bool b) -> b
  | _ -> default

let file_graph_import_creation_opts opts =
  opt_bool "create-only?" false opts
  && Wire.get "import-type" opts = Some (Wire.Keyword "file-graph")

(* cljs db-core/*client-ops-cleanup-timers — repo -> interval handle *)
let client_ops_cleanup_timers : (string, Timers.timer) Hashtbl.t =
  Hashtbl.create 7

(* cljs db-core/client-ops-cleanup-interval-ms *)
let client_ops_cleanup_interval_ms = 3 * 60 * 60 * 1000

(* cljs db-core/run-client-ops-cleanup! *)
let run_client_ops_cleanup repo =
  let protected_tx_ids = Undo_redo.referenced_history_tx_ids repo in
  ignore (Sync_client_op.cleanup_finished_history_ops repo protected_tx_ids)

(* cljs db-core/ensure-client-ops-cleanup-timer! *)
let ensure_client_ops_cleanup_timer repo =
  if (not (Worker_state.publishing ()))
     && repo <> ""
     && not (Hashtbl.mem client_ops_cleanup_timers repo)
  then
    Hashtbl.replace client_ops_cleanup_timers repo
      (Timers.set_interval client_ops_cleanup_interval_ms (fun () ->
           run_client_ops_cleanup repo))

(* cljs db-core/debug-transit-raw->datoms — the :datoms or
   :debug-transit-raw open-opt decodes to a transit-serialized DB or a
   raw coll of datoms ([e a v tx] vectors or {:e :a :v} maps). *)
let rec debug_transit_raw_to_datoms (t : Wire.t) : Datascript.datom list =
  match t with
  | Wire.String raw -> debug_transit_raw_to_datoms (Transit_codec.of_string raw)
  | Wire.Tagged ("datascript/DB", _) | Wire.Map _ ->
      List.of_seq
        (Datascript.datoms
           (Datascript.from_serializable (Ds_wire.serializable_db_of_transit t))
           Datascript.Eavt ())
  | Wire.Array _ | Wire.List _ | Wire.Set _ ->
      List.map
        (fun w ->
           match w with
           | Wire.Map _ ->
               let e =
                 match Wire.get "e" w with
                 | Some (Wire.Int n) -> n
                 | Some (Wire.Int64 n) -> Int64.to_int n
                 | _ -> invalid_arg "datom e must be int"
               in
               let a =
                 match Wire.get "a" w with
                 | Some (Wire.Keyword s) -> s
                 | _ -> invalid_arg "datom a must be keyword"
               in
               let v =
                 match Wire.get "v" w with
                 | Some v -> Ds_wire.value_of_transit v
                 | None -> Datascript.Nil
               in
               ({ e; a; v; tx = 0; added = true } : Datascript.datom)
           | _ -> Ds_wire.datom_of_transit w)
        (Wire.as_seq t)
  | _ -> invalid_arg "debug-transit-raw->datoms: unexpected shape"

(* cljs partition-all batch-size for bootstrap-transact! *)
let partition_all (n : int) (xs : 'a list) : 'a list list =
  let rec take k acc l =
    if k <= 0 then (List.rev acc, l)
    else
      match l with
      | [] -> (List.rev acc, [])
      | x :: tl -> take (k - 1) (x :: acc) tl
  in
  let rec loop acc l =
    match l with
    | [] -> List.rev acc
    | _ ->
        let h, tl = take n [] l in
        loop (h :: acc) tl
  in
  loop [] xs

(* cljs <create-or-open-db! datoms branch — raw d/transact! (outside the
   worker pipeline) replaying imported datoms as [:db/add e a v], ident
   eids' datoms first, 20k items per tx with {:initial-db? true}. *)
let bootstrap_datoms (conn : Datascript.conn) (datoms : Datascript.datom list) =
  let module IntSet = Set.Make (Int) in
  let ident_eids =
    List.fold_left
      (fun s (d : Datascript.datom) ->
         if d.Datascript.a = "db/ident" then IntSet.add d.Datascript.e s else s)
      IntSet.empty datoms
  in
  let to_tx (d : Datascript.datom) =
    Datascript.Add (Datascript.Entity_id d.Datascript.e, d.Datascript.a, d.Datascript.v)
  in
  let ident, non_ident =
    List.partition
      (fun (d : Datascript.datom) -> IntSet.mem d.Datascript.e ident_eids)
      datoms
  in
  List.iter
    (fun batch ->
       ignore
         (Datascript.transact_conn conn (List.map to_tx batch)
            ~tx_meta:[ "initial-db?", Datascript.Bool true ]))
    (partition_all 20000 ident @ partition_all 20000 non_ident)

(* cljs db-core/built-in-sync-repair-tx-id *)
let built_in_sync_repair_tx_id = "00000000-0000-4000-8000-652665286528"

(* cljs db-core/built-in-sync-repair-timestamp — fixed so duplicate
   repair txs from multiple clients converge on the same datoms. *)
let built_in_sync_repair_timestamp = Time.epoch_ms 0L

let built_in_sync_repair_properties =
  [ "logseq.property.repeat/repeat-type"; "logseq.property.comments/blocks" ]

let built_in_sync_repair_classes =
  [ "logseq.class/Comments"; "logseq.class/Comment" ]

let built_in_sync_repair_unordered_classes = built_in_sync_repair_classes

(* cljs db-core/stable-built-in-sync-repair-item *)
let stable_built_in_sync_repair_item order (m : Block_map.t) : Block_map.t =
  if Block_map.mem m "block/uuid" then
    let m =
      Block_map.put
        (Block_map.put m "block/created-at" (Datascript.Int64 0L))
        "block/updated-at" (Datascript.Int64 0L)
    in
    let unordered =
      match Block_map.attr_value m "db/ident" with
      | Some (Datascript.Keyword ident) ->
          List.mem ident built_in_sync_repair_unordered_classes
      | _ -> false
    in
    if unordered then m
    else
      match order with
      | Some o -> Block_map.put m "block/order" (Datascript.String o)
      | None -> m
  else m

(* cljs db-core/built-in-sync-repair-tx-data *)
let built_in_sync_repair_tx_data () : Wire.t list =
  let new_properties =
    (* cljs selects the property entries by the repair idents' order — a
       cljs select-keys map iterates in keys order, so the tx must emit
       repeat-type before comments/blocks even though the property table
       declares them in the opposite order. *)
    built_in_sync_repair_properties
    |> List.map (fun ident ->
           List.find
             (fun (b : Builtin_data.builtin_property) ->
                b.Builtin_data.ident = ident)
             Builtin_data.built_in_properties)
    |> Sqlite_create_graph.build_properties
    |> List.map Sqlite_create_graph.mark_block_as_built_in
  in
  let new_classes =
    Builtin_data.built_in_classes
    |> List.filter (fun (c : Builtin_data.builtin_class) ->
           List.mem c.Builtin_data.c_ident built_in_sync_repair_classes)
    |> (fun entries ->
        Sqlite_create_graph.build_initial_class_entries entries
          (List.map (fun p -> (p, [])) built_in_sync_repair_properties))
    |> List.map Sqlite_create_graph.mark_block_as_built_in
  in
  let new_class_idents : Block_map.t list =
    List.filter_map
      (fun (m : Block_map.t) ->
         match Block_map.attr_value m "db/ident" with
         | Some (Datascript.Keyword ident) ->
             Some [ ("db/ident", Datascript.Keyword ident) ]
         | _ -> None)
      new_classes
  in
  let items = new_class_idents @ new_properties @ new_classes in
  let block_count =
    List.length (List.filter (fun m -> Block_map.mem m "block/uuid") items)
  in
  (* cljs gen-n-keys on a fresh :max-key-atom *)
  let orders = Db_order.gen_n_keys ~max_key_atom:(ref None) block_count None None in
  let orders_ref = ref orders in
  List.map
    (fun m ->
       let m =
         stable_built_in_sync_repair_item
           (if Block_map.mem m "block/uuid" then
              match !orders_ref with
              | o :: tl -> orders_ref := tl; Some o
              | [] -> None
            else None)
           m
       in
       Wire.Map
         (List.map
            (fun (k, v) -> (Wire.Keyword k, Ds_wire.transit_of_value v))
            m))
    items

(* cljs db-core/enqueue-built-in-sync-repair! *)
let enqueue_built_in_sync_repair repo conn =
  match Sync_client_op.get_local_tx_entry repo built_in_sync_repair_tx_id with
  | Some _ -> ()
  | None ->
      let result =
        Sync_client_op.upsert_local_tx_entry repo
          ~tx_id:built_in_sync_repair_tx_id
          ~created_at:built_in_sync_repair_timestamp ~pending:true
          ~failed:false ~outliner_op:(Some "fix") ~undo_redo:(Some "none")
          ~forward_outliner_ops:[]
          ~inferred_outliner_ops:false
          ~normalized_tx_data:(Wire.Array (built_in_sync_repair_tx_data ()))
          ~reversed_tx_data:(Wire.Array []) ()
      in
      if result.Sync_client_op.should_inc_pending then
        Sync_client_op.adjust_pending_local_tx_count repo 1;
      if Sync_state.server_conn repo <> None then
        Sync_replay.replay_pending_txs ~tx_ids:[ built_in_sync_repair_tx_id ] repo conn

(* cljs db-core/maybe-enqueue-built-in-sync-repair! *)
let maybe_enqueue_built_in_sync_repair repo conn initial_data_exists =
  if initial_data_exists then begin
    let db = Datascript.db conn in
    match Ldb.get_key_value db "logseq.kv/graph-remote?" with
    | Some (Datascript.Bool true) ->
        (* All repair items have been included in new graphs since 65.28.
           The fixed timestamp would otherwise put the repair before the
           initial schema transaction in a newly created cloud graph. *)
        let needs_repair =
          match Ldb.get_key_value db "logseq.kv/graph-initial-schema-version" with
          | None -> true
          | Some version ->
              (try
                 Db_schema.compare_schema_version (Db_schema.parse_schema_version version)
                   { Db_schema.sv_major = 65; sv_minor = Some 28 } < 0
               with Invalid_argument _ | Failure _ -> true)
        in
        if needs_repair then enqueue_built_in_sync_repair repo conn
    | _ -> ()
  end

(* cljs db-core/handle-migrate-result-local-txs! — each upgrade's
   tx-report is enqueued as a local tx. *)
let handle_migrate_result_local_txs repo (result : Db_migrate.migrate_result) =
  let reports = result.Db_migrate.upgrade_reports in
  match Sync_state.server_conn repo, Sync_state.client_ops_conn_opt repo with
  | Some _, Some db -> Sync_apply.handle_migration_tx_batch repo db reports
  | _ -> List.iter (Option.iter (Sync_apply.handle_local_tx repo)) reports

(* A registered conn is also needed by initialization's sync bookkeeping.
   Only Ready admits the open fast path; Opening callers share its outcome. *)
type open_state =
  | Opening of Datascript.schema Db_worker_effect.t * Datascript.schema Db_worker_effect.resolver
  | Ready
  | Failed

let open_states : (string, open_state) Hashtbl.t = Hashtbl.create 7

let finish_bootstrap_outbox repo db ops intent =
  Sync_client_op.install_bootstrap_outbox repo ops intent;
  Sync_journal_store.with_durable_write db (fun () ->
      Sync_journal_store.clear_bootstrap_outbox db)

let seed_remote_graph repo db ops conn ~tx_meta tx =
  let report = Db_tx.with_report ~tx_meta (Datascript.db conn) tx in
  let tx_data, reversed_tx_data = Sync_apply.normalized_local_tx_data report in
  let intent : Sync_journal_store.bootstrap_outbox =
    { tx_id = Uuid_gen.uuid ()
    ; tx_data = Wire.Array tx_data
    ; reversed_tx_data = Wire.Array reversed_tx_data }
  in
  Sync_journal_store.with_durable_write db (fun () ->
      Sqlite.transaction db (fun () ->
          Sync_journal_store.write_bootstrap_outbox db intent;
          ignore (Db_tx.commit_tx_report conn report)));
  finish_bootstrap_outbox repo db ops intent

let remove_path_if_present path =
  Db_worker_effect.bind (File_sys.exists path) (fun exists ->
      if not exists then Db_worker_effect.pure () else File_sys.remove path)

let remove_file_if_present path =
  Db_worker_effect.bind (File_sys.exists path) (fun exists ->
      if not exists then Db_worker_effect.pure ()
      else
        Db_worker_effect.bind (File_sys.is_directory path) (fun is_dir ->
            (* Search database names can collide with the encoded directory
               name of an unrelated graph. Never recursively remove a directory
               through this sidecar cleanup path. *)
            if is_dir then Db_worker_effect.pure () else File_sys.remove path))

let check_storage ~create repo =
  if Sqlite.pooled_runtime () then Db_worker_effect.pure ()
  else Graph_storage_key.check ~graphs_dir:(Root_dir.worker_db_dir ()) ~repo
      (if create then Create else Open)

(* A new target may already have an admission log and a verified key. *)
let graph_storage_occupied repo =
  if Sqlite.pooled_runtime () then Sqlite.db_exists ~repo
  else
    let dir = db_dir repo in
    Db_worker_effect.bind (File_sys.exists dir) (function
      | false -> Db_worker_effect.pure false
      | true ->
          Db_worker_effect.map
            (fun entries -> List.exists (fun entry ->
                 entry <> "log" && entry <> Graph_storage_key.marker) entries)
            (File_sys.readdir dir))

let search_db_files repo =
  let path = Endpoint_search.search_db_path repo in
  [path; path ^ "-wal"; path ^ "-shm"; path ^ "-journal"]

let remove_interrupted_import_storage repo =
  if Sqlite.pooled_runtime () then
    (* The SAH pool assigns opaque file names, but the pool itself is a
       single OPFS root directory.  Removing that directory retires every
       uncommitted database fragment without depending on a live pool
       handle from the crashed worker. *)
    File_sys.remove ("." ^ Graph_dir.pool_name repo)
  else
    let open Db_worker_effect.Infix in
    Db_worker_effect.all
      (List.map remove_file_if_present (search_db_files repo))
    >>= fun _ ->
    File_sys.remove (db_dir repo)

let visible_graph_names graph_names =
  let rec loop acc = function
    | [] -> Db_worker_effect.pure (List.rev acc)
    | name :: rest ->
        let repo = "logseq_db_" ^ name in
        Db_worker_effect.bind (Import_lifecycle.pending repo) (fun pending ->
            if not pending then loop (name :: acc) rest
            else
              Db_worker_effect.bind
                (Import_lifecycle.reclaim_if_idle repo
                   (fun () -> remove_interrupted_import_storage repo))
                (fun reclaimed ->
                  if reclaimed then
                    Worker_log.info "file-graph-import-interrupted-cleanup"
                      [ ("repo", repo) ];
                  (* A pending import is never a complete user graph.  When
                     its worker is gone the branch above also removes its
                     storage; while another live worker still owns it, keep
                     it out of the graph list until terminal completion. *)
                  loop acc rest))
  in
  loop [] graph_names

(* :thread-api/list-db -> [{:name repo} ...]
   cljs <list-all-dbs: platform :list-graphs returns decoded graph
   names without the prefix (browser OPFS ".logseq-pool-*" dirs; node
   graph dirs); each is re-prefixed into {:name "logseq_db_<name>"}. *)
let register_list_db () =
  Dispatcher.register "thread-api/list-db" (fun _ ->
      let entry_map name = Wire.Map [ Wire.Keyword "name", Wire.String name ] in
      Db_worker_effect.bind
        (Db_worker_effect.bind (Sqlite.list_graphs ()) visible_graph_names)
        (fun graph_names ->
          Db_worker_effect.pure
            (Wire.Array
               (List.map
                  (fun name -> entry_map ("logseq_db_" ^ name))
                  graph_names))))

let prepare_fresh_storage repo =
  let open Db_worker_effect.Infix in
  check_storage ~create:false repo >>= fun () ->
  graph_storage_occupied repo >>= fun occupied ->
  if occupied then Db_worker_effect.error (Failure "Import target is already in use")
  else if Sqlite.pooled_runtime () then Db_worker_effect.pure []
  else
    (* The graph directory can be empty while sibling search files predate creation. *)
    search_db_files repo
    |> List.map (fun path ->
        File_sys.exists path >>= fun exists ->
        Db_worker_effect.pure (if exists then Some path else None))
    |> Db_worker_effect.all
    |> Db_worker_effect.map (List.filter_map Fun.id)

(* Remove only storage created after an empty creation-owned target was
   admitted. The worker log directory predates creation and stays behind;
   explicit graph deletion remains responsible for removing it. *)
let remove_created_graph_storage ~preserve repo =
  if Sqlite.pooled_runtime () then Sqlite.remove_vfs ~repo
  else
    let dir = db_dir repo in
    let graph_db = db_path repo in
    Db_worker_effect.map (fun _ -> ())
      (Db_worker_effect.all
         (List.map remove_file_if_present
            (List.filter (fun path -> not (List.mem path preserve)) (search_db_files repo))
          @ List.map remove_path_if_present
              [ graph_db; graph_db ^ "-shm"; graph_db ^ "-wal"; graph_db ^ "-journal"
              ; Filename.concat dir "client-ops-"; Filename.concat dir "search" ]))

let initialize_db_impl ~ensure_open ~before_restore ~fresh_creation args =
  match args with
  | Wire.String repo :: opts_rest ->
      let opts = match opts_rest with t :: _ -> t | [] -> Wire.Nil in
      let creating_remote_graph = opt_bool "creating-remote-graph?" false opts in
      let create_only = opt_bool "create-only?" false opts in
      let file_graph_import_creation = file_graph_import_creation_opts opts in
      let prepare_file_graph_import () =
        if not file_graph_import_creation then Db_worker_effect.pure ()
        else
          (* Keep the lock/marker writes behind this function so they run
             inside [start], after the fresh-storage occupancy check. *)
          Db_worker_effect.bind (Import_lifecycle.acquire repo) (fun acquired ->
              if not acquired then
                Db_worker_effect.error
                  (Failure "Directory import is already in progress for this graph")
              else
                Db_worker_effect.catch
                  (Import_lifecycle.mark_pending repo)
                  (fun exn ->
                    Db_worker_effect.bind (Import_lifecycle.abandon repo)
                      (fun () -> Db_worker_effect.error exn)))
      in
      let start preserve =
        let open_initialized_storage () =
           if opt_bool "close-other-db?" true opts then
             Worker_state.close_other_sqlite_conns repo;
           Db_worker_effect.bind
             (Sqlite.prepare_pool ~name:(Graph_dir.pool_name repo))
             (fun () ->
           ensure_open ();
           let ensure_dir =
             if Sqlite.pooled_runtime () then Db_worker_effect.pure ()
             else
               let open Db_worker_effect.Infix in
               File_sys.mkdir_p (db_dir repo) >>= fun () ->
               check_storage ~create:true repo
           in
           Db_worker_effect.bind ensure_dir (fun () ->
           ensure_open ();
           let db, created_sqlite =
             match Worker_state.sqlite_conn repo with
             | Some db -> (db, false)
             | None ->
                 let db =
                   Sqlite.open_db_pool ~name:(Graph_dir.pool_name repo)
                     ~path:
                       (if Sqlite.pooled_runtime () then "/db.sqlite"
                        else db_path repo)
                 in
                 Worker_state.set_sqlite_conn repo db;
                 Common_sqlite.enable_wal ~manual_checkpoint:true db;
                 Wal_checkpoint.enable db ~with_graph_access:Sync_state.with_graph_access;
                 (db, true)
           in
           (* cljs get-dbs opens the client-ops sqlite beside the graph
              db — never under publishing ([db search-db nil nil]). *)
           if created_sqlite && not (Worker_state.publishing ()) then
             ignore (Sync_state.client_ops_conn repo);
           (* cljs get-dbs opens the :search sqlite inside the pool on every
              open so tx-listener upserts hit it immediately; the
              enable-sqlite-wal-mode! pragmas run inside open_search_db
              before its tables are created. *)
           if preserve = [] then ignore (Endpoint_search.get_search_db repo);
           let finish () =
             Graph_store.create_kvs_table db;
             let verified_checksum = Option.bind before_restore (fun install -> install db) in
             (match Sync_journal_store.pending_snapshot_install db with
              | Some (graph_id, generation, t, repair) ->
                  let repair_receipts = if repair then
                      match Sync_journal_store.snapshot_repair_receipts db ~generation with
                      | Some _ as receipts -> receipts
                      | None -> failwith "Missing snapshot repair receipts"
                    else None in
                  Sync_client_op.install_snapshot_checkpoint repo ~graph_id ~generation ~t
                    ~verified_checksum ~repair_receipts;
                  Option.iter Search_index.truncate_table
                    (Worker_state.sqlite_conn_of repo Worker_state.Search);
                  Search_index.truncate_vector_index (Worker_state.vector_index repo);
                  Sync_journal_store.finish_snapshot_install db ~graph_id ~generation ~t
              | None -> ());
             let ops = Sync_state.client_ops_conn_opt repo in
             Option.iter (fun ops ->
                 Option.iter (finish_bootstrap_outbox repo db ops)
                   (Sync_journal_store.pending_bootstrap_outbox db))
               ops;
             let storage = Graph_store.storage db in
             let conn =
               match Wire.get "import-type" opts with
               | Some (Wire.Keyword "sqlite-db") ->
                   (match Common_sqlite.restore_storage_conn storage with
                    | Some conn -> conn
                    | None -> failwith "SQLite import is missing its DataScript root")
               | _ -> Common_sqlite.get_storage_conn storage (Db_schema.schema ())
             in
             (match Wire.get "import-type" opts with
              | Some (Wire.Keyword "sqlite-db") ->
                  let preserved_uuid =
                    match Wire.get "import-preserved-local-uuid" opts with
                    | Some (Wire.String uuid) -> Some uuid
                    | None -> None
                    | _ -> invalid_arg "import-preserved-local-uuid must be a string"
                  in
                  Graph_import_identity.normalize conn ~preserved_uuid
              | _ -> ());
             (* cljs <create-or-open-db!: the datascript conn is registered
                before the initial transact so sync bookkeeping (local-tx
                seed, handle-local-tx!) can see it. *)
             Worker_state.set_datascript_conn repo conn;
             (* A foreign graph can appear after the asynchronous preflight
                occupancy check. Detect it before schema repair or seeding
                writes anything, and explicitly withdraw this open's creation
                claim so initialization cleanup cannot delete it. *)
             let stored_initial_data_exists =
               let stored = Datascript.db conn in
               (match Ldb.ent_of_ref stored (Datascript.Ident "logseq.class/Root") with
                | Some _ -> true
                | None -> false)
               && (match Ldb.ent_of_ref stored (Datascript.Ident "logseq.kv/db-type") with
                   | Some e -> Ldb.value e "kv/value" = Some (Datascript.String "db")
                   | None -> false)
             in
             if create_only then begin
               if stored_initial_data_exists then begin
                 fresh_creation := None;
                 failwith "Import target is already in use"
               end;
               (* Only a successfully opened empty database is creation-owned.
                  Earlier failures may be caused by another creator's lock and
                  must never remove that creator's storage. *)
               fresh_creation := Some preserve
             end;
             let sync_download = opt_bool "sync-download-graph?" false opts in
             (* cljs db-fix/check-and-fix-schema! right after
                get-storage-conn, before datoms/initial-data. Skipped on
                sync-download opens: the conn is empty so there is nothing
                to fix, and any entity allocated here (e.g. the
                instant-values-healed marker at eid 1) would collide with
                the verbatim server eids the snapshot import writes — its
                datoms assert a new :db/ident on the colliding entity while
                leaving the marker's :kv/value residue behind.
                heal_instant_values and canonical schema repair run again
                post-import in sync_download. *)
             (if not sync_download then begin
                Worker_db_fix.check_and_fix_schema conn;
                Worker_db_fix.heal_instant_values conn
              end);
             (* cljs bootstrap-transact! on the :datoms/:debug-transit-raw
                open-opts (CLI/node import path). *)
             let datoms =
               match Wire.get "debug-transit-raw" opts with
               | Some t -> Some (debug_transit_raw_to_datoms t)
               | None ->
                   (match Wire.get "datoms" opts with
                    | Some t -> Some (debug_transit_raw_to_datoms t)
                    | None -> None)
             in
             (* An existing sibling can acquire WAL files and search tables on
                open. Validate the incoming data before touching it. *)
             if preserve <> [] then ignore (Endpoint_search.get_search_db repo);
             (match datoms with
              | Some ds -> bootstrap_datoms conn ds
              | None -> ());
             (* cljs ensure-client-ops-cleanup-timer! runs on every open. *)
             ensure_client_ops_cleanup_timer repo;
             (* cljs <create-or-open-db!: on a fresh graph (no initial data,
                not a sync-download, no imported datoms) transact
                build-db-initial-data; run db-migrate on every open. *)
             let initial_data_exists =
               match datoms with
               | Some _ -> false
               | None ->
                   let db = Datascript.db conn in
                   (match Ldb.ent_of_ref db (Datascript.Ident "logseq.class/Root") with
                    | Some _ -> true
                    | None -> false)
                   && (match Ldb.ent_of_ref db (Datascript.Ident "logseq.kv/db-type") with
                       | Some e -> Ldb.value e "kv/value" = Some (Datascript.String "db")
                       | None -> false)
             in
             let initial_tx_report =
               if not
                   (initial_data_exists || Option.is_some datoms
                    || sync_download)
               then
                 let config_content =
                   match Wire.get "config" opts with
                   | Some (Wire.String c) -> c
                   | _ -> Templates.config_edn
                 in
                 let opt_str name =
                   match Wire.get name opts with
                   | Some (Wire.String s) -> Some s
                   | _ -> None
                 in
                 let tx =
                   Sqlite_create_graph.initial_tx_data
                     ~db:(Datascript.db conn)
                     ~config_content
                     ?import_type:
                       (Option.map Ds_wire.value_of_transit
                          (Wire.get "import-type" opts))
                     ?graph_git_sha:(opt_str "graph-git-sha")
                     ?creating_remote_graph:
                       (match Wire.get "creating-remote-graph?" opts with
                        | Some (Wire.Bool b) -> Some b
                        | _ -> None)
                     ()
                 in
                 let tx_meta = [ "initial-db?", Datascript.Bool true ] in
                 match ops with
                 | Some ops when creating_remote_graph ->
                     seed_remote_graph repo db ops conn ~tx_meta tx;
                     None
                 | _ ->
                     let seed () = Datascript.transact_conn conn tx ~tx_meta in
                     Some (if creating_remote_graph then
                             Sync_journal_store.with_durable_write db seed
                           else seed ())
               else None
             in
             (* The remote seed queues its initial cursor with the outbox.
                Also support creating a remote graph from an existing or imported graph. *)
             (if creating_remote_graph && Sync_client_op.get_local_tx repo = None
              then Sync_client_op.update_local_tx repo 0);
             (* cljs (when initial-tx-report (db-sync/handle-local-tx! repo
                initial-tx-report)). *)
             Option.iter (Sync_apply.handle_local_tx repo) initial_tx_report;
             (* cljs (db-sync/reconcile-local-checksum! repo conn) — conn
                stays the server conn for remote graphs (checksums track
                confirmed state) *)
             Sync_client.reconcile_local_checksum repo conn;
             (* Run local migrations on the display projection and enqueue the
                reports before attaching its normal transaction listener. *)
             Sync_replay.split_off_server_if_remote ~listen:false repo;
             match Worker_state.datascript_conn repo with
             | Some conn ->
                 (* Sync downloads open an empty store for the snapshot importer. *)
                 (if not sync_download then begin
                    (match Db_migrate.migrate conn with
                     | Some result -> handle_migrate_result_local_txs repo result
                     | None -> maybe_enqueue_built_in_sync_repair repo conn initial_data_exists);
                    Endpoint_transaction.maybe_run_recycle_gc repo
                  end);
                 Db_listener.listen_db_changes repo conn;
                 Db_worker_effect.pure (Datascript.schema (Datascript.db conn))
             | None ->
                 Db_worker_effect.error
                   (Dispatcher.Exn_info
                      ( "Missing worker graph connection",
                        [
                          (Wire.Keyword "type", Wire.Keyword "db/missing-connection");
                          (Wire.Keyword "repo", Wire.String repo);
                        ] ))
           in
           (* cljs get-dbs opens the vector index beside the search db
              when the platform exposes :vector :open-index (never under
              publishing). *)
           let vector_path = Endpoint_search.vector_index_path repo in
           Db_worker_effect.bind
             (if created_sqlite && (not (Worker_state.publishing ()))
                && Embedding.enabled ()
              then
                Vector_index.open_index ~path:vector_path
                  ~dimension:(Embedding.dimension ())
              else Db_worker_effect.pure None)
             (fun vector_index ->
                ensure_open ();
                (match vector_index with
                 | Some index ->
                     Db_worker_effect.bind
                       (Endpoint_search.vector_index_metadata_matches
                          ~path:vector_path)
                       (fun metadata_matches ->
                          if metadata_matches then begin
                            Worker_state.set_vector_index repo index;
                            finish ()
                          end else begin
                            Search_index.truncate_vector_index (Some index);
                            Db_worker_effect.bind
                              (Endpoint_search.clear_vector_index_metadata
                                 ~path:vector_path)
                              (fun () ->
                                 Worker_state.set_vector_index repo index;
                                 finish ())
                          end)
                 | None -> finish ()))))
        in
        if file_graph_import_creation then
          Db_worker_effect.bind (prepare_file_graph_import ()) (fun () ->
              Db_worker_effect.catch (open_initialized_storage ()) (fun exn ->
                  (* Only this branch owns the pending marker.  A rejected
                     duplicate acquisition must not clear the live import's
                     durability state. *)
                  Db_worker_effect.bind (Import_lifecycle.abandon repo)
                    (fun () -> Db_worker_effect.error exn)))
        else open_initialized_storage ()
      in
      if create_only then
        Db_worker_effect.bind (prepare_fresh_storage repo) start
      else start []
  | _ -> invalid_arg "create-or-open-db expects (repo opts)"

(* A config-carrying open is the graph-creation boundary used by the UI.
   File imports have their own create-only lifecycle and must stay
   exclusive from this reservation so they never acquire the same lock
   twice. *)
let regular_graph_creation_intent opts =
  Wire.get "config" opts <> None
  && not (file_graph_import_creation_opts opts)

let initialize_db ~ensure_open ~before_restore ~fresh_creation args =
  match args with
  | Wire.String repo :: opts_rest ->
      let opts = match opts_rest with t :: _ -> t | [] -> Wire.Nil in
      if not (regular_graph_creation_intent opts) then
        initialize_db_impl ~ensure_open ~before_restore ~fresh_creation args
      else
        let open Db_worker_effect.Infix in
        Import_lifecycle.acquire repo >>= fun acquired ->
        if not acquired then
          Db_worker_effect.error
            (Failure "Graph creation is already in progress for this graph")
        else
          let settle_interrupted_import =
            (* With the browser lifecycle lock held, a pending marker can only
               belong to an unacknowledged interrupted import.  Retire its
               storage before clearing the durable marker so the regular graph
               cannot adopt partial import content.  Non-browser runtimes have
               no cross-process lock authority, so the same marker remains a
               fail-fast barrier instead of a deletion decision. *)
            Db_worker_effect.bind (Import_lifecycle.pending repo) (fun pending ->
                if not pending then Db_worker_effect.pure ()
                else if Runtime_env.kind () = Runtime_env.Browser_worker then
                  Db_worker_effect.bind (Sqlite.db_exists ~repo) (fun storage_exists ->
                      Db_worker_effect.bind
                        (if storage_exists then remove_interrupted_import_storage repo
                         else Db_worker_effect.pure ())
                        (fun () -> Import_lifecycle.clear_pending repo))
                else
                  Db_worker_effect.error
                    (Failure "Cannot create a graph over an interrupted directory import"))
          in
          (* Attach the release before constructing or running any storage
             work.  Even a synchronous construction failure or a marker
             storage failure therefore settles through this finally and
             cannot strand the per-graph lifecycle lock. *)
          let work, work_resolver = Db_worker_effect.wait () in
          let tracked =
            Db_worker_effect.finally work (fun () -> Import_lifecycle.release repo)
          in
          (try
             Db_worker_effect.on_any
               (settle_interrupted_import >>= fun () ->
                initialize_db_impl ~ensure_open ~before_restore ~fresh_creation args)
               (fun value -> Db_worker_effect.wakeup work_resolver value)
               (fun exn -> Db_worker_effect.reject work_resolver exn)
           with exn -> Db_worker_effect.reject work_resolver exn);
          tracked
  | _ -> initialize_db_impl ~ensure_open ~before_restore ~fresh_creation args

(* close-db-aux!: checkpoint + close every sqlite conn, close import
   state, clear the client-ops cleanup timer, drop all per-repo state.
   cljs db-core/close-db-aux! — each step is attempted independently
   and collected errors are thrown together at the end (AggregateError).
   The OPFS pool pause/drop applies only on the pooled runtime. *)
let close_db_aux repo =
  Outliner_tree.clear_page_tree_cache ();
  Db_view.clear_unlinked_mentions_cache ();
  let opening_resolver =
    match Hashtbl.find_opt open_states repo with
    | Some (Opening (_, resolver)) -> Some resolver
    | Some Ready | Some Failed | None -> None
  in
  Hashtbl.replace open_states repo Failed;
  let errors = ref [] in
  let attempt f = try f () with e -> errors := e :: !errors in
  attempt (fun () -> Sync_client.stop_for_repo repo);
  let conns =
    List.filter_map
      (fun kind ->
         match Worker_state.sqlite_conn_of repo kind with
         | Some db -> Some (kind, db)
         | None -> None)
      [ Worker_state.Db; Worker_state.Search; Worker_state.Client_ops ]
  in
  attempt (fun () -> Endpoint_search.clear_search_index_builds repo);
  attempt (fun () -> Endpoint_search.discard_search_listener_work repo);
  attempt (fun () -> Endpoint_search.invalidate_inflight_vector_index_work repo);
  List.iter
    (fun (_, db) ->
       attempt (fun () ->
           ignore
             (Sqlite.exec db ~sql:"PRAGMA wal_checkpoint(TRUNCATE)"
                ~bind:[||])))
    conns;
  (match Sync_state.client_ops_conn_opt repo with
   | Some db
     when not (List.exists (fun (_, d) -> d == db) conns) ->
       attempt (fun () ->
           ignore
             (Sqlite.exec db ~sql:"PRAGMA wal_checkpoint(TRUNCATE)"
                ~bind:[||]))
   | _ -> ());
  (* cljs attempt! invokes close-import-state-for-repo! without awaiting
     its promise — run the effect fire-and-forget; a sync throw is
     collected, an async rejection is not (as cljs). *)
  attempt (fun () ->
      Db_worker_effect.async (fun () ->
          Sync_download.close_import_state_for_repo repo));
  (match Hashtbl.find_opt client_ops_cleanup_timers repo with
   | Some timer ->
       Hashtbl.remove client_ops_cleanup_timers repo;
       attempt (fun () -> Timers.clear timer)
   | None -> ());
  List.iter
    (fun (kind, _) -> Worker_state.drop_sqlite_conn_of repo kind) conns;
  attempt (fun () -> Worker_state.drop_vector_index repo);
  attempt (fun () -> Worker_state.drop_datascript_conn repo);
  attempt (fun () -> Sync_state.drop_server_conn repo);
  Worker_state.drop_pending_local_tx_count repo;
  List.iter
    (fun (_, db) ->
       attempt (fun () ->
           try Sqlite.close db
           with exn ->
             Pending_closes.note repo db;
             raise exn))
    conns;
  List.iter
    (fun db -> attempt (fun () -> Sqlite.close db))
    (Pending_closes.take repo);
  attempt (fun () -> Sync_state.close_client_ops_conn repo);
  if Sqlite.pooled_runtime () then begin
    (* cljs attempt!s .pauseVfs and forgets the pool unconditionally *)
    attempt (fun () -> Sqlite.pause_vfs ~repo);
    Sqlite.drop_pool ~repo
  end;
  Hashtbl.remove open_states repo;
  (match opening_resolver with
   | Some resolver ->
       Db_worker_effect.reject resolver (Failure "Graph open cancelled by close")
   | None -> ());
  (match !errors with
   | [] -> ()
   | es ->
       failwith
         (Printf.sprintf "Graph resources failed to close: %s"
            (String.concat "; "
               (List.map Printexc.to_string (List.rev es)))))

let graph_ready repo =
  match Hashtbl.find_opt open_states repo with
  | Some Ready -> Option.is_some (Worker_state.datascript_conn repo)
  | _ -> false

let open_admitted_db ?before_restore args =
  match args with
  | Wire.String repo :: opts_rest ->
      let opts = match opts_rest with t :: _ -> t | [] -> Wire.Nil in
      let creating_remote_graph = opt_bool "creating-remote-graph?" false opts in
      let current =
        match Worker_state.state_get "git/current-repo" with
        | Some (Wire.String r) -> Some r
        | _ -> None
      in
      (match current with
       | Some c when Graph_dir.same_repo c repo -> ()
       | _ -> Worker_state.reset_deleted_blocks ());
      (* cljs <create-or-open-db!: seed local-tx for a freshly created
         remote graph (client-ops conn may already be open). *)
      (if creating_remote_graph && Sync_state.has_client_ops_conn repo
         && Sync_client_op.get_local_tx repo = None
       then Sync_client_op.update_local_tx repo 0);
      let create_only = opt_bool "create-only?" false opts in
      if create_only && Hashtbl.mem open_states repo then
        Db_worker_effect.error (Failure "Import target is already in use")
      else
      (* Concurrent opens share initialization, but each caller chooses its reply. *)
      Db_worker_effect.map (fun schema ->
        if opt_bool "return-schema?" true opts then
          Wire.Map [ Wire.Keyword "schema", Ds_wire.transit_of_schema schema ]
        else Wire.Map [])
      (match Hashtbl.find_opt open_states repo, Worker_state.datascript_conn repo with
       | Some (Opening _), _ when Option.is_some before_restore ->
           Db_worker_effect.error (Failure "Graph is already opening")
       | Some (Opening (task, _)), _ -> task
       | Some Ready, Some conn -> Db_worker_effect.pure (Datascript.schema (Datascript.db conn))
       | Some Failed, _ ->
           Db_worker_effect.error (Failure "Graph resources are closing")
       | (Some Ready | None), _ ->
           let task, resolver = Db_worker_effect.wait () in
           let fresh_creation = ref None in
           Hashtbl.replace open_states repo (Opening (task, resolver));
           let owns_open () =
             match Hashtbl.find_opt open_states repo with
             | Some (Opening (current, _)) -> current == task
             | Some Ready | Some Failed | None -> false
           in
           let ensure_open () =
             if not (owns_open ()) then failwith "Graph open cancelled by close"
           in
           let initialization =
             Db_worker_effect.bind (Db_worker_effect.pure ()) (fun () ->
                 if opt_bool "close-other-db?" true opts then
                   Hashtbl.fold
                     (fun other _ acc ->
                        if Graph_dir.same_repo repo other then acc else other :: acc)
                     open_states []
                   |> List.iter close_db_aux;
                 Sync_assets.after_asset_writes repo (fun () ->
                     ensure_open ();
                     initialize_db ~ensure_open ~before_restore ~fresh_creation args))
           in
           Db_worker_effect.on_any initialization
             (fun value ->
                if owns_open () then begin
                  Hashtbl.replace open_states repo Ready;
                  Db_worker_effect.wakeup resolver value
                end)
             (fun exn ->
                if owns_open () then begin
                  Hashtbl.replace open_states repo Failed;
                  let error =
                    try close_db_aux repo; exn
                    with cleanup_exn ->
                      Failure
                        (Printf.sprintf "Graph initialization failed: %s; cleanup failed: %s"
                           (Printexc.to_string exn) (Printexc.to_string cleanup_exn))
                  in
                  match !fresh_creation with
                  | None -> Db_worker_effect.reject resolver error
                  | Some preserve ->
                    Db_worker_effect.on_any
                      (remove_created_graph_storage ~preserve repo)
                      (fun () -> Db_worker_effect.reject resolver error)
                      (fun storage_cleanup_exn ->
                         Db_worker_effect.reject resolver
                           (Failure
                              (Printf.sprintf
                                 "Graph initialization failed: %s; created storage cleanup failed: %s"
                                 (Printexc.to_string error)
                                 (Printexc.to_string storage_cleanup_exn))))
                end);
           task)
  | _ -> invalid_arg "create-or-open-db expects (repo opts)"

(* A newly created graph must never reuse an asset path while its previous
   owner is still being deleted, even from another browser worker. *)
let with_graph_lifetime args run =
  match args with
  | Wire.String repo :: _ when Runtime_env.kind () = Runtime_env.Browser_worker ->
      (* The JS lock bridge turns rejected promises into strings. Preserve
         typed failures such as Install_failed for the open recovery path. *)
      let open Db_worker_effect in
      bind (Navigator_locks.request ~name:("logseq-graph-lifetime:" ^ Graph_dir.pool_name repo)
              (fun _ ->
                 try catch (map (fun value -> Ok value) (run ())) (fun exn -> pure (Error exn))
                 with exn -> pure (Error exn)))
        (function Ok value -> pure value | Error exn -> error exn)
  | _ -> run ()

let create_or_open_db ?before_restore args =
  with_graph_lifetime args (fun () ->
  match args with
  | Wire.String repo :: _ when storage_name_too_long repo ->
      (* OPFS can already contain longer names. Check without creating a pool
         so existing graphs remain accessible after the limit is introduced. *)
      if Sqlite.pooled_runtime () then
        Db_worker_effect.bind (Sqlite.db_exists ~repo) (fun exists ->
          if exists then open_admitted_db ?before_restore args
          else Db_worker_effect.error (Failure storage_name_error))
      else Db_worker_effect.error (Failure storage_name_error)
  | Wire.String repo :: _ ->
      Db_worker_effect.bind (check_storage ~create:false repo)
        (fun () -> open_admitted_db ?before_restore args)
  | _ -> open_admitted_db ?before_restore args)

(* cljs sync-crypt/cancel-ui-requests! {:reason <r> :repo repo} *)
let cancel_ui_requests reason repo =
  let (_ : int) =
    Endpoint_state.cancel_ui_requests
      (Wire.Map
         [ (Wire.Keyword "reason", Wire.Keyword reason)
         ; (Wire.Keyword "repo", Wire.String repo) ])
  in
  ()

let close_db_handler reason args =
  let args =
    match args with
    | Wire.Nil :: rest -> Wire.String "" :: rest
    | _ -> args
  in
  match args with
  | Wire.String repo :: _ ->
      cancel_ui_requests reason repo;
      close_db_aux repo;
      Sync_assets.after_asset_writes repo (fun () -> Db_worker_effect.pure Wire.nil)
  | _ -> invalid_arg "close-db expects repo"

let register_close_db () =
  Dispatcher.register "thread-api/close-db" (close_db_handler "close-db")

(* :thread-api/db-sync-close-db [repo] — same as close-db, own reason. *)
let register_db_sync_close_db () =
  Dispatcher.register "thread-api/db-sync-close-db"
    (close_db_handler "db-sync-close-db")

let wire_open_snapshot () =
  Sync_deps.open_snapshot := Some (fun repo install ->
      (* Reserve the normal open lifecycle before yielding to SQLite/OPFS.
         Other opens share this initialization, including recovery. *)
      Sync_state.with_graph_access (fun () ->
          let was_ready = graph_ready repo in
          cancel_ui_requests "db-sync-close-db" repo;
          close_db_aux repo;
          let args =
            [ Wire.String repo
            ; Wire.Map
                [ Wire.Keyword "close-other-db?", Wire.Bool true
                ; Wire.Keyword "sync-download-graph?", Wire.Bool true ] ]
          in
          (* Only recover a live graph when replacement itself failed. A later
             checkpoint failure must keep the new graph fenced from old edits. *)
          let exception Install_failed of exn in
          let before_restore db =
            try install db with exn when was_ready -> raise (Install_failed exn)
          in
          Db_worker_effect.catch (create_or_open_db ~before_restore args) (function
            | Install_failed exn ->
                Db_worker_effect.bind (create_or_open_db args) (fun _ ->
                    Db_worker_effect.error exn)
            | exn -> Db_worker_effect.error exn)))

(* :thread-api/unsafe-unlink-db [repo options?] — cancel requests, close,
   then delete the graph's storage file (node storage root). Internal
   replacement/import callers omit options; only an explicit user graph
   deletion asks for the local-graph-gone broadcast. *)
let unlink_graph_storage args =
  let args =
    match args with
    | Wire.Nil :: rest -> Wire.String "" :: rest
    | _ -> args
  in
  match args with
  | Wire.String repo :: _ ->
      let broadcast_deletion =
        match args with
        | Wire.String _ :: options :: _ ->
            Wire.get "broadcast?" options = Some (Wire.Bool true)
        | _ -> false
      in
      let delete_directory = broadcast_deletion && Runtime_env.kind () = Runtime_env.Native in
      if delete_directory then (
        match Graph_dir.repo_to_encoded_graph_dir_name repo with
        | None | Some ("." | "..") -> invalid_arg "Expected a local graph name"
        | Some _ -> ());
      let background_cleanup =
        match args with
        | Wire.String _ :: options :: _ ->
            Wire.get "background?" options = Some (Wire.Bool true)
        | _ -> false
      in
      let prepared =
        Db_worker_effect.bind (Import_lifecycle.abandon repo) (fun () ->
            if Sqlite.pooled_runtime () then
              Sqlite.prepare_pool ~name:(Graph_dir.pool_name repo)
            else check_storage ~create:false repo)
      in
      Db_worker_effect.bind prepared (fun () ->
      cancel_ui_requests "unsafe-unlink-db" repo;
      Endpoint_import.clear_import_state repo;
      close_db_aux repo;
      Sync_assets.after_asset_writes repo (fun () ->
          (if Sqlite.pooled_runtime () then Sqlite.remove_vfs ~repo
           else
             let dir = db_dir repo in
             let open Db_worker_effect in
             bind (all (List.map remove_file_if_present
                          (search_db_files repo)))
               (fun _ ->
                 (* Replacement imports reopen the admitted directory. Only
                    explicit native deletion also retires its worker. *)
                 if delete_directory then File_sys.remove dir
                 else
                   bind (File_sys.readdir dir) (fun entries ->
                       map (fun _ -> ())
                         (all (List.map (fun name -> File_sys.remove (Filename.concat dir name)) entries)))))
          |> fun removed ->
          Db_worker_effect.bind removed (fun () ->
             if broadcast_deletion && Runtime_env.kind () = Runtime_env.Browser_worker then
               Db_worker_effect.catch (Asset_store.remove_graph_files ~repo) (fun error ->
                   (* The database is already gone. Still notify attached windows. *)
                   prerr_endline ("Graph asset cleanup failed: " ^ Printexc.to_string error);
                   Db_worker_effect.pure ())
             else Db_worker_effect.pure ())
          |> Db_worker_effect.map (fun () ->
             if broadcast_deletion then
               Broadcast.to_clients ~kind:"local-graph-gone"
                 ~transit_payload:
                   (Transit_codec.to_string
                      (Wire.Array
                         [ Wire.Keyword "local-graph-gone"
                         ; Wire.Map
                             [ (Wire.Keyword "repo", Wire.String repo) ] ]));
             if broadcast_deletion || background_cleanup then
               Lifecycle_hooks.local_graph_deleted repo;
             Wire.nil)))
  | _ -> invalid_arg "unsafe-unlink-db expects repo"

let unsafe_unlink_db args =
  with_graph_lifetime args (fun () -> unlink_graph_storage args)

let register_unsafe_unlink_db () =
  Dispatcher.register "thread-api/unsafe-unlink-db" unsafe_unlink_db

(* :thread-api/release-access-handles [repo] — closes any active import
   state and pauses the OPFS pool's access handles; node/native storage
   holds none. *)
let register_release_access_handles () =
  Dispatcher.register "thread-api/release-access-handles" (fun args ->
      let args =
        match args with
        | Wire.Nil :: rest -> Wire.String "" :: rest
        | _ -> args
      in
      match args with
      | Wire.String repo :: _ ->
          Db_worker_effect.bind
            (Sync_download.close_import_state_for_repo repo)
            (fun () ->
              if Sqlite.pooled_runtime () then Sqlite.pause_vfs ~repo;
              Db_worker_effect.pure Wire.nil)
      | _ -> invalid_arg "release-access-handles expects repo")

(* :thread-api/reset-db [repo db-transit] — handler/maintenance.cljs *)
let register_reset_db () =
  Dispatcher.register "thread-api/reset-db" (fun args ->
      let repo =
        match args with
        | Wire.String r :: _ -> r
        | Wire.Nil :: _ | [] -> ""
        | _ -> invalid_arg "repo arg"
      in
      Sync_assets.after_asset_writes repo (fun () ->
          match Worker_state.datascript_conn repo with
          | None -> Db_worker_effect.pure Wire.nil
          | Some conn ->
              (match Option.bind (List.nth_opt args 1) Wire.as_string with
               | Some transit ->
                   let sdb =
                     Ds_wire.serializable_db_of_transit (Transit_codec.of_string transit)
                   in
                   let new_db = Datascript.from_serializable sdb in
                   (* cljs swaps the old conn's eavt storage onto the new db so
                      kvs persistence keeps writing to the same sqlite file. On
                      remote graphs the durable base is the server conn — reset
                      it first, then the display (its own storage wrapper keeps
                      it non-persistent), so the reset can't be silently
                      reverted by the next rebuild. *)
                   let reset_to (conn' : Datascript.conn) : unit =
                     let new_db' =
                       match Datascript.storage (Datascript.db conn') with
                       | Some st -> { new_db with storage_ref = Some st }
                       | None -> new_db
                     in
                     ignore
                       (Datascript.reset_conn
                          ~tx_meta:[ "reset-conn!", Bool true ]
                          conn' new_db')
                   in
                   (match Sync_state.server_conn repo with
                    | Some server_conn -> reset_to server_conn
                    | None -> ());
                   reset_to conn;
                   Db_worker_effect.pure Wire.nil
               | None -> Db_worker_effect.pure Wire.nil)))

(* :thread-api/gc-graph [repo] — handler/maintenance.cljs: a missing or
   unopened repo resolves nil; the graph-last-gc-at tx goes through the
   worker pipeline like cljs ldb/transact!. *)
let register_gc_graph () =
  Dispatcher.register "thread-api/gc-graph" (fun args ->
      let repo =
        match args with
        | Wire.String r :: _ -> r
        | _ -> ""
      in
      (match Worker_state.sqlite_conn repo, Worker_state.datascript_conn repo with
       | Some db, Some conn ->
           Worker_log.info "gc-sqlite-dbs"
             [ ("message", "gc current graph") ];
           Graph_gc.gc_kvs_table ~full_gc:true db;
           Sqlite.exec db ~sql:"VACUUM" ~bind:[||];
           ignore
             (Db_transact.transact
                (Option.value (Sync_state.confirmed_conn repo)
                   ~default:conn)
                [ Wire.Map
                    [ ( Wire.Keyword "db/ident"
                      , Wire.Keyword "logseq.kv/graph-last-gc-at" )
                    ; ( Wire.Keyword "kv/value"
                      , Ds_wire.wire_int64 (Date_time_util.time_ms ()) ) ] ]
                [ "skip-validate-db?", Datascript.Bool true
                ; "persist-op?", Datascript.Bool false ]);
           Db_worker_effect.pure Wire.nil
       | _ -> Db_worker_effect.pure Wire.nil))

(* :thread-api/backup-db-sqlite [repo dst-path] — sqlite backup to dst-path *)
let register_backup_db_sqlite () =
  Dispatcher.register "thread-api/backup-db-sqlite" (fun args ->
      let repo =
        match args with
        | Wire.String r :: _ -> r
        | Wire.Nil :: _ | [] -> ""
        | _ -> invalid_arg "repo arg"
      in
      if repo = "" then Db_worker_effect.pure Wire.nil
      else
      (match Worker_state.sqlite_conn repo with
       | None ->
           (* cljs (throw (ex-info "graph not opened"
              {:code :graph-not-opened :repo repo})) *)
           Db_worker_effect.error
             (Dispatcher.Exn_info
                ( "graph not opened",
                  [ (Wire.Keyword "code", Wire.Keyword "graph-not-opened")
                  ; (Wire.Keyword "repo", Wire.String repo) ] ))
       | Some db ->
           (match Option.bind (List.nth_opt args 1) Wire.as_string with
            | Some dst ->
                (* cljs backup-db!: ensure-dir! dirname, checkpoint-db!,
                   then backup; resolves {:path dst-path}. *)
                if not (Sqlite.pooled_runtime ()) then
                  ignore (File_sys.mkdir_p (Filename.dirname dst));
                Sqlite.checkpoint db;
                (* cljs checks [:sqlite :backup-db] is a platform fn —
                   every runtime here implements Sqlite.backup. *)
                Sqlite.backup db ~dst_path:dst;
                (* Display projections can still reference lazy index pages
                   that are obsolete in the live graph. Compact only the
                   disconnected snapshot so backup retention does not multiply
                   storage garbage or mutate pages that readers still use. *)
                let snapshot_db = Sqlite.open_db ~path:dst in
                Fun.protect
                  ~finally:(fun () -> Sqlite.close snapshot_db)
                  (fun () ->
                     Graph_gc.gc_kvs_table ~full_gc:true snapshot_db;
                     Sqlite.exec snapshot_db ~sql:"VACUUM" ~bind:[||]);
                let fields = [ Wire.Keyword "path", Wire.String dst ] in
                let fields =
                  if Asset_backup.requested (List.nth_opt args 2) then
                    Asset_backup.exclusions repo (Asset_backup.current repo) :: fields
                  else fields
                in
                Db_worker_effect.pure (Wire.Map fields)
            | None -> Db_worker_effect.pure Wire.nil)))

let init () =
  register_init ();
  register_list_db ();
  register_db_exists ();
  Worker_state.close_graph_resources_fn := close_db_aux;
  Dispatcher.register "thread-api/create-or-open-db" (fun args -> create_or_open_db args);
  register_close_db ();
  register_db_sync_close_db ();
  wire_open_snapshot ();
  register_unsafe_unlink_db ();
  register_release_access_handles ();
  register_reset_db ();
  register_gc_graph ();
  register_backup_db_sqlite ()
