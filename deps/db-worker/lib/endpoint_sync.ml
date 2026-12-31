(* :thread-api/db-sync-* endpoints — port of
   frontend.worker.handler.sync plus the db-core sync endpoints in our
   call graph (import state machine, invalidate-search-db,
   rehydrate-large-titles). db-sync-close-db is already registered by
   endpoint_lifecycle; grant-graph-access / ensure-user-rsa-keys belong
   to the crypt package and are intentionally not registered here.

   Endpoint registration is explicit in init ().

   db-sync-invalidate-search-db is registered by endpoint_search.ml —
   not duplicated here; the download path reaches the same truncation via
   Sync_deps.invalidate_search_db (populated by the search package).
*)

open Db_worker_effect.Infix


let pure_nil = Db_worker_effect.pure Wire.Nil

let arg args i =
  match List.nth_opt args i with
  | Some v -> v
  | None -> Wire.Nil

let arg_str args i =
  match arg args i with
  | Wire.String s | Wire.Uuid s -> s
  | _ -> ""

let arg_bool args i default =
  match arg args i with
  | Wire.Bool b -> b
  | _ -> default

let arg_bool_opt args i =
  match arg args i with
  | Wire.Bool b -> Some b
  | _ -> None

let arg_int_opt args i =
  match arg args i with
  | Wire.Int n -> Some n
  | Wire.Int64 n -> Some (Int64.to_int n)
  | _ -> None

(* ---- config ---- *)

let register_set_db_sync_config () =
  Dispatcher.register "thread-api/set-db-sync-config" (fun args ->
       Worker_state.set_db_sync_config
         (Sync_state.non_auth_db_sync_config (arg args 0));
       pure_nil)

let register_get_db_sync_config () =
  Dispatcher.register "thread-api/get-db-sync-config" (fun _ ->
       Db_worker_effect.pure
         (Sync_state.non_auth_db_sync_config (Worker_state.db_sync_config ())))

(* ---- status / lifecycle ---- *)

let register_db_sync_status () =
  Dispatcher.register "thread-api/db-sync-status" (fun args ->
       Db_worker_effect.pure
         (Option.value (Sync_client.status (arg_str args 0))
            ~default:Wire.Nil))

let register_db_sync_stop () =
  Dispatcher.register "thread-api/db-sync-stop" (fun _ ->
       Sync_client.stop () >>= fun () -> pure_nil)

let register_db_sync_remote_graph_deleted () =
  Dispatcher.register "thread-api/db-sync-remote-graph-deleted" (fun args ->
       let repo = arg_str args 0 in
       let graph_id = arg_str args 1 in
       if repo = "" || graph_id = "" then
         invalid_arg "db-sync-remote-graph-deleted: expected repo and graph id";
       let prepared =
         if Sqlite.pooled_runtime () then
           Sqlite.prepare_pool ~name:(Graph_dir.pool_name repo)
         else Db_worker_effect.pure ()
       in
       prepared >>= fun () ->
       Sync_client.remote_graph_deleted repo graph_id;
       pure_nil)

(* Compare and invalidate in one worker turn, before yielding to another
   login. A non-match is an acknowledged no-op, including on retry. *)
let register_db_sync_logout () =
  Dispatcher.register "thread-api/db-sync-logout" (function
    | [Wire.String session] when session <> "" ->
        let matches = Sync_auth.desktop_session () = Some session in
        if matches then
          Sync_client.merge_app_state
            [ Wire.Keyword "auth/id-token", Wire.Nil
            ; Wire.Keyword "auth/access-token", Wire.Nil
            ; Wire.Keyword "auth/refresh-token", Wire.Nil ];
        Db_worker_effect.pure (Wire.Bool matches)
    | _ -> invalid_arg "db-sync-logout: expected desktop session")

let register_db_sync_update_presence () =
  Dispatcher.register "thread-api/db-sync-update-presence" (fun args ->
       (* cljs update-presence! forwards editing-block-uuid verbatim —
          nil stays nil on the wire *)
       Sync_client.update_presence (arg args 0);
       pure_nil)

(* ---- assets ---- *)

let register_db_sync_request_asset_download () =
  Dispatcher.register "thread-api/db-sync-request-asset-download"
    (fun args ->
       Sync_client.request_asset_download (arg_str args 0)
         (arg_str args 1);
       pure_nil)

let register_db_sync_download_missing_assets () =
  Dispatcher.register "thread-api/db-sync-download-missing-assets"
    (fun args ->
       Sync_client.download_missing_assets (arg_str args 0) (arg_str args 1))

let register_db_sync_retry_asset_upload () =
  Dispatcher.register "thread-api/db-sync-retry-asset-upload" (fun args ->
       Sync_client.retry_asset_upload (arg_str args 0)
       >>= fun () -> pure_nil)

(* ---- remote graph management ---- *)

