(* 1:1 translations of deps/db/test/logseq/db/common/view_test.cljs —
   all 42 deftests — plus src/test/logseq/db/common/
   view_small_set_sort_test.cljs (2 deftests, same instrumentation
   seams).

   cljs with-redefs instrumentation maps to lib counters:
   - d/entity                        -> Ldb.entity_lookups (counted_entity)
   - db-class/get-class-objects      -> Db_class.get_class_objects_calls
   - db-class/get-class-object-ids   -> Db_class.get_class_object_ids_calls
   - d/datoms + d/rseek-datoms       -> Db_view.index_scans[attr]
     (datoms consumed from :avet <sort-attr>)
   - entity-plus/unsafe->Entity      -> no OCaml equivalent: entities are lazy
     records; every materialization goes through counted Ldb.ent_of_*
   - js/Date.now                     -> Unix.gettimeofday (elapsed ms)

   Skipped cases: none — the whole file is ported. *)

open Datascript
open Test_shared
open Db_test_util

(* ---------- option-map builders (transit Wire shape) ---------- *)

let kw s = Wire.Keyword s

let opts pairs = Wire.Map (List.map (fun (k, v) -> (kw k, v)) pairs)

(* cljs assoc — replace the key in place *)
let opt_add o extras =
  match o with
  | Wire.Map pairs ->
      let extras = List.map (fun (k, v) -> (kw k, v)) extras in
      Wire.Map
        (List.filter (fun (k, _) -> not (List.mem k (List.map fst extras))) pairs
         @ extras)
  | _ -> o

let sorting xs =
  Wire.Array
    (List.map
       (fun (id, asc) -> Wire.Map [ (kw "id", kw id); (kw "asc?", Wire.Bool asc) ])
       xs)

let clause a op m = Wire.Array [ kw a; kw op; m ]

let filters ?(or_ = false) clauses =
  Wire.Map
    [ (kw "or?", Wire.Bool or_)
    ; (kw "filters", Wire.Array clauses) ]

(* ---------- helpers ---------- *)

(* cljs create-view-id — transacts the view entity map, resolves the
   tempid (by uuid here, since transact_maps does not return tempids) *)
let create_view_id conn ?view_for_id feature_type =
  let uuid = gen_uuid () in
  let tx =
    [ ("db/id", Int64 (-100))
    ; ("block/title", Str "Test view")
    ; ("block/uuid", Uuid uuid)
    ; ("logseq.property.view/feature-type", Kw feature_type)
    ; ("logseq.property.view/type", Kw "logseq.property.view/type.table") ]
    @ (match view_for_id with
       | Some id -> [ ("logseq.property/view-for", Int64 id) ]
       | None -> [])
  in
  transact_maps conn [ tx ];
  (Option.get (entity_at_uuid (db_of conn) uuid)).id

let view_count (r : Wire.t) =
  match Wire.get "count" r with Some (Wire.Int n) -> n | _ -> -1

let data_wire (r : Wire.t) : Wire.t list =
  match Wire.get "data" r with Some (Wire.Array xs) -> xs | _ -> []

let data_ids (r : Wire.t) : entity_id list =
  List.filter_map (function Wire.Int i -> Some i | _ -> None) (data_wire r)

(* cljs result-titles *)
let result_titles db (r : Wire.t) : string list =
  List.filter_map
    (fun id ->
       match Ldb.ent_of_id db id with
       | Some e ->
           (match Ldb.value e "block/title" with
            | Some (String s) -> Some s
            | _ -> None)
       | None -> None)
    (data_ids r)

let ident_eid db s = (ent_of_ref_exn db (Ident s)).id

(* cljs (d/q '[:find ?e . :in $ ?title :where [?e :block/title ?title]] db t) *)
let eid_of_title db t = (Option.get (find_page_by_title db t)).id

let subvec xs a b = List.filteri (fun i _ -> i >= a && i < b) xs

let int_list_eq name a b = check name (a = b)

let str_list_eq' name a b = check name (a = b)

let wire_set_of_ids xs = List.sort_uniq compare xs

(* cljs first-window-without-row-hydration — counters + elapsed *)
type window_probe =
  { result : Wire.t
  ; entity_calls : int
  ; class_object_calls : int
  ; class_object_id_calls : int
  ; elapsed_ms : float }

let first_window_without_row_hydration db view_id opt : window_probe =
  Ldb.entity_lookups := 0;
  Db_class.get_class_objects_calls := 0;
  Db_class.get_class_object_ids_calls := 0;
  Db_view.index_scans_reset ();
  let t0 = Unix.gettimeofday () in
  let result = Db_view.get_view_data db (Some view_id) opt in
  { result
  ; entity_calls = !Ldb.entity_lookups
  ; class_object_calls = !Db_class.get_class_objects_calls
  ; class_object_id_calls = !Db_class.get_class_object_ids_calls
  ; elapsed_ms = (Unix.gettimeofday () -. t0) *. 1000. }

(* cljs topic-conn *)
let topic_conn ?(properties = []) pages =
  create_conn_with_blocks
    ~classes: [ ("Topic", { default_class with c_title = Some "Topic" }) ]
    ~properties
    ~pages_and_blocks: pages
    ()

let journal_pages days =
  List.map
    (fun day ->
       { page = { default_page with pg_journal = Some day }
       ; blocks = [ { default_block with b_title = Some (Printf.sprintf "Block %d" day) } ] })
    days

(* ---------- tests ---------- *)

let test_journals_ordered_compact_index () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        (journal_pages [ 20260716; 20260715; 20260714; 20260713; 20260712 ])
      ()
  in
  let result =
    Db_view.get_view_data (db_of conn) None (opts [ "journals?", Wire.Bool true ])
  in
  let index = data_wire result in
  check "count = 5" (view_count result = 5);
  let days =
    List.map (fun w -> Wire.get "block/journal-day" w) index
  in
  check "journal-day order"
    (days
     = [ Some (Wire.Int 20260716); Some (Wire.Int 20260715)
       ; Some (Wire.Int 20260714); Some (Wire.Int 20260713)
       ; Some (Wire.Int 20260712) ]);
  check "every row is a map"
    (List.for_all (function Wire.Map _ -> true | _ -> false) index);
  check "index rows hold only db/id + block/journal-day"
    (List.for_all
       (fun w ->
          match w with
          | Wire.Map kvs ->
              List.length kvs = 2
              && Wire.get "db/id" w <> None
              && Wire.get "block/journal-day" w <> None
          | _ -> false)
       index);
  check "no :selection-block-ids"
    (Wire.get "selection-block-ids" result = None)

let test_all_pages_sorts_and_filters_hidden () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page =
              { default_page with
                pg_title = Some "Alpha"
              ; pg_extra = [ "block/updated-at", Int64 10 ] }
          ; blocks = [] }
        ; { page =
              { default_page with
                pg_title = Some "Beta"
              ; pg_extra = [ "block/updated-at", Int64 20 ] }
          ; blocks = [] }
        ; { page =
              { default_page with
                pg_title = Some "Hidden"
              ; pg_extra =
                  [ "block/updated-at", Int64 30
                  ; "logseq.property/hide?", Bool true ] }
          ; blocks = [] }
        ; { page =
              { default_page with
                pg_title = Some "Deleted"
              ; pg_extra =
                  [ "block/updated-at", Int64 40
                  ; "logseq.property/deleted-at", Int64 1 ] }
          ; blocks = [] } ]
      ()
  in
  let view_id = create_view_id conn "all-pages" in
  let result =
    Db_view.get_view_data (db_of conn) (Some view_id)
      (opts [ "view-feature-type", kw "all-pages"
            ; "sorting", sorting [ ("block/updated-at", false) ] ])
  in
  check "count = 2" (view_count result = 2);
  str_list_eq' "titles" (result_titles (db_of conn) result) [ "Beta"; "Alpha" ]

(* get-view-data-all-pages-excludes-nested-pages-under-recycled-parent —
   cljs view_test: full, first-window, and filtered All Pages must all
   drop pages nested under a recycled parent. *)
let test_all_pages_excludes_nested_pages_under_recycled_parent () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page =
              { default_page with
                pg_title = Some "page1"
              ; pg_extra = [ "block/updated-at", Int64 10 ] }
          ; blocks =
              [ { default_block with
                    b_title = Some "page2"
                  ; b_tags = [ "logseq.class/Page" ]
                  ; b_extra =
                      [ "block/name", Str "page2"
                      ; "block/updated-at", Int64 20 ]
                  ; b_children =
                      [ { default_block with
                            b_title = Some "page3"
                          ; b_tags = [ "logseq.class/Page" ]
                          ; b_extra =
                              [ "block/name", Str "page3"
                              ; "block/updated-at", Int64 25 ] } ] } ] }
        ; { page =
              { default_page with
                pg_title = Some "keep"
              ; pg_extra = [ "block/updated-at", Int64 30 ] }
          ; blocks = [] } ]
      ()
  in
  let view_id = create_view_id conn "all-pages" in
  let option =
    opts [ "view-feature-type", kw "all-pages"
         ; "sorting", sorting [ ("block/title", true) ] ]
  in
  let before_full =
    Db_view.get_view_data (db_of conn) (Some view_id) option
  in
  let before_window =
    Db_view.get_view_data (db_of conn) (Some view_id)
      (opt_add option [ "row-limit", Wire.Int 10 ])
  in
  let page1 = Option.get (find_page_by_title (db_of conn) "page1") in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf "[{:db/id %d :logseq.property/deleted-at 1}]" page1.id));
  let after_full =
    Db_view.get_view_data (db_of conn) (Some view_id) option
  in
  let after_window =
    Db_view.get_view_data (db_of conn) (Some view_id)
      (opt_add option [ "row-limit", Wire.Int 10 ])
  in
  let after_filtered =
    Db_view.get_view_data (db_of conn) (Some view_id)
      (opt_add option
         [ "row-limit", Wire.Int 10
         ; "filters",
           filters ~or_:false
             [ clause "block/title" "text-contains" (Wire.String "page") ] ])
  in
  check "before titles"
    (result_titles (db_of conn) before_full
     = [ "keep"; "page1"; "page2"; "page3" ]);
  check "before count = window count"
    (view_count before_full = view_count before_window);
  str_list_eq' "after full titles" (result_titles (db_of conn) after_full)
    [ "keep" ];
  check "after window count = full count"
    (view_count after_window = view_count after_full
     && view_count after_full = 1);
  str_list_eq' "after window titles" (result_titles (db_of conn) after_window)
    [ "keep" ];
  check "filter cannot resurrect recycled nested pages"
    (result_titles (db_of conn) after_filtered = [])

(* get-view-data-all-pages-excludes-nested-pages-under-hidden-parent —
   cljs view_test: same contract via :logseq.property/hide?. *)
let test_all_pages_excludes_nested_pages_under_hidden_parent () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page =
              { default_page with
                pg_title = Some "hidden-parent"
              ; pg_extra = [ "block/updated-at", Int64 10 ] }
          ; blocks =
              [ { default_block with
                    b_title = Some "hidden-child"
                  ; b_tags = [ "logseq.class/Page" ]
                  ; b_extra =
                      [ "block/name", Str "hidden-child"
                      ; "block/updated-at", Int64 20 ] } ] }
        ; { page =
              { default_page with
                pg_title = Some "keep"
              ; pg_extra = [ "block/updated-at", Int64 30 ] }
          ; blocks = [] } ]
      ()
  in
  let view_id = create_view_id conn "all-pages" in
  let option =
    opts [ "view-feature-type", kw "all-pages"
         ; "sorting", sorting [ ("block/title", true) ] ]
  in
  let parent = Option.get (find_page_by_title (db_of conn) "hidden-parent") in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf "[{:db/id %d :logseq.property/hide? true}]" parent.id));
  let full = Db_view.get_view_data (db_of conn) (Some view_id) option in
  let window =
    Db_view.get_view_data (db_of conn) (Some view_id)
      (opt_add option [ "row-limit", Wire.Int 10 ])
  in
  str_list_eq' "full titles" (result_titles (db_of conn) full) [ "keep" ];
  check "window count = full count"
    (view_count full = view_count window);
  str_list_eq' "window titles" (result_titles (db_of conn) window)
    [ "keep" ]

let test_journal_window_excludes_future_with_aliases () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_journal = Some 20240101 }; blocks = [] }
        ; { page = { default_page with pg_journal = Some 29990101 }; blocks = [] }
        ; { page = { default_page with pg_title = Some "Alias target" }; blocks = [] } ]
      ()
  in
  let db = db_of conn in
  let future_id =
    match
      List.of_seq (datoms db Avet ~a:"block/journal-day" ~v:(Int64 29990101L) ())
    with
    | d :: _ -> d.e
    | [] -> failwith "no journal-day datom"
  in
  let alias_id = (Option.get (find_page_by_title db "Alias target")).id in
  transact_maps conn [ op_db_add (Int64 future_id) "block/alias" (Int64 alias_id) ];
  List.iter
    (fun extra ->
       let result =
         Db_view.get_view_data (db_of conn) None
           (opts ([ "journals?", Wire.Bool true ] @ extra))
       in
       check "count = 1" (view_count result = 1);
       check "only 20240101"
         (List.map (fun w -> Wire.get "block/journal-day" w) (data_wire result)
          = [ Some (Wire.Int 20240101) ]))
    [ []; [ "row-limit", Wire.Int 26 ] ]

let test_small_class_window_no_unrelated_scan () =
  let conn =
    create_conn_with_blocks
      ~classes: [ ("Topic", { default_class with c_title = Some "Topic" }) ]
      ~pages_and_blocks:
        [ { page =
              { default_page with
                pg_title = Some "Tagged"
              ; pg_tags = [ "Topic" ] }
          ; blocks = [] }
        ; { page = { default_page with pg_title = Some "Unrelated" }
          ; blocks =
              List.init 1000
                (fun i ->
                   { default_block with
                     b_title = Some (Printf.sprintf "Unrelated %d" i) }) } ]
      ()
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  Db_view.index_scans_reset ();
  let result =
    Db_view.get_view_data db (Some view_id)
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id
            ; "sorting", sorting [ ("block/updated-at", false) ]
            ; "row-limit", Wire.Int 26 ])
  in
  check "count = 1" (view_count result = 1);
  str_list_eq' "titles" (result_titles db result) [ "Tagged" ];
  let scanned =
    Option.value ~default:0
      (Hashtbl.find_opt Db_view.index_scans "block/updated-at")
  in
  check "scanned < 26" (scanned < 26)

