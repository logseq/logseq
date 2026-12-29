(* Transaction-time temporal projection used by Time Machine.

   Each changed entity writes a compact row at [version] (stripping fields
   already stored in dedicated columns). The first time a pre-existing entity
   is changed, a single [version = 0] row captures its pre-change state. All
   as-of reads reduce to one indexed [max(version <= target)] query per
   candidate UUID, with deduplicated edge tables for candidate discovery. *)

open Datascript

type payload_ref =
  | No_payload
  | Encoded_payload of string
  | Decoded_payload of Wire.t

type state_row =
  { state_version : int
  ; state_eid : int
  ; state_uuid : string
  ; state_deleted : bool
  ; state_page_uuid : string option
  ; state_parent_uuid : string option
  ; state_title : string option
  ; state_order : string option
  ; state_outline_excluded : bool
  ; state_payload : payload_ref
  }

let write_payload payload = Transit_codec.to_string payload

let payload_cache : (string, Wire.t option) Hashtbl.t = Hashtbl.create 1024
let payload_cache_limit = 2048

let decode_payload payload =
  match Hashtbl.find_opt payload_cache payload with
  | Some value -> value
  | None ->
      let value =
        match Transit_codec.of_string payload with
        | Wire.Nil -> None
        | value -> Some value
      in
      if Hashtbl.length payload_cache >= payload_cache_limit then
        Hashtbl.reset payload_cache;
      Hashtbl.replace payload_cache payload value;
      value

let payload_wire = function
  | No_payload -> None
  | Encoded_payload payload -> decode_payload payload
  | Decoded_payload payload -> Some payload

let sql_payload = function
  | No_payload -> Sqlite.Null
  | Encoded_payload payload -> Sqlite.Text payload
  | Decoded_payload payload -> Sqlite.Text (write_payload payload)

let sql_bool value = Sqlite.Integer (if value then 1L else 0L)

let sql_text_opt = function
  | Some value -> Sqlite.Text value
  | None -> Sqlite.Null

let json_string_array values =
  let buf = Buffer.create (List.length values * 40 + 2) in
  Buffer.add_char buf '[';
  List.iteri
    (fun i value ->
      if i > 0 then Buffer.add_char buf ',';
      Buffer.add_char buf '"';
      String.iter
        (fun ch ->
          match ch with
          | '"' -> Buffer.add_string buf "\\\""
          | '\\' -> Buffer.add_string buf "\\\\"
          | c -> Buffer.add_char buf c)
        value;
      Buffer.add_char buf '"')
    values;
  Buffer.add_char buf ']';
  Buffer.contents buf

let insert_state_sql =
  "insert into history_entity_version "
  ^ "(source, version, eid, uuid, deleted, page_uuid, parent_uuid, "
  ^ "title, block_order, outline_excluded, payload) "
  ^ "values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) "
  ^ "on conflict(source, version, uuid) do update set "
  ^ "eid = excluded.eid, deleted = excluded.deleted, "
  ^ "page_uuid = excluded.page_uuid, parent_uuid = excluded.parent_uuid, "
  ^ "title = excluded.title, block_order = excluded.block_order, "
  ^ "outline_excluded = excluded.outline_excluded, payload = excluded.payload"

let upsert_page_edge_sql =
  "insert into history_page_entity (source, page_uuid, uuid, first_version) "
  ^ "values (?, ?, ?, ?) on conflict(source, page_uuid, uuid) do update set "
  ^ "first_version = min(history_page_entity.first_version, excluded.first_version)"

let upsert_parent_edge_sql =
  "insert into history_parent_child (source, parent_uuid, child_uuid, first_version) "
  ^ "values (?, ?, ?, ?) on conflict(source, parent_uuid, child_uuid) do update set "
  ^ "first_version = min(history_parent_child.first_version, excluded.first_version)"

let insert_state_row_txn db ~source (row : state_row) =
  Sync_client_op.run db insert_state_sql
    [ Sqlite.Text source
    ; Sqlite.Integer (Int64.of_int row.state_version)
    ; Sqlite.Integer (Int64.of_int row.state_eid)
    ; Sqlite.Text row.state_uuid
    ; sql_bool row.state_deleted
    ; sql_text_opt row.state_page_uuid
    ; sql_text_opt row.state_parent_uuid
    ; sql_text_opt row.state_title
    ; sql_text_opt row.state_order
    ; sql_bool row.state_outline_excluded
    ; sql_payload row.state_payload ];
  (match row.state_page_uuid with
   | Some page_uuid when page_uuid <> "" ->
       Sync_client_op.run db upsert_page_edge_sql
         [ Sqlite.Text source
         ; Sqlite.Text page_uuid
         ; Sqlite.Text row.state_uuid
         ; Sqlite.Integer (Int64.of_int row.state_version) ]
   | _ -> ());
  match row.state_parent_uuid with
  | Some parent_uuid when parent_uuid <> "" ->
      Sync_client_op.run db upsert_parent_edge_sql
        [ Sqlite.Text source
        ; Sqlite.Text parent_uuid
        ; Sqlite.Text row.state_uuid
        ; Sqlite.Integer (Int64.of_int row.state_version) ]
  | _ -> ()

let entity_uuid (ent : entity) =
  match Ldb.value ent "block/uuid" with
  | Some (Uuid uuid) | Some (String uuid) -> Some uuid
  | _ -> None

let ref_uuid (ent : entity) attr =
  match Ldb.ref_ent ent attr with
  | Some target -> entity_uuid target
  | None -> None

let string_value (ent : entity) attr =
  match Ldb.value ent attr with
  | Some (String value) -> Some value
  | _ -> None

let outline_excluded_entity (ent : entity) =
  Ldb.value ent "logseq.property/created-from-property" <> None
  || Ldb.value ent "block/closed-value-property" <> None

let rec enrich_ref_identities db wire =
  let db_id pairs =
    List.find_map
      (fun (key, value) ->
        match key, value with
        | Wire.Keyword "db/id", Wire.Int id -> Some id
        | Wire.Keyword "db/id", Wire.Int64 id -> Some (Int64.to_int id)
        | _ -> None)
      pairs
  in
  let identity_pairs id =
    fold_datoms
      (fun acc (d : datom) ->
        match d.a with
        | "block/uuid" ->
            (Wire.keyword "block/uuid", Ds_wire.transit_of_value d.v) :: acc
        | "db/ident" -> (
            match d.v with
            | Keyword ident -> (Wire.keyword "db/ident", Wire.keyword ident) :: acc
            | _ -> acc)
        | _ -> acc)
      [] db Eavt ~e:id ()
  in
  match wire with
  | Wire.Map pairs -> (
      match db_id pairs with
      | Some id when List.length pairs = 1 ->
          Wire.Map (pairs @ identity_pairs id)
      | _ ->
          Wire.Map
            (List.map (fun (key, value) -> key, enrich_ref_identities db value) pairs))
  | Wire.List xs -> Wire.List (List.map (enrich_ref_identities db) xs)
  | Wire.Array xs -> Wire.Array (List.map (enrich_ref_identities db) xs)
  | Wire.Set xs -> Wire.Set (List.map (enrich_ref_identities db) xs)
  | _ -> wire

