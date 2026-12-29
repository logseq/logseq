(* Persistent per-graph Time Machine metadata & retention pruning in client-ops SQLite. *)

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

let window_version_key = "history-local-window-version"
let window_start_key = "history-local-window-start-at"

(* Advance an open 5-minute checkpoint window to [new_version] in place so
   rapid edits coalesce into a single Time Machine checkpoint. *)
let coalesce_local_window_txn conn ~new_version ~created_at =
  let interval = !History.checkpoint_interval_ms in
  let prev_v =
    Option.bind (Sync_client_op.get_meta conn window_version_key)
      (fun s -> try Some (int_of_string s) with _ -> None)
  in
  let win_start =
    Option.bind (Sync_client_op.get_meta conn window_start_key)
      (fun s -> try Some (Int64.of_string s) with _ -> None)
  in
  match prev_v, win_start with
  | Some prev_v, Some win_start
    when interval > 0L
         && prev_v > 0
         && prev_v < new_version
         && created_at >= win_start
         && Int64.sub created_at win_start < interval ->
      Sync_client_op.run conn
        "update history_entity_version set version = ? where source = ? and version = ?"
        [ Sync_client_op.int new_version; Sync_client_op.text source_local; Sync_client_op.int prev_v ];
      Sync_client_op.run conn
        "update history_page set version = ? where source = ? and version = ?"
        [ Sync_client_op.int new_version; Sync_client_op.text source_local; Sync_client_op.int prev_v ];
      Sync_client_op.run conn
        "update history_page_entity set first_version = ? where source = ? and first_version = ?"
        [ Sync_client_op.int new_version; Sync_client_op.text source_local; Sync_client_op.int prev_v ];
      Sync_client_op.run conn
        "update history_parent_child set first_version = ? where source = ? and first_version = ?"
        [ Sync_client_op.int new_version; Sync_client_op.text source_local; Sync_client_op.int prev_v ];
      Sync_client_op.run conn
        "delete from history_tx where source = ? and version = ?"
        [ Sync_client_op.text source_local; Sync_client_op.int prev_v ];
      Sync_client_op.set_meta conn window_version_key (string_of_int new_version);
      true
  | _ ->
      Sync_client_op.set_meta conn window_version_key (string_of_int new_version);
      Sync_client_op.set_meta conn window_start_key (Int64.to_string created_at);
      false

let insert_row_txn ?(coalesced = false) conn (row : row) =
  let replacing =
    (not coalesced)
    && Sync_client_op.row conn
         "select 1 from history_tx where source = ? and version = ?"
         [ Sync_client_op.text row.source; Sync_client_op.int row.version ]
       <> None
  in
  Sync_client_op.run conn
    ( "insert into history_tx (source, version, created_at, outliner_op, tx_id, username) "
    ^ "values (?, ?, ?, ?, ?, ?) on conflict(source, version) do update set "
    ^ "created_at = excluded.created_at, outliner_op = excluded.outliner_op, "
    ^ "tx_id = excluded.tx_id, username = excluded.username" )
    [ Sync_client_op.text row.source
    ; Sync_client_op.int row.version
    ; Sqlite.Integer row.created_at
    ; Sync_client_op.text_opt row.outliner_op
    ; Sync_client_op.text_opt row.tx_id
    ; Sync_client_op.text_opt row.username ];
  if replacing then
    Sync_client_op.run conn "delete from history_page where source = ? and version = ?"
      [ Sync_client_op.text row.source; Sync_client_op.int row.version ];
  List.iter
    (fun page_uuid ->
      Sync_client_op.run conn
        "insert or ignore into history_page (source, page_uuid, version) values (?, ?, ?)"
        [ Sync_client_op.text row.source
        ; Sync_client_op.text page_uuid
        ; Sync_client_op.int row.version ])
    (List.sort_uniq String.compare row.page_uuids)

let insert_row repo row =
  let conn = db repo in
  Sqlite.transaction conn (fun () -> insert_row_txn conn row)

