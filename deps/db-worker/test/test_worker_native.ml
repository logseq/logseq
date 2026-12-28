(* Native smoke tests for the OCaml db-worker slice:
   wire helpers, dispatcher, and the end-to-end conn lifecycle over
   the kvs sqlite format. *)


let failures = ref 0

let check name cond =
  if cond then Printf.printf "ok - %s\n" name
  else begin
    incr failures;
    Printf.printf "FAIL - %s\n%!" name
  end

let string_contains haystack needle =
  let hl = String.length haystack and nl = String.length needle in
  let rec go i =
    if i + nl > hl then false
    else if String.sub haystack i nl = needle then true
    else go (i + 1)
  in
  go 0

let await task =
  let result = ref None in
  Db_worker_effect.on_any task (fun v -> result := Some (Ok v)) (fun e -> result := Some (Error e));
  match !result with
  | Some (Ok v) -> v
  | Some (Error e) -> raise e
  | None -> failwith "task still pending"

let valid_utf8 s =
  let rec loop idx =
    if idx >= String.length s then true
    else
      let decoded = String.get_utf_8_uchar s idx in
      Uchar.utf_decode_is_valid decoded
      && loop (idx + Uchar.utf_decode_length decoded)
  in
  loop 0

let repeat_text n s = String.concat "" (List.init n (fun _ -> s))

let archive_digest title =
  Db_sync_checksum.checksum_of_state
    (Db_sync_checksum.digest_string
       (Db_sync_checksum.fnv_offset, Db_sync_checksum.djb_offset)
       title)

let markdown_input_tests () =
  let parse = Markdown_blocks.of_markdown in
  let title node = Cljs_map.get node "title" in
  let children node = Wire.as_seq (Option.get (Cljs_map.get node "children")) in
  let first input = List.hd (Wire.as_seq (parse input)) in
  let titles blocks = List.filter_map title blocks in
  let roots = Wire.as_seq (parse "- Root\n  - Child\n- Loose") in
  check "markdown outline order"
    (titles roots = [Wire.String "Root"; Wire.String "Loose"]
     && titles (children (List.hd roots)) = [Wire.String "Child"]);
  check "irregular outdent"
    (titles (children (first "- a\n    - deep\n  - mid")) =
      [Wire.String "deep"; Wire.String "mid"]);
  List.iter (fun input ->
    check ("reject unsupported input " ^ input)
      (Option.is_some (Cljs_map.get (parse input) "error")))
    ["plain text"; "intro paragraph\n- b"; "1. ordered\n- b";
     "- a\n1. ordered\n- b"; "status:: todo\n- b"];
  let section = first "- ## Section" in
  check "heading marker" (title section = Some (Wire.String "Section")
    && Cljs_map.get section "heading" = Some (Wire.Int 2));
  check "property drawer"
    (Cljs_map.get (first "- Note\n  status:: todo") "properties" =
     Some (Wire.Array [Wire.Array [Wire.String "status"; Wire.String "todo"]]));
  let uuid = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" in
  let reference = "((" ^ uuid ^ "))" and link = "[[" ^ uuid ^ "]]" in
  List.iter (fun (text, expected) ->
      check ("markdown title " ^ text) (title (first ("- " ^ text)) = Some (Wire.String expected)))
    [ "CJK 测试 🎉 tail", "CJK 测试 🎉 tail";
      "see " ^ reference ^ " done", "see " ^ link ^ " done";
      "lit \\` then " ^ reference, "lit \\` then " ^ link;
      "text `code\\` then " ^ reference, "text `code\\` then " ^ link;
      "`" ^ reference ^ "`", "`" ^ reference ^ "`";
      "**" ^ reference ^ "** and " ^ reference ^ " code `" ^ reference ^ "`",
      "**" ^ link ^ "** and " ^ link ^ " code `" ^ reference ^ "`";
      "ex\r\n  ```\r\n  code\r\n  ```\r\n  see " ^ reference,
      "ex\r\n```\r\ncode\r\n```\r\nsee " ^ link ]

let markdown_archive_filename_tests () =
  let open Datascript in
  let exact_title = repeat_text 84 "日" in
  let bmp_title = repeat_text 85 "日" in
  let percent_title = repeat_text 100 "%" in
  let astral_title = repeat_text 130 "😀" in
  let combining_title = repeat_text 120 ("e" ^ "\204\129") in
  let titles =
    [ exact_title; bmp_title; percent_title; astral_title; combining_title ]
  in
  let conn = conn_from_db (empty_db ~schema:(Db_schema.schema ()) ()) in
  let scalar a v = a, One_value v in
  ignore
    (transact_conn conn
       (List.mapi
          (fun index title ->
             let id = index + 1 in
             Entity
               { db_id = Some (Entity_id id)
               ; attrs =
                   [ scalar "block/uuid"
                       (Uuid (Printf.sprintf "00000000-0000-4000-8000-%012d" id))
                   ; scalar "block/name" (String title)
                   ; scalar "block/title" (String title) ]
               })
          titles));
  let repo = "test/native-markdown-archive-filenames" in
  Worker_state.set_datascript_conn repo conn;
  let exported =
    await
      (Dispatcher.invoke "thread-api/export-get-all-markdown-files"
         [ Wire.String repo; Wire.Map [] ])
  in
  Worker_state.drop_datascript_conn repo;
  let files =
    match exported with
    | Wire.Array items ->
        List.filter_map
          (function
            | Wire.Array [ Wire.String path; Wire.String content ] ->
                Some (path, content)
            | _ -> None)
          items
    | _ -> []
  in
  check "native markdown archive exports every filename fixture"
    (List.length files = List.length titles);
  List.iter
    (fun (path, _) ->
       let component_len = String.length path - String.length "pages/" in
       check "native markdown archive filename stays within UTF-8 budget"
         (component_len <= 255);
       check "native markdown archive filename remains valid UTF-8"
         (valid_utf8 path))
    files;
  let carried_title content =
    if String.length content >= 8 && String.sub content 0 8 = "title:: " then
      match String.index_opt content '\n' with
      | Some newline when newline >= 8 ->
          Some (String.sub content 8 (newline - 8))
      | _ -> None
    else None
  in
  let digest_suffix path =
    let len = String.length path in
    if len >= 22 && String.sub path (len - 22) 3 = "%2D" then String.sub path (len - 19) 16
    else ""
  in
  List.iter
    (fun title ->
       match
         List.find_opt
           (fun (_, content) -> carried_title content = Some title)
           files
       with
       | Some (path, _) ->
           check "native markdown archive digest covers the full title"
             (match digest_suffix path with
              | exception Invalid_argument _ -> false
              | digest -> digest = archive_digest title)
       | None -> check "native markdown archive carries the over-budget title" false)
    [ bmp_title; percent_title; astral_title; combining_title ];
  check "native markdown archive preserves exact-boundary reversible filename"
    (List.exists
       (fun (path, content) ->
         path = "pages/" ^ exact_title ^ ".md" && content = "")
       files)

let sync_crypt_surrogate_text_tests () =
  let key = Wire.Binary (String.make 32 'k') in
  let decrypt payload =
    let encrypted = await (Sync_crypt.encrypt_uint8array_impl key payload) in
    await (Sync_crypt.decrypt_text_impl key encrypted)
  in
  let paired_surrogates = "\xED\xA0\xBD\xED\xB8\x80" in
  let lone_surrogate = "\xED\xA0\xBD" in
  let canonical_emoji = "\xF0\x9F\x98\x80" in
  let replacement = "\xEF\xBF\xBD" in
  check "encrypted text decoder preserves surrogate pairs and canonical UTF-8"
    (decrypt (paired_surrogates ^ lone_surrogate ^ canonical_emoji ^ "x")
     = canonical_emoji ^ replacement ^ canonical_emoji ^ "x")