let register_db_sync_list_remote_graphs () =
  Dispatcher.register "thread-api/db-sync-list-remote-graphs" (fun args ->
       (match args with
        | [] -> Db_worker_effect.pure ()
        | [Wire.Map app_state; Wire.Map _ as config] ->
            Sync_client.merge_app_state app_state;
            Worker_state.set_db_sync_config (Sync_state.non_auth_db_sync_config config);
            Endpoint_user.ensure_id_and_access_token ()
        | _ -> invalid_arg "db-sync-list-remote-graphs: expected app state and config")
       >>= fun () ->
       Sync_client.list_remote_graphs ()
       >>= fun graphs -> Db_worker_effect.pure (Wire.Array graphs))

let register_db_sync_upload_graph () =
  Dispatcher.register "thread-api/db-sync-upload-graph" (fun args ->
       Sync_client.upload_graph ?graph_e2ee:(arg_bool_opt args 1) (arg_str args 0))

let register_db_sync_create_remote_graph () =
  Dispatcher.register "thread-api/db-sync-create-remote-graph" (fun args ->
       Sync_client.create_remote_graph (arg_str args 0)
         ~graph_e2ee:(arg_bool args 1 false)
         ~graph_ready_for_use:(arg_bool args 2 true))

let register_db_sync_stop_upload () =
  Dispatcher.register "thread-api/db-sync-stop-upload" (fun args ->
       ignore (Sync_client.stop_upload (arg_str args 0));
       pure_nil)

let register_db_sync_resume_upload () =
  Dispatcher.register "thread-api/db-sync-resume-upload" (fun args ->
       ignore (Sync_client.resume_upload (arg_str args 0));
       pure_nil)

let register_db_sync_upload_stopped () =
  Dispatcher.register "thread-api/db-sync-upload-stopped?" (fun args ->
       Db_worker_effect.pure
         (Wire.Bool (Sync_client.upload_stopped (arg_str args 0))))

(* ---- conflicts ---- *)

let conflict_wire_of (c : Sync_client_op.sync_conflict) : Wire.t =
  Wire.Map
    [ Wire.keyword "id", Wire.Int c.id
    ; Wire.keyword "block-uuid", Wire.Uuid c.block_uuid
    ; Wire.keyword "attr", Wire.Keyword c.attr
    ; Wire.keyword "value", Wire.String c.value
    ; ( Wire.keyword "remote-t"
      , match c.remote_t with Some t -> Wire.Int t | None -> Wire.Nil )
    ; Wire.keyword "created-at", Ds_wire.wire_int64 (Time.epoch_ms_to_int64 c.created_at) ]

let register_db_sync_get_all_block_conflicts () =
  Dispatcher.register "thread-api/db-sync-get-all-block-conflicts"
    (fun args ->
       let repo = arg_str args 0 in
       let grouped =
         List.fold_left
           (fun acc (c : Sync_client_op.sync_conflict) ->
              match List.assoc_opt c.block_uuid acc with
              | Some _ ->
                  List.map
                    (fun (k, v) ->
                       if k = c.block_uuid then (k, v @ [ c ]) else (k, v))
                    acc
              | None -> acc @ [ (c.block_uuid, [ c ]) ])
           []
           (Sync_client_op.get_all_sync_conflicts repo)
       in
       List.iter
         (fun (block_uuid, _) ->
            if not (Sync_state.uuid_string block_uuid) then
              raise
                (Sync_util.ex_info "Expected sync conflict block UUID"
                   [ Wire.keyword "repo", Wire.String repo
                   ; Wire.keyword "block-uuid", Wire.String block_uuid ]))
         grouped;
       Db_worker_effect.pure
         (Wire.Map
            (List.map
               (fun (block_uuid, conflicts) ->
                  ( Wire.String block_uuid
                  , Wire.Array (List.map conflict_wire_of conflicts) ))
               grouped)))

let register_db_sync_clear_block_conflicts () =
  Dispatcher.register "thread-api/db-sync-clear-block-conflicts"
    (fun args ->
       let repo = arg_str args 0 in
       let block_uuid = arg_str args 1 in
       ignore (Sync_client_op.clear_sync_conflicts repo block_uuid);
       Broadcast.to_clients ~kind:"sync-conflicts-updated"
         ~transit_payload:
           (Transit_codec.to_string
              (Wire.Array
                 [ Wire.keyword "sync-conflicts-updated"
                 ; Wire.Map
                     [ Wire.keyword "repo", Wire.String repo
                     ; Wire.keyword "block-uuid", Wire.Uuid block_uuid
                     ; Wire.keyword "conflicts", Wire.Array [] ] ]));
       pure_nil)

(* ---- download ---- *)

let compatible_download_schema = function
  | Wire.String version ->
      (try
         let remote = Db_schema.parse_schema_version (Datascript.String version) in
         remote.sv_major = Db_schema.version.sv_major
       with Failure _ | Invalid_argument _ -> false)
  | _ -> false

let register_db_sync_download_graph_by_id () =
  Dispatcher.register "thread-api/db-sync-download-graph-by-id"
    (fun args ->
       match List.nth_opt args 4 with
       | Some schema when not (compatible_download_schema schema) ->
           Db_worker_effect.error
             (Dispatcher.Exn_info
                ( "Incompatible cloud graph schema version"
                , [ Wire.keyword "code", Wire.keyword "graph-schema-version-mismatch"
                  ; Wire.keyword "app", Wire.String (Db_schema.schema_version_to_string Db_schema.version)
                  ; Wire.keyword "remote-graph", schema ] ))
       | _ ->
           Sync_download.download_graph_by_id ~fresh:(arg_bool args 3 false)
             (arg_str args 0) (arg_str args 1) (arg_bool args 2 false))

