(* Temporary snapshot databases use an OPFS pool in browsers and a
   file under the worker db directory in filesystem runtimes. *)

open Db_worker_effect.Infix

let upload_temp_repo graph_id = "upload-temp-" ^ graph_id

let upload_temp_dir () =
  Filename.concat (Sync_state.db_dir ()) "upload-temp"

let upload_temp_path graph_id =
  Filename.concat (upload_temp_dir ()) (graph_id ^ ".sqlite")

(* Narrow injection points mirroring the cljs platform with-redefs used by
   temp-sqlite failure tests. Production uses the platform implementation. *)
let pooled_runtime_fn = ref Sqlite.pooled_runtime
let prepare_pool_fn = ref Sqlite.prepare_pool
let open_db_pool_fn = ref Sqlite.open_db_pool
let remove_vfs_fn = ref Sqlite.remove_vfs

let remove_temp_file path : unit Db_worker_effect.t =
  File_sys.exists path >>= fun exists ->
  if exists then File_sys.remove path else Db_worker_effect.pure ()

let remove_temp_resources graph_id : unit Db_worker_effect.t =
  if !pooled_runtime_fn () then !remove_vfs_fn ~repo:(upload_temp_repo graph_id)
  else remove_temp_file (upload_temp_path graph_id)

(* <create-temp-sqlite-db! *)
let create_temp_sqlite_db graph_id : Sqlite.db Db_worker_effect.t =
  let path = upload_temp_path graph_id in
  let repo = upload_temp_repo graph_id in
  (if !pooled_runtime_fn () then !remove_vfs_fn ~repo
   else
     File_sys.mkdir_p (upload_temp_dir ()) >>= fun () ->
     remove_temp_file path)
  >>= fun () ->
  !prepare_pool_fn ~name:(Graph_dir.pool_name repo)
  >>= fun () ->
  let db_ref = ref None in
  let open_and_create =
    Db_worker_effect.pure () >>= fun () ->
    let db =
      !open_db_pool_fn ~name:(Graph_dir.pool_name repo)
        ~path:(if !pooled_runtime_fn () then "/upload.sqlite" else path)
    in
    db_ref := Some db;
    Graph_store.create_kvs_table db;
    Db_worker_effect.pure db
  in
  Db_worker_effect.catch open_and_create (fun exn ->
      (Db_worker_effect.pure () >>= fun () ->
       (match !db_ref with
        | Some db -> Sqlite.close db
        | None -> ());
       remove_temp_resources graph_id)
      >>= fun () -> Db_worker_effect.error exn)

(* <create-temp-sqlite-conn *)
let create_temp_sqlite_conn graph_id (schema : Datascript.schema)
    (datoms : Datascript.datom list)
    : (Sqlite.db * Datascript.conn) Db_worker_effect.t =
  create_temp_sqlite_db graph_id >>= fun db ->
  let storage = Graph_store.storage ~compressed:false db in
  let conn = Datascript.conn_from_datoms datoms ~schema ~storage in
  Db_worker_effect.pure (db, conn)

let cleanup_temp_sqlite graph_id db : unit Db_worker_effect.t =
  Sqlite.close db;
  remove_temp_resources graph_id
