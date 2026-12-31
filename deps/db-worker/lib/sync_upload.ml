(* frontend.worker.sync.upload — initial graph snapshot upload:
   create remote graph, offload large titles, encrypt datoms, write the
   temp kvs sqlite, then stream kvs rows up in framed gzip batches. *)

open Datascript
open Db_worker_effect.Infix

let upload_kvs_batch_size = 500
let upload_prepare_datoms_batch_size = 100000
let snapshot_upload_max_bytes = 1000000
let snapshot_frame_header_bytes = 4
let snapshot_content_type = "application/transit+json"
let snapshot_content_encoding = "gzip"

let ignored_oversized_upload_attr a =
  a = "logseq.property.tldraw/page"

let snapshot_local_only_attr a = a = "block/tx-id"

let http_base () : string option =
  Sync_auth.http_base_url (Worker_state.db_sync_config ())

(* strip-leading-db-version-prefix *)
let strip_db_version_prefix (s : string) : string =
  let prefix = "logseq_db_" in
  let trimmed = Unicode.trim s in
  if String.length trimmed >= String.length prefix
     && String.sub trimmed 0 (String.length prefix) = prefix then
    Unicode.trim
      (String.sub trimmed (String.length prefix)
         (String.length trimmed - String.length prefix))
  else trimmed

(* fetch-kvs-rows — returns (addr, content, addresses) rows *)
let fetch_kvs_rows (db : Sqlite.db) last_addr limit
    : (int * string * string option) list =
  Sqlite.query db
    ~sql:
      "select addr, content, addresses from kvs where addr > ? order by \
       addr asc limit ?"
    ~bind:
      [| Sqlite.Integer (Int64.of_int last_addr)
       ; Sqlite.Integer (Int64.of_int limit) |]
  |> List.filter_map (fun (row : Sqlite.row) ->
         match row.(0), row.(1), row.(2) with
         | Sqlite.Integer addr, Sqlite.Text content, addresses ->
             Some
               ( Int64.to_int addr
               , content
               , (match addresses with
                  | Sqlite.Text a -> Some a
                  | _ -> None) )
         | _ -> None)

let count_kvs_rows (db : Sqlite.db) : int =
  match
    Sqlite.query db ~sql:"select count(*) from kvs" ~bind:[||]
  with
  | [ row ] ->
      (match row.(0) with
       | Sqlite.Integer n -> Int64.to_int n
       | _ -> 0)
  | _ -> 0

(* rows sqlite row -> wire [addr content addresses] *)
let row_to_wire (addr, content, addresses) : Wire.t =
  Wire.Array
    [ Wire.Int addr; Wire.String content
    ; (match addresses with
       | Some a -> Wire.String a
       | None -> Wire.Nil) ]

(* Compression and framing consume packed bytes, including the byte count
   in each frame header. Native Transit strings are already UTF-8. *)
let transit_bytes value =
  let text = Transit_codec.to_string value in
  if Sys.backend_type = Other "Melange" then Sync_crypt.utf8_bytes_of_string text
  else text

let encode_snapshot_rows (rows : Wire.t list) : string =
  transit_bytes (Wire.Array rows)

let datom_value_byte_length (v : value) : int =
  String.length (transit_bytes (Ds_wire.transit_of_value v))

(* drop-oversized-upload-datoms — returns (kept, dropped) *)
let drop_oversized_upload_datoms (datoms : datom list)
    : datom list * (string * int * int) list =
  let threshold = snapshot_upload_max_bytes - snapshot_frame_header_bytes in
  List.fold_left
    (fun (kept, dropped) (d : datom) ->
       if ignored_oversized_upload_attr d.a then
         let size = datom_value_byte_length d.v in
         if size > threshold then
           (kept, (d.a, d.e, size) :: dropped)
         else (d :: kept, dropped)
       else (d :: kept, dropped))
    ([], []) datoms
  |> fun (k, d) -> (List.rev k, List.rev d)

let snapshot_rows_byte_length (rows : Wire.t list) : int =
  snapshot_frame_header_bytes + String.length (encode_snapshot_rows rows)

(* Greedy split by per-row encodes. A row encoded alone is never
   smaller than inside the framed array (no cross-row transit cache), so
   the estimate stays conservative and packing costs O(n) instead of
   re-encoding prefixes in a binary search. A single row that does not
   fit can never fit — fail fast. *)
let split_snapshot_rows_by_max_bytes (rows : Wire.t list) max_bytes
    : Wire.t list list =
  let emit batch batches =
    match batch with
    | [] -> batches
    | _ -> List.rev batch :: batches
  in
  let row_size (r : Wire.t) = snapshot_rows_byte_length [ r ] in
  let rec loop remaining batches batch batch_size =
    match remaining with
    | [] -> List.rev (emit batch batches)
    | row :: rest ->
        let size = row_size row in
        if batch_size + size <= max_bytes then
          loop rest batches (row :: batch) (batch_size + size)
        else if batch <> [] then
          loop remaining (emit batch batches) [] 0
        else
          Sync_util.fail_fast "db-sync/snapshot-row-too-large"
            (Wire.Map
               [ Wire.Keyword "max-bytes", Wire.Int max_bytes
               ; Wire.Keyword "row-size", Wire.Int size
               ; Wire.Keyword "addr"
               , (match row with Wire.Array (a :: _) -> a | _ -> row) ])
  in
  loop rows [] [] 0

(* frame-bytes — 4-byte big-endian length header + payload *)
let frame_bytes (data : string) : string =
  let len = String.length data in
  let out = Bytes.create (4 + len) in
  Bytes.set out 0 (Char.chr ((len lsr 24) land 0xff));
  Bytes.set out 1 (Char.chr ((len lsr 16) land 0xff));
  Bytes.set out 2 (Char.chr ((len lsr 8) land 0xff));
  Bytes.set out 3 (Char.chr (len land 0xff));
  Bytes.blit_string data 0 out 4 len;
  Bytes.unsafe_to_string out

