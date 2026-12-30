(* Port of the export endpoints in frontend.worker.handler.export
   (src/main/frontend/worker/handler/export.cljs), minus validate-db /
   recompute-checksum-diagnostics which live in endpoint_validate.ml,
   plus the binary db-file endpoints from frontend.worker.db-core.
   Endpoint registration is explicit in init (); init () also installs
   Sync_deps.batch_import_edn_fn for outliner-op import-edn-data. *)

open Datascript


let arg args i = List.nth_opt args i

let repo_of args =
  match arg args 0 with
  | Some (Wire.String s) -> s
  | Some Wire.Nil | None -> ""
  | _ -> "" (* cljs: conn lookup misses on any non-string arg *)

let value_arg args i =
  match arg args i with
  | Some w -> Ds_wire.value_of_transit w
  | None -> Nil

(* :thread-api/export-get-debug-datoms [repo] *)
let export_get_debug_datoms args =
  let repo = repo_of args in
  match Worker_state.datascript_conn repo with
  | None -> Db_worker_effect.pure Wire.Nil
  | Some conn ->
      Db_worker_effect.pure
        (Wire.Array
           (List.map
              (fun d -> Wire.Tagged ("datascript/Datom", Ds_wire.transit_of_datom d))
              (Worker_export.get_debug_datoms conn)))

let register_export_get_debug_datoms () =
  Dispatcher.register "thread-api/export-get-debug-datoms"
    export_get_debug_datoms

(* :thread-api/export-get-all-page->content [repo options] *)
let export_get_all_page_content args =
  let repo = repo_of args in
  let options_v = value_arg args 1 in
  match Worker_state.datascript_conn repo with
  | None -> Db_worker_effect.pure Wire.Nil
  | Some conn ->
      let pairs =
        Worker_export.get_all_page_content (Datascript.db conn) options_v
      in
      Db_worker_effect.pure
        (Wire.Array
           (List.map
              (fun (name, content) ->
                Wire.Array
                  [ (match name with
                     | Some s -> Wire.String s
                     | None -> Wire.Nil)
                  ; Wire.String content
                  ])
              pairs))

let register_export_get_all_page_to_content () =
  Dispatcher.register "thread-api/export-get-all-page->content"
    export_get_all_page_content

