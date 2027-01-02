(* 1:1 translations of cljs unit tests exercising ported db-worker code.

   Sources:
   - deps/db/test/logseq/db_test.cljs — get-case-page,
     get-journal-page-by-day, ordinary-sibling-*, page-exists,
     test-transact-with-multiple-tx-datoms, get-bidirectional-properties
     (+ ignores-recycled-entities)
   - src/test/frontend/worker/db_core_test.cljs —
     get-block-parents-returns-parents,
     get-block-refs-returns-linked-references,
     get-latest-journals-returns-worker-maps, q-executes-datascript-query,
     q-returns-nil-for-missing-conn, datoms-returns-formatted-datoms,
     pull-returns-entity-data

   cljs deftest names are kept as OCaml test names.

   Skipped cljs cases (unported dependency):
   - plural tests: none exist under deps/common/test
   - id-ref->title-ref / content-id-ref->page tests: none exist in
     deps/db test dirs

   Whole-file drops (no native counterpart):
   - src/test/frontend/worker/db_worker_node_test.cljs (52 deftests):
     drives the cljs db-worker-node daemon — logseq.cli.server HTTP
     /v1/invoke + /v1/events SSE and the @logseq/graph-lifecycle npm
     module. There is no OCaml daemon/server to port it against;
     VERIFY-CLJS.md covers those tests by loading the melange build
     into the cljs daemon harness instead.
   - src/test/frontend/worker/a_test_env.cljs: js/globalThis
     (self/importScripts/postMessage) shims — N/A natively.

   Known cljs-vs-OCaml divergences surfaced by these tests (asserted
   where observable, not papered over):
   - cljs page-exists? returns a seq of matching page eids;
     Ldb.page_exists returns bool. Boolean equivalents asserted.
   - cljs entity->plain-map :block/title goes through
     entity-plus/get-block-title (journal pages get the formatted
     journal title); OCaml page_summary emits the stored literal under
     :block/title and the computed title under :block/raw-title. The
     get-latest-journals test asserts :block/raw-title; the :block/title
     mismatch is reported, not asserted.
   - cljs thread-api/get-block-refs accepts an entity ref
     ([:block/uuid u]); the OCaml endpoint takes the resolved eid int.

   Lib bugs found by these tests (reported upstream, fixed in
   fd406466b2 / 304c07d865):
   - Ldb.values (lib/ldb.ml) drops One_entity/Many_entities produced by
     entity_attr's ref materialization, so every ref-attr accessor
     (ref_ids/ref_ent/has_tag/is_page/...) returned empty. Requires
     unwrapping te.db_id back to Ref. Verified: all assertions below pass
     with that fix.
   - lib/db_tx.ml (ceed505197) called undefined transact_report and
     commit_tx_report; transact ~tx_meta db tx_ops and reset_conn
     ~tx_meta conn report.db_after compile and keep these tests green. *)

open Datascript
open Test_shared

let () = Worker_core.init ()

(* ---------- deps/db/test/logseq/db_test.cljs ---------- *)

(* (deftest get-case-page ...) *)
let test_get_case_page () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "foo", Db_test_util.{ default_property with p_type = "default" };
          "Foo", Db_test_util.{ default_property with p_type = "default" } ]
      ~classes:
        [ "movie", Db_test_util.default_class;
          "Movie", Db_test_util.default_class ]
      ()
  in
  let db = db_of conn in
  let title_of name =
    match Ldb.get_case_page db (String name) with
    | Some e -> ent_title e
    | None -> None
  in
  check "get-case-page foo" (title_of "foo" = Some "foo");
  check "get-case-page Foo" (title_of "Foo" = Some "Foo");
  check "get-case-page movie" (title_of "movie" = Some "movie");
  check "get-case-page Movie" (title_of "Movie" = Some "Movie")

(* (deftest get-journal-page-by-day ...) *)
let test_get_journal_page_by_day () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some 20260410 };
              blocks = [] };
          Db_test_util.
            { page = { default_page with pg_journal = Some 20260411 };
              blocks = [] } ]
      ()
  in
  let db = db_of conn in
  let title_of day =
    match Ldb.get_journal_page_by_day db day with
    | Some e -> ent_title e
    | None -> None
  in
  check "get-journal-page-by-day 20260410"
    (title_of 20260410 = Some "Apr 10th, 2026");
  check "get-journal-page-by-day 20260411"
    (title_of 20260411 = Some "Apr 11th, 2026")

(* (deftest ordinary-sibling-skips-created-from-property-children ...)
   (deftest ordinary-sibling-skips-closed-value-property-children ...)
   cljs create-sibling-conn transacts the same raw tx maps. *)
let create_sibling_conn extra_attrs =
  let conn = Db_test_util.create_conn () in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:db/id -1 :block/title \"page\" :block/name \"page\"}
            {:db/id -2 :db/ident :user.property/p}
            {:db/id -3 :block/title \"ordinary before\" :block/parent -1 :block/order \"a0\"}
            {:db/id -4 :block/title \"property value\" :block/parent -1 :block/order \"a1\" %s}
            {:db/id -5 :block/title \"ordinary after\" :block/parent -1 :block/order \"a2\"}]"
          extra_attrs));
  conn

let check_ordinary_sibling name conn =
  let db = db_of conn in
  let before' = Option.get (block_by_title db "ordinary before") in
  let after' = Option.get (block_by_title db "ordinary after") in
  check
    (name ^ " left of after")
    (match Ldb.get_left_sibling after' with
     | Some e -> e.id = before'.id
     | None -> false);
  check
    (name ^ " right of before")
    (match Ldb.get_right_sibling before' with
     | Some e -> e.id = after'.id
     | None -> false)

let test_ordinary_sibling_skips_created_from_property_children () =
  check_ordinary_sibling "ordinary-sibling-skips-created-from-property-children"
    (create_sibling_conn ":logseq.property/created-from-property -2")

let test_ordinary_sibling_skips_closed_value_property_children () =
  check_ordinary_sibling "ordinary-sibling-skips-closed-value-property-children"
    (create_sibling_conn ":block/closed-value-property -2")

(* ordinary-sibling under stale :block/order datoms: raw-datom replay
   (sync/RTC) can leave a second :block/order datom on an entity. A stale
   index position must not steal the candidacy from a closer live
   sibling. conn_from_datoms keeps both datoms, as a replayed log would. *)
let create_stale_sibling_conn () =
  let datom = Datascript.datom in
  let parent = Ref 1 in
  Datascript.conn_from_datoms ~schema:(Db_test_util.schema ())
    [ datom ~e:1 ~a:"block/title" ~v:(String "page") ();
      datom ~e:1 ~a:"block/name" ~v:(String "page") ();
      datom ~e:10 ~a:"block/title" ~v:(String "c0") ();
      datom ~e:10 ~a:"block/parent" ~v:parent ();
      datom ~e:10 ~a:"block/order" ~v:(String "a0") ();
      datom ~e:11 ~a:"block/title" ~v:(String "c1") ();
      datom ~e:11 ~a:"block/parent" ~v:parent ();
      datom ~e:11 ~a:"block/order" ~v:(String "a1") ();
      datom ~e:11 ~a:"block/order" ~v:(String "a4") ();
      datom ~e:12 ~a:"block/title" ~v:(String "c2") ();
      datom ~e:12 ~a:"block/parent" ~v:parent ();
      datom ~e:12 ~a:"block/order" ~v:(String "a3") ();
      datom ~e:13 ~a:"block/title" ~v:(String "t") ();
      datom ~e:13 ~a:"block/parent" ~v:parent ();
      datom ~e:13 ~a:"block/order" ~v:(String "a5") () ]

let test_ordinary_sibling_ignores_stale_order_datoms () =
  let db = db_of (create_stale_sibling_conn ()) in
  let c1 = Option.get (block_by_title db "c1") in
  let c2 = Option.get (block_by_title db "c2") in
  let t = Option.get (block_by_title db "t") in
  check "ordinary-sibling-ignores-stale-order-datoms left of t"
    (match Ldb.get_left_sibling t with
     | Some e -> e.id = c2.id
     | None -> false);
  check "ordinary-sibling-ignores-stale-order-datoms left of c2"
    (match Ldb.get_left_sibling c2 with
     | Some e -> e.id = c1.id
     | None -> false)

let test_ordinary_sibling_preserves_parent_and_tie_order () =
  let datom = Datascript.datom in
  let sibling e parent order =
    [ datom ~e ~a:"block/parent" ~v:(Ref parent) ();
      datom ~e ~a:"block/order" ~v:(String order) () ] in
  let property_child e order =
    datom ~e ~a:"logseq.property/created-from-property" ~v:(Ref 90) ()
    :: sibling e 1 order in
  List.iter (fun (label, other_siblings) ->
    let db = db_of (Datascript.conn_from_datoms ~schema:(Db_test_util.schema ())
      ([ datom ~e:1 ~a:"block/title" ~v:(String "Page") ();
         datom ~e:2 ~a:"block/title" ~v:(String "Other page") () ]
       @ sibling 10 1 "a2" @ sibling 11 1 "a2" @ property_child 12 "a2V"
       @ sibling 20 1 "a3" @ property_child 21 "a3V"
       @ sibling 30 1 "a4" @ sibling 31 1 "a4"
       @ sibling 40 2 "a2W" @ sibling 41 2 "a3W"
       @ List.concat (List.init other_siblings (fun i -> sibling (100 + i) 2 "a3")))) in
    let block = Option.get (Ldb.ent_of_id db 20) in
    let id = Option.map (fun (e : entity) -> e.id) in
    check (label ^ " left sibling") (id (Ldb.get_left_sibling block) = Some 10);
    check (label ^ " right sibling") (id (Ldb.get_right_sibling block) = Some 30);
    let first = Option.get (Ldb.ent_of_id db 10) in
    check (label ^ " first block has no left sibling") (Ldb.get_left_sibling first = None))
    ["nearby orders", 0; "crowded keys in another page", 70]

(* order-list-index propagation: emitted markers per sibling list and the
   shifted-eid diff that augments delta.blocks. Root children cover
   untyped/letter/number runs, an equal-order pair and a typed nested
   parent; e30/e31 exercise the descendant representation flip. *)
let create_order_list_delta_conn ?(other_list_size = 0) () =
  let datom = Datascript.datom in
  let uuid n = Uuid (Printf.sprintf "00000000-0000-4000-8000-%012d" n) in
  let lt = "logseq.property/order-list-type" in
  let child e parent order t uuid_n =
    [ datom ~e ~a:"block/parent" ~v:(Ref parent) ();
      datom ~e ~a:"block/order" ~v:(String order) ();
      datom ~e ~a:"block/uuid" ~v:(uuid uuid_n) () ]
    @
    match t with
    | Some ty -> [ datom ~e ~a:lt ~v:(String ty) () ]
    | None -> []
  in
  Datascript.conn_from_datoms ~schema:(Db_test_util.schema ())
    ([ datom ~e:1 ~a:"block/title" ~v:(String "page") ();
       datom ~e:1 ~a:"block/uuid" ~v:(uuid 1) () ]
     @ child 10 1 "a1" (Some "number") 10
     @ child 11 1 "a2" (Some "number") 11
     @ child 16 1 "a2" (Some "number") 16
     @ child 12 1 "a3" (Some "number") 12
     @ child 13 1 "a4" (Some "number") 13
     @ child 14 1 "a5" None 14
     @ child 15 1 "a6" (Some "letter") 15
     @ child 20 1 "a7" (Some "number") 20
     @ child 21 20 "a0" (Some "number") 21
     @ child 22 20 "a1" None 22
     @ child 23 20 "a2" (Some "number") 23
     @ child 30 1 "a8" (Some "number") 30
     @ child 31 30 "a0" (Some "number") 31
     @ child 32 1 "a9" (Some "number") 32
     @ (if other_list_size = 0 then [] else
          [ datom ~e:99 ~a:"block/title" ~v:(String "Another page") ();
            datom ~e:99 ~a:"block/uuid" ~v:(uuid 99) () ]
          @ List.concat (List.init other_list_size (fun i ->
                let eid = 100 + i in
                child eid 99 (Printf.sprintf "a%02d" i) (Some "number") eid))))

let test_order_list_batch () =
  let conn = create_order_list_delta_conn ~other_list_size:64 () in
  let db = db_of conn in
  let uuids = List.init 64 (fun i ->
    Wire.Uuid (Printf.sprintf "00000000-0000-4000-8000-%012d" (100 + i))) in
  let snapshot db ids =
    Ldb.entity_lookups := 0;
    let blocks = Wire.get_exn "blocks" (Render_snapshot.canonical_blocks db ids) in
    blocks, !Ldb.entity_lookups
  in
  let verify db =
    let blocks, lookups = snapshot db (List.rev uuids) in
    let pairs = match blocks with Wire.Map pairs -> pairs | _ -> assert false in
    List.iteri (fun i u ->
      check "reverse-requested siblings keep their displayed position"
        (Wire.get_exn "block.temp/order-list-index" (List.assoc u pairs) = Wire.Int (i + 1)))
      uuids;
    check "batch avoids a left chain per row" (lookups < 64 * 16)
  in
  verify db;
  let crowded = List.init 70 (fun i ->
    Add (Entity_id (200 + i), "block/order", String "a62V")) in
  verify (Datascript.db_with crowded db)

let test_stale_order_positions () =
  let db = db_of (create_stale_sibling_conn ()) in
  let uuid e = Printf.sprintf "00000000-0000-4000-8000-%012d" e in
  let ids = [10; 11; 12; 13] in
  let db = Datascript.db_with (List.concat_map (fun id ->
    [ Add (Entity_id id, "block/uuid", Uuid (uuid id));
      Add (Entity_id id, "logseq.property/order-list-type", String "number") ]) ids) db in
  let verify db =
    let requested = List.map (fun id -> Wire.Uuid (uuid id)) (List.rev ids) in
    let blocks = Wire.get_exn "blocks" (Render_snapshot.canonical_blocks db requested) in
    let pairs = match blocks with Wire.Map pairs -> pairs | _ -> assert false in
    let parent = Option.get (Ldb.ent_of_id db 1) in
    let markers = Render_delta.sibling_index_markers (Ldb.get_children parent) in
    List.iteri (fun i id ->
      let block = List.assoc (Wire.Uuid (uuid id)) pairs in
      check "snapshots use live sibling positions"
        (Wire.get_exn "block.temp/order-list-index" block = Wire.Int (i + 1));
      check "delta markers use live sibling positions"
        (Hashtbl.find markers id = Render_delta.Present (Wire.Int (i + 1)))) ids
  in
  verify db;
  verify (Datascript.db_with (List.init 70 (fun i ->
    Add (Entity_id (200 + i), "block/order", String "a4V"))) db)

let test_linked_reference_descendants () =
  let db = Datascript.conn_from_datoms ~schema:(Db_test_util.schema ())
    (datom ~e:11 ~a:"block/refs" ~v:(Ref 99) () ::
     datom ~e:13 ~a:"block/refs" ~v:(Ref 98) () ::
     List.map (fun (e, parent) -> datom ~e ~a:"block/parent" ~v:(Ref parent) ())
       [10, 11; 11, 12; 12, 10; 13, 12]) |> db_of in
  check "overlapping and cyclic subtrees only contribute each descendant once"
    (Db_view.descendant_ids db [10; 11] = [10; 11; 12; 13]);
  List.iter (fun roots ->
    check "an excluded ancestor applies to every entry into a cycle"
      (Db_view.matched_ref_block_ids_under_top db roots [] [99] [] = []);
    check "a descendant can satisfy includes from every entry into a cycle"
      (Db_view.matched_ref_block_ids_under_top db roots [98] [] [] = [10; 11; 12; 13]))
    [[10; 11; 12]; [12; 11; 10]]

(* sibling_index_markers must agree with the per-child
   order_list_index/emitted value on every child *)
let test_order_list_index_markers_match_per_child () =
  let db = db_of (create_order_list_delta_conn ()) in
  let check_list name parent =
    let children = Ldb.get_children parent in
    let markers = Render_delta.sibling_index_markers children in
    List.iter
      (fun (c : entity) ->
         let expected = Render_delta.index_marker_of c in
         check (name ^ " e" ^ string_of_int c.id)
           (Hashtbl.find markers c.id = expected))
      children
  in
  check_list "markers root" (Option.get (block_by_title db "page"));
  check_list "markers nested" (Option.get (Ldb.ent_of_id db 20))

(* a same-parent reorder shifts the emitted index of siblings whose own
   datoms did not change *)
let test_order_list_shifted_uuids_reports_displaced_sibling () =
  List.iter (fun (label, other_list_size) ->
    let conn = create_order_list_delta_conn ~other_list_size () in
    let r =
      Datascript.transact_conn conn
        [ Datascript.Retract (Entity_id 12, "block/order", Some (String "a3"));
          Datascript.Add (Entity_id 12, "block/order", String "az") ]
    in
    let shifted = Render_delta.order_list_shifted_uuids r in
    check (label ^ " includes displaced D")
      (List.mem "00000000-0000-4000-8000-000000000013" shifted);
    check (label ^ " includes moved C")
      (List.mem "00000000-0000-4000-8000-000000000012" shifted);
    check (label ^ " excludes unchanged A")
      (not (List.mem "00000000-0000-4000-8000-000000000010" shifted));
    check (label ^ " excludes unchanged B")
      (not (List.mem "00000000-0000-4000-8000-000000000011" shifted));
    check (label ^ " excludes the other page")
      (not (List.mem "00000000-0000-4000-8000-000000000100" shifted)))
    ["short numbered lists", 0; "long numbered lists", 40]

(* reparenting a typed block flips the representation of its typed
   descendants (ancestor count mod 3) — they are shifted even though
   their own datoms did not change *)
let test_order_list_shifted_uuids_covers_descendants () =
  let conn = create_order_list_delta_conn () in
  let r =
    Datascript.transact_conn conn
      [ Datascript.Retract (Entity_id 30, "block/parent", Some (Ref 1));
        Datascript.Add (Entity_id 30, "block/parent", Ref 32) ]
  in
  let shifted = Render_delta.order_list_shifted_uuids r in
  check "shifted includes descendant Y"
    (List.mem "00000000-0000-4000-8000-000000000031" shifted)

(* (deftest page-exists ...)
   cljs page-exists? returns a seq of page eids (e.g. ["foo" page]);
   Ldb.page_exists returns bool — boolean equivalents asserted. *)
let test_page_exists () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "foo", Db_test_util.{ default_property with p_type = "default" } ]
      ~classes: [ "movie", Db_test_util.default_class ]
      ()
  in
  let db = db_of conn in
  check "page-exists foo Property"
    (Ldb.page_exists db "foo" [ "logseq.class/Property" ]);
  check "page-exists foo Tag"
    (not (Ldb.page_exists db "foo" [ "logseq.class/Tag" ]));
  check "page-exists movie Tag"
    (Ldb.page_exists db "movie" [ "logseq.class/Tag" ]);
  check "page-exists movie Property"
    (not (Ldb.page_exists db "movie" [ "logseq.class/Property" ]))

(* (deftest test-transact-with-multiple-tx-datoms ...) *)
let test_transact_with_multiple_tx_datoms () =
  (* cljs (d/create-conn) — no schema *)
  let conn = Datascript.create_conn () in
  ignore (Datascript.transact_conn_string conn "[[:db/add -1 :property :v1]]");
  let tx = (Datascript.db conn).max_tx in
  let property_of_e1 () =
    match Datascript.entity (Datascript.db conn) (Entity_id 1) with
    | Some e -> Ldb.value e "property"
    | None -> None
  in
  ignore
    (Datascript.transact_conn conn
       [ Raw_datom { e = 1; a = "property"; v = Keyword "v1"; tx = tx + 1; added = false };
         Raw_datom { e = 1; a = "property"; v = Keyword "v1"; tx = tx + 1; added = true } ]);
  check "test-transact-with-multiple-tx-datoms retract+add same tx"
    (property_of_e1 () = Some (Keyword "v1"));
  ignore
    (Datascript.transact_conn conn
       [ Raw_datom { e = 1; a = "property"; v = Keyword "v1"; tx = tx + 2; added = false };
         Raw_datom { e = 1; a = "property"; v = Keyword "v1"; tx = tx + 2; added = true } ]);
  check "test-transact-with-multiple-tx-datoms tx+2"
    (property_of_e1 () = Some (Keyword "v1"))

(* (deftest get-bidirectional-properties ...) — both testing branches *)
let create_bidirectional_conn ~enabled =
  let open Db_test_util in
  create_conn_with_blocks
    ~properties:
      [ "friend",
        { default_property with
          p_type = "node";
          p_property_classes = [ "Person" ] } ]
    ~classes:
      [ "Person",
        { default_class with
          c_properties =
            (if enabled
             then [ "logseq.property.class/enable-bidirectional?", Bool true ]
             else []) };
        "Project", default_class ]
    ~pages_and_blocks:
      [ { page =
            { default_page with
              pg_title = Some "Alice";
              pg_tags = [ "Person" ];
              pg_properties = [ "friend", build_page_ref ~title:"Bob" () ] };
          blocks = [] };
        { page = { default_page with pg_title = Some "Bob" }; blocks = [] };
        { page =
            { default_page with
              pg_title = Some "Charlie";
              pg_tags = [ "Project" ];
              pg_properties = [ "friend", build_page_ref ~title:"Bob" () ] };
          blocks = [] } ]
    ()

let test_get_bidirectional_properties_disabled () =
  let db = db_of (create_bidirectional_conn ~enabled:false) in
  let target = Option.get (block_by_title db "Bob") in
  check "get-bidirectional-properties disabled"
    (Ldb.get_bidirectional_properties db target.id = [])

let test_get_bidirectional_properties () =
  let conn = create_bidirectional_conn ~enabled:true in
  let db = db_of conn in
  let target = Option.get (block_by_title db "Bob") in
  let result = Ldb.get_bidirectional_properties db target.id in
  check "get-bidirectional-properties group count" (List.length result = 1);
  match result with
  | [ g ] ->
      check "get-bidirectional-properties group title" (g.title = "People");
      check "get-bidirectional-properties group entities"
        (List.map ent_title g.entities = [ Some "Alice" ])
  | _ -> ()

(* (deftest get-bidirectional-properties-ignores-recycled-entities ...) *)
let test_get_bidirectional_properties_ignores_recycled_entities () =
  let conn = create_bidirectional_conn ~enabled:true in
  let db = db_of conn in
  let target = Option.get (block_by_title db "Bob") in
  let alice = Option.get (block_by_title db "Alice") in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:db/id %d :logseq.property/deleted-at 1}]" alice.id));
  (* fresh db value: datascript dbs are immutable, the captured db
     predates the deleted-at tx *)
  check "get-bidirectional-properties-ignores-recycled-entities"
    (Ldb.get_bidirectional_properties (db_of conn) target.id = [])

(* get-all-pages-excludes-nested-pages-under-recycled-parent — cljs
   db_test: pages nested under a recycled page drop out of
   ldb/get-all-pages with their parent. *)
let test_get_all_pages_excludes_nested_under_recycled_parent () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with
                    b_title = Some "page2"
                  ; b_tags = [ "logseq.class/Page" ]
                  ; b_extra = [ "block/name", Db_test_util.Str "page2" ] } ] }
        ; { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "keep" };
            Db_test_util.blocks = [] } ]
      ()
  in
  let titles () =
    Ldb.get_all_pages (db_of conn)
    |> List.filter_map (fun e -> Ldb.string_value e "block/title")
  in
  check "page2 visible before" (List.mem "page2" (titles ()));
  let page1 =
    Option.get (Db_test_util.find_page_by_title (db_of conn) "page1")
  in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf "[{:db/id %d :logseq.property/deleted-at 1}]" page1.id));
  let after = titles () in
  check "keep remains" (List.mem "keep" after);
  check "page1 gone" (not (List.mem "page1" after));
  check "page2 gone with parent" (not (List.mem "page2" after))

(* cljs bidirectional-perf-conn: n Person pages each pointing all given
   properties at the Target page. *)
let bidirectional_perf_conn n property_titles =
  let open Db_test_util in
  let properties =
    List.map
      (fun t ->
        ( t
        , { default_property with
            p_type = "node"
          ; p_property_classes = [ "Person" ] } ))
      property_titles
  in
  let person_properties =
    List.map
      (fun t -> (t, build_page_ref ~title:"Target" ()))
      property_titles
  in
  create_conn_with_blocks
    ~properties
    ~classes:
      [ ( "Person"
        , { default_class with
            c_properties =
              [ "logseq.property.class/enable-bidirectional?", Bool true ] } )
      ]
    ~pages_and_blocks:
      ({ page = { default_page with pg_title = Some "Target" }; blocks = [] }
       :: List.init n (fun i ->
              { page =
                  { default_page with
                    pg_title = Some (Printf.sprintf "Person %d" i)
                  ; pg_tags = [ "Person" ]
                  ; pg_properties = person_properties };
                blocks = [] }))
    ()

(* (deftest ^:long get-bidirectional-properties-performance-single-property
   ...) — cljs counts (d/entity db keyword) lookups; Ldb.attr_lookups is
   the same counter on Ident refs. *)
let test_get_bidirectional_properties_performance_single_property () =
  let conn = bidirectional_perf_conn 400 [ "friend" ] in
  let db = db_of conn in
  let target = Option.get (block_by_title db "Target") in
  Ldb.attr_lookups := 0;
  let result = Ldb.get_bidirectional_properties db target.id in
  check "get-bidirectional-properties-performance-single-property groups"
    (List.length result = 1);
  check "get-bidirectional-properties-performance-single-property entities"
    (match result with
     | [ g ] -> List.length g.entities = 400
     | _ -> false);
  check "get-bidirectional-properties-performance-single-property bounded"
    (!Ldb.attr_lookups <= 8)

(* (deftest ^:long get-bidirectional-properties-performance-multi-property
   ...) *)
let test_get_bidirectional_properties_performance_multi_property () =
  let conn = bidirectional_perf_conn 300 [ "friend"; "colleague" ] in
  let db = db_of conn in
  let target = Option.get (block_by_title db "Target") in
  Ldb.attr_lookups := 0;
  let result = Ldb.get_bidirectional_properties db target.id in
  check "get-bidirectional-properties-performance-multi-property groups"
    (List.length result = 1);
  check "get-bidirectional-properties-performance-multi-property entities"
    (match result with
     | [ g ] -> List.length g.entities = 300
     | _ -> false);
  check "get-bidirectional-properties-performance-multi-property bounded"
    (!Ldb.attr_lookups <= 12)

