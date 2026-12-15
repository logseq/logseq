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
  ; reverse_tx : Wire.t list
  ; page_uuids : string list
  }

type version_info =
  { version : int
  ; version_created_at : int64
  ; version_outliner_op : string option
  ; version_tx_id : string option
  ; version_username : string option
  }

let write_payload items = Transit_codec.to_string (Wire.Array items)

let read_payload (payload : string) : Wire.t list =
  match Transit_codec.of_string payload with
  | Wire.Array xs | Wire.List xs -> xs
  | Wire.Nil -> []
  | other -> [ other ]

let db repo = Sync_client_op.store repo

let insert_row_txn db (row : row) =
  let replacing =
    Sync_client_op.row db
      "select 1 from history_tx where source = ? and version = ?"
      [ Sqlite.Text row.source; Sqlite.Integer (Int64.of_int row.version) ]
    <> None
  in
  Sync_client_op.run db
    ( "insert into history_tx (source, version, created_at, outliner_op, tx_id, username, reverse_tx) "
    ^ "values (?, ?, ?, ?, ?, ?, ?) on conflict(source, version) do update set "
    ^ "created_at = excluded.created_at, outliner_op = excluded.outliner_op, "
    ^ "tx_id = excluded.tx_id, username = excluded.username, reverse_tx = excluded.reverse_tx" )
    [ Sqlite.Text row.source
    ; Sqlite.Integer (Int64.of_int row.version)
    ; Sqlite.Integer row.created_at
    ; Sync_client_op.text_opt row.outliner_op
    ; Sync_client_op.text_opt row.tx_id
    ; Sync_client_op.text_opt row.username
    ; Sqlite.Text (write_payload row.reverse_tx) ];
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

let record_local_tx ?(index_pages = true) repo (tx_report : tx_report) (reversed : Wire.t list) =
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
    ; reverse_tx = reversed
    ; page_uuids =
        (if index_pages then
           History.tx_page_uuids ~db_before:tx_report.db_before
             ~db_after:tx_report.db_after ~tx_data:tx_report.tx_data
         else [])
    }

let string_list_wire w =
  match w with
  | Wire.Array xs | Wire.List xs ->
      List.filter_map (function Wire.String s -> Some s | _ -> None) xs
  | _ -> []

let int64_field w name =
  match Wire.get name w with
  | Some (Wire.Int n) -> Some (Int64.of_int n)
  | Some (Wire.Int64 n) -> Some n
  | Some (Wire.Float f) -> Some (Int64.of_float f)
  | _ -> None

let row_of_wire w : row option =
  match Wire.get "t" w, Wire.get "reverse-tx" w with
  | Some (Wire.Int version), Some (Wire.String reverse_payload) ->
      Some
        { source = source_server
        ; version
        ; created_at = Option.value (int64_field w "created-at") ~default:0L
        ; outliner_op =
            (match Wire.get "outliner-op" w with
             | Some (Wire.String s) -> Some s
             | Some (Wire.Keyword s) -> Some s
             | _ -> None)
        ; tx_id =
            (match Wire.get "tx-id" w with
             | Some (Wire.String s) -> Some s
             | Some (Wire.Uuid s) -> Some s
             | _ -> None)
        ; username =
            (match Wire.get "username" w with
             | Some (Wire.String s) when String.trim s <> "" -> Some s
             | _ -> None)
        ; reverse_tx = read_payload reverse_payload
        ; page_uuids =
            (match Wire.get "page-uuids" w with
             | Some pages -> string_list_wire pages
             | None -> [])
        }
  | _ -> None

let insert_server_rows repo rows =
  let db = db repo in
  Sqlite.transaction db (fun () ->
      List.iter
        (fun w ->
          match row_of_wire w with
          | Some row -> insert_row_txn db row
          | None -> ())
        rows)

let row_of_sqlite source (r : Sqlite.row) : row =
  { source
  ; version = Sync_client_op.col_int r 0
  ; created_at = Sync_client_op.col_int64 r 1
  ; outliner_op = Sync_client_op.col_text_opt r 2
  ; tx_id = Sync_client_op.col_text_opt r 3
  ; username = Sync_client_op.col_text_opt r 4
  ; reverse_tx = read_payload (Sync_client_op.col_text r 5)
  ; page_uuids = []
  }

let reverse_rows_newest repo ~source ~before ~limit : row list =
  let db = db repo in
  Sync_client_op.rows db
    ( "select version, created_at, outliner_op, tx_id, username, reverse_tx from history_tx "
    ^ "where source = ? and version <= ? order by version desc limit ?" )
    [ Sqlite.Text source; Sqlite.Integer (Int64.of_int before); Sqlite.Integer (Int64.of_int limit) ]
  |> List.map (row_of_sqlite source)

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
    ^ "order by history_page.version desc limit ?" )
    [ Sqlite.Text source
    ; Sqlite.Text page_uuid
    ; Sqlite.Integer (Int64.of_int before)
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
      Sync_client_op.run db "delete from history_tx where created_at < ?"
        [ Sqlite.Integer created_before ])

let clear repo =
  let db = db repo in
  Sqlite.transaction db (fun () ->
      Sync_client_op.run db "delete from history_page" [];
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
