(* Tests for the ported sync layer, mirroring:

   - src/test/frontend/worker/sync/util_test.cljs (all 3 tests)
   - src/test/frontend/worker/sync/client_op_test.cljs (sqlite meta
     roundtrip, asset-op coalescing, cleanup-finished-history-ops both
     cases; the gc-kvs-table test is cljs-specific — sqlite-gc is a
     different package and has no OCaml port under this group)
   - src/test/frontend/worker/sync/upload_test.cljs (split-snapshot-rows
     both cases, upload-snapshot-rows-batches flags, drop-oversized,
     create-remote-graph cases; cljs rebinds fetch-json /
     list-remote-graphs / preflight hooks — the port drives the same code
     through Sync_deps.fetch_json + the Sync_deps crypt hooks, and runs
     the real create-remote-graph-aux http body)
   - src/test/frontend/worker/sync/download_test.cljs (gzip sniffing
     via stream_snapshot_row_batches, e2ee preflight ordering, failure log
     emission; the cljs stream test mocks Response streaming — the port
     drives stream_snapshot_row_batches directly, and js/fetch through
     Sync_deps.http_send_stream)
   - src/test/frontend/worker/sync/assets_test.cljs (request-asset-download
     local-file checks, download-missing-remote-assets candidate
     filtering, upload-remote-asset payload serialization and missing-
     local-file recording; the download/upload-mock tests exercise real
     Asset_store + the real download path — failures propagate like
     cljs. download-remote-assets-if-missing-bounds-download-concurrency-
     test is dropped: p/delay yields to the JS event loop while the
     native Db_worker_effect sleep blocks, so the 10-worker interleave
     is not observable natively)

   - src/test/frontend/worker/sync/restart_test.cljs — partially ported
     (see the restart section at the bottom): the native port has the
     Sync_state.fake_ws endpoint driver, rebindable
     Sync_client.websocket_connect_fn and injectable timers through
     Native_test_hooks.install_timers, so the stale-loop/close/start
     state-machine branches ARE represented. Exact leftovers:
     * large-title-authorization-backoff-test — the 60s auth cooldown
       runs on Time.monotonic_now, which has no test seam; only the
       credential-renewal branch is covered (auth-cooldown tests below).
     * the full-socket branches of start-reconnects-closed-ws (onopen /
       onclose over a completed handshake and the asset-queue scan
       assertions) — a websocket_connect_fn stub cannot complete a fake
       handshake because Web_socket.t is abstract behind the spec
       boundary; only the reconnect/backoff/refresh branches are ported.
     * remote-asset-downloads-bound-concurrency-test (assets_test.cljs)
       stays dropped for the reason above. *)

open Datascript
open Db_worker_effect.Infix

let failures = ref 0

let check name cond =
  if cond then Printf.printf "ok - %s\n" name
  else begin
    incr failures;
    Printf.printf "FAIL - %s\n%!" name
  end

let await task =
  let result = ref None in
  Db_worker_effect.on_any task (fun v -> result := Some (Ok v)) (fun e -> result := Some (Error e));
  match !result with
  | Some (Ok v) -> v
  | Some (Error e) -> raise e
  | None -> failwith "task still pending"

let await_error task =
  let result = ref None in
  Db_worker_effect.on_any task (fun v -> result := Some (Ok v)) (fun e -> result := Some (Error e));
  match !result with
  | Some (Ok _) -> failwith "expected error, got success"
  | Some (Error e) -> e
  | None -> failwith "task still pending"

let kw s = Wire.Keyword s

let wire_get name w = Wire.get name w

let uuid_s = ref 0

let fresh_uuid () =
  incr uuid_s;
  Printf.sprintf "11111111-2222-3333-4444-%012d" !uuid_s

let tmp_dir =
  let d = Filename.temp_dir "logseq-sync-test" "" in
  Unix.putenv "LOGSEQ_WORKER_DB_DIR" d;
  d

let with_client_ops_db repo f =
  let path =
    Filename.concat tmp_dir (Printf.sprintf "test-client-ops-%s.sqlite" repo)
  in
  let db = Sqlite.open_db ~path in
  let prev = Hashtbl.find_opt Sync_state.client_ops_conns repo in
  Hashtbl.replace Sync_state.client_ops_conns repo db;
  Fun.protect
    (fun () -> f db)
    ~finally:(fun () ->
      Sqlite.close db;
      match prev with
      | Some d -> Hashtbl.replace Sync_state.client_ops_conns repo d
      | None -> Hashtbl.remove Sync_state.client_ops_conns repo)

let sqlite_count db sql params =
  match Sqlite.query db ~sql ~bind:(Array.of_list params) with
  | r :: _ ->
      (match r.(0) with
       | Sqlite.Integer n -> Int64.to_int n
       | _ -> 0)
  | [] -> 0

let set_sync_config http_base =
  Worker_state.set_db_sync_config
    (Wire.Map [ kw "http-base", Wire.String http_base ])

let set_auth_token ?(token = "test-token") () =
  Worker_state.merge_state
    (Wire.Map [ kw "auth/id-token", Wire.String token ])

let clear_sync_hooks () =
  Sync_deps.fetch_json := None;
  Sync_deps.http_send_stream := None;
  Sync_deps.preflight_upload_e2ee := None;
  Sync_deps.ensure_user_rsa_keys := None;
  Sync_deps.fetch_graph_aes_key_for_download := None

let frame_bytes data =
  let len = String.length data in
  let out = Bytes.create (4 + len) in
  Bytes.set out 0 (Char.chr ((len lsr 24) land 0xff));
  Bytes.set out 1 (Char.chr ((len lsr 16) land 0xff));
  Bytes.set out 2 (Char.chr ((len lsr 8) land 0xff));
  Bytes.set out 3 (Char.chr (len land 0xff));
  Bytes.blit_string data 0 out 4 len;
  Bytes.unsafe_to_string out

let read_blank_snapshot () =
  let db = Sqlite.open_db ~path:"" in
  let chunk =
    Fun.protect ~finally:(fun () -> Sqlite.close db) (fun () ->
        Graph_store.create_kvs_table db;
        let conn = create_conn ~schema:(Db_schema.schema ()) () in
        ignore (store ~storage:(Graph_store.storage db) (Conn.db conn));
        let rows =
          Sqlite.query db ~sql:"select addr, content, addresses from kvs order by addr" ~bind:[||]
          |> List.map (fun row ->
              match row with
              | [| Sqlite.Integer addr; Sqlite.Text content; addresses |] ->
                  let addresses = match addresses with Sqlite.Text s -> Wire.String s | _ -> Wire.Nil in
                  Wire.Array [ Wire.Int64 addr; Wire.String content; addresses ]
              | _ -> failwith "unexpected snapshot row")
        in
        frame_bytes (Db_sync_snapshot.encode_rows (Wire.Array rows)))
  in
  let unread = ref (Some chunk) in
  fun () ->
    let chunk = !unread in
    unread := None;
    Db_worker_effect.pure chunk

let asset_schema_edn =
  "{:db/ident {:db/unique :db.unique/identity}
    :block/uuid {:db/unique :db.unique/identity}
    :block/title {}
    :block/tx-id {}
    :logseq.property.asset/type {}
    :logseq.property.asset/checksum {}
    :logseq.property.asset/size {}
    :logseq.property.asset/remote-metadata {:db/valueType :db.type/ref :db/isComponent true}}"

let asset_conn ?(checksum = "sha-256-value") asset_uuid =
  let schema = Datascript.schema_of_edn_string asset_schema_edn in
  let conn = Datascript.create_conn ~schema () in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\"
             :logseq.property.asset/type \"png\"
             :logseq.property.asset/checksum %S
             :logseq.property.asset/remote-metadata {:checksum %S :type \"png\"}}]"
          asset_uuid checksum checksum));
  conn

(* ---- util_test.cljs ---- *)

let () =
  let body =
    Wire.Map [ kw "t-before", Wire.Int 0; kw "txs", Wire.Array [] ]
  in
  match Sync_util.coerce_http_request "sync/tx-batch" body with
  | Some w ->
      check "coerce-http-request adds client-revision to tx-batch"
        (wire_get "client-revision" w
         = Some (Wire.String (Sync_util.build_revision ())))
  | None -> check "coerce-http-request adds client-revision to tx-batch" false

let () =
  let body = Wire.Map [ kw "graph-name", Wire.String "Demo" ] in
  match Sync_util.coerce_http_request "graphs/create" body with
  | Some w ->
      check "coerce-http-request does not add client-revision elsewhere"
        (wire_get "graph-name" w = Some (Wire.String "Demo")
         && wire_get "client-revision" w = None)
  | None -> check "coerce-http-request does not add client-revision elsewhere" false

let () =
  let body =
    Wire.Map
      [ kw "t-before", Wire.Int 0; kw "txs", Wire.Array []
      ; kw "client-revision", Wire.String "explicit-revision" ]
  in
  match Sync_util.coerce_http_request "sync/tx-batch" body with
  | Some w ->
      check "coerce-http-request preserves explicit client-revision"
        (wire_get "client-revision" w = Some (Wire.String "explicit-revision"))
  | None -> check "coerce-http-request preserves explicit client-revision" false

(* pull responses arrive as plain JSON — :outliner-op is a string that the
   malli json-transformer decodes to a keyword *)
let () =
  let body =
    Json_codec.parse
      {|{"type":"pull/ok","t":3,"txs":[{"t":1,"tx":"[1]","outliner-op":"insert-blocks"},{"t":2,"tx":"[2]","outliner-op":null}]}|}
  in
  match Sync_util.coerce_http_response "sync/pull" body with
  | Some w ->
      let txs =
        match wire_get "txs" w with Some (Wire.Array xs) -> xs | _ -> []
      in
      check "pull-ok outliner-op string decodes to keyword"
        (wire_get "outliner-op" (List.nth txs 0)
         = Some (Wire.Keyword "insert-blocks")
         && wire_get "outliner-op" (List.nth txs 1) = Some Wire.Nil)
  | None -> check "pull-ok outliner-op string decodes to keyword" false

(* ---- client_op_test.cljs ---- *)

let () =
  let repo = "repo-1" in
  with_client_ops_db repo (fun _db ->
      Sync_client_op.update_graph_uuid repo (Some "graph-1");
      Sync_client_op.update_local_tx repo 9;
      Sync_client_op.update_local_checksum repo "checksum-1" 9;
      Sync_client_op.update_graph_uuid repo (Some "graph-2");
      Sync_client_op.update_local_tx repo 12;
      Sync_client_op.update_local_checksum repo "checksum-2" 12;
      check "sqlite sync-meta roundtrip"
        (Sync_client_op.get_graph_uuid repo = Some "graph-2"
         && Sync_client_op.get_local_tx repo = Some 12
         && Sync_client_op.get_local_checksum repo = Some "checksum-2"
         && Sync_client_op.get_local_checksum_covered_tx repo = Some 12))

(* cljs checksum-covered-tx-roundtrip-test *)
let () =
  let repo = "repo-checksum-covered-tx" in
  with_client_ops_db repo (fun _db ->
      check "no covered tx"
        (Sync_client_op.get_local_checksum_covered_tx repo = None);
      Sync_client_op.update_local_checksum repo "checksum-1" 41;
      check "covered tx roundtrip"
        (Sync_client_op.get_local_checksum repo = Some "checksum-1"
         && Sync_client_op.get_local_checksum_covered_tx repo = Some 41))

let () =
  let repo = "repo-asset" in
  let asset_uuid = fresh_uuid () in
  let op op_type t =
    Wire.Array
      [ kw op_type; Wire.Int t
      ; Wire.Map [ kw "block-uuid", Wire.Uuid asset_uuid ] ]
  in
  with_client_ops_db repo (fun _db ->
      Sync_client_op.add_asset_ops repo [ op "update-asset" 10 ];
      check "asset ops: one unpushed"
        (Sync_client_op.get_unpushed_asset_ops_count repo = 1);
      let ops = Sync_client_op.get_all_asset_ops repo in
      (match ops with
       | [ m ] ->
           check "asset ops: update-asset stored"
             (wire_get "update-asset" m = Some (op "update-asset" 10))
       | _ -> check "asset ops: update-asset stored" false);
      Sync_client_op.add_asset_ops repo [ op "remove-asset" 9 ];
      let ops = Sync_client_op.get_all_asset_ops repo in
      check "asset ops: older remove ignored"
        (match ops with
         | [ m ] ->
             wire_get "update-asset" m = Some (op "update-asset" 10)
             && wire_get "remove-asset" m = None
         | _ -> false);
      Sync_client_op.add_asset_ops repo [ op "remove-asset" 11 ];
      let ops = Sync_client_op.get_all_asset_ops repo in
      check "asset ops: newer remove replaces update"
        (match ops with
         | [ m ] ->
             wire_get "remove-asset" m = Some (op "remove-asset" 11)
             && wire_get "update-asset" m = None
         | _ -> false);
      Sync_client_op.remove_asset_op repo asset_uuid;
      check "asset ops: remove clears"
        (Sync_client_op.get_unpushed_asset_ops_count repo = 0))

let () =
  let repo = "repo-cleanup" in
  let keep_tx_id = fresh_uuid () in
  let remove_tx_id = fresh_uuid () in
  let pending_tx_id = fresh_uuid () in
  let upsert ~tx_id ~created_at ~pending =
    ignore
      (Sync_client_op.upsert_local_tx_entry repo ~tx_id ~created_at ~pending
         ~outliner_op:None ~undo_redo:None ~forward_outliner_ops:[]
         ~inferred_outliner_ops:false
         ~normalized_tx_data:(Wire.Array [])
         ~reversed_tx_data:(Wire.Array []) ())
  in
  with_client_ops_db repo (fun db ->
      Sync_client_op.update_local_tx repo 99;
      upsert ~tx_id:keep_tx_id ~created_at:(Time.epoch_ms 1L) ~pending:false;
      upsert ~tx_id:remove_tx_id ~created_at:(Time.epoch_ms 2L) ~pending:false;
      upsert ~tx_id:pending_tx_id ~created_at:(Time.epoch_ms 3L) ~pending:true;
      check "cleanup removes one finished tx"
        (Sync_client_op.cleanup_finished_history_ops repo [ keep_tx_id ] = 1);
      let count_tx tx_id =
        sqlite_count db "select count(*) as c from client_ops where tx_id = ?"
          [ Sqlite.Text tx_id ]
      in
      check "cleanup keeps protected tx" (count_tx keep_tx_id = 1);
      check "cleanup removes unprotected finished tx" (count_tx remove_tx_id = 0);
      check "cleanup keeps pending tx" (count_tx pending_tx_id = 1);
      check "cleanup keeps local-tx" (Sync_client_op.get_local_tx repo = Some 99))

let () =
  let repo = "repo-no-conn" in
  Hashtbl.remove Sync_state.client_ops_conns repo;
  check "cleanup without client-ops conn is a noop"
    (Sync_client_op.cleanup_finished_history_ops repo [] = 0)

(* ---- upload_test.cljs ---- *)

let () =
  let row i = Wire.Array [ Wire.String (Printf.sprintf "%04d" i) ] in
  let rows = List.init 4 row in
  let size = Sync_upload.snapshot_rows_byte_length [ List.hd rows ] in
  let batches =
    Sync_upload.split_snapshot_rows_by_max_bytes rows (size * 2)
  in
  check "split-snapshot-rows splits into byte-capped batches"
    (match batches with
     | [ b1; b2 ] -> List.length b1 = 2 && List.length b2 = 2
     | _ -> false)

let () =
  let ok_row = Wire.Array [ Wire.Int 0 ] in
  let big_row = Wire.Array [ Wire.String (String.make 4096 'x') ] in
  let rows = [ ok_row; big_row ] in
  let max_bytes = Sync_upload.snapshot_rows_byte_length [ ok_row ] in
  (match
     try
       ignore (Sync_upload.split_snapshot_rows_by_max_bytes rows max_bytes);
       `No_error
     with
     | Dispatcher.Exn_info (msg, kvs) -> `Exn_info (msg, kvs)
     | _ -> `Other
   with
   | `Exn_info (msg, kvs) ->
       check "split-snapshot-rows fails fast on oversized row"
         (msg = "snapshot-row-too-large"
          && Wire.get "max-bytes" (Wire.Map kvs) = Some (Wire.Int max_bytes)
          && (match Wire.get "row-size" (Wire.Map kvs) with
              | Some (Wire.Int s) -> s > max_bytes
              | _ -> false)
          && Wire.get "addr" (Wire.Map kvs)
             = Some (Wire.String (String.make 4096 'x')))
   | _ -> check "split-snapshot-rows fails fast on oversized row" false)