let graph_store_durability_tests () =
  let open Datascript in
  let exec db sql = Sqlite.exec db ~sql ~bind:[||] in
  let rejects f = try f (); false with _ -> true in
  let fenced f =
    try f (); false with e -> string_contains (Printexc.to_string e) "reopen"
  in
  let tx conn value =
    ignore (transact_conn_string conn
      (Printf.sprintf "[[:db/add 1 :probe/value %d]]" value))
  in
  let has_value conn value =
    datoms (db conn) Eavt ~e:1 ~a:"probe/value" ()
    |> Seq.exists (fun d -> d.v = Int64 value) in
  List.iter
    (fun (name, write) ->
       let path = Filename.temp_file "graph_store_failure" ".sqlite" in
       let sql = Sqlite.open_db ~path in
       Graph_store.create_kvs_table sql;
       let storage = Graph_store.storage sql in
       let conn = Common_sqlite.get_storage_conn storage [] in
       tx conn 7;
       let root_before = Graph_store.restore sql "0" in
       let tail_before = Graph_store.restore sql "1" in
       let notifications = ref 0 in
       ignore (listen conn "durability" (fun _ -> incr notifications));
       Worker_state.set_datascript_conn name conn;
       exec sql "create trigger fail_write before insert on kvs begin select raise(ABORT, 'injected-kvs-write-failure'); end";
       check (name ^ " write propagates failure") (rejects (fun () -> write conn));
       check (name ^ " no listener notification") (!notifications = 0);
       check (name ^ " durable root unchanged") (Graph_store.restore sql "0" = root_before);
       check (name ^ " durable tail unchanged") (Graph_store.restore sql "1" = tail_before);
       exec sql "drop trigger fail_write";
       let query = Transit_codec.to_string
           (Wire.Array [ Wire.String name;
             Wire.Array [ Wire.String "[:find ?v . :where [1 :probe/value ?v]]" ] ]) in
       check (name ^ " worker read is fenced")
         (fenced (fun () -> ignore (await (Worker_core.invoke "thread-api/q" query))));
       check (name ^ " same conn retry is fenced") (fenced (fun () -> tx conn 99));
       check (name ^ " address enumeration is fenced")
         (fenced (fun () -> ignore (storage.storage_list_addresses ())));
       check (name ^ " cache read is fenced")
         (fenced (fun () -> ignore (storage.storage_restore "1")));
       Worker_state.drop_datascript_conn name;
       Sqlite.close sql;
       let sql = Sqlite.open_db ~path in
       let conn = Common_sqlite.get_storage_conn (Graph_store.storage sql) [] in
       check (name ^ " reopen restores last durable value") (has_value conn 7L);
       tx conn 9;
       Sqlite.close sql;
       let sql = Sqlite.open_db ~path in
       let conn = Common_sqlite.get_storage_conn (Graph_store.storage sql) [] in
       check (name ^ " retry after reopen survives second reopen") (has_value conn 9L);
       Sqlite.close sql;
       Sys.remove path)
    [ "tail-failure", (fun conn -> tx conn 8)
    ; "compaction-failure", (fun conn ->
        let ops = List.init 2000 (fun i ->
          Printf.sprintf "[:db/add %d :probe/value %d]" (i + 2) i) in
        ignore (transact_conn_string conn ("[" ^ String.concat " " ops ^ "]")))
    ; "schema-failure", (fun conn -> ignore (reset_schema conn (schema (db conn))))
    ];
  (* A node-only call is buffered until the terminal tail arrives. Failure
     must never let a later enumeration flush that abandoned batch. *)
  let path = Filename.temp_file "graph_store_pending" ".sqlite" in
  let sql = Sqlite.open_db ~path in
  Graph_store.create_kvs_table sql;
  let storage = Graph_store.storage sql in
  storage.storage_store [ "7654321", Storage_node (Persistent_sorted_set.Leaf [||]) ];
  check "pending node readable during batch" (storage.storage_restore "7654321" <> None);
  exec sql "create trigger fail_tail before insert on kvs when new.addr = 1 begin select raise(ABORT, 'injected-tail-write-failure'); end";
  check "pending batch propagates terminal failure"
    (rejects (fun () -> storage.storage_store [ "1", Storage_tail [] ]));
  exec sql "drop trigger fail_tail";
  check "failed pending node rolled back" (Graph_store.restore sql "7654321" = None);
  check "failed pending cannot be flushed by enumeration"
    (fenced (fun () -> ignore (storage.storage_list_addresses ())));
  check "failed pending cannot be deleted"
    (fenced (fun () -> storage.storage_delete [ "7654321" ]));
  Sqlite.close sql;
  let sql = Sqlite.open_db ~path in
  check "failed pending absent after reopen" (Graph_store.restore sql "7654321" = None);
  Sqlite.close sql;
  Sys.remove path;
  (* Fail after the first SQL chunk has inserted nodes, so rollback must
     preserve the previous root/tail and discard every new node. *)
  let path = Filename.temp_file "graph_store_chunk" ".sqlite" in
  let sql = Sqlite.open_db ~path in
  Graph_store.create_kvs_table sql;
  let storage = Graph_store.storage sql in
  let conn = Common_sqlite.get_storage_conn storage [] in
  tx conn 7;
  let root_before = Graph_store.restore sql "0" in
  let tail_before = Graph_store.restore sql "1" in
  exec sql "create trigger fail_terminal before insert on kvs when new.addr = 1 begin select raise(ABORT, 'injected-terminal-failure'); end";
  let nodes = List.init 350 (fun i ->
    string_of_int (8000000 + i), Storage_node (Persistent_sorted_set.Leaf [||])) in
  check "second chunk failure propagates"
    (rejects (fun () -> storage.storage_store (nodes @ [ "1", Storage_tail [] ])));
  check "second chunk rolls back first chunk nodes" (Graph_store.restore sql "8000000" = None);
  check "second chunk preserves durable root" (Graph_store.restore sql "0" = root_before);
  check "second chunk preserves durable tail" (Graph_store.restore sql "1" = tail_before);
  check "second chunk cache fenced" (fenced (fun () -> ignore (storage.storage_restore "8000000")));
  Sqlite.close sql;
  Sys.remove path;
  let path = Filename.temp_file "graph_store_delete" ".sqlite" in
  let sql = Sqlite.open_db ~path in
  Graph_store.create_kvs_table sql;
  let storage = Graph_store.storage sql in
  storage.storage_store [ "1", Storage_tail [] ];
  exec sql "create trigger fail_delete before delete on kvs begin select raise(ABORT, 'injected-delete-failure'); end";
  check "delete failure propagates" (rejects (fun () -> storage.storage_delete [ "1" ]));
  check "delete failure fences cached reads" (fenced (fun () -> ignore (storage.storage_restore "1")));
  check "delete failure preserves durable row" (Graph_store.restore sql "1" <> None);
  Sqlite.close sql;
  Sys.remove path;
  (* Immutable index nodes must remain readable while a later commit is
     flushing. Search rebuilds read an older snapshot concurrently with
     foreground writes; only the mutable root and tail need the commit fence. *)
  let path = Filename.temp_file "graph_store_commit_read" ".sqlite" in
  let sql = Sqlite.open_db ~path in
  Graph_store.create_kvs_table sql;
  let storage = Graph_store.storage sql in
  let node = Storage_node (Persistent_sorted_set.Leaf [||]) in
  storage.storage_store [ "7654321", node; "1", Storage_tail [] ];
  exec sql
    "create trigger slow_node_commit after insert on kvs \
     when (new.addr - 8000000) % 300 = 0 begin \
       with recursive cnt(x) as (select 1 union all select x + 1 from cnt where x < 100000) \
       select sum(x) from cnt; end";
  let writer_error = ref None in
  let writer_done = ref false in
  let writer =
    Thread.create
      (fun () ->
         (try
            let nodes =
              List.init 3000 (fun i -> string_of_int (8000000 + i), node)
            in
            storage.storage_store (nodes @ [ "1", Storage_tail [] ])
          with e -> writer_error := Some (Printexc.to_string e));
         writer_done := true)
      ()
  in
  let commit_in_progress () =
    try
      ignore (storage.storage_restore "0");
      false
    with e ->
      string_contains (Printexc.to_string e) "commit in progress"
  in
  let deadline = Unix.gettimeofday () +. 4. in
  let rec readable_during_commit () =
    if !writer_done || Unix.gettimeofday () > deadline then false
    else if not (commit_in_progress ()) then begin
      Thread.yield ();
      readable_during_commit ()
    end
    else
      (* A serialized SQLite read may finish after the writer commits. *)
      storage.storage_restore "7654321" = Some node
  in
  let observed = readable_during_commit () in
  Thread.join writer;
  check "commit writer succeeds" (!writer_error = None);
  check "immutable node readable during graph commit" observed;
  Sqlite.close sql;
  Sys.remove path

let graph_store_batch_listener_tests () =
  let open Datascript in
  let path = Filename.temp_file "graph_store_batch_listener" ".sqlite" in
  let sql = Sqlite.open_db ~path in
  Graph_store.create_kvs_table sql;
  let conn = Common_sqlite.get_storage_conn (Graph_store.storage sql) [] in
  let has_value conn value =
    datoms (db conn) Eavt ~e:1 ~a:"probe/value" ()
    |> Seq.exists (fun d -> d.v = Int64 value)
  in
  let listener_error = Failure "batch listener failed" in
  ignore
    (listen conn "batch-listener-failure" (fun report ->
         if List.assoc_opt "batch-final-tx-report?" report.tx_meta = Some (Bool true) then
           raise listener_error));
  let raised =
    try
      ignore
        (Db_tx.batch_transact conn (fun c ->
           ignore (Db_tx.transact c [ Add (Entity_id 1, "probe/value", Int64 8L) ])));
      None
    with e -> Some e
  in
  unlisten conn "batch-listener-failure";
  check "batch final listener error reaches caller"
    (match raised with Some e -> e == listener_error | None -> false);
  check "stored batch remains in memory after listener error" (has_value conn 8L);
  Sqlite.close sql;
  let sql = Sqlite.open_db ~path in
  let reopened = Common_sqlite.get_storage_conn (Graph_store.storage sql) [] in
  check "stored batch survives reopen after listener error" (has_value reopened 8L);
  Sqlite.close sql;
  Sys.remove path

