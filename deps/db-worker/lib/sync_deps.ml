(* Cross-package dependency hooks for the db-sync port.
   The sync layer calls into packages owned by other ports (crypt, outliner
   ops, search index). Each entry is an option ref
   that the owning package's init wires up — same mechanism as
   Db_tx.transact_pipeline_fn.
   Every call site fails fast if the hook is unset (cljs throws on nil fns the
   same way). *)

let missing name = invalid_arg ("sync_deps: not wired: " ^ name)

let require name (r : 'a option ref) : 'a =
  match !r with Some f -> f | None -> missing name

(* ---- crypt package (sync/crypt.cljs + sync/auth e2ee parts) ---- *)

(* crypt/<encrypt-tx-data : repo uuid-string? txs -> promise<txs> *)
let encrypt_tx_data : (string -> Wire.t list -> Wire.t list Db_worker_effect.t) option ref =
  ref None

(* crypt/<decrypt-tx-data : repo uuid-string? -> txs *)
let decrypt_tx_data : (string -> Wire.t list -> Wire.t list Db_worker_effect.t) option ref =
  ref None

(* crypt/<ensure-graph-aes-key : repo -> graph-id option -> promise<aes-key> *)
let ensure_graph_aes_key :
    (string -> string option -> Wire.t Db_worker_effect.t) option ref = ref None

(* crypt/graph-e2ee? : db -> bool *)
let graph_e2ee : (Datascript.db -> bool) option ref = ref None

(* crypt/<encrypt-datoms : aes-key datoms -> promise<datoms> *)
let encrypt_datoms :
    (Wire.t -> Wire.t list -> Wire.t list Db_worker_effect.t) option ref =
  ref None

(* crypt/<decrypt-snapshot-datoms-batch : aes-key datoms -> datoms *)
let decrypt_snapshot_datoms_batch :
    (Wire.t -> Wire.t list -> Wire.t list Db_worker_effect.t) option ref =
  ref None

(* crypt/<encrypt-text-value : aes-key text -> cipher-text *)
let encrypt_text_value : (Wire.t -> string -> string Db_worker_effect.t) option ref =
  ref None

(* crypt/<decrypt-text-value : aes-key cipher -> plain *)
let decrypt_text_value : (Wire.t -> string -> string Db_worker_effect.t) option ref =
  ref None

(* crypt/<encrypt-uint8array : aes-key bytes -> [iv encrypted-bytes] *)
let encrypt_bytes : (Wire.t -> string -> Wire.t Db_worker_effect.t) option ref =
  ref None

(* crypt/<decrypt-uint8array : aes-key [iv encrypted-bytes] -> bytes *)
let decrypt_bytes : (Wire.t -> Wire.t -> string Db_worker_effect.t) option ref =
  ref None

(* crypt/<fetch-graph-aes-key-for-download : repo graph-id -> aes-key *)
let fetch_graph_aes_key_for_download :
    (string -> string -> Wire.t Db_worker_effect.t) option ref =
  ref None

(* crypt/<preflight-upload-e2ee! : repo e2ee? -> promise *)
let preflight_upload_e2ee : (string -> bool -> unit Db_worker_effect.t) option ref =
  ref None

(* crypt/ensure-user-rsa-keys! : opts-map -> promise *)
let ensure_user_rsa_keys : (Wire.t -> Wire.t Db_worker_effect.t) option ref =
  ref None

(* crypt/<grant-graph-access! : repo graph-id user-uids -> promise *)
let grant_graph_access :
    (string -> string -> Wire.t list -> unit Db_worker_effect.t) option ref =
  ref None

(* ---- search package ---- *)

(* frontend.worker.search/truncate-table! — wipe the search sqlite table *)
let search_truncate_table : (Sqlite.db -> unit) option ref = ref None

(* ---- worker pipeline / misc ---- *)

(* outliner-op/import-edn-data : conn export-map import-options -> result *)
let batch_import_edn_fn :
    (Datascript.conn -> Wire.t -> Wire.t -> Wire.t option) option ref =
  ref None

(* block-handler/canonical-blocks : db block-uuids -> {:blocks {uuid row}} *)
let canonical_blocks_fn :
    (Datascript.db -> Wire.t list -> Wire.t) option ref =
  ref None

(* ---- lifecycle endpoints owned by other packages ---- *)

let repair_confirmed_base :
    (?through:int -> string -> Sync_state.client -> unit Db_worker_effect.t) option ref =
  ref None

(* thread-api/db-sync-close-db : repo -> unit *)
let close_db : (string -> unit Db_worker_effect.t) option ref = ref None

(* thread-api/unsafe-unlink-db : repo -> unit *)
let unlink_db : (string -> unit Db_worker_effect.t) option ref = ref None

(* thread-api/db-sync-invalidate-search-db : repo -> unit *)
let invalidate_search_db : (string -> unit Db_worker_effect.t) option ref =
  ref None

(* thread-api/create-or-open-db : repo opts-map -> result *)
let create_or_open_db :
    (string -> Wire.t -> Wire.t Db_worker_effect.t) option ref =
  ref None

(* An install can return the verified checksum and the DataScript commit it covers. *)
let open_snapshot :
    (string -> (Sqlite.db -> (string * int) option) -> Wire.t Db_worker_effect.t) option ref =
  ref None

(* thread-api/db-sync-rehydrate-large-titles : repo graph-id -> unit *)
let rehydrate_large_titles :
    (string -> string -> unit Db_worker_effect.t) option ref =
  ref None

(* platform capture-error reporting (:capture-error channel post) *)
let capture_error : (string -> Wire.t -> Wire.t -> unit) option ref = ref None

(* ---- network injection points (cljs rebinds sync-util/fetch-json and the
   platform fetch in tests; identical code paths, no real network) ---- *)

(* sync-util/fetch-json : url opts-schema -> wire *)
let fetch_json :
    (string ->
     ?meth:string -> ?headers:(string * string) list -> ?body:string ->
     ?response_schema:string -> ?error_schema:string -> unit ->
     Wire.t Db_worker_effect.t)
      option
      ref =
  ref None

(* platform http stream : request -> on-response -> unit
   on-response status headers read-fn; read-fn () -> string chunk option *)
let http_send_stream :
    (Http_bytes.request ->
     (int ->
      (string * string) list ->
      (unit -> string option Db_worker_effect.t) ->
      unit Db_worker_effect.t) ->
     unit Db_worker_effect.t)
      option
      ref =
  ref None