(* ---------- src/test/frontend/worker/db_core_test.cljs ---------- *)

(* (deftest get-block-parents-returns-parents ...) *)
let test_get_block_parents_returns_parents () =
  let conn = Db_test_util.create_conn () in
  ignore
    (Datascript.transact_conn_string conn
       "[{:block/uuid #uuid \"00000000-0000-4000-8000-00000000aa01\" :block/title \"grandparent\"}
         {:block/uuid #uuid \"00000000-0000-4000-8000-00000000bb02\" :block/title \"parent\"
          :block/parent [:block/uuid #uuid \"00000000-0000-4000-8000-00000000aa01\"]}
         {:block/uuid #uuid \"00000000-0000-4000-8000-00000000cc03\" :block/title \"child\"
          :block/parent [:block/uuid #uuid \"00000000-0000-4000-8000-00000000bb02\"]}]");
  register_conn conn;
  let res =
    await
      (Dispatcher.invoke "thread-api/get-block-parents"
         [ Wire.String test_repo;
           Wire.Array
             [ Wire.Keyword "block/uuid";
               Wire.Uuid "00000000-0000-4000-8000-00000000cc03" ];
           Wire.Int 3 ])
  in
  let titles =
    List.filter_map (fun m -> wire_string_field "block/title" m) (wire_maps res)
  in
  check "get-block-parents-returns-parents seq" (titles <> []);
  check "get-block-parents-returns-parents contains parent"
    (List.mem "parent" titles)

(* (deftest get-block-refs-returns-linked-references ...)
   cljs passes [:block/uuid ref-uuid]; the OCaml endpoint takes the
   resolved eid — resolved via entity lookup, same endpoint. *)
let test_get_block_refs_returns_linked_references () =
  let conn = Db_test_util.create_conn () in
  ignore
    (Datascript.transact_conn_string conn
       "[{:block/uuid #uuid \"00000000-0000-4000-8000-00000000dd04\" :block/title \"reference target\"}
         {:block/uuid #uuid \"00000000-0000-4000-8000-00000000ee05\" :block/title \"block with ref\"
          :block/refs [:block/uuid #uuid \"00000000-0000-4000-8000-00000000dd04\"]}]");
  register_conn conn;
  let eid =
    match Datascript.entity (db_of conn)
            (Lookup_ref ("block/uuid", Uuid "00000000-0000-4000-8000-00000000dd04"))
    with
    | Some e -> e.id
    | None -> failwith "ref entity not found"
  in
  let res =
    await
      (Dispatcher.invoke "thread-api/get-block-refs"
         [ Wire.String test_repo; Wire.Int eid ])
  in
  check "get-block-refs-returns-linked-references seq"
    (wire_maps res <> [])

(* (deftest get-latest-journals-returns-worker-maps ...)
   cljs transacts build-db-initial-data first; the Journal entity's
   title-format prop is absent here so the default "MMM do, yyyy"
   format is used — same output for these days. The cljs test asserts
   :block/title = formatted journal title because cljs entity lookup
   maps :block/title through get-block-title; the OCaml endpoint emits
   the stored literal under :block/title and the formatted title under
   :block/raw-title, so raw-title is asserted here (see header note). *)
let test_get_latest_journals_returns_worker_maps () =
  let conn = Db_test_util.create_conn () in
  ignore
    (Datascript.transact_conn_string conn
       "[{:block/uuid #uuid \"11111111-1111-1111-1111-111111111111\"
          :block/title \"2024-01-01\" :block/name \"2024-01-01\"
          :block/journal-day 20240101 :block/tags :logseq.class/Journal}
         {:block/uuid #uuid \"22222222-2222-2222-2222-222222222222\"
          :block/title \"2024-01-02\" :block/name \"2024-01-02\"
          :block/journal-day 20240102 :block/tags :logseq.class/Journal}]");
  register_conn conn;
  let res =
    await
      (Dispatcher.invoke "thread-api/get-latest-journals"
         [ Wire.String test_repo; Wire.Int 1 ])
  in
  let maps = wire_maps res in
  check "get-latest-journals-returns-worker-maps uuids"
    (List.map (fun m -> wire_string_field "block/uuid" m) maps
     = [ Some "22222222-2222-2222-2222-222222222222" ]);
  check "get-latest-journals-returns-worker-maps raw-titles"
    (List.map (fun m -> wire_string_field "block/raw-title" m) maps
     = [ Some "Jan 2nd, 2024" ])

(* (deftest get-latest-journals-bounded-scan ...) — take 1 must realize
   O(requested) journal-day datoms, not O(total journals).
   Ldb.journal_day_scans mirrors the cljs wrap-scan counter. *)
let test_get_latest_journals_bounded_scan () =
  let conn = Db_test_util.create_conn () in
  let journal_count = 50 in
  let journal_id =
    match Datascript.entity (db_of conn) (Ident "logseq.class/Journal") with
    | Some e -> e.id
    | None -> failwith "logseq.class/Journal ident missing"
  in
  ignore
    (Datascript.transact_conn conn
       (List.init journal_count (fun i ->
            let title = Printf.sprintf "journal %d" i in
            Entity
              { db_id = None
              ; attrs =
                  [ "block/uuid", One_value (Uuid (Db_test_util.gen_uuid ()))
                  ; "block/title", One_value (String title)
                  ; "block/name", One_value (String title)
                  ; "block/journal-day", One_value (Int64 (Int64.of_int (20240101 + i)))
                  ; "block/tags", One_value (Ref journal_id) ] })));
  Ldb.journal_day_scans := 0;
  let realized =
    Ldb.get_latest_journals (db_of conn) |> Seq.take 1 |> List.of_seq
  in
  check "get-latest-journals-bounded-scan count" (List.length realized = 1);
  check "get-latest-journals-bounded-scan bounded"
    (!Ldb.journal_day_scans < journal_count);
  register_conn conn;
  let page offset size =
    await (Dispatcher.invoke "thread-api/get-latest-journals"
      [Wire.String test_repo; Wire.Int size; Wire.Int offset])
    |> wire_maps |> List.map (wire_string_field "block/title")
  in
  let expected = page 0 journal_count in
  Ldb.journal_day_scans := 0;
  let paged = List.init 25 (fun i -> page (i * 2) 2) |> List.concat in
  check "sequential journal pages match a single read" (paged = expected);
  check "journal pagination scans at most one extra boundary per page"
    (!Ldb.journal_day_scans <= journal_count + 25);
  check "nonsequential journal reads seek the requested offset"
    (page 4 3 = List.take 3 (List.drop 4 expected));
  ignore (Datascript.transact_conn_string conn
    "[{:block/title \"newer\" :block/name \"newer\" :block/journal-day 20240201
       :block/tags :logseq.class/Journal}]");
  check "a transaction invalidates the previous journal boundary"
    (page 7 2 = List.take 2 (List.drop 6 expected))

let test_read_only_graph_retention () =
  let conn = Db_test_util.create_conn () in
  register_conn conn;
  let read_batch first =
    let db = Datascript.db (Option.get (Worker_state.datascript_conn test_repo)) in
    for i = first to first + 99 do
      ignore (Seq.uncons (datoms db Eavt ~e:i ()));
      ignore (Seq.uncons (datoms db Avet ~a:"block/name" ~v:(String (string_of_int i)) ()))
    done
  in
  let retained () =
    Gc.full_major ();
    (Gc.stat ()).live_words * (Sys.word_size / 8)
  in
  let before = retained () in
  for batch = 1 to 500 do read_batch (100 * batch) done;
  let growth = retained () - before in
  check "read-only scans retain bounded memory without a transaction"
    (growth < 4 * 1024 * 1024);
  check "the registered graph is still readable after the scan"
    (Option.is_some (entity (db_of conn) (Ident "logseq.class/Journal")))

(* (deftest q-executes-datascript-query ...) *)
let test_q_executes_datascript_query () =
  let conn = Db_test_util.create_conn_bare () in
  ignore
    (Datascript.transact_conn_string conn
       "[{:block/title \"page a\"} {:block/title \"page b\"}]");
  register_conn conn;
  let res =
    await
      (Dispatcher.invoke "thread-api/q"
         [ Wire.String test_repo;
           Wire.Array
             [ Wire.String "[:find ?t :where [_ :block/title ?t]]" ] ])
  in
  let rows =
    match res with Wire.Array r | Wire.List r | Wire.Set r -> r | _ -> []
  in
  check "q-executes-datascript-query" (List.length rows = 2)

(* (deftest get-class-extends ...) *)
let test_get_class_extends () =
  let conn = Db_test_util.create_conn () in
  (* cljs class-parents-data *)
  ignore
    (Datascript.transact_conn conn
       [ Entity
           { db_id = None
           ; attrs =
               [ "block/tags", One_value (Ref_to (Ident "logseq.class/Tag"))
               ; "block/title", One_value (String "x")
               ; "block/name", One_value (String "x")
               ; "block/uuid",
                 One_value (Uuid "6c353967-f79b-4785-b804-a39b81d72461") ] }
       ; Entity
           { db_id = None
           ; attrs =
               [ "block/tags", One_value (Ref_to (Ident "logseq.class/Tag"))
               ; "block/title", One_value (String "y")
               ; "block/name", One_value (String "y")
               ; "block/uuid",
                 One_value (Uuid "7008db08-ba0c-4aa9-afc6-7e4783e40a99")
               ; "logseq.property.class/extends",
                 One_value
                   (Ref_to
                      (Lookup_ref
                         ("block/uuid",
                          Uuid "6c353967-f79b-4785-b804-a39b81d72461"))) ] }
       ; Entity
           { db_id = None
           ; attrs =
               [ "block/tags", One_value (Ref_to (Ident "logseq.class/Tag"))
               ; "block/title", One_value (String "z")
               ; "block/name", One_value (String "z")
               ; "block/uuid",
                 One_value (Uuid "d95f2912-a7af-41b9-8ed5-28861f7fc0be")
               ; "logseq.property.class/extends",
                 One_value
                   (Ref_to
                      (Lookup_ref
                         ("block/uuid",
                          Uuid "7008db08-ba0c-4aa9-afc6-7e4783e40a99"))) ] } ]);
  let db = db_of conn in
  let z =
    match Ldb.get_page db (String "z") with
    | Some e -> e
    | None -> failwith "class page z not found"
  in
  let titles =
    List.filter_map ent_title (Db_class.get_class_extends z)
  in
  check "get-class-extends" (titles = [ "x"; "y" ])

let test_get_class_extends_cycle_terminates () =
  let conn = Db_test_util.create_conn () in
  let class_entity title uuid =
    Entity
      { db_id = None
      ; attrs =
          [ "block/tags", One_value (Ref_to (Ident "logseq.class/Tag"))
          ; "block/title", One_value (String title)
          ; "block/name", One_value (String title)
          ; "block/uuid", One_value (Uuid uuid) ] }
  in
  let uuid_a = "6c353967-f79b-4785-b804-a39b81d72461"
  and uuid_b = "7008db08-ba0c-4aa9-afc6-7e4783e40a99" in
  ignore
    (Datascript.transact_conn conn
       [ class_entity "cycle-a" uuid_a; class_entity "cycle-b" uuid_b ]);
  let db = db_of conn in
  let get title =
    match Ldb.get_page db (String title) with
    | Some e -> e
    | None -> failwith ("class page not found: " ^ title)
  in
  let a = get "cycle-a" and b = get "cycle-b" in
  ignore
    (Datascript.transact_conn conn
       [ Entity
           { db_id = None
           ; attrs =
               [ "block/tags", One_value (Ref a.id)
               ; "block/title", One_value (String "cycle-object")
               ; "block/name", One_value (String "cycle-object")
               ; "block/uuid",
                 One_value (Uuid "043f1c90-bd4f-4f12-bf3d-1a2aa6cbfe99") ] }
       ; Add (Entity_id a.id, "logseq.property.class/extends", Ref b.id)
       ; Add (Entity_id b.id, "logseq.property.class/extends", Ref a.id) ]);
  let db = db_of conn in
  let a =
    match Ldb.get_page db (String "cycle-a") with
    | Some e -> e
    | None -> failwith "class page cycle-a not found"
  in
  let titles nodes = sort_uniq (List.filter_map (fun f -> f) nodes) in
  check "get-class-extends terminates on a cycle"
    (titles
       (List.map ent_title (Db_class.get_class_extends a))
     = [ "cycle-b" ]);
  check "entity-view get-class-extends terminates on a cycle"
    (titles
       (List.map Entity_view.title
          (Entity_view.get_class_extends (Entity_view.of_entity a)))
     = [ "cycle-b" ]);
  let b =
    match Ldb.get_page db (String "cycle-b") with
    | Some e -> e
    | None -> failwith "class page cycle-b not found"
  and obj =
    match Ldb.get_page db (String "cycle-object") with
    | Some e -> e
    | None -> failwith "cycle object not found"
  in
  check "markdown mirror class-instance terminates on a cycle"
    (Markdown_mirror.class_instance b obj);
  let descendants =
    List.sort compare (Db_class.get_structured_children db a.id)
  in
  check "recursive class-extends query terminates on a cycle"
    (List.mem b.id descendants)

(* (deftest q-returns-nil-for-nonexistent-conn ...) *)
let test_q_returns_nil_for_nonexistent_conn () =
  let res =
    await
      (Dispatcher.invoke "thread-api/q"
         [ Wire.String "nonexistent-repo";
           Wire.Array [ Wire.String "[:find ?e :where [?e _ _]]" ] ])
  in
  check "q-returns-nil-for-missing-conn" (res = Wire.nil)

(* (deftest datoms-returns-formatted-datoms ...) *)
let test_datoms_returns_formatted_datoms () =
  let conn = Db_test_util.create_conn_bare () in
  ignore (Datascript.transact_conn_string conn "[{:block/title \"test\"}]");
  register_conn conn;
  let res =
    await
      (Dispatcher.invoke "thread-api/datoms"
         [ Wire.String test_repo; Wire.Keyword "eavt" ])
  in
  let rows = match res with Wire.Array r | Wire.List r -> r | _ -> [] in
  check "datoms-returns-formatted-datoms seq" (rows <> []);
  check "datoms-returns-formatted-datoms tuple length"
    (match rows with
     | Wire.Array items :: _ -> List.length items = 5
     | Wire.List items :: _ -> List.length items = 5
     | _ -> false)

(* (deftest pull-returns-entity-data ...) *)
let test_pull_returns_entity_data () =
  let conn = Db_test_util.create_conn_bare () in
  ignore
    (Datascript.transact_conn_string conn
       "[{:block/title \"test page\" :block/name \"test-page\"
          :block/uuid #uuid \"11111111-1111-1111-1111-111111111111\"}]");
  register_conn conn;
  let res =
    await
      (Dispatcher.invoke "thread-api/pull"
         [ Wire.String test_repo;
           Wire.String "[*]";
           Wire.Array
             [ Wire.Keyword "block/uuid";
               Wire.Uuid "11111111-1111-1111-1111-111111111111" ] ])
  in
  check "pull-returns-entity-data is map"
    (match res with Wire.Map _ -> true | _ -> false);
  (match res with
   | Wire.Map kvs ->
       check "pull-returns-entity-data title"
         (wire_string_field "block/title" kvs = Some "test page")
   | _ -> ())

(* (deftest batch-transact-with-temp-conn-preserves-retracts-test ...) *)
let test_batch_transact_with_temp_conn_preserves_retracts_test () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page 1" };
              blocks = [ { default_block with b_title = Some "old" } ] } ]
      ()
  in
  let block =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "old")
  in
  let block_id = block.id in
  let uuid = uuid_of block in
  let ref_ = Lookup_ref ("block/uuid", Uuid uuid) in
  ignore
    (Db_tx.batch_transact_with_temp_conn conn (fun temp ->
         ignore
           (Db_tx.transact temp
              [ Retract (ref_, "block/title", Some (String "old")) ]);
         ignore
           (Db_tx.transact temp
              [ Add (ref_, "block/title", String "new") ])));
  let e = ent_of_ref_exn (db_of conn) (Entity_id block_id) in
  check "batch-transact-with-temp-conn-preserves-retracts"
    (Ldb.string_value e "block/title" = Some "new")

(* (deftest batch-transact-with-temp-conn-preserves-cardinality-one-schema-test
   ...) *)
let test_batch_transact_with_temp_conn_preserves_cardinality_one_schema_test () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page 1" };
              blocks = [ { default_block with b_title = Some "old" } ] } ]
      ()
  in
  let block =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "old")
  in
  let block_id = block.id in
  let uuid = uuid_of block in
  ignore
    (Db_tx.transact conn
       [ Add (Entity_id block_id, "block/order", String "a0") ]);
  ignore
    (Db_tx.batch_transact_with_temp_conn conn (fun temp ->
         ignore
           (Db_tx.transact temp
              [ Add (Lookup_ref ("block/uuid", Uuid uuid), "block/order",
                     String "a1") ])));
  let e = ent_of_ref_exn (db_of conn) (Entity_id block_id) in
  check "batch-transact-with-temp-conn-preserves-cardinality-one-schema"
    (Ldb.string_value e "block/order" = Some "a1")

(* (deftest test-batch-transact! ...)
   cljs asserts db validation throws on class->property conversion;
   validation is wired by Worker_core.init (validate-tx-report ->
   Db_validate.validate_tx_report). The batch form then succeeds because
   the retract cancels the bad datom before the final commit. *)
let test_batch_transact_ () =
  let conn = Db_test_util.create_conn () in
  let class_to_property_tx =
    [ Entity
        { db_id = None
        ; attrs =
            [ "db/ident", One_value (Keyword "logseq.class/Task")
            ; "block/tags",
              One_value (Ref_to (Ident "logseq.class/Property")) ] } ]
  in
  (match Db_tx.transact conn class_to_property_tx with
   | _ -> check "test-batch-transact! rejects class->property" false
   | exception _ -> ());
  let prop_eid = (ident_ent_exn (db_of conn) "logseq.class/Property").id in
  ignore
    (Db_tx.batch_transact_with_temp_conn conn (fun temp ->
       ignore (Db_tx.transact temp class_to_property_tx);
       ignore
         (Db_tx.transact temp
            [ Retract
                (Ident "logseq.class/Task", "block/tags",
                 Some (Ref prop_eid)) ])))
(* Finished batches and closed graphs must not keep their connections alive. *)
let check_connections_released run =
  let conns = Weak.create 100 in
  for i = 0 to 99 do
    run (fun conn -> Weak.set conns i (Some conn))
  done;
  Gc.full_major ();
  Gc.full_major ();
  let retained = ref 0 in
  for i = 0 to 99 do
    if Weak.check conns i then incr retained
  done;
  Alcotest.(check int) "connections retained after completion" 0 !retained

exception Batch_lifetime_failure

let lifetime_tx = [ Add (Temp_id "lifetime", "test/value", String "value") ]

let test_temp_batch_connection_lifetime mode () =
  let conn = create_conn () in
  if mode = "commit-failure" then
    ignore (listen conn "lifetime-commit-failure" (fun _ -> raise Batch_lifetime_failure));
  check_connections_released (fun remember ->
      let run () =
        Db_tx.batch_transact_with_temp_conn conn
          ?listen_db:(if mode = "listener-failure" then
                        Some (fun _ -> raise Batch_lifetime_failure)
                      else None)
          ?before_commit:(if mode = "before-commit-failure" then
                            Some (fun () -> raise Batch_lifetime_failure)
                          else None)
          (fun temp ->
             remember temp;
             if mode = "body-failure" then raise Batch_lifetime_failure;
             if mode = "nested" then begin
               (try
                  ignore (Db_tx.batch_transact temp (fun _ -> ()));
                  check "temp batch rejects nested real batch" false
                with Db_tx.Batch_tx_nested -> ());
               ignore (Db_tx.batch_transact_with_temp_conn temp (fun inner ->
                   ignore (Db_tx.transact inner lifetime_tx)))
             end else if mode <> "empty" then
               ignore (Db_tx.transact temp lifetime_tx))
      in
      try ignore (run ()) with Batch_lifetime_failure -> ())

let test_wire_temp_batch_connection_lifetime fail () =
  let conn = create_conn () in
  check_connections_released (fun remember ->
      try
        ignore (Db_transact.batch_transact_with_temp_conn conn [] (fun temp ->
            remember temp;
            if fail then raise Batch_lifetime_failure;
            ignore (Db_tx.transact temp lifetime_tx)))
      with Batch_lifetime_failure -> ())

let test_sync_temp_batch_connection_lifetime mode () =
  let conn = create_conn () in
  check_connections_released (fun remember ->
      try
        ignore (Sync_replay.batch_transact_with_temp_conn_impl conn []
                  ?before_commit:(if mode = "before-commit-failure" then
                                    Some (fun () -> raise Batch_lifetime_failure)
                                  else None)
                  (fun temp ->
                     remember temp;
                     if mode = "body-failure" then raise Batch_lifetime_failure;
                     ignore (Db_tx.transact temp lifetime_tx)) ())
      with Batch_lifetime_failure -> ())

let test_closed_graph_connection_lifetime () =
  let repo = "test/flags-connection-lifetime" in
  check_connections_released (fun remember ->
      let conn = create_conn () in
      remember conn;
      Worker_state.set_datascript_conn repo conn;
      ignore (Db_tx.transact conn lifetime_tx);
      Endpoint_lifecycle.close_db_aux repo)

let test_closed_graph_unlinked_snapshot_lifetime () =
  let repo = "test/unlinked-snapshot-lifetime" in
  let snapshot = Weak.create 1 in
  let open_and_close () =
    let conn = Db_test_util.create_conn () in
    Worker_state.set_datascript_conn repo conn;
    ignore (Datascript.transact_conn_string conn
      "[{:block/title \"Needle\" :block/name \"needle\"} {:block/title \"A needle\"}]");
    let db = db_of conn in
    Weak.set snapshot 0 (Some db);
    let page = Option.get (Ldb.get_page db (String "needle")) in
    Alcotest.(check int) "unlinked mention" 1
      (List.length (Db_view.get_unlinked_references db page.id));
    Endpoint_lifecycle.close_db_aux repo
  in
  open_and_close ();
  Gc.full_major ();
  Gc.full_major ();
  Alcotest.(check bool) "closed graph snapshot released" false (Weak.check snapshot 0)

let connection_lifetime_cases =
  List.map (fun mode -> Alcotest.test_case ("typed-temp-" ^ mode) `Quick
                         (test_temp_batch_connection_lifetime mode))
    [ "empty"; "success"; "body-failure"; "listener-failure";
      "before-commit-failure"; "commit-failure"; "nested" ]
  @ [ Alcotest.test_case "wire-temp-success" `Quick
        (test_wire_temp_batch_connection_lifetime false)
    ; Alcotest.test_case "wire-temp-failure" `Quick
        (test_wire_temp_batch_connection_lifetime true) ]
  @ List.map (fun mode -> Alcotest.test_case ("sync-temp-" ^ mode) `Quick
                           (test_sync_temp_batch_connection_lifetime mode))
      [ "success"; "body-failure"; "before-commit-failure" ]
  @ [ Alcotest.test_case "closed-graph" `Quick test_closed_graph_connection_lifetime
    ; Alcotest.test_case "closed-graph-unlinked-snapshot" `Quick test_closed_graph_unlinked_snapshot_lifetime ]

(* (deftest batch-transact-with-temp-conn-before-commit-can-abort-live-commit-test
   ...) — before-commit runs after the temp work and before the live conn
   is modified; throwing aborts the commit *)
let test_batch_transact_with_temp_conn_before_commit () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page 1" };
              blocks = [ { default_block with b_title = Some "old" } ] } ]
      ()
  in
  let block =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "old")
  in
  let block_id = block.id in
  let uuid = uuid_of block in
  let module Abort = struct exception Abort_before_commit end in
  (try
     ignore
       (Db_tx.batch_transact_with_temp_conn conn
          ~before_commit:(fun () ->
            raise Abort.Abort_before_commit)
          (fun temp ->
            ignore
              (Db_tx.transact temp
                 [ Add
                     (Lookup_ref ("block/uuid", Uuid uuid), "block/title",
                      String "new") ])));
     check "batch-transact before-commit abort throws" false
   with Abort.Abort_before_commit -> ());
  let e = ent_of_ref_exn (db_of conn) (Entity_id block_id) in
  check "batch-transact before-commit leaves live conn"
    (Ldb.string_value e "block/title" = Some "old")

(* (deftest test-batch-transact-clears-stale-tx-tail-before-next-store-tail
   ...) — cljs uses an IStorage make-storage + d/restore-conn; the OCaml
   counterparts are Datascript.memory_storage + restore_conn. Inner batch
   txs carry the skip-store? tx-meta (cljs conn-level :skip-store? flag),
   so only the final batch snapshot persists. *)
let test_batch_transact_clears_stale_tx_tail () =
  let block_uuid = Uuid "00000001-2026-0421-0000-000000000000" in
  let schema =
    Datascript.schema_of_edn_string
      "{:block/uuid {:db/unique :db.unique/identity}}"
  in
  let storage = Datascript.memory_storage () in
  let conn = Datascript.create_conn ~schema ~storage () in
  ignore
    (Datascript.transact_conn conn
       [ Add (Entity_id 28446, "block/uuid", block_uuid) ]);
  ignore
    (Db_tx.batch_transact conn (fun bc ->
       ignore
         (Datascript.transact_conn ~tx_meta:[ "skip-store?", Bool true ] bc
            [ Retract (Entity_id 28446, "block/uuid", Some block_uuid) ]);
       ignore
         (Datascript.transact_conn ~tx_meta:[ "skip-store?", Bool true ] bc
            [ Add (Entity_id 28447, "block/uuid", block_uuid) ])));
  ignore
    (Datascript.transact_conn conn
       [ Add (Entity_id 1, "filler", String "x") ]);
  let stale =
    List.exists
      (List.exists (fun (d : datom) ->
         d.e = 28446 && d.a = "block/uuid" && d.v = block_uuid))
      (Datascript.Storage.restore_tail_groups storage)
  in
  check "stale pre-batch datoms absent from tail" (not stale);
  let restored = Option.get (Datascript.restore_conn storage) in
  let es =
    List.of_seq
      (Datascript.datoms (Datascript.db restored) Avet ~a:"block/uuid"
         ~v:block_uuid ())
    |> List.map (fun (d : datom) -> d.e)
  in
  check "restored uuid datoms" (es = [ 28447 ])