let () =
  let calls = ref [] in
  let auth_fetch url headers _body =
    calls := (url, headers) :: !calls;
    Db_worker_effect.pure ()
  in
  let rows n = [ Wire.Array [ Wire.Int n; Wire.String "a"; Wire.Nil ] ] in
  await
    (Sync_upload.upload_snapshot_rows_batches [ rows 1; rows 2; rows 3 ]
       ~endpoint:"https://sync.example.test/sync/graph-1/snapshot/upload"
       ~first_batch:true ~receipt:"upload-receipt" ~attempt:1 ~auth_fetch);
  let urls = List.rev_map fst !calls in
  let contains s needle =
    let hl = String.length s and nl = String.length needle in
    let rec go i =
      if i + nl > hl then false
      else if String.sub s i nl = needle then true
      else go (i + 1)
    in
    go 0
  in
  check "upload-snapshot-rows-batches sends 3 requests"
    (List.length urls = 3);
  (match urls with
   | [ u1; u2; u3 ] ->
       check "upload flags: first resets and all batches stage data"
         (contains u1 "reset=true" && contains u1 "finished=false"
          && contains u2 "reset=false" && contains u2 "finished=false"
          && contains u3 "reset=false" && contains u3 "finished=false")
   | _ -> check "upload flags: first resets and all batches stage data" false)

let () =
  let d e v : Datascript.datom =
    { e; a = "logseq.property.tldraw/page"; v; tx = 0; added = true }
  in
  let small = String "ok" in
  let big = String (String.make 1_000_001 'x') in
  let datoms = [ d 1 small; d 2 small; d 3 big ] in
  let kept, dropped = Sync_upload.drop_oversized_upload_datoms datoms in
  check "drop-oversized keeps small datoms"
    (List.map (fun (x : Datascript.datom) -> x.e) kept = [ 1; 2 ]);
  check "drop-oversized drops large tldraw page value"
    (match dropped with
     | [ (a, e, size) ] ->
         a = "logseq.property.tldraw/page" && e = 3
         && size
            > Sync_upload.snapshot_upload_max_bytes
              - Sync_upload.snapshot_frame_header_bytes
     | _ -> false)

let graph_test_token = "e30.eyJzdWIiOiJ0ZXN0LXVzZXIifQ.sig"

let empty_graph_test_response ~e2ee body =
  let creation_id = match Wire.get "creation-id" (Json_codec.parse (Option.get body)) with
    | Some (Wire.String id) -> id | _ -> failwith "missing graph creation id" in
  let graph_id = await (Sync_upload.graph_id_from_creation ~mode:Sync_client_op.Empty_graph
                          ~owner:"test-user" ~creation_id) in
  Wire.kw_map [ "graph-id", Wire.String graph_id; "graph-e2ee?", Wire.Bool e2ee
              ; "graph-ready-for-use?", Wire.Bool true ]

let () =
  let repo = "repo-new-encrypted-remote" in
  let graph_id = ref "" in
  let calls = ref [] in
  let fetch url ?(meth = "GET") ?(headers = []) ?body ?response_schema:_
      ?error_schema:_ () : Wire.t Db_worker_effect.t =
    ignore headers;
    if meth = "GET" then begin
      calls := "list-remote-graphs" :: !calls;
      Db_worker_effect.pure
        (Wire.Map [ kw "graphs", Wire.Array [] ])
    end
    else begin
      calls := "create-remote-graph" :: !calls;
      let graph = empty_graph_test_response ~e2ee:true body in
      (match Wire.get "graph-id" graph with Some (Wire.String id) -> graph_id := id | _ -> assert false);
      Db_worker_effect.pure graph
    end
  in
  Sync_deps.fetch_json := Some fetch;
  Sync_deps.preflight_upload_e2ee :=
    Some
      (fun _repo graph_e2ee ->
         calls := Printf.sprintf "preflight:%b" graph_e2ee :: !calls;
         Db_worker_effect.pure ());
  Sync_deps.ensure_user_rsa_keys :=
    Some
      (fun _opts ->
         calls := "ensure-rsa" :: !calls;
         Db_worker_effect.pure Wire.Nil);
  Fun.protect
    (fun () ->
      set_sync_config "https://sync.example.test";
      set_auth_token ~token:graph_test_token ();
      let schema = Datascript.schema_of_edn_string
          "{:db/ident {:db/unique :db.unique/identity}}" in
      let conn = Datascript.create_conn ~schema () in
      ignore (Datascript.transact_conn_string conn
          "[{:db/ident :logseq.kv/graph-remote? :kv/value true}]");
      Worker_state.set_datascript_conn repo conn;
      Sync_replay.split_off_server_if_remote repo;
      let result =
        await
          (Sync_upload.create_remote_graph repo ~graph_e2ee:true
             ~graph_ready_for_use:true)
      in
      check "create-remote-graph returns new graph"
        (wire_get "graph-id" result = Some (Wire.String !graph_id)
         && wire_get "graph-e2ee?" result = Some (Wire.Bool true));
      Sync_replay.rebuild_display repo ~jump_tx_data:[];
      let display = Option.get (Worker_state.datascript_conn repo) in
      check "created graph identity survives display rebuild"
        (Ldb.get_graph_rtc_e2ee (Datascript.db display) = Some (Datascript.Bool true)
         && Ldb.get_graph_rtc_uuid (Datascript.db display) = Some (Datascript.Uuid !graph_id));
      check "create-remote-graph call order (e2ee)"
        (List.rev !calls
         = [ "list-remote-graphs"; "preflight:true"; "ensure-rsa"
           ; "create-remote-graph" ]))
    ~finally:(fun () ->
      Worker_state.drop_datascript_conn repo;
      Sync_state.drop_server_conn repo;
      Sync_state.close_client_ops_conn repo;
      clear_sync_hooks ())

let () =
  let calls = ref [] in
  let repo = "repo-new-unencrypted-remote" in
  let fetch url ?(meth = "GET") ?(headers = []) ?body ?response_schema:_
      ?error_schema:_ () : Wire.t Db_worker_effect.t =
    ignore (url, headers);
    if meth = "GET" then begin
      calls := "list-remote-graphs" :: !calls;
      Db_worker_effect.pure
        (Wire.Map [ kw "graphs", Wire.Array [] ])
    end
    else begin
      calls := "create-remote-graph" :: !calls;
      Db_worker_effect.pure (empty_graph_test_response ~e2ee:false body)
    end
  in
  Sync_deps.fetch_json := Some fetch;
  Sync_deps.preflight_upload_e2ee :=
    Some
      (fun _repo graph_e2ee ->
         calls := Printf.sprintf "preflight:%b" graph_e2ee :: !calls;
         Db_worker_effect.pure ());
  Sync_deps.ensure_user_rsa_keys :=
    Some
      (fun _opts ->
         calls := "ensure-rsa" :: !calls;
         Db_worker_effect.pure Wire.Nil);
  Fun.protect
    (fun () ->
      set_sync_config "https://sync.example.test";
      set_auth_token ~token:graph_test_token ();
      ignore
        (await
           (Sync_upload.create_remote_graph repo ~graph_e2ee:false
              ~graph_ready_for_use:true));
      check "non-e2ee create skips ensure-rsa"
        (List.rev !calls
         = [ "list-remote-graphs"; "preflight:false"; "create-remote-graph" ]))
    ~finally:(fun () -> Sync_state.close_client_ops_conn repo; clear_sync_hooks ())

let () =
  let calls = ref [] in
  let fetch url ?(meth = "GET") ?(headers = []) ?body:_ ?response_schema:_
      ?error_schema:_ () : Wire.t Db_worker_effect.t =
    ignore (url, headers);
    if meth = "GET" then begin
      calls := "list-remote-graphs" :: !calls;
      Db_worker_effect.pure
        (Wire.Map
           [ kw "graphs"
           , Wire.Array
               [ Wire.Map
                   [ kw "graph-id", Wire.String "gid-1"
                   ; kw "graph-name", Wire.String "repo-1" ] ] ])
    end
    else begin
      calls := "create-remote-graph" :: !calls;
      Db_worker_effect.pure Wire.Nil
    end
  in
  Sync_deps.fetch_json := Some fetch;
  Fun.protect
    (fun () ->
      set_sync_config "https://sync.example.test";
      set_auth_token ();
      (match
         try
           ignore
             (await
                (Sync_upload.create_remote_graph "repo-1" ~graph_e2ee:true
                   ~graph_ready_for_use:true));
           `No_error
         with
         | Dispatcher.Exn_info (msg, kvs) -> `Exn_info (msg, kvs)
         | e -> `Other e
       with
       | `Exn_info (msg, kvs) ->
           check "create-remote-graph rejects matching remote graph"
             (msg = "remote graph already exists; delete it before uploading again"
              && Wire.get "code" (Wire.Map kvs)
                 = Some (Wire.Keyword "db-sync/graph-already-exists")
              && Wire.get "graph-name" (Wire.Map kvs)
                 = Some (Wire.String "repo-1")
              && List.rev !calls = [ "list-remote-graphs" ])
       | _ -> check "create-remote-graph rejects matching remote graph" false))
    ~finally:clear_sync_hooks

let () =
  let calls = ref [] in
  let fetch url ?(meth = "GET") ?(headers = []) ?body:_ ?response_schema:_
      ?error_schema:_ () : Wire.t Db_worker_effect.t =
    ignore (url, headers);
    if meth = "GET" then begin
      calls := "list-remote-graphs" :: !calls;
      Db_worker_effect.pure
        (Wire.Map [ kw "graphs", Wire.Array [] ])
    end
    else begin
      calls := "create-remote-graph" :: !calls;
      Db_worker_effect.pure Wire.Nil
    end
  in
  Sync_deps.fetch_json := Some fetch;
  Sync_deps.preflight_upload_e2ee :=
    Some
      (fun _repo _e2ee ->
         calls := "preflight" :: !calls;
         Db_worker_effect.error
           (Sync_util.ex_info "missing-e2ee-password"
              [ kw "code", Wire.Keyword "db-sync/missing-e2ee-password" ]));
  Fun.protect
    (fun () ->
      set_sync_config "https://sync.example.test";
      set_auth_token ();
      (match
         try
           ignore
             (await
                (Sync_upload.create_remote_graph "repo-1" ~graph_e2ee:true
                   ~graph_ready_for_use:true));
           `No_error
         with
         | Dispatcher.Exn_info (msg, _kvs) -> `Exn_info msg
         | _ -> `Other
       with
       | `Exn_info msg ->
           check "missing-e2ee-password aborts before create"
             (msg = "missing-e2ee-password"
              && List.rev !calls = [ "list-remote-graphs"; "preflight" ])
       | _ -> check "missing-e2ee-password aborts before create" false))
    ~finally:clear_sync_hooks

(* ---- download_test.cljs ---- *)

let () =
  let rows = [ (1, "row-1", None); (2, "row-2", None) ] in
  let row_wire (addr, content, addresses) =
    Wire.Array
      [ Wire.Int addr; Wire.String content
      ; (match addresses with Some a -> Wire.String a | None -> Wire.Nil) ]
  in
  let payload =
    frame_bytes
      (Db_sync_snapshot.encode_rows
         (Wire.Array (List.map row_wire rows)))
  in
  let sent = ref false in
  let read () =
    if not !sent then begin
      sent := true;
      Db_worker_effect.pure (Some payload)
    end
    else Db_worker_effect.pure None
  in
  let batches = ref [] in
  await
    (Sync_download.stream_snapshot_row_batches read 1000 (fun batch ->
         batches := batch :: !batches;
         Db_worker_effect.pure ()));
  check "stream-snapshot-row-batches accepts plain frames"
    (List.rev !batches = [ rows ]);
  let compressed = await (Compression.gzip_encode payload) in
  let chunks = Queue.of_seq (List.to_seq
    [String.sub compressed 0 1; String.sub compressed 1 (String.length compressed - 1)]) in
  batches := [];
  await
    (Sync_download.stream_snapshot_row_batches
       (fun () -> Db_worker_effect.pure (Queue.take_opt chunks)) 1000
       (fun batch -> batches := batch :: !batches; Db_worker_effect.pure ()));
  check "stream-snapshot-row-batches detects a split gzip prefix without metadata"
    (List.rev !batches = [ rows ]);
  let consume expected_rows bytes =
    let unread = ref (Some bytes) in
    let delivered = ref [] in
    let read () =
      let chunk = !unread in
      unread := None;
      Db_worker_effect.pure chunk
    in
    let task =
      Sync_download.stream_snapshot_row_batches ~expected_rows read 1000 (fun batch ->
          delivered := batch;
          Db_worker_effect.pure ())
    in
    task, delivered
  in
  let task, delivered = consume 2 payload in
  await task;
  check "snapshot delivers all declared rows" (!delivered = rows);
  let task, delivered = consume 3 payload in
  ignore (await_error task);
  check "a complete frame at EOF can still be a truncated snapshot" (!delivered = []);
  let task, delivered = consume 1 payload in
  ignore (await_error task);
  check "extra snapshot rows are rejected before delivery" (!delivered = []);
  let task, delivered = consume 2 (String.sub payload 0 (String.length payload - 1)) in
  check "a truncated frame rejects the download without emitting a batch"
    (match await_error task with
     | Dispatcher.Exn_info ("incomplete framed buffer", _) -> !delivered = []
     | _ -> false)

let () =
  Worker_core.init ();
  let calls = ref [] in
  let fetch url ?(meth = "GET") ?(headers = []) ?body:_ ?response_schema
      ?error_schema:_ () : Wire.t Db_worker_effect.t =
    ignore (url, meth, headers);
    match response_schema with
    | Some "sync/pull" ->
        calls := "pull" :: !calls;
        Db_worker_effect.pure (Wire.Map [ kw "t", Wire.Int 99 ])
    | Some "sync/snapshot-download" ->
        calls := "snapshot-metadata" :: !calls;
        Db_worker_effect.pure
          (Wire.Map
             [ kw "t", Wire.Int 42
             ; kw "url", Wire.String "https://sync.example.test/snapshot" ])
    | _ ->
        Db_worker_effect.error
          (Sync_util.ex_info "unexpected schema" [ kw "schema", Wire.Nil ])
  in
  Sync_deps.fetch_json := Some fetch;
  Sync_deps.fetch_graph_aes_key_for_download :=
    Some
      (fun _repo _graph_id ->
         calls := "e2ee-preflight" :: !calls;
         Db_worker_effect.pure (Wire.String "aes-key"));
  Sync_deps.http_send_stream :=
    Some
      (fun _req on_response ->
         calls := "snapshot-stream" :: !calls;
         on_response 200 [ "x-snapshot-t", "42" ] (read_blank_snapshot ()));
  Fun.protect
    (fun () ->
      set_sync_config "https://sync.example.test";
      set_auth_token ();
      let major = Db_schema.version.sv_major in
      let download schema =
        Dispatcher.invoke "thread-api/db-sync-download-graph-by-id"
          [ Wire.String "repo"; Wire.String "graph-1"; Wire.Bool true
          ; Wire.Bool false; schema ]
      in
      List.iter
        (fun schema ->
          let mismatch =
            match await (download schema) with
            | _ -> false
            | exception Dispatcher.Exn_info (_, fields) ->
                List.assoc_opt (kw "code") fields = Some (kw "graph-schema-version-mismatch")
          in
          check "incompatible cloud schema is rejected before fetching the snapshot"
            (mismatch && !calls = []))
        [ Wire.String (Printf.sprintf "%d.0" (major + 1)); Wire.String "invalid"; Wire.Nil ];
      ignore (await (download (Wire.String (Printf.sprintf "%d.0" major))));
      check "encrypted download preflights e2ee before snapshot stream"
        (List.rev !calls = [ "snapshot-metadata"; "e2ee-preflight"; "snapshot-stream" ]))
    ~finally:clear_sync_hooks

let record_transfer_events () =
  let log_events = ref [] in
  Broadcast.set_post_fn (fun ~kind ~payload ->
      if kind = "rtc-log" then
        match Transit_codec.of_string payload with
        | Wire.Array [ _; m ] | Wire.List [ _; m ] ->
            (match wire_get "sub-type" m with
             | Some (Wire.Keyword s) -> log_events := s :: !log_events
             | _ -> ())
        | _ -> ());
  log_events

let () =
  let repo = "repo-upload-explicit-unencrypted" in
  let events = record_transfer_events () in
  let listing, resolve_listing = Db_worker_effect.wait () in
  let preflights = ref [] and create_e2ee = ref None and rsa_calls = ref 0 in
  let fetch url ?(meth = "GET") ?(headers = []) ?body ?response_schema:_
      ?error_schema:_ () : Wire.t Db_worker_effect.t =
    ignore (url, headers);
    if meth = "GET" then
      listing
    else begin
      create_e2ee := Option.bind body (fun payload ->
        Wire.get "graph-e2ee?" (Json_codec.parse payload));
      Db_worker_effect.error (Failure "stop after graph creation request")
    end
  in
  Sync_deps.fetch_json := Some fetch;
  Sync_deps.preflight_upload_e2ee :=
    Some (fun _repo graph_e2ee ->
      preflights := graph_e2ee :: !preflights;
      Db_worker_effect.pure ());
  Sync_deps.ensure_user_rsa_keys :=
    Some (fun _opts ->
      incr rsa_calls;
      Db_worker_effect.pure Wire.Nil);
  Fun.protect
    (fun () ->
      with_client_ops_db repo (fun _ops ->
        set_sync_config "https://sync.example.test";
        set_auth_token ~token:graph_test_token ();
        let schema = Datascript.schema_of_edn_string
            "{:db/ident {:db/unique :db.unique/identity}}" in
        Worker_state.set_datascript_conn repo (Datascript.create_conn ~schema ());
        let upload encrypted =
          Dispatcher.invoke "thread-api/db-sync-upload-graph"
            [ Wire.String repo; Wire.Bool encrypted ]
        in
        let first = upload false in
        let retry = upload false in
        let conflict = await_error (upload true) in
        check "a conflicting encryption choice cannot join the active upload"
          (match conflict with
           | Failure message -> message = "Graph setup has a different encryption setting"
           | _ -> false);
        check "rejecting a conflicting request leaves the original upload active"
          (not (List.mem "upload-completed" !events));
        Db_worker_effect.wakeup resolve_listing (Wire.Map [ kw "graphs", Wire.Array [] ]);
        let first_error = await_error first in
        check "the same encryption choice shares the upload result"
          (await_error retry = first_error);
        check "an upload failure completes progress once for all callers"
          (List.filter (String.equal "upload-completed") !events = [ "upload-completed" ]);
        check "explicit unencrypted upload choice reaches graph creation"
          (!preflights = [ false ]
           && !create_e2ee = Some (Wire.Bool false)
           && !rsa_calls = 0)))
    ~finally:(fun () ->
      Worker_state.drop_datascript_conn repo;
      Broadcast.set_post_fn (fun ~kind:_ ~payload:_ -> ());
      clear_sync_hooks ())

