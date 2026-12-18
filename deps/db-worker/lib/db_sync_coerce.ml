(* logseq.db-sync.malli-schema — hand-written coercers matching the malli
   schemas + json transformer. Validation is fail-fast; uuid fields coerce
   string -> Uuid, keyword fields string -> Keyword, ints must be numbers.
   HTTP compatibility results preserve unknown keys because malli maps are
   open; typed websocket decoding keeps only semantic protocol fields. *)

exception Coerce_error of string * Wire.t

let err what v = raise (Coerce_error (what, v))

let uuid_re =
  (* cljs exactly-uuid-pattern = re-pattern "(?i)^uuid$" *)
  Regexp.compile ~caseless:true
    "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"

let as_str v = match v with Wire.String s -> s | _ -> err "string" v

let as_uuid v =
  match v with
  | Wire.Uuid s -> s
  | Wire.String s when Regexp.test uuid_re s -> s
  | _ -> err "uuid" v

let as_int v =
  match v with
  | Wire.Int n -> n
  | Wire.Int64 n -> Int64.to_int n
  | Wire.Float f when Float.equal f (Float.of_int (int_of_float f)) ->
      int_of_float f
  | _ -> err "int" v

(* Journal positions cross the CLJS wire as safe integers and must
   also fit the receiving runtime without narrowing to another position. *)
let journal_position_opt v =
  let limit = 9_007_199_254_740_991L in
  let value =
    match v with
    | Wire.Int n -> Some (Int64.of_int n)
    | Wire.Int64 n -> Some n
    | Wire.Float f when Float.is_integer f && f >= 0. && f <= Int64.to_float limit ->
        Some (Int64.of_float f)
    | _ -> None
  in
  match value with
  | Some n when n >= 0L && n <= limit -> Datascript.Util.int64_to_int n
  | _ -> None

let as_journal_position v =
  match journal_position_opt v with
  | Some n -> n
  | None -> err "journal position" v

let as_bool v = match v with Wire.Bool b -> b | _ -> err "boolean" v
let as_seq v =
  (* malli :sequential / cljs sequential? — sets are not sequential *)
  match v with
  | Wire.Array xs | Wire.List xs -> xs
  | _ -> err "seq" v

(* malli :keyword under json-transformer decodes a plain string to a
   keyword — server responses carry e.g. "outliner-op": "insert-blocks" *)
let as_kw v =
  match v with
  | Wire.Keyword s -> s
  | Wire.String s -> s
  | _ -> err "keyword" v

let maybe_kw v =
  match v with
  | Wire.Nil -> Wire.Nil
  | x -> Wire.Keyword (as_kw x)

let map_kv v =
  match v with
  | Wire.Map kvs -> kvs
  | Wire.Nil -> []
  | _ -> err "map" v

let field v name = Wire.get name v
let req v name f =
  match field v name with
  | Some x -> f x
  | None -> err (Printf.sprintf "missing key :%s" name) v

let opt v name f =
  match field v name with
  | Some x -> Some (f x)
  | None -> None

let optm v name f =
  match field v name with
  | Some (Wire.Nil) -> None
  | Some x -> Some (f x)
  | None -> None

(* HTTP validation returns normalized Wire maps with uuid/keyword coercion
   applied to declared fields. Websocket server validation returns the typed
   server_message envelope below. *)
let norm_field kvs name f =
  if Option.is_some (field (Wire.Map kvs) name) then
    List.map (fun (k, v) -> if Wire.key_matches name k then (k, f v) else (k, v)) kvs
  else kvs

(* ---- schema validators: raise Coerce_error or return normalized map ---- *)

let tx_entry v =
  let kvs = map_kv v in
  ignore (opt (Wire.Map kvs) "tx-id" as_uuid);
  ignore (req (Wire.Map kvs) "tx" as_str);
  ignore (optm (Wire.Map kvs) "outliner-op" as_kw);
  Wire.Map
    (norm_field
       (norm_field kvs "tx-id" (fun x -> Wire.Uuid (as_uuid x)))
       "outliner-op" maybe_kw)

