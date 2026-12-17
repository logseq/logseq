let initialized = ref false

(* Endpoint modules cannot depend on Sync_client because it is part of
   their own implementation dependency graph. Wire the reverse direction
   here, where both sides are visible, instead of dispatching through
   thread-api strings inside the worker. *)
let wire_endpoint_capabilities () =
  let invoke_direct f args =
    try f args with exn -> Db_worker_effect.error exn
  in
  let ignore_wire task = Db_worker_effect.map (fun _ -> ()) task in
  Sync_deps.close_db :=
    Some
      (fun repo ->
         ignore_wire
           (invoke_direct
              (Endpoint_lifecycle.close_db_handler "db-sync-close-db")
              [ Wire.String repo ]));
  Sync_deps.unlink_db :=
    Some
      (fun repo ->
         ignore_wire
           (invoke_direct Endpoint_lifecycle.unsafe_unlink_db
              [ Wire.String repo ]));
  Sync_deps.invalidate_search_db :=
    Some
      (fun repo ->
         ignore_wire
           (invoke_direct Endpoint_search.invalidate_search_db
              [ Wire.String repo ]));
  Sync_deps.create_or_open_db :=
    Some
      (fun repo opts ->
         invoke_direct Endpoint_lifecycle.create_or_open_db
           [ Wire.String repo; opts ])

let validate_capabilities () =
  let check name wired =
    if not wired then
      invalid_arg ("worker capability is not wired: " ^ name)
  in
  check "batch_import_edn" (Option.is_some !Sync_deps.batch_import_edn_fn);
  check "canonical_blocks" (Option.is_some !Sync_deps.canonical_blocks_fn);
  check "capture_error" (Option.is_some !Sync_deps.capture_error);
  check "close_db" (Option.is_some !Sync_deps.close_db);
  check "create_or_open_db" (Option.is_some !Sync_deps.create_or_open_db);
  check "decrypt_bytes" (Option.is_some !Sync_deps.decrypt_bytes);
  check "decrypt_snapshot_datoms_batch" (Option.is_some !Sync_deps.decrypt_snapshot_datoms_batch);
  check "decrypt_text_value" (Option.is_some !Sync_deps.decrypt_text_value);
  check "decrypt_tx_data" (Option.is_some !Sync_deps.decrypt_tx_data);
  check "encrypt_bytes" (Option.is_some !Sync_deps.encrypt_bytes);
  check "encrypt_datoms" (Option.is_some !Sync_deps.encrypt_datoms);
  check "encrypt_text_value" (Option.is_some !Sync_deps.encrypt_text_value);
  check "encrypt_tx_data" (Option.is_some !Sync_deps.encrypt_tx_data);
  check "ensure_graph_aes_key" (Option.is_some !Sync_deps.ensure_graph_aes_key);
  check "ensure_user_rsa_keys" (Option.is_some !Sync_deps.ensure_user_rsa_keys);
  check "fetch_graph_aes_key_for_download" (Option.is_some !Sync_deps.fetch_graph_aes_key_for_download);
  check "fetch_json" (Option.is_some !Sync_deps.fetch_json);
  check "grant_graph_access" (Option.is_some !Sync_deps.grant_graph_access);
  check "graph_e2ee" (Option.is_some !Sync_deps.graph_e2ee);
  check "http_send_stream" (Option.is_some !Sync_deps.http_send_stream);
  check "invalidate_search_db" (Option.is_some !Sync_deps.invalidate_search_db);
  check "open_snapshot" (Option.is_some !Sync_deps.open_snapshot);
  check "preflight_upload_e2ee" (Option.is_some !Sync_deps.preflight_upload_e2ee);
  check "rehydrate_large_titles" (Option.is_some !Sync_deps.rehydrate_large_titles);
  check "repair_confirmed_base" (Option.is_some !Sync_deps.repair_confirmed_base);
  check "search_truncate_table" (Option.is_some !Sync_deps.search_truncate_table);
  check "unlink_db" (Option.is_some !Sync_deps.unlink_db);
  check "transact_pipeline" (Option.is_some !Db_tx.transact_pipeline_fn);
  check "validate_tx_report" (Option.is_some !Db_tx.validate_tx_report_fn);
  check "transact_invalid_callback" (Option.is_some !Db_tx.transact_invalid_callback);
  check "render_search_blocks" (Option.is_some !Render_deps.search_blocks_fn);
  check "render_result_transform" (Option.is_some !Render_deps.result_transform_fn)