(* <snapshot-upload-body — frame + gzip when supported *)
let snapshot_upload_body (rows : Wire.t list)
    : (string * string option) Db_worker_effect.t =
  let frame = frame_bytes (encode_snapshot_rows rows) in
  if Compression.supported () then
    Compression.gzip_encode frame >>= fun encoded ->
    Db_worker_effect.pure (encoded, Some snapshot_content_encoding)
  else Db_worker_effect.pure (frame, None)

let snapshot_upload_endpoint base graph_id =
  Printf.sprintf "%s/sync/%s/snapshot/upload" base graph_id

let post_snapshot url headers body =
  Sync_util.fetch_json url ~meth:"POST" ~headers ~body
    ~response_schema:"sync/snapshot-upload" ()
  >>= fun response ->
  if Wire.get "ok" response = Some (Wire.Bool true) then Db_worker_effect.pure ()
  else Db_worker_effect.error (Failure "Snapshot upload was not accepted")

let confirms_snapshot_publication endpoint receipt =
  Db_worker_effect.catch
    (Sync_util.fetch_json (endpoint ^ "?receipt=" ^ receipt) ())
    (fun _ -> Db_worker_effect.pure Wire.Nil)
  >>= fun response ->
  Db_worker_effect.pure (Wire.get "receipt" response = Some (Wire.String receipt))

(* An empty continuation can be retried from the receipt and checksum alone.
   Only the preceding requests write snapshot rows. *)
let finalize_snapshot_upload endpoint ~checksum ~receipt =
  let url = Printf.sprintf "%s?reset=false&finished=true&checksum=%s&receipt=%s"
      endpoint (Sync_transport.uri_encode checksum) receipt
  in
  Db_worker_effect.catch
    (post_snapshot url [ "content-type", snapshot_content_type ]
       (frame_bytes (encode_snapshot_rows [])))
    (fun error ->
       confirms_snapshot_publication endpoint receipt >>= fun confirmed ->
       if confirmed then Db_worker_effect.pure () else Db_worker_effect.error error)

(* <upload-snapshot-rows-batches! *)
let upload_snapshot_rows_batches (rows_batches : Wire.t list list) ~endpoint ~first_batch ~receipt ~attempt
    ~(auth_fetch : string -> (string * string) list -> string ->
        unit Db_worker_effect.t) : unit Db_worker_effect.t =
  let remaining = ref rows_batches in
  let first_request = ref first_batch in
  let done_task, done_resolver = Db_worker_effect.wait () in
  (* flat step driver — see stream_snapshot_row_batches *)
  let rec step () : unit =
    match !remaining with
    | [] -> Db_worker_effect.wakeup done_resolver ()
    | batch :: rest ->
        let upload_url = Printf.sprintf "%s?reset=%b&finished=false&receipt=%s" endpoint !first_request receipt in
        let upload_url = if !first_request then upload_url ^ "&attempt=" ^ string_of_int attempt else upload_url in
        Db_worker_effect.on_any
          (snapshot_upload_body batch
           >>= fun (body, encoding) ->
           let headers =
             ("content-type", snapshot_content_type)
             :: (match encoding with
                 | Some e -> [ ("content-encoding", e) ]
                 | None -> [])
           in
           auth_fetch upload_url headers body)
          (fun () ->
             remaining := rest;
             first_request := false;
             step ())
          (fun e -> Db_worker_effect.reject done_resolver e)
  in
  step ();
  done_task

(* <prepare-upload-temp-sqlite! *)
let prepare_upload_temp_sqlite repo graph_id (source_conn : conn)
    ~(aes_key : Wire.t) ~(update_progress : Wire.t -> unit)
    : (Sqlite.db * conn) Db_worker_effect.t =
  let source_db = Conn.db source_conn in
  let schema = Datascript.schema source_db in
  Sync_temp_sqlite.create_temp_sqlite_conn graph_id schema [] >>= fun (db, conn) ->
  let datoms_seq () =
    datoms source_db Eavt ()
    |> Seq.filter (fun (d : datom) -> not (snapshot_local_only_attr d.a))
  in
  let total, large_title_eids =
    Seq.fold_left
      (fun (count, eids) (d : datom) ->
         count + 1,
         if Sync_large_title.large_title_datom d then d.e :: eids else eids)
      (0, []) (datoms_seq ())
  in
  Sync_large_title.process_upload_datoms_in_batches (datoms_seq ())
    ~total
    ~batch_size:upload_prepare_datoms_batch_size
    ~process_batch:
      (fun batch ->
         Sync_large_title.offload_large_titles_in_datoms_batch repo
           graph_id batch ~aes_key
           ~upload_fn:
             (fun ~repo ~graph_id ~title ~aes_key ->
                Sync_large_title.upload_large_title ~repo ~graph_id ~title
                  ~aes_key
                  ~http_base:(Option.value (http_base ()) ~default:"")
                  ~auth_headers:(Sync_auth.auth_headers ()))
           ~offloaded_title_eids:large_title_eids ()
         >>= fun datoms' ->
         let kept, dropped = drop_oversized_upload_datoms datoms' in
         (match dropped with
          | [] -> ()
          | _ ->
              Worker_log.warn "db-sync/drop-oversized-upload-datoms"
                [ ("repo", repo)
                ; ("count", string_of_int (List.length dropped))
                ; ("max-bytes"
                  , string_of_int
                      (List.fold_left
                         (fun acc (_, _, b) -> max acc b)
                         0 dropped)) ]);
         (match aes_key with
          | Wire.Nil -> Db_worker_effect.pure (List.map Ds_wire.transit_of_datom kept)
          | _ ->
              Sync_deps.require "encrypt_datoms" Sync_deps.encrypt_datoms
                aes_key
                (List.map Ds_wire.transit_of_datom kept))
         >>= fun encrypted ->
         (* cljs (mapv datom->tx encrypted-datoms): no drop — every item
            yields [:db/add e a v]; fields that can't be read destructure
            to nil like cljs *)
         let tx_data =
           List.map
             (fun w ->
                match
                  (try Some (Ds_wire.datom_of_transit w) with _ -> None)
                with
                | Some (d : datom) ->
                    Wire.Array
                      [ Wire.Keyword "db/add"; Wire.Int d.e
                      ; Wire.Keyword d.a; Ds_wire.transit_of_value d.v ]
                | None ->
                    Wire.Array
                      [ Wire.Keyword "db/add"
                      ; Option.value (Wire.get "e" w) ~default:Wire.Nil
                      ; Option.value (Wire.get "a" w) ~default:Wire.Nil
                      ; Option.value (Wire.get "v" w) ~default:Wire.Nil ])
             encrypted
         in
         ignore
           (Db_transact.transact conn tx_data [ ("initial-db?", Bool true) ]);
         Db_worker_effect.pure ())
    ~progress:
      (fun processed total ->
         update_progress
           (Wire.Map
              [ Wire.Keyword "sub-type", Wire.Keyword "upload-progress"
              ; Wire.Keyword "message"
              , Wire.String
                  (match aes_key with
                   | Wire.Nil ->
                       Printf.sprintf "Preparing %d/%d" processed total
                   | _ ->
                       Printf.sprintf "Encrypting %d/%d" processed total) ]))
  >>= fun () -> Db_worker_effect.pure (db, conn)