let register_db_sync_repair_graph () =
  Dispatcher.register "thread-api/db-sync-repair-graph" (fun args ->
      let repo = arg_str args 0 in
      let running = Option.is_some (Sync_client.current_client repo) in
      Sync_download.repair_graph repo >>= fun result ->
      (if running then Sync_client.start repo else Db_worker_effect.pure ()) >>= fun () ->
      Db_worker_effect.pure result)

(* ---- import state machine (from worker.db-core) ---- *)

let register_db_sync_import_prepare () =
  Dispatcher.register "thread-api/db-sync-import-prepare" (fun args ->
       Sync_download.prepare_import (arg_str args 0)
         (arg_bool args 1 false) (arg_str args 2)
         (Some (arg_bool args 3 true))
         ?total_datoms:(arg_int_opt args 4) ())

let row_of_wire (w : Wire.t) : (int * string * string option) =
  match w with
  | Wire.Array [ Wire.Int addr; Wire.String content ]
  | Wire.List [ Wire.Int addr; Wire.String content ] ->
      (addr, content, None)
  | Wire.Array [ Wire.Int addr; Wire.String content; Wire.String addresses ]
  | Wire.List [ Wire.Int addr; Wire.String content; Wire.String addresses ]
    ->
      (addr, content, Some addresses)
  | _ -> Sync_util.fail_fast "db-sync/invalid-import-row" w

let register_db_sync_import_rows_chunk () =
  Dispatcher.register "thread-api/db-sync-import-rows-chunk" (fun args ->
       let rows =
         match arg args 0 with
         | Wire.Array xs | Wire.List xs -> List.map row_of_wire xs
         | _ -> []
       in
       Sync_download.import_rows_chunk rows (arg_str args 1)
         (arg_str args 2)
       >>= fun ok -> Db_worker_effect.pure (Wire.Bool ok))

let register_db_sync_import_finalize () =
  Dispatcher.register "thread-api/db-sync-import-finalize" (fun args ->
       Sync_download.finalize_import (arg_str args 0) (arg_str args 1)
         (match arg args 2 with
          | Wire.Int n -> n
          | Wire.Int64 n -> Int64.to_int n
          | _ -> 0)
         (arg_str args 3)
       >>= fun () -> pure_nil)

(* ---- misc db-core sync endpoints ---- *)

(* :thread-api/db-sync-start [repo] — db_core.cljs
   (def-thread-api :thread-api/db-sync-start [repo]
     (if (db-sync-dbs-open? repo)
       (db-sync/start! repo)
       (p/do! (start-db! repo {:close-other-db? false})
              (db-sync/start! repo)))).
   start-db! delegates to <create-or-open-db!; the cljs *master-client?
   guard has no worker-side counterpart here (no master-client concept),
   so this opens the db when not already open, same as create-or-open-db
   with :close-other-db? false — then db-sync/start! connects the ws
   client. *)
let register_db_sync_start () =
  Dispatcher.register "thread-api/db-sync-start" (fun args ->
      (match arg args 0 with
       | Wire.String repo ->
           Endpoint_lifecycle.create_or_open_db
             [ Wire.String repo
             ; Wire.Map [ (Wire.keyword "close-other-db?", Wire.Bool false) ] ]
           >>= fun _ -> Sync_client.start repo >>= fun () -> pure_nil
       | _ ->
           raise
             (Dispatcher.Exn_info
                ( "db-sync-start: missing repo arg", [] ))))

let register_db_sync_rehydrate_large_titles () =
  Dispatcher.register "thread-api/db-sync-rehydrate-large-titles"
    (fun args ->
       Sync_client.rehydrate_large_titles_from_db (arg_str args 0)
         (arg_str args 1)
       >>= fun () -> pure_nil)

let init () =
  register_set_db_sync_config ();
  register_get_db_sync_config ();
  register_db_sync_status ();
  register_db_sync_stop ();
  register_db_sync_remote_graph_deleted ();
  register_db_sync_logout ();
  register_db_sync_update_presence ();
  register_db_sync_request_asset_download ();
  register_db_sync_download_missing_assets ();
  register_db_sync_retry_asset_upload ();
  register_db_sync_list_remote_graphs ();
  register_db_sync_upload_graph ();
  register_db_sync_create_remote_graph ();
  register_db_sync_stop_upload ();
  register_db_sync_resume_upload ();
  register_db_sync_upload_stopped ();
  register_db_sync_get_all_block_conflicts ();
  register_db_sync_clear_block_conflicts ();
  register_db_sync_download_graph_by_id ();
  register_db_sync_repair_graph ();
  register_db_sync_import_prepare ();
  register_db_sync_import_rows_chunk ();
  register_db_sync_import_finalize ();
  register_db_sync_start ();
  register_db_sync_rehydrate_large_titles ()
