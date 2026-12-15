(* Persistent per-graph history journal cache in the client-ops SQLite DB. *)

open Datascript

let source_local = "local"
let source_server = "server"

type row =
  { source : string
  ; version : int
  ; created_at : int64
  ; outliner_op : string option
  ; tx_id : string option
  ; username : string option
  ; page_uuids : string list
  }

type version_info =
  { version : int
  ; version_created_at : int64
  ; version_outliner_op : string option
  ; version_tx_id : string option
  ; version_username : string option
  }

let db repo = Sync_client_op.store repo

let insert_row_txn db (row : row) =
  let replacing =
    Sync_client_op.row db
      "select 1 from history_tx where source = ? and version = ?"
      [ Sqlite.Text row.source; Sqlite.Integer (Int64.of_int row.version) ]
    <> None
  in
  Sync_client_op.run db
    ( "insert into history_tx (source, version, created_at, outliner_op, tx_id, username) "
    ^ "values (?, ?, ?, ?, ?, ?) on conflict(source, version) do update set "
    ^ "created_at = excluded.created_at, outliner_op = excluded.outliner_op, "
    ^ "tx_id = excluded.tx_id, username = excluded.username" )
    [ Sqlite.Text row.source
    ; Sqlite.Integer (Int64.of_int row.version)
    ; Sqlite.Integer row.created_at
    ; Sync_client_op.text_opt row.outliner_op
    ; Sync_client_op.text_opt row.tx_id
    ; Sync_client_op.text_opt row.username ];
  if replacing then
    Sync_client_op.run db "delete from history_page where source = ? and version = ?"
      [ Sqlite.Text row.source; Sqlite.Integer (Int64.of_int row.version) ];
  List.iter
    (fun page_uuid ->
      Sync_client_op.run db
        "insert or ignore into history_page (source, page_uuid, version) values (?, ?, ?)"
        [ Sqlite.Text row.source
        ; Sqlite.Text page_uuid
        ; Sqlite.Integer (Int64.of_int row.version) ])
    (List.sort_uniq String.compare row.page_uuids)

let insert_row repo row =
  let conn = db repo in
  Sqlite.transaction conn (fun () -> insert_row_txn conn row)

let local_start_version repo ~current_version =
  let db = db repo in
  match Sync_client_op.get_meta db "history-local-start-version" with
  | Some value -> (try int_of_string value with _ -> current_version)
  | None ->
      Sync_client_op.set_meta db "history-local-start-version" (string_of_int current_version);
      current_version


let recorded_local_start_version repo =
  let db = db repo in
  match Sync_client_op.get_meta db "history-local-start-version" with
  | Some value -> (try Some (int_of_string value) with _ -> None)
  | None -> None

let record_local_tx ?(index_pages = true) repo (tx_report : tx_report) =
  ignore (local_start_version repo ~current_version:tx_report.db_before.max_tx);
  let tx_meta = tx_report.tx_meta in
  let tx_id =
    match List.assoc_opt "db-sync/tx-id" tx_meta with
    | Some (Uuid s) -> Some s
    | _ -> None
  in
  let outliner_op =
    match List.assoc_opt "outliner-op" tx_meta with
    | Some (Keyword s) -> Some s
    | _ -> None
  in
  let username =
    match List.assoc_opt "username" tx_meta with
    | Some (String s) when String.trim s <> "" -> Some s
    | _ -> (
        match Option.bind (Worker_util.get_id_token ()) Worker_util.parse_jwt with
        | Some claims -> claims.username
        | None -> None)
  in
  insert_row repo
    { source = source_local
    ; version = tx_report.db_after.max_tx
    ; created_at = Time.epoch_ms_to_int64 (Time.now ())
    ; outliner_op
    ; tx_id
    ; username
    ; page_uuids =
        (if index_pages then
           History.tx_page_uuids ~db_before:tx_report.db_before
             ~db_after:tx_report.db_after ~tx_data:tx_report.tx_data
         else [])
    }

let max_version repo ~source : int option =
  let db = db repo in
  match Sync_client_op.row db "select max(version) from history_tx where source = ?" [ Sqlite.Text source ] with
  | Some r -> Sync_client_op.col_int_opt r 0
  | None -> None

let has_version repo ~source version : bool =
  let db = db repo in
  Sync_client_op.row db
    "select 1 from history_tx where source = ? and version = ?"
    [ Sqlite.Text source; Sqlite.Integer (Int64.of_int version) ]
  <> None

let page_versions repo ~source ~page_uuid ~before ~limit : version_info list =
  let db = db repo in
  Sync_client_op.rows db
    ( "select history_page.version, history_tx.created_at, history_tx.outliner_op, history_tx.tx_id, history_tx.username "
    ^ "from history_page join history_tx on history_tx.source = history_page.source "
    ^ "and history_tx.version = history_page.version "
    ^ "where history_page.source = ? and history_page.page_uuid = ? and history_page.version <= ? "
    ^ "and history_page.version >= coalesce((select min(version) from history_entity_version where source = ?), 9223372036854775807) "
    ^ "order by history_page.version desc limit ?" )
    [ Sqlite.Text source
    ; Sqlite.Text page_uuid
    ; Sqlite.Integer (Int64.of_int before)
    ; Sqlite.Text source
    ; Sqlite.Integer (Int64.of_int limit) ]
  |> List.map (fun r ->
         { version = Sync_client_op.col_int r 0
         ; version_created_at = Sync_client_op.col_int64 r 1
         ; version_outliner_op = Sync_client_op.col_text_opt r 2
         ; version_tx_id = Sync_client_op.col_text_opt r 3
         ; version_username = Sync_client_op.col_text_opt r 4
         })

let prune_before repo ~created_before =
  let db = db repo in
  Sqlite.transaction db (fun () ->
      Sync_client_op.run db
        ( "delete from history_page where exists "
        ^ "(select 1 from history_tx where history_tx.source = history_page.source "
        ^ "and history_tx.version = history_page.version and history_tx.created_at < ?)" )
        [ Sqlite.Integer created_before ];
      Sync_client_op.run db
        ( "delete from history_entity_version where exists "
        ^ "(select 1 from history_tx where history_tx.source = history_entity_version.source "
        ^ "and history_tx.version = history_entity_version.version and history_tx.created_at < ?)" )
        [ Sqlite.Integer created_before ];
      Sync_client_op.run db "delete from history_tx where created_at < ?"
        [ Sqlite.Integer created_before ])

let prune_entity_versions_through repo ~source ~version =
  if version > 0 then
    Sync_client_op.run (db repo)
      "delete from history_entity_version where source = ? and version <= ?"
      [ Sqlite.Text source; Sqlite.Integer (Int64.of_int version) ]

let clear repo =
  let db = db repo in
  Sqlite.transaction db (fun () ->
      Sync_client_op.run db "delete from history_page" [];
      Sync_client_op.run db "delete from history_entity_version" [];
      Sync_client_op.run db "delete from history_tx" [])


let prune_if_due repo =
  let db = db repo in
  let now = Time.epoch_ms_to_int64 (Time.now ()) in
  let due =
    match Sync_client_op.get_meta db "history-last-prune-at" with
    | Some value -> (
        try Int64.sub now (Int64.of_string value) >= 86_400_000L
        with _ -> true)
    | None -> true
  in
  if due then begin
    prune_before repo ~created_before:(Int64.sub now History.retention_ms);
    Sync_client_op.set_meta db "history-last-prune-at" (Int64.to_string now)
  end