(* (deftest sort-page-random-blocks ...) — two cljs testings *)
let test_sort_page_random_blocks () =
  (* non-consecutive blocks are sorted in page preorder *)
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page 1" };
              blocks =
                [ { default_block with b_title = Some "b1";
                    b_children =
                      [ { default_block with b_title = Some "b1-1" };
                        { default_block with b_title = Some "b1-2" } ] };
                  { default_block with b_title = Some "b2" };
                  { default_block with b_title = Some "b3";
                    b_children =
                      [ { default_block with b_title = Some "b3-1" } ] } ] } ]
      ()
  in
  let db = db_of conn in
  let pick title =
    Option.get (Db_test_util.find_block_by_content db title)
  in
  let shuffled =
    [ pick "b3-1"; pick "b2"; pick "b1-2"; pick "b1" ]
  in
  let sorted_titles =
    List.map (fun e -> Ldb.string_value e "block/title")
      (Ldb.sort_page_random_blocks db shuffled)
  in
  check "sort-page-random-blocks preorder"
    (sorted_titles = [ Some "b1"; Some "b1-2"; Some "b2"; Some "b3-1" ])

(* cljs bounds ldb/sort-by-order calls by the picked count; the OCaml port
   sorts by ancestor :block/order paths instead, so the bound is on entity
   lookups (Ldb.entity_lookups) — it must not traverse the whole page. *)
let test_sort_page_random_blocks_bounded_traversal () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page 1" };
              blocks =
                List.init 2000 (fun i ->
                    { default_block with
                      b_title = Some (Printf.sprintf "b%d" i) }) } ]
      ()
  in
  let db = db_of conn in
  let pick title =
    Option.get (Db_test_util.find_block_by_content db title)
  in
  let picks = [ pick "b7"; pick "b1000"; pick "b1999" ] in
  Ldb.entity_lookups := 0;
  let sorted_titles =
    List.map (fun e -> Ldb.string_value e "block/title")
      (Ldb.sort_page_random_blocks db picks)
  in
  check "sort-page-random-blocks bounded order"
    (sorted_titles = [ Some "b7"; Some "b1000"; Some "b1999" ]);
  check "sort-page-random-blocks bounded lookups"
    (!Ldb.entity_lookups <= 10)

(* (deftest validated-transact-retries-when-live-conn-changes-before-commit-test
   ...) *)
let test_validated_transact_retries_when_live_conn_changes_before_commit_test () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page 1" };
              blocks =
                [ { default_block with b_title = Some "first" };
                  { default_block with b_title = Some "second" } ] } ]
      ()
  in
  let first_block =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "first")
  in
  let second_block =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "second")
  in
  let injected = ref false in
  let saved = !Db_tx.transact_pipeline_fn in
  (try
     Db_tx.transact_pipeline_fn
       := Some
            (fun (report : tx_report) ->
              if
                (not !injected)
                && List.exists
                     (fun (d : datom) ->
                       d.a = "block/title" && d.v = String "first updated")
                     report.tx_data
              then begin
                injected := true;
                ignore
                  (Db_tx.transact conn
                     [ Add (Entity_id second_block.id, "block/title",
                            String "second updated") ])
              end;
              report);
     ignore
       (Db_tx.transact conn
          [ Add (Entity_id first_block.id, "block/title",
                 String "first updated") ]);
     let first' = ent_of_ref_exn (db_of conn) (Entity_id first_block.id) in
     let second' =
       ent_of_ref_exn (db_of conn) (Entity_id second_block.id)
     in
     check "validated-transact-retries first"
       (Ldb.string_value first' "block/title" = Some "first updated");
     check "validated-transact-retries second"
       (Ldb.string_value second' "block/title" = Some "second updated")
   with e ->
     Db_tx.transact_pipeline_fn := saved;
     raise e);
  Db_tx.transact_pipeline_fn := saved

(* (deftest fix-db-transact-runs-pipeline-without-recursive-validation-test
   ...) *)
let test_fix_db_transact_runs_pipeline_without_recursive_validation_test () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page 1" };
              blocks = [ { default_block with b_title = Some "before" } ] } ]
      ()
  in
  let block =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "before")
  in
  let block_id = block.id in
  let saved_pipeline = !Db_tx.transact_pipeline_fn in
  let saved_validate = !Db_tx.validate_tx_report_fn in
  (try
     Db_tx.transact_pipeline_fn
       := Some
            (fun (report : tx_report) ->
              let stamp =
                Datascript.with_tx report.db_after
                  [ Entity
                      { db_id = Some (Entity_id block_id)
                      ; attrs = [ "block/tx-id", One_value (Int64 42L) ] } ]
              in
              { stamp with
                db_before = report.db_before
              ; tx_data = report.tx_data @ stamp.tx_data
              ; tx_meta = report.tx_meta });
     (* cljs with-redefs db-validate/validate-tx-report to throw — any
        validation here would be a recursive-validation bug *)
     Db_tx.validate_tx_report_fn
       := Some
            (fun (_ : tx_report) ->
              failwith
                "Repair transactions must not recursively validate");
     ignore
       (Db_tx.transact conn
          ~tx_meta:[ "fix-db?", Bool true ]
          [ Entity
              { db_id = Some (Entity_id block_id)
              ; attrs = [ "block/title", One_value (String "after") ] } ]);
     let e = ent_of_ref_exn (db_of conn) (Entity_id block_id) in
     check "fix-db-transact title"
       (Ldb.string_value e "block/title" = Some "after");
     check "fix-db-transact pipeline-data committed"
       (Ldb.value e "block/tx-id" = Some (Int64 42L))
   with e ->
     Db_tx.transact_pipeline_fn := saved_pipeline;
     Db_tx.validate_tx_report_fn := saved_validate;
     raise e);
  Db_tx.transact_pipeline_fn := saved_pipeline;
  Db_tx.validate_tx_report_fn := saved_validate

(* (deftest transact-new-graph-refs-skips-pipeline-test ...) *)
let test_transact_new_graph_refs_skips_pipeline_test () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page 1" };
              blocks = [ { default_block with b_title = Some "before" } ] } ]
      ()
  in
  let block =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "before")
  in
  let block_id = block.id in
  let calls = ref 0 in
  let saved = !Db_tx.transact_pipeline_fn in
  (try
     Db_tx.transact_pipeline_fn
       := Some (fun (r : tx_report) -> incr calls; r);
     ignore
       (Db_tx.transact conn
          ~tx_meta:[ "transact-new-graph-refs?", Bool true ]
          [ Entity
              { db_id = Some (Entity_id block_id)
              ; attrs = [ "block/title", One_value (String "after") ] } ]);
     check "transact-new-graph-refs-skips-pipeline calls" (!calls = 0);
     let e = ent_of_ref_exn (db_of conn) (Entity_id block_id) in
     check "transact-new-graph-refs-skips-pipeline title"
       (Ldb.string_value e "block/title" = Some "after")
   with e ->
     Db_tx.transact_pipeline_fn := saved;
     raise e);
  Db_tx.transact_pipeline_fn := saved

(* ---------- property/class/validate test helpers ---------- *)

let str_contains (s : string) (sub : string) : bool =
  let ls = String.length s and lsub = String.length sub in
  let rec loop i =
    i + lsub <= ls && (String.sub s i lsub = sub || loop (i + 1))
  in
  lsub = 0 || loop 0

(* cljs thrown-with-msg? — matches ex-info message OR our payload :message *)
let exn_message (e : exn) : string =
  match e with
  | Outliner_validate.Notification w ->
      (match Wire.get "payload" w with
       | Some p ->
           (match Wire.get "message" p with
            | Some (Wire.String s) -> s
            | _ -> "")
       | None -> "")
  | Failure s | Invalid_argument s -> s
  | _ -> Printexc.to_string e

let throws_with (name : string) (needle : string) (f : unit -> _) : unit =
  let ok =
    (try
       ignore (f ());
       false
     with e -> str_contains (exn_message e) needle)
  in
  check name ok

let throws_any (name : string) (f : unit -> _) : unit =
  let ok =
    (try
       ignore (f ());
       false
     with _ -> true)
  in
  check name ok

let ent_ident (d : db) (i : string) : entity option = entity d (Ident i)
let ent_uuid (d : db) (u : string) : entity option =
  entity d (Lookup_ref ("block/uuid", Uuid u))
let ident_kw (e : entity) : string =
  Option.value (Ldb.ident_of e) ~default:""
let block_uuid_ref (u : string) : Wire.t =
  Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid u ]
let uuid_of (e : entity) : string =
  match Ldb.value e "block/uuid" with
  | Some (Uuid u) -> u
  | _ -> failwith "entity has no block/uuid"
let tag_idents (e : entity) : string list =
  List.sort_uniq String.compare
    (List.filter_map Ldb.ident_of (Ldb.ref_ents e "block/tags"))
let prop_value_ents (e : entity) (a : attr) : entity list =
  Ldb.ref_ents e a
(* db-property/property-value-content *)
let prop_value_content (e : entity) : string =
  match Ldb.value e "logseq.property/value" with
  | Some (String s) -> s
  | Some v -> Ds_wire.edn_of_transit (Ds_wire.transit_of_value v)
  | None -> Option.value (Ldb.string_value e "block/title") ~default:""
let closed_values_content (d : db) (prop_ident : string) : string list =
  match ent_ident d prop_ident with
  | None -> []
  | Some p ->
      List.map prop_value_content (Outliner_property.closed_values_of p)
      |> List.sort compare
let kw (s : string) : Wire.t = Wire.Keyword s
let kw_map (kvs : (string * Wire.t) list) : Wire.t =
  Wire.Map (List.map (fun (k, v) -> Wire.Keyword k, v) kvs)

(* ---------- deps/db/test/logseq/db/frontend/class_test.cljs ---------- *)

(* (deftest get-class-objects-dedupes-inherited-tags-test ...) *)
let test_get_class_objects_dedupes_inherited_tags_test () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~classes:
        [ "Parent", Db_test_util.{ default_class with c_title = Some "Parent" };
          "Child",
            Db_test_util.{ default_class with c_title = Some "Child";
                           c_extends = [ "Parent" ] } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "Object1";
                             pg_tags = [ "Parent"; "Child" ] };
            Db_test_util.blocks = [] } ]
      ()
  in
  let db = db_of conn in
  let parent_id =
    match ent_ident db "user.class/Parent" with
    | Some e -> e.id
    | None -> failwith "Parent class missing"
  in
  let objects = Db_class.get_class_objects db parent_id in
  let ids = List.map (fun (e : entity) -> e.id) objects in
  check "get-class-objects-dedupes-inherited-tags count=1"
    (List.length ids = 1);
  check "get-class-objects-dedupes-inherited-tags distinct"
    (List.sort_uniq compare ids = ids);
  check "get-class-objects-dedupes-inherited-tags ids match"
    (Db_class.get_class_object_ids db parent_id = ids)

(* get-class-object-ids-does-not-hydrate-each-object-test is ported once in
   the canonical frontend suite (Test_db_frontend_native); the endpoint group
   intentionally does not duplicate that class_test case. *)

(* (deftest get-class-objects-filters-hidden-objects-test ...) *)
let test_get_class_objects_filters_hidden_objects_test () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~classes:
        [ "Parent", Db_test_util.{ default_class with c_title = Some "Parent" };
          "Child",
            Db_test_util.{ default_class with c_title = Some "Child";
                           c_extends = [ "Parent" ] } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "Visible";
                             pg_tags = [ "Child" ] };
            Db_test_util.blocks = [] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "Deleted";
                             pg_tags = [ "Child" ];
                             pg_extra = [ "logseq.property/deleted-at", Db_test_util.Int64 1 ] };
            Db_test_util.blocks = [] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "Hidden";
                             pg_tags = [ "Child" ];
                             pg_extra = [ "logseq.property/hide?", Db_test_util.Bool true ] };
            Db_test_util.blocks = [] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "Hidden parent";
                             pg_extra = [ "logseq.property/hide?", Db_test_util.Bool true ] };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "Nested hidden";
                                b_tags = [ "Child" ] } ] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "Visible parent" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "Nested visible";
                                b_tags = [ "Child" ] } ] } ]
      ()
  in
  let db = db_of conn in
  let parent_id =
    match ent_ident db "user.class/Parent" with
    | Some e -> e.id
    | None -> failwith "Parent class missing"
  in
  let titles =
    List.sort compare
      (List.filter_map
         (fun (e : entity) -> Ldb.string_value e "block/title")
         (Db_class.get_class_objects db parent_id))
  in
  check "get-class-objects-filters-hidden-objects titles"
    (titles = [ "Nested visible"; "Visible" ]);
  let hidden = Option.get (Ldb.get_page db (String "hidden parent")) in
  let child = (List.hd (Ldb.get_children hidden)).id in
  check "never use an incomplete hidden subtree"
    (Db_class.descendant_set db ~budget:1 [hidden.id] = None);
  let subtree = Option.get (Db_class.descendant_set db ~budget:2 [hidden.id; hidden.id]) in
  check "count distinct descendants, including the hidden root"
    (Hashtbl.mem subtree hidden.id && Hashtbl.mem subtree child);
  let visible = (Option.get (Ldb.get_page db (String "visible"))).id in
  check "batch and point visibility checks preserve order and deduplicate"
    (Db_class.filter_visible_class_object_ids db [child; visible; hidden.id; visible]
     = [visible])

(* (deftest get-class-objects-includes-hide-by-default-properties-test ...) *)
let test_get_class_objects_includes_hide_by_default_properties_test () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "keywords",
            Db_test_util.{ default_property with
                           p_extra = [ "logseq.property/hide?", Db_test_util.Bool true ] };
          "author", Db_test_util.default_property;
          "deleted-prop", Db_test_util.default_property ]
      ()
  in
  let db = db_of conn in
  (* private built-in property analog of cljs :logseq.property/type *)
  Db_test_util.transact_maps conn
    [ [ "db/ident", Db_test_util.Kw "logseq.property/type";
        "block/title", Db_test_util.Str "Property type";
        "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Property" ];
        "logseq.property/built-in?", Db_test_util.Bool true ] ];
  (match ent_ident db "user.property/deleted-prop" with
   | Some deleted ->
       ignore
         (Db_transact.transact conn
            [ Wire.Array
                [ kw "db/add"; Wire.Int deleted.id
                ; kw "logseq.property/deleted-at"; Wire.Int 1 ] ]
            [])
   | None -> failwith "deleted-prop missing");
  let db = db_of conn in
  let property_class_id =
    match ent_ident db "logseq.class/Property" with
    | Some e -> e.id
    | None -> failwith "Property class missing"
  in
  let titles =
    List.map
      (fun (e : entity) -> Option.value (Ldb.string_value e "block/title") ~default:"")
      (Db_class.get_class_objects db property_class_id)
  in
  check "hide-by-default user properties appear in Property table (keywords)"
    (List.mem "keywords" titles);
  check "hide-by-default user properties appear in Property table (author)"
    (List.mem "author" titles);
  check "deleted properties stay out of the Property table"
    (not (List.mem "deleted-prop" titles));
  check "private built-in properties stay out of the Property table"
    (not (List.mem "Property type" titles))

(* (deftest private-create-page-tag-test ...) *)
let test_private_create_page_tag_test () =
  let open Db_class in
  check "private-create-page-tag ident authoritative Tag"
    (private_create_page_tag ~ident:"logseq.class/Tag" ~title:(Some "Tag") () = true);
  check "private-create-page-tag ident authoritative user class"
    (private_create_page_tag ~ident:"user.class/MyTag" ~title:(Some "Tag") () = false);
  check "private-create-page-tag ident authoritative Page"
    (private_create_page_tag ~ident:"logseq.class/Page" ~title:(Some "Page") () = false);
  check "private-create-page-tag title fallback Tag"
    (private_create_page_tag ~title:(Some "Tag") () = true);
  check "private-create-page-tag title fallback Property"
    (private_create_page_tag ~title:(Some "Property") () = true);
  check "private-create-page-tag title fallback Page"
    (private_create_page_tag ~title:(Some "Page") () = false);
  check "private-create-page-tag title fallback Task"
    (private_create_page_tag ~title:(Some "Task") () = false)

(* ---------- deps/outliner/test/logseq/outliner/property_test.cljs ---------- *)

(* cljs db-property/many? *)
let prop_is_many (e : entity) : bool =
  Ldb.value e "db/cardinality" = Some (Keyword "db.cardinality/many")

(* cljs set? on an entity attr value — materializes as a collection when
   the attr is cardinality many *)
let attr_is_set (e : entity) (a : attr) : bool =
  match entity_attr e a with
  | Some (Many_values _) | Some (Many_entities _) -> true
  | _ -> false

(* (deftest upsert-property! "Creates a property" ...) *)
let test_upsert_property () =
  let conn = Db_test_util.create_conn_with_blocks () in
  ignore
    (Outliner_property.upsert_property conn None
       (Wire.Map [ kw "logseq.property/type", kw "number" ])
       ~property_name:(Some "num") ~properties:[]);
  (match ent_ident (db_of conn) "user.property/num" with
   | Some e ->
       check "upsert-property! creates property with :number type"
         (Ldb.value e "logseq.property/type" = Some (Keyword "number"))
   | None -> check "upsert-property! creates property with :number type" false)

(* (deftest upsert-property! "Updates a property" ...) *)
let test_upsert_property_2 () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "num", Db_test_util.{ default_property with p_type = "number" } ]
      ()
  in
  let db = db_of conn in
  let old_updated_at =
    match ent_ident db "user.property/num" with
    | Some e ->
        (match Ldb.value e "block/updated-at" with
         | Some (Int64 t) -> Int64.to_float t
         | Some (Instant t) -> Int64.to_float t
         | Some (Float t) -> t
         | _ -> 0.)
    | None -> failwith "num missing"
  in
  (* testing "and change its cardinality" *)
  ignore
    (Outliner_property.upsert_property conn (Some "user.property/num")
       (Wire.Map [ kw "db/cardinality", kw "many" ])
       ~property_name:None ~properties:[]);
  let db = db_of conn in
  (match ent_ident db "user.property/num" with
   | Some e ->
       check "upsert-property! cardinality->many"
         (Ldb.value e "db/cardinality" = Some (Keyword "db.cardinality/many"));
       check "upsert-property! bumps block/updated-at"
         ((match Ldb.value e "block/updated-at" with
           | Some (Int64 t) -> Int64.to_float t
           | Some (Instant t) -> Int64.to_float t
           | Some (Float t) -> t
           | _ -> 0.)
          > old_updated_at)
   | None -> check "upsert-property! cardinality->many" false);
  (* testing "and change its type from a ref to a non-ref type" *)
  ignore
    (Outliner_property.upsert_property conn (Some "user.property/num")
       (Wire.Map [ kw "logseq.property/type", kw "checkbox" ])
       ~property_name:None ~properties:[]);
  let db = db_of conn in
  (match ent_ident db "user.property/num" with
   | Some e ->
       check "upsert-property! type->checkbox"
         (Ldb.value e "logseq.property/type" = Some (Keyword "checkbox"));
       check "upsert-property! checkbox drops db/valueType"
         (Ldb.value e "db/valueType" = None);
       check "upsert-property! checkbox resets many"
         (not (prop_is_many e))
   | None -> check "upsert-property! type->checkbox" false)

(* (deftest upsert-property! "Multiple properties that generate the same
   initial :db/ident" ...) *)
let test_upsert_property_3 () =
  let conn = Db_test_util.create_conn_with_blocks () in
  ignore
    (Outliner_property.upsert_property conn None
       (Wire.Map [ kw "logseq.property/type", kw "default" ])
       ~property_name:(Some "p1") ~properties:[]);
  ignore
    (Outliner_property.upsert_property conn None (Wire.Map [])
       ~property_name:(Some "p1") ~properties:[]);
  ignore
    (Outliner_property.upsert_property conn None (Wire.Map [])
       ~property_name:(Some "p1") ~properties:[]);
  let db = db_of conn in
  check "upsert-property! existing db/ident not modified"
    (match ent_ident db "user.property/p1" with
     | Some e ->
         Ldb.string_value e "block/title" = Some "p1"
         && Ldb.string_value e "block/name" = Some "p1"
         && Ldb.value e "logseq.property/type" = Some (Keyword "default")
     | None -> false);
  check "upsert-property! 2nd property gets unique ident"
    (match ent_ident db "user.property/p1-1" with
     | Some e -> Ldb.string_value e "block/title" = Some "p1"
     | None -> false);
  check "upsert-property! 3rd property gets unique ident"
    (match ent_ident db "user.property/p1-2" with
     | Some e -> Ldb.string_value e "block/title" = Some "p1"
     | None -> false)

(* (deftest upsert-property-rejects-type-change-with-existing-data ...) *)
let test_upsert_property_rejects_type_change_with_existing_data () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1";
                                b_properties = [ "status", Db_test_util.Str "active" ] } ] } ]
      ()
  in
  throws_with
    "upsert-property rejects type change with existing data"
    "type can't be changed"
    (fun () ->
       Outliner_property.upsert_property conn (Some "user.property/status")
         (Wire.Map [ kw "logseq.property/type", kw "number" ])
         ~property_name:None ~properties:[])

let test_upsert_property_rejects_type_change_with_existing_data_2 () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "empty-prop", Db_test_util.{ default_property with p_type = "default" } ]
      ()
  in
  ignore
    (Outliner_property.upsert_property conn (Some "user.property/empty-prop")
       (Wire.Map [ kw "logseq.property/type", kw "number" ])
       ~property_name:None ~properties:[]);
  (match ent_ident (db_of conn) "user.property/empty-prop" with
   | Some e ->
       check "upsert-property type change allowed with no values"
         (Ldb.value e "logseq.property/type" = Some (Keyword "number"))
   | None -> check "upsert-property type change allowed with no values" false)

(* (deftest upsert-property-type-change-to-non-cardinality-type-resets-many ...) *)
let test_upsert_property_type_change_to_non_cardinality_type_resets_many () =
  (* testing "changing an unused many property to checkbox or datetime
     restores :one" *)
  List.iter
    (fun property_type ->
       let conn =
         Db_test_util.create_conn_with_blocks
           ~properties:
             [ "note"
               , Db_test_util.{ default_property with p_type = "default" } ]
           ()
       in
       ignore
         (Outliner_property.upsert_property conn
            (Some "user.property/note")
            (Wire.Map [ kw "db/cardinality", kw "many" ])
            ~property_name:None ~properties:[]);
       ignore
         (Outliner_property.upsert_property conn
            (Some "user.property/note")
            (Wire.Map [ kw "logseq.property/type", kw property_type ])
            ~property_name:None ~properties:[]);
       match ent_ident (db_of conn) "user.property/note" with
       | Some e ->
           check ("upsert-property! type->" ^ property_type)
             (Ldb.value e "logseq.property/type"
             = Some (Keyword property_type));
           check ("upsert-property! " ^ property_type ^ " resets many")
             (not (prop_is_many e))
       | None -> check ("upsert-property! type->" ^ property_type) false)
    [ "checkbox"; "datetime" ];
  (* testing "changing an unused many property to another cardinality type
     keeps :many" *)
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "note", Db_test_util.{ default_property with p_type = "default" } ]
      ()
  in
  ignore
    (Outliner_property.upsert_property conn (Some "user.property/note")
       (Wire.Map [ kw "db/cardinality", kw "many" ])
       ~property_name:None ~properties:[]);
  ignore
    (Outliner_property.upsert_property conn (Some "user.property/note")
       (Wire.Map [ kw "logseq.property/type", kw "number" ])
       ~property_name:None ~properties:[]);
  (match ent_ident (db_of conn) "user.property/note" with
   | Some e ->
       check "upsert-property! type->number"
         (Ldb.value e "logseq.property/type" = Some (Keyword "number"));
       check "upsert-property! type->number keeps many" (prop_is_many e)
   | None -> check "upsert-property! type->number" false)

(* (deftest upsert-property-schema-restore-skips-many-to-one-when-other-fields-present ...) *)
let test_upsert_property_schema_restore_skips_many_to_one () =
  (* testing "replaying a schema that includes :one plus type keeps :many
     when values exist" *)
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" }
          ; Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1"
                               ; b_properties =
                                   [ "note", Db_test_util.Str "text 1" ] } ] } ]
      ()
  in
  ignore
    (Outliner_property.upsert_property conn (Some "user.property/note")
       (Wire.Map [ kw "db/cardinality", kw "many" ])
       ~property_name:None ~properties:[]);
  ignore
    (Outliner_property.upsert_property conn (Some "user.property/note")
       (Wire.Map
          [ kw "logseq.property/type", kw "default"
          ; kw "db/cardinality", kw "one" ])
       ~property_name:None ~properties:[]);
  (match ent_ident (db_of conn) "user.property/note" with
   | Some e -> check "schema replay keeps many" (prop_is_many e)
   | None -> check "schema replay keeps many" false);
  check "b1 note value is a set"
    (attr_is_set
       (Option.get
          (Db_test_util.find_block_by_content (db_of conn) "b1"))
       "user.property/note")

(* (deftest upsert-property-omitted-cardinality-keeps-many-with-closed-values ...) *)
let test_upsert_property_omitted_cardinality_keeps_many_with_closed_values () =
  (* testing "omitting :db/cardinality does not convert many to one when
     choices exist" *)
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "status"
          , Db_test_util.{ default_property with
              p_type = "default"
            ; p_closed_values =
                [ { Db_test_util.cv_value = "active"
                  ; cv_uuid = None
                  ; cv_ident = None
                  ; cv_icon = None
                  ; cv_properties = [] } ] } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" }
          ; Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1"
                               ; b_properties =
                                   [ "status", Db_test_util.Str "active" ] } ] } ]
      ()
  in
  ignore
    (Outliner_property.upsert_property conn (Some "user.property/status")
       (Wire.Map [ kw "db/cardinality", kw "many" ])
       ~property_name:None ~properties:[]);
  (match ent_ident (db_of conn) "user.property/status" with
   | Some e -> check "status many" (prop_is_many e)
   | None -> check "status many" false);
  ignore
    (Outliner_property.upsert_property conn (Some "user.property/status")
       (Wire.Map [ kw "logseq.property/type", kw "default" ])
       ~property_name:None ~properties:[]);
  (match ent_ident (db_of conn) "user.property/status" with
   | Some e -> check "omitted cardinality keeps many" (prop_is_many e)
   | None -> check "omitted cardinality keeps many" false);
  check "b1 status value is a set"
    (attr_is_set
       (Option.get
          (Db_test_util.find_block_by_content (db_of conn) "b1"))
       "user.property/status")

