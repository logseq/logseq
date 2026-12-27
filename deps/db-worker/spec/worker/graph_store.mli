(* Local graph rows accept master Transit text and Zstd blobs. *)
val kvs_table_sql : string
val create_kvs_table : Sqlite.db -> unit
val migrate : Sqlite.db -> unit
val storage : ?compressed:bool -> Sqlite.db -> Datascript.storage
val restore : Sqlite.db -> string -> Datascript.storage_payload option
val delete : Sqlite.db -> string list -> unit