let has_prefix prefix s =
  let n = String.length prefix in
  String.length s >= n && String.sub s 0 n = prefix

let is_temporal_property_key = function
  | Wire.Keyword key ->
      has_prefix "logseq.property/" key
      || has_prefix "user.property/" key
      || has_prefix "user.property." key
      || has_prefix "plugin.property/" key
      || has_prefix "plugin.property." key
  | _ -> false

let temporal_property_refs_key = "logseq.temporal/property-refs"

let entity_uuid_by_ident db ident =
  match Seq.uncons (datoms db Avet ~a:"db/ident" ~v:(Keyword ident) ()) with
  | Some ((ident_datom : datom), _) -> (
      match find_datom db Eavt ~e:ident_datom.e ~a:"block/uuid" () with
      | Some (uuid_datom : datom) -> (
          match uuid_datom.v with
          | Uuid uuid -> Some uuid
          | _ -> None)
      | None -> None)
  | None -> None

let add_property_ref_metadata db wire =
  match wire with
  | Wire.Map entries ->
      let refs =
        entries
        |> List.filter_map
             (fun (key, _) ->
               match key with
               | Wire.Keyword ident when is_temporal_property_key key -> (
                   match entity_uuid_by_ident db ident with
                   | Some uuid ->
                       Some
                         (Wire.Map
                            [ Wire.keyword "db/ident", Wire.keyword ident
                            ; Wire.keyword "block/uuid", Wire.Uuid uuid ])
                   | None -> None)
               | _ -> None)
      in
      if refs = [] then wire
      else
        Wire.Map
          ((Wire.keyword temporal_property_refs_key, Wire.Array refs) :: entries)
  | _ -> wire

let pulled_payload (db : db) eid =
  match pull_string db "[*]" (Entity_id eid) with
  | Some pulled ->
      Some
        (add_property_ref_metadata db
           (enrich_ref_identities db (Ds_wire.transit_of_pulled pulled)))
  | None -> None

let is_stripped_payload_key = function
  | Wire.Keyword
      ( "db/id" | "block/uuid" | "block/title" | "block/order"
      | "block/page" | "block/parent" | "block/created-at" | "block/updated-at" ) ->
      true
  | _ -> false

let compact_payload = function
  | Wire.Map entries -> (
      match List.filter (fun (k, _) -> not (is_stripped_payload_key k)) entries with
      | [] -> No_payload
      | remaining -> Decoded_payload (Wire.Map remaining))
  | other -> Decoded_payload other

let upsert_wire_field key value fields =
  let matches = function
    | Wire.Keyword name | Wire.String name -> name = key
    | _ -> false
  in
  (Wire.keyword key, value) :: List.filter (fun (existing, _) -> not (matches existing)) fields

let with_wire_fields payload fields =
  match payload with
  | Wire.Map entries ->
      Wire.Map
        (List.fold_left
           (fun entries (key, value) -> upsert_wire_field key value entries)
           entries fields)
  | _ -> payload

let uuid_ref_wire uuid =
  Wire.Map [ Wire.keyword "block/uuid", Wire.Uuid uuid ]

let reconstruct_payload (row : state_row) : Wire.t option =
  if row.state_deleted then None
  else
    let base_entries =
      match payload_wire row.state_payload with
      | Some (Wire.Map entries) -> entries
      | _ -> []
    in
    let fields =
      [ "db/id", Wire.Int row.state_eid
      ; "block/uuid", Wire.Uuid row.state_uuid ]
      @ (match row.state_title with Some t -> [ "block/title", Wire.String t ] | None -> [])
      @ (match row.state_order with Some o -> [ "block/order", Wire.String o ] | None -> [])
      @ (match row.state_page_uuid with Some p -> [ "block/page", uuid_ref_wire p ] | None -> [])
      @ (match row.state_parent_uuid with Some p -> [ "block/parent", uuid_ref_wire p ] | None -> [])
    in
    Some (with_wire_fields (Wire.Map base_entries) fields)

let changed_eids (tx_data : datom list) =
  let seen = Hashtbl.create 16 in
  List.fold_left
    (fun acc (d : datom) ->
      if Hashtbl.mem seen d.e then acc
      else begin
        Hashtbl.replace seen d.e ();
        d.e :: acc
      end)
    [] tx_data
  |> List.rev

let snapshot_of_entity ~version ~eid ~uuid db ent_opt =
  match ent_opt with
  | None ->
      { state_version = version
      ; state_eid = eid
      ; state_uuid = uuid
      ; state_deleted = true
      ; state_page_uuid = None
      ; state_parent_uuid = None
      ; state_title = None
      ; state_order = None
      ; state_outline_excluded = false
      ; state_payload = No_payload
      }
  | Some ent ->
      { state_version = version
      ; state_eid = eid
      ; state_uuid = uuid
      ; state_deleted = false
      ; state_page_uuid = ref_uuid ent "block/page"
      ; state_parent_uuid = ref_uuid ent "block/parent"
      ; state_title = string_value ent "block/title"
      ; state_order = string_value ent "block/order"
      ; state_outline_excluded = outline_excluded_entity ent
      ; state_payload =
          (match pulled_payload db eid with
           | Some p -> compact_payload p
           | None -> No_payload)
      }

let payload_encoded_opt = function
  | No_payload -> None
  | Encoded_payload s -> Some s
  | Decoded_payload w -> Some (write_payload w)

let snapshots_equal (a : state_row) (b : state_row) =
  a.state_deleted = b.state_deleted
  && a.state_page_uuid = b.state_page_uuid
  && a.state_parent_uuid = b.state_parent_uuid
  && a.state_title = b.state_title
  && a.state_order = b.state_order
  && a.state_outline_excluded = b.state_outline_excluded
  && payload_encoded_opt a.state_payload = payload_encoded_opt b.state_payload

let existing_history_uuids db ~source uuids =
  let set = Hashtbl.create (List.length uuids) in
  if uuids <> [] then
    Sync_client_op.rows db
      "select distinct uuid from history_entity_version where source = ? and uuid in (select value from json_each(?))"
      [ Sqlite.Text source; Sqlite.Text (json_string_array uuids) ]
    |> List.iter (fun r -> Hashtbl.replace set (Sync_client_op.col_text r 0) ());
  set

(* Group changed eids by stable UUID so same-tx eid replacements produce one
   canonical row per UUID, skip no-op changes (e.g. only :block/updated-at),
   and emit a version=0 row only on the first change to a pre-existing entity. *)