let tx_log_entry v =
  let kvs = map_kv v in
  ignore (opt (Wire.Map kvs) "tx-id" as_uuid);
  let position = req (Wire.Map kvs) "t" as_journal_position in
  ignore (req (Wire.Map kvs) "tx" as_str);
  ignore (optm (Wire.Map kvs) "outliner-op" as_kw);
  let kvs = norm_field kvs "t" (fun _ -> Wire.Int position) in
  let kvs = norm_field kvs "outliner-op" maybe_kw in
  Wire.Map (norm_field kvs "tx-id" (fun v -> Wire.Uuid (as_uuid v)))

let coerce_seq elem xs = List.map elem xs

let pull_ok v =
  let kvs = map_kv v in
  let m = Wire.Map kvs in
  let t = req m "t" as_journal_position in
  let checksum = opt m "checksum" as_str in
  (match opt m "head-t" as_journal_position with
   | Some head when head <= t || Option.is_some checksum -> err "partial journal page" v
   | _ -> ());
  let txs = req m "txs" (fun x -> coerce_seq tx_log_entry (as_seq x)) in
  Wire.Map (norm_field kvs "txs" (fun _ -> Wire.Array txs))

let tx_batch_ok v =
  let m = pull_ok v in
  ignore (req m "t-before" as_journal_position);
  m

type tx_reject_reason =
  | Reject_stale
  | Reject_empty_tx_data
  | Reject_invalid_tx
  | Reject_invalid_t_before
  | Reject_db_transact_failed
  | Reject_snapshot_upload_in_progress

let tx_reject_reason_of_string = function
  | "stale" -> Some Reject_stale
  | "empty tx data" -> Some Reject_empty_tx_data
  | "invalid tx" -> Some Reject_invalid_tx
  | "invalid t-before" -> Some Reject_invalid_t_before
  | "db transact failed" -> Some Reject_db_transact_failed
  | "snapshot upload in progress" -> Some Reject_snapshot_upload_in_progress
  | _ -> None

let string_of_tx_reject_reason = function
  | Reject_stale -> "stale"
  | Reject_empty_tx_data -> "empty tx data"
  | Reject_invalid_tx -> "invalid tx"
  | Reject_invalid_t_before -> "invalid t-before"
  | Reject_db_transact_failed -> "db transact failed"
  | Reject_snapshot_upload_in_progress -> "snapshot upload in progress"

let uuid_seq v = coerce_seq (fun x -> Wire.Uuid (as_uuid x)) (as_seq v)
let uuid_string_seq v = coerce_seq as_uuid (as_seq v)

let tx_reject v =
  let kvs = map_kv v in
  let m = Wire.Map kvs in
  let reason = req m "reason" as_str in
  if Option.is_none (tx_reject_reason_of_string reason) then
    err (Printf.sprintf "tx-reject reason %s" reason) v;
  ignore (opt m "t" as_journal_position);
  ignore (opt m "error-detail" as_str);
  ignore (opt m "retryable" as_bool);
  ignore (opt m "data" as_str);
  Wire.Map
    (norm_field
       (norm_field
          (norm_field kvs "success-tx-ids"
             (fun x -> Wire.Array (uuid_seq x)))
          "failed-tx-id" (fun x -> Wire.Uuid (as_uuid x)))
       "missing-block-uuids" (fun x -> Wire.Array (uuid_seq x)))

(* Typed websocket server protocol. Transaction payloads remain raw strings:
   transit decoding and decryption belong to journal application, not JSON
   envelope validation. *)
type journal_tx_message =
  { journal_tx_position : int
  ; journal_tx_payload : string
  ; journal_tx_id : string option
  ; journal_tx_outliner_op : string option
  }

type journal_page_message =
  { journal_page_position : int
  ; journal_page_checksum : string option
  ; journal_page_head_position : int option
  ; journal_page_txs : journal_tx_message list
  }

