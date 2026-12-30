(* frontend.worker.sync.download — snapshot download + import state
   machine (import-prepare / import-rows-chunk / import-finalize).
   Cross-package calls (close-db, unlink-db, create-or-open-db,
   invalidate-search-db, rehydrate-large-titles, search truncate) go
   through Sync_deps hooks; the owning endpoint files wire them. *)

open Datascript
open Db_worker_effect.Infix

module Int_set = Set.Make (Int)

let gzip_bytes (payload : string) : bool =
  String.length payload >= 2
  && Char.code payload.[0] = 31
  && Char.code payload.[1] = 139

let http_base () : string option =
  Sync_auth.http_base_url (Worker_state.db_sync_config ())

let snapshot_stream_url ~base ~graph_id url =
  let stream_path = "/sync/" ^ graph_id ^ "/snapshot/stream" in
  let without_fragment =
    match Common_util.split_first "#" url with
    | Some (target, _) -> target
    | None -> url
  in
  let origin_and_path, query =
    match Common_util.split_first "?" without_fragment with
    | Some (target, query) when query <> "" -> (target, "?" ^ query)
    | Some (target, _) -> (target, "")
    | None -> (without_fragment, "")
  in
  match Common_path.url_parse origin_and_path with
  | Some { protocol; host; pathname }
    when (String.lowercase_ascii protocol = "https:"
          || String.lowercase_ascii protocol = "http:")
         && host <> "" && pathname = stream_path ->
      base ^ stream_path ^ query
  | _ -> url

(* ---------- import state ---------- *)

let import_temp_dir repo =
  Filename.concat (Sync_state.db_dir ())
    ("download-import-" ^ Sync_state.sanitize_repo_name repo)

let import_rows_path repo =
  Filename.concat (import_temp_dir repo) "download-import.sqlite"

type import_state =
  { aes_key : Wire.t
  ; conn : conn
  ; graph_e2ee : bool
  ; graph_id : string
  ; import_id : string
  ; mutable rows_db : Sqlite.db option
  ; mutable rows_opening : Sqlite.db Db_worker_effect.t option
  ; repo : string
  ; total_datoms : int option
  }

let import_state : import_state option ref = ref None

let stale_import_exn repo graph_id import_id =
  Sync_util.ex_info "stale db sync import"
    [ Wire.Keyword "type", Wire.Keyword "db-sync/stale-import"
    ; Wire.Keyword "repo", Wire.String repo
    ; Wire.Keyword "graph-id", Wire.String graph_id
    ; Wire.Keyword "import-id", Wire.String import_id ]

let import_state_of repo graph_id import_id : import_state =
  match !import_state with
  | Some state
    when state.import_id = import_id
         && (repo = "" || state.repo = repo)
         && state.graph_id = graph_id ->
      state
  | _ -> raise (stale_import_exn repo graph_id import_id)

let is_stale_import (e : exn) : bool =
  match e with
  | Dispatcher.Exn_info (_, kvs) ->
      Wire.get "type" (Wire.Map kvs)
      = Some (Wire.Keyword "db-sync/stale-import")
  | _ -> false

let close_import_rows_db repo rows_db : unit Db_worker_effect.t =
  Option.iter (fun db ->
      try Sqlite.close db with error ->
        Worker_log.warn "db-sync/close-import-db-failed"
          [ "error", Printexc.to_string error ]) rows_db;
  if Sqlite.pooled_runtime () then
    (* the rows file lives inside the download-import pool —
       remove-storage-pool! drops the whole pool *)
    Db_worker_effect.catch
      (Sqlite.remove_vfs ~repo:("download-import-" ^ repo))
      (fun _ -> Db_worker_effect.pure ())
  else
    let path = import_rows_path repo in
    File_sys.exists path >>= fun exists ->
    if exists then File_sys.remove path else Db_worker_effect.pure ()

let close_import_state (state : import_state) =
  (match state.rows_opening with
   | Some opening ->
       Db_worker_effect.catch
         (opening >>= fun db -> Db_worker_effect.pure (Some db))
         (fun _ -> Db_worker_effect.pure None)
   | None -> Db_worker_effect.pure state.rows_db)
  >>= fun rows_db ->
  close_import_rows_db state.repo rows_db

let close_import_state_for_repo repo : unit Db_worker_effect.t =
  match !import_state with
  | Some state when state.repo = repo ->
      import_state := None;
      close_import_state state
  | _ -> Db_worker_effect.pure ()

let clear_import_state import_id : unit Db_worker_effect.t =
  match !import_state with
  | Some state when state.import_id = import_id ->
      import_state := None;
      close_import_state state
  | _ -> Db_worker_effect.pure ()

(* ---------- rows sqlite (temp kvs for streamed snapshot rows) ---------- *)

let create_import_rows_db ?(filename = "/download-import.sqlite") repo
    : Sqlite.db Db_worker_effect.t =
  let open_rows =
    if Sqlite.pooled_runtime () then
      let name = Graph_dir.pool_name ("download-import-" ^ repo) in
      Sqlite.prepare_pool ~name >>= fun () ->
      Db_worker_effect.pure (Sqlite.open_db_pool ~name ~path:filename)
    else
      (* An empty filename opens a SQLite temporary database that can spill
         to disk and is automatically deleted when the connection closes. *)
      Db_worker_effect.pure (Sqlite.open_db ~path:"")
  in
  open_rows >>= fun db ->
  (try
     Graph_store.create_kvs_table db;
     Db_worker_effect.pure db
   with error ->
     Sqlite.close db;
     Db_worker_effect.error error)

(* import-rows-batch! — rows are (addr, content, addresses) triples *)
let write_import_rows rows_db (rows : (int * string * string option) list) =
  Sqlite.transaction rows_db (fun () ->
      List.iter
        (fun (addr, content, addresses) ->
           let addresses_bind =
             match addresses with Some a -> Sqlite.Text a | None -> Sqlite.Null
           in
           Sqlite.exec rows_db
             ~sql:
               ("INSERT INTO kvs (addr, content, addresses) "
                ^ "values (?, ?, ?) "
                ^ "on conflict(addr) do update set content = ?, \
                   addresses = ?")
             ~bind:
               [| Sqlite.Integer (Int64.of_int addr)
                ; Sqlite.Text content
                ; addresses_bind
                ; Sqlite.Text content
                ; addresses_bind |])
        rows)