let record_tx_report_txn db ~source (tx_report : tx_report) : int =
  match changed_eids tx_report.tx_data with
  | [] -> 0
  | eids ->
      let version = tx_report.db_after.max_tx in
      let by_uuid : (string, (int * entity option) * (int * entity option)) Hashtbl.t =
        Hashtbl.create (List.length eids)
      in
      let ordered_uuids = ref [] in
      List.iter
        (fun eid ->
          let after = Ldb.ent_of_id tx_report.db_after eid in
          let before = Ldb.ent_of_id tx_report.db_before eid in
          let indexed = match after with Some _ -> after | None -> before in
          match Option.bind indexed entity_uuid with
          | None -> ()
          | Some uuid ->
              let prev_before, prev_after =
                match Hashtbl.find_opt by_uuid uuid with
                | Some pair -> pair
                | None ->
                    ordered_uuids := uuid :: !ordered_uuids;
                    (eid, None), (eid, None)
              in
              let next_before =
                match prev_before, before with
                | (_, Some _), _ -> prev_before
                | _, Some _ -> (eid, before)
                | _ -> prev_before
              in
              let next_after =
                match after, prev_after with
                | Some _, (_, None) -> (eid, after)
                | Some _, (prev_eid, Some _) when eid >= prev_eid -> (eid, after)
                | _ -> prev_after
              in
              Hashtbl.replace by_uuid uuid (next_before, next_after))
        eids;
      let uuids = List.rev !ordered_uuids in
      if uuids = [] then 0
      else
        let existing = existing_history_uuids db ~source uuids in
        let written = ref 0 in
        List.iter
          (fun uuid ->
            let (before_eid, before_ent), (after_eid, after_ent) = Hashtbl.find by_uuid uuid in
            let after_row = snapshot_of_entity ~version ~eid:after_eid ~uuid tx_report.db_after after_ent in
            let before_row = snapshot_of_entity ~version:0 ~eid:before_eid ~uuid tx_report.db_before before_ent in
            if not (snapshots_equal before_row after_row) then begin
              if Option.is_some before_ent && not (Hashtbl.mem existing uuid) then
                insert_state_row_txn db ~source before_row;
              insert_state_row_txn db ~source after_row;
              incr written
            end)
          uuids;
        !written

let record_tx_report ?(source = History_store.source_local) repo (tx_report : tx_report) =
  let db = History_store.db repo in
  ignore (Sqlite.transaction db (fun () -> record_tx_report_txn db ~source tx_report))

(* Record both temporal entity rows and local history_tx/history_page metadata
   in a single SQLite transaction, coalescing edits within the 5-minute window. *)
let record_local_tx_report ?(index_pages = true) ?created_at repo (tx_report : tx_report) =
  ignore (History_store.local_start_version repo ~current_version:tx_report.db_before.max_tx);
  let row = History_store.local_row_of_tx_report ~index_pages ?created_at tx_report in
  let db = History_store.db repo in
  Sqlite.transaction db (fun () ->
      let coalesced =
        History_store.coalesce_local_window_txn db ~new_version:row.version ~created_at:row.created_at
      in
      let written = record_tx_report_txn db ~source:History_store.source_local tx_report in
      if written > 0 || coalesced then
        History_store.insert_row_txn ~coalesced db row)

let row_of_sqlite (r : Sqlite.row) : state_row =
  { state_version = Sync_client_op.col_int r 0
  ; state_eid = Sync_client_op.col_int r 1
  ; state_uuid = Sync_client_op.col_text r 2
  ; state_deleted = Sync_client_op.col_int r 3 <> 0
  ; state_page_uuid = Sync_client_op.col_text_opt r 4
  ; state_parent_uuid = Sync_client_op.col_text_opt r 5
  ; state_title = Sync_client_op.col_text_opt r 6
  ; state_order = Sync_client_op.col_text_opt r 7
  ; state_outline_excluded = Sync_client_op.col_int r 8 <> 0
  ; state_payload =
      (match Sync_client_op.col_text_opt r 9 with
       | Some payload -> Encoded_payload payload
       | None -> No_payload)
  }

let wire_int_opt key w =
  match Wire.get key w with
  | Some (Wire.Int n) -> Some n
  | Some (Wire.Int64 n) -> Some (Int64.to_int n)
  | Some (Wire.Float n) -> Some (int_of_float n)
  | _ -> None

let wire_string_opt key w =
  match Wire.get key w with
  | Some (Wire.String value) -> Some value
  | _ -> None

let wire_bool key w =
  match Wire.get key w with
  | Some (Wire.Bool value) -> value
  | Some (Wire.Int n) -> n <> 0
  | Some (Wire.Int64 n) -> n <> 0L
  | Some (Wire.Float n) -> n <> 0.
  | _ -> false

let insert_server_row db w =
  match wire_int_opt "version" w, wire_int_opt "eid" w, wire_string_opt "uuid" w with
  | Some version, Some eid, Some uuid ->
      let row =
        { state_version = version
        ; state_eid = eid
        ; state_uuid = uuid
        ; state_deleted = wire_bool "deleted" w
        ; state_page_uuid = wire_string_opt "page-uuid" w
        ; state_parent_uuid = wire_string_opt "parent-uuid" w
        ; state_title = wire_string_opt "title" w
        ; state_order = wire_string_opt "block-order" w
        ; state_outline_excluded = wire_bool "outline-excluded" w
        ; state_payload =
            (match wire_string_opt "payload" w with
             | Some payload -> Encoded_payload payload
             | None -> No_payload)
        }
      in
      insert_state_row_txn db ~source:History_store.source_server row
  | _ -> invalid_arg "Invalid page history projection row"

let insert_server_rows repo rows =
  let db = History_store.db repo in
  Sqlite.transaction db (fun () ->
      List.iter (insert_server_row db) rows);
  List.length rows

let current_state_rows_uncached (db : db) ~page_eid : state_row list =
  match Ldb.ent_of_id db page_eid with
  | None -> []
  | Some page ->
      let seen = Hashtbl.create 64 in
      Hashtbl.replace seen page.id ();
      let rec walk acc (ent : entity) =
        List.fold_left
          (fun acc (child : entity) ->
            if Hashtbl.mem seen child.id then acc
            else begin
              Hashtbl.replace seen child.id ();
              walk (child :: acc) child
            end)
          acc (Ldb.get_children ent)
      in
      walk [] page
      |> List.filter_map (fun ent ->
             match entity_uuid ent with
             | None -> None
             | Some uuid ->
                 Some
                   { state_version = 0
                   ; state_eid = ent.id
                   ; state_uuid = uuid
                   ; state_deleted = false
                   ; state_page_uuid = ref_uuid ent "block/page"
                   ; state_parent_uuid = ref_uuid ent "block/parent"
                   ; state_title = string_value ent "block/title"
                   ; state_order = string_value ent "block/order"
                   ; state_outline_excluded = outline_excluded_entity ent
                   ; state_payload =
                       (match pulled_payload db ent.id with
                        | Some p -> Decoded_payload p
                        | None -> No_payload)
                   })

type current_rows_cache_entry =
  { current_cache_db : db
  ; current_cache_page_eid : int
  ; current_cache_rows : state_row list
  }

let current_rows_cache : current_rows_cache_entry list ref = ref []
let current_rows_cache_size = 4

let current_state_rows (db : db) ~page_eid : state_row list =
  match
    List.find_opt
      (fun entry ->
        entry.current_cache_db == db && entry.current_cache_page_eid = page_eid)
      !current_rows_cache
  with
  | Some entry -> entry.current_cache_rows
  | None ->
      let rows = current_state_rows_uncached db ~page_eid in
      current_rows_cache :=
        { current_cache_db = db; current_cache_page_eid = page_eid; current_cache_rows = rows }
        :: List.filteri (fun index _ -> index < current_rows_cache_size - 1) !current_rows_cache;
      rows