let search_normalization_memory_tests () =
  List.iter
    (fun (input, expected) ->
       check "accent normalization preserves replacement order and Unicode"
         (Search_fuzzy.remove_accents input = expected))
    [ "", ""
    ; "plain ASCII 123", "plain ASCII 123"
    ; "Æ Œ Ǽ café", "AE OE AE cafe"
    ; "A̋ a̧ Ř̩ й Ё", "A a R̩ и Е"
    ; "中文 😀 é", "中文 😀 é"
    ; "A̋A̧ǼŒ", "AAAEOE" ];
  List.iter
    (fun input ->
       ignore (Search_fuzzy.remove_accents input);
       let before = Gc.allocated_bytes () in
       let normalized = Search_fuzzy.remove_accents input in
       let allocated = Gc.allocated_bytes () -. before in
       Printf.printf "accent normalization allocated %.0f bytes for %d input bytes\n%!"
         allocated (String.length input);
       check "accent normalization allocation stays proportional to text size"
         (allocated < float_of_int (String.length input * 32 + 4096));
       check "accent normalization consumes the complete input"
         (String.length normalized > 0))
    [ String.make 10000 'x'
    ; String.concat "" (List.init 1000 (fun _ -> "A̋ café 中文 😀 ")) ]

let agent_transaction_tests repo =
  let open Wire in
  let conn = Option.get (Worker_state.datascript_conn repo) in
  let snapshot () = Datascript.Conn.db conn in
  let revision () = (snapshot ()).max_tx in
  let target = Uuid "00000000-0000-0000-0000-000000000099" in
  let block = Uuid "ad000000-0000-4000-8000-000000000001" in
  let exists () =
    let result = Endpoint_cli.agent_read (snapshot ()) Nil "getBlock" block in
    match result with Array [_;Nil;Array [_]] -> true | _ -> false in
  let apply expected =
    let info = Map [Keyword "block/uuid", block; Keyword "block/title",String "Study plan";
                    Keyword "block/level",Int 1] in
    let insert = Array [Keyword "insert-blocks"; Array [Array [info];target;
      Map [Keyword "keep-uuid?",Bool true; Keyword "relative-position",String "last-child"]]] in
    let opts = Map [Keyword "outliner/expected-tx",Int expected;
                    Keyword "outliner-op",Keyword "insert-blocks";
                    Keyword "gen-undo-ops?",Bool true] in
    let response = await (Endpoint_transaction.apply_outliner_ops [String repo; Array [insert]; opts]) in
    Option.get (get "result" response) in
  let before = revision () in
  let history () = History_stack.referenced_history_tx_ids repo in
  let prior = history () in
  let stale = apply (before - 1) in
  check "stale approval has no graph or history effect"
    (get "conflict" stale = Some (Bool true) && revision () = before && history () = prior && not (exists ()));
  let result = apply before in
  check "approved write reports the committed revision"
    (get "revision" result = Some (Int (revision ())) && revision () > before && exists ());
  let entries = List.filter (fun id -> not (List.mem id prior)) (history ()) in
  check "approved write creates one undo record" (List.length entries = 1);
  check "approved write enters the ordinary local sync history"
    (List.exists (fun id -> Option.is_some (Sync_client_op.get_local_tx_entry repo id)) entries);
  ignore (Undo_redo.undo repo);
  check "undo removes the approved block" (not (exists ()));
  ignore (Undo_redo.redo repo);
  check "redo restores the planned UUID" (exists ());
  ignore (Undo_redo.undo repo)

let agent_read_tests () =
  let open Datascript in
  let uuid n = Printf.sprintf "aaa00000-0000-4000-8000-%012d" n in
  let row ?parent ?(hidden=false) id title =
    Entity { db_id = Some (Entity_id id); attrs =
      [ "block/uuid", One_value (Uuid (uuid id))
      ; "block/title", One_value (String title) ]
      @ (if hidden then ["logseq.property/hide?", One_value (Bool true)] else [])
      @ (match parent with Some p -> ["block/parent", One_value (Ref p)] | None -> []) } in
  let conn = conn_from_db (empty_db ~schema:(Db_schema.schema ()) ()) in
  ignore (transact_conn conn
    ([ row 1 "Notes"; row 2 "Different source"; row ~hidden:true ~parent:1 3 "Hidden";
       row ~parent:3 4 "Hidden child"; row 5 (String.make 65536 'x'); row 6 "Deep" ]
     @ List.init 12 (fun i -> row ~parent:(6+i) (7+i) "Child")
     @ List.init 8000 (fun i -> row ~parent:1 (20+i) "Recall")
     @ [row ~parent:1 8020 "Last sibling";
        Entity { db_id = Some (Entity_id 8021); attrs =
          [ "db/ident", One_value (Keyword "logseq.class/Page") ] };
        row 8022 "Practice notes";
        Add (Entity_id 8022, "block/tags", Ref 8021);
        row ~parent:8022 8023 "Practice"]));
  let db = Conn.db conn in
  let id n = Wire.Uuid (uuid n) in
  let read root op selector =
    let before = Sys.time () and initial = Gc.allocated_bytes () in
    let result = Endpoint_cli.agent_read db root op selector in
    let elapsed = Sys.time () -. before and allocated = Gc.allocated_bytes () -. initial in
    match result with
    | Wire.Array [Wire.Int tx; status; Wire.Array rows] when tx = db.max_tx ->
        Printf.printf "agent %s rows=%d cpu_ms=%.2f allocated_bytes=%.0f\n%!"
          op (List.length rows) (elapsed *. 1000.) allocated;
        status, rows
    | _ -> failwith "Unexpected bounded agent read response" in
  let search s = read Wire.Nil "searchBlocks" (Wire.String s) in
  check "global block search excludes pages"
    (search "Practice" = (Wire.Nil, [Wire.Array [id 8023; Wire.String "Practice"; Wire.Int 0]]));
  check "page-scoped block search still traverses the page"
    (read (id 8022) "searchBlocks" (Wire.String "Practice") =
      (Wire.Nil, [Wire.Array [id 8023; Wire.String "Practice"; Wire.Int 1]]));
  check "hidden ancestors excluded from global results" (search "Hidden" = (Wire.Nil, []));
  let status, rows = search "RECALL" in
  check "large search is bounded" (status = Wire.String "rows" && List.length rows = 100);
  let status, rows = read (id 1) "getBlock" (id 1) in
  check "large outline is bounded in document order"
    (status = Wire.String "rows" && List.length rows = 100 &&
     List.nth rows 1 = Wire.Array [id 20; Wire.String "Recall"; Wire.Int 1]);
  check "late scoped match survives a wide sibling list"
    (read (id 1) "searchBlocks" (Wire.String "Last sibling") =
      (Wire.Nil, [Wire.Array [id 8020; Wire.String "Last sibling"; Wire.Int 1]]));
  check "sparse search completes without truncation"
    (read (id 1) "searchBlocks" (Wire.String "nonexistent") = (Wire.Nil, []));
  let move items = fst (read Wire.Nil "inspectMove" (Wire.Array (List.map id items))) in
  check "move rejects nonadjacent descendant and ancestor" (move [2; 10; 7] = Wire.String "denied");
  check "move rejects a destination under a source" (move [10; 7] = Wire.String "denied");
  check "move accepts sibling roots" (move [2; 20; 21] = Wire.Nil);
  check "selection contains authorized descendants only"
    (read (id 1) "selection" (Wire.Array [id 2;id 4;id 20]) = (Wire.Nil, [id 20]));
  check "a move cannot target another subtree"
    (fst (read (id 1) "inspect" (Wire.Array [id 20;id 2])) = Wire.String "denied");
  check "a read cannot escape its subtree"
    (read (id 1) "getBlock" (id 2) = (Wire.String "denied", []));
  check "oversized rows are omitted without splitting text"
    (read Wire.Nil "getBlock" (id 5) = (Wire.String "bytes", []));
  let status, rows = read Wire.Nil "getBlock" (id 6) in
  check "deep graph stops at the advertised depth"
    (status = Wire.String "depth" && List.length rows = 9)