let test_all_pages_title_sort () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page =
              { default_page with
                pg_title = Some "gamma"
              ; pg_extra = [ "block/updated-at", Int64 1 ] }
          ; blocks = [] }
        ; { page =
              { default_page with
                pg_title = Some "alpha"
              ; pg_extra = [ "block/updated-at", Int64 2 ] }
          ; blocks = [] }
        ; { page =
              { default_page with
                pg_title = Some "beta"
              ; pg_extra = [ "block/updated-at", Int64 3 ] }
          ; blocks = [] } ]
      ()
  in
  let view_id = create_view_id conn "all-pages" in
  let result =
    Db_view.get_view_data (db_of conn) (Some view_id)
      (opts [ "view-feature-type", kw "all-pages"
            ; "sorting", sorting [ ("block/title", true) ] ])
  in
  str_list_eq' "title sort" (result_titles (db_of conn) result)
    [ "alpha"; "beta"; "gamma" ]

let test_all_pages_row_limit_keeps_full_count () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        (List.map
           (fun (t, ts) ->
              { page =
                  { default_page with
                    pg_title = Some t
                  ; pg_extra = [ "block/updated-at", Int64 ts ] }
              ; blocks = [] })
           [ ("alpha", 1); ("beta", 2); ("gamma", 3) ])
      ()
  in
  let view_id = create_view_id conn "all-pages" in
  let result =
    Db_view.get_view_data (db_of conn) (Some view_id)
      (opts [ "view-feature-type", kw "all-pages"
            ; "sorting", sorting [ ("block/title", true) ]
            ; "row-limit", Wire.Int 2 ])
  in
  check "count = 3" (view_count result = 3);
  str_list_eq' "window titles" (result_titles (db_of conn) result)
    [ "alpha"; "beta" ]

let test_property_window_snapshot_lifetime () =
  let snapshot = Weak.create 1 in
  let read_windows () =
    let db =
      db_with_string
        "[[:db/add 10001 :db/ident :user.property/score]
          [:db/add 10002 :user.property/score 10]
          [:db/add 10003 :user.property/score 20]]"
        (db_of (create_conn ()))
    in
    let window db offset =
      Db_view.first_window_feature_row_data db "property-objects" (Some 10001)
        [ { s_id = "user.property/score"; s_asc = true } ] (Some 1) (Some offset)
    in
    check "first property window" (window db 0 = Some (2, [ 10002 ]));
    check "next property window" (window db 1 = Some (2, [ 10003 ]));
    let updated = db_with_string "[[:db/add 10002 :user.property/score 30]]" db in
    check "new snapshot reorders rows" (window updated 0 = Some (2, [ 10003 ]));
    Weak.set snapshot 0 (Some updated)
  in
  read_windows ();
  Gc.full_major ();
  check "property windows release the database" (not (Weak.check snapshot 0))

let test_class_objects_row_limit_keeps_full_count () =
  let conn =
    create_conn_with_blocks
      ~classes: [ ("Topic", { default_class with c_title = Some "Topic" }) ]
      ~pages_and_blocks:
        (List.map
           (fun (t, ts) ->
              { page =
                  { default_page with
                    pg_title = Some t
                  ; pg_tags = [ "Topic" ]
                  ; pg_extra = [ "block/updated-at", Int64 ts ] }
              ; blocks = [] })
           [ ("A", 10); ("B", 20); ("C", 30) ])
      ()
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let result =
    Db_view.get_view_data db (Some view_id)
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id
            ; "sorting", sorting [ ("block/title", true) ]
            ; "row-limit", Wire.Int 2 ])
  in
  check "count = 3" (view_count result = 3);
  str_list_eq' "window titles" (result_titles db result) [ "A"; "B" ]

let test_all_pages_row_offset_scrolled_window () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        (List.map
           (fun (t, ts) ->
              { page =
                  { default_page with
                    pg_title = Some t
                  ; pg_extra = [ "block/updated-at", Int64 ts ] }
              ; blocks = [] })
           [ ("alpha", 1); ("beta", 2); ("gamma", 3); ("delta", 4) ])
      ()
  in
  let db = db_of conn in
  let view_id = create_view_id conn "all-pages" in
  let option =
    opts [ "view-feature-type", kw "all-pages"
         ; "sorting", sorting [ ("block/title", true) ] ]
  in
  let full = Db_view.get_view_data db (Some view_id) option in
  let window =
    Db_view.get_view_data db (Some view_id)
      (opt_add option [ "row-limit", Wire.Int 2; "row-offset", Wire.Int 1 ])
  in
  check "count matches" (view_count window = 4 && view_count full = 4);
  str_list_eq' "scrolled titles" (result_titles db window) [ "beta"; "delta" ];
  check "subvec of full" (subvec (data_ids full) 1 3 = data_ids window)

let test_class_objects_row_offset_scrolled_window () =
  let conn =
    create_conn_with_blocks
      ~classes: [ ("Topic", { default_class with c_title = Some "Topic" }) ]
      ~pages_and_blocks:
        (List.map
           (fun (t, ts) ->
              { page =
                  { default_page with
                    pg_title = Some t
                  ; pg_tags = [ "Topic" ]
                  ; pg_extra = [ "block/updated-at", Int64 ts ] }
              ; blocks = [] })
           [ ("A", 10); ("B", 20); ("C", 30); ("D", 40) ])
      ()
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let option =
    opts [ "view-feature-type", kw "class-objects"
         ; "view-for-id", Wire.Int class_id
         ; "sorting", sorting [ ("block/title", true) ] ]
  in
  let full = Db_view.get_view_data db (Some view_id) option in
  let window =
    Db_view.get_view_data db (Some view_id)
      (opt_add option [ "row-limit", Wire.Int 2; "row-offset", Wire.Int 2 ])
  in
  check "count matches" (view_count window = 4 && view_count full = 4);
  str_list_eq' "scrolled titles" (result_titles db window) [ "C"; "D" ];
  check "subvec of full" (subvec (data_ids full) 2 4 = data_ids window);
  (* cljs with-redefs: get-class-object-ids must not be called *)
  Db_class.get_class_object_ids_calls := 0;
  let window2 =
    Db_view.get_view_data db (Some view_id)
      (opt_add option [ "row-limit", Wire.Int 2; "row-offset", Wire.Int 2 ])
  in
  str_list_eq' "re-run titles" (result_titles db window2) [ "C"; "D" ];
  check "no get-class-object-ids" (!Db_class.get_class_object_ids_calls = 0)

let test_class_objects_id_path_bounded_many_rows () =
  let pages =
    List.init 400
      (fun idx ->
         { page =
             { default_page with
               pg_title = Some (Printf.sprintf "Topic %d" idx)
             ; pg_tags = [ "Topic" ]
             ; pg_extra = [ "block/updated-at", Int64 idx ] }
         ; blocks = [] })
  in
  let conn =
    create_conn_with_blocks
      ~classes: [ ("Topic", { default_class with c_title = Some "Topic" }) ]
      ~pages_and_blocks: pages ()
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let option =
    opts [ "view-feature-type", kw "class-objects"
         ; "view-for-id", Wire.Int class_id
         ; "sorting", sorting [ ("block/title", true) ] ]
  in
  Db_class.get_class_objects_calls := 0;
  let window =
    Db_view.get_view_data db (Some view_id)
      (opt_add option [ "row-limit", Wire.Int 30 ])
  in
  let full = Db_view.get_view_data db (Some view_id) option in
  check "no entity-path hydration" (!Db_class.get_class_objects_calls = 0);
  check "count 400" (view_count window = 400 && view_count full = 400);
  check "window 30" (List.length (data_ids window) = 30);
  check "full 400" (List.length (data_ids full) = 400);
  check "window = take 30 full"
    (List.filteri (fun i _ -> i < 30) (data_ids full) = data_ids window);
  check "all ids" (List.length (data_wire window)
                 = List.length (data_ids window)
                 && List.length (data_wire full) = List.length (data_ids full))

let test_class_objects_first_window_instant () =
  let pages =
    List.init 400
      (fun idx ->
         { page =
             { default_page with
               pg_title = Some (Printf.sprintf "Topic %d" idx)
             ; pg_tags = [ "Topic" ]
             ; pg_extra = [ "block/updated-at", Int64 idx ] }
         ; blocks = [] })
  in
  let conn =
    create_conn_with_blocks
      ~classes: [ ("Topic", { default_class with c_title = Some "Topic" }) ]
      ~pages_and_blocks: pages ()
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let w =
    first_window_without_row_hydration db view_id
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id
            ; "sorting", sorting [ ("block/title", true) ]
            ; "row-limit", Wire.Int 30 ])
  in
  check "entity-calls <= 3" (w.entity_calls <= 3);
  check "no get-class-objects" (w.class_object_calls = 0);
  check "count 400" (view_count w.result = 400);
  check "data 30" (List.length (data_ids w.result) = 30);
  check "all ids"
    (List.length (data_wire w.result) = List.length (data_ids w.result));
  check "elapsed < 400ms" (w.elapsed_ms < 400.)

let test_all_pages_first_window_count_hidden_filter () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page =
              { default_page with
                pg_title = Some "Alpha"
              ; pg_extra = [ "block/updated-at", Int64 10 ] }
          ; blocks = [] }
        ; { page =
              { default_page with
                pg_title = Some "Beta"
              ; pg_extra = [ "block/updated-at", Int64 20 ] }
          ; blocks = [] }
        ; { page =
              { default_page with
                pg_title = Some "Hidden"
              ; pg_extra =
                  [ "block/updated-at", Int64 30
                  ; "logseq.property/hide?", Bool true ] }
          ; blocks = [] }
        ; { page =
              { default_page with
                pg_title = Some "Deleted"
              ; pg_extra =
                  [ "block/updated-at", Int64 40
                  ; "logseq.property/deleted-at", Int64 1 ] }
          ; blocks = [] } ]
      ()
  in
  let db = db_of conn in
  let view_id = create_view_id conn "all-pages" in
  let option =
    opts [ "view-feature-type", kw "all-pages"
         ; "sorting", sorting [ ("block/updated-at", false) ] ]
  in
  let window =
    Db_view.get_view_data db (Some view_id)
      (opt_add option [ "row-limit", Wire.Int 10 ])
  in
  let full = Db_view.get_view_data db (Some view_id) option in
  check "count matches" (view_count full = view_count window);
  check "count 2" (view_count window = 2);
  check "window = take 10 full"
    (List.filteri (fun i _ -> i < 10) (data_ids full) = data_ids window)

let test_all_pages_count_drops_after_delete () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        (List.map
           (fun (t, ts) ->
              { page =
                  { default_page with
                    pg_title = Some t
                  ; pg_extra = [ "block/updated-at", Int64 ts ] }
              ; blocks = [] })
           [ ("Alpha", 10); ("Beta", 20); ("Gamma", 30) ])
      ()
  in
  let db = db_of conn in
  let view_id = create_view_id conn "all-pages" in
  let option =
    opts [ "view-feature-type", kw "all-pages"
         ; "sorting", sorting [ ("block/updated-at", false) ] ]
  in
  let before =
    Db_view.get_view_data db (Some view_id)
      (opt_add option [ "row-limit", Wire.Int 10 ])
  in
  let gamma = Option.get (find_page_by_title db "Gamma") in
  transact_maps conn
    [ [ ("db/id", Int64 gamma.id); ("logseq.property/deleted-at", Int64 1) ] ];
  let db' = db_of conn in
  let after =
    Db_view.get_view_data db' (Some view_id)
      (opt_add option [ "row-limit", Wire.Int 10 ])
  in
  check "before count 3" (view_count before = 3);
  str_list_eq' "before titles" (result_titles db before)
    [ "Gamma"; "Beta"; "Alpha" ];
  check "after count 2" (view_count after = 2);
  str_list_eq' "after titles" (result_titles db' after) [ "Beta"; "Alpha" ];
  check "count = data length"
    (view_count after = List.length (data_ids after))

let test_all_pages_filter_count_matches_rows () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        (List.map
           (fun (t, ts) ->
              { page =
                  { default_page with
                    pg_title = Some t
                  ; pg_extra = [ "block/updated-at", Int64 ts ] }
              ; blocks = [] })
           [ ("alpha", 1); ("alpine", 2); ("beta", 3) ])
      ()
  in
  let db = db_of conn in
  let view_id = create_view_id conn "all-pages" in
  let option =
    opts [ "view-feature-type", kw "all-pages"
         ; "sorting", sorting [ ("block/title", true) ] ]
  in
  let unfiltered =
    Db_view.get_view_data db (Some view_id)
      (opt_add option [ "row-limit", Wire.Int 10 ])
  in
  let filtered =
    Db_view.get_view_data db (Some view_id)
      (opt_add option
         [ "row-limit", Wire.Int 10
         ; "filters",
           filters ~or_:false [ clause "block/title" "text-contains" (Wire.String "alp") ] ])
  in
  check "unfiltered count 3" (view_count unfiltered = 3);
  check "filtered count 2 = rows"
    (view_count filtered = 2 && List.length (data_ids filtered) = 2);
  str_list_eq' "filtered titles" (result_titles db filtered) [ "alpha"; "alpine" ]

(* bug 39: switching a created-at filter to :before while it holds a date
   drops the match, so the frontend persists [:block/created-at :before].
   cljs compile-filter-clause destructures that clause to match=nil —
   eid-clause-match? returns true, i.e. the clause is a no-op, not an error. *)