(* (deftest upsert-property-rejects-many-to-one-with-existing-data ...) *)
let test_upsert_property_rejects_many_to_one_with_existing_data () =
  (* testing "Changing many to one is rejected when property has values" *)
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" }
          ; Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1"
                               ; b_properties =
                                   [ "note", Db_test_util.Str "text 1" ] } ] } ]
      ()
  in
  ignore
    (Outliner_property.upsert_property conn (Some "user.property/note")
       (Wire.Map [ kw "db/cardinality", kw "many" ])
       ~property_name:None ~properties:[]);
  (match ent_ident (db_of conn) "user.property/note" with
   | Some e -> check "note many" (prop_is_many e)
   | None -> check "note many" false);
  throws_with
    "upsert-property rejects many-to-one with existing data"
    "multiple values to one value"
    (fun () ->
       Outliner_property.upsert_property conn (Some "user.property/note")
         (Wire.Map [ kw "db/cardinality", kw "one" ])
         ~property_name:None ~properties:[])

let test_upsert_property_updates_and_clears_classes () =
  let conn = Db_test_util.create_conn () in
  Db_test_util.transact_maps conn
    [ [ "db/ident", Db_test_util.Kw "user.class/person"
      ; "block/name", Db_test_util.Str "person"
      ; "block/title", Db_test_util.Str "Person"
      ; "block/tags", Db_test_util.Kw "logseq.class/Tag" ]
    ; [ "db/ident", Db_test_util.Kw "user.class/team"
      ; "block/name", Db_test_util.Str "team"
      ; "block/title", Db_test_util.Str "Team"
      ; "block/tags", Db_test_util.Kw "logseq.class/Tag" ] ];
  let db = db_of conn in
  let person_id = (Option.get (ent_ident db "user.class/person")).id in
  let team_id = (Option.get (ent_ident db "user.class/team")).id in
  let stored_class_ids () =
    let prop = Option.get (ent_ident (db_of conn) "user.property/owner") in
    Ldb.values prop "logseq.property/classes"
    |> List.filter_map (function Ref id -> Some id | _ -> None)
    |> List.sort Int.compare
  in
  ignore
    (Outliner_property.upsert_property conn (Some "user.property/owner")
       (Wire.Map
          [ kw "logseq.property/type", kw "node"
          ; kw "logseq.property/classes",
            Wire.Set [ Wire.Int person_id; Wire.Int team_id ] ])
       ~property_name:(Some "owner") ~properties:[]);
  check "initial classes stored"
    (stored_class_ids () = List.sort Int.compare [ person_id; team_id ]);
  ignore
    (Outliner_property.upsert_property conn (Some "user.property/owner")
       (Wire.Map
          [ kw "logseq.property/classes", Wire.Set [ Wire.Int team_id ] ])
       ~property_name:None ~properties:[]);
  check "replacement retracts omitted class" (stored_class_ids () = [ team_id ]);
  ignore
    (Outliner_property.upsert_property conn (Some "user.property/owner")
       (Wire.Map [ kw "logseq.property/hide?", Wire.Bool true ])
       ~property_name:None ~properties:[]);
  check "omitting classes leaves existing classes untouched"
    (stored_class_ids () = [ team_id ]);
  ignore
    (Outliner_property.upsert_property conn (Some "user.property/owner")
       (Wire.Map [ kw "logseq.property/classes", Wire.Set [] ])
       ~property_name:None ~properties:[]);
  check "empty classes set clears all classes" (stored_class_ids () = []);
  ignore
    (Outliner_property.upsert_property conn (Some "user.property/open-rel")
       (Wire.Map
          [ kw "logseq.property/type", kw "node"
          ; kw "logseq.property/classes", Wire.Set [] ])
       ~property_name:(Some "open-rel") ~properties:[]);
  let open_rel = Option.get (ent_ident (db_of conn) "user.property/open-rel") in
  check "create with empty classes set stores node property without classes"
    (Ldb.value open_rel "logseq.property/type" = Some (Keyword "node")
     && Ldb.values open_rel "logseq.property/classes" = [])

(* (deftest convert-property-input-string ...)
   cljs calls the private fn with a bare property map; the OCaml fn takes an
   entity — seed ident entities carrying just :logseq.property/type. *)
let test_convert_property_input_string () =
  let conn = Db_test_util.create_conn () in
  Db_test_util.transact_maps conn
    [ [ "db/ident", Db_test_util.Kw "user.property/p-number";
        "logseq.property/type", Db_test_util.Kw "number" ];
      [ "db/ident", Db_test_util.Kw "user.property/p-url";
        "logseq.property/type", Db_test_util.Kw "url" ];
      [ "db/ident", Db_test_util.Kw "user.property/p-date";
        "logseq.property/type", Db_test_util.Kw "date" ];
      [ "db/ident", Db_test_util.Kw "user.property/p-any";
        "logseq.property/type", Db_test_util.Kw "any" ];
      [ "db/ident", Db_test_util.Kw "user.property/p-none" ] ];
  let db = db_of conn in
  let prop_of i =
    match ent_ident db i with Some e -> e | None -> failwith "prop missing"
  in
  let test_uuid = "8e2e810d-06a6-4bb9-a6b4-e42943b2e2f0" in
  check "convert-property-input-string number int"
    (Outliner_property.convert_property_input_string None
       (prop_of "user.property/p-number") (Wire.String "1")
     = Wire.Float 1.);
  check "convert-property-input-string number float"
    (Outliner_property.convert_property_input_string None
       (prop_of "user.property/p-number") (Wire.String "1.2")
     = Wire.Float 1.2);
  List.iter
    (fun ident ->
       check ("convert-property-input-string " ^ ident ^ " uuid passthrough")
         (Outliner_property.convert_property_input_string None
            (prop_of ident) (Wire.Uuid test_uuid)
          = Wire.Uuid test_uuid))
    [ "user.property/p-url"; "user.property/p-date"; "user.property/p-any";
      "user.property/p-none" ]

(* (deftest create-property-text-block! "Create a new :default property value" ...) *)
let test_create_property_text_block () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1";
                                b_properties = [ "default", Db_test_util.Str "foo" ] };
                Db_test_util.{ default_block with b_title = Some "b2" } ] } ]
      ()
  in
  let db = db_of conn in
  let block =
    match Db_test_util.find_block_by_content db "b2" with
    | Some b -> b
    | None -> failwith "b2 missing"
  in
  ignore
    (Outliner_property.create_property_text_block conn
       ~block_id:(Some (Wire.Int block.id)) "user.property/default"
       (Wire.String "") ());
  let b2' =
    match Db_test_util.find_block_by_content (db_of conn) "b2" with
    | Some b -> b
    | None -> failwith "b2 missing after"
  in
  (match prop_value_ents b2' "user.property/default" with
   | [ pv ] ->
       check "create-property-text-block! new property value created" true;
       check "create-property-text-block! value content"
         (prop_value_content pv = "");
       check "create-property-text-block! created-from-property"
         (match Ldb.ref_ents pv "logseq.property/created-from-property" with
          | [ src ] -> ident_kw src = "user.property/default"
          | _ ->
              (match Ldb.value pv "logseq.property/created-from-property" with
               | Some (Ref id) ->
                   (match Ldb.ent_of_id pv.db id with
                    | Some s -> ident_kw s = "user.property/default"
                    | None -> false)
               | _ -> false))
   | _ -> check "create-property-text-block! new property value created" false)

(* (deftest create-property-text-block! "Create cases for a new :one :number
   property value" ...) *)
let test_create_property_text_block_2 () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1";
                                b_properties = [ "num", Db_test_util.Int64 2 ] };
                Db_test_util.{ default_block with b_title = Some "b2" } ] } ]
      ()
  in
  let db = db_of conn in
  let block =
    match Db_test_util.find_block_by_content db "b2" with
    | Some b -> b
    | None -> failwith "b2 missing"
  in
  ignore
    (Outliner_property.create_property_text_block conn
       ~block_id:(Some (Wire.Int block.id)) "user.property/num"
       (Wire.String "3") ());
  let b2' =
    match Db_test_util.find_block_by_content (db_of conn) "b2" with
    | Some b -> b
    | None -> failwith "b2 missing after"
  in
  (match prop_value_ents b2' "user.property/num" with
   | [ pv ] ->
       check "create-property-text-block! :number value created" true;
       check "create-property-text-block! :number value content"
         (Ldb.value pv "logseq.property/value" = Some (Float 3.));
       check "create-property-text-block! :number created-from-property"
         (prop_value_ents pv "logseq.property/created-from-property"
          |> List.exists (fun s -> ident_kw s = "user.property/num"))
   | _ -> check "create-property-text-block! :number value created" false);
  throws_with
    "create-property-text-block! wrong value not transacted"
    "Can't convert"
    (fun () ->
       Outliner_property.create_property_text_block conn
         ~block_id:(Some (Wire.Int block.id)) "user.property/num"
         (Wire.String "Not a number") ())

let test_set_block_property_rejects_invalid_number_string () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "num", Db_test_util.{ default_property with p_type = "number" } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1" } ] } ]
      ()
  in
  let block =
    match Db_test_util.find_block_by_content (db_of conn) "b1" with
    | Some b -> b
    | None -> failwith "b1 missing"
  in
  Outliner_property.set_block_property conn (Wire.Int block.id)
    "user.property/num" (Wire.Int 99);
  throws_with "invalid number string is rejected"
    "Can't convert"
    (fun () ->
       Outliner_property.set_block_property conn (Wire.Int block.id)
         "user.property/num" (Wire.String "abc"));
  let block =
    match Db_test_util.find_block_by_content (db_of conn) "b1" with
    | Some b -> b
    | None -> failwith "b1 missing after invalid write"
  in
  match prop_value_ents block "user.property/num" with
  | [ value ] ->
      check "invalid number write preserves the existing value"
        (prop_value_content value = "99")
  | _ -> check "invalid number write preserves the existing value" false

(* (deftest create-property-text-block! "Create new :many :number property
   values" ...) *)
let test_number_default_value_accepts_text_input () =
  let conn = Db_test_util.create_conn_with_blocks
    ~properties:["num", { Db_test_util.default_property with p_type = "number" }] () in
  let property = Option.get (Datascript.entity (db_of conn) (Ident "user.property/num")) in
  ignore (Outliner_property.create_property_text_block conn
    ~block_id:(Some (Wire.Int property.id)) "logseq.property/default-value" (Wire.String "5") ());
  let property = Option.get (Datascript.entity (db_of conn) (Ident "user.property/num")) in
  let value = Option.get (Ldb.ref_ent property "logseq.property/default-value") in
  check "numeric default content is retained"
    (match Db_property.property_value_content value with Some (Int64 5L) -> true | Some (Float 5.) -> true | _ -> false)

let test_create_property_text_block_3 () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "num-many",
            Db_test_util.{ default_property with p_type = "number";
                           p_cardinality_many = true } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1";
                                b_properties =
                                  [ "num-many", Db_test_util.Set_ [ Db_test_util.Int64 2 ] ] };
                Db_test_util.{ default_block with b_title = Some "b2" } ] } ]
      ()
  in
  let db = db_of conn in
  let block =
    match Db_test_util.find_block_by_content db "b2" with
    | Some b -> b
    | None -> failwith "b2 missing"
  in
  List.iter
    (fun s ->
       ignore
         (Outliner_property.create_property_text_block conn
            ~block_id:(Some (Wire.Int block.id)) "user.property/num-many"
            (Wire.String s) ()))
    [ "3"; "4"; "5" ];
  let b2' =
    match Db_test_util.find_block_by_content (db_of conn) "b2" with
    | Some b -> b
    | None -> failwith "b2 missing after"
  in
  let pves = prop_value_ents b2' "user.property/num-many" in
  let values =
    List.filter_map
      (fun e ->
         match Ldb.value e "logseq.property/value" with
         | Some (Float f) -> Some f
         | _ -> None)
      pves
    |> List.sort_uniq compare
  in
  check "create-property-text-block! many number values"
    (values = [ 3.; 4.; 5. ])

(* (deftest set-block-property-basic-cases ...) *)
let test_set_block_property_basic_cases () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1";
                                b_properties = [ "num", Db_test_util.Int64 2 ] };
                Db_test_util.{ default_block with b_title = Some "b2" } ] } ]
      ()
  in
  let db = db_of conn in
  let property_value =
    match
      Db_test_util.find_block_by_content db "b1"
      |> Option.map (fun b -> prop_value_ents b "user.property/num")
    with
    | Some [ pv ] -> pv
    | _ -> failwith "b1 num property value missing"
  in
  let block_uuid =
    match Db_test_util.find_block_by_content db "b2" with
    | Some b -> uuid_of b
    | None -> failwith "b2 missing"
  in
  Outliner_property.set_block_property conn
    (block_uuid_ref block_uuid) "user.property/num" (Wire.Int property_value.id);
  let b2' =
    match Db_test_util.find_block_by_content (db_of conn) "b2" with
    | Some b -> b
    | None -> failwith "b2 missing after"
  in
  check "set-block-property! sets :number value with existing entity"
    (match prop_value_ents b2' "user.property/num" with
     | [ pv ] -> pv.id = property_value.id
     | _ -> false);
  (* empty-placeholder — seed the ident entity like the cljs ontology *)
  Db_test_util.transact_maps conn
    [ [ "db/ident", Db_test_util.Kw "logseq.property/empty-placeholder" ] ];
  let empty_placeholder_id =
    match ent_ident (db_of conn) "logseq.property/empty-placeholder" with
    | Some e -> e.id
    | None -> failwith "empty-placeholder missing"
  in
  Outliner_property.set_block_property conn
    (block_uuid_ref block_uuid) "user.property/num"
    (Wire.Int empty_placeholder_id);
  let b2'' =
    match ent_uuid (db_of conn) block_uuid with
    | Some b -> b
    | None -> failwith "b2 missing after"
  in
  check "set-block-property! empty-placeholder stored as value"
    (match prop_value_ents b2'' "user.property/num" with
     | [ pv ] ->
         (match Ldb.value pv "logseq.property/value" with
          | Some (Ref id) -> id = empty_placeholder_id
          | Some (Int64 id) -> Int64.equal id (Int64.of_int empty_placeholder_id)
          | _ -> pv.id = empty_placeholder_id)
     | _ -> false)

(* set-block-property "Update a :number value with existing value" *)
let test_set_block_property_basic_cases_2 () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1";
                                b_properties = [ "num", Db_test_util.Int64 2 ] };
                Db_test_util.{ default_block with b_title = Some "b2";
                                b_properties = [ "num", Db_test_util.Int64 3 ] } ] } ]
      ()
  in
  let db = db_of conn in
  let property_value =
    match
      Db_test_util.find_block_by_content db "b1"
      |> Option.map (fun b -> prop_value_ents b "user.property/num")
    with
    | Some [ pv ] -> pv
    | _ -> failwith "b1 num property value missing"
  in
  let block_uuid =
    match Db_test_util.find_block_by_content db "b2" with
    | Some b -> uuid_of b
    | None -> failwith "b2 missing"
  in
  Outliner_property.set_block_property conn
    (block_uuid_ref block_uuid) "user.property/num" (Wire.Int property_value.id);
  let b2' =
    match Db_test_util.find_block_by_content (db_of conn) "b2" with
    | Some b -> b
    | None -> failwith "b2 missing after"
  in
  check "set-block-property! updates :number value"
    (match prop_value_ents b2' "user.property/num" with
     | [ pv ] -> pv.id = property_value.id
     | _ -> false)

(* (deftest set-block-property-with-non-ref-values ...) *)
let test_set_block_property_with_non_ref_values () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "logseq.property/order-list-type", Db_test_util.default_property ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1";
                                b_properties =
                                  [ "logseq.property/order-list-type",
                                    Db_test_util.Str "number" ] };
                Db_test_util.{ default_block with b_title = Some "b2" } ] } ]
      ()
  in
  let db = db_of conn in
  let property_value =
    match
      Db_test_util.find_block_by_content db "b1"
      |> Option.map (fun b -> prop_value_ents b "logseq.property/order-list-type")
    with
    | Some [ pv ] -> pv
    | _ -> failwith "b1 order-list-type property value missing"
  in
  let block_uuid =
    match Db_test_util.find_block_by_content db "b2" with
    | Some b -> uuid_of b
    | None -> failwith "b2 missing"
  in
  Outliner_property.set_block_property conn
    (block_uuid_ref block_uuid) "logseq.property/order-list-type"
    (Wire.String "number");
  let b2' =
    match Db_test_util.find_block_by_content (db_of conn) "b2" with
    | Some b -> b
    | None -> failwith "b2 missing after"
  in
  (match prop_value_ents b2' "logseq.property/order-list-type" with
   | [ pv ] ->
       check "set-block-property! :default value sets" true;
       check "set-block-property! :default reuses existing value entity"
         (pv.id = property_value.id)
   | _ -> check "set-block-property! :default value sets" false)

let test_set_block_property_map_values_stay_scalar () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "logseq.property.table/sized-columns",
          Db_test_util.{ default_property with p_type = "map" } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1" } ] } ]
      ()
  in
  let block_uuid =
    match Db_test_util.find_block_by_content (db_of conn) "b1" with
    | Some b -> uuid_of b
    | None -> failwith "b1 missing"
  in
  Outliner_property.set_block_property conn
    (block_uuid_ref block_uuid) "logseq.property.table/sized-columns"
    (Wire.Map [ (Wire.Keyword "block/tags", Wire.Int 210) ]);
  let b1' =
    match Db_test_util.find_block_by_content (db_of conn) "b1" with
    | Some b -> b
    | None -> failwith "b1 missing after"
  in
  check "set-block-property! keeps opaque map numbers scalar"
    (Ldb.value b1' "logseq.property.table/sized-columns"
     = Some (Map [ (Keyword "block/tags", Int64 210L) ]))

(* set-block-property "Setting :checkbox with same property value reuses
   existing entity" *)
let test_set_block_property_with_non_ref_values_2 () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "checkbox", Db_test_util.{ default_property with p_type = "checkbox" } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1";
                                b_properties = [ "checkbox", Db_test_util.Bool true ] };
                Db_test_util.{ default_block with b_title = Some "b2" } ] } ]
      ()
  in
  let db = db_of conn in
  let property_value =
    match Db_test_util.find_block_by_content db "b1" with
    | Some b -> Ldb.value b "user.property/checkbox"
    | _ -> failwith "b1 checkbox property value missing"
  in
  let block_uuid =
    match Db_test_util.find_block_by_content db "b2" with
    | Some b -> uuid_of b
    | None -> failwith "b2 missing"
  in
  Outliner_property.set_block_property conn
    (block_uuid_ref block_uuid) "user.property/checkbox" (Wire.Bool true);
  let b2' =
    match Db_test_util.find_block_by_content (db_of conn) "b2" with
    | Some b -> b
    | None -> failwith "b2 missing after"
  in
  check "set-block-property! checkbox value set"
    (Ldb.value b2' "user.property/checkbox" = Some (Bool true));
  check "set-block-property! checkbox reuses value"
    (Ldb.value b2' "user.property/checkbox" = property_value)

(* (deftest remove-block-property! ...) *)
let test_remove_block_property () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1";
                                b_properties = [ "default", Db_test_util.Str "foo" ] } ] } ]
      ()
  in
  let db = db_of conn in
  let block =
    match Db_test_util.find_block_by_content db "b1" with
    | Some b -> b
    | None -> failwith "b1 missing"
  in
  check "remove-block-property! precondition"
    (Ldb.value block "user.property/default" <> None);
  Outliner_property.remove_block_property conn
    (block_uuid_ref (uuid_of block)) "user.property/default";
  (match Db_test_util.find_block_by_content (db_of conn) "b1" with
   | Some updated ->
       check "remove-block-property! deletes block property"
         (Ldb.value updated "user.property/default" = None)
   | None -> check "remove-block-property! deletes block property" false)

(* (deftest batch-set-property! "Set built-in property values for multiple
   blocks" ...) — user.property/order-list-type stands in for the built-in
   (same default-type write path). *)
let test_batch_set_property () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties: [ "order-list-type", Db_test_util.default_property ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "item 1" };
                Db_test_util.{ default_block with b_title = Some "item 2" } ] } ]
      ()
  in
  let db = db_of conn in
  let block_uuids =
    List.map
      (fun t ->
         match Db_test_util.find_block_by_content db t with
         | Some b -> Wire.Uuid (uuid_of b)
         | None -> failwith "block missing")
      [ "item 1"; "item 2" ]
  in
  Outliner_property.batch_set_property conn block_uuids
    "user.property/order-list-type" (Wire.String "number") ();
  let contents =
    List.map
      (fun t ->
         match Db_test_util.find_block_by_content (db_of conn) t with
         | Some b ->
             (match prop_value_ents b "user.property/order-list-type" with
              | [ pv ] -> prop_value_content pv
              | _ ->
                  (match Ldb.value b "user.property/order-list-type" with
                   | Some (String s) -> s
                   | _ -> "MISSING"))
         | None -> "MISSING")
      [ "item 1"; "item 2" ]
  in
  check "batch-set-property! values are batch set"
    (contents = [ "number"; "number" ])

(* batch-set-property "Set custom default-many property values from string
   vector" *)
let test_batch_set_property_2 () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "reproducible-steps",
            Db_test_util.{ default_property with p_cardinality_many = true;
                           p_extra = [ "logseq.property/public?", Db_test_util.Bool true ] } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "target" } ] } ]
      ()
  in
  let block_uuid =
    match Db_test_util.find_block_by_content (db_of conn) "target" with
    | Some b -> uuid_of b
    | None -> failwith "target missing"
  in
  Outliner_property.batch_set_property conn [ Wire.Uuid block_uuid ]
    "user.property/reproducible-steps"
    (Wire.Array [ Wire.String "Step 1"; Wire.String "Step 2"; Wire.String "Step 3" ])
    ();
  (match ent_uuid (db_of conn) block_uuid with
   | Some b ->
       let contents =
         List.sort compare
           (List.map prop_value_content
              (prop_value_ents b "user.property/reproducible-steps"))
       in
       check "batch-set-property! string vector persisted as many values"
         (contents = [ "Step 1"; "Step 2"; "Step 3" ])
   | None -> check "batch-set-property! string vector persisted" false)

(* batch-set-property "Set custom default-many property values from id
   vector" *)
let test_batch_set_property_3 () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "reproducible-steps",
            Db_test_util.{ default_property with p_cardinality_many = true;
                           p_extra = [ "logseq.property/public?", Db_test_util.Bool true ] } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "source";
                                b_properties =
                                  [ "reproducible-steps",
                                    Db_test_util.Set_
                                      [ Db_test_util.Str "Step 1";
                                        Db_test_util.Str "Step 2";
                                        Db_test_util.Str "Step 3" ] ] };
                Db_test_util.{ default_block with b_title = Some "target" } ] } ]
      ()
  in
  let db = db_of conn in
  let source_ids =
    match Db_test_util.find_block_by_content db "source" with
    | Some b ->
        List.map (fun e -> Wire.Int e.id)
          (prop_value_ents b "user.property/reproducible-steps")
    | None -> failwith "source missing"
  in
  let target_uuid =
    match Db_test_util.find_block_by_content db "target" with
    | Some b -> uuid_of b
    | None -> failwith "target missing"
  in
  Outliner_property.batch_set_property conn [ Wire.Uuid target_uuid ]
    "user.property/reproducible-steps" (Wire.Array source_ids) ();
  (match ent_uuid (db_of conn) target_uuid with
   | Some b ->
       let contents =
         List.sort compare
           (List.map prop_value_content
              (prop_value_ents b "user.property/reproducible-steps"))
       in
       check "batch-set-property! id vector persisted as many values"
         (contents = [ "Step 1"; "Step 2"; "Step 3" ])
   | None -> check "batch-set-property! id vector persisted" false)

(* batch-set-property-stores-explicit-literal-numbers — cljs
   property_test: literal integers including 0, negatives, and
   coincidental entity ids store as numbers under {:entity-id? false};
   {:entity-id? true} keeps the integer as the ref itself. *)
let test_batch_set_property_stores_explicit_literal_numbers () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "rating", Db_test_util.{ default_property with p_type = "number" } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1" };
                Db_test_util.{ default_block with b_title = Some "b2" } ] } ]
      ()
  in
  let find t = Db_test_util.find_block_by_content (db_of conn) t in
  let uuid t =
    match find t with Some b -> uuid_of b | None -> failwith (t ^ " missing")
  in
  let rating_id t =
    match find t with
    | Some b ->
        (match prop_value_ents b "user.property/rating" with
         | [ pv ] -> pv.id
         | _ -> -1)
    | None -> -1
  in
  let rating_content t =
    match find t with
    | Some b ->
        (match prop_value_ents b "user.property/rating" with
         | [ pv ] -> prop_value_content pv
         | _ -> "MISSING")
    | None -> "MISSING"
  in
  Outliner_property.batch_set_property conn [ Wire.Uuid (uuid "b1") ]
    "user.property/rating" (Wire.Int 0) ~entity_id_opt:(Some false) ();
  check "literal 0" (rating_content "b1" = "0");
  Outliner_property.batch_set_property conn [ Wire.Uuid (uuid "b1") ]
    "user.property/rating" (Wire.Int (-3)) ~entity_id_opt:(Some false) ();
  check "literal -3" (rating_content "b1" = "-3");
  Outliner_property.batch_set_property conn [ Wire.Uuid (uuid "b1") ]
    "user.property/rating" (Wire.Int 2) ~entity_id_opt:(Some false) ();
  let value_block_id = rating_id "b1" in
  check "value block id resolved" (value_block_id > 0);
  Outliner_property.batch_set_property conn [ Wire.Uuid (uuid "b2") ]
    "user.property/rating" (Wire.Int value_block_id)
    ~entity_id_opt:(Some false) ();
  check "coincidental eid stored as number"
    (rating_content "b2" = Printf.sprintf "%d" value_block_id);
  check "not a ref to the other value block"
    (rating_id "b2" <> value_block_id);
  check "content is not 2" (rating_content "b2" <> "2");
  Outliner_property.batch_set_property conn [ Wire.Uuid (uuid "b2") ]
    "user.property/rating" (Wire.Int value_block_id)
    ~entity_id_opt:(Some true) ();
  check "entity-id? true stores the eid as ref"
    (rating_id "b2" = value_block_id);
  check "ref reads back as 2" (rating_content "b2" = "2")