(* ---------- datoms import ---------- *)

let snapshot_local_only_attr a = a = "block/tx-id"

let attr_ns (a : string) : string option =
  match String.index_opt a '/' with
  | Some i -> Some (String.sub a 0 i)
  | None -> None

(* import-datoms-batch! — batch is a list of datom wire forms *)
let import_datoms_batch (conn : conn) aes_key graph_e2ee
    (datoms : Wire.t list) : unit Db_worker_effect.t =
  (if graph_e2ee then
     Sync_deps.require "decrypt_snapshot_datoms_batch"
       Sync_deps.decrypt_snapshot_datoms_batch aes_key datoms
   else Db_worker_effect.pure datoms)
  >>= fun datoms_batch ->
  let datoms =
    List.filter_map
      (fun w -> try Some (Ds_wire.datom_of_transit w) with _ -> None)
      datoms_batch
  in
  let datoms =
    List.filter
      (fun (d : datom) -> not (snapshot_local_only_attr d.a))
      datoms
  in
  let block_eids =
    List.fold_left
      (fun acc (d : datom) ->
         if d.a = "block/uuid" then Int_set.add d.e acc else acc)
      Int_set.empty datoms
  in
  let datom_to_tx (d : datom) : Wire.t =
    Wire.Array
      [ Wire.Keyword "db/add"; Wire.Int d.e; Wire.Keyword d.a
      ; Ds_wire.transit_of_value d.v ]
  in
  let schema_tx, regular_tx =
    List.fold_left
      (fun (s, r) (d : datom) ->
         let tx = datom_to_tx d in
         if attr_ns d.a = Some "db" then (tx :: s, r) else (s, tx :: r))
      ([], []) datoms
  in
  let tx_id = (Conn.db conn).Datascript.max_tx + 1 in
  let block_tx_ids =
    Int_set.fold
      (fun eid acc ->
         Wire.Array
           [ Wire.Keyword "db/add"; Wire.Int eid
           ; Wire.Keyword "block/tx-id"; Wire.Int tx_id ]
         :: acc)
      block_eids []
  in
  let tx_data =
    List.rev schema_tx @ List.rev regular_tx @ block_tx_ids
  in
  (match tx_data with
   | [] -> ()
   | _ ->
       (* cljs replays snapshot datoms through datascript's raw d/transact! —
          no outliner pipeline, no mid-import db validation: refs and
          property-typing datoms can legitimately land in later batches, so
          validating each partial state reports false cross-batch errors *)
       ignore
         (Db_transact.transact conn tx_data
            [ "sync-download-graph?", Bool true
            ; "skip-validate-db?", Bool true ]));
  Db_worker_effect.pure ()

let schema_datom ident_eids schema_version_eid (d : datom) : bool =
  d.e = schema_version_eid
  || (Int_set.mem d.e ident_eids
      && (d.a = "db/ident" || attr_ns d.a = Some "db"))

(* snapshot-datoms-in-import-order — schema datoms first, then the rest.
   Streaming avoids materializing the whole Eavt index; the second pass is
   cheap relative to replaying the datoms and keeps peak memory bounded. *)
let snapshot_datoms_in_import_order (conn : conn) : datom Seq.t =
  let db = Conn.db conn in
  let schema_version_eid =
    match entid_ref db (Ident "logseq.kv/schema-version") with
    | Some id -> id
    | None -> -1
  in
  let ident_eids =
    Seq.fold_left
      (fun acc (d : datom) -> Int_set.add d.e acc)
      Int_set.empty
      (datoms db Aevt ~a:"db/ident" ())
  in
  let is_schema d = schema_datom ident_eids schema_version_eid d in
  let schema_datoms =
    datoms db Eavt ()
    |> Seq.fold_left
         (fun acc d -> if is_schema d then d :: acc else acc)
         []
    |> List.rev
  in
  Seq.append
    (List.to_seq schema_datoms)
    (Seq.filter (fun d -> not (is_schema d)) (datoms db Eavt ()))

(* A repair fetches a snapshot for an already-open graph. Its progress
   belongs to sync, not to the user-initiated graph download lifecycle. *)
let log_snapshot ~repairing =
  Sync_log_and_state.add_rtc_log
    (if repairing then "rtc.log/repair" else "rtc.log/download")

let log_import_progress ~log graph_id total_datoms imported_datoms =
  let message =
    match total_datoms with
    | Some total -> Printf.sprintf "Importing data %d/%d" imported_datoms total
    | None -> Printf.sprintf "Importing data %d" imported_datoms
  in
  log
    (Wire.Map
       [ Wire.Keyword "sub-type", Wire.Keyword "download-progress"
       ; Wire.Keyword "graph-uuid", Wire.String graph_id
       ; Wire.Keyword "message", Wire.String message ])

let snapshot_import_batch_size = 10000

let missing_snapshot_root = Failure "snapshot is missing its DataScript root"

let replay_imported_rows ~log ~conn ~graph_id ~graph_e2ee ~aes_key ?total_datoms
    ?(check_current = fun () -> ()) rows_db
    : unit Db_worker_effect.t =
  let source_conn =
    match Common_sqlite.restore_storage_conn (Graph_store.storage rows_db) with
    | Some source -> source
    | None -> raise missing_snapshot_root
  in
  let remaining = ref (snapshot_datoms_in_import_order source_conn) in
  let next_datom () =
    let seq = !remaining in
    match seq () with
    | Seq.Nil -> None
    | Seq.Cons (d, rest) ->
        remaining := rest;
        Some d
  in
  let done_task, done_resolver = Db_worker_effect.wait () in
  let rec step imported_datoms =
    try
      check_current ();
      let rec take acc n =
        if n >= snapshot_import_batch_size then List.rev acc
        else
          match next_datom () with
          | None -> List.rev acc
          | Some d -> take (d :: acc) (n + 1)
      in
      let batch = take [] 0 in
      if batch = [] then Db_worker_effect.wakeup done_resolver ()
      else begin
        let imported_datoms = imported_datoms + List.length batch in
        Db_worker_effect.on_any
          (Db_worker_effect.pure () >>= fun () ->
           import_datoms_batch conn aes_key graph_e2ee (List.map Ds_wire.transit_of_datom batch)
           >>= fun () ->
           log_import_progress ~log graph_id total_datoms imported_datoms;
           Db_worker_effect.sleep 0.)
          (fun () -> step imported_datoms)
          (fun e -> Db_worker_effect.reject done_resolver e)
      end
    with error -> Db_worker_effect.reject done_resolver error
  in
  step 0;
  done_task