let test_all_pages_matchless_filter_clause_is_noop () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        (List.map
           (fun (t, ts) ->
              { page =
                  { default_page with
                    pg_title = Some t
                  ; pg_extra = [ "block/created-at", Int64 ts ] }
              ; blocks = [] })
           [ ("alpha", 100); ("beta", 200); ("gamma", 300) ])
      ()
  in
  let view_id = create_view_id conn "all-pages" in
  transact_maps conn
    [ [ ("db/id", Int64 view_id)
      ; ( "logseq.property.table/filters"
        , Map
            [ "or?", Bool false
            ; "filters", Vec [ Vec [ Kw "block/created-at"; Kw "before" ] ] ] ) ] ];
  let db = db_of conn in
  let r =
    Db_view.get_view_data db (Some view_id)
      (opts [ "view-feature-type", kw "all-pages" ])
  in
  check "matchless before clause keeps all rows" (view_count r = 3)

(* bug 39: the same clause with the picked date kept filters by instant
   epoch-ms (a date before every page yields an empty list). *)
let test_all_pages_before_filter_with_instant () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        (List.map
           (fun (t, ts) ->
              { page =
                  { default_page with
                    pg_title = Some t
                  ; pg_extra = [ "block/created-at", Int64 ts ] }
              ; blocks = [] })
           [ ("alpha", 100); ("beta", 200); ("gamma", 300) ])
      ()
  in
  let view_id = create_view_id conn "all-pages" in
  transact_maps conn
    [ [ ("db/id", Int64 view_id)
      ; ( "logseq.property.table/filters"
        , Map
            [ "or?", Bool false
            ; "filters"
            , Vec [ Vec [ Kw "block/created-at"; Kw "before"; Inst 50L ] ] ] ) ] ];
  let db = db_of conn in
  let r =
    Db_view.get_view_data db (Some view_id)
      (opts [ "view-feature-type", kw "all-pages" ])
  in
  check "before a date earlier than every page gives an empty list"
    (view_count r = 0)

let test_all_pages_first_window_instant () =
  let pages =
    List.init 200
      (fun idx ->
         { page =
             { default_page with
               pg_title = Some (Printf.sprintf "Page %d" idx)
             ; pg_extra = [ "block/updated-at", Int64 idx ] }
         ; blocks = [] })
  in
  let conn = create_conn_with_blocks ~pages_and_blocks:pages () in
  let db = db_of conn in
  let view_id = create_view_id conn "all-pages" in
  let w =
    first_window_without_row_hydration db view_id
      (opts [ "view-feature-type", kw "all-pages"
            ; "sorting", sorting [ ("block/updated-at", false) ]
            ; "row-limit", Wire.Int 30 ])
  in
  check "entity-calls <= 3" (w.entity_calls <= 3);
  check "no get-class-objects" (w.class_object_calls = 0);
  check "count 200" (view_count w.result = 200);
  check "data 30" (List.length (data_ids w.result) = 30);
  check "all ids"
    (List.length (data_wire w.result) = List.length (data_ids w.result));
  check "elapsed < 400ms" (w.elapsed_ms < 400.)

let test_class_objects_small_set_sorts_eids () =
  let pages =
    List.init 21
      (fun idx ->
         { page =
             { default_page with
               pg_title = Some (Printf.sprintf "Tag %d" idx)
             ; pg_tags = [ "Topic" ]
             ; pg_extra = [ "block/updated-at", Int64 idx ] }
         ; blocks = [] })
  in
  let conn =
    create_conn_with_blocks
      ~classes: [ ("Topic", { default_class with c_title = Some "Topic" }) ]
      ~pages_and_blocks: pages ()
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let option =
    opts [ "view-feature-type", kw "class-objects"
         ; "view-for-id", Wire.Int class_id
         ; "sorting", sorting [ ("block/updated-at", false) ] ]
  in
  let t0 = Unix.gettimeofday () in
  let window =
    Db_view.get_view_data db (Some view_id)
      (opt_add option [ "row-limit", Wire.Int 26 ])
  in
  let elapsed_ms = (Unix.gettimeofday () -. t0) *. 1000. in
  let full = Db_view.get_view_data db (Some view_id) option in
  check "count 21" (view_count window = 21 && view_count full = 21);
  check "data 21" (List.length (data_ids window) = 21);
  check "window = full" (data_ids full = data_ids window);
  check "elapsed < 50ms" (elapsed_ms < 50.)

(* ---------- src/test/logseq/db/common/view_small_set_sort_test.cljs ---------- *)

(* small-class-without-row-limit-does-not-scan-unrelated-sort-values-test *)
let test_small_class_unlimited_no_index_scan () =
  let unrelated_blocks =
    List.init 1000
      (fun i ->
         { default_block with b_title = Some (Printf.sprintf "Unrelated %d" i) })
  in
  let conn =
    create_conn_with_blocks
      ~classes: [ ("Topic", { default_class with c_title = Some "Topic" }) ]
      ~pages_and_blocks:
        [ { page =
              { default_page with
                pg_title = Some "Tagged 1"
              ; pg_tags = [ "Topic" ]
              ; pg_extra = [ "block/updated-at", Int64 1 ] }
          ; blocks = [] }
        ; { page =
              { default_page with
                pg_title = Some "Tagged 2"
              ; pg_tags = [ "Topic" ]
              ; pg_extra = [ "block/updated-at", Int64 2 ] }
          ; blocks = [] }
        ; { page = { default_page with pg_title = Some "Unrelated" }
          ; blocks = unrelated_blocks } ]
      ()
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  Db_view.index_scans_reset ();
  let result =
    Db_view.get_view_data db (Some view_id)
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id
            ; "sorting", sorting [ ("block/updated-at", false) ] ])
  in
  check "count 2" (view_count result = 2);
  check "titles Tagged 2, Tagged 1"
    (result_titles db result = [ "Tagged 2"; "Tagged 1" ]);
  let scanned =
    Option.value ~default:0
      (Hashtbl.find_opt Db_view.index_scans "block/updated-at")
  in
  check "scanned < 26" (scanned < 26)

(* remaining-rows-keep-the-first-window-order-on-ties-test *)
let test_remaining_rows_keep_first_window_order_on_ties () =
  let pages =
    List.init 25
      (fun i ->
         { page =
             { default_page with
               pg_title = Some (Printf.sprintf "Tagged %d" i)
             ; pg_tags = [ "Topic" ]
             ; pg_extra =
                 [ ( "block/updated-at"
                   , Int64 (if i < 5 then 100 - i else 50) ) ] }
         ; blocks = [] })
  in
  let conn =
    create_conn_with_blocks
      ~classes: [ ("Topic", { default_class with c_title = Some "Topic" }) ]
      ~pages_and_blocks: pages ()
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let option =
    opts [ "view-feature-type", kw "class-objects"
         ; "view-for-id", Wire.Int class_id
         ; "sorting", sorting [ ("block/updated-at", false) ] ]
  in
  let window =
    Db_view.get_view_data db (Some view_id)
      (opt_add option [ "row-limit", Wire.Int 20 ])
  in
  let full = Db_view.get_view_data db (Some view_id) option in
  check "count 25" (view_count window = 25 && view_count full = 25);
  check "window = first 20 of full"
    (data_ids window = subvec (data_ids full) 0 20)

let test_all_pages_first_window_no_full_sort () =
  let pages =
    List.init 2500
      (fun idx ->
         { page =
             { default_page with
               pg_title = Some (Printf.sprintf "Page %d" idx)
             ; pg_extra = [ "block/updated-at", Int64 idx ] }
         ; blocks = [] })
  in
  let conn = create_conn_with_blocks ~pages_and_blocks:pages () in
  let db = db_of conn in
  let view_id = create_view_id conn "all-pages" in
  let option =
    opts [ "view-feature-type", kw "all-pages"
         ; "sorting", sorting [ ("block/updated-at", false) ] ]
  in
  let t0 = Unix.gettimeofday () in
  let window =
    Db_view.get_view_data db (Some view_id)
      (opt_add option [ "row-limit", Wire.Int 30 ])
  in
  let elapsed_ms = (Unix.gettimeofday () -. t0) *. 1000. in
  let full = Db_view.get_view_data db (Some view_id) option in
  check "count 2500" (view_count window = 2500 && view_count full = 2500);
  check "data 30" (List.length (data_ids window) = 30);
  check "window = take 30 full"
    (List.filteri (fun i _ -> i < 30) (data_ids full) = data_ids window);
  check "elapsed < 150ms" (elapsed_ms < 150.)

let test_class_objects_first_window_filters_hidden () =
  let conn =
    create_conn_with_blocks
      ~classes:
        [ ("Parent", { default_class with c_title = Some "Parent" })
        ; ("Child",
           { default_class with
             c_title = Some "Child"
           ; c_extends = [ "Parent" ] }) ]
      ~pages_and_blocks:
        [ { page =
              { default_page with
                pg_title = Some "Visible"
              ; pg_tags = [ "Child" ]
              ; pg_extra = [ "block/updated-at", Int64 10 ] }
          ; blocks = [] }
        ; { page =
              { default_page with
                pg_title = Some "Deleted"
              ; pg_tags = [ "Child" ]
              ; pg_extra =
                  [ "block/updated-at", Int64 20
                  ; "logseq.property/deleted-at", Int64 1 ] }
          ; blocks = [] }
        ; { page =
              { default_page with
                pg_title = Some "Hidden"
              ; pg_tags = [ "Child" ]
              ; pg_extra =
                  [ "block/updated-at", Int64 30
                  ; "logseq.property/hide?", Bool true ] }
          ; blocks = [] }
        ; { page =
              { default_page with
                pg_title = Some "Hidden parent"
              ; pg_extra = [ "logseq.property/hide?", Bool true ] }
          ; blocks =
              [ { default_block with
                  b_title = Some "Nested hidden"
                ; b_tags = [ "Child" ]
                ; b_extra = [ "block/updated-at", Int64 40 ] } ] }
        ; { page = { default_page with pg_title = Some "Visible parent" }
          ; blocks =
              [ { default_block with
                  b_title = Some "Nested visible"
                ; b_tags = [ "Child" ]
                ; b_extra = [ "block/updated-at", Int64 50 ] } ] } ]
      ()
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Parent" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let option =
    opts [ "view-feature-type", kw "class-objects"
         ; "view-for-id", Wire.Int class_id
         ; "sorting", sorting [ ("block/updated-at", false) ] ]
  in
  let full = Db_view.get_view_data db (Some view_id) option in
  let window =
    Db_view.get_view_data db (Some view_id)
      (opt_add option [ "row-limit", Wire.Int 10 ])
  in
  check "count matches" (view_count full = view_count window);
  check "visible titles"
    (List.sort_uniq String.compare (result_titles db window)
     = [ "Nested visible"; "Visible" ]);
  check "window = full" (data_ids full = data_ids window)

let number_prop =
  [ ("user.property/score", { default_property with p_type = "number" }) ]

let test_class_objects_number_property_sort () =
  let conn =
    topic_conn ~properties:number_prop
      (List.map
         (fun (t, s) ->
            { page =
                { default_page with
                  pg_title = Some t
                ; pg_tags = [ "Topic" ]
                ; pg_properties = [ "user.property/score", Int64 s ] }
            ; blocks = [] })
         [ ("A", 2); ("B", 10); ("C", 1) ])
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let option =
    opts [ "view-feature-type", kw "class-objects"
         ; "view-for-id", Wire.Int class_id ]
  in
  let asc =
    Db_view.get_view_data db (Some view_id)
      (opt_add option [ "sorting", sorting [ ("user.property/score", true) ] ])
  in
  let desc =
    Db_view.get_view_data db (Some view_id)
      (opt_add option [ "sorting", sorting [ ("user.property/score", false) ] ])
  in
  let w =
    first_window_without_row_hydration db view_id
      (opt_add option
         [ "sorting", sorting [ ("user.property/score", true) ]
         ; "row-limit", Wire.Int 2 ])
  in
  str_list_eq' "asc" (result_titles db asc) [ "C"; "A"; "B" ];
  str_list_eq' "desc" (result_titles db desc) [ "B"; "A"; "C" ];
  check "window count 3" (view_count w.result = 3);
  str_list_eq' "window titles" (result_titles db w.result) [ "C"; "A" ];
  check "entity-calls <= 3" (w.entity_calls <= 3);
  check "no get-class-objects" (w.class_object_calls = 0)

let test_class_objects_number_sort_first_window_instant () =
  let pages =
    List.init 200
      (fun idx ->
         { page =
             { default_page with
               pg_title = Some (Printf.sprintf "Topic %d" idx)
             ; pg_tags = [ "Topic" ]
             ; pg_extra = [ "block/updated-at", Int64 idx ]
             ; pg_properties = [ "user.property/score", Int64 idx ] }
         ; blocks = [] })
  in
  let conn = topic_conn ~properties:number_prop pages in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let w =
    first_window_without_row_hydration db view_id
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id
            ; "sorting", sorting [ ("user.property/score", false) ]
            ; "row-limit", Wire.Int 30 ])
  in
  check "entity-calls <= 3" (w.entity_calls <= 3);
  check "count 200" (view_count w.result = 200);
  check "data 30" (List.length (data_ids w.result) = 30);
  str_list_eq' "titles"
    (result_titles db w.result)
    (List.init 30 (fun i -> Printf.sprintf "Topic %d" (199 - i)));
  check "elapsed < 400ms" (w.elapsed_ms < 400.)

let test_class_objects_title_is_filter_id_path () =
  let conn =
    topic_conn
      (List.map
         (fun t ->
            { page =
                { default_page with pg_title = Some t; pg_tags = [ "Topic" ] }
            ; blocks = [] })
         [ "A"; "B"; "C" ])
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let w =
    first_window_without_row_hydration db view_id
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id
            ; "sorting", sorting [ ("block/title", true) ]
            ; "filters",
              filters ~or_:false
                [ clause "block/title" "is" (Wire.Set [ Wire.String "B" ]) ] ])
  in
  check "entity-calls <= 3" (w.entity_calls <= 3);
  check "no get-class-objects" (w.class_object_calls = 0);
  str_list_eq' "titles" (result_titles db w.result) [ "B" ];
  check "count 1" (view_count w.result = 1)