let remember_snapshot_title_objects (source : conn) (snapshot : db) =
  let source_db = Conn.db source in
  let tx =
    Sync_large_title.large_title_object_datoms snapshot
    |> Seq.filter_map (fun (object_datom : datom) ->
        match
          Db_sync_checksum.block_uuid_str snapshot object_datom.e,
          Db_sync_checksum.block_uuid_str source_db object_datom.e,
          Db_sync_checksum.first_datom_v source_db object_datom.e "block/title",
          Sync_large_title.value_attr object_datom.v "title-checksum"
        with
        | Some expected, Some current, Some (String title), Some (String digest)
          when expected = current && Db_sync_checksum.title_checksum title = digest ->
            Some (Add (Entity_id object_datom.e, object_datom.a, object_datom.v))
        | _ -> None)
    |> List.of_seq
  in
  if tx <> [] then
    ignore
      (Datascript.transact_conn source tx
         ~tx_meta:[ "rtc-tx?", Bool true; "persist-op?", Bool false ])

(* cljs normalize-graph-e2ee? : (if (nil? g) true (true? g)) *)
let normalize_graph_e2ee (v : Wire.t) : bool =
  match v with Wire.Nil -> true | Wire.Bool true -> true | _ -> false

let graph_id_uuid repo graph_id =
  if graph_id = "" then
    Sync_util.fail_fast "db-sync/missing-field"
      (Wire.Map
         [ Wire.Keyword "repo", Wire.String repo
         ; Wire.Keyword "field", Wire.Keyword "graph-id" ]);
  if Sync_state.uuid_string graph_id then graph_id
  else
    Sync_util.fail_fast "db-sync/invalid-field"
      (Wire.Map
         [ Wire.Keyword "repo", Wire.String repo
         ; Wire.Keyword "field", Wire.Keyword "graph-id"
         ; Wire.Keyword "value", Wire.String graph_id ])

let set_graph_sync_metadata repo graph_id graph_e2ee =
  match Worker_state.datascript_conn repo with
  | None -> ()
  | Some display_conn ->
      let metadata =
        List.map
          (fun (ident, value) ->
            Wire.kw_map [ "db/ident", Wire.Keyword ident; "kv/value", value ])
          [ "logseq.kv/graph-uuid", Wire.Uuid (graph_id_uuid repo graph_id)
          ; "logseq.kv/graph-remote?", Wire.Bool true
          ; "logseq.kv/graph-rtc-e2ee?", Wire.Bool graph_e2ee ]
      in
      let write conn =
        ignore (Db_transact.transact conn metadata
            [ "persist-op?", Bool false; "skip-validate-db?", Bool true ])
      in
      (* A new cloud graph can already have a confirmed connection. The
         display will be rebuilt from it when sync applies or confirms changes.
         These KV rows are independent of pending schema and content changes. *)
      Option.iter write (Sync_state.server_conn repo);
      write display_conn

let ensure_client_graph_uuid repo graph_id =
  if graph_id <> "" then begin
    Sync_client_op.update_graph_uuid repo (Some graph_id);
    match Sync_util.auth_user_uuid () with
    | Some user -> Sync_client_op.update_sync_user repo user
    | None -> ()
  end

let persist_upload_graph_identity repo ~mode graph_id graph_e2ee =
  let graph_id = Unicode.trim graph_id in
  if graph_id = "" then
    Sync_util.fail_fast "db-sync/missing-field"
      (Wire.Map
         [ Wire.Keyword "repo", Wire.String repo
         ; Wire.Keyword "field", Wire.Keyword "graph-id" ]);
  let write () = set_graph_sync_metadata repo graph_id graph_e2ee in
  (match mode, Worker_state.sqlite_conn repo with
   | Some _, Some db -> Sync_journal_store.with_durable_write db write
   | _ -> write ());
  (match mode with
   | Some Sync_client_op.Snapshot ->
       (* Captured edits already reside in the base to be staged. *)
       Sync_client_op.begin_snapshot_staging repo ~graph_id
         (Sync_client_op.get_pending_local_tx_ids repo ());
       Sync_replay.split_off_server_if_remote ~unapply_pending:false repo;
       ensure_client_graph_uuid repo graph_id
   | Some Empty_graph ->
       Sync_replay.split_off_server_if_remote repo;
       Sync_client_op.finish_empty_graph_creation repo ~graph_id
   | None ->
       Sync_replay.split_off_server_if_remote ~unapply_pending:false repo;
       ensure_client_graph_uuid repo graph_id);
  Wire.Map
      [ Wire.Keyword "graph-id", Wire.String graph_id
      ; Wire.Keyword "graph-e2ee?", Wire.Bool graph_e2ee ]

