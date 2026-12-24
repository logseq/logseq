(* Port of logseq.db.common.sqlite — sqlite util fns that work on
   browser and node. *)
open Datascript

let enable_wal ~manual_checkpoint db =
  let exec sql = Sqlite.exec db ~sql ~bind:[||] in
  (* OPFS SAH pools lack shared memory. Lock before the first access
     to an existing WAL database. Only the graph schedules its own checkpoints. *)
  exec "pragma locking_mode=exclusive";
  exec "pragma journal_mode=WAL";
  if manual_checkpoint then exec "pragma wal_autocheckpoint=0";
  exec "pragma synchronous=NORMAL";
  (* Each connection owns a page cache. Limit each to a target of 2 MiB
     on OPFS because a scan can otherwise grow the shared WASM heap
     permanently, even after SQLite releases the pages. *)
  if Sqlite.pooled_runtime () then exec "pragma cache_size=-2048"

(* create-kvs-table! — same SQL lives in Graph_store (byte-compatible
   on-disk format); kept here for API parity with the cljs ns. *)
let create_kvs_table (db : Sqlite.db) : unit = Graph_store.create_kvs_table db

(* tail-max-tx — cljs: max :tx over every datom in (:tx-tail @conn). A
   stored tail entry can carry several tx ids (the pipeline extends one
   caller tx into multiple d/with steps), while restore seeds :max-tx
   from each group's first datom. Bump :max-tx to the true tail max so
   the next tx id doesn't collide with a replayed one (and the stored
   checksum stays valid across reopens). *)
let tail_max_tx (tail : datom list list) : int =
  List.fold_left
    (fun max_tx datoms ->
      List.fold_left (fun max_tx (d : datom) -> max max_tx d.tx) max_tx datoms)
    0 tail

let restore_storage_conn (storage : storage) : conn option =
  match Datascript.restore_conn storage with
  | Some conn ->
      let max_tx = tail_max_tx (Datascript.Conn.storage_tail conn) in
      (if max_tx > (Datascript.db conn).max_tx then
         Datascript.Conn.update_db conn (fun db -> { db with max_tx }));
      Some conn
  | None -> None

(* get-storage-conn — (or (d/restore-conn storage)
   (d/create-conn schema {:storage storage})) *)
let get_storage_conn (storage : storage) (schema : (attr * schema_attr) list)
    : conn =
  match restore_storage_conn storage with
  | Some conn -> conn
  | None -> Datascript.create_conn ~schema ~storage ()

(* sanitize-db-name *)
let sanitize_db_name (db_name : string) : string =
  db_name
  |> Graph_dir.str_replace_all Common_config.db_version_prefix ""
  |> Graph_dir.str_replace_all "/" "_"
  |> Graph_dir.str_replace_all "\\" "_"
  |> Graph_dir.str_replace_all ":" "_"

(* Storage components have a byte budget even when Melange strings use UTF-16. *)
let fits_storage_component name =
  let max_bytes = 255 in
  String.length name <= max_bytes && Worker_text.truncate_utf8 ~max_bytes name = name

(* get-db-full-path — [graph-dir-name, <graphs-dir>/<graph-dir>/db.sqlite].
   Raises like cljs node-path/join when the name can't be encoded. *)
let get_db_full_path (graphs_dir : string) (db_name : string)
    : string * string =
  match Graph_dir.repo_to_encoded_graph_dir_name db_name with
  | None -> invalid_arg ("get-db-full-path: unencodable db-name " ^ db_name)
  | Some graph_dir_name ->
      let graph_dir = Common_path.path_join graphs_dir [ graph_dir_name ] in
      (graph_dir_name, Common_path.path_join graph_dir [ "db.sqlite" ])

(* get-db-backups-path — <graphs-dir>/<graph-dir>/backups *)
let get_db_backups_path (graphs_dir : string) (db_name : string) : string =
  match Graph_dir.repo_to_encoded_graph_dir_name db_name with
  | None -> invalid_arg ("get-db-backups-path: unencodable db-name " ^ db_name)
  | Some graph_dir_name ->
      Common_path.path_join graphs_dir [ graph_dir_name; "backups" ]