let test_class_objects_title_is_not_and_empty_filter () =
  let conn =
    topic_conn
      (List.map
         (fun t ->
            { page =
                { default_page with pg_title = Some t; pg_tags = [ "Topic" ] }
            ; blocks = [] })
         [ "A"; "B"; "C" ])
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let option =
    opts [ "view-feature-type", kw "class-objects"
         ; "view-for-id", Wire.Int class_id
         ; "sorting", sorting [ ("block/title", true) ] ]
  in
  let is_not =
    Db_view.get_view_data db (Some view_id)
      (opt_add option
         [ "filters",
           filters ~or_:false
             [ clause "block/title" "is-not" (Wire.Set [ Wire.String "B" ]) ] ])
  in
  let empty_result =
    Db_view.get_view_data db (Some view_id)
      (opt_add option
         [ "filters",
           filters ~or_:false [ clause "block/title" "is" (kw "empty") ] ])
  in
  str_list_eq' "is-not" (result_titles db is_not) [ "A"; "C" ];
  str_list_eq' "empty" (result_titles db empty_result) []

let test_class_objects_text_contains_and_input () =
  let conn =
    topic_conn
      (List.map
         (fun t ->
            { page =
                { default_page with pg_title = Some t; pg_tags = [ "Topic" ] }
            ; blocks = [] })
         [ "Alpha"; "Alpine"; "Beta" ])
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let option =
    opts [ "view-feature-type", kw "class-objects"
         ; "view-for-id", Wire.Int class_id
         ; "sorting", sorting [ ("block/title", true) ] ]
  in
  let contains =
    first_window_without_row_hydration db view_id
      (opt_add option
         [ "filters",
           filters ~or_:false
             [ clause "block/title" "text-contains" (Wire.String "alp") ] ])
  in
  let input =
    first_window_without_row_hydration db view_id
      (opt_add option [ "input", Wire.String "be" ])
  in
  check "contains entity-calls <= 3" (contains.entity_calls <= 3);
  str_list_eq' "contains" (result_titles db contains.result) [ "Alpha"; "Alpine" ];
  check "input entity-calls <= 3" (input.entity_calls <= 3);
  str_list_eq' "input" (result_titles db input.result) [ "Beta" ]

let test_class_objects_number_filter_and_sort () =
  let conn =
    topic_conn ~properties:number_prop
      (List.map
         (fun (t, s) ->
            { page =
                { default_page with
                  pg_title = Some t
                ; pg_tags = [ "Topic" ]
                ; pg_properties = [ "user.property/score", Int64 s ] }
            ; blocks = [] })
         [ ("A", 2); ("B", 10); ("C", 1); ("D", 7) ])
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let option =
    opts [ "view-feature-type", kw "class-objects"
         ; "view-for-id", Wire.Int class_id
         ; "sorting", sorting [ ("user.property/score", true) ] ]
  in
  let gt =
    Db_view.get_view_data db (Some view_id)
      (opt_add option
         [ "filters",
           filters ~or_:false
             [ clause "user.property/score" "number-gt" (Wire.Int 2) ] ])
  in
  let between =
    Db_view.get_view_data db (Some view_id)
      (opt_add option
         [ "filters",
           filters ~or_:false
             [ clause "user.property/score" "between"
                 (Wire.Array [ Wire.Int 2; Wire.Int 7 ]) ] ])
  in
  let w =
    first_window_without_row_hydration db view_id
      (opt_add option
         [ "filters",
           filters ~or_:false
             [ clause "user.property/score" "number-gt" (Wire.Int 2) ]
         ; "row-limit", Wire.Int 1 ])
  in
  str_list_eq' "gt" (result_titles db gt) [ "D"; "B" ];
  str_list_eq' "between" (result_titles db between) [ "A"; "D" ];
  check "window count 2" (view_count w.result = 2);
  str_list_eq' "window" (result_titles db w.result) [ "D" ];
  check "entity-calls <= 3" (w.entity_calls <= 3)

let test_class_objects_or_and_and_filters () =
  let conn =
    topic_conn ~properties:number_prop
      (List.map
         (fun (t, s) ->
            { page =
                { default_page with
                  pg_title = Some t
                ; pg_tags = [ "Topic" ]
                ; pg_properties = [ "user.property/score", Int64 s ] }
            ; blocks = [] })
         [ ("A", 1); ("B", 5); ("C", 9) ])
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let option =
    opts [ "view-feature-type", kw "class-objects"
         ; "view-for-id", Wire.Int class_id
         ; "sorting", sorting [ ("block/title", true) ] ]
  in
  let or_result =
    Db_view.get_view_data db (Some view_id)
      (opt_add option
         [ "filters",
           filters ~or_:true
             [ clause "block/title" "is" (Wire.Set [ Wire.String "A" ])
             ; clause "user.property/score" "number-gt" (Wire.Int 5) ] ])
  in
  let and_result =
    Db_view.get_view_data db (Some view_id)
      (opt_add option
         [ "filters",
           filters ~or_:false
             [ clause "block/title" "text-contains" (Wire.String "B")
             ; clause "user.property/score" "number-gte" (Wire.Int 5) ] ])
  in
  str_list_eq' "or" (result_titles db or_result) [ "A"; "C" ];
  str_list_eq' "and" (result_titles db and_result) [ "B" ]

let test_time_filter_preserves_order_and_membership () =
  let pages =
    [ "A", 20, ["Parent"; "Child"]; "B", 30, ["Child"]; "C", 10, ["Parent"]
    ; "D", 5, ["Parent"]; "Other", 40, [] ] in
  let conn = create_conn_with_blocks
    ~classes:[ "Parent", { default_class with c_title = Some "Parent" }
             ; "Child", { default_class with c_title = Some "Child"; c_extends = ["Parent"] } ]
    ~pages_and_blocks:(List.map (fun (name, _, tags) ->
        { page = { default_page with pg_title = Some name; pg_tags = tags }
        ; blocks = [] }) pages) () in
  let id = ident_eid (db_of conn) "user.class/Parent" in
  let view = create_view_id conn ~view_for_id:id "class-objects" in
  transact_maps conn (List.map (fun (name, time, _) ->
    [ "db/id", Int64 (eid_of_title (db_of conn) name); "block/updated-at", Int64 time ]) pages);
  let db = db_of conn in
  let run ?(or_ = false) ?(offset = 0) ?(limit = 5) clauses =
    Db_view.get_view_data db (Some view)
      (opts [ "view-feature-type", kw "class-objects"; "view-for-id", Wire.Int id
            ; "filters", filters ~or_ clauses
            ; "sorting", sorting [ "block/title", true; "block/updated-at", false ]
            ; "row-offset", Wire.Int offset; "row-limit", Wire.Int limit ]) in
  let after = clause "block/updated-at" "after" (Wire.Int 20) in
  let before = clause "block/updated-at" "before" (Wire.Int 20) in
  str_list_eq' "inclusive after, title first" (result_titles db (run [after])) ["A"; "B"];
  str_list_eq' "inclusive before" (result_titles db (run [before])) ["A"; "C"; "D"];
  let window = run ~offset:1 ~limit:1 [after] in
  check "count excludes unrelated pages and counts subclasses once" (view_count window = 2);
  str_list_eq' "pagination follows user sort" (result_titles db window) ["B"];
  str_list_eq' "OR keeps matches outside the time range"
    (result_titles db (run ~or_:true [after; clause "block/title" "text-contains" (Wire.String "D")]))
    ["A"; "B"; "D"]

let test_class_objects_ref_filter_first_window_instant () =
  let pages =
    List.init 80
      (fun idx ->
         { page =
             { default_page with pg_title = Some (Printf.sprintf "Page %d" idx) }
         ; blocks =
             [ { default_block with
                 b_title = Some (Printf.sprintf "Obj %d" idx)
               ; b_tags = [ "Topic" ] } ] })
  in
  let conn = topic_conn pages in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let page_0_uuid = uuid_of (Option.get (find_page_by_title db "Page 0")) in
  let w =
    first_window_without_row_hydration db view_id
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id
            ; "sorting", sorting [ ("block/title", true) ]
            ; "filters",
              filters ~or_:false
                [ clause "block/page" "is" (Wire.Set [ Wire.Uuid page_0_uuid ]) ] ])
  in
  check "entity-calls <= 5" (w.entity_calls <= 5);
  str_list_eq' "titles" (result_titles db w.result) [ "Obj 0" ];
  check "elapsed < 400ms" (w.elapsed_ms < 400.)

let test_class_objects_combined_sort_filter_input () =
  let pages =
    List.init 120
      (fun idx ->
         { page =
             { default_page with
               pg_title =
                 Some (Printf.sprintf "%s %d"
                         (if idx mod 2 = 0 then "Keep" else "Skip")
                         idx)
             ; pg_tags = [ "Topic" ]
             ; pg_extra = [ "block/updated-at", Int64 idx ]
             ; pg_properties = [ "user.property/score", Int64 idx ] }
         ; blocks = [] })
  in
  let conn = topic_conn ~properties:number_prop pages in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let w =
    first_window_without_row_hydration db view_id
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id
            ; "sorting", sorting [ ("user.property/score", false) ]
            ; "filters",
              filters ~or_:false
                [ clause "user.property/score" "number-gte" (Wire.Int 40) ]
            ; "input", Wire.String "Keep"
            ; "row-limit", Wire.Int 10 ])
  in
  check "entity-calls <= 3" (w.entity_calls <= 3);
  check "count 40" (view_count w.result = 40);
  str_list_eq' "titles"
    (result_titles db w.result)
    (List.map (Printf.sprintf "Keep %d")
       [ 118; 116; 114; 112; 110; 108; 106; 104; 102; 100 ]);
  check "elapsed < 400ms" (w.elapsed_ms < 400.)

let test_class_objects_missing_sort_value_last () =
  let conn =
    topic_conn ~properties:number_prop
      [ { page =
            { default_page with
              pg_title = Some "With score"
            ; pg_tags = [ "Topic" ]
            ; pg_properties = [ "user.property/score", Int64 3 ] }
        ; blocks = [] }
      ; { page =
            { default_page with pg_title = Some "Without score"; pg_tags = [ "Topic" ] }
        ; blocks = [] } ]
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let result =
    Db_view.get_view_data db (Some view_id)
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id
            ; "sorting", sorting [ ("user.property/score", false) ] ])
  in
  str_list_eq' "missing sorts last"
    (result_titles db result) [ "With score"; "Without score" ]

let test_class_objects_status_closed_value_sort () =
  let conn =
    topic_conn
      (List.map
         (fun (t, s) ->
            { page =
                { default_page with
                  pg_title = Some t
                ; pg_tags = [ "Topic" ]
                ; pg_properties = [ "logseq.property/status", Kw s ] }
            ; blocks = [] })
         [ ("Doing", "logseq.property/status.doing")
         ; ("Todo", "logseq.property/status.todo")
         ; ("Done", "logseq.property/status.done") ])
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let result =
    Db_view.get_view_data db (Some view_id)
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id
            ; "sorting", sorting [ ("logseq.property/status", true) ] ])
  in
  let orders =
    List.filter_map
      (fun id ->
         match Ldb.ent_of_id db id with
         | Some e ->
             (match Ldb.ref_ent e "logseq.property/status" with
              | Some st ->
                  (match Ldb.value st "block/order" with
                   | Some (String o) -> Some o
                   | _ -> None)
              | None -> None)
         | None -> None)
      (data_ids result)
  in
  check "count 3" (view_count result = 3);
  check "orders sorted" (orders = List.sort String.compare orders);
  check "titles"
    (List.sort_uniq String.compare (result_titles db result)
     = [ "Doing"; "Done"; "Todo" ])

let test_all_pages_title_filter_and_sort () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        (List.map
           (fun (t, ts) ->
              { page =
                  { default_page with
                    pg_title = Some t
                  ; pg_extra = [ "block/updated-at", Int64 ts ] }
              ; blocks = [] })
           [ ("alpha", 1); ("alpine", 2); ("beta", 3) ])
      ()
  in
  let db = db_of conn in
  let view_id = create_view_id conn "all-pages" in
  let w =
    first_window_without_row_hydration db view_id
      (opts [ "view-feature-type", kw "all-pages"
            ; "sorting", sorting [ ("block/title", false) ]
            ; "filters",
              filters ~or_:false
                [ clause "block/title" "text-contains" (Wire.String "alp") ] ])
  in
  check "entity-calls <= 3" (w.entity_calls <= 3);
  str_list_eq' "titles" (result_titles db w.result) [ "alpine"; "alpha" ]

let test_class_objects_sort_keeps_missing_sort_value () =
  let conn =
    create_conn_with_blocks
      ~classes: [ ("Topic", { default_class with c_title = Some "Topic" }) ]
      ~pages_and_blocks:
        [ { page =
              { default_page with
                pg_title = Some "With timestamp"
              ; pg_tags = [ "Topic" ]
              ; pg_extra = [ "block/updated-at", Int64 20 ] }
          ; blocks = [] }
        ; { page =
              { default_page with
                pg_title = Some "Without timestamp"
              ; pg_tags = [ "Topic" ]
              ; pg_extra = [ "block/updated-at", Int64 10 ] }
          ; blocks = [] } ]
      ()
  in
  let db = db_of conn in
  let without_ts = Option.get (find_page_by_title db "Without timestamp") in
  let v = Ldb.value without_ts "block/updated-at" in
  ignore
    (Datascript.transact_conn conn
       [ Retract (Entity_id without_ts.id, "block/updated-at", v) ]);
  let db' = db_of conn in
  let class_id = ident_eid db' "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let result =
    Db_view.get_view_data (db_of conn) (Some view_id)
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id
            ; "sorting", sorting [ ("block/updated-at", false) ] ])
  in
  check "count 2" (view_count result = 2);
  check "titles"
    (List.sort_uniq String.compare (result_titles (db_of conn) result)
     = [ "With timestamp"; "Without timestamp" ])

