external register_sqlite_vec_extension : unit -> unit = "logseq_sqlite_vec_register"

type doc =
  { id : string
  ; page : string
  ; embedding : float array
  ; vector_title : string option
  }

type query_result =
  { id : string
  ; page : string option
  ; vector_score : float
  ; vector_title : string option
  }

type index =
  { db : Sqlite.db
  ; path : string
  ; dimension : int
  ; mu : Mutex.t
  ; mutable closed : bool
  }

(* sqlite transactions span multiple statements, while the connection mutex in
   Sqlite serializes only individual statements. Vector embedding work can
   finish on different HTTP threads, so every public operation on this small
   sidecar connection is serialized here for the whole transaction/query. *)
let with_lock index f =
  Mutex.lock index.mu;
  Fun.protect ~finally:(fun () -> Mutex.unlock index.mu) (fun () ->
      if index.closed then invalid_arg "vector index is closed";
      f ())


let exec db sql bind = Sqlite.exec db ~sql ~bind
let query_rows db sql bind = Sqlite.query db ~sql ~bind

let pack_float32_le values =
  let payload = Bytes.create (Array.length values * 4) in
  Array.iteri
    (fun i value -> Bytes.set_int32_le payload (i * 4) (Int32.bits_of_float value))
    values;
  Bytes.unsafe_to_string payload

let validate_embedding index embedding =
  if Array.length embedding <> index.dimension then
    invalid_arg
      (Printf.sprintf "vector embedding dimension mismatch: expected %d, got %d"
         index.dimension (Array.length embedding))

let schema_dimension_key = "schema.dimension"

let metadata_path path = Filename.concat path "metadata.json"

let remove_metadata path =
  try Sys.remove (metadata_path path) with Sys_error _ -> ()

let state_value db key =
  match query_rows db "SELECT value FROM vector_index_state WHERE key = ?1" [| Sqlite.Text key |] with
  | [| Sqlite.Text value |] :: _ -> Some value
  | _ -> None

let set_state db key value =
  exec db
    "INSERT OR REPLACE INTO vector_index_state (key, value) VALUES (?1, ?2)"
    [| Sqlite.Text key; Sqlite.Text value |]

let create_vector_tables db dimension =
  exec db
    "CREATE TABLE IF NOT EXISTS vector_docs (id TEXT PRIMARY KEY, vec_rowid INTEGER NOT NULL UNIQUE)"
    [||];
  exec db
    (Printf.sprintf
       "CREATE VIRTUAL TABLE IF NOT EXISTS vec_items USING vec0(embedding float[%d] distance_metric=cosine, page text, +vector_title text)"
       dimension)
    [||]

let reset_vector_tables db dimension =
  exec db "DROP TABLE IF EXISTS vector_docs" [||];
  exec db "DROP TABLE IF EXISTS vec_items" [||];
  create_vector_tables db dimension;
  set_state db schema_dimension_key (string_of_int dimension)

let open_db ~path ~metadata_dir ~dimension =
  register_sqlite_vec_extension ();
  let db = Sqlite.open_db ~path in
  try
    exec db "PRAGMA journal_mode=WAL" [||];
    exec db "PRAGMA synchronous=NORMAL" [||];
    exec db "CREATE TABLE IF NOT EXISTS vector_index_state (key TEXT PRIMARY KEY, value TEXT NOT NULL)" [||];
    (match state_value db schema_dimension_key with
     | None ->
         remove_metadata metadata_dir;
         create_vector_tables db dimension;
         set_state db schema_dimension_key (string_of_int dimension)
     | Some existing when existing <> string_of_int dimension ->
         (* The vector database is derived data. A model-dimension change makes
            every stored vector invalid, so recreate the index tables instead of
            opening a vec0 schema whose embedding width no longer matches. *)
         remove_metadata metadata_dir;
         reset_vector_tables db dimension
     | Some _ -> create_vector_tables db dimension);
    db
  with exn ->
    (try Sqlite.close db with _ -> ());
    raise exn

let open_index ~path ~dimension =
  if dimension <= 0 then invalid_arg "vector index dimension must be positive";
  if not (Embedding.enabled ()) then Db_worker_effect.pure None
  else
    Db_worker_effect.map
      (fun () ->
        let db =
          open_db ~path:(Filename.concat path "index.sqlite") ~metadata_dir:path
            ~dimension
        in
        Some { db; path; dimension; mu = Mutex.create (); closed = false })
      (File_sys.mkdir_p path)

let close index =
  Mutex.lock index.mu;
  Fun.protect ~finally:(fun () -> Mutex.unlock index.mu) (fun () ->
      if not index.closed then begin
        index.closed <- true;
        Sqlite.close index.db
      end)

