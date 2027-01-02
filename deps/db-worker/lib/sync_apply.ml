(* frontend.worker.sync.apply-txs — pending tx persistence, the local-tx
   enqueue/upload pipeline, and the shared tx-item/pending helpers used
   by Sync_replay (remote tx application, pending replay, conflicts, and
   undo/redo history actions live there).

   Cross-package deps via Sync_deps:
     - crypt hooks: graph_e2ee, ensure_graph_aes_key, encrypt_tx_data,
       decrypt_tx_data, encrypt_text_value, decrypt_text_value
     - capture_error (platform capture-error channel; optional)
*)

open Datascript
open Db_worker_effect.Infix


(* ---- atoms ---- *)

let repo_latest_remote_tx : (string, int) Hashtbl.t = Hashtbl.create 7
let repo_latest_remote_checksum : (string, string) Hashtbl.t =
  Hashtbl.create 7

let latest_remote_tx repo : int option =
  Hashtbl.find_opt repo_latest_remote_tx repo

let latest_remote_checksum repo : string option =
  Hashtbl.find_opt repo_latest_remote_checksum repo

let confirmed_base_mismatch repo =
  match Sync_client_op.get_local_tx repo, latest_remote_tx repo,
        latest_remote_checksum repo, Sync_state.server_conn repo with
  | Some local, Some remote, Some checksum, Some conn
    when local = remote && Db_sync_checksum.valid_checksum checksum ->
      let db = Conn.db conn in
      let expected = String.lowercase_ascii checksum in
      let local = Sync_client_op.get_local_checksum repo in
      if local = Some expected
         && Sync_client_op.has_current_checksum_format repo
         && Sync_client_op.get_local_checksum_covered_tx repo = Some db.max_tx
      then false
      else
        (* Recompute before replacing a graph. A stale incremental digest
           can be repaired without replacing any blocks. *)
        let actual = Db_sync_checksum.recompute_checksum db in
        Sync_client_op.update_local_checksum repo actual db.max_tx;
        actual <> expected
  | _ -> false

let repo_upload_stopped : (string, bool) Hashtbl.t = Hashtbl.create 7
let upload_response_timeout_ms = 120_000

(* cljs def max-upload-request-datoms — a var so tests can rebind it
   (with-redefs) the way the cljs suite does *)
let max_upload_request_datoms = ref 5000

exception Missing_pending_refs of string list * string

let raise_missing_pending_refs ?(kind = "ref") refs =
  raise
    (Missing_pending_refs
       ( refs
       , Printf.sprintf "pending tx references missing %s %s" kind
           (String.concat "," refs) ))

(* Strict missing-ref failures usually mean that an earlier create must be
   confirmed before this edit can be rebased. Repeating the whole sanitize /
   rebase cycle on every flush only amplifies logs and worker CPU. Retry an
   unchanged failure when its exact missing UUIDs become available, otherwise
   with a bounded backoff. Successful or dropped rows clear this small
   in-memory state below. *)
type upload_prepare_failure =
  { upf_input_hash : string
  ; upf_missing_refs : string list
  ; upf_failures : int
  ; upf_last_failure : Time.monotonic_ms
  }

type upload_prepare_entry_result =
  | Upload_entry_ready of Wire.t list
  | Upload_entry_failed
  | Upload_entry_backoff_deferred

let upload_prepare_failures :
    ((string option * string), upload_prepare_failure) Hashtbl.t =
  Hashtbl.create 31

let upload_prepare_input_hash ~created_delta items =
  let input =
    String.concat "\n" created_delta ^ "\n"
    ^ String.concat "\n" (List.map Transit_codec.to_string items)
  in
  Digest.to_hex (Digest.string input)

let upload_prepare_retry_delay_ms failures =
  let shift = min 5 (failures - 1) in
  min 30_000. (250. *. float_of_int (1 lsl shift))

let upload_prepare_backoff_active key ~input_hash ~refs_available ~visible =
  match Hashtbl.find_opt upload_prepare_failures key with
  | Some state when state.upf_input_hash = input_hash ->
      if state.upf_missing_refs <> []
         && (List.for_all refs_available state.upf_missing_refs
             || not (List.for_all visible state.upf_missing_refs))
      then false
      else
        Time.diff_monotonic_ms state.upf_last_failure (Time.monotonic_now ())
        < upload_prepare_retry_delay_ms state.upf_failures
  | _ -> false

let record_upload_prepare_failure key ~input_hash ~missing_refs =
  let previous_failures =
    match Hashtbl.find_opt upload_prepare_failures key with
    | Some state when state.upf_input_hash = input_hash ->
        state.upf_failures
    | _ -> 0
  in
  let failures = previous_failures + 1 in
  Hashtbl.replace upload_prepare_failures key
    { upf_input_hash = input_hash
    ; upf_missing_refs = missing_refs
    ; upf_failures = failures
    ; upf_last_failure = Time.monotonic_now ()
    }

let set_upload_stopped repo stopped =
  Hashtbl.replace repo_upload_stopped repo stopped;
  stopped

let upload_stopped repo : bool =
  match Hashtbl.find_opt repo_upload_stopped repo with
  | Some b -> b
  | None -> false

let current_client repo : Sync_state.client option =
  Sync_presence.current_client repo

let sync_counts repo : Wire.t option =
  Sync_presence.sync_counts
    ~get_missing_asset_upload_files:Sync_assets.get_missing_asset_upload_files
    ~latest_remote_tx:repo_latest_remote_tx
    ~latest_remote_checksum:repo_latest_remote_checksum repo

let broadcast_rtc_state (client : Sync_state.client option) : unit =
  match client with
  | Some client ->
      Broadcast.to_clients ~kind:"rtc-sync-state"
        ~transit_payload:
          (Transit_codec.to_string
             (Wire.Array
                [ Wire.keyword "rtc-sync-state"
                ; Sync_presence.rtc_state_payload ~sync_counts client ]))
  | None -> ()

(* ---- ignored attrs ---- *)

let reverse_data_ignored_attrs = [ "block/tx-id" ]

let rtc_ignored_attrs =
  reverse_data_ignored_attrs @ Sync_const.ignore_attrs_when_syncing
  @ Sync_const.ignore_entities_when_init_upload @ [ "block/pre-block?" ]

let remove_ignored_attrs (tx_data : datom list) : datom list =
  List.filter (fun (d : datom) -> not (List.mem d.a rtc_ignored_attrs)) tx_data

(* normalize-tx-data on tx-report datoms; returns wire tx forms *)
let normalize_tx_data ?memo (db_after : db) (db_before : db)
    (tx_data : datom list) : Wire.t list =
  tx_data
  |> remove_ignored_attrs
  |> Db_normalize.wire_of_datoms
  |> Db_normalize.normalize_tx_data ?memo db_after db_before
  |> List.filter (fun item ->
         let e = Db_normalize.nth_wire item 1 in
         match e with
         | Wire.Keyword ident ->
             not (Sync_const.is_ignored_entity ident)
         | _ -> true)

(* reverse-tx-data: datoms -> reversed wire tx forms *)
let reverse_tx_data ?memo (db_before : db) (db_after : db)
    (tx_data : datom list) : Wire.t list =
  tx_data
  |> List.rev
  |> List.filter_map (fun (d : datom) ->
         let reversed =
           Db_normalize.wire_of_datom { d with added = not d.added }
         in
         Db_normalize.normalize_datom ?memo db_before db_after reversed)
  |> Db_normalize.replace_attr_retract_with_retract_entity_v2 ?memo db_after
  |> Db_normalize.reorder_retract_entity

let ws_open = Sync_transport.ws_open

let send (ws : Sync_state.ws_endpoint) (message : Wire.t)
    : unit Db_worker_effect.t =
  Sync_transport.send ws message

let tx_items_of (w : Wire.t) : Wire.t list =
  match w with Wire.Array xs | Wire.List xs -> xs | _ -> []

let report_upload_response_timeout (client : Sync_state.client)
    (request : Sync_state.upload_request) : unit =
  let repo = client.repo in
  let ws = client.ws in
  let online = Sync_state.online () in
  let ws_open_state =
    match ws with Some ws -> ws_open ws | None -> false
  in
  if online && ws_open_state then begin
    let elapsed_ms =
      Time.diff_monotonic_ms request.sent_at (Time.monotonic_now ())
    in
    let outliner_op_tag =
      match request.outliner_ops with
      | [] -> Wire.Nil
      | ops -> Wire.String (String.concat "," ops)
    in
    let data =
      Wire.Map
        (List.filter_map Fun.id
           [ Some (Wire.keyword "source", Wire.String "db-sync")
           ; Some (Wire.keyword "operation", Wire.String "upload-tx-batch")
           ; Some (Wire.keyword "repo", Wire.String repo)
           ; Some
               ( Wire.keyword "graph-id"
               , (match client.graph_id with
                  | Some g -> Wire.String g
                  | None -> Wire.Nil) )
           ; Some (Wire.keyword "timeout-ms", Wire.Int upload_response_timeout_ms)
           ; Some (Wire.keyword "elapsed-ms", Wire.Float elapsed_ms)
           ; Some (Wire.keyword "tx-count", Wire.Int (List.length request.entries))
           ; Some
               ( Wire.keyword "t-before"
               , (match request.t_before with
                  | Some t -> Wire.Int t
                  | None -> Wire.Nil) )
           ; Some
               ( Wire.keyword "latest-remote-tx"
               , (match Hashtbl.find_opt repo_latest_remote_tx repo with
                  | Some t -> Wire.Int t
                  | None -> Wire.Nil) )
           ; Some
               ( Wire.keyword "current-local-tx"
               , (match Sync_client_op.get_local_tx repo with
                  | Some t -> Wire.Int t
                  | None -> Wire.Nil) )
           ; Some (Wire.keyword "online?", Wire.Bool online)
           ; Some (Wire.keyword "ws-open?", Wire.Bool ws_open_state)
           ; (match request.outliner_ops with
              | [] -> None
              | _ -> Some (Wire.keyword "outliner-op", outliner_op_tag)) ])
    in
    Worker_log.error "db-sync/upload-response-timeout"
      (List.map
         (fun (k, v) ->
            ( (match k with Wire.Keyword s | Wire.String s -> s | _ -> "?")
            , Transit_codec.to_string v ))
         (Wire.as_map data));
    (try
       match !Sync_deps.capture_error with
       | Some fn ->
           fn "Sync upload request did not get response" data
             (Wire.Map
                [ ( Wire.keyword "tx-ids"
                  , Wire.Array
                      (List.map (fun (_, id) -> Wire.String id) request.entries) )
                ; ( Wire.keyword "outliner-ops"
                  , Wire.Array
                      (List.map (fun s -> Wire.String s)
                         request.outliner_ops) ) ])
       | None -> ()
     with e ->
       Worker_log.error "db-sync/report-upload-response-timeout-failed"
         [ "repo", repo; "error", Printexc.to_string e ])
  end

let finish_upload_request (client : Sync_state.client) =
  let request = !(client.upload_request) in
  client.upload_request := None;
  Option.iter (fun (request : Sync_state.upload_request) ->
      match request.response with
      | Awaiting_response timer -> Option.iter Timers.clear timer
      | Closing_socket -> ()) request

let awaiting_upload_response (client : Sync_state.client) =
  match !(client.upload_request) with
  | Some { response = Awaiting_response _; _ } as request -> request
  | _ -> None

let close_upload_socket (client : Sync_state.client) =
  Option.iter (fun (request : Sync_state.upload_request) ->
      match request.response with
      | Awaiting_response timer ->
          request.response <- Closing_socket;
          Option.iter Timers.clear timer
      | Closing_socket -> ()) !(client.upload_request);
  Option.iter (fun ws ->
      Db_worker_effect.async (fun () -> Sync_state.ws_endpoint_close ws)) client.ws

let start_upload_request (client : Sync_state.client)
    (request : Sync_state.upload_request) : unit =
  if Option.is_some !(client.upload_request) then invalid_arg "Upload request already active";
  let snapshot = Sync_state.capture_connection_snapshot client in
  let timer = Timers.set_timeout upload_response_timeout_ms (fun () ->
      Sync_state.with_graph_access (fun () ->
          match awaiting_upload_response client with
          | Some current when current == request
                              && Sync_state.connection_snapshot_current client snapshot ->
              report_upload_response_timeout client request;
              (* Hold the upload slot while closing the socket. The next
                 connection pulls the journal before retrying. *)
              close_upload_socket client
          | _ -> ())) in
  request.response <- Awaiting_response (Some timer);
  client.upload_request := Some request

(* ---- large title wrappers ---- *)

let upload_large_title repo graph_id title (aes_key : Wire.t)
    : Wire.t Db_worker_effect.t =
  Sync_large_title.upload_large_title ~repo ~graph_id ~title ~aes_key
    ~http_base:
      (Option.value
         (Sync_auth.http_base_url (Worker_state.db_sync_config ()))
         ~default:"")
    ~auth_headers:(Sync_auth.auth_headers ())

let offload_large_titles repo graph_id (tx_data : Wire.t list)
    (aes_key : Wire.t) : Wire.t list Db_worker_effect.t =
  Sync_large_title.offload_large_titles tx_data
    ~upload_fn:(fun title -> upload_large_title repo graph_id title aes_key)

let rehydrate_large_titles ?is_current repo ~(tx_data : Wire.t list option)
    ~(graph_id : string option) : unit Db_worker_effect.t =
  Sync_large_title.rehydrate_large_titles ?is_current repo ~tx_data ~graph_id
    ~graph_e2ee:(fun () ->
       match Worker_state.datascript_conn repo with
       | Some conn ->
           Sync_deps.require "graph_e2ee" Sync_deps.graph_e2ee (Conn.db conn)
       | None -> false)
    ~ensure_graph_aes_key:(fun ~graph_id ->
      Sync_deps.require "ensure_graph_aes_key" Sync_deps.ensure_graph_aes_key repo (Some graph_id))
    ~conn:(Worker_state.datascript_conn repo)
    ~download_fn:(fun ~repo ~graph_id ~obj ~aes_key ->
       Sync_large_title.download_large_title ~repo ~graph_id ~obj ~aes_key
         ~http_base:
           (Option.value
              (Sync_auth.http_base_url (Worker_state.db_sync_config ()))
              ~default:"")
         ~auth_headers:(Sync_auth.auth_headers ()))

let rehydrate_large_titles_from_db repo graph_id : unit Db_worker_effect.t =
  Sync_large_title.rehydrate_large_titles_from_db repo graph_id
    ~rehydrate:(fun ~tx_data ~graph_id ->
       rehydrate_large_titles repo ~tx_data:(Some tx_data)
         ~graph_id:(Some graph_id))

let request_asset_download repo asset_uuid : unit =
  Sync_assets.request_asset_download repo asset_uuid
    ~current_client ~enqueue_asset_task:Sync_assets.enqueue_asset_task
    ~broadcast_rtc_state:(fun client -> broadcast_rtc_state (Some client))

(* ---- history op helpers ---- *)

let normalize_tx_data_for_rebase tx_data =
  tx_items_of tx_data
  |> List.map (function
       | Wire.Array [ op; e; a; v; _t ] -> Wire.Array [ op; e; a; v ]
       | item -> item)
  |> Db_normalize.reorder_retract_entity

let inferred_outliner_ops (tx_meta : tx_meta) : bool =
  List.assoc_opt "outliner-ops" tx_meta = None
  && List.assoc_opt "undo?" tx_meta <> Some (Bool true)
  && List.assoc_opt "redo?" tx_meta <> Some (Bool true)
  && List.assoc_opt "outliner-op" tx_meta <> Some (Keyword "batch-import-edn")

let tx_meta_outliner_op (tx_meta : tx_meta) : value option =
  match List.assoc_opt "original-outliner-op" tx_meta with
  | Some (Keyword ("fix" | "db-migrate")) as op -> op
  | _ ->
      match List.assoc_opt "outliner-op" tx_meta with
      | Some _ as op -> op
      | None when List.assoc_opt "db-migrate?" tx_meta = Some (Bool true) ->
          Some (Keyword "db-migrate")
      | None -> None

let migration_tx_flags : tx_meta =
  [ "db-migrate?", Bool true; "skip-validate-db?", Bool true ]

let apply_tx_meta (remote_tx : Wire.t) : tx_meta =
  let outliner_op =
    match Wire.get "outliner-op" remote_tx with
    | Some (Wire.Keyword s) -> Some s
    | _ -> None
  in
  let base =
    [ "transact-remote?", Bool true; "persist-op?", Bool false ]
    @ (match Wire.get "t" remote_tx with
       | Some (Wire.Int n) -> [ "t", Int64 (Int64.of_int n) ]
       | _ -> [])
  in
  let with_op =
    match outliner_op with
    | Some op -> base @ [ "outliner-op", Keyword op ]
    | None -> base
  in
  match outliner_op with
  | Some "db-migrate" -> with_op @ migration_tx_flags
  | _ -> with_op

let perf_time_ms () = Time.monotonic_now ()

let log_outliner_op_perf (_data : (string * string) list) : unit =
  if !Sync_state.dev_or_test then
    Worker_log.info ":db-worker/outliner-op-perf" _data

(* ---- tx item helpers (wire items) ---- *)

let uuid_str_of_wire (v : Wire.t) : string option =
  match v with
  | Wire.Uuid s -> Some s
  | Wire.String s when Sync_state.uuid_string s -> Some s
  | _ -> None