type candidate_cache_entry =
  { candidate_cache_repo : string
  ; candidate_cache_source : string
  ; candidate_cache_page_uuid : string
  ; candidate_cache_epoch : int
  ; candidate_cache_values : string list
  }

let candidate_cache : candidate_cache_entry list ref = ref []
let candidate_cache_size = 8

let candidate_uuids_uncached repo ~source ~page_uuid current_rows =
  let db = History_store.db repo in
  let seen = Hashtbl.create 64 in
  let add acc uuid =
    if uuid = "" || Hashtbl.mem seen uuid then acc
    else begin
      Hashtbl.replace seen uuid ();
      uuid :: acc
    end
  in
  let acc =
    List.fold_left (fun acc row -> add acc row.state_uuid) [] current_rows
  in
  Sync_client_op.rows db
    ( "with recursive frontier(uuid) as ("
    ^ "select ? "
    ^ "union "
    ^ "select uuid from history_page_entity where source = ? and page_uuid = ? "
    ^ "union "
    ^ "select pc.child_uuid from frontier f "
    ^ "join history_parent_child pc on pc.source = ? and pc.parent_uuid = f.uuid) "
    ^ "select uuid from frontier" )
    [ Sqlite.Text page_uuid
    ; Sqlite.Text source
    ; Sqlite.Text page_uuid
    ; Sqlite.Text source ]
  |> List.fold_left (fun acc r -> add acc (Sync_client_op.col_text r 0)) acc
  |> List.rev

let candidate_uuids repo ~source ~page_uuid ~cache_epoch current_rows =
  match
    List.find_opt
      (fun entry ->
        entry.candidate_cache_repo = repo
        && entry.candidate_cache_source = source
        && entry.candidate_cache_page_uuid = page_uuid
        && entry.candidate_cache_epoch = cache_epoch)
      !candidate_cache
  with
  | Some entry -> entry.candidate_cache_values
  | None ->
      let values = candidate_uuids_uncached repo ~source ~page_uuid current_rows in
      candidate_cache :=
        { candidate_cache_repo = repo
        ; candidate_cache_source = source
        ; candidate_cache_page_uuid = page_uuid
        ; candidate_cache_epoch = cache_epoch
        ; candidate_cache_values = values
        }
        :: List.filteri (fun index _ -> index < candidate_cache_size - 1) !candidate_cache;
      values

let invalidate_caches () =
  current_rows_cache := [];
  candidate_cache := []

let boundary_columns =
  "s.version, s.eid, s.uuid, s.deleted, s.page_uuid, s.parent_uuid, "
  ^ "s.title, s.block_order, s.outline_excluded, s.payload"

let boundary_preview_columns =
  "s.version, s.eid, s.uuid, s.deleted, s.page_uuid, s.parent_uuid, "
  ^ "s.title, s.block_order, s.outline_excluded, null"

(* Returns (as_of_rows, later_only_uuids):
   - as_of_rows: latest row with version <= target for each candidate that has one
   - later_only_uuids: candidates that only have rows with version > target
     (meaning they were created after target and did not exist at target). *)
let boundary_query ~columns repo ~source candidate_uuids ~version : state_row list * (string, unit) Hashtbl.t =
  let later_only = Hashtbl.create 16 in
  if candidate_uuids = [] then [], later_only
  else
    let db = History_store.db repo in
    let json = json_string_array candidate_uuids in
    let as_of =
      Sync_client_op.rows db
        ( "with target(uuid) as (select value from json_each(?)), "
        ^ "latest as ("
        ^ "  select h.uuid, max(h.version) as version "
        ^ "  from target t "
        ^ "  join history_entity_version h on h.source = ? and h.uuid = t.uuid and h.version <= ? "
        ^ "  group by h.uuid"
        ^ ") "
        ^ "select " ^ columns ^ " from latest m "
        ^ "join history_entity_version s on s.source = ? and s.uuid = m.uuid and s.version = m.version" )
        [ Sqlite.Text json
        ; Sqlite.Text source
        ; Sqlite.Integer (Int64.of_int version)
        ; Sqlite.Text source ]
      |> List.map row_of_sqlite
    in
    let has_as_of = Hashtbl.create (List.length as_of) in
    List.iter (fun r -> Hashtbl.replace has_as_of r.state_uuid ()) as_of;
    let remaining = List.filter (fun u -> not (Hashtbl.mem has_as_of u)) candidate_uuids in
    if remaining <> [] then
      Sync_client_op.rows db
        ( "select distinct h.uuid from json_each(?) t "
        ^ "join history_entity_version h on h.source = ? and h.uuid = t.value and h.version > ?" )
        [ Sqlite.Text (json_string_array remaining)
        ; Sqlite.Text source
        ; Sqlite.Integer (Int64.of_int version) ]
      |> List.iter (fun r -> Hashtbl.replace later_only (Sync_client_op.col_text r 0) ());
    as_of, later_only

let resolve_rows as_of_rows later_only current_rows : state_row list =
  let resolved = Hashtbl.create 64 in
  List.iter
    (fun row ->
      Hashtbl.replace resolved row.state_uuid (if row.state_deleted then None else Some row))
    as_of_rows;
  Hashtbl.iter
    (fun uuid () ->
      if not (Hashtbl.mem resolved uuid) then Hashtbl.replace resolved uuid None)
    later_only;
  List.iter
    (fun row ->
      if not (Hashtbl.mem resolved row.state_uuid) then
        Hashtbl.replace resolved row.state_uuid (Some row))
    current_rows;
  Hashtbl.fold
    (fun _ row acc ->
      match row with
      | Some row -> row :: acc
      | None -> acc)
    resolved []

type ref_resolver =
  { resolver_repo : string
  ; resolver_source : string
  ; resolver_version : int
  ; resolver_db : db
  ; resolver_cache : (string, Wire.t option) Hashtbl.t
  }

let make_ref_resolver repo ~source ~version ~db =
  { resolver_repo = repo
  ; resolver_source = source
  ; resolver_version = version
  ; resolver_db = db
  ; resolver_cache = Hashtbl.create 64
  }

let wire_uuid_text = function
  | Wire.Uuid value | Wire.String value when value <> "" -> Some value
  | _ -> None

let wire_ident_text = function
  | Wire.Keyword value | Wire.String value when value <> "" -> Some value
  | _ -> None

let wire_int_value = function
  | Wire.Int value -> Some value
  | Wire.Int64 value -> Some (Int64.to_int value)
  | _ -> None

let collection_items = function
  | Wire.List xs | Wire.Array xs | Wire.Set xs -> xs
  | _ -> []

let live_payload_by_uuid db uuid =
  match entity db (Lookup_ref ("block/uuid", Uuid uuid)) with
  | Some entity -> pulled_payload db entity.id
  | None -> None

let live_payload_by_ident db ident =
  let eid =
    match Seq.uncons (datoms db Avet ~a:"db/ident" ~v:(Keyword ident) ()) with
    | Some ((d : datom), _) -> Some d.e
    | None -> None
  in
  match eid with
  | Some eid -> pulled_payload db eid
  | None -> None

(* Batch-prefetch historical payloads for a set of UUIDs in a single SQL query,
   avoiding N+1 lookups during outline expansion. *)