type tx_batch_ok_message =
  { tx_batch_position : int
  ; tx_batch_checksum : string option
  ; tx_batch_txs : journal_tx_message list
  ; tx_batch_t_before : int
  }

type user_presence_message =
  { user_presence_user_id : string
  ; user_presence_email : string option
  ; user_presence_username : string option
  ; user_presence_name : string option
  (* Presence updates add this field to online-user snapshots. *)
  ; user_presence_editing_block_uuid : string option
  }

type tx_reject_message =
  { tx_reject_reason : tx_reject_reason
  ; tx_reject_position : int option
  ; tx_reject_error_detail : string option
  ; tx_reject_retryable : bool option
  ; tx_reject_data : string option
  ; tx_reject_success_tx_ids : string list option
  ; tx_reject_failed_tx_id : string option
  ; tx_reject_missing_block_uuids : string list option
  (* The server sends this on transact failure even though the Malli schema omits it. *)
  ; tx_reject_checksum : string option
  }

type tx_receipt_message =
  { receipt_tx_id : string
  ; receipt_position : int
  }

type tx_receipts_page =
  { receipts_through : int
  ; receipts_entries : tx_receipt_message list
  }

type server_message =
  | Hello of
      { hello_position : int
      ; hello_checksum : string option
      }
  | Online_users of { online_user_entries : user_presence_message list }
  | Presence of
      { presence_user_id : string
      ; presence_editing_block_uuid : string option
      }
  | Pull_ok of journal_page_message
  | Tx_batch_ok of tx_batch_ok_message
  | Changed of { changed_position : int }
  | Tx_reject of tx_reject_message
  | Pong
  | Server_error of { server_error_message : string }

let ws_type v = req v "type" as_str

let journal_tx_message v =
  let m = Wire.Map (map_kv v) in
  { journal_tx_position = req m "t" as_journal_position
  ; journal_tx_payload = req m "tx" as_str
  ; journal_tx_id = opt m "tx-id" as_uuid
  ; journal_tx_outliner_op = optm m "outliner-op" as_kw
  }

let journal_page_message v =
  let m = Wire.Map (map_kv v) in
  let position = req m "t" as_journal_position in
  let checksum = opt m "checksum" as_str in
  let head_position = opt m "head-t" as_journal_position in
  (match head_position with
   | Some head when head <= position || Option.is_some checksum ->
       err "partial journal page" v
   | _ -> ());
  { journal_page_position = position
  ; journal_page_checksum = checksum
  ; journal_page_head_position = head_position
  ; journal_page_txs =
      req m "txs" (fun x -> coerce_seq journal_tx_message (as_seq x))
  }

let user_presence_message v =
  let m = Wire.Map (map_kv v) in
  { user_presence_user_id = req m "user-id" as_str
  ; user_presence_email = optm m "email" as_str
  ; user_presence_username = optm m "username" as_str
  ; user_presence_name = optm m "name" as_str
  ; user_presence_editing_block_uuid =
      (match field m "editing-block-uuid" with
       | Some (Wire.String uuid) -> Some uuid
       | _ -> None)
  }

let tx_reject_message v =
  let m = Wire.Map (map_kv v) in
  let reason_text = req m "reason" as_str in
  let reason =
    match tx_reject_reason_of_string reason_text with
    | Some reason -> reason
    | None -> err (Printf.sprintf "tx-reject reason %s" reason_text) v
  in
  { tx_reject_reason = reason
  ; tx_reject_position = opt m "t" as_journal_position
  ; tx_reject_error_detail = opt m "error-detail" as_str
  ; tx_reject_retryable = opt m "retryable" as_bool
  ; tx_reject_data = opt m "data" as_str
  ; tx_reject_success_tx_ids = opt m "success-tx-ids" uuid_string_seq
  ; tx_reject_failed_tx_id = opt m "failed-tx-id" as_uuid
  ; tx_reject_missing_block_uuids = opt m "missing-block-uuids" uuid_string_seq
  ; tx_reject_checksum =
      (match field m "checksum" with
       | Some (Wire.String checksum) -> Some checksum
       | _ -> None)
  }