let item_nth (item : Wire.t) i = Db_normalize.nth_wire item i

let tx_item_block_uuid (db : db) (v : Wire.t) : string option =
  match v with
  | Wire.Uuid s -> Some s
  | Wire.String s when Sync_state.uuid_string s -> Some s
  | Wire.Array [ a; u ] | Wire.List [ a; u ]
    when a = Wire.keyword "block/uuid" ->
      uuid_str_of_wire u
  | Wire.Int n -> (
      match Datascript.entity db (Entity_id n) with
      | Some e -> (
          match Datascript.entity_attr e "block/uuid" with
          | Some (One_value (Uuid s)) -> Some s
          | _ -> None)
      | None -> None)
  | _ -> None

(* cljs tx items may be (d/datom ...) records: [e a v tx] with added =
   (pos? tx). On the wire they arrive as #datascript/Datom tagged values,
   and after the wire->value->wire sanitize round-trip as
   [datascript/Datom [e a v tx]] vectors *)
let datom_item_parts (item : Wire.t) : (Wire.t * Wire.t * int) option =
  let rep =
    match item with
    | Wire.Tagged ("datascript/Datom", rep) -> Some rep
    | Wire.Array [ Wire.Symbol "datascript/Datom"; rep ]
    | Wire.List [ Wire.Symbol "datascript/Datom"; rep ] -> Some rep
    | _ -> None
  in
  match rep with
  | Some (Wire.Array [ e; a; _; Wire.Int tx ])
  | Some (Wire.List [ e; a; _; Wire.Int tx ]) -> Some (e, a, tx)
  | _ -> None

let tx_item_entity (item : Wire.t) : Wire.t =
  match datom_item_parts item with
  | Some (e, _, _) -> e
  | None -> item_nth item 1

let tx_item_attr (item : Wire.t) : Wire.t =
  match datom_item_parts item with
  | Some (_, a, _) -> a
  | None -> item_nth item 2

let tx_item_add (item : Wire.t) : bool =
  match datom_item_parts item with
  | Some (_, _, tx) -> tx > 0
  | None -> item_nth item 0 = Wire.keyword "db/add"

let tx_item_retract (item : Wire.t) : bool =
  match datom_item_parts item with
  | Some (_, _, tx) -> tx <= 0
  | None -> item_nth item 0 = Wire.keyword "db/retract"

let block_uuid_lookup_ref_value (v : Wire.t) : string option =
  match v with
  | Wire.Array [ a; u ] | Wire.List [ a; u ]
    when a = Wire.keyword "block/uuid" ->
      uuid_str_of_wire u
  | _ -> None

let rec block_uuid_refs_deep (w : Wire.t) : string list =
  (* flat pos-1/pos-3 inspection misses refs nested inside value
     collections (cardinality-many ref attrs carry colls of lookup-refs),
     cas/fn slots past position 3, and map-form tx entries — walk the
     whole item so every [:block/uuid u] reaches the detectors *)
  match block_uuid_lookup_ref_value w with
  | Some u -> [ u ]
  | None -> (
      match w with
      | Wire.Array xs | Wire.List xs | Wire.Set xs ->
          List.concat_map block_uuid_refs_deep xs
      | Wire.Map kvs ->
          List.concat_map
            (fun (k, v) -> block_uuid_refs_deep k @ block_uuid_refs_deep v)
            kvs
      | Wire.Tagged (_, v) -> block_uuid_refs_deep v
      | _ -> [])

let ref_attr (db : db) (attr : attr) : bool =
  Schema.schema_attr_is_ref (Datascript.schema db) attr
  || Db_normalize.entity_value_type_ref db attr

(* e-position bare uuid forms — normalized tx entries emit the entity
   position as a uuid string/keyword-less value (not the [:block/uuid u]
   lookup-ref shape). An unresolvable one is a missing ref exactly like a
   lookup-ref miss: without this, `db/add` onto it registers the string
   as a tempid and materializes a uuid-less shell entity. Value-position
   bare uuids are NOT refs (a [:db/add e :block/uuid u] value creates u),
   so this applies only to the entity slot. *)
let entity_pos_uuid (e : Wire.t) : string option =
  match block_uuid_lookup_ref_value e with
  | Some u -> Some u
  | None -> (
      match e with
      | Wire.Uuid u -> Some (Datascript.Util.uuid_canonicalize u)
      | Wire.String s when Sync_state.uuid_string s ->
          Some (Datascript.Util.uuid_canonicalize s)
      | _ -> None)

let tx_item_ref_block_uuids (item : Wire.t) : string list =
  (* cljs inspects (second item) and (nth item 3 nil) on ANY vector —
     short ops like [:db/retractEntity [:block/uuid u]] carry the ref at
     position 1 and must not slip past the missing-ref detectors; the
     deep walk additionally covers refs inside coll values *)
  match item with
  | Wire.Array l | Wire.List l when List.length l >= 2 ->
      List.filter_map entity_pos_uuid [ List.nth l 1 ]
      @ List.filter_map block_uuid_lookup_ref_value
          (if List.length l >= 4 then [ List.nth l 3 ] else [])
      @ block_uuid_refs_deep item
  | _ -> block_uuid_refs_deep item

let tx_item_retract_entity_block_uuid (item : Wire.t) : string option =
  match item with
  | Wire.Array [ op; e ] | Wire.List [ op; e ]
    when op = Wire.keyword "db/retractEntity" || op = Wire.keyword "db.fn/retractEntity" -> (
      match block_uuid_lookup_ref_value e with
      | Some u -> Some u
      | None -> (
          (* verbatim txs carry the e-position as a bare uuid string —
             a lookup-ref matcher alone misses those and remote-deleted
             tracking never records the delete *)
          uuid_str_of_wire e))
  | Wire.Array [ op; _; a; v ] | Wire.List [ op; _; a; v ]
    when op = Wire.keyword "db/retract" && a = Wire.keyword "block/uuid" -> (
      (* a journaled entity delete lands as a plain datom retract of the
         uuid attr — without counting it, remote-deleted tracking never
         sees the delete and a later verbatim confirm resurrects the
         entity *)
      match block_uuid_lookup_ref_value v with
      | Some u -> Some u
      | None -> uuid_str_of_wire v)
  | _ -> None

(* set ops on string lists *)
module SSet = Set.Make (String)

(* keys for the confirmed-asserted set: subject and ref values
   normalize to block/uuid strings so a pending row's eid/lookup-ref
   forms and the confirmed datom forms collide on the same key; plain
   values serialize through the transit codec for the same reason.
   "eid:"/raw-wire fallbacks keep unresolvable subjects distinct *)
let asserted_e_key_of_wire (db : db) (e : Wire.t) : string =
  match tx_item_block_uuid db e with
  | Some u -> "u" ^ u
  | None -> "w" ^ Transit_codec.to_string e

let asserted_v_key_of_wire (db : db) (a : string) (v : Wire.t) : string =
  if Ldb.ref_attr db a then
    match tx_item_block_uuid db v with
    | Some u -> "r" ^ u
    | None -> "w" ^ Transit_codec.to_string v
  else "v" ^ Transit_codec.to_string v

let asserted_key_of_item (db : db) (e : Wire.t) (a : string) (v : Wire.t)
    : string =
  asserted_e_key_of_wire db e ^ "" ^ a ^ ""
  ^ asserted_v_key_of_wire db a v

let asserted_key_of_datom (db : db) (d : datom) : string option =
  let e_key =
    match Datascript.entity db (Entity_id d.e) with
    | Some ent -> (
        match Datascript.entity_attr ent "block/uuid" with
        | Some (One_value (Uuid u)) -> "u" ^ u
        | _ -> "i" ^ string_of_int d.e)
    | None -> "i" ^ string_of_int d.e
  in
  let v_key =
    match d.v with
    | Ref eid -> (
        match Datascript.entity db (Entity_id eid) with
        | Some ent -> (
            match Datascript.entity_attr ent "block/uuid" with
            | Some (One_value (Uuid u)) -> Some ("r" ^ u)
            | _ -> None)
        | None -> None)
    | _ -> Some ("v" ^ Transit_codec.to_string (Ds_wire.transit_of_value d.v))
  in
  match v_key with
  | Some vk -> Some (e_key ^ "" ^ d.a ^ "" ^ vk)
  | None -> None

(* fold applied confirmed items into remote_asserted: db/add and db/cas
   assert, db/retract and retractEntity rescind. Items that never made
   it through the apply pipeline are absent — record exactly what
   transacted. Call on the server conn only *)
let record_remote_asserted (db : db) (repo : string) (items : Wire.t list)
    : unit =
  let keys = ref (Sync_state.remote_asserted repo) in
  let add_e_prefix k pref =
    String.length k > String.length pref
    && String.sub k 0 (String.length pref) = pref
  in
  List.iter
    (fun (item : Wire.t) ->
       match item with
       | Wire.Array (op :: e :: _)
       | Wire.List (op :: e :: _)
         when op = Wire.keyword "db/retractEntity"
              || op = Wire.keyword "db.fn/retractEntity" ->
           let pref = asserted_e_key_of_wire db e ^ "" in
           keys := SSet.filter (fun k -> not (add_e_prefix k pref)) !keys;
           (* journal-derived delete ledger for unapply: the subject
              uuid of a confirmed retractEntity is remotely deleted —
              the phantom sweep must not exempt it as "server-known" *)
           (match tx_item_block_uuid db e with
            | Some u -> Sync_state.add_remote_deleted repo u
            | None -> ())
       | Wire.Array (op :: e :: a_w :: v_w :: _)
       | Wire.List (op :: e :: a_w :: v_w :: _)
         when op = Wire.keyword "db/add" || op = Wire.keyword "db/retract"
              || op = Wire.keyword "db/cas" -> (
           match a_w with
           | Wire.Keyword a | Wire.Symbol a -> (
               (match tx_item_block_uuid db e with
                | Some u -> Sync_state.add_remote_touched repo u
                | None -> ());
               let v' =
                 if op = Wire.keyword "db/cas" then
                   match item with
                   | Wire.Array (_ :: _ :: _ :: _ :: nv :: _)
                   | Wire.List (_ :: _ :: _ :: _ :: nv :: _) -> nv
                   | _ -> v_w
                 else v_w
               in
               let k = asserted_key_of_item db e a v' in
               let retracted = ref (Sync_state.remote_retracted repo) in
               if op = Wire.keyword "db/retract" then begin
                 keys := SSet.remove k !keys;
                 retracted := SSet.add k !retracted;
                 Sync_state.set_remote_retracted repo !retracted
               end
               else begin
                 keys := SSet.add k !keys;
                 retracted := SSet.remove k !retracted;
                 Sync_state.set_remote_retracted repo !retracted
               end)
           | _ -> ())
       | _ -> ())
    items;
  Sync_state.set_remote_asserted repo !keys


module Int_set = Set.Make (Int)

(* bare uuid-string/Uuid values under a ref attr are entity refs too —
   block_uuid_refs_deep only sees [:block/uuid _] lookup arrays, so a
   normalized item carrying [:db/add e user.property/X "<uuid>"] slips
   past the detectors; left unresolvable, datascript registers the
   string as a value-only tempid and crashes the whole tx *)
let tx_item_ref_value_uuids (db : db) (item : Wire.t) : string list =
  match item with
  | Wire.Array (_ :: _ :: a :: rest) | Wire.List (_ :: _ :: a :: rest) -> (
      match a with
      | (Wire.Keyword attr | Wire.String attr) when ref_attr db attr ->
          List.filter_map
            (fun v ->
               match uuid_str_of_wire v with
               | Some u -> Some (Datascript.Util.uuid_canonicalize u)
               | None -> None)
            rest
      | _ -> [])
  | _ -> []

let tx_item_missing_block_ref ?(display_db : db option) (db : db)
    (created : SSet.t) (item : Wire.t) : bool =
  List.exists
    (fun block_uuid ->
       (not (SSet.mem block_uuid created))
       && Outliner_op.entity_of_uuid db block_uuid = None
       &&
       match display_db with
       | Some ddb -> Outliner_op.entity_of_uuid ddb block_uuid = None
       | None -> true)
    (tx_item_ref_block_uuids item @ tx_item_ref_value_uuids db item)

let tx_item_entity_block_uuid ?(temp_id_uuid = Hashtbl.create 0)
    (db : db) (item : Wire.t) : string option =
  match item with
  | Wire.Array _ | Wire.List _ -> (
      let e = item_nth item 1 in
      match Hashtbl.find_opt temp_id_uuid e with
      | Some u -> Some u
      | None -> tx_item_block_uuid db e)
  | _ -> None

let tx_item_created_block_uuid_entry (item : Wire.t)
    : (Wire.t * string) option =
  match item with
  | Wire.Array l | Wire.List l when List.length l >= 4 -> (
      let e = List.nth l 1 and a = List.nth l 2 and v = List.nth l 3 in
      let is_add = List.nth l 0 = Wire.keyword "db/add" in
      match (is_add, a, v) with
      | true, Wire.Keyword "block/uuid", (Wire.Uuid u) -> (
          match e with
          | Wire.Int _ | Wire.String _ ->
              Some (e, u)
          | _ -> None)
      | _ -> None)
  | _ -> None

(* Concurrent journal creation seeds the same deterministic template UUIDs.
   Only suppress defaults in the creating row, never subsequent edits. *)
let skip_existing_journal_template_defaults db items =
  let existing = Hashtbl.create 4 in
  List.iter (fun item ->
    match tx_items_of item with
    | Wire.Keyword "db/add" :: ((Wire.String _ | Wire.Int _) as temp)
      :: Wire.Keyword "block/uuid" :: Wire.Uuid uuid :: _
      when String.starts_with ~prefix:"00000005-" uuid
           && Option.is_some (Datascript.entid db "block/uuid" (Uuid uuid)) ->
        Hashtbl.replace existing temp ()
    | _ -> ()) items;
  if Hashtbl.length existing = 0 then items
  else
    (* Other new blocks can still refer to the identity by tempid. *)
    List.filter (fun item ->
      match tx_items_of item with
      | Wire.Keyword "db/add" :: e :: attr :: _ ->
          attr = Wire.Keyword "block/uuid" || not (Hashtbl.mem existing e)
      | _ -> true) items

let tx_temp_id_uuid (tx_data : Wire.t list) : (Wire.t, string) Hashtbl.t =
  let tbl = Hashtbl.create 17 in
  List.iter
    (fun item ->
       match tx_item_created_block_uuid_entry item with
       | Some (k, u) -> Hashtbl.replace tbl k u
       | None -> ())
    tx_data;
  tbl

let drop_missing_block_ref_ops ?(display_db : db option) (db : db)
    (tx_data : Wire.t list) : Wire.t list =
  let temp_id_uuid = tx_temp_id_uuid tx_data in
  let created =
    Hashtbl.fold (fun _ u acc -> SSet.add u acc) temp_id_uuid SSet.empty
  in
  let stale_entity_uuids =
    List.filter_map
      (fun item ->
         if tx_item_missing_block_ref ?display_db db created item then
           tx_item_entity_block_uuid ~temp_id_uuid db item
         else None)
      tx_data
    |> List.fold_left (fun s u -> SSet.add u s) SSet.empty
  in
  List.filter
    (fun item ->
       not
         (tx_item_missing_block_ref ?display_db db created item
          ||
          match tx_item_entity_block_uuid ~temp_id_uuid db item with
          | Some u -> SSet.mem u stale_entity_uuids
          | None -> false))
    tx_data

let entity_block_uuid (db : db) (eid : int) : string option =
  match Datascript.entity db (Entity_id eid) with
  | Some e -> (
      match Datascript.entity_attr e "block/uuid" with
      | Some (One_value (Uuid s)) -> Some s
      | _ -> None)
  | None -> None

let remote_txs_db_migrate (remote_txs : Wire.t list) : bool =
  List.exists
    (fun tx -> Wire.get "outliner-op" tx = Some (Wire.keyword "db-migrate"))
    remote_txs

(* ---- upload temp-id grouping ---- *)

let upload_tempid (v : Wire.t) : bool =
  match v with
  | Wire.Int n -> n < 0
  | Wire.String _ -> true
  | _ -> false

(* [a v] lookup-refs such as [:block/uuid u]: when the same ref appears in a
   ref-attr value position elsewhere in the tx, datoms whose entity position
   is that ref are dependency-linked to the datoms pointing at it and must
   stay in the same request — otherwise an early chunk can carry e.g. a lone
   retract ahead of its add and leave the server holding a mid-state. Refs
   that appear only in entity position (nothing references them) do not
   group. *)
let lookup_ref_wire (v : Wire.t) : bool =
  match v with
  | Wire.Array [ Wire.Keyword _; _ ] | Wire.List [ Wire.Keyword _; _ ] -> true
  | _ -> false

(* cljs upload-replaced-values: the [entity attr] pairs whose
   cardinality-one value the tx retracts on an existing entity. The server
   validates each request as a whole transaction, so such a retract sent
   ahead of the add of the new value can leave the entity without a
   required attribute and be rejected. *)