let prefetch_uuids resolver uuids =
  let missing =
    let seen = Hashtbl.create (List.length uuids) in
    List.filter
      (fun uuid ->
        let key = "uuid:" ^ uuid in
        if uuid = "" || Hashtbl.mem resolver.resolver_cache key || Hashtbl.mem seen uuid then false
        else begin
          Hashtbl.replace seen uuid ();
          true
        end)
      uuids
  in
  if missing <> [] then begin
    let as_of, later_only =
      boundary_query ~columns:boundary_columns resolver.resolver_repo
        ~source:resolver.resolver_source missing ~version:resolver.resolver_version
    in
    let by_uuid = Hashtbl.create (List.length as_of) in
    List.iter (fun r -> Hashtbl.replace by_uuid r.state_uuid r) as_of;
    List.iter
      (fun uuid ->
        let value =
          match Hashtbl.find_opt by_uuid uuid with
          | Some row -> reconstruct_payload row
          | None ->
              if Hashtbl.mem later_only uuid then None
              else live_payload_by_uuid resolver.resolver_db uuid
        in
        Hashtbl.replace resolver.resolver_cache ("uuid:" ^ uuid) value)
      missing
  end

let temporal_payload_by_uuid resolver uuid =
  let key = "uuid:" ^ uuid in
  match Hashtbl.find_opt resolver.resolver_cache key with
  | Some value -> value
  | None ->
      prefetch_uuids resolver [ uuid ];
      Option.value (Hashtbl.find_opt resolver.resolver_cache key) ~default:None

let temporal_payload_by_ident resolver ident =
  let key = "ident:" ^ ident in
  match Hashtbl.find_opt resolver.resolver_cache key with
  | Some value -> value
  | None ->
      let value =
        match live_payload_by_ident resolver.resolver_db ident with
        | Some payload -> (
            match Wire.get "block/uuid" payload with
            | Some uuid_wire -> (
                match wire_uuid_text uuid_wire with
                | Some uuid -> temporal_payload_by_uuid resolver uuid
                | None -> Some payload)
            | None -> Some payload)
        | None -> None
      in
      Hashtbl.replace resolver.resolver_cache key value;
      value

let resolve_ref_payload resolver ref_wire =
  match ref_wire with
  | Wire.Keyword ident -> temporal_payload_by_ident resolver ident
  | Wire.Map _ -> (
      match Option.bind (Wire.get "block/uuid" ref_wire) wire_uuid_text with
      | Some uuid -> temporal_payload_by_uuid resolver uuid
      | None -> (
          match Option.bind (Wire.get "db/ident" ref_wire) wire_ident_text with
          | Some ident -> temporal_payload_by_ident resolver ident
          | None -> (
              match Option.bind (Wire.get "db/id" ref_wire) wire_int_value with
              | Some eid -> pulled_payload resolver.resolver_db eid
              | None -> None)))
  | _ -> None

let summary_copy_fields =
  [ "block/uuid"; "block/name"; "block/journal-day"; "db/ident"
  ; "logseq.property/value"; "logseq.property/icon"
  ; "logseq.property/choice-checkbox-state"; "logseq.property.asset/type"
  ; "logseq.property.asset/width"; "logseq.property.asset/height"
  ; "logseq.property.asset/resize-metadata"; "logseq.property.asset/external-url"
  ; "logseq.property.class/hide-from-node" ]

let upsert_pair key value pairs =
  (Wire.keyword key, value)
  :: List.filter (fun (existing, _) -> existing <> Wire.keyword key) pairs

let tag_idents_of_payload payload =
  match Wire.get "block/tags" payload with
  | None -> []
  | Some tags ->
      List.filter_map
        (fun tag ->
          match tag with
          | Wire.Keyword ident -> Some (Wire.keyword ident)
          | Wire.Map _ -> (
              match Wire.get "db/ident" tag with
              | Some (Wire.Keyword ident) -> Some (Wire.keyword ident)
              | Some (Wire.String ident) -> Some (Wire.keyword ident)
              | _ -> None)
          | _ -> None)
        (collection_items tags)

let summary_of_payload fallback payload =
  match payload with
  | Wire.Map _ -> (
      let copied =
        List.fold_left
          (fun acc key ->
            match Wire.get key payload with
            | Some value -> (Wire.keyword key, value) :: acc
            | None -> acc)
          [] summary_copy_fields
      in
      let copied =
        match Wire.get "db/id" payload, Wire.get "db/id" fallback with
        | Some value, _ -> upsert_pair "db/id" value copied
        | None, Some value -> upsert_pair "db/id" value copied
        | None, None -> copied
      in
      let copied =
        match Wire.get "block/title" payload with
        | Some ((Wire.String _) as title) ->
            upsert_pair "block/raw-title" title (upsert_pair "block/title" title copied)
        | _ -> copied
      in
      match tag_idents_of_payload payload with
      | [] -> Wire.Map copied
      | idents -> Wire.Map (upsert_pair "block/tags" (Wire.Array idents) copied))
  | _ -> fallback

let resolve_ref_summary resolver ref_wire =
  match ref_wire with
  | Wire.Map _ -> (
      match resolve_ref_payload resolver ref_wire with
      | Some payload -> summary_of_payload ref_wire payload
      | None -> ref_wire)
  | Wire.Keyword _ as keyword_ref -> (
      match resolve_ref_payload resolver keyword_ref with
      | Some payload -> summary_of_payload ref_wire payload
      | None -> ref_wire)
  | _ -> ref_wire

let summary_title_and_uuid summary =
  match Wire.get "block/uuid" summary, Wire.get "block/title" summary with
  | Some uuid_wire, Some (Wire.String title) -> (
      match wire_uuid_text uuid_wire with
      | Some uuid -> Some (uuid, title)
      | None -> None)
  | _ -> None

let rewrite_title_id_refs content refs =
  if not (Regexp.test Db_content.id_ref_re content) then content
  else
    let page_refs =
      List.filter (fun summary -> Wire.get "block/name" summary <> None) refs
    in
    let sort_key summary =
      match Wire.get "block/title" summary with
      | Some (Wire.String title) ->
          ((if Regexp.test Db_content.page_ref_without_nested_re title then 1 else 0), title)
      | _ -> (0, "")
    in
    let sorted =
      List.sort
        (fun a b ->
          let n1, t1 = sort_key a and n2, t2 = sort_key b in
          if n1 <> n2 then compare n2 n1 else compare t2 t1)
        page_refs
    in
    List.fold_left
      (fun current summary ->
        match summary_title_and_uuid summary with
        | Some (uuid, title) ->
            Db_content.replace_all ~skip_tagged:true current
              ~pattern:(Db_content.page_ref uuid)
              ~replacement:("[" ^ title ^ "](" ^ Db_content.page_ref uuid ^ ")")
        | None -> current)
      content sorted

let map_wire_collection f = function
  | Wire.List xs -> Wire.List (List.map f xs)
  | Wire.Array xs -> Wire.Array (List.map f xs)
  | Wire.Set xs -> Wire.Set (List.map f xs)
  | value -> value

let ref_ident_text = function
  | Wire.Keyword ident -> Some ident
  | Wire.Map _ as ref_wire -> Option.bind (Wire.get "db/ident" ref_wire) wire_ident_text
  | _ -> None