(* number-closed-choices-preserve-implicit-entity-ids — cljs
   property_test: with no :entity-id? option a number closed value's
   eid still resolves to that choice (auto ref resolution). *)
let test_number_closed_choices_preserve_implicit_entity_ids () =
  let first_uuid = "00000000-0000-4000-9000-00000000f001" in
  let second_uuid = "00000000-0000-4000-9000-00000000f002" in
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "rating"
          , Db_test_util.{ default_property with
              p_type = "number"
            ; p_closed_values =
                [ { Db_test_util.cv_value = "1"
                  ; cv_uuid = Some first_uuid
                  ; cv_ident = None
                  ; cv_icon = None
                  ; cv_properties = [] }
                ; { Db_test_util.cv_value = "2"
                  ; cv_uuid = Some second_uuid
                  ; cv_ident = None
                  ; cv_icon = None
                  ; cv_properties = [] } ] } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1" } ] } ]
      ()
  in
  let db = db_of conn in
  let block_id =
    match Db_test_util.find_block_by_content db "b1" with
    | Some b -> b.id
    | None -> failwith "b1 missing"
  in
  let choice_id u =
    match Datascript.entity db (Lookup_ref ("block/uuid", Uuid u)) with
    | Some e -> e.id
    | None -> failwith "choice missing"
  in
  let first_id = choice_id first_uuid and second_id = choice_id second_uuid in
  let rating_id () =
    match Ldb.ent_of_id (db_of conn) block_id with
    | Some b ->
        (match prop_value_ents b "user.property/rating" with
         | [ pv ] -> pv.id
         | _ -> -1)
    | None -> -1
  in
  let rating_content () =
    match Ldb.ent_of_id (db_of conn) block_id with
    | Some b ->
        (match prop_value_ents b "user.property/rating" with
         | [ pv ] -> prop_value_content pv
         | _ -> "MISSING")
    | None -> "MISSING"
  in
  Outliner_property.batch_set_property conn [ Wire.Int block_id ]
    "user.property/rating" (Wire.Int first_id) ();
  check "batch-set keeps implicit eid" (rating_id () = first_id);
  Outliner_property.set_block_property conn (Wire.Int block_id)
    "user.property/rating" (Wire.Int second_id);
  check "set-block-property keeps implicit eid" (rating_id () = second_id);
  check "content is 2" (rating_content () = "2")

(* batch-set-many-numbers-preserves-literal-mode — cljs property_test:
   :entity-id? false applies per element of a many number property. *)
let test_batch_set_many_numbers_preserves_literal_mode () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "ratings"
          , Db_test_util.{ default_property with
              p_type = "number"; p_cardinality_many = true } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1" };
                Db_test_util.{ default_block with b_title = Some "b2" } ] } ]
      ()
  in
  let find t = Db_test_util.find_block_by_content (db_of conn) t in
  let uuid t =
    match find t with Some b -> uuid_of b | None -> failwith (t ^ " missing")
  in
  (* seed b1.ratings = {2} *)
  Outliner_property.batch_set_property conn [ Wire.Uuid (uuid "b1") ]
    "user.property/ratings" (Wire.Int 2) ~entity_id_opt:(Some false) ();
  let value_id =
    match find "b1" with
    | Some b ->
        (match prop_value_ents b "user.property/ratings" with
         | [ pv ] -> pv.id
         | _ -> failwith "b1 rating missing")
    | None -> failwith "b1 missing"
  in
  let b2_uuid = uuid "b2" in
  Outliner_property.batch_set_property conn [ Wire.Uuid b2_uuid ]
    "user.property/ratings"
    (Wire.Array [ Wire.Int 0; Wire.Int (-3); Wire.Int value_id ])
    ~entity_id_opt:(Some false) ();
  (match ent_uuid (db_of conn) b2_uuid with
   | Some b ->
       let contents =
         List.sort compare
           (List.map prop_value_content
              (prop_value_ents b "user.property/ratings"))
       in
       check "many literals preserved"
         (contents
          = List.sort compare
              [ "0"; "-3"; Printf.sprintf "%d" value_id ])
   | None -> check "many literals preserved" false)

(* batch-set-property "Invalid many values throw and don't partially persist" *)
let test_batch_set_property_4 () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "reproducible-steps",
            Db_test_util.{ default_property with p_cardinality_many = true;
                           p_extra = [ "logseq.property/public?", Db_test_util.Bool true ] } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "target" } ] } ]
      ()
  in
  let block_uuid =
    match Db_test_util.find_block_by_content (db_of conn) "target" with
    | Some b -> uuid_of b
    | None -> failwith "target missing"
  in
  throws_any "batch-set-property! invalid many values throw"
    (fun () ->
       Outliner_property.batch_set_property conn [ Wire.Uuid block_uuid ]
         "user.property/reproducible-steps"
         (Wire.Array [ Wire.Int 999999 ]) ());
  (match ent_uuid (db_of conn) block_uuid with
   | Some b ->
       check "batch-set-property! no partial values on failure"
         (prop_value_ents b "user.property/reproducible-steps" = [])
   | None -> check "batch-set-property! no partial values on failure" false)

(* (deftest status-property-setting-classes ...) *)
let test_status_property_setting_classes () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~classes:
        [ "Cat", Db_test_util.default_class;
          "Project",
            Db_test_util.{ default_class with
                           c_class_properties = [ "logseq.property/status" ] } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "" };
                Db_test_util.{ default_block with b_title = Some "cat task";
                                b_tags = [ "Cat" ] };
                Db_test_util.{ default_block with b_title = Some "project task";
                                b_tags = [ "Project" ] } ] } ]
      (* seed the built-in Task class, status property and status.doing closed
         value BEFORE fixture tx — the cljs ontology provides these and
         :logseq.property.class/properties resolves the ident refs *)
      ~pre_txs:
        [ [ "db/ident", Db_test_util.Kw "logseq.class/Task";
            "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Tag" ];
            "block/title", Db_test_util.Str "Task";
            "block/name", Db_test_util.Str "task" ];
          [ "db/ident", Db_test_util.Kw "logseq.property/status";
            "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Property" ];
            "block/title", Db_test_util.Str "status";
            "block/name", Db_test_util.Str "status";
            "logseq.property/type", Db_test_util.Kw "default" ];
          [ "db/ident", Db_test_util.Kw "logseq.property/status.doing";
            "block/title", Db_test_util.Str "Doing";
            "block/page", Db_test_util.Kw "logseq.property/status";
            "block/parent", Db_test_util.Kw "logseq.property/status";
            "block/closed-value-property", Db_test_util.Kw "logseq.property/status" ] ]
      ()
  in
  let db = db_of conn in
  let uuid_of_title t =
    match Db_test_util.find_block_by_content db t with
    | Some b -> uuid_of b
    | None ->
        (match Db_test_util.find_page_by_title db t with
         | Some p -> uuid_of p
         | None -> failwith ("missing " ^ t))
  in
  let empty_task = uuid_of_title "" in
  let cat_task = uuid_of_title "cat task" in
  let project_task = uuid_of_title "project task" in
  let page1_uuid = uuid_of_title "page1" in
  let tags_of u =
    match ent_uuid (db_of conn) u with
    | Some e -> tag_idents e
    | None -> []
  in
  Outliner_property.batch_set_property conn [ Wire.Uuid empty_task ]
    "logseq.property/status" (kw "logseq.property/status.doing") ();
  check "status-property adds Task to untagged block"
    (tags_of empty_task = [ "logseq.class/Task" ]);
  Outliner_property.batch_set_property conn [ Wire.Uuid page1_uuid ]
    "logseq.property/status" (kw "logseq.property/status.doing") ();
  check "status-property adds Task to page without tag"
    (tags_of page1_uuid = [ "logseq.class/Page"; "logseq.class/Task" ]);
  Outliner_property.batch_set_property conn [ Wire.Uuid cat_task ]
    "logseq.property/status" (kw "logseq.property/status.doing") ();
  check "status-property adds Task to tagged block without status class"
    (tags_of cat_task = [ "logseq.class/Task"; "user.class/Cat" ]);
  Outliner_property.batch_set_property conn [ Wire.Uuid project_task ]
    "logseq.property/status" (kw "logseq.property/status.doing") ();
  check "status-property does not add Task when class provides status"
    (tags_of project_task = [ "user.class/Project" ])

(* (deftest task-child-class-does-not-add-parent-task-tag ...) *)
let test_task_child_class_does_not_add_parent_task_tag () =
  List.iter
    (fun (property_id, v) ->
       let conn =
         Db_test_util.create_conn_with_blocks
           ~classes:
             [ "Work",
                 Db_test_util.{ default_class with
                                c_extends = [ "logseq.class/Task" ] } ]
           ~pages_and_blocks:
             [ { Db_test_util.page =
                   Db_test_util.{ default_page with pg_title = Some "plain page" };
                 Db_test_util.blocks = [] };
               { Db_test_util.page =
                   Db_test_util.{ default_page with pg_title = Some "work page";
                                  pg_tags = [ "Work" ] };
                 Db_test_util.blocks =
                   [ Db_test_util.{ default_block with b_title = Some "work block";
                                     b_tags = [ "Work" ] } ] } ]
           (* seed Task class providing the task property idents BEFORE
              fixture tx — Work extends :logseq.class/Task by ident ref *)
           ~pre_txs:
             [ [ "db/ident", Db_test_util.Kw "logseq.property/status";
                 "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Property" ];
                 "block/title", Db_test_util.Str "status";
                 "block/name", Db_test_util.Str "status";
                 "logseq.property/type", Db_test_util.Kw "default" ];
               [ "db/ident", Db_test_util.Kw "logseq.property/scheduled";
                 "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Property" ];
                 "block/title", Db_test_util.Str "scheduled";
                 "block/name", Db_test_util.Str "scheduled";
                 "logseq.property/type", Db_test_util.Kw "datetime" ];
               [ "db/ident", Db_test_util.Kw "logseq.property/deadline";
                 "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Property" ];
                 "block/title", Db_test_util.Str "deadline";
                 "block/name", Db_test_util.Str "deadline";
                 "logseq.property/type", Db_test_util.Kw "datetime" ];
               [ "db/ident", Db_test_util.Kw "logseq.class/Task";
                 "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Tag" ];
                 "block/title", Db_test_util.Str "Task";
                 "block/name", Db_test_util.Str "task";
                 "logseq.property.class/properties",
                 Db_test_util.Vec
                   [ Db_test_util.Kw "logseq.property/status";
                     Db_test_util.Kw "logseq.property/scheduled";
                     Db_test_util.Kw "logseq.property/deadline" ] ];
               [ "db/ident", Db_test_util.Kw "logseq.property/status.doing";
                 "block/title", Db_test_util.Str "Doing";
                 "block/page", Db_test_util.Kw "logseq.property/status";
                 "block/parent", Db_test_util.Kw "logseq.property/status";
                 "block/closed-value-property", Db_test_util.Kw "logseq.property/status" ] ]
           ()
       in
       let db = db_of conn in
       let uuid_of_title t =
         match Db_test_util.find_page_by_title db t with
         | Some p -> uuid_of p
         | None ->
             (match Db_test_util.find_block_by_content db t with
              | Some b -> uuid_of b
              | None -> failwith ("missing " ^ t))
       in
       let plain_page = uuid_of_title "plain page" in
       let work_page = uuid_of_title "work page" in
       let work_block = uuid_of_title "work block" in
       let tags_of u =
         match ent_uuid (db_of conn) u with
         | Some e -> tag_idents e
         | None -> []
       in
       Outliner_property.batch_set_property conn [ Wire.Uuid plain_page ]
         property_id v ();
       check
         (Printf.sprintf "task-child-class %s adds Task to plain page"
            property_id)
         (tags_of plain_page = [ "logseq.class/Page"; "logseq.class/Task" ]);
       Outliner_property.batch_set_property conn [ Wire.Uuid work_page ]
         property_id v ();
       check
         (Printf.sprintf "task-child-class %s keeps Task child on page"
            property_id)
         (tags_of work_page = [ "logseq.class/Page"; "user.class/Work" ]);
       Outliner_property.batch_set_property conn [ Wire.Uuid work_block ]
         property_id v ();
       check
         (Printf.sprintf "task-child-class %s keeps Task child on block"
            property_id)
         (tags_of work_block = [ "user.class/Work" ]))
    [ "logseq.property/status", kw "logseq.property/status.doing";
      "logseq.property/scheduled", Wire.Int64 1783612800000L;
      "logseq.property/deadline", Wire.Int64 1783699200000L ]

(* (deftest batch-set-property-rejects-private-built-in-entity ...) *)
let test_batch_set_property_rejects_private_built_in_entity () =
  let conn = Db_test_util.create_conn () in
  Db_test_util.transact_maps conn
    [ [ "db/ident", Db_test_util.Kw "logseq.property/empty-placeholder";
        "logseq.property/built-in?", Db_test_util.Bool true ];
      [ "db/ident", Db_test_util.Kw "logseq.property/description";
        "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Property" ];
        "block/title", Db_test_util.Str "description";
        "block/name", Db_test_util.Str "description";
        "logseq.property/built-in?", Db_test_util.Bool true;
        "logseq.property/type", Db_test_util.Kw "default" ] ];
  let placeholder_id =
    match ent_ident (db_of conn) "logseq.property/empty-placeholder" with
    | Some e -> e.id
    | None -> failwith "placeholder missing"
  in
  throws_with "batch-set-property rejects private built-in entity"
    "can't be modified"
    (fun () ->
       Outliner_property.batch_set_property conn [ Wire.Int placeholder_id ]
         "logseq.property/description" (Wire.String "hacked") ())

(* (deftest batch-remove-property! ...) *)
let test_batch_remove_property () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~classes: [ "C1", Db_test_util.default_class ]
      ~properties: [ "order-list-type", Db_test_util.default_property ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "item 1";
                                b_properties =
                                  [ "order-list-type", Db_test_util.Str "number" ] };
                Db_test_util.{ default_block with b_title = Some "item 2";
                                b_properties =
                                  [ "order-list-type", Db_test_util.Str "number" ] } ] } ]
      ()
  in
  let db = db_of conn in
  let block_uuids =
    List.map
      (fun t ->
         match Db_test_util.find_block_by_content db t with
         | Some b -> Wire.Uuid (uuid_of b)
         | None -> failwith "block missing")
      [ "item 1"; "item 2" ]
  in
  Outliner_property.batch_remove_property conn block_uuids
    "user.property/order-list-type" ();
  let vals' =
    List.map
      (fun t ->
         match Db_test_util.find_block_by_content (db_of conn) t with
         | Some b -> Ldb.value b "user.property/order-list-type"
         | None -> None)
      [ "item 1"; "item 2" ]
  in
  check "batch-remove-property! property values are batch removed"
    (vals' = [ None; None ]);
  let page1_id =
    match Db_test_util.find_page_by_title db "page1" with
    | Some p -> p.id
    | None -> failwith "page1 missing"
  in
  throws_with "batch-remove-property! can't remove private"
    "Can't remove private"
    (fun () ->
       Outliner_property.batch_remove_property conn [ Wire.Int page1_id ]
         "block/tags" ());
  let c1_id =
    match ent_ident db "user.class/C1" with
    | Some e -> e.id
    | None -> failwith "C1 missing"
  in
  throws_with "batch-remove-property! can't remove required"
    "Can't remove required"
    (fun () ->
       Outliner_property.batch_remove_property conn [ Wire.Int c1_id ]
         "logseq.property.class/extends" ())

(* (deftest batch-remove-property-rejects-private-built-in-entity ...) *)
let test_batch_remove_property_rejects_private_built_in_entity () =
  let conn = Db_test_util.create_conn () in
  Db_test_util.transact_maps conn
    [ [ "db/ident", Db_test_util.Kw "logseq.property/empty-placeholder";
        "logseq.property/built-in?", Db_test_util.Bool true ];
      [ "db/ident", Db_test_util.Kw "logseq.property/description";
        "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Property" ];
        "block/title", Db_test_util.Str "description";
        "block/name", Db_test_util.Str "description";
        "logseq.property/built-in?", Db_test_util.Bool true;
        "logseq.property/type", Db_test_util.Kw "default" ] ];
  let placeholder_id =
    match ent_ident (db_of conn) "logseq.property/empty-placeholder" with
    | Some e -> e.id
    | None -> failwith "placeholder missing"
  in
  throws_with "batch-remove-property rejects private built-in entity"
    "can't be modified"
    (fun () ->
       Outliner_property.batch_remove_property conn [ Wire.Int placeholder_id ]
         "logseq.property/description" ())

(* (deftest add-existing-values-to-closed-values! ...) *)
let test_add_existing_values_to_closed_values () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1";
                                b_properties = [ "num", Db_test_util.Int64 1 ] };
                Db_test_util.{ default_block with b_title = Some "b2";
                                b_properties = [ "num", Db_test_util.Int64 2 ] } ] } ]
      ()
  in
  let db = db_of conn in
  let values =
    List.of_seq (datoms db Avet ~a:"user.property/num" ())
    |> List.filter_map
         (fun d ->
            match d.v with
            | Ref id ->
                (match Ldb.ent_of_id db id with
                 | Some e -> uuid_of e |> Option.some
                 | None -> None)
            | _ -> None)
  in
  Outliner_property.add_existing_values_to_closed_values conn
    "user.property/num" values;
  check "add-existing-values-to-closed-values! contents"
    (closed_values_content (db_of conn) "user.property/num" = [ "1"; "2" ])

(* (deftest add-existing-generated-value-to-closed-values-reparents-to-property ...) *)
let test_add_existing_generated_value_to_closed_values_reparents_to_property () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "reproducible-steps",
            Db_test_util.{ default_property with p_cardinality_many = true;
                           p_extra = [ "logseq.property/public?", Db_test_util.Bool true ] } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "target" } ] } ]
      ()
  in
  let property_id =
    match ent_ident (db_of conn) "user.property/reproducible-steps" with
    | Some e -> e.id
    | None -> failwith "property missing"
  in
  let block =
    match Db_test_util.find_block_by_content (db_of conn) "target" with
    | Some b -> b
    | None -> failwith "target missing"
  in
  let block_uuid = uuid_of block in
  Outliner_property.batch_set_property conn [ Wire.Uuid block_uuid ]
    "user.property/reproducible-steps" (Wire.Array [ Wire.String "Step 1" ]) ();
  let generated =
    match ent_uuid (db_of conn) block_uuid with
    | Some b ->
        (match prop_value_ents b "user.property/reproducible-steps" with
         | pv :: _ -> pv
         | [] -> failwith "generated value missing")
    | None -> failwith "target missing after"
  in
  let value_uuid = uuid_of generated in
  check "add-existing-generated-value precondition parent"
    (match Ldb.value generated "block/parent" with
     | Some (Ref p) -> p = block.id
     | _ -> false);
  Outliner_property.add_existing_values_to_closed_values conn
    "user.property/reproducible-steps" [ value_uuid ];
  (match ent_uuid (db_of conn) value_uuid with
   | Some closed_value ->
       check "add-existing-generated-value closed-value-property"
         (List.map (fun (e : entity) -> e.id)
            (prop_value_ents closed_value "block/closed-value-property")
          = [ property_id ]);
       check "add-existing-generated-value parent"
         (match Ldb.value closed_value "block/parent" with
          | Some (Ref p) -> p = property_id
          | _ -> false);
       check "add-existing-generated-value page"
         (match Ldb.value closed_value "block/page" with
          | Some (Ref p) -> p = property_id
          | _ -> false);
       check "add-existing-generated-value content"
         (prop_value_content closed_value = "Step 1");
       (* cljs (outliner-core/delete-blocks! conn [block] {}) *)
       let tx =
         Outliner_blocks.delete_blocks (db_of conn)
           [ (match ent_uuid (db_of conn) block_uuid with
              | Some b -> b
              | None -> failwith "block gone") ]
       in
       ignore (Db_transact.transact conn tx []);
       check "add-existing-generated-value survives block deletion"
         (ent_uuid (db_of conn) value_uuid <> None)
   | None -> check "add-existing-generated-value reparented" false)

(* Regression for master 188f9bc911: every same-text copy converts to one
   choice, holders are repointed, and duplicate value blocks do not survive. *)
let test_add_existing_values_to_closed_values_converts_every_copy () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1";
                                b_properties = [ "note", Db_test_util.Str "same" ] };
                Db_test_util.{ default_block with b_title = Some "b2";
                                b_properties = [ "note", Db_test_util.Str "same" ] } ] } ]
      ()
  in
  let value_of title =
    match Db_test_util.find_block_by_content (db_of conn) title with
    | Some b -> (
        match prop_value_ents b "user.property/note" with
        | [ pv ] -> pv
        | _ -> failwith (title ^ " note value missing"))
    | None -> failwith (title ^ " missing")
  in
  let first = value_of "b1" and second = value_of "b2" in
  Outliner_property.add_existing_values_to_closed_values conn
    "user.property/note" [ uuid_of first ];
  check "same-text copies become one choice"
    (closed_values_content (db_of conn) "user.property/note" = [ "same" ]);
  let holder_ids title =
    match Db_test_util.find_block_by_content (db_of conn) title with
    | Some b -> List.map (fun (e : entity) -> e.id) (prop_value_ents b "user.property/note")
    | None -> []
  in
  check "every holder repoints to the canonical choice"
    (holder_ids "b1" = [ first.id ] && holder_ids "b2" = [ first.id ]);
  check "duplicate value copy is retracted"
    (Ldb.ent_of_id (db_of conn) second.id = None)

(* Regression for master 188f9bc911: picking another node's open text
   value copies the value instead of sharing the other node's block. *)
let test_batch_set_property_with_another_node_text_value_copies_it () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "note", Db_test_util.{ default_property with p_cardinality_many = true } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1";
                                b_properties = [ "note", Db_test_util.Str "shared label" ] };
                Db_test_util.{ default_block with b_title = Some "b2" } ] } ]
      ()
  in
  let source_value =
    match Db_test_util.find_block_by_content (db_of conn) "b1" with
    | Some b -> (
        match prop_value_ents b "user.property/note" with
        | [ pv ] -> pv
        | _ -> failwith "source value missing")
    | None -> failwith "b1 missing"
  in
  let target_uuid =
    match Db_test_util.find_block_by_content (db_of conn) "b2" with
    | Some b -> uuid_of b
    | None -> failwith "b2 missing"
  in
  Outliner_property.batch_set_property conn [ Wire.Uuid target_uuid ]
    "user.property/note" (Wire.Int source_value.id) ();
  match Db_test_util.find_block_by_content (db_of conn) "b2" with
  | Some b2 -> (
      match prop_value_ents b2 "user.property/note" with
      | [ copied ] ->
          check "picked text value is copied"
            (copied.id <> source_value.id
             && prop_value_content copied = "shared label");
          check "copied value is owned by the target"
            (match Ldb.ref_ent copied "block/parent" with
             | Some parent -> parent.id = b2.id
             | None -> false)
      | _ -> check "picked text value is copied" false)
  | None -> check "picked text value is copied" false

(* Regression for master 98c290685a: dropping beside a cardinality-one
   property value inserts ordinary content under the value's owner instead
   of turning the dropped block into an invisible extra property value. *)
let test_sibling_drop_on_single_value_moves_to_owner_outline () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:[ "text", Db_test_util.{ default_property with p_type = "default" } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "owner";
                                b_properties = [ "text", Db_test_util.Str "owner value" ] };
                Db_test_util.{ default_block with b_title = Some "moving" } ] } ]
      ()
  in
  let owner =
    match Db_test_util.find_block_by_content (db_of conn) "owner" with
    | Some b -> b
    | None -> failwith "owner missing"
  in
  let moving =
    match Db_test_util.find_block_by_content (db_of conn) "moving" with
    | Some b -> b
    | None -> failwith "moving missing"
  in
  let value =
    match prop_value_ents owner "user.property/text" with
    | [ v ] -> v
    | _ -> failwith "owner text value missing"
  in
  Outliner_core.move_blocks_conn conn [ moving ] value
    { Outliner_core.default_insert_opts with sibling = true } [];
  let moved =
    match Ldb.ent_of_id (db_of conn) moving.id with
    | Some b -> b
    | None -> failwith "moving missing after move"
  in
  check "single-value sibling drop lands under owner"
    (match Ldb.ref_ent moved "block/parent" with
     | Some parent -> parent.id = owner.id
     | None -> false);
  check "single-value sibling drop is ordinary outline content"
    (Ldb.value moved "logseq.property/created-from-property" = None)

(* Regression for master 188f9bc911: closed choices reject non-choice
   input without clearing the existing value. *)
let test_batch_tag_replacement_validates_each_tag () =
  let conn = Db_test_util.create_conn_with_blocks ~pages_and_blocks:
    [Db_test_util.{ page = { default_page with pg_title = Some "Notes" };
                    blocks = [{ default_block with b_title = Some "target" }] }] () in
  let block = Option.get (Db_test_util.find_block_by_content (db_of conn) "target") in
  let validate tags = Outliner_property.validate_batch_set_property conn
      [block.id] "block/tags" tags in
  let task = Wire.Array [Wire.Keyword "db/ident"; Wire.Keyword "logseq.class/Task"] in
  validate task;
  validate (Wire.Array [task]);
  check "batch replacement rejects a non-tag after a valid tag"
    (try validate (Wire.Array [task; Wire.Keyword "logseq.property/status"]); false
     with Outliner_validate.Notification _ -> true)