let json_quote s = Yojson.Safe.to_string (`String s)

(* clj->js + JSON.stringify shape used by the previous vector-index metadata
   file: strings/keywords are JSON strings, numbers and booleans stay JSON
   scalars, and nil is null. *)
let rec wire_json_str = function
  | Wire.String s -> json_quote s
  | Wire.Int n -> string_of_int n
  | Wire.Int64 n -> Int64.to_string n
  | Wire.Float f -> Printf.sprintf "%g" f
  | Wire.Bool b -> string_of_bool b
  | Wire.Nil -> "null"
  | Wire.Keyword s | Wire.Symbol s -> json_quote s
  | Wire.Uuid s | Wire.Uri s | Wire.Big_decimal s | Wire.Big_int s -> json_quote s
  | Wire.Array xs | Wire.List xs | Wire.Set xs ->
      "[" ^ String.concat "," (List.map wire_json_str xs) ^ "]"
  | Wire.Map kvs ->
      "{"
      ^ String.concat ","
          (List.map
             (fun (k, v) -> Printf.sprintf "%s:%s" (wire_key_json k) (wire_json_str v))
             kvs)
      ^ "}"
  | Wire.Tagged (_, v) -> wire_json_str v
  | Wire.Binary _ | Wire.Date_ms _ ->
      failwith "vector_index metadata: unsupported wire value"

and wire_key_json = function
  | Wire.Keyword s | Wire.String s -> json_quote s
  | _ -> failwith "vector_index metadata: unsupported map key"

let set_metadata index entries =
  with_lock index (fun () ->
  File_sys.write_text
    (metadata_path index.path)
    ("{"
     ^ String.concat ","
         (List.map
            (fun (key, value) ->
               Printf.sprintf "%s:%s" (json_quote key) (wire_json_str value))
            entries)
     ^ "}"))

let find_vec_rowid db id =
  match query_rows db "SELECT vec_rowid FROM vector_docs WHERE id = ?1" [| Sqlite.Text id |] with
  | [| Sqlite.Integer rowid |] :: _ -> Some rowid
  | _ -> None

let last_insert_rowid db =
  match query_rows db "SELECT last_insert_rowid()" [||] with
  | [| Sqlite.Integer rowid |] :: _ -> rowid
  | _ -> invalid_arg "sqlite last_insert_rowid returned no integer"

let insert_new_document db (doc : doc) payload =
  exec db
    "INSERT INTO vec_items (embedding, page, vector_title) VALUES (?1, ?2, ?3)"
    [| Sqlite.Blob payload
     ; Sqlite.Text doc.page
     ; (match doc.vector_title with Some title -> Sqlite.Text title | None -> Sqlite.Null) |];
  let rowid = last_insert_rowid db in
  exec db "INSERT INTO vector_docs (id, vec_rowid) VALUES (?1, ?2)"
    [| Sqlite.Text doc.id; Sqlite.Integer rowid |]

let update_existing_document db rowid (doc : doc) payload =
  exec db
    "UPDATE vec_items SET embedding = ?1, page = ?2, vector_title = ?3 WHERE rowid = ?4"
    [| Sqlite.Blob payload
     ; Sqlite.Text doc.page
     ; (match doc.vector_title with Some title -> Sqlite.Text title | None -> Sqlite.Null)
     ; Sqlite.Integer rowid |]

let upsert index docs =
  with_lock index (fun () ->
  List.iter (fun (doc : doc) -> validate_embedding index doc.embedding) docs;
  Sqlite.transaction index.db (fun () ->
      List.iter
        (fun (doc : doc) ->
           let payload = pack_float32_le doc.embedding in
           match find_vec_rowid index.db doc.id with
           | Some rowid -> update_existing_document index.db rowid doc payload
           | None -> insert_new_document index.db doc payload)
        docs))

let delete index ids =
  with_lock index (fun () ->
  Sqlite.transaction index.db (fun () ->
      List.iter
        (fun id ->
           match find_vec_rowid index.db id with
           | None -> ()
           | Some rowid ->
               exec index.db "DELETE FROM vec_items WHERE rowid = ?1" [| Sqlite.Integer rowid |];
               exec index.db "DELETE FROM vector_docs WHERE id = ?1" [| Sqlite.Text id |])
        ids))

let truncate index =
  with_lock index (fun () ->
  remove_metadata index.path;
  Sqlite.transaction index.db (fun () ->
      exec index.db "DROP TABLE IF EXISTS vector_docs" [||];
      exec index.db "DROP TABLE IF EXISTS vec_items" [||];
      create_vector_tables index.db index.dimension))

let bind_float = function
  | Sqlite.Float value -> value
  | Sqlite.Integer value -> Int64.to_float value
  | _ -> invalid_arg "sqlite-vec distance is not numeric"

let bind_text_at row pos context =
  match row.(pos) with
  | Sqlite.Text value -> value
  | _ -> invalid_arg (context ^ " is not text")

let bind_opt_text = function
  | Sqlite.Text value -> Some value
  | Sqlite.Null -> None
  | _ -> None

let vector_query_topks limit page =
  match page with
  | Some _ -> List.map (fun multiplier -> limit * multiplier) [ 4; 16; 64 ]
  | None -> [ limit ]

let rec take count xs =
  match count, xs with
  | 0, _ | _, [] -> []
  | n, x :: rest -> x :: take (n - 1) rest

let query index ~embedding ~limit ~page =
  with_lock index (fun () ->
  validate_embedding index embedding;
  if limit < 1 then []
  else begin
    let payload = pack_float32_le embedding in
    let rows_for_topk topk =
      let sql =
        Printf.sprintf
          "SELECT docs.id, vec.page, vec.distance, vec.vector_title \
           FROM vec_items AS vec \
           JOIN vector_docs AS docs ON docs.vec_rowid = vec.rowid \
           WHERE vec.embedding MATCH ?1 AND k = %d \
           ORDER BY vec.distance"
          topk
      in
      List.map
        (fun row ->
           { id = bind_text_at row 0 "vector id"
           ; page = bind_opt_text row.(1)
           ; vector_score = 1.0 /. (1.0 +. bind_float row.(2))
           ; vector_title = bind_opt_text row.(3)
           })
        (query_rows index.db sql [| Sqlite.Blob payload |])
    in
    match page with
    | None -> take limit (rows_for_topk limit)
    | Some wanted ->
        let rec widen = function
          | [] -> []
          | topk :: rest ->
              let rows =
                rows_for_topk topk
                |> List.filter (fun row -> row.page = Some wanted)
                |> take limit
              in
              if List.length rows >= limit || rest = [] then rows else widen rest
        in
        widen (vector_query_topks limit page)
  end)