let () =
  let log_events = record_transfer_events () in
  let fetch url ?(meth = "GET") ?(headers = []) ?body:_ ?response_schema
      ?error_schema:_ () : Wire.t Db_worker_effect.t =
    ignore (url, meth, headers);
    match response_schema with
    | Some "sync/pull" ->
        Db_worker_effect.pure (Wire.Map [ kw "t", Wire.Int 42 ])
    | Some "sync/snapshot-download" ->
        Db_worker_effect.pure
          (Wire.Map
             [ kw "t", Wire.Int 42
             ; kw "url", Wire.String "https://sync.example.test/snapshot" ])
    | _ ->
        Db_worker_effect.error
          (Sync_util.ex_info "unexpected schema" [ kw "schema", Wire.Nil ])
  in
  Sync_deps.fetch_json := Some fetch;
  Sync_deps.fetch_graph_aes_key_for_download :=
    Some
      (fun _repo _graph_id ->
         Db_worker_effect.error
           (Sync_util.ex_info "decrypt-private-key" []));
  Fun.protect
    (fun () ->
      set_sync_config "https://sync.example.test";
      set_auth_token ();
      let e =
        await_error
          (Sync_download.download_graph_by_id "repo" "graph-1" true)
      in
      let msg =
        match e with Dispatcher.Exn_info (m, _) -> m | _ -> ""
      in
      check "encrypted download failure emits completed log"
        (msg = "db-sync download failed"
         && List.rev !log_events
            = [ "download-progress"; "download-completed" ]))
    ~finally:(fun () ->
      clear_sync_hooks ();
      Broadcast.set_post_fn (fun ~kind:_ ~payload:_ -> ()))

let () =
  List.iter
    (fun position ->
       let requests = ref [] in
       Sync_deps.fetch_json :=
         Some
           (fun url ?meth:_ ?headers:_ ?body:_ ?response_schema:_
                ?error_schema:_ () ->
              requests := url :: !requests;
              Db_worker_effect.pure
                (Wire.Map
                   [ kw "t", Wire.Int 7
                   ; kw "url", Wire.String "https://sync.example.test/snapshot" ]));
       Sync_deps.http_send_stream :=
         Some (fun _req on_response ->
           on_response 200 [ "x-snapshot-t", string_of_int position ] (read_blank_snapshot ()));
       Fun.protect
         (fun () ->
            set_sync_config "https://sync.example.test";
            set_auth_token ();
            let result = await (Sync_download.download_graph_by_id "repo" "graph-1" false) in
            check "download uses snapshot journal position without pull"
              (wire_get "remote-tx" result = Some (Wire.Int position)
               && List.rev !requests = [ "https://sync.example.test/sync/graph-1/snapshot/download" ]))
         ~finally:clear_sync_hooks)
    [ 0; 42 ];
  List.iter
    (fun position ->
       let body_read = ref false in
       Sync_deps.fetch_json :=
         Some
           (fun _url ?meth:_ ?headers:_ ?body:_ ?response_schema:_
                ?error_schema:_ () ->
              Db_worker_effect.pure
                (Wire.Map
                   [ kw "t", Wire.Int 42
                   ; kw "url", Wire.String "https://sync.example.test/snapshot" ]));
       Sync_deps.http_send_stream :=
         Some (fun _req on_response ->
           on_response 200 [ "x-snapshot-t", position ] (fun () ->
               body_read := true;
               Db_worker_effect.pure None));
       Fun.protect
         (fun () ->
            set_sync_config "https://sync.example.test";
            set_auth_token ();
            ignore (await_error (Sync_download.download_graph_by_id "repo" "graph-1" false));
            check "invalid stream position fails before reading the body" (not !body_read))
         ~finally:clear_sync_hooks)
    [ ""; "-1"; "1.5"; "unknown" ]

let () =
  let check_stream_url server_url expected_url =
    Sync_deps.fetch_json :=
      Some
        (fun _url ?meth:_ ?headers:_ ?body:_ ?response_schema:_
             ?error_schema:_ () ->
           Db_worker_effect.pure
             (Wire.Map [ kw "t", Wire.Int 0; kw "url", Wire.String server_url ]));
    let stream_url = ref None in
    Sync_deps.http_send_stream :=
      Some (fun req on_response ->
        stream_url := Some req.Http_bytes.url;
        on_response 200 [ "x-snapshot-t", "0" ] (read_blank_snapshot ()));
    Fun.protect
      (fun () ->
         set_sync_config "https://sync.example.test/proxy";
         set_auth_token ();
         ignore (await (Sync_download.download_graph_by_id "repo" "graph-1" false));
         check ("snapshot stream requests " ^ expected_url)
           (!stream_url = Some expected_url))
      ~finally:clear_sync_hooks
  in
  check_stream_url
    "http://127.0.0.1:8787/sync/graph-1/snapshot/stream?graph-id=graph-1&token=a%2Bb"
    "https://sync.example.test/proxy/sync/graph-1/snapshot/stream?graph-id=graph-1&token=a%2Bb";
  let external_url =
    "https://assets.example.test/graph-1.snapshot?X-Amz-Signature=abc"
  in
  check_stream_url external_url external_url

let () =
  List.iter (fun row_count ->
      Sync_deps.fetch_json :=
        Some (fun _url ?meth:_ ?headers:_ ?body:_ ?response_schema:_ ?error_schema:_ () ->
          Db_worker_effect.pure
            (Wire.Map [ kw "t", Wire.Int 11
                      ; kw "url", Wire.String "https://sync.example.test/snapshot" ]));
      Sync_deps.http_send_stream :=
        Some (fun _req on_response ->
          on_response 200 [ "x-snapshot-t", "11"; "x-snapshot-row-count", row_count ]
            (fun () -> Db_worker_effect.pure None));
      Fun.protect
        (fun () ->
           set_sync_config "https://sync.example.test";
           set_auth_token ();
           let error = await_error (Sync_download.download_graph_by_id "repo" "graph-1" false) in
           check ("discard snapshot with invalid or unfulfilled row count " ^ row_count)
             (match error with Dispatcher.Exn_info ("db-sync download failed", _) -> true | _ -> false))
        ~finally:clear_sync_hooks)
    [ "1"; "-1" ]

let () =
  let repo = "snapshot-checksum-replacement" in
  let graph_id = fresh_uuid () in
  let download_headers = ref [ "x-snapshot-t", "12"; "x-snapshot-checksum", "0000000000000001" ] in
  let base = "https://sync.example.test/sync/" ^ graph_id in
  Sync_deps.fetch_json :=
    Some (fun url ?meth:_ ?headers:_ ?body:_ ?response_schema:_ ?error_schema:_ () ->
      if url = base ^ "/checksum/verify" then
        Db_worker_effect.pure
          (Wire.kw_map [ "t", Wire.Int 12; "checksum", Wire.String "0000000000000001" ])
      else begin
        check "snapshot download URL" (url = base ^ "/snapshot/download");
        Db_worker_effect.pure
          (Wire.kw_map [ "t", Wire.Int 11; "url", Wire.String "https://sync.example.test/snapshot" ])
      end);
  Sync_deps.http_send_stream :=
    Some (fun _req on_response -> on_response 200 !download_headers (read_blank_snapshot ()));
  Fun.protect
    ~finally:(fun () -> Endpoint_lifecycle.close_db_aux repo; clear_sync_hooks ())
    (fun () ->
       set_sync_config "https://sync.example.test";
       set_auth_token ();
       ignore (await (Endpoint_lifecycle.create_or_open_db
         [ Wire.String repo
         ; Wire.kw_map [ "creating-remote-graph?", Wire.Bool true
                       ; "close-other-db?", Wire.Bool false ] ]));
       let old_graph = Worker_state.datascript_conn repo in
       let pending = Sync_client_op.get_pending_local_tx_ids repo () in
       let error = await_error (Sync_download.download_graph_by_id repo graph_id false) in
       check "a complete snapshot with the wrong checksum is rejected"
         (Wire.get "error-message" (Sync_util.ex_data error) = Some (Wire.String "snapshot checksum mismatch"));
       check "a rejected snapshot preserves the graph and its outbox"
         (Option.equal ( == ) old_graph (Worker_state.datascript_conn repo)
          && pending <> [] && pending = Sync_client_op.get_pending_local_tx_ids repo ()
          && Sync_client_op.get_local_tx repo = Some 0);
       List.iter (fun headers ->
           download_headers := headers;
           let error = await_error (Sync_download.download_graph_by_id repo graph_id false) in
           check "an invalid or unbound snapshot checksum is rejected before replacing the graph"
             (Wire.get "stage" (Sync_util.ex_data error) = Some (Wire.String "fetch-snapshot-stream")
              && Option.equal ( == ) old_graph (Worker_state.datascript_conn repo)
              && pending = Sync_client_op.get_pending_local_tx_ids repo ()))
         [ [ "x-snapshot-t", "12"; "x-snapshot-checksum", "not hex" ]
         ; [ "x-snapshot-checksum", "0000000000000000" ] ];
       download_headers := [ "x-snapshot-t", "12"; "x-snapshot-checksum", "0000000000000000" ];
       let result = await (Sync_download.download_graph_by_id repo graph_id false) in
       check "an accepted checksum covers the position from the stream"
         (Wire.get "remote-tx" result = Some (Wire.Int 12)
          && Sync_client_op.get_local_tx repo = Some 12
          && Sync_client_op.get_local_checksum repo = Some "0000000000000000"
          && Sync_client_op.get_local_checksum_covered_tx repo =
             Option.map (fun conn -> (Conn.db conn).max_tx) (Worker_state.datascript_conn repo));
       Endpoint_lifecycle.close_db_aux repo;
       ignore (await (Endpoint_lifecycle.create_or_open_db
         [ Wire.String repo; Wire.kw_map [ "close-other-db?", Wire.Bool false ] ]));
       check "reopening retains the verified checksum and journal position"
         (Sync_client_op.get_local_tx repo = Some 12
          && Sync_client_op.get_local_checksum repo = Some "0000000000000000"))

(* ---- assets_test.cljs ---- *)

let () =
  let repo = "asset-download-repo" in
  let graph_id = "graph-1" in
  let asset_uuid = fresh_uuid () in
  let conn = asset_conn asset_uuid in
  Worker_state.set_datascript_conn repo conn;
  let name = asset_uuid ^ ".png" in
  ignore
    (await
       (Asset_store.write_bytes ~repo ~name "png-bytes"));
  let broadcasts = ref 0 in
  let client = Sync_state.new_client repo in
  client.graph_id <- Some graph_id;
  Sync_assets.request_asset_download repo asset_uuid
    ~current_client:(fun _ -> Some client)
    ~enqueue_asset_task:(fun _ task -> await (task ()))
    ~broadcast_rtc_state:(fun _ -> incr broadcasts);
  check "request-asset-download skips existing local asset"
    (!broadcasts = 0)

let () =
  let repo = "asset-download-repo" in
  let graph_id = "graph-1" in
  let asset_uuid = fresh_uuid () in
  let conn = asset_conn asset_uuid in
  Worker_state.set_datascript_conn repo conn;
  let client = Sync_state.new_client repo in
  client.graph_id <- Some graph_id;
  let broadcasts = ref 0 in
  let raised = ref false in
  Sync_assets.request_asset_download repo asset_uuid
    ~current_client:(fun _ -> Some client)
    ~enqueue_asset_task:(fun _ task ->
         (match
            try
              await (task ());
              `Ok
            with _ -> `Failed
          with
          | `Ok -> ()
          | `Failed -> raised := true))
    ~broadcast_rtc_state:(fun _ -> incr broadcasts);
  check "request-asset-download propagates download failure"
    !raised;
  Worker_state.drop_datascript_conn repo

(* cljs request-asset-download-failure-does-not-block-later-downloads-test —
   a 404 on one asset must not stop later queued downloads. Goes through
   Sync_client.request_asset_download so the real db-sync-client and the
   shared Sync_assets.enqueue_asset_task queue are exercised. *)
let () =
  let repo = "asset-download-repo" in
  let graph_id = "graph-1" in
  let missing_uuid = fresh_uuid () in
  let ok_uuid = fresh_uuid () in
  let conn = asset_conn missing_uuid in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\"
             :logseq.property.asset/type \"png\"
             :logseq.property.asset/remote-metadata {:type \"png\"}}]"
          ok_uuid));
  Worker_state.set_datascript_conn repo conn;
  let client = Sync_state.new_client repo in
  client.graph_id <- Some graph_id;
  let download_calls = ref [] in
  let prev_download = !Sync_assets.download_remote_asset_fn in
  Sync_assets.download_remote_asset_fn :=
    (fun _repo _graph_id asset_uuid _asset_type ->
       download_calls := asset_uuid :: !download_calls;
       if asset_uuid = missing_uuid then
         Db_worker_effect.error
           (Sync_util.ex_info "download asset failed"
              [ kw "type", kw "rtc.exception/download-asset-failed"
              ; kw "data", Wire.Map [ kw "status", Wire.Int 404 ] ])
       else Db_worker_effect.pure true);
  Broadcast.set_post_fn (fun ~kind:_ ~payload:_ -> ());
  Fun.protect
    (fun () ->
       with_client_ops_db repo (fun _db ->
          Sync_state.db_sync_client := Some client;
          Sync_client.request_asset_download repo missing_uuid;
          let first_result = await_error !(client.Sync_state.asset_queue) in
          (match first_result with
           | Dispatcher.Exn_info (_msg, kvs) ->
               check "first download rejects with 404"
                 (match Wire.get "data" (Wire.Map kvs) with
                  | Some data ->
                      Wire.get "status" data = Some (Wire.Int 404)
                  | None -> false)
           | _ -> check "first download rejects with 404" false);
          Sync_client.request_asset_download repo ok_uuid;
          ignore (await !(client.Sync_state.asset_queue));
          check "a 404 on one asset must not stop later queued downloads"
            (List.rev !download_calls = [ missing_uuid; ok_uuid ])))
    ~finally:(fun () ->
      Sync_state.db_sync_client := None;
      Sync_assets.download_remote_asset_fn := prev_download;
      Worker_state.drop_datascript_conn repo)

(* ---- assets_test.cljs (remaining deftests) ----

   download-remote-assets-if-missing-bounds-download-concurrency-test is
   dropped: it observes real concurrency via p/delay yielding to the JS
   event loop — the native Db_worker_effect has no scheduler (sleep
   blocks the thread), so the 10-worker interleave is not observable
   natively. The bounded worker-pool logic itself is ported
   (Sync_assets.download_remote_assets_if_missing).

   cljs platform/asset-stat call-list assertions are dropped: on native
   the stat is a real file-exists check (Asset_store.exists) with no
   injectable seam; the download/broadcast assertions cover the same
   observable flow. *)

(* (deftest request-asset-download-downloads-missing-local-asset-test ...) *)
let () =
  let repo = "asset-download-missing-repo" in
  let graph_id = "graph-1" in
  let asset_uuid = fresh_uuid () in
  let conn = asset_conn asset_uuid in
  Worker_state.set_datascript_conn repo conn;
  let client = Sync_state.new_client repo in
  client.graph_id <- Some graph_id;
  let download_calls = ref [] in
  let broadcasts = ref 0 in
  let prev_download = !Sync_assets.download_remote_asset_fn in
  Sync_assets.download_remote_asset_fn :=
    (fun r g u t ->
       download_calls := (r, g, u, t) :: !download_calls;
       Db_worker_effect.pure true);
  Fun.protect
    (fun () ->
       Sync_assets.request_asset_download repo asset_uuid
         ~current_client:(fun _ -> Some client)
         ~enqueue_asset_task:(fun _ task -> await (task ()))
         ~broadcast_rtc_state:(fun _ -> incr broadcasts);
       check "request-asset-download downloads missing local asset"
         (!broadcasts = 1
          && !download_calls
             = [ (repo, Some graph_id, asset_uuid, Some "png") ]))
    ~finally:(fun () ->
      Sync_assets.download_remote_asset_fn := prev_download;
      Worker_state.drop_datascript_conn repo)