let test_class_objects_row_offset_keeps_missing_sort_value () =
  let conn =
    create_conn_with_blocks
      ~classes: [ ("Topic", { default_class with c_title = Some "Topic" }) ]
      ~pages_and_blocks:
        [ { page =
              { default_page with
                pg_title = Some "With timestamp 1"
              ; pg_tags = [ "Topic" ]
              ; pg_extra = [ "block/updated-at", Int64 10 ] }
          ; blocks = [] }
        ; { page =
              { default_page with
                pg_title = Some "With timestamp 2"
              ; pg_tags = [ "Topic" ]
              ; pg_extra = [ "block/updated-at", Int64 20 ] }
          ; blocks = [] }
        ; { page =
              { default_page with
                pg_title = Some "Without timestamp"
              ; pg_tags = [ "Topic" ]
              ; pg_extra = [ "block/updated-at", Int64 1 ] }
          ; blocks = [] } ]
      ()
  in
  let db = db_of conn in
  let without_ts = Option.get (find_page_by_title db "Without timestamp") in
  let v = Ldb.value without_ts "block/updated-at" in
  ignore
    (Datascript.transact_conn conn
       [ Retract (Entity_id without_ts.id, "block/updated-at", v) ]);
  let db' = db_of conn in
  let class_id = ident_eid db' "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let option =
    opts [ "view-feature-type", kw "class-objects"
         ; "view-for-id", Wire.Int class_id
         ; "sorting", sorting [ ("block/updated-at", false) ] ]
  in
  let db'' = db_of conn in
  let full = Db_view.get_view_data db'' (Some view_id) option in
  let window =
    Db_view.get_view_data db'' (Some view_id)
      (opt_add option [ "row-limit", Wire.Int 2; "row-offset", Wire.Int 2 ])
  in
  str_list_eq' "full titles"
    (result_titles db'' full)
    [ "With timestamp 2"; "With timestamp 1"; "Without timestamp" ];
  check "window count 3" (view_count window = 3);
  str_list_eq' "window" (result_titles db'' window) [ "Without timestamp" ];
  check "subvec" (subvec (data_ids full) 2 3 = data_ids window)

let test_class_objects_simple_is_filter () =
  let conn =
    create_conn_with_blocks
      ~classes: [ ("Topic", { default_class with c_title = Some "Topic" }) ]
      ~pages_and_blocks:
        (List.map
           (fun t ->
              { page =
                  { default_page with pg_title = Some t; pg_tags = [ "Topic" ] }
              ; blocks = [] })
           [ "A"; "B"; "C" ])
      ()
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let result =
    Db_view.get_view_data db (Some view_id)
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id
            ; "filters",
              filters ~or_:false
                [ clause "block/title" "is" (Wire.Set [ Wire.String "B" ]) ] ])
  in
  check "count 1" (view_count result = 1);
  str_list_eq' "titles" (result_titles db result) [ "B" ]

let test_class_objects_groups_by_title () =
  let conn =
    create_conn_with_blocks
      ~classes: [ ("Topic", { default_class with c_title = Some "Topic" }) ]
      ~pages_and_blocks:
        (List.map
           (fun t ->
              { page =
                  { default_page with pg_title = Some t; pg_tags = [ "Topic" ] }
              ; blocks = [] })
           [ "A"; "B" ])
      ()
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  transact_maps conn
    [ op_db_add (Int64 view_id) "logseq.property.view/group-by-property"
        (Kw "block/title") ];
  let result =
    Db_view.get_view_data (db_of conn) (Some view_id)
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id ])
  in
  let group_titles =
    List.filter_map
      (fun w ->
         match w with
         | Wire.Array (g :: _) | Wire.List (g :: _) ->
             (match g with
              | Wire.String s -> Some s
              | Wire.Map _ -> wire_string_field "block/title" (match g with Wire.Map kvs -> kvs | _ -> [])
              | _ -> None)
         | _ -> None)
      (data_wire result)
  in
  str_list_eq' "group titles desc" group_titles [ "B"; "A" ]

let test_class_objects_groups_by_many_values () =
  let conn =
    create_conn_with_blocks
      ~classes:
        [ ("Topic", { default_class with c_title = Some "Topic" })
        ; ("SciFi", { default_class with c_title = Some "Sci-Fi" })
        ; ("Drama", { default_class with c_title = Some "Drama" }) ]
      ~pages_and_blocks:
        [ { page =
              { default_page with
                pg_title = Some "Movie A"
              ; pg_tags = [ "Topic"; "SciFi"; "Drama" ] }
          ; blocks = [] }
        ; { page =
              { default_page with
                pg_title = Some "Movie B"
              ; pg_tags = [ "Topic"; "SciFi" ] }
          ; blocks = [] } ]
      ()
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  transact_maps conn
    [ op_db_add (Int64 view_id) "logseq.property.view/group-by-property"
        (Kw "block/tags") ];
  let result =
    Db_view.get_view_data (db_of conn) (Some view_id)
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id ])
  in
  let group_titles_of w =
    match w with
    | Wire.Array [ g; rows ] | Wire.List [ g; rows ] ->
        let gt =
          match g with
          | Wire.Map kvs -> wire_string_field "block/title" kvs
          | _ -> None
        in
        (match gt with
         | Some t ->
             Some
               ( t
               , List.sort_uniq String.compare
                   (List.filter_map
                      (function
                        | Wire.Int id ->
                            (match Ldb.ent_of_id db id with
                             | Some e ->
                                 (match Ldb.value e "block/title" with
                                  | Some (String s) -> Some s | _ -> None)
                             | None -> None)
                        | _ -> None)
                      (match rows with
                       | Wire.Array rs -> rs
                       | _ -> [])) )
         | None -> None)
    | _ -> None
  in
  let tbl = List.filter_map group_titles_of (data_wire result) in
  let get t = match List.assoc_opt t tbl with Some s -> s | None -> [] in
  check "Sci-Fi group" (get "Sci-Fi" = [ "Movie A"; "Movie B" ]);
  check "Drama group" (get "Drama" = [ "Movie A" ])

let test_all_pages_groups_by_context_tags () =
  let conn =
    create_conn_with_blocks
      ~classes:
        [ ("Topic", { default_class with c_title = Some "Topic" })
        ; ("Project", { default_class with c_title = Some "Project" }) ]
      ~pages_and_blocks:
        [ { page =
              { default_page with pg_title = Some "Alpha"; pg_tags = [ "Topic" ] }
          ; blocks = [] }
        ; { page =
              { default_page with pg_title = Some "Beta"; pg_tags = [ "Topic" ] }
          ; blocks = [] }
        ; { page =
              { default_page with pg_title = Some "Gamma"; pg_tags = [ "Project" ] }
          ; blocks = [] } ]
      ()
  in
  let view_id = create_view_id conn "all-pages" in
  let db = db_of conn in
  let option =
    opts [ "view-feature-type", kw "all-pages"
         ; "group-by-property-ident", kw "block/tags" ]
  in
  let result = Db_view.get_view_data db (Some view_id) option in
  let group_rows w =
    match w with
    | Wire.Array [ g; rows ] | Wire.List [ g; rows ] ->
        let gt =
          match g with Wire.Map kvs -> wire_string_field "block/title" kvs | _ -> None
        in
        (match gt with
         | Some t ->
             Some
               ( t
               , List.sort_uniq String.compare
                   (List.filter_map
                      (function
                        | Wire.Int id ->
                            (match Ldb.ent_of_id db id with
                             | Some e ->
                                 (match Ldb.value e "block/title" with
                                  | Some (String s) -> Some s | _ -> None)
                             | None -> None)
                        | _ -> None)
                      (match rows with Wire.Array rs -> rs | _ -> [])) )
         | None -> None)
    | _ -> None
  in
  let tbl_of r = List.filter_map group_rows (data_wire r) in
  let get tbl t = match List.assoc_opt t tbl with Some s -> s | None -> [] in
  let tbl = tbl_of result in
  check "Topic group" (get tbl "Topic" = [ "Alpha"; "Beta" ]);
  check "Project group" (get tbl "Project" = [ "Gamma" ]);
  let order_of r =
    List.filter_map
      (fun w ->
         match w with
         | Wire.Array (g :: _) | Wire.List (g :: _) ->
             (match g with
              | Wire.Map kvs -> wire_string_field "block/title" kvs
              | _ -> None)
         | _ -> None)
      (data_wire r)
    |> List.filter (fun t -> t = "Project" || t = "Topic")
  in
  str_list_eq' "desc default" (order_of result) [ "Topic"; "Project" ];
  transact_maps conn
    [ op_db_add (Int64 view_id) "logseq.property.view/sort-groups-desc?"
        (Bool false) ];
  let result2 = Db_view.get_view_data (db_of conn) (Some view_id) option in
  str_list_eq' "asc order" (order_of result2) [ "Project"; "Topic" ]

let test_group_sort_ref_values_readable_keys () =
  let conn =
    create_conn_with_blocks
      ~classes:
        [ ("Topic", { default_class with c_title = Some "Topic" })
        ; ("Project", { default_class with c_title = Some "Project" })
        ; ("Item", { default_class with c_title = Some "Item" }) ]
      ~pages_and_blocks:
        [ { page =
              { default_page with pg_title = Some "Alpha"; pg_tags = [ "Topic" ] }
          ; blocks =
              [ { default_block with
                  b_title = Some "Alpha item"; b_tags = [ "Item" ] } ] }
        ; { page =
              { default_page with pg_title = Some "Beta"; pg_tags = [ "Project" ] }
          ; blocks =
              [ { default_block with
                  b_title = Some "Beta item"; b_tags = [ "Item" ] } ] } ]
      ()
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Item" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let page_property = ident_eid db "block/page" in
  let tags_property = ident_eid db "block/tags" in
  transact_maps conn
    [ op_db_add (Int64 view_id) "logseq.property.view/group-by-property"
        (Int64 page_property)
    ; op_db_add (Int64 view_id) "logseq.property.view/sort-groups-by-property"
        (Int64 tags_property) ];
  let result =
    Db_view.get_view_data (db_of conn) (Some view_id)
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id ])
  in
  let order =
    List.filter_map
      (fun w ->
         match w with
         | Wire.Array (g :: _) | Wire.List (g :: _) ->
             (match g with
              | Wire.Map kvs -> wire_string_field "block/title" kvs
              | _ -> None)
         | _ -> None)
      (data_wire result)
  in
  str_list_eq' "readable group order" order [ "Alpha"; "Beta" ]

let test_list_view_one_row_shape () =
  let conn =
    create_conn_with_blocks
      ~classes: [ ("Topic", { default_class with c_title = Some "Topic" }) ]
      ~pages_and_blocks:
        [ { page =
              { default_page with
                pg_title = Some "Tagged page"; pg_tags = [ "Topic" ] }
          ; blocks = [] }
        ; { page = { default_page with pg_title = Some "Block page" }
          ; blocks =
              [ { default_block with
                  b_title = Some "Tagged block"; b_tags = [ "Topic" ] } ] } ]
      ()
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  transact_maps conn
    [ op_db_add (Int64 view_id) "logseq.property.view/group-by-property"
        (Kw "block/page")
    ; op_db_add (Int64 view_id) "logseq.property.view/type"
        (Kw "logseq.property.view/type.list") ];
  let result =
    Db_view.get_view_data (db_of conn) (Some view_id)
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id ])
  in
  check "count 2" (view_count result = 2);
  check "all partitions are [uuid, map rows]"
    (List.for_all
       (fun w ->
          match w with
          | Wire.Array [ _g; parts ] | Wire.List [ _g; parts ] ->
              (match parts with
               | Wire.Array ps | Wire.List ps ->
                   List.for_all
                     (fun p ->
                        match p with
                        | Wire.Array [ crumb; rows ]
                        | Wire.List [ crumb; rows ] ->
                            (match crumb with
                             | Wire.Uuid _ ->
                                 (match rows with
                                  | Wire.Array rs | Wire.List rs ->
                                      List.for_all
                                        (function Wire.Map _ -> true | _ -> false)
                                        rs
                                  | _ -> false)
                             | _ -> false)
                        | _ -> false)
                     ps
               | _ -> false)
          | _ -> false)
       (data_wire result))

let test_linked_references_no_crash_missing_ident () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Foo" }; blocks = [] }
        ; { page = { default_page with pg_title = Some "Bar" }; blocks = [] } ]
      ()
  in
  let db = db_of conn in
  let foo_id = eid_of_title db "Foo" in
  let bar_id = eid_of_title db "Bar" in
  transact_maps conn [ op_db_add (Int64 bar_id) "block/refs" (Int64 foo_id) ];
  let view_id = create_view_id conn ~view_for_id:foo_id "linked-references" in
  let result =
    Db_view.get_view_data (db_of conn) (Some view_id)
      (opts [ "view-feature-type", kw "linked-references"
            ; "view-for-id", Wire.Int foo_id ])
  in
  check "count is int" (view_count result >= 0);
  check "bar in data" (List.mem bar_id (data_ids result))

let test_reference_filter_frequency_order () =
  let conn = create_conn_with_blocks ~pages_and_blocks:
    (List.map (fun name ->
       {page = {default_page with pg_title = Some name};
        blocks = if name = "Ref A" || name = "Ref B" then
          [{default_block with b_title = Some "Reference"}] else []})
       ["Target"; "Ref A"; "Ref B"; "Zebra"; "Alpha"]) () in
  let db = db_of conn in
  let target = eid_of_title db "Target" in
  let blocks = List.map (fun page ->
    let page_id = eid_of_title db page in
    let id = List.hd (Ldb.get_block_children_ids db page_id) in
    Option.get (Ldb.ent_of_id db id)) ["Ref A"; "Ref B"] in
  List.iter2 (fun (block : entity) tag ->
    transact_maps conn [op_db_add (Int64 block.id) "block/refs" (Int64 target);
      op_db_add (Int64 block.id) "block/refs" (Int64 (eid_of_title db tag))])
    blocks ["Zebra"; "Alpha"];
  let db = db_of conn in
  let blocks = List.map (fun (block : entity) -> Option.get (Ldb.ent_of_id db block.id)) blocks in
  let expected = ["Ref A",1; "Ref B",1; "Zebra",1; "Alpha",1] in
  let relevant = List.filter (fun (title, _) -> List.mem_assoc title expected) in
  let counts = Db_view.get_ref_pages_count db target blocks [] |> Option.get
    |> List.map (fun ((_, title), n) -> Option.get title, n) in
  check "View counts retain first-reference ties, not alphabetic order"
    (relevant counts = expected);
  check "Reference API retains the same tied counts"
    (relevant (Db_reference.get_ref_pages_count db target blocks []) = expected);
  check "View counts are descending"
    (counts = List.stable_sort (fun (_, a) (_, b) -> compare b a) counts);
  check "Empty references keep the nil view count result"
    (Db_view.get_ref_pages_count db target [] [] = None);
  check "Empty reference API counts stay empty"
    (Db_reference.get_ref_pages_count db target [] [] = [])