let search_build_memory_tests () =
  let open Datascript in
  List.iter (fun count ->
    let repo = "search-memory-" ^ string_of_int count in
    let conn = conn_from_db (empty_db ~schema:(Db_schema.schema ()) ()) in
    ignore (transact_conn conn (List.init count (fun i ->
      Entity { db_id = Some (Entity_id (i + 1)); attrs =
        [ "block/uuid", One_value (Uuid (Printf.sprintf "00000000-0000-4000-8000-%012d" (i + 1)))
        ; "block/title", One_value (String ("Search row " ^ string_of_int i)) ] })));
    if count > 0 then
      (* Put a hidden parent and its child at opposite ends of UUID order.
         Visibility must survive the yield between indexing batches. *)
      ignore (transact_conn conn
        [ Entity { db_id = Some (Entity_id (count + 1)); attrs =
            [ "block/uuid", One_value (Uuid "00000000-0000-4000-8000-000000000000")
            ; "block/title", One_value (String "Hidden parent")
            ; "logseq.property/hide?", One_value (Bool true) ] }
        ; Entity { db_id = Some (Entity_id (count + 2)); attrs =
            [ "block/uuid", One_value (Uuid "ffffffff-ffff-4fff-8fff-ffffffffffff")
            ; "block/title", One_value (String "Hidden child")
            ; "block/parent", One_value (Ref (count + 1)) ] } ]);
    let sql = Sqlite.open_db ~path:":memory:" in
    Search_index.create_tables_and_triggers sql;
    let retained () = Gc.full_major (); (Gc.quick_stat ()).live_words * (Sys.word_size / 8) in
    let before = retained () in
    let build_peak = ref 0 in
    let completed = ref false in
    Broadcast.set_post_fn (fun ~kind ~payload ->
      if kind = "thread-api/search-index-build-progress" then
        match Transit_codec.of_string payload with
        | Wire.Array [ _; Wire.Array [ _; progress ] ]
          when Wire.get "status" progress = Some (Wire.Keyword "completed") ->
            completed := true;
            build_peak := retained () - before
        | _ -> ());
    Common_util.protect
      ~finally:(fun () ->
        Broadcast.set_post_fn (fun ~kind:_ ~payload:_ -> ());
        Endpoint_search.clear_search_index_builds repo;
        Sqlite.close sql)
      (fun () ->
        let build_id = Endpoint_search.start_search_index_build repo in
        await (Endpoint_search.lt_build_blocks_index repo sql conn build_id);
        check "search build reports completion" !completed;
        let rows = Sqlite.query sql ~sql:"SELECT count(*) FROM blocks" ~bind:[||] in
        check "search build indexes every eligible block"
          (rows = [[|Sqlite.Integer (Int64.of_int count)|]]);
        check "search build excludes hidden ancestors and descendants"
          (Sqlite.query sql ~sql:"SELECT id FROM blocks WHERE title LIKE 'hidden%'" ~bind:[||] = []);
        Printf.printf "search build retained %d additional bytes at completion for %d blocks\n%!"
          !build_peak count;
        check "search build bounds temporary retained entities and results"
          (!build_peak < 4 * 1024 * 1024)))
    [ 0; 8000 ]

let search_dirty_rebuild_test () =
  let open Datascript in
  let repo = "search-dirty-rebuild" in
  let uuid = "00000000-0000-4000-8000-000000000101" in
  let conn = conn_from_db (empty_db ~schema:(Db_schema.schema ()) ()) in
  ignore (transact_conn conn
    [ Entity { db_id = Some (Entity_id 1); attrs =
        [ "block/uuid", One_value (Uuid uuid)
        ; "block/title", One_value (String "stale title") ] } ]);
  let sql = Sqlite.open_db ~path:":memory:" in
  Search_index.create_tables_and_triggers sql;
  let started = ref false in
  let build_error = ref None in
  let set_idle idle =
    Worker_state.update_thread_atom "thread-atom/search-input-idle-status"
      (Wire.Map
         [ ( Wire.Keyword repo
           , Wire.Map
               [ Wire.Keyword "ts", Wire.Float (Time.epoch_ms_to_float (Time.now ()))
               ; Wire.Keyword "idle?", Wire.Bool idle ] ) ])
  in
  Common_util.protect
    ~finally:(fun () ->
      Broadcast.set_post_fn (fun ~kind:_ ~payload:_ -> ());
      Worker_state.update_thread_atom "thread-atom/search-input-idle-status" Wire.Nil;
      Endpoint_search.clear_search_index_builds repo;
      Sqlite.close sql)
    (fun () ->
      Broadcast.set_post_fn (fun ~kind ~payload ->
        if kind = "thread-api/search-index-build-progress" then
          match Transit_codec.of_string payload with
          | Wire.Array [ _; Wire.Array [ _; progress ] ] ->
              if Wire.get "progress" progress = Some (Wire.Int 0) then
                started := true
          | _ -> ());
      set_idle false;
      let build_id = Endpoint_search.start_search_index_build repo in
      Endpoint_search.begin_search_dirty_build repo build_id;
      let builder =
        Thread.create
          (fun () ->
             try await (Endpoint_search.lt_build_blocks_index repo sql conn build_id)
             with e -> build_error := Some (Printexc.to_string e))
          ()
      in
      let rec wait_started remaining =
        if !started then true
        else if remaining <= 0 then false
        else begin
          Unix.sleepf 0.01;
          wait_started (remaining - 1)
        end
      in
      let observed_start = wait_started 200 in
      check "dirty rebuild reaches idle wait after capturing its snapshot" observed_start;
      if observed_start then begin
        ignore (transact_conn conn
          [ Add (Entity_id 1, "block/title", String "fresh title") ]);
        check "rebuild change is recorded as dirty"
          (Endpoint_search.mark_search_dirty repo [ uuid ]);
        set_idle true
      end
      else set_idle true;
      Thread.join builder;
      check "dirty rebuild finishes" (!build_error = None);
      check "dirty state is closed after rebuild"
        (not (Endpoint_search.mark_search_dirty repo [ uuid ]));
      let rows =
        Sqlite.query sql ~sql:"SELECT title FROM blocks WHERE id = ?"
          ~bind:[| Sqlite.Text uuid |]
      in
      check "dirty rebuild indexes the fresh title"
        (rows = [ [| Sqlite.Text "fresh title" |] ]))

let graph_store_memory_tests () =
  let open Datascript in
  let path = Filename.temp_file "graph_store_memory" ".sqlite" in
  let sql = Sqlite.open_db ~path in
  Graph_store.create_kvs_table sql;
  let conn = Common_sqlite.get_storage_conn (Graph_store.storage sql) [] in
  let edit i =
    ignore (transact_conn conn
      [ Add (Entity_id (1 + i mod 128), "probe/title",
          String (string_of_int i ^ String.make 4096 'x')) ])
  in
  let retained_bytes () =
    (* Allow cancelled WAL timers to finish before collecting their closures. *)
    Unix.sleepf 0.1;
    Gc.full_major ();
    (Gc.stat ()).live_words * (Sys.word_size / 8)
  in
  for i = 0 to 1999 do edit i done;
  let before = retained_bytes () in
  for i = 2000 to 5999 do edit i done;
  let after = retained_bytes () in
  Printf.printf "storage repeated edits retained bytes: %d -> %d\n%!" before after;
  check "fixed-size edits have bounded retained memory"
    (after - before < 4 * 1024 * 1024);
  let title db eid =
    datoms db Eavt ~e:eid ~a:"probe/title" ()
    |> Seq.map (fun d -> d.v) |> List.of_seq
  in
  let snapshot = db conn in
  let snapshot_title = title snapshot 1 in
  for i = 6000 to 7999 do edit i done;
  check "older snapshot survives later edits and collection"
    (title snapshot 1 = snapshot_title);
  let expected = List.init 128 (fun i -> title (db conn) (i + 1)) in
  Sqlite.close sql;
  let sql = Sqlite.open_db ~path in
  let reopened = Common_sqlite.get_storage_conn (Graph_store.storage sql) [] in
  check "all edited values survive reopen after collection"
    (List.init 128 (fun i -> title (db reopened) (i + 1)) = expected);
  Sqlite.close sql;
  Sys.remove path