let local_start_version repo ~current_version =
  let conn = db repo in
  match Sync_client_op.get_meta conn "history-local-start-version" with
  | Some value -> (try int_of_string value with _ -> current_version)
  | None ->
      Sync_client_op.set_meta conn "history-local-start-version" (string_of_int current_version);
      current_version

let recorded_local_start_version repo =
  let conn = db repo in
  match Sync_client_op.get_meta conn "history-local-start-version" with
  | Some value -> (try Some (int_of_string value) with _ -> None)
  | None -> None

let local_row_of_tx_report ?(index_pages = true) ?created_at (tx_report : tx_report) : row =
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
  { source = source_local
  ; version = tx_report.db_after.max_tx
  ; created_at =
      (match created_at with
       | Some ts -> ts
       | None -> Time.epoch_ms_to_int64 (Time.now ()))
  ; outliner_op
  ; tx_id
  ; username
  ; page_uuids =
      (if index_pages then
         History.tx_page_uuids ~db_before:tx_report.db_before
           ~db_after:tx_report.db_after ~tx_data:tx_report.tx_data
       else [])
  }

let record_local_tx ?(index_pages = true) ?created_at repo (tx_report : tx_report) =
  ignore (local_start_version repo ~current_version:tx_report.db_before.max_tx);
  let row = local_row_of_tx_report ~index_pages ?created_at tx_report in
  let conn = db repo in
  Sqlite.transaction conn (fun () ->
      let coalesced =
        coalesce_local_window_txn conn ~new_version:row.version ~created_at:row.created_at
      in
      insert_row_txn ~coalesced conn row)

let max_version repo ~source : int option =
  match Sync_client_op.row (db repo) "select max(version) from history_tx where source = ?" [ Sync_client_op.text source ] with
  | Some r -> Sync_client_op.col_int_opt r 0
  | None -> None

let has_version repo ~source version : bool =
  Sync_client_op.row (db repo)
    "select 1 from history_tx where source = ? and version = ?"
    [ Sync_client_op.text source; Sync_client_op.int version ]
  <> None

let page_versions repo ~source ~page_uuid ~before ~limit : version_info list =
  Sync_client_op.rows (db repo)
    ( "select history_page.version, history_tx.created_at, history_tx.outliner_op, history_tx.tx_id, history_tx.username "
    ^ "from history_page join history_tx on history_tx.source = history_page.source "
    ^ "and history_tx.version = history_page.version "
    ^ "where history_page.source = ? and history_page.page_uuid = ? and history_page.version <= ? "
    ^ "and history_page.version >= coalesce((select min(version) from history_entity_version where source = ? and version > 0), 9223372036854775807) "
    ^ "order by history_page.version desc limit ?" )
    [ Sync_client_op.text source
    ; Sync_client_op.text page_uuid
    ; Sync_client_op.int before
    ; Sync_client_op.text source
    ; Sync_client_op.int limit ]
  |> List.map (fun r ->
         { version = Sync_client_op.col_int r 0
         ; version_created_at = Sync_client_op.col_int64 r 1
         ; version_outliner_op = Sync_client_op.col_text_opt r 2
         ; version_tx_id = Sync_client_op.col_text_opt r 3
         ; version_username = Sync_client_op.col_text_opt r 4
         })

let page_baseline_version repo ~source ~page_uuid ~oldest_t : int option =
  if oldest_t <= 0 then None
  else
    let conn = db repo in
    let first_row =
      Sync_client_op.row conn
        "select version, deleted from history_entity_version where source = ? and uuid = ? order by version asc limit 1"
        [ Sync_client_op.text source; Sync_client_op.text page_uuid ]
    in
    let existed_before =
      match first_row with
      | None -> true
      | Some r ->
          Sync_client_op.col_int r 0 < oldest_t && Sync_client_op.col_int r 1 = 0
    in
    if not existed_before then None
    else
      let prev_page =
        match
          Sync_client_op.row conn
            "select max(version) from history_page where source = ? and version < ?"
            [ Sync_client_op.text source; Sync_client_op.int oldest_t ]
        with
        | Some r -> Sync_client_op.col_int_opt r 0
        | None -> None
      in
      let prev_entity =
        match
          Sync_client_op.row conn
            "select max(version) from history_entity_version where source = ? and version < ?"
            [ Sync_client_op.text source; Sync_client_op.int oldest_t ]
        with
        | Some r -> Sync_client_op.col_int_opt r 0
        | None -> None
      in
      Some
        (max (Option.value prev_page ~default:0)
           (Option.value prev_entity ~default:0))

