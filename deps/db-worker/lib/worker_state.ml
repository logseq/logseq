let datascript_conns : (string, Datascript.conn) Hashtbl.t = Hashtbl.create 7

(* RTC graphs keep a second conn holding only confirmed state (restored
   snapshot + remote txs + acked local txs); the registered datascript_conn
   is an in-memory projection of it plus pending ops replayed forward. The
   server conn registry lives in Sync_state — this module is sealed by
   spec/worker/worker_state.mli. *)

(* cljs worker-state/*sqlite-conns* — (repo, kind) -> db *)
type db_kind =
  | Db
  | Search
  | Client_ops

let sqlite_conns : (string * db_kind, Sqlite.db) Hashtbl.t = Hashtbl.create 7

(* DataScript memoizes entity and reverse lookups until the next transaction.
   Reading a graph can run for hours without a write. Drop oversized lookup
   tables between requests, leaving the indexes and pending writes intact. *)
let trim_scan_memo memo =
  if Hashtbl.length memo >= 8192 then Hashtbl.reset memo

let datascript_conn repo =
  let conn = Hashtbl.find_opt datascript_conns repo in
  (* Graph_store fences storage after a persistence failure. Check its
     root before exposing conn.db, which DataScript installs before store.
     Healthy Graph_store reads hit the committed root cache. *)
  Option.iter
    (fun conn ->
       let db = Datascript.db conn in
       trim_scan_memo db.eavt_entity_memo;
       trim_scan_memo db.avet_scan_memo;
       match Datascript.storage db with
       | Some storage -> ignore (storage.storage_restore "0")
       | None -> ())
    conn;
  conn
let set_datascript_conn repo conn = Hashtbl.replace datascript_conns repo conn
let drop_datascript_conn repo =
  (* Teardown owns the registered conn even when its storage is fenced.
     Do not use the operational getter, which deliberately rejects reads. *)
  match Hashtbl.find_opt datascript_conns repo with
  | None -> ()
  | Some conn ->
      Hashtbl.remove datascript_conns repo;
      Db_tx.release_flags conn;
      Datascript.unlisten conn "listen-db-changes!"

let sqlite_conn_of repo kind = Hashtbl.find_opt sqlite_conns (repo, kind)
let set_sqlite_conn_of repo kind db = Hashtbl.replace sqlite_conns (repo, kind) db
let drop_sqlite_conn_of repo kind =
  if kind = Db then Option.iter Wal_checkpoint.disable (sqlite_conn_of repo kind);
  Hashtbl.remove sqlite_conns (repo, kind)

let sqlite_conn repo = sqlite_conn_of repo Db
let set_sqlite_conn repo db = set_sqlite_conn_of repo Db db
let drop_sqlite_conn repo = drop_sqlite_conn_of repo Db

let repos () =
  Hashtbl.fold
    (fun (repo, kind) _ acc ->
       if kind = Db && not (List.mem repo acc) then repo :: acc else acc)
    sqlite_conns []

let () =
  Slow_query.sqlite_conn := sqlite_conn;
  Slow_query.register_connections datascript_conns

(* cljs close-other-dbs! -> close-db-aux!: the per-repo teardown is
   registered by the lifecycle module (it needs sync/import/search state
   that can't be depended on from here); the default drops just the
   sqlite/datascript conns. *)
let close_graph_resources_fn : (string -> unit) ref =
  ref (fun repo ->
    let entries =
      Hashtbl.fold
        (fun (r, kind) db acc -> if r = repo then (kind, db) :: acc else acc)
        sqlite_conns []
    in
    List.iter
      (fun (kind, db) ->
        drop_sqlite_conn_of repo kind;
        if kind = Db then drop_datascript_conn repo;
        (try Sqlite.close db with _ -> Pending_closes.note repo db))
      entries;
    List.iter (fun db -> try Sqlite.close db with _ -> ()) (Pending_closes.take repo))

let close_other_sqlite_conns keep_repo =
  let repos =
    Hashtbl.fold
      (fun (repo, _) _ acc ->
        if List.mem repo acc then acc else repo :: acc)
      sqlite_conns []
  in
  List.iter
    (fun repo ->
      if not (Graph_dir.same_repo keep_repo repo) then
        !close_graph_resources_fn repo)
    repos

(* cljs worker-state/*vector-indexes* *)
let vector_indexes : (string, Vector_index.index) Hashtbl.t = Hashtbl.create 7
let vector_index repo = Hashtbl.find_opt vector_indexes repo
let set_vector_index repo idx = Hashtbl.replace vector_indexes repo idx
let drop_vector_index repo =
  let index = Hashtbl.find_opt vector_indexes repo in
  Hashtbl.remove vector_indexes repo;
  Option.iter Vector_index.close index

(* cljs worker-state/*search-index-build-ids* /
   *vector-index-rebuild-ids* — repo -> build id *)
let search_index_build_ids : (string, string) Hashtbl.t = Hashtbl.create 7
let vector_index_rebuild_ids : (string, string) Hashtbl.t = Hashtbl.create 7

let search_index_build_id repo = Hashtbl.find_opt search_index_build_ids repo
let set_search_index_build_id repo id = Hashtbl.replace search_index_build_ids repo id
let clear_search_index_build_id repo = Hashtbl.remove search_index_build_ids repo
let vector_index_rebuild_id repo = Hashtbl.find_opt vector_index_rebuild_ids repo
let set_vector_index_rebuild_id repo id = Hashtbl.replace vector_index_rebuild_ids repo id
let clear_vector_index_rebuild_id repo = Hashtbl.remove vector_index_rebuild_ids repo

(* cljs worker-state/*publishing? *)
let publishing_ref = ref false
let publishing () = !publishing_ref
let set_publishing b = publishing_ref := b

(* :worker/context *)
let current_context : Wire.t ref = ref (Wire.kw_map [])

let context () = !current_context

let merge_context t =
  match t with
  | Wire.Map kvs ->
      let merged =
        match !current_context with
        | Wire.Map cur ->
            List.fold_left
              (fun acc (k, v) ->
                let without = List.remove_assoc k acc in
                (k, v) :: without)
              cur kvs
        | _ -> kvs
      in
      current_context := Wire.Map merged
  | _ -> ()

let set_context t = current_context := t

(* worker-state/*state keyed by qualified keyword name *)
let app_state : (string, Wire.t) Hashtbl.t = Hashtbl.create 17

let state_key_name = function
  | Wire.Keyword s | Wire.Symbol s -> s
  | Wire.String s -> s
  | t -> Transit_codec.to_string t

let state_get k = Hashtbl.find_opt app_state k

let merge_state t =
  match t with
  | Wire.Map kvs ->
      List.iter
        (fun (k, v) -> Hashtbl.replace app_state (state_key_name k) v)
        kvs
  | _ -> ()

(* cljs state/set-state! — [path] is a keyword or a vector path
   (assoc-in) into app state; nested keys keep their wire key form. *)
let rec wire_assoc_in (path : Wire.t list) (value : Wire.t) (m : Wire.t)
    : Wire.t =
  let assoc k v m =
    match m with
    | Wire.Map pairs ->
        if List.exists (fun (k', _) -> k' = k) pairs then
          Wire.Map
            (List.map
               (fun (k', v') -> if k' = k then (k, v) else (k', v'))
               pairs)
        else Wire.Map (pairs @ [ (k, v) ])
    | _ -> Wire.Map [ (k, v) ]
  in
  match path with
  | [] -> m
  | [ k ] -> assoc k value m
  | k :: rest ->
      let sub =
        match m with
        | Wire.Map pairs ->
            (match List.assoc_opt k pairs with
             | Some (Wire.Map _ as sm) -> sm
             | _ -> Wire.Map [])
        | _ -> Wire.Map []
      in
      assoc k (wire_assoc_in rest value sub) m

let set_state_at_path (path : Wire.t) (value : Wire.t) : unit =
  match path with
  | Wire.Keyword _ | Wire.Symbol _ | Wire.String _ ->
      Hashtbl.replace app_state (state_key_name path) value
  | Wire.Array elems | Wire.List elems ->
      (match elems with
       | [] -> ()
       | k :: rest ->
           let root = state_key_name k in
           if rest = [] then Hashtbl.replace app_state root value
           else
             let cur =
               match Hashtbl.find_opt app_state root with
               | Some (Wire.Map _ as m) -> m
               | _ -> Wire.Map []
             in
             Hashtbl.replace app_state root (wire_assoc_in rest value cur))
  | _ -> ()

(* thread atoms *)
let thread_atom_names =
  [ "thread-atom/online-event"; "thread-atom/search-input-idle-status" ]

let thread_atoms : (string, Wire.t ref) Hashtbl.t = Hashtbl.create 7

let () =
  List.iter (fun n -> Hashtbl.replace thread_atoms n (ref Wire.Nil)) thread_atom_names

let update_thread_atom key v =
  match Hashtbl.find_opt thread_atoms key with
  | Some cell -> cell := v
  | None -> invalid_arg ("not a thread-atom key: " ^ key)

let thread_atom key = Option.map (fun r -> !r) (Hashtbl.find_opt thread_atoms key)

(* db-sync config *)
let db_sync_config_ref : Wire.t ref = ref Wire.Nil
let set_db_sync_config t = db_sync_config_ref := t
let db_sync_config () = !db_sync_config_ref

(* ui-request deferreds — cljs *ui-requests-in-flight entries carry
   {:action :deferred ...}; action rides along so cancel/reject/timeout
   errors report the request's own action. *)
module Ui_request_map = Map.Make (String)

(* Native replies and timers may claim a request on different threads. *)
let ui_requests = Atomic.make Ui_request_map.empty

let rec ui_request_put id resolver action =
  let requests = Atomic.get ui_requests in
  let updated = Ui_request_map.add id (resolver, action) requests in
  if not (Atomic.compare_and_set ui_requests requests updated) then
    ui_request_put id resolver action

let rec ui_request_take id =
  let requests = Atomic.get ui_requests in
  match Ui_request_map.find_opt id requests with
  | None -> None
  | Some _ as request ->
      let updated = Ui_request_map.remove id requests in
      if Atomic.compare_and_set ui_requests requests updated then request
      else ui_request_take id

let ui_request_ids () =
  Ui_request_map.fold (fun id _ ids -> id :: ids) (Atomic.get ui_requests) []

(* deleted block uuid -> db-id *)
let deleted_blocks : (string, int) Hashtbl.t = Hashtbl.create 17
let deleted_block_uuid_to_db_id () = deleted_blocks
let reset_deleted_blocks () = Hashtbl.reset deleted_blocks

(* pending local tx counts *)
let pending_tx : (string, int) Hashtbl.t = Hashtbl.create 7
let pending_local_tx_count repo = Hashtbl.find_opt pending_tx repo
let set_pending_local_tx_count repo n = Hashtbl.replace pending_tx repo n
let drop_pending_local_tx_count repo = Hashtbl.remove pending_tx repo

(* :db/latest-transact-time per repo *)
let db_latest_tx_time : (string, Time.epoch_ms) Hashtbl.t = Hashtbl.create 7

let set_db_latest_tx_time repo =
  Hashtbl.replace db_latest_tx_time repo (Time.now ())

let db_latest_tx_time_get repo = Hashtbl.find_opt db_latest_tx_time repo