let graph_store_master_migration_test () =
  let open Datascript in
  let path = Filename.temp_file "master_graph" ".sqlite" in
  let with_db f =
    let sql = Sqlite.open_db ~path in
    Fun.protect ~finally:(fun () -> Sqlite.close sql) (fun () -> f sql)
  in
  let title = String.make 2048 'x' ^ "中文🌏" in
  let root = {|["^ ","~:schema",["^ "],"~:max-eid",1,"~:max-tx",536870913,"~:eavt",2,"~:aevt",3,"~:avet",4,"~:max-addr",5,"~:branching-factor",32,"~:ref-type","~:weak"]|} in
  let keys = Printf.sprintf {|["^ ","~:keys",[[1,"~:probe/title","%s",536870913]]]|} title in
  let reopen sql =
    let conn = Option.get (Common_sqlite.restore_storage_conn (Graph_store.storage sql)) in
    check "master title" (datoms (db conn) Eavt ~e:1 ~a:"probe/title" ()
        |> Seq.exists (fun d -> d.v = String title));
    conn
  in
  Fun.protect ~finally:(fun () -> Sys.remove path) (fun () ->
      with_db (fun sql ->
          Common_sqlite.enable_wal ~manual_checkpoint:true sql;
          Graph_store.create_kvs_table sql;
          (* Master stores the branch addresses separately from its keys. *)
          Sqlite.exec sql ~sql:{|insert into kvs values
            (0,?,null),(1,'[]',null),(2,?,'[5]'),(3,?,null),(4,'["^ ","~:keys",[]]',null),(5,?,null)|}
            ~bind:[|Sqlite.Text root; Sqlite.Text keys; Sqlite.Text keys; Sqlite.Text keys|];
          ignore (reopen sql);
          Sqlite.exec sql ~sql:"create trigger stop_upgrade before update on kvs when new.addr=3 \
                                begin select raise(abort,'stop'); end" ~bind:[||];
          (match Graph_store.migrate sql with
           | exception Sqlite.Sqlite_error _ -> ()
           | () -> failwith "migration should have rolled back");
          check "no partial upgrade"
            (Sqlite.query sql ~sql:"select 1 from kvs where typeof(content)='blob'" ~bind:[||] = []);
          Sqlite.exec sql ~sql:"drop trigger stop_upgrade" ~bind:[||];
          (* A surrounding transaction prevents VACUUM. The converted rows
             remain readable and the next open retries space reclamation. *)
          Sqlite.transaction sql (fun () -> Graph_store.migrate sql);
          check "deferred vacuum"
            (Sqlite.query sql ~sql:"select vacuum_pending from kvs_storage" ~bind:[||]
             = [[|Sqlite.Integer 1L|]]);
          check "branch addresses and frame"
            (Sqlite.query sql ~sql:"select addresses,hex(substr(content,1,4)) from kvs where addr=2"
               ~bind:[||] = [[|Sqlite.Text "[5]"; Sqlite.Text "28B52FFD"|]]);
          check "all references resolve" (Sqlite_debug.find_missing_addresses sql = []));
      with_db (fun sql ->
          Graph_store.migrate sql;
          check "vacuum completed on retry"
            (Sqlite.query sql ~sql:"select vacuum_pending from kvs_storage" ~bind:[||]
             = [[|Sqlite.Integer 0L|]]);
          let conn = reopen sql in
          ignore (transact_conn_string conn "[[:db/add 2 :probe/value 7]]"));
      with_db (fun sql ->
          let conn = reopen sql in
          check "post-upgrade edit persisted" (datoms (db conn) Eavt ~e:2 ~a:"probe/value" ()
              |> Seq.exists (fun d -> d.v = Int64 7L))))

let graph_store_bulk_retract_test () =
  let open Datascript in
  let sql = Sqlite.open_db ~path:":memory:" in
  Graph_store.create_kvs_table sql;
  let reopen () = Common_sqlite.get_storage_conn (Graph_store.storage sql) [] in
  let conn = reopen () in
  (* Unapplying a large pending queue can shrink a multi-level index to a
     single leaf. A CLJS reader expects the root to have no redundant level
     when it rebalances the next deletion. *)
  ignore (transact_conn conn (List.init 2048 (fun i ->
      Add (Entity_id (i + 1), "probe/value", Int64 (Int64.of_int i)))));
  ignore (transact_conn conn (List.init 2047 (fun i ->
      Retract (Entity_id (i + 1), "probe/value", None))));
  let root = match Graph_store.restore sql "0" with
    | Some (Storage_root root) -> root
    | _ -> failwith "missing graph root"
  in
  List.iter (fun (name, address) ->
      check ("bulk retraction promotes the remaining " ^ name ^ " leaf")
        (match Graph_store.restore sql address with
         | Some (Storage_node (Persistent_sorted_set.Leaf [| d |])) -> d.e = 2048
         | _ -> false))
    [ "EAVT", root.storage_eavt; "AEVT", root.storage_aevt ];
  let reduced = reopen () in
  check "remaining value survives reopening the reduced graph"
    (datoms (db reduced) Eavt ~e:2048 ~a:"probe/value" ()
     |> Seq.exists (fun d -> d.v = Int64 2047L));
  ignore (transact_conn reduced [Retract (Entity_id 2048, "probe/value", None)]);
  let empty = db (reopen ()) in
  check "final retraction survives reopen in EAVT"
    (Seq.is_empty (datoms empty Eavt ~e:2048 ()));
  check "final retraction survives reopen in AEVT"
    (Seq.is_empty (datoms empty Aevt ~a:"probe/value" ()));
  Sqlite.close sql

let graph_store_cache_policy_restore_test () =
  let open Datascript in
  let path = Filename.temp_file "graph_store_reference_policy" ".sqlite" in
  let sql = Sqlite.open_db ~path in
  Graph_store.create_kvs_table sql;
  let storage = Graph_store.storage sql in
  let conn = Common_sqlite.get_storage_conn storage [] in
  ignore (transact_conn_string conn "[[:db/add 1 :probe/value 7]]");
  (* Existing graphs can carry a strong cache policy in their snapshot. *)
  let root = match Graph_store.restore sql "0" with
    | Some (Storage_root root) -> root
    | _ -> failwith "missing snapshot root"
  in
  storage.storage_store
    [ "0", Storage_root { root with storage_ref_type = Persistent_sorted_set.Strong } ];
  Sqlite.close sql;
  let sql = Sqlite.open_db ~path in
  let conn = Common_sqlite.get_storage_conn (Graph_store.storage sql) [] in
  let restored = db conn in
  check "cache policy does not change restored facts"
    (datoms restored Eavt ~e:1 ~a:"probe/value" ()
     |> Seq.exists (fun d -> d.v = Int64 7L));
  Sqlite.close sql;
  Sys.remove path

let graph_close_recovery_tests () =
  List.iter
    (fun mode ->
       let repo = "close-recovery-" ^ mode in
       let path = Filename.temp_file "graph_close_recovery" ".sqlite" in
       let weak = Weak.create 1 in
       let run () =
         let sql = Sqlite.open_db ~path in
         Graph_store.create_kvs_table sql;
         let storage = Graph_store.storage sql in
         let conn = Common_sqlite.get_storage_conn storage [] in
         Weak.set weak 0 (Some conn);
         ignore (Db_tx.flags_of conn);
         ignore (Datascript.transact_conn_string conn "[[:db/add 1 :probe/value 7]]");
         Worker_state.set_datascript_conn repo conn;
         Worker_state.set_sqlite_conn repo sql;
         if mode <> "healthy" then begin
           Sqlite.exec sql ~sql:"PRAGMA query_only=ON" ~bind:[||];
           let failed =
             try
               ignore (Datascript.transact_conn_string conn "[[:db/add 1 :probe/value 8]]");
               false
             with _ -> true
           in
           check (mode ^ " storage write actually failed") failed;
           Sqlite.exec sql ~sql:"PRAGMA query_only=OFF" ~bind:[||]
         end;
         let close () =
           if mode = "direct-drop" then begin
             Worker_state.drop_datascript_conn repo;
             Worker_state.drop_sqlite_conn repo;
             Sqlite.close sql
           end else
             ignore (await (Worker_core.invoke "thread-api/close-db"
               (Transit_codec.to_string (Wire.Array [ Wire.String repo ]))))
         in
         let closed = try close (); true with _ -> false in
         check (mode ^ " close completes") closed;
         let dropped =
           try Worker_state.datascript_conn repo = None with _ -> false in
         check (mode ^ " close drops failed or healthy connection") dropped;
         (* Dispose the failed RED fixture too, without hiding its checks. *)
         if not closed then begin
           Worker_state.drop_datascript_conn repo;
           Worker_state.drop_sqlite_conn repo;
           Sqlite.close sql
         end;
         let sql = Sqlite.open_db ~path in
         let restored = Common_sqlite.get_storage_conn (Graph_store.storage sql) [] in
         check (mode ^ " reopen restores durable value")
           (Datascript.datoms (Datascript.db restored) Datascript.Eavt
              ~e:1 ~a:"probe/value" ()
            |> Seq.exists (fun d -> d.Datascript.v = Datascript.Int64 7L));
         ignore (Datascript.transact_conn_string restored "[[:db/add 1 :probe/value 9]]");
         Sqlite.close sql
       in
       run ();
       Gc.full_major ();
       Gc.full_major ();
       check (mode ^ " closed connection can be collected") (not (Weak.check weak 0));
       Sys.remove path)
    [ "healthy"; "fenced"; "direct-drop" ]

let service_retry_tests () =
  let repo = "test/service-ready-retry" in
  let open_args opts =
    Transit_codec.to_string (Wire.Array [ Wire.String repo; opts ]) in
  let failed =
    try
      ignore (await (Worker_core.remote_invoke "thread-api/create-or-open-db"
        (open_args (Wire.kw_map [ "datoms", Wire.Int 42 ]))));
      false
    with _ -> true
  in
  check "remote open reports initialization failure" failed;
  let retried =
    try
      await (Worker_core.remote_invoke "thread-api/create-or-open-db"
        (open_args (Wire.kw_map [])))
      |> fun result -> string_contains result "schema"
    with _ -> false
  in
  check "same graph remote open can retry failed readiness" retried;
  ignore (await (Worker_core.invoke "thread-api/close-db"
    (Transit_codec.to_string (Wire.Array [ Wire.String repo ]))))

