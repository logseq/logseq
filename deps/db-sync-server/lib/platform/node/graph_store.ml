module Sqlite = Node_sqlite

type t =
  { db : Sqlite.database
  ; mutable conn : Datascript.conn option
  }

let string_contains value needle =
  let value_length = String.length value in
  let needle_length = String.length needle in
  let rec loop index =
    if index + needle_length > value_length then false
    else if String.sub value index needle_length = needle then true
    else loop (index + 1)
  in
  needle_length = 0 || loop 0

let schema_ready_sql =
  [ "create table if not exists kvs (addr INTEGER primary key, content TEXT, addresses JSON)"
  ; "create table if not exists tx_log (t INTEGER primary key, tx TEXT not null, created_at INTEGER)"
  ; "create table if not exists sync_meta (key TEXT primary key, value TEXT)"
  ]

let ensure_column db name =
  try Sqlite.exec db ("alter table tx_log add column " ^ name ^ " TEXT") with
  | error ->
    let message = Printexc.to_string error in
    let lowercase = String.lowercase_ascii message in
    if not (string_contains lowercase "duplicate column" && string_contains lowercase name) then raise error

let init_schema db =
  List.iter (Sqlite.exec db) schema_ready_sql;
  ensure_column db "outliner_op";
  ensure_column db "tx_id"

let open_database path =
  let db = Sqlite.new_database path in
  init_schema db;
  { db; conn = None }

let close store = Sqlite.close store.db

let get_meta store key =
  let statement = Sqlite.prepare store.db "select value from sync_meta where key = ?" in
  match Js.undefinedToOption (Sqlite.get1 statement key) with
  | None -> None
  | Some row -> Some (Sqlite.row_string row "value")

let set_meta store key value =
  let statement =
    Sqlite.prepare store.db
      "insert into sync_meta (key, value) values (?, ?) on conflict(key) do update set value = excluded.value"
  in
  ignore (Sqlite.run2 statement key value)

let get_t store =
  match get_meta store "t" with
  | None -> 0
  | Some value -> (try int_of_string value with _ -> 0)

let set_t store value = set_meta store "t" (string_of_int value)
let get_checksum store = get_meta store "checksum"
let set_checksum store value = set_meta store "checksum" value

let snapshot_uploading store = get_meta store "snapshot-uploading?" = Some "true"
let set_snapshot_uploading store value = set_meta store "snapshot-uploading?" (if value then "true" else "false")

type tx_log_entry =
  { t : int
  ; tx : string
  ; outliner_op : string option
  ; tx_id : string option
  }

let append_tx store ~t ~tx ~created_at ~outliner_op ~tx_id =
  let statement =
    Sqlite.prepare store.db
      "insert into tx_log (t, tx, created_at, outliner_op, tx_id) values (?, ?, ?, ?, ?) on conflict(t) do update set tx = excluded.tx, created_at = excluded.created_at, outliner_op = excluded.outliner_op, tx_id = excluded.tx_id"
  in
  ignore
    (Sqlite.run5 statement t tx created_at
       (match outliner_op with Some value -> Js.Nullable.return value | None -> Js.Nullable.null)
       (match tx_id with Some value -> Js.Nullable.return value | None -> Js.Nullable.null))

let fetch_tx_since store since =
  let statement = Sqlite.prepare store.db "select t, tx, outliner_op, tx_id from tx_log where t > ? order by t asc" in
  Sqlite.all1 statement since
  |> Array.to_list
  |> List.map (fun row ->
       { t = Sqlite.row_int row "t"
       ; tx = Sqlite.row_string row "tx"
       ; outliner_op = Sqlite.string_option row "outliner_op"
       ; tx_id = Sqlite.string_option row "tx_id"
       })

let reset store =
  Sqlite.exec store.db "delete from kvs";
  Sqlite.exec store.db "delete from tx_log";
  Sqlite.exec store.db "delete from sync_meta";
  set_t store 0;
  store.conn <- None

let insert_kvs store addr content addresses =
  let statement =
    Sqlite.prepare store.db
      "insert into kvs (addr, content, addresses) values (?, ?, ?) on conflict(addr) do update set content = excluded.content, addresses = excluded.addresses"
  in
  ignore
    (Sqlite.run3 statement addr content
       (match addresses with
        | Some values -> Js.Nullable.return values
        | None -> Js.Nullable.null))

type kvs_row = int * string * string option

let import_rows store rows =
  List.iter (fun (addr, content, addresses) -> insert_kvs store addr content addresses) rows

let all_rows store =
  let statement = Sqlite.prepare store.db "select addr, content, addresses from kvs order by addr" in
  Sqlite.all0 statement
  |> Array.to_list
  |> List.map (fun row ->
       ( Sqlite.row_int row "addr"
       , Sqlite.row_string row "content"
       , Sqlite.string_option row "addresses" ))

let storage_node_addresses payload =
  match payload with
  | Datascript.Storage_node (Persistent_sorted_set.Branch (_, children)) ->
    Some ("[" ^ String.concat "," (Array.to_list children) ^ "]")
  | _ -> None

let datascript_storage store : Datascript.storage =
  { storage_store =
      (fun entries ->
        List.iter
          (fun (address, payload) ->
            insert_kvs store (int_of_string address) (Datascript_melange_storage.encode payload) (storage_node_addresses payload))
          entries)
  ; storage_restore =
      (fun address ->
        let statement = Sqlite.prepare store.db "select content from kvs where addr = ?" in
        match Js.undefinedToOption (Sqlite.get1 statement (int_of_string address)) with
        | None -> None
        | Some row -> Some (Datascript_melange_storage.decode (Sqlite.row_string row "content")))
  ; storage_list_addresses =
      (fun () ->
        let statement = Sqlite.prepare store.db "select addr from kvs order by addr" in
        Sqlite.all0 statement
        |> Array.to_list
        |> List.map (fun row -> string_of_int (Sqlite.row_int row "addr")))
  ; storage_delete =
      (fun addresses ->
        let statement = Sqlite.prepare store.db "delete from kvs where addr = ?" in
        List.iter (fun address -> ignore (Sqlite.run1 statement (int_of_string address))) addresses)
  }

let conn store =
  match store.conn with
  | Some conn -> conn
  | None ->
    let storage = datascript_storage store in
    let conn =
      match Datascript.restore_conn storage with
      | Some conn -> conn
      | None -> Datascript.create_conn ~schema:Logseq_schema.schema ~storage ()
    in
    store.conn <- Some conn;
    conn