let property_ref_uuid owner_payload ident =
  match Wire.get temporal_property_refs_key owner_payload with
  | Some refs ->
      collection_items refs
      |> List.find_map
           (fun ref_wire ->
             match Wire.get "db/ident" ref_wire with
             | Some (Wire.Keyword ref_ident) | Some (Wire.String ref_ident)
               when ref_ident = ident ->
                 Option.bind (Wire.get "block/uuid" ref_wire) wire_uuid_text
             | _ -> None)
  | None -> None

let temporal_property_definition_payload resolver owner_payload property_ident =
  match property_ref_uuid owner_payload property_ident with
  | Some uuid -> temporal_payload_by_uuid resolver uuid
  | None -> temporal_payload_by_ident resolver property_ident

let is_node_property_ident resolver owner_payload property_ident =
  match temporal_property_definition_payload resolver owner_payload property_ident with
  | Some payload -> (
      match Wire.get "logseq.property/type" payload with
      | Some (Wire.Keyword "node") | Some (Wire.String "node") -> true
      | _ -> false)
  | None -> false

let property_target_payload resolver ~owner_payload ~property_ident payload =
  match Wire.get "block/title" payload with
  | Some (Wire.String target_uuid) when Ldb.is_uuid_string target_uuid -> (
      match Option.bind (Wire.get "logseq.property/created-from-property" payload) ref_ident_text with
      | Some creator_ident
        when creator_ident = property_ident
             && is_node_property_ident resolver owner_payload property_ident ->
          temporal_payload_by_uuid resolver target_uuid
      | _ -> None)
  | _ -> None

let resolve_property_ref_summary resolver ~owner_payload ~property_ident ref_wire =
  match resolve_ref_payload resolver ref_wire with
  | Some payload ->
      let payload =
        Option.value
          (property_target_payload resolver ~owner_payload ~property_ident payload)
          ~default:payload
      in
      summary_of_payload ref_wire payload
  | None -> ref_wire

let rec expand_temporal_refs resolver wire =
  match wire with
  | Wire.Map pairs ->
      let pairs =
        List.map
          (fun (key, value) ->
            match key, value with
            | Wire.Keyword ("block/tags" | "block/refs"), collection ->
                key, map_wire_collection (resolve_ref_summary resolver) collection
            | Wire.Keyword "logseq.property/created-by-ref", (Wire.Map _ as ref_wire) ->
                key, resolve_ref_summary resolver ref_wire
            | Wire.Keyword property_ident, value when is_temporal_property_key key ->
                key, expand_temporal_property_value resolver ~owner_payload:wire ~property_ident value
            | _ -> key, expand_temporal_refs resolver value)
          pairs
      in
      let refs =
        match List.assoc_opt (Wire.keyword "block/refs") pairs with
        | Some refs -> collection_items refs
        | None -> []
      in
      Wire.Map
        (List.map
           (fun (key, value) ->
             match key, value with
             | Wire.Keyword "block/title", Wire.String title when refs <> [] ->
                 key, Wire.String (rewrite_title_id_refs title refs)
             | _ -> key, value)
           pairs)
  | Wire.List xs -> Wire.List (List.map (expand_temporal_refs resolver) xs)
  | Wire.Array xs -> Wire.Array (List.map (expand_temporal_refs resolver) xs)
  | Wire.Set xs -> Wire.Set (List.map (expand_temporal_refs resolver) xs)
  | _ -> wire

and expand_temporal_property_value resolver ~owner_payload ~property_ident value =
  match value with
  | Wire.Map _ when Wire.get "db/id" value <> None ->
      resolve_property_ref_summary resolver ~owner_payload ~property_ident value
  | Wire.List xs -> Wire.List (List.map (expand_temporal_property_value resolver ~owner_payload ~property_ident) xs)
  | Wire.Array xs -> Wire.Array (List.map (expand_temporal_property_value resolver ~owner_payload ~property_ident) xs)
  | Wire.Set xs -> Wire.Set (List.map (expand_temporal_property_value resolver ~owner_payload ~property_ident) xs)
  | _ -> expand_temporal_refs resolver value

let wire_string key payload =
  match Wire.get key payload with
  | Some (Wire.String value) -> Some value
  | _ -> None

let wire_keyword_text value =
  match value with
  | Wire.Keyword value | Wire.String value -> Some value
  | Wire.Map _ -> (
      match Wire.get "db/ident" value with
      | Some (Wire.Keyword value) | Some (Wire.String value) -> Some value
      | _ -> None)
  | _ -> None

let wire_truth key payload = Wire.get key payload = Some (Wire.Bool true)

let temporal_display_property_keys =
  [ "db/id"; "db/ident"; "block/title"; "block/uuid"; "block/name"
  ; "block/order"; "block/tags"; "db/cardinality"; "logseq.property/type"
  ; "logseq.property/classes"; "logseq.property/icon"; "logseq.property/public?"
  ; "logseq.property/built-in?"; "logseq.property/hide?"
  ; "logseq.property/hide-empty-value"; "logseq.property/ui-position"
  ; "logseq.property/view-context"; "logseq.property/scalar-default-value"
  ; "logseq.property/default-value"; "logseq.property/description" ]

let select_wire_keys keys payload =
  match payload with
  | Wire.Map entries ->
      Wire.Map
        (List.filter
           (fun (key, _) ->
             match key with
             | Wire.Keyword name | Wire.String name -> List.mem name keys
             | _ -> false)
           entries)
  | _ -> payload

let temporal_property_map resolver ?property_payload owner_payload ident =
  let payload =
    match property_payload with
    | Some payload -> Some payload
    | None -> temporal_property_definition_payload resolver owner_payload ident
  in
  match payload with
  | Some payload ->
      Some (select_wire_keys temporal_display_property_keys (expand_temporal_refs resolver payload))
  | None -> None

let temporal_property_row resolver ?property_payload owner_payload ident value =
  match temporal_property_map resolver ?property_payload owner_payload ident with
  | Some property ->
      Some
        (Wire.Map
           [ Wire.keyword "property-id", Wire.keyword ident
           ; Wire.keyword "property", property
           ; Wire.keyword "value", value ])
  | None -> None

let ref_payloads resolver payload key =
  match Wire.get key payload with
  | Some value ->
      collection_items value
      |> List.filter_map (fun ref_wire -> resolve_ref_payload resolver ref_wire)
  | None -> []