let repo = "test/graph"

let setup () =
  let dir = Filename.temp_dir "db_worker_test" "XXXXXX" in
  Unix.putenv "LOGSEQ_WORKER_DB_DIR" dir;
  dir

let with_sqlite_transaction_db f =
  let db = Sqlite.open_db ~path:":memory:" in
  Sqlite.exec db ~sql:"PRAGMA foreign_keys=ON" ~bind:[||];
  Sqlite.exec db ~sql:"CREATE TABLE parent(id INTEGER PRIMARY KEY)" ~bind:[||];
  Sqlite.exec db
    ~sql:"CREATE TABLE child(pid INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED)"
    ~bind:[||];
  match f db with
  | result -> Sqlite.close db; result
  | exception exn -> Sqlite.close db; raise exn

let sqlite_exec db sql = Sqlite.exec db ~sql ~bind:[||]

let sqlite_check_rows db table expected =
  let actual = Sqlite.query db ~sql:("SELECT * FROM " ^ table) ~bind:[||] in
  if actual <> expected then failwith ("unexpected rows in " ^ table)

let sqlite_expect_error f =
  match f () with
  | _ -> failwith "expected SQLite transaction failure"
  | exception Sqlite.Sqlite_error _ -> ()

let sqlite_expect_callback_error expected f =
  match f () with
  | _ -> failwith "expected callback failure"
  | exception exn -> if exn <> expected then raise exn

let sqlite_check_reusable db =
  (* A new BEGIN proves SQLite left the failed transaction; a nested call
     also proves the wrapper selects SAVEPOINT again at the right depth. *)
  let result = Sqlite.transaction db (fun () ->
      Sqlite.transaction db (fun () -> sqlite_exec db "INSERT INTO parent VALUES (99)");
      "committed") in
  if result <> "committed" then failwith "lost transaction result";
  sqlite_check_rows db "parent" [[| Sqlite.Integer 99L |]]

let test_sqlite_parameterized_query_after_alter_table () =
  let db = Sqlite.open_db ~path:":memory:" in
  Fun.protect ~finally:(fun () -> Sqlite.close db) (fun () ->
      sqlite_exec db "CREATE TABLE t(x)";
      sqlite_exec db "INSERT INTO t VALUES (1)";
      let select () =
        Sqlite.query db ~sql:"SELECT * FROM t WHERE x = ?"
          ~bind:[| Sqlite.Integer 1L |]
      in
      let before = select () in
      sqlite_exec db "ALTER TABLE t ADD COLUMN y DEFAULT 2";
      let first_after = select () in
      let second_after = select () in
      let expected_before = [ [| Sqlite.Integer 1L |] ] in
      let expected_after = [ [| Sqlite.Integer 1L; Sqlite.Integer 2L |] ] in
      check "sqlite parameterized query follows schema after ALTER TABLE"
        (before = expected_before
         && first_after = expected_after
         && second_after = expected_after))

let sqlite_transaction_cases =
  [ "sqlite nested transaction commits and returns result", (fun () ->
        with_sqlite_transaction_db (fun db ->
            sqlite_check_reusable db));
    "sqlite callback failure rolls back outer transaction", (fun () ->
        with_sqlite_transaction_db (fun db ->
            let original = Failure "outer callback" in
            sqlite_expect_callback_error original (fun () ->
                Sqlite.transaction db (fun () ->
                    sqlite_exec db "INSERT INTO parent VALUES (1)";
                    raise original));
            sqlite_check_rows db "parent" [];
            sqlite_check_reusable db));
    "sqlite nested callback failure preserves parent transaction", (fun () ->
        with_sqlite_transaction_db (fun db ->
            Sqlite.transaction db (fun () ->
                sqlite_exec db "INSERT INTO parent VALUES (1)";
                let original = Failure "nested callback" in
                sqlite_expect_callback_error original (fun () ->
                    Sqlite.transaction db (fun () ->
                        sqlite_exec db "INSERT INTO parent VALUES (2)";
                        raise original));
                sqlite_check_rows db "parent" [[| Sqlite.Integer 1L |]];
                Sqlite.transaction db (fun () ->
                    sqlite_exec db "INSERT INTO parent VALUES (3)"));
            sqlite_check_rows db "parent"
              [[| Sqlite.Integer 1L |]; [| Sqlite.Integer 3L |]]));
    "sqlite commit failure rolls back deferred foreign key", (fun () ->
        with_sqlite_transaction_db (fun db ->
            sqlite_expect_error (fun () ->
                Sqlite.transaction db (fun () ->
                    sqlite_exec db "INSERT INTO child VALUES (1)"));
            sqlite_check_rows db "child" [];
            sqlite_check_reusable db));
    "sqlite outer commit failure rolls back released nested savepoint", (fun () ->
        with_sqlite_transaction_db (fun db ->
            sqlite_expect_error (fun () ->
                Sqlite.transaction db (fun () ->
                    sqlite_exec db "INSERT INTO parent VALUES (2)";
                    Sqlite.transaction db (fun () ->
                        sqlite_exec db "INSERT INTO child VALUES (1)")));
            sqlite_check_rows db "parent" [];
            sqlite_check_rows db "child" [];
            sqlite_check_reusable db));
    "sqlite release failure rolls back before propagating", (fun () ->
        with_sqlite_transaction_db (fun db ->
            let original = Failure "abort outer after release failure" in
            sqlite_expect_callback_error original (fun () ->
                Sqlite.transaction db (fun () ->
                    sqlite_expect_error (fun () ->
                        Sqlite.transaction db (fun () ->
                            (* Turn the wrapper's first nested savepoint into
                               a transaction savepoint: SQLite checks deferred
                               foreign keys on RELEASE of this outermost one.
                               This deterministically fails the real RELEASE,
                               without mocking the database or exec. *)
                            sqlite_exec db "ROLLBACK";
                            sqlite_exec db "SAVEPOINT __logseq_tx_1";
                            sqlite_exec db "INSERT INTO child VALUES (1)"));
                    sqlite_check_rows db "child" [];
                    raise original));
            sqlite_check_reusable db));
    "sqlite rollback failure preserves original callback error", (fun () ->
        with_sqlite_transaction_db (fun db ->
            let original = Failure "callback already rolled back" in
            sqlite_expect_callback_error original (fun () ->
                Sqlite.transaction db (fun () ->
                    sqlite_exec db "INSERT INTO parent VALUES (1)";
                    sqlite_exec db "ROLLBACK";
                    raise original));
            sqlite_check_rows db "parent" [];
            sqlite_check_reusable db));
    "sqlite begin failure leaves wrapper reusable", (fun () ->
        with_sqlite_transaction_db (fun db ->
            sqlite_exec db "BEGIN";
            sqlite_expect_error (fun () -> Sqlite.transaction db (fun () -> ()));
            sqlite_exec db "ROLLBACK";
            sqlite_check_reusable db)) ]

let () =
  let event_type = "edit\n\"" in
  let test_event payload =
    let event =
      Json.stringify
        (Wire.Map
           [ Wire.String "type", Wire.String event_type
           ; Wire.String "payload", Wire.String payload ])
    in
    Db_worker_node.sse_event_message event_type payload = "data: " ^ event ^ "\n\n"
  in
  check "SSE frames preserve JSON escaping and payload bytes"
    (List.for_all test_event
       [ ""; "A😀中Z"; String.init 256 Char.chr; String.make 100_000 'a' ])