(* (deftest upload-remote-asset-serializes-resolved-encrypted-payload-test
      ...) — cljs rebinds graph-aes-key (here: graph_e2ee +
      ensure_graph_aes_key Sync_deps hooks), crypt/<encrypt-uint8array
      (Sync_deps.encrypt_bytes), js/fetch (Sync_assets.http_send_fn) and
      broadcast-to-clients! (Broadcast.set_post_fn). *)
let () =
  let repo = "asset-upload-repo" in
  let graph_id = "graph-1" in
  let asset_uuid = fresh_uuid () in
  let asset_bytes = "\x01\x02\x03" in
  let checksum = await (Crypto.sha256_hex asset_bytes) in
  let conn = asset_conn asset_uuid in
  Worker_state.set_datascript_conn repo conn;
  set_sync_config "https://sync.example.test";
  set_auth_token ();
  await
    (Asset_store.write_bytes ~repo ~name:(asset_uuid ^ ".png") asset_bytes);
  let encrypted_payload =
    Wire.Map [ kw "cipher", Wire.String "encrypted-payload" ]
  in
  let expected_body = Transit_codec.to_string encrypted_payload in
  let fetch_calls = ref [] in
  let encrypt_input = ref None in
  let prev_graph_e2ee = !Sync_deps.graph_e2ee in
  let prev_ensure = !Sync_deps.ensure_graph_aes_key in
  let prev_encrypt = !Sync_deps.encrypt_bytes in
  let prev_http = !Sync_assets.http_send_fn in
  Sync_deps.graph_e2ee := Some (fun _ -> true);
  Sync_deps.ensure_graph_aes_key :=
    Some (fun _ _ -> Db_worker_effect.pure (Wire.String "aes-key"));
  Sync_deps.encrypt_bytes :=
    Some
      (fun _key payload ->
        encrypt_input := Some payload;
        Db_worker_effect.pure encrypted_payload);
  Sync_assets.http_send_fn :=
    (fun (req : Http.request) ->
      fetch_calls := req :: !fetch_calls;
      let body =
        match Option.map Json_codec.parse req.body, req.method_ with
        | Some body, "POST" when Wire.get "action" body = Some (Wire.String "prepare") ->
            {|{"mode":"direct","url":"https://r2.example.test/signed","headers":{"if-none-match":"*"}}|}
        | _ -> ""
      in
      Db_worker_effect.pure { Http.status = 200; headers = []; body });
  Broadcast.set_post_fn (fun ~kind:_ ~payload:_ -> ());
  Fun.protect
    (fun () ->
       await
         (Sync_assets.upload_remote_asset repo (Some graph_id) asset_uuid
            (Some "png") (Some checksum));
       check "upload-remote-asset encrypts the raw bytes"
         (!encrypt_input = Some asset_bytes);
       check "upload-remote-asset sends transit bytes directly and confirms on Logseq"
         (match List.rev !fetch_calls with
          | [prepare; upload; complete] ->
              prepare.Http.method_ = "POST"
              && complete.Http.url = prepare.Http.url
              && complete.Http.method_ = "POST"
              && upload.Http.url = "https://r2.example.test/signed"
              && upload.Http.headers = ["if-none-match", "*"]
              && upload.Http.body = Some expected_body
          | _ -> false))
    ~finally:(fun () ->
      Sync_deps.graph_e2ee := prev_graph_e2ee;
      Sync_deps.ensure_graph_aes_key := prev_ensure;
      Sync_deps.encrypt_bytes := prev_encrypt;
      Sync_assets.http_send_fn := prev_http;
      Worker_state.drop_datascript_conn repo;
      Worker_state.set_db_sync_config Wire.Nil)

(* (deftest upload-remote-asset-records-missing-local-file-test ...) —
   cljs rebinds graph-aes-key to nil; the OCaml port resolves aes to
   None when the repo has no datascript conn (graph-e2ee check skipped)
   — same observable nil-aes branch. *)
let () =
  let repo = "asset-upload-missing-repo" in
  let graph_id = "graph-1" in
  let asset_uuid = fresh_uuid () in
  let checksum = "sha-256-value" in
  let missing_file =
    Printf.sprintf "assets/%s.pdf" asset_uuid
  in
  set_sync_config "https://sync.example.test";
  set_auth_token ();
  Sync_assets.clear_missing_asset_upload_files repo;
  let fetch_called = ref false in
  let broadcasts = ref [] in
  let prev_http = !Sync_assets.http_send_fn in
  Sync_assets.http_send_fn :=
    (fun _ ->
      fetch_called := true;
      Db_worker_effect.pure { Http.status = 200; headers = []; body = "" });
  Broadcast.set_post_fn
    (fun ~kind ~payload -> broadcasts := (kind, payload) :: !broadcasts);
  Fun.protect
    (fun () ->
       let exn =
         try
           await
             (Sync_assets.upload_remote_asset repo (Some graph_id) asset_uuid
                (Some "pdf") (Some checksum));
           None
         with e -> Some e
       in
       check "missing local file rejects with read-asset-failed"
         (match exn with
          | Some (Dispatcher.Exn_info (_, kvs)) ->
              Wire.get "type" (Wire.Map kvs)
              = Some (Wire.Keyword "rtc.exception/read-asset-failed")
          | _ -> false);
       check "fetch not called" (not !fetch_called);
       check "no broadcasts" (!broadcasts = []);
       check "missing asset upload file recorded"
         (Sync_assets.get_missing_asset_upload_files repo
          = [ Wire.Map
                [ kw "asset-id", Wire.String asset_uuid
                ; kw "asset-type", Wire.String "pdf"
                ; kw "file", Wire.String missing_file ] ]))
    ~finally:(fun () ->
      Sync_assets.http_send_fn := prev_http;
      Sync_assets.clear_missing_asset_upload_files repo;
      Worker_state.set_db_sync_config Wire.Nil)

(* (deftest download-missing-remote-assets-downloads-only-missing-sync-assets-test
      ...) — needs :block/tags + :db/ident in the schema so the Asset
   class tag query resolves. *)
let tagged_asset_schema_edn =
  "{:db/ident {:db/unique :db.unique/identity}
    :block/uuid {:db/unique :db.unique/identity}
    :block/tags {:db/valueType :db.type/ref
                 :db/cardinality :db.cardinality/many}
    :logseq.property.asset/type {}
    :logseq.property.asset/checksum {}
    :logseq.property.asset/remote-metadata {:db/valueType :db.type/ref
                                            :db/isComponent true}
    :logseq.property.asset/external-url {}}"

