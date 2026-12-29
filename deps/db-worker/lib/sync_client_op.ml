(* frontend.worker.sync.client-op — client sync metadata + ops persisted in
   the per-repo client-ops sqlite db (Sync_state.client_ops_conn). *)

open Datascript

let sync_meta_sql =
  "create table if not exists sync_meta (key text primary key, value text)"

let client_ops_sql =
  "create table if not exists client_ops ("
  ^ "id integer primary key autoincrement,"
  ^ "kind text not null,"
  ^ "created_at integer not null,"
  ^ "tx_id text unique,"
  ^ "pending integer not null default 0,"
  ^ "failed integer not null default 0,"
  ^ "outliner_op text,"
  ^ "undo_redo text,"
  ^ "forward_outliner_ops text,"
  ^ "rebase_outliner_ops text,"
  ^ "inverse_outliner_ops text,"
  ^ "inferred_outliner_ops integer,"
  ^ "normalized_tx_data text,"
  ^ "reversed_tx_data text,"
  ^ "asset_uuid text,"
  ^ "asset_op text,"
  ^ "asset_t integer,"
  ^ "asset_value text"
  ^ ")"

let upload_fragments_sql =
  {|create table if not exists sync_upload_fragments (
       id text primary key,
       parent_id text not null,
       items text not null,
       sent_after integer not null,
       confirmed_at integer
     )|}

let upload_fragment_index_sql =
  "create index if not exists idx_upload_fragments_parent on sync_upload_fragments(parent_id)"

let upload_fragment_cleanup_sql =
  {|create trigger if not exists sync_upload_fragment_cleanup
    after update of pending on client_ops when new.pending = 0
    begin delete from sync_upload_fragments where parent_id = new.tx_id; end|}

let pending_index_sql =
  "create index if not exists idx_client_ops_pending_created on client_ops(kind, pending, created_at, id)"

let failed_index_sql =
  "create index if not exists idx_client_ops_failed on client_ops(id) where kind = 'tx' and failed = 1"

let asset_index_sql =
  "create index if not exists idx_client_ops_asset_uuid on client_ops(kind, asset_uuid)"

let sync_conflicts_sql =
  "create table if not exists sync_conflicts ("
  ^ "id integer primary key autoincrement,"
  ^ "block_uuid text not null,"
  ^ "attr text not null,"
  ^ "value text not null,"
  ^ "remote_t integer,"
  ^ "created_at integer not null,"
  ^ "unique(block_uuid, attr, value)"
  ^ ")"

let sync_conflicts_index_sql =
  "create index if not exists idx_sync_conflicts_block_uuid on sync_conflicts(block_uuid, created_at)"

let history_tx_sql =
  "create table if not exists history_tx ("
  ^ "source text not null,"
  ^ "version integer not null,"
  ^ "created_at integer not null,"
  ^ "outliner_op text,"
  ^ "tx_id text,"
  ^ "username text,"
  ^ "primary key (source, version)"
  ^ ")"

let history_page_sql =
  "create table if not exists history_page ("
  ^ "source text not null,"
  ^ "page_uuid text not null,"
  ^ "version integer not null,"
  ^ "primary key (source, page_uuid, version)"
  ^ ")"

let history_entity_version_sql =
  "create table if not exists history_entity_version ("
  ^ "source text not null,"
  ^ "version integer not null,"
  ^ "eid integer not null,"
  ^ "uuid text not null,"
  ^ "deleted integer not null default 0,"
  ^ "page_uuid text,"
  ^ "parent_uuid text,"
  ^ "title text,"
  ^ "block_order text,"
  ^ "outline_excluded integer not null default 0,"
  ^ "payload text,"
  ^ "primary key (source, version, uuid)"
  ^ ")"

let history_entity_asof_index_sql =
  "create index if not exists idx_history_entity_asof on history_entity_version(source, uuid, version desc)"

let history_page_entity_sql =
  "create table if not exists history_page_entity ("
  ^ "source text not null,"
  ^ "page_uuid text not null,"
  ^ "uuid text not null,"
  ^ "first_version integer not null,"
  ^ "primary key (source, page_uuid, uuid)"
  ^ ") without rowid"

let history_parent_child_sql =
  "create table if not exists history_parent_child ("
  ^ "source text not null,"
  ^ "parent_uuid text not null,"
  ^ "child_uuid text not null,"
  ^ "first_version integer not null,"
  ^ "primary key (source, parent_uuid, child_uuid)"
  ^ ") without rowid"

let history_created_at_index_sql =
  "create index if not exists idx_history_tx_created_at on history_tx(created_at)"