let () =
  let text = "A😀中Z" in
  check "truncation respects both UTF-8 and UTF-16 limits"
    (Worker_text.truncate_utf8 ~max_bytes:8 ~max_units:3 text = "A😀"
     && Worker_text.truncate_utf8 ~max_bytes:4 ~max_units:3 text = "A"
     && Worker_text.truncate_utf8 ~max_bytes:8 ~max_units:2 text = "A"
     && Worker_text.truncate_utf8 ~max_bytes:9 ~max_units:5 text = text);
  check "truncated invalid input uses replacement characters"
    (Worker_text.truncate_utf8 ~max_bytes:3 "\255x" = "�");
  let long_text = String.make 100_000 'a' in
  let before = Gc.allocated_bytes () in
  let short = Worker_text.truncate_utf8 ~max_bytes:4 long_text in
  let allocated = Gc.allocated_bytes () -. before in
  check "native truncation avoids allocating the full input"
    (short = "aaaa" && allocated < 4096.);
  let malformed = "\255" ^ long_text in
  let before = Gc.allocated_bytes () in
  let short = Worker_text.truncate_utf8 ~max_bytes:3 malformed in
  let allocated = Gc.allocated_bytes () -. before in
  check "malformed prefix does not force decoding the discarded suffix"
    (short = "�" && allocated < 4096.);
  let title = String.make 256 'a' in
  let query = String.make 100_000 'a' in
  let before = Gc.allocated_bytes () in
  let found = String_scan.contains title query in
  let index = String_scan.index_of title query in
  let allocated = Gc.allocated_bytes () -. before in
  check "oversized queries skip the substring failure table"
    (not found && index = None && allocated < 4096.);
  check "equal-length queries still match" (String_scan.index_of title title = Some 0);
  let key = "~E4~B8~AD~F0~9F~98~80" in
  let allocation count =
    let input = String.concat " 中😀 " (List.init count (fun _ -> "[[Note]]")) in
    let before = Gc.allocated_bytes () in
    let refs = Sqlite_build.extract_basic_content_refs input in
    let used = Gc.allocated_bytes () -. before in
    check "import extracts each reference" (List.length refs = count && List.for_all ((=) "Note") refs);
    used in
  let small = allocation 128 in
  let large = allocation 256 in
  Printf.printf "Reference scan allocations: %.0f -> %.0f\n" small large;
  check "doubling text and references keeps import allocation subquadratic"
    (large < 3. *. small);
  check "page identity distinguishes long s under Unicode matching"
    (Db_content.replace_page_ref "[[Notes]] [[Noteſ]] [[NOTES]]" "Notes" "id1"
     = "[[id1]] [[Noteſ]] [[id1]]");
  check "graph keys use UTF-8 and round trip"
    (Graph_dir.encode_graph_dir_name "中😀" = key
     && Graph_dir.decode_canonical_graph_dir_key key = Some "中😀"
     && Graph_dir.decode_canonical_graph_dir_key "~4E2D" = None);
  check "URL components encode bytes and decode exactly once"
    (Common_util.encode_uri_component "中😀" = "%E4%B8%AD%F0%9F%98%80"
     && Common_util.decode_uri_component "中%F0%9F%98%80%2520" = Some "中😀%20"
     && Common_util.decode_uri_component "%ED%A0%80" = None
     && Common_util.decode_uri_component "%2" = None);
  check "joining a URL preserves escaped separators and encoded names"
    (Common_path.url_join "file:///a%23b/%2F/%2520" ["中😀.pdf"]
     = "file:///a%23b/%2F/%2520/%E4%B8%AD%F0%9F%98%80.pdf");
  check "file graph import decodes complete scalars and keeps malformed escapes"
    (Gp_extract.tri_lb_title_parsing "%E4%B8%AD%FF%F0%9F%98%80" = "中%FF😀");
  let replace pattern input =
    Regexp.replace_all (Regexp.compile pattern) input
      ~f:(fun ~match_:_ ~groups:_ ~offset:_ ~input:_ -> "|") in
  check "Unicode regexp dot, class, range, escaped pair, NBSP and empty matches"
    (replace "^." "中A" = "|A"
     && replace "[中]" "中😀" = "|😀"
     && replace "[一-龥]+" "中山😀" = "|😀"
     && replace "." "中😀" = "||"
     && replace "\\ud83d\\ude00" "😀x" = "|x"
     && replace "\\s" "a b" = "a|b"
     && replace "(?:)" "中😀x" = "|中|😀|x|");
  check "PDF annotation names preserve Unicode and remove control characters"
    (Gp_exporter.pdf_annotation_md_name "assets/中文😀.pdf" = "hls__中文😀.md");
  check "split preserves the text after a matched scalar"
    (Edn_eval.split_regex "中A" "^." 0 = [Datascript.String ""; Datascript.String "A"]
     && Edn_eval.split_regex "😀A" "(?=A)" 0 = [Datascript.String "😀"; Datascript.String "A"]);
  check "capitalize whole scalars in journal titles"
    (Date_time_util.capitalize_all "中文  éCOLE 𐐨" = "中文  École 𐐀");
  check "page titles compose across an ASCII prefix and adjacent Hangul jamo"
    (Unicode.nfc "Cafe\u{301} 각" = "Café 각");
  check "search distinguishes canonical and compatibility normalization"
    (Unicode.nfc "Ａﬁ" = "Ａﬁ" && Unicode.nfkc "Ａﬁ" = "Afi"
     && Unicode.nfd "é각" = "e\u{301}각");
  check "malformed input after stable text still produces replacement characters"
    (Unicode.nfkc "Notes中\xff" = "Notes中\u{fffd}");
  check "page keys apply contextual final sigma"
    (Unicode.lowercase "ΟΣ ΟΣΑ ΌΣ́" = "ος οσα ός́");
  check "page lookup validates legacy sigma keys against the stored title"
    (let open Datascript in
     let conn = conn_from_db (empty_db ~schema:(Db_schema.schema ()) ()) in
     ignore (transact_conn_string conn
       {|[{:db/id 1 :block/title "ΟΣ" :block/name "οσ"}
          {:db/id 2 :block/title "ασ" :block/name "ασ"}
          {:db/id 3 :db/ident :logseq.class/Page}
          {:db/id 4 :block/name "notes" :block/parent 1 :block/tags [3]}]|});
     Ldb.first_page_by_name (db conn) "ΟΣ" = Some 1
     && Ldb.first_page_by_name (db conn) "ας" = None
     && Option.is_some (Ldb.get_page (db conn) (String "ΟΣ/Notes"))
     && (match Ldb.get_page (db conn) (String "ΟΣ") with
         | Some parent ->
             Option.is_some (Outliner_page.get_page_by_parent (db conn) parent "Notes" false)
         | None -> false));
  check "filename stops before an incomplete UTF-8 scalar"
    (let prefix = String.make 254 'a' in
     Sanitize_filename.of_string (prefix ^ "中") = prefix);
  check "limited empty-pattern split keeps the suffix after an astral character"
    (Edn_eval.split_regex "😀ab" "" 3 =
     Datascript.[String ""; String "😀"; String "ab"]);
  test_sqlite_parameterized_query_after_alter_table ();
  List.iter
    (fun (input, expected) ->
       check ("IPv6 URL literal " ^ input)
         (Ns_util.url_parses input = expected))
    [ "http://[192.0.2.1::1]/", false
    ; "http://[192.0.2.1::]/", false
    ; "http://[::ffff:192.0.2.1]/", true ];
  List.iter
    (fun (name, f) ->
       try f (); check name true
       with exn ->
         Printf.printf "sqlite regression error: %s\n%!" (Printexc.to_string exn);
         check name false)
    sqlite_transaction_cases;

  List.iter
    (fun (json, expected) ->
       check ("storage addresses " ^ json)
         (Storage_codec.decode_addresses json = expected))
    [ ("[]", []);
      ("[1000001,1000004]", ["1000001"; "1000004"]);
      (" \r\n[ 0, 2147483648 ]\t", ["0"; "2147483648"]);
      (Storage_codec.encode_addresses ["1"; "9007199254740991"],
       ["1"; "9007199254740991"]) ];
  List.iter
    (fun json ->
       let rejected =
         try ignore (Storage_codec.decode_addresses json); false
         with Invalid_argument _ -> true
       in
       check ("reject malformed storage addresses " ^ json) rejected)
    [""; "1,2"; "[1,]"; "[,1]"; "[x]"; "[-1]"; "[1.5]"; "[01]"; "[1] trailing"];

  (* --- wire helpers --- *)
  let m = Wire.kw_map [ ("a", Wire.int 1); ("b", Wire.string "s") ] in
  check "kw_map get int" (Wire.get_exn "a" m |> Wire.as_int = Some 1);
  check "kw_map get string" (Wire.get_exn "b" m |> Wire.as_string = Some "s");
  check "kw_map missing" (Wire.get "c" m = None);

  (* --- edn_of_transit --- *)
  let edn =
    Ds_wire.edn_of_transit
      (Wire.Array [ Wire.Keyword "db/add"; Wire.Int (-1); Wire.Keyword "block/name"; Wire.String "x" ])
  in
  check "edn tx vector" (edn = "[:db/add -1 :block/name \"x\"]");

  let edn_map =
    Ds_wire.edn_of_transit
      (Wire.Map [ (Wire.Keyword "db/unique", Wire.Keyword "db.unique/identity") ])
  in
  check "edn map" (edn_map = "{:db/unique :db.unique/identity}");

  (* --- dispatcher --- *)
  Worker_core.init ();
  let _worker_db_dir = setup () in
  markdown_input_tests ();
  markdown_archive_filename_tests ();
  sync_crypt_surrogate_text_tests ();
  search_normalization_memory_tests ();
  search_build_memory_tests ();
  agent_read_tests ();
  search_dirty_rebuild_test ();
  graph_store_master_migration_test ();
  graph_store_bulk_retract_test ();
  graph_store_durability_tests ();
  graph_store_batch_listener_tests ();
  graph_store_memory_tests ();
  graph_store_cache_policy_restore_test ();
  graph_close_recovery_tests ();
  service_retry_tests ();
  check "registered q" (Dispatcher.registered "thread-api/q");
  check "not registered" (not (Dispatcher.registered "thread-api/nope"));
  (* cljs (throw (ex-info "not found thread-api: ...")) — a synchronous
     throw makes remoteInvoke reject, so invoke raises before a task
     exists. *)
  let err =
    try
      ignore (Worker_core.invoke "thread-api/nope" "[]");
      "no-error"
    with e -> Printexc.to_string e
  in
  check "unregistered endpoint rejects"
    (string_contains err "not found thread-api");

  (* A failed first open must not make the next open skip initialization. *)
  let retry_repo = "logseq_db_failed-open-retry" in
  let open_retry opts =
    Worker_core.invoke "thread-api/create-or-open-db"
      (Transit_codec.to_string (Wire.Array [Wire.String retry_repo; opts]))
    |> await
  in
  let invalid_opts = Wire.kw_map ["datoms", Wire.Int 42] in
  for attempt = 1 to 2 do
    let failed =
      try
        match Transit_codec.of_string (open_retry invalid_opts) with
        | Wire.Tagged (("error" | "js/Error"), _) -> true
        | _ -> false
      with _ -> true
    in
    check (Printf.sprintf "invalid open rejects attempt %d" attempt) failed;
    check "failed open drops graph connection"
      (Worker_state.datascript_conn retry_repo = None);
    check "failed open drops SQLite connection"
      (Worker_state.sqlite_conn retry_repo = None)
  done;
  check "retry open succeeds"
    (not (string_contains (open_retry Wire.Nil) "error"));
  let initialized =
    Worker_core.invoke "thread-api/q"
      (Transit_codec.to_string
         (Wire.Array [Wire.String retry_repo;
                      Wire.Array [Wire.String
                        "[:find ?v . :where [?e :db/ident :logseq.kv/db-type] [?e :kv/value ?v]]"]]))
    |> await |> Transit_codec.of_string
  in
  check "retry creates graph initial data" (initialized = Wire.String "db");
  ignore (await (Worker_core.invoke "thread-api/close-db"
                   (Transit_codec.to_string (Wire.Array [Wire.String retry_repo]))));

  (* --- lifecycle end-to-end --- *)
  let _dir = setup () in
  let args = Wire.Array [ Wire.String repo; Wire.Map [ (Wire.Keyword "schema", Wire.Map [ (Wire.Keyword "block/name", Wire.Map [ (Wire.Keyword "db/unique", Wire.Keyword "db.unique/identity") ]) ]) ] ] in
  let schema_args = Transit_codec.to_string args in
  let res = await (Worker_core.invoke "thread-api/create-or-open-db" schema_args) in
  check "create-or-open-db ok" (not (string_contains res "error"));

  let version_at ident =
    let conn = Option.get (Worker_state.datascript_conn repo) in
    match Datascript.entity (Datascript.db conn) (Datascript.Ident ident) with
    | Some e -> Option.map Db_schema.parse_schema_version (Ldb.value e "kv/value")
    | None -> None
  in
  let current_version = Db_schema.version in
  check "new graph schema includes page-order repair"
    (version_at "logseq.kv/schema-version" = Some current_version);
  check "new graph initial schema includes page-order repair"
    (version_at "logseq.kv/graph-initial-schema-version" = Some current_version);

  let tx_args =
    Transit_codec.to_string
      (Wire.Array
         [
           Wire.String repo;
           Wire.Array
             [
               Wire.Map
                 [
                   ( Wire.Keyword "block/name", Wire.String "hello" );
                   ( Wire.Keyword "block/title", Wire.String "t" );
                   ( Wire.Keyword "block/uuid", Wire.Uuid "00000000-0000-0000-0000-000000000099" );
                   ( Wire.Keyword "block/created-at", Wire.Int 1 );
                   ( Wire.Keyword "block/updated-at", Wire.Int 1 );
                   ( Wire.Keyword "block/tags"
                   , Wire.Set [ Wire.Keyword "logseq.class/Page" ] );
                 ];
             ];
           Wire.Nil;
           Wire.Nil;
         ])
  in
  let tx_res = await (Worker_core.invoke "thread-api/transact" tx_args) in
  agent_transaction_tests repo;
  check "transact ok" (not (string_contains tx_res "error"));

  let q_args =
    Transit_codec.to_string
      (Wire.Array
         [
           Wire.String repo;
           Wire.Array [ Wire.String "[:find ?e :where [?e :block/name \"hello\"]]" ];
         ])
  in
  let q_res = await (Worker_core.invoke "thread-api/q" q_args) in
  check "q returns rows" (string_contains q_res "[[" || not (string_contains q_res "error"));

  let pull_args =
    Transit_codec.to_string
      (Wire.Array [ Wire.String repo; Wire.String "[*]"; Wire.Int 1 ])
  in
  let pull_res = await (Worker_core.invoke "thread-api/pull" pull_args) in
  check "pull returns map" (string_contains pull_res "db/id" || string_contains pull_res "hello");

  let datoms_args =
    Transit_codec.to_string (Wire.Array [ Wire.String repo; Wire.Keyword "eavt" ])
  in
  let datoms_res = await (Worker_core.invoke "thread-api/datoms" datoms_args) in
  check "datoms returns tuples" (string_contains datoms_res "block/name");

  (* --- persistence across reopen --- *)
  let _ = await (Worker_core.invoke "thread-api/close-db" (Transit_codec.to_string (Wire.Array [ Wire.String repo ]))) in
  let res2 = await (Worker_core.invoke "thread-api/create-or-open-db" schema_args) in
  check "reopen ok" (not (string_contains res2 "error"));
  let q_res2 = await (Worker_core.invoke "thread-api/q" q_args) in
  check "data survives reopen" (q_res2 = q_res || string_contains q_res2 "[[");

  (* Persist a pre-65.34 graph, then exercise the default migration on open. *)
  let conn = Option.get (Worker_state.datascript_conn repo) in
  ignore (Datascript.transact_conn_string conn
    "[[:db/add [:db/ident :logseq.kv/schema-version] :kv/value {:major 65 :minor 33}]
      [:db/add [:db/ident :logseq.kv/graph-initial-schema-version] :kv/value {:major 65 :minor 33}]
      {:db/id \"parent\" :block/name \"country\" :block/title \"Country\"
       :block/uuid #uuid \"33333333-3333-4333-8333-333333333333\"
       :block/tags :logseq.class/Page}
      {:block/name \"overview\" :block/title \"Overview\"
       :block/uuid #uuid \"55555555-5555-4555-8555-555555555555\"
       :block/parent \"parent\" :block/page \"parent\" :block/order \"bzz\"
       :block/tags :logseq.class/Page}
      {:block/name \"australia\" :block/title \"Australia\"
       :block/uuid #uuid \"44444444-4444-4444-8444-444444444444\"
       :block/parent \"parent\" :block/tags :logseq.class/Page}]");
  let close () =
    ignore (await (Worker_core.invoke "thread-api/close-db"
      (Transit_codec.to_string (Wire.Array [ Wire.String repo ]))))
  in
  let order_at uuid =
    let conn = Option.get (Worker_state.datascript_conn repo) in
    match Datascript.entity (Datascript.db conn)
      (Datascript.Lookup_ref ("block/uuid", Datascript.Uuid uuid)) with
    | Some e -> Ldb.value e "block/order"
    | None -> None
  in
  close ();
  ignore (await (Worker_core.invoke "thread-api/create-or-open-db" schema_args));
  check "old graph default open migrates to 65.34"
    (version_at "logseq.kv/schema-version" = Some current_version);
  check "old graph initial version is preserved"
    (version_at "logseq.kv/graph-initial-schema-version"
     = Some (Db_schema.parse_schema_version (Datascript.String "65.33")));
  let repaired_order = order_at "44444444-4444-4444-8444-444444444444" in
  check "old graph missing order repaired beyond sibling"
    (match repaired_order with
     | Some (Datascript.String o) -> String.compare o "bzz" > 0
     | _ -> false);
  check "old graph sibling order preserved"
    (order_at "55555555-5555-4555-8555-555555555555"
     = Some (Datascript.String "bzz"));
  close ();
  ignore (await (Worker_core.invoke "thread-api/create-or-open-db" schema_args));
  check "repaired schema survives reopen"
    (version_at "logseq.kv/schema-version" = Some current_version);
  check "repaired order survives reopen"
    (order_at "44444444-4444-4444-8444-444444444444" = repaired_order);
  close ();

  let list_res = await (Worker_core.invoke "thread-api/list-db" "[]") in
  check "list-db has repo" (string_contains list_res repo);

  if !failures > 0 then begin
    Printf.printf "%d failures\n%!" !failures;
    exit 1
  end else Printf.printf "all tests passed\n"