(* ---------- lifecycle ---------- *)

let require_thread_fn (r : 'a option ref) name : 'a =
  match !r with
  | Some f -> f
  | None ->
      Sync_util.fail_fast "db-sync/missing-field"
        (Wire.Map [ (Wire.Keyword "field", Wire.Keyword name) ])

(* complete-datoms-import! *)
let complete_datoms_import ?(save_cursor = true) ?(repairing = false)
    repo graph_id remote_tx : unit Db_worker_effect.t =
  Db_worker_effect.catch
    ((match Worker_state.sqlite_conn_of repo Search with
      | Some search_db ->
          Sync_deps.require "search_truncate_table"
            Sync_deps.search_truncate_table search_db
      | None -> ());
     log_snapshot ~repairing
       (Wire.Map
          [ Wire.Keyword "sub-type", Wire.Keyword "download-progress"
          ; Wire.Keyword "graph-uuid", Wire.String graph_id
          ; Wire.Keyword "message", Wire.String "Saving data to DB" ]);
     Db_worker_effect.catch
       (require_thread_fn Sync_deps.rehydrate_large_titles
          "thread-api/db-sync-rehydrate-large-titles" repo graph_id)
       (fun e ->
          Worker_log.error "rehydrate-large-title-failed"
            [ ("error", Printexc.to_string e) ];
          Db_worker_effect.pure ())
     >>= fun () ->
     (match Worker_state.sqlite_conn_of repo Db with
      | Some db ->
          Sqlite.exec db ~sql:"PRAGMA wal_checkpoint(TRUNCATE)" ~bind:[||]
      | None -> ());
     if save_cursor then Sync_client_op.update_local_tx repo remote_tx;
     log_snapshot ~repairing
       (Wire.Map
          [ Wire.Keyword "sub-type", Wire.Keyword "download-completed"
          ; Wire.Keyword "graph-uuid", Wire.String graph_id
          ; Wire.Keyword "message", Wire.String "Graph is ready!" ]);
     if not repairing then
       Broadcast.to_clients ~kind:"add-repo"
         ~transit_payload:
           (Transit_codec.to_string
              (Wire.Array
                 [ Wire.Keyword "add-repo"
                 ; Wire.Map [ (Wire.Keyword "repo", Wire.String repo) ] ]));
     Db_worker_effect.pure ())
    (fun e ->
       Worker_log.error "complete-datoms-import-failed"
         [ ("error", Printexc.to_string e) ];
       Db_worker_effect.error e)

let fetch_import_key repo graph_id graph_e2ee : Wire.t Db_worker_effect.t =
  if not graph_e2ee then Db_worker_effect.pure Wire.Nil
  else
    Sync_deps.require "fetch_graph_aes_key_for_download"
      Sync_deps.fetch_graph_aes_key_for_download repo graph_id
    >>= function
    | Wire.Nil ->
        Sync_util.fail_fast "db-sync/missing-field"
          (Wire.Map
             [ Wire.Keyword "repo", Wire.String repo
             ; Wire.Keyword "field", Wire.Keyword "aes-key" ])
    | key -> Db_worker_effect.pure key

let reset_import_repo repo =
  let close_db = require_thread_fn Sync_deps.close_db "thread-api/db-sync-close-db" in
  let unlink_db = require_thread_fn Sync_deps.unlink_db "thread-api/unsafe-unlink-db" in
  let invalidate_search =
    require_thread_fn Sync_deps.invalidate_search_db "thread-api/db-sync-invalidate-search-db"
  in
  close_db repo >>= fun () ->
  unlink_db repo >>= fun () -> invalidate_search repo

let open_import_repo repo =
  let create_or_open =
    require_thread_fn Sync_deps.create_or_open_db "thread-api/create-or-open-db"
  in
  create_or_open repo
    (Wire.Map
       [ Wire.Keyword "close-other-db?", Wire.Bool true
       ; Wire.Keyword "sync-download-graph?", Wire.Bool true ])

(* prepare-import! — total-datoms optionally recorded on the state *)
let prepare_import repo reset graph_id graph_e2ee_opt ?total_datoms ()
    : Wire.t Db_worker_effect.t =
  let graph_e2ee =
    match graph_e2ee_opt with
    | Some b -> b
    | None -> true
  in
  fetch_import_key repo graph_id graph_e2ee >>= fun aes_key ->
  Db_worker_effect.catch
    (let close_db_f =
       require_thread_fn Sync_deps.close_db "thread-api/db-sync-close-db"
     in
     (match !import_state with
      | Some state ->
          import_state := None;
          close_import_state state >>= fun () -> close_db_f state.repo
      | None -> Db_worker_effect.pure ())
     >>= fun () ->
     import_state := None;
     (if reset then reset_import_repo repo else Db_worker_effect.pure ()) >>= fun () ->
     let import_id = Uuid_gen.uuid () in
     open_import_repo repo >>= fun _ ->
     match Worker_state.datascript_conn repo with
     | None ->
         Sync_util.fail_fast "db-sync/missing-field"
           (Wire.Map
              [ Wire.Keyword "repo", Wire.String repo
              ; Wire.Keyword "field", Wire.Keyword "datascript-conn" ])
     | Some conn ->
         import_state :=
           Some
             { aes_key
             ; conn
             ; graph_e2ee
             ; graph_id
             ; import_id
             ; rows_db = None
             ; rows_opening = None
             ; repo
             ; total_datoms };
         Db_worker_effect.pure
           (Wire.Map
              [ (Wire.Keyword "import-id", Wire.String import_id) ]))
    (fun e ->
       import_state := None;
       Db_worker_effect.error e)

(* import-rows-chunk! *)
let import_rows_chunk (rows : (int * string * string option) list)
    graph_id import_id : bool Db_worker_effect.t =
  Db_worker_effect.catch
    (let state = import_state_of "" graph_id import_id in
     (match state.rows_db with
      | Some _ -> Db_worker_effect.pure ()
      | None ->
          let opening =
            match state.rows_opening with
            | Some opening -> opening
            | None ->
                let opening = Db_worker_effect.pure () >>= fun () ->
                  create_import_rows_db state.repo
                in
                state.rows_opening <- Some opening;
                opening
          in
          opening >>= fun rows_db ->
          let state = import_state_of "" graph_id import_id in
          state.rows_db <- Some rows_db;
          state.rows_opening <- None;
          Db_worker_effect.pure ())
     >>= fun () ->
     let state = import_state_of "" graph_id import_id in
     (match state.rows_db with
      | Some db -> write_import_rows db rows
      | None ->
          raise
            (Sync_util.ex_info "missing import rows db"
               [ Wire.Keyword "type", Wire.Keyword "db-sync/missing-field"
               ; Wire.Keyword "field", Wire.Keyword "rows-db" ]));
     Db_worker_effect.pure true)
    (fun e ->
       (if is_stale_import e then Db_worker_effect.pure ()
        else clear_import_state import_id)
       >>= fun () ->
       Db_worker_effect.error e)

(* finalize-import! *)
let finalize_import repo graph_id remote_tx import_id : unit Db_worker_effect.t =
  Db_worker_effect.catch
    (let state = import_state_of repo graph_id import_id in
     let check_current () = ignore (import_state_of repo graph_id import_id) in
     (match state.rows_opening with
      | Some opening -> opening >>= fun rows_db -> Db_worker_effect.pure (Some rows_db)
      | None -> Db_worker_effect.pure state.rows_db)
     >>= fun rows_db ->
     check_current ();
     (match rows_db with
      | Some rows_db ->
          let flags = Db_tx.flags_of state.conn in
          let skip_store = flags.skip_store in
          flags.skip_store <- true;
          Db_worker_effect.finally
            (Db_worker_effect.pure () >>= fun () ->
             replay_imported_rows ~log:(log_snapshot ~repairing:false)
               ~conn:state.conn ~graph_id ~graph_e2ee:state.graph_e2ee
               ~aes_key:state.aes_key ?total_datoms:state.total_datoms ~check_current rows_db
             >>= fun () ->
             check_current ();
             (match Datascript.storage (Conn.db state.conn) with
              | Some storage ->
                  ignore (Datascript.reset_schema state.conn (Datascript.schema (Conn.db state.conn)));
                  Datascript.store_tail storage []
              | None -> ());
             Db_worker_effect.pure ())
            (fun () -> flags.skip_store <- skip_store; Db_worker_effect.pure ())
      | None -> Db_worker_effect.pure ())
     >>= fun () ->
     (* cljs graph validate reuses the live conn (create-or-open-db
        early-returns), so the open-time heal never sees imported
        datoms; heal the instant attrs here once the replay lands. *)
     Worker_db_fix.heal_instant_values state.conn;
     (* Open-time schema repair is intentionally skipped while the conn is
        empty. Run it once replayed snapshot datoms are present, without
        recording the canonical repair as a user operation. *)
     Worker_db_fix.check_and_fix_schema
       ~tx_meta:[ "persist-op?", Bool false ] state.conn;
     complete_datoms_import repo graph_id remote_tx >>= fun () ->
     clear_import_state import_id)
    (fun e ->
       (if is_stale_import e then Db_worker_effect.pure ()
        else clear_import_state import_id)
       >>= fun () ->
       Db_worker_effect.error e)

let install_snapshot ?receipts ~source ~graph_id ~generation ~t ~before_replace target =
  let rec copy_after lower_bound =
    let where, bind =
      match lower_bound with
      | None -> "", [||]
      | Some addr -> " where addr > ?", [| addr |]
    in
    (* Transfer pages between handles without allocating a full graph blob. *)
    let rows =
      Sqlite.query source
        ~sql:("select addr, content, addresses from kvs" ^ where ^ " order by addr limit 64")
        ~bind
    in
    match rows with
    | [] -> ()
    | _ ->
        let last_addr =
          List.fold_left
            (fun _ row ->
               Sqlite.exec target
                 ~sql:"insert into kvs (addr, content, addresses) values (?, ?, ?)" ~bind:row;
               row.(0))
            Sqlite.Null rows
        in
        copy_after (Some last_addr)
  in
  Sync_journal_store.with_durable_write target (fun () ->
      Sqlite.transaction target (fun () ->
          before_replace ();
          Sqlite.exec target ~sql:"delete from kvs" ~bind:[||];
          copy_after None;
          Sync_journal_store.mark_snapshot_install ?receipts target ~graph_id ~generation ~t))

(* ---------- snapshot download ---------- *)

let kv_row ident v : Wire.t =
  Wire.Map
    [ Wire.Keyword "db/ident", Wire.Keyword ident
    ; Wire.Keyword "kv/value", v ]

let set_graph_sync_metadata conn graph_id graph_e2ee =
  let db0 = Conn.db conn in
  Worker_log.error "db-sync/set-kvs-pre"
    [ "max-eid", string_of_int db0.Datascript.max_eid
    ; "resolved"
    , String.concat ","
        (List.map
           (fun ident ->
             match
               Datascript.entid db0 "db/ident" (Datascript.Keyword ident)
             with
             | Some e -> ident ^ "=" ^ string_of_int e
             | None -> ident ^ "=NONE")
           [ "logseq.kv/graph-uuid"; "logseq.kv/graph-remote?"
           ; "logseq.kv/graph-rtc-e2ee?" ]) ];
  ignore
    (Db_transact.transact conn
       [ kv_row "logseq.kv/graph-uuid" (Uuid graph_id)
       ; kv_row "logseq.kv/graph-remote?" (Bool true)
       ; kv_row "logseq.kv/graph-rtc-e2ee?" (Bool graph_e2ee) ]
       [ ("persist-op?", Bool false) ])

let build_downloaded_graph ?(log = log_snapshot ~repairing:false) graph_id graph_e2ee aes_key rows_db target_db =
  let conn = Datascript.create_conn ~schema:(Db_schema.schema ())
      ~storage:(Graph_store.storage target_db) () in
  replay_imported_rows ~log ~conn ~graph_id ~graph_e2ee ~aes_key rows_db >>= fun () ->
  Worker_db_fix.heal_instant_values conn;
  (* The candidate conn is detached from the live graph, so canonical schema
     repair here cannot become a local operation; it must happen before the
     snapshot is installed. *)
  Worker_db_fix.check_and_fix_schema conn;
  set_graph_sync_metadata conn graph_id graph_e2ee;
  Db_worker_effect.pure (Conn.db conn)

(* Ask the server to verify its own stored digest, never to adopt ours. *)
let verify_server_checksum ~base ~graph_id ~t ~expected ~actual =
  if expected = actual then Db_worker_effect.pure actual
  else
    let body = Json_codec.encode (Wire.kw_map
        [ "t", Wire.Int t
        ; "server-checksum", Wire.String expected
        ; "checksum", Wire.String actual ]) in
    Db_worker_effect.catch
      (Sync_util.fetch_json (base ^ "/sync/" ^ graph_id ^ "/checksum/verify")
         ~meth:"POST" ~headers:[ "content-type", "application/json" ] ~body ()
       >>= fun reply ->
       match Wire.get "t" reply, Wire.get "checksum" reply with
       | Some (Wire.Int head), Some (Wire.String digest)
         when head = t && Db_sync_checksum.valid_checksum digest ->
           Db_worker_effect.pure (String.lowercase_ascii digest)
       | _ -> Db_worker_effect.error (Failure "Invalid checksum verification response"))
      (fun error ->
         (* Older servers have no verification endpoint. Keep the original
            comparison and snapshot recovery behavior during rollout. *)
         if Wire.get "status" (Sync_util.ex_data error) = Some (Wire.Int 404)
         then Db_worker_effect.pure expected
         else Db_worker_effect.error error)

let verify_snapshot_checksum ~base ~graph_id ~t db = function
  | None -> Db_worker_effect.pure None
  | Some expected ->
      let actual = Db_sync_checksum.recompute_checksum db in
      verify_server_checksum ~base ~graph_id ~t ~expected ~actual >>= fun verified ->
      if actual <> verified then
        Db_worker_effect.error (Sync_util.ex_info "snapshot checksum mismatch"
          [ Wire.Keyword "expected-checksum", Wire.String verified
          ; Wire.Keyword "actual-checksum", Wire.String actual ])
      else Db_worker_effect.pure (Some (actual, db.max_tx))

(* snapshot row wire form -> (addr, content, addresses) *)
let row_of_wire (w : Wire.t) : int * string * string option =
  match w with
  | Wire.Array [ addr; content; addresses ]
  | Wire.List [ addr; content; addresses ] ->
      let addr =
        match addr with
        | Wire.Int n -> n
        | Wire.Int64 n -> Int64.to_int n
        | Wire.Float f -> int_of_float f
        | _ -> invalid_arg "snapshot row addr must be int"
      in
      let content =
        match content with
        | Wire.String s -> s
        | _ -> invalid_arg "snapshot row content must be string"
      in
      let addresses =
        match addresses with
        | Wire.String s -> Some s
        | _ -> None
      in
      (addr, content, addresses)
  | _ -> invalid_arg "snapshot row must be [addr content addresses]"

(* <stream-snapshot-row-batches! — framed rows through [on_batch] in
   [batch_size] chunks. Fetch can leave a stale gzip header after decoding,
   and snapshot URLs can serve gzip bytes without that header. *)
let stream_snapshot_row_batches ?expected_rows read_fn batch_size
    (on_batch : (int * string * string option) list -> unit Db_worker_effect.t)
    : unit Db_worker_effect.t =
  let state = Db_sync_snapshot.framed_state () in
  let pending = Queue.create () in
  let first_chunk = ref true in
  let received = ref 0 in
  let count_error expected =
    Sync_util.ex_info "snapshot stream row count mismatch"
      [ Wire.Keyword "expected", Wire.Int expected
      ; Wire.Keyword "received", Wire.Int !received ]
  in
  let rec flush_pending () : unit Db_worker_effect.t =
    if Queue.length pending >= batch_size then begin
      let rec take acc n =
        if n >= batch_size || Queue.is_empty pending then List.rev acc
        else take (Queue.pop pending :: acc) (n + 1)
      in
      on_batch (take [] 0) >>= flush_pending
    end
    else Db_worker_effect.pure ()
  in
  let process_chunk chunk : unit Db_worker_effect.t =
    let rows = Db_sync_snapshot.parse_framed_chunk state chunk in
    received := !received + List.length rows;
    match expected_rows with
    | Some expected when !received > expected -> Db_worker_effect.error (count_error expected)
    | _ ->
        List.iter (fun row -> Queue.add (row_of_wire row) pending) rows;
        flush_pending ()
  in
  let rec collect acc =
    read_fn () >>= function
    | None -> Db_worker_effect.pure (String.concat "" (List.rev acc))
    | Some c -> collect (c :: acc)
  in
  let rec read_prefix prefix =
    if String.length prefix >= 2 then Db_worker_effect.pure (Some prefix)
    else read_fn () >>= function
      | Some chunk -> read_prefix (prefix ^ chunk)
      | None -> Db_worker_effect.pure (if prefix = "" then None else Some prefix)
  in
  let read_next () = if !first_chunk then read_prefix "" else read_fn () in
  let finish () =
    let tail =
      if Buffer.length state.buf > state.pos then
        List.map row_of_wire (Db_sync_snapshot.finalize_framed_buffer state)
      else []
    in
    received := !received + List.length tail;
    match expected_rows with
    | Some expected when expected <> !received -> Db_worker_effect.error (count_error expected)
    | _ ->
        let pending_rows = Queue.fold (fun acc row -> row :: acc) [] pending in
        match List.rev_append pending_rows tail with
        | [] -> Db_worker_effect.pure ()
        | rows -> on_batch rows
  in
  let done_task, done_resolver = Db_worker_effect.wait () in
  (* flat step driver: each iteration completes its own task and the
     next chunk is scheduled from the callback — a recursive
     [process_chunk >>= loop] chain would leave the result of every
     earlier iteration bound to the next one's resolution, and that
     deep unwind chain never fully propagated on large snapshots. *)
  let rec step () : unit =
    let advance =
      Db_worker_effect.pure () >>= read_next >>= function
      | None -> finish () >>= fun () -> Db_worker_effect.pure false
      | Some chunk ->
          let decode_gzip = !first_chunk && gzip_bytes chunk in
          first_chunk := false;
          (if decode_gzip then collect [ chunk ] >>= Compression.gzip_decode
           else Db_worker_effect.pure chunk)
          >>= process_chunk >>= fun () -> Db_worker_effect.pure true
    in
    Db_worker_effect.on_any advance
      (fun more -> if more then step () else Db_worker_effect.wakeup done_resolver ())
      (fun e -> Db_worker_effect.reject done_resolver e)
  in
  step ();
  done_task

type repair_basis =
  { conn : conn
  ; generation : string
  ; cursor : int
  ; through : int
  ; expected_checksum : string option
  ; is_current : unit -> bool }

let require_repair_basis repo graph_id basis =
  if not (basis.is_current ())
     || not (Option.exists (( == ) basis.conn) (Sync_state.confirmed_conn repo))
     || Sync_client_op.get_graph_uuid repo <> Some graph_id
     || Sync_client_op.journal_generation repo <> basis.generation
     || Sync_client_op.get_local_tx repo <> Some basis.cursor
  then
    raise
      (Sync_util.ex_info "The graph changed during snapshot repair"
         [ Wire.Keyword "code", Wire.Keyword "snapshot-repair-concurrent-change" ])

let fetch_snapshot_receipts ~base ~graph_id ~through ids =
  let rec take n batch rest =
    match n, rest with
    | _, [] | 0, _ -> List.rev batch, rest
    | _, id :: tail -> take (n - 1) (id :: batch) tail
  in
  let rec fetch acc = function
    | [] -> Db_worker_effect.pure acc
    | remaining ->
        let batch, rest = take 64 [] remaining in
        let url = Printf.sprintf "%s/sync/%s/tx/receipts?through=%d%s" base graph_id through
            (String.concat "" (List.map (fun id -> "&tx-id=" ^ Sync_transport.uri_encode id) batch)) in
        Sync_util.fetch_json url () >>= fun page ->
        let page = Db_sync_coerce.tx_receipts_page page in
        if page.Db_sync_coerce.receipts_through <> through then
          failwith "Invalid receipt position for snapshot repair";
        let requested = Sync_state.SSet.of_list batch in
        let acc =
          List.fold_left
            (fun acc receipt ->
               let id = receipt.Db_sync_coerce.receipt_tx_id in
               let t = receipt.Db_sync_coerce.receipt_position in
               if t = 0 || t > through || not (Sync_state.SSet.mem id requested) then
                 failwith "Invalid snapshot repair receipt";
               (id, t) :: acc)
            acc page.Db_sync_coerce.receipts_entries
        in
        fetch acc rest
  in
  fetch [] ids

let download_snapshot ?repair ~fresh repo graph_id graph_e2ee
    : Wire.t Db_worker_effect.t =
  match http_base () with
  | Some base when repo <> "" && graph_id <> "" && base <> "" ->
      let repairing = Option.is_some repair in
      let log = log_snapshot ~repairing in
      let stage = ref "init" in
      let owns_fresh_target = ref false in
      let generation = Uuid_gen.uuid () in
      let staging_repo = repo ^ "-" ^ generation in
      let staged_rows = ref None in
      let received_snapshot = ref None in
      let stage_rows rows =
        (match !staged_rows with
         | Some db -> Db_worker_effect.pure db
         | None ->
             create_import_rows_db staging_repo >>= fun db ->
             staged_rows := Some db;
             Db_worker_effect.pure db)
        >>= fun db ->
        write_import_rows db rows;
        Db_worker_effect.pure ()
      in
      let close_staged_rows () =
        Db_worker_effect.catch (close_import_rows_db staging_repo !staged_rows)
          (fun e ->
             Worker_log.error "db-sync/download-cleanup-failed"
               [ "repo", repo; "error", Printexc.to_string e ];
             Db_worker_effect.pure ())
      in
      let target_exists () =
        Sync_util.ex_info "download target already exists"
          [ Wire.Keyword "repo", Wire.String repo
          ; Wire.Keyword "code", Wire.Keyword "graph-download-target-exists" ]
      in
      let check_target () =
        if not fresh then Db_worker_effect.pure ()
        else
          Sqlite.db_exists ~repo >>= fun exists ->
          if exists then Db_worker_effect.error (target_exists ())
          else Db_worker_effect.pure ()
      in
      let download = Db_worker_effect.catch
        (check_target () >>= fun () ->
         log
           (Wire.Map
              [ Wire.Keyword "sub-type", Wire.Keyword "download-progress"
              ; Wire.Keyword "graph-uuid", Wire.String graph_id
              ; Wire.Keyword "message"
              , Wire.String "Preparing graph snapshot download" ]);
         stage := "fetch-snapshot-download";
         Sync_util.fetch_json
           (base ^ "/sync/" ^ graph_id ^ "/snapshot/download")
           ~response_schema:"sync/snapshot-download" ()
         >>= fun snapshot_resp ->
         stage := "prepare-e2ee";
         fetch_import_key repo graph_id graph_e2ee >>= fun aes_key ->
         stage := "fetch-snapshot-stream";
         let url =
           match Wire.get "url" snapshot_resp with
           | Some (Wire.String u) -> snapshot_stream_url ~base ~graph_id u
           | _ ->
               raise
                 (Sync_util.ex_info "snapshot download missing url"
                    [ Wire.Keyword "repo", Wire.String repo ])
         in
         (match !Sync_deps.http_send_stream with
          | Some f -> f
          | None -> Http_bytes.send_stream)
           { Http_bytes.url
           ; method_ = "GET"
           ; headers = ("accept", "application/transit+json") :: Sync_util.auth_headers ()
           ; body = None }
           (fun status headers read ->
              let header name =
                List.find_map (fun (key, value) ->
                    if String.lowercase_ascii key = name then Some value else None)
                  headers
              in
              let parse_count value =
                if value <> "" && String.for_all (function '0' .. '9' -> true | _ -> false) value
                then int_of_string_opt value
                else None
              in
              log
                (Wire.Map
                   [ Wire.Keyword "sub-type"
                   , Wire.Keyword "download-progress"
                   ; Wire.Keyword "graph-uuid", Wire.String graph_id
                   ; Wire.Keyword "message"
                   , Wire.String "Start downloading graph snapshot" ]);
              (if status < 200 || status >= 300 then
                Db_worker_effect.error
                  (Sync_util.ex_info "snapshot download failed"
                     [ Wire.Keyword "repo", Wire.String repo
                     ; Wire.Keyword "status", Wire.Int status ])
              else
                match header "x-snapshot-t" with
                | None ->
                    Db_worker_effect.error
                      (Sync_util.ex_info "missing snapshot stream journal position"
                         [ Wire.Keyword "repo", Wire.String repo ])
                | Some value ->
                    (match parse_count value with
                     | Some t -> Db_worker_effect.pure t
                     | None ->
                         Db_worker_effect.error
                           (Sync_util.ex_info
                              "invalid snapshot stream journal position"
                              [ Wire.Keyword "repo", Wire.String repo
                              ; Wire.Keyword "remote-tx", Wire.String value ])))
              >>= fun position ->
              (match header "x-snapshot-checksum" with
               | None -> Db_worker_effect.pure None
               | Some checksum when Db_sync_checksum.valid_checksum checksum ->
                   Db_worker_effect.pure (Some (String.lowercase_ascii checksum))
               | Some _ ->
                   Db_worker_effect.error
                     (Sync_util.ex_info "invalid snapshot checksum"
                        [ Wire.Keyword "repo", Wire.String repo ]))
              >>= fun checksum ->
              (match header "x-snapshot-row-count" with
               | None -> Db_worker_effect.pure None
               | Some value ->
                   (match parse_count value with
                    | Some count -> Db_worker_effect.pure (Some count)
                    | None ->
                        Db_worker_effect.error
                          (Sync_util.ex_info "invalid snapshot stream row count"
                             [ Wire.Keyword "repo", Wire.String repo
                             ; Wire.Keyword "row-count", Wire.String value ])))
              >>= fun expected_rows ->
              stage := "stream-snapshot";
              let read =
                match header "content-encoding",
                      Option.bind (header "content-length") int_of_string_opt with
                | (None | Some "identity"), Some total when total > 0 ->
                    let loaded = ref 0 in
                    let last_percent = ref 0 in
                    fun () ->
                      read () >>= fun chunk ->
                      Option.iter (fun bytes ->
                        loaded := !loaded + String.length bytes;
                        let percent = min 100
                            (int_of_float (100. *. float_of_int !loaded /. float_of_int total)) in
                        if percent > !last_percent then begin
                          last_percent := percent;
                          log
                            (Wire.Map
                               [ Wire.Keyword "sub-type", Wire.Keyword "download-bytes"
                               ; Wire.Keyword "graph-uuid", Wire.String graph_id
                               ; Wire.Keyword "percent", Wire.Int percent ])
                        end) chunk;
                      Db_worker_effect.pure chunk
                | _ -> read
              in
              stream_snapshot_row_batches ?expected_rows read 25000 stage_rows
              >>= fun () ->
              received_snapshot := Some (position, checksum);
              Db_worker_effect.pure ())
         >>= fun () ->
         let remote_tx, snapshot_checksum = Option.get !received_snapshot in
         log
           (Wire.Map
              [ Wire.Keyword "sub-type", Wire.Keyword "download-progress"
              ; Wire.Keyword "graph-uuid", Wire.String graph_id
              ; Wire.Keyword "message"
              , Wire.String "Graph snapshot downloaded" ]);
         (match !staged_rows with
          | Some db ->
              (* Finish decoding, decrypting and building in detached storage
                 before replacing the live graph or its outbox. *)
              stage := "build-snapshot";
              create_import_rows_db ~filename:"/download-graph.sqlite" staging_repo
              >>= fun candidate ->
              Db_worker_effect.finally
                (Db_worker_effect.pure () >>= fun () ->
                 build_downloaded_graph ~log graph_id graph_e2ee aes_key db candidate
                 >>= fun downloaded ->
                 stage := "verify-snapshot";
                 verify_snapshot_checksum ~base ~graph_id ~t:remote_tx downloaded snapshot_checksum
                 >>= fun verified_checksum ->
                 (match repair with
                  | None -> Db_worker_effect.pure None
                  | Some basis ->
                      if verified_checksum = None || remote_tx < basis.through then
                        failwith "Snapshot repair requires a verified current snapshot";
                      (* Reinstalling a snapshot that disagrees with the socket at
                         the same cursor would restart the same repair on hello. *)
                      (match basis.expected_checksum, verified_checksum with
                       | Some expected, Some (actual, _) when remote_tx = basis.through
                           && String.lowercase_ascii expected <> actual ->
                           raise (Sync_util.ex_info "Snapshot and journal checksums disagree"
                                    [ Wire.Keyword "code", Wire.Keyword "snapshot-journal-mismatch" ])
                       | _ -> ());
                      let ids = Sync_state.with_graph_access (fun () ->
                          require_repair_basis repo graph_id basis;
                          Sync_client_op.snapshot_repair_pending_ids repo) in
                      stage := "fetch-snapshot-receipts";
                      Db_worker_effect.map Option.some
                        (fetch_snapshot_receipts ~base ~graph_id ~through:remote_tx ids))
                 >>= fun receipts ->
                 stage := "install-snapshot";
                 check_target () >>= fun () ->
                 let open_snapshot = Sync_deps.require "open_snapshot" Sync_deps.open_snapshot in
                 Sync_state.with_graph_access (fun () ->
                   Option.iter (require_repair_basis repo graph_id) repair;
                   open_snapshot repo (fun target ->
                     let before_replace () =
                       (* A graph can be created while the storage handle is opening. *)
                       if fresh then begin
                         if Sqlite.query target ~sql:"select 1 from kvs limit 1" ~bind:[||] <> [] then
                           raise (target_exists ());
                         owns_fresh_target := true
                       end
                     in
                     install_snapshot ?receipts ~source:candidate ~graph_id ~generation ~t:remote_tx ~before_replace target;
                     verified_checksum)))
                (fun () -> Sqlite.close candidate; Db_worker_effect.pure ())
              >>= fun _ ->
              owns_fresh_target := false;
              complete_datoms_import ~save_cursor:false ~repairing repo graph_id remote_tx
          | None -> Db_worker_effect.error missing_snapshot_root)
         >>= fun () ->
         if Sync_platform.desktop_owner () then begin
           Sync_state.with_graph_access (fun () ->
               Sync_client_op.mark_snapshot_assets_pending repo graph_id);
           (* A fresh download is about to release the target so the graph's
              own service can own it. Its sync startup resumes these assets. *)
           if not fresh then
             Sync_state.with_graph_access (fun () ->
                 Sync_assets.resume_pending_snapshot_assets repo graph_id)
         end;
         log
           (Wire.Map
              [ Wire.Keyword "sub-type", Wire.Keyword "download-completed"
              ; Wire.Keyword "graph-uuid", Wire.String graph_id ]);
         (if fresh then
            let close_db =
              require_thread_fn Sync_deps.close_db "thread-api/db-sync-close-db"
            in
            close_db repo
          else Db_worker_effect.pure ())
         >>= fun () ->
         Db_worker_effect.pure
           (Wire.Map
              [ Wire.Keyword "repo", Wire.String repo
              ; Wire.Keyword "graph-id", Wire.String graph_id
              ; Wire.Keyword "remote-tx", Wire.Int remote_tx
              ; Wire.Keyword "graph-e2ee?", Wire.Bool graph_e2ee ]))
        (fun e ->
           Db_worker_effect.catch
             (if !owns_fresh_target then
                let unlink_db =
                  require_thread_fn Sync_deps.unlink_db "thread-api/unsafe-unlink-db"
                in
                unlink_db repo
              else Db_worker_effect.pure ())
             (fun cleanup_error ->
                Worker_log.error "db-sync/download-cleanup-failed"
                  [ "repo", repo; "error", Printexc.to_string cleanup_error ];
                Db_worker_effect.pure ())
           >>= fun () ->
           log
             (Wire.Map
                [ Wire.Keyword "sub-type", Wire.Keyword "download-completed"
                ; Wire.Keyword "graph-uuid", Wire.String graph_id
                ; Wire.Keyword "message"
                , Wire.String "Graph snapshot download failed" ]);
           (* cljs log/error carries :graph-e2ee?, :error-stack,
              :error-cause; rethrown ex-info forwards :code from the
              inner error's ex-data and the error as cause *)
           Worker_log.error "db-sync/download-graph-by-id-failed"
             [ ("repo", repo); ("graph-id", graph_id)
             ; ("graph-e2ee?", string_of_bool graph_e2ee)
             ; ("stage", !stage)
             ; ("error", Printexc.to_string e)
             ; ("error-stack", Printexc.get_backtrace ()) ];
           Db_worker_effect.error
             (Sync_util.ex_info "db-sync download failed"
                [ Wire.Keyword "repo", Wire.String repo
                ; Wire.Keyword "graph-id", Wire.String graph_id
                ; Wire.Keyword "graph-e2ee?", Wire.Bool graph_e2ee
                ; Wire.Keyword "stage", Wire.String !stage
                ; Wire.Keyword "code"
                , (match Wire.get "code" (Sync_util.ex_data e) with
                   | Some v -> v
                   | None -> Wire.Nil)
                ; Wire.Keyword "error-message"
                , Wire.String (Sync_util.ex_message e)
                ; Wire.Keyword "error-cause", Wire.Nil ]))
      in
      Db_worker_effect.finally download close_staged_rows
  | _ ->
      Db_worker_effect.error
        (Sync_util.ex_info "db-sync missing graph download info"
           [ Wire.Keyword "repo", Wire.String repo
           ; Wire.Keyword "graph-id", Wire.String graph_id ])

let download_graph_by_id ?(fresh = false) repo graph_id graph_e2ee =
  download_snapshot ~fresh repo graph_id graph_e2ee

let repair_graph ?through ?expected_checksum ?(is_current = fun () -> true) repo =
  let graph_id, graph_e2ee, basis = Sync_state.with_graph_access (fun () ->
      let open Sync_client_op in
      match Sync_state.server_conn repo, Sync_util.get_graph_id repo with
      | Some conn, Some graph_id ->
          (match get_graph_uuid repo, get_local_tx repo, snapshot_publication repo with
           | Some local_graph_id, Some cursor, None when local_graph_id = graph_id ->
               let generation = journal_generation repo in
               let through = max cursor (Option.value through ~default:cursor) in
               graph_id, Db_sync_checksum.get_graph_rtc_e2ee (Conn.db conn),
               { conn; generation; cursor; through; expected_checksum; is_current }
           | _ -> failwith "Snapshot repair requires a published graph")
      | _ -> failwith "Snapshot repair requires an open remote graph") in
  download_snapshot ~repair:basis ~fresh:false repo graph_id graph_e2ee

(* sync-deps: platform streaming http transport *)

let init () =
  Sync_deps.http_send_stream := Some Http_bytes.send_stream