let temporal_class_property_idents resolver payload =
  let payload_identity class_payload =
    match Wire.get "block/uuid" class_payload, Wire.get "db/ident" class_payload with
    | Some uuid, _ -> Transit_codec.to_string uuid
    | _, Some ident -> Transit_codec.to_string ident
    | _ -> Transit_codec.to_string class_payload
  in
  let ordered_payload_key class_payload =
    ( wire_string "block/order" class_payload
    , Option.value (Option.bind (Wire.get "block/uuid" class_payload) wire_uuid_text) ~default:"" )
  in
  let compare_ordered_payloads a b =
    let a_order, a_uuid = ordered_payload_key a in
    let b_order, b_uuid = ordered_payload_key b in
    match a_order, b_order with
    | None, None -> compare a_uuid b_uuid
    | None, Some _ -> 1
    | Some _, None -> -1
    | Some x, Some y -> (
        match compare x y with
        | 0 -> compare a_uuid b_uuid
        | result -> result)
  in
  let direct_extends class_payload =
    ref_payloads resolver class_payload "logseq.property.class/extends"
  in
  let class_extends class_payload =
    let ever_seen = Hashtbl.create 8 in
    let rec loop frontier result =
      match frontier with
      | [] -> result
      | _ ->
          let frontier =
            List.filter
              (fun class_payload ->
                let identity = payload_identity class_payload in
                if Hashtbl.mem ever_seen identity then false
                else begin
                  Hashtbl.replace ever_seen identity ();
                  true
                end)
              frontier
          in
          if frontier = [] then result
          else
            let next = List.concat_map direct_extends frontier in
            loop next (result @ frontier)
    in
    let result = loop (direct_extends class_payload) [] in
    let seen = Hashtbl.create 8 in
    List.rev
      (List.filter
         (fun class_payload ->
           let identity = payload_identity class_payload in
           if Hashtbl.mem seen identity then false
           else begin
             Hashtbl.replace seen identity ();
             true
           end)
         result)
  in
  let direct_classes =
    (match Wire.get "block/tags" payload with
     | Some tags ->
         collection_items tags
         |> List.filter_map (fun tag_ref -> resolve_ref_payload resolver tag_ref)
     | None -> [])
    |> List.stable_sort
         (fun a b ->
           compare
             (Option.value (wire_string "block/name" a) ~default:"")
             (Option.value (wire_string "block/name" b) ~default:""))
  in
  let parents =
    let seen = Hashtbl.create 8 in
    direct_classes
    |> List.concat_map class_extends
    |> List.filter
         (fun class_payload ->
           let identity = payload_identity class_payload in
           if Hashtbl.mem seen identity then false
           else begin
             Hashtbl.replace seen identity ();
             true
           end)
  in
  let result = Hashtbl.create 8 in
  let ordered = ref [] in
  let add ident property_payload =
    if ident <> "" && not (Hashtbl.mem result ident) then begin
      Hashtbl.replace result ident ();
      ordered := (ident, property_payload) :: !ordered
    end
  in
  List.iter
    (fun class_payload ->
      ref_payloads resolver class_payload "logseq.property.class/properties"
      |> List.stable_sort compare_ordered_payloads
      |> List.iter
           (fun property_payload ->
             match Wire.get "db/ident" property_payload with
             | Some (Wire.Keyword ident) | Some (Wire.String ident) -> add ident property_payload
             | _ -> ()))
    (direct_classes @ parents);
  List.rev !ordered

let property_position property =
  let explicit =
    match Option.bind (Wire.get "logseq.property/ui-position" property) wire_keyword_text with
    | Some position
      when List.mem position [ "properties"; "block-left"; "block-right"; "block-below" ] ->
        Some position
    | _ -> None
  in
  match explicit with
  | Some position -> position
  | None ->
      let property_type =
        Option.value
          (Option.bind (Wire.get "logseq.property/type" property) wire_keyword_text)
          ~default:"default"
      in
      let many =
        Option.bind (Wire.get "db/cardinality" property) wire_keyword_text
        = Some "db.cardinality/many"
      in
      let ident =
        Option.value
          (Option.bind (Wire.get "db/ident" property) wire_keyword_text)
          ~default:""
      in
      let schema_related =
        ident = "block/tags"
        || (match String.index_opt ident '/' with
            | Some index -> String.sub ident 0 index = "logseq.property.class"
            | None -> false)
      in
      if
        property_type <> "url" && property_type <> "asset"
        && ((property_type = "node" && many) || property_type <> "default")
        && not schema_related
      then "block-below"
      else "properties"

let temporal_property_fields resolver payload =
  let own_pairs =
    match payload with
    | Wire.Map entries ->
        List.filter_map
          (fun (key, value) ->
            match key with
            | Wire.Keyword ident
              when ident <> "block/tags" && Plain_value.db_property_pred ident ->
                Some (ident, value)
            | _ -> None)
          entries
    | _ -> []
  in
  let own_idents = List.map fst own_pairs in
  let pairs =
    List.map (fun (ident, value) -> ident, value, None) own_pairs
    @ List.filter_map
        (fun (ident, property_payload) ->
          if List.mem ident own_idents then None else Some (ident, Wire.Nil, Some property_payload))
        (temporal_class_property_idents resolver payload)
  in
  let rows =
    List.filter_map
      (fun (ident, value, property_payload) ->
        temporal_property_row resolver ?property_payload payload ident value)
      pairs
  in
  let rows =
    let sort_key row =
      let property = Option.value (Wire.get "property" row) ~default:Wire.Nil in
      ( wire_string "block/order" property
      , Option.value (Option.bind (Wire.get "block/uuid" property) wire_uuid_text) ~default:"" )
    in
    List.stable_sort
      (fun a b ->
        let a_order, a_uuid = sort_key a in
        let b_order, b_uuid = sort_key b in
        match a_order, b_order with
        | None, None -> compare a_uuid b_uuid
        | None, Some _ -> 1
        | Some _, None -> -1
        | Some x, Some y -> (
            match compare x y with
            | 0 -> compare a_uuid b_uuid
            | result -> result))
      rows
  in
  let row_value row = Option.value (Wire.get "value" row) ~default:Wire.Nil in
  let row_property row = Option.value (Wire.get "property" row) ~default:Wire.Nil in
  let hidden row =
    let property = row_property row in
    wire_truth "logseq.property/hide?" property
    || (wire_truth "logseq.property/hide-empty-value" property && row_value row = Wire.Nil)
  in
  let private_builtin row =
    let property = row_property row in
    wire_truth "logseq.property/built-in?" property
    && not (wire_truth "logseq.property/public?" property)
  in
  let positioned row =
    let position = property_position (row_property row) in
    if List.mem position [ "block-left"; "block-right"; "block-below" ] && not (hidden row)
    then Some position
    else None
  in
  let visible_rows, hidden_rows =
    rows
    |> List.filter (fun row -> not (private_builtin row) && positioned row = None)
    |> List.partition (fun row -> not (hidden row))
  in
  let positioned_rows position =
    rows
    |> List.filter_map (fun row ->
           match positioned row with
           | Some row_position when row_position = position -> Some (row_property row)
           | _ -> None)
  in
  let positioned_group position =
    Wire.keyword position, Wire.Array (positioned_rows position)
  in
  [ "block.temp/display-properties"
  , Wire.Map
      [ Wire.keyword "full-properties", Wire.Array visible_rows
      ; Wire.keyword "hidden-properties", Wire.Array hidden_rows
      ; Wire.keyword "description-property", Wire.Nil
      ; Wire.keyword "class-properties-property", Wire.Nil ]
  ; "block.temp/positioned-properties"
  , Wire.Map
      [ positioned_group "block-left"
      ; positioned_group "block-right"
      ; positioned_group "block-below" ] ]

let row_order (row : state_row) = row.state_order
let row_uuid (row : state_row) = row.state_uuid

let compare_rows =
  Ldb.compare_block_order ~order_of:row_order ~uuid_of:row_uuid