let journal_page_of_tx_batch batch =
  { journal_page_position = batch.tx_batch_position
  ; journal_page_checksum = batch.tx_batch_checksum
  ; journal_page_head_position = None
  ; journal_page_txs = batch.tx_batch_txs
  }

let tx_receipt_message v =
  let m = Wire.Map (map_kv v) in
  { receipt_tx_id = req m "tx-id" as_uuid
  ; receipt_position = req m "t" as_journal_position
  }

let tx_receipts_page v =
  let m = Wire.Map (map_kv v) in
  { receipts_through = req m "through" as_journal_position
  ; receipts_entries =
      req m "receipts" (fun x -> coerce_seq tx_receipt_message (as_seq x))
  }

let ws_server_message v : server_message =
  match ws_type v with
  | "hello" ->
      let m = Wire.Map (map_kv v) in
      Hello
        { hello_position = req m "t" as_journal_position
        ; hello_checksum = opt m "checksum" as_str
        }
  | "online-users" ->
      let m = Wire.Map (map_kv v) in
      let users =
        req m "online-users" (fun x -> coerce_seq user_presence_message (as_seq x))
      in
      Online_users { online_user_entries = users }
  | "presence" ->
      let m = Wire.Map (map_kv v) in
      Presence
        { presence_user_id = req m "user-id" as_str
        ; presence_editing_block_uuid =
            req m "editing-block-uuid" (fun x ->
                match x with Wire.Nil -> None | v -> Some (as_str v))
        }
  | "pull/ok" -> Pull_ok (journal_page_message v)
  | "tx/batch/ok" ->
      let page = journal_page_message v in
      let m = Wire.Map (map_kv v) in
      Tx_batch_ok
        { tx_batch_position = page.journal_page_position
        ; tx_batch_checksum = page.journal_page_checksum
        ; tx_batch_txs = page.journal_page_txs
        ; tx_batch_t_before = req m "t-before" as_journal_position
        }
  | "changed" ->
      let m = Wire.Map (map_kv v) in
      Changed { changed_position = req m "t" as_journal_position }
  | "tx/reject" -> Tx_reject (tx_reject_message v)
  | "pong" -> ignore (map_kv v); Pong
  | "error" ->
      let m = Wire.Map (map_kv v) in
      Server_error { server_error_message = req m "message" as_str }
  | other -> err (Printf.sprintf "unknown ws server message type %s" other) v

let tx_batch_request v =
  let kvs = map_kv v in
  let m = Wire.Map kvs in
  ignore (req m "t-before" as_journal_position);
  ignore (req m "txs" (fun x -> coerce_seq tx_entry (as_seq x)));
  ignore (opt m "client-revision" as_str);
  m

let ws_client_message v =
  match ws_type v with
  | "hello" -> let m = Wire.Map (map_kv v) in ignore (req m "client" as_str); m
  | "presence" ->
      let m = Wire.Map (map_kv v) in
      ignore (optm m "editing-block-uuid" as_str); m
  | "pull" -> let m = Wire.Map (map_kv v) in ignore (opt m "since" as_journal_position); m
  | "tx/batch" -> tx_batch_request v
  | "ping" -> Wire.Map (map_kv v)
  | other -> err (Printf.sprintf "unknown ws client message type %s" other) v

let graph_member_role v =
  match as_str v with
  | "manager" | "member" -> v
  | _ -> err "graph-member-role" v

let graph_info v =
  let kvs = map_kv v in
  let m = Wire.Map kvs in
  ignore (req m "graph-id" as_str);
  ignore (req m "graph-name" as_str);
  ignore (optm m "schema-version" as_str);
  ignore (opt m "graph-e2ee?" as_bool);
  ignore (opt m "graph-ready-for-use?" as_bool);
  ignore (optm m "role" (fun x -> ignore (graph_member_role x); ()));
  ignore (optm m "invited-by" as_str);
  ignore (req m "created-at" as_int);
  ignore (req m "updated-at" as_int);
  m