let test_set_block_property_with_no_matching_choice_is_refused () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "choice", Db_test_util.{ default_property with
            p_closed_values =
              [ { Db_test_util.cv_value = "Alpha"; cv_uuid = None; cv_ident = None;
                  cv_icon = None; cv_properties = [] } ] } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1" } ] } ]
      ()
  in
  let block_uuid =
    match Db_test_util.find_block_by_content (db_of conn) "b1" with
    | Some b -> uuid_of b
    | None -> failwith "b1 missing"
  in
  Outliner_property.set_block_property conn (block_uuid_ref block_uuid)
    "user.property/choice" (Wire.String "Alpha");
  throws_with "non-choice value is refused"
    "not a choice"
    (fun () ->
       Outliner_property.set_block_property conn (block_uuid_ref block_uuid)
         "user.property/choice" (Wire.String "Beta"));
  match Db_test_util.find_block_by_content (db_of conn) "b1" with
  | Some b ->
      check "refused choice leaves existing value"
        (List.map prop_value_content (prop_value_ents b "user.property/choice")
         = [ "Alpha" ])
  | None -> check "refused choice leaves existing value" false

(* (deftest upsert-closed-value! ...) *)
let test_upsert_closed_value () =
  let cv_uuid = "aaaaaaaa-0000-4000-8000-00000000c001" in
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "num",
            Db_test_util.{ default_property with p_type = "number";
                           p_closed_values =
                             [ { Db_test_util.cv_value = "2";
                                 cv_uuid = Some cv_uuid;
                                 cv_ident = None;
                                 cv_icon = None;
                                 cv_properties = [] } ] } ]
      ()
  in
  throws_with "upsert-closed-value! non-number choice fails"
    "Can't convert"
    (fun () ->
       Outliner_property.upsert_closed_value conn "user.property/num"
         ~id:None ~value:(Wire.String "not a number") ~description:None
         ~scoped_class_id:Wire.nil);
  throws_with "upsert-closed-value! existing choice fails"
    "already exists"
    (fun () ->
       Outliner_property.upsert_closed_value conn "user.property/num"
         ~id:None ~value:(Wire.Int 2) ~description:None
         ~scoped_class_id:Wire.nil);
  Outliner_property.upsert_closed_value conn "user.property/num"
    ~id:None ~value:(Wire.Int 3) ~description:None ~scoped_class_id:Wire.nil;
  let db3 = db_of conn in
  (match
     List.of_seq (datoms db3 Avet ~a:"logseq.property/value" ~v:(Float 3.) ())
   with
   | [ d ] ->
       check "upsert-closed-value! added choice is closed value" true;
       check "upsert-closed-value! contents after add"
         (closed_values_content db3 "user.property/num" = [ "2"; "3" ]);
       let b_uuid =
         match Ldb.ent_of_id db3 d.e with
         | Some e -> uuid_of e
         | None -> failwith "closed value missing"
       in
       Outliner_property.upsert_closed_value conn "user.property/num"
         ~id:(Some b_uuid) ~value:(Wire.Int 4) ~description:(Some "choice 4")
         ~scoped_class_id:Wire.nil;
       (match ent_uuid (db_of conn) b_uuid with
        | Some updated ->
            check "upsert-closed-value! update choice content"
              (prop_value_content updated = "4" || prop_value_content updated = "4.")
        | None -> check "upsert-closed-value! update choice content" false)
   | _ -> check "upsert-closed-value! added choice is closed value" false)

let test_rename_choice_preserves_icon () =
  let uuid = "aaaaaaaa-0000-4000-8000-00000000c010" in
  let choice = Db_test_util.{ cv_uuid = Some uuid; cv_value = "Red"; cv_ident = None;
                               cv_icon = Some ["type", Kw "emoji"; "id", Str "heart"];
                               cv_properties = [] } in
  let conn = Db_test_util.create_conn_with_blocks
      ~properties:["color", { Db_test_util.default_property with p_closed_values = [choice] }] () in
  let icon () = Ldb.value (Option.get (ent_uuid (db_of conn) uuid)) "logseq.property/icon" in
  let before = Option.get (icon ()) in
  Outliner_property.upsert_closed_value conn "user.property/color" ~id:(Some uuid)
    ~value:(Wire.String "Rose") ~description:None ~scoped_class_id:Wire.Nil;
  check "renamed choice keeps its icon" (icon () = Some before);
  let edit_icon image =
    ignore (Outliner_op.apply_op conn (Wire.Map []) "upsert-closed-value"
      [kw "user.property/color";
       kw_map ["id", Wire.Uuid uuid; "value", Wire.String "Rose"; "icon", image]])
  in
  edit_icon (kw_map ["type", kw "emoji"; "id", Wire.String "rose"]);
  check "changing only the icon updates the choice" (Option.get (icon ()) <> before);
  edit_icon Wire.Nil;
  check "explicit removal clears the icon" (icon () = None)

let test_matching_choice_keeps_nested_default () =
  let conn = Db_test_util.create_conn_with_blocks
      ~properties:["color", Db_test_util.default_property; "note", Db_test_util.default_property]
      ~pages_and_blocks:
        [ Db_test_util.{ page = { default_page with pg_title = Some "page" };
                         blocks = [ { default_block with b_title = Some "A" } ] } ] () in
  let ident = "user.property/color" in
  let property () = Option.get (ent_ident (db_of conn) ident) in
  let holder () = Option.get (Db_test_util.find_block_by_content (db_of conn) "A") in
  ignore (Outliner_property.create_property_text_block conn
    ~block_id:(Some (Wire.Int (property ()).id)) "logseq.property/default-value" (Wire.String "blue") ());
  let default () = Option.get (Ldb.ref_ent (property ()) "logseq.property/default-value") in
  let default_id = (default ()).id in
  Outliner_property.set_block_property conn (Wire.Int (holder ()).id) ident (Wire.Int default_id);
  Outliner_property.set_block_property conn (Wire.Int default_id) "user.property/note" (Wire.String "keep");
  Outliner_property.upsert_closed_value conn ident ~id:None ~value:(Wire.String "blue")
    ~description:None ~scoped_class_id:Wire.Nil;
  check "explicit holder now points at the choice"
    (Ldb.closed_value (Option.get (Ldb.ref_ent (holder ()) ident)));
  check "the configured default and its child stay intact"
    ((default ()).id = default_id
     && List.map prop_value_content (prop_value_ents (default ()) "user.property/note") = ["keep"])

let test_reorder_property_closed_value () =
  let ident = "user.property/reorder" in
  let alpha = "aaaaaaaa-0000-4000-8000-00000000c011" in
  let beta = "aaaaaaaa-0000-4000-8000-00000000c012" in
  let gamma = "aaaaaaaa-0000-4000-8000-00000000c013" in
  let choice uuid title =
    Db_test_util.{ cv_value = title; cv_uuid = Some uuid; cv_ident = None;
                   cv_icon = None; cv_properties = [] }
  in
  let conn = Db_test_util.create_conn_with_blocks
    ~properties:["reorder", Db_test_util.{default_property with
      p_closed_values = [choice alpha "Alpha"; choice beta "Beta"; choice gamma "Gamma"]}] ()
  in
  register_conn conn;
  let reorder source target after =
    await (Dispatcher.invoke "thread-api/reorder-property-closed-value"
      [Wire.String test_repo; Wire.Keyword ident; Wire.Uuid source; Wire.Uuid target; Wire.Bool after])
  in
  let order () =
    Option.get (ent_ident (db_of conn) ident)
    |> Outliner_property.closed_values_of
    |> List.map prop_value_content
  in
  ignore (reorder alpha gamma true);
  check "Dropping below moves the choice after the target" (order () = ["Beta"; "Gamma"; "Alpha"]);
  ignore (reorder alpha beta false);
  check "Dropping above moves the choice before the target" (order () = ["Alpha"; "Beta"; "Gamma"]);
  let tx_before = (db_of conn).max_tx in
  ignore (reorder alpha alpha true);
  check "Dropping onto the same choice writes no transaction" ((db_of conn).max_tx = tx_before)

(* (deftest delete-closed-value! ...) *)
let test_delete_closed_value () =
  let closed_value_uuid = "bbbbbbbb-0000-4000-8000-00000000c002" in
  let used_value_uuid = "bbbbbbbb-0000-4000-8000-00000000c003" in
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "default",
            Db_test_util.{ default_property with
                           p_closed_values =
                             [ { Db_test_util.cv_value = "foo";
                                 cv_uuid = Some closed_value_uuid;
                                 cv_ident = None;
                                 cv_icon = None;
                                 cv_properties = [] };
                               { Db_test_util.cv_value = "bar";
                                 cv_uuid = Some used_value_uuid;
                                 cv_ident = None;
                                 cv_icon = None;
                                 cv_properties = [] } ] } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1";
                                b_properties =
                                  [ "default",
                                    Db_test_util.Vec
                                      [ Db_test_util.Kw "block/uuid";
                                        Db_test_util.Uuid used_value_uuid ] ] } ] } ]
      ()
  in
  (match Db_test_util.find_block_by_content (db_of conn) "b1" with
   | Some b ->
       check "delete-closed-value! precondition"
         (prop_value_ents b "user.property/default" <> [])
   | None -> check "delete-closed-value! precondition" false);
  let child_uuid = "bbbbbbbb-0000-4000-8000-00000000c004" in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :block/title \"closed value child\" :block/page [:db/ident :user.property/default] :block/parent [:block/uuid #uuid \"%s\"] :block/order \"a0\"}]"
          child_uuid closed_value_uuid));
  Outliner_property.delete_closed_value conn "user.property/default"
    closed_value_uuid;
  check "delete-closed-value! removes closed value"
    (ent_uuid (db_of conn) closed_value_uuid = None);
  check "delete-closed-value! removes closed value children"
    (ent_uuid (db_of conn) child_uuid = None);
  check "delete-closed-value! keeps used closed value"
    (match ent_ident (db_of conn) "user.property/default" with
     | Some p ->
         List.map uuid_of
           (prop_value_ents p "block/_closed-value-property")
         = [ used_value_uuid ]
         || List.mem used_value_uuid
              (List.map uuid_of
                 (prop_value_ents p "block/_closed-value-property"))
     | None -> false)

(* (deftest class-add-property! ...) *)
let test_class_add_property () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~classes: [ "c1", Db_test_util.default_class ]
      ~properties:
        [ "p1", Db_test_util.default_property;
          "p2", Db_test_util.default_property ]
      ()
  in
  Outliner_property.class_add_property conn "user.class/c1" "user.property/p1";
  Outliner_property.class_add_property conn "user.class/c1" "user.property/p2";
  (match ent_ident (db_of conn) "user.class/c1" with
   | Some c ->
       check "class-add-property! adds properties in order"
         (List.map ident_kw (Ldb.ref_ents c "logseq.property.class/properties")
          = [ "user.property/p1"; "user.property/p2" ])
   | None -> check "class-add-property! adds properties in order" false)

(* (deftest class-remove-property! ...) *)
let test_class_remove_property () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~classes:
        [ "c1",
            Db_test_util.{ default_class with
                           c_class_properties = [ "p1"; "p2" ] } ]
      ~properties:
        [ "p1", Db_test_util.default_property;
          "p2", Db_test_util.default_property ]
      ()
  in
  Outliner_property.class_remove_property conn "user.class/c1" "user.property/p1";
  (match ent_ident (db_of conn) "user.class/c1" with
   | Some c ->
       check "class-remove-property! removes property"
         (List.map ident_kw (Ldb.ref_ents c "logseq.property.class/properties")
          = [ "user.property/p2" ])
   | None -> check "class-remove-property! removes property" false)

let test_template_schema () =
  let conn = Db_test_util.create_conn_bare () in
  ignore (Datascript.transact_conn conn
    (Sqlite_create_graph.initial_tx_data ~db:(db_of conn) ~config_content:"" ()));
  let template () = Option.get (ent_ident (db_of conn) "logseq.class/Template") in
  let property = "logseq.property/template-applied-to" in
  let attr = "logseq.property.class/properties" in
  let properties () = List.map ident_kw (Ldb.ref_ents (template ()) attr) in
  check "template is seeded with the assignment property" (properties () = [property]);
  Outliner_property.class_remove_property conn (uuid_of (template ())) property;
  check "the assignment property cannot be removed" (properties () = [property]);
  let other = "logseq.property/priority" in
  let id = Datascript.Entity_id (template ()).id in
  ignore (Datascript.transact_conn conn
    [ Datascript.Add (id, attr, Ref_to (Ident other))
    ; Datascript.Retract (id, attr, Some (Ref_to (Ident property))) ]);
  check "simulate a graph saved with the link removed" (properties () = [other]);
  check "opening the graph repairs the link" (Db_migrate.migrate conn <> None);
  check "the repair preserves other properties"
    (List.sort String.compare (properties ()) = [other; property]);
  check "the repair only runs once" (Db_migrate.migrate conn = None)

(* (deftest get-block-classes-properties ...) *)
let test_get_block_classes_properties () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~classes:
        [ "c1", Db_test_util.{ default_class with c_class_properties = [ "p1" ] };
          "c2", Db_test_util.{ default_class with c_class_properties = [ "p2"; "p3" ] } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "p1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "o1";
                                b_tags = [ "c1"; "c2" ] } ] } ]
      ()
  in
  let block =
    match Db_test_util.find_block_by_content (db_of conn) "o1" with
    | Some b -> b
    | None -> failwith "o1 missing"
  in
  let r = Outliner_property.get_block_classes_properties (db_of conn) block.id in
  check "get-block-classes-properties classes-properties"
    (List.map ident_kw r.classes_properties
     = [ "user.property/p1"; "user.property/p2"; "user.property/p3" ])

(* ---------- deps/outliner/test/logseq/outliner/validate_test.cljs ---------- *)

(* (deftest validate-block-title-unique-for-properties ...) *)
let test_validate_block_title_unique_for_properties () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "color", Db_test_util.default_property;
          "color2", Db_test_util.default_property ]
      ()
  in
  Db_test_util.transact_maps conn
    [ [ "db/ident", Db_test_util.Kw "logseq.property/background-color";
        "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Property" ];
        "block/title", Db_test_util.Str "background color";
        "block/name", Db_test_util.Str "background color";
        "logseq.property/type", Db_test_util.Kw "default";
        "logseq.property/built-in?", Db_test_util.Bool true ] ];
  let db = db_of conn in
  let bg_title =
    match ent_ident db "logseq.property/background-color" with
    | Some e -> Ldb.string_value e "block/title"
    | None -> None
  in
  check "validate unique: user property may share built-in property name"
    (try
       Outliner_validate.validate_unique_by_name_and_tags db bg_title
         (ent_ident db "user.property/color") None;
       true
     with _ -> false);
  throws_with "validate unique: duplicate user property rejected"
    "Another property named"
    (fun () ->
       Outliner_validate.validate_unique_by_name_and_tags db (Some "color")
         (ent_ident db "user.property/color2") None)

(* (deftest validate-block-title-unique-for-tags ...) *)
let test_validate_block_title_unique_for_tags () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~classes:
        [ "Class1", Db_test_util.default_class;
          "Class2",
            Db_test_util.{ default_class with
                           c_extends = [ "logseq.class/Task" ] } ]
      ~pre_txs:
        [ [ "db/ident", Db_test_util.Kw "logseq.class/Task";
            "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Tag" ];
            "block/title", Db_test_util.Str "Task";
            "block/name", Db_test_util.Str "task" ];
          [ "db/ident", Db_test_util.Kw "logseq.class/Card";
            "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Tag" ];
            "block/title", Db_test_util.Str "Card";
            "block/name", Db_test_util.Str "card";
            "logseq.property/built-in?", Db_test_util.Bool true ] ]
      ()
  in
  let db = db_of conn in
  throws_with "validate unique: duplicate class names rejected (extends)"
    "Another tag named"
    (fun () ->
       Outliner_validate.validate_unique_by_name_and_tags db (Some "Class1")
         (ent_ident db "user.class/Class2") None);
  throws_with "validate unique: duplicate class even if built-in"
    "Another tag named"
    (fun () ->
       Outliner_validate.validate_unique_by_name_and_tags db (Some "Card")
         (ent_ident db "user.class/Class1") None);
  check "validate unique: class may use a case variant of another class name"
    (try
       Outliner_validate.validate_unique_by_name_and_tags db (Some "class1")
         (ent_ident db "user.class/Class2") None;
       true
     with _ -> false)

(* (deftest validate-block-title-unique-for-pages ...) *)
let test_validate_block_title_unique_for_pages () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks = [] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "another page" };
            Db_test_util.blocks = [] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "Foo" };
            Db_test_util.blocks = [] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "Apple";
                             pg_tags = [ "Company" ] };
            Db_test_util.blocks = [] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "Another Company";
                             pg_tags = [ "Company" ] };
            Db_test_util.blocks = [] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "Banana";
                             pg_tags = [ "Fruit" ] };
            Db_test_util.blocks = [] } ]
      ()
  in
  let db = db_of conn in
  throws_with "validate unique: duplicate page with tag"
    "Another page named"
    (fun () ->
       Outliner_validate.validate_unique_by_name_and_tags db (Some "Apple")
         (Db_test_util.find_page_by_title db "Another Company") None);
  check "validate unique: same name allowed for different tag"
    (try
       Outliner_validate.validate_unique_by_name_and_tags db (Some "Apple")
         (Db_test_util.find_page_by_title db "Banana") None;
       true
     with _ -> false);
  throws_with "validate unique: duplicate page without tag"
    "Another page named"
    (fun () ->
       Outliner_validate.validate_unique_by_name_and_tags db (Some "page1")
         (Db_test_util.find_page_by_title db "another page") None);
  check "validate unique: class can share name with page"
    (try
       Outliner_validate.validate_unique_by_name_and_tags db (Some "Apple")
         (Db_test_util.find_page_by_title db "Fruit") None;
       true
     with _ -> false);
  throws_with "validate unique: rename to case variant of top-level page"
    "Another page named \"foo\" already exists."
    (fun () ->
       Outliner_validate.validate_unique_by_name_and_tags db (Some "foo")
         (Db_test_util.find_page_by_title db "another page") None);
  check "validate unique: rename to own title's case variant allowed"
    (try
       Outliner_validate.validate_unique_by_name_and_tags db (Some "PAGE1")
         (Db_test_util.find_page_by_title db "page1") None;
       true
     with _ -> false);
  throws_with "validate unique: rename to case variant with same tag"
    "Another page named"
    (fun () ->
       Outliner_validate.validate_unique_by_name_and_tags db (Some "apple")
         (Db_test_util.find_page_by_title db "Another Company") None);
  check "validate unique: case variant allowed for different tag"
    (try
       Outliner_validate.validate_unique_by_name_and_tags db (Some "apple")
         (Db_test_util.find_page_by_title db "Banana") None;
       true
     with _ -> false)

(* (deftest validate-block-title-unique-checks-all-candidates ...) *)
let test_validate_block_title_unique_checks_all_candidates () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "Foo";
                             pg_tags = [ "Company" ] };
            Db_test_util.blocks = [] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "foo";
                             pg_tags = [ "Fruit" ] };
            Db_test_util.blocks = [] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "Bar";
                             pg_tags = [ "Fruit" ] };
            Db_test_util.blocks = [] } ]
      ()
  in
  let db = db_of conn in
  throws_with "validate unique: any colliding candidate rejects the rename"
    "Another page named"
    (fun () ->
       Outliner_validate.validate_unique_by_name_and_tags db (Some "FOO")
         (Db_test_util.find_page_by_title db "Bar") None)

(* (deftest validate-block-title-unique-for-namespaced-pages ...)
   :build-existing-tx? is a fixture flag; same shape via explicit
   block/parent lookup refs. *)
let test_validate_block_title_unique_for_namespaced_pages () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "Library";
                             pg_uuid = Some "d246c71a-3e71-42f0-928f-afe607ee5ce0";
                             pg_properties =
                               [ "logseq.property/built-in?",
                                 Db_test_util.Bool true ] };
            Db_test_util.blocks = [] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "n1";
                             pg_uuid = Some "3aa1e950-5a9b-4efc-81d4-b6d89a504591";
                             pg_extra =
                               [ "block/parent",
                                 Db_test_util.Vec
                                   [ Db_test_util.Kw "block/uuid";
                                     Db_test_util.Uuid "d246c71a-3e71-42f0-928f-afe607ee5ce0" ] ] };
            Db_test_util.blocks = [] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "n2";
                             pg_extra =
                               [ "block/parent",
                                 Db_test_util.Vec
                                   [ Db_test_util.Kw "block/uuid";
                                     Db_test_util.Uuid "3aa1e950-5a9b-4efc-81d4-b6d89a504591" ] ] };
            Db_test_util.blocks = [] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "n3";
                             pg_extra =
                               [ "block/parent",
                                 Db_test_util.Vec
                                   [ Db_test_util.Kw "block/uuid";
                                     Db_test_util.Uuid "3aa1e950-5a9b-4efc-81d4-b6d89a504591" ] ] };
            Db_test_util.blocks = [] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "other";
                             pg_extra =
                               [ "block/parent",
                                 Db_test_util.Vec
                                   [ Db_test_util.Kw "block/uuid";
                                     Db_test_util.Uuid "d246c71a-3e71-42f0-928f-afe607ee5ce0" ] ] };
            Db_test_util.blocks = [] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "Foo" };
            Db_test_util.blocks = [] } ]
      ()
  in
  let db = db_of conn in
  throws_with "validate unique: duplicate namespace child"
    "Another page named"
    (fun () ->
       Outliner_validate.validate_unique_by_name_and_tags db (Some "n2")
         (Db_test_util.find_page_by_title db "n3") None);
  check "validate unique: unique namespace child allowed"
    (try
       Outliner_validate.validate_unique_by_name_and_tags db (Some "n4")
         (Db_test_util.find_page_by_title db "n3") None;
       true
     with _ -> false);
  throws_with "validate unique: rename ns child to sibling's case variant"
    "Another page named"
    (fun () ->
       Outliner_validate.validate_unique_by_name_and_tags db (Some "N2")
         (Db_test_util.find_page_by_title db "n3") None);
  check "validate unique: ns child may share name with other-parent page"
    (try
       Outliner_validate.validate_unique_by_name_and_tags db (Some "Other")
         (Db_test_util.find_page_by_title db "n3") None;
       true
     with _ -> false);
  check "validate unique: ns child may share name with top-level page"
    (try
       Outliner_validate.validate_unique_by_name_and_tags db (Some "foo")
         (Db_test_util.find_page_by_title db "n3") None;
       true
     with _ -> false);
  check "validate unique: top-level page may share name with ns page"
    (try
       Outliner_validate.validate_unique_by_name_and_tags db (Some "N2")
         (Db_test_util.find_page_by_title db "Foo") None;
       true
     with _ -> false)

(* (deftest validate-extends-property ...) *)
let test_validate_extends_property () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties: [ "prop1", Db_test_util.default_property ]
      ~classes:
        [ "Class1", Db_test_util.default_class;
          "Class2", Db_test_util.default_class ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks = [] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page2" };
            Db_test_util.blocks = [] } ]
      ()
  in
  Db_test_util.transact_maps conn
    [ [ "db/ident", Db_test_util.Kw "logseq.class/Task";
        "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Tag" ];
        "block/title", Db_test_util.Str "Task";
        "block/name", Db_test_util.Str "task";
        "logseq.property/built-in?", Db_test_util.Bool true ];
      [ "db/ident", Db_test_util.Kw "logseq.class/Cards";
        "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Tag" ];
        "block/title", Db_test_util.Str "Cards";
        "block/name", Db_test_util.Str "cards";
        "logseq.property/built-in?", Db_test_util.Bool true ] ];
  let db = db_of conn in
  let find t = Db_test_util.find_page_by_title db t in
  let get t =
    match find t with Some e -> e | None -> failwith (t ^ " missing")
  in
  check "validate-extends-property: class->class valid"
    (try
       Outliner_validate.validate_extends_property db (get "Class1")
         [ get "Class2" ];
       true
     with _ -> false);
  List.iter
    (fun (parent, child) ->
       throws_with "validate-extends-property: invalid combination"
         "Can't extend"
         (fun () ->
            Outliner_validate.validate_extends_property db parent [ child ]))
    [ get "Class1", get "page1";
      get "page1", get "Class1";
      get "prop1", get "Class1" ];
  throws_with "validate-extends-property: built-in tag parent can't change"
    "Can't change"
    (fun () ->
       match
         (ent_ident db "logseq.class/Task", ent_ident db "logseq.class/Cards")
       with
       | Some task, Some cards ->
           Outliner_validate.validate_extends_property db task [ cards ]
       | _ -> failwith "built-ins missing")