let test_groups_page_level_linked_references () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Target" }; blocks = [] }
        ; { page = { default_page with pg_title = Some "Referring page" }
          ; blocks = [] } ]
      ()
  in
  let db = db_of conn in
  let target_id = eid_of_title db "Target" in
  let referring = Option.get (find_page_by_title db "Referring page") in
  let referring_uuid = uuid_of referring in
  let view_id = create_view_id conn ~view_for_id:target_id "linked-references" in
  transact_maps conn
    [ op_db_add (Int64 referring.id) "block/refs" (Int64 target_id)
    ; op_db_add (Int64 view_id) "logseq.property.view/type"
        (Kw "logseq.property.view/type.list")
    ; op_db_add (Int64 view_id) "logseq.property.view/group-by-property"
        (Kw "block/page") ];
  let result =
    Db_view.get_view_data (db_of conn) (Some view_id)
      (opts [ "view-feature-type", kw "linked-references"
            ; "view-for-id", Wire.Int target_id ])
  in
  match data_wire result with
  | [ (Wire.Array [ group; partitions ]) ] | [ (Wire.List [ group; partitions ]) ] ->
      (let guuid =
         match group with
         | Wire.Map kvs ->
             (match List.assoc_opt (kw "block/uuid") kvs with
              | Some (Wire.Uuid u) -> Some u
              | _ -> None)
         | _ -> None
       in
       check "group uuid = referring page uuid" (guuid = Some referring_uuid);
       (match partitions with
        | Wire.Array [ (Wire.Array [ crumb; rows ]) ]
        | Wire.List [ (Wire.List [ crumb; rows ]) ] ->
            check "breadcrumb uuid"
              (crumb = Wire.Uuid referring_uuid);
            (match rows with
             | Wire.Array [ row ] | Wire.List [ row ] ->
                 check "row db/id"
                   (match row with
                    | Wire.Map _ ->
                        Wire.get "db/id" row = Some (Wire.Int referring.id)
                        && Wire.get "block/parent" row = Some Wire.Nil
                    | _ -> false)
             | _ -> check "one row" false)
        | _ -> check "one partition" false))
  | _ -> check "single group" false

let test_linked_class_window_counts_page_links_only () =
  let page title tags =
    { page = {default_page with pg_title=Some title; pg_tags=tags}; blocks=[] } in
  let conn = create_conn_with_blocks
    ~classes:["Topic", {default_class with c_title=Some "Topic"}]
    ~pages_and_blocks:[page "Tagged" ["Topic"]; page "Mention" []; page "Another" []] () in
  let target = ident_eid (db_of conn) "user.class/Topic" in
  let view = create_view_id conn ~view_for_id:target "linked-references" in
  let reference title =
    let source = eid_of_title (db_of conn) title in
    transact_maps conn [op_db_add (Int64 source) "block/refs" (Int64 target)] in
  let linked () =
    Db_view.get_view_data (db_of conn) (Some view)
      (opts ["view-feature-type", kw "linked-references"; "view-for-id", Wire.Int target;
             "row-limit", Wire.Int 1]) in
  reference "Tagged";
  let empty = linked () in
  check "Class objects must not inflate an empty Linked References section"
    (view_count empty = 0 && data_wire empty = []);
  reference "Mention";
  reference "Another";
  let result = linked () in
  check "The first window counts all real page mentions, including later rows"
    (view_count result = 2 && List.length (data_wire result) = 1)

let test_linked_references_row_limit_keeps_total () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Target" }; blocks = [] }
        ; { page = { default_page with pg_title = Some "Ref A" }; blocks = [] }
        ; { page = { default_page with pg_title = Some "Ref B" }; blocks = [] } ]
      ()
  in
  let db = db_of conn in
  let target_id = eid_of_title db "Target" in
  let a = eid_of_title db "Ref A" in
  let b = eid_of_title db "Ref B" in
  let view_id = create_view_id conn ~view_for_id:target_id "linked-references" in
  transact_maps conn
    [ op_db_add (Int64 a) "block/refs" (Int64 target_id)
    ; op_db_add (Int64 b) "block/refs" (Int64 target_id)
    ; op_db_add (Int64 view_id) "logseq.property.view/type"
        (Kw "logseq.property.view/type.list")
    ; op_db_add (Int64 view_id) "logseq.property.view/group-by-property"
        (Kw "block/page") ];
  let result =
    Db_view.get_view_data (db_of conn) (Some view_id)
      (opts
         [ "view-feature-type", kw "linked-references"
         ; "view-for-id", Wire.Int target_id
         ; "row-limit", Wire.Int 1 ])
  in
  check "row-limit keeps the index total" (view_count result = 2);
  check "row-limit returns one group" (List.length (data_wire result) = 1);
  let check_filter ident value =
    ignore (Datascript.transact_conn conn [Add (Entity_id target_id, ident, Ref value)]);
    check "Reference filter is stored on the owner"
      (Db_view.get_filters (Option.get (Ldb.ent_of_id (db_of conn) target_id)) <> None);
    let filtered limit =
      Db_view.get_view_data (db_of conn) (Some view_id)
        (opts (["view-feature-type", kw "linked-references";
                "view-for-id", Wire.Int target_id] @ limit)) in
    let full = filtered [] in
    let window = filtered ["row-limit", Wire.Int 1] in
    check "Reference filters keep the same total with and without a row limit"
      (view_count window = view_count full)
  in
  check_filter "logseq.property.linked-references/includes" a

let test_class_objects_ref_filter_fast_path () =
  let conn =
    create_conn_with_blocks
      ~classes: [ ("Topic", { default_class with c_title = Some "Topic" }) ]
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Page A" }
          ; blocks =
              [ { default_block with
                  b_title = Some "Obj A"; b_tags = [ "Topic" ] } ] }
        ; { page = { default_page with pg_title = Some "Page B" }
          ; blocks =
              [ { default_block with
                  b_title = Some "Obj B"; b_tags = [ "Topic" ] } ] } ]
      ()
  in
  let db = db_of conn in
  let obj_a_id = (Option.get (find_page_by_title db "Obj A")).id in
  let obj_b_id = (Option.get (find_page_by_title db "Obj B")).id in
  let page_a_uuid =
    uuid_of (Option.get (find_page_by_title db "Page A"))
  in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  let is_result =
    Db_view.get_view_data db (Some view_id)
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id
            ; "filters",
              filters ~or_:false
                [ clause "block/page" "is" (Wire.Set [ Wire.Uuid page_a_uuid ]) ] ])
  in
  let is_not_result =
    Db_view.get_view_data db (Some view_id)
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id
            ; "filters",
              filters ~or_:false
                [ clause "block/page" "is-not" (Wire.Set [ Wire.Uuid page_a_uuid ]) ] ])
  in
  str_list_eq' "is titles" (result_titles db is_result) [ "Obj A" ];
  str_list_eq' "is-not titles" (result_titles db is_not_result) [ "Obj B" ];
  int_list_eq "is ids" (wire_set_of_ids (data_ids is_result)) [ obj_a_id ];
  int_list_eq "is-not ids" (wire_set_of_ids (data_ids is_not_result)) [ obj_b_id ]

let test_class_objects_groups_by_number_sorts_numerically () =
  let conn =
    create_conn_with_blocks
      ~classes: [ ("Topic", { default_class with c_title = Some "Topic" }) ]
      ~properties: number_prop
      ~pages_and_blocks:
        (List.map
           (fun (t, s) ->
              { page =
                  { default_page with
                    pg_title = Some t
                  ; pg_tags = [ "Topic" ]
                  ; pg_properties = [ "user.property/score", Int64 s ] }
              ; blocks = [] })
           [ ("A", 2); ("B", 10); ("C", 1) ])
      ()
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  transact_maps conn
    [ op_db_add (Int64 view_id) "logseq.property.view/group-by-property"
        (Kw "user.property/score") ];
  let opt =
    opts [ "view-feature-type", kw "class-objects"
         ; "view-for-id", Wire.Int class_id ]
  in
  let num_of w =
    match w with
    | Wire.Int n -> Some n
    | Wire.Float f -> Some (int_of_float f)
    | Wire.Map kvs ->
        (match wire_string_field "logseq.property/value" kvs with
         | Some s -> (try Some (int_of_string s) with _ -> None)
         | None -> None)
    | _ -> None
  in
  let groups r =
    List.filter_map
      (fun w ->
         match w with
         | Wire.Array (g :: _) | Wire.List (g :: _) -> num_of g
         | _ -> None)
      (data_wire r)
  in
  let desc_groups = groups (Db_view.get_view_data (db_of conn) (Some view_id) opt) in
  transact_maps conn
    [ op_db_add (Int64 view_id) "logseq.property.view/sort-groups-desc?"
        (Bool false) ];
  let asc_groups =
    groups (Db_view.get_view_data (db_of conn) (Some view_id) opt)
  in
  int_list_eq "desc numeric" desc_groups [ 10; 2; 1 ];
  int_list_eq "asc numeric" asc_groups [ 1; 2; 10 ]

let test_missing_and_placeholder_sort_values_stay_last () =
  let conn = topic_conn ~properties:number_prop
    (List.map (fun (title, properties) ->
      {page = {default_page with pg_title = Some title; pg_tags = ["Topic"]; pg_properties = properties}; blocks = []})
      ["Early", ["user.property/score", Int64 1];
       "Late", ["user.property/score", Int64 3]; "Cleared", []; "Missing", []]) in
  let cleared = Option.get (Ldb.get_page (db_of conn) (String "cleared")) in
  ignore (Datascript.transact_conn_string conn (Printf.sprintf
    "[[:db/add %d :user.property/score :logseq.property/empty-placeholder]]" cleared.id));
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
  List.iter (fun asc ->
    let entities = List.map (fun title -> Option.get (Ldb.get_page db (String title))) ["Early"; "Late"; "Cleared"; "Missing"] in
    let sorted = Db_view.sort_entities db [Db_view.{s_id = "user.property/score"; s_asc = asc}; Db_view.{s_id = "block/title"; s_asc = true}] entities in
    str_list_eq' "query rows keep cleared and missing last"
      (List.filter_map (fun entity -> Ldb.string_value entity "block/title") sorted)
      ((if asc then ["Early"; "Late"] else ["Late"; "Early"]) @ ["Cleared"; "Missing"]);
    let result = Db_view.get_view_data db (Some view_id)
      (opts ["view-feature-type", kw "class-objects"; "view-for-id", Wire.Int class_id;
             "sorting", sorting ["user.property/score", asc; "block/title", true]]) in
    str_list_eq' "cleared and missing remain last" (result_titles db result)
      ((if asc then ["Early"; "Late"] else ["Late"; "Early"]) @ ["Cleared"; "Missing"])) [true; false]