type outline_node =
  { outline_row : state_row
  ; outline_level : int
  ; outline_children : outline_node list
  }

let outline_tree_of_rows ~page_uuid rows : outline_node list =
  let nodes =
    List.filter
      (fun row ->
        (not row.state_deleted)
        && row.state_uuid <> page_uuid
        && not row.state_outline_excluded)
      rows
  in
  let by_uuid = Hashtbl.create 64 in
  List.iter (fun row -> Hashtbl.replace by_uuid row.state_uuid row) nodes;
  let reachability = Hashtbl.create 64 in
  let rec reaches_page visiting row =
    match Hashtbl.find_opt reachability row.state_uuid with
    | Some value -> value
    | None ->
        if List.mem row.state_uuid visiting then false
        else
          let value =
            match row.state_parent_uuid with
            | Some parent when parent = page_uuid -> true
            | Some parent -> (
                match Hashtbl.find_opt by_uuid parent with
                | Some parent_row -> reaches_page (row.state_uuid :: visiting) parent_row
                | None -> false)
            | None -> false
          in
          Hashtbl.replace reachability row.state_uuid value;
          value
  in
  let nodes = List.filter (fun row -> reaches_page [] row) nodes in
  let children = Hashtbl.create 64 in
  List.iter
    (fun row ->
      match row.state_parent_uuid with
      | Some parent ->
          Hashtbl.replace children parent
            (row :: Option.value (Hashtbl.find_opt children parent) ~default:[])
      | None -> ())
    nodes;
  let sorted_children row =
    match Hashtbl.find_opt children row.state_uuid with
    | Some rows -> List.stable_sort compare_rows rows
    | None -> []
  in
  let rec outline_of row level =
    { outline_row = row
    ; outline_level = level
    ; outline_children =
        (if level > 1000 then []
         else List.map (fun child -> outline_of child (level + 1)) (sorted_children row))
    }
  in
  nodes
  |> List.filter (fun row -> row.state_parent_uuid = Some page_uuid)
  |> List.stable_sort compare_rows
  |> List.map (fun row -> outline_of row 1)

let rec collect_ref_uuids_from_wire acc wire =
  match wire with
  | Wire.Map entries ->
      let acc =
        match Wire.get "block/uuid" wire with
        | Some (Wire.Uuid u) | Some (Wire.String u) when u <> "" -> u :: acc
        | _ -> acc
      in
      List.fold_left
        (fun acc (key, value) ->
          match key with
          | Wire.Keyword ("block/page" | "block/parent" | "block/uuid") -> acc
          | _ -> collect_ref_uuids_from_wire acc value)
        acc entries
  | Wire.List xs | Wire.Array xs | Wire.Set xs ->
      List.fold_left collect_ref_uuids_from_wire acc xs
  | _ -> acc

let prefetch_outline_refs resolver ~page_uuid outline =
  let acc = ref [ page_uuid ] in
  let rec walk node =
    (match payload_wire node.outline_row.state_payload with
     | Some wire -> acc := collect_ref_uuids_from_wire !acc wire
     | None -> ());
    List.iter walk node.outline_children
  in
  List.iter walk outline;
  prefetch_uuids resolver !acc

let page_tree_wire_of_outline ~resolver ~page_uuid outline : Wire.t =
  prefetch_outline_refs resolver ~page_uuid outline;
  let rec wire_of node =
    let row = node.outline_row in
    let child_wires = List.map wire_of node.outline_children in
    match reconstruct_payload row with
    | Some payload ->
        payload
        |> expand_temporal_refs resolver
        |> fun payload ->
        with_wire_fields payload
          (temporal_property_fields resolver payload
          @ [ "block/level", Wire.Int node.outline_level
            ; "block/children", Wire.List child_wires
            ; "block/page", uuid_ref_wire page_uuid
            ; "block/parent", uuid_ref_wire (Option.value row.state_parent_uuid ~default:page_uuid) ])
    | None -> Wire.Nil
  in
  Wire.Array (List.map wire_of outline)

let rows_for_version ?(slim = false) repo ~(db : db) ~source ~page_eid ~page_uuid ~cache_epoch ~version =
  let current_rows = current_state_rows db ~page_eid in
  let candidates = candidate_uuids repo ~source ~page_uuid ~cache_epoch current_rows in
  let columns = if slim then boundary_preview_columns else boundary_columns in
  let as_of, later_only = boundary_query ~columns repo ~source candidates ~version in
  resolve_rows as_of later_only current_rows

let temporal_page_wire resolver page_uuid =
  match temporal_payload_by_uuid resolver page_uuid with
  | Some payload ->
      payload
      |> expand_temporal_refs resolver
      |> fun payload -> with_wire_fields payload (temporal_property_fields resolver payload)
  | None -> Wire.Nil

let live_title_by_uuid db uuid =
  match entity db (Lookup_ref ("block/uuid", Uuid uuid)) with
  | Some entity -> string_value entity "block/title"
  | None -> None

let temporal_page_title repo ~source ~version ~db page_uuid =
  let as_of, later_only =
    boundary_query ~columns:boundary_preview_columns repo ~source [ page_uuid ] ~version
  in
  match as_of with
  | row :: _ -> if row.state_deleted then None else row.state_title
  | [] ->
      if Hashtbl.mem later_only page_uuid then None
      else live_title_by_uuid db page_uuid

let page_tree_wire repo ~(db : db) ~source ~page_eid ~page_uuid ~cache_epoch ~version : Wire.t * Wire.t =
  let resolver = make_ref_resolver repo ~source ~version ~db in
  let tree =
    rows_for_version repo ~db ~source ~page_eid ~page_uuid ~cache_epoch ~version
    |> outline_tree_of_rows ~page_uuid
    |> page_tree_wire_of_outline ~resolver ~page_uuid
  in
  tree, temporal_page_wire resolver page_uuid

let preview_row_wire node =
  let row = node.outline_row in
  Wire.Map
    [ Wire.keyword "uuid", Wire.String row.state_uuid
    ; Wire.keyword "title", Wire.String (Option.value row.state_title ~default:"")
    ; Wire.keyword "level", Wire.Int node.outline_level
    ; Wire.keyword "db/id", Wire.Int row.state_eid
    ]

let page_preview_wire repo ~(db : db) ~source ~page_eid ~page_uuid ~cache_epoch ~version : Wire.t * string option =
  let outline =
    rows_for_version ~slim:true repo ~db ~source ~page_eid ~page_uuid ~cache_epoch ~version
    |> outline_tree_of_rows ~page_uuid
  in
  let rec add_flat node acc =
    let acc = preview_row_wire node :: acc in
    List.fold_left (fun acc child -> add_flat child acc) acc node.outline_children
  in
  ( Wire.Array (List.rev (List.fold_left (fun acc node -> add_flat node acc) [] outline))
  , temporal_page_title repo ~source ~version ~db page_uuid )

let clear repo =
  let db = History_store.db repo in
  Sqlite.transaction db (fun () ->
      Sync_client_op.run db "delete from history_entity_version" [];
      Sync_client_op.run db "delete from history_page_entity" [];
      Sync_client_op.run db "delete from history_parent_child" []);
  invalidate_caches ()
