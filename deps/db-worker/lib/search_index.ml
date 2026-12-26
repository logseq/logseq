(* Port of frontend.worker.search — full-text + fuzzy + vector search
   over the per-repo sqlite search db and the platform vector index.

   String ops that cljs runs on JS strings (count/subs/indexOf/charAt/
   lastIndexOf/includes/endsWith) are UTF-16 code-unit operations — the
   snippet engine below works on int arrays of code units via U16 and
   uses the platform Unicode codec when slicing results back out. *)

open Datascript
module Ev = Entity_view
module Fz = Search_fuzzy
module Bb = Block_breadcrumb

(* ---- utf-16 code-unit string ops (JS string semantics) ---- *)

module U16 = struct
  type t = int array

  let of_string = Unicode.utf16_units
  let to_string = Unicode.of_utf16_units

  let length = Array.length
  let sub_u (u : t) start len =
    let n = Array.length u in
    let start = min n (max 0 start) in
    let len = max 0 (min len (n - start)) in
    Array.sub u start len

  let sub_string (u : t) start len = to_string (sub_u u start len)

  let rec eq_at (text : t) (sub : t) i m j =
    j >= m || (text.(i + j) = sub.(j) && eq_at text sub i m (j + 1))

  let index_of (text : t) (sub : t) (from : int) : int option =
    let n = Array.length text and m = Array.length sub in
    if m = 0 then Some (min (max 0 from) n)
    else begin
      let rec go i =
        if i + m > n then None
        else if eq_at text sub i m 0 then Some i
        else go (i + 1)
      in
      if from >= n then None else go (max 0 from)
    end

  let last_index_of (text : t) (sub : t) : int option =
    let n = Array.length text and m = Array.length sub in
    if m = 0 then Some (n - 1)
    else if m > n then None
    else begin
      let rec go i =
        if i < 0 then None
        else if eq_at text sub i m 0 then Some i
        else go (i - 1)
      in
      go (n - m)
    end

  let starts_with (text : t) (prefix : t) : bool =
    let n = Array.length text and m = Array.length prefix in
    m <= n && eq_at text prefix 0 m 0

  let ends_with (text : t) (suffix : t) : bool =
    let n = Array.length text and m = Array.length suffix in
    m <= n && eq_at text suffix (n - m) m 0

  (* Search verification rejects most candidates.  Scanning UTF-8 directly
     avoids materializing every candidate as a UTF-16 array just to discover
     that the needle is absent.  The ring keeps the last [m] UTF-16 units and
     follows [String.get_utf_8_uchar] malformed-input semantics, matching
     [utf16_units]. *)
  let rec ring_eq_at ring (sub : t) start m j =
    j = m || (ring.((start + j) mod m) = sub.(j) && ring_eq_at ring sub start m (j + 1))

  let index_of_utf8 (text : string) (sub : t) (from : int) : int option =
    if not Fz.native_utf8_strings then index_of (of_string text) sub from
    else
      let m = Array.length sub in
      if m = 0 then Some (min (max 0 from) (Unicode.js_length text))
      else
        let ring = Array.make m 0 in
        let matches ending =
          let start = ending - m + 1 in
          start >= from && ring_eq_at ring sub start m 0
        in
        let feed u unit_pos =
          ring.(unit_pos mod m) <- u;
          if unit_pos + 1 >= m && matches unit_pos then Some (unit_pos - m + 1)
          else None
        in
        let len = String.length text in
        let rec scan byte_pos unit_pos =
          if byte_pos >= len then None
          else
            let decoded = String.get_utf_8_uchar text byte_pos in
            let cp = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
            let byte_next = byte_pos + Uchar.utf_decode_length decoded in
            if cp <= 0xFFFF then
              match feed cp unit_pos with
              | Some _ as hit -> hit
              | None -> scan byte_next (unit_pos + 1)
            else
              let cp' = cp - 0x10000 in
              match feed (0xD800 lor (cp' lsr 10)) unit_pos with
              | Some _ as hit -> hit
              | None ->
                  (match feed (0xDC00 lor (cp' land 0x3FF)) (unit_pos + 1) with
                   | Some _ as hit -> hit
                   | None -> scan byte_next (unit_pos + 2))
        in
        scan 0 0

  let sub_string_utf8 (text : string) total start len =
    let start = min total (max 0 start) in
    let len = max 0 (min len (total - start)) in
    if len = 0 then ""
    else begin
      let end_ = start + len in
      let byte_len = String.length text in
      let buf = Buffer.create (min byte_len (len * 4)) in
      let replacement = Uchar.of_int 0xFFFD in
      let rec scan byte_pos unit_pos =
        if byte_pos < byte_len && unit_pos < end_ then begin
          let decoded = String.get_utf_8_uchar text byte_pos in
          let uchar = Uchar.utf_decode_uchar decoded in
          let cp = Uchar.to_int uchar in
          let byte_next = byte_pos + Uchar.utf_decode_length decoded in
          let width = if cp > 0xFFFF then 2 else 1 in
          let unit_end = unit_pos + width in
          if unit_end > start then begin
            if unit_pos >= start && unit_end <= end_ then
              Buffer.add_utf_8_uchar buf uchar
            else begin
              let overlap_start = max start unit_pos in
              let overlap_end = min end_ unit_end in
              for _ = overlap_start to overlap_end - 1 do
                Buffer.add_utf_8_uchar buf replacement
              done
            end
          end;
          scan byte_next unit_end
        end
      in
      scan 0 0;
      Buffer.contents buf
    end

  let ends_with_utf8 (text : string) (suffix : t) : bool =
    let m = Array.length suffix in
    if m = 0 then true
    else begin
      let ring = Array.make m 0 in
      let feed u unit_pos = ring.(unit_pos mod m) <- u in
      let byte_len = String.length text in
      let rec scan byte_pos unit_pos =
        if byte_pos >= byte_len then unit_pos
        else begin
          let decoded = String.get_utf_8_uchar text byte_pos in
          let cp = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
          let byte_next = byte_pos + Uchar.utf_decode_length decoded in
          if cp <= 0xFFFF then begin
            feed cp unit_pos;
            scan byte_next (unit_pos + 1)
          end else begin
            let cp' = cp - 0x10000 in
            feed (0xD800 lor (cp' lsr 10)) unit_pos;
            feed (0xDC00 lor (cp' land 0x3FF)) (unit_pos + 1);
            scan byte_next (unit_pos + 2)
          end
        end
      in
      let total = scan 0 0 in
      total >= m && ring_eq_at ring suffix total m 0
    end

  let char_at (u : t) i = u.(i)
end

let is_blank (s : string) : bool =
  let rec all i =
    i >= String.length s
    || ((match s.[i] with ' ' | '\t' | '\n' | '\r' | '\011' | '\012' -> true | _ -> false)
        && all (i + 1))
  in
  all 0

let is_blank_opt = function Some s -> is_blank s | None -> true

(* UTF-16 code-unit truncation — cljs (count title)/(subs title 0 n)
   operate on UTF-16 units, not codepoints. *)
let utf16_truncate ~max_units (s : string) : string =
  let u = U16.of_string s in
  if Array.length u > max_units then U16.to_string (U16.sub_u u 0 max_units)
  else s

(* ---- tables & triggers ---- *)

let create_blocks_table (db : Sqlite.db) =
  Sqlite.exec db ~sql:"CREATE TABLE IF NOT EXISTS blocks (
                        id TEXT NOT NULL PRIMARY KEY,
                        title TEXT NOT NULL,
                        page TEXT,
                        fuzzy_title TEXT)" ~bind:[||]

let ensure_blocks_fuzzy_column (db : Sqlite.db) =
  let exists =
    Sqlite.query db ~sql:"PRAGMA table_info(blocks)" ~bind:[||]
    |> List.exists (function
         | [| _; Sqlite.Text name; _; _; _; _ |] -> name = "fuzzy_title"
         | _ -> false)
  in
  if not exists then
    Sqlite.exec db ~sql:"ALTER TABLE blocks ADD COLUMN fuzzy_title TEXT" ~bind:[||]

(* blocks-fts-triggers — triggers that keep `fts_table` in step with
   blocks. An FTS row has the rowid of its blocks row, so delete/update
   find it by rowid: FTS5 cannot index the id column, and a lookup by id
   reads every FTS row. *)
let blocks_fts_triggers ~(trigger_prefix : string) ~(fts_table : string) :
    string list =
  [ Printf.sprintf
      "CREATE TRIGGER IF NOT EXISTS %s_ad AFTER DELETE ON blocks
         BEGIN
             DELETE FROM %s WHERE rowid = old.rowid;
         END;"
      trigger_prefix fts_table
  ; Printf.sprintf
      "CREATE TRIGGER IF NOT EXISTS %s_ai AFTER INSERT ON blocks
         BEGIN
             INSERT INTO %s (rowid, id, title, page)
             VALUES (new.rowid, new.id, new.title, new.page);
         END;"
      trigger_prefix fts_table
  ; Printf.sprintf
      "CREATE TRIGGER IF NOT EXISTS %s_au AFTER UPDATE OF id, title, page ON blocks
         BEGIN
             DELETE FROM %s WHERE rowid = old.rowid;
             INSERT INTO %s (rowid, id, title, page)
             VALUES (new.rowid, new.id, new.title, new.page);
         END;"
      trigger_prefix fts_table fts_table ]

let create_blocks_fts_table (db : Sqlite.db) (table : string) =
  (* The trigram tokenizer extends FTS5 to support substring matching in
     general, instead of the usual token matching. *)
  Sqlite.exec db
    ~sql:
      (Printf.sprintf
         "CREATE VIRTUAL TABLE IF NOT EXISTS %s USING fts5(id, title, page, tokenize=\"trigram\")"
         table)
    ~bind:[||]

let create_blocks_title_index (db : Sqlite.db) =
  Sqlite.exec db
    ~sql:"CREATE INDEX IF NOT EXISTS blocks_title_nocase_idx ON blocks(title COLLATE NOCASE)"
    ~bind:[||]

let add_blocks_fts_triggers (db : Sqlite.db) =
  List.iter
    (fun sql -> Sqlite.exec db ~sql ~bind:[||])
    (blocks_fts_triggers ~trigger_prefix:"blocks" ~fts_table:"blocks_fts")

let pre_fuzzy_search_db_version = 7
let pre_navigation_version = 6
let fts_id_keyed_search_db_version = 4

let needs_navigation_backfill version =
  version = fts_id_keyed_search_db_version || version = pre_navigation_version

let search_index_version (db : Sqlite.db) : int =
  match Sqlite.query db ~sql:"PRAGMA user_version" ~bind:[||] with
  | [| Sqlite.Integer v |] :: _ -> Int64.to_int v
  | _ -> failwith "Invalid search index version"

let create_tables_and_triggers (db : Sqlite.db) =
  Sqlite.transaction db (fun () ->
    create_blocks_table db;
    ensure_blocks_fuzzy_column db;
    (* IF NOT EXISTS would keep triggers that invalidate navigation and
       rewrite FTS on fuzzy-only updates. Version 4 still uses id keys. *)
    let version = search_index_version db in
    if version = pre_navigation_version || version = pre_fuzzy_search_db_version then
      Sqlite.exec db ~bind:[||] ~sql:"
        DROP TRIGGER IF EXISTS navigation_update;
        DROP TRIGGER IF EXISTS blocks_au;";
    Sqlite.exec db ~bind:[||] ~sql:"
      CREATE TABLE IF NOT EXISTS navigation (
        name TEXT NOT NULL, kind INTEGER NOT NULL, id TEXT NOT NULL,
        PRIMARY KEY(name, kind, id)) WITHOUT ROWID;
      CREATE INDEX IF NOT EXISTS navigation_id ON navigation(id);
      CREATE TRIGGER IF NOT EXISTS navigation_delete AFTER DELETE ON blocks
        WHEN old.id = old.page BEGIN DELETE FROM navigation WHERE id = old.id; END;
      CREATE TRIGGER IF NOT EXISTS navigation_update AFTER UPDATE OF id, title, page ON blocks
        WHEN old.id = old.page BEGIN DELETE FROM navigation WHERE id = old.id; END;";
    create_blocks_fts_table db "blocks_fts";
    create_blocks_title_index db;
    add_blocks_fts_triggers db)

let drop_tables_and_triggers (db : Sqlite.db) =
  Sqlite.exec db ~sql:"DROP TABLE IF EXISTS navigation" ~bind:[||];
  Sqlite.exec db ~sql:"DROP TABLE IF EXISTS blocks" ~bind:[||];
  Sqlite.exec db ~sql:"DROP TABLE IF EXISTS blocks_fts" ~bind:[||];
  Sqlite.exec db ~sql:"DROP TABLE IF EXISTS blocks_fts_next" ~bind:[||];
  Sqlite.exec db ~sql:"DROP TRIGGER IF EXISTS blocks_ad" ~bind:[||];
  Sqlite.exec db ~sql:"DROP TRIGGER IF EXISTS blocks_ai" ~bind:[||];
  Sqlite.exec db ~sql:"DROP TRIGGER IF EXISTS blocks_au" ~bind:[||]

let drop_next_fts_triggers_sql = "
DROP TRIGGER IF EXISTS blocks_fts_next_ad;
DROP TRIGGER IF EXISTS blocks_fts_next_ai;
DROP TRIGGER IF EXISTS blocks_fts_next_au;
"

(* start-fts-rowid-migration! — moves an index whose blocks_fts rows
   have rowids unrelated to their blocks rows (version 4 and older) to
   rowid keys: creates blocks_fts_next with rowid triggers of its own.
   blocks_fts and its triggers keep serving queries until
   finish_fts_rowid_migration. A move cut short starts over. *)
let start_fts_rowid_migration (db : Sqlite.db) : unit =
  Sqlite.transaction db (fun () ->
      Sqlite.exec db
        ~sql:(drop_next_fts_triggers_sql ^ "DROP TABLE IF EXISTS blocks_fts_next;")
        ~bind:[||];
      create_blocks_fts_table db "blocks_fts_next";
      List.iter
        (fun sql -> Sqlite.exec db ~sql ~bind:[||])
        (blocks_fts_triggers ~trigger_prefix:"blocks_fts_next"
           ~fts_table:"blocks_fts_next");
      (* The legacy update trigger fires for the fuzzy-title backfill too.
         Restrict it to the columns stored in FTS; an unqualified UPDATE
         trigger makes every backfilled row scan the whole old FTS table. *)
      Sqlite.exec db
        ~sql:"DROP TRIGGER IF EXISTS blocks_au;
        CREATE TRIGGER blocks_au AFTER UPDATE OF id, title, page ON blocks BEGIN
          DELETE from blocks_fts where id = old.id;
          INSERT INTO blocks_fts (id, title, page) VALUES (new.id, new.title, new.page);
        END;"
        ~bind:[||])

let batch_last_rowid db ~after ~limit =
  match
    Sqlite.query db
      ~sql:"SELECT max(rowid) FROM (SELECT rowid FROM blocks WHERE rowid > ? ORDER BY rowid LIMIT ?)"
      ~bind:[| Sqlite.Integer after; Sqlite.Integer (Int64.of_int limit) |]
  with
  | [ [| Sqlite.Integer n |] ] -> Some n
  | _ -> None

(* copy-fts-rowid-batch! — copies into blocks_fts_next the blocks rows
   after rowid `after`, at most `limit` of them, that it lacks (its
   triggers add rows written since the start). Returns the last rowid
   of the batch, None when no row is left. *)
let copy_fts_rowid_batch db ~after ~limit =
  match batch_last_rowid db ~after ~limit with
  | None -> None
  | Some last_rowid ->
      Sqlite.exec db
        ~sql:"INSERT INTO blocks_fts_next (rowid, id, title, page)
              SELECT rowid, id, title, page FROM blocks
              WHERE rowid > ? AND rowid <= ?
                AND NOT EXISTS (SELECT 1 FROM blocks_fts_next f WHERE f.rowid = blocks.rowid)"
        ~bind:[| Sqlite.Integer after; Sqlite.Integer last_rowid |];
      Some last_rowid

(* finish-fts-rowid-migration! — replaces blocks_fts and its triggers
   with blocks_fts_next and rowid triggers, and sets the index version,
   in 1 transaction. *)
let finish_fts_rowid_migration (db : Sqlite.db) (version : int) : unit =
  Sqlite.transaction db (fun () ->
      Sqlite.exec db
        ~sql:
          (drop_next_fts_triggers_sql
          ^ "DROP TRIGGER IF EXISTS blocks_ad;
DROP TRIGGER IF EXISTS blocks_ai;
DROP TRIGGER IF EXISTS blocks_au;
DROP TABLE blocks_fts;
ALTER TABLE blocks_fts_next RENAME TO blocks_fts;")
        ~bind:[||];
      add_blocks_fts_triggers db;
      Sqlite.exec db
        ~sql:(Printf.sprintf "PRAGMA user_version = %d" version)
        ~bind:[||])

(* ---- upsert / delete / truncate ---- *)

let clj_list_to_sql ids =
  "(" ^ String.concat ", " (List.map (fun id -> "'" ^ id ^ "'") ids) ^ ")"

let upsert_blocks_batch_size = 2000

let upsert_blocks_sql row_count =
  "INSERT INTO blocks (id, title, page, fuzzy_title) VALUES "
  ^ String.concat ", " (List.init row_count (fun _ -> "(?, ?, ?, ?)"))
  ^ " ON CONFLICT (id) DO UPDATE SET (title, page, fuzzy_title) = (excluded.title, excluded.page, excluded.fuzzy_title)"

(* search upsert/delete items — the cljs bean {:id :title :page
   :embedding :vector-title}. *)
type index_item =
  { item_id : string
  ; item_page : string
  ; item_names : string list (* canonical name followed by alias titles *)
  ; item_title : string
  ; item_vector_title : string option
  ; item_embedding : float array option
  }

let mk_index_item ~id ~page ~title ?(names = []) ?vector_title ?embedding () =
  { item_names = names; item_id = id; item_page = page; item_title = title
  ; item_vector_title = vector_title; item_embedding = embedding }

let valid_upsert_block (it : index_item) =
  Ldb.is_uuid_string it.item_id && Ldb.is_uuid_string it.item_page

let navigation_key fold name =
  Fz.search_normalize fold (Ldb.page_name_sanity_lc (Unicode.trim name))

let insert_names db id names =
  List.iteri (fun i name ->
      let key = navigation_key false name in
      let folded = navigation_key true name in
      let insert key =
        if not (is_blank key) then
          Sqlite.exec db ~sql:"INSERT OR IGNORE INTO navigation VALUES (?, ?, ?)"
            ~bind:[| Sqlite.Text key; Sqlite.Integer (if i = 0 then 0L else 1L);
                     Sqlite.Text id |]
      in
      insert key;
      if key <> folded then insert folded)
    names

let upsert_blocks (db : Sqlite.db) (blocks : index_item list) : unit =
  Sqlite.transaction db (fun () ->
      let rec batches = function
        | [] -> []
        | xs ->
            let rec take n acc rest =
              if n = 0 then (List.rev acc, rest)
              else match rest with
                | [] -> (List.rev acc, [])
                | x :: tl -> take (n - 1) (x :: acc) tl
            in
            let b, rest = take upsert_blocks_batch_size [] xs in
            b :: batches rest
      in
      List.iter
        (fun batch ->
           List.iter
             (fun it ->
                if not (valid_upsert_block it) then
                  failwith
                    (Printf.sprintf
                       "Search upsert-blocks wrong data: {:id %s :page %s}"
                       it.item_id it.item_page))
             batch;
           let binds =
             Array.concat
               (List.map
                  (fun it ->
                     [| Sqlite.Text it.item_id
                      ; Sqlite.Text it.item_title
                      ; Sqlite.Text it.item_page
                      ; Sqlite.Text (Fz.normalize_for_score it.item_title) |])
                  batch)
           in
           Sqlite.exec db ~sql:(upsert_blocks_sql (List.length batch)) ~bind:binds;
           List.iter (fun it -> insert_names db it.item_id it.item_names) batch)
        (batches blocks))

let delete_blocks (db : Sqlite.db) (ids : string list) : unit =
  Sqlite.exec db
    ~sql:("DELETE from blocks WHERE id IN " ^ clj_list_to_sql ids)
    ~bind:[||]

let truncate_table (db : Sqlite.db) : unit =
  (* SQLite DDL is transactional. Keep the drop/recreate atomic so a failed
     or concurrent rebuild cannot expose a half-dropped search schema. *)
  Sqlite.transaction db (fun () ->
      drop_tables_and_triggers db;
      create_tables_and_triggers db);
  Sqlite.exec db ~sql:"PRAGMA user_version = 0" ~bind:[||]

(* ---- snippet / highlight ---- *)

let max_snippet_length = 250
let snippet_prefix_length = 50
let snippet_merge_distance = 200
let snippet_highlight_start = "$pfts_2lqh>$"
let snippet_highlight_end = "$<pfts_2lqh$"
let snippet_ellipsis =
  Unicode.of_utf16_units [| 0xA0; 0xA0; 0xA0; 0x2E; 0x2E; 0x2E; 0xA0; 0xA0; 0xA0 |]

let hl_start_u = U16.of_string snippet_highlight_start
let hl_end_u = U16.of_string snippet_highlight_end
let ellipsis_u = U16.of_string snippet_ellipsis

let query_boolean_operators = [ "and"; "or"; "not"; "|"; "&" ]

(* , . ; ! ? ， 。 ； ！ ？ 、 *)
let query_break_units =
  [ 0x2C; 0x2E; 0x3B; 0x21; 0x3F; 0xFF0C; 0x3002; 0xFF1B; 0xFF01; 0xFF1F; 0x3001 ]

let vector_embedding_dimension = 384
let vector_context_version = 3
let rrf_k = 60.0
let keyword_rrf_weight = 1.25
let vector_rrf_weight = 1.0
let source_score_tie_break_weight = 0.000001
let primary_title_term_match_boost = 0.004
let title_term_match_boost = 0.002
let context_term_match_boost = 0.0005
let max_vector_term_match_boost = 0.005

let split_ws (s : string) : string list =
  (* string/split on #"\s+" *)
  let re = Regexp.compile "\\s+" in
  let n = String.length s in
  let rec go pos acc =
    if pos >= n then List.rev acc
    else
      match Regexp.exec ~pos re s with
      | None -> List.rev (String.sub s pos (n - pos) :: acc)
      | Some m ->
          let acc' =
            if m.offset > pos then String.sub s pos (m.offset - pos) :: acc
            else acc
          in
          go m.last acc'
  in
  go 0 []

let query_to_terms (q : string) : string list =
  split_ws (Unicode.trim q)
  |> List.filter (fun t -> not (is_blank t))
  |> List.filter (fun t ->
         not (List.mem (Unicode.lowercase t) query_boolean_operators))

type term_match = { term : string; idx : int; len : int; mend : int }

(* Search snippets and fuzzy verification revisit the same titles on every
   keystroke. Keep small byte-bounded caches of UTF-16 unit arrays so long
   hostile titles do not pay full conversion for every result render. *)
type utf16_unit_cache =
  { table : (string, U16.t) Hashtbl.t
  ; mutable pinned_bytes : int
  }

let new_utf16_unit_cache () =
  { table = Hashtbl.create 128; pinned_bytes = 0 }

let utf16_unit_cache_mu = Mutex.create ()
let utf16_unit_cache_budget = 2 * 1024 * 1024
let utf16_unit_entry_overhead = 96
let normalized_unit_cache = new_utf16_unit_cache ()
let lowercase_unit_cache = new_utf16_unit_cache ()

let utf16_unit_entry_bytes text units =
  String.length text + utf16_unit_entry_overhead
  + (Array.length units * (Sys.word_size / 8))

let lookup_cached_units cache text =
  Mutex.protect utf16_unit_cache_mu (fun () ->
      Hashtbl.find_opt cache.table text)

let cache_units cache text units =
  let entry_bytes = utf16_unit_entry_bytes text units in
  if entry_bytes <= utf16_unit_cache_budget then
    Mutex.protect utf16_unit_cache_mu (fun () ->
        match Hashtbl.find_opt cache.table text with
        | Some _ -> ()
        | None ->
            if cache.pinned_bytes + entry_bytes > utf16_unit_cache_budget then begin
              Hashtbl.clear cache.table;
              cache.pinned_bytes <- 0
            end;
            Hashtbl.replace cache.table text units;
            cache.pinned_bytes <- cache.pinned_bytes + entry_bytes);
  units

let cached_utf16_units text =
  match lookup_cached_units normalized_unit_cache text with
  | Some units -> units
  | None -> cache_units normalized_unit_cache text (U16.of_string text)

let lowercase_units text =
  match lookup_cached_units lowercase_unit_cache text with
  | Some units -> units
  | None ->
      cache_units lowercase_unit_cache text
        (cached_utf16_units (Unicode.lowercase text))

let overlap_match (a : term_match) (b : term_match) =
  a.idx < b.mend && b.idx < a.mend

(* works on UTF-16 units; term measured in units too *)
let find_non_overlap_term_match (text_lc : U16.t) (term : string)
    (term_u : U16.t) (selected : term_match list) : term_match option =
  let rec loop from =
    match U16.index_of text_lc term_u from with
    | None -> None
    | Some idx ->
        let m = { term; idx; len = Array.length term_u; mend = idx + Array.length term_u } in
        if List.exists (overlap_match m) selected then loop (idx + 1)
        else Some m
  in
  loop 0

(* Unicode case mappings can change UTF-16 length: for example, U+0130
   lowercases to "i" plus U+0307. Matching is performed in lowercased
   coordinates, while snippets and highlights are sliced from the original
   string. Build monotone boundary maps so a match overlapping part of an
   expanded scalar covers that scalar in original coordinates. *)
let lowercase_boundary_maps_fallback (text : string) (lower_len : int)
    : int array * int array =
  let lowercase_len_cache = Hashtbl.create 31 in
  let original = U16.of_string text in
  let n = Array.length original in
  let start_map = Array.make (lower_len + 1) 0 in
  let end_map = Array.make (lower_len + 1) 0 in
  let rec loop original_pos lower_pos =
    if original_pos < n then begin
      let scalar_len =
        if original_pos + 1 < n && original.(original_pos) >= 0xD800
           && original.(original_pos) <= 0xDBFF
           && original.(original_pos + 1) >= 0xDC00
           && original.(original_pos + 1) <= 0xDFFF
        then 2 else 1
      in
      let cp =
        if scalar_len = 2 then
          0x10000 + ((original.(original_pos) - 0xD800) lsl 10)
          + (original.(original_pos + 1) - 0xDC00)
        else original.(original_pos)
      in
      let mapped_len =
        if cp < 0x80 then 1
        else
          match Hashtbl.find_opt lowercase_len_cache cp with
          | Some n -> n
          | None ->
              let scalar = U16.sub_string original original_pos scalar_len in
              let n = Unicode.js_length (Unicode.lowercase scalar) in
              Hashtbl.add lowercase_len_cache cp n;
              n
      in
      for k = 0 to mapped_len do
        let lp = lower_pos + k in
        if lp <= lower_len then begin
          start_map.(lp) <-
            (if k = mapped_len then original_pos + scalar_len
             else original_pos);
          end_map.(lp) <-
            (if k = 0 then original_pos else original_pos + scalar_len)
        end
      done;
      loop (original_pos + scalar_len) (lower_pos + mapped_len)
    end
    else if lower_pos <> lower_len then
      invalid_arg "Inconsistent UTF-16 length after lowercasing"
  in
  loop 0 0;
  start_map, end_map


exception Malformed_utf8_boundary_input

let rec fill_lowercase_boundary_positions index starts ends lower_pos lower_end
    original_pos original_end = function
  | [] -> ()
  | m :: rest ->
      if m.idx >= lower_pos && m.idx <= lower_end then
        starts.(index) <-
          (if m.idx = lower_end then original_end else original_pos);
      if m.mend >= lower_pos && m.mend <= lower_end then
        ends.(index) <-
          (if m.mend = lower_pos then original_pos else original_end);
      fill_lowercase_boundary_positions (index + 1) starts ends lower_pos lower_end
        original_pos original_end rest

let rec remap_lowercase_boundary_matches starts ends index = function
  | [] -> []
  | m :: rest ->
      let idx = starts.(index) and mend = ends.(index) in
      if idx < 0 || mend < 0 then
        invalid_arg "Missing lowercase boundary mapping";
      { m with idx; len = mend - idx; mend }
      :: remap_lowercase_boundary_matches starts ends (index + 1) rest

(* Only match endpoints are needed, not a dense map for every lowercase
   position. Scan the original UTF-8 once and fill just those endpoints. *)
let map_lowercase_boundaries text lower_len matches =
  let lowercase_len_cache = Hashtbl.create 31 in
  let count = List.length matches in
  let starts = Array.make count (-1) in
  let ends = Array.make count (-1) in
  try
    let len = String.length text in
    let byte_pos = ref 0 in
    let original_pos = ref 0 in
    let lower_pos = ref 0 in
    while !byte_pos < len do
      let decoded = String.get_utf_8_uchar text !byte_pos in
      if not (Uchar.utf_decode_is_valid decoded) then
        raise Malformed_utf8_boundary_input;
      let cp = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
      let byte_len = Uchar.utf_decode_length decoded in
      let scalar_len = if cp <= 0xFFFF then 1 else 2 in
      let mapped_len =
        if cp < 0x80 then 1
        else
          match Hashtbl.find_opt lowercase_len_cache cp with
          | Some n -> n
          | None ->
              let scalar = String.sub text !byte_pos byte_len in
              let n = Unicode.js_length (Unicode.lowercase scalar) in
              Hashtbl.add lowercase_len_cache cp n;
              n
      in
      let lower_end = !lower_pos + mapped_len in
      let original_end = !original_pos + scalar_len in
      fill_lowercase_boundary_positions 0 starts ends !lower_pos lower_end
        !original_pos original_end matches;
      byte_pos := !byte_pos + byte_len;
      original_pos := original_end;
      lower_pos := lower_end
    done;
    if !lower_pos <> lower_len then
      invalid_arg "Inconsistent UTF-16 length after lowercasing";
    remap_lowercase_boundary_matches starts ends 0 matches
  with Malformed_utf8_boundary_input ->
    let start_map, end_map = lowercase_boundary_maps_fallback text lower_len in
    List.map
      (fun m ->
        let idx = start_map.(m.idx) and mend = end_map.(m.mend) in
        { m with idx; len = mend - idx; mend })
      matches

let ascii_only s =
  let rec loop i =
    i = String.length s || (Char.code s.[i] < 0x80 && loop (i + 1))
  in
  loop 0

let ascii_lower_code c =
  if c >= Char.code 'A' && c <= Char.code 'Z' then c + 32 else c

let rec ascii_lowercase_eq_at text term i j m =
  j >= m
  || (ascii_lower_code (Char.code text.[i + j])
      = ascii_lower_code (Char.code term.[j])
      && ascii_lowercase_eq_at text term i (j + 1) m)

let index_of_ascii_lowercase text term from =
  let n = String.length text and m = String.length term in
  if m = 0 then Some (min (max 0 from) n)
  else
    let rec loop i =
      if i + m > n then None
      else if ascii_lowercase_eq_at text term i 0 m then Some i
      else loop (i + 1)
    in
    if from >= n then None else loop (max 0 from)

(* ASCII case mapping is total, length-preserving, and uses one UTF-16 unit
   per byte. Scan it in place rather than materializing a lowercased copy and
   UTF-16 array for every long result title. *)
let find_non_overlap_ascii_term_match text term selected =
  (* Compatibility characters such as U+212A KELVIN SIGN lowercase to ASCII,
     so test the lowercased term rather than rejecting every non-ASCII input. *)
  let lowered = Unicode.lowercase term in
  if not (ascii_only lowered) then None
  else
    let rec loop from =
      match index_of_ascii_lowercase text lowered from with
      | None -> None
      | Some idx ->
          let len = String.length lowered in
          let m = { term; idx; len; mend = idx + len } in
          if List.exists (overlap_match m) selected then loop (idx + 1)
          else Some m
    in
    loop 0

let lowercase_contains text needle =
  if ascii_only text then
    let lowered = Unicode.lowercase needle in
    ascii_only lowered && index_of_ascii_lowercase text lowered 0 <> None
  else Ns_util.str_contains (Unicode.lowercase text) needle

let select_matches_ascii text terms =
  let with_order = List.mapi (fun i t -> (i, t)) terms in
  let sorted =
    List.stable_sort
      (fun (i1, t1) (i2, t2) ->
        let l1 = Fz.utf16_length t1 and l2 = Fz.utf16_length t2 in
        if l1 <> l2 then compare l2 l1 else compare i1 i2)
      with_order
  in
  List.fold_left
    (fun sel (_, term) ->
       match find_non_overlap_ascii_term_match text term sel with
       | Some m -> m :: sel
       | None -> sel)
    [] sorted

let select_matches text_lc terms =
  let with_order = List.mapi (fun i t -> (i, t)) terms in
  let sorted =
    List.stable_sort
      (fun (i1, t1) (i2, t2) ->
        let l1 = Fz.utf16_length t1 and l2 = Fz.utf16_length t2 in
        if l1 <> l2 then compare l2 l1 else compare i1 i2)
      with_order
  in
  List.fold_left
    (fun sel (_, term) ->
       match find_non_overlap_term_match text_lc term
               (U16.of_string (Unicode.lowercase term)) sel with
       | Some m -> m :: sel
       | None -> sel)
    [] sorted

let find_matches text terms =
  if ascii_only text then
    select_matches_ascii text terms
    |> List.stable_sort (fun a b -> compare a.idx b.idx)
  else
    let text_lc = lowercase_units text in
    let matches =
      select_matches text_lc terms
      |> List.stable_sort (fun a b -> compare a.idx b.idx)
    in
    if matches = [] || Unicode.js_length text = Array.length text_lc then matches
    else
      map_lowercase_boundaries text (Array.length text_lc) matches

(* Only the final splices share a range. Window selection and scoring need
   every term, even when two lowercase hits cover one original scalar. *)
let highlight_ranges matches =
  List.fold_left
    (fun ranges m ->
      match ranges with
      | prev :: rest when overlap_match prev m ->
          let mend = max prev.mend m.mend in
          { prev with mend; len = mend - prev.idx } :: rest
      | _ -> m :: ranges)
    [] matches

let find_break_before (s : U16.t) (start : int) (e : int) : int option =
  let rec loop i =
    if i < start then None
    else if List.mem (U16.char_at s i) query_break_units then Some i
    else loop (i - 1)
  in
  loop (e - 1)

let snippet_window (text : U16.t) (idx : int) (match_len : int) (window_len : int) : string =
  let text_len = Array.length text in
  let window_start = max 0 (idx - (window_len / 2)) in
  let min_end = min text_len (idx + match_len) in
  let window_end = min text_len (max min_end (window_start + window_len)) in
  let break_idx = find_break_before text window_start idx in
  let snippet_start =
    min window_end
      (max window_start (match break_idx with Some b -> b + 1 | None -> window_start))
  in
  let snippet_end = min text_len (snippet_start + window_len) in
  U16.sub_string text snippet_start (snippet_end - snippet_start)

(* Search snippets are bounded even when titles are not. Decode only the
   candidate window on native UTF-8 strings instead of materializing the whole
   title as a UTF-16 array before cutting a few hundred units out of it. *)
let snippet_window_utf8 text text_len idx match_len window_len =
  let window_start = max 0 (idx - (window_len / 2)) in
  let min_end = min text_len (idx + match_len) in
  let window_end = min text_len (max min_end (window_start + window_len)) in
  let window =
    U16.of_string
      (U16.sub_string_utf8 text text_len window_start (window_end - window_start))
  in
  let relative_idx = idx - window_start in
  let break_idx = find_break_before window 0 relative_idx in
  let relative_start =
    min (window_end - window_start)
      (max 0 (match break_idx with Some b -> b + 1 | None -> 0))
  in
  let snippet_start = window_start + relative_start in
  let snippet_end = min text_len (snippet_start + window_len) in
  U16.sub_string_utf8 text text_len snippet_start (snippet_end - snippet_start)

let highlight_terms_u (text_u : U16.t) (terms : string list) (max_len : int) : string =
  let clipped = U16.sub_u text_u 0 max_len in
  (* find-matches must see the clipped *string*: cljs clips the string
     then indexes it, so work on the clipped text's own unit array. *)
  let clipped_s = U16.to_string clipped in
  let matches = find_matches clipped_s terms |> highlight_ranges in
  List.fold_left
    (fun (acc : string) (m : term_match) ->
       let acc_u = U16.of_string acc in
       U16.sub_string acc_u 0 m.idx
       ^ snippet_highlight_start
       ^ U16.sub_string acc_u m.idx m.len
       ^ snippet_highlight_end
       ^ U16.sub_string acc_u (m.idx + m.len) (Array.length acc_u - m.idx - m.len))
    clipped_s matches

let highlight_terms (text : string) (terms : string list) (max_len : int) : string =
  highlight_terms_u (U16.of_string text) terms max_len

let count_byte_substring (text : string) (needle : string) : int =
  let n = String.length needle and len = String.length text in
  if n = 0 then len + 1
  else
    let rec loop i count =
      if i + n > len then count
      else if String_scan.match_bytes text i needle 0 n then loop (i + n) (count + 1)
      else loop (i + 1) count
    in
    loop 0 0

let enough_highlighted (text : string) (num : int) : bool =
  let count = count_byte_substring text snippet_highlight_start in
  if num <= 0 then count > 0 else count >= num

let strip_highlight_markers (s : string) : string =
  if not (Ns_util.str_contains s snippet_highlight_start)
     && not (Ns_util.str_contains s snippet_highlight_end)
  then s
  else begin
    let rep_all (src : string) ~(pattern : string) =
      let n = String.length src and m = String.length pattern in
      let b = Buffer.create n in
      let rec go i =
        if String_scan.match_at src i pattern then go (i + m)
        else if i < n then begin
          Buffer.add_char b src.[i]; go (i + 1)
        end
      in
      go 0; Buffer.contents b
    in
    rep_all (rep_all s ~pattern:snippet_highlight_start) ~pattern:snippet_highlight_end
  end

let keep_result_tail (result : string) ends_with : bool =
  let plain = U16.of_string (strip_highlight_markers result) in
  let tail =
    match U16.last_index_of plain ellipsis_u with
    | Some idx ->
        U16.sub_u plain (idx + Array.length ellipsis_u)
          (Array.length plain - idx - Array.length ellipsis_u)
    | None -> plain
  in
  U16.length tail = 0 || ends_with tail

(* strip leading/trailing literal "..." (cljs replace #"^(?:\.{3})|(?:\.{3})$") *)
let strip_edge_dots (s : string) : string =
  let n = String.length s in
  let i0 = if n >= 3 && String.sub s 0 3 = "..." then 3 else 0 in
  let n' = if n - i0 >= 3 && String.sub s (n - 3) 3 = "..." then n - 3 else n in
  String.sub s i0 (n' - i0)

let ensure_highlighted_snippet (snippet : string option) (title : string option)
    (q : string) : string option =
  let base = match snippet with Some s -> Some s | None -> title in
  let text = match title with Some t -> Some t | None -> snippet in
  let terms = query_to_terms q in
  let expect_highlight_num = if List.length terms > 2 then 2 else List.length terms in
  match base with
  | Some b when is_blank b -> base
  | None -> base
  | Some base_s ->
      if is_blank q then base
      else if
        enough_highlighted base_s expect_highlight_num
        && (match text with
            | Some t ->
                (match snippet with
                 | Some sn ->
                     Ns_util.str_contains t
                       (strip_edge_dots (strip_highlight_markers sn))
                 | None -> Ns_util.str_contains t "null")
            | None -> false)
      then base
      else
        let text' = Option.map strip_highlight_markers text in
        let matches =
          match text' with
          | Some t -> find_matches t terms
          | None -> []
        in
        (match text', matches with
         | Some text_s, (m1 :: _ as ms) ->
             let text_len, slice, window, ends_with =
               if Fz.native_utf8_strings then
                 let len = Unicode.js_length text_s in
                 len, U16.sub_string_utf8 text_s len, snippet_window_utf8 text_s len,
                 U16.ends_with_utf8 text_s
               else
                 let units = U16.of_string text_s in
                 U16.length units, U16.sub_string units, snippet_window units, U16.ends_with units
             in
             let prefix = slice 0 (min snippet_prefix_length text_len) in
             let merged_window_len =
               max 0 (max_snippet_length - snippet_prefix_length - Array.length ellipsis_u)
             in
             let split_window_len =
               max 0
                 ((max_snippet_length - snippet_prefix_length - (2 * Array.length ellipsis_u))
                  / 2)
             in
             let match_terms = List.map (fun m -> m.term) ms in
             let m2 = match ms with _ :: m2 :: _ -> Some m2 | _ -> None in
             let use_window =
               text_len > max_snippet_length
               && (match m2 with Some m -> m.mend | None -> m1.mend) >= max_snippet_length
             in
             let close =
               match m2 with
               | Some m -> m.mend - m1.idx <= snippet_merge_distance
               | None -> false
             in
             let use_merge = match m2 with None -> true | Some _ -> close in
             let term2 = match m2 with Some m -> [ m.term ] | None -> [] in
             let result =
               if not use_window then highlight_terms text_s terms max_snippet_length
               else if use_merge then
                 let snip = window m1.idx m1.len merged_window_len in
                 prefix ^ snippet_ellipsis
                 ^ highlight_terms snip match_terms merged_window_len
               else begin
                 let prefix_len = U16.length (U16.of_string prefix) in
                 let prefix_full_hit = m1.idx < prefix_len && m1.mend <= prefix_len in
                 let cross_prefix_hit = m1.idx < prefix_len && m1.mend > prefix_len in
                 if prefix_full_hit then
                   let snip2 =
                     match m2 with
                     | Some m -> window m.idx m.len split_window_len
                     | None -> ""
                   in
                   let hp =
                     highlight_terms prefix [ m1.term ] snippet_prefix_length
                   in
                   hp ^ snippet_ellipsis ^ highlight_terms snip2 term2 split_window_len
                 else if cross_prefix_hit then
                   let prefix_for_split =
                     slice 0 (min m1.mend text_len)
                   in
                   let cross_window_len =
                     max 0
                       (max_snippet_length
                        - U16.length (U16.of_string prefix_for_split)
                        - Array.length ellipsis_u)
                   in
                   let snip2 =
                     match m2 with
                     | Some m -> window m.idx m.len cross_window_len
                     | None -> ""
                   in
                   let hp =
                     highlight_terms prefix_for_split [ m1.term ]
                       (U16.length (U16.of_string prefix_for_split))
                   in
                   hp ^ snippet_ellipsis ^ highlight_terms snip2 term2 cross_window_len
                 else
                   let snip1 = window m1.idx m1.len split_window_len in
                   let snip2 =
                     match m2 with
                     | Some m -> window m.idx m.len split_window_len
                     | None -> ""
                   in
                   prefix ^ snippet_ellipsis
                   ^ highlight_terms snip1 [ m1.term ] split_window_len
                   ^ snippet_ellipsis
                   ^ highlight_terms snip2 term2 split_window_len
               end
             in
             if (not (String.length result >= 3
                      && String.sub result (String.length result - 3) 3 = "..."))
                && not (keep_result_tail result ends_with)
             then Some (result ^ "...")
             else Some result
         | _ -> base)

(* ---- fts match input ---- *)

let fts_literal (match_input : string) : string =
  "\"" ^ (let n = String.length match_input in
          let b = Buffer.create n in
          String.iter (fun c -> if c = '"' then Buffer.add_string b "\"\"" else Buffer.add_char b c) match_input;
          Buffer.contents b) ^ "\""

let fts_phrase_input match_input = fts_literal match_input ^ "*"

let search_index_normalize content =
  Fz.search_normalize ~lower_case:false true content

let fts_literal_search_input q =
  fts_phrase_input (search_index_normalize q)

let dangling_bool_re = Regexp.compile "(^|\\s)(AND|OR|NOT)\\s*$"
let whitespace_re = Regexp.compile "\\s"
let dangling_boolean_operator (s : string) = Regexp.test dangling_bool_re s
let non_word_re = Regexp.compile "[^\\w\\s]"

let str_replace_literal src ~pattern ~replacement =
  let n = String.length src and m = String.length pattern in
  let b = Buffer.create n in
  let rec go i =
    if i + m <= n && String.sub src i m = pattern then begin
      Buffer.add_string b replacement; go (i + m)
    end else if i < n then begin
      Buffer.add_char b src.[i]; go (i + 1)
    end
  in
  go 0; Buffer.contents b

let get_match_input (q : string) : string =
  let match_input =
    q
    |> fun s -> str_replace_literal s ~pattern:" and " ~replacement:" AND "
    |> fun s -> str_replace_literal s ~pattern:" & " ~replacement:" AND "
    |> fun s -> str_replace_literal s ~pattern:" or " ~replacement:" OR "
    |> fun s -> str_replace_literal s ~pattern:" | " ~replacement:" OR "
    |> fun s -> str_replace_literal s ~pattern:" not " ~replacement:" NOT "
  in
  if dangling_boolean_operator match_input then fts_phrase_input match_input
  else if
    Regexp.test non_word_re q
    && (Ns_util.str_contains match_input "\""
        || not (List.exists (Ns_util.str_contains match_input) [ "AND"; "OR"; "NOT" ])
        || Ns_util.str_contains q "/")
  then fts_phrase_input match_input
  else if
    (* multi-word plain queries must be a single phrase: the trigram
       tokenizer drops tokens shorter than 3 characters, so a bare
       `page 15` silently degrades to the first word's trigrams and a
       2-char token like `15` vanishes entirely. Phrase matching keeps
       the intended full-string substring semantics (unlinked-reference
       detection depends on it); non-adjacent multi-word matches still
       surface through the fuzzy fallback, which is only skipped when
       the phrase produced hits. *)
    Regexp.test whitespace_re match_input
    && not (List.exists (Ns_util.str_contains match_input) [ "AND"; "OR"; "NOT" ])
  then fts_phrase_input match_input
  else if q <> match_input then
    str_replace_literal match_input ~pattern:"," ~replacement:""
  else match_input

(* ---- result record ---- *)

type result =
  { id : string
  ; page : string option
  ; title : string option
  ; snippet : string option
  ; keyword_score : float option
  ; vector_score : float option
  ; vector_title : string option
  ; rrf_score : float option (* cljs :rrf-score — set by reciprocal-rank-fusion *)
  ; block : Ev.node option  (* cljs ::block key *)
  ; combined_score : float
  }

(* cljs search-blocks option map. *)
type search_opts =
  { opt_limit : int
  ; opt_search_limit : int option
  ; opt_page : string option
  ; opt_enable_snippet : bool
  ; opt_dev : bool
  ; opt_code_only : bool
  ; opt_node_class_ids : entity_id list option
  ; opt_node_picker : bool
  ; opt_page_ref : bool
  ; opt_page_only : bool
  ; opt_built_in : bool
  ; opt_exact_built_in_properties : bool
  ; opt_library_page_search : bool
  ; opt_include_breadcrumb : bool
  ; opt_include_matched_count : bool
  ; opt_enable_semantic_search : bool
  ; opt_remove_accents : bool
  ; opt_query_embedding : float array option
  }

let default_opts =
  { opt_limit = 100; opt_search_limit = None; opt_page = None
  ; opt_enable_snippet = true; opt_dev = false; opt_code_only = false
  ; opt_node_class_ids = None; opt_node_picker = false; opt_page_ref = false
  ; opt_page_only = false; opt_built_in = false; opt_exact_built_in_properties = false
  ; opt_library_page_search = false; opt_include_breadcrumb = false
  ; opt_include_matched_count = false; opt_enable_semantic_search = false
  ; opt_remove_accents = true
  ; opt_query_embedding = None }

let result_of_row ~(id : string) ?page ?title ?snippet ?keyword_score
    ?vector_score ?vector_title ?rrf_score ?block ?(combined_score = 0.) () =
  { id; page; title; snippet; keyword_score; vector_score; vector_title; rrf_score
  ; block; combined_score }

let bind_text = function Sqlite.Text s -> s | _ -> ""
let bind_text_opt = function Sqlite.Text s -> Some s | _ -> None

(* ---- build-search-bind / search-blocks-aux ---- *)

let build_search_bind ?(match_input = get_match_input) q input page limit
    use_namespace_last_part : Sqlite.bind array =
  let namespace = use_namespace_last_part && Ns_util.namespace_page (Some q) in
  let last_part =
    if namespace then
      Some (match_input (Ns_util.get_last_part q))
    else None
  in
  let t s = Sqlite.Text s in
  match namespace, page, last_part with
  | true, Some p, Some lp -> [| t p; t input; t lp; Sqlite.Integer (Int64.of_int limit) |]
  | _, Some p, _ -> [| t p; t input; Sqlite.Integer (Int64.of_int limit) |]
  | true, None, Some lp -> [| t input; t lp; Sqlite.Integer (Int64.of_int limit) |]
  | _ -> [| t input; Sqlite.Integer (Int64.of_int limit) |]

let score_index_row normalized_qu row title =
  let normalized_title =
    match row with
    | [| _; _; _; Sqlite.Text cached |]
    | [| _; _; _; _; Sqlite.Text cached |] -> cached
    | _ -> Fz.normalize_for_score title
  in
  Fz.score_normalized_units normalized_qu normalized_title

let search_blocks_aux ?(use_namespace_last_part = false) (db : Sqlite.db) ~sql ~q
    ~input ~page ~limit : result list =
  let rows_of ~match_input input =
    let bind =
      build_search_bind ~match_input q input page limit use_namespace_last_part
    in
    Sqlite.query db ~sql ~bind
  in
  let results_of rows =
    let normalized_qu = Fz.utf16_units (Fz.normalize_for_score q) in
    List.filter_map
      (fun row ->
         if Array.length row >= 3 then
           let id = row.(0) and page = row.(1) and title = row.(2) in
           match bind_text_opt title with
           | Some t ->
               let score = score_index_row normalized_qu row t in
               Some
                 (result_of_row ~id:(bind_text id) ?page:(bind_text_opt page)
                    ~title:t ~keyword_score:score ())
           | None -> None
         else None)
      rows
  in
  let rows =
    try
      match input with
      | `Like pattern -> rows_of ~match_input:get_match_input pattern
      | `Match ->
          (try rows_of ~match_input:get_match_input (get_match_input q)
           with Sqlite.Sqlite_error message
             when Ns_util.str_contains message "fts5: syntax error"
                  || Ns_util.str_contains message "unterminated string"
                  || Ns_util.str_contains message "unknown special query:"
                  || Ns_util.str_contains message "no such column:" ->
             rows_of ~match_input:fts_literal_search_input (fts_literal_search_input q))
    with Sqlite.Sqlite_error _ as exn ->
      Worker_log.error "Search blocks failed" [ "error", Printexc.to_string exn ];
      []
  in
  results_of rows

(* ---- fuzzy ---- *)

let fuzzy_search_candidate_multiplier = 4
let fuzzy_search_min_candidate_limit = 40
let fuzzy_search_max_candidate_limit = 400

let fuzzy_candidate_limit limit =
  min fuzzy_search_max_candidate_limit
    (max fuzzy_search_min_candidate_limit (fuzzy_search_candidate_multiplier * limit))

(* SQLite trigrams count Unicode scalars. Keep UTF-16 pairs together on
   both native and Melange, independently of the UTF-16 scoring rules. *)
let low_surrogate u = u >= 0xDC00 && u <= 0xDFFF

let has_trigram s =
  Array.fold_left (fun n u -> if low_surrogate u then n else n + 1)
    0 (U16.of_string s) >= 3

let like_escape ?(fuzzy = false) s =
  let wildcard = Char.code '%' and escape = Char.code '\\' in
  let prepend u rest =
    let escaped =
      if u = wildcard || u = Char.code '_' || u = escape then escape :: u :: rest
      else u :: rest
    in
    if fuzzy && not (low_surrogate u) then wildcard :: escaped else escaped
  in
  Array.fold_right prepend (U16.of_string s) (if fuzzy then [ wildcard ] else [])
  |> Array.of_list |> U16.to_string

let fuzzy_like_pattern q = like_escape ~fuzzy:true q

let exec_rows (db : Sqlite.db) ~sql ~bind = Sqlite.query db ~sql ~bind

let fuzzy_block_rows_to_results (q : string) (rows : Sqlite.row list) : result list =
  let normalized_qu = Fz.utf16_units (Fz.normalize_for_score q) in
  let scored =
    List.filter_map
      (fun row ->
         if Array.length row >= 3 then
           let id = row.(0) and page = row.(1) and title = row.(2) in
           match bind_text_opt title with
           | Some t ->
               let score = score_index_row normalized_qu row t in
               if score > 0. then
                 Some
                   (result_of_row ~id:(bind_text id) ?page:(bind_text_opt page)
                      ~title:t ~keyword_score:score ())
               else None
           | None -> None
         else None)
      rows
  in
  List.stable_sort
    (fun a b ->
      let ka = (a.id <> Option.value a.page ~default:"") in
      let kb = (b.id <> Option.value b.page ~default:"") in
      if ka <> kb then compare ka kb
      else compare (Option.value b.keyword_score ~default:0.)
             (Option.value a.keyword_score ~default:0.))
    scored

let ws_re = Regexp.compile "\\s"

let multi_term_query (q : string) : bool =
  Regexp.test (Regexp.compile "\\S\\s+\\S") q

let tag_title_query (q : string) : string option =
  if String.length q > 0 && q.[0] = '#' && not (Regexp.test ws_re q) then
    let rest = String.sub q 1 (String.length q - 1) in
    if rest = "" then None else Some rest
  else None

let exact_title_query (q : string) : bool = not (Regexp.test ws_re q)

let search_blocks_exact_title_aux (db : Sqlite.db) ~q ~page ~limit : result list =
  try
    let sql =
      "select id, page, title, fuzzy_title from blocks where "
      ^ (if page <> None then "page = ? and " else "")
      ^ "title = ? COLLATE NOCASE limit ?"
    in
    let bind =
      match page with
      | Some p -> [| Sqlite.Text p; Sqlite.Text q; Sqlite.Integer (Int64.of_int limit) |]
      | None -> [| Sqlite.Text q; Sqlite.Integer (Int64.of_int limit) |]
    in
    fuzzy_block_rows_to_results q (exec_rows db ~sql ~bind)
  with exn ->
    Worker_log.error "Exact title search blocks failed"
      [ ("error", Printexc.to_string exn) ];
    []

let search_blocks_fuzzy_aux (db : Sqlite.db) ~(q : string) ~page ~limit : result list =
  let q' = Fz.clean_str (Fz.search_normalize true q) in
  let q' =
    if String.length q' > 0 && q'.[0] = '#' then String.sub q' 1 (String.length q' - 1)
    else q'
  in
  if is_blank q' then []
  else
    try
      let candidate_limit = fuzzy_candidate_limit limit in
      let pattern = fuzzy_like_pattern q' in
      let rows =
        match page with
        | Some p ->
            exec_rows db
              ~sql:"select id, page, title, fuzzy_title from blocks where page = ? and lower(title) like ? escape '\\' limit ?"
              ~bind:[| Sqlite.Text p; Sqlite.Text pattern
                     ; Sqlite.Integer (Int64.of_int candidate_limit) |]
        | None ->
            let page_blocks =
              exec_rows db
                ~sql:"select id, page, title, fuzzy_title from blocks where id = page and lower(title) like ? escape '\\' limit ?"
                ~bind:[| Sqlite.Text pattern; Sqlite.Integer (Int64.of_int candidate_limit) |]
            in
            let page_ids =
              List.fold_left
                (fun s row -> match row with
                   | [| Sqlite.Text id; _; _; _ |] -> id :: s
                   | _ -> s)
                [] page_blocks
            in
            let remaining = candidate_limit - List.length page_blocks in
            if remaining > 0 then
              let block_candidates =
                exec_rows db
                  ~sql:"select id, page, title, fuzzy_title from blocks where lower(title) like ? escape '\\' limit ?"
                  ~bind:[| Sqlite.Text pattern
                         ; Sqlite.Integer
                             (Int64.of_int (remaining + List.length page_blocks)) |]
                |> List.filter (fun row ->
                       match row with
                       | [| Sqlite.Text id; _; _; _ |] -> not (List.mem id page_ids)
                       | _ -> false)
              in
              let rec take n = function
                | [] -> []
                | _ when n <= 0 -> []
                | x :: tl -> x :: take (n - 1) tl
              in
              page_blocks @ take remaining block_candidates
            else page_blocks
      in
      fuzzy_block_rows_to_results q' rows
    with exn ->
      Worker_log.error "Fuzzy search blocks failed"
        [ ("error", Printexc.to_string exn) ];
      []

(* ---- entity predicates ---- *)

let hidden_search_node (n : Ev.node) : bool =
  if Ev.is_property n then
    (match Ev.value n "logseq.property/deleted-at" with Some _ -> true | None -> false)
    || (Ev.built_in n && Ev.private_built_in_page n)
  else Ev.hidden n

let hidden_entity (n : Ev.node) : bool =
  hidden_search_node n
  ||
  (match Ev.ref_node n "block/page" with
   | Some page ->
       Ev.hidden page
       && Ev.title page <> Some "Quick add"
   | None -> false)

let page_or_object (n : Ev.node) : bool =
  (Ev.is_page n || Ev.object_ n) && not (hidden_entity n)

let sanitize (content : string) : string = search_index_normalize content

(* Use trigrams where SQLite folding agrees with the reference predicate.
   For short or cased Unicode queries, LIKE only folds ASCII. Search the
   pre-normalized title instead and verify candidates against the live DB. *)
let substring_block_exists (db : Sqlite.db) (q : string) ~limit ~matches =
  let indexed_q = Unicode.lowercase (sanitize q) in
  let units = U16.of_string indexed_q in
  let incompatible_unicode_case =
    let rec loop i =
      if i >= Array.length units then false
      else
        let width =
          if i + 1 < Array.length units && low_surrogate units.(i + 1) then 2 else 1
        in
        let scalar = U16.sub_string units i width in
        (* U+0307 is the combining mark produced by lowercasing U+0130. *)
        let non_ascii_cased =
          (width = 2 || units.(i) >= 0x80)
          && Unicode.uppercase scalar <> Unicode.lowercase scalar
        in
        if units.(i) = 0x0307 || non_ascii_cased then true else loop (i + width)
    in
    loop 0
  in
  if is_blank indexed_q || limit <= 0 then false
  else
    let sql, query =
      if not incompatible_unicode_case && has_trigram indexed_q then
        "SELECT blocks_fts.rowid, b.id FROM blocks_fts JOIN blocks b ON b.rowid = blocks_fts.rowid
         WHERE blocks_fts MATCH ? AND blocks_fts.rowid > ? ORDER BY blocks_fts.rowid LIMIT ?",
        "title:" ^ fts_literal indexed_q
      else
        match Fz.normalize_for_score indexed_q with
        | "" -> "SELECT rowid, id FROM blocks WHERE instr(title, ?) AND rowid > ? ORDER BY rowid LIMIT ?", indexed_q
        | key -> "SELECT rowid, id FROM blocks WHERE instr(fuzzy_title, ?) AND rowid > ? ORDER BY rowid LIMIT ?", key
    in
    let rec page after =
      let rows = exec_rows db ~sql
        ~bind:[| Sqlite.Text query; Sqlite.Integer after; Sqlite.Integer (Int64.of_int limit) |] in
      let rec visit remaining = function
        | [] -> false
        | [| Sqlite.Integer rowid; Sqlite.Text uuid |] :: rest ->
            if matches ~uuid then true
            else if remaining = 1 then page rowid
            else visit (remaining - 1) rest
        | _ -> failwith "Invalid substring search result"
      in
      visit limit rows
    in
    page 0L

(* ---- recur-replace-uuid-in-block-title on nodes ----
   Same as Db_content but operates on Entity_view nodes and accepts the
   (possibly overridden) title — cljs assocs :block/title before calling. *)

let id_or_tag_ref_re =
  Regexp.compile
    "(#?)\\[\\[([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\\]\\]"

let title_ref_replacement id_to_title ~match_ ~groups ~offset:_ ~input:_ =
  (* spec regexp groups: groups.(0) is the whole match, captures start at 1 *)
  let hash_prefix = match groups.(1) with Some s -> s | None -> "" in
  let id = match groups.(2) with Some s -> s | None -> "" in
  match List.assoc_opt (Unicode.lowercase id) id_to_title with
  | Some ref_title ->
      if hash_prefix = "#" && not (String.contains ref_title ' ') then
        "#" ^ ref_title
      else if Sys.backend_type = Other "Melange" then
        (* Melange concatenates JS strings directly but copies Bytes through a numeric array. *)
        hash_prefix ^ "[[" ^ ref_title ^ "]]"
      else begin
        let prefix = if hash_prefix = "#" then "#[[" else "[[" in
        let prefix_len = String.length prefix and title_len = String.length ref_title in
        let out = Bytes.create (prefix_len + title_len + 2) in
        Bytes.blit_string prefix 0 out 0 prefix_len;
        Bytes.blit_string ref_title 0 out prefix_len title_len;
        Bytes.blit_string "]]" 0 out (prefix_len + title_len) 2;
        Bytes.unsafe_to_string out
      end
  | None -> match_

let replace_title_refs_once content id_to_title =
  Regexp.replace_all id_or_tag_ref_re ~f:(title_ref_replacement id_to_title) content

let node_ref_title_entry ~replace_block_refs (r : Ev.node) =
  match Ev.uuid r, Ev.title r with
  | Some u, Some t when replace_block_refs || Ev.is_page r ->
      Some (Unicode.lowercase u, t)
  | _ -> None

(* title-embedded [[uuid]] refs resolve directly from the db — they are
   not covered by :block/refs. Pulled nodes skip (no db access; callers
   resolve to the entity first). *)
let node_title_ref_nodes (ent : Ev.node) : Ev.node list =
  match ent, Ev.title ent with
  | Ev.Batch (db, _, _, read), Some t ->
      List.filter_map
        (fun u ->
          Option.bind (find_datom db Avet ~a:"block/uuid" ~v:(Uuid u) ())
            (fun (d : datom) -> read d.e))
        (Db_content.get_matched_ids t)
  | Ev.E { db; _ }, Some t ->
      List.filter_map
        (fun u ->
          match Datascript.entity db (Lookup_ref ("block/uuid", Uuid u))
          with
          | Some re -> Some (Ev.of_entity re)
          | None -> None)
        (Db_content.get_matched_ids t)
  | _ -> []

let node_block_ref_id_to_title (ent : Ev.node) max_depth replace_block_refs =
  let seen = Hashtbl.create 64 in
  let rec loop frontier acc_rev depth =
    if depth >= max_depth || frontier = [] then List.rev acc_rev
    else begin
      let new_refs =
        List.filter
          (fun n ->
             match Ev.uuid n with
             | Some u -> not (Hashtbl.mem seen (Unicode.lowercase u))
             | None -> false)
          frontier
      in
      List.iter
        (fun n ->
           match Ev.uuid n with
           | Some u -> Hashtbl.replace seen (Unicode.lowercase u) ()
           | None -> ())
        new_refs;
      let acc_rev =
        List.fold_left
          (fun a x -> x :: a)
          acc_rev
          (List.filter_map (node_ref_title_entry ~replace_block_refs) new_refs)
      in
      let next =
        List.concat_map
          (fun n -> Ev.ref_nodes n "block/refs" @ node_title_ref_nodes n)
          new_refs
      in
      loop next acc_rev (depth + 1)
    end
  in
  loop (Ev.ref_nodes ent "block/refs" @ node_title_ref_nodes ent) [] 0

let recur_replace_title ?(max_depth = 10) ?(replace_block_refs = true)
    (block : Ev.node) (title : string) : string =
  if not (Regexp.test id_or_tag_ref_re title) then title
  else
    let id_to_title =
      node_block_ref_id_to_title block max_depth replace_block_refs
    in
    let rec loop result depth =
      if depth >= max_depth || not (Regexp.test id_or_tag_ref_re result) then result
      else begin
        let next = replace_title_refs_once result id_to_title in
        if next = result then result else loop next (depth + 1)
      end
    in
    loop title 0

let recur_replace_uuid_in_block_title ?max_depth ?replace_block_refs
    (block : Ev.node) : string option =
  match Ev.title block with
  | Some t -> Some (recur_replace_title ?max_depth ?replace_block_refs block t)
  | None -> None

(* ---- block->index ---- *)

let block_search_title (block : Ev.node) : string option =
  let title = Ev.get_title_with_parents block in
  let title =
    match title with
    | Some t -> Some (recur_replace_title block t)
    | None -> None
  in
  let title =
    match title, Ev.is_journal block, Ev.int_value block "block/journal-day" with
    | Some t, true, Some day -> Some (t ^ " " ^ string_of_int day)
    | _ -> title
  in
  match title with
  | Some t when page_or_object block ->
      let aliases =
        List.filter_map Ev.title (Ev.ref_nodes block "block/alias")
      in
      let all =
        List.fold_left
          (fun acc s -> if is_blank s || List.mem s acc then acc else acc @ [ s ])
          [] (t :: aliases)
      in
      Some (String.concat " " all)
  | other -> other

let block_result_title (block : Ev.node) : string option =
  recur_replace_uuid_in_block_title block

(* alias payload: (uuid, title option) — cljs select-keys keeps the
   map even when :block/title is absent. *)
let matched_alias (q : string) (block : Ev.node) : (string * string option) option =
  if is_blank q then None
  else
    let q' = Unicode.lowercase q in
    (match
       Ev.ref_nodes block "block/alias"
       |> List.find_opt (fun a ->
              match Ev.title a with
              | Some t -> Ns_util.str_contains (Unicode.lowercase t) q'
              | None -> false)
     with
     | Some a ->
         (match Ev.uuid a with
          | Some u -> Some (u, Ev.title a)
          | None -> None)
     | None -> None)

let navigation_names block =
  if not (Ev.is_page block) then []
  else match Ev.string_value block "block/name" with
    | None -> []
    | Some name -> name :: List.filter_map Ev.title (Ev.ref_nodes block "block/alias")

let backfill_fuzzy_titles db ~after ~last =
  let rows =
    Sqlite.query db
      ~sql:"SELECT rowid, title FROM blocks WHERE rowid > ? AND rowid <= ? AND fuzzy_title IS NULL"
      ~bind:[| Sqlite.Integer after; Sqlite.Integer last |]
  in
  Sqlite.transaction db (fun () ->
      List.iter
        (function
          | [| Sqlite.Integer rowid; Sqlite.Text title |] ->
              Sqlite.exec db
                ~sql:"UPDATE blocks SET fuzzy_title = ? WHERE rowid = ? AND fuzzy_title IS NULL"
                ~bind:[| Sqlite.Text (Fz.normalize_for_score title); Sqlite.Integer rowid |]
          | _ -> ())
        rows)

let backfill_navigation db graph_db ~after ~last =
  let rows = Sqlite.query db
      ~sql:"SELECT id FROM blocks WHERE rowid > ? AND rowid <= ? AND id = page"
      ~bind:[| Sqlite.Integer after; Sqlite.Integer last |] in
  Sqlite.transaction db (fun () ->
      List.iter (function
        | [| Sqlite.Text id |] ->
            Option.iter (fun e -> insert_names db id (navigation_names (Ev.of_entity e)))
              (Datascript.entity graph_db (Lookup_ref ("block/uuid", Uuid id)))
        | _ -> ()) rows)

let block_to_index ?(include_vector_title = false) (block : Ev.node) : index_item option =
  let uuid = Ev.uuid block in
  let title_raw = Ev.title block in
  if Ev.closed_value block
     || (match title_raw with Some t when Fz.utf16_length t > 10000 -> true | _ -> false)
     || is_blank_opt title_raw
  then None
  else
    try
      let title = block_search_title block in
      match uuid with
      | Some u ->
          let page_uuid =
            match Ev.ref_node block "block/page" with
            | Some p -> (match Ev.uuid p with Some pu -> pu | None -> u)
            | None -> u
          in
          Some
            (mk_index_item ~id:u ~page:page_uuid ~names:(navigation_names block)
               ~title:(sanitize (Option.value title ~default:""))
               ?vector_title:(if include_vector_title then title else None)
               ())
      | None -> None
    with exn ->
      Worker_log.error "Error: failed to run block->index on block"
        [ ("db/id", string_of_int (Option.value (Ev.db_id block) ~default:(-1)))
        ; ("error", Printexc.to_string exn) ];
      None

(* ---- pull search-result blocks ---- *)

let search_result_pull_selector =
  "[:db/id :block/uuid :block/title {:block/page [:block/uuid :block/name :block/title]} {:block/parent [:db/id :block/uuid :block/title :logseq.property/built-in? :logseq.property/hide? :logseq.property/deleted-at]} {:block/tags [:db/id :db/ident :block/title :logseq.property/icon]} {:block/alias [:block/uuid :block/title]} {:block/_alias [:block/uuid :block/title]} :logseq.property/icon :logseq.property.node/display-type :logseq.property/hide? :logseq.property/deleted-at :logseq.property/built-in? :logseq.property/public?]"

let pull_search_result_blocks (db : db) (results : result list) :
    (string, Ev.node) Hashtbl.t =
  let lookup_refs =
    List.map (fun r -> Lookup_ref ("block/uuid", Uuid r.id)) results
  in
  let tbl = Hashtbl.create (max 7 (List.length lookup_refs)) in
  (match lookup_refs with
   | [] -> ()
   | refs ->
       List.iter
         (fun p ->
            match p with
            | Some pe ->
                (match
                   List.assoc_opt (Keyword "block/uuid") pe.pulled_attrs
                 with
                 | Some (Pulled_scalar (Uuid u)) ->
                     Hashtbl.replace tbl u (Ev.of_pulled pe)
                 | _ -> ())
            | None -> ())
         (Ds_timed.pull_many_string ~caller:__FUNCTION__ db search_result_pull_selector refs));
  tbl

(* ---- merge / unique / RRF ---- *)

let merge_search_result (l : result) (r : result) : result =
  (* cljs (merge left right {...}) — right wins for plain keys *)
  let pick a b = match b with Some _ -> b | None -> a in
  let merge_score a b =
    match a, b with
    | Some x, Some y -> Some (max x y)
    | _, Some y -> Some y
    | x, None -> x
  in
  { id = r.id
  ; page = pick l.page r.page
  ; title = pick l.title r.title
  ; snippet = pick l.snippet r.snippet
  ; keyword_score = merge_score l.keyword_score r.keyword_score
  ; vector_score = merge_score l.vector_score r.vector_score
  ; vector_title = pick l.vector_title r.vector_title
  ; rrf_score = pick l.rrf_score r.rrf_score
  ; block = pick l.block r.block
  ; combined_score = max l.combined_score r.combined_score
  }

let unique_search_results (results : result list) : result list =
  let order = ref [] in
  let by_id = Hashtbl.create 17 in
  List.iter
    (fun r ->
       if not (Hashtbl.mem by_id r.id) then order := r.id :: !order;
       (match Hashtbl.find_opt by_id r.id with
        | Some prev -> Hashtbl.replace by_id r.id (merge_search_result prev r)
        | None -> Hashtbl.replace by_id r.id r))
    results;
  List.filter_map
    (fun id -> Hashtbl.find_opt by_id id)
    (List.rev !order)

let rrf_score_by_id (result_lists : result list list) (weights : float list) :
    (string, float) Hashtbl.t =
  let scores = Hashtbl.create 17 in
  List.iteri
    (fun li results ->
       let weight = match List.nth_opt weights li with Some w -> w | None -> 1.0 in
       List.iteri
         (fun rank r ->
            let cur = Option.value (Hashtbl.find_opt scores r.id) ~default:0. in
            Hashtbl.replace scores r.id
              (cur +. (weight /. (rrf_k +. float_of_int rank +. 1.))))
         (unique_search_results results))
    result_lists;
  scores

let reciprocal_rank_fusion ?(weights = []) (result_lists : result list list) : result list =
  let tbl : (string, result * float * int) Hashtbl.t = Hashtbl.create 17 in
  List.iteri
    (fun li results ->
       let weight = match List.nth_opt weights li with Some w -> w | None -> 1.0 in
       List.iteri
         (fun rank r ->
            let cur = Hashtbl.find_opt tbl r.id in
            let res, score, top_rank =
              match cur with
              | Some (res, s, tr) -> (res, s, tr)
              | None -> (r, 0., max_int)
            in
            Hashtbl.replace tbl r.id
              (res, score +. (weight /. (rrf_k +. float_of_int rank +. 1.)),
               min top_rank rank))
         results)
    result_lists;
  Hashtbl.fold (fun _ (res, score, tr) acc -> (res, score, tr) :: acc) tbl []
  |> List.stable_sort (fun (r1, s1, t1) (r2, s2, t2) ->
         if s1 <> s2 then compare s2 s1
         else if t1 <> t2 then compare t1 t2
         else compare r1.id r2.id)
  |> List.map (fun (res, score, _) -> { res with rrf_score = Some score })

let matched_term_set (text : string option) (terms : string list) : string list =
  match text with
  | Some t when not (is_blank t) ->
      select_matches (U16.of_string (Unicode.lowercase t)) terms
      |> List.map (fun m -> Unicode.lowercase m.term)
      |> List.sort_uniq compare
  | _ -> []

let vector_term_match_score (q : string) (r : result) (block : Ev.node) : float =
  if is_blank q || r.vector_score = None then 0.
  else begin
    let terms = query_to_terms q in
    let title_matches =
      matched_term_set
        (match r.title with Some t -> Some t | None -> Ev.title block)
        terms
    in
    let context_matches = matched_term_set r.vector_title terms in
    let score =
      List.mapi
        (fun idx term ->
           let term = Unicode.lowercase term in
           if List.mem term title_matches then
             if idx = 0 then primary_title_term_match_boost
             else title_term_match_boost
           else if List.mem term context_matches then context_term_match_boost
           else 0.)
        terms
      |> List.fold_left ( +. ) 0.
    in
    min max_vector_term_match_boost score
  end

(* ---- combine-results ---- *)

let normalize_title s = String.lowercase_ascii (String.trim s)

let combine_results ?(vector_results = []) ?(q = "") ?exact_built_in_title (db : db)
    (keyword_results : result list) : result list =
  let use_rrf = vector_results <> [] in
  let fused =
    if use_rrf then
      Some
        (rrf_score_by_id
           [ keyword_results; vector_results ]
           [ keyword_rrf_weight; vector_rrf_weight ])
    else None
  in
  let unique = unique_search_results (keyword_results @ vector_results) in
  let block_by_id = pull_search_result_blocks db unique in
  (* cljs (hidden-entity? nil) / (ldb/page? nil) are all false — a result
     whose block failed to pull keeps ::block nil and flows through. *)
  let merged =
    List.filter_map
      (fun r ->
         let block = Hashtbl.find_opt block_by_id r.id in
         (* Exclude partial Cmd+K hits before counting and limiting results. *)
         let hidden =
           match block, exact_built_in_title with
           | None, _ -> false
           | Some b, Some title when Ev.built_in b && Ev.is_property b ->
               hidden_entity b || Option.map normalize_title (Ev.title b) <> Some title
           | Some b, _ -> hidden_entity b
         in
         if hidden then None
         else begin
           let is_page = match block with Some b -> Ev.is_page b | None -> false in
           let keyword_score =
             (match r.keyword_score with Some s -> s | None -> 0.)
             +. (if is_page then 2. else 0.)
           in
           let vector_score = Option.value r.vector_score ~default:0. in
           let base_score =
             match fused with
             | Some m -> Option.value (Hashtbl.find_opt m r.id) ~default:0.
             | None -> keyword_score
           in
           let vector_match =
             match block with
             | Some b when use_rrf -> vector_term_match_score q r b
             | _ -> 0.
           in
           let combined =
             base_score
             +. vector_match
             +. source_score_tie_break_weight *. (keyword_score +. vector_score)
             +. if use_rrf then 0.
                else if is_page then 0.02
                else (match block with
                      | Some b when Ev.value b "block/tags" <> None -> 0.01
                      | _ -> 0.)
           in
           Some
             { r with
               block
             ; title =
                 (match r.title with
                  | Some t -> Some t
                  | None -> (match block with Some b -> Ev.title b | None -> None))
             ; combined_score = combined
             ; keyword_score = Some keyword_score
             }
         end)
      unique
  in
  List.stable_sort
    (fun a b -> compare b.combined_score a.combined_score)
    merged

(* ---- include-search-block? / result conversion ---- *)

let code_block (code_class : entity option) (block : Ev.node) : bool =
  (not (Ev.is_page block))
  && ((match Ev.keyword_value block "logseq.property.node/display-type" with
       | Some "code" -> true
       | _ -> false)
      || (match code_class with
          | Some cc -> Ev.class_instance (Ev.of_entity cc) block
          | None -> false))

let include_search_block ~(conn : conn) (block : Ev.node)
    ~(code_class : entity option)
    ~(library_page_search : bool) ~(page_only : bool) ~(dev : bool)
    ~(built_in : bool) ~(code_only : bool) : bool =
  (not
     ((library_page_search
       && (Ev.page_in_library (Datascript.db conn) block
           || not (Ev.internal_page block)))
      || (page_only && not (Ev.is_page block))))
  && (if dev then true
      else if built_in then
        (not (Ev.built_in block))
        || (not (Ev.private_built_in_page block))
        || Ev.is_class block
      else not (Ev.built_in block))
  && ((not code_only) || code_block code_class block)

let distinct_by (f : 'a -> string) (xs : 'a list) : 'a list =
  let seen = Hashtbl.create 17 in
  List.filter
    (fun x ->
       let k = f x in
       if Hashtbl.mem seen k then false else (Hashtbl.replace seen k (); true))
    xs

type block_result = (string * value) list

let search_result_to_block_result ~(conn : conn) ~(q : string)
    ~(code_class : entity option) ~opts
    (r : result) : block_result option =
  let db = Datascript.db conn in
  let block_id = r.id in
  let block =
    match r.block with
    | Some b -> Some b
    | None ->
        (match Datascript.entity db (Lookup_ref ("block/uuid", Uuid block_id)) with
         | Some e -> Some (Ev.of_entity e)
         | None -> None)
  in
  match block with
  | None -> None
  | Some block ->
      if
        not
          (include_search_block ~conn block ~code_class
             ~library_page_search:opts.opt_library_page_search
             ~page_only:opts.opt_page_only ~dev:opts.opt_dev
             ~built_in:opts.opt_built_in ~code_only:opts.opt_code_only)
      then None
      else begin
        let alias_source =
          match List.nth_opt (Ev.ref_nodes block "block/_alias") 0 with
          | Some a ->
              (match Ev.uuid a with
               | Some u -> Some (u, Ev.title a)
               | None -> None)
          | None -> None
        in
        let alias_match = matched_alias q block in
        let page_or_obj = page_or_object block in
        (* pulled maps lack :block/refs, so ref titles resolve via entity *)
        let result_title_block =
          match block with
          | Ev.P _ ->
              (match Ev.title block with
               | Some t when Db_content.title_has_id_ref (Some t) -> (
                   match Ev.uuid block with
                   | Some u -> (
                       match
                         Datascript.entity db
                           (Lookup_ref ("block/uuid", Uuid u))
                       with
                       | Some e -> Ev.of_entity e
                       | None -> block)
                   | None -> block)
               | _ -> block)
          | _ -> block
        in
        let result_title = block_result_title result_title_block in
        let display_title =
          if opts.opt_enable_snippet then
            ensure_highlighted_snippet r.snippet result_title q
          else if page_or_obj then result_title
          else match r.snippet with Some s -> Some s | None -> result_title
        in
        let block_page =
          match Ev.ref_node block "block/page" with
          | Some p -> Ev.uuid p
          | None ->
              (match r.page with
               | Some p when Ldb.is_uuid_string p -> Some p
               | _ -> None)
        in
        let parent_id =
          match Ev.ref_node block "block/parent" with
          | Some p -> Ev.db_id p
          | None -> None
        in
        let tags =
          Ev.ref_nodes block "block/tags"
          |> List.map (fun t ->
                 [ Some ("db/id", Int64 (Int64.of_int (Option.value (Ev.db_id t) ~default:0)))
                 ; (match Ev.ident t with
                    | Some i -> Some ("db/ident", Keyword i)
                    | None -> None)
                 ; (match Ev.title t with
                    | Some s -> Some ("block/title", String s)
                    | None -> None)
                 ; (match Ev.value t "logseq.property/icon" with
                    | Some v -> Some ("logseq.property/icon", v)
                    | None -> None) ]
                 |> List.filter_map Fun.id)
          |> List.map (fun pairs ->
                 Map (List.map (fun (a, v) -> (Keyword a, v)) pairs))
        in
        let icon = Ev.value block "logseq.property/icon" in
        let alias = match alias_source with Some a -> Some a | None -> alias_match in
        let unique_title =
          Db_block_title.block_unique_title ~truncate:false
            ?alias:(match alias with Some (_, t) -> t | None -> None)
            ?display_title:display_title
            (Some db) block
        in
        let breadcrumb_ancestors =
          if opts.opt_include_breadcrumb then Bb.block_breadcrumb db block
          else []
        in
        let base =
          [ ("db/id", Int64 (Int64.of_int (Option.value (Ev.db_id block) ~default:0)))
          ; ("block/uuid",
             (match Ev.uuid block with Some u -> Uuid u | None -> String ""))
          ; ("block/title",
             (match display_title with Some s -> String s | None -> String ""))
          ; ("block.temp/original-title",
             (match Ev.title block with Some s -> String s | None -> Nil))
          ; ("block.temp/unique-title",
             (match unique_title with Some s -> String s | None -> Nil))
          ; ("page?", Bool (Ev.is_page block)) ]
        in
        Some
          (base
           @ (if opts.opt_page_ref then
                let target = match Ev.title block with
                  | Some title when Ev.is_page block &&
                      (match Ldb.pages_by_name db title with _ :: _ :: _ -> false | _ -> true) ->
                      String title
                  | _ -> Uuid (Option.get (Ev.uuid block)) in
                ["page-ref", target]
              else [])
           @ (if opts.opt_include_breadcrumb then
             [ ("block.temp/breadcrumb",
                List
                  (List.map
                     (fun crumbs ->
                        Map (List.map (fun (a, v) -> (Keyword a, v)) crumbs))
                     breadcrumb_ancestors))
             ; ( "block.temp/breadcrumb-ref-titles"
               , Map
                   (List.map
                      (fun (u, t) -> (Uuid u, String t))
                      (Bb.breadcrumb_ref_titles db ~nodes:[ block ]
                         ~crumbs:breadcrumb_ancestors)) ) ]
           else [])
        @ (match block_page with Some p -> [ ("block/page", Uuid p) ] | None -> [])
        @ (match parent_id with Some i -> [ ("block/parent", Int64 (Int64.of_int i)) ] | None -> [])
        @ (match tags with [] -> [] | ts -> [ ("block/tags", List ts) ])
        @ (if Ev.built_in block then [ ("logseq.property/built-in?", Bool true) ] else [])
        @ (match icon with Some v -> [ ("logseq.property/icon", v) ] | None -> [])
        @ (match alias with
           | Some (u, t) ->
               [ ("alias",
                  Map
                    ([ (Keyword "block/uuid", Uuid u) ]
                     @ (match t with
                        | Some t -> [ (Keyword "block/title", String t) ]
                        | None -> []))) ]
           | None -> []))
      end

let search_result_visible ~(conn : conn) ~(code_class : entity option) ~opts
    (r : result) : bool =
  let block =
    match r.block with
    | Some b -> Some b
    | None ->
        (match
           Datascript.entity (Datascript.db conn)
             (Lookup_ref ("block/uuid", Uuid r.id))
         with
         | Some e -> Some (Ev.of_entity e)
         | None -> None)
  in
  match block with
  | None -> false
  | Some b ->
      include_search_block ~conn b ~code_class
        ~library_page_search:opts.opt_library_page_search
        ~page_only:opts.opt_page_only ~dev:opts.opt_dev ~built_in:opts.opt_built_in
        ~code_only:opts.opt_code_only

(* ---- vector search ---- *)

let max_vector_search_results = 10
let min_vector_search_score = 0.5
let vector_upsert_batch_size = 1024

let vector_search_blocks (vector_index : Vector_index.index) ~(limit : int)
    ~(page : string option) ~(query_embedding : float array option) : result list =
  match query_embedding with
  | Some emb when Array.length emb > 0 ->
      let limit' = min max_vector_search_results limit in
      Vector_index.query vector_index ~embedding:emb ~limit:limit' ~page
      |> List.filter_map
           (fun (qr : Vector_index.query_result) ->
              if qr.vector_score > min_vector_search_score then
                Some
                  (result_of_row ~id:qr.id ?page:qr.page
                     ~vector_score:qr.vector_score ?vector_title:qr.vector_title
                     ())
              else None)
      |> List.filteri (fun i _ -> i < limit')
  | _ -> []

(* ---- upsert/delete/truncate vector ---- *)

let upsert_vector_blocks (vector_index : Vector_index.index)
    (blocks : index_item list) : unit =
  let docs =
    List.filter_map
      (fun it ->
         match it.item_embedding with
         | Some emb when Array.length emb > 0 ->
             Some
               { Vector_index.id = it.item_id
               ; page = it.item_page
               ; embedding = emb
               ; vector_title = it.item_vector_title
               }
         | _ -> None)
      blocks
  in
  if docs <> [] then begin
    let rec batches = function
      | [] -> []
      | xs ->
          let rec take n acc rest =
            if n = 0 then (List.rev acc, rest)
            else match rest with [] -> (List.rev acc, []) | x :: tl -> take (n - 1) (x :: acc) tl
          in
          let b, rest = take vector_upsert_batch_size [] xs in
          b :: batches rest
    in
    List.iter (fun b -> Vector_index.upsert vector_index b) (batches docs)
  end

let delete_vector_blocks (vector_index : Vector_index.index option) (ids : string list) =
  match vector_index with
  | Some i when ids <> [] -> Vector_index.delete i ids
  | _ -> ()

let truncate_vector_index (vector_index : Vector_index.index option) =
  match vector_index with Some i -> Vector_index.truncate i | None -> ()

(* ---- build index ---- *)

(* Datom-level mirror of hidden_entity for the index-build scan. On an
   E node each ref-attr read (block/tags, block/page, and the
   block/parent ancestor chain) materializes the full attr map of every
   ref target via materialize_ref_values — whole-entity maps per block
   per ancestor. The predicate only touches a handful of scalar flags
   and ref ids, so read them as constrained datoms instead. Keep this
   aligned with hidden_entity/hidden_search_node/Ev.hidden above. *)

let ref_ids_datom (db : db) (e : entity_id) (a : attr) : entity_id list =
  (* Ldb.ref_ids without ref-target materialization; drops dangling
     refs like entity_visible_attr_values. *)
  datoms db Eavt ~e ~a ()
  |> Seq.filter_map (fun (d : datom) ->
         match d.v with
         | Ref id -> Some id
         | Int64 i -> Datascript.Util.int64_to_int i
         | _ -> None)
  |> List.of_seq
  |> List.filter (fun id ->
         Option.is_some (Seq.uncons (datoms db Eavt ~e:id ())))

let truthy_datom (db : db) (e : entity_id) (a : attr) : bool =
  match find_datom db Eavt ~e ~a () with
  | Some d -> Ldb.truthy (Some d.v)
  | None -> false

(* Ev.hidden: own hide?/deleted-at or any block/parent ancestor's *)
let hidden_datom ?(include_hidden = false) (db : db) (e : entity_id) : bool =
  let flags id =
    (not include_hidden && truthy_datom db id "logseq.property/hide?")
    || truthy_datom db id "logseq.property/deleted-at"
  in
  let parent_of id =
    match ref_ids_datom db id "block/parent" with
    | p :: _ -> Some p
    | [] -> None
  in
  let rec hidden_parent (parent : entity_id option) (seen : entity_id list) : bool =
    match parent with
    | Some id when not (List.mem id seen) ->
        flags id || hidden_parent (parent_of id) (id :: seen)
    | _ -> false
  in
  flags e || hidden_parent (parent_of e) []

(* Ev.has_tag via block/tags ref ids *)
let has_tag_datom (db : db) (e : entity_id) (tag_ident : string) : bool =
  List.exists
    (fun tag ->
       match find_datom db Eavt ~e:tag ~a:"db/ident" () with
       | Some d -> d.v = Keyword tag_ident
       | None -> false)
    (ref_ids_datom db e "block/tags")

(* hidden_entity: is_property entities check deleted-at or private
   built-in (property: built-in? && not public?); others take the
   hidden walk; plus the block/page hidden-unless-"Quick add" rule. *)
let hidden_entity_datom ?(outline = false) (db : db) (e : entity_id) : bool =
  (if has_tag_datom db e "logseq.class/Property" then
     (* Outline searches also respect explicit hide flags on properties and ancestors. *)
     (outline && hidden_datom db e)
     || Option.is_some
       (find_datom db Eavt ~e ~a:"logseq.property/deleted-at" ())
     || (truthy_datom db e "logseq.property/built-in?"
         && not (truthy_datom db e "logseq.property/public?"))
   else hidden_datom db e)
  ||
  (match ref_ids_datom db e "block/page" with
   | page :: _ ->
       hidden_datom db page
       && (match find_datom db Eavt ~e:page ~a:"block/title" () with
            | Some d -> d.v <> String "Quick add"
            | None -> true)
   | [] -> false)

let block_candidates (db : db) =
  datoms db Avet ~a:"block/uuid" ()
  |> Seq.filter_map (fun (d : datom) ->
         match d.v with
         | Uuid _ -> Some d.e
         | _ -> None)

let index_batch db ~include_vector_title ids =
  let read = Ev.batch_reader db in
  List.filter_map
    (fun id ->
       match read id with
       | Some node when not (hidden_entity node) ->
           block_to_index ~include_vector_title node
       | _ -> None)
    ids

let get_all_block_ids db =
  block_candidates db
  |> Seq.filter (fun id -> not (hidden_entity_datom db id))
  |> List.of_seq

let get_all_blocks (db : db) : entity list =
  get_all_block_ids db |> List.filter_map (Ldb.ent_of_id db)

let build_blocks_indice ?(include_vector_title = false) (db : db) : index_item list =
  List.filter_map
    (fun e -> block_to_index ~include_vector_title (Ev.of_entity e))
    (get_all_blocks db)

(* ---- tx-report diff (get-affected-blocks / sync-search-indice) ---- *)

let page_descendants (page : entity) : entity list =
  (* BFS via Queue — appending to rest/result per node was O(n^2). *)
  let result = ref [] in
  let queue = Queue.create () in
  Queue.add page queue;
  while not (Queue.is_empty queue) do
    let p = Queue.pop queue in
    result := p :: !result;
    Ldb.ref_ents p "block/_parent"
    |> List.filter Ldb.is_page
    |> Ldb.sort_by_order
    |> List.iter (fun c -> Queue.add c queue)
  done;
  List.rev !result

let page_tree (db : db) (page : entity) : entity list =
  page_descendants page
  |> List.concat_map (fun p ->
         p
         :: List.concat_map
              (fun b ->
                 match Ldb.value b "block/uuid" with
                 | Some (Uuid u) -> Ldb.get_block_and_children db u
                 | _ -> [])
              (Ldb.sort_by_order (Ldb.ref_ents p "block/_page")))
  |> List.filter
       (let seen = Hashtbl.create 128 in
        fun (e : entity) ->
          match Hashtbl.mem seen e.id with
          | true -> false
          | false -> Hashtbl.replace seen e.id (); true)

let entity_tree (db : db) (e : entity) : entity list =
  if Ldb.is_page e then page_tree db e
  else
    match Ldb.value e "block/uuid" with
    | Some (Uuid u) -> Ldb.get_block_and_children db u
    | _ -> [ e ]

(* Reverse-ref lookups as raw index scans: entity_attr on block/_refs
   resolves to this same seek (Ldb.reverse_attr_values, avet-backed when
   indexed), so materializing the target and every referrer entity is
   pure cost. *)
let referrer_eids (db : db) (eids : entity_id list) : entity_id list =
  List.concat_map
    (fun id ->
       let eids_of a =
         Ldb.reverse_attr_values db id a
         |> List.filter_map (function Ref e -> Some e | _ -> None)
       in
       eids_of "block/_refs" @ eids_of "block/_alias")
    eids

let entities_for (db : db) (eids : entity_id list) : entity list =
  let seen = Hashtbl.create (List.length eids) in
  List.filter_map
    (fun id ->
       match Ldb.ent_of_id db id with
       | Some e when not (Hashtbl.mem seen e.id) ->
           Hashtbl.replace seen e.id ();
           Some e
       | _ -> None)
    eids

let eids_of (ents : entity list) = List.map (fun (e : entity) -> e.id) ents

let get_affected_blocks (r : tx_report) : (entity list * entity list) option =
  let watch_attrs =
    [ "block/uuid"; "block/name"; "block/title"; "block/properties"
    ; "block/alias"; "block/parent"; "block/page"; "block/order"
    ; "logseq.property/deleted-at" ]
  in
  let datoms' =
    List.filter (fun (d : datom) -> List.mem d.a watch_attrs) r.tx_data
  in
  if datoms' = [] then None
  else begin
    let ref_affecting =
      [ "block/uuid"; "block/name"; "block/title"; "block/properties"; "block/alias" ]
    in
    let direct_vis = [ "block/parent"; "block/page"; "block/order" ] in
    let ref_eids =
      List.concat_map
        (fun (d : datom) ->
           if List.mem d.a ref_affecting then
             d.e :: (match d.v, d.a = "block/alias" with
                     | Ref v, true -> [ v ]
                     | Int64 v, true -> (
                         match Datascript.Util.int64_to_int v with
                         | Some v -> [ v ]
                         | None -> [])
                     | _ -> [])
           else [])
        datoms'
    in
    let direct_visibility_eids =
      List.filter_map
        (fun (d : datom) -> if List.mem d.a direct_vis then Some d.e else None)
        datoms'
    in
    let block_page_eids = Hashtbl.create 128 in
    List.iter
      (fun (d : datom) ->
         if d.a = "block/page" then Hashtbl.replace block_page_eids d.e ())
      datoms';
    let page_hierarchy_eids =
      List.filter_map
        (fun (d : datom) ->
           match d.a with
           (* Descendant titles include the namespace path. A rename retracts
              the old value, whereas initial page creation only adds one. *)
           | "block/title" | "block/name" when not d.added -> Some d.e
           | "block/parent" when not (Hashtbl.mem block_page_eids d.e) -> Some d.e
           | _ -> None)
        datoms'
    in
    let uniq = List.sort_uniq compare in
    let page_eids_for db eids =
      uniq
        (List.filter_map
           (fun id ->
              match Ldb.ent_of_id db id with
              | Some e when Ldb.is_page e -> Some e.id
              | _ -> None)
           eids)
    in
    let page_descendant_eids_for db eids =
      uniq
        (List.concat_map
           (fun id ->
              match Ldb.ent_of_id db id with
              | Some e -> eids_of (page_descendants e)
              | None -> [])
           eids)
    in
    let entity_tree_eids db eids =
      uniq
        (List.concat_map
           (fun id ->
              match Ldb.ent_of_id db id with
              | Some e -> eids_of (entity_tree db e)
              | None -> [])
           eids)
    in
    let hidden_status_changed =
      List.filter
        (fun id ->
           let hid db =
             match Ldb.ent_of_id db id with
             | Some e -> hidden_entity (Ev.of_entity e)
             | None -> false
           in
           hid r.db_before <> hid r.db_after)
        direct_visibility_eids
    in
    let deleted_eids =
      List.filter_map
        (fun (d : datom) ->
           if d.a = "logseq.property/deleted-at" then Some d.e else None)
        datoms'
    in
    let ref_eids = uniq ref_eids in
    let direct_visibility_eids = uniq direct_visibility_eids in
    let deleted_eids = uniq deleted_eids in
    let ph_before = page_eids_for r.db_before (uniq page_hierarchy_eids) in
    let ph_after = page_eids_for r.db_after (uniq page_hierarchy_eids) in
    let hidden_changed = uniq hidden_status_changed in
    let referrers_before = uniq (referrer_eids r.db_before ref_eids) in
    let referrers_after = uniq (referrer_eids r.db_after ref_eids) in
    let union a b = uniq (a @ b) in
    let remove_eids =
      List.fold_left union ref_eids
        [ referrers_before
        ; direct_visibility_eids
        ; entity_tree_eids r.db_before hidden_changed
        ; page_descendant_eids_for r.db_before ph_before
        ; entity_tree_eids r.db_before deleted_eids ]
    in
    let add_eids =
      List.fold_left union ref_eids
        [ referrers_before
        ; referrers_after
        ; direct_visibility_eids
        ; entity_tree_eids r.db_after hidden_changed
        ; page_descendant_eids_for r.db_after ph_after
        ; entity_tree_eids r.db_after deleted_eids ]
    in
    Some
      ( entities_for r.db_before remove_eids
      , List.filter
          (fun e -> not (hidden_entity (Ev.of_entity e)))
          (entities_for r.db_after add_eids) )
  end

type sync_indice_result =
  { blocks_to_remove : string list
  ; blocks_to_add : index_item list
  }

let sync_search_indice ?(include_vector_title = false) (r : tx_report) :
    sync_indice_result option =
  match get_affected_blocks r with
  | None -> None
  | Some (to_remove, to_add) ->
      if to_remove = [] && to_add = [] then None
      else begin
        let add =
          List.filter_map
            (fun e ->
               let it = block_to_index ~include_vector_title (Ev.of_entity e) in
               it)
            to_add
        in
        let added_uuids =
          List.filter_map
            (fun (e : entity) ->
               match Ldb.value e "block/uuid" with Some (Uuid u) -> Some u | _ -> None)
            to_add
        in
        let indexed_uuids = List.map (fun it -> it.item_id) add in
        let removed_uuids =
          List.filter_map
            (fun (e : entity) ->
               match Ldb.value e "block/uuid" with Some (Uuid u) -> Some u | _ -> None)
            to_remove
        in
        let indexed_tbl = Hashtbl.create (List.length indexed_uuids) in
        List.iter (fun u -> Hashtbl.replace indexed_tbl u ()) indexed_uuids;
        let dropped =
          List.filter (fun u -> not (Hashtbl.mem indexed_tbl u)) added_uuids
        in
        Some
          { blocks_to_remove = List.sort_uniq compare (removed_uuids @ dropped)
          ; blocks_to_add = add
          }
      end

(* ---- search-blocks (top-level) ---- *)

type search_outcome =
  | Rows of block_result list
  | Rows_with_count of block_result list * int

let ws_plus_re = Regexp.compile "\\s+"

let ws_to_pct s =
  Regexp.replace_all ws_plus_re
    ~f:(fun ~match_:_ ~groups:_ ~offset:_ ~input:_ -> "%")
    s

let rec take n = function
  | [] -> []
  | _ when n <= 0 -> []
  | x :: tl -> x :: take (n - 1) tl

(* The search DB belongs to one graph. BINARY compares UTF-8 bytes, so
   appending FF (never a UTF-8 byte) bounds even a non-ASCII prefix.
   Recheck the live spelling: folded keys share the same index and the
   listener can still be catching up to a rename or visibility change. *)
let navigation_hits ?accept graph_db search_db ~q ~opts =
  let key = navigation_key opts.opt_remove_accents in
  let prefix = key q in
  if is_blank prefix || tag_title_query q <> None || opts.opt_page <> None
     || opts.opt_code_only || opts.opt_node_class_ids <> None then []
  else
    let rows condition order =
      Sqlite.query search_db
        ~sql:("SELECT name, kind, id FROM navigation WHERE " ^ condition
              ^ " ORDER BY " ^ order)
        ~bind:[| Sqlite.Text prefix |]
    in
    let exact = rows "name = ?1" "kind, id" in
    let seen = Hashtbl.create 32 in
    let verify = function
      | [| Sqlite.Text name; Sqlite.Integer kind; Sqlite.Text id |]
        when not (Hashtbl.mem seen id) ->
          Option.bind (Datascript.entity graph_db (Lookup_ref ("block/uuid", Uuid id)))
            (fun entity ->
               let page = Ev.of_entity entity in
               let matches =
                 if kind = 0L then
                   Option.map key (Ev.string_value page "block/name") = Some name
                   && Ev.ref_nodes page "block/_alias" = []
                 else
                   List.exists (fun alias ->
                       not (hidden_entity alias) && Option.map key (Ev.title alias) = Some name)
                     (Ev.ref_nodes page "block/alias")
               in
               if not matches || not (Ev.is_page page) || hidden_entity page
                  || not (Option.fold ~none:true ~some:(fun f -> f page) accept) || is_blank_opt (Ev.title page)
                  || (Ev.built_in page && Ev.is_property page
                      && Option.map normalize_title (Ev.title page) <> Some (normalize_title q))
               then None
               else begin
                 Hashtbl.add seen id ();
                 let title = Option.get (Ev.title page) in
                 Some (name = prefix, name, kind = 0L, result_of_row ~id ~page:id ~title ~block:page
                         ~keyword_score:(Fz.score q title) ())
               end)
      | _ -> None
    in
    let exact = List.filter_map verify exact in
    let range = "name > ?1 AND name < CAST(?1 || x'ff' AS TEXT)" in
    let prefixes =
      (match accept with
       | None -> rows range "length(name), name, kind, id LIMIT 32"
       | Some _ ->
           (* Bound the index range before sorting by length. Refill
              from up to four batches of spellings after verification. *)
           Sqlite.query search_db ~bind:[| Sqlite.Text prefix |]
             ~sql:("SELECT name, kind, id FROM (SELECT name, kind, id FROM navigation WHERE "
                   ^ range ^ " ORDER BY name, kind, id LIMIT 128)"
                   ^ " ORDER BY length(name), name, kind, id"))
      |> List.to_seq |> Seq.filter_map verify |> Seq.take 32 |> List.of_seq
      |> List.stable_sort (fun (_, _, _, a) (_, _, _, b) -> compare b.keyword_score a.keyword_score) in
    exact @ prefixes

let navigation_results graph_db search_db ~q ~opts =
  navigation_hits graph_db search_db ~q ~opts
  |> List.map (fun (exact, _, _, row) -> exact, row)

(* Create conflicts use the actual alias spelling, not an accent-folded
   match or the first substring chosen for display. *)
let exact_alias q r =
  let name = navigation_key false q in
  match r.block with
  | None -> false
  | Some page ->
      List.exists (fun alias ->
          not (hidden_entity alias)
          && Option.map (navigation_key false) (Ev.title alias) = Some name)
        (Ev.ref_nodes page "block/alias")

let search_navigation ~conn search_db ~q ~opts =
  navigation_results (Datascript.db conn) search_db ~q ~opts
  |> List.to_seq
  |> Seq.filter_map (fun (exact, r) ->
      search_result_to_block_result ~conn ~q ~code_class:None ~opts r
      |> Option.map (fun row -> ("navigation-alias?", Bool (exact && exact_alias q r)) :: row))
  |> Seq.take (max 0 opts.opt_limit)
  |> List.of_seq

let page_name_prefix_results graph_db search_db ~q ~limit ~remove_accents
    ~candidate_limit =
  let prefix = Fz.search_normalize remove_accents (Ldb.page_name_sanity_lc q) in
  if is_blank prefix || limit <= 0 then []
  else
    let lookup_prefix = navigation_key remove_accents q in
    let sql, query =
      if lookup_prefix = "" || needs_navigation_backfill (search_index_version search_db) then
        (* An empty navigation key would scan every page. The complete
           blocks index also serves queries until navigation backfill commits. *)
        let indexed = Fz.search_normalize true prefix in
        if has_trigram indexed then
          "SELECT id FROM blocks_fts WHERE id = page AND title MATCH ?1 ORDER BY length(title), id",
          fts_phrase_input indexed
        else
          "SELECT id FROM blocks WHERE id = page AND (title LIKE ?1 ESCAPE '\\' OR title GLOB '*[^ -~]*') ORDER BY length(title), id",
          "%" ^ like_escape indexed ^ "%"
      else
        (* Keys trim boundary whitespace. Probe the wider range, then
           verify the untrimmed spelling against the current graph. *)
        "SELECT id FROM navigation WHERE kind = 0 AND name >= ?1 AND name < CAST(?1 || x'ff' AS TEXT) "
        ^ "GROUP BY id ORDER BY length(MIN(name)), MIN(name), id",
        lookup_prefix
    in
    (* Short prefix ranges can still contain many pages, so this batch cannot
       retain every page. *)
    let read = Ev.batch_reader ~max_entries:256 graph_db in
    let verify = function
      | [| Sqlite.Text id |] ->
          Option.bind
            (find_datom graph_db Avet ~a:"block/uuid" ~v:(Uuid id) ())
            (fun entity_datom ->
               Option.bind (read entity_datom.e) (fun page ->
                   match Ev.string_value page "block/name", Ev.title page with
                   | Some name, Some title
                     when Ev.is_page page && not (hidden_entity page)
                          && String.starts_with ~prefix
                               (Fz.search_normalize remove_accents name) ->
                       Some (result_of_row ~id ~page:id ~title
                               ~keyword_score:(Fz.score q title) ())
                   | _ -> None))
      | _ -> None
    in
    (* Folded keys, hidden pages and stale names can consume the entire
       picker limit. Grow the window only when live matches fall short. *)
    let rec collect offset size remaining acc =
      let rows = exec_rows search_db ~sql:(sql ^ " LIMIT ?2 OFFSET ?3")
          ~bind:[| Sqlite.Text query; Sqlite.Integer (Int64.of_int size);
                   Sqlite.Integer (Int64.of_int offset) |] in
      let hits = List.filter_map verify rows in
      let acc = List.rev_append hits acc in
      let remaining = remaining - List.length hits in
      if remaining <= 0 || List.length rows < size then List.rev acc
      else collect (offset + size) (size * 2) remaining acc
    in
    (if candidate_limit > 0 then collect 0 candidate_limit limit []
     else exec_rows search_db ~sql ~bind:[| Sqlite.Text query |] |> List.filter_map verify)
    |> List.stable_sort (fun a b -> compare b.keyword_score a.keyword_score)
    |> take limit

(* ---- scoped node-picker candidates ---- *)

let seq_distinct_by key s =
  let seen = Hashtbl.create 31 in
  let rec loop s () =
    match s () with
    | Seq.Nil -> Seq.Nil
    | Seq.Cons (x, next) ->
        let k = key x in
        if Hashtbl.mem seen k then loop next ()
        else begin
          Hashtbl.replace seen k ();
          Seq.Cons (x, loop next)
        end
  in
  loop s

let scoped_row_batches ?(fts = false) ?page search_db condition pattern batch_size =
  let rowid row =
    if Array.length row >= 4 then
      match row.(3) with Sqlite.Integer n -> n | _ -> 0L
    else 0L
  in
  let rec after_rowid after () =
    let batch =
      let table = if fts then "blocks_fts" else "blocks" in
      let scope, args = match page with
        | None -> "", []
        | Some id -> "page = ? and ", [Sqlite.Text id] in
      let fuzzy_column = if fts then "" else ", fuzzy_title" in
      exec_rows search_db
        ~sql:("select id, page, title, rowid" ^ fuzzy_column ^ " from " ^ table ^ " where "
              ^ scope ^ condition ^ " and rowid > ? order by rowid limit ?")
        ~bind:(Array.of_list (args @ [Sqlite.Text pattern; Sqlite.Integer after;
                                      Sqlite.Integer (Int64.of_int batch_size)]))
    in
    let count = List.length batch in
    let rows = Array.of_list batch in
    let rec emit i () =
      if i < count then Seq.Cons (rows.(i), emit (i + 1))
      else if count = batch_size && count > 0 then after_rowid (rowid rows.(count - 1)) ()
      else Seq.Nil
    in
    emit 0 ()
  in
  after_rowid 0L

let like_metacharacter = function '%' | '_' | '\\' -> true | _ -> false
let has_like_metacharacter = String.exists like_metacharacter

let scoped_node_rows search_db normalized ~exact_only ~literal batch_size =
  let cleaned = Fz.clean_str normalized in
  let exact = scoped_row_batches search_db "title = ? collate nocase" normalized batch_size in
  if exact_only then exact
  else
    let prefix =
      exec_rows search_db
        ~sql:"select id, page, title, fuzzy_title from blocks where title like ? escape '\\' order by title collate nocase limit ?"
        ~bind:[| Sqlite.Text (like_escape normalized ^ "%")
               ; Sqlite.Integer (Int64.of_int batch_size) |]
      |> List.to_seq
    in
    let broad =
      if literal then
        (* SQLite cannot fold the other character reliably (e.g. Ƒ to f).
           Narrow by punctuation, then check the normalized title before limiting. *)
        let punctuation =
          String.to_seq normalized |> Seq.filter like_metacharacter |> String.of_seq
        in
        scoped_row_batches search_db "title like ? escape '\\'"
          ("%" ^ like_escape punctuation ^ "%") batch_size
      else if String.uppercase_ascii cleaned <> Unicode.uppercase cleaned then
        scoped_row_batches search_db "title glob ?" "*[^ -~]*" batch_size
        |> Seq.filter (fun row ->
               Array.length row >= 3
               && Fz.score cleaned (bind_text row.(2)) > 0.)
      else
        scoped_row_batches search_db "title like ? escape '\\'"
          (fuzzy_like_pattern cleaned) batch_size
    in
    Seq.append exact (Seq.append prefix broad)

let scoped_node_candidates graph_db search_db q class_ids limit tag_title =
  let normalized = Fz.search_normalize true q in
  let batch_size = fuzzy_candidate_limit limit in
  let literal = has_like_metacharacter normalized && not (has_trigram q) in
  let exact_only = tag_title || (not literal && is_blank (Fz.clean_str normalized)) in
  let ids =
    Db_class.class_object_ids_for_classes graph_db class_ids
      (fuzzy_search_max_candidate_limit + 1)
  in
  let small = List.length ids <= fuzzy_search_max_candidate_limit in
  let rows =
    if small then
      if ids = [] then List.to_seq []
      else
        let uuids =
          List.filter_map
            (fun id ->
               match Ldb.ent_of_id graph_db id with
               | Some e -> Ldb.uuid_value e "block/uuid"
               | None -> None)
            ids
        in
        if uuids = [] then List.to_seq []
        else
          exec_rows search_db
            ~sql:("select id, page, title, fuzzy_title from blocks where id in ("
                  ^ String.concat "," (List.map (fun _ -> "?") uuids) ^ ")")
            ~bind:(Array.of_list (List.map (fun u -> Sqlite.Text u) uuids))
          |> List.to_seq
    else scoped_node_rows search_db normalized ~exact_only ~literal batch_size
  in
  let in_scope block_id =
    small
    || List.exists
         (fun (d : datom) ->
            match d.v with
            | Ref id -> List.mem id class_ids
            | _ -> false)
         (List.of_seq (datoms graph_db Eavt ~e:block_id ~a:"block/tags" ()))
  in
  let visible row =
    Array.length row >= 3
    && (not literal
        || Ns_util.str_contains (Fz.search_normalize true (bind_text row.(2))) normalized)
    && (not exact_only
        || normalized = Unicode.lowercase (bind_text row.(2)))
    &&
    let id = bind_text row.(0) in
    match Datascript.entity graph_db (Lookup_ref ("block/uuid", Uuid id)) with
    | Some block ->
        in_scope block.id
        && not (Ldb.built_in block)
        && not (hidden_entity (Ev.of_entity block))
    | None -> false
  in
  rows
  |> Seq.filter visible
  |> seq_distinct_by (fun row -> bind_text row.(0))
  |> Seq.take (if small then List.length ids else batch_size)
  |> List.of_seq
  |> fuzzy_block_rows_to_results q

let keyword_candidates ?navigation graph_db search_db q tag_title limit limit_p opts node_picker =
  let short_literal =
    if has_trigram q then None
    else
      let indexed = sanitize q in
      if is_blank indexed then None else Some indexed
  in
  let page_prefix_result =
    match navigation with
    | Some hits -> List.map snd hits
    | None when opts.opt_page <> None || tag_title || opts.opt_code_only -> []
    | None ->
      page_name_prefix_results graph_db search_db ~q ~limit:limit_p
        ~remove_accents:opts.opt_remove_accents
        ~candidate_limit:
          (if node_picker then fuzzy_candidate_limit limit_p else 0)
  in
  let exact_title_result =
    if (not opts.opt_page_only) && (node_picker || exact_title_query q) then
      search_blocks_exact_title_aux search_db ~q ~page:opts.opt_page ~limit:limit_p
    else []
  in
  let enough_exact_title = List.length exact_title_result >= limit_p in
  (* Whitespace affects tag and phrase searches. Only the palette's exact
     built-in property match ignores it, independently of fuzzy fallback. *)
  let property_result =
    if not opts.opt_exact_built_in_properties || opts.opt_page <> None || opts.opt_code_only
    then []
    else
      let title = String.trim q in
      if title = q then []
      else
        search_blocks_exact_title_aux search_db ~q:title ~page:None ~limit:limit_p
        |> List.filter (fun r ->
             match find_datom graph_db Avet ~a:"block/uuid" ~v:(Uuid r.id) () with
             | Some d -> truthy_datom graph_db d.e "logseq.property/built-in?"
                         && has_tag_datom graph_db d.e "logseq.class/Property"
             | None -> false)
  in
  let select =
    "select id, page, title, (select fuzzy_title from blocks where blocks.id = blocks_fts.id)
     from blocks_fts where "
  in
  let pg_sql = if opts.opt_page <> None then "page = ? and" else "" in
  let match_sql =
    if Ns_util.namespace_page (Some q) then
      select ^ pg_sql ^ " (title match ? or title match ?) limit ?"
    else select ^ pg_sql ^ " title match ? limit ?"
  in
  let non_match_sql =
    "select id, page, title, fuzzy_title from blocks where " ^ pg_sql
    ^ " title like ? escape '\\' limit ?"
  in
  let match_limit =
    if node_picker && multi_term_query q then max 100 limit_p else limit_p
  in
  let matched_result =
    if (not opts.opt_page_only) && (not tag_title) && (not enough_exact_title)
    then
      search_blocks_aux search_db ~sql:match_sql ~q ~input:`Match ~page:opts.opt_page
        ~limit:match_limit ~use_namespace_last_part:(Ns_util.namespace_page (Some q))
    else []
  in
  let literal_only = Option.fold ~none:false ~some:has_like_metacharacter short_literal in
  let non_match_result =
    match short_literal with
    | Some literal when (not opts.opt_page_only) && (not tag_title) ->
        let lookup term =
          let input = "%" ^ ws_to_pct (like_escape term) ^ "%" in
          search_blocks_aux search_db ~sql:non_match_sql ~q ~input:(`Like input) ~page:opts.opt_page
            ~limit:limit_p
        in
        let rows = lookup literal in
        if not literal_only then rows
        else
          (* The index preserves case. Also match the form produced by
             lowercasing before accent removal when LIKE cannot fold it. *)
          let folded = Fz.search_normalize true q in
          if folded = String.lowercase_ascii literal then rows
          else rows @ lookup folded
    | _ -> []
  in
  let skip_fuzzy =
    enough_exact_title || tag_title
    (* Keep short LIKE metacharacter queries literal. Fuzzy cleaning
       drops underscores, and inserted wildcards break adjacency. *)
    || literal_only
    (* Code-only filtering happens after candidate generation, so a raw
       literal hit does not prove that a visible code hit exists. *)
    || ((not opts.opt_code_only) && multi_term_query q && matched_result <> [])
  in
  let fuzzy_result =
    if skip_fuzzy then []
    else search_blocks_fuzzy_aux search_db ~q ~page:opts.opt_page ~limit
  in
  property_result @ page_prefix_result @ exact_title_result @ fuzzy_result @ matched_result
  @ non_match_result

(* Only the palette sets exact-built-in-properties?. Explicit expressions
   still belong to the literal/Boolean reader used by references and pickers. *)
module Cmdk = struct
  let plain opts q =
    opts.opt_exact_built_in_properties && not opts.opt_node_picker
    && opts.opt_node_class_ids = None && not opts.opt_page_only
    && not opts.opt_page_ref && not opts.opt_library_page_search
    && not opts.opt_code_only && tag_title_query q = None
    && not (String.contains q '"')
    && not (List.exists (fun s -> List.mem (Unicode.lowercase s) query_boolean_operators)
              (split_ws q))

  type tier = Canonical | Alias | Exact_block | Phrase | All_terms | Component | Fuzzy
  type source = Page_name | Alias_name | Body | Context
  type hit =
    { row : result
    ; tier : tier
    ; source : source
    ; spans : (int * int) list
    ; quality : int * int * int * int * float * int }

  let compare_hit a b =
    let c = compare a.tier b.tier in
    if c <> 0 then c else
      let c = compare a.quality b.quality in
      if c <> 0 then c else String.compare a.row.id b.row.id

  let metadata hit =
    let offset n = Int64 (Int64.of_int n) in
    let source = match hit.source with
      | Page_name -> "page" | Alias_name -> "alias" | Body -> "block" | Context -> "context" in
    [ "match-source", String source
    ; "match-normalized-offsets-utf16", List (List.map (fun (i, j) ->
          List [offset i; offset j]) hit.spans) ]

  let boundary_unit unit =
    unit <= 32 || List.mem unit [45; 47; 58; 95; 0xFF1A]

  let boundary units i = i = 0 || boundary_unit units.(i - 1)

  let make_hit_metrics row tier source text_length boundaries spans score =
    let field = match tier, source with
      | _, Context -> 2
      | Phrase, (Page_name | Alias_name) when fst (List.hd spans) > 0 -> 1
      | Fuzzy, Alias_name -> 1
      | Fuzzy, Body -> 2
      | _ -> 0 in
    let first, last = List.fold_left (fun (lo, hi) (i, j) ->
        min i lo, max j hi) (text_length, 0) spans in
    let width = max 0 (last - first) in
    { row; tier; source; spans;
      quality = field, -boundaries, (if first = 0 then 0 else 1), width, -.score, text_length }

  let make_hit row tier source units spans score =
    let boundaries = List.fold_left (fun n (i, _) ->
        if boundary units i then n + 1 else n) 0 spans in
    make_hit_metrics row tier source (Array.length units) boundaries spans score

  let make_scanned_hit row tier source text spans score =
    let cached =
      if Fz.native_utf8_strings then lookup_cached_units normalized_unit_cache text
      else Some (cached_utf16_units text)
    in
    match cached with
    | Some units -> make_hit row tier source units spans score
    | None ->
        (* Visit starts in UTF-16 order, retaining repeated starts and the
           original query order of the spans returned to the caller. *)
        let cursor = Fz.make_unit_cursor text in
        let previous = ref (-1) in
        let boundaries = List.fold_left (fun n (i, _) ->
            while cursor.units_read < i do
              previous := Fz.next_unit cursor;
              if !previous = -1 then invalid_arg "Cmdk.make_scanned_hit: span outside text"
            done;
            if i = 0 || boundary_unit !previous then n + 1 else n)
            0 (List.sort compare spans) in
        while Fz.next_unit cursor <> -1 do () done;
        make_hit_metrics row tier source cursor.units_read boundaries spans score

  let locate text term =
    Option.map (fun i -> i, i + Array.length term) (U16.index_of text term 0)

  let locate_text text term =
    Option.map (fun i -> i, i + Array.length term) (U16.index_of_utf8 text term 0)

  (* Keep surrogate pairs together when matching initials. *)
  let fuzzy_spans text query =
    let rec loop only_initials start i acc =
      if i = Array.length query then Some (List.rev acc)
      else
        let len = if i + 1 < Array.length query && low_surrogate query.(i + 1) then 2 else 1 in
        let scalar = Array.sub query i len in
        let rec next from =
          match U16.index_of text scalar from with
          | Some pos when only_initials && not (boundary text pos) -> next (pos + len)
          | pos -> pos in
        match next start with
        | None -> None
        | Some pos -> loop only_initials (pos + len) (i + len) ((pos, pos + len) :: acc)
    in
    match loop true 0 0 [] with
    | Some _ as spans -> spans
    | None -> loop false 0 0 []

  (* A single transposition within an otherwise exact title. Don't swap
     spaces, punctuation, digits or half a surrogate pair. *)
  let transposed text query =
    let letter u = u >= 97 && u <= 122 in
    let n = Array.length query in
    let rec loop i swapped =
      if i = n then swapped
      else if query.(i) = text.(i) then loop (i + 1) swapped
      else not swapped && i + 1 < n && letter query.(i) && letter query.(i + 1)
           && query.(i) = text.(i + 1) && query.(i + 1) = text.(i)
           && loop (i + 2) true
    in
    Array.length text = n && loop 0 false

  (* Probe only a bounded prefix of each posting list. Counts above the
     refill ceiling tie; verify all terms on the live block.
     Short tokens must never be passed as bare MATCH terms. *)
  let anchors db terms =
    let frequency term =
      match exec_rows db
        ~sql:"select count(*) from (select rowid from blocks_fts where title match ? limit 401)"
        ~bind:[|Sqlite.Text (fts_literal term)|] with
      | [[| Sqlite.Integer count |]] -> count
      | _ -> failwith "Invalid FTS frequency"
    in
    match List.filter has_trigram terms with
    | [] -> None, None
    | [term] -> Some (fts_literal term, None), Some term
    | indexed ->
        let counts = List.map (fun term -> frequency term, term) indexed |> List.sort compare in
        (* A misspelled term can have zero postings. It rules out an
           all-term hit, but the next rarest term still anchors fuzzy. *)
        let n, rarest = List.hd counts in
        (* If every posting list overflows, the only shared row can be
           past every refill. Intersect in FTS before limiting rows, and
           keep the rarest list as fallback for accent-folded matches. *)
        let anchor =
          if n <= 400L then fts_literal rarest, None
          else
            let joined =
              List.take 8 counts |> List.map (fun (_, t) -> fts_literal t)
              |> String.concat " AND "
            in
            joined, Some (fts_literal rarest)
        in
        Some anchor, List.find_map (fun (n, t) -> if n > 0L then Some t else None) counts

  let candidates ~conn db q opts =
    let graph = Datascript.db conn in
    let read = Ev.batch_reader graph in
    let normalize = Fz.search_normalize opts.opt_remove_accents in
    let query = normalize (Unicode.trim q) in
    let needle = U16.of_string query in
    let terms = split_ws query |> distinct_by Fun.id in
    let term_units = List.map U16.of_string terms in
    let visible block =
      not (hidden_entity block)
      && not (Ev.built_in block && Ev.is_property block
              && Option.map normalize_title (Ev.title block) <> Some (normalize_title q))
      && include_search_block ~conn block ~code_class:None ~library_page_search:false
           ~page_only:false ~dev:opts.opt_dev ~built_in:opts.opt_built_in ~code_only:false
    in
    let seen = Hashtbl.create 256 in
    let remember hit = Hashtbl.replace seen hit.row.id () in
    let navigation =
      let prefix = navigation_key opts.opt_remove_accents q in
      navigation_hits ~accept:visible graph db ~q ~opts
      |> List.map (fun (exact, matched, canonical, row) ->
          let tier = if not exact then Phrase else if canonical then Canonical else Alias in
          make_hit row tier (if canonical then Page_name else Alias_name)
            (U16.of_string matched) [0, Fz.utf16_length prefix] 0.)
    in
    List.iter remember navigation;
    let rows ?(fts = false) condition pattern size =
      scoped_row_batches ~fts ?page:opts.opt_page db condition pattern size
    in
    (* LIKE folds ASCII only. For short cased Unicode literals, use
       scalar alternatives in a single GLOB scan, then verify as usual. *)
    let case_pattern indexed =
      let units = U16.of_string indexed in
      let rec loop i acc =
        if i = Array.length units then String.concat "" (List.rev ("*" :: acc))
        else
          let len = if i + 1 < Array.length units && low_surrogate units.(i + 1) then 2 else 1 in
          let scalar = U16.sub_string units i len in
          let lower = Unicode.lowercase scalar and upper = Unicode.uppercase scalar in
          (* A multi-scalar mapping such as ß → SS is not a class
             alternative: it would consume the refill budget on S. *)
          let alternative value =
            (* Capital sigma also lowercases to final sigma in context. *)
            let final_sigma = units.(i) = 0x03C2 && value = upper in
            if (not final_sigma && Unicode.lowercase value <> lower)
               || Array.fold_left (fun n u -> if low_surrogate u then n else n + 1)
                    0 (U16.of_string value) <> 1 then ""
            else value
          in
          let contextual =
            if units.(i) = 0x03A3 then U16.to_string [|0x03C2|] else ""
          in
          let part =
            if lower <> upper then "[" ^ scalar ^ alternative lower ^ alternative upper ^ contextual ^ "]"
            else match scalar with "*" | "?" | "[" -> "[" ^ scalar ^ "]" | _ -> scalar
          in
          loop (i + len) (part :: acc)
      in
      loop 0 ["*"]
    in
    let matching term size =
      let indexed = sanitize term in
      if has_trigram indexed then rows ~fts:true "title match ?" (fts_literal indexed) size
      else if Unicode.uppercase indexed <> String.uppercase_ascii indexed
              || Unicode.lowercase indexed <> String.lowercase_ascii indexed then
        rows "title glob ?" (case_pattern indexed) size
      else rows "title like ? escape '\\'" ("%" ^ like_escape indexed ^ "%") size
    in
    (* No postings for a query made entirely of short terms. Bound the
       fallback's work on misses too, not just its number of results.
       The existing single-literal LIKE path stays exhaustive on misses. *)
    let bounded_like pattern size =
      rows "rowid < (select min(rowid) from blocks) + 8192 and title like ? escape '\\'"
        pattern size
    in
    let verify classify row =
      let id = bind_text row.(0) in
      if Hashtbl.mem seen id then None else
      Option.bind (find_datom graph Avet ~a:"block/uuid" ~v:(Uuid id) ()) (fun d ->
        Option.bind (read d.e) (fun block ->
          let page = Ev.is_page block in
          if not (visible block)
             || (page && Option.is_some (find_datom graph Avet ~a:"block/alias" ~v:(Ref d.e) ()))
             || (match opts.opt_page with
                 | None -> false
                 | Some p ->
                     let owner = Option.bind (Ev.ref_node block "block/page") Ev.uuid in
                     Option.value owner ~default:id <> p)
          then None else
          let result = result_of_row ~id ~block ~page:(bind_text row.(1)) () in
          let field source text =
            let text = normalize text in
            classify result source text
          in
          (* Never use the concatenated search document as evidence. *)
          match Option.bind (block_result_title block) (field (if page then Page_name else Body)) with
          | Some _ as hit -> hit
          | None when page ->
              (match List.find_map (fun alias ->
                   if hidden_entity alias then None else Option.bind (Ev.title alias) (field Alias_name))
                   (Ev.ref_nodes block "block/alias") with
               | Some _ as hit -> hit
               | None when Ev.ref_node block "block/parent" <> None ->
                   Option.bind (Ev.get_title_with_parents block) (field Context)
               | None -> None)
          | None -> None))
    in
    (* Keep one extra batch for ranking late hits, refill rejected rows
       by rowid, and cap work even if every candidate is hidden. *)
    let pool budget classify stream =
      let hits = stream |> Seq.take (4 * budget) |> Seq.filter_map (verify classify)
        |> Seq.take (2 * budget) |> List.of_seq |> List.sort compare_hit |> take budget in
      List.iter remember hits;
      hits
    in
    let literal row source text =
      match locate_text text needle with
      | None -> None
      | Some (0, _) when opts.opt_page = None && (source = Page_name || source = Alias_name) && text <> query ->
          (* Prefix hits have their own budget, not a second one in FTS. *)
          None
      | Some span ->
          let tier = if text <> query then Phrase else match source with
            | Body -> Exact_block | Alias_name -> Alias | Page_name -> Canonical | Context -> Phrase in
          Some (make_scanned_hit row tier source text [span] 0.)
    in
    let exact = rows "title = ? collate nocase" (sanitize query) 100 |> pool 100 literal in
    let phrases = matching (Unicode.trim q) 100 |> pool 100 literal in
    let anchor, fuzzy_anchor =
      if List.length terms > 1 then anchors db (List.map sanitize terms) else None, None in
    let all_terms row source text =
      if source <> Body || locate_text text needle <> None then None else
        let spans = List.filter_map (locate_text text) term_units in
        if List.length spans <> List.length terms then None
        else Some (make_scanned_hit row All_terms source text spans 0.)
    in
    let apart =
      match terms with
      | first :: _ :: _ ->
          (match anchor with
           | None ->
               pool 100 all_terms
                 (bounded_like ("%" ^ like_escape (sanitize first) ^ "%") 100)
           | Some (pattern, fallback) ->
               let hits = pool 100 all_terms (rows ~fts:true "title match ?" pattern 100) in
               match fallback with
               | Some rarest when List.length hits < 100 ->
                   let extra =
                     pool (100 - List.length hits) all_terms
                       (rows ~fts:true "title match ?" rarest 100)
                   in
                   List.sort compare_hit (hits @ extra) |> take 100
               | _ -> hits)
      | _ -> []
    in
    let components =
      let part = Ns_util.get_last_part query in
      if part = query || not (has_trigram part) then []
      else
        let component = U16.of_string part in
        let classify row source text =
          Option.map (fun span -> make_scanned_hit row Component source text [span] 0.)
            (locate_text text component)
        in
        matching part 100 |> pool (100 - List.length phrases) classify
    in
    let cleaned = Fz.clean_str query in
    let initials = U16.of_string cleaned in
    (* Scoring every candidate with [Fz.score] would normalize and decode the
       same query once per candidate. Hoist that pure input; candidate text
       remains normalized per candidate below. *)
    let score_query_units = Fz.utf16_units (Fz.normalize_for_score query) in
    let short = if List.length terms < 2 then [] else List.filter (fun t -> not (has_trigram t)) terms in
    let indexed_short = List.map sanitize short in
    let possible row =
      let title = bind_text row.(2) in
      List.for_all (lowercase_contains title) indexed_short
    in
    let fuzzy row source text =
      if source = Context || locate_text text needle <> None
         || List.exists (fun term -> not (Ns_util.str_contains text term)) short
      then None else
        let units = cached_utf16_units text in
        let hit = make_hit row Fuzzy source units in
        if transposed units needle then Some (hit [0, Array.length units] 0.)
        else
          Option.map
            (fun spans ->
               hit spans
                 (Fz.score_normalized_units score_query_units
                    (Fz.normalize_for_score text)))
            (fuzzy_spans units initials)
    in
    let fuzzy_hits =
      if is_blank cleaned || has_like_metacharacter query || Array.length initials < 2 then []
      else
        let stream = match fuzzy_anchor with
          | Some first ->
              let hits = matching first 100 in
              if short = [] then hits
              else hits |> Seq.take 400 |> Seq.filter possible
          | None -> bounded_like (fuzzy_like_pattern (sanitize cleaned)) 40
        in
        pool 40 fuzzy stream
    in
    List.sort compare_hit (navigation @ exact @ phrases @ components @ apart @ fuzzy_hits)
end

let search_blocks ~(conn : conn) ~(search_db : Sqlite.db option)
    ~(vector_index : Vector_index.index option) ~(q0 : string) ~(opts : search_opts)
    : search_outcome =
  let node_picker = opts.opt_node_picker and node_class_ids = opts.opt_node_class_ids in
  let db_ctx = Datascript.db conn in
  let tag_q = tag_title_query q0 in
  let tag_title = tag_q <> None in
  let q = Option.value tag_q ~default:q0 in
  if is_blank q then Rows []
  else begin
    let db =
      match search_db with
      | Some d -> d
      | None -> failwith "search-blocks: search db missing"
    in
    let limit = opts.opt_limit in
    let limit_p = Option.value opts.opt_search_limit ~default:limit in
    let palette = Cmdk.plain opts q0 in
    let details = Hashtbl.create 32 in
    let navigation =
      if not palette && opts.opt_exact_built_in_properties && not opts.opt_page_only
         && not node_picker && node_class_ids = None
         && opts.opt_page = None && not opts.opt_code_only && not tag_title then
        Some (navigation_results db_ctx db ~q ~opts)
      else None
    in
    let candidates =
      match node_class_ids with
      | Some class_ids ->
          scoped_node_candidates db_ctx db q class_ids limit tag_title
      | None when palette ->
          Cmdk.candidates ~conn db q opts
          |> List.map (fun (hit : Cmdk.hit) ->
               Hashtbl.add details hit.row.id hit;
               hit.row)
      | None ->
          keyword_candidates ?navigation db_ctx db q tag_title limit limit_p opts node_picker
    in
    let vector_result =
      match vector_index, opts.opt_page_only, opts.opt_enable_semantic_search with
      | Some vi, false, true ->
          vector_search_blocks vi ~limit:limit_p ~page:opts.opt_page
            ~query_embedding:opts.opt_query_embedding
      | _ -> []
    in
    let combined =
      let exact_built_in_title =
        if opts.opt_exact_built_in_properties then Some (normalize_title q0)
        else None
      in
      if palette then
        let semantic = match vector_result with
          | [] -> []
          | _ ->
              combine_results ~vector_results:vector_result ~q ?exact_built_in_title db_ctx []
              |> List.filter (fun r -> not (Hashtbl.mem details r.id))
        in
        candidates @ semantic
      else combine_results ~vector_results:vector_result ~q ?exact_built_in_title db_ctx candidates
    in
    let combined =
      match node_class_ids, vector_result with
      | Some class_ids, _ :: _ ->
          List.filter
            (fun r ->
               match r.block with
               | Some block ->
                   Ev.ref_nodes block "block/tags"
                   |> List.exists (fun tag ->
                          match Ev.db_id tag with
                          | Some id -> List.mem id class_ids
                          | None -> false)
               | None -> false)
            combined
      | _ -> combined
    in
    let combined =
      match navigation with
      | None -> combined
      | Some hits ->
          let protected = List.filter_map (fun (exact, r) -> if exact then Some r else None) hits in
          distinct_by (fun r -> r.id) (protected @ combined)
    in
    let code_class =
      if opts.opt_code_only then
        Datascript.entity db_ctx (Ident "logseq.class/Code-block")
      else None
    in
    let matched_count0 =
      if opts.opt_include_matched_count then
        List.fold_left (fun count r ->
            if search_result_visible ~conn ~code_class ~opts r then count + 1 else count)
          0 combined
      else 0
    in
    let seen = Hashtbl.create 16 in
    let alias_ids = Hashtbl.create 4 in
    Option.iter (List.iter (fun (exact, r) ->
        if exact && exact_alias q r then Hashtbl.replace alias_ids r.id ())) navigation;
    let rich =
      if palette then pull_search_result_blocks db_ctx (take limit combined)
      else Hashtbl.create 0
    in
    let results =
      combined
      |> distinct_by (fun r -> r.id)
      |> List.to_seq
      |> Seq.filter_map (fun r ->
           let r = match Hashtbl.find_opt rich r.id with
             | Some block -> {r with block = Some block}
             | None -> r in
           search_result_to_block_result ~conn ~q ~code_class ~opts r
           |> Option.map (fun row ->
                let hit = Hashtbl.find_opt details r.id in
                let row = match hit with Some h -> Cmdk.metadata h @ row | None -> row in
                if Hashtbl.mem alias_ids r.id ||
                   (match hit with Some {tier = Alias; _} -> exact_alias q r | _ -> false)
                then ("navigation-alias?", Bool true) :: row
                else row))
      |> Seq.filter (fun block ->
           let uuid = match List.assoc_opt "block/uuid" block with
             | Some (Uuid uuid) -> uuid
             | _ -> "" in
           if block = [] || Hashtbl.mem seen uuid then false
           else (Hashtbl.add seen uuid (); true))
      |> Seq.take (max 0 limit)
      |> List.of_seq
    in
    let matched_count = max matched_count0 (List.length results) in
    if opts.opt_include_matched_count then
      Rows_with_count (results, matched_count)
    else Rows results
  end