(* (deftest validate-tags-property ...) *)
let test_validate_tags_property () =
  let class_uuid = "cccccccc-0000-4000-8000-00000000d001" in
  let conn =
    Db_test_util.create_conn_with_blocks
      ~classes:
        [ "SomeTag",
            Db_test_util.{ default_class with c_uuid = Some class_uuid } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "block";
                                b_children =
                                  [ Db_test_util.{ default_block with
                                                    b_title = Some "block - invalid location" } ] };
                Db_test_util.{ default_block with
                                b_title = Some "block / invalid title" } ] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_uuid = Some class_uuid;
                             pg_title = Some "SomeTag" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "class block" } ] } ]
      ()
  in
  Db_test_util.transact_maps conn
    [ [ "db/ident", Db_test_util.Kw "logseq.property/heading";
        "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Property" ];
        "block/title", Db_test_util.Str "heading";
        "block/name", Db_test_util.Str "heading";
        "logseq.property/built-in?", Db_test_util.Bool true;
        "logseq.property/type", Db_test_util.Kw "number" ];
      [ "db/ident", Db_test_util.Kw "logseq.property/priority";
        "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Property" ];
        "block/title", Db_test_util.Str "priority";
        "block/name", Db_test_util.Str "priority";
        "logseq.property/built-in?", Db_test_util.Bool true;
        "logseq.property/type", Db_test_util.Kw "default" ];
      [ "block/title", Db_test_util.Str "Contents";
        "block/name", Db_test_util.Str "contents";
        "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Page" ];
        "logseq.property/built-in?", Db_test_util.Bool true ] ];
  let db = db_of conn in
  let eid_of_ident i =
    match ent_ident db i with
    | Some e -> e.id
    | None -> failwith (i ^ " missing")
  in
  let sometag_id = eid_of_ident "user.class/SomeTag" in
  throws_with "validate-tags: built-in tag can't be tagged"
    "Can't add tag"
    (fun () ->
       Outliner_validate.validate_tags_property db [ eid_of_ident "logseq.class/Tag" ]
         sometag_id);
  throws_with "validate-tags: built-in property can't be tagged"
    "Can't add tag"
    (fun () ->
       Outliner_validate.validate_tags_property db
         [ eid_of_ident "logseq.property/heading" ] sometag_id);
  (match Db_test_util.find_page_by_title db "Contents" with
   | Some contents ->
       throws_with "validate-tags: built-in page can't be tagged"
         "Can't add tag"
         (fun () ->
            Outliner_validate.validate_tags_property db [ contents.id ]
              sometag_id)
   | None -> check "validate-tags: built-in page can't be tagged" false);
  let block_id =
    match Db_test_util.find_block_by_content db "block" with
    | Some b -> b.id
    | None -> failwith "block missing"
  in
  throws_with "validate-tags: nodes can't be tagged with private tags"
    "Can't set tag"
    (fun () ->
       Outliner_validate.validate_tags_property db [ block_id ]
         (eid_of_ident "logseq.class/Tag"));
  throws_with "validate-tags: nodes can't be tagged with built-in non tags"
    "Can't set tag"
    (fun () ->
       Outliner_validate.validate_tags_property db [ block_id ]
         (eid_of_ident "logseq.property/priority"));
  check "validate-tags: blocks can be tagged with #Page"
    (try
       Outliner_validate.validate_tags_property db [ block_id ]
         (eid_of_ident "logseq.class/Page");
       true
     with _ -> false);
  (match Db_test_util.find_block_by_content db "block / invalid title" with
   | Some b ->
       throws_with "validate-tags: invalid title can't tag #Page"
         "Page name can't"
         (fun () ->
            Outliner_validate.validate_tags_property db [ b.id ]
              (eid_of_ident "logseq.class/Page"))
   | None -> check "validate-tags: invalid title can't tag #Page" false);
  (match Db_test_util.find_block_by_content db "block - invalid location" with
   | Some b ->
       throws_with "validate-tags: invalid location can't tag #Page"
         "Can't convert this block to page"
         (fun () ->
            Outliner_validate.validate_tags_property db [ b.id ]
              (eid_of_ident "logseq.class/Page"))
   | None -> check "validate-tags: invalid location can't tag #Page" false)

(* (deftest validate-tags-property-deletion ...) *)
let test_validate_tags_property_deletion () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~classes: [ "SomeTag", Db_test_util.default_class ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "page1" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "block";
                                b_tags = [ "logseq.class/Page" ] } ] } ]
      ()
  in
  Db_test_util.transact_maps conn
    [ [ "db/ident", Db_test_util.Kw "logseq.class/Task";
        "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Tag" ];
        "block/title", Db_test_util.Str "Task";
        "block/name", Db_test_util.Str "task";
        "logseq.property/built-in?", Db_test_util.Bool true ] ];
  let db = db_of conn in
  let eid_of_ident i =
    match ent_ident db i with
    | Some e -> e.id
    | None -> failwith (i ^ " missing")
  in
  let tag_id = eid_of_ident "logseq.class/Tag" in
  let page_id = eid_of_ident "logseq.class/Page" in
  throws_with "validate-tags-deletion: built-in class keeps tag"
    "Can't remove tag"
    (fun () ->
       Outliner_validate.validate_tags_property_deletion db
         [ eid_of_ident "logseq.class/Task" ] tag_id);
  throws_with "validate-tags-deletion: node keeps private tag"
    "Can't remove tag"
    (fun () ->
       Outliner_validate.validate_tags_property_deletion db
         [ eid_of_ident "user.class/SomeTag" ] tag_id);
  (match Db_test_util.find_block_by_content db "block" with
   | Some b ->
       check "validate-tags-deletion: page with parent can remove #Page"
         (try
            Outliner_validate.validate_tags_property_deletion db [ b.id ]
              page_id;
            true
          with _ -> false)
   | None -> check "validate-tags-deletion: page with parent" false);
  (match Db_test_util.find_page_by_title db "page1" with
   | Some p ->
       throws_with "validate-tags-deletion: root page can't remove #Page"
         "cannot be converted"
         (fun () ->
            Outliner_validate.validate_tags_property_deletion db [ p.id ]
              page_id)
   | None -> check "validate-tags-deletion: root page" false)

(* (deftest validate-editing-built-in-property ...) *)
let test_validate_editing_built_in_property () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:
        [ "myprop", Db_test_util.default_property ]
      ()
  in
  Db_test_util.transact_maps conn
    [ [ "db/ident", Db_test_util.Kw "block/tags";
        "block/tags", Db_test_util.Set_ [ Db_test_util.Kw "logseq.class/Property" ];
        "block/title", Db_test_util.Str "tags";
        "block/name", Db_test_util.Str "tags";
        "logseq.property/built-in?", Db_test_util.Bool true ] ];
  let db = db_of conn in
  let user_prop =
    match ent_ident db "user.property/myprop" with
    | Some e -> e
    | None -> failwith "myprop missing"
  in
  let built_in_prop =
    match ent_ident db "block/tags" with
    | Some e -> e
    | None -> failwith "block/tags missing"
  in
  check "validate-editing-built-in-property: user property editable"
    (try
       Outliner_validate.validate_editing_built_in_property user_prop
         (kw_map [ "db/cardinality", kw "db.cardinality/many" ]);
       true
     with _ -> false);
  throws_with "validate-editing-built-in-property: built-in attr rejected"
    "Can't change the given attributes"
    (fun () ->
       Outliner_validate.validate_editing_built_in_property built_in_prop
         (kw_map [ "block/title", Wire.String "renamed" ]));
  check "validate-editing-built-in-property: allowed attr editable"
    (try
       Outliner_validate.validate_editing_built_in_property built_in_prop
         (kw_map [ "logseq.property/hide-empty-value", Wire.Bool true ]);
       true
     with _ -> false)

(* new-graph-should-be-valid lives in test_outliner_native.ml
   (the outliner validate_test.cljs port). *)

(* ---------- src/test/frontend/worker/db_core_test.cljs ---------- *)

(* (deftest get-property-node-selector-data-prepares-worker-owned-db-data-test ...) *)
let test_get_property_node_selector_data_prepares_worker_owned_db_data_test () =
  let conn = Db_test_util.create_conn () in
  ignore
    (Datascript.transact_conn_string conn
       "[{:db/ident :user.class/Topic :block/title \"Topic\" :block/name \"topic\" :block/tags :logseq.class/Tag}
         {:block/title \"Page A\" :block/name \"page-a\" :block/uuid #uuid \"11111111-1111-1111-1111-111111111111\" :block/tags [:db/ident :user.class/Topic]}]");
  register_conn conn;
  let db = db_of conn in
  let topic_id, page_a_id =
    match (ent_ident db "user.class/Topic", ent_uuid db "11111111-1111-1111-1111-111111111111") with
    | Some t, Some p -> t.id, p.id
    | _ -> failwith "fixture entities missing"
  in
  let option =
    kw_map
      [ "property",
        kw_map
          [ "db/ident", kw "block/tags";
            "logseq.property/type", kw "node";
            "logseq.property/classes",
            Wire.Array
              [ kw_map
                  [ "db/id", Wire.Int topic_id;
                    "db/ident", kw "user.class/Topic";
                    "block/title", Wire.String "Topic" ] ] ];
        "block", kw_map [ "db/id", Wire.Int page_a_id ] ]
  in
  let limited = Endpoint_property.property_node_selector_data db
    (Wire.Map ((kw "node-limit", Wire.Int 1) :: Wire.as_map option)) in
  check "limited selector exposes the current block"
    (Wire.get "db/id" (Wire.get_exn "block" limited) = Some (Wire.Int page_a_id));
  check "limited selector respects its bound"
    (List.length (Wire.as_seq (Wire.get_exn "initial-choices" limited)) <= 1);
  let res =
    await
      (Dispatcher.invoke "thread-api/get-property-node-selector-data"
         [ Wire.String test_repo; option ])
  in
  (match res with
   | Wire.Map data ->
       (match Wire.get "all-classes" (Wire.Map data) with
        | Some (Wire.Array classes) ->
            check "node-selector all-classes contains Topic"
              (List.exists
                 (fun m -> Wire.get "db/ident" m = Some (kw "user.class/Topic"))
                 classes)
        | _ -> check "node-selector all-classes contains Topic" false);
       (match Wire.get "class-options" (Wire.Map data) with
        | Some (Wire.Array classes) ->
            check "node-selector class-options excludes Root"
              (not
                 (List.exists
                    (fun m -> Wire.get "db/ident" m = Some (kw "logseq.class/Root"))
                    classes))
        | _ -> check "node-selector class-options excludes Root" false);
       (match Wire.get "extends-class-options" (Wire.Map data) with
        | Some (Wire.Array classes) ->
            let has ident =
              List.exists (fun m -> Wire.get "db/ident" m = Some (kw ident)) classes
            in
            check "Extends options keep Topic and exclude Root"
              (has "user.class/Topic" && not (has "logseq.class/Root"))
        | _ -> check "Extends options keep Topic and exclude Root" false);
       (match Wire.get "structured-children-by-class-id" (Wire.Map data) with
        | Some (Wire.Map kvs) ->
            check "node-selector structured-children contains topic id"
              (List.exists
                 (fun (k, _) -> k = Wire.Int topic_id) kvs)
        | _ -> check "node-selector structured-children contains topic id" false);
       (match Wire.get "initial-choices" (Wire.Map data) with
        | Some (Wire.Array choices) ->
            let titles =
              List.filter_map
                (fun m ->
                   match Wire.get "block/title" m with
                   | Some (Wire.String t) -> Some t
                   | _ -> None)
                choices
            in
            check "node-selector initial-choices = Page A"
              (titles = [ "Page A" ])
        | _ -> check "node-selector initial-choices = Page A" false)
   | _ -> check "node-selector returns map" false)

(* (deftest alias-selector-initial-choice-keeps-page-and-owner-data-test ...) *)
let test_alias_selector_initial_choice_keeps_page_and_owner_data_test () =
  let conn = Db_test_util.create_conn () in
  ignore
    (Datascript.transact_conn_string conn
       "[{:block/title \"Source\" :block/name \"source\" :block/uuid #uuid \"11111111-1111-1111-1111-111111111112\" :block/tags :logseq.class/Page :block/alias [{:block/title \"Alias\" :block/name \"alias\" :block/uuid #uuid \"22222222-2222-2222-2222-222222222223\" :block/tags :logseq.class/Page}]}]");
  register_conn conn;
  let db = db_of conn in
  let source_id, alias_id =
    match
      (ent_uuid db "11111111-1111-1111-1111-111111111112",
       ent_uuid db "22222222-2222-2222-2222-222222222223")
    with
    | Some s, Some a -> s.id, a.id
    | _ -> failwith "fixture entities missing"
  in
  let option =
    kw_map
      [ "property",
        kw_map
          [ "db/ident", kw "block/alias";
            "db/valueType", kw "db.type/ref";
            "logseq.property/type", kw "page" ];
        "block", kw_map [ "db/id", Wire.Int source_id ] ]
  in
  let res =
    await
      (Dispatcher.invoke "thread-api/get-property-node-selector-data"
         [ Wire.String test_repo; option ])
  in
  (match res with
   | Wire.Map data ->
       (match Wire.get "initial-choices" (Wire.Map data) with
        | Some (Wire.Array (choice :: _)) ->
            check "alias-selector choice label"
              (Wire.get "label" choice = Some (Wire.String "Alias"));
            (match Wire.get "value" choice with
             | Some value ->
                 check "alias-selector value db/id"
                   (Wire.get "db/id" value = Some (Wire.Int alias_id));
                 check "alias-selector value tags"
                   (match Wire.get "block/tags" value with
                    | Some (Wire.Array tags) ->
                        List.mem (kw "logseq.class/Page") tags
                        || List.exists
                             (fun t ->
                                Wire.get "db/ident" t
                                = Some (kw "logseq.class/Page"))
                             tags
                    | Some (Wire.Set tags) ->
                        List.mem (kw "logseq.class/Page") tags
                    | _ -> false);
                 check "alias-selector alias-source-page-id"
                   (Wire.get "block/alias-source-page-id" value
                    = Some (Wire.Int source_id))
             | None -> check "alias-selector value db/id" false)
        | _ -> check "alias-selector has initial choice" false)
   | _ -> check "alias-selector returns map" false)

(* ---------- rule/:in-predicate query sites ----------
   Semantics of the functions whose cljs originals use recursive rules,
   the bidirectional :alias rule, collection :in bindings and :in-bound
   predicate clauses. *)

(* db-class/get-structured-children — (class-extends) closure *)
let test_get_structured_children_recursive () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~classes:
        [ "x", Db_test_util.default_class;
          "y", Db_test_util.{ default_class with c_extends = [ "x" ] };
          "z", Db_test_util.{ default_class with c_extends = [ "y" ] };
          "w", Db_test_util.{ default_class with c_extends = [ "x" ] } ]
      ()
  in
  let db = db_of conn in
  let class_id name =
    match ent_ident db ("user.class/" ^ name) with
    | Some c -> c.id
    | None -> failwith ("class " ^ name ^ " missing")
  in
  let children =
    Db_class.get_structured_children db (class_id "x") |> List.sort compare
  in
  check "get-structured-children includes transitive extends"
    (children
     = List.sort compare [ class_id "y"; class_id "z"; class_id "w" ]);
  check "db-reference/structured-children delegates"
    (Db_reference.structured_children db (class_id "x") |> List.sort compare
     = children);
  check "get-structured-children leaf is empty"
    (Db_class.get_structured_children db (class_id "z") = [])

(* common-initial-data/get-block-full-children-ids — (parent) closure *)
let test_get_block_full_children_ids_parent_rule () =
  let u_b1 = "5f6c1b2a-3d4e-4f5a-8b7c-9d0e1f2a3b4c" in
  let u_b2 = "6a7d2c3b-4e5f-4a6b-9c8d-0e1f2a3b4c5d" in
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "p" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "b1";
                               b_uuid = Some u_b1;
                               b_children =
                                 [ Db_test_util.{ default_block with
                                                  b_title = Some "b2";
                                                  b_uuid = Some u_b2 } ] } ] } ]
      ()
  in
  let db = db_of conn in
  let b1 = Option.get (ent_uuid db u_b1) in
  let b2 = Option.get (ent_uuid db u_b2) in
  let page_id =
    match Ldb.get_page db (String "p") with
    | Some p -> p.id
    | None -> failwith "page p missing"
  in
  check "get-block-full-children-ids page subtree"
    (Ldb.get_block_full_children_ids db page_id |> List.sort compare
     = List.sort compare [ b1.id; b2.id ]);
  check "get-block-full-children-ids nested only"
    (Ldb.get_block_full_children_ids db b1.id = [ b2.id ]);
  check "outliner-blocks/get-block-full-children-ids delegates"
    (Outliner_blocks.get_block_full_children_ids db page_id |> List.sort compare
     = List.sort compare [ b1.id; b2.id ])

(* common-initial-data/get-block-alias — bidirectional :alias rule *)
let test_get_block_alias_bidirectional () =
  let u_src = "7b8e3d4c-5f6a-4b7c-0d9e-1f2a3b4c5d6e" in
  let u_alias = "8c9f4e5d-6a7b-4c8d-1e0f-2a3b4c5d6e7f" in
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "Source";
                             pg_uuid = Some u_src;
                             pg_extra =
                               [ "block/alias",
                                 Db_test_util.Vec
                                   [ Db_test_util.Vec
                                       [ Db_test_util.Kw "block/uuid";
                                         Db_test_util.Uuid u_alias ] ] ] };
            Db_test_util.blocks = [] };
          { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "Alias";
                             pg_uuid = Some u_alias };
            Db_test_util.blocks = [] } ]
      ()
  in
  let db = db_of conn in
  let source = Option.get (ent_uuid db u_src) in
  let alias = Option.get (ent_uuid db u_alias) in
  check "get-block-alias forward"
    (Db_reference.get_block_alias db source.id = [ alias.id ]);
  check "get-block-alias backward"
    (Db_reference.get_block_alias db alias.id = [ source.id ]);
  check "db-view get-block-alias uses the rule query"
    (Db_view.get_block_alias db alias.id = [ source.id ])

(* view/property-objects — has-property-or-object-property? +
   object-has-class-property? + class-extends rules *)
let test_property_object_eids_rules () =
  let u_direct = "9d0a5f6e-7b8c-4d9e-2f1a-3b4c5d6e7f8a" in
  let u_tagged = "0e1b6a7f-8c9d-4e0f-3a2b-4c5d6e7f8a9b" in
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties: [ "p1", Db_test_util.default_property ]
      ~classes:
        [ "c1",
            Db_test_util.{ default_class with c_class_properties = [ "p1" ] };
          "c2", Db_test_util.{ default_class with c_extends = [ "c1" ] } ]
      ~pages_and_blocks:
        [ { Db_test_util.page =
              Db_test_util.{ default_page with pg_title = Some "pg" };
            Db_test_util.blocks =
              [ Db_test_util.{ default_block with b_title = Some "direct";
                               b_uuid = Some u_direct;
                               b_properties =
                                 [ "p1", Db_test_util.Str "v" ] };
                Db_test_util.{ default_block with b_title = Some "tagged";
                               b_uuid = Some u_tagged;
                               b_tags = [ "c2" ] };
                Db_test_util.{ default_block with b_title = Some "plain" } ] } ]
      ()
  in
  let db = db_of conn in
  let direct = Option.get (ent_uuid db u_direct) in
  let tagged = Option.get (ent_uuid db u_tagged) in
  check "property-object-eids direct attr or tag-declared property"
    (Db_class.property_object_eids db "user.property/p1" |> List.sort compare
     = List.sort compare [ direct.id; tagged.id ])

(* ---------- other translated cljs test modules ---------- *)