let upload_replaced_values (db : db) (tx_data : Wire.t list)
    : (string, unit) Hashtbl.t =
  let replaced = Hashtbl.create 17 in
  List.iter
    (fun item ->
       match item with
       | Wire.Array l | Wire.List l -> (
           match l with
           | op :: entity :: (Wire.Keyword a as attr_wire) :: _ :: _
             when op = Wire.keyword "db/retract"
                  && List.length l >= 4
                  && (not (upload_tempid entity))
                  && not (Ldb.many_attr db a) ->
               Hashtbl.replace replaced
                 (Transit_codec.to_string (Wire.Array [ entity; attr_wire ]))
                 ()
           | _ -> ())
       | _ -> ())
    tx_data;
  replaced

(* cljs upload-tx-item-group-keys: keys of the groups an upload tx item
   belongs to. Items sharing a key are sent in one request: those of a
   tempid, which the server resolves within a request, and the retract and
   adds of a value in [replaced]. *)
let upload_tx_item_group_keys (db : db) (linked : (Wire.t, unit) Hashtbl.t)
    (replaced : (string, unit) Hashtbl.t) (item : Wire.t) : Wire.t list =
  match item with
  | Wire.Map _ -> (
      match Wire.get "db/id" item with
      | Some id when upload_tempid id -> [ id ]
      | _ -> [])
  | Wire.Array l | Wire.List l -> (
      match l with
      | op :: entity :: attr :: value :: _
        when List.mem op
               [ Wire.keyword "db/add"; Wire.keyword "db/retract"; Wire.keyword "db/cas"; Wire.keyword "db.fn/cas" ]
             && List.length l >= 4 ->
          let acc = ref [] in
          let is_ref =
            match attr with
            | Wire.Keyword a -> ref_attr db a
            | _ -> false
          in
          (* a plain non-ref add on a linked entity is leaf data and may
             split; a retract/cas or a ref edge on it is a dependency *)
          if upload_tempid entity
             || ((op <> Wire.keyword "db/add" || is_ref) && Hashtbl.mem linked entity)
          then acc := entity :: !acc;
          if is_ref && upload_tempid value then acc := value :: !acc;
          if (op = Wire.keyword "db/add" || op = Wire.keyword "db/retract")
             && Hashtbl.mem replaced
                  (Transit_codec.to_string (Wire.Array [ entity; attr ]))
          then
            acc :=
              Wire.List [ Wire.keyword "sync/value-replacement"; entity; attr ]
              :: !acc;
          !acc
      | [ op; e ]
        when (op = Wire.keyword "db/retractEntity" || op = Wire.keyword "db.fn/retractEntity")
             && (upload_tempid e || Hashtbl.mem linked e) ->
          [ e ]
      | _ -> [])
  | _ -> []

let merge_upload_tx_ranges (ranges : (int * int) list) : (int * int) list =
  let sorted =
    List.sort (fun (a, _) (b, _) -> compare a b) ranges
  in
  List.fold_left
    (fun merged (start, e) ->
       match merged with
       | (prev_start, prev_end) :: rest when start <= prev_end ->
           (prev_start, max prev_end e) :: rest
       | _ -> (start, e) :: merged)
    [] sorted
  |> List.rev

let upload_group_range_by_start (db : db) (tx_data : Wire.t list)
    : (int, int) Hashtbl.t =
  let replaced = upload_replaced_values db tx_data in
  let linked = Hashtbl.create 17 in
  List.iter
    (function
      | Wire.Array (_ :: _ :: Wire.Keyword a :: v :: _)
      | Wire.List (_ :: _ :: Wire.Keyword a :: v :: _)
        when lookup_ref_wire v && ref_attr db a ->
          Hashtbl.replace linked v ()
      | _ -> ())
    tx_data;
  let by_key : (string, int * int) Hashtbl.t = Hashtbl.create 17 in
  List.iteri
    (fun idx item ->
       List.iter
         (fun group_key ->
            let k = Transit_codec.to_string group_key in
            match Hashtbl.find_opt by_key k with
            | Some (s, e) ->
                Hashtbl.replace by_key k (min s idx, max e idx)
            | None -> Hashtbl.replace by_key k (idx, idx))
         (upload_tx_item_group_keys db linked replaced item))
    tx_data;
  let ranges =
    Hashtbl.fold (fun _ r acc -> r :: acc) by_key []
    |> merge_upload_tx_ranges
  in
  let by_start = Hashtbl.create 17 in
  List.iter (fun (s, e) -> Hashtbl.replace by_start s e) ranges;
  by_start

let next_upload_tx_group (tx_data : Wire.t list)
    (range_by_start : (int, int) Hashtbl.t) idx : int * Wire.t list =
  match Hashtbl.find_opt range_by_start idx with
  | Some e ->
      let group =
        List.filteri (fun i _ -> i >= idx && i <= e) tx_data
      in
      (e + 1, group)
  | None -> (idx + 1, [ List.nth tx_data idx ])

let next_large_upload_request_chunk (db : db) (tx_data : Wire.t list) : Wire.t list * int =
  let range_by_start = upload_group_range_by_start db tx_data in
  let total = List.length tx_data in
  let arr = Array.of_list tx_data in
  let rec loop idx chunk_len chunk_rev =
    if idx < total then begin
      let next_idx, group_len =
        match Hashtbl.find_opt range_by_start idx with
        | Some e -> (e + 1, e + 1 - idx)
        | None -> (idx + 1, 1)
      in
      let next_count = chunk_len + group_len in
      if chunk_rev <> [] && next_count > !max_upload_request_datoms then
        (List.rev chunk_rev, idx)
      else
        loop next_idx next_count
          (List.rev_append
             (Array.to_list (Array.init group_len (fun i -> arr.(idx + i))))
             chunk_rev)
    end
    else (List.rev chunk_rev, total)
  in
  loop 0 0 []

let upload_tx_groups (db : db) (tx_data : Wire.t list) : Wire.t list list =
  let range_by_start = upload_group_range_by_start db tx_data in
  let arr = Array.of_list tx_data in
  let total = Array.length arr in
  let rec loop idx groups_rev =
    if idx >= total then List.rev groups_rev
    else
      let next_idx, group_len =
        match Hashtbl.find_opt range_by_start idx with
        | Some e -> (e + 1, e + 1 - idx)
        | None -> (idx + 1, 1)
      in
      let group =
        Array.to_list (Array.init group_len (fun i -> arr.(idx + i)))
      in
      loop next_idx (group :: groups_rev)
  in
  loop 0 []

let upload_entry_with_tx_data (entry : Wire.t) (tx_data : Wire.t list) :
    Wire.t =
  Wire.Map
    (List.map
       (fun (k, v) ->
          if k = Wire.keyword "tx-data" then (k, Wire.Array tx_data)
          else (k, v))
       (Wire.as_map entry))

let mark_large_upload_fragment (entry : Wire.t) : Wire.t =
  Wire.Map
    (List.concat_map
       (fun (k, v) ->
          if k = Wire.keyword "tx-id" then
            [ Wire.keyword "large-upload-original-tx-id", v ]
          else [ k, v ])
       (Wire.as_map entry))


(* Derived block/refs facts are uploaded with the facts they were computed
   from. A peer write can make those facts stale before the upload reaches
   the server, so append a corrected refs delta after replaying each entry
   on the confirmed server state. Keeping the original facts in place is
   deliberate: large-upload receipts acknowledge original items, while the
   trailing delta fixes the final state atomically inside the same entry. *)
let upload_refs_semantic_attr (a : attr) : bool =
  a = "block/title" || a = "block/raw-title" || a = "block/link"
  || a = "block/tags" || a = "block/alias"
  || a = "logseq.property.node/display-type"
  || (Outliner_pipeline.user_visible_property a
      && not (Outliner_pipeline.is_non_ref_property a))

let upload_refs_related_attr (a : attr) : bool =
  a = "block/refs" || upload_refs_semantic_attr a

let upload_refs_owner_uuids (db : db) (tx_data : Wire.t list) : string list =
  let temp_id_uuid = tx_temp_id_uuid tx_data in
  List.filter_map
    (fun item ->
       match tx_item_attr item with
       | Wire.Keyword a | Wire.String a when upload_refs_related_attr a ->
           tx_item_entity_block_uuid ~temp_id_uuid db item
       | _ -> None)
    tx_data
  |> List.sort_uniq String.compare

let upload_lookup_uuid_ref (uuid : string) : Wire.t =
  Wire.Array
    [ Wire.keyword "block/uuid"
    ; Wire.Uuid (Datascript.Util.uuid_canonicalize uuid) ]

let upload_owner_has_unresolved_large_title (db : db) (owner : entity) : bool =
  match
    Db_sync_checksum.first_datom_v db owner.id
      Sync_large_title.large_title_object_attr
  with
  | Some obj when Sync_large_title.large_title_object_value obj ->
      Sync_large_title.has_title_placeholder db owner.id
  | _ -> false

let upload_entity_ref_wire (db : db) (eid : int) : Wire.t option =
  match entity_block_uuid db eid with
  | Some uuid -> Some (upload_lookup_uuid_ref uuid)
  | None -> (
      match Datascript.entity db (Entity_id eid) with
      | Some e -> (
          match Ldb.ident_of e with
          | Some ident -> Some (Wire.keyword ident)
          | None -> None)
      | None -> None)

let upload_message_strip_refs_tx (item : Wire.t) : Wire.t =
  match item with
  | Wire.Array xs | Wire.List xs
    when List.length xs = 5
         && (match xs with
             | op :: _ :: Wire.Keyword "block/refs" :: _ ->
                 op = Wire.keyword "db/add" || op = Wire.keyword "db/retract"
             | _ -> false) -> (
      let stripped = List.filteri (fun i _ -> i < 4) xs in
      match item with
      | Wire.Array _ -> Wire.Array stripped
      | _ -> Wire.List stripped)
  | _ -> item

let sanitize_upload_tx_for_simulation (db : db) (outliner_op : string)
    (tx_data : Wire.t list) : Wire.t list =
  let delete_op = outliner_op = "delete-blocks" || outliner_op = "delete-page" in
  tx_data
  |> List.map upload_message_strip_refs_tx
  |> List.map Ds_wire.value_of_transit
  |> Db_sync_tx_sanitize.sanitize_tx db
       ~drop_missing_retract_ops:(delete_op || outliner_op = "fix")
       ~drop_ops_targeting_retracted_entities:delete_op
       ~retract_touched_descendants:delete_op
  |> List.map Ds_wire.transit_of_value