(* Readiness is per-connection: pooled browser dbs share the relative
   filename "client-ops-/db.sqlite" across repos, and ":memory:" shares
   its filename across dbs, so keying by filename would wrongly mark a
   fresh repo's db as already initialized. *)
let schema_ready_dbs : Sqlite.db list ref = ref []
let conflicts_cache : (Sqlite.db * (int * string * string * string * int option * Time.epoch_ms) list) list ref = ref []

let drop_conflicts_cache db =
  conflicts_cache := List.filter (fun (d, _) -> d != db) !conflicts_cache

let () =
  Sync_state.register_client_ops_close_hook (fun db ->
      drop_conflicts_cache db;
      schema_ready_dbs := List.filter (fun d -> d != db) !schema_ready_dbs)

let ensure_schema (db : Sqlite.db) =
  if not (List.exists (fun d -> d == db) !schema_ready_dbs) then begin
    Sqlite.transaction db (fun () ->
        Sqlite.exec db ~sql:sync_meta_sql ~bind:[||];
        Sqlite.exec db ~sql:client_ops_sql ~bind:[||];
        if Sqlite.query db
             ~sql:"select 1 from pragma_table_info('client_ops') where name = 'rebase_outliner_ops'"
             ~bind:[||] = [] then
          Sqlite.exec db ~sql:"alter table client_ops add column rebase_outliner_ops text" ~bind:[||];
        if Sqlite.query db
             ~sql:"select 1 from pragma_table_info('client_ops') where name = 'history_id'"
             ~bind:[||] = [] then begin
          Sqlite.exec db ~sql:"alter table client_ops add column history_id text" ~bind:[||];
          Sqlite.exec db ~sql:"alter table client_ops add column original_tx_data text" ~bind:[||];
          Sqlite.exec db ~sql:"alter table client_ops add column history_blocked integer not null default 0" ~bind:[||]
        end;
        Sqlite.exec db ~sql:"create index if not exists idx_history_group on client_ops(history_id)" ~bind:[||];
        Sqlite.exec db ~bind:[||] ~sql:
          {|create table if not exists history_dependencies (
              history_id text not null, dependency text not null,
              primary key (dependency, history_id)) without rowid|};
        Sqlite.exec db ~sql:"create index if not exists idx_history_dependencies on history_dependencies(history_id)" ~bind:[||];
        Sqlite.exec db ~bind:[||] ~sql:
          {|create trigger if not exists history_cleanup after delete on client_ops
            when old.history_id = old.tx_id begin
              delete from history_dependencies where history_id = old.tx_id;
            end|};
        Sqlite.exec db ~bind:[||] ~sql:
          {|create table if not exists history_receipts (
              id text primary key, parent_id text not null, items text not null, confirmed_at integer not null)|};
        Sqlite.exec db ~sql:upload_fragments_sql ~bind:[||];
        Sqlite.exec db ~sql:upload_fragment_index_sql ~bind:[||];
        Sqlite.exec db ~sql:upload_fragment_cleanup_sql ~bind:[||];
        (* A pre-upgrade compensation has no read set. Preserve the
           complete row and known receipts instead of blindly resending. *)
        Sqlite.exec db ~bind:[||] ~sql:
          {|insert or ignore into history_receipts
              select id, parent_id, items, confirmed_at from sync_upload_fragments
              where confirmed_at is not null and parent_id in
                (select tx_id from client_ops where pending = 1 and history_id is null
                   and undo_redo in ('undo', 'redo'))|};
        Sqlite.exec db ~bind:[||] ~sql:
          {|update client_ops set pending = 0, failed = 1, history_blocked = 1, history_id = tx_id
              where pending = 1 and history_id is null and undo_redo in ('undo', 'redo')|};
        Sqlite.exec db ~sql:sync_conflicts_sql ~bind:[||];
        if Sqlite.query db
             ~sql:"select 1 from pragma_table_info('history_tx') where name = 'reverse_tx'"
             ~bind:[||] <> [] then begin
          Sqlite.exec db ~sql:"drop table if exists history_page" ~bind:[||];
          Sqlite.exec db ~sql:"drop table if exists history_entity_version" ~bind:[||];
          Sqlite.exec db ~sql:"drop table if exists history_page_entity" ~bind:[||];
          Sqlite.exec db ~sql:"drop table if exists history_parent_child" ~bind:[||];
          Sqlite.exec db ~sql:"drop table if exists history_tx" ~bind:[||]
        end;
        Sqlite.exec db ~sql:history_tx_sql ~bind:[||];
        if Sqlite.query db
             ~sql:"select 1 from pragma_table_info('history_tx') where name = 'username'"
             ~bind:[||] = [] then
          Sqlite.exec db ~sql:"alter table history_tx add column username text" ~bind:[||];
        Sqlite.exec db ~sql:history_page_sql ~bind:[||];
        let has_entity_table =
          Sqlite.query db
            ~sql:"select 1 from sqlite_master where type = 'table' and name = 'history_entity_version'"
            ~bind:[||] <> []
        in
        if has_entity_table
           && (Sqlite.query db
                 ~sql:"select 1 from pragma_table_info('history_entity_version') where name = 'deleted'"
                 ~bind:[||] = []
               || Sqlite.query db
                    ~sql:"select 1 from pragma_table_info('history_entity_version') where name = 'baseline_payload'"
                    ~bind:[||] <> [])
        then begin
          Sqlite.exec db ~sql:"drop table if exists history_entity_version" ~bind:[||];
          Sqlite.exec db ~sql:"drop table if exists history_page_entity" ~bind:[||];
          Sqlite.exec db ~sql:"drop table if exists history_parent_child" ~bind:[||];
          Sqlite.exec db ~sql:"delete from sync_meta where key like 'history-%'" ~bind:[||]
        end;
        Sqlite.exec db ~sql:history_entity_version_sql ~bind:[||];
        Sqlite.exec db ~sql:history_entity_asof_index_sql ~bind:[||];
        Sqlite.exec db ~sql:history_page_entity_sql ~bind:[||];
        Sqlite.exec db ~sql:history_parent_child_sql ~bind:[||];
        Sqlite.exec db ~sql:history_created_at_index_sql ~bind:[||];
        Sqlite.exec db ~sql:pending_index_sql ~bind:[||];
        Sqlite.exec db ~sql:failed_index_sql ~bind:[||];
        Sqlite.exec db ~sql:asset_index_sql ~bind:[||];
        Sqlite.exec db ~sql:sync_conflicts_index_sql ~bind:[||]);
    schema_ready_dbs := db :: !schema_ready_dbs
  end

(* run! / rows / row helpers over the sync Sqlite surface *)
let run db sql params = Sqlite.exec db ~sql ~bind:(Array.of_list params)
let rows db sql params = Sqlite.query db ~sql ~bind:(Array.of_list params)

let row db sql params =
  match rows db sql params with
  | r :: _ -> Some r
  | [] -> None

let col (r : Sqlite.row) i =
  if i < Array.length r then r.(i) else Sqlite.Null

let col_text r i =
  match col r i with
  | Sqlite.Text s -> s
  | Sqlite.Blob s -> s
  | _ -> invalid_arg "expected text column"

let col_text_opt r i =
  match col r i with
  | Sqlite.Text s | Sqlite.Blob s -> Some s
  | _ -> None

let col_int64 r i =
  match col r i with
  | Sqlite.Integer n -> n
  | Sqlite.Float f -> Int64.of_float f
  | _ -> 0L

let col_int64_opt r i =
  match col r i with
  | Sqlite.Integer n -> Some n
  | Sqlite.Float f -> Some (Int64.of_float f)
  | _ -> None

let col_int r i =
  match col r i with
  | Sqlite.Integer n -> Int64.to_int n
  | Sqlite.Float f -> int_of_float f
  | _ -> 0

let col_int_opt r i =
  match col r i with
  | Sqlite.Integer n -> Some (Int64.to_int n)
  | Sqlite.Float f -> Some (int_of_float f)
  | _ -> None

let text s = Sqlite.Text s
let int n = Sqlite.Integer (Int64.of_int n)
let text_opt = function Some s -> Sqlite.Text s | None -> Sqlite.Null

let parse_uuid_str s =
  if Sync_state.uuid_string s then Some s else None

let kw_to_str = function
  | None -> None
  | Some s ->
      (match String.index_opt s '/' with
       | Some _ -> Some s
       | None -> Some s)

(* sqlite-util/read-transit-str / write-transit-str over Wire.t *)
let read_transit s = Transit_codec.of_string s
let write_transit v = Transit_codec.to_string v

(* normalize-op-entries: cljs wraps a single op vector [[kw ...]] *)
let normalize_op_entries (ops : Wire.t) : Wire.t list =
  match ops with
  | Wire.Nil -> []
  | Wire.Array xs | Wire.List xs ->
      (* cljs: if first is kw and second is vector, wrap whole thing *)
      (match (xs, List.nth_opt xs 0, List.nth_opt xs 1) with
       | _, Some (Wire.Keyword _), Some (Wire.Array _ | Wire.List _) -> [ ops ]
       | _ -> xs)
  | _ -> []

(* sqlite-store-or-throw *)
let store repo : Sqlite.db =
  let db = Sync_state.client_ops_conn repo in
  ensure_schema db;
  db

(* An undo and all its redos inherit the original transaction's read set.
   The listener writes these rows in the same transaction as the outbox. *)
let record_history repo ~tx_id ~source dependencies =
  let db = store repo in
  let root =
    match source with
    | None -> tx_id
    | Some id ->
        match row db "select history_id from client_ops where tx_id = ?" [text id] with
        | Some r -> Option.value (col_text_opt r 0) ~default:tx_id
        | None -> tx_id
  in
  run db "update client_ops set history_id = ? where tx_id = ?" [text root; text tx_id];
  List.iter (fun key ->
      run db "insert or ignore into history_dependencies(history_id,dependency) values (?,?)"
        [text root; text key]) dependencies

(* Session replay never decodes the upload intent. *)
let history_transaction repo id ~undo =
  let direction = Sqlite.Integer (if undo then 1L else 0L) in
  match row (store repo)
      {|select outliner_op, normalized_tx_data, reversed_tx_data
        from client_ops where kind = 'tx' and tx_id = ?
        and failed = 0 and history_blocked = 0
        and case when ? then undo_redo in ('none', 'redo') else undo_redo = 'undo' end|}
      [text id; direction] with
  | Some r ->
      (match col_text_opt r 1, col_text_opt r 2 with
       | Some tx, Some reverse -> Some (col_text_opt r 0, read_transit tx, read_transit reverse)
       | _ -> None)
  | None -> None

let history_blocked repo id =
  Sync_state.has_client_ops_conn repo &&
  Option.is_some (row (store repo)
    "select 1 from client_ops where tx_id = ? and (history_blocked = 1 or failed = 1)" [text id])

let owns_tx repo id =
  Option.is_some (row (store repo) "select 1 from client_ops where tx_id = ?" [text id])

(* A blocked group leaves the replay queue as a unit. Keep both the original
   data and any accepted fragments before the pending cleanup trigger runs. *)
let block_history db ~stop_upload root =
  run db "update client_ops set history_blocked = 1 where history_id = ?" [text root];
  if stop_upload then begin
    run db
      {|insert or ignore into history_receipts
        select id, parent_id, items, confirmed_at from sync_upload_fragments
        where confirmed_at is not null and parent_id in
          (select tx_id from client_ops where history_id = ?)|} [text root];
    run db
      "update client_ops set failed = 1, pending = 0 where history_id = ? and pending = 1"
      [text root]
  end;
  if stop_upload || row db "select 1 from client_ops where history_id = ? and pending = 1" [text root] = None then
    run db "delete from history_dependencies where history_id = ?" [text root]

let retain_history repo id =
  if Sync_state.has_client_ops_conn repo then
    let db = store repo in
    run db
      {|update client_ops set history_blocked = 1
        where history_id = (select history_id from client_ops where tx_id = ?)|}
      [text id]

let matching_history db keys =
  List.fold_left (fun roots key ->
      rows db "select history_id from history_dependencies where dependency = ?" [text key]
      |> List.fold_left (fun acc r -> Sync_state.SSet.add (col_text r 0) acc) roots)
    Sync_state.SSet.empty keys

(* A local background edit is already ordered after the earlier outbox
   rows. Keep that order but never let older history undo the new edit. *)
let invalidate_local_history repo keys =
  let db = store repo in
  Sync_state.SSet.iter (block_history db ~stop_upload:false) (matching_history db keys)

let invalidate_history repo ~confirmed ~overwrites keys =
  let db = store repo in
  let roots = matching_history db keys in
  if not (Sync_state.SSet.is_empty roots) then begin
    Sync_journal_store.with_durable_write db (fun () ->
        Sqlite.transaction db (fun () ->
            Sync_state.SSet.iter (fun id ->
                run db "update client_ops set pending = 0 where tx_id = ? and pending = 1" [text id])
              confirmed;
            Sync_state.SSet.iter (fun root ->
                (* Existing semantic rebase can move a fresh copy away from a
                   missing anchor. Never rebase a compensation this way. *)
                let compensation_pending = Option.is_some (row db
                    "select 1 from client_ops where history_id = ? and tx_id <> ? and pending = 1"
                    [text root; text root]) in
                let stop_upload = compensation_pending || overwrites root in
                block_history db ~stop_upload root) roots));
    Worker_state.drop_pending_local_tx_count repo
  end

let get_meta db k =
  match row db "select value from sync_meta where key = ?" [ text k ] with
  | Some r -> col_text_opt r 0
  | None -> None

let set_meta db k v =
  run db
    "insert into sync_meta (key, value) values (?, ?) on conflict(key) do update set value = excluded.value"
    [ text k; text v ]

let pending_snapshot_assets repo =
  get_meta (store repo) "pending-snapshot-assets"

let mark_snapshot_assets_pending repo graph_id =
  set_meta (store repo) "pending-snapshot-assets" graph_id

let clear_pending_snapshot_assets repo graph_id =
  run (store repo) "delete from sync_meta where key = ? and value = ?"
    [ text "pending-snapshot-assets"; text graph_id ]

let update_graph_uuid repo graph_uuid =
  match graph_uuid with
  | None -> invalid_arg "update-graph-uuid: nil uuid"
  | Some u -> set_meta (store repo) "graph-uuid" u

let get_graph_uuid repo = get_meta (store repo) "graph-uuid"

let get_local_tx repo : int option =
  match get_meta (store repo) "local-tx" with
  | Some s -> Common_util.parse_long ~radix:10 s
  | None -> None

let update_local_tx repo (t : int) =
  if t < 0 then invalid_arg "local-tx must be >= 0";
  let st = store repo in
  (match get_local_tx repo with
   | Some prev when t < prev ->
       raise
         (Dispatcher.Exn_info ("local-tx should be monotonically increasing",
            [ (Wire.Keyword "repo", Wire.String repo)
            ; (Wire.Keyword "prev-t", Wire.Int prev)
            ; (Wire.Keyword "new-t", Wire.Int t) ]))
   | _ -> ());
  set_meta st "local-tx" (string_of_int t)

(* The graph WAL can retain a shorter prefix than the client-ops WAL
   after a power loss. Replay from the graph's position in that case. *)
let rewind_local_tx repo ~applied =
  match get_local_tx repo with
  | Some processed when applied >= 0 && applied < processed ->
      set_meta (store repo) "local-tx" (string_of_int applied)
  | _ -> ()

let journal_generation repo =
  Option.value (get_meta (store repo) "journal-generation") ~default:""

let checksum_format = "2"

let write_local_checksum db checksum covered_tx =
  run db
    "insert into sync_meta (key, value) values (?, ?), (?, ?), (?, ?)
     on conflict(key) do update set value = excluded.value"
    [ text "db-sync/checksum"; text checksum
    ; text "db-sync/checksum-covered-tx"; text (string_of_int covered_tx)
    ; text "db-sync/checksum-format"; text checksum_format ]

let settle_pending_tx db id =
  run db "update client_ops set pending = 0, rebase_outliner_ops = null where kind = 'tx' and tx_id = ?"
    [ text id ]

let settle_upload_fragment db (id, t) =
  run db
    "update sync_upload_fragments set confirmed_at = ? where id = ? and sent_after < ? and confirmed_at is null"
    [ int t; text id; int t ]

let clear_history_tables_txn db =
  run db "delete from history_tx" [];
  run db "delete from history_page" [];
  run db "delete from history_entity_version" [];
  run db "delete from history_page_entity" [];
  run db "delete from history_parent_child" [];
  run db "delete from sync_meta where key like 'history-%'" []

let install_snapshot_checkpoint repo ~graph_id ~generation ~t ~verified_checksum ~repair_receipts =
  let db = store repo in
  (* Keep the successful replacement's outbox reset recoverable. If the
     graph's install marker survives this commit, reopening must not wipe
     the new generation's client ops again. *)
  if get_meta db "journal-generation" <> Some generation then
    Sync_journal_store.with_durable_write db (fun () ->
        Sqlite.transaction db (fun () ->
            (match repair_receipts with
             | None ->
                 run db "delete from client_ops" [];
                 run db "delete from history_receipts" [];
                 run db "delete from sync_upload_fragments" [];
                 run db "delete from sync_conflicts" [];
                 clear_history_tables_txn db;
                 drop_conflicts_cache db;
                 run db "delete from sync_meta" []
             | Some receipts ->
                 if get_meta db "graph-uuid" <> Some graph_id then failwith "Snapshot repair graph changed";
                 List.iter (fun ((id, position) as receipt) ->
                     if position <= 0 || position > t then failwith "Snapshot repair receipt exceeds its prefix";
                     settle_pending_tx db id;
                     settle_upload_fragment db receipt) receipts;
                 (* A replacement snapshot proves receipt coverage but cannot
                    prove the absence of an intervening write and restoration.
                    Preserve pending compensations instead of rebasing them. *)
                 rows db
                   {|select distinct history_id from client_ops
                     where history_id is not null and pending = 1 and undo_redo in ('undo', 'redo')|} []
                 |> List.iter (fun r -> block_history db ~stop_upload:true (col_text r 0));
                 run db "update client_ops set history_blocked = 1 where history_id is not null and pending = 0" [];
                 run db "delete from sync_meta where key like 'db-sync/checksum%'" [];
                 (* A server snapshot contains no local optimistic writes to undo. *)
                 set_meta db "db-sync/pending-unapply-done" "1");
            set_meta db "graph-uuid" graph_id;
            set_meta db "journal-generation" generation;
            set_meta db "local-tx" (string_of_int t);
            Option.iter (fun (checksum, covered_tx) ->
                write_local_checksum db checksum covered_tx) verified_checksum));
  Worker_state.drop_pending_local_tx_count repo

let reset_local_tx_state db generation =
  (* Replies from before an upload reset cannot prove coverage of the
     replacement journal, even when the graph keeps its UUID. *)
  set_meta db "journal-generation" generation;
  set_meta db "local-tx" "0";
  run db "delete from sync_upload_fragments" [];
  clear_history_tables_txn db

let reset_local_tx repo =
  let db = store repo in
  Sqlite.transaction db (fun () -> reset_local_tx_state db (Uuid_gen.uuid ()))

(* A whole-graph import deliberately detaches the imported content from
   both its source sync identity and the target graph being replaced. Rows
   or metadata left in the per-repo sync store would otherwise be replayed
   or uploaded against the replacement content. *)
let reset_detached_graph_state repo =
  let db = store repo in
  Sqlite.transaction db (fun () ->
      List.iter
        (fun table -> run db ("delete from " ^ table) [])
        [ "client_ops"; "history_dependencies"; "history_receipts"
        ; "sync_upload_fragments"; "sync_conflicts"
        ; "history_tx"; "history_page"; "history_entity_version"
        ; "history_page_entity"; "history_parent_child"; "sync_meta" ]);
  drop_conflicts_cache db;
  Worker_state.drop_pending_local_tx_count repo

(* cljs update-local-checksum — stores the checksum together with the
   graph commit (:max-tx) it covers. The checksum is written post-commit
   to the client-ops sqlite file, separate from the graph store, so
   process death between the two writes leaves it stale; the covered
   commit lets graph open detect that and recompute. *)
let has_current_checksum_format repo =
  get_meta (store repo) "db-sync/checksum-format" = Some checksum_format

let update_local_checksum repo checksum covered_tx =
  write_local_checksum (store repo) checksum covered_tx

let get_local_checksum repo = get_meta (store repo) "db-sync/checksum"

let snapshot_repair_pending_ids repo =
  rows (store repo)
    {|select tx_id from client_ops where kind = 'tx' and pending = 1
      union select fragment.id from sync_upload_fragments as fragment
              join client_ops as op on op.tx_id = fragment.parent_id
              where fragment.confirmed_at is null and op.pending = 1|}
    []
  |> List.map (fun row -> col_text row 0)

let legacy_recycle_checksum_key = "db-sync/checksum-exempted"

let has_legacy_recycle_checksum repo =
  get_meta (store repo) legacy_recycle_checksum_key = Some "1"

let clear_legacy_recycle_checksum db =
  run db "delete from sync_meta where key = ?" [ text legacy_recycle_checksum_key ]

let replace_legacy_recycle_checksum repo checksum covered_tx =
  let db = store repo in
  Sqlite.transaction db (fun () ->
      write_local_checksum db checksum covered_tx;
      clear_legacy_recycle_checksum db)

(* The wire fragment carries its own UUID. Persist its association with
   the logical edit before sending, so a journal pull can confirm it
   even when the socket response or the whole client is lost. *)
let register_upload_fragment repo ~parent_id ~sent_after items =
  let db = store repo in
  let payload = Transit_codec.to_string (Wire.Array items) in
  match row db
          {|select id from sync_upload_fragments
            where parent_id = ? and sent_after = ? and confirmed_at is null and items = ?|}
          [ text parent_id; int sent_after; text payload ]
  with
  | Some r -> col_text r 0
  | None ->
      let id = Uuid_gen.uuid () in
      Sync_journal_store.with_durable_write db (fun () ->
          run db
            "insert into sync_upload_fragments(id, parent_id, items, sent_after) values (?, ?, ?, ?)"
            [ text id; text parent_id; text payload; int sent_after ]);
      id

let confirm_upload_fragments ?(prune = true) repo ~through receipts =
  let db = store repo in
  match row db "select 1 from sync_upload_fragments where confirmed_at is null limit 1" [] with
  | None -> ()
  | Some _ ->
      Sqlite.transaction db (fun () ->
          List.iter (settle_upload_fragment db) receipts;
          (* A partial page can end before the receipt for an accepted fragment.
             A complete pull settles all attempts sent before its journal head. *)
          if prune then
            run db "delete from sync_upload_fragments where confirmed_at is null and sent_after < ?"
              [ int through ])

let fragment_checkpoint repo =
  let processed = Option.value (get_local_tx repo) ~default:0 in
  match Worker_state.sqlite_conn repo, get_graph_uuid repo, Sync_state.confirmed_conn repo with
  | Some graph, Some graph_id, Some conn when Option.is_some (Conn.db conn).storage_ref ->
      (match Sync_journal_store.checkpoint graph ~graph_id ~generation:(journal_generation repo) with
       | Some applied -> min applied processed
       | None -> processed)
  | _ -> processed

type upload_receipts =
  { by_parent : (string, Wire.t list list) Hashtbl.t
  ; fragment_ids : Sync_state.SSet.t }

let empty_upload_receipts () =
  { by_parent = Hashtbl.create 1; fragment_ids = Sync_state.SSet.empty }

let acknowledged_upload_fragments ?through repo : upload_receipts =
  let receipts = empty_upload_receipts () in
  if Sync_state.has_client_ops_conn repo then
    match rows (store repo)
            "select parent_id, items, confirmed_at, id from sync_upload_fragments where confirmed_at is not null"
            []
    with
    | [] -> receipts
    | fragments ->
        let through = match through with Some t -> t | None -> fragment_checkpoint repo in
        let fragment_ids = List.fold_left
            (fun ids r ->
               if col_int r 2 > through then ids
               else begin
                 let parent_id = col_text r 0 in
                 let items = Wire.as_seq (read_transit (col_text r 1)) in
                 let chunks = Option.value (Hashtbl.find_opt receipts.by_parent parent_id) ~default:[] in
                 Hashtbl.replace receipts.by_parent parent_id (items :: chunks);
                 Sync_state.SSet.add (col_text r 3) ids
               end)
            Sync_state.SSet.empty fragments in
        { receipts with fragment_ids }
  else receipts

(* cljs get-local-checksum-covered-tx — the graph commit the stored
   checksum covers, None when never recorded. *)
let get_local_checksum_covered_tx repo : int option =
  match get_meta (store repo) "db-sync/checksum-covered-tx" with
  | Some s -> Common_util.parse_long ~radix:10 s
  | None -> None

(* under the display-conn model pending datoms never persist on the
   durable conn, so the old-model un-apply must run at most once — the
   first split after upgrade drains the queue's phantoms; new-model
   rows only ever projected forward on the display conn *)
let pending_unapply_done repo : bool =
  Sync_state.has_client_ops_conn repo
  && get_meta (store repo) "db-sync/pending-unapply-done" = Some "1"

let mark_pending_unapply_done repo : unit =
  if Sync_state.has_client_ops_conn repo then
    set_meta (store repo) "db-sync/pending-unapply-done" "1"

let snapshot_publication_key = "pending-snapshot-publication"

type snapshot_finalization =
  { receipt : string
  ; checksum : string option
  }

type graph_creation_mode = Snapshot | Empty_graph

type graph_creation =
  { creation_id : string
  ; base : string
  ; owner : string
  ; e2ee : bool
  ; mode : graph_creation_mode
  }

type snapshot_phase = Creating of graph_creation | Staging of int | Finalizing of snapshot_finalization

type snapshot_publication =
  { graph_id : string
  ; phase : snapshot_phase
  }

let snapshot_publication repo =
  if not (Sync_state.has_client_ops_conn repo) then None
  else
    match get_meta (store repo) snapshot_publication_key with
    | None -> None
    | Some raw ->
        (match Wire.as_seq (read_transit raw) with
         | [ Wire.String graph_id; Wire.String creation_id; Wire.String base; Wire.String owner; Wire.Bool e2ee ] ->
             Some { graph_id; phase = Creating { creation_id; base; owner; e2ee; mode = Snapshot } }
         | [ Wire.String graph_id; Wire.String creation_id; Wire.String base; Wire.String owner; Wire.Bool e2ee
           ; Wire.Keyword "empty-graph" ] ->
             Some { graph_id; phase = Creating { creation_id; base; owner; e2ee; mode = Empty_graph } }
         | [ Wire.String graph_id; Wire.Int attempt ] -> Some { graph_id; phase = Staging attempt }
         | [ Wire.String graph_id; Wire.String receipt; Wire.String checksum ] ->
             Some { graph_id; phase = Finalizing { receipt; checksum = Some checksum } }
         | [ Wire.String graph_id; Wire.String receipt ] ->
             Some { graph_id; phase = Finalizing { receipt; checksum = None } }
         | _ -> failwith "Invalid pending snapshot publication")

let set_snapshot_staging db ~graph_id ~attempt =
  set_meta db snapshot_publication_key
    (write_transit (Wire.Array [ Wire.String graph_id; Wire.Int attempt ]))

let reserve_graph_creation repo ~graph_id { creation_id; base; owner; e2ee; mode } =
  let db = store repo in
  Sync_journal_store.with_durable_write db (fun () ->
      Sqlite.transaction db (fun () ->
          if snapshot_publication repo <> None then failwith "Graph setup is already pending";
          let fields =
            [ Wire.String graph_id; Wire.String creation_id; Wire.String base; Wire.String owner; Wire.Bool e2ee ]
          in
          let fields = match mode with
            | Snapshot -> fields
            | Empty_graph -> fields @ [ Wire.Keyword "empty-graph" ]
          in
          set_meta db snapshot_publication_key
            (write_transit (Wire.Array fields))))

let discard_retired_creation repo ~graph_id =
  let db = store repo in
  Sync_journal_store.with_durable_write db (fun () ->
      Sqlite.transaction db (fun () ->
          match snapshot_publication repo with
          | Some { graph_id = target; phase = Creating _ } when target = graph_id ->
              run db "delete from sync_meta where key = ?" [ text snapshot_publication_key ]
          | _ -> ()))

let finish_empty_graph_creation repo ~graph_id =
  let db = store repo in
  Sync_journal_store.with_durable_write db (fun () ->
      Sqlite.transaction db (fun () ->
          match snapshot_publication repo with
          | Some { graph_id = target; phase = Creating { mode = Empty_graph; _ } } when target = graph_id ->
              if Option.exists (( <> ) 0) (get_local_tx repo) then
                failwith "New cloud graph already has a journal position";
              set_meta db "graph-uuid" graph_id;
              set_meta db "local-tx" "0";
              run db "delete from sync_meta where key = ?" [ text snapshot_publication_key ]
          | _ -> failwith "Empty graph reservation changed"))

let begin_snapshot_staging repo ~graph_id tx_ids =
  let db = store repo in
  Sync_journal_store.with_durable_write db (fun () ->
      Sqlite.transaction db (fun () ->
          (match snapshot_publication repo with
           | Some { graph_id = target; phase = Creating { mode = Snapshot; _ } } when target = graph_id -> ()
           | _ -> failwith "Snapshot graph reservation changed");
          (* These edits are in the frozen base. Keep them in history
             while staging and publication are retried. *)
          List.iter (fun id ->
              run db "update client_ops set pending = 2 where kind = 'tx' and pending = 1 and tx_id = ?"
                [ text id ]) tx_ids;
          mark_pending_unapply_done repo;
          set_snapshot_staging db ~graph_id ~attempt:0));
  Worker_state.drop_pending_local_tx_count repo

let next_snapshot_attempt repo ~graph_id =
  let db = store repo in
  Sync_journal_store.with_durable_write db (fun () ->
      Sqlite.transaction db (fun () ->
          match snapshot_publication repo with
          | Some { graph_id = target; phase = Staging attempt } when target = graph_id ->
              let attempt = attempt + 1 in
              set_snapshot_staging db ~graph_id ~attempt;
              attempt
          | _ -> failwith "Snapshot is no longer staged for this graph"))

let begin_snapshot_publication repo ~graph_id ~attempt ~receipt ~checksum ~covered_tx =
  let db = store repo in
  Sync_journal_store.with_durable_write db (fun () ->
      Sqlite.transaction db (fun () ->
          if snapshot_publication repo <> Some { graph_id; phase = Staging attempt } then
            failwith "Snapshot is no longer staged for this graph";
          clear_legacy_recycle_checksum db;
          update_local_checksum repo checksum covered_tx;
          set_meta db snapshot_publication_key
            (write_transit
               (Wire.Array
                  [ Wire.String graph_id; Wire.String receipt; Wire.String checksum ]))))

let get_pending_local_tx_count repo : int =
  match Worker_state.pending_local_tx_count repo with
  | Some cached -> cached
  | None ->
    let c =
      match
        row (store repo)
          "select count(*) as c from client_ops where kind = 'tx' and pending = 1"
          []
      with
      | Some r -> col_int r 0
      | None -> 0
    in
    Worker_state.set_pending_local_tx_count repo c;
    c

let adjust_pending_local_tx_count repo delta =
  (* cljs: (or (get m repo) 0) — cold base is 0, NOT a db recount; the
     count query already includes a just-upserted row *)
  let base = Option.value (Worker_state.pending_local_tx_count repo) ~default:0 in
  Worker_state.set_pending_local_tx_count repo (max 0 (base + delta))

let get_failed_local_tx_count repo =
  match row (store repo) "select count(*) from client_ops where kind = 'tx' and failed = 1" [] with
  | Some r -> col_int r 0
  | None -> 0

(* cljs (exists? js/process) — any non-browser runtime (node daemon,
   native binary) counts as an RTC-capable context *)
let rtc_db_graph repo =
  Runtime_env.kind () <> Runtime_env.Browser_worker
  || get_graph_uuid repo <> None

(* ---- pending local txs ---- *)

type local_tx_entry =
  { tx_id : string
  ; outliner_op : string option
  ; forward_outliner_ops : Wire.t list
  ; inferred_outliner_ops : bool
  ; undo_redo : string option
  ; tx : Wire.t
  ; reversed_tx : Wire.t
  }

let int_to_bool i = i <> 0

(* A kind='tx' row with NULL tx_id is corruption — get_pending_local_tx_count
   counts it while a silent drop would leave a phantom-pending entry. *)
let row_to_pending_local_tx (r : Sqlite.row) : local_tx_entry =
  match col_text_opt r 0 with
  | Some tx_id ->
      let ops i =
        match col_text_opt r i with
        | Some s -> normalize_op_entries (read_transit s)
        | None -> []
      in
      { tx_id
      ; outliner_op = col_text_opt r 1
      ; undo_redo = col_text_opt r 2
      ; forward_outliner_ops = ops 3
      ; inferred_outliner_ops = int_to_bool (col_int r 4)
      ; tx = (match col_text_opt r 5 with Some s -> read_transit s | None -> Wire.Array [])
      ; reversed_tx =
          (match col_text_opt r 6 with Some s -> read_transit s | None -> Wire.Array [])
      }
  | None -> invalid_arg "client_ops tx row missing tx_id"

let pending_tx_select =
  "select tx_id, outliner_op, undo_redo, forward_outliner_ops, inferred_outliner_ops, normalized_tx_data, reversed_tx_data from client_ops where kind = 'tx'"

type upsert_result =
  { created_at : Time.epoch_ms; should_inc_pending : bool }

let upsert_local_tx_entry repo ~(tx_id : string)
    ?(created_at : Time.epoch_ms option) ?(pending = true)
    ?(failed = false) ~outliner_op ~undo_redo ~forward_outliner_ops
    ~inferred_outliner_ops ~normalized_tx_data
    ~reversed_tx_data () : upsert_result =
  let st = store repo in
  let existing =
    row st
      "select pending, created_at from client_ops where kind = 'tx' and tx_id = ?"
      [ text tx_id ]
  in
  let should_inc_pending =
    match existing with
    | Some r -> col_int r 0 <> 1
    | None -> true
  in
  let created_at' =
    match existing with
    | Some r -> Time.epoch_ms (col_int64 r 1)
    | None ->
        (match created_at with
         | Some c -> c
         | None -> Time.now ())
  in
  let b i = Sqlite.Integer (Int64.of_int (if i then 1 else 0)) in
  run st
    ("insert into client_ops (kind, created_at, tx_id, pending, failed, outliner_op, undo_redo, "
     ^ "forward_outliner_ops, inferred_outliner_ops, "
     ^ "normalized_tx_data, reversed_tx_data) "
     ^ "values ('tx', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) "
     ^ "on conflict(tx_id) do update set created_at = excluded.created_at, pending = excluded.pending, "
     ^ "failed = excluded.failed, outliner_op = excluded.outliner_op, undo_redo = excluded.undo_redo, "
     ^ "forward_outliner_ops = excluded.forward_outliner_ops, "
     ^ "rebase_outliner_ops = null, "
     ^ "inferred_outliner_ops = excluded.inferred_outliner_ops, normalized_tx_data = excluded.normalized_tx_data, "
     ^ "reversed_tx_data = excluded.reversed_tx_data")
    [ Sqlite.Integer (Time.epoch_ms_to_int64 created_at')
    ; text tx_id
    ; b pending
    ; b failed
    ; text_opt (kw_to_str outliner_op)
    ; text_opt (kw_to_str undo_redo)
    ; text (write_transit (Wire.Array forward_outliner_ops))
    ; b inferred_outliner_ops
    ; text (write_transit normalized_tx_data)
    ; text (write_transit reversed_tx_data)
    ];
  { created_at = created_at'; should_inc_pending = should_inc_pending }

(* Rebuilding and sending use the resolved datoms. Keep the surviving
   intent while the row is pending, in case a newer base invalidates
   those datoms. History continues to use the resolved transaction. *)
let update_local_tx_resolved ?(failed_saves = ([], [])) ?rebase_ops repo (tx_id : string)
    (normalized_tx_data : Wire.t) : unit =
  let db = store repo in
  let replace () =
    run db
      {|update client_ops set
          original_tx_data = case when history_id is not null then coalesce(original_tx_data, normalized_tx_data) end,
          normalized_tx_data = ?, forward_outliner_ops = ?, rebase_outliner_ops = ?
        where kind = 'tx' and tx_id = ?|}
      [ text (write_transit normalized_tx_data)
      ; text (write_transit (Wire.Array []))
      ; text_opt (Option.map (fun ops -> write_transit (Wire.Array ops)) rebase_ops)
      ; text tx_id ] in
  match failed_saves with
  | [], _ -> replace ()
  | items, ops ->
      (* Keep the uploadable remainder in its original queue position.
         A failed record retains the missing blocks' unsent edits. Both
         changes must survive a restart together. *)
      Sync_journal_store.with_durable_write db (fun () ->
          Sqlite.transaction db (fun () ->
              ignore (upsert_local_tx_entry repo ~tx_id:(Uuid_gen.uuid ())
                ~pending:false ~failed:true ~outliner_op:(Some "save-block") ~undo_redo:None
                ~forward_outliner_ops:ops ~inferred_outliner_ops:false
                ~normalized_tx_data:(Wire.Array items) ~reversed_tx_data:(Wire.Array []) ());
              replace ()))

let get_local_tx_entry repo (tx_id : string) : local_tx_entry option =
  if not (Sync_state.uuid_string tx_id) then None
  else
    match
      row (store repo)
        (pending_tx_select ^ " and tx_id = ? limit 1")
        [ text tx_id ]
    with
    | Some r -> Some (row_to_pending_local_tx r)
    | None -> None

let install_bootstrap_outbox repo ops
    ({ tx_id; tx_data; reversed_tx_data } : Sync_journal_store.bootstrap_outbox) =
  Sync_journal_store.with_durable_write ops (fun () ->
      Sqlite.transaction ops (fun () ->
          if get_local_tx repo = None then update_local_tx repo 0;
          if row ops "select 1 from client_ops where tx_id = ?" [ text tx_id ] = None then
            ignore (upsert_local_tx_entry repo ~tx_id
                      ~outliner_op:None ~undo_redo:(Some "none")
                      ~forward_outliner_ops:[]
                      ~inferred_outliner_ops:true ~normalized_tx_data:tx_data
                      ~reversed_tx_data ());
          mark_pending_unapply_done repo));
  Worker_state.drop_pending_local_tx_count repo

let get_pending_local_txs repo ?(limit : int option) () : local_tx_entry list =
  let sql =
    pending_tx_select
    ^ " and pending = 1 order by created_at asc, id asc"
    ^ (match limit with Some _ -> " limit ?" | None -> "")
  in
  let params = match limit with Some n -> [ int n ] | None -> [] in
  rows (store repo) sql params
  |> List.map row_to_pending_local_tx

(* rows whose forward datoms may still be persisted on the conn under
   the old single-conn model: pending (awaiting server) and failed
   (rejected/dropped). Failed rows were usually already un-applied by
   the old rollback path, but rows whose rollback hit Reverse_failed
   were not — include them all and let the stale-restore guards make
   the second un-apply a no-op for cleanly rolled-back rows *)
let get_unconfirmed_local_txs repo : local_tx_entry list =
  rows (store repo)
    (pending_tx_select
     ^ " and (pending = 1 or failed = 1) order by created_at asc, id asc")
    []
  |> List.map row_to_pending_local_tx

(* lean variant for the un-apply pass: only the columns it reads —
   skips the per-row transit decode of the outliner-op blobs *)
type unconfirmed_tx_row =
  { un_tx_id : string
  ; un_failed : bool
  ; un_normalized_tx_data : string option
  ; un_reversed_tx_data : string option
  }

let get_unconfirmed_tx_data repo : unconfirmed_tx_row list =
  rows (store repo)
    ("select tx_id, failed, normalized_tx_data, reversed_tx_data from client_ops"
     ^ " where kind = 'tx' and (pending = 1 or failed = 1)"
     ^ " order by created_at asc, id asc")
    []
  |> List.map (fun r ->
         match col_text_opt r 0 with
         | Some tx_id ->
             { un_tx_id = tx_id
             ; un_failed = int_to_bool (col_int r 1)
             ; un_normalized_tx_data = col_text_opt r 2
             ; un_reversed_tx_data = col_text_opt r 3 }
         | None -> invalid_arg "client_ops tx row missing tx_id")

let get_pending_local_tx_ids repo ?(limit : int option) () : string list =
  let sql =
    "select tx_id from client_ops where kind = 'tx' and pending = 1 order by created_at asc, id asc"
    ^ (match limit with Some _ -> " limit ?" | None -> "")
  in
  let params = match limit with Some n -> [ int n ] | None -> [] in
  rows (store repo) sql params
  |> List.map (fun r ->
         match col_text_opt r 0 with
         | Some tx_id -> tx_id
         | None -> invalid_arg "client_ops tx row missing tx_id")

(* queue-ordered pending rows for a known id set — confirm/reject paths
   only need the rows the server named, not a decode of the whole queue *)
let get_pending_local_txs_in repo (tx_ids : string list) : local_tx_entry list =
  (* chunk the IN list — sqlite variable limits differ across builds *)
  let rec chunks acc xs =
    match xs with
    | [] -> List.rev acc
    | _ ->
        let rec take n xs acc' =
          match n, xs with
          | 0, _ | _, [] -> (List.rev acc', xs)
          | _, x :: tl -> take (n - 1) tl (x :: acc')
        in
        let c, rest = take 500 xs [] in
        chunks (c :: acc) rest
  in
  List.concat_map
    (fun ids ->
       match ids with
       | [] -> []
       | _ ->
           let ph = String.concat "," (List.map (fun _ -> "?") ids) in
           rows (store repo)
             (pending_tx_select
              ^ " and pending = 1 and tx_id in (" ^ ph
              ^ ") order by created_at asc, id asc")
             (List.map text ids)
           |> List.map row_to_pending_local_tx)
    (chunks [] tx_ids)

(* Upload reads the saved rebase ops after resolution and the original
   forward ops before resolution. History reads the full local_tx_entry
   and keeps its own view of the forward ops. *)
type pending_tx_row =
  { tx_id : string
  ; outliner_op : string option
  ; forward_outliner_ops : Wire.t list Lazy.t
  ; tx : Wire.t }

let row_to_pending_tx_row (r : Sqlite.row) : pending_tx_row =
  match col_text_opt r 0 with
  | Some tx_id ->
      { tx_id
      ; outliner_op = col_text_opt r 1
      ; tx =
          (match col_text_opt r 2 with
           | Some s -> read_transit s
           | None -> Wire.Array [])
      ; forward_outliner_ops =
          lazy
            (match col_text_opt r 3 with
             | Some s -> normalize_op_entries (read_transit s)
             | None -> []) }
  | None -> invalid_arg "client_ops tx row missing tx_id"

let pending_tx_row_select =
  "select tx_id, outliner_op, normalized_tx_data, coalesce(rebase_outliner_ops, forward_outliner_ops) from client_ops where kind = 'tx'"

let get_pending_tx_rows repo ?(limit : int option) ?(offset = 0) () : pending_tx_row list =
  let sql =
    pending_tx_row_select
    ^ " and pending = 1 order by created_at asc, id asc"
    ^ (match limit with Some _ -> " limit ? offset ?" | None -> "")
  in
  let params = match limit with Some n -> [ int n; int offset ] | None -> [] in
  rows (store repo) sql params
  |> List.map row_to_pending_tx_row

(* lean counterpart of get_pending_local_txs_in *)
let get_pending_tx_rows_in repo (tx_ids : string list) : pending_tx_row list =
  let rec chunks acc xs =
    match xs with
    | [] -> List.rev acc
    | _ ->
        let rec take n xs acc' =
          match n, xs with
          | 0, _ | _, [] -> (List.rev acc', xs)
          | _, x :: tl -> take (n - 1) tl (x :: acc')
        in
        let c, rest = take 500 xs [] in
        chunks (c :: acc) rest
  in
  List.concat_map
    (fun ids ->
       match ids with
       | [] -> []
       | _ ->
           let ph = String.concat "," (List.map (fun _ -> "?") ids) in
           rows (store repo)
             (pending_tx_row_select
              ^ " and pending = 1 and tx_id in (" ^ ph
              ^ ") order by created_at asc, id asc")
             (List.map text ids)
           |> List.map row_to_pending_tx_row)
    (chunks [] tx_ids)

(* ---- sync_conflicts ---- *)

type sync_conflict =
  { id : int
  ; block_uuid : string
  ; attr : string
  ; value : string
  ; remote_t : int option
  ; created_at : Time.epoch_ms
  }

let add_sync_conflicts repo (conflicts : (string * string * string * int) list) =
  let st = store repo in
  let now = Time.epoch_ms_to_int64 (Time.now ()) in
  List.iter
    (fun (block_uuid, attr, value, remote_t) ->
       if Sync_state.uuid_string block_uuid then begin
         run st "delete from sync_conflicts where block_uuid = ? and attr = ?"
           [ text block_uuid; text attr ];
         if value <> "" then
           run st
             ("insert into sync_conflicts (block_uuid, attr, value, remote_t, created_at) "
              ^ "values (?, ?, ?, ?, ?) on conflict(block_uuid, attr, value) do update set "
              ^ "remote_t = excluded.remote_t, created_at = excluded.created_at")
             [ text block_uuid; text attr; text value; int remote_t; Sqlite.Integer now ]
       end)
    conflicts;
  drop_conflicts_cache st

let conflict_row r =
  { id = col_int r 0
  ; block_uuid = col_text r 1
  ; attr = col_text r 2
  ; value = col_text r 3
  ; remote_t = col_int_opt r 4
  ; created_at = Time.epoch_ms (col_int64 r 5)
  }

let get_all_sync_conflicts repo : sync_conflict list =
  let st = store repo in
  match List.assq_opt st !conflicts_cache with
  | Some cached ->
      List.map
        (fun (id, block_uuid, attr, value, remote_t, created_at) ->
           { id; block_uuid; attr; value; remote_t; created_at })
        cached
  | None ->
      let found =
        rows st
          "select id, block_uuid, attr, value, remote_t, created_at from sync_conflicts order by created_at desc, id desc"
          []
        |> List.map conflict_row
      in
      let cached =
        List.map
          (fun c -> (c.id, c.block_uuid, c.attr, c.value, c.remote_t, c.created_at))
          found
      in
      conflicts_cache := (st, cached) :: List.filter (fun (d, _) -> d != st) !conflicts_cache;
      found

let get_sync_conflicts repo (block_uuid : string) : sync_conflict list =
  if not (Sync_state.uuid_string block_uuid) then []
  else
    let st = store repo in
    match List.assq_opt st !conflicts_cache with
    | Some [] -> []
    | _ ->
        rows st
          "select id, block_uuid, attr, value, remote_t, created_at from sync_conflicts where block_uuid = ? order by created_at desc, id desc"
          [ text block_uuid ]
        |> List.map conflict_row

let clear_sync_conflicts repo (block_uuid : string) =
  if Sync_state.uuid_string block_uuid then begin
    let st = store repo in
    run st "delete from sync_conflicts where block_uuid = ?"
      [ text block_uuid ];
    drop_conflicts_cache st
  end

let pending_tx_id st tx_id =
  match
    row st "select pending from client_ops where kind = 'tx' and tx_id = ?"
      [ text tx_id ]
  with
  | Some r -> col_int r 0 = 1
  | None -> false

let mark_pending_txs_false repo (tx_ids : string list) : int =
  let st = store repo in
  let ids = List.filter Sync_state.uuid_string tx_ids in
  let n = List.length (List.filter (pending_tx_id st) ids) in
  List.iter (settle_pending_tx st) ids;
  n

let mark_failed_txs repo (tx_ids : string list) : int =
  let st = store repo in
  let ids = List.filter Sync_state.uuid_string tx_ids in
  Sync_journal_store.with_durable_write st (fun () ->
      Sqlite.transaction st (fun () ->
          List.fold_left (fun removed id ->
              match row st "select history_id from client_ops where kind = 'tx' and tx_id = ? and pending = 1"
                      [text id] with
              | None -> removed
              | Some r ->
                  match col_text_opt r 0 with
                  | None ->
                      run st "update client_ops set pending = 0, failed = 1, rebase_outliner_ops = null where tx_id = ?"
                        [text id];
                      removed + 1
                  | Some root ->
                      let count = match row st "select count(*) from client_ops where history_id = ? and pending = 1"
                          [text root] with
                        | Some count -> col_int count 0
                        | None -> assert false in
                      block_history st ~stop_upload:true root;
                      removed + count)
            0 ids))

(* apply-txs/clear-pending-txs! — mark every pending tx non-pending *)
let clear_pending_txs repo : int =
  mark_pending_txs_false repo (get_pending_local_tx_ids repo ())

(* ---- asset ops ---- *)

(* local-asset-op-map: {:block/uuid u :update-asset|:remove-asset [kw t value]} *)
let local_asset_op_map op_type t (value : Wire.t) : Wire.t =
  let asset_uuid =
    match Wire.get "block-uuid" value with
    | Some (Wire.Uuid u | Wire.String u) -> u
    | _ -> invalid_arg "asset op missing :block-uuid"
  in
  Wire.Map
    [ Wire.Keyword "block/uuid", Wire.Uuid asset_uuid
    ; Wire.Keyword op_type
    , Wire.Array [ Wire.Keyword op_type; Wire.Int t; value ] ]

let asset_op_by_uuid st (block_uuid : string) : Wire.t option =
  match
    row st
      "select asset_uuid, asset_op, asset_t, asset_value from client_ops where kind = 'asset' and asset_uuid = ? limit 1"
      [ text block_uuid ]
  with
  | Some r ->
      let op_type = col_text r 1 in
      let t = col_int r 2 in
      let value =
        match col_text_opt r 3 with
        | Some s -> read_transit s
        | None -> Wire.Map [ Wire.Keyword "block-uuid", Wire.Uuid block_uuid ]
      in
      Some (local_asset_op_map op_type t value)
  | None -> None

let upsert_asset_op st (op_type : string) (t : int) (value : Wire.t) =
  let block_uuid =
    match Wire.get "block-uuid" value with
    | Some (Wire.Uuid u | Wire.String u) -> u
    | _ -> invalid_arg "asset op missing :block-uuid"
  in
  Sqlite.transaction st (fun () ->
      run st "delete from client_ops where kind = 'asset' and asset_uuid = ?"
        [ text block_uuid ];
      run st
        "insert into client_ops (kind, created_at, asset_uuid, asset_op, asset_t, asset_value) values ('asset', ?, ?, ?, ?, ?)"
        [ Sqlite.Integer (Time.epoch_ms_to_int64 (Time.now ()))
        ; text block_uuid
        ; text op_type
        ; int t
        ; text (write_transit value) ])

(* add-asset-ops: ops are [op-kw t {:block-uuid ...}] wire forms *)
let add_asset_ops repo (ops : Wire.t list) =
  let st = store repo in
  List.iter
    (fun op ->
       match Wire.as_seq op with
       | [ Wire.Keyword op_type; t_w; value ] ->
           let t = Option.value (Wire.as_int t_w) ~default:0 in
           let existing =
             match Wire.get "block-uuid" value with
             | Some (Wire.Uuid u | Wire.String u) -> asset_op_by_uuid st u
             | _ -> None
           in
           let existing_t k =
             match existing with
             | Some m ->
                 (match Wire.get k m with
                  | Some v ->
                      (match Wire.as_seq v with
                       | [ _; tw; _ ] -> Option.value (Wire.as_int tw) ~default:0
                       | _ -> 0)
                  | None -> 0)
             | None -> 0
           in
           (match op_type with
            | "update-asset" ->
                (* skip if an existing remove-op has t > this t *)
                if not (existing_t "remove-asset" > t) then
                  upsert_asset_op st "update-asset" t value
            | "remove-asset" ->
                if not (existing_t "update-asset" > t) then
                  upsert_asset_op st "remove-asset" t value
            | _ -> ())
       | _ -> ())
    ops

let add_all_exists_asset_as_ops repo =
  match Worker_state.datascript_conn repo with
  | None -> invalid_arg (Printf.sprintf "no datascript conn for %s" repo)
  | Some conn ->
      let db = Conn.db conn in
      let uuids =
        datoms db Avet ~a:"logseq.property.asset/type" ()
        |> Seq.filter_map (fun (d : datom) ->
               match find_datom db Eavt ~e:d.e ~a:"block/uuid" () with
               | Some ud ->
                   (match ud.v with Uuid u | String u -> Some u | _ -> None)
               | None -> None)
        |> List.of_seq
        |> List.sort_uniq String.compare
      in
      add_asset_ops repo
        (List.map
           (fun u ->
              Wire.Array
                [ Wire.Keyword "update-asset"; Wire.Int 1
                ; Wire.Map [ Wire.Keyword "block-uuid", Wire.Uuid u ] ])
           uuids)

let complete_snapshot_publication repo ~graph_id ~receipt =
  let db = store repo in
  Sync_journal_store.with_durable_write db (fun () ->
      Sqlite.transaction db (fun () ->
          match snapshot_publication repo with
          | Some { graph_id = target; phase = Finalizing final }
            when target = graph_id && final.receipt = receipt ->
            run db "update client_ops set pending = 0, rebase_outliner_ops = null where kind = 'tx' and pending = 2" [];
            reset_local_tx_state db receipt;
            add_all_exists_asset_as_ops repo;
            run db "delete from sync_meta where key = ?" [ text snapshot_publication_key ]
          | _ -> ()));
  Worker_state.drop_pending_local_tx_count repo

let get_unpushed_asset_ops_count repo : int =
  match
    row (store repo)
      "select count(*) as c from client_ops where kind = 'asset'" []
  with
  | Some r -> col_int r 0
  | None -> 0

type asset_op_kind = Update_asset | Remove_asset

type queued_asset_op =
  { id : int64
  ; uuid : string
  ; kind : asset_op_kind
  ; t : int
  ; value : Wire.t
  }

let queued_asset_ops db : queued_asset_op list =
  rows db
    "select asset_op, asset_t, asset_value, id from client_ops where kind = 'asset' order by id asc"
    []
  |> List.filter_map (fun r ->
         let kind =
           match col_text_opt r 0 with
           | Some "update-asset" -> Some Update_asset
           | Some "remove-asset" -> Some Remove_asset
           | _ -> None
         in
         match kind, col_text_opt r 2 with
         | Some kind, Some payload ->
             let value = read_transit payload in
             (match Wire.get "block-uuid" value with
              | Some (Wire.Uuid uuid | Wire.String uuid) ->
                  Some { id = col_int64 r 3; uuid; kind; t = col_int r 1; value }
              | _ -> None)
         | _ -> None)

let get_all_asset_ops repo : Wire.t list =
  queued_asset_ops (store repo)
  |> List.map (fun op ->
         let kind = match op.kind with Update_asset -> "update-asset" | Remove_asset -> "remove-asset" in
         local_asset_op_map kind op.t op.value)

let asset_op_is_pending db op =
  Option.is_some
    (row db "select 1 from client_ops where kind = 'asset' and id = ?" [ Sqlite.Integer op.id ])

let complete_asset_op db op =
  run db "delete from client_ops where kind = 'asset' and id = ?" [ Sqlite.Integer op.id ]

let remove_asset_op repo (asset_uuid : string) =
  run (store repo)
    "delete from client_ops where kind = 'asset' and asset_uuid = ?"
    [ text asset_uuid ]

let cleanup_finished_history_ops repo (protected_tx_ids : string list) : int =
  let st = store repo in
  let protected_set =
    List.fold_left (fun ids id ->
        match row st "select history_id from client_ops where tx_id = ?" [text id] with
        | Some r -> Sync_state.SSet.add (Option.value (col_text_opt r 0) ~default:id) ids
        | None -> ids) Sync_state.SSet.empty protected_tx_ids in
  let ids =
    rows st
      {|select tx_id, history_id from client_ops c where kind = 'tx' and pending = 0
        and failed = 0 and history_blocked = 0 and tx_id is not null
        and not exists (select 1 from client_ops p where p.history_id = c.history_id and p.pending = 1)|}
      []
    |> List.filter_map (fun r ->
           match col_text_opt r 0 with
           | Some id when not (Sync_state.SSet.mem (Option.value (col_text_opt r 1) ~default:id) protected_set) -> Some id
           | _ -> None)
  in
  List.iter
    (fun id ->
       run st "delete from client_ops where kind = 'tx' and tx_id = ?"
         [ text id ])
    ids;
  List.length ids