let creation_owner () = Sync_auth.get_user_uuid (Sync_util.auth_token ())

let graph_id_from_creation ~mode ~owner ~creation_id =
  let prefix = match mode with
    | Sync_client_op.Snapshot -> "logseq/initial-snapshot:"
    | Empty_graph -> "logseq/empty-graph:"
  in
  Crypto.sha256_hex (prefix ^ owner ^ ":" ^ creation_id)
  >>= fun hash ->
  Db_worker_effect.pure
    (Printf.sprintf "%s-%s-8%s-a%s-%s"
       (String.sub hash 0 8) (String.sub hash 8 4) (String.sub hash 13 3)
       (String.sub hash 17 3) (String.sub hash 20 12))

let check_graph_creation base (reservation : Sync_client_op.graph_creation) =
  if not (http_base () = Some base && reservation.base = base
          && creation_owner () = Some reservation.owner) then
    failwith "Graph creation belongs to another server or account"

(* <create-remote-graph-aux! *)
let create_remote_graph_aux repo ~graph_e2ee ~graph_ready_for_use ~reservation
    : Wire.t Db_worker_effect.t =
  let source = Worker_state.datascript_conn repo in
  let ops = Sync_state.client_ops_conn_opt repo in
  match (http_base (), strip_db_version_prefix repo) with
  | Some base, graph_name when base <> "" && graph_name <> "" ->
      Sync_util.require_auth_token
        (Wire.Map
           [ Wire.Keyword "repo", Wire.String repo
           ; Wire.Keyword "field", Wire.Keyword "auth-token" ]);
      (if graph_e2ee then
         Sync_deps.require "ensure_user_rsa_keys"
           Sync_deps.ensure_user_rsa_keys
           (Wire.kw_map [ "ensure-server?", Wire.Bool true ])
         >>= fun _ -> Db_worker_effect.pure ()
       else Db_worker_effect.pure ())
      >>= fun () ->
      let check_target () =
        Option.iter (fun (_graph_id, scope) ->
            check_graph_creation base scope;
            if not (Option.equal ( == ) source (Worker_state.datascript_conn repo))
               || not (Option.equal ( == ) ops (Sync_state.client_ops_conn_opt repo)) then
              failwith "Graph changed while creating the sync target") reservation
      in
      Sync_state.with_graph_access check_target;
      let schema_version =
        match Worker_state.datascript_conn repo with
        | Some conn -> (
            match Ldb.get_graph_schema_version (Conn.db conn) with
            | Some v -> (
                match v with
                | Map kvs ->
                    (match List.assoc_opt (Keyword "major") kvs with
                     | Some (Int64 n) -> Int64.to_string n
                     | Some (Float f) -> string_of_int (int_of_float f)
                     | _ -> "")
                | Int64 n -> Int64.to_string n
                | _ -> "")
            | None -> "")
        | None -> ""
      in
      let body =
        match
          Sync_util.coerce_http_request "graphs/create"
            (Wire.Map
               ([ Wire.Keyword "graph-name", Wire.String graph_name
               ; Wire.Keyword "schema-version", Wire.String schema_version
               ; Wire.Keyword "graph-e2ee?", Wire.Bool graph_e2ee
               ; Wire.Keyword "graph-ready-for-use?"
               , Wire.Bool graph_ready_for_use ]
                @ Option.fold ~none:[] ~some:(fun (_, scope) ->
                      [ Wire.Keyword "creation-id", Wire.String scope.Sync_client_op.creation_id ])
                    reservation))
        with
        | Some b -> b
        | None ->
            Sync_util.fail_fast "db-sync/invalid-field"
              (Wire.Map
                 [ Wire.Keyword "repo", Wire.String repo
                 ; Wire.Keyword "field", Wire.Keyword "create-graph-body" ])
      in
      Sync_util.fetch_json (base ^ "/graphs") ~meth:"POST"
        ~headers:[ ("content-type", "application/json") ]
        ~body:(Json_codec.encode body)
        ~response_schema:"graphs/create" ()
      >>= fun result ->
      let graph_id =
        match Wire.get "graph-id" result with
        | Some (Wire.String s) -> s
        | _ -> ""
      in
      if graph_id = "" then
        Sync_util.fail_fast "db-sync/missing-field"
          (Wire.Map
             [ Wire.Keyword "repo", Wire.String repo
             ; Wire.Keyword "field", Wire.Keyword "graph-id"
             ; Wire.Keyword "op", Wire.Keyword "create-graph" ]);
      (* cljs (normalize-graph-e2ee? (if (contains? result :graph-e2ee?)
          (:graph-e2ee? result) graph-e2ee?)): a present-but-nil response
          key normalizes to true, a missing key keeps the request value *)
      let graph_e2ee' =
        normalize_graph_e2ee
          (match Wire.get "graph-e2ee?" result with
           | Some v -> v
           | None -> Wire.Bool graph_e2ee)
      in
      Db_worker_effect.pure
        (Sync_state.with_graph_access (fun () ->
             check_target ();
             Option.iter (fun (expected, _) ->
                 if graph_id <> expected || graph_e2ee' <> graph_e2ee
                    || Wire.get "graph-ready-for-use?" result <> Some (Wire.Bool graph_ready_for_use) then
                   failwith "Server returned a different graph reservation") reservation;
             let mode = Option.map (fun (_, scope) -> scope.Sync_client_op.mode) reservation in
             persist_upload_graph_identity repo ~mode graph_id graph_e2ee'))
  | _ ->
      Sync_util.fail_fast "db-sync/missing-field"
        (Wire.Map
           [ Wire.Keyword "repo", Wire.String repo
           ; Wire.Keyword "field", Wire.Keyword "http-base" ])

type remote_graph_access =
  | Remote_accessible
  | Remote_deleted
  | Remote_access_unknown

let remote_graph_access graph_id : remote_graph_access Db_worker_effect.t =
  match http_base () with
  | Some base when base <> "" && graph_id <> "" ->
      (try
         Sync_util.require_auth_token
           (Wire.Map [ (Wire.Keyword "op", Wire.Keyword "graph-access") ]);
         Db_worker_effect.catch
           (Sync_util.fetch_json
              (base ^ "/graphs/" ^ Sync_transport.uri_encode graph_id ^ "/access")
              ~response_schema:"graphs/access" ()
            >>= fun _ -> Db_worker_effect.pure Remote_accessible)
           (fun error ->
             if Wire.get "status" (Sync_util.ex_data error) = Some (Wire.Int 410) then
               Db_worker_effect.pure Remote_deleted
             else
               Db_worker_effect.pure Remote_access_unknown)
       with error -> Db_worker_effect.error error)
  | _ -> Db_worker_effect.pure Remote_access_unknown

let list_remote_graphs () : Wire.t list Db_worker_effect.t =
  match http_base () with
  | Some base when base <> "" ->
      Sync_util.require_auth_token
        (Wire.Map [ (Wire.Keyword "op", Wire.Keyword "list-remote-graphs") ]);
      Sync_util.fetch_json (base ^ "/graphs") ~response_schema:"graphs/list" ()
      >>= fun resp ->
      (match Wire.get "user-rsa-keys-exists?" resp with
        | Some (Wire.Bool false) -> (
            match !Sync_deps.ensure_user_rsa_keys with
            | Some ensure ->
                Db_worker_effect.catch
                  (ensure
                     (Wire.kw_map
                        [ "ensure-server?", Wire.Bool true
                        ; "server-rsa-keys-exists?", Wire.Bool false ])
                   >>= fun _ -> Db_worker_effect.pure ())
                  (fun error ->
                    Worker_log.error "db-sync/ensure-user-rsa-keys-failed"
                      [ "error", Printexc.to_string error
                      ; "reason", "server-rsa-keys-missing" ];
                    Db_worker_effect.pure ())
            | None -> Db_worker_effect.pure ())
        | _ -> Db_worker_effect.pure ())
      >>= fun () ->
      (match Wire.get "graphs" resp with
       | Some (Wire.Array gs) | Some (Wire.List gs) ->
           Db_worker_effect.pure gs
       | _ -> Db_worker_effect.pure [])
  | _ -> Db_worker_effect.pure []

let graph_name_of (g : Wire.t) : string option =
  match Wire.get "graph-name" g with
  | Some (Wire.String s) -> Some s
  | _ -> None

let remote_listed_graph_id (g : Wire.t) : string option =
  match Wire.get "graph-id" g with
  | Some (Wire.String id) -> Some id
  | _ -> (match Wire.get "graph-uuid" g with
          | Some (Wire.String id) -> Some id
          | _ -> None)

(* A snapshot publication is created by this account and has not yet opened a
   journal, so its absence from the account-scoped list is authoritative even
   on servers that predate the deletion tombstone endpoint. The 410 probe
   remains the fallback for a publication restored without its sync owner. *)
let snapshot_upload_target_deleted repo graph_id =
  let same_owner =
    match Sync_client_op.get_sync_user repo, Sync_util.auth_user_uuid () with
    | Some publication_owner, Some auth_owner -> publication_owner = auth_owner
    | _ -> false
  in
  (if not same_owner then Db_worker_effect.pure false
   else
     Db_worker_effect.catch
       (list_remote_graphs () >>= fun graphs ->
        Db_worker_effect.pure
          (not (List.exists (fun graph -> remote_listed_graph_id graph = Some graph_id) graphs)))
       (fun _ -> Db_worker_effect.pure false))
  >>= fun absent ->
  if absent then Db_worker_effect.pure true
  else
    Db_worker_effect.catch
      (remote_graph_access graph_id)
      (fun _ -> Db_worker_effect.pure Remote_access_unknown)
    >>= fun access ->
    Db_worker_effect.pure (access = Remote_deleted)

let abandoned_snapshot_publications = Hashtbl.create 1

let snapshot_publication_abandoned repo graph_id =
  Hashtbl.find_opt abandoned_snapshot_publications repo = Some graph_id

let discard_deleted_snapshot_publication repo graph_id =
  Sync_state.with_graph_access (fun () ->
      ignore (Sync_replay.collapse_remote_projection_to_local repo);
      if Sync_client_op.discard_deleted_snapshot_publication repo ~graph_id then
        Hashtbl.replace abandoned_snapshot_publications repo graph_id)

let resume_snapshot_finalization repo ~graph_id ~is_current =
  let pending, ops, base_conn = Sync_state.with_graph_access (fun () ->
      Sync_client_op.snapshot_publication repo, Sync_state.client_ops_conn_opt repo,
      Sync_state.confirmed_conn repo)
  in
  match pending, http_base () with
  | None, _ -> Db_worker_effect.pure true
  | Some { graph_id = target; phase = Finalizing pending }, Some base when target = graph_id ->
      let receipt = pending.receipt in
      let endpoint = snapshot_upload_endpoint base graph_id in
      let current () =
        is_current ()
        && Option.equal ( == ) ops (Sync_state.client_ops_conn_opt repo)
        && Option.equal ( == ) base_conn (Sync_state.confirmed_conn repo)
        && Option.for_all
             (fun db -> Sync_journal_store.checkpoint db ~graph_id ~generation:receipt = Some 0)
             (Worker_state.sqlite_conn repo)
      in
      (if not (Sync_state.with_graph_access current) then Db_worker_effect.pure (false, None)
       else match pending.checksum with
       | Some checksum ->
           Db_worker_effect.catch
             (finalize_snapshot_upload endpoint ~receipt ~checksum
              >>= fun () -> Db_worker_effect.pure (true, None))
             (fun error -> Db_worker_effect.pure (false, Some error))
       | None ->
           confirms_snapshot_publication endpoint receipt
           >>= fun confirmed -> Db_worker_effect.pure (confirmed, None))
      >>= fun (confirmed, failure) ->
      let rejected = match Option.bind failure (fun error -> Wire.get "status" (Sync_util.ex_data error)) with
        | Some (Wire.Int status) -> status = 403 || status = 404 || status = 410
        | _ -> false
      in
      (if confirmed || not rejected then Db_worker_effect.pure ()
       else
         snapshot_upload_target_deleted repo graph_id >>= fun deleted ->
         if deleted then discard_deleted_snapshot_publication repo graph_id;
         Db_worker_effect.pure ())
      >>= fun () ->
      Sync_state.with_graph_access (fun () ->
          if confirmed && current () then begin
            Sync_client_op.complete_snapshot_publication repo ~graph_id ~receipt;
            Db_worker_effect.pure (Sync_client_op.snapshot_publication repo = None)
          end
          else Db_worker_effect.pure false)
  | _ -> Db_worker_effect.pure false

let remote_graph_already_exists repo graph_name =
  Sync_util.ex_info
    "remote graph already exists; delete it before uploading again"
    [ Wire.Keyword "code", Wire.Keyword "db-sync/graph-already-exists"
    ; Wire.Keyword "repo", Wire.String repo
    ; Wire.Keyword "graph-id", Wire.Nil
    ; Wire.Keyword "graph-name", Wire.String graph_name ]

let check_remote_graph_name repo =
  let target_graph_name = strip_db_version_prefix repo in
  if target_graph_name = "" then
    Sync_util.fail_fast "db-sync/missing-field"
      (Wire.Map
         [ Wire.Keyword "repo", Wire.String repo
         ; Wire.Keyword "field", Wire.Keyword "graph-name" ]);
  list_remote_graphs () >>= fun remote_graphs ->
  let matching =
    List.filter
      (fun g -> graph_name_of g = Some target_graph_name)
      remote_graphs
  in
  match List.length matching with
  | n when n > 1 ->
      Sync_util.fail_fast "db-sync/ambiguous-graph-match"
        (Wire.Map
           [ Wire.Keyword "repo", Wire.String repo
           ; Wire.Keyword "graph-name", Wire.String target_graph_name
           ; Wire.Keyword "match-count", Wire.Int n ])
  | 1 ->
      (* cljs calls (fail-upload-graph-already-exists! repo {:graph-name
          target-graph-name}) — :graph-id destructures to nil *)
      Db_worker_effect.error (remote_graph_already_exists repo target_graph_name)
  | _ -> Db_worker_effect.pure ()

let create_unpublished_graph repo ~graph_e2ee =
  check_remote_graph_name repo >>= fun () ->
  Sync_deps.require "preflight_upload_e2ee" Sync_deps.preflight_upload_e2ee repo graph_e2ee
  >>= fun () -> create_remote_graph_aux repo ~graph_e2ee ~graph_ready_for_use:false ~reservation:None

let update_upload_progress payload =
  Sync_log_and_state.add_rtc_log "rtc.log/upload" payload

let stored_graph_e2ee conn =
  match Ldb.get_graph_rtc_e2ee (Conn.db conn) with
  | None | Some (Bool true) -> true
  | Some _ -> false

let stage_snapshot repo ~base ~graph_id =
  let source_conn = Option.get (Sync_state.confirmed_conn repo) in
  let ops = Sync_state.client_ops_conn repo in
  let check_graph () =
    if not (Option.equal ( == ) (Sync_state.confirmed_conn repo) (Some source_conn))
       || not (Option.equal ( == ) (Some ops) (Sync_state.client_ops_conn_opt repo)) then
      failwith "Graph changed while preparing its snapshot"
  in
  let graph_e2ee = stored_graph_e2ee source_conn in
  (if graph_e2ee then
     Sync_deps.require "ensure_graph_aes_key"
       Sync_deps.ensure_graph_aes_key repo None
   else Db_worker_effect.pure Wire.Nil)
  >>= fun aes_key ->
  (match aes_key with
   | Wire.Nil when graph_e2ee ->
       Sync_util.fail_fast "db-sync/missing-field"
         (Wire.Map
            [ Wire.Keyword "repo", Wire.String repo
            ; Wire.Keyword "field", Wire.Keyword "aes-key" ])
   | _ -> Db_worker_effect.pure ())
  >>= fun () ->
  Sync_state.with_graph_access check_graph;
  update_upload_progress
    (Wire.Map
       [ Wire.Keyword "sub-type", Wire.Keyword "upload-progress"
       ; Wire.Keyword "message"
       , Wire.String (if graph_e2ee then "Encrypting..." else "Preparing...") ]);
  let temp_db_ref = ref None in
  Db_worker_effect.finally
    (prepare_upload_temp_sqlite repo graph_id source_conn ~aes_key
       ~update_progress:update_upload_progress
     >>= fun (temp_db, snapshot_conn) ->
     temp_db_ref := Some temp_db;
     let snapshot = Conn.db snapshot_conn in
     let snapshot_checksum = Db_sync_checksum.recompute_checksum snapshot in
     let endpoint = snapshot_upload_endpoint base graph_id in
     let receipt = Uuid_gen.uuid () in
     let attempt = Sync_state.with_graph_access (fun () ->
         check_graph ();
         Sync_client_op.next_snapshot_attempt repo ~graph_id)
     in
     let total_rows = count_kvs_rows temp_db in
     let last_addr = ref (-1) in
     let first_batch = ref true in
     let loaded = ref 0 in
     let done_task, done_resolver = Db_worker_effect.wait () in
     (* flat step driver — see stream_snapshot_row_batches *)
     let rec step () : unit =
       let rows =
         fetch_kvs_rows temp_db !last_addr upload_kvs_batch_size
       in
       match rows with
       | [] -> Db_worker_effect.wakeup done_resolver ()
       | _ ->
           let max_addr =
             List.fold_left
               (fun acc (a, _, _) -> max acc a)
               !last_addr rows
           in
           let rows' = List.map row_to_wire rows in
           loaded := !loaded + List.length rows';
           let row_batches =
             split_snapshot_rows_by_max_bytes rows'
               snapshot_upload_max_bytes
           in
           Db_worker_effect.on_any
             (upload_snapshot_rows_batches row_batches ~endpoint
                ~first_batch:!first_batch ~receipt ~attempt
                ~auth_fetch:(fun url headers body ->
                  Sync_state.with_graph_access (fun () ->
                      check_graph ();
                      post_snapshot url headers body)))
             (fun () ->
                update_upload_progress
                  (Wire.Map
                     [ Wire.Keyword "sub-type"
                     , Wire.Keyword "upload-progress"
                     ; Wire.Keyword "message"
                     , Wire.String
                         (Printf.sprintf "Uploading %d/%d" !loaded
                            total_rows) ]);
                last_addr := max_addr;
                first_batch := false;
                step ())
             (fun e -> Db_worker_effect.reject done_resolver e)
     in
     step ();
     done_task >>= fun () ->
     if !first_batch then failwith "The snapshot has no stored rows";
     Sync_state.with_graph_access (fun () ->
         check_graph ();
         remember_snapshot_title_objects source_conn snapshot;
         Option.iter
           (fun db -> Sync_journal_store.write_durable_checkpoint db
               ~graph_id ~generation:receipt ~t:0)
           (Worker_state.sqlite_conn repo);
         Sync_client_op.begin_snapshot_publication repo ~graph_id ~attempt ~receipt
           ~checksum:snapshot_checksum ~covered_tx:(Conn.db source_conn).max_tx);
     finalize_snapshot_upload endpoint ~checksum:snapshot_checksum ~receipt
     >>= fun () ->
     Sync_state.with_graph_access (fun () ->
         check_graph ();
         Sync_client_op.complete_snapshot_publication repo ~graph_id ~receipt);
     update_upload_progress
       (Wire.Map
          [ Wire.Keyword "sub-type", Wire.Keyword "upload-completed"
          ; Wire.Keyword "message", Wire.String "Graph upload finished!" ]);
     Db_worker_effect.pure (Wire.Map [ Wire.Keyword "graph-id", Wire.String graph_id ]))
    (fun () ->
       match !temp_db_ref with
       | Some db -> Sync_temp_sqlite.cleanup_temp_sqlite graph_id db
       | None -> Db_worker_effect.pure ())

let stage_snapshot_recovering_deleted_target repo ~base ~graph_id =
  Db_worker_effect.catch
    (stage_snapshot repo ~base ~graph_id)
    (fun error ->
       match Wire.get "status" (Sync_util.ex_data error) with
       | Some (Wire.Int status) when status = 403 || status = 404 || status = 410 ->
           snapshot_upload_target_deleted repo graph_id >>= fun deleted ->
           if deleted then discard_deleted_snapshot_publication repo graph_id;
           Db_worker_effect.error error
       | _ -> Db_worker_effect.error error)

let resume_graph_creation repo ~base ~graph_id (creation : Sync_client_op.graph_creation) =
  check_graph_creation base creation;
  Db_worker_effect.catch
    (create_remote_graph_aux repo ~graph_e2ee:creation.e2ee
       ~graph_ready_for_use:(creation.mode = Empty_graph) ~reservation:(Some (graph_id, creation)))
    (fun error ->
       let data = Sync_util.ex_data error in
       match Option.bind (Wire.get "body" data) (Wire.get "error") with
       | Some (Wire.String "graph reservation retired") when Wire.get "status" data = Some (Wire.Int 410) ->
           (* Only a new explicit request may create a replacement graph. *)
           Sync_state.with_graph_access (fun () ->
               check_graph_creation base creation;
               if Sync_state.has_client_ops_conn repo && Sync_util.get_graph_id repo = None then
                 Sync_client_op.discard_retired_creation repo ~graph_id);
           Db_worker_effect.error error
       | Some (Wire.String "duplicate graph name") ->
           Db_worker_effect.error (remote_graph_already_exists repo (strip_db_version_prefix repo))
       | _ -> Db_worker_effect.error error)
  >>= fun result ->
  match creation.mode with
  | Snapshot -> stage_snapshot_recovering_deleted_target repo ~base ~graph_id
  | Empty_graph -> Db_worker_effect.pure result

let reserve_graph_creation repo ~base ~mode ~e2ee conn =
  let original_owner = creation_owner () in
  check_remote_graph_name repo >>= fun () ->
  if creation_owner () <> original_owner then
    failwith "Account changed while checking the graph name";
  Sync_deps.require "preflight_upload_e2ee" Sync_deps.preflight_upload_e2ee repo e2ee
  >>= fun () ->
  let owner = match original_owner with
    | Some owner -> owner
    | None -> Sync_util.fail_fast "db-sync/missing-field" (Wire.kw_map [ "field", Wire.String "user-id" ])
  in
  let creation_id =
    let hex = Buffer.create 32 in
    String.iter (fun byte -> Printf.bprintf hex "%02x" (Char.code byte)) (Crypto.random_bytes 16);
    Buffer.contents hex
  in
  let creation : Sync_client_op.graph_creation = { creation_id; base; owner; e2ee; mode } in
  graph_id_from_creation ~mode ~owner ~creation_id >>= fun graph_id ->
  Sync_state.with_graph_access (fun () ->
      check_graph_creation base creation;
      if not (Option.equal ( == ) conn (Worker_state.datascript_conn repo)) then
        failwith "Graph changed before reserving the sync target";
      if Sync_util.get_graph_id repo <> None || Option.exists (( <> ) 0) (Sync_client_op.get_local_tx repo) then
        failwith "The local graph already has a sync identity or journal";
      Sync_client_op.reserve_graph_creation repo ~graph_id creation);
  resume_graph_creation repo ~base ~graph_id creation

(* Explicit setup and RTC reconnect share an active request for the graph. *)
let active_graph_setups = Hashtbl.create 1

let run_graph_setup repo ~mode ~requested_e2ee ~start : Wire.t Db_worker_effect.t =
  Sync_state.with_graph_access (fun () ->
      let different_setup () =
        Db_worker_effect.error (Failure "Graph setup has a different creation mode")
      in
      let conflicts actual =
        Option.exists (fun expected -> actual <> Some expected) requested_e2ee
      in
      let different_encryption () =
        Db_worker_effect.error (Failure "Graph setup has a different encryption setting")
      in
      match Hashtbl.find_opt active_graph_setups repo with
      | Some (active_mode, _, _) when active_mode <> mode -> different_setup ()
      | Some (_, e2ee, task) -> if conflicts e2ee then different_encryption () else task
      | None ->
          let publication = Sync_client_op.snapshot_publication repo in
          let e2ee =
            match publication with
            | Some { phase = Creating creation; _ } -> Some creation.e2ee
            | Some { phase = Staging _ | Finalizing _; _ } ->
                Option.map stored_graph_e2ee (Sync_state.confirmed_conn repo)
            | None ->
                (match requested_e2ee with
                 | Some _ -> requested_e2ee
                 | None -> Option.map stored_graph_e2ee (Worker_state.datascript_conn repo))
          in
          if conflicts e2ee then different_encryption ()
          else (
            let task, resolver = Db_worker_effect.wait () in
            Hashtbl.add active_graph_setups repo (mode, e2ee, task);
            let finish respond result =
              Sync_state.with_graph_access (fun () ->
                  Hashtbl.remove active_graph_setups repo;
                  respond resolver result)
            in
            Db_worker_effect.on_any
              (Db_worker_effect.pure () >>= fun () ->
               match http_base () with
               | (None | Some "") as base ->
                   Db_worker_effect.error
                     (Sync_util.ex_info "db-sync missing base"
                        [ Wire.Keyword "repo", Wire.String repo
                        ; Wire.Keyword "base",
                          Option.fold ~none:Wire.Nil ~some:(fun url -> Wire.String url) base ])
               | Some base ->
                   (match publication with
                    | Some { graph_id; phase = Creating creation } when creation.mode = mode ->
                        resume_graph_creation repo ~base ~graph_id creation
                    | Some { graph_id; phase = Staging _ } when mode = Snapshot ->
                        stage_snapshot_recovering_deleted_target repo ~base ~graph_id
                    | Some { graph_id; phase = Finalizing _ } when mode = Snapshot ->
                        resume_snapshot_finalization repo ~graph_id ~is_current:(fun () -> true)
                        >>= fun ready ->
                        if ready then Db_worker_effect.pure (Wire.kw_map [ "graph-id", Wire.String graph_id ])
                        else Db_worker_effect.error (Failure "Snapshot publication is still pending")
                    | Some _ -> different_setup ()
                    | None -> start base e2ee))
              (finish Db_worker_effect.wakeup)
              (fun error ->
                Fun.protect
                  ~finally:(fun () -> finish Db_worker_effect.reject error)
                  (fun () ->
                    if mode = Snapshot then
                      update_upload_progress
                        (Wire.kw_map
                           [ "sub-type", Wire.Keyword "upload-completed"
                           ; "message", Wire.String "Graph upload failed" ])));
            task))

let upload_graph ?graph_e2ee repo =
  run_graph_setup repo ~mode:Snapshot ~requested_e2ee:graph_e2ee ~start:(fun base e2ee ->
      match Worker_state.datascript_conn repo, e2ee with
      | None, _ | _, None ->
          Db_worker_effect.error
            (Sync_util.ex_info "db-sync missing datascript conn" [ Wire.Keyword "repo", Wire.String repo ])
      | Some _, Some _ when Option.is_some (Sync_state.server_conn repo) ->
          (* Report duplicate names like create-remote-graph! before rejecting
             a connected graph whose remote name no longer matches. *)
          check_remote_graph_name repo >>= fun () ->
          Db_worker_effect.error (Failure "The graph already has a confirmed sync connection")
      | Some conn, Some e2ee ->
          reserve_graph_creation repo ~base ~mode:Snapshot ~e2ee (Some conn))

let create_remote_graph repo ~graph_e2ee ~graph_ready_for_use =
  if graph_ready_for_use then
    run_graph_setup repo ~mode:Empty_graph ~requested_e2ee:(Some graph_e2ee) ~start:(fun base _ ->
        reserve_graph_creation repo ~base ~mode:Empty_graph ~e2ee:graph_e2ee (Worker_state.datascript_conn repo))
  else create_unpublished_graph repo ~graph_e2ee

let resume_graph_setup repo ~graph_id ~is_current =
  match Sync_state.with_graph_access (fun () -> Sync_client_op.snapshot_publication repo) with
  | None -> Db_worker_effect.pure true
  | Some pending when pending.graph_id = graph_id && is_current () ->
      let mode = match pending.phase with
        | Creating creation -> creation.mode
        | Staging _ | Finalizing _ -> Snapshot
      in
      Db_worker_effect.catch
        (run_graph_setup repo ~mode ~requested_e2ee:None ~start:(fun _ _ ->
             if Sync_util.get_graph_id repo = Some graph_id then
               Db_worker_effect.pure (Wire.kw_map [ "graph-id", Wire.String graph_id ])
             else Db_worker_effect.error (Failure "Graph setup changed"))
         >>= fun result ->
         Db_worker_effect.pure (Wire.get "graph-id" result = Some (Wire.String graph_id)))
        (fun _ -> Db_worker_effect.pure false)
  | Some _ -> Db_worker_effect.pure false