let graphs_list_response v =
  let kvs = map_kv v in
  let m = Wire.Map kvs in
  ignore (req m "graphs" (fun x -> coerce_seq graph_info (as_seq x)));
  ignore (opt m "user-rsa-keys-exists?" as_bool);
  m

let graph_create_response v =
  let m = Wire.Map (map_kv v) in
  ignore (req m "graph-id" as_str);
  ignore (opt m "graph-e2ee?" as_bool);
  ignore (opt m "graph-ready-for-use?" as_bool);
  m

let graph_delete_response v =
  let m = Wire.Map (map_kv v) in
  ignore (req m "graph-id" as_str);
  ignore (req m "deleted" as_bool);
  m

let graph_member_info v =
  let m = Wire.Map (map_kv v) in
  ignore (req m "user-id" as_str);
  ignore (req m "graph-id" as_str);
  ignore (req m "role" (fun x -> ignore (graph_member_role x); ()));
  ignore (optm m "invited-by" as_str);
  ignore (req m "created-at" as_int);
  ignore (optm m "email" as_str);
  ignore (optm m "username" as_str);
  m

let graph_members_list_response v =
  let m = Wire.Map (map_kv v) in
  ignore (req m "members" (fun x -> coerce_seq graph_member_info (as_seq x)));
  m

let ok_response v =
  let m = Wire.Map (map_kv v) in
  ignore (req m "ok" as_bool); m

let error_response v =
  let m = Wire.Map (map_kv v) in
  ignore (req m "error" as_str); m

let snapshot_download_response v =
  let m = Wire.Map (map_kv v) in
  ignore (req m "ok" as_bool);
  ignore (req m "key" as_str);
  ignore (req m "url" as_str);
  ignore (optm m "content-encoding" as_str);
  m

let snapshot_upload_response v =
  let m = Wire.Map (map_kv v) in
  ignore (req m "ok" as_bool);
  ignore (req m "count" as_int);
  m

let e2ee_user_key_response v =
  let m = Wire.Map (map_kv v) in
  ignore (optm m "public-key" as_str);
  ignore (optm m "encrypted-private-key" as_str);
  m

let e2ee_user_public_key_response v =
  let m = Wire.Map (map_kv v) in
  ignore (optm m "public-key" as_str); m

let e2ee_graph_aes_key_response v =
  let m = Wire.Map (map_kv v) in
  ignore (optm m "encrypted-aes-key" as_str); m

let e2ee_grant_access_response v =
  let m = Wire.Map (map_kv v) in
  ignore (req m "ok" as_bool);
  ignore (opt m "missing-users" (fun x -> coerce_seq as_str (as_seq x)));
  m

(* request-side validators *)
let graph_create_request v =
  let m = Wire.Map (map_kv v) in
  ignore (req m "graph-name" as_str);
  ignore (opt m "creation-id" as_str);
  ignore (optm m "schema-version" as_str);
  ignore (opt m "graph-e2ee?" as_bool);
  ignore (opt m "graph-ready-for-use?" as_bool);
  m

let graph_member_create_request v =
  let m = Wire.Map (map_kv v) in
  (* malli [:or {user-id :string} {email :string}] — a present-but-invalid
     user-id still lets the email branch match (open maps) *)
  let user_id_ok =
    match field m "user-id" with
    | Some u -> (try ignore (as_str u); true with Coerce_error _ -> false)
    | None -> false
  in
  if not user_id_ok then
    (match field m "email" with
     | Some e -> ignore (as_str e)
     | None -> err "user-id or :email required" v);
  ignore (opt m "role" (fun x -> ignore (graph_member_role x); ()));
  m

let graph_member_update_request v =
  let m = Wire.Map (map_kv v) in
  ignore (req m "role" (fun x -> ignore (graph_member_role x); ()));
  m

let e2ee_user_key_request v =
  let m = Wire.Map (map_kv v) in
  ignore (req m "public-key" as_str);
  ignore (req m "encrypted-private-key" as_str);
  ignore (opt m "reset-private-key" as_bool);
  m