let endpoint_cases : unit Alcotest.test_case list =
  [     Alcotest.test_case "get-class-objects-dedupes-inherited-tags-test" `Quick test_get_class_objects_dedupes_inherited_tags_test;
    Alcotest.test_case "get-class-objects-filters-hidden-objects-test" `Quick test_get_class_objects_filters_hidden_objects_test;
    Alcotest.test_case "get-class-objects-includes-hide-by-default-properties-test" `Quick test_get_class_objects_includes_hide_by_default_properties_test;
    Alcotest.test_case "private-create-page-tag-test" `Quick test_private_create_page_tag_test;
    Alcotest.test_case "upsert-property" `Quick test_upsert_property;
    Alcotest.test_case "upsert-property-2" `Quick test_upsert_property_2;
    Alcotest.test_case "upsert-property-3" `Quick test_upsert_property_3;
    Alcotest.test_case "upsert-property-rejects-type-change-with-existing-data" `Quick test_upsert_property_rejects_type_change_with_existing_data;
    Alcotest.test_case "upsert-property-rejects-type-change-with-existing-data-2" `Quick test_upsert_property_rejects_type_change_with_existing_data_2;
    Alcotest.test_case "upsert-property-type-change-to-non-cardinality-type-resets-many" `Quick test_upsert_property_type_change_to_non_cardinality_type_resets_many;
    Alcotest.test_case "upsert-property-schema-restore-skips-many-to-one-when-other-fields-present" `Quick test_upsert_property_schema_restore_skips_many_to_one;
    Alcotest.test_case "upsert-property-omitted-cardinality-keeps-many-with-closed-values" `Quick test_upsert_property_omitted_cardinality_keeps_many_with_closed_values;
    Alcotest.test_case "upsert-property-rejects-many-to-one-with-existing-data" `Quick test_upsert_property_rejects_many_to_one_with_existing_data;
    Alcotest.test_case "upsert-property-updates-and-clears-classes" `Quick test_upsert_property_updates_and_clears_classes;
    Alcotest.test_case "convert-property-input-string" `Quick test_convert_property_input_string;
    Alcotest.test_case "create-property-text-block" `Quick test_create_property_text_block;
    Alcotest.test_case "create-property-text-block-2" `Quick test_create_property_text_block_2;
    Alcotest.test_case "number-default-value-accepts-text-input" `Quick test_number_default_value_accepts_text_input;
    Alcotest.test_case "set-block-property-rejects-invalid-number-string" `Quick test_set_block_property_rejects_invalid_number_string;
    Alcotest.test_case "create-property-text-block-3" `Quick test_create_property_text_block_3;
    Alcotest.test_case "set-block-property-basic-cases" `Quick test_set_block_property_basic_cases;
    Alcotest.test_case "set-block-property-basic-cases-2" `Quick test_set_block_property_basic_cases_2;
    Alcotest.test_case "set-block-property-with-non-ref-values" `Quick test_set_block_property_with_non_ref_values;
    Alcotest.test_case "set-block-property-map-values-stay-scalar" `Quick test_set_block_property_map_values_stay_scalar;
    Alcotest.test_case "set-block-property-with-non-ref-values-2" `Quick test_set_block_property_with_non_ref_values_2;
    Alcotest.test_case "remove-block-property" `Quick test_remove_block_property;
    Alcotest.test_case "batch-set-property" `Quick test_batch_set_property;
    Alcotest.test_case "batch-set-property-2" `Quick test_batch_set_property_2;
    Alcotest.test_case "batch-set-property-3" `Quick test_batch_set_property_3;
    Alcotest.test_case "batch-set-property-4" `Quick test_batch_set_property_4;
    Alcotest.test_case "status-property-setting-classes" `Quick test_status_property_setting_classes;
    Alcotest.test_case "task-child-class-does-not-add-parent-task-tag" `Quick test_task_child_class_does_not_add_parent_task_tag;
    Alcotest.test_case "batch-set-property-rejects-private-built-in-entity" `Quick test_batch_set_property_rejects_private_built_in_entity;
    Alcotest.test_case "batch-set-property-stores-explicit-literal-numbers" `Quick test_batch_set_property_stores_explicit_literal_numbers;
    Alcotest.test_case "number-closed-choices-preserve-implicit-entity-ids" `Quick test_number_closed_choices_preserve_implicit_entity_ids;
    Alcotest.test_case "batch-set-many-numbers-preserves-literal-mode" `Quick test_batch_set_many_numbers_preserves_literal_mode;
    Alcotest.test_case "batch-remove-property" `Quick test_batch_remove_property;
    Alcotest.test_case "batch-remove-property-rejects-private-built-in-entity" `Quick test_batch_remove_property_rejects_private_built_in_entity;
    Alcotest.test_case "add-existing-values-to-closed-values" `Quick test_add_existing_values_to_closed_values;
    Alcotest.test_case "add-existing-values-to-closed-values-converts-every-copy" `Quick test_add_existing_values_to_closed_values_converts_every_copy;
    Alcotest.test_case "batch-set-property-with-another-node-text-value-copies-it" `Quick test_batch_set_property_with_another_node_text_value_copies_it;
    Alcotest.test_case "batch tag replacement validates every tag" `Quick test_batch_tag_replacement_validates_each_tag;
    Alcotest.test_case "set-block-property-with-no-matching-choice-is-refused" `Quick test_set_block_property_with_no_matching_choice_is_refused;
    Alcotest.test_case "sibling-drop-on-single-value-moves-to-owner-outline" `Quick test_sibling_drop_on_single_value_moves_to_owner_outline;
    Alcotest.test_case "add-existing-generated-value-to-closed-values-reparents-to-property" `Quick test_add_existing_generated_value_to_closed_values_reparents_to_property;
    Alcotest.test_case "upsert-closed-value" `Quick test_upsert_closed_value;
    Alcotest.test_case "rename-choice-preserves-icon" `Quick test_rename_choice_preserves_icon;
    Alcotest.test_case "matching-choice-keeps-nested-default" `Quick test_matching_choice_keeps_nested_default;
    Alcotest.test_case "reorder-property-closed-value" `Quick test_reorder_property_closed_value;
    Alcotest.test_case "delete-closed-value" `Quick test_delete_closed_value;
    Alcotest.test_case "class-add-property" `Quick test_class_add_property;
    Alcotest.test_case "protect and repair template schema" `Quick test_template_schema;
    Alcotest.test_case "class-remove-property" `Quick test_class_remove_property;
    Alcotest.test_case "get-block-classes-properties" `Quick test_get_block_classes_properties;
    Alcotest.test_case "validate-block-title-unique-for-properties" `Quick test_validate_block_title_unique_for_properties;
    Alcotest.test_case "validate-block-title-unique-for-tags" `Quick test_validate_block_title_unique_for_tags;
    Alcotest.test_case "validate-block-title-unique-for-pages" `Quick test_validate_block_title_unique_for_pages;
    Alcotest.test_case "validate-block-title-unique-checks-all-candidates" `Quick test_validate_block_title_unique_checks_all_candidates;
    Alcotest.test_case "validate-block-title-unique-for-namespaced-pages" `Quick test_validate_block_title_unique_for_namespaced_pages;
    Alcotest.test_case "validate-extends-property" `Quick test_validate_extends_property;
    Alcotest.test_case "validate-tags-property" `Quick test_validate_tags_property;
    Alcotest.test_case "validate-tags-property-deletion" `Quick test_validate_tags_property_deletion;
    Alcotest.test_case "validate-editing-built-in-property" `Quick test_validate_editing_built_in_property;
    Alcotest.test_case "get-property-node-selector-data-prepares-worker-owned-db-data-test" `Quick test_get_property_node_selector_data_prepares_worker_owned_db_data_test;
    Alcotest.test_case "alias-selector-initial-choice-keeps-page-and-owner-data-test" `Quick test_alias_selector_initial_choice_keeps_page_and_owner_data_test ]





let db_test_cases : unit Alcotest.test_case list =
  [ Alcotest.test_case "get-case-page" `Quick test_get_case_page;
    Alcotest.test_case "get-journal-page-by-day" `Quick test_get_journal_page_by_day;
    Alcotest.test_case "ordinary-sibling-skips-created-from-property-children" `Quick test_ordinary_sibling_skips_created_from_property_children;
    Alcotest.test_case "ordinary-sibling-skips-closed-value-property-children" `Quick test_ordinary_sibling_skips_closed_value_property_children;
    Alcotest.test_case "ordinary-sibling-ignores-stale-order-datoms" `Quick test_ordinary_sibling_ignores_stale_order_datoms;
    Alcotest.test_case "ordinary-sibling-preserves-parent-and-tie-order" `Quick test_ordinary_sibling_preserves_parent_and_tie_order;
    Alcotest.test_case "linked-reference-descendants" `Quick test_linked_reference_descendants;
    Alcotest.test_case "stale-order-positions" `Quick test_stale_order_positions;
    Alcotest.test_case "order-list-batch" `Quick test_order_list_batch;
    Alcotest.test_case "order-list-index-markers-match-per-child" `Quick test_order_list_index_markers_match_per_child;
    Alcotest.test_case "order-list-shifted-uuids-reports-displaced-sibling" `Quick test_order_list_shifted_uuids_reports_displaced_sibling;
    Alcotest.test_case "order-list-shifted-uuids-covers-descendants" `Quick test_order_list_shifted_uuids_covers_descendants;
    Alcotest.test_case "page-exists" `Quick test_page_exists;
    Alcotest.test_case "test-transact-with-multiple-tx-datoms" `Quick test_transact_with_multiple_tx_datoms;
    Alcotest.test_case "get-bidirectional-properties" `Quick
      (fun () ->
        test_get_bidirectional_properties_disabled ();
        test_get_bidirectional_properties ());
    Alcotest.test_case "get-bidirectional-properties-ignores-recycled-entities" `Quick test_get_bidirectional_properties_ignores_recycled_entities;
    Alcotest.test_case "get-all-pages-excludes-nested-pages-under-recycled-parent" `Quick test_get_all_pages_excludes_nested_under_recycled_parent;
    Alcotest.test_case "get-block-parents-returns-parents" `Quick test_get_block_parents_returns_parents;
    Alcotest.test_case "get-block-refs-returns-linked-references" `Quick test_get_block_refs_returns_linked_references;
    Alcotest.test_case "get-bidirectional-properties-performance-single-property" `Quick test_get_bidirectional_properties_performance_single_property;
    Alcotest.test_case "get-bidirectional-properties-performance-multi-property" `Quick test_get_bidirectional_properties_performance_multi_property;
    Alcotest.test_case "get-latest-journals-returns-worker-maps" `Quick test_get_latest_journals_returns_worker_maps;
    Alcotest.test_case "get-latest-journals-bounded-scan" `Quick test_get_latest_journals_bounded_scan;
    Alcotest.test_case "read-only-graph-retention" `Quick test_read_only_graph_retention;
    Alcotest.test_case "q-executes-datascript-query" `Quick test_q_executes_datascript_query;
    Alcotest.test_case "get-class-extends" `Quick test_get_class_extends;
    Alcotest.test_case "get-class-extends-cycle-terminates" `Quick test_get_class_extends_cycle_terminates;
    Alcotest.test_case "q-returns-nil-for-nonexistent-conn" `Quick test_q_returns_nil_for_nonexistent_conn;
    Alcotest.test_case "datoms-returns-formatted-datoms" `Quick test_datoms_returns_formatted_datoms;
    Alcotest.test_case "pull-returns-entity-data" `Quick test_pull_returns_entity_data;
    Alcotest.test_case "batch-transact-with-temp-conn-preserves-retracts-test" `Quick test_batch_transact_with_temp_conn_preserves_retracts_test;
    Alcotest.test_case "batch-transact-with-temp-conn-preserves-cardinality-one-schema-test" `Quick test_batch_transact_with_temp_conn_preserves_cardinality_one_schema_test;
    Alcotest.test_case "test-batch-transact!" `Quick test_batch_transact_;
    Alcotest.test_case "test-batch-transact-clears-stale-tx-tail-before-next-store-tail" `Quick test_batch_transact_clears_stale_tx_tail;
    Alcotest.test_case "sort-page-random-blocks" `Quick test_sort_page_random_blocks;
    Alcotest.test_case "sort-page-random-blocks-bounded-traversal" `Quick test_sort_page_random_blocks_bounded_traversal;
    Alcotest.test_case "batch-transact-with-temp-conn-before-commit-can-abort-live-commit" `Quick test_batch_transact_with_temp_conn_before_commit;
    Alcotest.test_case "validated-transact-retries-when-live-conn-changes-before-commit-test" `Quick test_validated_transact_retries_when_live_conn_changes_before_commit_test;
    Alcotest.test_case "fix-db-transact-runs-pipeline-without-recursive-validation-test" `Quick test_fix_db_transact_runs_pipeline_without_recursive_validation_test;
    Alcotest.test_case "transact-new-graph-refs-skips-pipeline-test" `Quick test_transact_new_graph_refs_skips_pipeline_test;
    Alcotest.test_case "get-structured-children-recursive-rule" `Quick test_get_structured_children_recursive;
    Alcotest.test_case "get-block-full-children-ids-parent-rule" `Quick test_get_block_full_children_ids_parent_rule;
    Alcotest.test_case "get-block-alias-bidirectional-rule" `Quick test_get_block_alias_bidirectional;
    Alcotest.test_case "property-object-eids-rules" `Quick test_property_object_eids_rules ]

let test_migrate_65_35_removes_file_graph_attributes () =
  let conn = Sqlite_export.create_conn () in
  ignore (Datascript.transact_conn_string conn
    "[{:db/ident :logseq.kv/schema-version :kv/value {:major 65 :minor 34}}
      {:block/uuid #uuid \"33333333-3333-4333-8333-333333333333\"
       :block/title \"Task text\" :logseq.property/heading 2
       :block/scheduled 20240102 :block/deadline 20240103 :block/marker \"NOW\"
       :block/priority \"B\" :block/properties-text-values {:key \"value\"}
       :block/invalid-properties #{\"@key\"}}]");
  ignore (Db_migrate.migrate
    ~target_version:(Db_schema.parse_schema_version (String "65.35")) conn);
  let db = Datascript.db conn in
  List.iter (fun attr ->
    check ("legacy attribute removed: " ^ attr)
      (Seq.is_empty (Datascript.datoms db Datascript.Aevt ~a:attr ())))
    ["block/scheduled"; "block/deadline"; "block/marker"; "block/priority";
     "block/properties-text-values"; "block/invalid-properties"];
  check "migration advances to 65.35"
    (match Datascript.entity db (Ident "logseq.kv/schema-version") with
     | Some entity -> Option.map Db_schema.parse_schema_version (Ldb.value entity "kv/value")
         = Some (Db_schema.parse_schema_version (String "65.35"))
     | None -> false);
  let block = Option.get (Datascript.entity db (Lookup_ref ("block/uuid", Uuid "33333333-3333-4333-8333-333333333333"))) in
  check "migration retains task text and heading"
    (Ldb.value block "block/title" = Some (String "Task text")
     && Ldb.value block "logseq.property/heading" = Some (Int64 2L));
  check "migration is idempotent"
    (Db_migrate.migrate ~target_version:(Db_schema.parse_schema_version (String "65.35")) conn = None)

let test_migrate_repairs_journals ~minor () =
  let conn = Db_test_util.create_conn () in
  ignore (Datascript.transact_conn_string conn
    (Printf.sprintf "[{:db/ident :logseq.kv/schema-version :kv/value {:major 65 :minor %d}}
      {:db/ident :logseq.class/Journal :logseq.property.journal/title-format \"dd.MM.yyyy\"}
      {:block/uuid #uuid \"11111111-1111-1111-1111-111111111111\"
       :block/title \"2024-01-01\" :block/name \"2024-01-01\"
       :block/journal-day 20240101 :block/tags :logseq.class/Journal
       :block/updated-at 1704100000000}
      {:block/uuid #uuid \"22222222-2222-2222-2222-222222222222\"
       :block/title \"2024-01-02\" :block/name \"2024-01-02\"
       :block/journal-day 20240102 :block/tags :logseq.class/Journal}
      {:block/uuid #uuid \"33333333-3333-3333-3333-333333333333\"
       :block/title \"02.01.2024\" :block/name \"02.01.2024\"
       :block/tags :logseq.class/Page}]" minor));
  check "migration runs on an older graph" (Db_migrate.migrate conn <> None);
  let db = Datascript.db conn in
  let version = Option.get (Datascript.entity db (Ident "logseq.kv/schema-version")) in
  check "migration preserves the configured formatter" (Ldb.journal_title_format db = "dd.MM.yyyy");
  check "migration advances to 65.40"
    (Option.map Db_schema.parse_schema_version (Ldb.value version "kv/value")
     = Some (Db_schema.parse_schema_version (String "65.40")));
  let check_page uuid title name =
    let page = Option.get (Datascript.entity db (Lookup_ref ("block/uuid", Uuid uuid))) in
    check ("retains correct journal title and name for " ^ uuid)
      (Ldb.value page "block/title" = Some (String title)
       && Ldb.value page "block/name" = Some (String name))
  in
  check_page "11111111-1111-1111-1111-111111111111" "01.01.2024" "01.01.2024";
  check_page "22222222-2222-2222-2222-222222222222" "02.01.2024" "02.01.2024";
  check_page "33333333-3333-3333-3333-333333333333" "02.01.2024" "02.01.2024";
  let uuid page = Option.bind page (fun e -> Ldb.uuid_value e "block/uuid") in
  check "ordinary name resolves to the ordinary page after a journal rename"
    (uuid (Ldb.get_page db (String "02.01.2024"))
     = Some "33333333-3333-3333-3333-333333333333");
  check "exact title import targets the ordinary page, not the older journal"
    (uuid (Ldb.get_case_page db (String "02.01.2024"))
     = Some "33333333-3333-3333-3333-333333333333");
  check "the journal remains addressable by its day"
    (uuid (Ldb.get_journal_page_by_day db 20240102)
     = Some "22222222-2222-2222-2222-222222222222");
  if minor < 39 then
    check "missing journal created-at is backfilled from updated-at"
    (Option.bind (Ldb.get_journal_page_by_day db 20240101)
        (fun journal -> Ldb.value journal "block/created-at")
     = Some (Int64 1704100000000L));
  check "migration is idempotent" (Db_migrate.migrate conn = None)

let test_perf_tx_ops_direct_parity () =
  let conn = Db_test_util.create_conn () in
  let db = db_of conn in
  let sample_uuid = "6c353967-f79b-4785-b804-a39b81d72461" in
  let items =
    [ Wire.Array [ Wire.Keyword "db/add"; Wire.Int 42; Wire.Keyword "block/title"; Wire.String "hello \"world\"\nline2" ]
    ; Wire.Array [ Wire.Keyword "db/add"; Wire.Int (-1); Wire.Keyword "block/uuid"; Wire.Uuid sample_uuid ]
    ; Wire.Array [ Wire.Keyword "db/add"; Wire.String "tmp-a"; Wire.Keyword "block/created-at"; Wire.Date_ms 1704100000000L ]
    ; Wire.Array [ Wire.Keyword "db/add"; Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid sample_uuid ]; Wire.Keyword "block/order"; Wire.String "a0" ]
    ; Wire.Array [ Wire.Keyword "db/add"; Wire.Keyword "logseq.class/Page"; Wire.Keyword "block/title"; Wire.String "Page" ]
    ; Wire.Array [ Wire.Keyword "db/add"; Wire.Int 42; Wire.Keyword "block/parent"; Wire.Array [ Wire.Keyword "db/id"; Wire.Int (-1) ] ]
    ; Wire.Array [ Wire.Keyword "db/add"; Wire.Int 42; Wire.Keyword "block/meta"; Wire.Array [ Wire.Int 1; Wire.Bool true; Wire.Float 1.5 ] ]
    ; Wire.Array [ Wire.Keyword "db/retract"; Wire.Int 42; Wire.Keyword "block/title"; Wire.String "old" ]
    ; Wire.Array [ Wire.Keyword "db/retract"; Wire.Int 42; Wire.Keyword "block/title" ]
    ; Wire.Array [ Wire.Keyword "db/retractAttribute"; Wire.Int 42; Wire.Keyword "block/title" ]
    ; Wire.Array [ Wire.Keyword "db/retractEntity"; Wire.Int 42 ]
    ; Wire.Array [ Wire.Keyword "db.fn/retractEntity"; Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid sample_uuid ] ]
    ; Wire.Array [ Wire.Keyword "db/cas"; Wire.Int 42; Wire.Keyword "block/title"; Wire.Nil; Wire.String "fresh" ]
    ; Wire.Array [ Wire.Keyword "db/cas"; Wire.Int 42; Wire.Keyword "block/title"; Wire.String "fresh"; Wire.String "next" ] ]
  in
  let before_fallbacks = Atomic.get Db_transact.edn_fallback_calls in
  List.iteri
    (fun i item ->
       let direct = Db_transact.tx_ops_of_tx_data db [ item ] in
       let via_edn = Datascript.parse_tx_data_string (Db_transact.tx_edn [ item ]) in
       check (Printf.sprintf "direct tx_op parity #%d" i) (direct = via_edn))
    items;
  check "zero EDN fallback on standard vector tx ops"
    (Atomic.get Db_transact.edn_fallback_calls = before_fallbacks);
  let checksum = ref (Db_sync_checksum.recompute_checksum (db_of conn)) in
  let page_uuid = "11111111-1111-4111-8111-111111111111" in
  let before_batch_fallbacks = Atomic.get Db_transact.edn_fallback_calls in
  let now = Wire.Int64 1704100000000L in
  let orders =
    let rec gen n prev acc =
      if n <= 0 then List.rev acc
      else
        let next = Db_order.generate_key_between prev None in
        gen (n - 1) (Some next) (next :: acc)
    in
    gen 40 None []
  in
  let batch_items =
    Wire.Map
      [ Wire.Keyword "db/id", Wire.Int (-1)
      ; Wire.Keyword "block/uuid", Wire.Uuid page_uuid
      ; Wire.Keyword "block/title", Wire.String "Perf Batch Page"
      ; Wire.Keyword "block/name", Wire.String "perf batch page"
      ; Wire.Keyword "block/created-at", now
      ; Wire.Keyword "block/updated-at", now
      ; Wire.Keyword "block/tags", Wire.Set [ Wire.Keyword "logseq.class/Page" ] ]
    :: List.mapi
         (fun i ord ->
           let u = Printf.sprintf "22222222-2222-4222-8222-%012d" (i + 1) in
           Wire.Map
             [ Wire.Keyword "db/id", Wire.Int (-(i + 2))
             ; Wire.Keyword "block/uuid", Wire.Uuid u
             ; Wire.Keyword "block/title", Wire.String (Printf.sprintf "Block %03d" i)
             ; Wire.Keyword "block/page", Wire.Int (-1)
             ; Wire.Keyword "block/parent", Wire.Int (-1)
             ; Wire.Keyword "block/created-at", now
             ; Wire.Keyword "block/updated-at", now
             ; Wire.Keyword "block/order", Wire.String ord ])
         orders
  in
  let report =
    Option.get
      (Db_transact.batch_transact_with_temp_conn conn [] (fun temp_conn ->
           ignore (Db_transact.transact temp_conn batch_items [])))
  in
  checksum :=
    Db_sync_checksum.update_checksum !checksum
      ~db_before:report.db_before ~db_after:report.db_after
      ~tx_data:report.tx_data;
  check "batch_transact_with_temp_conn uses zero EDN fallback"
    (Atomic.get Db_transact.edn_fallback_calls = before_batch_fallbacks);
  check "incremental sync checksum matches full recompute after batch tx"
    (!checksum = Db_sync_checksum.recompute_checksum report.db_after)

let test_perf_zero_q_string_hot_paths () =
  let conn = Db_test_util.create_conn () in
  let mk_uuid prefix i = Printf.sprintf "%s-4000-8000-%012d" prefix i in
  let class_entity title u =
    Entity
      { db_id = None
      ; attrs =
          [ "block/tags", One_value (Ref_to (Ident "logseq.class/Tag"))
          ; "block/title", One_value (String title)
          ; "block/name", One_value (String (Ldb.page_name_sanity_lc title))
          ; "block/uuid", One_value (Uuid u) ] }
  in
  ignore
    (Datascript.transact_conn conn
       [ class_entity "PerfClassRoot" (mk_uuid "aaaa0000-0001" 1)
       ; class_entity "PerfClassMid" (mk_uuid "aaaa0000-0001" 2)
       ; class_entity "PerfClassLeaf" (mk_uuid "aaaa0000-0001" 3) ]);
  let db = db_of conn in
  let root_c = Option.get (Ldb.get_page db (String "perfclassroot")) in
  let mid_c = Option.get (Ldb.get_page db (String "perfclassmid")) in
  let leaf_c = Option.get (Ldb.get_page db (String "perfclassleaf")) in
  let p1_u = mk_uuid "bbbb0000-0001" 1
  and p2_u = mk_uuid "bbbb0000-0001" 2
  and p3_u = mk_uuid "bbbb0000-0001" 3 in
  ignore
    (Datascript.transact_conn conn
       ([ Add (Entity_id mid_c.id, "logseq.property.class/extends", Ref root_c.id)
        ; Add (Entity_id leaf_c.id, "logseq.property.class/extends", Ref mid_c.id)
        ; Entity
            { db_id = Some (Temp_id "p1")
            ; attrs =
                [ "block/uuid", One_value (Uuid p1_u)
                ; "block/title", One_value (String "AliasPage1")
                ; "block/name", One_value (String "aliaspage1")
                ; "block/tags", One_value (Ref_to (Ident "logseq.class/Page")) ] }
        ; Entity
            { db_id = Some (Temp_id "p2")
            ; attrs =
                [ "block/uuid", One_value (Uuid p2_u)
                ; "block/title", One_value (String "AliasPage2")
                ; "block/name", One_value (String "aliaspage2")
                ; "block/tags", One_value (Ref_to (Ident "logseq.class/Page"))
                ; "block/alias", One_value (Ref_to (Temp_id "p1")) ] }
        ; Entity
            { db_id = Some (Temp_id "p3")
            ; attrs =
                [ "block/uuid", One_value (Uuid p3_u)
                ; "block/title", One_value (String "AliasPage3")
                ; "block/name", One_value (String "aliaspage3")
                ; "block/tags", One_value (Ref_to (Ident "logseq.class/Page")) ] }
        ; Add (Temp_id "p1", "block/alias", Ref_to (Temp_id "p3")) ]
        @ List.init 25 (fun i ->
              Entity
                { db_id = None
                ; attrs =
                    [ "block/uuid", One_value (Uuid (mk_uuid "cccc0000-0001" (i + 1)))
                    ; "block/title", One_value (String (Printf.sprintf "Recycled %02d" i))
                    ; "logseq.property/deleted-at", One_value (Int64 (Int64.of_int (1000 + i))) ] })));
  let db = db_of conn in
  let p1 = Option.get (ent_uuid db p1_u) in
  let p2 = Option.get (ent_uuid db p2_u) in
  let p3 = Option.get (ent_uuid db p3_u) in
  let q_before = Atomic.get Ds_timed.q_string_calls in
  let aliases = List.sort compare (Db_reference.get_block_alias db p1.id) in
  check "get_block_alias bidirectional parity"
    (aliases = List.sort compare [ p2.id; p3.id ]);
  let children = List.sort compare (Db_class.get_structured_children db root_c.id) in
  check "get_structured_children transitive parity"
    (children = List.sort compare [ mid_c.id; leaf_c.id ]);
  let rep =
    Datascript.transact_conn conn
      [ Add (Entity_id p1.id, "block/title", String "AliasPage1 Updated")
      ; Add (Entity_id p1.id, "block/tags", Ref leaf_c.id) ]
  in
  let keys = Render_affected_keys.affected_keys rep in
  check "render_affected_keys produces non-empty keys" (keys <> []);
  let _, recycle_wire =
    Render_resource.render_recycle_roots (db_of conn) Wire.Nil ()
  in
  (match recycle_wire with
   | Wire.Array xs -> check "render_recycle_roots returns 25 items" (List.length xs = 25)
   | _ -> check "render_recycle_roots returns array" false);
  check "zero Ds_timed.q_string calls across alias/class/affected-keys/recycle hot paths"
    (Atomic.get Ds_timed.q_string_calls = q_before)

let test_perf_sort_and_direct_children_parity () =
  let conn = Db_test_util.create_conn () in
  let page_u = "dddd0000-0001-4000-8000-000000000001" in
  let page_rep =
    Datascript.transact_conn conn
      [ Entity
          { db_id = Some (Temp_id "pg")
          ; attrs =
              [ "block/uuid", One_value (Uuid page_u)
              ; "block/title", One_value (String "Sort Perf Page")
              ; "block/name", One_value (String "sort perf page")
              ; "block/tags", One_value (Ref_to (Ident "logseq.class/Page")) ] } ]
  in
  let page_id =
    (Option.get (ent_uuid page_rep.db_after page_u)).id
  in
  let n_regular = 150 in
  let regular_ops =
    List.init n_regular (fun i ->
        let rank = (i * 37) mod n_regular in
        let u = Printf.sprintf "eeee0000-0001-4000-8000-%012d" (rank + 1) in
        Entity
          { db_id = None
          ; attrs =
              [ "block/uuid", One_value (Uuid u)
              ; "block/title", One_value (String (Printf.sprintf "Item %03d" rank))
              ; "block/page", One_value (Ref page_id)
              ; "block/parent", One_value (Ref page_id)
              ; "block/order", One_value (String (Printf.sprintf "k%03d" rank)) ] })
  in
  let prop_ops =
    List.init 30 (fun i ->
        let u = Printf.sprintf "ffff0000-0001-4000-8000-%012d" (i + 1) in
        Entity
          { db_id = None
          ; attrs =
              [ "block/uuid", One_value (Uuid u)
              ; "block/title", One_value (String (Printf.sprintf "Prop %02d" i))
              ; "block/page", One_value (Ref page_id)
              ; "block/parent", One_value (Ref page_id)
              ; "block/order", One_value (String (Printf.sprintf "p%02d" i))
              ; "logseq.property/created-from-property", One_value (Ref page_id) ] })
  in
  ignore (Datascript.transact_conn conn (regular_ops @ prop_ops));
  let db = db_of conn in
  let children = Endpoint_block.direct_child_blocks db page_id () in
  check "direct_child_blocks excludes property blocks"
    (List.length children = n_regular);
  let orders =
    List.filter_map (fun e -> Ldb.string_value e "block/order") children
  in
  let expected_orders = List.init n_regular (fun i -> Printf.sprintf "k%03d" i) in
  check "direct_child_blocks preserves exact sort_by_order"
    (orders = expected_orders);
  let rev_children =
    Endpoint_block.direct_child_blocks db page_id ~reverse:true ()
  in
  check "direct_child_blocks reverse matches List.rev"
    (List.map (fun (e : entity) -> e.id) rev_children
     = List.rev (List.map (fun (e : entity) -> e.id) children))

let perf_regression_cases =
  [ Alcotest.test_case "tx-ops-direct-parity-and-sync-checksum" `Quick
      test_perf_tx_ops_direct_parity
  ; Alcotest.test_case "zero-q-string-hot-paths" `Quick
      test_perf_zero_q_string_hot_paths
  ; Alcotest.test_case "sort-and-direct-children-parity" `Quick
      test_perf_sort_and_direct_children_parity ]

let () =
  if Graph_corpus.write_graph_cli Sys.argv then ()
  else
    Alcotest.run "db-worker"
    [ "connection-lifetime", connection_lifetime_cases
    ; "perf-regression", perf_regression_cases
    ; "db_test", db_test_cases
    ; "endpoint", endpoint_cases
    ; "common", Test_db_common_native.cases
    ; "frontend", Test_db_frontend_native.cases
    ; "outliner", Test_outliner_native.cases
    ; "outliner-op", Test_outliner_native.op_cases
    ; "outliner-page", Test_outliner_native.page_cases
    ; "outliner-core", Test_outliner_native.core_cases
    ; "outliner-copy-paste", Test_outliner_native.copy_paste_cases
    ; "outliner-cut-paste-prop", Test_outliner_native.cut_paste_cases
    ; "outliner-cut-paste-undo", Test_outliner_native.cut_paste_undo_cases
    ; "outliner-page-updated-at", Test_outliner_native.page_updated_at_cases
    ; "outliner-op-construct", Test_outliner_native.op_construct_cases
    ; "outliner-move-undo", Test_outliner_native.move_undo_cases
    ; "outliner-pipeline", Test_outliner_native.pipeline_cases
    ; "outliner-tree", Test_outliner_native.tree_cases
    ; "outliner-property", Test_outliner_native.property_cases
    ; "handler-block", Test_handler_native.block_cases
    ; "handler-comments", Test_handler_native.comments_cases
    ; "handler-property", Test_handler_native.property_cases
    ; "handler-transaction", Test_handler_native.transaction_cases
    ; "undo-redo", Test_undo_redo_native.cases
    ; "db-listener", Test_db_listener_native.cases
    ; "render-delta", Test_render_delta_native.cases
    ; "misc-migrate", Test_misc_native.migrate_cases
    ; "misc-plain-value", Test_misc_native.plain_value_cases
    ; "misc-commands", Test_misc_native.commands_cases
    ; "misc-publish", Test_misc_native.publish_cases
    ; "misc-state", Test_misc_native.state_cases
    ; "misc-worker-util", Test_misc_native.worker_util_cases
    ; "render-resource", Test_render_resource_native.cases
    ; "render-affected-keys", Test_render_affected_keys_native.cases
    ; "master-migrations",
      [ Alcotest.test_case "migrate-65-35-removes-file-graph-attributes" `Quick test_migrate_65_35_removes_file_graph_attributes
      ; Alcotest.test_case "migrate-repairs-journals" `Quick (test_migrate_repairs_journals ~minor:36)
      ; Alcotest.test_case "repair stale journal names from 65.39" `Quick (test_migrate_repairs_journals ~minor:39) ]
    ; "db-worker", Test_db_worker_native.cases
    ; "platform", Test_platform_native.cases
    ; "search-benchmark", Test_search_benchmark_native.cases
    ; "shared-service", Test_shared_service_native.cases
    ; "node-sync", Test_node_sync_native.cases
    ; "pipeline", Test_pipeline_native.cases
    ; "query-dsl", Test_query_dsl_native.cases
    ; "markdown-mirror", Test_markdown_mirror_native.cases
    ; "db-core", Test_db_core_native.cases
    ; "gp-exporter", Test_gp_exporter_native.cases
    ; "gp-extract", Test_gp_extract_native.cases
    ; "gp-mldoc", Test_gp_mldoc_native.cases
    ; "gp-text", Test_gp_text_native.cases
    ; "gp-block", Test_gp_block_native.cases
    ; "gp-property", Test_gp_property_native.cases ]