let apply_upload_tx_for_simulation (conn : conn) (outliner_op : string)
    (tx_data : Wire.t list) : unit =
  match sanitize_upload_tx_for_simulation (Conn.db conn) outliner_op tx_data with
  | [] -> ()
  | tx_data' ->
      (* The sync server never registers the worker's transact pipeline. Run
         with the same tx metadata but without that pipeline: delete expansion
         and validation still see the original outliner op, while block/refs
         remain the synced facts this reconciliation is responsible for. *)
      let saved_pipeline = !(Db_tx.transact_pipeline_fn) in
      let saved_invalid_callback = !(Db_tx.transact_invalid_callback) in
      Db_tx.transact_pipeline_fn := None;
      Db_tx.transact_invalid_callback := None;
      Fun.protect
        (fun () ->
           let tx_meta =
             if outliner_op = "" then [ "op", Keyword "apply-client-tx" ]
             else
               [ "op", Keyword "apply-client-tx"
               ; "outliner-op", Keyword outliner_op ]
           in
           let tx_meta =
             if outliner_op = "db-migrate" then
               ("db-migrate?", Bool true)
               :: ("skip-validate-db?", Bool true)
               :: tx_meta
             else tx_meta
           in
           ignore (Db_transact.transact conn tx_data' tx_meta))
        ~finally:(fun () ->
           Db_tx.transact_pipeline_fn := saved_pipeline;
           Db_tx.transact_invalid_callback := saved_invalid_callback)

let with_upload_scratch_conn (db : db) (f : conn -> 'a) : 'a =
  let conn = conn_from_db { db with storage_ref = None } in
  match f conn with
  | result ->
      Db_tx.release_flags conn;
      result
  | exception exn ->
      Db_tx.release_flags conn;
      raise exn

let upload_refs_reconcile_failure : (string * string * string) option ref =
  ref None

let upload_refs_wait_large_title : (string * string) option ref = ref None

let upload_entry_tx_id (entry : Wire.t) : string =
  match Wire.get "tx-id" entry with
  | Some (Wire.String s) -> s
  | _ -> ""

let reconcile_block_refs_error (entry : Wire.t) (stage : string) (exn : exn)
    : unit =
  let tx_id = upload_entry_tx_id entry in
  let error = Printexc.to_string exn in
  if Option.is_none !upload_refs_reconcile_failure then
    upload_refs_reconcile_failure := Some (tx_id, stage, error);
  Worker_log.error "db-sync/reconcile-block-refs-failed"
    [ "tx-id", tx_id; "stage", stage; "error", error ]

type upload_refs_reconcile_result =
  | Upload_refs_reconciled of Wire.t * db
  | Upload_refs_wait_large_title of string * string
  | Upload_refs_reconcile_failed

let reconcile_upload_entry_block_refs (pre_db : db) (entry : Wire.t)
    : upload_refs_reconcile_result =
  let tx_data =
    Option.value (Wire.get "tx-data" entry) ~default:(Wire.Array [])
    |> tx_items_of
  in
  if tx_data = [] then Upload_refs_reconciled (entry, pre_db)
  else
    let outliner_op =
      match Wire.get "outliner-op" entry with
      | Some (Wire.Keyword s | Wire.String s) -> s
      | _ -> ""
    in
    let preview_post_db =
      try
        Some
          (with_upload_scratch_conn pre_db (fun preview ->
               apply_upload_tx_for_simulation preview outliner_op tx_data;
               Conn.db preview))
      with exn ->
        reconcile_block_refs_error entry "preview" exn;
        None
    in
    match preview_post_db with
    | None -> Upload_refs_reconcile_failed
    | Some post_db -> (
        try
          let owner_uuids = upload_refs_owner_uuids pre_db tx_data in
          let owner_entity uuid =
            Datascript.entity post_db
              (Lookup_ref
                 ("block/uuid", Uuid (Datascript.Util.uuid_canonicalize uuid)))
          in
          (* An offloaded title is not empty while its object is still
             downloading. Refs cannot be rebuilt faithfully until the local
             confirmed conn has been rehydrated, so keep this entry pending
             rather than uploading either a fabricated correction or a stale
             raw refs retraction. *)
          let waiting_owner =
            List.find_map
              (fun uuid ->
                 match owner_entity uuid with
                 | Some owner when upload_owner_has_unresolved_large_title post_db owner ->
                     Some uuid
                 | _ -> None)
              owner_uuids
          in
          match waiting_owner with
          | Some owner_uuid ->
              Upload_refs_wait_large_title (upload_entry_tx_id entry, owner_uuid)
          | None ->
            let corrections =
              List.concat_map
                (fun uuid ->
                   match owner_entity uuid with
                   | None -> []
                   | Some owner ->
                       let expected =
                         Outliner_pipeline.db_rebuild_block_refs post_db owner ()
                         |> List.sort_uniq compare
                       in
                       let actual =
                         Ldb.ref_ents owner "block/refs"
                         |> List.map (fun (r : entity) -> r.id)
                         |> List.sort_uniq compare
                       in
                       (* Corrections are appended after the original entries,
                          so lookup refs resolve even when their owner or target
                          is created earlier in the same logical transaction.
                          Unlike transaction-local tempids they also remain
                          resolvable when the server applies that transaction
                          as multiple chunks. *)
                       let owner_ref = upload_lookup_uuid_ref uuid in
                       let correction added eid =
                         match upload_entity_ref_wire post_db eid with
                         | None -> None
                         | Some value ->
                             Some
                               (Wire.Array
                                  [ Wire.keyword
                                      (if added then "db/add" else "db/retract")
                                  ; owner_ref
                                  ; Wire.keyword "block/refs"
                                  ; value ])
                       in
                       let expected_ids =
                         List.fold_left
                           (fun ids id -> Db_reference.IdSet.add id ids)
                           Db_reference.IdSet.empty expected
                       in
                       let actual_ids =
                         List.fold_left
                           (fun ids id -> Db_reference.IdSet.add id ids)
                           Db_reference.IdSet.empty actual
                       in
                       List.filter_map (correction false)
                         (Db_reference.IdSet.elements
                            (Db_reference.IdSet.diff actual_ids expected_ids))
                       @ List.filter_map (correction true)
                           (Db_reference.IdSet.elements
                              (Db_reference.IdSet.diff expected_ids actual_ids)))
                owner_uuids
            in
            if corrections = [] then Upload_refs_reconciled (entry, post_db)
            else begin
              let tx_data' = tx_data @ corrections in
              let final_db =
                with_upload_scratch_conn pre_db (fun final_conn ->
                    apply_upload_tx_for_simulation final_conn outliner_op tx_data';
                    Conn.db final_conn)
              in
              let entry' =
                Wire.Map
                  (List.map
                     (fun (k, v) ->
                        if k = Wire.keyword "tx-data" then (k, Wire.Array tx_data')
                        else (k, v))
                     (Wire.as_map entry))
              in
              Upload_refs_reconciled (entry', final_db)
            end
        with exn ->
          reconcile_block_refs_error entry "correction" exn;
          Upload_refs_reconcile_failed)

let upload_entry_needs_refs_reconcile (entry : Wire.t) : bool =
  let tx_data =
    Option.value (Wire.get "tx-data" entry) ~default:(Wire.Array [])
    |> tx_items_of
  in
  List.exists
    (fun item ->
       match tx_item_attr item with
       | Wire.Keyword a | Wire.String a -> upload_refs_related_attr a
       | _ -> false)
    tx_data

type upload_entry_within_budget =
  | Upload_entry_prepared of Wire.t * db * int * bool
  | Upload_entry_wait_large_title of string * string
  | Upload_entry_reconcile_failed

(* A large logical transaction is committed by the server as independent
   fragments. Reconcile the exact source prefix that this request can commit,
   never the unsent remainder; corrections are derivable again on the next
   fragment, but a committed prefix cannot be corrected retroactively. *)
let prepare_upload_entry_within_budget ~(group_db : db) ~(server_db : db)
    ~(budget : int) (entry : Wire.t) : upload_entry_within_budget =
  let tx_data =
    Option.value (Wire.get "tx-data" entry) ~default:(Wire.Array [])
    |> tx_items_of
  in
  let groups = upload_tx_groups group_db tx_data in
  let total_groups = List.length groups in
  let initial_groups =
    let rec loop used count = function
      | [] -> count
      | group :: rest ->
          let next = used + List.length group in
          if count > 0 && next > budget then count
          else loop next (count + 1) rest
    in
    max 1 (loop 0 0 groups)
  in
  let source_prefix n =
    groups
    |> List.filteri (fun i _ -> i < n)
    |> List.concat
  in
  let rec attempt allow_wait_fragment group_count =
    let source = source_prefix group_count in
    let source_entry = upload_entry_with_tx_data entry source in
    match reconcile_upload_entry_block_refs server_db source_entry with
    | Upload_refs_reconcile_failed -> Upload_entry_reconcile_failed
    | Upload_refs_wait_large_title (tx_id, owner_uuid) ->
        if group_count = 1 || not allow_wait_fragment then
          Upload_entry_wait_large_title (tx_id, owner_uuid)
        else attempt allow_wait_fragment (max 1 (group_count / 2))
    | Upload_refs_reconciled (entry', post_db) ->
      let final_tx_data =
        Option.value (Wire.get "tx-data" entry') ~default:(Wire.Array [])
        |> tx_items_of
      in
      let count = List.length final_tx_data in
      let complete_source = group_count = total_groups in
      if count <= budget || group_count = 1 then
        let fragment = not complete_source in
        let entry' =
          if fragment then mark_large_upload_fragment entry' else entry'
        in
        Upload_entry_prepared (entry', post_db, count, fragment)
      else attempt true (max 1 (group_count / 2))
  in
  attempt (initial_groups < total_groups) initial_groups

let cap_reconciled_upload_entries ~(group_db : db) ~(server_db : db)
    (tx_entries : Wire.t list) : Wire.t list =
  let rec loop remaining used db entries_rev =
    match remaining with
    | [] -> List.rev entries_rev
    | entry :: rest ->
        let budget = !max_upload_request_datoms - used in
        if budget <= 0 then List.rev entries_rev
        else
          (match
             prepare_upload_entry_within_budget ~group_db ~server_db:db
               ~budget entry
           with
           | Upload_entry_reconcile_failed -> List.rev entries_rev
           | Upload_entry_wait_large_title (tx_id, owner_uuid) ->
               upload_refs_wait_large_title := Some (tx_id, owner_uuid);
               List.rev entries_rev
           | Upload_entry_prepared (entry', db', count, fragment) ->
               if fragment && entries_rev <> [] then List.rev entries_rev
               else if count <= budget then begin
                 let entries_rev = entry' :: entries_rev in
                 if fragment then List.rev entries_rev
                 else loop rest (used + count) db' entries_rev
               end
               else if entries_rev = [] then [ entry' ]
               else List.rev entries_rev)
  in
  loop tx_entries 0 server_db []

(* tx-entry wire maps: {tx-id tx-data outliner-op large-upload-original-tx-id} *)
let cap_upload_request_tx_entries repo ?server_db (db : db)
    (tx_entries : Wire.t list) : Wire.t list =
  let needs_refs_reconcile =
    match server_db with
    | Some _ ->
        List.exists upload_entry_needs_refs_reconcile tx_entries
    | None -> false
  in
  if needs_refs_reconcile then
    cap_reconciled_upload_entries ~group_db:db
      ~server_db:(Option.get server_db) tx_entries
  else
  let rec loop remaining result datom_count =
    match remaining with
    | entry :: rest -> (
        let tx_data =
          Option.value (Wire.get "tx-data" entry) ~default:(Wire.Array [])
          |> tx_items_of
        in
        let entry_count = List.length tx_data in
        let next_count = datom_count + entry_count in
        if result = [] && entry_count > !max_upload_request_datoms then
          [ large_upload_request_entry repo db entry ]
        else if next_count > !max_upload_request_datoms then List.rev result
        else loop rest (entry :: result) next_count)
    | [] -> List.rev result
  and large_upload_request_entry repo (db : db) (entry : Wire.t)
      : Wire.t =
    let tx_data =
      Option.value (Wire.get "tx-data" entry) ~default:(Wire.Array [])
      |> tx_items_of
    in
    let chunk, count = next_large_upload_request_chunk db tx_data in
    let tx_id = Wire.get "tx-id" entry in
    Worker_log.info "db-sync/large-upload-request-chunk"
      [ "repo", repo
      ; "tx-id", (match tx_id with Some (Wire.String s) -> s | _ -> "")
      ; "items", string_of_int count
      ; "remaining", string_of_int (List.length tx_data - count) ];
    if count = List.length tx_data then entry
    else
      mark_large_upload_fragment (upload_entry_with_tx_data entry chunk)
  in
  loop tx_entries [] 0

(* Pending replay on a server base where the remote side may have deleted
   entities a queued tx references. Entity-position refs that are gone mean
   the op's target is gone — the tx fails and is marked failed (server
   wins on the entity). A missing ref in *value* position drops just that
   datom: the ref is meaningless once its target is deleted, but the rest
   of the tx still applies. *)
let pending_tx_created_uuids (items : Wire.t list) : SSet.t =
  List.fold_left
    (fun created item ->
       match item with
       | Wire.Array (op :: _ :: attr :: Wire.Uuid uuid :: _)
       | Wire.List (op :: _ :: attr :: Wire.Uuid uuid :: _)
         when op = Wire.keyword "db/add" && attr = Wire.keyword "block/uuid" ->
           SSet.add uuid created
       | _ -> created)
    SSet.empty items

let retracts_block_identity = function
  | Wire.Array [ op; _ ] | Wire.List [ op; _ ] ->
      op = Wire.keyword "db/retractEntity" || op = Wire.keyword "db.fn/retractEntity"
  | Wire.Array (op :: _ :: attr :: _) | Wire.List (op :: _ :: attr :: _) ->
      op = Wire.keyword "db/retract" && attr = Wire.keyword "block/uuid"
  | _ -> false

(* an attr ident is "live" on a db when it resolves to an entity — an
   attr deleted on the new server base resolves nowhere. *)
let attr_resolves (d : db) (a : Wire.t) : bool =
  match a with
  | Wire.Keyword s | Wire.String s ->
      Datascript.entity d (Ident s) <> None
  | Wire.Int id -> Datascript.entity d (Entity_id id) <> None
  | _ -> true

let sanitize_pending_tx_refs ?uuid_exists ?(attr_live = fun _ -> true)
    ?(ref_live = fun _ -> true) ?(strict_refs = false)
    ?(drop_e_lookup = true) (db : db) (tx_data : Wire.t list)
    : Wire.t list =
  let entity_exists =
    match uuid_exists with
    | Some f -> f
    | None -> (fun uuid_str -> Outliner_op.entity_of_uuid db uuid_str <> None)
  in
  (* when a parent add is dropped (missing target, no fallback) its
     paired `db/retract e "block/parent"` must go too — otherwise the
     entity loses its pre-tx parent and validate-tx-report rejects the
     parentless block, failing the whole entry *)
  let parent_edge_dropped : (string, unit) Hashtbl.t = Hashtbl.create 4 in
  (* block/page is required too: when a replacement page ref is dropped as
     unresolvable, the paired old-page retraction must not survive either. *)
  let page_edge_dropped : (string, unit) Hashtbl.t = Hashtbl.create 4 in
  (* the pass reruns to a fixpoint: created-uuids count only what the
     surviving items create, so a ref kept by a creator that a later
     filter drops turns missing on the next pass. Drops are monotonic
     (items never re-enter), so the set always converges *)
  let rec pass (items : Wire.t list) : Wire.t list =
  let created = pending_tx_created_uuids items in
  let missing uuid_str =
    (not (SSet.mem uuid_str created)) && not (entity_exists uuid_str)
  in
  let missing_uuid_of w =
    match w with
    | Wire.String s when Sync_state.uuid_string s -> (
        let u = Datascript.Util.uuid_canonicalize s in
        if missing u then Some u else None)
    | Wire.Uuid u -> if missing u then Some u else None
    | Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid u ]
    | Wire.List [ Wire.Keyword "block/uuid"; Wire.Uuid u ] ->
        if missing u then Some u else None
    | _ -> None
  in
  let is_missing_ref w = missing_uuid_of w <> None in
  (* deep counterpart of is_missing_ref: a [:block/uuid u] nested inside a
     coll value (cardinality-many ref attrs carry colls of lookup-refs),
     a cas/fn slot past position 3, or a map-form value escapes the flat
     pos-3 inspection and would crash the server-side transact *)
  let rec missing_refs_deep (w : Wire.t) : string list =
    match missing_uuid_of w with
    | Some u -> [ u ]
    | None -> (
        match w with
        | Wire.Array xs | Wire.List xs | Wire.Set xs ->
            List.fold_left
              (fun acc x -> List.rev_append (missing_refs_deep x) acc)
              [] xs
        | Wire.Map kvs ->
            List.fold_left
              (fun acc (k, v) ->
                List.rev_append (missing_refs_deep v)
                  (List.rev_append (missing_refs_deep k) acc))
              [] kvs
        | Wire.Tagged (_, v) -> missing_refs_deep v
        | _ -> [])
  in
  (* the wire decodes any [keyword v] 2-vector as a lookup-ref
     (Ds_wire.value_of_transit is schema-agnostic) — a [:block/uuid u]
     in a value position resolves strictly during transact and raises
     Unresolved_lookup_ref when absent, under ref and non-ref attrs alike *)
  let rec missing_lookup_refs (w : Wire.t) : string list =
    match w with
    | Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid u ]
    | Wire.List [ Wire.Keyword "block/uuid"; Wire.Uuid u ] ->
        if missing u then [ u ] else []
    | Wire.Array xs | Wire.List xs | Wire.Set xs ->
        List.fold_left
          (fun acc x -> List.rev_append (missing_lookup_refs x) acc)
          [] xs
    | Wire.Map kvs ->
        List.fold_left
          (fun acc (k, v) ->
            List.rev_append (missing_lookup_refs v)
              (List.rev_append (missing_lookup_refs k) acc))
          [] kvs
    | Wire.Tagged (_, v) -> missing_lookup_refs v
    | _ -> []
  in
  (* drop only the missing elements of a coll value rather than the whole
     item — a cardinality-many ref attr keeps its resolvable refs. None =
     the value itself (or what is left of it) is unresolvable *)
  let rec filter_missing_deep (w : Wire.t) : Wire.t option =
    match missing_uuid_of w with
    | Some _ -> None
    | None -> (
        match w with
        | Wire.Array xs -> (
            match List.filter_map filter_missing_deep xs with
            | [] -> None
            | ys -> Some (Wire.Array ys))
        | Wire.List xs -> (
            match List.filter_map filter_missing_deep xs with
            | [] -> None
            | ys -> Some (Wire.List ys))
        | Wire.Set xs -> (
            match List.filter_map filter_missing_deep xs with
            | [] -> None
            | ys -> Some (Wire.Set ys))
        | Wire.Map _ | Wire.Tagged _ ->
            if missing_refs_deep w = [] then Some w else None
        | _ -> Some w)
  in
  (* e-position key -> page ref: a block/parent ref whose target was
     remotely deleted falls back to the page root — the same endpoint
     the semantic replay's ancestor fallback converges on. The page ref
     is taken from a sibling block/page add in this very tx so the
     entity key form (tempid string vs lookup-ref) always matches. *)
  let page_ref_of : (string, Wire.t) Hashtbl.t = Hashtbl.create 8 in
  List.iter
    (fun item ->
       match item with
       | Wire.Array (op :: e :: a :: v :: _)
       | Wire.List (op :: e :: a :: v :: _)
         when op = Wire.keyword "db/add" && a = Wire.keyword "block/page"
              && not (is_missing_ref v) ->
           let k = Transit_codec.to_string e in
           if not (Hashtbl.mem page_ref_of k) then
             Hashtbl.replace page_ref_of k v
       | _ -> ())
    items;
  let rewrite_v_at3 (item : Wire.t) (pv : Wire.t) : Wire.t option =
    match item with
    | Wire.Array l ->
        Some (Wire.Array (List.mapi (fun i x -> if i = 3 then pv else x) l))
    | Wire.List l ->
        Some (Wire.List (List.mapi (fun i x -> if i = 3 then pv else x) l))
    | _ -> Some item
  in
  (* ancestor fallback continued: no in-tx `block/page` add — converge to
     the entity's live page on db so the moved block lands at page root
     rather than going orphan *)
  let db_page_ref (e : Wire.t) : Wire.t option =
    try
      match Datascript.entity db (Ds_wire.entity_ref_of_transit e) with
      | Some ent -> (
          match Ldb.ref_ent ent "block/page" with
          | Some page -> (
              (* a bare local eid on the wire resolves against the wrong
                 db — send the uuid lookup-ref (or ident) instead *)
              match Db_normalize.entity_block_uuid page with
              | Some u ->
                  Some (Wire.Array [ Wire.keyword "block/uuid"; u ])
              | None -> Db_normalize.entity_ident page)
          | None -> None)
      | None -> None
    with _ -> None
  in
  (* Index entities this entry creates so a dropped dependency cannot
     leave the server with a partially initialized block. *)
  let created_e_keys : (string, string) Hashtbl.t = Hashtbl.create 8 in
  List.iter
    (fun item ->
       match item with
       | Wire.Array l | Wire.List l
         when List.length l >= 4
              && List.nth l 0 = Wire.keyword "db/add"
              && List.nth l 2 = Wire.keyword "block/uuid" ->
           Hashtbl.replace created_e_keys
             (Transit_codec.to_string (List.nth l 1))
             (Transit_codec.to_string (List.nth l 3))
       | _ -> ())
    items;
  let keep_item (item : Wire.t) : Wire.t option =
    match item with
         | Wire.Array l | Wire.List l when List.length l >= 2 -> (
             (* e-position inspection must cover short ops too —
                [:db/retractEntity [:block/uuid u]] is a no-op on the
                server when u is absent (retract resolution is
                non-strict), but a tempid or bare-uuid e cannot resolve
                there at all and would crash the transact *)
             let op = List.nth l 0 and e = List.nth l 1 in
             let is_retract_op =
               match op with
               | Wire.Keyword "db/retract" | Wire.Keyword "db/retractEntity"
               | Wire.Keyword "db.fn/retractEntity"
               | Wire.String "db/retract" | Wire.String "db/retractEntity"
               | Wire.String "db.fn/retractEntity" -> true
               | _ -> false
             in
             if is_retract_op then
               (match e with
                | Wire.String _ | Wire.Uuid _ -> None
                | _ ->
                    if
                      drop_e_lookup
                      && List.length l >= 4
                      && missing_lookup_refs (List.nth l 3) <> []
                    then None
                    else Some item)
             else
               let e_lookup_missing =
                 match e with
                 | Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid _ ]
                 | Wire.List [ Wire.Keyword "block/uuid"; Wire.Uuid _ ] ->
                     missing_uuid_of e <> None
                 | _ -> false
               in
               (* without a server-backed existence oracle the local view
                  cannot tell "deleted locally, still on the server" from
                  "deleted on the server" — keep an e-position lookup-ref
                  and let the server resolve it (drop_e_lookup=false);
                  a bare uuid String/Uuid e-position still fails below *)
               if e_lookup_missing && not drop_e_lookup then Some item
               else
                 match missing_uuid_of e with
                 | Some u ->
                     raise_missing_pending_refs ~kind:"block" [ u ]
                 | None ->
                     if List.length l < 4 then Some item
                     else
                   let op = List.nth l 0 and a = List.nth l 2
                   and v = List.nth l 3 in
                   (* property-pair drop: a user/logseq property attr that
                      resolves nowhere on the new base was remotely deleted —
                      keep everything else (schema attrs like block/name have
                      no ident entity to resolve against). *)
                   let dead_property_attr =
                     match a with
                     | Wire.Keyword a' | Wire.String a' ->
                         Db_property.property a' && not (attr_live a)
                     | _ -> false
                   in
                   (* attr position itself can carry a lookup-ref
                      ([:db/add e [:block/uuid u] v]) — transact resolves
                      it strictly, so a ref to a remotely deleted entity
                      must not reach it *)
                   let missing_attr_ref =
                     match a with
                     | Wire.Uuid u -> missing u
                     | Wire.Array _ | Wire.List _ | Wire.Set _
                     | Wire.Map _ | Wire.Tagged _ ->
                         missing_refs_deep a <> []
                     | _ -> false
                   in
                   if dead_property_attr || missing_attr_ref then None
                   else
                     (* Scalar UUID text is not a reference. Lookup refs
                        still resolve strictly under every attribute. *)
                     let value_ref_missing value =
                       missing_lookup_refs value <> []
                       || (match a with
                           | Wire.Keyword attr | Wire.String attr
                             when ref_live attr ->
                               missing_refs_deep value <> []
                           | _ -> false)
                     in
                     (* cas/fn slots past position 3 escape pos-3-only
                        inspection the same way nested value refs do *)
                     let extras_missing =
                       List.length l > 4
                       && List.exists
                            value_ref_missing
                            (List.filteri (fun i _ -> i >= 4) l)
                     in
                     if extras_missing then
                       if strict_refs then
                         let refs =
                           List.concat_map missing_lookup_refs
                             (List.filteri (fun i _ -> i >= 4) l)
                         in
                         raise_missing_pending_refs refs
                       else None
                     else if
                       strict_refs && value_ref_missing v
                     then
                       let refs =
                         missing_lookup_refs v @ missing_refs_deep v
                       in
                       raise_missing_pending_refs refs
                     else (
                       match a with
                       | Wire.Keyword "block/parent"
                         when missing_refs_deep v <> [] ->
                           if strict_refs then
                             let refs = missing_refs_deep v in
                             raise_missing_pending_refs refs
                           else (
                           match op with
                           | Wire.Keyword "db/retract" ->
                               (* retracting an unresolvable parent value
                                  is a no-op — drop it *)
                               None
                           | _ -> (
                               match
                                 Hashtbl.find_opt page_ref_of
                                   (Transit_codec.to_string e)
                               with
                               | Some pv -> rewrite_v_at3 item pv
                               | None -> (
                                   match db_page_ref e with
                                   | Some pv -> rewrite_v_at3 item pv
                                   | None ->
                                       Hashtbl.replace parent_edge_dropped
                                         (Transit_codec.to_string e) ();
                                       None)))
                       | Wire.Keyword a' when ref_live a' -> (
                           if missing_refs_deep v = [] then Some item
                           else if strict_refs then
                             let refs = missing_refs_deep v in
                             raise_missing_pending_refs refs
                           else
                             match filter_missing_deep v with
                             | Some v' -> rewrite_v_at3 item v'
                             | None ->
                                 if a' = "block/page" && op = Wire.keyword "db/add" then
                                   Hashtbl.replace page_edge_dropped
                                     (Transit_codec.to_string e) ();
                                 None)
                       | _ ->
                           if drop_e_lookup && missing_lookup_refs v <> []
                           then None
                           else Some item))
         | Wire.Map kvs ->
             (* map-form entries: a db/id lookup-ref the server cannot
                resolve is the e-position of the entry — drop it whole *)
             let id_missing =
               List.exists
                 (fun (k, v) ->
                    match k with
                    | Wire.Keyword "db/id" | Wire.String "db/id" ->
                        missing_uuid_of v <> None
                    | _ -> false)
                 kvs
             in
             (* drop only the ref-attr pairs whose value resolves nowhere —
                the entity's own block/uuid pair is not a ref attr and
                survives *)
             let kept =
               List.filter
                 (fun (k, v) ->
                    match k with
                    | Wire.Keyword a' | Wire.String a' ->
                        (not (ref_live a')) || missing_refs_deep v = []
                    | _ -> true)
                 kvs
             in
             if strict_refs
                && (id_missing
                    || List.exists
                         (fun (k, v) ->
                            match k with
                            | Wire.Keyword a' | Wire.String a' ->
                                ref_live a' && missing_refs_deep v <> []
                            | _ -> false)
                         kvs)
             then
               let refs =
                 List.concat_map
                   (fun (k, v) ->
                      match k with
                      | Wire.Keyword "db/id" | Wire.String "db/id" -> (
                          match missing_uuid_of v with
                          | Some u -> [ u ]
                          | None -> [])
                      | Wire.Keyword a' | Wire.String a'
                        when ref_live a' ->
                          missing_refs_deep v
                      | _ -> [])
                   kvs
               in
               raise_missing_pending_refs refs
             else if id_missing then None
             else if kept = kvs then Some item
             else if kept = [] then None
             else Some (Wire.Map kept)
         | _ -> Some item
  in
  let dropped = ref [] in
  let rewritten =
    List.filter_map
      (fun item ->
         match keep_item item with
         | Some _ as r -> r
         | None -> dropped := item :: !dropped; None)
      items
  in
  let rewritten =
    if Hashtbl.length parent_edge_dropped = 0
       && Hashtbl.length page_edge_dropped = 0
    then rewritten
    else
      List.filter_map
        (fun item ->
           match item with
           | Wire.Array (op :: e :: a :: _) | Wire.List (op :: e :: a :: _)
             when op = Wire.keyword "db/retract"
                  && ((a = Wire.keyword "block/parent"
                       && Hashtbl.mem parent_edge_dropped (Transit_codec.to_string e))
                      || (a = Wire.keyword "block/page"
                          && Hashtbl.mem page_edge_dropped (Transit_codec.to_string e))) ->
               dropped := item :: !dropped;
               None
           | _ -> Some item)
        rewritten
  in
  (* block/refs is an index of references in the title. A deleted
     target removes the index entry while the title and block survive.
     Keep the existing guard for other unresolved parts of a create. *)
  List.iter
    (fun item ->
       match item with
       | Wire.Array (_ :: e :: _) | Wire.List (_ :: e :: _)
         when tx_item_attr item <> Wire.keyword "block/refs" -> (
           match
             Hashtbl.find_opt created_e_keys (Transit_codec.to_string e)
           with
           | Some u ->
               failwith
                 ("pending tx creates block " ^ u
                 ^ " with unresolvable refs")
           | None -> ())
       | _ -> ())
    !dropped;
  if List.length rewritten = List.length items then rewritten
  else pass rewritten
  in
  pass tx_data

let entity_of_wire_ref (db : db) (v : Wire.t) : entity option =
  match v with
  | Wire.Int n -> Datascript.entity db (Entity_id n)
  | Wire.Uuid s -> Datascript.entity db (Lookup_ref ("block/uuid", Uuid s))
  | _ -> (
      try Datascript.entity db (Ds_wire.entity_ref_of_transit v)
      with _ -> None)

(* Drop `[:db/add e "block/parent" p]` items whose edge would close a
   parent cycle on the post-tx image. Each queued move was legal when
   issued, but against a newer base (the other half of a mutual move
   already landed remotely) the pair forms a loop — verbatim replay and
   confirm have no op-time move_parents_to_child guard, so the cycle
   would land on the projection/server conn unchecked (the server
   accepts the verbatim upload as-is, same hole cljs has). Dropping the
   closing edge keeps the local image acyclic; the checksum reconcile
   surfaces the remaining drift instead of a corrupt tree. Edges are
   checked in tx order: earlier assignments win, the later edge that
   would walk back into its own subtree is dropped. *)
let drop_cycle_parent_edges
    ?(kept : (entity_id, entity_id option) Hashtbl.t option) (db : db)
    (tx_data : Wire.t list) : Wire.t list =
  let eid_of (w : Wire.t) : entity_id option =
    match entity_of_wire_ref db w with
    | Some e -> Some e.id
    | None -> None
  in
  let db_parent (e : entity_id) : entity_id option =
    match Datascript.entity db (Entity_id e) with
    | Some en -> (
        match Ldb.ref_ent en "block/parent" with
        | Some p -> Some p.id
        | None -> None)
    | None -> None
  in
  (* kept overrides: eid -> parent eid option (None = parent cleared).
     Upload passes one shared map across the batch so a later entry sees
     the parent edges an earlier surviving entry will land; replay and
     confirm use a fresh one. *)
  let kept =
    match kept with
    | Some k -> k
    | None -> Hashtbl.create 8
  in
  (* first-seen `kept` value per entity this tx mutates — restoring it on
     a dropped add undoes the tx's own retracts without clobbering what
     an earlier batch entry assigned *)
  let orig : (entity_id, entity_id option option) Hashtbl.t =
    Hashtbl.create 8
  in
  let set_kept (e : entity_id) (v : entity_id option) : unit =
    if not (Hashtbl.mem orig e) then
      Hashtbl.replace orig e (Hashtbl.find_opt kept e);
    Hashtbl.replace kept e v
  in
  let parent_of (e : entity_id) : entity_id option =
    match Hashtbl.find_opt kept e with
    | Some p -> p
    | None -> db_parent e
  in
  (* walking src's parent chain reaches dst? *)
  let reaches (src : entity_id) (dst : entity_id) : bool =
    let seen = Hashtbl.create 8 in
    let rec loop cur =
      if cur = dst then true
      else if Hashtbl.mem seen cur then false
      else begin
        Hashtbl.add seen cur ();
        match parent_of cur with
        | Some p -> loop p
        | None -> false
      end
    in
    loop src
  in
  (* first pass: decide which adds close a cycle. Earlier assignments
     win; a dropped add also takes its paired `db/retract e
     "block/parent"` with it so the block keeps its previous parent
     instead of going orphan *)
  let dropped_idx : (int, unit) Hashtbl.t = Hashtbl.create 4 in
  let dropped_es : (entity_id, unit) Hashtbl.t = Hashtbl.create 4 in
  List.iteri
    (fun i item ->
       match item with
       | Wire.Array (op :: e :: a :: v :: _)
       | Wire.List (op :: e :: a :: v :: _)
         when op = Wire.keyword "db/add" && a = Wire.keyword "block/parent" -> (
           match eid_of e, eid_of v with
           | Some eid, Some pid ->
               if reaches pid eid then begin
                 Hashtbl.replace dropped_idx i ();
                 Hashtbl.replace dropped_es eid ();
                 (* a paired retract may already have cleared e — restore
                    the pre-tx override so later checks see the edge that
                    survives the drop *)
                 (match Hashtbl.find_opt orig eid with
                  | Some (Some v) -> Hashtbl.replace kept eid v
                  | Some None | None -> Hashtbl.remove kept eid)
               end
               else set_kept eid (Some pid)
           | _ -> ())
       | Wire.Array (op :: e :: a :: _)
       | Wire.List (op :: e :: a :: _)
         when (op = Wire.keyword "db/retract" || op = Wire.keyword "db/retractEntity")
              && a = Wire.keyword "block/parent" -> (
           match eid_of e with
           | Some eid -> set_kept eid None
           | None -> ())
       | Wire.Array (op :: e :: _)
       | Wire.List (op :: e :: _)
         when op = Wire.keyword "db/retractEntity" -> (
           match eid_of e with
           | Some eid -> set_kept eid None
           | None -> ())
       | _ -> ())
    tx_data;
  if Hashtbl.length dropped_idx = 0 then tx_data
  else
    tx_data
    |> List.mapi
         (fun i item ->
            if Hashtbl.mem dropped_idx i then begin
              Worker_log.warn "db-sync/dropped-cycle-parent-edge"
                [ "tx-item", Ds_wire.edn_of_transit item ];
              None
            end
            else
              match item with
              | Wire.Array (op :: e :: a :: _)
              | Wire.List (op :: e :: a :: _)
                when op = Wire.keyword "db/retract" && a = Wire.keyword "block/parent" -> (
                  match eid_of e with
                  | Some eid when Hashtbl.mem dropped_es eid -> None
                  | _ -> Some item)
              | _ -> Some item)
    |> List.filter_map Fun.id

let rebase_pending_entry_fn
    : (Sync_client_op.upload_receipts Lazy.t -> string -> conn -> Sync_client_op.pending_tx_row -> bool) ref =
  ref (fun _ _ _ _ -> false)

(* server-managed entities: the display db can hold entities — the login
   user's entity behind created-by-ref/deleted-by-ref — that were
   written by non-queued local writes, so the pending queue carries a
   bare [:block/uuid u] ref with no matching creation item and the
   server rejects entity-id/missing. Materialize the entity as `db/add`
   items for the head of the tx so the ref resolves in-tx. Scalar values
   upload verbatim; entity values (block/tags → the Page class) upload
   as [:block/uuid _] lookup refs — builtins the server has *)
let server_managed_entity_items (db : db)
    (uuid_available : string -> bool) (items : Wire.t list) : Wire.t list =
  let uuid_of_managed_ref (item : Wire.t) : string option =
    match item with
    | Wire.Array l | Wire.List l
      when List.length l >= 4
           && List.nth l 0 = Wire.keyword "db/add" -> (
        (match List.nth l 2 with
         | Wire.Keyword a | Wire.String a ->
             a = "logseq.property/created-by-ref"
             || a = "logseq.property/deleted-by-ref"
         | _ -> false)
        |> fun managed ->
        if not managed then None
        else
          match List.nth l 3 with
          | Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid u ]
          | Wire.List [ Wire.Keyword "block/uuid"; Wire.Uuid u ] -> Some u
          | _ -> None)
    | _ -> None
  in
  let in_tx_created = pending_tx_created_uuids items in
  let wanted =
    List.fold_left
      (fun s u ->
         if SSet.mem u s || SSet.mem u in_tx_created || uuid_available u
         then s
         else SSet.add u s)
      SSet.empty
      (List.filter_map uuid_of_managed_ref items)
  in
  if SSet.is_empty wanted then []
  else
    let tx_el =
      match items with
      | Wire.Array l :: _ when List.length l >= 5 -> List.nth l 4
      | Wire.List l :: _ when List.length l >= 5 -> List.nth l 4
      | _ -> Wire.Int64 0L
    in
    (* same shape as worker_pipeline's gen_created_by_block — a
       Page-tagged user entity; block/tags hardcodes the builtin Page
       class uuid because the display entity's own tag set may point at
       entities the server validates differently *)
    let user_entity_attrs =
      [ "block/uuid"; "block/name"; "block/title"; "block/tags"
      ; "block/created-at"; "block/updated-at"
      ; "logseq.property.user/name"; "logseq.property.user/email" ]
    in
    SSet.fold
      (fun u acc ->
         match Outliner_op.entity_of_uuid db u with
         | None -> acc
         | Some ent ->
             let tempid = Wire.String ("created-by-" ^ u) in
             let add_item a v =
               Wire.Array
                 [ Wire.keyword "db/add"; tempid; Wire.keyword a; v
                 ; tx_el ]
             in
             let ent_attrs = Datascript.entity_attrs ent in
             let attr_of a =
               match List.assoc_opt a ent_attrs with
               | Some (One_value v) -> Some (Ds_wire.transit_of_value v)
               | _ -> None
             in
             List.fold_left
               (fun acc a ->
                  if a = "block/uuid" then add_item a (Wire.Uuid u) :: acc
                  else if a = "block/tags" then
                    add_item a
                      (Wire.Array
                         [ Wire.keyword "block/uuid"
                         ; Wire.Uuid "00000002-1979-7410-8100-000000000000" ])
                      :: acc
                  else
                    match attr_of a with
                    | Some v -> add_item a v :: acc
                    | None -> acc)
               acc user_entity_attrs
             |> List.rev)
      wanted []

(* Preparation can add author data or rewrite references differently
   after an echo. Count the exact acknowledged items, never positions in
   the latest prepared list. Keep multiplicity for repeated items. *)
let unacknowledged_items receipts tx_id =
  match Hashtbl.find_opt (Lazy.force receipts).Sync_client_op.by_parent tx_id with
  | None -> fun ~required:_ items -> items
  | Some chunks ->
      let counts = Hashtbl.create 64 in
      List.iter
        (List.iter (fun item ->
             let count = Option.value (Hashtbl.find_opt counts item) ~default:0 in
             Hashtbl.replace counts item (count + 1)))
        chunks;
      fun ~required ->
        List.filter (fun item ->
            match Hashtbl.find_opt counts item with
            | None -> true
            | Some _ when List.mem item required -> true
            | Some 1 ->
                Hashtbl.remove counts item;
                false
            | Some count ->
                Hashtbl.replace counts item (count - 1);
                false)

type deferred_uploads =
  { mutable written : SSet.t
  ; mutable batch_count : int }

let deferred_uploads () = { written = SSet.empty; batch_count = 0 }

let prepare_upload_tx_entries ?repo ?server_db ?(deferred = deferred_uploads ())
    (conn : conn option)
    (pending : Sync_client_op.pending_tx_row list) :
    Wire.t list * string list * Wire.t list =
  upload_refs_reconcile_failure := None;
  upload_refs_wait_large_title := None;
  let missing_entity_tx_ids = ref [] in
  let srv_db =
    match server_db with
    | Some d -> Some d
    | None -> (
        match repo with
        | Some r -> (
            match Sync_state.server_conn r with
            | Some c -> Some (Conn.db c)
            | None -> None)
        | None -> None)
  in
  (* Resolve only referenced UUIDs on the confirmed graph or in an
     earlier upload entry. An entry that can delete entities ends the
     batch: the server may also delete descendants absent from its input.
     Its journal echo gives the next batch the actual surviving blocks. *)
  let created_delta = ref SSet.empty in
  let cycle_kept = Hashtbl.create 16 in
  let srv_uuid_memo = Hashtbl.create 64 in
  let uuid_available =
    match srv_db with
    | Some d ->
        fun u ->
          SSet.mem u !created_delta
          ||
          (match Hashtbl.find_opt srv_uuid_memo u with
           | Some exists -> exists
           | None ->
               let exists = Outliner_op.entity_of_uuid d u <> None in
               Hashtbl.replace srv_uuid_memo u exists;
               exists)
    | None -> fun _ -> true
  in
  let attr_live =
    match srv_db, conn with
    | Some srv, Some c ->
        fun a -> attr_resolves srv a || attr_resolves (Conn.db c) a
    | None, Some c -> fun a -> attr_resolves (Conn.db c) a
    | _, None -> fun _ -> true
  in
  let ref_live =
    match srv_db, conn with
    | Some srv, Some c ->
        fun a -> ref_attr srv a || ref_attr (Conn.db c) a
    | None, Some c -> fun a -> ref_attr (Conn.db c) a
    | _, None -> fun _ -> true
  in
  (* Rebase can replace the outbox payload without changing journal
     coverage. Use the same receipt snapshot for both passes. *)
  let receipts = lazy (match repo with
      | None -> Sync_client_op.empty_upload_receipts ()
      | Some repo -> Sync_client_op.acknowledged_upload_fragments repo) in
  (* A rebase can rewrite the pending transactions. Each pass computes
     UUID additions and parent edges from the current payloads. *)
  let previous_deferred = deferred.written in
  let page_stamp db item =
    if item_nth item 2 <> Wire.Keyword "block/updated-at" then None
    else
      Option.bind (tx_item_block_uuid db (item_nth item 1)) (fun uuid ->
          match Outliner_op.entity_of_uuid db uuid with
          | Some page when Ldb.is_page page -> Some (uuid, page)
          | _ -> None)
  in
  let keep_newer_page_stamps db items =
    let stale = List.fold_left (fun stale item ->
        match page_stamp db item with
        | Some (uuid, page) when item_nth item 0 = Wire.Keyword "db/add" ->
            let current = Option.bind (Ldb.value page "block/updated-at") Common_util.timestamp_ms in
            let proposed = Common_util.timestamp_ms (Ds_wire.value_of_transit (item_nth item 3)) in
            (match current, proposed with
             | Some current, Some proposed when proposed < current -> SSet.add uuid stale
             | _ -> stale)
        | _ -> stale) SSet.empty items
    in
    if SSet.is_empty stale then items
    else List.filter (fun item ->
        match page_stamp db item with
        | Some (uuid, _) -> not (SSet.mem uuid stale)
        | None -> true) items
  in
  let written_blocks (entry : Sync_client_op.pending_tx_row) =
    match conn with
    | None -> []
    | Some c ->
        let items = tx_items_of entry.tx in
        let temp_id_uuid = tx_temp_id_uuid items in
        let db = Conn.db c in
        List.filter_map (fun item ->
            if Option.is_some (page_stamp db item)
            then None
            else tx_item_entity_block_uuid ~temp_id_uuid db item) items
  in
  let run_pass
      ~(strict : bool)
      ~(deduplicate_failures : bool)
      (pending : Sync_client_op.pending_tx_row list) =
    deferred.written <- previous_deferred;
    deferred.batch_count <- 0;
    created_delta := SSet.empty;
    Hashtbl.reset cycle_kept;
    missing_entity_tx_ids := [];
    let prepare_entry =
      fun (e : Sync_client_op.pending_tx_row) ->
         let unacknowledged = unacknowledged_items receipts e.tx_id in
         let original = tx_items_of e.tx in
         let original =
           (* Without a confirmed database, keep the full row for
              resolving dependencies before removing acknowledged items. *)
           match srv_db with
           | Some db ->
               unacknowledged ~required:[] original
               |> skip_existing_journal_template_defaults db
               |> keep_newer_page_stamps db
           | None -> original
         in
         let input_hash =
           let cached = ref None in
           fun () ->
             match !cached with
             | Some hash -> hash
             | None ->
                 let hash =
                   upload_prepare_input_hash
                     ~created_delta:(SSet.elements !created_delta) original
                 in
                 cached := Some hash;
                 hash
         in
         let uuid_exists =
           match conn with
           | Some c -> (
               match srv_db with
               | Some _ -> uuid_available
               | None ->
                   (fun u ->
                      Outliner_op.entity_of_uuid (Conn.db c) u <> None))
           | None -> fun _ -> false
         in
         let visible uuid =
           Option.exists (fun c -> Option.is_some (Outliner_op.entity_of_uuid (Conn.db c) uuid)) conn
         in
         let backoff_key = (repo, e.tx_id) in
         let tx_data =
           if deduplicate_failures
              && Hashtbl.mem upload_prepare_failures backoff_key
              && upload_prepare_backoff_active backoff_key
                   ~input_hash:(input_hash ()) ~refs_available:uuid_exists ~visible
           then `Backoff_deferred
           else
           match conn with
           | Some c -> (
               try
                 let db = Conn.db c in
                 let generated = server_managed_entity_items db uuid_available original in
                 let items =
                   sanitize_pending_tx_refs ~uuid_exists ~attr_live
                      ~ref_live
                      ~strict_refs:
                        (strict && Lazy.force e.forward_outliner_ops <> [])
                      ~drop_e_lookup:(srv_db <> None)
                      db (generated @ original)
                    |>
                    match srv_db with
                    | Some d ->
                        (* keep the server's image acyclic — the edge
                           must not upload, else the verbatim confirm
                           would land a parent cycle on the server conn *)
                        fun items ->
                          drop_cycle_parent_edges ~kept:cycle_kept d
                            items
                    | None -> Fun.id
                 in
                 `Ready (generated, items)
               with ex ->
                 let missing_refs, error =
                   match ex with
                   | Missing_pending_refs (refs, message) -> refs, message
                   | _ -> [], Printexc.to_string ex
                 in
                 let items_str =
                   String.concat ","
                     (List.map Transit_codec.to_string original)
                 in
                 if deduplicate_failures then
                   record_upload_prepare_failure backoff_key
                     ~input_hash:(input_hash ()) ~missing_refs;
                 Worker_log.warn "db-sync/upload-sanitize-failed"
                   [ ( "repo", Option.value repo ~default:"-" )
                   ; "tx-id", e.tx_id
                   ; "error", error
                   ; "tx-items", String.sub items_str 0 (min 4096 (String.length items_str)) ];
                 (* An edit can be visible locally before its dependency is
                    confirmed. Only defer while that dependency still exists. *)
                 if strict && Option.is_some srv_db && missing_refs <> []
                    && List.for_all visible missing_refs
                 then `Backoff_deferred
                 else `Failed)
           | None -> `Ready ([], original)
         in
         match tx_data with
         | `Ready (generated, items) ->
             (* per-item drops are intentional (missing refs, parent
                cycles) but were invisible — surface them so a vanished
                op is diagnosable against its tx-id *)
             (let before = original in
              (* multiset difference keyed by transit encoding: a kept
                 occurrence removes one matching item — the rest was
                 dropped or rewritten. Structural list compare (`<>`)
                 recurses per element in JS and RangeErrors on
                 bootstrap-size txs, so count occurrences instead *)
              let kept_counts = Hashtbl.create 64 in
              List.iter
                (fun item ->
                   let k = Transit_codec.to_string item in
                   Hashtbl.replace kept_counts k
                     (1
                     + Option.value (Hashtbl.find_opt kept_counts k)
                         ~default:0))
                items;
              let dropped =
                List.filter
                  (fun item ->
                     let k = Transit_codec.to_string item in
                     match Hashtbl.find_opt kept_counts k with
                     | Some n when n > 0 ->
                         Hashtbl.replace kept_counts k (n - 1);
                         false
                     | _ -> true)
                  before
              in
              if dropped <> [] then
                  Worker_log.warn "db-sync/upload-item-dropped"
                    [ "repo", Option.value repo ~default:"-"
                    ; "tx-id", e.tx_id
                    ; "dropped", string_of_int (List.length dropped)
                    ; ( "items"
                      , dropped
                        |> List.map Ds_wire.edn_of_transit
                        |> List.map (fun s ->
                             if String.length s > 160 then
                               String.sub s 0 160 ^ "…"
                             else s)
                        |> String.concat " | " ) ]);
             (* Prerequisites missing from the current server base are
                required even if they were uploaded before. *)
             Hashtbl.remove upload_prepare_failures backoff_key;
             Upload_entry_ready (unacknowledged ~required:generated items)
         | `Failed -> Upload_entry_failed
         | `Backoff_deferred -> Upload_entry_backoff_deferred
    in
    let rec prepare_prefix prepared = function
      | [] -> List.rev prepared
      | entry :: rest -> (
          let result =
            if not (SSet.is_empty deferred.written)
               && List.exists (fun uuid -> SSet.mem uuid deferred.written) (written_blocks entry)
            then Upload_entry_backoff_deferred
            else prepare_entry entry
          in
          match result with
          | Upload_entry_failed ->
              (* A prepared create can give this edit a usable rebase
                 target once its journal receipt has been applied. *)
              if not (SSet.is_empty !created_delta)
                 && List.exists
                      (fun item -> List.exists (fun uuid -> SSet.mem uuid !created_delta)
                          (tx_item_ref_block_uuids item))
                      (tx_items_of entry.tx)
              then List.rev prepared
              else begin
                missing_entity_tx_ids := entry.tx_id :: !missing_entity_tx_ids;
                prepare_prefix prepared rest
              end
          | Upload_entry_backoff_deferred ->
              if not (SSet.is_empty !created_delta)
                 && List.exists
                      (fun item -> List.exists (fun uuid -> SSet.mem uuid !created_delta)
                          (tx_item_ref_block_uuids item))
                      (tx_items_of entry.tx)
              then List.rev prepared
              else begin
                deferred.batch_count <- deferred.batch_count + 1;
                deferred.written <- List.fold_left (fun acc uuid -> SSet.add uuid acc)
                    deferred.written (written_blocks entry);
                prepare_prefix prepared rest
              end
          | Upload_entry_ready items ->
              let wire =
                Wire.Map
                  [ Wire.keyword "tx-id", Wire.String entry.tx_id
                  ; Wire.keyword "outliner-op"
                  , (match entry.outliner_op with
                     | Some op -> Wire.keyword op
                     | None -> Wire.Nil)
                  ; Wire.keyword "tx-data", Wire.Array items ]
              in
              let prepared = wire :: prepared in
              if List.exists retracts_block_identity items then List.rev prepared
              else begin
                created_delta :=
                  SSet.union (pending_tx_created_uuids items) !created_delta;
                prepare_prefix prepared rest
              end)
    in
    prepare_prefix [] pending
  in
  (* pass 1 runs strict on ops-bearing entries so a stale target
     reference surfaces as a rebase candidate instead of being
     item-dropped; entries whose rebase then fails fall back to the
     non-strict partial upload on pass 2 — the salvageable datoms are
     exactly what the local display still shows *)
  let entries = run_pass ~strict:true ~deduplicate_failures:true pending in
  (* upload-time rebase: a dropped entry that still carries its
     outliner ops gets one semantic re-derive against the freshest
     base (the pre-rebind display db carries the ancestors a remotely
     deleted target pointed at); it is dropped for good only when it
     can't produce a wire tx at all *)
  let entries =
    (match repo, conn with
      | Some r, Some c ->
          List.iter
            (fun id ->
               match
                 List.find_opt
                   (fun (e : Sync_client_op.pending_tx_row) ->
                      e.tx_id = id && Lazy.force e.forward_outliner_ops <> [])
                   pending
               with
               | Some entry -> ignore (!rebase_pending_entry_fn receipts r c entry)
               | None -> ())
            !missing_entity_tx_ids
      | _ -> ());
    if !missing_entity_tx_ids <> [] && conn <> None then
      (* the rebase rewrote stored .tx rows — re-read them; keep the
         caller's batch boundary. Entries whose rebase failed keep
         their stale .tx: this pass is non-strict, so they degrade to
         the item-drop upload the pre-rebase code produced *)
      (* with a server-backed oracle a strict entry that failed rebase
         stays failed — its missing refs are genuinely gone on the
         server; only the local-only fallback degrades to item-drop *)
      run_pass ~strict:(srv_db <> None) ~deduplicate_failures:false
        (match repo with
         | Some r ->
             Sync_client_op.get_pending_tx_rows_in r
               (List.map (fun (e : Sync_client_op.pending_tx_row) -> e.tx_id) pending)
         | None -> pending)
    else entries
  in
  let missing_entity_drops =
    List.map
      (fun tx_id ->
         Wire.Map
           [ Wire.keyword "tx-id", Wire.String tx_id
           ; Wire.keyword "reason", Wire.keyword "missing-block-entity" ])
      (List.rev !missing_entity_tx_ids)
  in
  let empty_tx_ids =
    List.filter_map
      (fun e ->
         match Wire.get "tx-data" e with
         | Some (Wire.Array []) | Some (Wire.List []) ->
             Option.bind (Wire.get "tx-id" e) (fun w ->
                 match w with Wire.String s -> Some s | _ -> None)
         | _ -> None)
      entries
  in
  let drop_txs =
    List.filter_map
      (fun e ->
         match Wire.get "tx-data" e with
         | Some (Wire.Array []) | Some (Wire.List []) ->
             Some
               (Wire.Map
                  [ ( Wire.keyword "tx-id"
                    , Option.value (Wire.get "tx-id" e) ~default:Wire.Nil )
                  ; ( Wire.keyword "outliner-op"
                    , Option.value (Wire.get "outliner-op" e)
                        ~default:Wire.Nil )
                  ; Wire.keyword "reason", Wire.keyword "empty-tx-data" ])
         | _ -> None)
      entries
  in
  let tx_entries =
    List.filter
      (fun e ->
         match Wire.get "tx-data" e with
         | Some (Wire.Array (_ :: _)) | Some (Wire.List (_ :: _)) -> true
         | _ -> false)
      entries
  in
  let tx_entries =
    match (repo, conn) with
    | Some r, Some c ->
        cap_upload_request_tx_entries r ?server_db:srv_db (Conn.db c)
          tx_entries
    | _ -> tx_entries
  in
  ( tx_entries
  , empty_tx_ids @ List.rev !missing_entity_tx_ids
  , drop_txs @ missing_entity_drops )

(* test hook — cljs tests rebind prepare-upload-tx-entries (the
   upload-side counterpart of download_remote_asset_fn). *)
let prepare_upload_tx_entries_fn = ref prepare_upload_tx_entries

let pending_txs repo ?limit () : Sync_client_op.local_tx_entry list =
  Sync_client_op.get_pending_local_txs repo ?limit ()

(* lean rows for the hot paths — no inverse/reversed transit decode *)
let pending_tx_rows repo ?limit () : Sync_client_op.pending_tx_row list =
  Sync_client_op.get_pending_tx_rows repo ?limit ()

let pending_tx_by_id repo tx_id : Sync_client_op.local_tx_entry option =
  Sync_client_op.get_local_tx_entry repo tx_id

(* forward-ref to rebuild_display (defined below) — dropping pending
   entries must re-project the display conn *)
let rebuild_display_fn : (string -> unit) ref = ref (fun _ -> ())

(* forward-ref to Sync_replay.rebase_pending_entry — a dropped pending
   entry carrying outliner ops gets one semantic re-derive on the
   freshest base before being declared unsalvageable *)
let mark_failed_txs ?(rebuild = true) repo (tx_ids : string list) : int =
  match tx_ids with
  | [] -> 0
  | _ ->
      List.iter
        (fun tx_id ->
           Hashtbl.remove upload_prepare_failures (Some repo, tx_id))
        tx_ids;
      let removed = Sync_client_op.mark_failed_txs repo tx_ids in
      if removed > 0 then begin
        Sync_client_op.adjust_pending_local_tx_count repo (-removed);
        (* dropping pending entries must re-project the display conn —
           during replay the rebuild in progress already drops them,
           and replay_pending_txs rebinds once more when any entry
           failed mid-apply. Batch callers pass ~rebuild:false and
           rebuild once after all drops. *)
        if rebuild && not !Sync_state.pending_replay then
          !rebuild_display_fn repo
      end;
      broadcast_rtc_state (current_client repo);
      removed

let mark_pending_txs_false ?(rebuild = true) repo (tx_ids : string list)
    : int =
  match tx_ids with
  | [] -> 0
  | _ ->
      List.iter
        (fun tx_id ->
           Hashtbl.remove upload_prepare_failures (Some repo, tx_id))
        tx_ids;
      let removed = Sync_client_op.mark_pending_txs_false repo tx_ids in
      if removed > 0 then begin
        Sync_client_op.adjust_pending_local_tx_count repo (-removed);
        if rebuild then !rebuild_display_fn repo
      end;
      broadcast_rtc_state (current_client repo);
      removed

let tx_meta_get name (tx_meta : tx_meta) =
  List.assoc_opt name tx_meta

(* ---- handle-local-tx! (forward decl via ref) ---- *)

let handle_local_tx_ref : (string -> tx_report -> unit) ref =
  ref (fun _ _ -> ())

let handle_local_tx repo tx_report = !handle_local_tx_ref repo tx_report

(* Server reject / sync failure: nothing pending lives in the server
   conn, so rejection only marks the ops failed and drops them from the
   projection. *)
let fail_pending_txs repo (tx_ids : string list) : unit =
  (* mark_failed already re-projects once — no second rebuild *)
  ignore (mark_failed_txs repo tx_ids)

(* ---- flush-pending! ---- *)

(* cljs <upload-aes-key — passes (:graph-id client) into
   <ensure-graph-aes-key. Prefer the live client's id when the display
   conn / client-ops lookup still lags after create-remote. *)
let upload_aes_key repo (client : Sync_state.client) (tx_entries : Wire.t list)
    : Wire.t Db_worker_effect.t =
  let e2ee =
    tx_entries <> []
    &&
    match Worker_state.datascript_conn repo with
    | Some c ->
        Sync_deps.require "graph_e2ee" Sync_deps.graph_e2ee (Conn.db c)
    | None -> false
  in
  if e2ee then
    Sync_deps.require "ensure_graph_aes_key" Sync_deps.ensure_graph_aes_key
      repo client.graph_id
    >>= fun aes_key ->
    if aes_key = Wire.Nil then
      Sync_util.fail_fast "db-sync/missing-field"
        (Wire.Map
           [ Wire.keyword "repo", Wire.String repo
           ; Wire.keyword "field", Wire.keyword "aes-key" ]);
    Db_worker_effect.pure aes_key
  else Db_worker_effect.pure Wire.Nil

(* A fresh ciphertext cannot match a stored value. Retract the attribute
   only when the transaction's final plaintext state removes it, never for
   the old half of a replacement. Canonical UUID identity recognizes the two
   halves across normalized entity forms, and operation transaction ids
   preserve logical order when independent conflict groups are reordered.
   An offloaded title is represented by both its placeholder and object
   reference. *)
let encrypted_entity_attr_key (e : Wire.t) (a : Wire.t) : string =
  let entity_key =
    match entity_pos_uuid e with
    | Some u -> "u" ^ Datascript.Util.uuid_canonicalize u
    | None -> "w" ^ Transit_codec.to_string e
  in
  let attr_key =
    match a with
    | Wire.Keyword s | Wire.String s -> s
    | _ -> Transit_codec.to_string a
  in
  entity_key ^ "\000" ^ attr_key

let tx_item_tx (item : Wire.t) : int =
  match item_nth item 4 with
  | Wire.Int tx -> tx
  | _ -> 0

let tx_item_value (item : Wire.t) : Wire.t = item_nth item 3

let value_retraction_parts (item : Wire.t) : (Wire.t * Wire.t) option =
  match item with
  | Wire.Array (Wire.Keyword "db/retract" :: e :: a :: _ :: _)
  | Wire.List (Wire.Keyword "db/retract" :: e :: a :: _ :: _) ->
      Some (e, a)
  | _ -> None

let encrypted_text_retractions tx_data =
  let operations = Hashtbl.create 17 in
  let last_indexes = Hashtbl.create 17 in
  let value_retractions = Hashtbl.create 17 in
  List.iteri (fun index item ->
      let attr = tx_item_attr item in
      if Sync_crypt.in_encrypt_attr_set attr then
        let key = encrypted_entity_attr_key (tx_item_entity item) attr in
        let items =
          Option.value (Hashtbl.find_opt operations key) ~default:[]
        in
        Hashtbl.replace operations key
          ((tx_item_tx item, index, item) :: items);
        Hashtbl.replace last_indexes key index;
        match value_retraction_parts item with
        | Some (e, _) ->
            if not (Hashtbl.mem value_retractions key) then
              Hashtbl.replace value_retractions key e
        | None -> ())
    tx_data;
  let final_values = Hashtbl.create 17 in
  Hashtbl.iter
    (fun key items ->
       let ordered =
         List.stable_sort
           (fun (tx_a, index_a, _) (tx_b, index_b, _) ->
              compare (tx_a, index_a) (tx_b, index_b))
           items
       in
       let final =
         List.fold_left
           (fun current (_tx, _index, item) ->
              if item_nth item 0 = Wire.Keyword "db.fn/retractAttribute" then None
              else if tx_item_add item then Some (tx_item_value item)
              else if tx_item_retract item then
                let value = tx_item_value item in
                match current with
                | Some current_value when current_value = value -> None
                | _ -> current
              else current)
           None ordered
       in
       Hashtbl.replace final_values key final)
    operations;
  let net_removal key =
    Hashtbl.mem value_retractions key
    && Hashtbl.find_opt final_values key = Some None
  in
  let retract e a = Wire.Array [ Wire.Keyword "db.fn/retractAttribute"; e; a ] in
  let retraction_ops key attr =
    match Hashtbl.find_opt value_retractions key with
    | None -> []
    | Some e ->
        let e =
          match entity_pos_uuid e with
          | Some uuid ->
              Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid uuid ]
          | None -> e
        in
        if attr = Wire.Keyword "block/title" || attr = Wire.String "block/title" then
          [ retract e attr; retract e (Wire.Keyword Sync_large_title.large_title_object_attr) ]
        else [ retract e attr ]
  in
  let output = ref [] in
  List.iteri
    (fun index item ->
       let attr = tx_item_attr item in
       let key =
         if Sync_crypt.in_encrypt_attr_set attr then
           Some (encrypted_entity_attr_key (tx_item_entity item) attr)
         else None
       in
       let omit =
         match key, value_retraction_parts item with
         | Some key, Some _ -> net_removal key
         | _ -> false
       in
       if not omit then output := item :: !output;
       match key with
       | Some key
         when net_removal key
              && Hashtbl.find_opt last_indexes key = Some index ->
           output := List.rev_append (retraction_ops key attr) !output
       | _ -> ())
    tx_data;
  List.rev !output

(* cljs <encrypt-tx-entry *)
let encrypt_tx_entry repo graph_id aes_key
    (entry : Wire.t) : Wire.t Db_worker_effect.t =
  let tx_data =
    Option.value (Wire.get "tx-data" entry) ~default:(Wire.Array [])
    |> tx_items_of
  in
  let tx_data =
    match aes_key with
    | Wire.Nil -> tx_data
    | _ -> encrypted_text_retractions tx_data
  in
  offload_large_titles repo graph_id tx_data aes_key
  >>= fun tx_data' ->
  (match aes_key with
   | Wire.Nil -> Db_worker_effect.pure tx_data'
   | _ ->
       Sync_deps.require "encrypt_tx_data" Sync_deps.encrypt_tx_data
         (match aes_key with
          | Wire.Binary b -> b
          | Wire.String s -> s
          | _ -> invalid_arg "encrypt_tx_data: aes-key is not binary")
         tx_data')
  >>= fun tx_data'' ->
  Db_worker_effect.pure
    (Wire.Map
       (List.map
          (fun (k, v) ->
             if k = Wire.keyword "tx-data" then (k, Wire.Array tx_data'') else (k, v))
          (Wire.as_map entry)))

let exact_float_of_int64 n =
  let f = Int64.to_float n in
  if Int64.equal (Int64.of_float f) n then Some f else None

let upload_property_value_wire v =
  let integral_float =
    match v with
    | Wire.Int n -> exact_float_of_int64 (Int64.of_int n)
    | Wire.Int64 n -> exact_float_of_int64 n
    | _ -> None
  in
  match integral_float with
  | Some f when Float.abs f > 9007199254740991. -> Wire.Float f
  | _ -> v

(* db-sync validates property values as strings, doubles or booleans. Exactly
   representable integral doubles must stay ordinary JS numbers here; less
   precise integer wire objects are codec artifacts. Exact integers that a
   double cannot represent are left intact rather than rounded. *)
let sanitize_upload_property_value_item item =
  let replace_value xs =
    match xs with
    | op :: e :: a :: v :: rest when a = Wire.keyword "logseq.property/value" ->
        op :: e :: a :: upload_property_value_wire v :: rest
    | _ -> xs
  in
  match item with
  | Wire.Array xs -> Wire.Array (replace_value xs)
  | Wire.List xs -> Wire.List (replace_value xs)
  | _ -> item

(* cljs tx-entry->upload-message *)
let tx_entry_to_upload_message ~id (entry : Wire.t) : Wire.t =
  let tx_data =
    Option.value (Wire.get "tx-data" entry) ~default:(Wire.Array [])
    |> tx_items_of
    |> List.map upload_message_strip_refs_tx
    |> List.map sanitize_upload_property_value_item
  in
  let tx_str = Transit_codec.to_string (Wire.Array tx_data) in
  let fields = [ Wire.keyword "tx", Wire.String tx_str; Wire.keyword "tx-id", Wire.String id ] in
  Wire.Map
    (match Wire.get "outliner-op" entry with
     | Some ((Wire.Keyword _ | Wire.String _) as op) ->
         fields @ [ Wire.keyword "outliner-op", op ]
     | _ -> fields)

(* cljs send-tx-batch! *)
let send_tx_batch (client : Sync_state.client)
    (ws : Sync_state.ws_endpoint) (local_tx : int option)
    (tx_entries : Wire.t list) (tx_entries' : Wire.t list)
    : unit Db_worker_effect.t =
  let payload, entries =
    List.map2
      (fun plain encoded ->
         let id, parent_id =
           match Wire.get "large-upload-original-tx-id" plain, Wire.get "tx-id" plain with
           | Some (Wire.String parent_id), _ ->
               let items = tx_items_of (Option.get (Wire.get "tx-data" plain)) in
               let sent_after = Option.get local_tx in
               Sync_client_op.register_upload_fragment client.repo ~parent_id ~sent_after items, parent_id
           | _, Some (Wire.String id) -> id, id
           | _ -> invalid_arg "Upload entry missing transaction ID" in
         tx_entry_to_upload_message ~id encoded, (id, parent_id))
      tx_entries tx_entries'
    |> List.split
  in
  let outliner_ops =
    List.filter_map
      (fun e ->
         match Wire.get "outliner-op" e with
         | Some (Wire.Keyword s) -> Some s
         | _ -> None)
      tx_entries
    |> List.sort_uniq compare
  in
  start_upload_request client
    { Sync_state.entries
    ; outliner_ops
    ; t_before = local_tx
    ; sent_at = Time.monotonic_now ()
    ; response = Awaiting_response None };
  send ws
    (Wire.Map
       [ Wire.keyword "type", Wire.String "tx/batch"
       ; Wire.keyword "client-revision", Wire.String (Sync_util.build_revision ())
       ; ( Wire.keyword "t-before"
         , match local_tx with Some t -> Wire.Int t | None -> Wire.Nil )
       ; Wire.keyword "txs", Wire.Array payload ])

(* cljs <upload-pending-batch! *)
let upload_pending_batch ~repair repo (client : Sync_state.client) (conn : conn)
    ws (local_tx : int option) : unit Db_worker_effect.t =
  let limit = 50 in
  match pending_tx_rows repo ~limit () with
  | [] -> Db_worker_effect.pure ()
  | _ when confirmed_base_mismatch repo -> repair repo client
  | batch ->
      let snapshot = Sync_state.connection_snapshot_for_endpoint client ws in
      let graph_id = Option.value client.graph_id ~default:"" in
      let is_current () = Sync_state.connection_snapshot_current client snapshot in
      let t0 = Time.monotonic_now () in
      Worker_log.info "db-sync/upload-batch-prepare"
        [ "repo", repo
        ; "pending", string_of_int (List.length batch) ];
      let deferred = deferred_uploads () in
      let rec prepare offset batch =
        let result = !prepare_upload_tx_entries_fn ~repo ~deferred
            ?server_db:(Option.map Conn.db (Sync_state.server_conn repo))
            (Some conn) batch in
        match result with
        | [], [], [] when List.length batch = limit
                          && deferred.batch_count = limit ->
            let offset = offset + limit in
            (match Sync_client_op.get_pending_tx_rows repo ~limit ~offset () with
             | [] -> result
             | next -> prepare offset next)
        | _ -> result
      in
      let tx_entries, drop_tx_ids, drop_txs = prepare 0 batch in
      (match !upload_refs_reconcile_failure with
       | Some (tx_id, stage, error) ->
           Sync_util.set_last_sync_error client
             (Sync_util.ex_info "db-sync/upload-refs-reconcile-failed"
                [ Wire.keyword "repo", Wire.String repo
                ; Wire.keyword "tx-id", Wire.String tx_id
                ; Wire.keyword "stage", Wire.String stage
                ; Wire.keyword "error", Wire.String error ])
       | None -> ());
      (match !upload_refs_wait_large_title with
       | Some (tx_id, owner_uuid) ->
           Sync_util.set_last_sync_error client
             (Sync_util.ex_info
                (Printf.sprintf
                   "Waiting for a large block title to download before uploading edit %s on block %s; reconnecting retries the download"
                   tx_id owner_uuid)
                [ Wire.keyword "code", Wire.Keyword "db-sync/upload-waits-large-title"
                ; Wire.keyword "repo", Wire.String repo
                ; Wire.keyword "tx-id", Wire.String tx_id
                ; Wire.keyword "block-uuid", Wire.String owner_uuid ]);
           broadcast_rtc_state (Some client)
       | None -> ());
      Worker_log.info "db-sync/upload-batch-prepared"
        [ "repo", repo
        ; "ms", string_of_int
            (int_of_float (Time.diff_monotonic_ms t0 (Time.monotonic_now ())))
        ; "entries", string_of_int (List.length tx_entries)
        ; "drops", string_of_int (List.length drop_tx_ids) ];
      if drop_tx_ids <> [] then begin
        Worker_log.info "db-sync/drop-tx-ids"
          [ "tx-ids", String.concat "," drop_tx_ids
          ; "drops", Transit_codec.to_string (Wire.Array drop_txs) ];
        let failed_ids, benign_ids =
          List.partition_map
            (fun d ->
               match Wire.get "reason" d with
               | Some (Wire.Keyword "missing-block-entity") -> (
                   match Wire.get "tx-id" d with
                   | Some (Wire.String id) -> Either.Left id
                   | _ -> Either.Right "")
               | _ -> (
                   match Wire.get "tx-id" d with
                   | Some (Wire.String id) -> Either.Right id
                   | _ -> Either.Right ""))
            drop_txs
        in
        (* one rebuild for the whole drop batch, not one per marker *)
        let dropped_failed =
          mark_failed_txs ~rebuild:false repo
            (List.filter (( <> ) "") failed_ids)
        in
        let dropped_benign =
          mark_pending_txs_false ~rebuild:false repo
            (List.filter (( <> ) "") benign_ids)
        in
        if dropped_failed + dropped_benign > 0 then
          !rebuild_display_fn repo
      end;
      Db_worker_effect.catch
        (upload_aes_key repo client tx_entries >>= fun aes_key ->
         if tx_entries = [] || not (Sync_state.with_graph_access is_current) then
           Db_worker_effect.pure ()
         else
           Db_worker_effect.all (List.map (encrypt_tx_entry repo graph_id aes_key) tx_entries)
           >>= fun tx_entries' ->
           Sync_state.with_graph_access (fun () ->
               if is_current () && Sync_transport.ws_open ws
                  && !(client.upload_request) = None
                  && Sync_client_op.get_local_tx repo = local_tx
                  && Hashtbl.find_opt repo_latest_remote_tx repo = local_tx then
                 send_tx_batch client ws local_tx tx_entries tx_entries'
               else Db_worker_effect.pure ()))
        (fun error ->
           Sync_state.with_graph_access (fun () ->
               if is_current () then begin
                 Sync_util.set_last_sync_error client error;
                 Worker_log.error "db-sync/flush-pending-failed"
                   [ "repo", repo; "error", Printexc.to_string error ]
               end);
           Db_worker_effect.pure ())

let flush_pending ?(repair = fun repo _ ->
    Db_worker_effect.error
      (Sync_util.ex_info "Confirmed graph checksum differs from server"
         [ Wire.keyword "repo", Wire.String repo ])) repo
    (client : Sync_state.client) : unit Db_worker_effect.t =
  let request = !(client.upload_request) in
  let local_tx = Sync_client_op.get_local_tx repo in
  let remote_tx = Hashtbl.find_opt repo_latest_remote_tx repo in
  let conn = Worker_state.datascript_conn repo in
  let ws = client.ws in
  let ws_open_state =
    match ws with Some w -> Sync_transport.ws_open w | None -> false
  in
  let online = Sync_state.online () in
  let upload_stopped_state = upload_stopped repo in
  (* A successful journal pull or socket reopen clears this diagnostic.
     Further local edits alone cannot repair a conflicting server snapshot. *)
  let snapshot_conflict =
    Option.bind !(client.last_sync_error) (Wire.get "code")
    = Some (Wire.Keyword "snapshot-journal-mismatch")
  in
  let ready =
    not snapshot_conflict
    && not (Sync_state.awaiting_hello client)
    && local_tx = remote_tx
    && request = None
    && ws_open_state && online
    && not upload_stopped_state
  in
  match conn, ws with
  | Some conn, Some ws when ready -> upload_pending_batch ~repair repo client conn ws local_tx
  | Some _, _ -> Db_worker_effect.pure ()
  | None, _ ->
      if pending_tx_rows repo ~limit:1 () <> [] then
        Worker_log.warn "db-sync/flush-pending-no-conn" [ "repo", repo ];
      Db_worker_effect.pure ()

(* test hook — cljs tests rebind flush-pending! to a no-op to isolate
   message handlers (hello/pull-ok) from the upload path. *)
let flush_pending_fn = ref (flush_pending ?repair:None)

let enqueue_flush_pending repo (client : Sync_state.client) : unit =
  let generation = !(client.conn_gen) in
  Sync_state.enqueue_catching client.send_queue
    (fun () -> Sync_state.with_graph_access (fun () ->
        if !(client.conn_gen) = generation then !flush_pending_fn repo client
        else Db_worker_effect.pure ()))
    ~on_error:(fun e ->
       Worker_log.error "db-sync/flush-pending-queue-failed"
         [ "repo", repo; "error", Printexc.to_string e
         ; "stack", Printexc.get_backtrace () ];
       Db_worker_effect.pure ())

(* ---- enqueue-local-tx! ---- *)

let placement_ancestors_key = "db-sync/insert-ancestors"
let placement_sibling_order_key = "db-sync/sibling-order"
let placement_metadata_keys = [ placement_ancestors_key; placement_sibling_order_key ]

(* Keep placement intent in the same durable row as the edit. The
   authoritative graph can lose the target before a restart or rebase. *)
let remember_placement ~before ~after entry =
  match Outliner_op.op_of_entry entry with
  | Some (("insert-blocks" | "move-blocks" | "apply-template") as op, [ source; target; opts ])
    when op = "insert-blocks" || Wire.get "sibling?" opts = Some (Wire.Bool true) ->
      let target_entity =
        Option.bind (entity_pos_uuid target) (fun uuid ->
            match Outliner_op.entity_of_uuid before uuid with
            | Some _ as original -> original
            | None -> Outliner_op.entity_of_uuid after uuid)
      in
      let ancestors =
        Option.map (fun entity ->
            match Ldb.ref_ent entity "block/page" with
            | None -> []
            | Some page ->
                let seen = Hashtbl.create 8 in
                let rec ascend block acc =
                  if Hashtbl.mem seen block.id then List.rev acc
                  else begin
                    Hashtbl.add seen block.id ();
                    match Ldb.ref_ent block "block/parent" with
                    | Some parent when parent.id <> page.id ->
                        let acc =
                          match Db_normalize.entity_block_uuid parent with
                          | Some uuid -> uuid :: acc
                          | None -> acc
                        in
                        ascend parent acc
                    | _ -> List.rev acc
                  end
                in
                ascend entity [] @ Option.to_list (Db_normalize.entity_block_uuid page))
          target_entity
      in
      (match ancestors with
       | Some (_ :: _ as anchors) ->
           let opts = Cljs_map.assoc opts placement_ancestors_key (Wire.Array anchors) in
           let opts =
             if Wire.get "sibling?" opts = Some (Wire.Bool true) then
               match target_entity with
               | Some entity when not (Ldb.non_ordinary_child entity.db entity.id) ->
                   (match Ldb.live_order entity.db entity.id with
                    | Some order -> Cljs_map.assoc opts placement_sibling_order_key (Wire.String order)
                    | None -> opts)
               | _ -> opts
             else opts
           in
           Outliner_op_construct.op_entry op
             [ source; target; opts ]
       | _ -> entry)
  | _ -> entry

let normalized_local_tx_data (tx_report : tx_report) =
  let normalized =
    normalize_tx_data ~memo:(Db_normalize.create_memo ())
      tx_report.db_after tx_report.db_before tx_report.tx_data
  in
  let reversed_datoms =
    (* separate memo: the db roles swap between forward and reverse, so a
       shared resolve cache would return the wrong db's lookups *)
    reverse_tx_data ~memo:(Db_normalize.create_memo ())
      tx_report.db_before tx_report.db_after tx_report.tx_data
  in
  normalized, reversed_datoms

(* History uses stable identities even when a replay allocates different
   local eids. A field edit reads its subject's lifetime and its schema.
   Creation/deletion also reads all uses of that object, since the inverse
   can remove a subtree. Placement is one field across all three attributes. *)
type history_scope = Watch | Incoming | Upload of string option

let history_keys ?confirmed ?(for_overwrite = false) db scope items =
  let local = scope <> Incoming in
  let watch = scope = Watch in
  let relocatable = match scope with
    | Upload (Some ("apply-template" | "insert-blocks" | "paste" | "toggle-reaction")) -> true
    | _ -> false in
  let temp_id_uuid = tx_temp_id_uuid items in
  let keys = Hashtbl.create 16 in
  let add kind id = Hashtbl.replace keys (kind ^ id) () in
  (* An ancestor may have been inserted in a different command. Undoing
     it can cascade through an edited descendant, even if an offline
     delete already hid the whole path from the display. *)
  let protect_path graph =
    let seen = Hashtbl.create 16 in
    let rec visit e =
      if not (Hashtbl.mem seen e) then begin
        Hashtbl.add seen e ();
        Option.iter (fun parent ->
            Option.iter (add "object:") (Db_sync_order.block_uuid_of graph parent);
            visit parent) (Db_sync_order.parent_eid graph e)
      end in
    fun uuid -> Option.iter visit (Datascript.entid graph "block/uuid" (Uuid uuid)) in
  let reference =
    if local then add "alive:"
    else
      let display_path = protect_path db in
      let confirmed_path = Option.map protect_path confirmed in
      let visited = Hashtbl.create 16 in
      fun uuid ->
        if not (Hashtbl.mem visited uuid) then begin
          Hashtbl.add visited uuid ();
          add "object:" uuid;
          display_path uuid;
          Option.iter (fun protect -> protect uuid) confirmed_path
        end in
  let schema ident =
    let known = Hashtbl.mem keys ("schema:" ^ ident) in
    add "schema:" ident;
    (* Broad undo dependencies treat every use of a schema object as a
       dependency on that object. Upload overwrite detection must not:
       two independent blocks using the same property are compatible.
       Overwrite keys add the schema's lifetime separately below. *)
    if local && not known && not for_overwrite then
      Option.iter (fun (d : datom) ->
          Option.iter (add "object:") (Db_sync_order.block_uuid_of db d.e))
        (find_datom db Avet ~a:"db/ident" ~v:(Keyword ident) ())
  in
  let schema_ident_of_item item =
    match tx_item_entity item with
    | Wire.Keyword ident -> Some ident
    | _ -> (
        match tx_item_entity_block_uuid ~temp_id_uuid db item with
        | None -> None
        | Some uuid ->
            let in_db graph =
              match Datascript.entid graph "block/uuid" (Uuid uuid) with
              | Some eid -> Option.bind (Ldb.ent_of_id graph eid) Ldb.ident_of
              | None -> None
            in
            (match in_db db with
             | Some _ as ident -> ident
             | None -> Option.bind confirmed in_db))
  in
  let schema_uuid_of_ident =
    let cache = Hashtbl.create 16 in
    fun ident ->
      match Hashtbl.find_opt cache ident with
      | Some uuid -> uuid
      | None ->
          let in_db graph =
            match find_datom graph Avet ~a:"db/ident" ~v:(Keyword ident) () with
            | Some d -> Db_sync_order.block_uuid_of graph d.e
            | None -> None
          in
          let uuid =
            match in_db db with
            | Some _ as uuid -> uuid
            | None -> Option.bind confirmed in_db
          in
          Hashtbl.add cache ident uuid;
          uuid
  in
  let visit item =
    let attr = tx_item_attr item in
    let subject = tx_item_entity item in
    (match attr with
     | Wire.Keyword a ->
         let schema_write =
           List.mem a
             [ "db/ident"; "db/cardinality"; "db/valueType"
             ; "logseq.property/type" ]
         in
         (* Schema writes and schema uses conflict in opposite directions:
            a pending schema write conflicts with a peer use, while a pending
            use conflicts with a peer schema write. `uses:` and `schema:`
            preserve that direction without making two ordinary uses collide. *)
         if schema_write then
           Option.iter
             (fun ident ->
                schema ident;
                if local then add "uses:" ident)
             (schema_ident_of_item item);
         if for_overwrite && local then
           Option.iter (add "alive:") (schema_uuid_of_ident a)
     | _ -> ());
    if watch || not local then begin
      List.iter reference (tx_item_ref_block_uuids item);
      List.iter reference (tx_item_ref_value_uuids db item)
    end;
    (match subject with
     | Wire.Keyword ident -> schema ident
     | _ -> ());
    (match attr, item_nth item 3 with
     | Wire.Keyword "db/ident", Wire.Keyword ident ->
         schema ident;
         if local then add "uses:" ident
     | Wire.Keyword a, _ ->
         if local then schema a else add "uses:" a
     | _ -> ());
    match tx_item_entity_block_uuid ~temp_id_uuid db item with
    | None -> ()
    | Some id ->
        (* A node property can store its target UUID as the value block's
           title. Only the confirmed wrapper makes that text a reference. *)
        (match scope, confirmed, attr, item_nth item 3 with
         | Incoming, Some graph, Wire.Keyword "block/title", Wire.String target
           when tx_item_add item && Sync_state.uuid_string target ->
             (match Outliner_op.entity_of_uuid graph id with
              | Some wrapper when Outliner_property.is_node_wrapper wrapper -> reference target
              | _ -> ())
         | _ -> ());
        if not relocatable && attr <> Wire.keyword "block/updated-at" then reference id;
        match attr with
        | Wire.Keyword ("block/uuid" | "logseq.property/deleted-at") | Wire.Nil ->
            if not local then add "alive:" id
            else if watch || (not relocatable && not (tx_item_add item && attr = Wire.keyword "block/uuid")) then
              add "object:" id
        | Wire.Keyword ("block/updated-at" | "block/updated-by") -> ()
        | Wire.Keyword a ->
            let field = match a with
              | "block/order" | "block/parent" | "block/page" -> "placement"
              | _ -> a in
            (* block/refs is a derived index of semantic refs, not a user
               field. Treating it as one makes every pair of property
               writes on a block collide. Cardinality-many fields merge
               by member. Adds and retracts of the same member conflict,
               while repeating the same side is idempotent. *)
            if not (for_overwrite && a = "block/refs") then
              let field =
                if for_overwrite && a <> "placement" && Ldb.many_attr db a then
                  let polarity =
                    if tx_item_add item then "add" else "retract" in
                  let conflicting_polarity =
                    if local then
                      if polarity = "add" then "retract" else "add"
                    else polarity
                  in
                  field ^ ":" ^ asserted_v_key_of_wire db a (item_nth item 3)
                  ^ ":" ^ conflicting_polarity
                else field
              in
              add ("field:" ^ id ^ ":") field
        | _ -> ()
  in
  List.iter visit items;
  Hashtbl.fold (fun key () acc -> key :: acc) keys []

(* A move records position, not the sibling that defined that position.
   Protect its neighbors from the actual before and after graphs. *)
let history_anchors (report : tx_report) =
  let moved = List.fold_left (fun ids (d : datom) ->
      match d.a with
      | "block/parent" | "block/order" -> Int_set.add d.e ids
      | _ -> ids) Int_set.empty report.tx_data in
  let at db eid keys =
    match Ldb.ent_of_id db eid with
    | None -> keys
    | Some block ->
        let anchor = match Ldb.get_left_sibling block with
          | Some left -> Some left
          | None -> Ldb.ref_ent block "block/parent" in
        match Option.bind anchor (fun e -> Ldb.uuid_value e "block/uuid") with
        | None -> keys
        | Some id -> ("alive:" ^ id) :: ("field:" ^ id ^ ":placement") :: keys in
  Int_set.fold (fun eid keys -> at report.db_before eid (at report.db_after eid keys)) moved []

let rec enqueue_local_tx_aux ~after_commit repo (tx_report : tx_report) : string option =
  let normalized, reversed_datoms = normalized_local_tx_data tx_report in
  match normalized with
  | [] -> None
  | _ -> (
      match persist_local_tx ~after_commit repo tx_report normalized reversed_datoms with
      | Some tx_id ->
          after_commit (fun () ->
              match current_client repo with
              | Some client -> enqueue_flush_pending repo client
              | None -> ());
          Some tx_id
      | None -> None)

and persist_local_tx ?(after_commit = fun notify -> notify ()) repo (tx_report : tx_report) normalized reversed
    : string option =
  if not (Sync_state.has_client_ops_conn repo) then (
    if Option.is_some (Sync_state.server_conn repo) then
      failwith "Cannot save a synced edit without the pending transaction store";
    None)
  else begin
    let tx_meta = tx_report.tx_meta in
    let tx_id =
      match List.assoc_opt "db-sync/tx-id" tx_meta with
      | Some (Uuid s) -> s
      | _ -> Uuid_gen.uuid ()
    in
    let outliner_op = tx_meta_outliner_op tx_meta in
    let source = match List.assoc_opt "db-sync/source-tx-id" tx_meta with
      | Some (Uuid id) -> Some id
      | _ -> None in
    let user_action = Option.is_none source && History_stack.user_action tx_meta in
    let tracked = user_action || Option.is_some source in
    let forward_ops =
      if Option.is_some source then []
      else
        Outliner_op_construct.derive_upload_ops
          tx_report.db_before tx_report.db_after
          (Db_normalize.wire_of_datoms tx_report.tx_data) tx_meta
        |> List.map (remember_placement ~before:tx_report.db_before ~after:tx_report.db_after)
    in
    let result =
      Sync_client_op.upsert_local_tx_entry repo ~tx_id
        ~created_at:(Time.now ()) ~pending:true
        ~failed:false
        ~outliner_op:
          (match outliner_op with
           | Some (Keyword s) -> Some s
           | _ -> None)
        ~undo_redo:
          (match
             ( List.assoc_opt "undo?" tx_meta
             , List.assoc_opt "redo?" tx_meta )
           with
           | Some (Bool true), _ -> Some "undo"
           | _, Some (Bool true) -> Some "redo"
           | _ -> Some "none")
        ~forward_outliner_ops:forward_ops
        ~inferred_outliner_ops:(inferred_outliner_ops tx_meta)
        ~normalized_tx_data:(Wire.Array normalized)
        ~reversed_tx_data:(Wire.Array reversed) ()
    in
    if tracked then
      Sync_client_op.record_history repo ~tx_id ~source
        (List.rev_append (history_anchors tx_report)
           (history_keys tx_report.db_before Watch (List.rev_append normalized reversed)))
    else if
      List.assoc_opt "db-sync/history-transparent?" tx_meta <> Some (Bool true)
    then
      Sync_client_op.invalidate_local_history repo
        (history_keys tx_report.db_before Incoming normalized);
    after_commit (fun () ->
        if user_action then History_stack.record_transaction repo tx_id tx_meta;
        if result.should_inc_pending then begin
          Sync_client_op.adjust_pending_local_tx_count repo 1;
          broadcast_rtc_state (current_client repo)
        end);
    Some tx_id
  end

let persistable_local_tx_meta (tx_meta : tx_meta) : bool =
  let flag name default =
    match List.assoc_opt name tx_meta with
    | Some (Bool b) -> b
    | _ -> default
  in
  not (flag "rtc-tx?" false)
  && not (flag "transact-remote?" false)
  && not (flag "sync-download-graph?" false)
  && flag "persist-op?" true
  && tx_meta_get "outliner-op" tx_meta <> Some (Keyword "rebase")

let graph_remote (db : db) : bool =
  Ldb.get_key_value db "logseq.kv/graph-remote?" = Some (Bool true)

let file_graph_imported_data tx_meta =
  Db_tx.tx_meta_flag tx_meta "logseq.graph-parser.exporter/imported-data?"

let persistable_local_tx_report (tx_report : tx_report) : bool =
  persistable_local_tx_meta tx_report.tx_meta
  && (not (file_graph_imported_data tx_report.tx_meta)
      || graph_remote tx_report.db_after)

let enqueue_local_tx ?(after_commit = fun notify -> notify ()) repo (tx_report : tx_report) : unit =
  match Worker_state.datascript_conn repo with
  | None -> ()
  | Some _ ->
      let tx_meta = tx_report.tx_meta in
      let batch_tx_report =
        tx_meta_get "batch-tx-report?" tx_meta = Some (Bool true)
      in
      if persistable_local_tx_report tx_report
         && not batch_tx_report
         && tx_meta_get "reverse?" tx_meta <> Some (Bool true)
         && tx_report.tx_data <> [] then
        ignore (enqueue_local_tx_aux ~after_commit repo tx_report)

let handle_local_tx_impl ~after_commit repo (tx_report : tx_report) : unit =
  if tx_report.tx_data <> [] && persistable_local_tx_report tx_report
     && not !Sync_state.pending_replay
  then begin
    enqueue_local_tx ~after_commit repo tx_report;
    Sync_asset_db_listener.generate_asset_ops repo ~db_after:tx_report.db_after
      ~tx_data:tx_report.tx_data;
    after_commit (fun () ->
        match current_client repo with
        | Some client when Ldb.get_key_value tx_report.db_after "logseq.kv/graph-remote?" = Some (Bool true) ->
            Sync_assets.enqueue_asset_sync repo client
              ~enqueue_asset_task:Sync_assets.enqueue_asset_task
              ~current_client
              ~broadcast_rtc_state:(fun c -> broadcast_rtc_state (Some c))
        | _ -> ())
  end

let () = handle_local_tx_ref := handle_local_tx_impl ~after_commit:(fun notify -> notify ())

let handle_migration_tx_batch repo db reports =
  let notifications = ref [] in
  let after_commit notify = notifications := notify :: !notifications in
  (* A version update without its repair report would skip the repair on
     reopen. An upload must also wait until both reports are durable. *)
  Sync_journal_store.with_durable_write db (fun () ->
      Sqlite.transaction db (fun () ->
          List.iter (Option.iter (handle_local_tx_impl ~after_commit repo)) reports));
  List.iter (fun notify -> notify ()) (List.rev !notifications)