let init () =
  if not !initialized then begin
    (* Compose the worker explicitly: platform capabilities first, then
       endpoint modules. Registration is a startup operation owned here,
       not a module-load side effect. *)
    Sync_util.init ();
    Sync_download.init ();
    Worker_pipeline.init ();
    Sync_replay.init ();
    Db_listener.init ();
    Render_snapshot.init ();
    Edn_eval.init ();
    Endpoint_db.init ();
    Endpoint_state.init ();
    Endpoint_import.init ();
    Endpoint_markdown.init ();
    Endpoint_read.init ();
    Endpoint_comment.init ();
    Endpoint_cli.init ();
    Endpoint_view.init ();
    Endpoint_validate.init ();
    Endpoint_export.init ();
    Endpoint_publish.init ();
    (* cljs db.cljs *transact-fn validate hook + db-core
       notify-invalid-data callback *)
    Db_tx.validate_tx_report_fn
    := Some
         (fun (r : Datascript.tx_report) ->
           let ok, errs =
             Db_validate.validate_tx_report ~closed_schema:false
               r.db_after r.tx_data
           in
           ( ok
           , List.map
               (fun (e : Db_validate.tx_entity_error) ->
                 (* cljs {:entity-map m' :errors humanized} — the
                    notify-invalid-data payload includes both *)
                 Ds_wire.edn_of_transit
                   (Ds_wire.transit_of_value
                      (Datascript.Map
                         [ ( Datascript.Keyword "entity-map"
                           , e.entity_map )
                         ; ( Datascript.Keyword "errors"
                           , e.errors_humanized ) ])))
               errs ));
    Db_tx.transact_invalid_callback
    := Some Worker_db_validate.notify_invalid_data;
    Endpoint_property.init ();
    Endpoint_user.init ();
    Endpoint_crypt.init ();
    Endpoint_block.init ();
    Endpoint_search.init ();
    Sync_client.init ();
    Endpoint_lifecycle.init ();
    wire_endpoint_capabilities ();
    Endpoint_sync.init ();
    Endpoint_query.init ();
    Endpoint_transaction.init ();
    Endpoint_flashcard.init ();
    Render_resource.init ();
    Sync_crypt.init ();
    validate_capabilities ();
    initialized := true
  end

let invoke name transit_args =
  init ();
  Dispatcher.invoke_transit name transit_args

(* ==== graph service routing ====
   cljs db-core: *service, broadcast-data-types, on-become-master,
   <init-service! and the build-proxy-object wrappers that sit in
   front of remote-function. In a standalone worker these are the
   functions exposed through Comlink as remoteInvoke /
   remoteInvokeBinary. *)

module E = Db_worker_effect

(* cljs [graph, service-or-promise]; a resolved promise is swapped
   back in so subsequent calls skip re-election. *)
type service_slot =
  | Pending of Shared_service.service E.t
  | Ready of Shared_service.service

let service_cell : (string * service_slot) option ref = ref None

(* cljs broadcast-data-types — slave clients forward broadcasts with
   these type strings to their own UI thread. *)
let broadcast_data_types =
  [ "sync-db-changes"
  ; "sync-conflicts-updated"
  ; "notification"
  ; "log"
  ; "add-repo"
  ; "rtc-log"
  ; "rtc-sync-state"
  ; "thread-api/search-index-build-progress"
  ; "rtc-asset-upload-download-progress"
  ; "asset-file-write-finish" ]

let edn_of_opt = function
  | Some w -> Ds_wire.edn_of_transit w
  | None -> "nil"

(* cljs db-core's `target` (fns {remoteInvoke, remoteInvokeBinary}).
   Only "remoteInvoke" flows through the service proxy and slave
   channels, and args stay at the transit-string level end to end:
   [method-str, transit-args] -> transit-string result. *)
let target (name : string) (args : Wire.t list) : Wire.t E.t =
  match name, args with
  | "remoteInvoke",
    Wire.String method_str :: Wire.String transit_args :: _ ->
      E.map (fun s -> Wire.String s) (invoke method_str transit_args)
  | _ -> E.error (Failure ("invalid service target invoke: " ^ name))

(* cljs on-become-master — runs inside the elected master client only. *)
let on_become_master (repo : string) (start_opts : Wire.t) : unit E.t =
  Worker_log.info "db-worker/on-become-master-start"
    [ "repo", repo
    ; "import-type", edn_of_opt (Wire.get "import-type" start_opts) ];
  E.bind (Sqlite.init ()) (fun () ->
      match Wire.get "import-type" start_opts with
      | Some w when w <> Wire.Nil -> E.pure ()
      | _ ->
          E.bind
            (Endpoint_lifecycle.create_or_open_db
               [ Wire.String repo; start_opts ])
            (fun _ ->
               (* cljs asserts the datascript conn opened *)
               assert (Worker_state.datascript_conn repo <> None);
               E.pure ()))

(* cljs <init-service! — per-graph shared-service creation. *)
let init_service (graph : string option) (start_opts : Wire.t)
    : Shared_service.service option E.t =
  match graph with
  | None ->
      (match !service_cell with
       | Some (prev, _) ->
           Endpoint_lifecycle.close_db_aux prev;
           E.pure None
       | None -> E.pure None)
  | Some g ->
      (match !service_cell with
       | Some (prev, Ready s) when prev = g -> E.pure (Some s)
       | Some (prev, Pending p) when prev = g ->
           E.map (fun s -> Some s) p
       | _ ->
           let prev_graph =
             match !service_cell with
             | Some (prev, _) ->
                 Endpoint_lifecycle.close_db_aux prev;
                 prev
             | None -> "nil"
           in
           Worker_log.info "db-worker/init-service"
             [ "graph", g
             ; "prev-graph", prev_graph
             ; "import-type",
               edn_of_opt (Wire.get "import-type" start_opts) ];
           let service_effect =
             Shared_service.create_service ~service_name:g ~target
               ~on_become_master_handler:(fun _service_name ->
                  on_become_master g start_opts)
               ~broadcast_data_types
               (* cljs {:import? (some? (:import-type start-opts))} *)
               ~import:
                 (match Wire.get "import-type" start_opts with
                  | Some w when w <> Wire.Nil -> true
                  | _ -> false)
               ()
           in
           service_cell := Some (g, Pending service_effect);
           E.catch
             (E.map
                (fun service ->
                   (match !service_cell with
                    | Some (g', Pending p')
                      when g' = g && p' == service_effect ->
                        service_cell := Some (g, Ready service);
                        E.on_any service.status_ready (fun () -> ())
                          (fun _ ->
                             (* Only this generation may retire its channels.
                                A late failure must not evict a newer service. *)
                             match !service_cell with
                             | Some (g', Ready current)
                               when g' = g && current == service ->
                                 service_cell := None;
                                 Shared_service.clear_old_service ()
                             | _ -> ())
                    | _ -> ());
                   Some service)
                service_effect)
             (fun exn ->
                (match !service_cell with
                 | Some (g', Pending p')
                   when g' = g && p' == service_effect ->
                     service_cell := None;
                     Shared_service.clear_old_service ()
                 | _ -> ());
                E.error exn))

(* cljs platform/post-message! — self.postMessage of a transit
   [type-kw data] pair; deliberately bypasses the extra_poster
   channel relay (worker-util/post-message posts to self only). *)
let post_message (type_str : string) (data : Wire.t) : unit =
  Comlink.post_message
    (Transit_codec.to_string (Wire.Array [ Wire.Keyword type_str; data ]))

(* cljs build-proxy-object remoteInvoke — per-call routing in front
   of remote-function. Returns the transit-string result. *)
let remote_invoke (method_str : string) (transit_args : string)
    : string E.t =
  init ();
  let via_proxy (service : Shared_service.service) : string E.t =
    E.bind service.status_ready (fun () ->
        E.bind
          (service.proxy
             [ Wire.String method_str; Wire.String transit_args ])
          (fun result ->
            match result with
            | Wire.String s -> E.pure s
            | _ ->
                E.error
                  (Failure "remoteInvoke: non-string result from service")))
  in
  if method_str = "thread-api/create-or-open-db" then
    (* payload is the decoded [graph opts] vector *)
    let graph, opts =
      match Transit_codec.of_string transit_args with
      | Wire.Array (g :: o :: _) | Wire.List (g :: o :: _) ->
          ((match g with
            | Wire.String s -> Some s
            | _ -> None),
           o)
      | _ -> (None, Wire.Nil)
    in
    E.bind (init_service graph opts) (fun service_opt ->
        match service_opt with
        | Some service ->
            post_message "record-worker-client-id"
              (Wire.Map
                 [ Wire.Keyword "client-id", Wire.String service.client_id ]);
            via_proxy service
        | None -> invoke method_str transit_args)
  else if method_str = "thread-api/sync-app-state" then
    invoke method_str transit_args
  else
    match !service_cell with
    | None -> invoke method_str transit_args
    | Some (_, Pending p) ->
        E.bind p (fun service -> via_proxy service)
    | Some (_, Ready service) -> via_proxy service

(* cljs remote-binary-function — bypasses the service entirely;
   the binary payload crosses as a raw byte string, the result comes
   back as Wire.Binary (converted to Uint8Array by the js entry). *)
let remote_invoke_binary (method_str : string) (repo : string)
    (payload : string option) : Wire.t E.t =
  init ();
  Dispatcher.invoke method_str
    (match payload with
     | Some p -> [ Wire.String repo; Wire.Binary p ]
     | None -> [ Wire.String repo ])