let test_unlinked_mentions_keep_order_and_follow_snapshot () =
  let conn = create_conn () in
  ignore (Datascript.transact_conn_string conn
    "[{:db/id -1 :block/title \"Needle\" :block/name \"needle\" :block/alias -2}
      {:db/id -2 :block/title \"Λόγος\" :block/name \"λόγος\"}
      {:block/title \"Z [needle] discussion\"}
      {:block/title \"A NEEDLE\"}
      {:block/title \"B ΛΌΓΟΣ\"}
      {:block/title \"C needle\" :block/refs -1}
      {:block/title \"D needle\" :block/page -2}]");
  let before = db_of conn in
  let page = Option.get (Ldb.get_page before (String "needle")) in
  let titles db =
    Db_view.get_unlinked_references db page.id
    |> List.filter_map (fun e -> Ldb.string_value e "block/title")
  in
  let expected = ["A NEEDLE"; "B ΛΌΓΟΣ"; "Z [needle] discussion"] in
  str_list_eq' "ordered aliases and excluded links" (titles before) expected;
  str_list_eq' "repeat expansion" (titles before) expected;
  ignore (Datascript.transact_conn_string conn "[{:block/title \"F needle\"}]");
  str_list_eq' "new snapshot includes the edit" (titles (db_of conn))
    ["A NEEDLE"; "B ΛΌΓΟΣ"; "F needle"; "Z [needle] discussion"];
  str_list_eq' "prior snapshot unchanged" (titles before) expected

let test_unlinked_references_ignore_node_ids_and_match_aliases () =
  let conn = create_conn () in
  ignore (Datascript.transact_conn_string conn
    "[{:db/id -1 :block/title \"aa\" :block/name \"aa\"}
      {:block/title \"[[aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa]]\"}
      {:block/title \"a[[aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa]]a\"}
      {:block/title \"plain aa\"}
      {:db/id -2 :block/title \"λόγος\" :block/name \"λόγος\" :block/alias -3}
      {:db/id -3 :block/title \"Logos\" :block/name \"logos\"}
      {:block/title \"Logos is a rational form of discourse\"}]");
  let db = db_of conn in
  List.iter (fun (page, expected) ->
    let page = Option.get (Ldb.get_page db (String page)) in
    let titles = Db_view.get_unlinked_references db page.id |> List.filter_map (fun e -> Ldb.string_value e "block/title") in
    str_list_eq' "unlinked titles" titles [expected])
    ["aa", "plain aa"; "λόγος", "Logos is a rational form of discourse"; "logos", "Logos is a rational form of discourse"]

let parity_conn () =
  topic_conn
    ~properties:["user.property/note", {default_property with p_type = "default"};
                 "user.property/score", {default_property with p_type = "number"}]
    (List.map (fun (title, properties) ->
      {page = {default_page with pg_title = Some title; pg_tags = ["Topic"]; pg_properties = properties}; blocks = []})
      ["Apple", ["user.property/note", Str "APPLE"; "user.property/score", Int64 0];
       "Orange", ["user.property/note", Str "Orange"; "user.property/score", Int64 10];
       "Missing", []])

let parity_options db feature =
  let scope = if feature = "query-result" then
      ["query-entity-ids", Wire.Array (List.map (fun title ->
        Wire.Int (Option.get (Ldb.get_page db (String title))).id) ["apple"; "orange"; "missing"])]
    else ["view-for-id", Wire.Int (ident_eid db "user.class/Topic")] in
  opts (["view-feature-type", kw feature; "sorting", sorting ["block/title", true]] @ scope)

let test_text_not_contains_uses_case_folded_content () =
  let conn = parity_conn () in
  let db = db_of conn in
  List.iter (fun feature ->
  let view = create_view_id conn feature in
  let result = Db_view.get_view_data (db_of conn) (Some view)
    (opt_add (parity_options db feature)
       ["filters", filters [clause "user.property/note" "text-not-contains" (Wire.String "apple")]]) in
  str_list_eq' "negative text filter uses the same case folding as contains"
    (result_titles (db_of conn) result) ["Missing"; "Orange"])
    ["query-result"; "class-objects"]

let test_text_filters_ignore_missing_ref_content () =
  let conn = parity_conn () in
  let apple = Option.get (Ldb.get_page (db_of conn) (String "apple")) in
  ignore (Datascript.transact_conn_string conn (Printf.sprintf
    "[[:db/add %d :user.property/note :logseq.property/empty-placeholder]]" apple.id));
  List.iter (fun feature ->
    let view = create_view_id conn feature in
    let db = db_of conn in
    let result = Db_view.get_view_data db (Some view)
      (opt_add (parity_options db feature)
         ["filters", filters [clause "user.property/note" "text-not-contains" (Wire.String "")]]) in
    str_list_eq' "an empty text match does not match nil content"
      (result_titles db result) ["Apple"; "Missing"])
    ["query-result"; "class-objects"]

let test_false_scalar_does_not_pass_number_or_text_filters () =
  let conn = parity_conn () in
  let apple = Option.get (Ldb.get_page (db_of conn) (String "apple")) in
  let orange = Option.get (Ldb.get_page (db_of conn) (String "orange")) in
  ignore (Datascript.transact_conn_string conn (Printf.sprintf
    "[[:db/add %d :user.property/raw false] [:db/add %d :user.property/raw true]]" apple.id orange.id));
  let view = create_view_id conn "query-result" in
  let db = db_of conn in
  List.iter (fun (operator, matched) ->
    let result = Db_view.get_view_data db (Some view)
      (opt_add (parity_options db "query-result")
         ["filters", filters [clause "user.property/raw" operator matched]]) in
    str_list_eq' "false scalar is excluded by the source's when guard"
      (result_titles db result) ["Orange"])
    ["number-gte", Wire.Int 0; "text-contains", Wire.String ""]

let test_sort_comparison_keeps_different_scalar_types_tied () =
  List.iter (fun (left, right) ->
    List.iter (fun asc ->
      check "incomparable scalar types tie instead of numeric coercion"
        (Db_view.compare_sort_values (Some left) (Some right) asc = 0)) [true; false])
    [Datascript.String "2", Datascript.Int64 10L;
     Datascript.Bool true, Datascript.String "";
     Datascript.Bool false, Datascript.Int64 1L]

let test_query_ref_set_filter_matches_raw_ref_datoms () =
  let conn = parity_conn () in
  let db = db_of conn in
  let apple = Option.get (Ldb.get_page db (String "apple")) in
  let note = Option.get (Ldb.ref_ent apple "user.property/note") in
  let note_uuid = match Ldb.value note "block/uuid" with Some (Uuid uuid) -> uuid | _ -> failwith "Missing value UUID" in
  let view = create_view_id conn "query-result" in
  List.iter (fun (operator, expected) ->
    let db = db_of conn in
    let result = Db_view.get_view_data db (Some view)
      (opt_add (parity_options db "query-result")
        ["filters", filters [clause "user.property/note" operator (Wire.Set [Wire.Uuid note_uuid])]]) in
    str_list_eq' "query ref membership uses the entity id carried by a Ref datom"
      (result_titles db result) expected)
    ["is", ["Apple"]; "is-not", ["Missing"; "Orange"]]

let test_grouped_closed_value_filter_matches_equal_contents () =
  let conn =
    topic_conn
      ~properties:
        [ ("user.property/note", { default_property with p_type = "default" }) ]
      (List.map
         (fun (title, note) ->
            { page =
                { default_page with
                  pg_title = Some title
                ; pg_tags = [ "Topic" ]
                ; pg_properties = [ "user.property/note", Str note ] }
            ; blocks = [] })
         [ ("Alpha", "Open"); ("Beta", "Open"); ("Gamma", "Closed") ])
  in
  let class_id = ident_eid (db_of conn) "user.class/Topic" in
  let view = create_view_id conn ~view_for_id:class_id "class-objects" in
  let db = db_of conn in
  let alpha = Option.get (Ldb.get_page db (String "alpha")) in
  let note = Option.get (Ldb.ref_ent alpha "user.property/note") in
  let note_uuid =
    match Ldb.value note "block/uuid" with
    | Some (Uuid uuid) -> uuid
    | _ -> failwith "Missing value UUID"
  in
  let result =
    Db_view.get_view_data db (Some view)
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id
            ; "group-by-property-ident", kw "user.property/note"
            ; "filters",
              filters ~or_:false
                [ clause "user.property/note" "is" (Wire.Set [ Wire.Uuid note_uuid ]) ] ])
  in
  let grouped_ids =
    List.concat_map
      (fun w ->
         match w with
         | Wire.Array [ _group; Wire.Array rows ]
         | Wire.List [ _group; Wire.Array rows ] ->
             List.filter_map (function Wire.Int id -> Some id | _ -> None) rows
         | _ -> [])
      (data_wire result)
  in
  let titles =
    List.sort_uniq String.compare
      (List.filter_map
         (fun id ->
            match Ldb.ent_of_id db id with
            | Some e ->
                (match Ldb.value e "block/title" with
                 | Some (String title) -> Some title
                 | _ -> None)
            | None -> None)
         grouped_ids)
  in
  check "count includes every content match" (view_count result = 2);
  str_list_eq' "group rows include every content match" titles [ "Alpha"; "Beta" ]

let test_code_language_case () =
  let conn = parity_conn () in
  let ident = "logseq.property.code/lang" in
  List.iter (fun (title, lang) ->
    let row = Option.get (Ldb.get_page (db_of conn) (String title)) in
    ignore (Datascript.transact_conn_string conn
      (Printf.sprintf "[[:db/add %d :%s %S]]" row.id ident lang)))
    ["apple", "go"; "orange", "Go"; "missing", "PowerShell"];
  let view = create_view_id conn ~view_for_id:(ident_eid (db_of conn) "user.class/Topic") "class-objects" in
  let choices = Db_view.get_property_values (db_of conn) ident ~view_id:(Some view) ~query_entity_ids:None in
  check "Code Mode offers one choice per language" (List.length choices = 2);
  let query_choices = Db_view.get_property_values (db_of conn) ident ~view_id:None ~query_entity_ids:None in
  str_list_eq' "Query Builder keeps exact language spellings"
    (List.filter_map (fun choice -> match Wire.get "value" choice with
       | Some (Wire.String lang) -> Some lang | _ -> None) query_choices |> List.sort String.compare)
    ["Go"; "PowerShell"; "go"];
  List.iter (fun feature ->
    let view = create_view_id conn feature in
    let db = db_of conn in
    let titles op lang =
      let selection = Wire.Set [Wire.String lang] in
      Db_view.get_view_data db (Some view) (opt_add (parity_options db feature)
        ["filters", filters [clause ident op selection]]) |> result_titles db in
    str_list_eq' (feature ^ " matches both spellings") (titles "is" "Go") ["Apple"; "Orange"];
    str_list_eq' (feature ^ " excludes both spellings") (titles "is-not" "go") ["Missing"];
    str_list_eq' (feature ^ " reads saved lowercase filters") (titles "is" "powershell") ["Missing"])
    ["query-result"; "class-objects"]

let test_boolean_filters_preserve_clojure_truthiness () =
  let conn = parity_conn () in
  List.iter (fun feature ->
    let view = create_view_id conn feature in
    let db = db_of conn in
    let result = Db_view.get_view_data db (Some view)
      (opt_add (parity_options db feature)
         ["filters", filters [clause "user.property/score" "is" (Wire.Bool true)]]) in
    str_list_eq' (feature ^ " keeps zero as a present truthy value")
      (result_titles db result) ["Apple"; "Orange"])
    ["query-result"; "class-objects"]

(* ---------- suite ---------- *)

let test_node_choices_keep_distinct_targets () =
  let ident = "user.property/reviewer" in
  let conn = topic_conn ~properties:[ident, {default_property with p_type = "node"}]
    (List.map (fun title ->
       {page = {default_page with pg_title = Some title; pg_tags = ["Topic"]};
        blocks = [{default_block with b_title = Some "Review"}]}) ["Alpha"; "Beta"]) in
  let db = db_of conn in
  List.iter (fun title ->
    let owner = Option.get (Ldb.get_page db (String title)) in
    let target = List.hd (Ldb.get_block_children_ids db owner.id) in
    ignore (Datascript.transact_conn_string conn (Printf.sprintf
      "[[:db/add %d :user.property/reviewer %d]]" owner.id target))) ["alpha"; "beta"];
  let view = create_view_id conn ~view_for_id:(ident_eid db "user.class/Topic") "class-objects" in
  List.iter (fun view_id ->
    let choices = Db_view.get_property_values (db_of conn) ident ~view_id ~query_entity_ids:None in
    check "two same-title nodes remain separately selectable"
      (match choices with
       | [a; b] -> Wire.get "value" a <> Wire.get "value" b
       | _ -> false)) [None; Some view]

let test_property_value_choices_preserve_numeric_content () =
  let conn = topic_conn ~properties:number_prop
    [{page={default_page with pg_title=Some "Number choice"; pg_tags=["Topic"];
        pg_properties=["user.property/score",Int64 19]};blocks=[]}] in
  let db = db_of conn in
  let page = Option.get (Ldb.get_page db (String "number choice")) in
  let value = Option.get (Ldb.ref_ent page "user.property/score") in
  check "number fixture stores its content in a value entity without a title"
    (Ldb.string_value value "block/title"=None
     && Ldb.value value "logseq.property/value"=Some (Datascript.Int64 19L));
  let choices () = Db_view.get_property_values (db_of conn) "user.property/score"
    ~view_id:None ~query_entity_ids:None in
  let labels () = List.map (fun item -> Wire.get "label" item) (choices ()) in
  check "used numeric property values retain their typed choice labels"
    (labels ()=[Some (Wire.Int 19)]);
  let property = Option.get (Datascript.entity db (Ident "user.property/score")) in
  ignore (Outliner_property.create_property_text_block conn
    ~block_id:(Some (Wire.Int property.id)) "logseq.property/default-value" (Wire.String "5") ());
  check "numeric defaults and used values both appear as typed choice labels"
    (match labels () with
     | [Some (Wire.Int 5);Some (Wire.Int 19)]
     | [Some (Wire.Float 5.);Some (Wire.Int 19)] -> true
     | _ -> false)

let test_class_objects_property_defaults_filter_and_sort () =
  let conn =
    create_conn_with_blocks
      ~classes:
        [ ( "SubTask"
          , { default_class with
              c_title = Some "SubTask"
            ; c_extends = [ "logseq.class/Task" ] } ) ]
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page" }
          ; blocks =
              [ { default_block with
                  b_title = Some "Backlog task"
                ; b_tags = [ "logseq.class/Task" ]
                ; b_properties =
                    [ "logseq.property/status", Kw "logseq.property/status.backlog" ] }
              ; { default_block with
                  b_title = Some "Default task"
                ; b_tags = [ "logseq.class/Task" ] }
              ; { default_block with
                  b_title = Some "Default subtask"
                ; b_tags = [ "SubTask" ] }
              ; { default_block with
                  b_title = Some "Doing task"
                ; b_tags = [ "logseq.class/Task" ]
                ; b_properties =
                    [ "logseq.property/status", Kw "logseq.property/status.doing" ] }
              ; { default_block with
                  b_title = Some "Done task"
                ; b_tags = [ "logseq.class/Task" ]
                ; b_properties =
                    [ "logseq.property/status", Kw "logseq.property/status.done" ] } ] } ]
      ()
  in
  let db = db_of conn in
  let status_prop_id = (ent_of_ref_exn db (Ident "logseq.property/status")).id in
  let todo_id = (ent_of_ref_exn db (Ident "logseq.property/status.todo")).id in
  transact_maps conn
    [ op_db_add (Int64 status_prop_id) "logseq.property/default-value" (Int64 todo_id) ];
  let task_view_data extras =
    let db = db_of conn in
    let class_id = ident_eid db "logseq.class/Task" in
    let view_id = create_view_id conn ~view_for_id:class_id "class-objects" in
    Db_view.get_view_data (db_of conn) (Some view_id)
      (opt_add
         (opts [ "view-feature-type", kw "class-objects"
               ; "view-for-id", Wire.Int class_id ])
         extras)
  in
  let todo_uuid =
    let db = db_of conn in
    let todo = ent_of_ref_exn db (Ident "logseq.property/status.todo") in
    match Ldb.value todo "block/uuid" with
    | Some (Uuid uuid) -> uuid
    | _ -> failwith "missing status.todo uuid"
  in
  let filter_titles c =
    List.sort_uniq String.compare
      (result_titles (db_of conn) (task_view_data [ "filters", filters [ c ] ]))
  in
  str_list_eq' "tasks without a stored status match their Todo default"
    (filter_titles
       (clause "logseq.property/status" "is" (Wire.Set [ Wire.Uuid todo_uuid ])))
    [ "Default subtask"; "Default task" ];
  str_list_eq' "is-not excludes tasks matching their Todo default"
    (filter_titles
       (clause "logseq.property/status" "is-not" (Wire.Set [ Wire.Uuid todo_uuid ])))
    [ "Backlog task"; "Doing task"; "Done task" ];
  str_list_eq' "a defaulted status is not empty"
    (filter_titles (clause "logseq.property/status" "is" (kw "empty")))
    [];
  let sorted =
    task_view_data [ "sorting", sorting [ ("logseq.property/status", true) ] ]
  in
  let titles = result_titles (db_of conn) sorted in
  check "defaulted tasks sort at the Todo closed-value position"
    (List.length titles = 5
     && List.hd titles = "Backlog task"
     && List.sort_uniq String.compare (subvec titles 1 3)
        = [ "Default subtask"; "Default task" ]
     && subvec titles 3 5 = [ "Doing task"; "Done task" ]);
  let query_view_data extras =
    let db = db_of conn in
    let ids =
      List.map
        (fun title -> Wire.Int (Option.get (find_block_by_content db title)).id)
        [ "Backlog task"; "Default task"; "Default subtask"; "Doing task"; "Done task" ]
    in
    let view_id = create_view_id conn "query-result" in
    Db_view.get_view_data (db_of conn) (Some view_id)
      (opt_add
         (opts [ "view-feature-type", kw "query-result"
               ; "query-entity-ids", Wire.Array ids ])
         extras)
  in
  let query_filtered =
    query_view_data
      [ "filters"
      , filters
          [ clause "logseq.property/status" "is" (Wire.Set [ Wire.Uuid todo_uuid ]) ] ]
  in
  str_list_eq' "advanced-query rows without a stored status match their Todo default"
    (List.sort_uniq String.compare (result_titles (db_of conn) query_filtered))
    [ "Default subtask"; "Default task" ];
  let query_titles =
    result_titles (db_of conn)
      (query_view_data [ "sorting", sorting [ ("logseq.property/status", true) ] ])
  in
  check "advanced-query defaulted rows sort at the Todo closed-value position"
    (List.length query_titles = 5
     && List.hd query_titles = "Backlog task"
     && List.sort_uniq String.compare (subvec query_titles 1 3)
        = [ "Default subtask"; "Default task" ]
     && subvec query_titles 3 5 = [ "Doing task"; "Done task" ])

let test_class_objects_property_default_skips_non_members () =
  let conn =
    topic_conn
      [ { page = { default_page with pg_title = Some "Topic page"; pg_tags = [ "Topic" ] }
        ; blocks = [] } ]
  in
  let db = db_of conn in
  let class_id = ident_eid db "user.class/Topic" in
  let view_id = create_view_id conn "class-objects" ~view_for_id:class_id in
  let result =
    Db_view.get_view_data (db_of conn) (Some view_id)
      (opts [ "view-feature-type", kw "class-objects"
            ; "view-for-id", Wire.Int class_id
            ; "filters"
            , filters [ clause "logseq.property/status" "is" (kw "empty") ] ])
  in
  str_list_eq' "status default only applies to members of the classes that declare it"
    (result_titles (db_of conn) result) [ "Topic page" ]

let test_closed_numeric_property_choices () =
  let conn = topic_conn ~properties:number_prop [] in
  let ident = "user.property/score" in
  let db = db_of conn in
  let property = Option.get (entity db (Ident ident)) in
  check "a number property without closed choices stays unrestricted"
    (Property_maps.property_closed_values db property = Wire.Array []);
  List.iter (fun n ->
    Outliner_property.upsert_closed_value conn ident ~id:None
      ~value:(Wire.String (string_of_int n)) ~description:None ~scoped_class_id:Wire.Nil)
    [19;21];
  let db = db_of conn in
  let property = Option.get (entity db (Ident ident)) in
  let choices = match Property_maps.property_closed_values db property with
    | Wire.Array values -> values | _ -> [] in
  check "saved numeric choices remain available through the property endpoint"
    (List.map (Wire.get "logseq.property/value") choices
     = [Some (Wire.Float 19.);Some (Wire.Float 21.)]);
  check "display property snapshots retain the closed numeric choices"
    (Wire.get "property/closed-values" (Property_maps.display_property_map db property)
     = Some (Wire.Array choices))

let () =
  Alcotest.run "db_view"
    [ ( "view_test"
      , [ Alcotest.test_case "property-window-snapshot-lifetime" `Quick test_property_window_snapshot_lifetime
        ; Alcotest.test_case "class-objects-property-defaults-filter-and-sort" `Quick test_class_objects_property_defaults_filter_and_sort
        ; Alcotest.test_case "class-objects-property-default-skips-non-members" `Quick test_class_objects_property_default_skips_non_members
        ; Alcotest.test_case "closed-numeric-property-choices" `Quick test_closed_numeric_property_choices
        ; Alcotest.test_case "node-choices-keep-distinct-targets" `Quick test_node_choices_keep_distinct_targets
        ; Alcotest.test_case "property-value-choices-preserve-numeric-content" `Quick test_property_value_choices_preserve_numeric_content
        ; Alcotest.test_case "text-not-contains-uses-case-folded-content" `Quick test_text_not_contains_uses_case_folded_content
        ; Alcotest.test_case "query-ref-set-filter-matches-raw-ref-datoms" `Quick test_query_ref_set_filter_matches_raw_ref_datoms
        ; Alcotest.test_case "grouped-closed-value-filter-matches-equal-contents" `Quick test_grouped_closed_value_filter_matches_equal_contents
        ; Alcotest.test_case "text-filters-ignore-missing-ref-content" `Quick test_text_filters_ignore_missing_ref_content
        ; Alcotest.test_case "false-scalars-do-not-pass-number-or-text-filters" `Quick test_false_scalar_does_not_pass_number_or_text_filters
        ; Alcotest.test_case "sort-comparison-keeps-different-scalar-types-tied" `Quick test_sort_comparison_keeps_different_scalar_types_tied
        ; Alcotest.test_case "code-language-case" `Quick test_code_language_case
        ; Alcotest.test_case "boolean-filters-preserve-clojure-truthiness" `Quick test_boolean_filters_preserve_clojure_truthiness
        ; Alcotest.test_case "missing-and-placeholder-sort-values-stay-last" `Quick test_missing_and_placeholder_sort_values_stay_last
        ; Alcotest.test_case "unlinked references keep order and follow edits" `Quick
            test_unlinked_mentions_keep_order_and_follow_snapshot
        ; Alcotest.test_case "unlinked-references-ignore-node-ids-and-match-aliases" `Quick test_unlinked_references_ignore_node_ids_and_match_aliases
        ; Alcotest.test_case
            "get-view-data-journals-returns-ordered-compact-index-test" `Quick
            test_journals_ordered_compact_index
        ; Alcotest.test_case
            "get-view-data-all-pages-sorts-and-filters-hidden-test" `Quick
            test_all_pages_sorts_and_filters_hidden
        ; Alcotest.test_case
            "journal-window-excludes-future-journals-with-aliases-test" `Quick
            test_journal_window_excludes_future_with_aliases
        ; Alcotest.test_case
            "small-class-window-does-not-scan-unrelated-sort-values-test"
            `Quick test_small_class_window_no_unrelated_scan
        ; Alcotest.test_case "get-view-data-all-pages-title-sort-test" `Quick
            test_all_pages_title_sort
        ; Alcotest.test_case
            "get-view-data-all-pages-row-limit-keeps-full-count-test" `Quick
            test_all_pages_row_limit_keeps_full_count
        ; Alcotest.test_case
            "get-view-data-class-objects-row-limit-keeps-full-count-test"
            `Quick test_class_objects_row_limit_keeps_full_count
        ; Alcotest.test_case
            "get-view-data-all-pages-row-offset-returns-the-scrolled-window-test"
            `Quick test_all_pages_row_offset_scrolled_window
        ; Alcotest.test_case
            "get-view-data-class-objects-row-offset-returns-the-scrolled-window-test"
            `Quick test_class_objects_row_offset_scrolled_window
        ; Alcotest.test_case
            "get-view-data-class-objects-id-path-stays-bounded-with-many-rows-test"
            `Quick test_class_objects_id_path_bounded_many_rows
        ; Alcotest.test_case
            "get-view-data-class-objects-first-window-is-instant-test" `Quick
            test_class_objects_first_window_instant
        ; Alcotest.test_case
            "get-view-data-all-pages-first-window-count-matches-hidden-filter-test"
            `Quick test_all_pages_first_window_count_hidden_filter
        ; Alcotest.test_case
            "get-view-data-all-pages-count-drops-after-delete-test" `Quick
            test_all_pages_count_drops_after_delete
        ; Alcotest.test_case
            "get-view-data-all-pages-filter-count-matches-rows-test" `Quick
            test_all_pages_filter_count_matches_rows
        ; Alcotest.test_case
            "get-view-data-all-pages-matchless-filter-clause-is-noop-test"
            `Quick test_all_pages_matchless_filter_clause_is_noop
        ; Alcotest.test_case
            "get-view-data-all-pages-before-filter-with-instant-test" `Quick
            test_all_pages_before_filter_with_instant
        ; Alcotest.test_case
            "get-view-data-all-pages-first-window-is-instant-test" `Quick
            test_all_pages_first_window_instant
        ; Alcotest.test_case
            "get-view-data-class-objects-small-set-sorts-the-eids-test" `Quick
            test_class_objects_small_set_sorts_eids
        ; Alcotest.test_case
            "small-class-without-row-limit-does-not-scan-unrelated-sort-values-test"
            `Quick test_small_class_unlimited_no_index_scan
        ; Alcotest.test_case
            "remaining-rows-keep-the-first-window-order-on-ties-test" `Quick
            test_remaining_rows_keep_first_window_order_on_ties
        ; Alcotest.test_case
            "get-view-data-all-pages-first-window-does-not-sort-every-page-test"
            `Quick test_all_pages_first_window_no_full_sort
        ; Alcotest.test_case
            "get-view-data-class-objects-first-window-filters-hidden-objects-test"
            `Quick test_class_objects_first_window_filters_hidden
        ; Alcotest.test_case
            "get-view-data-class-objects-number-property-sort-test" `Quick
            test_class_objects_number_property_sort
        ; Alcotest.test_case
            "get-view-data-class-objects-number-sort-first-window-is-instant-test"
            `Quick test_class_objects_number_sort_first_window_instant
        ; Alcotest.test_case
            "get-view-data-class-objects-title-is-filter-uses-id-path-test"
            `Quick test_class_objects_title_is_filter_id_path
        ; Alcotest.test_case
            "get-view-data-class-objects-title-is-not-and-empty-filter-test"
            `Quick test_class_objects_title_is_not_and_empty_filter
        ; Alcotest.test_case
            "get-view-data-class-objects-text-contains-and-input-filter-test"
            `Quick test_class_objects_text_contains_and_input
        ; Alcotest.test_case
            "get-view-data-class-objects-number-filter-and-sort-test" `Quick
            test_class_objects_number_filter_and_sort
        ; Alcotest.test_case
            "get-view-data-class-objects-or-and-and-filters-test" `Quick
            test_class_objects_or_and_and_filters
        ; Alcotest.test_case "time filter preserves order and membership"
            `Quick test_time_filter_preserves_order_and_membership
        ; Alcotest.test_case
            "get-view-data-class-objects-ref-filter-first-window-is-instant-test"
            `Quick test_class_objects_ref_filter_first_window_instant
        ; Alcotest.test_case
            "get-view-data-class-objects-combined-sort-filter-input-first-window-test"
            `Quick test_class_objects_combined_sort_filter_input
        ; Alcotest.test_case
            "get-view-data-class-objects-missing-custom-sort-value-stays-last-test"
            `Quick test_class_objects_missing_sort_value_last
        ; Alcotest.test_case
            "get-view-data-class-objects-status-closed-value-sort-test" `Quick
            test_class_objects_status_closed_value_sort
        ; Alcotest.test_case
            "get-view-data-all-pages-title-filter-and-sort-test" `Quick
            test_all_pages_title_filter_and_sort
        ; Alcotest.test_case
            "get-view-data-class-objects-sort-keeps-rows-with-missing-sort-value-test"
            `Quick test_class_objects_sort_keeps_missing_sort_value
        ; Alcotest.test_case
            "get-view-data-class-objects-row-offset-keeps-missing-sort-value-test"
            `Quick test_class_objects_row_offset_keeps_missing_sort_value
        ; Alcotest.test_case
            "get-view-data-class-objects-simple-is-filter-test" `Quick
            test_class_objects_simple_is_filter
        ; Alcotest.test_case
            "get-view-data-class-objects-groups-by-title-test" `Quick
            test_class_objects_groups_by_title
        ; Alcotest.test_case
            "get-view-data-class-objects-groups-by-many-values-test" `Quick
            test_class_objects_groups_by_many_values
        ; Alcotest.test_case
            "get-view-data-all-pages-groups-by-context-tags-test" `Quick
            test_all_pages_groups_by_context_tags
        ; Alcotest.test_case
            "get-view-data-group-sort-ref-values-use-readable-keys-test"
            `Quick test_group_sort_ref_values_readable_keys
        ; Alcotest.test_case
            "get-view-data-list-view-keeps-one-row-shape-for-pages-and-blocks-test"
            `Quick test_list_view_one_row_shape
        ; Alcotest.test_case
            "get-view-data-linked-references-page-view-does-not-crash-on-missing-db-ident-test"
            `Quick test_linked_references_no_crash_missing_ident
        ; Alcotest.test_case "reference-filter-frequency-order" `Quick
            test_reference_filter_frequency_order
        ; Alcotest.test_case
            "get-view-data-groups-page-level-linked-references-under-the-referring-page-test"
            `Quick test_groups_page_level_linked_references
        ; Alcotest.test_case
            "get-view-data-linked-references-row-limit-keeps-total-test"
            `Quick test_linked_references_row_limit_keeps_total
        ; Alcotest.test_case "linked class windows exclude tagged objects"
            `Quick test_linked_class_window_counts_page_links_only
        ; Alcotest.test_case
            "get-view-data-class-objects-ref-filter-fast-path-test" `Quick
            test_class_objects_ref_filter_fast_path
        ; Alcotest.test_case
            "get-view-data-class-objects-groups-by-number-property-sorts-numerically-test"
            `Quick test_class_objects_groups_by_number_sorts_numerically
        ; Alcotest.test_case
            "get-view-data-all-pages-excludes-nested-pages-under-recycled-parent-test"
            `Quick test_all_pages_excludes_nested_pages_under_recycled_parent
        ; Alcotest.test_case
            "get-view-data-all-pages-excludes-nested-pages-under-hidden-parent-test"
            `Quick test_all_pages_excludes_nested_pages_under_hidden_parent ] ) ]