let () =
  let repo = "asset-prefetch-repo" in
  let graph_id = "graph-1" in
  let missing_uuid = fresh_uuid () in
  let existing_uuid = fresh_uuid () in
  let local_uuid = fresh_uuid () in
  let external_uuid = fresh_uuid () in
  let schema = Datascript.schema_of_edn_string tagged_asset_schema_edn in
  let conn = Datascript.create_conn ~schema () in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:db/ident :logseq.class/Asset}
            {:block/uuid #uuid \"%s\"
             :block/tags #{:logseq.class/Asset}
             :logseq.property.asset/type \"png\"
             :logseq.property.asset/checksum \"missing-checksum\"
             :logseq.property.asset/remote-metadata {:checksum \"missing-checksum\" :type \"png\"}}
            {:block/uuid #uuid \"%s\"
             :block/tags #{:logseq.class/Asset}
             :logseq.property.asset/type \"pdf\"
             :logseq.property.asset/checksum \"existing-checksum\"
             :logseq.property.asset/remote-metadata {:checksum \"existing-checksum\" :type \"pdf\"}}
            {:block/uuid #uuid \"%s\"
             :block/tags #{:logseq.class/Asset}
             :logseq.property.asset/type \"jpg\"
             :logseq.property.asset/checksum \"local-checksum\"}
            {:block/uuid #uuid \"%s\"
             :block/tags #{:logseq.class/Asset}
             :logseq.property.asset/type \"gif\"
             :logseq.property.asset/checksum \"external-checksum\"
             :logseq.property.asset/remote-metadata {:checksum \"external-checksum\" :type \"gif\"}
             :logseq.property.asset/external-url \"https://example.com/asset.gif\"}]"
          missing_uuid existing_uuid local_uuid external_uuid));
  Worker_state.set_datascript_conn repo conn;
  (* the existing asset is present on disk; the rest are absent *)
  await
    (Asset_store.write_bytes ~repo ~name:(existing_uuid ^ ".pdf") "pdf-bytes");
  let download_calls = ref [] in
  let prev_download = !Sync_assets.download_remote_asset_fn in
  Sync_assets.download_remote_asset_fn :=
    (fun r g u t ->
       download_calls := (r, g, u, t) :: !download_calls;
       Db_worker_effect.pure true);
  Fun.protect
    (fun () ->
       let result =
         await (Sync_assets.download_missing_remote_assets repo graph_id)
       in
       check "download-missing-remote-assets counts"
         (match result with
          | Wire.Map _ ->
              Wire.get "total" result = Some (Wire.Int 2)
              && Wire.get "downloaded" result = Some (Wire.Int 1)
              && Wire.get "skipped-existing" result = Some (Wire.Int 1)
          | _ -> false);
       check "only the missing remote asset downloads"
         (!download_calls
          = [ (repo, Some graph_id, missing_uuid, Some "png") ]))
    ~finally:(fun () ->
      Sync_assets.download_remote_asset_fn := prev_download;
      Worker_state.drop_datascript_conn repo)

(* cljs download-remote-assets-if-missing-continues-past-failures-test —
   a failed asset must not stop the remaining downloads; the result map
   gains a :failed count. *)
let () =
  let repo = "asset-continue-repo" in
  let graph_id = "graph-1" in
  let failed_uuid = fresh_uuid () in
  let ok_uuid = fresh_uuid () in
  let download_calls = ref [] in
  let prev_download = !Sync_assets.download_remote_asset_fn in
  Sync_assets.download_remote_asset_fn :=
    (fun _r _g u _t ->
       download_calls := u :: !download_calls;
       if u = failed_uuid then
         Db_worker_effect.error (Failure "download asset failed")
       else Db_worker_effect.pure true);
  Fun.protect
    (fun () ->
       let result =
         await
           (Sync_assets.download_remote_assets_if_missing_impl repo graph_id
              [ failed_uuid, "png"; ok_uuid, "png" ])
       in
       check "a failed download does not stop the rest"
         (List.sort compare !download_calls
          = List.sort compare [ failed_uuid; ok_uuid ]);
       check "result counts failed"
         (match result with
          | Wire.Map _ ->
              Wire.get "total" result = Some (Wire.Int 2)
              && Wire.get "downloaded" result = Some (Wire.Int 1)
              && Wire.get "skipped-existing" result = Some (Wire.Int 0)
              && Wire.get "failed" result = Some (Wire.Int 1)
          | _ -> false))
    ~finally:(fun () ->
      Sync_assets.download_remote_asset_fn := prev_download)

let () =
  let repo = "repo-legacy-built-in-repair" in
  with_client_ops_db repo (fun _ ->
      let conn = Datascript.create_conn ~schema:(Db_schema.schema ()) () in
      ignore (Datascript.transact_conn_string conn
        "[{:db/ident :logseq.kv/graph-remote? :kv/value true}
          {:db/ident :logseq.kv/graph-initial-schema-version :kv/value {:major 65 :minor 27}}]");
      Endpoint_lifecycle.maybe_enqueue_built_in_sync_repair repo conn true;
      check "graphs created before 65.28 still queue the built-in repair"
        (Sync_client_op.get_pending_local_tx_ids repo () = [Endpoint_lifecycle.built_in_sync_repair_tx_id]))

(* ---- built-in sync repair tx-data shape (cljs parity) ---- *)
(* cljs db-core/built-in-sync-repair-tx-data ground truth (cljs replay output):
   [idents; repeat-type(a0); closed-values(a1..a3); default-patch(a4);
    comments/blocks(a5); Comments(no order); Comment(no order)]
   with icon {:type :tabler-icon :id "message-circle"} and class/refs left as
   keywords (ident resolution happens at transact). *)
let () =
  let items = Endpoint_lifecycle.built_in_sync_repair_tx_data () in
  let get name m = match m with Wire.Map kvs -> List.assoc_opt (Wire.Keyword name) kvs | _ -> None in
  let ident m =
    match get "db/ident" m with
    | Some (Wire.Keyword kw) -> Some kw
    | _ -> None
  in
  let has_uuid m = get "block/uuid" m <> None in
  let order m =
    match get "block/order" m with
    | Some (Wire.String s) -> Some s
    | _ -> None
  in
  let ordered =
    List.filter_map
      (fun m -> match order m with Some o -> Some (o, ident m) | None -> None)
      items
  in
  check "repair tx assigns block/order in cljs emission order"
    (ordered
     = [ "a0", Some "logseq.property.repeat/repeat-type"
       ; "a1", Some "logseq.property.repeat/repeat-type.dotted-plus"
       ; "a2", Some "logseq.property.repeat/repeat-type.plus"
       ; "a3", Some "logseq.property.repeat/repeat-type.double-plus"
       ; "a4", None
       ; "a5", Some "logseq.property.comments/blocks" ]);
  check "default-value patch map without db/ident still gets block/order"
    (List.exists
       (fun m -> has_uuid m && ident m = None && order m = Some "a4")
       items);
  check "unordered repair classes get no block/order"
    (List.for_all
       (fun m ->
          match ident m with
          | Some "logseq.class/Comments" | Some "logseq.class/Comment" ->
              order m = None
          | _ -> true)
       items);
  check "class extends/properties stay keywords like cljs"
    (List.exists
       (fun m ->
          match get "logseq.property.class/extends" m, get "logseq.property.class/properties" m with
          | Some (Wire.Keyword "logseq.class/Root")
          , Some (Wire.Array [ Wire.Keyword "logseq.property.comments/blocks" ]) -> true
          | _ -> false)
       items);
  check "class icon is a map like cljs"
    (List.exists
       (fun m ->
          match get "logseq.property/icon" m with
          | Some (Wire.Map kvs) ->
              List.assoc_opt (Wire.Keyword "type") kvs = Some (Wire.Keyword "tabler-icon")
              && List.assoc_opt (Wire.Keyword "id") kvs = Some (Wire.String "message-circle")
          | _ -> false)
       items);
  check "class block/uuid follows cljs db-ident-block-uuid derivation"
    (List.exists
       (fun m ->
          ident m = Some "logseq.class/Comments"
          && get "block/uuid" m
             = Some (Wire.Uuid "00000002-2556-9161-5000-000000000000"))
       items);
  check "db-ident-block-uuid hashes like cljs murmur3"
    (Common_uuid.gen_uuid "db-ident-block-uuid" "logseq.class/Comments"
     = "00000002-2556-9161-5000-000000000000")

(* Exercise the native transport rather than replacing HTTP with a test hook. *)
let await_network task =
  let mutex = Mutex.create () in
  let condition = Condition.create () in
  let result = ref None in
  let finish value =
    Mutex.lock mutex;
    result := Some value;
    Condition.signal condition;
    Mutex.unlock mutex
  in
  Db_worker_effect.on_any task
    (fun value -> finish (Ok value)) (fun exn -> finish (Error exn));
  Mutex.lock mutex;
  while !result = None do Condition.wait condition mutex done;
  let value = Option.get !result in
  Mutex.unlock mutex;
  match value with Ok value -> value | Error exn -> raise exn

let with_asset_server ?(before_get = fun _ -> ()) ?(status_for = fun _ _ -> 200) f =
  let stored = Hashtbl.create 4 in
  let server =
    Http_server.create (fun req res ->
        let path = Http_server.req_url req in
        let method_ = Http_server.req_method req in
        let requested_status = status_for method_ path in
        let status, body =
          match method_ with
          | _ when requested_status <> 200 ->
              if method_ <> "GET" then ignore (await (Http_server.read_body_buffer req));
              requested_status, "denied"
          | "POST" ->
              ignore (await (Http_server.read_body_buffer req));
              200, {|{"mode":"proxy"}|}
          | "PUT" ->
              Hashtbl.replace stored path
                (await (Http_server.read_body_buffer req));
              200, ""
          | "GET" ->
              before_get path;
              (match Hashtbl.find_opt stored path with
               | Some body -> 200, body
               | None -> 404, "missing asset")
          | _ -> 405, "method not allowed"
        in
        Http_server.write_head res ~status
          ~headers:[ "Content-Length", string_of_int (String.length body) ];
        Http_server.write res body;
        Http_server.res_end res)
  in
  let port = await (Http_server.listen server ~port:0 ~host:"127.0.0.1") in
  Fun.protect
    (fun () -> f (Printf.sprintf "http://127.0.0.1:%d" port) stored)
    ~finally:(fun () -> ignore (await (Http_server.close server)))

let request_count requests method_ path =
  match Hashtbl.find_opt requests (method_ ^ " " ^ path) with
  | Some n -> n
  | None -> 0

let with_counted_asset_server f =
  let requests = Hashtbl.create 8 in
  let status = ref 200 in
  let status_for method_ path =
    Hashtbl.replace requests (method_ ^ " " ^ path) (request_count requests method_ path + 1);
    !status
  in
  with_asset_server ~status_for (fun base stored ->
      f base stored requests (fun next -> status := next))

let () =
  with_asset_server (fun base stored ->
      let payload = String.init 256 Char.chr in
      let checksum = await (Crypto.sha256_hex payload) in
      Hashtbl.replace stored "/binary" payload;
      (try
         let response =
           await_network
             (Http_bytes.send
                { url = base ^ "/binary"; method_ = "GET"; headers = []; body = None })
         in
         check "native binary HTTP preserves all byte values" (response.body = payload);
         check "native binary HTTP preserves response headers"
           (Sync_assets.header_opt "content-length" response.headers = Some "256");
         let missing =
           await_network
             (Http_bytes.send
                { url = base ^ "/missing"; method_ = "GET"; headers = []; body = None })
         in
         check "native binary HTTP preserves error status" (missing.status = 404)
       with exn ->
         check ("native binary HTTP: " ^ Printexc.to_string exn) false);
      List.iter
        (fun e2ee ->
           let label = if e2ee then "encrypted" else "plain" in
           let uploader = "native-asset-uploader-" ^ label in
           let receiver = "native-asset-receiver-" ^ label in
           let graph_id = fresh_uuid () and asset_id = fresh_uuid () in
           let key = Wire.Binary (String.init 32 Char.chr) in
           let previous_key = !Sync_deps.ensure_graph_aes_key in
           Sync_crypt.init ();
           Sync_deps.ensure_graph_aes_key := Some (fun _ _ -> Db_worker_effect.pure key);
           List.iter
             (fun repo ->
                let conn = asset_conn ~checksum asset_id in
                Sync_download.set_graph_sync_metadata conn graph_id e2ee;
                Worker_state.set_datascript_conn repo conn)
             [ uploader; receiver ];
           set_sync_config base;
           set_auth_token ();
           Broadcast.set_post_fn (fun ~kind:_ ~payload:_ -> ());
           Fun.protect
             (fun () ->
                try
                  await (Asset_store.write_bytes ~repo:uploader ~name:(asset_id ^ ".png") payload);
                  await_network
                    (Sync_assets.upload_remote_asset uploader (Some graph_id) asset_id
                       (Some "png") (Some checksum));
                  let uploaded = Hashtbl.find stored ("/assets/" ^ graph_id ^ "/" ^ asset_id ^ ".png") in
                  if e2ee then begin
                    check "encrypted asset upload is nonempty ciphertext"
                      (String.length uploaded > String.length payload && uploaded <> payload);
                    check "encrypted asset upload decrypts with graph key"
                      (await (Sync_crypt.decrypt_uint8array_impl key (Transit_codec.of_string uploaded)) = payload)
                  end else check "plain asset upload preserves bytes" (uploaded = payload);
                  ignore (await_network
                    (Sync_assets.download_remote_asset_impl receiver (Some graph_id) asset_id (Some "png")));
                  check (label ^ " asset downloads to another client")
                    (await (Asset_store.read_bytes ~repo:receiver ~name:(asset_id ^ ".png")) = payload);
                  let missing_id = fresh_uuid () in
                  let failure =
                    try
                      ignore (await_network
                        (Sync_assets.download_remote_asset_impl receiver (Some graph_id) missing_id (Some "png")));
                      None
                    with exn -> Some exn
                  in
                  check "missing remote asset reports HTTP 404"
                    (match failure with
                     | Some (Dispatcher.Exn_info (_, fields)) ->
                         (match Wire.get "data" (Wire.Map fields) with
                          | Some data -> Wire.get "status" data = Some (Wire.Int 404)
                          | None -> false)
                     | _ -> false);
                  check "missing remote asset does not create a local file"
                    (not (await (Asset_store.exists ~repo:receiver ~name:(missing_id ^ ".png"))))
                with exn ->
                  check (label ^ " asset roundtrip: " ^ Printexc.to_string exn) false)
             ~finally:(fun () ->
               List.iter Worker_state.drop_datascript_conn [ uploader; receiver ];
               Sync_deps.ensure_graph_aes_key := previous_key;
               Worker_state.set_db_sync_config Wire.Nil))
        [ false; true ])

let () =
  with_counted_asset_server (fun base stored requests _ ->
      let repo = "native-e2ee-asset-recovery" in
      let graph = fresh_uuid () and asset = fresh_uuid () in
      let name = asset ^ ".png" in
      let path = "/assets/" ^ graph ^ "/" ^ name in
      let payload = "\137PNG\r\n\026\n\000\000\000\rIHDR\255" in
      let checksum = await (Crypto.sha256_hex payload) in
      let conn = asset_conn ~checksum asset in
      Sync_download.set_graph_sync_metadata conn graph true;
      Worker_state.set_datascript_conn repo conn;
      let previous_config = Worker_state.db_sync_config () in
      let previous_key = !Sync_deps.ensure_graph_aes_key in
      let key = Wire.Binary (String.init 32 Char.chr) in
      Sync_deps.ensure_graph_aes_key := Some (fun _ _ -> Db_worker_effect.pure key);
      set_sync_config base;
      set_auth_token ();
      let scan () =
        (* Each step simulates the retry cooldown elapsing before the remote
           fixture changes; this test exercises checksum recovery, not backoff. *)
        Sync_assets.clear_download_retry (repo, graph, asset, "png");
        await_network (Sync_assets.download_remote_assets_if_missing repo graph [asset, "png"])
      in
      Fun.protect
        ~finally:(fun () ->
          Worker_state.drop_datascript_conn repo;
          Worker_state.set_db_sync_config previous_config;
          Sync_deps.ensure_graph_aes_key := previous_key)
        (fun () ->
           Hashtbl.replace stored path (payload ^ "changed");
           check "an encrypted graph rejects plaintext with the wrong checksum"
             (Wire.get "failed" (scan ()) = Some (Wire.Int 1)
              && not (await (Asset_store.exists ~repo ~name)));
           let stale = await (Sync_crypt.encrypt_uint8array_impl key (payload ^ "stale")) in
           Hashtbl.replace stored path (Transit_codec.to_string stale);
           check "decrypted bytes must still match the current checksum"
             (Wire.get "failed" (scan ()) = Some (Wire.Int 1)
              && not (await (Asset_store.exists ~repo ~name)));
           Hashtbl.replace stored path payload;
           check "an encrypted graph recovers matching raw PNG bytes"
             (Wire.get "downloaded" (scan ()) = Some (Wire.Int 1)
              && await (Asset_store.read_bytes ~repo ~name) = payload);
           let gets = request_count requests "GET" path in
           check "a later scan skips the recovered asset without another GET"
             (Wire.get "skipped-existing" (scan ()) = Some (Wire.Int 1)
              && request_count requests "GET" path = gets);
           await_network (Sync_assets.upload_remote_asset repo (Some graph) asset
                            (Some "png") (Some checksum));
           let uploaded = Transit_codec.of_string (Hashtbl.find stored path) in
           check "a recovered attachment is encrypted on upload"
             (await (Sync_crypt.decrypt_uint8array_impl key uploaded) = payload);
           let json = {|["~binary file"]|} in
           let id = fresh_uuid () in
           let json_name = id ^ ".json" in
           let digest = await (Crypto.sha256_hex json) in
           ignore (Datascript.transact_conn conn
             [ Add (Temp_id "json", "block/uuid", Uuid id)
             ; Add (Temp_id "json", "logseq.property.asset/type", String "json")
             ; Add (Temp_id "json", "logseq.property.asset/checksum", String digest) ]);
           Hashtbl.replace stored ("/assets/" ^ graph ^ "/" ^ json_name) json;
           let result = await_network
             (Sync_assets.download_remote_assets_if_missing repo graph [id, "json"]) in
           check "matching JSON with a Transit-like prefix remains a raw file"
             (Wire.get "downloaded" result = Some (Wire.Int 1)
              && await (Asset_store.read_bytes ~repo ~name:json_name) = json)))

let () =
  let repo = "native-asset-changed-before-read" in
  let asset_id = fresh_uuid () in
  let graph_id = "graph" in
  let name = asset_id ^ ".png" in
  let path = "/assets/" ^ graph_id ^ "/" ^ name in
  with_asset_server (fun base stored ->
      let checksum = await (Crypto.sha256_hex "old bytes") in
      let previous_config = Worker_state.db_sync_config () in
      set_sync_config base;
      set_auth_token ();
      Fun.protect
        ~finally:(fun () -> Worker_state.set_db_sync_config previous_config)
        (fun () ->
           await (Asset_store.write_bytes ~repo ~name "new bytes");
           let result =
             try
               await_network (Sync_assets.upload_remote_asset repo (Some graph_id) asset_id
                                (Some "png") (Some checksum));
               None
             with error -> Some error
           in
           check "native upload rejects bytes changed since the queued checksum"
             (Option.exists (fun error -> Sync_util.ex_message error = "asset bytes do not match the queued checksum") result);
           check "mismatched bytes never reach the remote asset store" (not (Hashtbl.mem stored path))))

let () =
  let repo = "native-asset-download-with-pending-edit" in
  let asset_id = fresh_uuid () in
  let graph_id = fresh_uuid () in
  let name = asset_id ^ ".png" in
  let path = "/assets/" ^ graph_id ^ "/" ^ name in
  let before_get requested_path =
    if requested_path = path then
      Sync_client_op.add_asset_ops repo
        [ Wire.Array
            [ kw "update-asset"; Wire.Int 11
            ; Wire.Map [ kw "block-uuid", Wire.Uuid asset_id ] ] ]
  in
  with_asset_server ~before_get (fun base stored ->
      with_client_ops_db repo (fun _ ->
          let checksum = await (Crypto.sha256_hex "remote bytes") in
          let conn = asset_conn ~checksum asset_id in
          Sync_download.set_graph_sync_metadata conn graph_id false;
          Worker_state.set_datascript_conn repo conn;
          Hashtbl.replace stored path "remote bytes";
          let client = { (Sync_state.new_client repo) with graph_id = Some graph_id } in
          let previous_config = Worker_state.db_sync_config () in
          set_sync_config base;
          set_auth_token ();
          Fun.protect
            ~finally:(fun () ->
              Worker_state.drop_datascript_conn repo;
              Worker_state.set_db_sync_config previous_config)
            (fun () ->
               Sync_assets.request_asset_download repo asset_id
                 ~current_client:(fun _ -> Some client)
                 ~enqueue_asset_task:Sync_assets.enqueue_asset_task
                 ~broadcast_rtc_state:ignore;
               await_network !(client.asset_queue);
               check "native on-demand download saved the response"
                 (await (Asset_store.read_bytes ~repo ~name) = "remote bytes");
               check "native on-demand download keeps edits queued during the GET"
                 (Sync_client_op.get_unpushed_asset_ops_count repo = 1))))

let () =
  let repo = "native-asset-recreated-during-get" in
  let graph_id = fresh_uuid () and asset_id = fresh_uuid () in
  let name = asset_id ^ ".png" in
  let path = "/assets/" ^ graph_id ^ "/" ^ name in
  let original = "remote bytes" and edited = "local bytes awaiting indexing" in
  let conn = asset_conn ~checksum:(await (Crypto.sha256_hex original)) asset_id in
  Sync_download.set_graph_sync_metadata conn graph_id false;
  let before_get requested_path =
    if requested_path = path then await (Asset_store.write_bytes ~repo ~name edited)
  in
  let previous_config = Worker_state.db_sync_config () in
  Worker_state.set_datascript_conn repo conn;
  Fun.protect
    ~finally:(fun () ->
      Worker_state.drop_datascript_conn repo;
      Worker_state.set_db_sync_config previous_config)
    (fun () -> with_asset_server ~before_get (fun base stored ->
         set_sync_config base;
         set_auth_token ();
         Hashtbl.replace stored path original;
         let written = await_network (Sync_assets.download_remote_asset_if_missing repo graph_id asset_id "png") in
         check "a skipped GET write does not acknowledge a restoration" (not written);
         check "a missing-file GET preserves local bytes written before the checksum update"
           (await (Asset_store.read_bytes ~repo ~name) = edited)))

let () =
  List.iter (fun changed_during_get ->
      let repo = if changed_during_get then "native-asset-download-raced-edit" else "native-asset-download-mismatched-bytes" in
      let graph_id = fresh_uuid () and asset_id = fresh_uuid () in
      let name = asset_id ^ ".png" in
      let path = "/assets/" ^ graph_id ^ "/" ^ name in
      let original = "original bytes" in
      let edited = "new local bytes" in
      let conn = asset_conn ~checksum:(await (Crypto.sha256_hex original)) asset_id in
      Sync_download.set_graph_sync_metadata conn graph_id false;
      let before_get requested_path =
        if changed_during_get && requested_path = path then begin
          await (Asset_store.write_bytes ~repo ~name edited);
          let checksum = await (Crypto.sha256_hex edited) in
          ignore (Datascript.transact_conn conn
            [ Add (Lookup_ref ("block/uuid", Uuid asset_id), "logseq.property.asset/checksum", String checksum) ])
        end
      in
      let previous_config = Worker_state.db_sync_config () in
      Worker_state.set_datascript_conn repo conn;
      Fun.protect
        ~finally:(fun () ->
          Worker_state.drop_datascript_conn repo;
          Worker_state.set_db_sync_config previous_config)
        (fun () -> with_asset_server ~before_get (fun base stored ->
             set_sync_config base;
             set_auth_token ();
             Hashtbl.replace stored path (if changed_during_get then original else "wrong remote bytes");
             let download () =
               await_network (Sync_assets.download_remote_asset_impl repo (Some graph_id) asset_id (Some "png"))
             in
             let rejected =
               try ignore (download ()); false
               with error -> Sync_util.ex_message error = "asset bytes do not match the current checksum"
             in
             if changed_during_get then
               check "a stale native GET preserves bytes edited during the transfer"
                 (rejected && await (Asset_store.read_bytes ~repo ~name) = edited)
             else begin
               check "an HTTP 200 with the wrong checksum is not saved"
                 (rejected && not (await (Asset_store.exists ~repo ~name)));
               Hashtbl.replace stored path original;
               check "a correct retry after a checksum mismatch is saved"
                 (download () && await (Asset_store.read_bytes ~repo ~name) = original)
             end))) [false; true]

let () =
  List.iter (fun encrypted ->
      List.iter (fun (change, label) ->
          let graph = fresh_uuid () and asset_id = fresh_uuid () in
          let repo = "native-asset-download-" ^ label ^ (if encrypted then "-e2ee" else "-plain") in
          let name = asset_id ^ ".png" in
          let path = "/assets/" ^ graph ^ "/" ^ name in
          let payload = "bytes belonging to the original graph" in
          let checksum = await (Crypto.sha256_hex payload) in
          let original = asset_conn ~checksum asset_id in
          let replacement =
            match change with
            | `Replace -> asset_conn (fresh_uuid ())
            | `Reopen | `Delete -> asset_conn ~checksum asset_id
          in
          Sync_download.set_graph_sync_metadata original graph encrypted;
          Sync_download.set_graph_sync_metadata replacement
            (if change = `Replace then fresh_uuid () else graph) encrypted;
          let previous_config = Worker_state.db_sync_config () in
          let previous_key = !Sync_deps.ensure_graph_aes_key in
          let key = Wire.Binary (String.init 32 Char.chr) in
          Sync_deps.ensure_graph_aes_key := Some (fun _ _ -> Db_worker_effect.pure key);
          Worker_state.set_datascript_conn repo original;
          let before_get requested_path =
            if requested_path = path then
              Sync_state.with_graph_access (fun () ->
                  match change with
                  | `Replace | `Reopen -> Worker_state.set_datascript_conn repo replacement
                  | `Delete -> ignore (Datascript.transact_conn original
                      [ RetractEntity (Lookup_ref ("block/uuid", Uuid asset_id)) ]))
          in
          Fun.protect
            ~finally:(fun () ->
              Worker_state.drop_datascript_conn repo;
              Worker_state.set_db_sync_config previous_config;
              Sync_deps.ensure_graph_aes_key := previous_key)
            (fun () -> with_asset_server ~before_get (fun base stored ->
                 set_sync_config base;
                 set_auth_token ();
                 let body = if encrypted then
                     Transit_codec.to_string (await (Sync_crypt.encrypt_uint8array_impl key payload))
                   else payload in
                 Hashtbl.replace stored path body;
                 let rejected = try
                     ignore (await_network (Sync_assets.download_remote_asset_impl repo (Some graph) asset_id (Some "png")));
                     false
                   with Dispatcher.Exn_info _ -> true in
                 check ("a late response leaves no file after " ^ label)
                   (rejected && not (await (Asset_store.exists ~repo ~name))))))
        [ `Replace, "graph replacement"; `Reopen, "graph reopen"; `Delete, "asset deletion" ])
    [ false; true ]

let () =
  let repo = "native-asset-download-retry-after-reopen" in
  let graph = fresh_uuid () and asset = fresh_uuid () in
  let previous_download = !Sync_assets.download_remote_asset_fn in
  let old_fetch, cancel_old = Db_worker_effect.wait () in
  let new_fetch, finish_new = Db_worker_effect.wait () in
  let fetches = ref 0 in
  Sync_assets.download_remote_asset_fn := (fun _ _ _ _ ->
      incr fetches;
      if !fetches = 1 then old_fetch else new_fetch);
  let open_conn () =
    let conn = asset_conn asset in
    Sync_download.set_graph_sync_metadata conn graph false;
    Worker_state.set_datascript_conn repo conn
  in
  let download () = Sync_assets.download_remote_asset_if_missing repo graph asset "png" in
  Fun.protect
    ~finally:(fun () ->
      Sync_assets.download_remote_asset_fn := previous_download;
      Worker_state.drop_datascript_conn repo)
    (fun () ->
       open_conn ();
       let old = download () in
       open_conn ();
       let current = download () in
       check "a reopened graph starts a fresh asset download" (!fetches = 2 && old != current);
       Db_worker_effect.reject cancel_old (Failure "old download cancelled");
       ignore (await_error old);
       check "late cancellation cannot clear the current download reservation" (download () == current);
       Db_worker_effect.wakeup finish_new true;
       check "the current download completes after the old download is cancelled" (await current))

let () =
  with_counted_asset_server (fun base _stored requests set_status ->
      let repo = "native-asset-auth-cooldown-upload" in
      let graph_id = fresh_uuid () in
      let asset_id = fresh_uuid () in
      let payload = "queued asset bytes" in
      let checksum = await (Crypto.sha256_hex payload) in
      let post_path = "/assets/" ^ graph_id ^ "/" ^ asset_id ^ ".png" in
      let conn = asset_conn ~checksum asset_id in
      Sync_download.set_graph_sync_metadata conn graph_id false;
      Worker_state.set_datascript_conn repo conn;
      let client = { (Sync_state.new_client repo) with graph_id = Some graph_id } in
      let previous_config = Worker_state.db_sync_config () in
      set_sync_config base;
      set_auth_token ~token:"expired-upload-token" ();
      set_status 401;
      let enqueue_and_wait () =
        Sync_assets.enqueue_asset_sync repo client
          ~enqueue_asset_task:Sync_assets.enqueue_asset_task
          ~current_client:(fun _ -> Some client)
          ~broadcast_rtc_state:ignore;
        await_network !(client.asset_queue)
      in
      Fun.protect
        ~finally:(fun () ->
          Worker_state.drop_datascript_conn repo;
          Worker_state.set_db_sync_config previous_config)
        (fun () -> with_client_ops_db repo (fun _ ->
             await (Asset_store.write_bytes ~repo ~name:(asset_id ^ ".png") payload);
             Sync_client_op.add_asset_ops repo
               [ Wire.Array
                   [ kw "update-asset"; Wire.Int 1
                   ; Wire.Map [ kw "block-uuid", Wire.Uuid asset_id ] ] ];
             enqueue_and_wait ();
             check "the first 401 upload reaches the asset endpoint"
               (request_count requests "POST" post_path = 1);
             check "a 401 upload leaves the queued asset op pending"
               (Sync_client_op.get_unpushed_asset_ops_count repo = 1);
             enqueue_and_wait ();
             check "a repeated asset-sync entry does not retry upload auth during cooldown"
               (request_count requests "POST" post_path = 1);
             check "the auth-limited upload op remains pending"
               (Sync_client_op.get_unpushed_asset_ops_count repo = 1);

             let isolated_repo = "native-asset-auth-cooldown-other-graph" in
             let isolated_graph = fresh_uuid () in
             let isolated_asset = fresh_uuid () in
             let isolated_payload = "other graph bytes" in
             let isolated_checksum = await (Crypto.sha256_hex isolated_payload) in
             let isolated_path = "/assets/" ^ isolated_graph ^ "/" ^ isolated_asset ^ ".png" in
             let isolated_conn = asset_conn ~checksum:isolated_checksum isolated_asset in
             Sync_download.set_graph_sync_metadata isolated_conn isolated_graph false;
             Worker_state.set_datascript_conn isolated_repo isolated_conn;
             let isolated_client = { (Sync_state.new_client isolated_repo) with graph_id = Some isolated_graph } in
             Fun.protect
               ~finally:(fun () -> Worker_state.drop_datascript_conn isolated_repo)
               (fun () -> with_client_ops_db isolated_repo (fun _ ->
                    await (Asset_store.write_bytes ~repo:isolated_repo ~name:(isolated_asset ^ ".png") isolated_payload);
                    Sync_client_op.add_asset_ops isolated_repo
                      [ Wire.Array
                          [ kw "update-asset"; Wire.Int 1
                          ; Wire.Map [ kw "block-uuid", Wire.Uuid isolated_asset ] ] ];
                    Sync_assets.enqueue_asset_sync isolated_repo isolated_client
                      ~enqueue_asset_task:Sync_assets.enqueue_asset_task
                      ~current_client:(fun _ -> Some isolated_client)
                      ~broadcast_rtc_state:ignore;
                    await_network !(isolated_client.asset_queue);
                    check "asset auth cooldown is isolated to its graph"
                      (request_count requests "POST" isolated_path = 1)));

             set_auth_token ~token:"renewed-upload-token" ();
             set_status 200;
             enqueue_and_wait ();
             check "renewed credentials retry asset upload without waiting for cooldown"
               (request_count requests "POST" post_path = 2);
             check "the recovered upload completes its pending op"
               (Sync_client_op.get_unpushed_asset_ops_count repo = 0);

             Sync_client_op.add_asset_ops repo
               [ Wire.Array
                   [ kw "remove-asset"; Wire.Int 99
                   ; Wire.Map [ kw "block-uuid", Wire.Uuid asset_id ] ] ];
             enqueue_and_wait ();
             check "remove-asset queue entries complete without an asset HTTP retry"
               (request_count requests "POST" post_path = 2
                && Sync_client_op.get_unpushed_asset_ops_count repo = 0);

             let transient_graph = fresh_uuid () in
             let transient_asset = fresh_uuid () in
             let transient_payload = "transient bytes" in
             let transient_checksum = await (Crypto.sha256_hex transient_payload) in
             let transient_path = "/assets/" ^ transient_graph ^ "/" ^ transient_asset ^ ".png" in
             ignore
               (Datascript.transact_conn_string conn
                  (Printf.sprintf
                     "[{:block/uuid #uuid \"%s\"
                        :logseq.property.asset/type \"png\"
                        :logseq.property.asset/checksum %S}]"
                     transient_asset transient_checksum));
             let transient_client = { (Sync_state.new_client repo) with graph_id = Some transient_graph } in
             await (Asset_store.write_bytes ~repo ~name:(transient_asset ^ ".png") transient_payload);
             Sync_client_op.add_asset_ops repo
               [ Wire.Array
                   [ kw "update-asset"; Wire.Int 100
                   ; Wire.Map [ kw "block-uuid", Wire.Uuid transient_asset ] ] ];
             set_status 500;
             let enqueue_transient () =
               Sync_assets.enqueue_asset_sync repo transient_client
                 ~enqueue_asset_task:Sync_assets.enqueue_asset_task
                 ~current_client:(fun _ -> Some transient_client)
                 ~broadcast_rtc_state:ignore;
               await_network !(transient_client.asset_queue)
             in
             enqueue_transient ();
             enqueue_transient ();
             check "transient upload failures back off without blocking graph authentication"
               (request_count requests "POST" transient_path = 1
                && Sync_auth.asset_denial_status transient_graph = None
                && Sync_client_op.get_unpushed_asset_ops_count repo = 1))))

let () =
  with_counted_asset_server (fun base stored requests set_status ->
      let repo = "native-asset-auth-cooldown-download" in
      let graph_id = fresh_uuid () in
      let asset_id = fresh_uuid () in
      let payload = "remote protected bytes" in
      let checksum = await (Crypto.sha256_hex payload) in
      let path = "/assets/" ^ graph_id ^ "/" ^ asset_id ^ ".png" in
      let conn = asset_conn ~checksum asset_id in
      Sync_download.set_graph_sync_metadata conn graph_id false;
      Worker_state.set_datascript_conn repo conn;
      let client = { (Sync_state.new_client repo) with graph_id = Some graph_id } in
      let previous_config = Worker_state.db_sync_config () in
      set_sync_config base;
      set_auth_token ~token:"expired-download-token" ();
      set_status 403;
      Hashtbl.replace stored path payload;
      let request_and_wait () =
        Sync_assets.request_asset_download repo asset_id
          ~current_client:(fun _ -> Some client)
          ~enqueue_asset_task:Sync_assets.enqueue_asset_task
          ~broadcast_rtc_state:ignore;
        try await_network !(client.asset_queue) with _ -> ()
      in
      Fun.protect
        ~finally:(fun () ->
          Worker_state.drop_datascript_conn repo;
          Worker_state.set_db_sync_config previous_config)
        (fun () ->
           request_and_wait ();
           check "the first 403 download reaches the asset endpoint"
             (request_count requests "GET" path = 1);
           ignore
             (await_network
                (Sync_assets.download_remote_assets_if_missing repo graph_id
                   [ asset_id, "png" ]));
           check "batch download entry does not retry during auth cooldown"
             (request_count requests "GET" path = 1);
           request_and_wait ();
           check "on-demand download entry does not retry during auth cooldown"
             (request_count requests "GET" path = 1);
           check "the auth-limited download leaves no partial local file"
             (not (await (Asset_store.exists ~repo ~name:(asset_id ^ ".png"))));
           set_auth_token ~token:"renewed-download-token" ();
           set_status 200;
           request_and_wait ();
           check "renewed credentials retry asset download without waiting for cooldown"
             (request_count requests "GET" path = 2);
           check "the recovered download saves the remote bytes"
             (await (Asset_store.read_bytes ~repo ~name:(asset_id ^ ".png")) = payload)))

let () =
  with_counted_asset_server (fun base stored requests set_status ->
      let repo = "native-asset-auth-cooldown-large-title" in
      let count_method method_ =
        Hashtbl.fold
          (fun key n acc ->
             if String.starts_with ~prefix:method_ key then acc + n else acc)
          requests 0
      in
      let previous_config = Worker_state.db_sync_config () in
      set_sync_config base;
      set_auth_token ~token:"expired-title-token" ();
      set_status 401;
      let upload_graph = fresh_uuid () in
      let upload_title () =
        try
          ignore
            (await_network
               (Sync_large_title.upload_large_title ~repo ~graph_id:upload_graph
                  ~title:(String.make 4100 'x') ~aes_key:Wire.Nil ~http_base:base
                  ~auth_headers:(Sync_auth.auth_headers ())));
          true
        with _ -> false
      in
      Fun.protect
        ~finally:(fun () -> Worker_state.set_db_sync_config previous_config)
        (fun () ->
           check "the first 401 large-title upload reaches the asset endpoint"
             ((not (upload_title ())) && count_method "PUT" = 1);
           check "large-title upload does not retry during auth cooldown"
             ((not (upload_title ())) && count_method "PUT" = 1);
           set_auth_token ~token:"renewed-title-token" ();
           set_status 200;
           check "renewed credentials retry large-title upload without waiting for cooldown"
             (upload_title () && count_method "PUT" = 2);

           let download_graph = fresh_uuid () in
           let title_asset = fresh_uuid () in
           let title_path = "/assets/" ^ download_graph ^ "/" ^ title_asset ^ ".txt" in
           let title = String.make 4200 'y' in
           let obj = Sync_large_title.large_title_object_wire title_asset "txt" in
           Hashtbl.replace stored title_path title;
           set_auth_token ~token:"expired-title-download-token" ();
           set_status 403;
           let download_title () =
             try
               await_network
                 (Sync_large_title.download_large_title ~repo ~graph_id:download_graph
                    ~obj ~aes_key:Wire.Nil ~http_base:base
                    ~auth_headers:(Sync_auth.auth_headers ()))
             with _ -> ""
           in
           check "the first 403 large-title download reaches the asset endpoint"
             (download_title () = "" && request_count requests "GET" title_path = 1);
           check "large-title download does not retry during auth cooldown"
             (download_title () = "" && request_count requests "GET" title_path = 1);
           set_auth_token ~token:"renewed-title-download-token" ();
           set_status 200;
           check "renewed credentials retry large-title download without waiting for cooldown"
             (download_title () = title && request_count requests "GET" title_path = 2)))

let () =
  let missing = Failure "missing title" in
  let loaded = ref [] in
  let download i =
    if i = 1 then Db_worker_effect.error missing
    else (loaded := i :: !loaded; Db_worker_effect.pure ())
  in
  let error = await_error (Sync_large_title.download_title_batches
      ~graph_id:(fresh_uuid ()) ~is_current:(fun () -> true) download (List.init 11 succ)) in
  check "a missing title is reported after later batches load"
    (error == missing && List.length !loaded = 10 && List.mem 11 !loaded)

(* ---- util_test.cljs: fetch-json error preservation ---- *)

(* cljs fetch-json-preserves-errors-without-a-cause-test — adapted: the
   native runtime has no JS error-cause chain. TLS/network exceptions
   raised by the OCaml transport already carry their own diagnostic
   message, so fetch-json must propagate the original exception
   unchanged rather than wrapping (and losing) it. *)
let () =
  let network_error = Failure "Failed to fetch" in
  Native_test_hooks.install_http
    ~send:(fun _ -> Db_worker_effect.error network_error)
    ~send_binary:(fun _ -> Db_worker_effect.error network_error);
  Fun.protect
    (fun () ->
       set_auth_token ();
       clear_sync_hooks ();
       check "fetch-json propagates a network failure unchanged"
         (await_error
            (Sync_util.fetch_json "https://example.com/e2ee/user-keys" ())
          == network_error))
    ~finally:(fun () ->
      Native_test_hooks.restore_http ();
      clear_sync_hooks ())

(* cljs fetch-json-preserves-network-cause-in-diagnostics-test — adapted:
   in cljs js/fetch rejects with TypeError("fetch failed") whose .cause
   carries the TLS code/message, and fetch-json rethrows an ex-info whose
   message and :code preserve that cause. Native transports raise the
   TLS failure directly, so the cause detail is already the exception
   message; the port asserts the diagnostic pipeline keeps it intact. *)
let () =
  let tls_error =
    Failure
      "UNABLE_TO_GET_ISSUER_CERT_LOCALLY: unable to get local issuer certificate"
  in
  Native_test_hooks.install_http
    ~send:(fun _ -> Db_worker_effect.error tls_error)
    ~send_binary:(fun _ -> Db_worker_effect.error tls_error);
  Fun.protect
    (fun () ->
       set_auth_token ();
       clear_sync_hooks ();
       let result =
         await_error
           (Sync_util.fetch_json "https://example.com/e2ee/user-keys" ())
       in
       let diagnostic = Sync_util.error_to_diagnostic result in
       check "fetch-json network diagnostics preserve the transport failure"
         (result == tls_error
          && wire_get "message" diagnostic
             = Some (Wire.String (Sync_util.ex_message tls_error))
          && wire_get "code" diagnostic <> None))
    ~finally:(fun () ->
      Native_test_hooks.restore_http ();
      clear_sync_hooks ())

(* ---- upload_test.cljs: graph-id->uuid validation ---- *)

(* cljs graph-id->uuid-rejects-an-id-that-is-not-a-uuid-test *)
let () =
  check "graph-id->uuid accepts a uuid"
    (Sync_upload.graph_id_uuid "repo" "6f1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"
     = "6f1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d");
  (match
     try
       ignore (Sync_upload.graph_id_uuid "repo" "not-a-uuid");
       `No_error
     with
     | Dispatcher.Exn_info (msg, kvs) -> `Exn_info (msg, kvs)
     | _ -> `Other
   with
   | `Exn_info (_msg, kvs) ->
       check "graph-id->uuid rejects an id that is not a uuid"
         (Wire.get "field" (Wire.Map kvs) = Some (Wire.Keyword "graph-id")
          && Wire.get "value" (Wire.Map kvs) = Some (Wire.String "not-a-uuid"))
   | _ -> check "graph-id->uuid rejects an id that is not a uuid" false)

(* ---- client_op_test.cljs: gc metadata preservation ---- *)

(* cljs gc-on-client-ops-db-preserves-sync-metadata-test — adapted. cljs
   documents that gc-kvs-table! crashes on the client-ops db (its kvs
   table is empty, so transit sees undefined), which is why gc-sqlite-dbs!
   must never include it. The native Graph_gc has no transit decoding on
   the gc path — an empty kvs table is simply a no-op — so the meaningful
   native invariant is the observable one: running gc + VACUUM on a
   client-ops db leaves the sync metadata (local-tx) intact. *)
let () =
  let repo = "repo-gc-test" in
  with_client_ops_db repo (fun db ->
      Graph_store.create_kvs_table db;
      Sync_client_op.update_local_tx repo 42;
      check "local-tx is 42 before gc"
        (Sync_client_op.get_local_tx repo = Some 42);
      Graph_gc.gc_kvs_table ~full_gc:true db;
      check "gc on the empty client-ops kvs table preserves local-tx"
        (Sync_client_op.get_local_tx repo = Some 42);
      Sqlite.exec db ~sql:"VACUUM" ~bind:[||];
      check "vacuum preserves local-tx"
        (Sync_client_op.get_local_tx repo = Some 42))

(* ---- assets_test.cljs: rejected signed url requests a fresh plan ---- *)

(* cljs rejected-signed-url-can-request-a-fresh-upload-plan — a 403 from
   the signed upload URL must not be cached: the next upload re-requests
   a fresh prepare plan instead of reusing the rejected URL. The direct
   PUT carries no Logseq credential, so it must not trigger the asset
   auth cooldown either (the second POST happens immediately). *)
let () =
  let base_ref = ref "" in
  let methods = ref [] in
  let server =
    Http_server.create (fun req res ->
        let path = Http_server.req_url req in
        let method_ = Http_server.req_method req in
        methods := method_ :: !methods;
        ignore (await (Http_server.read_body_buffer req));
        let status, body =
          match method_, path with
          | "POST", _ ->
              200, Printf.sprintf {|{"mode":"direct","url":"%s/signed-upload","headers":{}}|}
                     !base_ref
          | "PUT", "/signed-upload" -> 403, "denied"
          | _ -> 404, "missing"
        in
        Http_server.write_head res ~status
          ~headers:[ "Content-Length", string_of_int (String.length body) ];
        Http_server.write res body;
        Http_server.res_end res)
  in
  let port = await (Http_server.listen server ~port:0 ~host:"127.0.0.1") in
  Fun.protect
    (fun () ->
       let base = Printf.sprintf "http://127.0.0.1:%d" port in
       base_ref := base;
       let repo = "native-asset-signed-url-replan" in
       let graph_id = fresh_uuid () in
       let asset_id = fresh_uuid () in
       let payload = "bytes for a signed upload" in
       let checksum = await (Crypto.sha256_hex payload) in
       let conn = asset_conn ~checksum asset_id in
       Sync_download.set_graph_sync_metadata conn graph_id false;
       Worker_state.set_datascript_conn repo conn;
       let previous_config = Worker_state.db_sync_config () in
       set_sync_config base;
       set_auth_token ();
       Fun.protect
         ~finally:(fun () ->
           Worker_state.drop_datascript_conn repo;
           Worker_state.set_db_sync_config previous_config)
         (fun () ->
            await (Asset_store.write_bytes ~repo ~name:(asset_id ^ ".png") payload);
            let attempt () =
              try
                await_network
                  (Sync_assets.upload_remote_asset repo (Some graph_id) asset_id
                     (Some "png") (Some checksum));
                None
              with error -> Some error
            in
            let denied = attempt () in
            check "a rejected signed url fails the upload with its status"
              (match denied with
               | Some (Dispatcher.Exn_info (_, kvs)) ->
                   (match Wire.get "data" (Wire.Map kvs) with
                    | Some data -> Wire.get "status" data = Some (Wire.Int 403)
                    | None -> false)
               | _ -> false);
            ignore (attempt ());
            check "a rejected signed url can request a fresh upload plan"
              (List.rev !methods = [ "POST"; "PUT"; "POST"; "PUT" ])))
    ~finally:(fun () -> ignore (await (Http_server.close server)))

(* ---- assets_test.cljs: download progress events ---- *)

(* cljs download-remote-asset-clears-progress-when-content-length-is-
   compressed-size-test / -keeps-compressed-download-active-until-body-
   arrives-test / -clears-progress-for-uncompressed-and-missing-content-
   length-test / -clears-progress-when-write-fails-test — adapted to the
   native progress protocol. The native download reports an unknown total
   as -1 (an encoded content-length is the compressed size, never the
   decoded total) and clears progress with a final 0/0 broadcast in a
   finally — the same "transfer no longer active" signal the cljs tests
   assert as loaded=total. The write-failure case is driven by a checksum
   mismatch: Asset_store writes are real on native and have no failure
   seam, but both failure kinds exit through the same finally. *)
let capture_asset_progress f =
  let events = ref [] in
  Broadcast.set_post_fn (fun ~kind ~payload ->
      if kind = "rtc-asset-upload-download-progress" then
        match Transit_codec.of_string payload with
        | Wire.Array [ _; m ] | Wire.List [ _; m ] ->
            (match Wire.get "progress" m with
             | Some p -> events := (wire_get "loaded" p, wire_get "total" p) :: !events
             | _ -> ())
        | _ -> ());
  Fun.protect
    (fun () -> f (fun () -> List.rev !events))
    ~finally:(fun () -> Broadcast.set_post_fn (fun ~kind:_ ~payload:_ -> ()))

let () =
  let body = String.init 3240 (fun i -> Char.chr (i mod 251)) in
  let gzipped = await (Compression.gzip_encode body) in
  (* label, extra headers, wire body, checksum matches, send content-length *)
  let cases =
    [ "gzip", [ "content-encoding", "gzip" ], gzipped, true, true
    ; "identity", [], body, true, true
    ; "no-length", [], body, true, false
    ; "wrong-checksum", [], body, false, true ]
  in
  List.iter
    (fun (label, extra_headers, wire_body, checksum_matches, send_length) ->
       let server =
         Http_server.create (fun req res ->
             ignore (Http_server.req_method req);
             let headers =
               if send_length then
                 ("content-length", string_of_int (String.length wire_body))
                 :: extra_headers
               else extra_headers
             in
             Http_server.write_head res ~status:200 ~headers;
             Http_server.write res wire_body;
             Http_server.res_end res)
       in
       let port = await (Http_server.listen server ~port:0 ~host:"127.0.0.1") in
       Fun.protect
         (fun () ->
            let base = Printf.sprintf "http://127.0.0.1:%d" port in
            let repo = "native-asset-progress-" ^ label in
            let graph_id = fresh_uuid () in
            let asset_id = fresh_uuid () in
            let checksum =
              if checksum_matches then await (Crypto.sha256_hex body)
              else "0000000000000000000000000000000000000000000000000000000000000000"
            in
            let conn = asset_conn ~checksum asset_id in
            Sync_download.set_graph_sync_metadata conn graph_id false;
            Worker_state.set_datascript_conn repo conn;
            let previous_config = Worker_state.db_sync_config () in
            set_sync_config base;
            set_auth_token ();
            Fun.protect
              ~finally:(fun () ->
                Worker_state.drop_datascript_conn repo;
                Worker_state.set_db_sync_config previous_config)
              (fun () ->
                 capture_asset_progress (fun events ->
                     let result =
                       try
                         await_network
                           (Sync_assets.download_remote_asset_impl repo (Some graph_id)
                              asset_id (Some "png"))
                       with _ -> false
                     in
                     let name = asset_id ^ ".png" in
                     if checksum_matches then begin
                       check (label ^ " download writes the decoded body")
                         (result && await (Asset_store.read_bytes ~repo ~name) = body);
                       let first, last =
                         match events () with
                         | first :: _ ->
                             (match List.rev (events ()) with
                              | last :: _ -> first, last
                              | [] -> first, first)
                         | [] -> (None, None), (None, None)
                       in
                       let expected_initial_total =
                         if label = "identity" then Wire.Int 3240 else Wire.Int (-1)
                       in
                       check (label ^ " download starts with an active transfer")
                         (first = (Some (Wire.Int 0), Some expected_initial_total));
                       check (label ^ " download clears progress when complete")
                         (last = (Some (Wire.Int 0), Some (Wire.Int 0)))
                     end else begin
                       check "a failed download is rejected" (not result);
                       check "progress clears when the download write fails"
                         (match events () with
                          | [] -> false
                          | xs ->
                              (match List.rev xs with
                               | last :: _ -> last = (Some (Wire.Int 0), Some (Wire.Int 0))
                               | [] -> false))
                     end)))
         ~finally:(fun () -> ignore (await (Http_server.close server))))
    cases

(* ---- restart_test.cljs ---- *)

let with_captured_timers f =
  let timeouts = ref [] in
  let intervals = ref [] in
  Native_test_hooks.install_timers
    ~set_timeout:(fun ms fn ->
      let handle = { Native_test_hooks.cancelled = false } in
      timeouts := (ms, fn, handle) :: !timeouts;
      handle)
    ~set_interval:(fun ms fn ->
      let handle = { Native_test_hooks.cancelled = false } in
      intervals := (ms, fn, handle) :: !intervals;
      handle);
  Fun.protect
    (fun () -> f timeouts intervals)
    ~finally:Native_test_hooks.restore_timers

let capture_broadcasts f =
  let captured = ref [] in
  Broadcast.set_post_fn (fun ~kind ~payload ->
      captured := (kind, payload) :: !captured);
  Fun.protect
    (fun () -> f captured)
    ~finally:(fun () -> Broadcast.set_post_fn (fun ~kind:_ ~payload:_ -> ()))

let set_ws_sync_config () =
  Worker_state.set_db_sync_config
    (Wire.Map [ kw "ws-url", Wire.String "wss://sync.example.test/sync/%s" ])

(* cljs stale-loop-marks-non-open-ws-closed-test — the stale loop finds a
   CLOSED socket behind an :open client state: it must tear the connection
   down (inflight cleared, ws-state closed, interval cancelled, state
   broadcast) so the reconnect backoff takes over. *)
let () =
  with_captured_timers (fun _timeouts intervals ->
      capture_broadcasts (fun broadcasts ->
          let repo = "stale-loop-closed-repo" in
          let close_calls = ref 0 in
          let ws =
            Sync_state.fake_ws ~ready_state:3 ~on_send:ignore
              ~on_close:(fun () -> incr close_calls) ()
          in
          let client = Sync_state.new_client repo in
          client.graph_id <- Some "graph-1";
          client.ws <- Some ws;
          client.ws_state := Sync_state.Ws_open;
          client.online_users := [ Wire.String "user" ];
          client.upload_request :=
            Some
              { Sync_state.entries = [ fresh_uuid (), fresh_uuid () ]
              ; outliner_ops = []
              ; t_before = Some 0
              ; sent_at = Time.monotonic_now ()
              ; response = Sync_state.Awaiting_response None };
          Fun.protect
            (fun () ->
               Sync_state.db_sync_client := Some client;
               Sync_client.close_stale_ws_loop client ws
                 "wss://sync.example.test/sync/graph-1";
               (match !intervals with
                | [ (_ms, tick, handle) ] ->
                    tick ();
                    check "stale loop marks a non-open ws closed"
                      (!(client.ws_state) = Sync_state.Ws_closed);
                    check "stale loop clears inflight uploads"
                      (!(client.upload_request) = None);
                    check "stale loop clears online users"
                      (!(client.online_users) = []);
                    check "stale loop cancels its own interval"
                      handle.Native_test_hooks.cancelled;
                    check "stale loop does not close an already-closed ws again"
                      (!close_calls = 0);
                    check "stale loop broadcasts the sync state"
                      (List.exists (fun (kind, _) -> kind = "rtc-sync-state") !broadcasts)
                | _ -> check "stale loop installs one interval" false))
            ~finally:(fun () ->
              Sync_state.db_sync_client := None;
              ignore (await (Sync_client.stop ())))))

(* cljs stale-loop-closes-ws-stuck-connecting-test — partially adapted.
   A freshly connecting socket must be left alone: fully portable. The
   60s connect-timeout branch reads Time.monotonic_now, and monotonic_ms
   is abstract behind the spec boundary with no constructor for a
   backdated reading and no test seam — so the timeout branch itself is
   driven through its closest sibling instead: a pending hello journal
   request on the still-connecting socket with response_timeout_ms = 0
   (the one timeout close_stale_ws_loop does take as a parameter). The
   pure connect-timeout branch is a leftover — it needs a monotonic
   clock injection hook that does not exist natively. *)
let () =
  with_captured_timers (fun _timeouts intervals ->
      capture_broadcasts (fun _broadcasts ->
          let repo = "stale-loop-connecting-repo" in
          let close_calls = ref 0 in
          let ws =
            Sync_state.fake_ws ~ready_state:0 ~on_send:ignore
              ~on_close:(fun () -> incr close_calls) ()
          in
          let client = Sync_state.new_client repo in
          client.graph_id <- Some "graph-1";
          client.ws <- Some ws;
          client.ws_state := Sync_state.Ws_connecting;
          client.last_ws_message_ts := Time.monotonic_now ();
          Fun.protect
            (fun () ->
               Sync_state.db_sync_client := Some client;
               Sync_client.close_stale_ws_loop ~response_timeout_ms:0 client ws
                 "wss://sync.example.test/sync/graph-1";
               match !intervals with
               | [ (_ms, tick, _handle) ] ->
                   tick ();
                   check "a socket that started connecting recently is left alone"
                     (!close_calls = 0);
                   Sync_state.note_journal_request client Hello;
                   tick ();
                   (* the close goes through Db_worker_effect.async — a pure
                      effect resolves inline, so the fake close has already run *)
                   check "a socket stuck connecting past the response timeout is closed"
                     (!close_calls = 1)
               | _ -> check "stale loop installs one interval" false)
            ~finally:(fun () ->
              Sync_state.db_sync_client := None;
              ignore (await (Sync_client.stop ())))))

(* cljs ws-close-clears-inflight-before-reconnect-test — adapted: the
   cljs test drives attach-ws-handlers! + onclose; in the port the Close
   event branch inside connect calls connection_closed directly, so the
   test drives that function — the same code the event handler runs. *)
let () =
  with_captured_timers (fun timeouts _intervals ->
      capture_broadcasts (fun broadcasts ->
          let repo = "ws-close-inflight-repo" in
          let ws = Sync_state.fake_ws ~ready_state:1 ~on_send:ignore ~on_close:ignore () in
          let client = Sync_state.new_client repo in
          client.graph_id <- Some "graph-1";
          client.ws <- Some ws;
          client.ws_state := Sync_state.Ws_open;
          client.online_users := [ Wire.String "user" ];
          client.upload_request :=
            Some
              { Sync_state.entries =
                  (let id = fresh_uuid () in [ id, id ])
              ; outliner_ops = []
              ; t_before = Some 0
              ; sent_at = Time.monotonic_now ()
              ; response = Sync_state.Awaiting_response None };
          Fun.protect
            (fun () ->
               Sync_state.db_sync_client := Some client;
               Sync_client.connection_closed client
                 "wss://sync.example.test/sync/graph-1" "close";
               check "ws close marks the client closed"
                 (!(client.ws_state) = Sync_state.Ws_closed);
               check "ws close clears inflight before reconnect"
                 (!(client.upload_request) = None);
               check "ws close clears online users"
                 (!(client.online_users) = []);
               check "ws close detaches the socket"
                 (client.ws = None);
               check "ws close schedules the reconnect backoff"
                 (!timeouts <> [] && (!(client.reconnect)).timer <> None);
               check "ws close broadcasts the sync state"
                 (List.exists (fun (kind, _) -> kind = "rtc-sync-state") !broadcasts))
            ~finally:(fun () ->
              Sync_state.db_sync_client := None;
              ignore (await (Sync_client.stop ())))))

(* cljs start-skips-when-client-op-local-tx-is-missing-test — start! must
   wait for valid client-op local-tx instead of syncing from 0. *)
let () =
  let repo = "missing-local-tx-repo" in
  let connect_calls = ref 0 in
  let original_connect = !Sync_client.websocket_connect_fn in
  let original_expired = !Sync_auth.id_token_expired_fn in
  Fun.protect
    (fun () ->
       with_client_ops_db repo (fun _db ->
          Sync_client_op.update_graph_uuid repo (Some "graph-1");
          set_ws_sync_config ();
          set_auth_token ();
          Sync_auth.id_token_expired_fn := (fun _ -> false);
          Sync_client.websocket_connect_fn :=
            (fun ~url:_ ~on_event:_ ->
               incr connect_calls;
               Db_worker_effect.error (Failure "must not connect"));
          await (Sync_client.start repo);
          check "start skips when client-op local-tx is missing"
            (!connect_calls = 0);
          check "start does not initialize a missing local-tx to 0"
            (Sync_client_op.get_local_tx repo = None)))
    ~finally:(fun () ->
      Sync_client.websocket_connect_fn := original_connect;
      Sync_auth.id_token_expired_fn := original_expired;
      Worker_state.set_db_sync_config Wire.Nil;
      ignore (await (Sync_client.stop ())))

(* cljs start-reconnects-closed-ws-with-stale-open-state-test — adapted.
   The stale client believes its socket is :open while the socket itself
   is already CLOSED: start! must not treat it as active and reconnects.
   The repeated-start backoff and fresh-credential branches drive the
   same sync/start! path; the onopen/onclose full-handshake branches are
   not representable because a websocket_connect_fn stub cannot complete
   a fake handshake (Web_socket.t is abstract) — see the file header. *)
let () =
  with_captured_timers (fun _timeouts _intervals ->
      capture_broadcasts (fun _broadcasts ->
          let repo = "stale-open-repo" in
          let connect_calls = ref 0 in
          let original_connect = !Sync_client.websocket_connect_fn in
          let original_expired = !Sync_auth.id_token_expired_fn in
          Fun.protect
            (fun () ->
               with_client_ops_db repo (fun _db ->
                  Sync_client_op.update_graph_uuid repo (Some "graph-1");
                  Sync_client_op.update_local_tx repo 0;
                  set_ws_sync_config ();
                  set_auth_token ~token:"first" ();
                  Sync_auth.id_token_expired_fn := (fun _ -> false);
                  Sync_client.websocket_connect_fn :=
                    (fun ~url:_ ~on_event:_ ->
                       incr connect_calls;
                       Db_worker_effect.error (Failure "handshake rejected"));
                  let stale_ws =
                    Sync_state.fake_ws ~ready_state:3 ~on_send:ignore ~on_close:ignore ()
                  in
                  let stale_client = Sync_state.new_client repo in
                  stale_client.graph_id <- Some "graph-1";
                  stale_client.ws <- Some stale_ws;
                  stale_client.ws_state := Sync_state.Ws_open;
                  Sync_state.db_sync_client := Some stale_client;
                  await (Sync_client.start repo);
                  check "a stale socket with no retry scheduled reconnects"
                    (!connect_calls = 1);
                  await (Sync_client.start repo);
                  check "repeated start respects the scheduled backoff"
                    (!connect_calls = 1);
                  set_auth_token ~token:"renewed" ();
                  await (Sync_client.start repo);
                  check "fresh credentials allow an immediate reconnect"
                    (!connect_calls = 2);
                  await (Sync_client.stop ())))
            ~finally:(fun () ->
              Sync_client.websocket_connect_fn := original_connect;
              Sync_auth.id_token_expired_fn := original_expired;
              Sync_state.db_sync_client := None;
              Worker_state.set_db_sync_config Wire.Nil;
              ignore (await (Sync_client.stop ())))))

(* ---- restart_test.cljs: large-title rehydration ---- *)

let rehydrate_fixture n =
  let conn = Datascript.create_conn ~schema:(Datascript.schema_of_edn_string "{}") () in
  let items =
    List.init n (fun i ->
        let eid = i + 1 in
        let obj_wire = Sync_large_title.large_title_object_wire (string_of_int eid) "txt" in
        ignore
          (Datascript.transact_conn conn
             [ Add (Entity_id eid, "block/title", String "")
             ; Add (Entity_id eid, Sync_large_title.large_title_object_attr,
                    Ds_wire.value_of_transit obj_wire) ]);
        Wire.Array
          [ kw "db/add"; Wire.Int eid
          ; kw Sync_large_title.large_title_object_attr; obj_wire ])
  in
  conn, items

let title_of db eid =
  match Db_sync_checksum.first_datom_v db eid "block/title" with
  | Some (String s) -> Some s
  | _ -> None

(* cljs denied-large-title-batch-stops-before-requesting-every-file *)
let () =
  let repo = "denied-titles-repo" in
  let graph_id = fresh_uuid () in
  let conn, items = rehydrate_fixture 80 in
  let requests = ref 0 in
  set_auth_token ();
  let download_fn ~repo:_ ~graph_id:_ ~obj:_ ~aes_key:_ =
    incr requests;
    Sync_auth.note_asset_status graph_id (Sync_util.auth_token ()) 403;
    Db_worker_effect.error
      (Sync_util.ex_info "Access denied" [ kw "status", Wire.Int 403 ])
  in
  let error =
    await_error
      (Sync_large_title.rehydrate_large_titles repo
         ~graph_id:(Some graph_id) ~tx_data:(Some items) ~download_fn
         ~graph_e2ee:(fun () -> false)
         ~ensure_graph_aes_key:(fun ~graph_id:_ -> Db_worker_effect.pure Wire.Nil)
         ~conn:(Some conn))
  in
  check "denied large title batch fails with the denial status"
    (match error with
     | Dispatcher.Exn_info (_, kvs) ->
         Wire.get "status" (Wire.Map kvs) = Some (Wire.Int 403)
     | _ -> false);
  check "denied large title batch stops before requesting every file"
    (!requests >= 1 && !requests <= 10)

(* cljs missing-large-title-does-not-block-later-batches — extended to
   the rehydrate level (the existing batch-level test above only counts
   download calls; this one asserts the titles land on the entities). *)
let () =
  let repo = "missing-title-repo" in
  let graph_id = fresh_uuid () in
  let conn, items = rehydrate_fixture 11 in
  let download_fn ~repo:_ ~graph_id:_ ~obj ~aes_key:_ =
    match Wire.get "asset-uuid" obj with
    | Some (Wire.String "1") ->
        Db_worker_effect.error
          (Sync_util.ex_info "Missing title" [ kw "status", Wire.Int 404 ])
    | _ -> Db_worker_effect.pure "title"
  in
  let error =
    await_error
      (Sync_large_title.rehydrate_large_titles repo
         ~graph_id:(Some graph_id) ~tx_data:(Some items) ~download_fn
         ~graph_e2ee:(fun () -> false)
         ~ensure_graph_aes_key:(fun ~graph_id:_ -> Db_worker_effect.pure Wire.Nil)
         ~conn:(Some conn))
  in
  check "a missing large title is reported after the batches"
    (match error with
     | Dispatcher.Exn_info (_, kvs) ->
         Wire.get "status" (Wire.Map kvs) = Some (Wire.Int 404)
     | _ -> false);
  let db = Datascript.db conn in
  check "a missing large title does not block later batches"
    (title_of db 1 = Some ""
     && List.for_all (fun eid -> title_of db eid = Some "title")
          (List.init 10 (fun i -> i + 2)))

(* A journal row is committed before its large-title enrichment runs. Random
   editing can delete the block in that window, so an absent entity is an
   obsolete download rather than a reason to abort the rest of the batch. *)
let () =
  let repo = "rehydrate-deleted-entity-repo" in
  let graph_id = fresh_uuid () in
  let conn, valid_items = rehydrate_fixture 1 in
  let missing_obj = Sync_large_title.large_title_object_wire "missing-entity" "txt" in
  let items =
    Wire.Array
      [ kw "db/add"; Wire.Int 999
      ; kw Sync_large_title.large_title_object_attr; missing_obj ]
    :: valid_items
  in
  let calls = ref [] in
  let download_fn ~repo:_ ~graph_id:_ ~obj ~aes_key:_ =
    (match Wire.get "asset-uuid" obj with
     | Some (Wire.String uuid) -> calls := uuid :: !calls
     | _ -> ());
    Db_worker_effect.pure "title"
  in
  let outcome = ref None in
  Db_worker_effect.on_any
    (Sync_large_title.rehydrate_large_titles repo
       ~graph_id:(Some graph_id) ~tx_data:(Some items) ~download_fn
       ~graph_e2ee:(fun () -> false)
       ~ensure_graph_aes_key:(fun ~graph_id:_ -> Db_worker_effect.pure Wire.Nil)
       ~conn:(Some conn))
    (fun v -> outcome := Some (Ok v))
    (fun e -> outcome := Some (Error e));
  check "a deleted large-title entity does not fail rehydration"
    (match !outcome with
     | Some (Ok ()) -> true
     | _ -> false);
  check "a deleted large-title entity does not block later titles"
    (!calls = [ "1" ] && title_of (Datascript.db conn) 1 = Some "title")

(* cljs rehydration-preserves-local-edits-and-replaced-references *)
let () =
  let repo = "rehydrate-edits-repo" in
  let graph_id = fresh_uuid () in
  let conn, items = rehydrate_fixture 5 in
  ignore
    (Datascript.transact_conn conn
       [ Add (Entity_id 1, "block/title", String "already restored")
       ; Retract (Entity_id 5, "block/title", None) ]);
  let calls = ref [] in
  let download_fn ~repo:_ ~graph_id:_ ~obj ~aes_key:_ =
    (match Wire.get "asset-uuid" obj with
     | Some (Wire.String uuid) ->
         calls := uuid :: !calls;
         (match uuid with
          | "2" ->
              ignore
                (Datascript.transact_conn conn
                   [ Add (Entity_id 2, "block/title", String "edited") ])
          | "3" ->
              ignore
                (Datascript.transact_conn conn
                   [ Add (Entity_id 3, Sync_large_title.large_title_object_attr,
                          Ds_wire.value_of_transit
                            (Sync_large_title.large_title_object_wire "new" "txt")) ])
          | _ -> ())
     | _ -> ());
    Db_worker_effect.pure "downloaded"
  in
  await
    (Sync_large_title.rehydrate_large_titles repo
       ~graph_id:(Some graph_id) ~tx_data:(Some items) ~download_fn
       ~graph_e2ee:(fun () -> false)
       ~ensure_graph_aes_key:(fun ~graph_id:_ -> Db_worker_effect.pure Wire.Nil)
       ~conn:(Some conn));
  let db = Datascript.db conn in
  check "rehydration skips restored and deleted titles"
    (List.rev !calls = [ "2"; "3"; "4" ]);
  check "rehydration preserves local edits and replaced references"
    (title_of db 1 = Some "already restored"
     && title_of db 2 = Some "edited"
     && title_of db 3 = Some ""
     && title_of db 4 = Some "downloaded"
     && title_of db 5 = None)

(* Regression for plaintext sync repair loop: when an offloaded title is
   replaced, the confirmed conn can still hold the previous hydrated large
   title because the server journal only carries the object replacement.
   That confirmed value is authoritative server state, not a local edit. *)
let () =
  let repo = "rehydrate-replaced-object-repo" in
  let graph_id = fresh_uuid () in
  let schema = Datascript.schema_of_edn_string "{}" in
  let display = Datascript.create_conn ~schema () in
  let confirmed = Datascript.create_conn ~schema () in
  let eid = 1 in
  let old_title = String.make 5000 'o' in
  let new_title = String.make 5000 'n' in
  let obj_wire = Sync_large_title.large_title_object_wire "replacement" "txt" in
  List.iter
    (fun conn ->
       ignore
         (Datascript.transact_conn conn
            [ Add (Entity_id eid, "block/title", String old_title)
            ; Add (Entity_id eid, Sync_large_title.large_title_object_attr,
                   Ds_wire.value_of_transit obj_wire) ]))
    [ display; confirmed ];
  let item =
    Wire.Array
      [ kw "db/add"; Wire.Int eid
      ; kw Sync_large_title.large_title_object_attr; obj_wire ]
  in
  let downloads = ref 0 in
  let download_fn ~repo:_ ~graph_id:_ ~obj:_ ~aes_key:_ =
    incr downloads;
    Db_worker_effect.pure new_title
  in
  Sync_state.set_server_conn repo confirmed;
  Fun.protect
    ~finally:(fun () -> Sync_state.drop_server_conn repo)
    (fun () ->
       await
         (Sync_large_title.rehydrate_large_titles repo
            ~graph_id:(Some graph_id) ~tx_data:(Some [ item ]) ~download_fn
            ~graph_e2ee:(fun () -> false)
            ~ensure_graph_aes_key:(fun ~graph_id:_ -> Db_worker_effect.pure Wire.Nil)
            ~conn:(Some display));
       check "a replaced large title object is downloaded once"
         (!downloads = 1);
       check "rehydration replaces the stale confirmed large title"
         (title_of (Datascript.db confirmed) eid = Some new_title);
       check "rehydration replaces the same stale displayed large title"
         (title_of (Datascript.db display) eid = Some new_title))

(* Reconnect recovery scans the confirmed conn rather than the journal
   tx-data. A replacement object whose download was interrupted still has
   only the older hydrated title; the object datom is newer than that
   title, so recovery must download it instead of trusting the cache. *)
let () =
  let repo = "rehydrate-interrupted-replacement-repo" in
  let graph_id = fresh_uuid () in
  let schema = Datascript.schema_of_edn_string "{}" in
  let display = Datascript.create_conn ~schema () in
  let confirmed = Datascript.create_conn ~schema () in
  let eid = 1 in
  let old_title = String.make 5000 'o' in
  let new_title = String.make 5000 'n' in
  let old_obj = Sync_large_title.large_title_object_wire "old" "txt" in
  let new_obj = Sync_large_title.large_title_object_wire "replacement" "txt" in
  List.iter
    (fun conn ->
       ignore
         (Datascript.transact_conn conn
            [ Add (Entity_id eid, "block/title", String old_title)
            ; Add (Entity_id eid, Sync_large_title.large_title_object_attr,
                   Ds_wire.value_of_transit old_obj) ]);
       ignore
         (Datascript.transact_conn conn
            [ Retract (Entity_id eid, Sync_large_title.large_title_object_attr,
                       Some (Ds_wire.value_of_transit old_obj))
            ; Add (Entity_id eid, Sync_large_title.large_title_object_attr,
                   Ds_wire.value_of_transit new_obj) ]))
    [ display; confirmed ];
  let downloads = ref 0 in
  let download_fn ~repo:_ ~graph_id:_ ~obj:_ ~aes_key:_ =
    incr downloads;
    Db_worker_effect.pure new_title
  in
  Sync_state.set_server_conn repo confirmed;
  Fun.protect
    ~finally:(fun () -> Sync_state.drop_server_conn repo)
    (fun () ->
       await
         (Sync_large_title.rehydrate_large_titles repo
            ~graph_id:(Some graph_id) ~tx_data:None ~download_fn
            ~graph_e2ee:(fun () -> false)
            ~ensure_graph_aes_key:(fun ~graph_id:_ -> Db_worker_effect.pure Wire.Nil)
            ~conn:(Some display));
       check "reconnect recovery downloads an interrupted replacement"
         (!downloads = 1);
       check "reconnect recovery replaces the stale confirmed title"
         (title_of (Datascript.db confirmed) eid = Some new_title);
       check "reconnect recovery replaces the stale displayed title"
         (title_of (Datascript.db display) eid = Some new_title))

(* A large-title download can finish after a newer inline title was
   journaled but before the old object removal arrives in a later chunk.
   The object still matches during that window, so confirmed-state
   eligibility must not overwrite the inline title. *)
let check_inline_title_race ~before_download ~local_edit =
  let repo = "rehydrate-inline-race-repo" in
  let graph_id = fresh_uuid () in
  let schema = Datascript.schema_of_edn_string "{}" in
  let display = Datascript.create_conn ~schema () in
  let confirmed = Datascript.create_conn ~schema () in
  let eid = 1 in
  let old_title = String.make 5000 'o' in
  let inline_title = "new inline title" in
  let obj_wire = Sync_large_title.large_title_object_wire "raced" "txt" in
  List.iter
    (fun conn ->
       ignore
         (Datascript.transact_conn conn
            [ Add (Entity_id eid, "block/title", String old_title)
            ; Add (Entity_id eid, Sync_large_title.large_title_object_attr,
                   Ds_wire.value_of_transit obj_wire) ]))
    [ display; confirmed ];
  let item =
    Wire.Array
      [ kw "db/add"; Wire.Int eid
      ; kw Sync_large_title.large_title_object_attr; obj_wire ]
  in
  let update_inline () =
    List.iter
      (fun conn ->
         ignore
           (Datascript.transact_conn conn
              [ Add (Entity_id eid, "block/title", String inline_title) ]))
      [ display; confirmed ];
    if local_edit then
      ignore (Datascript.transact_conn display
                [ Add (Entity_id eid, "block/title", String "local edit") ])
  in
  if before_download then update_inline ();
  let download_fn ~repo:_ ~graph_id:_ ~obj:_ ~aes_key:_ =
    check "a newer inline title skips the stale download" (not before_download);
    if not before_download then update_inline ();
    Db_worker_effect.pure (String.make 5000 'n')
  in
  Sync_state.set_server_conn repo confirmed;
  Fun.protect
    ~finally:(fun () -> Sync_state.drop_server_conn repo)
    (fun () ->
       await
         (Sync_large_title.rehydrate_large_titles repo
            ~graph_id:(Some graph_id) ~tx_data:(Some [ item ]) ~download_fn
            ~graph_e2ee:(fun () -> false)
            ~ensure_graph_aes_key:(fun ~graph_id:_ -> Db_worker_effect.pure Wire.Nil)
            ~conn:(Some display));
       check "a stale large-title download does not overwrite a newer inline confirmed title"
         (title_of (Datascript.db confirmed) eid = Some inline_title);
       check "a stale large-title download does not overwrite a newer inline displayed title"
         (title_of (Datascript.db display) eid = Some (if local_edit then "local edit" else inline_title)))

let () =
  check_inline_title_race ~before_download:false ~local_edit:false;
  check_inline_title_race ~before_download:true ~local_edit:false;
  check_inline_title_race ~before_download:true ~local_edit:true

let () =
  let repo = "sync-publication-" ^ Uuid_gen.uuid () and name = "image.png" in
  let dir = Filename.dirname (Asset_store.path ~repo ~name) in
  Fun.protect ~finally:(fun () -> await (File_sys.remove (Filename.dirname dir)))
    (fun () ->
      let publish payload = await (Asset_store.write_bytes_if_absent ~repo ~name payload) in
      let binary = String.init 65536 (fun i -> Char.chr (i mod 256)) in
      let left = "a" ^ binary and right = "b" ^ binary in
      let other = Domain.spawn (fun () -> publish right) in
      let won = publish left in
      check "only one concurrent asset writer wins" (Domain.join other <> won);
      check "a later download leaves the winning asset intact"
        (not (publish "new") &&
         await (Asset_store.read_bytes ~repo ~name) = (if won then left else right));
      check "no temporary asset remains" (await (File_sys.readdir dir) = [name]))

(* ---- summary ---- *)

let () =
  if !failures = 0 then Printf.printf "all sync tests passed\n"
  else begin
    Printf.printf "%d sync test(s) FAILED\n" !failures;
    exit 1
  end