let e2ee_graph_aes_key_request v =
  let m = Wire.Map (map_kv v) in
  ignore (req m "encrypted-aes-key" as_str); m

let e2ee_grant_access_request v =
  let m = Wire.Map (map_kv v) in
  ignore
    (req m "target-user-email+encrypted-aes-key-coll"
       (fun x ->
          coerce_seq
            (fun e ->
               let em = Wire.Map (map_kv e) in
               ignore (req em "email" as_str);
               ignore (req em "encrypted-aes-key" as_str);
               em)
            (as_seq x)));
  m

(* :or [:any error] — pass through *)
let asset_get_response v = v

let ws_type_opt v = try Some (ws_type v) with Coerce_error _ -> None

let tx_batch_response v =
  (* malli [:or tx-batch-ok tx-reject http-error] — tx-batch-ok requires
     :type "tx/batch/ok"; http-error is an open map needing :error :string.
     A bare {:ok} or {:t} map matches neither. *)
  match ws_type_opt v with
  | Some "tx/reject" -> tx_reject v
  | Some "tx/batch/ok" -> tx_batch_ok v
  | _ -> error_response v

let http_request_coercers : (string, Wire.t -> Wire.t) Hashtbl.t =
  let t = Hashtbl.create 16 in
  Hashtbl.replace t "graphs/create" graph_create_request;
  Hashtbl.replace t "graph-members/create" graph_member_create_request;
  Hashtbl.replace t "graph-members/update" graph_member_update_request;
  Hashtbl.replace t "sync/tx-batch" tx_batch_request;
  Hashtbl.replace t "e2ee/user-keys" e2ee_user_key_request;
  Hashtbl.replace t "e2ee/graph-aes-key" e2ee_graph_aes_key_request;
  Hashtbl.replace t "e2ee/grant-access" e2ee_grant_access_request;
  t

let http_response_coercers : (string, Wire.t -> Wire.t) Hashtbl.t =
  let t = Hashtbl.create 24 in
  Hashtbl.replace t "graphs/list" graphs_list_response;
  Hashtbl.replace t "graphs/create" graph_create_response;
  Hashtbl.replace t "graphs/access" ok_response;
  Hashtbl.replace t "graphs/delete" graph_delete_response;
  Hashtbl.replace t "graph-members/list" graph_members_list_response;
  Hashtbl.replace t "graph-members/create" ok_response;
  Hashtbl.replace t "graph-members/update" ok_response;
  Hashtbl.replace t "graph-members/delete" ok_response;
  Hashtbl.replace t "worker/health" ok_response;
  Hashtbl.replace t "sync/health" ok_response;
  Hashtbl.replace t "sync/pull" pull_ok;
  Hashtbl.replace t "sync/tx-batch" tx_batch_response;
  Hashtbl.replace t "sync/snapshot-download" snapshot_download_response;
  Hashtbl.replace t "sync/snapshot-upload" snapshot_upload_response;
  Hashtbl.replace t "sync/admin-reset" ok_response;
  Hashtbl.replace t "e2ee/user-keys" e2ee_user_key_response;
  Hashtbl.replace t "e2ee/user-public-key" e2ee_user_public_key_response;
  Hashtbl.replace t "e2ee/graph-aes-key" e2ee_graph_aes_key_response;
  Hashtbl.replace t "e2ee/grant-access" e2ee_grant_access_response;
  Hashtbl.replace t "assets/get" asset_get_response;
  Hashtbl.replace t "assets/put" ok_response;
  Hashtbl.replace t "assets/delete" ok_response;
  Hashtbl.replace t "error" error_response;
  t

let http_request_coercer schema_key =
  Hashtbl.find_opt http_request_coercers schema_key

let http_response_coercer schema_key =
  Hashtbl.find_opt http_response_coercers schema_key

let ws_client_message v = ws_client_message v
let ws_server_message v = ws_server_message v