(* :thread-api/export-get-all-markdown-files [repo options] — whole-graph
   markdown files after master's export-helper post-processing. *)
let export_get_all_markdown_files args =
  let repo = repo_of args in
  let options_v = value_arg args 1 in
  match Worker_state.datascript_conn repo with
  | None -> Db_worker_effect.pure Wire.Nil
  | Some conn ->
      let files =
        Worker_export.export_all_markdown_files (Datascript.db conn) options_v
      in
      Db_worker_effect.pure
        (Wire.Array
           (List.map
              (fun (path, content) ->
                Wire.Array [ Wire.String path; Wire.String content ])
              files))

let register_export_get_all_markdown_files () =
  Dispatcher.register "thread-api/export-get-all-markdown-files"
    export_get_all_markdown_files

(* :thread-api/export-get-blocks-data [repo root-block-uuids-or-page-uuid opts content-config] *)
let export_get_blocks_data args =
  let repo = repo_of args in
  let uuids_v = value_arg args 1 in
  let opts_v = value_arg args 2 in
  let content_config_v = value_arg args 3 in
  match Worker_state.datascript_conn repo with
  | None -> Db_worker_effect.pure Wire.Nil
  | Some conn ->
      Db_worker_effect.pure
        (let data =
           Worker_export.get_blocks_export_data
             (Datascript.db conn) uuids_v opts_v content_config_v
         in
         Ds_wire.transit_of_value
           (Map
              [ Keyword "content", String data.Worker_export.export_data_content
              ; Keyword "format", data.Worker_export.export_data_format
              ; Keyword "title", data.Worker_export.export_data_title ]))

let register_export_get_blocks_data () =
  Dispatcher.register "thread-api/export-get-blocks-data"
    export_get_blocks_data

(* :thread-api/export-blocks-as-format [repo root-block-uuids-or-page-uuid
   format-type options content-config] — worker-export/export-blocks-as-format. *)
let export_blocks_as_format args =
  let repo = repo_of args in
  let uuids_v = value_arg args 1 in
  let format_type_v = value_arg args 2 in
  let options_v = value_arg args 3 in
  let content_config_v = value_arg args 4 in
  match Worker_state.datascript_conn repo with
  | None -> Db_worker_effect.pure Wire.Nil
  | Some conn ->
      (match Worker_export.export_format_of_value format_type_v with
       | Some format_type ->
           let options_v =
             match format_type with
             | Worker_export.Format_html ->
                 Clj_value.map_assoc options_v "graph-name"
                   (String (Common_config.strip_leading_db_version_prefix repo))
             | _ -> options_v
           in
           Db_worker_effect.pure
             (Wire.String
                (Worker_export.export_blocks_as_format
                   (Datascript.db conn) uuids_v format_type options_v
                   content_config_v))
       | None ->
           raise
             (Dispatcher.Exn_info
                ( "Unsupported worker export format"
                , [ ( Wire.Keyword "format-type"
                    , Ds_wire.transit_of_value format_type_v )
                  ; ( Wire.Keyword "message"
                    , Wire.String
                        "Use :thread-api/export-get-blocks-data and format outside \
                         the DB worker." ) ] )))

let register_export_blocks_as_format () =
  Dispatcher.register "thread-api/export-blocks-as-format"
    export_blocks_as_format

(* --- binary export/import endpoints (frontend.worker.db-core) --- *)

let repo_arg0 = repo_of

(* A snapshot taken before a successful checkpoint can silently omit the
   newest WAL commits. Export must fail rather than produce that partial
   snapshot. *)
let checkpoint_before_export (db : Sqlite.db) = Sqlite.checkpoint db

let export_db_binary ~zip args =
  let repo = repo_arg0 args in
  let open Db_worker_effect.Infix in
  Endpoint_lifecycle.check_storage ~create:false repo >>= fun () ->
  (match Worker_state.sqlite_conn repo with
   | Some db -> checkpoint_before_export db
   | None -> ());
  Db_worker_effect.bind
    (Sqlite.prepare_pool ~name:(Graph_dir.pool_name repo))
    (fun () ->
      let snapshot =
        if zip then Some (Asset_backup.current repo)
        else None
      in
      Db_worker_effect.map
        (fun data ->
          match snapshot with
          | None -> Wire.Binary data
          | Some ((_, confirmed) as db) ->
              Wire.Map [ Wire.Keyword "database", Wire.Binary data
                       ; Asset_backup.exclusions repo db
                       ; Asset_backup.required confirmed ])
        (Sqlite.export_file ~name:(Graph_dir.pool_name repo)
           ~dir:(Endpoint_lifecycle.db_dir repo) ~path:"/db.sqlite"))

(* :thread-api/export-client-ops-db-binary [repo] — try candidate db-file
   paths until one exports (cljs <export-db-file-with-paths). *)
let export_client_ops_db_binary args =
  let repo = repo_arg0 args in
  let open Db_worker_effect.Infix in
  Endpoint_lifecycle.check_storage ~create:false repo >>= fun () ->
  (match Sync_state.client_ops_conn_opt repo with
   | Some db -> checkpoint_before_export db
   | None -> ());
  Db_worker_effect.bind
    (Sqlite.prepare_pool ~name:(Graph_dir.pool_name repo))
    (fun () ->
      let name = Graph_dir.pool_name repo in
      let dir = Endpoint_lifecycle.db_dir repo in
      (* cljs export-paths, in order: the opened db's filename
         (repoDir-relative for node, pool name for OPFS), then the
         historical layout candidates. *)
      let opened_path =
        match Sync_state.client_ops_conn_opt repo with
        | Some db ->
            let f = Sqlite.filename db in
            if Sqlite.pooled_runtime () || Filename.is_relative f then f
            else begin
              let prefix =
                if String.length dir > 0 && dir.[String.length dir - 1] = '/'
                then dir
                else dir ^ "/"
              in
              let prefix_len = String.length prefix in
              if String.length f > prefix_len && String.sub f 0 prefix_len = prefix
              then String.sub f prefix_len (String.length f - prefix_len)
              else ""
            end
        | None -> ""
      in
      let candidates =
        [ opened_path
        ; "client-ops-/db.sqlite"
        ; "client-ops-db.sqlite"
        ; "/client-ops-db.sqlite"
        ; "client-ops/db.sqlite"
        ; "/client-ops/db.sqlite"
        ; "client-ops//db.sqlite"
        ; "/client-ops//db.sqlite"
        ; "client-ops-/db.sqlite"
        ; "/client-ops-/db.sqlite" ]
        |> List.filter (fun s -> Unicode.trim s <> "")
        |> List.fold_left (fun acc s -> if List.mem s acc then acc else acc @ [ s ]) []
      in
      let rec try_export = function
        | [] -> Db_worker_effect.pure Wire.Nil
        | path :: rest ->
            Db_worker_effect.catch
              (Db_worker_effect.map
                 (fun data -> Wire.Binary data)
                 (Sqlite.export_file ~name ~dir ~path))
              (fun _ -> try_export rest)
      in
      try_export candidates)

let register_export_client_ops_db_binary () =
  Dispatcher.register "thread-api/export-client-ops-db-binary"
    export_client_ops_db_binary

(* Reserve the pool across the asynchronous existence check and rollback.
   Concurrent imports must not overwrite or remove one another's files. *)
let importing_pools = Hashtbl.create 4

let import_into_fresh_pool ~repo ~name import =
  let open Db_worker_effect.Infix in
  (* Reject impossible storage names before prepare_pool creates the
     browser OPFS directory that import rollback cannot remove. *)
  Endpoint_lifecycle.validate_graph_storage_name repo >>= fun () ->
  let busy () = Db_worker_effect.error (Failure "Import target is already in use") in
  if Hashtbl.mem importing_pools name then busy ()
  else begin
    Hashtbl.add importing_pools name ();
    Db_worker_effect.finally
      (Endpoint_lifecycle.prepare_fresh_storage repo >>= fun preserve ->
         Sqlite.prepare_pool ~name >>= fun () ->
         Db_worker_effect.catch (import ()) (fun exn ->
             Endpoint_lifecycle.close_db_aux repo;
             Endpoint_lifecycle.remove_created_graph_storage ~preserve repo
             >>= fun () -> Db_worker_effect.error exn))
      (fun () ->
         Hashtbl.remove importing_pools name;
         Db_worker_effect.pure ())
  end

let remove_if_exists path =
  let open Db_worker_effect.Infix in
  File_sys.exists path >>= function
  | true -> File_sys.remove path
  | false -> Db_worker_effect.pure ()

let reset_detached_import_side_stores repo =
  (match Worker_state.sqlite_conn_of repo Worker_state.Search with
   | Some db -> Search_index.truncate_table db
   | None -> ());
  Search_index.truncate_vector_index (Worker_state.vector_index repo);
  Sync_client_op.reset_detached_graph_state repo

let sqlite_import_open_options ~close_other_db preserved_uuid =
  [ Wire.Keyword "import-type", Wire.Keyword "sqlite-db"
  ; Wire.Keyword "close-other-db?", Wire.Bool close_other_db ]
  @
  match preserved_uuid with
  | Some uuid -> [ Wire.Keyword "import-preserved-local-uuid", Wire.String uuid ]
  | None -> []

let validate_sqlite_import_file ~name ~path =
  let db = Sqlite.open_db_pool ~name ~path in
  Fun.protect
    ~finally:(fun () -> try Sqlite.close db with _ -> ())
    (fun () ->
       let rows = Sqlite.query db ~sql:"pragma quick_check" ~bind:[||] in
       let integrity_ok =
         match rows with
         | [ row ] when Array.length row = 1 -> row.(0) = Sqlite.Text "ok"
         | _ -> false
       in
       if not integrity_ok then failwith "SQLite import failed its integrity check";
       match Common_sqlite.restore_storage_conn (Graph_store.storage db) with
       | Some _ -> ()
       | None -> failwith "SQLite import is missing its DataScript root")

(* Validate the replacement before touching the live graph, then move it
   into place only after the old database has checkpointed and closed. The
   backup copy lets a failed reopen roll back to the old database. *)
let import_existing_sqlite_db_with ~repo ~name stage_temp =
  let open Db_worker_effect.Infix in
  let dir = Endpoint_lifecycle.db_dir repo in
  let target = Endpoint_lifecycle.db_path repo in
  let preserved_uuid =
    match Worker_state.datascript_conn repo with
    | Some conn -> Graph_import_identity.local_uuid_string (Datascript.db conn)
    | None -> None
  in
  let suffix = Uuid_gen.uuid () in
  let temp = target ^ ".import-" ^ suffix in
  let backup = target ^ ".backup-" ^ suffix in
  let cleanup_temp () =
    Db_worker_effect.all
      (List.map remove_if_exists
         [ temp; temp ^ "-wal"; temp ^ "-shm"; temp ^ "-journal" ])
    >>= fun _ -> Db_worker_effect.pure ()
  in
  let install =
    Endpoint_lifecycle.check_storage ~create:false repo >>= fun () ->
    File_sys.mkdir_p dir >>= fun () ->
    Endpoint_lifecycle.check_storage ~create:true repo >>= fun () ->
    stage_temp temp >>= fun () ->
    validate_sqlite_import_file ~name ~path:temp;
    Db_worker_effect.all
      (List.map remove_if_exists [ temp ^ "-wal"; temp ^ "-shm"; temp ^ "-journal" ])
    >>= fun _ ->
    Endpoint_lifecycle.close_db_aux repo;
    (File_sys.exists target >>= function
     | true -> File_sys.copy_file target backup >>= fun () -> Db_worker_effect.pure true
     | false -> Db_worker_effect.pure false)
    >>= fun has_backup ->
    Db_worker_effect.all
      (List.map remove_if_exists
         [ target ^ "-wal"; target ^ "-shm"; target ^ "-journal" ])
    >>= fun _ ->
    File_sys.rename temp target >>= fun () ->
    Db_worker_effect.catch
      (Endpoint_lifecycle.create_or_open_db
         [ Wire.String repo
         ; Wire.Map (sqlite_import_open_options ~close_other_db:true preserved_uuid) ]
       >>= fun _ ->
       reset_detached_import_side_stores repo;
       Db_worker_effect.pure Wire.Nil)
      (fun exn ->
         (try Endpoint_lifecycle.close_db_aux repo with _ -> ());
         remove_if_exists target >>= fun () ->
         (if has_backup then
            File_sys.copy_file backup target >>= fun () -> remove_if_exists backup
          else Db_worker_effect.pure ())
         >>= fun () -> Db_worker_effect.error exn)
    >>= fun result ->
    Db_worker_effect.catch (remove_if_exists backup) (fun _ -> Db_worker_effect.pure ())
    >>= fun () -> Db_worker_effect.pure result
  in
  Db_worker_effect.finally install cleanup_temp

let import_existing_sqlite_db ~repo ~name data =
  import_existing_sqlite_db_with ~repo ~name (fun temp ->
      File_sys.write_binary temp data)

(* :thread-api/import-db-binary [repo data] *)
let import_db_binary args =
  let repo = repo_arg0 args in
  let data =
    (* cljs passes a Uint8Array; transit Binary arrives as a byte string,
       tolerate vectors of ints too (import-file-payload convention). *)
    match Ds_wire.value_of_transit (Option.value ~default:Wire.Nil (arg args 1)) with
    | String s -> s
    | Vector vs | List vs | Set vs -> Ds_wire.bytes_of_values vs
    | _ -> invalid_arg "import-db-binary: missing data arg"
  in
  let open Db_worker_effect.Infix in
  let name = Graph_dir.pool_name repo in
  let fresh = Sqlite.pooled_runtime () || Option.bind (arg args 2) (Wire.get "fresh?") = Some (Wire.Bool true) in
  let import () =
    (if Sqlite.pooled_runtime () then Db_worker_effect.pure ()
     else File_sys.mkdir_p (Endpoint_lifecycle.db_dir repo)) >>= fun () ->
    Endpoint_lifecycle.check_storage ~create:true repo >>= fun () ->
    Sqlite.import_db ~name ~dir:(Endpoint_lifecycle.db_dir repo) ~path:"/db.sqlite" data
    >>= fun () ->
    Endpoint_lifecycle.create_or_open_db
      [ Wire.String repo
      ; Wire.Map (sqlite_import_open_options ~close_other_db:(not fresh) None) ]
    >>= fun _ ->
    reset_detached_import_side_stores repo;
    Db_worker_effect.pure Wire.Nil
  in
  if Unicode.trim repo = "" then Db_worker_effect.pure Wire.Nil
  (* In the browser, keep the current graph editable until navigation. *)
  else if fresh then import_into_fresh_pool ~repo ~name import
  else begin
    Endpoint_lifecycle.validate_graph_storage_name repo >>= fun () ->
    Sqlite.prepare_pool ~name >>= fun () -> import_existing_sqlite_db ~repo ~name data
  end

let valid_import_id id =
  String.length id = 32 &&
  String.for_all (function
      | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-' | '_' -> true
      | _ -> false) id

(* The CLI stages a private copy under the destination graph. The worker
   consumes it by rename without accepting a caller-supplied host path. *)
let import_db_file args =
  let open Db_worker_effect.Infix in
  let repo = repo_arg0 args in
  match arg args 1 with
  | Some (Wire.String id) when valid_import_id id && Unicode.trim repo <> "" ->
      let name = Graph_dir.pool_name repo in
      let dir = Filename.concat (Endpoint_lifecycle.db_dir repo) (".sqlite-import-" ^ id) in
      let source = Filename.concat dir "db.sqlite" in
      Endpoint_lifecycle.validate_graph_storage_name repo >>= fun () ->
      File_sys.is_symbolic_link dir >>= fun linked_dir ->
      if linked_dir then Db_worker_effect.error (Failure "Invalid SQLite staging directory")
      else
        File_sys.is_symbolic_link source >>= fun linked_file ->
        File_sys.is_file source >>= fun regular ->
        if linked_file || not regular then Db_worker_effect.error (Failure "Invalid SQLite staging file")
        else
          Sqlite.prepare_pool ~name >>= fun () ->
          import_existing_sqlite_db_with ~repo ~name (File_sys.rename source)
  | _ -> Db_worker_effect.error (Invalid_argument "import-db-file: invalid staging id")

(* cljs :export/error-unexpected notification posted via
   platform/post-message!; OCaml posts to all clients like the other
   notification fanouts. *)
let post_export_error_notification () : unit =
  Broadcast.to_clients ~kind:"notification"
    ~transit_payload:
      (Transit_codec.to_string
         (Wire.Array
            [ Wire.keyword "notification"
            ; Wire.Array
                [ Wire.Nil; Wire.keyword "error"; Wire.Nil; Wire.Nil; Wire.Nil
                ; Wire.Map [ Wire.keyword "i18n-key", Wire.keyword "export/error-unexpected" ] ] ]))

(* :thread-api/export-edn [repo options] *)
let export_edn_endpoint args =
  let repo = repo_of args in
  let opts = Option.value (arg args 1) ~default:Wire.Nil in
  let notify = Cljs_map.get opts "notify-clients?" <> Some (Wire.Bool false) in
  let options_v = Ds_wire.value_of_transit (Cljs_map.dissoc opts "notify-clients?") in
  try
    match Worker_state.datascript_conn repo with
    | None -> failwith "graph not opened"
    | Some conn ->
        let v =
          Sqlite_export.build_export (Datascript.db conn) options_v
        in
        Db_worker_effect.pure (Ds_wire.transit_of_value v)
  with e ->
    if notify then post_export_error_notification ();
    Db_worker_effect.pure
      (Wire.Map
         [ Wire.keyword "export-edn-error", Wire.String (Printexc.to_string e) ])

let register_validate_export () =
  Dispatcher.register "thread-api/validate-export" (fun args ->
  let validation = Sqlite_export.validate_export (value_arg args 0) in
  Db_worker_effect.pure (Wire.Map (match validation.error with
    | None -> []
    | Some error -> [Wire.keyword "error", Wire.String error])))

(* :thread-api/import-edn [repo export-edn] *)
let import_edn_endpoint args =
  let repo = repo_of args in
  match Worker_state.datascript_conn repo with
  | None -> invalid_arg "graph not opened"
  | Some conn -> (
      let db = Datascript.db conn in
      let preserved_uuid = Graph_import_identity.local_uuid_string db in
      let export_edn_v = value_arg args 1 in
      let whole_graph = Sqlite_export.datom_export export_edn_v in
      match Sqlite_export.build_import export_edn_v db None with
      | Error e ->
          Db_worker_effect.pure (Wire.Map [ Wire.keyword "error", Wire.String e ])
      | Ok _ as txs_r -> (
          (* incremental writes validate only the entities they touch —
             pre-existing invalid entities elsewhere in the graph must not
             block unrelated imports forever *)
          let validation =
            Sqlite_export.validate_import_txs ~validate_scope:Tx txs_r db
          in
          match validation.error with
          | Some e ->
              Db_worker_effect.pure (Wire.Map [ Wire.keyword "error", Wire.String e ])
          | None ->
              if whole_graph && Sync_client.graph_remote db then
                Db_worker_effect.pure
                  (Wire.Map
                     [ Wire.keyword "error"
                     , Wire.String "Cannot replace a synced graph with a whole-graph EDN import" ])
              else begin
                let tx_ops =
                  Sqlite_build.tx_ops_of_values db validation.valid_tx_data
                  @
                  if whole_graph then Graph_import_identity.tx_ops db ~preserved_uuid
                  else []
                in
                ignore
                  (Db_tx.transact
                     ~tx_meta:
                       (("logseq.db.sqlite.export/imported-data?", Bool true)
                        :: if whole_graph then [ "persist-op?", Bool false ] else [])
                     conn tx_ops);
                if whole_graph then reset_detached_import_side_stores repo;
                Db_worker_effect.pure
                  (Wire.Map
                     [ ( Wire.keyword "tx-count"
                       , Wire.Int (List.length validation.valid_tx_data) ) ])
              end))

(* File imports stage a fresh graph without switching the active graph.
   Existing-graph EDN paste continues to use the outliner operation. *)
let import_graph args =
  let open Db_worker_effect.Infix in
  let repo = repo_arg0 args in
  let options, edn =
    match arg args 1 with
    | Some (Wire.Map _ as opts) ->
        (match Wire.get "debug-transit-raw" opts, Wire.get "edn" opts, Wire.get "config" opts with
         | Some (Wire.String _ as raw), None, None ->
             [ Wire.keyword "import-type", Wire.keyword "debug-transit"
             ; Wire.keyword "debug-transit-raw", raw ], None
         | None, Some (Wire.Map _ as data), Some config ->
             [ Wire.keyword "config", config ], Some data
         | _ -> invalid_arg "Expected a graph export")
    | _ -> invalid_arg "Missing graph import options"
  in
  let import () =
    Endpoint_lifecycle.create_or_open_db
      [ Wire.String repo; Wire.Map ((Wire.keyword "close-other-db?", Wire.Bool false) :: options) ]
    >>= fun _ ->
    match edn with
    | None -> Db_worker_effect.pure (Wire.Bool true)
    | Some data ->
        import_edn_endpoint [Wire.String repo; data] >>= fun result ->
        (match Wire.get "error" result with
         | Some (Wire.String error) -> Db_worker_effect.error (Failure error)
         | _ -> Db_worker_effect.pure (Wire.Bool true))
  in
  if Unicode.trim repo = "" then invalid_arg "Missing graph import target";
  import_into_fresh_pool ~repo ~name:(Graph_dir.pool_name repo) import

(* outliner-op import-edn-data — installed as Sync_deps.batch_import_edn_fn
   so "batch-import-edn" ops work through the same code path. *)
let import_edn_data (conn : conn) (export_map_w : Wire.t)
    (import_options_w : Wire.t) : Wire.t option =
  let export_map = Ds_wire.value_of_transit export_map_w in
  let import_options = Ds_wire.value_of_transit import_options_w in
  let import_options_m = Sqlite_build.bm_of_value import_options in
  let tx_meta_v = Sqlite_build.bm_get import_options_m "tx-meta" in
  let db = Datascript.db conn in
  let error_result msg =
    Some (Wire.Map [ Wire.keyword "error", Wire.String msg ])
  in
  match
    (try
       let current_block =
         match Sqlite_build.bm_get import_options_m "current-block" with
         | Nil -> None
         | Map _ as value ->
             let block = Sqlite_build.bm_of_value value in
             (match Sqlite_build.bm_get block "block/uuid" with
              | Uuid uuid -> entity db (Lookup_ref ("block/uuid", Uuid uuid))
              | _ -> invalid_arg "current-block requires :block/uuid")
         | _ -> invalid_arg "current-block requires a block map"
       in
       Sqlite_export.build_import export_map db current_block
     with e ->
       Worker_log.error "Import EDN error: "
         [ ("error", Printexc.to_string e) ];
       Error
         "An unexpected error occurred building the import. See the \
          javascript console for details.")
  with
  | Error e -> error_result e
  | Ok _ as txs_r -> (
      let validate_scope =
        match Sqlite_build.bm_get import_options_m "validate-scope" with
        | Keyword "tx" -> Some Sqlite_export.Tx
        | Keyword "graph" -> Some Sqlite_export.Graph
        | Nil -> None
        | _ -> invalid_arg "Invalid validate-scope (expected :graph or :tx)"
      in
      let validation =
        Sqlite_export.validate_import_txs ?validate_scope txs_r db
      in
      match validation.error with
      | Some e -> error_result e
      | None -> (
          let extra_tx_meta =
            match tx_meta_v with
            | Map kvs ->
                List.filter_map
                  (fun (k, v) ->
                    match k with
                    | Keyword a -> Some (a, v)
                    | _ -> None)
                  kvs
            | _ -> []
          in
          try
            let tx_ops =
              Sqlite_build.tx_ops_of_values db validation.valid_tx_data
            in
            ignore
              (Db_tx.transact
                 ~tx_meta:
                   (("logseq.db.sqlite.export/imported-data?", Bool true)
                    :: extra_tx_meta)
                 conn tx_ops);
            None
          with e ->
            (* cljs (js/console.error "Unexpected Import EDN error:" e) *)
            Worker_log.error "Unexpected Import EDN error:"
              [ ("error", Printexc.to_string e) ];
            error_result
              ("Unexpected Import EDN error: "
               ^ Edn_util.pr_str (String (Dispatcher.exn_message e)))))

(* :thread-api/build-publishing-html [repo options] *)
let build_publishing_html args =
  let repo = repo_of args in
  let options_v = value_arg args 1 in
  match Worker_state.datascript_conn repo with
  | None -> Db_worker_effect.pure Wire.Nil
  | Some conn ->
      Db_worker_effect.pure
        (Ds_wire.transit_of_value
           (Publishing_html.build_html (Datascript.db conn) options_v))

let register_build_publishing_html () =
  Dispatcher.register "thread-api/build-publishing-html" build_publishing_html

let init () =
  register_export_get_debug_datoms ();
  register_export_get_all_page_to_content ();
  register_export_get_all_markdown_files ();
  register_export_get_blocks_data ();
  register_export_blocks_as_format ();
  Dispatcher.register "thread-api/export-db-binary" (export_db_binary ~zip:false);
  Dispatcher.register "thread-api/export-zip-snapshot" (export_db_binary ~zip:true);
  register_export_client_ops_db_binary ();
  Dispatcher.register "thread-api/import-db-binary" import_db_binary;
  Dispatcher.register "thread-api/import-db-file" import_db_file;
  Dispatcher.register "thread-api/export-edn" export_edn_endpoint;
  register_validate_export ();
  Dispatcher.register "thread-api/import-graph" import_graph;
  Dispatcher.register "thread-api/import-edn" import_edn_endpoint;
  Sync_deps.batch_import_edn_fn := Some import_edn_data;
  register_build_publishing_html ()