let prune_entity_versions_through_txn conn ~source ~version =
  if version > 0 then begin
    Sync_client_op.run conn
      ( "delete from history_entity_version "
      ^ "where source = ? and version <= ? "
      ^ "and not exists ("
      ^ "  select 1 from ("
      ^ "    select uuid, max(version) as keep_version "
      ^ "    from history_entity_version "
      ^ "    where source = ? and version <= ? "
      ^ "      and uuid in (select distinct uuid from history_entity_version where source = ? and version > ?) "
      ^ "    group by uuid"
      ^ "  ) keep "
      ^ "  where keep.uuid = history_entity_version.uuid "
      ^ "    and keep.keep_version = history_entity_version.version"
      ^ ")" )
      [ Sync_client_op.text source
      ; Sync_client_op.int version
      ; Sync_client_op.text source
      ; Sync_client_op.int version
      ; Sync_client_op.text source
      ; Sync_client_op.int version ];
    Sync_client_op.run conn
      "delete from history_page_entity where source = ? and not exists (select 1 from history_entity_version h where h.source = history_page_entity.source and h.uuid = history_page_entity.uuid)"
      [ Sync_client_op.text source ];
    Sync_client_op.run conn
      "delete from history_parent_child where source = ? and not exists (select 1 from history_entity_version h where h.source = history_parent_child.source and h.uuid = history_parent_child.child_uuid)"
      [ Sync_client_op.text source ]
  end

let prune_entity_versions_through repo ~source ~version =
  if version > 0 then
    let conn = db repo in
    Sqlite.transaction conn (fun () -> prune_entity_versions_through_txn conn ~source ~version)

let prune_before repo ~created_before =
  let conn = db repo in
  Sqlite.transaction conn (fun () ->
      let sources =
        Sync_client_op.rows conn
          "select source, max(version) from history_tx where created_at < ? group by source"
          [ Sqlite.Integer created_before ]
        |> List.filter_map (fun r ->
               match Sync_client_op.col_int_opt r 1 with
               | Some cutoff when cutoff > 0 -> Some (Sync_client_op.col_text r 0, cutoff)
               | _ -> None)
      in
      List.iter
        (fun (source, cutoff) -> prune_entity_versions_through_txn conn ~source ~version:cutoff)
        sources;
      Sync_client_op.run conn
        ( "delete from history_page where exists "
        ^ "(select 1 from history_tx where history_tx.source = history_page.source "
        ^ "and history_tx.version = history_page.version and history_tx.created_at < ?)" )
        [ Sqlite.Integer created_before ];
      Sync_client_op.run conn "delete from history_tx where created_at < ?"
        [ Sqlite.Integer created_before ])

let clear repo =
  let conn = db repo in
  Sqlite.transaction conn (fun () -> Sync_client_op.clear_history_tables_txn conn)

let prune_if_due repo =
  let conn = db repo in
  let now = Time.epoch_ms_to_int64 (Time.now ()) in
  let due =
    match Sync_client_op.get_meta conn "history-last-prune-at" with
    | Some value -> (
        try Int64.sub now (Int64.of_string value) >= 86_400_000L
        with _ -> true)
    | None -> true
  in
  if due then begin
    prune_before repo ~created_before:(Int64.sub now History.retention_ms);
    Sync_client_op.set_meta conn "history-last-prune-at" (Int64.to_string now)
  end
