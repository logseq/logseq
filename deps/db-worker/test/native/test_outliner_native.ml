(* 1:1 OCaml translation of the cljs tests that exercise the ported
   outliner modules:

   - deps/outliner/test/logseq/outliner/validate_test.cljs — the four
     validate-unique-by-name-and-tags deftests plus
     new-graph-should-be-valid (the remaining validate deftests are
     covered in test_db_native.ml's endpoint group).
   - deps/outliner/test/logseq/outliner/recycle_test.cljs — all 14
     deftests (the three apply-ops cases run via Outliner_op.apply_ops).
   - deps/outliner/test/logseq/outliner/op_test.cljs — all 8 deftests.
   - deps/outliner/test/logseq/outliner/pipeline_test.cljs — all 4
     deftests (including the db-rebuild-block-refs-fn bulk-pass
     variant).
   - deps/outliner/test/logseq/outliner/tree_test.cljs —
     blocks->vec-tree-data-preserves-caller-field-policy (both the
     default and :keep-block-tx-id? variants).
   - deps/outliner/test/logseq/outliner/property_test.cljs — the 9
     deftests not covered by test_db_native.ml's endpoint group.
   - deps/outliner/test/logseq/outliner/validate_test.cljs —
     new-graph-should-be-valid.

   Divergence note: cljs validation throws ex-info whose message is
   "Duplicate property|class|page"; the OCaml port raises
   Outliner_validate.Notification with message "Another property/tag/page
   named ...". Assertions are on the exception type and :i18n-key, which
   match cljs (:property.validation/duplicate etc.). *)

open Datascript
open Test_shared
open Db_test_util

(* ---------- helpers ---------- *)

let now () = Time.epoch_ms_to_float (Time.now ())

let entity_by_uuid conn uuid =
  Datascript.entity (db_of conn) (Lookup_ref ("block/uuid", Uuid uuid))

(* cljs test-helper/entity-by-uuid *)
let entity_by_uuid_exn conn uuid = Option.get (entity_by_uuid conn uuid)

(* cljs throws ex-info; OCaml raises Notification <wire payload>.
   Assert the exception type and :i18n-key (which match cljs). *)
let expect_notification name ~i18n_key (f : unit -> unit) : unit =
  match f () with
  | () -> check name false
  | exception Outliner_validate.Notification w ->
      (* cljs ex-data shape: {:type :notification :payload {:i18n-key ...}} *)
      let key =
        match Wire.get "payload" w with
        | Some p -> Wire.get "i18n-key" p
        | None -> None
      in
      check name (key = Some (Wire.Keyword i18n_key))
  | exception _ -> check name false

let ent_title (e : entity) : string option = Ldb.string_value e "block/title"

let find_page conn title = find_page_by_title (db_of conn) title

(* ---------- validate_test.cljs ---------- *)

(* cljs (outliner-validate/validate-unique-by-name-and-tags @conn title
   entity) — the OCaml port takes the entity option and an extra tag to
   conj; the cljs calls pass no extra tag. *)
let validate db new_title (entity : entity option) : unit =
  Outliner_validate.validate_unique_by_name_and_tags db new_title entity None

(* (deftest validate-block-title-unique-for-properties ...) *)
let test_validate_block_title_unique_for_properties () =
  let conn =
    create_conn_with_blocks
      ~properties:
        [ "color", { default_property with p_type = "default" };
          "color2", { default_property with p_type = "default" } ]
      ()
  in
  let db = db_of conn in
  let bg_title =
    Ldb.string_value
      (Option.get (Datascript.entity db (Ident "logseq.property/background-color")))
      "block/title"
  in
  (* "Allow user property to have same name as built-in property" *)
  validate db bg_title (Datascript.entity db (Ident "user.property/color"));
  check "validate-block-title-unique-for-properties built-in allowed" true;
  (* "Disallow duplicate user property" *)
  expect_notification "validate-block-title-unique-for-properties duplicate"
    ~i18n_key:"property.validation/duplicate"
    (fun () ->
      validate db (Some "color")
        (Datascript.entity db (Ident "user.property/color2")))

(* (deftest validate-block-title-unique-for-tags ...) *)
let test_validate_block_title_unique_for_tags () =
  let conn =
    create_conn_with_blocks
      ~classes:
        [ "Class1", default_class;
          "Class2",
          { default_class with c_extends = [ "logseq.class/Task" ] } ]
      ()
  in
  let db = db_of conn in
  (* "Disallow duplicate class names, regardless of extends" *)
  expect_notification "validate-block-title-unique-for-tags dup"
    ~i18n_key:"class.validation/duplicate"
    (fun () ->
      validate db (Some "Class1")
        (Datascript.entity db (Ident "user.class/Class2")));
  (* "Disallow duplicate class names even if it's built-in" *)
  expect_notification "validate-block-title-unique-for-tags built-in"
    ~i18n_key:"class.validation/duplicate"
    (fun () ->
      validate db (Some "Card")
        (Datascript.entity db (Ident "user.class/Class1")));
  (* "Allow a class to use a case variant of another class name" *)
  validate db (Some "class1")
    (Datascript.entity db (Ident "user.class/Class2"));
  check "validate-block-title-unique-for-tags case variant" true

(* (deftest validate-block-title-unique-for-namespaced-pages ...) *)
let test_validate_block_title_unique_for_namespaced_pages () =
  let library_uuid = "d246c71a-3e71-42f0-928f-afe607ee5ce0" in
  let n1_uuid = "3aa1e950-5a9b-4efc-81d4-b6d89a504591" in
  let parent_ref uuid = Vec [ Kw "block/uuid"; Uuid uuid ] in
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page =
              { default_page with
                pg_title = Some "Library"; pg_uuid = Some library_uuid;
                pg_extra = [ "logseq.property/built-in?", Bool true ] };
            blocks = [] };
          { page =
              { default_page with
                pg_title = Some "n1"; pg_uuid = Some n1_uuid;
                pg_extra = [ "block/parent", parent_ref library_uuid ] };
            blocks = [] };
          { page =
              { default_page with
                pg_title = Some "n2";
                pg_extra = [ "block/parent", parent_ref n1_uuid ] };
            blocks = [] };
          { page =
              { default_page with
                pg_title = Some "n3";
                pg_extra = [ "block/parent", parent_ref n1_uuid ] };
            blocks = [] };
          { page =
              { default_page with
                pg_title = Some "other";
                pg_extra = [ "block/parent", parent_ref library_uuid ] };
            blocks = [] };
          { page = { default_page with pg_title = Some "Foo" };
            blocks = [] } ]
      ()
  in
  let db = db_of conn in
  (* "Disallow duplicate namespace child" *)
  expect_notification "validate-block-title-unique-for-namespaced dup"
    ~i18n_key:"page.validation/duplicate-name"
    (fun () -> validate db (Some "n2") (find_page conn "n3"));
  (* "Allow namespace child if unique" *)
  validate db (Some "n4") (find_page conn "n3");
  check "validate-block-title-unique-for-namespaced unique" true;
  (* "Disallow renaming a namespace child to a case variant of a sibling" *)
  expect_notification "validate-block-title-unique-for-namespaced case dup"
    ~i18n_key:"page.validation/duplicate-name"
    (fun () -> validate db (Some "N2") (find_page conn "n3"));
  (* "Allow a namespace child to share a case-insensitive name with a
     different-parent page" *)
  validate db (Some "Other") (find_page conn "n3");
  check "validate-block-title-unique-for-namespaced other parent" true;
  (* "Allow a namespace child to share a case-insensitive name with a
     top-level page" *)
  validate db (Some "foo") (find_page conn "n3");
  check "validate-block-title-unique-for-namespaced top-level" true;
  (* "Allow a top-level page to share a case-insensitive name with a
     namespaced page" *)
  validate db (Some "N2") (find_page conn "Foo");
  check "validate-block-title-unique-for-namespaced ns from top" true

(* (deftest validate-block-title-unique-for-pages ...) *)
let test_validate_block_title_unique_for_pages () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [] };
          { page = { default_page with pg_title = Some "another page" };
            blocks = [] };
          { page = { default_page with pg_title = Some "Foo" };
            blocks = [] };
          { page =
              { default_page with
                pg_title = Some "Apple"; pg_tags = [ "Company" ] };
            blocks = [] };
          { page =
              { default_page with
                pg_title = Some "Another Company"; pg_tags = [ "Company" ] };
            blocks = [] };
          { page =
              { default_page with
                pg_title = Some "Banana"; pg_tags = [ "Fruit" ] };
            blocks = [] } ]
      ()
  in
  let db = db_of conn in
  (* "Disallow duplicate page with tag" *)
  expect_notification "validate-block-title-unique-for-pages tagged dup"
    ~i18n_key:"page.validation/duplicate"
    (fun () -> validate db (Some "Apple") (find_page conn "Another Company"));
  (* "Allow page with same name for different tag" *)
  validate db (Some "Apple") (find_page conn "Banana");
  check "validate-block-title-unique-for-pages other tag" true;
  (* "Disallow duplicate page without tag" — common tags are just Page,
     so cljs throws the duplicate-name payload *)
  expect_notification "validate-block-title-unique-for-pages untagged dup"
    ~i18n_key:"page.validation/duplicate-name"
    (fun () -> validate db (Some "page1") (find_page conn "another page"));
  (* "Allow class to have same name as a page" *)
  validate db (Some "Apple") (find_page conn "Fruit");
  check "validate-block-title-unique-for-pages class entity" true;
  (* "Disallow renaming to a case variant of another top-level page" —
     cljs asserts ex-message "Duplicate page", :i18n-key
     :page.validation/duplicate-name and :message
     "Another page named \"foo\" already exists." *)
  (match
     (try
        validate db (Some "foo") (find_page conn "another page");
        `no_exn
       with Outliner_validate.Notification w -> `notif w)
   with
   | `no_exn ->
       check "validate-block-title-unique-for-pages case dup threw" false
   | `notif w ->
       let payload = Wire.get "payload" w in
       let key =
         match payload with
         | Some p -> Wire.get "i18n-key" p
         | None -> None
       in
       check "validate-block-title-unique-for-pages case dup key"
         (key = Some (Wire.Keyword "page.validation/duplicate-name"));
       let msg =
         match payload with
         | Some p -> (
             match Wire.get "message" p with
             | Some (Wire.String s) -> Some s
             | _ -> None)
         | None -> None
       in
       check "validate-block-title-unique-for-pages case dup msg"
         (msg = Some "Another page named \"foo\" already exists."));
  (* "Allow renaming a page to a case variant of its own title" *)
  validate db (Some "PAGE1") (find_page conn "page1");
  check "validate-block-title-unique-for-pages own case" true;
  (* "Disallow renaming to a case variant of another page with the same
     tag" *)
  expect_notification "validate-block-title-unique-for-pages case tagged dup"
    ~i18n_key:"page.validation/duplicate"
    (fun () ->
      validate db (Some "apple") (find_page conn "Another Company"));
  (* "Allow a case variant of the same name for a different tag" *)
  validate db (Some "apple") (find_page conn "Banana");
  check "validate-block-title-unique-for-pages case other tag" true

let test_validate_title_character_boundaries () =
  expect_notification "validate-page-title rejects ordinary slash"
    ~i18n_key:"page.validation/name-no-slash"
    (fun () -> Outliner_validate.validate_page_title_characters "foo/bar");
  Outliner_validate.validate_page_title_characters "2024/01/02";
  check "validate-page-title allows journal slash" true;
  expect_notification "validate-page-title rejects hash"
    ~i18n_key:"page.validation/name-no-hash"
    (fun () -> Outliner_validate.validate_page_title_characters "foo#bar");
  List.iter
    (fun title ->
      expect_notification
        ("validate-property-title rejects " ^ title)
        ~i18n_key:"property.validation/invalid-name"
        (fun () -> Outliner_validate.validate_property_title title))
    [ "#property"; "[[property" ];
  Outliner_validate.validate_property_title "property";
  Outliner_validate.validate_property_title "[";
  check "validate-property-title allows plain and single-bracket names" true

(* (deftest validate-block-title-unique-checks-all-candidates ...) *)
let test_validate_block_title_unique_checks_all_candidates () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page =
              { default_page with
                pg_title = Some "Foo"; pg_tags = [ "Company" ] };
            blocks = [] };
          { page =
              { default_page with
                pg_title = Some "foo"; pg_tags = [ "Fruit" ] };
            blocks = [] };
          { page =
              { default_page with
                pg_title = Some "Bar"; pg_tags = [ "Fruit" ] };
            blocks = [] } ]
      ()
  in
  let db = db_of conn in
  (* "Disallow rename when any candidate collides, even if an exempt
     candidate is checked first" *)
  expect_notification "validate-block-title-unique-checks-all-candidates"
    ~i18n_key:"page.validation/duplicate"
    (fun () -> validate db (Some "FOO") (find_page conn "Bar"))

(* ---------- deps/outliner/test/logseq/outliner/recycle_test.cljs ---------- *)

(* cljs (recycle-page db) *)
let recycle_page_of db = Outliner_recycle.recycle_page db

(* cljs (ldb/transact! conn tx {:outliner-op op}) *)
let ldb_transact conn ~outliner_op tx =
  ignore
    (Db_tx.transact ~tx_meta:[ "outliner-op", Keyword outliner_op ] conn tx)

let retract_recycle_page conn =
  match recycle_page_of (db_of conn) with
  | Some page ->
      ignore
        (Datascript.transact_conn conn
           [ RetractEntity (Entity_id page.id) ])
  | None -> ()

let untag_recycle_page conn =
  match recycle_page_of (db_of conn) with
  | Some page ->
      let tag = ident_ent_exn (db_of conn) "logseq.class/Page" in
      ignore
        (Datascript.transact_conn conn
           [ Retract (Entity_id page.id, "block/tags", Some (Ref tag.id)) ])
  | None -> ()

(* cljs assert-page-recycled-under-tagged-recycle *)
let assert_page_recycled_under_tagged_recycle ~name db page_id =
  let page = Option.get (Datascript.entity db (Entity_id page_id)) in
  check (name ^ " recycle exists") (Option.is_some (recycle_page_of db));
  let recycle = Option.get (recycle_page_of db) in
  check (name ^ " recycle is page") (Ldb.is_page recycle);
  check (name ^ " recycle tagged Page")
    (List.exists
       (fun (t : entity) -> t.id = (ident_ent_exn db "logseq.class/Page").id)
       (Ldb.ref_ents recycle "block/tags"));
  check (name ^ " page recycled") (Outliner_recycle.recycled page);
  check (name ^ " page parent is recycle")
    (match Ldb.ref_ent page "block/parent" with
     | Some p -> p.id = recycle.id
     | None -> false)

(* (deftest recycle-page-creates-page-tagged-recycle-when-missing ...) *)
let test_recycle_page_creates_page_tagged_recycle_when_missing () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [] } ]
      ()
  in
  let page = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let page_id = page.id in
  retract_recycle_page conn;
  check "recycle-page-creates-page-tagged-recycle-when-missing missing"
    (recycle_page_of (db_of conn) = None);
  ldb_transact conn ~outliner_op:"delete-page"
    (Outliner_recycle.recycle_page_tx_data (db_of conn) page ());
  assert_page_recycled_under_tagged_recycle
    ~name:"recycle-page-creates-page-tagged-recycle-when-missing"
    (db_of conn) page_id

(* (deftest recycle-page-repairs-untagged-recycle ...) *)
let test_recycle_page_repairs_untagged_recycle () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [] } ]
      ()
  in
  let page = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let page_id = page.id in
  let recycle = Option.get (recycle_page_of (db_of conn)) in
  untag_recycle_page conn;
  check "recycle-page-repairs-untagged-recycle exists"
    (Option.is_some (recycle_page_of (db_of conn)));
  check "recycle-page-repairs-untagged-recycle untagged"
    (not
       (Ldb.is_page
          (Option.get
             (Datascript.entity (db_of conn) (Entity_id recycle.id)))));
  ldb_transact conn ~outliner_op:"delete-page"
    (Outliner_recycle.recycle_page_tx_data (db_of conn) page ());
  assert_page_recycled_under_tagged_recycle
    ~name:"recycle-page-repairs-untagged-recycle" (db_of conn) page_id;
  check "recycle-page-repairs-untagged-recycle same entity"
    ((Option.get (recycle_page_of (db_of conn))).id = recycle.id)

(* (deftest restore-recycled-page-removes-recycle-parent ...) *)
let test_restore_recycled_page_removes_recycle_parent () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [ { default_block with b_title = Some "b1" } ] } ]
      ()
  in
  let page = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  ignore (Outliner_recycle.recycle_page_tx_data (db_of conn) page ());
  ldb_transact conn ~outliner_op:"delete-page"
    (Outliner_recycle.recycle_page_tx_data (db_of conn) page ());
  ignore (Outliner_recycle.restore conn (uuid_of page));
  let page' = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  check "restore-recycled-page-removes-recycle-parent parent"
    (Ldb.ref_ent page' "block/parent" = None);
  check "restore-recycled-page-removes-recycle-parent deleted-at"
    (Ldb.value page' "logseq.property/deleted-at" = None);
  check "restore-recycled-page-removes-recycle-parent original-parent"
    (Ldb.value page' "logseq.property.recycle/original-parent" = None)

(* (deftest permanently-delete-recycled-page-removes-page-and-descendants ...) *)
let test_permanently_delete_recycled_page_removes_page_and_descendants () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [ { default_block with b_title = Some "b1" } ] } ]
      ()
  in
  let page = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let block = Option.get (find_block_by_content (db_of conn) "b1") in
  let page_uuid = uuid_of page in
  let block_uuid = uuid_of block in
  ldb_transact conn ~outliner_op:"delete-page"
    (Outliner_recycle.recycle_page_tx_data (db_of conn) page ());
  check "permanently-delete-recycled-page-removes-page-and-descendants recycled"
    (Outliner_recycle.recycled (entity_by_uuid_exn conn page_uuid));
  check "permanently-delete-recycled-page-removes-page-and-descendants delete"
    (Outliner_recycle.permanently_delete conn page_uuid);
  check "permanently-delete-recycled-page-removes-page-and-descendants page"
    (entity_by_uuid conn page_uuid = None);
  check "permanently-delete-recycled-page-removes-page-and-descendants block"
    (entity_by_uuid conn block_uuid = None)

(* (deftest permanently-delete-recycled-page-removes-blocks-parented-by-page ...) *)
let test_permanently_delete_recycled_page_removes_blocks_parented_by_page () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [] };
          { page = { default_page with pg_title = Some "page2" };
            blocks = [] } ]
      ()
  in
  let page1 = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let page2 = Option.get (Ldb.get_page (db_of conn) (String "page2")) in
  let block_uuid = gen_uuid () in
  let n = int_of_float (now ()) in
  ignore
    (Datascript.transact_conn conn
       [ Entity
           { db_id = None
           ; attrs =
               [ "block/uuid", One_value (Uuid block_uuid)
               ; "block/title", One_value (String "parented by page1")
               ; "block/created-at", One_value (Int64 (Int64.of_int n))
               ; "block/updated-at", One_value (Int64 (Int64.of_int n))
               ; "block/parent", One_value (Ref page1.id)
               ; "block/page", One_value (Ref page2.id)
               ; "block/order", One_value (String "a0") ] } ]);
  ldb_transact conn ~outliner_op:"delete-page"
    (Outliner_recycle.recycle_page_tx_data (db_of conn) page1 ());
  check "permanently-delete-recycled-page-removes-blocks-parented-by-page recycled"
    (Outliner_recycle.recycled
       (Option.get (Datascript.entity (db_of conn) (Entity_id page1.id))));
  check "permanently-delete-recycled-page-removes-blocks-parented-by-page delete"
    (Outliner_recycle.permanently_delete conn (uuid_of page1));
  check "permanently-delete-recycled-page-removes-blocks-parented-by-page block"
    (entity_by_uuid conn block_uuid = None)

(* (deftest permanently-delete-recycled-converted-page-removes-property-value-blocks ...) *)
let test_permanently_delete_recycled_converted_page_removes_property_value_blocks
    () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "outer" };
            blocks =
              [ { default_block with
                    b_title = Some "target";
                    b_properties = [ "default", Str "value" ] } ] } ]
      ()
  in
  let db = db_of conn in
  let target = Option.get (find_block_by_content db "target") in
  let target_id = target.id in
  let target_uuid = uuid_of target in
  let value_id =
    List.find_map
      (function Result_value (Int64 i) -> Datascript.Util.int64_to_int i | _ -> None)
      (List.concat
         (Datascript.q_string
            ~inputs:[ Arg_scalar (Result_value (Int64 (Int64.of_int target_id))) ] db
            "[:find [?value ...] :in $ ?target :where \
             [?value :block/parent ?target] \
             [?value :logseq.property/created-from-property]]"))
  in
  let page_class = ident_ent_exn db "logseq.class/Page" in
  ignore
    (Datascript.transact_conn conn
       [ Retract (Entity_id target_id, "block/page", None)
       ; Add (Entity_id target_id, "block/name", String "target")
       ; Add (Entity_id target_id, "block/tags", Ref page_class.id) ]);
  let page =
    Option.get (Datascript.entity (db_of conn) (Entity_id target_id))
  in
  ldb_transact conn ~outliner_op:"delete-page"
    (Outliner_recycle.recycle_page_tx_data (db_of conn) page ());
  check
    "permanently-delete-recycled-converted-page-removes-property-value-blocks delete"
    (Outliner_recycle.permanently_delete conn target_uuid);
  check
    "permanently-delete-recycled-converted-page-removes-property-value-blocks target"
    (Datascript.entity (db_of conn) (Entity_id target_id) = None);
  check
    "permanently-delete-recycled-converted-page-removes-property-value-blocks value"
    (match value_id with
     | Some vid -> Datascript.entity (db_of conn) (Entity_id vid) = None
     | None -> true)

(* (deftest gc-recycled-converted-page-removes-property-value-blocks ...) *)
let test_gc_recycled_converted_page_removes_property_value_blocks () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "outer" };
            blocks =
              [ { default_block with
                    b_title = Some "target";
                    b_properties = [ "default", Str "value" ] };
                { default_block with b_title = Some "unrelated" } ] } ]
      ()
  in
  let db = db_of conn in
  let outer = Option.get (Ldb.get_page db (String "outer")) in
  let target = Option.get (find_block_by_content db "target") in
  let unrelated = Option.get (find_block_by_content db "unrelated") in
  let target_id = target.id in
  let value_id =
    List.find_map
      (function Result_value (Int64 i) -> Datascript.Util.int64_to_int i | _ -> None)
      (List.concat
         (Datascript.q_string
            ~inputs:[ Arg_scalar (Result_value (Int64 (Int64.of_int target_id))) ] db
            "[:find [?value ...] :in $ ?target :where \
             [?value :block/parent ?target] \
             [?value :logseq.property/created-from-property]]"))
  in
  let page_class = ident_ent_exn db "logseq.class/Page" in
  ignore
    (Datascript.transact_conn conn
       [ Retract (Entity_id target_id, "block/page", None)
       ; Add (Entity_id target_id, "block/name", String "target")
       ; Add (Entity_id target_id, "block/tags", Ref page_class.id) ]);
  let page =
    Option.get (Datascript.entity (db_of conn) (Entity_id target_id))
  in
  ldb_transact conn ~outliner_op:"delete-page"
    (Outliner_recycle.recycle_page_tx_data (db_of conn) page ?now_ms:(Some (Time.epoch_ms 0L)) ());
  check "gc-recycled-converted-page-removes-property-value-blocks gc"
    (Outliner_recycle.gc conn ?now_ms:(Some (Time.epoch_ms_of_float (31. *. 24. *. 3600. *. 1000.))) ());
  check "gc-recycled-converted-page-removes-property-value-blocks target"
    (Datascript.entity (db_of conn) (Entity_id target_id) = None);
  check "gc-recycled-converted-page-removes-property-value-blocks value"
    (match value_id with
     | Some vid -> Datascript.entity (db_of conn) (Entity_id vid) = None
     | None -> true);
  check "gc-recycled-converted-page-removes-property-value-blocks outer"
    (Option.is_some (Datascript.entity (db_of conn) (Entity_id outer.id)));
  check "gc-recycled-converted-page-removes-property-value-blocks unrelated"
    (Option.is_some (Datascript.entity (db_of conn) (Entity_id unrelated.id)))

(* deleted-at carries the full epoch-ms — int_of_float once truncated it
   to int32 (Dec 1969) *)
let test_recycle_stores_full_deleted_at_ms () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [] } ]
      ()
  in
  let page = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let page_uuid = uuid_of page in
  ldb_transact conn ~outliner_op:"delete-page"
    (Outliner_recycle.recycle_page_tx_data (db_of conn) page
       ~now_ms:(Time.epoch_ms 1783612800123L) ());
  let page' = entity_by_uuid_exn conn page_uuid in
  check "deleted-at stores full epoch-ms"
    (Ldb.int64_value page' "logseq.property/deleted-at"
     = Some 1783612800123L)

let test_asset_insert_placement_tree () =
  let blank_uuid = "10000000-0000-4000-8000-000000000091" in
  let conn = create_conn_with_blocks ~pages_and_blocks:
    [{page = {default_page with pg_title = Some "Asset placement"};
      blocks =
        [{default_block with b_title = Some "Before"};
         {default_block with b_title = Some "Target";
          b_children = [{default_block with b_title = Some "Existing child"}]};
         {default_block with b_title = Some ""; b_uuid = Some blank_uuid};
         {default_block with b_title = Some "Tail"}]}
   ; {page = {default_page with pg_title = Some "Empty asset placement"}; blocks = []}] () in
  let page = Option.get (find_page conn "Asset placement") in
  let empty_page = Option.get (find_page conn "Empty asset placement") in
  let target_uuid = uuid_of
    (Option.get (find_block_by_content (db_of conn) "Target")) in
  let children uuid =
    Ldb.get_children (entity_by_uuid_exn conn uuid) |> List.map ent_title in
  let insert ~target ~sibling ~bottom ~replace_empty uuid title =
    let opts = Wire.Map
      ([Wire.Keyword "sibling?", Wire.Bool sibling;
        Wire.Keyword "keep-uuid?", Wire.Bool true;
        Wire.Keyword "bottom?", Wire.Bool bottom;
        Wire.Keyword "outliner-op", Wire.Keyword "insert-blocks"]
       @ if replace_empty then
           [Wire.Keyword "replace-empty-target?", Wire.Bool true] else []) in
    ignore (Outliner_op.apply_ops conn
      (Wire.Array [Wire.Array [Wire.Keyword "insert-blocks"; Wire.Array
        [Wire.List [Wire.Map
          [Wire.Keyword "block/uuid", Wire.Uuid uuid;
           Wire.Keyword "block/title", Wire.String title;
           Wire.Keyword "block/tags", Wire.Keyword "logseq.class/Asset"]];
         Wire.Uuid target; opts]]])
      (Wire.Map [Wire.Keyword "outliner-op", Wire.Keyword "insert-blocks"])) in
  let first_uuid = "10000000-0000-4000-8000-000000000092" in
  insert ~target:target_uuid ~sibling:true ~bottom:false ~replace_empty:false
    first_uuid "First image";
  check "uploaded asset is the next root sibling, not the target's child"
    (children (uuid_of page) = [Some "Before"; Some "Target";
       Some "First image"; Some ""; Some "Tail"]);
  check "upload preserves the target's existing child tree"
    (children target_uuid = [Some "Existing child"]);
  let replacement_uuid = "10000000-0000-4000-8000-000000000093" in
  let blank_id = (entity_by_uuid_exn conn blank_uuid).id in
  insert ~target:blank_uuid ~sibling:true ~bottom:false ~replace_empty:true
    replacement_uuid "Replacement image";
  check "blank-block upload replaces the existing root without adding a sibling"
    (children (uuid_of page) =
       [Some "Before"; Some "Target"; Some "First image";
        Some "Replacement image"; Some "Tail"]);
  let replaced = entity_by_uuid_exn conn blank_uuid in
  check "blank replacement keeps the original entity and UUID"
    (replaced.id = blank_id && ent_title replaced = Some "Replacement image"
     && entity_by_uuid conn replacement_uuid = None);
  check "blank replacement keeps the Asset tag"
    (List.exists (fun (tag : entity) ->
       Ldb.value tag "db/ident" = Some (Keyword "logseq.class/Asset"))
       (Ldb.ref_ents replaced "block/tags"));
  insert ~target:(uuid_of page) ~sibling:false ~bottom:true ~replace_empty:false
    "10000000-0000-4000-8000-000000000094" "Appended image";
  check "owner upload appends after the existing root tree"
    (children (uuid_of page) = [Some "Before"; Some "Target"; Some "First image";
       Some "Replacement image"; Some "Tail"; Some "Appended image"]);
  insert ~target:(uuid_of empty_page) ~sibling:true ~bottom:false ~replace_empty:false
    "10000000-0000-4000-8000-000000000095" "Page root image";
  check "page-root sibling insert becomes the first page child"
    (children (uuid_of empty_page) = [Some "Page root image"])

(* cljs stamps block/created-at+updated-at with (common-util/time-ms) — a
   plain number, never a js/Date — on every save *)
let test_insert_blocks_stores_numeric_timestamps () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [ { default_block with b_title = Some "target" } ] } ]
      ()
  in
  let new_uuid = gen_uuid () in
  ignore
    (Outliner_core.insert_blocks_conn conn
       [ [ "block/uuid", Uuid new_uuid
         ; "block/title", String "fresh" ] ]
       (Block_map.of_entity
          (Option.get (find_block_by_content (db_of conn) "target")))
       { Outliner_core.default_insert_opts with keep_uuid = true } []);
  let e = entity_by_uuid_exn conn new_uuid in
  let is_numeric = function
    | Some (Datascript.Int64 _) | Some (Datascript.Float _) -> true
    | _ -> false
  in
  check "block/created-at stored as a plain number"
    (is_numeric (Ldb.value e "block/created-at"));
  check "block/updated-at stored as a plain number"
    (is_numeric (Ldb.value e "block/updated-at"))

(* (deftest gc-keeps-unexpired-recycled-page ...) *)
let test_gc_keeps_unexpired_recycled_page () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [] } ]
      ()
  in
  let page = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let page_id = page.id in
  ldb_transact conn ~outliner_op:"delete-page"
    (Outliner_recycle.recycle_page_tx_data (db_of conn) page ?now_ms:(Some (Time.epoch_ms 0L)) ());
  check "gc-keeps-unexpired-recycled-page no-op"
    (not
       (Outliner_recycle.gc conn ?now_ms:(Some (Time.epoch_ms_of_float (29. *. 24. *. 3600. *. 1000.))) ()));
  check "gc-keeps-unexpired-recycled-page kept"
    (Option.is_some (Datascript.entity (db_of conn) (Entity_id page_id)))

(* (deftest permanently-delete-recycled-block-removes-subtree-only ...) *)
let test_permanently_delete_recycled_block_removes_subtree_only () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks =
              [ { default_block with
                    b_title = Some "parent";
                    b_children =
                      [ { default_block with b_title = Some "child" } ] } ] } ]
      ()
  in
  let page = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let parent = Option.get (find_block_by_content (db_of conn) "parent") in
  let child = Option.get (find_block_by_content (db_of conn) "child") in
  let parent_uuid = uuid_of parent in
  let child_uuid = uuid_of child in
  ldb_transact conn ~outliner_op:"delete-blocks"
    (Outliner_recycle.recycle_blocks_tx_data (db_of conn) [ parent ] ());
  check "permanently-delete-recycled-block-removes-subtree-only recycled"
    (Outliner_recycle.recycled (entity_by_uuid_exn conn parent_uuid));
  check "permanently-delete-recycled-block-removes-subtree-only delete"
    (Outliner_recycle.permanently_delete conn parent_uuid);
  check "permanently-delete-recycled-block-removes-subtree-only page kept"
    (Option.is_some (entity_by_uuid conn (uuid_of page)));
  check "permanently-delete-recycled-block-removes-subtree-only parent"
    (entity_by_uuid conn parent_uuid = None);
  check "permanently-delete-recycled-block-removes-subtree-only child"
    (entity_by_uuid conn child_uuid = None)

(* (deftest permanently-delete-recycled-block-removes-corresponding-view-history ...) *)
let test_permanently_delete_recycled_block_removes_corresponding_view_history
    () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [ { default_block with b_title = Some "target" } ] } ]
      ()
  in
  let db = db_of conn in
  let target = Option.get (find_block_by_content db "target") in
  let target_uuid = uuid_of target in
  let view_uuid = gen_uuid () in
  let target_history_uuid = gen_uuid () in
  let view_history_uuid = gen_uuid () in
  let status_id = (ident_ent_exn db "logseq.property/status").id in
  let n = int_of_float (now ()) in
  ignore
    (Datascript.transact_conn conn
       [ Entity
           { db_id = None
           ; attrs =
               [ "block/uuid", One_value (Uuid view_uuid)
               ; "block/title", One_value (String "target view")
               ; "block/created-at", One_value (Int64 (Int64.of_int n))
               ; "block/updated-at", One_value (Int64 (Int64.of_int n))
               ; "logseq.property/view-for", One_value (Ref target.id)
               ; "logseq.property.view/type",
                 One_value (Keyword "logseq.property.view/type.table")
               ; "logseq.property.view/feature-type",
                 One_value (Keyword "linked-references") ] }
       ; Entity
           { db_id = None
           ; attrs =
               [ "block/uuid", One_value (Uuid target_history_uuid)
               ; "block/created-at", One_value (Int64 (Int64.of_int n))
               ; "block/updated-at", One_value (Int64 (Int64.of_int n))
               ; "logseq.property.history/block", One_value (Ref target.id)
               ; "logseq.property.history/property", One_value (Ref status_id)
               ; "logseq.property.history/scalar-value",
                 One_value (String "Todo") ] }
       ; Entity
           { db_id = None
           ; attrs =
               [ "block/uuid", One_value (Uuid view_history_uuid)
               ; "block/created-at", One_value (Int64 (Int64.of_int n))
               ; "block/updated-at", One_value (Int64 (Int64.of_int n))
               ; "logseq.property.history/block",
                 One_value
                   (Ref_to (Lookup_ref ("block/uuid", Uuid view_uuid)))
               ; "logseq.property.history/property", One_value (Ref status_id)
               ; "logseq.property.history/scalar-value",
                 One_value (String "List") ] } ]);
  ldb_transact conn ~outliner_op:"delete-blocks"
    (Outliner_recycle.recycle_blocks_tx_data (db_of conn) [ target ] ());
  check "permanently-delete-recycled-block-removes-corresponding-view-history delete"
    (Outliner_recycle.permanently_delete conn target_uuid);
  check "permanently-delete-recycled-block-removes-corresponding-view-history target"
    (entity_by_uuid conn target_uuid = None);
  check "permanently-delete-recycled-block-removes-corresponding-view-history view"
    (entity_by_uuid conn view_uuid = None);
  check "permanently-delete-recycled-block-removes-corresponding-view-history target-history"
    (entity_by_uuid conn target_history_uuid = None);
  check "permanently-delete-recycled-block-removes-corresponding-view-history view-history"
    (entity_by_uuid conn view_history_uuid = None)

(* ---------- recycle_test.cljs apply-ops-* deftests ----------

   outliner.op is ported (Outliner_op.apply_ops), so the three
   apply-ops-driven recycle deftests run end-to-end like cljs. *)

(* cljs (outliner-op/apply-ops! conn ops {}) — each op entry is
   [op-name args-vector]; the OCaml port takes a Wire list of
   [Keyword op; List|Array args]. *)
let apply_ops conn ops =
  ignore (Outliner_op.apply_ops conn (Wire.List ops) (Wire.Map []))

let test_move_root_across_journals_then_delete_target () =
  let blank = gen_uuid () in
  let conn = create_conn_with_blocks ~pages_and_blocks:
    [ { page = { default_page with pg_journal = Some 20261005 };
        blocks = [ { default_block with b_title = Some "Earlier" };
                   { default_block with b_title = Some ""; b_uuid = Some blank } ] }
    ; { page = { default_page with pg_journal = Some 20261004 };
        blocks = [ { default_block with b_title = Some "Plan" };
                   { default_block with b_title = Some "Later" } ] } ] () in
  let previous_page = Option.get (Ldb.ref_ent (entity_by_uuid_exn conn blank) "block/page") in
  let current = Option.get (find_block_by_content (db_of conn) "Plan") in
  let current_page = Option.get (Ldb.ref_ent current "block/page") in
  let current_uuid = uuid_of current in
  apply_ops conn
    [ Wire.Array [Wire.Keyword "move-blocks"; Wire.Array
        [Wire.List [Wire.Uuid current_uuid]; Wire.Uuid blank;
         Wire.Map [Wire.Keyword "sibling?", Wire.Bool true]]]
    ; Wire.Array [Wire.Keyword "delete-blocks"; Wire.Array
        [Wire.List [Wire.Uuid blank]; Wire.Map []]] ];
  let children page =
    let page = Option.get (Ldb.ent_of_id (db_of conn) page.id) in
    List.map ent_title (Ldb.sort_by_order (Ldb.ref_ents page "block/_parent")) in
  check "The previous journal contains the moved root in place of the blank"
    (children previous_page = [Some "Earlier"; Some "Plan"]);
  check "The original journal keeps its other roots"
    (children current_page = [Some "Later"]);
  check "The moved root has the destination journal as its persisted page"
    (match Ldb.ref_ent (entity_by_uuid_exn conn current_uuid) "block/page" with
     | Some owner -> owner.id = previous_page.id
     | None -> false)

(* (deftest apply-ops-restore-recycled-page-removes-recycle-parent ...) *)
let test_apply_ops_restore_recycled_page_removes_recycle_parent () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [ { default_block with b_title = Some "b1" } ] } ]
      ()
  in
  let page = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let page_uuid = uuid_of page in
  ldb_transact conn ~outliner_op:"delete-page"
    (Outliner_recycle.recycle_page_tx_data (db_of conn) page ());
  check "apply-ops-restore-recycled-page recycled"
    (Outliner_recycle.recycled (entity_by_uuid_exn conn page_uuid));
  apply_ops conn
    [ Wire.List
        [ Wire.Keyword "restore-recycled"; Wire.List [ Wire.Uuid page_uuid ] ] ];
  let page' = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  check "apply-ops-restore-recycled-page parent"
    (Ldb.ref_ent page' "block/parent" = None);
  check "apply-ops-restore-recycled-page deleted-at"
    (Ldb.value page' "logseq.property/deleted-at" = None);
  check "apply-ops-restore-recycled-page original-parent"
    (Ldb.ref_ent page' "logseq.property.recycle/original-parent" = None)

(* (deftest apply-ops-permanently-delete-recycled-page-removes-page-and-descendants ...) *)
let test_apply_ops_permanently_delete_recycled_page () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [ { default_block with b_title = Some "b1" } ] } ]
      ()
  in
  let page = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let block = Option.get (find_block_by_content (db_of conn) "b1") in
  let page_uuid = uuid_of page and block_uuid = uuid_of block in
  ldb_transact conn ~outliner_op:"delete-page"
    (Outliner_recycle.recycle_page_tx_data (db_of conn) page ());
  check "apply-ops-permanently-delete-page recycled"
    (Outliner_recycle.recycled (entity_by_uuid_exn conn page_uuid));
  apply_ops conn
    [ Wire.List
        [ Wire.Keyword "recycle-delete-permanently"
        ; Wire.List [ Wire.Uuid page_uuid ] ] ];
  check "apply-ops-permanently-delete-page page"
    (entity_by_uuid conn page_uuid = None);
  check "apply-ops-permanently-delete-page block"
    (entity_by_uuid conn block_uuid = None)

(* (deftest apply-ops-permanently-delete-recycled-block-removes-subtree-only ...) *)
let test_apply_ops_permanently_delete_recycled_block () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks =
              [ { default_block with
                  b_title = Some "parent";
                  b_children = [ { default_block with b_title = Some "child" } ] } ] } ]
      ()
  in
  let parent = Option.get (find_block_by_content (db_of conn) "parent") in
  let child = Option.get (find_block_by_content (db_of conn) "child") in
  let parent_uuid = uuid_of parent and child_uuid = uuid_of child in
  ldb_transact conn ~outliner_op:"delete-blocks"
    (Outliner_recycle.recycle_blocks_tx_data (db_of conn) [ parent ] ());
  check "apply-ops-permanently-delete-block recycled"
    (Outliner_recycle.recycled (entity_by_uuid_exn conn parent_uuid));
  apply_ops conn
    [ Wire.List
        [ Wire.Keyword "recycle-delete-permanently"
        ; Wire.List [ Wire.Uuid parent_uuid ] ] ];
  check "apply-ops-permanently-delete-block parent"
    (entity_by_uuid conn parent_uuid = None);
  check "apply-ops-permanently-delete-block child"
    (entity_by_uuid conn child_uuid = None)

(* ---------- validate_test.cljs new-graph-should-be-valid ----------

   (deftest new-graph-should-be-valid ...) — sweeps every built-in
   page of a fresh conn through the page/property/class validators and
   checks every class extends relationship. cljs collects
   :notification ex-data; the OCaml port raises
   Outliner_validate.Notification — collected the same way. *)
let test_new_graph_should_be_valid () =
  let conn = create_conn () in
  let db = db_of conn in
  (* "Validate pages" *)
  let page_ids =
    match Datascript.q_string db "[:find [?b ...] :where [?b :block/title] [?b :block/tags]]" with
    | [ row ] ->
        List.filter_map
          (fun r ->
            match r with
            | Result_entity id -> Some id
            | Result_value (Int64 id) -> Datascript.Util.int64_to_int id
            | _ -> None)
          row
    | _ -> []
  in
  let page_errors =
    List.filter_map
      (fun id ->
        match Ldb.ent_of_id db id with
        | None -> None
        | Some page -> (
            try
              let title = Ldb.string_value page "block/title" in
              Outliner_validate.validate_unique_by_name_and_tags db title
                (Some page) None;
              (match title with
               | Some t ->
                   Outliner_validate.validate_page_title t;
                   Outliner_validate.validate_page_title_characters t;
                   if Ldb.is_property page then
                     Outliner_validate.validate_property_title t
               | None -> ());
              (if Ldb.is_class page then
                 List.iter
                   (fun parent ->
                     Outliner_validate.validate_extends_property ~built_in:false db
                       parent [ page ])
                   (Ldb.ref_ents page "logseq.property.class/extends"));
              None
            with Outliner_validate.Notification _ ->
              Some id))
      page_ids
  in
  check "new-graph-should-be-valid pages" (page_errors = []);
  (* "Validate property relationships" *)
  let pairs =
    Datascript.q_string db
      "[:find ?parent ?child :where [?child :logseq.property.class/extends ?parent]]"
  in
  List.iter
    (fun row ->
      match row with
      | [ Result_entity p; Result_entity c ] -> (
          let parent = Option.get (Ldb.ent_of_id db p) in
          let child = Option.get (Ldb.ent_of_id db c) in
          check "new-graph-should-be-valid extends"
            (try
               Outliner_validate.validate_extends_property_have_correct_type
                 (Some parent) [ child ];
               true
             with _ -> false))
      | [ Result_value (Int64 p); Result_value (Int64 c) ] -> (
          match Datascript.Util.int64_to_int p, Datascript.Util.int64_to_int c with
          | Some p, Some c ->
              let parent = Option.get (Ldb.ent_of_id db p) in
              let child = Option.get (Ldb.ent_of_id db c) in
              check "new-graph-should-be-valid extends"
                (try
                   Outliner_validate.validate_extends_property_have_correct_type
                     (Some parent) [ child ];
                   true
                 with _ -> false)
          | _ -> ())
      | _ -> ())
    pairs

(* ---------- op_test.cljs ---------- *)

let find_block conn title =
  Option.get (find_block_by_content (db_of conn) title)

(* cljs (:logseq.property.reaction/_target block-entity) *)
let reactions_of (e : entity) : entity list =
  Ldb.ref_ents e "logseq.property.reaction/_target"

(* clojure.string/includes? *)
let str_contains s sub =
  let n = String.length s and m = String.length sub in
  let rec go i = i + m <= n && (String.sub s i m = sub || go (i + 1)) in
  go 0

(* (deftest toggle-reaction-op ...) *)
let test_toggle_reaction_op () =
  let user_uuid = gen_uuid () in
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Test" };
            blocks = [ { default_block with b_title = Some "Block" } ] } ]
      ()
  in
  let now = 1234 in
  transact_maps conn
    [ [ "block/uuid", Uuid user_uuid; "block/name", Str "user";
        "block/title", Str "user"; "block/created-at", Int64 now;
        "block/updated-at", Int64 now;
        "block/tags", Set_ [ Kw "logseq.class/Page" ] ] ];
  let block = find_block conn "Block" in
  let target_uuid = uuid_of block in
  let op () =
    apply_ops conn
      [ Wire.List
          [ Wire.Keyword "toggle-reaction"
          ; Wire.List
              [ Wire.Uuid target_uuid; Wire.String "+1"; Wire.Uuid user_uuid ] ] ]
  in
  op ();
  let block' = entity_by_uuid_exn conn target_uuid in
  let reactions = reactions_of block' in
  check "toggle-reaction-op count" (List.length reactions = 1);
  (match reactions with
   | [ reaction ] ->
       check "toggle-reaction-op reaction uuid"
         (uuid_of reaction <> "");
       check "toggle-reaction-op emoji"
         (Ldb.string_value reaction "logseq.property.reaction/emoji-id"
          = Some "+1");
       check "toggle-reaction-op created-by-ref"
         (match
            ( entity_by_uuid conn user_uuid
            , Ldb.ref_ent reaction "logseq.property/created-by-ref" )
          with
          | Some user, Some creator -> user.id = creator.id
          | _ -> false)
   | _ -> ());
  op ();
  let block'' = entity_by_uuid_exn conn target_uuid in
  check "toggle-reaction-op toggled off" (reactions_of block'' = [])

(* frontend.handler.reaction-test/toggle-reaction-anonymous: reactions
   without a signed-in user are keyed to the anonymous owner, so a second
   toggle removes the same reaction instead of adding another. *)
let test_toggle_reaction_anonymous_op () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Test" };
            blocks = [ { default_block with b_title = Some "Block" } ] } ]
      ()
  in
  let block = find_block conn "Block" in
  let target_uuid = uuid_of block in
  let op () =
    apply_ops conn
      [ Wire.List
          [ Wire.Keyword "toggle-reaction"
          ; Wire.List [ Wire.Uuid target_uuid; Wire.String "+1"; Wire.Nil ] ] ]
  in
  op ();
  let reactions = reactions_of (entity_by_uuid_exn conn target_uuid) in
  check "anonymous toggle adds one unowned reaction"
    (match reactions with
     | [ reaction ] ->
         Ldb.string_value reaction "logseq.property.reaction/emoji-id" = Some "+1"
         && Ldb.ref_ent reaction "logseq.property/created-by-ref" = None
     | _ -> false);
  op ();
  check "anonymous toggle removes the unowned reaction"
    (reactions_of (entity_by_uuid_exn conn target_uuid) = [])

(* (deftest collapse-expand-blocks-op ...) *)
let test_collapse_expand_blocks_op () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Test" };
            blocks = [ { default_block with b_title = Some "Parent" } ] } ]
      ()
  in
  let block = find_block conn "Parent" in
  let block_uuid = uuid_of block in
  let collapse_op v =
    apply_ops conn
      [ Wire.List
          [ Wire.Keyword "collapse-expand-blocks"
          ; Wire.List
              [ Wire.List
                  [ Wire.Map
                      [ Wire.Keyword "block/uuid", Wire.Uuid block_uuid
                      ; Wire.Keyword "block/collapsed?", Wire.Bool v ] ]
              ; Wire.Map [] ] ] ]
  in
  collapse_op true;
  check "collapse-expand-blocks-op collapsed"
    (Ldb.value (entity_by_uuid_exn conn block_uuid) "block/collapsed?"
     = Some (Bool true));
  collapse_op false;
  check "collapse-expand-blocks-op expanded"
    (Ldb.value (entity_by_uuid_exn conn block_uuid) "block/collapsed?"
     = Some (Bool false));
  let missing_uuid = "7eedc7c8-2a8b-468c-8684-54e89af77f31" in
  apply_ops conn
    [ Wire.List
        [ Wire.Keyword "collapse-expand-blocks"
        ; Wire.List
            [ Wire.List
                [ Wire.Map
                    [ Wire.Keyword "block/uuid", Wire.Uuid missing_uuid
                    ; Wire.Keyword "block/collapsed?", Wire.Bool true ]
                ; Wire.Map
                    [ Wire.Keyword "block/uuid", Wire.Uuid block_uuid
                    ; Wire.Keyword "block/collapsed?", Wire.Bool true ] ]
            ; Wire.Map [] ] ] ];
  check "collapse-expand-blocks-op ignores missing blocks"
    (Datascript.entity (db_of conn) (Lookup_ref ("block/uuid", Uuid missing_uuid)) = None
     && Ldb.value (entity_by_uuid_exn conn block_uuid) "block/collapsed?"
        = Some (Bool true))

(* (deftest resolve-indent-outdent-parent-original-test ...) *)
let test_resolve_indent_outdent_parent_original () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Test" };
            blocks = [ { default_block with b_title = Some "Original" } ] } ]
      ()
  in
  let original = find_block conn "Original" in
  (* cljs (#'outliner-op/resolve-indent-outdent-opts db
        {:parent-original {:block/uuid u}}) — the OCaml fn returns
      (parent-original-entity, remaining opts). *)
  let parent_opt, _opts =
    Outliner_op.resolve_indent_outdent_opts (db_of conn)
      (Wire.Map
         [ ( Wire.Keyword "parent-original"
           , Wire.Map [ Wire.Keyword "block/uuid", Wire.Uuid (uuid_of original) ] ) ])
  in
  check "resolve-indent-outdent-parent-original-test"
    (match parent_opt with
     | Some p -> p.id = original.id
     | None -> false)

(* (deftest apply-ops-plugin-property-sequence-test ...) *)
let test_apply_ops_plugin_property_sequence () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Test" };
            blocks = [ { default_block with b_title = Some "Block" } ] } ]
      ()
  in
  let block = find_block conn "Block" in
  let block_uuid = uuid_of block in
  let upsert_op ident typ cardinality name =
    Wire.List
      [ Wire.Keyword "upsert-property"
      ; Wire.List
          [ Wire.Keyword ident
          ; Wire.Map
              [ Wire.Keyword "logseq.property/type", Wire.Keyword typ
              ; Wire.Keyword "db/cardinality"
              , Wire.Keyword ("db.cardinality/" ^ cardinality) ]
          ; Wire.Map [ Wire.String "property-name", Wire.Keyword name ] ] ]
  in
  let set_op v =
    fun ident ->
      Wire.List
        [ Wire.Keyword "set-block-property"
        ; Wire.List [ Wire.Uuid block_uuid; Wire.Keyword ident; v ] ]
  in
  apply_ops conn
    [ upsert_op "plugin.property._test_plugin/x1" "checkbox" "one" "x1"
    ; set_op (Wire.Bool true) "plugin.property._test_plugin/x1"
    ; upsert_op "plugin.property._test_plugin/x2" "url" "one" "x2"
    ; set_op (Wire.String "https://logseq.com") "plugin.property._test_plugin/x2"
    ; upsert_op "plugin.property._test_plugin/x3" "number" "one" "x3"
    ; set_op (Wire.Int 1) "plugin.property._test_plugin/x3"
    ; upsert_op "plugin.property._test_plugin/x4" "number" "many" "x4"
    ; set_op (Wire.Int 1) "plugin.property._test_plugin/x4"
    ; upsert_op "plugin.property._test_plugin/x5" "json" "one" "x5"
    ; set_op (Wire.String "{\"foo\":\"bar\"}") "plugin.property._test_plugin/x5"
    ; upsert_op "plugin.property._test_plugin/x6" "page" "one" "x6"
    ; set_op (Wire.String "Page x") "plugin.property._test_plugin/x6"
    ; upsert_op "plugin.property._test_plugin/x7" "page" "many" "x7"
    ; set_op (Wire.String "Page y") "plugin.property._test_plugin/x7"
    ; set_op (Wire.String "Page z") "plugin.property._test_plugin/x7"
    ; upsert_op "plugin.property._test_plugin/x8" "default" "one" "x8"
    ; set_op (Wire.String "some content") "plugin.property._test_plugin/x8" ];
  let block' = entity_by_uuid_exn conn block_uuid in
  check "plugin-sequence x1"
    (Ldb.value block' "plugin.property._test_plugin/x1" = Some (Bool true));
  check "plugin-sequence x2"
    (match Ldb.ref_ent block' "plugin.property._test_plugin/x2" with
     | Some v -> ent_title v = Some "https://logseq.com"
     | None -> false);
  check "plugin-sequence x3"
    (match Ldb.ref_ent block' "plugin.property._test_plugin/x3" with
     | Some v -> Ldb.value v "logseq.property/value" = Some (Int64 1L)
     | None -> false);
  check "plugin-sequence x4"
    (Ldb.ref_ents block' "plugin.property._test_plugin/x4"
     |> List.filter_map (fun v -> Ldb.value v "logseq.property/value")
     = [ Int64 1L ]);
  check "plugin-sequence x5"
    (Ldb.string_value block' "plugin.property._test_plugin/x5"
     = Some "{\"foo\":\"bar\"}");
  check "plugin-sequence x6"
    (match Ldb.ref_ent block' "plugin.property._test_plugin/x6" with
     | Some v -> Ldb.string_value v "block/name" = Some "page x"
     | None -> false);
  check "plugin-sequence x7"
    (Ldb.ref_ents block' "plugin.property._test_plugin/x7"
     |> List.filter_map (fun v -> Ldb.string_value v "block/name")
     |> List.sort compare
     = [ "page y"; "page z" ]);
  check "plugin-sequence x8"
    (match Ldb.ref_ent block' "plugin.property._test_plugin/x8" with
     | Some v -> ent_title v = Some "some content"
     | None -> false)

(* (deftest remove-block-property-op-rejects-lookup-ref-block-id-test ...) *)
let test_remove_block_property_op_rejects_lookup_ref_block_id () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Test" };
            blocks = [ { default_block with b_title = Some "Block" } ] } ]
      ()
  in
  let block = find_block conn "Block" in
  let block_uuid = uuid_of block in
  Outliner_property.set_block_property conn
    (Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid block_uuid ])
    "logseq.property/order-list-type" (Wire.String "number");
  check "remove-block-property-op set"
    (Ldb.value (entity_by_uuid_exn conn block_uuid)
       "logseq.property/order-list-type" <> None);
  check "remove-block-property-op rejects lookup-ref"
    (try
       apply_ops conn
         [ Wire.List
             [ Wire.Keyword "remove-block-property"
             ; Wire.List
                 [ Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid block_uuid ]
                 ; Wire.Keyword "logseq.property/order-list-type" ] ] ];
       false
     with _ -> true)

(* A paragraph inserted after a long-form paragraph continues long-form. *)
let test_insert_after_long_form_block_continues_long_form () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Scene" };
            blocks = [ { default_block with b_title = Some "Long-form paragraph" }
                     ; { default_block with b_title = Some "Outline item" } ] } ]
      ()
  in
  let paragraph = find_block conn "Long-form paragraph" in
  (* The minimal fixture omits most built-in properties; set the value directly. *)
  ldb_transact conn ~outliner_op:"save-block"
    [ Add (Entity_id paragraph.id, "logseq.property/long-form?", Bool true) ];
  let insert_after title new_title =
    let new_uuid = gen_uuid () in
    ignore (Outliner_core.insert_blocks_conn conn
      [ [ "block/uuid", Uuid new_uuid; "block/title", String new_title ] ]
      (Block_map.of_entity (find_block conn title))
      { Outliner_core.default_insert_opts with sibling = true; keep_uuid = true } []);
    Ldb.value (entity_by_uuid_exn conn new_uuid) "logseq.property/long-form?"
  in
  check "Enter after a long-form paragraph keeps long-form"
    (insert_after "Long-form paragraph" "Next paragraph" = Some (Bool true));
  check "Enter after an outline item stays an outline item"
    (insert_after "Outline item" "Next item" = None)

(* (deftest direct-plugin-many-page-property-appends-values-test ...) *)
let test_direct_plugin_many_page_property_appends_values () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Test" };
            blocks = [ { default_block with b_title = Some "Block" } ] } ]
      ()
  in
  let block = find_block conn "Block" in
  let property_id = "plugin.property._test_plugin/x7" in
  ignore
    (Outliner_property.upsert_property conn (Some property_id)
       (Wire.Map
          [ Wire.Keyword "logseq.property/type", Wire.Keyword "page"
          ; Wire.Keyword "db/cardinality", Wire.Keyword "db.cardinality/many" ])
       ~property_name:(Some "x7") ~properties:[]);
  Outliner_property.set_block_property conn (Wire.Int block.id) property_id
    (Wire.String "Page y");
  Outliner_property.set_block_property conn (Wire.Int block.id) property_id
    (Wire.String "Page z");
  check "direct-plugin-many-page-property-appends-values-test"
    (Ldb.ref_ents (entity_by_uuid_exn conn (uuid_of block)) property_id
     |> List.filter_map (fun v -> Ldb.string_value v "block/name")
     |> List.sort compare
     = [ "page y"; "page z" ])

(* (deftest apply-template-op-resolves-dynamic-variables-test ...)

   cljs passes {:template-blocks blocks-to-insert} built from
   (ldb/get-block-and-children {:include-property-block? true}) with
   :logseq.property/used-template set on the first block; the OCaml op's
   template_children_blocks fallback replicates exactly that path when
   the opt is absent, so the wire form omits :template-blocks. The
   fallback only accepts the [:block/uuid u] lookup-ref form (cljs passes
   a raw uuid because it supplies :template-blocks explicitly). *)
let test_apply_template_op_resolves_dynamic_variables () =
  let week =
    List.init 7 (fun i ->
      let variable = if i = 0 then "today" else Printf.sprintf "in %d days" i in
      { default_block with b_title = Some ("## <%" ^ variable ^ "%>") })
  in
  let conn =
    create_conn_with_blocks
      ~properties:
        [ "log-time", { default_property with p_type = "default" } ]
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Target Page" };
            blocks = [ { default_block with b_title = Some "target block" } ] };
          { page = { default_page with pg_title = Some "Templates" };
            blocks =
              [ { default_block with
                  b_title = Some "template root";
                  b_children =
                    [ { default_block with
                        b_title = Some "page is <% current page %>" };
                      { default_block with
                        b_title = Some "time block";
                        b_properties =
                          [ "log-time", Str "<%time%>" ] } ] @ week } ] } ]
      ()
  in
  let db = db_of conn in
  let target_page =
    Option.get (Ldb.get_page db (String "Target Page"))
  in
  let template_root = find_block conn "template root" in
  let target_block = find_block conn "target block" in
  apply_ops conn
    [ Wire.List
        [ Wire.Keyword "apply-template"
        ; Wire.List
            [ Wire.Uuid (uuid_of template_root)
            ; Wire.Uuid (uuid_of target_block)
            ; Wire.Map [] ] ] ];
  let page_var_block =
    find_block_by_content (db_of conn)
      ("page is " ^ Db_content.page_ref (uuid_of target_page))
  in
  check "apply-template-op-resolves-dynamic-variables page var"
    (page_var_block <> None);
  let today = Date_time_util.today_ms () in
  List.iteri (fun i _ ->
    let day = Date_time_util.(date_to_int (plus Days i today)) in
    let journal = Ldb.get_journal_page_by_day (db_of conn) day in
    check (Printf.sprintf "template links to journal %d" day)
      (Option.fold ~none:false ~some:(fun page ->
         find_block_by_content (db_of conn)
           ("## " ^ Db_content.page_ref (uuid_of page)) <> None) journal))
    week;
  let time_block =
    match
      Datascript.q_string (db_of conn)
        ~inputs:
          [ Arg_scalar (Result_value (String "time block"))
          ; Arg_scalar (Result_value (String "Target Page")) ]
        "[:find [?b ...] :in $ ?title ?page-title :where \
         [?b :block/title ?title] [?b :block/page ?page] \
         [?page :block/title ?page-title]]"
    with
    | [ [ r ] ] -> (
        match r with
        | Result_entity id -> Ldb.ent_of_id (db_of conn) id
        | Result_value (Int64 id) -> Option.bind (Datascript.Util.int64_to_int id) (Ldb.ent_of_id (db_of conn))
        | _ -> None)
    | _ -> None
  in
  let time_value =
    Option.bind time_block
      (fun b -> readable_property b "user.property/log-time")
  in
  (match time_value with
   | Some (Wire.String s) ->
       check "apply-template-op-resolves-dynamic-variables time string"
         (String.trim s <> "" && not (str_contains s "<%"))
   | _ ->
       check "apply-template-op-resolves-dynamic-variables time string" false)

let test_apply_tagged_template_to_blank_target () =
  let target_uuid = "10000000-0000-4000-8000-000000000083" in
  let conn = create_conn_with_blocks
    ~pages_and_blocks:
      [ { page = {default_page with pg_title = Some "Template source"};
          blocks = [{default_block with b_title = Some "T83 Useful Template";
            b_tags = ["Template"];
            b_children = [{default_block with b_title = Some "T83 Template inserted child"}]}] };
        { page = {default_page with pg_title = Some "Template target"};
          blocks = [{default_block with b_title = Some ""; b_uuid = Some target_uuid}] } ] () in
  let template = find_block conn "T83 Useful Template" in
  let child = find_block conn "T83 Template inserted child" in
  let assignment = "logseq.property/template-applied-to" in
  let task = ident_ent_exn (db_of conn) "logseq.class/Task" in
  ignore (Datascript.transact_conn conn [Add (Entity_id child.id, assignment, Ref task.id)]);
  let apply template_uuid = ignore (Outliner_op.apply_ops conn
    (Wire.List [Wire.List [Wire.Keyword "save-block"; Wire.List
       [Wire.Map [Wire.Keyword "block/uuid",Wire.Uuid target_uuid;
          Wire.Keyword "block/title",Wire.String ""]; Wire.Map []]];
     Wire.List [Wire.Keyword "apply-template";
      Wire.List [Wire.Uuid template_uuid; Wire.Uuid target_uuid;
        Wire.Map [Wire.Keyword "replace-empty-target?", Wire.Bool true]]]])
    (Wire.Map [Wire.Keyword "outliner-op",Wire.Keyword "apply-template"])) in
  apply (uuid_of template);
  let target = entity_by_uuid_exn conn target_uuid in
  check "applying a tagged template replaces the blank target with its first child"
    (ent_title target = Some "T83 Template inserted child");
  check "applying a leaf template does not create extra children"
    (Ldb.parent_children target = []);
  check "applying a tagged template records the source template"
    (Option.map (fun (e : entity) -> e.id) (Ldb.ref_ent target "logseq.property/used-template") = Some template.id);
  check "manual insertion keeps automatic assignments only on the source"
    (Ldb.ref_ids target assignment = []
     && Ldb.ref_ids (entity_by_uuid_exn conn (uuid_of child)) assignment = [task.id]);
  check "applying a tagged template leaves the source tree intact"
    (List.map ent_title (Ldb.parent_children (entity_by_uuid_exn conn (uuid_of template)))
      = [Some "T83 Template inserted child"]);
  apply "10000000-0000-4000-8000-000000000000";
  check "a missing template does not insert content"
    (ent_title (entity_by_uuid_exn conn target_uuid) = Some "")

(* (deftest apply-ops-requires-uuid-block-ids-and-keyword-property-ids-test ...) *)
let test_apply_ops_requires_uuid_block_ids_and_keyword_property_ids () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Test" };
            blocks = [ { default_block with b_title = Some "Block" } ] } ]
      ()
  in
  let block = find_block conn "Block" in
  let block_id = block.id and block_uuid = uuid_of block in
  let property_kw = "plugin.property._test_plugin/normalized-prop" in
  ignore
    (Outliner_property.upsert_property conn (Some property_kw)
       (Wire.Map
          [ Wire.Keyword "logseq.property/type", Wire.Keyword "checkbox"
          ; Wire.Keyword "db/cardinality", Wire.Keyword "db.cardinality/one" ])
       ~property_name:(Some "normalized-prop") ~properties:[]);
  let property_id = (ident_ent_exn (db_of conn) property_kw).id in
  apply_ops conn
    [ Wire.List
        [ Wire.Keyword "set-block-property"
        ; Wire.List [ Wire.Uuid block_uuid; Wire.Keyword property_kw
                    ; Wire.Bool true ] ] ];
  check "apply-ops-requires-uuid uuid+kw accepted"
    (Ldb.value (entity_by_uuid_exn conn block_uuid) property_kw
     = Some (Bool true));
  check "apply-ops-requires-uuid int block id rejected"
    (try
       apply_ops conn
         [ Wire.List
             [ Wire.Keyword "set-block-property"
             ; Wire.List [ Wire.Int block_id; Wire.Keyword property_kw
                         ; Wire.Bool true ] ] ];
       false
     with _ -> true);
  check "apply-ops-requires-uuid int property id rejected"
    (try
       apply_ops conn
         [ Wire.List
             [ Wire.Keyword "set-block-property"
             ; Wire.List [ Wire.Uuid block_uuid; Wire.Int property_id
                         ; Wire.Bool true ] ] ];
       false
     with _ -> true)

(* ---------- pipeline_test.cljs ---------- *)

(* (deftest block-content-refs ...)

   cljs passes a hypothetical block map; the OCaml port takes an entity
   so the title is transacted onto the block first — block-content-refs
   still does the same content→matched-ids→entity resolution. *)
let test_block_content_refs () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [ { default_block with b_title = Some "b1" } ] } ]
      ()
  in
  let block = find_block conn "b1" in
  transact_maps conn
    [ [ "block/uuid", Uuid (uuid_of block);
        "block/title", Str ("ref to " ^ Db_content.page_ref (uuid_of block)) ] ];
  let block' = entity_by_uuid_exn conn (uuid_of block) in
  check "block-content-refs"
    (Outliner_pipeline.block_content_refs (db_of conn) block' = [ block.id ])

(* (deftest db-rebuild-block-refs-for-query-block ...) *)
let test_db_rebuild_block_refs_for_query_block () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks =
              [ { default_block with
                  b_title = Some "Todo query";
                  b_tags = [ "logseq.class/Query" ];
                  b_properties =
                    [ "logseq.property/query",
                      build_property_value ~title:"(task Todo)" () ] } ] } ]
      ()
  in
  let db = db_of conn in
  let block = find_block conn "Todo query" in
  let refs = Outliner_core.rebuild_block_refs db block in
  let query_property = entity db (Ident "logseq.property/query") in
  let query_class = entity db (Ident "logseq.class/Query") in
  check "db-rebuild-block-refs-for-query-block query prop exists"
    (query_property <> None);
  check "db-rebuild-block-refs-for-query-block query class in refs"
    (match query_class with
     | Some qc -> List.mem qc.id refs
     | None -> false);
  check "db-rebuild-block-refs-for-query-block query prop not in refs"
    (match query_property with
     | Some qp -> not (List.mem qp.id refs)
     | None -> false)

(* (deftest db-rebuild-block-refs-removes-recursive-self-ref ...)

   cljs passes a pull-map with a rewritten title; same entity-only caveat
   as block-content-refs — the title is transacted onto the block first. *)
let test_db_rebuild_block_refs_removes_recursive_self_ref () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [ { default_block with b_title = Some "self" } ] } ]
      ()
  in
  let block = find_block conn "self" in
  transact_maps conn
    [ [ "block/uuid", Uuid (uuid_of block);
        "block/title", Str ("self " ^ Db_content.page_ref (uuid_of block)) ] ];
  let block' = entity_by_uuid_exn conn (uuid_of block) in
  check "db-rebuild-block-refs-removes-recursive-self-ref"
    (Outliner_core.rebuild_block_refs (db_of conn) block' = [])

(* (deftest bulk-block-refs-preserve-datetime-and-content-rules ...)

   cljs uses create-conn-with-import-map (sqlite-export/build-import);
   the fixture has no upserts so create-conn-with-blocks is equivalent.
   Covers both the db-rebuild-block-refs and db-rebuild-block-refs-fn
   asserts. *)
let test_bulk_block_refs_preserve_datetime_and_content_rules () =
  (* (.getTime (js/Date. 2026 8 8 12)) — Sep 8 2026 noon UTC *)
  let timestamp = 1788868800000 in
  let conn =
    create_conn_with_blocks
      ~properties:
        [ "datetime", { default_property with p_type = "datetime" } ]
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks =
              [ { default_block with
                  b_title = Some "b1";
                  b_properties = [ "datetime", Int64 timestamp ] } ] } ]
      ()
  in
  let db = db_of conn in
  let block = find_block conn "b1" in
  let page = Option.get (find_page_by_title db "page1") in
  let alias_uuid = gen_uuid () and journal_uuid = gen_uuid () in
  transact_maps conn
    [ [ "block/uuid", Uuid journal_uuid; "block/title", Str "Sep 8th, 2026";
        "block/journal-day", Int64 20260908;
        "block/tags", Vec [ Kw "logseq.class/Journal" ] ];
      [ "block/uuid", Uuid alias_uuid; "block/title", Str "alias" ];
      [ "block/uuid", Uuid (uuid_of block);
        "block/alias", Vec [ Vec [ Kw "block/uuid"; Uuid alias_uuid ] ];
        "block/link", Vec [ Kw "block/uuid"; Uuid (uuid_of page) ];
        "block/title",
          Str
            (Db_content.page_ref (uuid_of block) ^ " "
             ^ Db_content.page_ref alias_uuid ^ " "
             ^ Db_content.page_ref (gen_uuid ())) ] ];
  let db = db_of conn in
  let updated_block = entity_by_uuid_exn conn (uuid_of block) in
  let expected =
    List.sort_uniq compare
      [ page.id
      ; (ident_ent_exn db "block/alias").id
      ; (entity_by_uuid_exn conn journal_uuid).id
      ; (ident_ent_exn db "user.property/datetime").id ]
  in
  check "bulk-block-refs-preserve-datetime-and-content-rules"
    (List.sort_uniq compare (Outliner_core.rebuild_block_refs db updated_block)
     = expected);
  let rebuild_fn = Outliner_pipeline.db_rebuild_block_refs_fn db in
  check "bulk-block-refs-fn preserve-datetime-and-content-rules"
    (List.sort_uniq compare (rebuild_fn updated_block) = expected)

(* ---------- tree_test.cljs ----------

   (deftest blocks->vec-tree-data-preserves-caller-field-policy ...)
   covers both the default (tx-id dropped) and the renderer
   (:keep-block-tx-id? true) call shapes. *)
let test_blocks_vec_tree_data_preserves_caller_field_policy () =
  let child : pulled_entity =
    { pulled_id = 2
    ; pulled_attrs =
        [ Keyword "block/uuid", Pulled_scalar (Uuid "a0a0a0a0-0000-4000-8000-000000000002")
        ; Keyword "block/order", Pulled_scalar (String "a0")
        ; Keyword "block/parent", Pulled_scalar (Ref 1)
        ; Keyword "block/tx-id", Pulled_scalar (Int64 9L) ] }
  in
  let check_parent pairs =
    check "one canonical parent per child"
      (List.filter (fun (key, _) -> key = Wire.keyword "block/parent") pairs
       = [Wire.keyword "block/parent", Wire.Map [Wire.keyword "db/id", Wire.Int 1]])
  in
  let result =
    Outliner_tree.vec_tree_data ~include_root:false ~db:(Datascript.empty_db ()) ~root:None ~root_id:1
      [ child ]
  in
  check "blocks->vec-tree-data vector" (List.length result = 1);
  (match result with
   | [ Wire.Map pairs ] ->
       check_parent pairs;
       check "blocks->vec-tree-data level"
         (Wire.get "block/level" (Wire.Map pairs) = Some (Wire.Int 1));
       check "blocks->vec-tree-data tx-id dropped"
         (Wire.get "block/tx-id" (Wire.Map pairs) = None)
   | _ -> check "blocks->vec-tree-data vector" false);
  let zoom =
    Outliner_tree.vec_tree_data ~include_root:true ~db:(Datascript.empty_db ())
      ~root:(Some child) ~root_id:2 []
  in
  check "zoom root retains its original parent"
    (Wire.get "block/parent" (List.hd zoom)
     = Wire.get "block/parent" (Ds_wire.transit_of_pulled child));
  let renderer_result =
    Outliner_tree.vec_tree_data ~include_root:false ~db:(Datascript.empty_db ())
      ~keep_block_tx_id:true ~root:None ~root_id:1 [ child ]
  in
  (match renderer_result with
   | [ Wire.Map pairs ] ->
       check_parent pairs;
       check "blocks->vec-tree-data keep-tx-id"
         (Wire.get "block/tx-id" (Wire.Map pairs) = Some (Wire.Int 9))
   | _ -> check "blocks->vec-tree-data keep-tx-id" false)

(* ---------- property_test.cljs remainder ---------- *)

(* cljs (db-test/readable-properties ent) :logseq.property.class/extends
   key — idents of the extends ref ents *)
let readable_extends (e : entity) : string list =
  match readable_property e "logseq.property.class/extends" with
  | Some (Wire.List xs) ->
      List.filter_map (function Wire.String s -> Some s | _ -> None) xs
  | _ -> []

(* (deftest property-with-other-position-default-bottom-rules ...)

   cljs passes property maps to property-with-other-position?; the OCaml
   Display_properties.property_with_other_position takes entities, so
   each case transacts an ident entity with the schema attrs. The block
   arg is unused (like cljs nil) — the property entity is passed. *)
let test_property_with_other_position_default_bottom_rules () =
  let conn = create_conn () in
  let prop_ent attrs =
    let uuid = gen_uuid () in
    transact_maps conn
      [ ([ "block/uuid", Uuid uuid; "block/title", Str "p";
           "block/name", Str "p" ]
         @ attrs) ];
    entity_by_uuid_exn conn uuid
  in
  let check_pos name expected attrs =
    let e = prop_ent attrs in
    check name (Display_properties.property_with_other_position e e = expected)
  in
  check_pos "property-position explicit block-left stays other" true
    [ "db/ident", Kw "user.property/p1"; "logseq.property/type", Kw "number";
      "logseq.property/ui-position", Kw "block-left" ];
  check_pos "property-position number defaults to bottom" true
    [ "db/ident", Kw "user.property/p2"; "logseq.property/type", Kw "number" ];
  check_pos "property-position default no closed values stays normal" false
    [ "db/ident", Kw "user.property/p3"; "logseq.property/type", Kw "default";
      "property/closed-values", Vec [] ];
  (* :property/closed-values [ent] in cljs reads the map key; the OCaml
     impl derives closed values from the block/_closed-value-property
     reverse ref, so a closed-value entity points at the property. *)
  let p4 =
    prop_ent
      [ "db/ident", Kw "user.property/p4"; "logseq.property/type", Kw "default" ]
  in
  transact_maps conn
    [ [ "block/uuid", Uuid (gen_uuid ()); "block/title", Str "cv";
        "block/closed-value-property", Vec [ Kw "block/uuid"; Uuid (uuid_of p4) ] ] ];
  (* re-resolve after the cv tx: lazy entities bind the db snapshot at
     creation, so p4's pre-tx snapshot cannot see the new datom *)
  let p4 = Option.get (entity_at_uuid (db_of conn) (uuid_of p4)) in
  check "property-position default with closed values is bottom"
    (Display_properties.property_with_other_position p4 p4 = true);
  check_pos "property-position url stays normal" false
    [ "db/ident", Kw "user.property/p5"; "logseq.property/type", Kw "url" ];
  check_pos "property-position explicit left stays positioned" true
    [ "db/ident", Kw "user.property/p6"; "logseq.property/type", Kw "url";
      "logseq.property/ui-position", Kw "block-left" ];
  check_pos "property-position explicit properties stays normal" false
    [ "db/ident", Kw "user.property/p7"; "logseq.property/type", Kw "number";
      "logseq.property/ui-position", Kw "properties" ];
  check_pos "property-position many node defaults to bottom" true
    [ "db/ident", Kw "user.property/p8"; "logseq.property/type", Kw "node";
      "db/cardinality", Kw "db.cardinality/many" ];
  check_pos "property-position bidirectional config stays normal" false
    [ "db/ident", Kw "logseq.property.class/enable-bidirectional?";
      "logseq.property/type", Kw "checkbox" ];
  check_pos "property-position block/tags stays normal" false
    [ "db/ident", Kw "block/tags"; "logseq.property/type", Kw "class" ];
  check_pos "property-position class/properties stays normal" false
    [ "db/ident", Kw "logseq.property.class/properties";
      "logseq.property/type", Kw "property" ];
  check_pos "property-position public? stays normal" false
    [ "db/ident", Kw "logseq.property/public?"; "logseq.property/type", Kw "checkbox" ];
  (* cljs (contains? db-property/schema-properties :logseq.property/public?) *)
  check "schema-properties contains public?"
    (List.mem "logseq.property/public?"
       (List.map snd Db_property.schema_properties_map))

(* cljs outliner-property/get-block-positioned-properties — the OCaml
   port returns idents grouped by position instead of property
   entities; asserted equivalently. *)
let positioned_idents_at db eid position =
  Render_snapshot.block_positioned_property_idents_by_position
    ~cache:(Render_snapshot.new_batch_cache ())
    ~tag_ids:(Render_snapshot.tag_ids_of db eid)
    ~own_property_ids:(Render_snapshot.direct_block_property_ids db eid)
    ~direct_value:(fun a -> Property_maps.entity_direct_value db eid a)
    db eid
  |> List.assoc_opt position
  |> Option.value ~default:[]

(* (deftest get-block-positioned-properties-filters-non-public ...) *)
let test_get_block_positioned_properties_filters_non_public () =
  let conn = create_conn_with_blocks () in
  let db = db_of conn in
  let journal_class = ident_ent_exn db "logseq.class/Journal" in
  let idents = positioned_idents_at db journal_class.id "block-below" in
  check "get-block-positioned-properties-filters-non-public public"
    (List.for_all
       (fun ident ->
         match entity db (Ident ident) with
         | Some e -> Ldb.value e "logseq.property/public?" <> Some (Bool false)
         | None -> true)
       idents);
  check "get-block-positioned-properties-filters-non-public title-format"
    (not (List.mem "logseq.property.journal/title-format" idents))

(* (deftest get-block-positioned-properties-keeps-empty-inherited-tag-properties ...) *)
let test_get_block_positioned_properties_keeps_empty_inherited_tag_properties () =
  let conn =
    create_conn_with_blocks
      ~properties:
        [ "authors",
          { default_property with p_type = "node"; p_cardinality_many = true } ]
      ~classes:
        [ "Paper", { default_class with c_class_properties = [ "authors" ] } ]
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks =
              [ { default_block with b_title = Some "paper1"; b_tags = [ "Paper" ] } ] } ]
      ()
  in
  let db = db_of conn in
  let paper1 = Option.get (find_block_by_content db "paper1") in
  let idents = positioned_idents_at db paper1.id "block-below" in
  check "get-block-positioned-properties-keeps-empty-inherited-tag-properties"
    (List.mem "user.property/authors" idents)

(* (deftest extends-cycle ...) *)
let test_extends_cycle () =
  let conn =
    create_conn_with_blocks
      ~classes:
        [ "Class1", default_class; "Class2", default_class;
          "Class3", default_class ]
      ()
  in
  let db = db_of conn in
  let class1 = ident_ent_exn db "user.class/Class1" in
  let class2 = ident_ent_exn db "user.class/Class2" in
  let class3 = ident_ent_exn db "user.class/Class3" in
  Outliner_property.set_block_property conn (Wire.Int class1.id)
    "logseq.property.class/extends" (Wire.Int class2.id);
  Outliner_property.set_block_property conn (Wire.Int class2.id)
    "logseq.property.class/extends" (Wire.Int class3.id);
  (* cljs thrown-with-msg? #"Extends cycle" — OCaml raises
     Notification with i18n-key :class.validation/extends-cycle *)
  expect_notification "extends-cycle"
    ~i18n_key:"class.validation/extends-cycle"
    (fun () ->
      Outliner_property.set_block_property conn (Wire.Int class3.id)
        "logseq.property.class/extends" (Wire.Int class1.id))

(* (deftest extends-redundant-direct-parent-cleanup ...) *)
let test_extends_redundant_direct_parent_cleanup () =
  let conn =
    create_conn_with_blocks
      ~classes:
        [ "A", default_class; "B", default_class;
          "C", { default_class with c_extends = [ "B" ] };
          "D", { default_class with c_extends = [ "A"; "C" ] } ]
      ()
  in
  let db = db_of conn in
  let b = ident_ent_exn db "user.class/B" in
  Outliner_property.set_block_property conn (Wire.Int b.id)
    "logseq.property.class/extends"
    (Wire.Int (ident_ent_exn db "user.class/A").id);
  let d = ident_ent_exn (db_of conn) "user.class/D" in
  check "extends-redundant-direct-parent-cleanup"
    (readable_extends d = [ "user.class/C" ])

(* (deftest extends-redundant-cleanup-with-lookup-ref-parent ...) *)
let test_extends_redundant_cleanup_with_lookup_ref_parent () =
  let conn =
    create_conn_with_blocks
      ~classes:
        [ "A", default_class; "B", default_class;
          "C", { default_class with c_extends = [ "B" ] };
          "D", { default_class with c_extends = [ "A"; "C" ] } ]
      ()
  in
  let db = db_of conn in
  let b = ident_ent_exn db "user.class/B" in
  Outliner_property.set_block_property conn (Wire.Int b.id)
    "logseq.property.class/extends"
    (Wire.Array [ Wire.Keyword "db/ident"; Wire.Keyword "user.class/A" ]);
  let b' = ident_ent_exn (db_of conn) "user.class/B" in
  check "extends-redundant-cleanup-with-lookup-ref-parent B"
    (readable_extends b' = [ "user.class/A" ]);
  let d = ident_ent_exn (db_of conn) "user.class/D" in
  check "extends-redundant-cleanup-with-lookup-ref-parent D"
    (readable_extends d = [ "user.class/C" ])

(* (deftest extends-redundant-cleanup-with-keyword-vector-parents ...) *)
let test_extends_redundant_cleanup_with_keyword_vector_parents () =
  let conn =
    create_conn_with_blocks
      ~classes:
        [ "A", default_class; "B", default_class;
          "C", { default_class with c_extends = [ "A" ] };
          "D", { default_class with c_extends = [ "A"; "B" ] } ]
      ()
  in
  let db = db_of conn in
  let b = ident_ent_exn db "user.class/B" in
  Outliner_property.batch_set_property conn [ Wire.Int b.id ]
    "logseq.property.class/extends"
    (Wire.Array [ Wire.Keyword "user.class/A"; Wire.Keyword "user.class/C" ])
    ();
  let b' = ident_ent_exn (db_of conn) "user.class/B" in
  check "extends-redundant-cleanup-with-keyword-vector-parents B"
    (readable_extends b' = [ "user.class/C" ]);
  let d = ident_ent_exn (db_of conn) "user.class/D" in
  check "extends-redundant-cleanup-with-keyword-vector-parents D"
    (readable_extends d = [ "user.class/B" ])

(* (deftest extends-redundant-direct-parent-cleanup-for-root-reset ...) *)
let test_extends_redundant_direct_parent_cleanup_for_root_reset () =
  let conn =
    create_conn_with_blocks
      ~classes:
        [ "B", default_class;
          "C", { default_class with c_extends = [ "B" ] };
          "D", { default_class with c_extends = [ "logseq.class/Root"; "C" ] } ]
      ()
  in
  let db = db_of conn in
  let b = ident_ent_exn db "user.class/B" in
  Outliner_property.set_block_property conn (Wire.Int b.id)
    "logseq.property.class/extends" (Wire.Keyword "logseq.class/Root");
  let d = ident_ent_exn (db_of conn) "user.class/D" in
  check "extends-redundant-direct-parent-cleanup-for-root-reset"
    (readable_extends d = [ "user.class/C" ])

(* (deftest delete-property-value! ...) *)
let test_delete_property_value () =
  let conn =
    create_conn_with_blocks
      ~classes:
        [ "C1", default_class; "C2", default_class;
          "C3", { default_class with c_extends = [ "C1"; "C2" ] } ]
      ()
  in
  let db = db_of conn in
  Outliner_property.delete_property_value conn (Wire.Keyword "user.class/C3")
    "logseq.property.class/extends"
    (Wire.Int (ident_ent_exn db "user.class/C2").id);
  check "delete-property-value! specific value deleted"
    (readable_extends (ident_ent_exn (db_of conn) "user.class/C3")
     = [ "user.class/C1" ]);
  Outliner_property.delete_property_value conn (Wire.Keyword "user.class/C3")
    "logseq.property.class/extends"
    (Wire.Int (ident_ent_exn db "user.class/C1").id);
  check "delete-property-value! restored to Root"
    (readable_extends (ident_ent_exn (db_of conn) "user.class/C3")
     = [ "logseq.class/Root" ])


(* ---------- page_test.cljs ----------
   All 17 deftests. outliner-page/create! maps to
   Outliner_page.create_bang with a thunked Outliner_page.create (the
   :opts map becomes labelled args). outliner-page/delete! maps to
   Outliner_page.delete_conn.

   LIB BUG (reported): Outliner_page.throw_private_create_page_tag
   raises "Can't create a page with tag #<t>"
   (:class.validation/cant-create-page-with-private-tag); upstream cljs
   page.cljs throws "New page can't set built-in tags: \"<t>\""
   (:page.validation/cant-set-built-in-tags). The
   create-page-with-tag-named-tag assertions keep the cljs-expected
   message and currently fail on the mismatch.

   ENGINE BUG (reported): Outliner_page.create emits
   :block/tags [:logseq.class/Page :logseq.class/Page] (the Page tag
   twice) for a plain page. datascript-ocaml reads any 2-element
   collection whose head is an attribute name as a lookup-ref
   [attr value], so the tx throws "Lookup ref attribute should be
   marked as :db/unique" — cljs datascript resolves each element as
   an ident ref. Blocks create-namespace-pages, create-page, and
   create-page-with-existing-public-tag-reused.

   LIB BUG (reported): Db_validate.validate_db reports errors on
   lib-produced graphs — 183 grouped errors on the seed emitted by
   Sqlite_create_graph.initial_tx_data itself (including 1 on a page
   created via Outliner_page.create) — while cljs
   db-validate/validate-db returns none on a fresh graph. The
   "Graph remains valid" assertions keep the cljs expectation
   (errors = []) and fail until the lib side is fixed. *)

(* outliner-page/create! — create + transact *)
let create_page conn title ?uuid ?tags ?properties ?class_ ?journal
    ?today_journal ?split_namespace ?class_ident_namespace () =
  Outliner_page.create_bang conn title
    ~opts:(fun () ->
      Outliner_page.create (db_of conn) title ?uuid ?tags ?properties
        ?class_ ?journal ?today_journal ?split_namespace
        ?class_ident_namespace ())
    ()

(* parsed-tag — cljs (gp-block/page-name->map title nil true nil
   {:class? true}): a db-less parse produces block/type "page" and no
   :block/tags. The OCaml page_name_to_map always runs db-based, so the
   map is built directly with the same shape. *)
let parsed_tag (title : string) : Wire.t =
  Wire.Map
    [ Wire.Keyword "block/title", Wire.String title
    ; Wire.Keyword "block/name", Wire.String (Ldb.page_name_sanity_lc title)
    ; Wire.Keyword "block/uuid", Wire.Uuid (gen_uuid ())
    ; Wire.Keyword "block/type", Wire.String "page" ]

(* (set (map :block/title (:block/_parent e)))-style helpers *)
let children_titles (e : entity) : string list =
  List.filter_map ent_title (Ldb.ref_ents e "block/_parent")

let tag_idents (e : entity) : string list =
  List.filter_map Ldb.ident_of (Ldb.ref_ents e "block/tags")

(* d/q '[:find [?t-title ...] :where [?b :block/title t]
       [?b :block/tags ?t] [?t :block/title ?t-title]] — titles of tags
   on entities titled [title]. *)
let tag_titles_of_title (db : db) (title : string) : string list =
  match
    Datascript.q_string ~inputs:[ Arg_scalar (Result_value (String title)) ] db
      "[:find [?tt ...] :in $ ?t :where [?b :block/title ?t] \
        [?b :block/tags ?tag] [?tag :block/title ?tt]]"
  with
  | rows ->
      List.filter_map
        (function [ Result_value (String s) ] -> Some s | _ -> None)
        rows

let count_entities_titled (db : db) (title : string) : int =
  match
    Datascript.q_string ~inputs:[ Arg_scalar (Result_value (String title)) ] db
      "[:find [?e ...] :in $ ?t :where [?e :block/title ?t]]"
  with
  | rows -> List.length rows

(* cljs throws ex-info; OCaml raises Notification carrying a :payload
   :message — match on the message text (cljs thrown-with-msg?). *)
let exn_text (e : exn) : string =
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

let str_contains (s : string) (sub : string) : bool =
  let ls = String.length s and lsub = String.length sub in
  let rec loop i =
    i + lsub <= ls && (String.sub s i lsub = sub || loop (i + 1))
  in
  lsub = 0 || loop 0

let throws_with (name : string) (needle : string) (f : unit -> _) : unit =
  let ok =
    (try
       ignore (f ());
       false
     with e -> str_contains (exn_text e) needle)
  in
  check name ok

(* (deftest create-class ...) *)
let test_create_class () =
  let conn = create_conn_with_blocks () in
  ignore (create_page conn "movie" ~class_:true ());
  ignore (create_page conn "Movie" ~class_:true ());
  let db = db_of conn in
  let movie_class = Option.get (Ldb.get_case_page db (String "movie")) in
  let movie_class2 = Option.get (Ldb.get_case_page db (String "Movie")) in
  check "Creates a class" (Ldb.is_class movie_class);
  check "Creates another class with a different case sensitive name"
    (Ldb.is_class movie_class2);
  check "The two classes are not the same" (movie_class.id <> movie_class2.id)

(* (deftest create-namespace-pages ...) *)
let test_create_namespace_pages () =
  let conn =
    create_conn_with_blocks
      ~properties:[ "user.property/property1",
                      { default_property with p_type = "default" } ]
      ~classes:[ "class1", default_class ]
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [] } ]
      ()
  in
  (* Basic valid workflows *)
  let _, child_uuid = create_page conn "foo/bar/baz" ~split_namespace:true () in
  let child_page = entity_by_uuid_exn conn (Option.get child_uuid) in
  let _, child_uuid2 =
    create_page conn "foo/bar/baz2" ~split_namespace:true ()
  in
  let child_page2 = entity_by_uuid_exn conn (Option.get child_uuid2) in
  let _, child_uuid3 =
    create_page conn "c1/c2" ~split_namespace:true ~class_:true ()
  in
  let child_page3 = entity_by_uuid_exn conn (Option.get child_uuid3) in
  let db = db_of conn in
  let library = Option.get (Ldb.get_built_in_page db "Library") in
  let bar = Option.get (Ldb.get_page db (String "bar")) in
  check "Namespace (non-class) pages are added to the Library page"
    (children_titles library = [ "foo" ]);
  check "Child pages are created under the same parent"
    (children_titles bar = [ "baz"; "baz2" ]);
  check "Child page with new parent has correct parents"
    ((match Ldb.ref_ent child_page "block/parent" with
      | Some p ->
          (match Ldb.ref_ent p "block/parent" with
           | Some gp -> [ ent_title gp; ent_title p ]
           | None -> [])
      | None -> [])
     = [ Some "foo"; Some "bar" ]);
  let parents_uuids (e : entity) : string list =
    List.filter_map Entity_view.uuid
      (Entity_view.get_page_parents (Entity_view.of_entity e))
  in
  check "Child page with existing parents has correct parents"
    (parents_uuids child_page = parents_uuids child_page2);
  check "Child class with new parent has correct parents"
    (sort_uniq
       (List.filter_map ent_title (Db_class.get_classes_parents [ child_page3 ]))
     = [ "Root Tag"; "c1" ]);
  ignore (create_page conn "foo/class1/baz3" ~split_namespace:true ());
  check
    "Using an existing class page in a multi-parent namespace doesn't \
     allow a page to have a class parent and instead creates a new page"
    (sort_uniq (tag_titles_of_title (db_of conn) "class1")
     = [ "Page"; "Tag" ]);
  (* Child pages with same name and different parents *)
  ignore (create_page conn "vim/keys" ~split_namespace:true ());
  ignore (create_page conn "emacs/keys" ~split_namespace:true ());
  let db = db_of conn in
  let keys_parents =
    match
      Datascript.q_string db
        "[:find ?pname :where [?b :block/title \"keys\"] \
          [?b :block/parent ?p] [?p :block/title ?pname]]"
    with
    | rows ->
        sort_uniq
          (List.filter_map
             (function
               | [ Result_value (String s) ] -> Some s
               | _ -> None)
             rows)
  in
  check "Two child pages with same name exist and have different parents"
    (keys_parents = [ "emacs"; "vim" ]);
  (* Invalid workflows *)
  throws_with "Page can't have a class parent" "Cannot create"
    (fun () -> create_page conn "class1/page" ~split_namespace:true ());
  throws_with "Page can't have a property parent" "Cannot create"
    (fun () -> create_page conn "property1/page" ~split_namespace:true ());
  throws_with "Class can't have a property parent" "Cannot create"
    (fun () ->
       create_page conn "property1/class" ~split_namespace:true ~class_:true ())

(* Regression: class titles are case-sensitive identities. If both root
   tags exist, a namespaced child must extend the exact-case root rather
   than the oldest case-insensitive :block/name collision. *)
let test_create_namespace_class_uses_exact_case_root () =
  let conn = create_conn_with_blocks () in
  let _, uppercase_uuid = create_page conn "Movie" ~class_:true () in
  let _, lowercase_uuid = create_page conn "movie" ~class_:true () in
  let uppercase = entity_by_uuid_exn conn (Option.get uppercase_uuid) in
  let lowercase = entity_by_uuid_exn conn (Option.get lowercase_uuid) in
  check "case-distinct root tags coexist" (uppercase.id <> lowercase.id);
  let _, drama_uuid =
    create_page conn "movie/Drama" ~split_namespace:true ~class_:true ()
  in
  let drama = entity_by_uuid_exn conn (Option.get drama_uuid) in
  let extends = Ldb.ref_ents drama "logseq.property.class/extends" in
  check "namespaced class extends exact-case root"
    (List.exists (fun parent -> parent.id = lowercase.id) extends);
  check "namespaced class does not extend case-variant root"
    (not (List.exists (fun parent -> parent.id = uppercase.id) extends))

(* Regression: an ordinary page and a root tag may share an exact title.
   A namespaced class must still resolve its root to the same-kind class
   rather than letting the unrelated page capture the namespace. *)
let test_create_namespace_class_prefers_class_root_over_page_collision () =
  let conn = create_conn_with_blocks () in
  let _, ordinary_uuid = create_page conn "movie" () in
  let _, class_uuid = create_page conn "movie" ~class_:true () in
  let ordinary = entity_by_uuid_exn conn (Option.get ordinary_uuid) in
  let class_root = entity_by_uuid_exn conn (Option.get class_uuid) in
  check "same-title ordinary page and root class coexist"
    (ordinary.id <> class_root.id && Ldb.is_class class_root
     && not (Ldb.is_class ordinary));
  let _, drama_uuid =
    create_page conn "movie/Drama" ~split_namespace:true ~class_:true ()
  in
  let drama = entity_by_uuid_exn conn (Option.get drama_uuid) in
  check "namespaced class extends the same-title class root"
    (List.map (fun (parent : entity) -> parent.id)
       (Ldb.ref_ents drama "logseq.property.class/extends")
     = [ class_root.id ])

let test_namespace_page_prefers_page_root () =
  let conn = create_conn_with_blocks () in
  ignore (create_page conn "Topic" ~class_:true ());
  let _, root = create_page conn "Topic" () in
  let _, child = create_page conn "Topic/Child" ~split_namespace:true () in
  let page = entity_by_uuid_exn conn (Option.get child) in
  check "ordinary child belongs to the page despite the older tag"
    (Option.map uuid_of (Ldb.ref_ent page "block/parent") = root)

let test_namespace_import_identity () =
  let conn = create_conn_with_blocks () in
  let _, nested = create_page conn "Projects/Launch" ~split_namespace:true () in
  let _, root = create_page conn "Launch" () in
  let nested = Option.get nested and root = Option.get root in
  let db = db_of conn in
  check "bare link still targets the newer root"
    (Option.map uuid_of (Ldb.get_case_page db (String "Launch")) = Some root);
  let import title attrs expected =
    let page : Datascript.value = Map ((Keyword "block/title", String "Launch") :: attrs) in
    let data : Datascript.value = Map [Keyword "pages-and-blocks", Vector [
      Map [Keyword "page", page;
           Keyword "blocks", Vector [Map [Keyword "block/title", String title]]]]] in
    let db = db_of conn in
    let txs = match Sqlite_export.build_import data db None with
      | Ok txs -> Sqlite_export.import_tx_data txs
      | Error message -> failwith message in
    ignore (Datascript.transact_conn conn (Sqlite_build.tx_ops_of_values db txs));
    let block = Option.get (find_block_by_content (db_of conn) title) in
    check title (Option.map uuid_of (Ldb.ref_ent block "block/page") = Some expected) in
  import "Title only" [] nested;
  import "Root by UUID" [Keyword "block/uuid", Uuid root] root;
  import "Nested by UUID" [Keyword "block/uuid", Uuid nested] nested

let test_namespace_case_sensitive_child () =
  let conn = create_conn_with_blocks () in
  ignore (create_page conn "Topic" ());
  let child name =
    let _, uuid = create_page conn name ~split_namespace:true ~class_:true () in
    entity_by_uuid_exn conn (Option.get uuid)
  in
  let upper = child "Topic/Movie" in
  let lower = child "Topic/movie" in
  check "case-distinct tags share the same parent"
    (upper.id <> lower.id && ent_title lower = Some "movie"
     && Ldb.ref_ids upper "logseq.property.class/extends"
        = Ldb.ref_ids lower "logseq.property.class/extends")

(* (deftest create-page ...) *)
let test_create_page () =
  let conn = create_conn_with_blocks () in
  let _, page_uuid = create_page conn "fooz" () in
  let page = entity_by_uuid_exn conn (Option.get page_uuid) in
  check "Page created correctly" (ent_title page = Some "fooz");
  (* "Creating a case variant of an existing page opens the existing
     page" *)
  let _, foo_uuid = create_page conn "Foo" () in
  let _, foo_lc_uuid = create_page conn "foo" () in
  check "case-variant create opens the existing page"
    (foo_uuid = foo_lc_uuid);
  throws_with "Page can't have '/'n title" "can't include \"/\""
    (fun () -> create_page conn "foo/bar" ());
  throws_with "Page can't have '#' in title" "can't include \"#\""
    (fun () -> create_page conn "foo#bar" ());
  throws_with "Page can't have leading '#' in title" "can't include \"#\""
    (fun () -> create_page conn "#tagstyle" ())

(* (deftest rename-page-rejects-case-variant-of-existing-page ...) *)
let test_rename_page_rejects_case_variant_of_existing_page () =
  let conn = create_conn_with_blocks () in
  let _, foo_uuid = create_page conn "Foo" () in
  let _, bar_uuid = create_page conn "Bar" () in
  let foo = entity_by_uuid_exn conn (Option.get foo_uuid) in
  let bar = entity_by_uuid_exn conn (Option.get bar_uuid) in
  (match
     (try
        Outliner_validate.validate_block_title (db_of conn) "foo"
          (Some bar);
        `no_exn
      with Outliner_validate.Notification w -> `notif w)
   with
   | `no_exn ->
       check "rename to case variant throws a duplicate-name notification"
         false
   | `notif w ->
       let payload = Wire.get "payload" w in
       let key =
         match payload with
         | Some p -> Wire.get "i18n-key" p
         | None -> None
       in
       check "rename refused: :page.validation/duplicate-name"
         (key = Some (Wire.Keyword "page.validation/duplicate-name"));
       let msg =
         match payload with
         | Some p -> (
             match Wire.get "message" p with
             | Some (Wire.String s) -> Some s
             | _ -> None)
         | None -> None
       in
       check "rename refused: message"
         (msg = Some "Another page named \"foo\" already exists."));
  check "Bar keeps its original title" (ent_title bar = Some "Bar");
  check "Foo is unchanged" (ent_title foo = Some "Foo");
  check "The graph still has one page named foo"
    ((match
        Datascript.q_string (db_of conn)
          "[:find [?e ...] :where [?e :block/name \"foo\"]]"
      with
      | rows -> List.length rows)
     = 1);
  (* "A page can be renamed to a case variant of its own title" *)
  Outliner_validate.validate_block_title (db_of conn) "FOO" (Some foo);
  check "own case variant rename allowed" true

(* (deftest create-page-with-tag-named-tag ...) *)
let test_create_page_with_tag_named_tag () =
  let conn = create_conn_with_blocks () in
  let db = db_of conn in
  let built_in_tag = ident_ent_exn db "logseq.class/Tag" in
  throws_with "Creating a page with #Tag must not create a user Tag class"
    "New page can't set built-in tags"
    (fun () -> create_page conn "Foo" ~tags:[ parsed_tag "Tag" ] ());
  check "Page is not created when #Tag is rejected"
    (find_page_by_title db "Foo" = None);
  let db = db_of conn in
  let tag_after = ident_ent_exn db "logseq.class/Tag" in
  check "built-in Tag id unchanged" (built_in_tag.id = tag_after.id);
  check "built-in Tag ident unchanged"
    (Ldb.ident_of tag_after = Some "logseq.class/Tag");
  check "built-in Tag stays built-in" (Ldb.built_in tag_after);
  check "Built-in Tag class is not duplicated"
    (count_entities_titled db "Tag" = 1);
  check "Graph remains valid"
    ((Db_validate.validate_db db).errors = [])

(* (deftest create-page-with-existing-public-and-new-tags ...) *)
let test_create_page_with_existing_public_and_new_tags () =
  let conn = create_conn_with_blocks () in
  let _, foo_uuid = create_page conn "Foo" ~tags:[ parsed_tag "Task" ] () in
  let foo = entity_by_uuid_exn conn (Option.get foo_uuid) in
  let _, bar_uuid = create_page conn "Bar" ~tags:[ parsed_tag "Movie" ] () in
  let bar = entity_by_uuid_exn conn (Option.get bar_uuid) in
  let db = db_of conn in
  let movie = Option.get (find_page_by_title db "Movie") in
  check "Public built-in #Task is reused instead of duplicated"
    (List.mem "logseq.class/Task" (tag_idents foo));
  check "one Task entity" (count_entities_titled db "Task" = 1);
  check "A new user tag is still created" (Ldb.is_class movie);
  check "New tags must not keep file-graph :block/type from a db-less parse"
    (Ldb.value movie "block/type" = None);
  check "Bar tagged with the new class"
    (List.mem (Option.get (Ldb.ident_of movie)) (tag_idents bar));
  check "Graph remains valid after creating a page with a new tag"
    ((Db_validate.validate_db db).errors = [])

(* (deftest create-page-with-public-tag-reuses-existing-page ...) *)
let test_create_page_with_public_tag_reuses_existing_page () =
  let conn = create_conn_with_blocks () in
  let _, foo_uuid = create_page conn "Foo" ~tags:[ parsed_tag "Task" ] () in
  let _, foo_uuid2 = create_page conn "Foo" ~tags:[ parsed_tag "Task" ] () in
  check "A second create of Foo #Task returns the existing page"
    (foo_uuid = foo_uuid2);
  check "A second create must not insert another Foo page"
    (count_entities_titled (db_of conn) "Foo" = 1)

(* (deftest create-pages-with-same-title-and-different-tags ...) *)
let test_create_pages_with_same_title_and_different_tags () =
  let conn =
    create_conn_with_blocks
      ~classes:[ "Kestrel", default_class; "Lantern", default_class ]
      ()
  in
  let db = db_of conn in
  let kestrel = Option.get (find_page_by_title db "Kestrel") in
  let lantern = Option.get (find_page_by_title db "Lantern") in
  let _, kestrel_uuid =
    create_page conn "Juniper" ~tags:[ Wire.Uuid (uuid_of kestrel) ] ()
  in
  let _, lantern_uuid =
    create_page conn "Juniper" ~tags:[ Wire.Uuid (uuid_of lantern) ] ()
  in
  let _, lantern_uuid2 =
    create_page conn "Juniper" ~tags:[ Wire.Uuid (uuid_of lantern) ] ()
  in
  let tag_titles uuid =
    match entity_by_uuid conn (Option.get uuid) with
    | Some e -> sort_uniq (List.filter_map ent_title (Ldb.ref_ents e "block/tags"))
    | None -> []
  in
  check "Same title with a different tag creates a new page"
    (kestrel_uuid <> lantern_uuid);
  check "Both pages share the title"
    (count_entities_titled (db_of conn) "Juniper" = 2);
  check "kestrel page tags" (tag_titles kestrel_uuid = [ "Kestrel"; "Page" ]);
  check "lantern page tags" (tag_titles lantern_uuid = [ "Lantern"; "Page" ]);
  check "Same title and tag reuses the existing tagged page"
    (lantern_uuid = lantern_uuid2);
  let lantern_page =
    entity_by_uuid_exn conn (Option.get lantern_uuid)
  in
  check "Page title uniqueness allows the same title for different tags"
    (try
       Outliner_validate.validate_block_title (db_of conn) "Juniper"
         (Some lantern_page);
       true
     with _ -> false);
  check "Graph remains valid"
    ((Db_validate.validate_db (db_of conn)).errors = [])

(* (deftest create-page-with-page-tag-reuses-page-class ...) *)
let test_create_page_with_page_tag_reuses_page_class () =
  let conn = create_conn_with_blocks () in
  let _, page_uuid = create_page conn "Foo" ~tags:[ parsed_tag "Page" ] () in
  let foo = entity_by_uuid_exn conn (Option.get page_uuid) in
  let db = db_of conn in
  check "foo title" (ent_title foo = Some "Foo");
  check "#Page must reuse the built-in Page class"
    (count_entities_titled db "Page" = 1);
  check "foo has Page tag"
    (List.mem "logseq.class/Page" (tag_idents foo))

(* (deftest create-page-with-resolved-user-tag-titled-tag ...) *)
let test_create_page_with_resolved_user_tag_titled_tag () =
  let conn = create_conn_with_blocks () in
  let _, class_uuid = create_page conn "MyTag" ~class_:true () in
  let my_tag = entity_by_uuid_exn conn (Option.get class_uuid) in
  let my_tag_ident = Option.get (Ldb.ident_of my_tag) in
  let _, foo_uuid =
    create_page conn "Foo"
      ~tags:
        [ Wire.Map
            [ Wire.Keyword "db/ident", Wire.Keyword my_tag_ident
            ; Wire.Keyword "block/title", Wire.String "Tag"
            ; Wire.Keyword "block/uuid", Wire.Uuid (gen_uuid ()) ] ]
      ()
  in
  let foo = entity_by_uuid_exn conn (Option.get foo_uuid) in
  check "An explicit user-class ident is reused even when the title is Tag"
    (List.mem my_tag_ident (tag_idents foo));
  check "Must not resolve a titled-Tag user class to the built-in Tag class"
    (count_entities_titled (db_of conn) "Tag" = 1)

(* (deftest delete-page ...) *)
let test_delete_page () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "D1" };
            blocks = [ { default_block with b_title = Some "b1" } ] } ]
      ()
  in
  let db = db_of conn in
  let d1 = Option.get (Ldb.get_page db (String "D1")) in
  let b1 = Option.get (find_block_by_content db "b1") in
  transact_maps conn
    [ [ "db/id", Int64 b1.id
      ; "block/title", Str ("b1 [[" ^ uuid_of d1 ^ "]]")
      ; "block/refs", Set_ [ Int64 d1.id ] ] ];
  let db = db_of conn in
  let b1' = ent_of_ref_exn db (Entity_id b1.id) in
  check "b1 refs d1" (List.mem d1.id (Ldb.ref_ids b1' "block/refs"));
  ignore
    (Outliner_page.delete_conn conn (uuid_of d1) (Wire.Map []));
  let db = db_of conn in
  let d1' = ent_of_ref_exn db (Entity_id d1.id) in
  let b1' = ent_of_ref_exn db (Entity_id b1.id) in
  let recycle = Option.get (Ldb.get_built_in_page db "Recycle") in
  check "d1 still exists" true;
  check "b1 still exists" true;
  check "d1 parented under Recycle"
    ((match Ldb.ref_ent d1' "block/parent" with
      | Some p -> uuid_of p = uuid_of recycle
      | None -> false));
  check "deleted-at is an int"
    (match Ldb.value d1' "logseq.property/deleted-at" with
     | Some (Int64 _) -> true
     | _ -> false);
  (* f6fc6f78ac: assert the stored :block/title datom keeps the internal
     page ref; :block/raw-title is a derived lookup with no stored datoms *)
  check "b1 title keeps original page ref"
    (Ldb.string_value b1' "block/title"
     = Some ("b1 " ^ Db_content.page_ref (uuid_of d1)));
  check "b1 stores no raw-title datom"
    (Ldb.value b1' "block/raw-title" = None);
  check "b1 still refs d1" (List.mem d1.id (Ldb.ref_ids b1' "block/refs"));
  check "b1 page is d1"
    ((match Ldb.ref_ent b1' "block/page" with
      | Some p -> uuid_of p = uuid_of d1'
      | None -> false))

(* (deftest delete-page-succeeds-when-recycle-missing ...) *)
let test_delete_page_succeeds_when_recycle_missing () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "D-missing" };
            blocks = [] } ]
      ()
  in
  let db = db_of conn in
  let page = Option.get (Ldb.get_page db (String "D-missing")) in
  let recycle = Option.get (Ldb.get_built_in_page db "Recycle") in
  ignore
    (Datascript.transact_conn conn
       [ RetractEntity (Entity_id recycle.id) ]);
  check "recycle is gone"
    (Ldb.get_built_in_page (db_of conn) "Recycle" = None);
  let r =
    Outliner_page.delete_conn conn (uuid_of page) (Wire.Map [])
  in
  check "delete! returned true" (r = Wire.Bool true);
  let db = db_of conn in
  let page' = ent_of_ref_exn db (Entity_id page.id) in
  let recycle' = Option.get (Ldb.get_built_in_page db "Recycle") in
  check "recreated recycle is a page" (Ldb.is_page recycle');
  check "recreated recycle tagged Page"
    (List.mem "logseq.class/Page" (tag_idents recycle'));
  check "page is recycled" (Ldb.recycled page');
  check "page parented under recycle"
    ((match Ldb.ref_ent page' "block/parent" with
      | Some p -> p.id = recycle'.id
      | None -> false))

(* (deftest delete-page-succeeds-when-recycle-untagged ...) *)
let test_delete_page_succeeds_when_recycle_untagged () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "D-untagged" };
            blocks = [] } ]
      ()
  in
  let db = db_of conn in
  let page = Option.get (Ldb.get_page db (String "D-untagged")) in
  let recycle = Option.get (Ldb.get_built_in_page db "Recycle") in
  let page_class = ident_ent_exn db "logseq.class/Page" in
  ignore
    (Datascript.transact_conn conn
       [ Retract (Entity_id recycle.id, "block/tags",
          Some (Ref page_class.id)) ]);
  check "recycle no longer a page"
    (not (Ldb.is_page (ent_of_ref_exn (db_of conn) (Entity_id recycle.id))));
  let r =
    Outliner_page.delete_conn conn (uuid_of page) (Wire.Map [])
  in
  check "delete! returned true" (r = Wire.Bool true);
  let db = db_of conn in
  let page' = ent_of_ref_exn db (Entity_id page.id) in
  let recycle' = ent_of_ref_exn db (Entity_id recycle.id) in
  check "recycle is a page again" (Ldb.is_page recycle');
  check "recycle tagged Page again"
    (List.mem "logseq.class/Page" (tag_idents recycle'));
  check "page is recycled" (Ldb.recycled page');
  check "page parented under recycle"
    ((match Ldb.ref_ent page' "block/parent" with
      | Some p -> p.id = recycle'.id
      | None -> false))

(* (deftest delete-class-page-hard-retracts-page-tree ...) *)
let test_delete_class_page_hard_retracts_page_tree () =
  let conn =
    create_conn_with_blocks ~classes:[ "Movie", default_class ] ()
  in
  let db = db_of conn in
  let class_page = Option.get (Ldb.get_page db (String "Movie")) in
  let child_uuid = gen_uuid () in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :block/title \"class child\" \
            :block/page %d :block/parent %d :block/order \"%s\"}]"
          child_uuid class_page.id class_page.id
          (Db_order.gen_key_from_max ())));
  ignore (Outliner_page.delete_conn conn (uuid_of class_page) (Wire.Map []));
  let db = db_of conn in
  check "class page is gone"
    (entity_at_uuid db (uuid_of class_page) = None);
  check "child is gone" (entity_at_uuid db child_uuid = None)

(* (deftest delete-property-page-hard-retracts-page-tree ...) *)
let test_delete_property_page_hard_retracts_page_tree () =
  let conn =
    create_conn_with_blocks
      ~properties:[ "rating", { default_property with p_type = "number" } ]
      ()
  in
  let db = db_of conn in
  let property_page = ident_ent_exn db "user.property/rating" in
  let child_uuid = gen_uuid () in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :block/title \"property child\" \
            :block/page %d :block/parent %d :block/order \"%s\"}]"
          child_uuid property_page.id property_page.id
          (Db_order.gen_key_from_max ())));
  ignore
    (Outliner_page.delete_conn conn (uuid_of property_page) (Wire.Map []));
  let db = db_of conn in
  check "property page is gone"
    (Datascript.entity db (Ident "user.property/rating") = None);
  check "child is gone" (entity_at_uuid db child_uuid = None)

(* (deftest create-journal ...) *)
let test_create_journal () =
  let conn = create_conn_with_blocks () in
  let _, page_uuid = create_page conn "Dec 16th, 2024" () in
  let page = entity_by_uuid_exn conn (Option.get page_uuid) in
  check "Journal created correctly" (ent_title page = Some "Dec 16th, 2024");
  check "New journal only has Journal tag"
    (tag_idents page = [ "logseq.class/Journal" ])

let test_create_journal_name_uses_current_formatter () =
  let conn = create_conn_with_blocks () in
  ignore
    (Datascript.transact_conn_string conn
       "[[:db/add :logseq.class/Journal :logseq.property.journal/title-format \"yyyy-MM-dd EEEE\"]]");
  let imported =
    Option.get (Gp_block.page_name_to_map "Dec 16th, 2024" (db_of conn) true
                  (Some "yyyy-MM-dd EEEE") ())
  in
  check "Imported journal name follows configured formatter"
    (Block_map.string_attr imported "block/name" = Some "2024-12-16 monday");
  let _, page_uuid = create_page conn "Dec 16th, 2024" () in
  let page = entity_by_uuid_exn conn (Option.get page_uuid) in
  check "Journal title follows configured formatter"
    (ent_title page = Some "2024-12-16 Monday");
  check "Journal name follows configured formatter"
    (Ldb.string_value page "block/name" = Some "2024-12-16 monday")

(* (deftest create-slash-formatted-journal-does-not-create-namespace-pages ...) *)
let test_create_slash_formatted_journal_no_namespace () =
  let conn = create_conn_with_blocks () in
  ignore
    (Datascript.transact_conn_string conn
       "[[:db/add :logseq.class/Journal :logseq.property.journal/title-format \"yyyy/MM/dd\"]]");
  let _, page_uuid =
    create_page conn "May 18th, 2026" ~split_namespace:true ~journal:true ()
  in
  let page = entity_by_uuid_exn conn (Option.get page_uuid) in
  let db = db_of conn in
  check "Journal title follows slash title format"
    (ent_title page = Some "2026/05/18");
  check "Journal page has the standard journal uuid"
    (uuid_of page = Common_uuid.gen_journal_page_uuid 20260518);
  check "Journal title is not split into a year namespace page"
    (Ldb.get_page db (String "2026") = None);
  check "Journal title is not split into a month namespace page"
    (Ldb.get_page db (String "05") = None);
  check "Journal title is not split into a day namespace page"
    (Ldb.get_page db (String "18") = None)

(* ---------- recycle_test.cljs namespace-restore cases (74b61250e3) --
   placed here: they use create_page (defined above in page_test). *)

let entity_in db uuid =
  Datascript.entity db (Lookup_ref ("block/uuid", Uuid uuid))

(* cljs create-namespace-parent-child! *)
let create_namespace_parent_child conn parent_title child_title =
  let _, child_uuid =
    create_page conn (parent_title ^ "/" ^ child_title)
      ~split_namespace:true ()
  in
  let child = entity_by_uuid_exn conn (Option.get child_uuid) in
  let parent = Option.get (Ldb.ref_ent child "block/parent") in
  (parent, child, uuid_of parent, Option.get child_uuid, parent.id)

(* cljs recycle-page! — re-fetches the page entity before recycling *)
let recycle_page_bang conn (page : entity) =
  ldb_transact conn ~outliner_op:"delete-page"
    (Outliner_recycle.recycle_page_tx_data (db_of conn)
       (Option.get (entity_in (db_of conn) (uuid_of page)))
       ())

(* cljs assert-namespace-restored *)
let assert_namespace_restored ~name db parent_uuid child_uuid =
  let parent = entity_in db parent_uuid in
  let child = entity_in db child_uuid in
  check (name ^ " parent exists") (Option.is_some parent);
  check (name ^ " child exists") (Option.is_some child);
  (match parent, child with
   | Some parent, Some child ->
       check (name ^ " parent not recycled")
         (not (Outliner_recycle.recycled parent));
       check (name ^ " child not recycled")
         (not (Outliner_recycle.recycled child));
       check (name ^ " child reattached to parent")
         (match Ldb.ref_ent child "block/parent" with
          | Some p -> p.id = parent.id
          | None -> false);
       check (name ^ " child original-parent cleared")
         (Ldb.value child "logseq.property.recycle/original-parent" = None);
       check (name ^ " child original-order cleared")
         (Ldb.value child "logseq.property.recycle/original-order" = None)
   | _ -> ())

(* (deftest restore-namespace-child-before-parent-reattaches ...) *)
let test_restore_namespace_child_before_parent_reattaches () =
  let conn = create_conn_with_blocks () in
  let parent, child, parent_uuid, child_uuid, parent_id =
    create_namespace_parent_child conn "Foo" "Bar"
  in
  recycle_page_bang conn child;
  recycle_page_bang conn parent;
  check "restore-namespace-child-before-parent child restored"
    (Outliner_recycle.restore conn child_uuid);
  let child' = entity_by_uuid_exn conn child_uuid in
  check "restore-namespace-child-before-parent child not recycled"
    (not (Outliner_recycle.recycled child'));
  check "restore-namespace-child-before-parent child has no parent"
    (Ldb.ref_ent child' "block/parent" = None);
  check "restore-namespace-child-before-parent child keeps original-parent"
    (match
       Ldb.ref_ent child' "logseq.property.recycle/original-parent"
     with
     | Some p -> p.id = parent_id
     | None -> false);
  check "restore-namespace-child-before-parent parent restored"
    (Outliner_recycle.restore conn parent_uuid);
  assert_namespace_restored ~name:"restore-namespace-child-before-parent"
    (db_of conn) parent_uuid child_uuid

(* (deftest restore-namespace-parent-before-child-reattaches ...) *)
let test_restore_namespace_parent_before_child_reattaches () =
  let conn = create_conn_with_blocks () in
  let parent, child, parent_uuid, child_uuid, _ =
    create_namespace_parent_child conn "Foo" "Bar"
  in
  recycle_page_bang conn child;
  recycle_page_bang conn parent;
  check "restore-namespace-parent-first parent restored"
    (Outliner_recycle.restore conn parent_uuid);
  check "restore-namespace-parent-first child restored"
    (Outliner_recycle.restore conn child_uuid);
  assert_namespace_restored ~name:"restore-namespace-parent-first"
    (db_of conn) parent_uuid child_uuid

let test_restore_namespace_child_without_own_deleted_at_is_rejected () =
  let conn = create_conn_with_blocks () in
  let parent, _, parent_uuid, child_uuid, parent_id =
    create_namespace_parent_child conn "Foo" "Bar"
  in
  recycle_page_bang conn parent;
  check "restore-namespace-ancestor-only parent recycled"
    (Outliner_recycle.recycled (entity_by_uuid_exn conn parent_uuid));
  check "restore-namespace-ancestor-only child not recycled"
    (not (Outliner_recycle.recycled (entity_by_uuid_exn conn child_uuid)));
  check "restore-namespace-ancestor-only child restore rejected"
    (not (Outliner_recycle.restore conn child_uuid));
  let child' = entity_by_uuid_exn conn child_uuid in
  check "restore-namespace-ancestor-only child stays attached"
    (match Ldb.ref_ent child' "block/parent" with
     | Some p -> p.id = parent_id
     | None -> false);
  check "restore-namespace-ancestor-only child still has no deleted-at"
    (not (Outliner_recycle.recycled child'))

let test_restore_namespace_page_twice_keeps_parent () =
  let conn = create_conn_with_blocks () in
  let parent, child, parent_uuid, child_uuid, _ =
    create_namespace_parent_child conn "Foo" "Bar"
  in
  recycle_page_bang conn child;
  recycle_page_bang conn parent;
  check "restore-namespace-twice parent restored"
    (Outliner_recycle.restore conn parent_uuid);
  check "restore-namespace-twice child restored"
    (Outliner_recycle.restore conn child_uuid);
  assert_namespace_restored ~name:"restore-namespace-twice first"
    (db_of conn) parent_uuid child_uuid;
  check "restore-namespace-twice second child restore rejected"
    (not (Outliner_recycle.restore conn child_uuid));
  assert_namespace_restored ~name:"restore-namespace-twice second"
    (db_of conn) parent_uuid child_uuid

(* (deftest apply-ops-restore-namespace-child-before-parent-reattaches ...) *)
let test_apply_ops_restore_namespace_child_before_parent_reattaches () =
  let conn = create_conn_with_blocks () in
  let parent, child, parent_uuid, child_uuid, _ =
    create_namespace_parent_child conn "Foo" "Bar"
  in
  recycle_page_bang conn child;
  recycle_page_bang conn parent;
  apply_ops conn
    [ Wire.List
        [ Wire.Keyword "restore-recycled"; Wire.List [ Wire.Uuid child_uuid ] ] ];
  apply_ops conn
    [ Wire.List
        [ Wire.Keyword "restore-recycled"; Wire.List [ Wire.Uuid parent_uuid ] ] ];
  assert_namespace_restored ~name:"apply-ops-restore-namespace"
    (db_of conn) parent_uuid child_uuid

(* (deftest restore-namespace-children-then-parent-reattaches-all ...) *)
let test_restore_namespace_children_then_parent_reattaches_all () =
  let conn = create_conn_with_blocks () in
  let parent, child, parent_uuid, child_uuid, _ =
    create_namespace_parent_child conn "Foo" "Bar"
  in
  let _, baz_uuid =
    create_page conn "Foo/Baz" ~split_namespace:true ()
  in
  let baz_uuid = Option.get baz_uuid in
  let baz = entity_by_uuid_exn conn baz_uuid in
  recycle_page_bang conn child;
  recycle_page_bang conn baz;
  recycle_page_bang conn parent;
  check "restore-namespace-children child restored"
    (Outliner_recycle.restore conn child_uuid);
  check "restore-namespace-children baz restored"
    (Outliner_recycle.restore conn baz_uuid);
  check "restore-namespace-children parent restored"
    (Outliner_recycle.restore conn parent_uuid);
  assert_namespace_restored ~name:"restore-namespace-children bar"
    (db_of conn) parent_uuid child_uuid;
  assert_namespace_restored ~name:"restore-namespace-children baz"
    (db_of conn) parent_uuid baz_uuid;
  let parent' = entity_by_uuid_exn conn parent_uuid in
  check "restore-namespace-children parent has both children"
    (sort_uniq (children_titles parent') = [ "Bar"; "Baz" ])

(* (deftest restore-namespace-parent-skips-child-moved-elsewhere ...) *)
let test_restore_namespace_parent_skips_child_moved_elsewhere () =
  let conn = create_conn_with_blocks () in
  let parent, child, parent_uuid, child_uuid, _ =
    create_namespace_parent_child conn "Foo" "Bar"
  in
  let _, other_uuid = create_page conn "Other" () in
  let other = entity_by_uuid_exn conn (Option.get other_uuid) in
  recycle_page_bang conn child;
  recycle_page_bang conn parent;
  check "restore-moved-child child restored"
    (Outliner_recycle.restore conn child_uuid);
  ignore
    (Datascript.transact_conn conn
       [ Entity
           { db_id = Some (Entity_id child.id)
           ; attrs = [ "block/parent", One_value (Ref other.id) ] } ]);
  check "restore-moved-child parent restored"
    (Outliner_recycle.restore conn parent_uuid);
  let child' = entity_by_uuid_exn conn child_uuid in
  let parent' = entity_by_uuid_exn conn parent_uuid in
  check "restore-moved-child child stays under Other"
    (match Ldb.ref_ent child' "block/parent" with
     | Some p -> p.id = other.id
     | None -> false);
  check "restore-moved-child child original-parent cleared"
    (Ldb.value child' "logseq.property.recycle/original-parent" = None);
  check "restore-moved-child parent not recycled"
    (not (Outliner_recycle.recycled parent'));
  check "restore-moved-child parent not reattached"
    (match Ldb.ref_ent child' "block/parent" with
     | Some p -> p.id <> parent'.id
     | None -> true)

(* page_test.cljs *)
let page_cases : unit Alcotest.test_case list =
  [ Alcotest.test_case "create-class" `Quick test_create_class;
    Alcotest.test_case "create-namespace-pages" `Quick test_create_namespace_pages;
    Alcotest.test_case "create-namespace-class-uses-exact-case-root" `Quick test_create_namespace_class_uses_exact_case_root;
    Alcotest.test_case "create-namespace-class-prefers-class-root-over-page-collision" `Quick test_create_namespace_class_prefers_class_root_over_page_collision;
    Alcotest.test_case "namespace-page-prefers-page-root" `Quick test_namespace_page_prefers_page_root;
    Alcotest.test_case "namespace-import-identity" `Quick test_namespace_import_identity;
    Alcotest.test_case "namespace-case-sensitive-child" `Quick test_namespace_case_sensitive_child;
    Alcotest.test_case "create-page" `Quick test_create_page;
    Alcotest.test_case "rename-page-rejects-case-variant-of-existing-page" `Quick test_rename_page_rejects_case_variant_of_existing_page;
    Alcotest.test_case "create-page-with-tag-named-tag" `Quick test_create_page_with_tag_named_tag;
    Alcotest.test_case "create-page-with-existing-public-and-new-tags" `Quick test_create_page_with_existing_public_and_new_tags;
    Alcotest.test_case "create-page-with-public-tag-reuses-existing-page" `Quick test_create_page_with_public_tag_reuses_existing_page;
    Alcotest.test_case "create-pages-with-same-title-and-different-tags" `Quick test_create_pages_with_same_title_and_different_tags;
    Alcotest.test_case "create-page-with-page-tag-reuses-page-class" `Quick test_create_page_with_page_tag_reuses_page_class;
    Alcotest.test_case "create-page-with-resolved-user-tag-titled-tag" `Quick test_create_page_with_resolved_user_tag_titled_tag;
    Alcotest.test_case "delete-page" `Quick test_delete_page;
    Alcotest.test_case "delete-page-succeeds-when-recycle-missing" `Quick test_delete_page_succeeds_when_recycle_missing;
    Alcotest.test_case "delete-page-succeeds-when-recycle-untagged" `Quick test_delete_page_succeeds_when_recycle_untagged;
    Alcotest.test_case "delete-class-page-hard-retracts-page-tree" `Quick test_delete_class_page_hard_retracts_page_tree;
    Alcotest.test_case "delete-property-page-hard-retracts-page-tree" `Quick test_delete_property_page_hard_retracts_page_tree;
    Alcotest.test_case "create-journal" `Quick test_create_journal;
    Alcotest.test_case "create-journal-name-uses-current-formatter" `Quick test_create_journal_name_uses_current_formatter;
    Alcotest.test_case "create-slash-formatted-journal-does-not-create-namespace-pages" `Quick test_create_slash_formatted_journal_no_namespace ]

let cases : unit Alcotest.test_case list =
  [ Alcotest.test_case "validate-block-title-unique-for-properties" `Quick test_validate_block_title_unique_for_properties;
    Alcotest.test_case "validate-block-title-unique-for-tags" `Quick test_validate_block_title_unique_for_tags;
    Alcotest.test_case "validate-block-title-unique-for-namespaced-pages" `Quick test_validate_block_title_unique_for_namespaced_pages;
    Alcotest.test_case "validate-block-title-unique-for-pages" `Quick test_validate_block_title_unique_for_pages;
    Alcotest.test_case "validate-title-character-boundaries" `Quick test_validate_title_character_boundaries;
    Alcotest.test_case "validate-block-title-unique-checks-all-candidates" `Quick test_validate_block_title_unique_checks_all_candidates;
    Alcotest.test_case "recycle-page-creates-page-tagged-recycle-when-missing" `Quick test_recycle_page_creates_page_tagged_recycle_when_missing;
    Alcotest.test_case "recycle-page-repairs-untagged-recycle" `Quick test_recycle_page_repairs_untagged_recycle;
    Alcotest.test_case "restore-recycled-page-removes-recycle-parent" `Quick test_restore_recycled_page_removes_recycle_parent;
    Alcotest.test_case "permanently-delete-recycled-page-removes-page-and-descendants" `Quick test_permanently_delete_recycled_page_removes_page_and_descendants;
    Alcotest.test_case "permanently-delete-recycled-page-removes-blocks-parented-by-page" `Quick test_permanently_delete_recycled_page_removes_blocks_parented_by_page;
    Alcotest.test_case "permanently-delete-recycled-converted-page-removes-property-value-blocks" `Quick test_permanently_delete_recycled_converted_page_removes_property_value_blocks;
    Alcotest.test_case "gc-recycled-converted-page-removes-property-value-blocks" `Quick test_gc_recycled_converted_page_removes_property_value_blocks;
    Alcotest.test_case "recycle-stores-full-deleted-at-ms" `Quick test_recycle_stores_full_deleted_at_ms;
    Alcotest.test_case "insert-blocks-stores-numeric-timestamps" `Quick test_insert_blocks_stores_numeric_timestamps;
    Alcotest.test_case "asset-insert-placement-tree" `Quick test_asset_insert_placement_tree;
    Alcotest.test_case "gc-keeps-unexpired-recycled-page" `Quick test_gc_keeps_unexpired_recycled_page;
    Alcotest.test_case "permanently-delete-recycled-block-removes-subtree-only" `Quick test_permanently_delete_recycled_block_removes_subtree_only;
    Alcotest.test_case "permanently-delete-recycled-block-removes-corresponding-view-history" `Quick test_permanently_delete_recycled_block_removes_corresponding_view_history;
    Alcotest.test_case "apply-ops-restore-recycled-page-removes-recycle-parent" `Quick test_apply_ops_restore_recycled_page_removes_recycle_parent;
    Alcotest.test_case "apply-ops-permanently-delete-recycled-page-removes-page-and-descendants" `Quick test_apply_ops_permanently_delete_recycled_page;
    Alcotest.test_case "apply-ops-permanently-delete-recycled-block-removes-subtree-only" `Quick test_apply_ops_permanently_delete_recycled_block;
    Alcotest.test_case "restore-namespace-child-before-parent-reattaches" `Quick test_restore_namespace_child_before_parent_reattaches;
    Alcotest.test_case "restore-namespace-parent-before-child-reattaches" `Quick test_restore_namespace_parent_before_child_reattaches;
    Alcotest.test_case "restore-namespace-child-without-own-deleted-at-is-rejected" `Quick test_restore_namespace_child_without_own_deleted_at_is_rejected;
    Alcotest.test_case "restore-namespace-page-twice-keeps-parent" `Quick test_restore_namespace_page_twice_keeps_parent;
    Alcotest.test_case "apply-ops-restore-namespace-child-before-parent-reattaches" `Quick test_apply_ops_restore_namespace_child_before_parent_reattaches;
    Alcotest.test_case "restore-namespace-children-then-parent-reattaches-all" `Quick test_restore_namespace_children_then_parent_reattaches_all;
    Alcotest.test_case "restore-namespace-parent-skips-child-moved-elsewhere" `Quick test_restore_namespace_parent_skips_child_moved_elsewhere;
    Alcotest.test_case "new-graph-should-be-valid" `Quick test_new_graph_should_be_valid ]

(* f6fc6f78ac (deftest insert-blocks-preserves-existing-reference-ids):
   an inserted block whose title refs a page and whose :block/refs already
   names that entity must keep the caller-supplied reference id, not a
   re-allocated one *)
let test_insert_blocks_preserves_existing_reference_ids () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Test" }
          ; blocks =
              [ { default_block with b_title = Some "Target" }
              ; { default_block with b_title = Some "Referenced" } ] } ]
      ()
  in
  let db = db_of conn in
  let target = Option.get (find_block_by_content db "Target") in
  let referenced = Option.get (find_block_by_content db "Referenced") in
  let referenced_uuid = uuid_of referenced in
  let new_uuid = gen_uuid () in
  let opts =
    { Outliner_core.default_insert_opts with
      sibling = true; keep_uuid = true }
  in
  ignore
    (Outliner_core.insert_blocks_conn conn
       [ [ "block/uuid", Uuid new_uuid
         ; "block/title", String (Db_content.page_ref referenced_uuid)
         ; "block/refs", List [ Ref referenced.id ] ] ]
       (Block_map.of_entity target) opts []);
  let inserted = entity_by_uuid_exn conn new_uuid in
  check "insert keeps explicit reference ids"
    (List.map uuid_of (Ldb.ref_ents inserted "block/refs")
     = [ referenced_uuid ])

let test_apply_outdent_modes () =
  List.iter (fun logical ->
    let conn = create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Outdent modes" }
          ; blocks = [ { default_block with b_title = Some "parent"
              ; b_children =
                  [ { default_block with b_title = Some "before" }
                  ; { default_block with b_title = Some "selected"
                      ; b_children = [ { default_block with b_title = Some "own" } ] }
                  ; { default_block with b_title = Some "after" } ] } ] } ] ()
    in
    let selected = find_block conn "selected" in
    let opts = Wire.Map [ Wire.Keyword "logical-outdenting?", Wire.Bool logical ] in
    apply_ops conn
      [ Wire.List [ Wire.Keyword "indent-outdent-blocks"
          ; Wire.List [ Wire.List [ Wire.Uuid (uuid_of selected) ]; Wire.Bool false; opts ] ] ];
    let parent = find_block conn "parent" in
    let selected = find_block conn "selected" in
    let own = find_block conn "own" in
    let after = find_block conn "after" in
    check "outdent preserves existing subtree"
      (Option.map (fun e -> e.id) (Ldb.ref_ent own "block/parent") = Some selected.id);
    check "outdent mode controls following sibling adoption"
      (Option.map (fun e -> e.id) (Ldb.ref_ent after "block/parent")
       = Some (if logical then parent.id else selected.id))
  ) [ false; true ]

let test_outdent_mixed_depth_selection () =
  let block ?(children = []) title =
    { default_block with b_title = Some title; b_children = children }
  in
  List.iter
    (fun logical ->
      let conn = create_conn_with_blocks
        ~pages_and_blocks:
          [ { page = { default_page with pg_title = Some "Outline" }
            ; blocks =
                [ block ~children:[ block "a1"; block ~children:[ block "a2x" ] "a2" ] "a"
                ; block "b"; block "c"; block "d" ] } ] ()
      in
      let selected = List.map (fun name -> Wire.Uuid (uuid_of (find_block conn name))) [ "a2x"; "b" ] in
      let opts = Wire.Map [ Wire.Keyword "logical-outdenting?", Wire.Bool logical ] in
      apply_ops conn
        [ Wire.List [ Wire.Keyword "indent-outdent-blocks"
            ; Wire.List [ Wire.List selected; Wire.Bool false; opts ] ] ];
      let children (parent : entity) =
        Ldb.sort_by_order (Ldb.ref_ents parent "block/_parent")
        |> List.filter_map ent_title
      in
      let mode = if logical then "logical outdent" else "direct outdent" in
      Alcotest.(check (list string)) (mode ^ " keeps page-level siblings")
        [ "a"; "b"; "c"; "d" ] (children (Option.get (find_page conn "Outline")));
      Alcotest.(check (list string)) (mode ^ " moves the deeply nested block up once")
        [ "a1"; "a2"; "a2x" ] (children (find_block conn "a")))
    [ false; true ]

(* op_test.cljs *)
let op_cases : unit Alcotest.test_case list =
  [ Alcotest.test_case "outdent-mixed-depth-selection" `Quick test_outdent_mixed_depth_selection
  ; Alcotest.test_case "apply-outdent-modes" `Quick test_apply_outdent_modes
  ; Alcotest.test_case "insert-blocks-preserves-existing-reference-ids" `Quick test_insert_blocks_preserves_existing_reference_ids;
    Alcotest.test_case "toggle-reaction-op" `Quick test_toggle_reaction_op;
    Alcotest.test_case "toggle-reaction-anonymous-op" `Quick test_toggle_reaction_anonymous_op;
    Alcotest.test_case "collapse-expand-blocks-op" `Quick test_collapse_expand_blocks_op;
    Alcotest.test_case "resolve-indent-outdent-parent-original-test" `Quick test_resolve_indent_outdent_parent_original;
    Alcotest.test_case "apply-ops-plugin-property-sequence-test" `Quick test_apply_ops_plugin_property_sequence;
    Alcotest.test_case "remove-block-property-op-rejects-lookup-ref-block-id-test" `Quick test_remove_block_property_op_rejects_lookup_ref_block_id;
    Alcotest.test_case "insert-after-long-form-block-continues-long-form" `Quick test_insert_after_long_form_block_continues_long_form;
    Alcotest.test_case "direct-plugin-many-page-property-appends-values-test" `Quick test_direct_plugin_many_page_property_appends_values;
    Alcotest.test_case "apply-template-op-resolves-dynamic-variables-test" `Quick test_apply_template_op_resolves_dynamic_variables;
    Alcotest.test_case "apply-tagged-template-to-blank-target" `Quick test_apply_tagged_template_to_blank_target;
    Alcotest.test_case "apply-ops-requires-uuid-block-ids-and-keyword-property-ids-test" `Quick test_apply_ops_requires_uuid_block_ids_and_keyword_property_ids ]

(* pipeline_test.cljs *)
let pipeline_cases : unit Alcotest.test_case list =
  [ Alcotest.test_case "block-content-refs" `Quick test_block_content_refs;
    Alcotest.test_case "db-rebuild-block-refs-for-query-block" `Quick test_db_rebuild_block_refs_for_query_block;
    Alcotest.test_case "db-rebuild-block-refs-removes-recursive-self-ref" `Quick test_db_rebuild_block_refs_removes_recursive_self_ref;
    Alcotest.test_case "bulk-block-refs-preserve-datetime-and-content-rules" `Quick test_bulk_block_refs_preserve_datetime_and_content_rules ]

(* tree_test.cljs *)
let tree_cases : unit Alcotest.test_case list =
  [ Alcotest.test_case "blocks->vec-tree-data-preserves-caller-field-policy" `Quick test_blocks_vec_tree_data_preserves_caller_field_policy ]

(* (deftest upsert-property-converts-plain-page ...) *)
let test_upsert_property_converts_plain_page () =
  let conn = create_conn_with_blocks () in
  let _, page_uuid = create_page conn "PlainPage" () in
  let page = entity_by_uuid_exn conn (Option.get page_uuid) in
  let property =
    Outliner_property.upsert_property conn None
      (Wire.Map [ Wire.Keyword "logseq.property/type", Wire.Keyword "default" ])
      ~property_name:(Some "PlainPage")
      ~properties:[ "db/id", Wire.Int page.id ]
  in
  let converted =
    Option.get (Ldb.ent_of_id (db_of conn) page.id)
  in
  check "upsert-property-converts-plain-page returns property"
    (Ldb.is_property property);
  check "upsert-property-converts-plain-page same entity"
    (converted.id = page.id);
  check "upsert-property-converts-plain-page is property"
    (Ldb.is_property converted);
  check "upsert-property-converts-plain-page page tag dropped"
    (not (Ldb.internal_page converted))

(* (deftest upsert-property-refuses-namespaced-page ...) *)
let test_upsert_property_refuses_namespaced_page () =
  let conn = create_conn_with_blocks () in
  let _, bar_uuid = create_page conn "Foo/Bar" ~split_namespace:true () in
  let bar = entity_by_uuid_exn conn (Option.get bar_uuid) in
  let foo = Option.get (Ldb.get_page (db_of conn) (String "foo")) in
  let convert_error (page : entity) property_name =
    try
      ignore
        (Outliner_property.upsert_property conn None
           (Wire.Map
              [ Wire.Keyword "logseq.property/type", Wire.Keyword "default" ])
           ~property_name:(Some property_name)
           ~properties:[ "db/id", Wire.Int page.id ]);
      None
    with Outliner_validate.Notification w -> Some w
  in
  let check_refusal name (page : entity) property_name =
    match convert_error page property_name with
    | Some w ->
        check (name ^ " notification type")
          (Wire.get "type" w = Some (Wire.Keyword "notification"));
        check (name ^ " i18n-key")
          (match Wire.get "payload" w with
           | Some p ->
               Wire.get "i18n-key" p
               = Some (Wire.Keyword "page.convert/page-to-property-namespaced")
           | None -> false);
        let page' = Option.get (Ldb.ent_of_id (db_of conn) page.id) in
        check (name ^ " still page") (Ldb.internal_page page');
        check (name ^ " not property") (not (Ldb.is_property page'))
    | None -> check (name ^ " threw notification") false
  in
  (* "Namespace child" *)
  check_refusal "upsert-property-refuses child" bar "Bar";
  (* "Namespace root" *)
  check_refusal "upsert-property-refuses root" foo "Foo"

(* property_test.cljs remainder (the first 20 deftests are in
   test_db_native.ml's endpoint group) *)
let property_cases : unit Alcotest.test_case list =
  [ Alcotest.test_case "property-with-other-position-default-bottom-rules" `Quick test_property_with_other_position_default_bottom_rules;
    Alcotest.test_case "get-block-positioned-properties-filters-non-public" `Quick test_get_block_positioned_properties_filters_non_public;
    Alcotest.test_case "get-block-positioned-properties-keeps-empty-inherited-tag-properties" `Quick test_get_block_positioned_properties_keeps_empty_inherited_tag_properties;
    Alcotest.test_case "extends-cycle" `Quick test_extends_cycle;
    Alcotest.test_case "extends-redundant-direct-parent-cleanup" `Quick test_extends_redundant_direct_parent_cleanup;
    Alcotest.test_case "extends-redundant-cleanup-with-lookup-ref-parent" `Quick test_extends_redundant_cleanup_with_lookup_ref_parent;
    Alcotest.test_case "extends-redundant-cleanup-with-keyword-vector-parents" `Quick test_extends_redundant_cleanup_with_keyword_vector_parents;
    Alcotest.test_case "extends-redundant-direct-parent-cleanup-for-root-reset" `Quick test_extends_redundant_direct_parent_cleanup_for_root_reset;
    Alcotest.test_case "delete-property-value!" `Quick test_delete_property_value;
    Alcotest.test_case "upsert-property-converts-plain-page" `Quick test_upsert_property_converts_plain_page;
    Alcotest.test_case "upsert-property-refuses-namespaced-page" `Quick test_upsert_property_refuses_namespaced_page ]

(* core_test uses value ctors heavily; re-open so they win over
   Db_test_util.edn's same-named ctors. *)
open Datascript

(* ---------- core_test.cljs ----------
   All 16 deftests ported.
   Notes:
   - cljs passes :end-order-state [:known stale-order] in
     insert-blocks-does-not-trust-stale-right-order — the key is dead in
     cljs (never destructured); both impls consult the live right
     sibling, so the OCaml port needs no such field.
   - cljs delete-blocks! takes {:deleted-by-uuid u}; OCaml
     delete_blocks has no per-op deleted-by arg — the opt is dropped
     (the asserted hard retractions don't depend on it).
   - cljs throws ex-info/js/Error; OCaml raises
     Outliner_validate.Notification — asserts are on the message text.
   Known lib/engine bugs red-lining cases here (reported, no workarounds):
   - 'Lookup ref attribute should be marked as :db/unique:
     [:logseq.class/Page :logseq.class/Page]' — lib emits a duplicated
     block/tags ref pair that datascript-ocaml reads as a lookup-ref
     (engine; insert-blocks-reuses-page-* cases).
   - Negative db/id tempids: lib maps 'Int64 n' to 'Entity_id n' in
     block_map.ml/db_transact.ml/outliner_core.ml regardless of sign, so
     {:db/id -1} in tx data fails 'entity id must not be negative' inside
     apply_tx (insert-blocks-resolves-journal-class-tagged-refs).
   - Block_map.of_entity writes db/id as 'Ref e.id' while
     mget_int/int_attr only matches 'Int' — filter_top_level_blocks and
     save_block's db/id read miss it (test-delete-page-with-outliner-core).
   - OCaml get_target_block does not re-resolve target-block through
     d/entity like cljs core.cljs get-target-block does, so an entity
     captured before a tag tx reads stale block/tags
     (move-blocks-protects-comment-blocks last two asserts).
   - Db_validate.validate_db is stricter than cljs on entities written
     by faithful tx data (range-comments Comments area kept after a
     partial delete fails validation; same family as the 183-error seed
     divergence). *)

(* cljs outliner-core/insert-blocks! *)
let insert_blocks_bang conn (blocks : Block_map.t list)
    (target_bm : Block_map.t) ?(opts = Outliner_core.default_insert_opts)
    () : unit =
  ignore (Outliner_core.insert_blocks_conn conn blocks target_bm opts [])

(* cljs outliner-core/delete-blocks! *)
let delete_blocks_bang conn (blocks : entity list) () : unit =
  ignore
    (Outliner_core.delete_blocks_conn conn
       (List.map Block_map.of_entity blocks)
       [])

(* cljs outliner-core/move-blocks! *)
let move_blocks_bang conn (blocks : entity list) (target : entity)
    ?(opts = Outliner_core.default_insert_opts) () : unit =
  Outliner_core.move_blocks_conn conn blocks target opts []

(* cljs outliner-core/save-block! *)
let save_block_bang conn (block : Block_map.t) () : unit =
  ignore
    (Outliner_core.save_block_conn conn block
       Outliner_core.default_save_opts [])

let bm_string (m : Block_map.t) (a : attr) : string option =
  match List.assoc_opt a m with Some (String s) -> Some s | _ -> None

let bm_uuid (m : Block_map.t) (a : attr) : string option =
  match List.assoc_opt a m with Some (Uuid u) -> Some u | _ -> None

(* (into {} [:block/uuid ...])-style nested map as a value *)
let bm_as_value (m : Block_map.t) : value =
  Datascript.Map (List.map (fun (a, v) -> Datascript.Keyword a, v) m)

(* (:block/uuid (first (:block/refs bm))) *)
let first_ref_uuid (m : Block_map.t) (a : attr) : string option =
  match (List.assoc_opt a m : value option) with
  | Some (Datascript.List (Datascript.Map kvs :: _))
  | Some (Datascript.Vector (Datascript.Map kvs :: _)) ->
      List.find_map
        (fun (k, v) ->
          match k, v with
          | (Datascript.Keyword "block/uuid" | Datascript.String "block/uuid")
          , Datascript.Uuid u ->
              Some u
          | _ -> None)
        kvs
  | _ -> None

(* cljs test's page-uuids-named *)
let page_uuids_named (db : db) (title : string) : string list =
  Datascript.q_string db
    ~inputs:
      [ Arg_scalar (Result_value (String (Ldb.page_name_sanity_lc title))) ]
    "[:find [?uuid ...] :in $ ?name :where [?e :block/name ?name] \
      [?e :block/uuid ?uuid] [?e :block/tags :logseq.class/Page]]"
  |> List.filter_map (function
       | [ Result_value (Uuid u) ] -> Some u
       | [ Result_value (String u) ] -> Some u
       | _ -> None)

(* (deftest insert-blocks-does-not-trust-stale-right-order ...)
   cljs passes :end-order-state [:known stale-order]; that key is dead in
   cljs too (insert-blocks never destructures it) — both impls always
   consult the live right sibling, which is what this test proves. *)
let test_insert_blocks_does_not_trust_stale_right_order () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks =
              [ { default_block with b_title = Some "target" };
                { default_block with b_title = Some "original right" } ] } ]
      ()
  in
  let opts =
    { Outliner_core.default_insert_opts with
      sibling = true; keep_uuid = true }
  in
  insert_blocks_bang conn
    [ [ "block/uuid", Uuid (gen_uuid ())
      ; "block/title", String "concurrent right" ] ]
    (Block_map.of_entity
       (Option.get (find_block_by_content (db_of conn) "target")))
    ~opts ();
  let db = db_of conn in
  let target = Option.get (find_block_by_content db "target") in
  let current_right = Option.get (Ldb.get_right_sibling target) in
  let _r, blocks =
    Outliner_core.insert_blocks db
      [ [ "block/uuid", Uuid (gen_uuid ())
        ; "block/title", String "inserted" ] ]
      (Block_map.of_entity target) opts
  in
  let inserted_order =
    match bm_string (List.hd blocks) "block/order" with
    | Some s -> s
    | None -> ""
  in
  let right_order =
    match Ldb.string_value current_right "block/order" with
    | Some s -> s
    | None -> ""
  in
  check "insert stale-right current-right"
    (Ldb.string_value current_right "block/title" = Some "concurrent right");
  check "insert stale-right order before current right"
    (String.compare inserted_order right_order < 0)

(* (deftest insert-blocks-finds-right-order-on-1k-sibling-page ...) *)
let test_insert_blocks_finds_right_order_on_1k_sibling_page () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks =
              List.init 1000 (fun i ->
                  { default_block with
                    b_title = Some (Printf.sprintf "block %d" i) }) } ]
      ()
  in
  let db = db_of conn in
  let target = Option.get (find_block_by_content db "block 0") in
  let target_bm = Block_map.of_entity target in
  let insert () =
    Outliner_core.insert_blocks db
      [ [ "block/uuid", Uuid (gen_uuid ())
        ; "block/title", String "inserted" ] ]
      target_bm
      { Outliner_core.default_insert_opts with
        sibling = true; keep_uuid = true }
  in
  ignore (insert ());
  let started = Unix.gettimeofday () in
  let _r, blocks = insert () in
  let elapsed_ms = (Unix.gettimeofday () -. started) *. 1000. in
  let right = Option.get (Ldb.get_right_sibling target) in
  let inserted_order =
    match bm_string (List.hd blocks) "block/order" with
    | Some s -> s
    | None -> ""
  in
  let right_order =
    match Ldb.string_value right "block/order" with
    | Some s -> s
    | None -> ""
  in
  check "inserted before right sibling"
    (String.compare inserted_order right_order < 0);
  check "1k sibling insertion order lookup under 100ms" (elapsed_ms < 100.)

(* (deftest blocks-with-level-handles-10k-deep-tree ...) *)
let test_blocks_with_level_handles_10k_deep_tree () =
  let blocks : Block_map.t list =
    List.init 10000 (fun i ->
        let id = i + 1 in
        [ "db/id", Int64 (Int64.of_int id)
        ; "block/uuid", Uuid (string_of_int id)
        ; "block/parent"
        , Datascript.Map [ Datascript.Keyword "db/id", Int64 (Int64.of_int (id - 1)) ] ])
  in
  let started = Unix.gettimeofday () in
  let result = Outliner_core.blocks_with_level blocks in
  let elapsed_ms = (Unix.gettimeofday () -. started) *. 1000. in
  check "first block level is 1"
    (Block_map.attr_value (List.hd result) "block/level" = Some (Int64 1L));
  check "last block level is 10000"
    (Block_map.attr_value
       (List.nth result 9999) "block/level"
     = Some (Int64 10000L));
  check "10k level calculation under 250ms" (elapsed_ms < 250.)

(* (deftest existing-inline-class-uses-its-canonical-uuid ...) *)
let test_existing_inline_class_uses_its_canonical_uuid () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [] } ]
      ()
  in
  let class_uuid = gen_uuid () in
  let parsed_uuid = gen_uuid () in
  let ref_map =
    Datascript.Map
      [ Datascript.Keyword "block/type", String "page"
      ; Datascript.Keyword "block/name", String "existing"
      ; Datascript.Keyword "block/title", String "Existing"
      ; Datascript.Keyword "block/uuid", Uuid parsed_uuid ]
  in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:db/ident :user.class/existing :block/name \"existing\" \
            :block/title \"Existing\" :block/uuid #uuid \"%s\" \
            :block/tags :logseq.class/Tag}]"
          class_uuid));
  let block, page_txs =
    Outliner_core.resolve_page_refs (db_of conn)
      [ "block/title", String ("#[[" ^ parsed_uuid ^ "]]")
      ; "block/refs", Datascript.List [ ref_map ]
      ; "block/tags", Datascript.List [ ref_map ] ]
  in
  check "no page txs" (page_txs = []);
  check "title rewritten to canonical uuid"
    (bm_string block "block/title"
     = Some ("#[[" ^ class_uuid ^ "]]"));
  check "ref uuid is the canonical class uuid"
    (first_ref_uuid block "block/refs" = Some class_uuid);
  check "tag uuid is the canonical class uuid"
    (first_ref_uuid block "block/tags" = Some class_uuid)

let save_block_with_stale_cached_ref ~reuse_id =
  let sibling = gen_uuid () in
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "target" };
            blocks = [ { default_block with b_title = Some "anchor" }
                     ; { default_block with b_title = Some "merged"; b_uuid = Some sibling } ] } ]
      ()
  in
  let anchor = Option.get (find_block_by_content (db_of conn) "anchor") in
  let target_uuid = gen_uuid () in
  ignore (create_page conn "Cached Ref" ~uuid:target_uuid ());
  let old_target = entity_by_uuid_exn conn target_uuid in
  ignore
    (Datascript.transact_conn conn
       [ RetractEntity (Entity_id old_target.id) ]);
  ignore (create_page conn "Cached Ref" ~uuid:target_uuid ());
  let new_target = entity_by_uuid_exn conn target_uuid in
  check "fixture rebinds the same uuid to a new entity id"
    (new_target.id <> old_target.id);
  if reuse_id then
    ignore
      (Datascript.transact_conn conn
         [ Add (Entity_id old_target.id, "block/uuid", Uuid (gen_uuid ())) ]);
  let cached_ref =
    Datascript.Map
      [ Datascript.String "db/id", Int64 (Int64.of_int old_target.id)
      ; Datascript.String "block/uuid", (if reuse_id then String target_uuid else Uuid target_uuid)
      ; Datascript.String "block/title", String "Cached Ref"
      ; Datascript.String "block/name", String "cached ref" ]
  in
  let input =
    [ "block/uuid", Uuid (uuid_of anchor)
    ; "block/title", String ("[[" ^ target_uuid ^ "]]")
    ; "block/refs", Datascript.List [ cached_ref ] ]
  in
  save_block_bang conn input ();
  let saved = entity_by_uuid_exn conn (uuid_of anchor) in
  check "only the rebound entity id is stored"
    (Ldb.ref_ids saved "block/refs" = [ new_target.id ]);
  let merged_title = "merged [[" ^ target_uuid ^ "]]" in
  let merged_input = Block_map.put input "block/title" (String merged_title) in
  ignore (Outliner_op.apply_ops conn
    (Wire.List
       [ Wire.List [ Wire.Keyword "delete-blocks"; Wire.List
           [ Wire.List [ Wire.Uuid sibling ]; Wire.Map [] ] ]
       ; Wire.List [ Wire.Keyword "save-block"; Wire.List
           [ Ds_wire.transit_of_value (bm_as_value merged_input); Wire.Map [] ] ] ])
    (Wire.Map [ Wire.Keyword "outliner-op", Wire.Keyword "delete-blocks" ]));
  let merged = entity_by_uuid_exn conn (uuid_of anchor) in
  check "a merge retains the sole link to the empty page"
    (Ldb.string_value merged "block/title" = Some merged_title
     && Ldb.ref_ids merged "block/refs" = [ new_target.id ]);
  let upload =
    Outliner_op_construct.sanitize_block_payload (db_of conn)
      (Ds_wire.transit_of_value (bm_as_value input))
  in
  check "the upload records the stable UUID instead of the cached id"
    (Wire.get "block/refs" upload
     = Some (Wire.Set [ Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid target_uuid ] ]));
  ignore (Datascript.transact_conn conn [ RetractEntity (Entity_id new_target.id) ]);
  let title = "edited [[" ^ target_uuid ^ "]]" in
  save_block_bang conn (Block_map.put input "block/title" (String title)) ();
  let edited = entity_by_uuid_exn conn (uuid_of anchor) in
  check "deleting the target preserves the edit without a dangling reference"
    (Ldb.string_value edited "block/title" = Some title
     && Ldb.ref_ids edited "block/refs" = []);
  let pending_uuid = gen_uuid () in
  let pending =
    Datascript.Map
      [ Datascript.Keyword "db/id", Int64 (-1L)
      ; Datascript.Keyword "block/uuid", Uuid pending_uuid
      ; Datascript.Keyword "block/title", String "Pending target"
      ; Datascript.Keyword "block/page", Ref (Option.get (Ldb.ref_ent anchor "block/page")).id
      ; Datascript.Keyword "block/parent", Ref anchor.id
      ; Datascript.Keyword "block/order", String "a0"
      ; Datascript.Keyword "block/created-at", Int64 1700000000000L
      ; Datascript.Keyword "block/updated-at", Int64 1700000000000L ]
  in
  save_block_bang conn
    [ "block/uuid", Uuid (uuid_of anchor)
    ; "block/title", String ("[[" ^ pending_uuid ^ "]]")
    ; "block/refs", Datascript.List [ pending ] ]
    ();
  let created = entity_by_uuid_exn conn pending_uuid in
  check "temporary reference maps still create their target"
    (Ldb.string_value created "block/title" = Some "Pending target"
     && Ldb.ref_ids (entity_by_uuid_exn conn (uuid_of anchor)) "block/refs" = [ created.id ])

let test_save_block_collapses_stale_cached_ref_maps () =
  save_block_with_stale_cached_ref ~reuse_id:false;
  save_block_with_stale_cached_ref ~reuse_id:true

(* (deftest insert-blocks-reuses-page-created-after-reference-parsing ...)
   cljs gp-block/page-name->map -> Outliner_page.page_name_to_map. *)
let test_insert_blocks_reuses_page_created_after_reference_parsing () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [ { default_block with b_title = Some "host" } ] } ]
      ()
  in
  let parsed_ref =
    Outliner_page.page_name_to_map "Esc Dup" (db_of conn) true
      (Some "MMM do, yyyy") ()
  in
  let parsed_uuid =
    match Wire.get "block/uuid" parsed_ref with
    | Some (Wire.Uuid u) -> u
    | _ -> ""
  in
  let _page_uuid, existing_uuid_opt = create_page conn "Esc Dup" () in
  let existing_uuid = Option.get existing_uuid_opt in
  let host = Option.get (find_block_by_content (db_of conn) "host") in
  let result, blocks =
    Outliner_core.insert_blocks (db_of conn)
      [ [ "block/uuid", Uuid (gen_uuid ())
        ; "block/title", String ("[[" ^ parsed_uuid ^ "]]")
        ; "block/raw-title", String ("[[" ^ parsed_uuid ^ "]]")
        ; "block/refs"
        , Datascript.List [ bm_as_value (Block_map.of_transit parsed_ref) ] ] ]
      (Block_map.of_entity host)
      { Outliner_core.default_insert_opts with
        sibling = true; keep_uuid = true }
  in
  ignore (Datascript.transact_conn conn result.tx_data);
  check "one Esc Dup page exists"
    (page_uuids_named (db_of conn) "Esc Dup" = [ existing_uuid ]);
  let first = List.hd blocks in
  check "title rewritten to existing uuid"
    (bm_string first "block/title"
     = Some ("[[" ^ existing_uuid ^ "]]"));
  check "raw-title rewritten to existing uuid"
    (bm_string first "block/raw-title"
     = Some ("[[" ^ existing_uuid ^ "]]"));
  check "ref uuid is the existing page uuid"
    (first_ref_uuid first "block/refs" = Some existing_uuid)

(* (deftest insert-blocks-reuses-page-when-ref-tags-are-a-scalar-keyword ...) *)
let test_insert_blocks_reuses_page_when_ref_tags_are_a_scalar_keyword () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [ { default_block with b_title = Some "host" } ] } ]
      ()
  in
  let _page_uuid, existing_uuid_opt = create_page conn "Esc Dup" () in
  let existing_uuid = Option.get existing_uuid_opt in
  let parsed_uuid = gen_uuid () in
  let host = Option.get (find_block_by_content (db_of conn) "host") in
  let result, blocks =
    Outliner_core.insert_blocks (db_of conn)
      [ [ "block/uuid", Uuid (gen_uuid ())
        ; "block/title", String ("[[" ^ parsed_uuid ^ "]]")
        ; "block/raw-title", String ("[[" ^ parsed_uuid ^ "]]")
        ; "block/refs"
        , Datascript.List
            [ Datascript.Map
                [ Datascript.Keyword "block/uuid", Uuid parsed_uuid
                ; Datascript.Keyword "block/title", String "Esc Dup"
                ; Datascript.Keyword "block/name", String "esc dup"
                ; Datascript.Keyword "block/tags"
                , Datascript.Keyword "logseq.class/Page" ] ] ] ]
      (Block_map.of_entity host)
      { Outliner_core.default_insert_opts with
        sibling = true; keep_uuid = true }
  in
  ignore (Datascript.transact_conn conn result.tx_data);
  check "one Esc Dup page exists"
    (page_uuids_named (db_of conn) "Esc Dup" = [ existing_uuid ]);
  check "ref uuid is the existing page uuid"
    (first_ref_uuid (List.hd blocks) "block/refs" = Some existing_uuid)

(* (deftest insert-blocks-resolves-journal-class-tagged-refs ...) *)
let test_insert_blocks_resolves_journal_class_tagged_refs () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [ { default_block with b_title = Some "host" } ] } ]
      ()
  in
  let journal_title = "Dec 16th, 2024" in
  let journal_day = 20241216 in
  let canonical_uuid = Common_uuid.gen_journal_page_uuid journal_day in
  let journal_ref page_uuid =
    Datascript.Map
      [ Datascript.Keyword "block/uuid", Uuid page_uuid
      ; Datascript.Keyword "block/title", String journal_title
      ; Datascript.Keyword "block/name"
      , String (Ldb.page_name_sanity_lc journal_title)
      ; Datascript.Keyword "block/journal-day", Int64 (Int64.of_int journal_day)
      ; Datascript.Keyword "block/tags"
      , Datascript.List [ Datascript.Keyword "logseq.class/Journal" ] ]
  in
  let host = Option.get (find_block_by_content (db_of conn) "host") in
  let journal_datoms db =
    List.length
      (List.of_seq
         (Datascript.datoms db Avet ~a:"block/journal-day"
            ~v:(Int64 (Int64.of_int journal_day)) ()))
  in
  let insert_ref page_uuid =
    let result, blocks =
      Outliner_core.insert_blocks (db_of conn)
        [ [ "block/uuid", Uuid (gen_uuid ())
          ; "block/title", String ("[[" ^ page_uuid ^ "]]")
          ; "block/raw-title", String ("[[" ^ page_uuid ^ "]]")
          ; "block/refs", Datascript.List [ journal_ref page_uuid ] ] ]
        (Block_map.of_entity host)
        { Outliner_core.default_insert_opts with
          sibling = true; keep_uuid = true }
    in
    ignore (Datascript.transact_conn conn result.tx_data);
    blocks
  in
  let parsed_uuid = gen_uuid () in
  let blocks = insert_ref parsed_uuid in
  let journal =
    Option.get (Ldb.get_journal_page_by_day (db_of conn) journal_day)
  in
  check "parsed uuid differs from canonical" (parsed_uuid <> canonical_uuid);
  check "journal gets canonical uuid"
    (Option.map uuid_of (Some journal) = Some canonical_uuid);
  check "one journal-day datom" (journal_datoms (db_of conn) = 1);
  check "journal tagged Journal class"
    (List.filter_map Ldb.ident_of (Ldb.ref_ents journal "block/tags")
     = [ "logseq.class/Journal" ]);
  check "ref uuid is canonical"
    (first_ref_uuid (List.hd blocks) "block/refs" = Some canonical_uuid);
  let parsed_uuid2 = gen_uuid () in
  let blocks2 = insert_ref parsed_uuid2 in
  let journal2 =
    Option.get (Ldb.get_journal_page_by_day (db_of conn) journal_day)
  in
  check "existing journal reused" (uuid_of journal2 = canonical_uuid);
  check "still one journal-day datom" (journal_datoms (db_of conn) = 1);
  check "second ref uuid is canonical"
    (first_ref_uuid (List.hd blocks2) "block/refs" = Some canonical_uuid)

(* ========== src/test/logseq/outliner/paste_refs_test.cljs ==========
   1:1 translations of the 5 deftests: pasting blocks whose :block/refs
   repeat the same new-page ref (e.g. an OG-exported page that links
   [[internet]] many times) must create one page; case-distinct class
   refs (#Movie vs #movie) still create both. *)

(* cljs (d/q '[:find [?e ...] :in $ ?name :where [?e :block/name ?name]]) *)
let eids_named (db : db) (name : string) : entity_id list =
  Datascript.q_string db
    ~inputs:[ Arg_scalar (Result_value (String name)) ]
    "[:find [?e ...] :in $ ?name :where [?e :block/name ?name]]"
  |> List.filter_map (function
       | [ Result_entity id ] -> Some id
       | [ Result_value (Int64 id) ] -> Datascript.Util.int64_to_int id
       | _ -> None)

let page_count (db : db) (name : string) : int = List.length (eids_named db name)

(* cljs page-ref-map — a new-page ref map like paste.cljs produces for an
   unresolved [[title]]: file-style :block/type "page" with a fresh uuid
   per occurrence. *)
let page_ref_map (title : string) : value =
  Datascript.Map
    [ Datascript.Keyword "block/uuid", Uuid (gen_uuid ())
    ; Datascript.Keyword "block/title", String title
    ; Datascript.Keyword "block/name", String title
    ; Datascript.Keyword "block/type", String "page" ]

(* the test's class-ref — same but :block/name lower-cased *)
let class_ref_map (title : string) : value =
  Datascript.Map
    [ Datascript.Keyword "block/uuid", Uuid (gen_uuid ())
    ; Datascript.Keyword "block/title", String title
    ; Datascript.Keyword "block/name", String (Unicode.lowercase title)
    ; Datascript.Keyword "block/type", String "page" ]

(* cljs paste-opts *)
let paste_opts : Outliner_core.insert_opts =
  { Outliner_core.default_insert_opts with
    sibling = true
  ; outliner_op = Some "paste"
  ; outliner_real_op = Some "paste-text"
  ; keep_uuid = true }

(* cljs paste-blocks! *)
let paste_blocks conn (blocks : Block_map.t list) : unit =
  let target =
    Option.get (find_block_by_content (db_of conn) "anchor")
  in
  insert_blocks_bang conn blocks (Block_map.of_entity target)
    ~opts:paste_opts ()

(* cljs conn-with-target *)
let conn_with_target () =
  Db_test_util.create_conn_with_blocks
    ~pages_and_blocks:
      [ { page = { default_page with pg_title = Some "target" };
          blocks = [ { default_block with b_title = Some "anchor" } ] } ]
    ()

(* uuids of a block's :block/refs entities, deduped *)
let ref_uuid_set (block : entity) : string list =
  Ldb.ref_ents block "block/refs"
  |> List.filter_map (fun r -> Ldb.uuid_value r "block/uuid")
  |> List.sort_uniq String.compare

let test_insert_same_block_repeated_page_refs_creates_one_page () =
  let conn = conn_with_target () in
  paste_blocks conn
    [ [ "block/uuid", Uuid (gen_uuid ())
      ; "block/title", String "see [[internet]] and [[internet]]"
      ; "block/refs"
      , Datascript.List [ page_ref_map "internet"; page_ref_map "internet" ] ] ];
  check "one internet page" (page_count (db_of conn) "internet" = 1);
  let block =
    Option.get
      (find_block_by_content (db_of conn)
         "see [[internet]] and [[internet]]")
  in
  check "one ref uuid" (List.length (ref_uuid_set block) = 1)

(* Canonical save-block input from the LUI editor is already parsed: the
   title contains [[uuid]] links and each missing page ref carries the
   original title plus a fresh uuid. Namespace refs must create their
   parent chain rather than validating the slash-bearing full path as one
   flat page title. *)
let test_save_block_resolves_namespaced_page_refs () =
  let inline_ref title uuid =
    Datascript.Map
      [ Datascript.String "block/uuid", Uuid uuid
      ; Datascript.String "block/title", String title
      ; Datascript.String "block/name", String (Unicode.lowercase title)
      ; Datascript.String "block/tags"
      , Datascript.Vector [ Datascript.Keyword "logseq.class/Page" ] ]
  in
  let conn_with_anchor () =
    let conn = conn_with_target () in
    let anchor = Option.get (find_block_by_content (db_of conn) "anchor") in
    (conn, uuid_of anchor)
  in
  let save_inline conn block_uuid uuid page_title =
    save_block_bang conn
      [ "block/uuid", Uuid block_uuid
      ; "block/title", String ("[[" ^ uuid ^ "]]")
      ; "block/refs", Datascript.List [ inline_ref page_title uuid ] ]
      ()
  in
  let conn, block_uuid = conn_with_anchor () in
  let parent_uuid = gen_uuid () in
  save_inline conn block_uuid parent_uuid "R21/Parent";
  let parent = Option.get (Ldb.get_page (db_of conn) (String "R21/Parent")) in
  check "save-block namespaced ref keeps requested leaf uuid"
    (Ldb.uuid_value parent "block/uuid" = Some parent_uuid);
  check "save-block namespaced ref creates its namespace parent"
    (match Ldb.ref_ent parent "block/parent" with
     | Some p -> ent_title p = Some "R21"
     | None -> false);
  let saved = entity_by_uuid_exn conn block_uuid in
  check "save-block links the namespaced leaf ref"
    (List.map uuid_of (Ldb.ref_ents saved "block/refs") = [ parent_uuid ]);

  (* A later edit generates another fresh uuid for the same typed name;
     resolution must reuse the existing namespace leaf and rewrite the
     title instead of creating a duplicate. *)
  let duplicate_uuid = gen_uuid () in
  save_inline conn block_uuid duplicate_uuid "R21/Parent";
  let saved = entity_by_uuid_exn conn block_uuid in
  check "save-block reuses existing namespaced page"
    (Ldb.string_value saved "block/title" = Some ("[[" ^ parent_uuid ^ "]]")
     && List.map uuid_of (Ldb.ref_ents saved "block/refs") = [ parent_uuid ]);
  check "save-block does not duplicate an existing namespaced page"
    (page_count (db_of conn) "parent" = 1);

  let conn2, block_uuid2 = conn_with_anchor () in
  let leaf_uuid = gen_uuid () in
  save_inline conn2 block_uuid2 leaf_uuid "R21/Parent/Leaf";
  let leaf = Option.get (Ldb.get_page (db_of conn2) (String "R21/Parent/Leaf")) in
  check "save-block multi-level namespaced ref keeps requested leaf uuid"
    (Ldb.uuid_value leaf "block/uuid" = Some leaf_uuid);
  check "save-block multi-level namespaced ref creates parent chain"
    ((match Ldb.ref_ent leaf "block/parent" with
      | Some p -> (
          match Ldb.ref_ent p "block/parent" with
          | Some gp -> [ ent_title gp; ent_title p ]
          | None -> [])
      | None -> [])
     = [ Some "R21"; Some "Parent" ]);

  throws_with "direct slash page titles remain invalid" "can't include \"/\""
    (fun () -> create_page conn "Direct/Invalid" ())

let canonical_inline_ref title uuid =
  Datascript.Map
    [ Datascript.String "block/uuid", Uuid uuid
    ; Datascript.String "block/title", String title
    ; Datascript.String "block/name", String (Unicode.lowercase title)
    ; Datascript.String "block/tags"
    , Datascript.Vector [ Datascript.Keyword "logseq.class/Page" ] ]

let save_canonical_inline_refs conn block_uuid refs =
  let title =
    refs
    |> List.map (fun (_, uuid) -> "[[" ^ uuid ^ "]]")
    |> String.concat " "
  in
  save_block_bang conn
    [ "block/uuid", Uuid block_uuid
    ; "block/title", String title
    ; "block/refs", Datascript.List (List.map fst refs) ]
    ()

let test_paste_overlapping_namespace_refs () =
  let parent = "Projects/Launch" and child = "Projects/Launch/Notes" in
  let paste class_ paths =
    let conn = conn_with_target () in
    let block_uuid = gen_uuid () in
    let refs = List.map (fun path ->
      if class_ then class_ref_map path else canonical_inline_ref path (gen_uuid ())) paths in
    let link uuid = (if class_ then "#" else "") ^ Page_ref.to_page_ref uuid in
    let title = String.concat " " (List.map (fun r ->
      link (Option.get (Outliner_core.uuid_of_value r))) refs) in
    let block = [ "block/uuid", Uuid block_uuid; "block/title", String title
        ; "block/refs", Datascript.List refs ]
        @ (if class_ then [ "block/tags", Datascript.List refs ] else []) in
    let target = Option.get (find_block_by_content (db_of conn) "anchor") in
    let tx, _ = Outliner_core.insert_blocks (db_of conn) [ block ]
        (Block_map.of_entity target) paste_opts in
    (* Allocate another entity first so the final IDs differ from the snapshot. *)
    let extra =
      Entity { db_id = None; attrs = [ "block/uuid", One_value (Uuid (gen_uuid ())) ] }
    in
    ignore (Datascript.transact_conn conn (extra :: tx.tx_data));
    let db = db_of conn in
    let page name =
      check ("one " ^ name) (page_count db name = 1);
      Option.get (Ldb.ent_of_id db (List.hd (eids_named db name)))
    in
    let launch = page "launch" and notes = page "notes" in
    let expected = List.map (fun path ->
      link (uuid_of (if path = parent then launch else notes))) paths in
    let saved = entity_by_uuid_exn conn block_uuid in
    check "pasted block title uses committed UUIDs"
      (ent_title saved = Some (String.concat " " expected));
    let attr = if class_ then "logseq.property.class/extends" else "block/parent" in
    check "pasted namespace links share one parent" (Ldb.ref_ids notes attr = [ launch.id ]);
    let targets = List.sort String.compare [ uuid_of launch; uuid_of notes ] in
    check "pasted block links both pages" (ref_uuid_set saved = targets);
    if class_ then
      check "pasted block has both tags"
        (List.sort String.compare (List.map uuid_of (Ldb.ref_ents saved "block/tags")) = targets)
  in
  List.iter (fun paths -> paste false paths; paste true paths)
    [ [ child; parent ]; [ parent; child ] ]

let test_save_block_namespace_uuid_leaf () =
  let conn = conn_with_target () in
  let block = Option.get (find_block_by_content (db_of conn) "anchor") in
  let missing = gen_uuid () and leaf = gen_uuid () and sibling = gen_uuid () in
  let path = "Project/" ^ missing in
  save_canonical_inline_refs conn (uuid_of block)
    [ canonical_inline_ref path leaf, leaf
    ; canonical_inline_ref "Project/Notes" sibling, sibling
    ; Datascript.Vector [ Datascript.Keyword "block/uuid"; Uuid missing ], missing ];
  check "the dangling lookup does not drop a namespaced page or its parent"
    (ref_uuid_set (entity_by_uuid_exn conn (uuid_of block))
     = List.sort String.compare [ leaf; sibling ]);
  check "the UUID leaf is still attached to Project"
    (Option.map uuid_of (Ldb.get_page (db_of conn) (String path)) = Some leaf)

let test_save_block_independent_paths () =
  List.iter (fun (first, second) ->
    let conn = conn_with_target () in
    let block = Option.get (find_block_by_content (db_of conn) "anchor") in
    let a = gen_uuid () and b = gen_uuid () in
    let save a b =
      save_canonical_inline_refs conn (uuid_of block)
        [ canonical_inline_ref first a, a; canonical_inline_ref second b, b ]
    in
    save a b;
    let check_refs () =
      let db = db_of conn in
      let saved = entity_by_uuid_exn conn (uuid_of block) in
      let display = Render_snapshot.renderer_display_title db
          (Ldb.value saved "block/title") saved.id in
      check "the rendered title keeps both paths"
        (display = Some ("[[" ^ first ^ "]] [[" ^ second ^ "]]"));
      List.iter (fun (path, uuid) ->
        if not (String.contains path '/') then
          check ("resolve exact title on edit: " ^ path)
            (Option.map uuid_of (Ldb.get_case_page db (String path)) = Some uuid);
        check ("resolve " ^ path)
          (Option.map uuid_of (Endpoint_block.resolve_block_entity db (String path))
           = Some uuid)) [ first, a; second, b ];
      check (first ^ " and " ^ second ^ " keep distinct targets")
        (ref_uuid_set (entity_by_uuid_exn conn (uuid_of block))
         = List.sort String.compare [ a; b ])
    in
    check_refs ();
    save (gen_uuid ()) (gen_uuid ());
    check_refs ())
    [ "Home/Work/Notes", "Work/Notes"; "Work/Notes", "Home/Work/Notes"
    ; "Projects/Alpha", "Alpha"; "Alpha", "Projects/Alpha" ]

let test_save_block_reuses_class_leaf () =
  let conn = conn_with_target () in
  let block = Option.get (find_block_by_content (db_of conn) "anchor") in
  let save () =
    let tag = class_ref_map "Topic/Child" in
    let u = Option.get (Outliner_core.uuid_of_value tag) in
    save_block_bang conn
      [ "block/uuid", Uuid (uuid_of block)
      ; "block/title", String ("#[[" ^ u ^ "]]")
      ; "block/refs", Datascript.List [ tag ]
      ; "block/tags", Datascript.List [ tag ] ] ();
    u
  in
  let leaf = save () in
  let check_leaf () =
    let saved = entity_by_uuid_exn conn (uuid_of block) in
    check "saved tag and link both point to the child"
      (List.map uuid_of (Ldb.ref_ents saved "block/tags") = [ leaf ]
       && List.mem leaf (ref_uuid_set saved)
       && ent_title saved = Some ("#[[" ^ leaf ^ "]]"));
    let child = entity_by_uuid_exn conn leaf in
    check "child extends only Topic"
      (List.map ent_title (Ldb.ref_ents child "logseq.property.class/extends")
       = [ Some "Topic" ])
  in
  check_leaf ();
  ignore (save ());
  check_leaf ()

let test_save_block_namespaced_ref_matches_parent_identity () =
  let conn = conn_with_target () in
  let block_uuid = uuid_of (Option.get (find_block_by_content (db_of conn) "anchor")) in
  let _ = create_page conn "Home/Work/Notes" ~split_namespace:true () in
  let home_leaf = Option.get (Ldb.get_page (db_of conn) (String "Home/Work/Notes")) in
  let leaf_uuid = gen_uuid () in
  save_canonical_inline_refs conn block_uuid
    [ canonical_inline_ref "School/Work/Notes" leaf_uuid, leaf_uuid ];
  check "school namespace leaf exists"
    (Ldb.get_page (db_of conn) (String "School/Work/Notes") <> None);
  let school_leaf =
    Option.get (Ldb.get_page (db_of conn) (String "School/Work/Notes"))
  in
  check "same-name leaf under another namespace is not captured"
    (school_leaf.id <> home_leaf.id);
  check "distinct namespaced ref keeps requested leaf uuid"
    (Ldb.uuid_value school_leaf "block/uuid" = Some leaf_uuid);
  check "distinct namespaced ref has its own parent chain"
    ((match Ldb.ref_ent school_leaf "block/parent" with
      | Some work -> (
          match Ldb.ref_ent work "block/parent" with
          | Some school -> [ ent_title school; ent_title work ]
          | None -> [])
      | None -> [])
     = [ Some "School"; Some "Work" ]);
  check "same-name namespace segments stay distinct"
    (page_count (db_of conn) "work" = 2
     && page_count (db_of conn) "notes" = 2)

let test_save_block_sibling_namespaced_refs_share_parent () =
  let conn = conn_with_target () in
  let block_uuid = uuid_of (Option.get (find_block_by_content (db_of conn) "anchor")) in
  let alpha_uuid = gen_uuid () in
  let beta_uuid = gen_uuid () in
  save_canonical_inline_refs conn block_uuid
    [ canonical_inline_ref "Projects/Alpha" alpha_uuid, alpha_uuid
    ; canonical_inline_ref "Projects/Beta" beta_uuid, beta_uuid ];
  let alpha = Option.get (Ldb.get_page (db_of conn) (String "Projects/Alpha")) in
  let beta = Option.get (Ldb.get_page (db_of conn) (String "Projects/Beta")) in
  check "one shared namespace parent"
    (page_count (db_of conn) "projects" = 1);
  check "sibling leaves use the same parent"
    (match Ldb.ref_ent alpha "block/parent", Ldb.ref_ent beta "block/parent" with
     | Some a, Some b -> a.id = b.id && ent_title a = Some "Projects"
     | _ -> false);
  check "sibling leaves keep their requested uuids"
    (Ldb.uuid_value alpha "block/uuid" = Some alpha_uuid
     && Ldb.uuid_value beta "block/uuid" = Some beta_uuid);

  (* Once the parent exists in the committed db, a later overlapping save
     must reuse it as well. *)
  let gamma_uuid = gen_uuid () in
  save_canonical_inline_refs conn block_uuid
    [ canonical_inline_ref "Projects/Gamma" gamma_uuid, gamma_uuid ];
  let gamma = Option.get (Ldb.get_page (db_of conn) (String "Projects/Gamma")) in
  check "sequential overlapping save does not duplicate the parent"
    (page_count (db_of conn) "projects" = 1);
  check "sequential overlapping save uses the existing parent"
    (match Ldb.ref_ent alpha "block/parent", Ldb.ref_ent gamma "block/parent" with
     | Some a, Some g -> a.id = g.id
     | _ -> false)

(* The first segment of a namespace path denotes a root page. A nested
   leaf that merely shares the segment title must not capture the root
   position, no matter which reference the speculative snapshot
   populated first: both reference orders must build the same two
   independent hierarchies. *)
let test_save_block_nested_leaf_does_not_capture_namespace_root () =
  [ "nested-first", [ "Projects/Alpha"; "Alpha/Beta"; "Alpha" ]
  ; "root-first", [ "Alpha/Beta"; "Projects/Alpha"; "Alpha" ] ]
  |> List.iter (fun (label, titles) ->
       let conn = conn_with_target () in
       let block_uuid =
         uuid_of (Option.get (find_block_by_content (db_of conn) "anchor"))
       in
       let uuids = List.map (fun title -> title, gen_uuid ()) titles in
       let refs =
         List.map
           (fun (title, uuid) -> canonical_inline_ref title uuid, uuid)
           uuids
       in
       save_canonical_inline_refs conn block_uuid refs;
       let db = db_of conn in
       check (label ^ ": one shared Projects root")
         (page_count db "projects" = 1);
       check (label ^ ": nested and root Alpha stay independent")
         (page_count db "alpha" = 2);
       check (label ^ ": exactly one Beta leaf")
         (page_count db "beta" = 1);
       let beta_uuid = List.assoc "Alpha/Beta" uuids in
       let leaf_uuid = List.assoc "Projects/Alpha" uuids in
       let beta =
         match eids_named db "beta" with
         | [ id ] -> Option.get (Ldb.ent_of_id db id)
         | _ -> failwith "expected exactly one beta"
       in
       check (label ^ ": Beta leaf keeps its requested uuid")
         (Ldb.uuid_value beta "block/uuid" = Some beta_uuid);
       let beta_parent =
         Option.get (Ldb.ref_ent beta "block/parent")
       in
       check (label ^ ": the bare link uses the same root as Beta")
         (List.mem (uuid_of beta_parent)
            (ref_uuid_set (entity_by_uuid_exn conn block_uuid)));
       check (label ^ ": Beta nests under a root Alpha")
         (ent_title beta_parent = Some "Alpha"
          && (match Ldb.ref_ent beta_parent "block/parent" with
              | None -> true
              | Some grandparent -> Ldb.is_library grandparent));
       let nested_alpha =
         eids_named db "alpha"
         |> List.filter_map (Ldb.ent_of_id db)
         |> List.find (fun e ->
              match Ldb.ref_ent e "block/parent" with
              | Some parent -> ent_title parent = Some "Projects"
              | None -> false)
       in
       check (label ^ ": nested Alpha leaf keeps its requested uuid")
         (Ldb.uuid_value nested_alpha "block/uuid" = Some leaf_uuid);
       check (label ^ ": nested Alpha has no Beta child")
         (Ldb.reverse_attr_values db nested_alpha.id "block/_parent"
          |> List.filter_map (function Ref id -> Ldb.ent_of_id db id | _ -> None)
          |> List.for_all (fun child -> ent_title child <> Some "Beta")))

(* Top-level tags extend the Root Tag class. That extension is the class
   analogue of a page whose parent is the Library, so it must not make the
   tag ineligible as the root of a namespace path. *)
let test_namespaced_class_ref_reuses_root_tag () =
  let conn = conn_with_target () in
  let _, root_uuid = create_page conn "Topic" ~class_:true () in
  let root_uuid = Option.get root_uuid in
  let root = entity_by_uuid_exn conn root_uuid in
  check "top-level tag extends Root Tag"
    (List.filter_map Ldb.ident_of
       (Ldb.ref_ents root "logseq.property.class/extends")
     = [ "logseq.class/Root" ]);
  let leaf_uuid = gen_uuid () in
  let class_ref =
    Datascript.Map
      [ Datascript.Keyword "block/uuid", Uuid leaf_uuid
      ; Datascript.Keyword "block/title", String "Topic/Child"
      ; Datascript.Keyword "block/name", String "topic/child"
      ; Datascript.Keyword "block/type", String "page" ]
  in
  let _block, page_txs =
    Outliner_core.resolve_page_refs (db_of conn)
      [ "block/title", String ("#[[" ^ leaf_uuid ^ "]]")
      ; "block/refs", Datascript.List [ class_ref ]
      ; "block/tags", Datascript.List [ class_ref ] ]
  in
  ignore (Datascript.transact_conn conn page_txs);
  let db = db_of conn in
  check "namespaced ref does not duplicate the root tag"
    (page_count db "topic" = 1);
  let child =
    match eids_named db "child" with
    | [ id ] -> Option.get (Ldb.ent_of_id db id)
    | _ -> failwith "expected exactly one Child tag"
  in
  check "namespaced child keeps its requested uuid"
    (Ldb.uuid_value child "block/uuid" = Some leaf_uuid);
  check "namespaced child extends the original root tag"
    (List.map (fun (parent : entity) -> parent.id)
       (Ldb.ref_ents child "logseq.property.class/extends")
     = [ root.id ])

(* A custom journal title can collide with an ordinary page title. General
   page lookup resolves the collision in favor of the ordinary page; root
   namespace resolution must use the same identity instead of whichever
   matching entity has the lower eid. *)
let test_save_block_namespaced_root_prefers_ordinary_page_over_custom_journal () =
  let conn = conn_with_target () in
  let journal_uuid = gen_uuid () in
  let ordinary_uuid = gen_uuid () in
  transact_maps conn
    [ Db_test_util.
        [ "block/uuid", Uuid journal_uuid
        ; "block/name", Str "shared"
        ; "block/title", Str "Shared"
        ; "block/journal-day", Int64 20240102
        ; "block/tags", Set_ [ Kw "logseq.class/Journal" ]
        ; "block/created-at", Int64 1
        ; "block/updated-at", Int64 1 ] ];
  transact_maps conn
    [ Db_test_util.
        [ "block/uuid", Uuid ordinary_uuid
        ; "block/name", Str "shared"
        ; "block/title", Str "Shared"
        ; "block/tags", Set_ [ Kw "logseq.class/Page" ]
        ; "block/created-at", Int64 2
        ; "block/updated-at", Int64 2 ] ];
  let ordinary = entity_by_uuid_exn conn ordinary_uuid in
  check "ordinary page wins the colliding name lookup"
    (Ldb.first_page_by_name (db_of conn) "Shared" = Some ordinary.id);
  let block_uuid =
    uuid_of (Option.get (find_block_by_content (db_of conn) "anchor"))
  in
  let leaf_uuid = gen_uuid () in
  save_canonical_inline_refs conn block_uuid
    [ canonical_inline_ref "Shared/Leaf" leaf_uuid, leaf_uuid ];
  let leaf =
    Option.get (Ldb.get_page (db_of conn) (String "Shared/Leaf"))
  in
  check "journal collision does not duplicate the ordinary root"
    (page_count (db_of conn) "shared" = 2);
  check "namespaced leaf keeps its requested uuid"
    (Ldb.uuid_value leaf "block/uuid" = Some leaf_uuid);
  check "namespaced leaf uses the ordinary root page"
    (match Ldb.ref_ent leaf "block/parent" with
     | Some parent -> parent.id = ordinary.id
     | None -> false)

let test_paste_namespace_and_parent () =
  let conn = conn_with_target () in
  let block_uuid = gen_uuid () in
  let notes = gen_uuid () and launch = gen_uuid () in
  let block =
    [ "block/uuid", Uuid block_uuid
    ; "block/title", String ("[[" ^ notes ^ "]] [[" ^ launch ^ "]]")
    ; "block/refs", Datascript.List
        [ canonical_inline_ref "Projects/Launch/Notes" notes
        ; canonical_inline_ref "Projects/Launch" launch ] ]
  in
  let db = db_of conn in
  let _, txs = Outliner_core.resolve_page_refs db ~base_db:db block in
  check "paste never writes to speculative entity IDs"
    (not (List.exists (function
        | Entity { db_id = Some (Entity_id id); _ } -> id > 0 && Ldb.ent_of_id db id = None
        | _ -> false) txs));
  paste_blocks conn [block];
  let db = db_of conn in
  let parent = Option.get (Ldb.get_page db (String "Projects/Launch")) in
  let child = Option.get (Ldb.get_page db (String "Projects/Launch/Notes")) in
  check "paste reuses the parent created by the longer link"
    (page_count db "launch" = 1
     && ref_uuid_set (entity_by_uuid_exn conn block_uuid)
        = List.sort String.compare [uuid_of parent; uuid_of child])

let test_insert_cross_block_repeated_page_refs_creates_one_page () =
  let conn = conn_with_target () in
  paste_blocks conn
    [ [ "block/uuid", Uuid (gen_uuid ())
      ; "block/title", String "see [[internet]]"
      ; "block/refs", Datascript.List [ page_ref_map "internet" ] ]
    ; [ "block/uuid", Uuid (gen_uuid ())
      ; "block/title", String "again [[internet]]"
      ; "block/refs", Datascript.List [ page_ref_map "internet" ] ] ];
  check "one internet page" (page_count (db_of conn) "internet" = 1)

let test_insert_case_distinct_class_refs_creates_both () =
  let check_pair (upper, lower) =
    check "page lookup uses one canonical name"
      (Ldb.page_name_sanity_lc upper = lower);
    let conn = conn_with_target () in
    let title = "#" ^ upper ^ " and #" ^ lower in
    paste_blocks conn
      [ [ "block/uuid", Uuid (gen_uuid ())
        ; "block/title", String title
        ; "block/tags", Datascript.List [ class_ref_map upper; class_ref_map lower ]
        ; "block/refs", Datascript.List [ class_ref_map upper; class_ref_map lower ] ] ];
    let db = db_of conn in
    check "two classes share the page lookup key" (page_count db lower = 2);
    let block = Option.get (find_block_by_content db title) in
    let tags = Ldb.ref_ents block "block/tags" in
    let uuids = List.filter_map (fun t -> Ldb.uuid_value t "block/uuid") tags in
    check "two distinct tag uuids" (List.length (List.sort_uniq String.compare uuids) = 2);
    check "class titles retain their case"
      (List.sort String.compare (List.filter_map ent_title tags)
       = List.sort String.compare [upper; lower])
  in
  List.iter check_pair ["Movie", "movie"; "École", "école"]

let test_all_pages_classifies_paste_created_pages_as_pages () =
  let conn = conn_with_target () in
  paste_blocks conn
    [ [ "block/uuid", Uuid (gen_uuid ())
      ; "block/title", String "see [[internet]]"
      ; "block/refs", Datascript.List [ page_ref_map "internet" ] ] ];
  match eids_named (db_of conn) "internet" with
  | eid :: _ -> (
      (* cljs (entity/page? ...) -> ldb/page? *)
      match Ldb.ent_of_id (db_of conn) eid with
      | Some e -> check "paste-created page is a page" (Ldb.is_page e)
      | None -> check "paste-created page found" false)
  | [] -> check "paste-created page found" false

let test_delete_paste_created_pages () =
  let conn = conn_with_target () in
  paste_blocks conn
    [ [ "block/uuid", Uuid (gen_uuid ())
      ; "block/title", String "see [[internet]]"
      ; "block/refs", Datascript.List [ page_ref_map "internet" ] ] ];
  let results =
    List.map
      (fun eid ->
        match Ldb.ent_of_id (db_of conn) eid with
        | Some e -> (
            match Ldb.uuid_value e "block/uuid" with
            | Some u ->
                Outliner_page.delete_conn conn u (Wire.Map [])
            | None -> Wire.Bool false)
        | None -> Wire.Bool false)
      (eids_named (db_of conn) "internet")
  in
  let remaining =
    Datascript.q_string (db_of conn)
      "[:find [?e ...] :where [?e :block/name \"internet\"] \
        [(missing? $ ?e :logseq.property/deleted-at)]]"
  in
  check "every delete! true"
    (results <> [] && List.for_all (fun r -> r = Wire.Bool true) results);
  check "no non-deleted internet page remains" (remaining = [])

(* (deftest test-delete-block-with-default-property ...) *)
let test_delete_block_with_default_property () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks =
              [ { default_block with
                  b_title = Some "b1"
                ; b_properties = [ "default", Str "test block" ] } ] } ]
      ()
  in
  let block =
    Option.get (find_block_by_content (db_of conn) "b1")
  in
  delete_blocks_bang conn [ block ] ();
  check "block with default property hard retracts"
    (find_block_by_content (db_of conn) "b1" = None)

(* (deftest test-delete-page-with-outliner-core ...) *)
let test_delete_page_with_outliner_core () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [ { default_block with b_title = Some "b1" } ] };
          { page = { default_page with pg_title = Some "page2" };
            blocks =
              [ { default_block with b_title = Some "b3" }
              ; { default_block with b_title = Some "b4" } ] } ]
      ()
  in
  let page2 = Option.get (Ldb.get_page (db_of conn) (String "page2")) in
  let page1 = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:db/id %d :block/order \"a1\" :block/parent %d}]" page2.id
          page1.id));
  let b3 = Option.get (find_block_by_content (db_of conn) "b3") in
  let b4 = Option.get (find_block_by_content (db_of conn) "b4") in
  delete_blocks_bang conn [ b3; b4; page2 ] ();
  check "b3 kept" (find_block_by_content (db_of conn) "b3" <> None);
  check "b4 kept" (find_block_by_content (db_of conn) "b4" <> None);
  let page2' = Option.get (Ldb.get_page (db_of conn) (String "page2")) in
  check "page2 title intact" (ent_title page2' = Some "page2");
  check "page2 parent detached"
    (Ldb.ref_ent page2' "block/parent" = None);
  check "page2 order detached"
    (Ldb.value page2' "block/order" = None)


(* (deftest delete-blocks-hard-retracts-subtree ...) *)
let test_delete_blocks_hard_retracts_subtree () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks =
              [ { default_block with
                  b_title = Some "parent"
                ; b_children =
                    [ { default_block with b_title = Some "child" } ] } ] } ]
      ()
  in
  let parent = Option.get (find_block_by_content (db_of conn) "parent") in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf "[{:block/uuid #uuid \"%s\" :block/title \"Alice\"}]"
          (gen_uuid ())));
  delete_blocks_bang conn [ parent ] ();
  check "parent retracted"
    (find_block_by_content (db_of conn) "parent" = None);
  check "child retracted"
    (find_block_by_content (db_of conn) "child" = None)

(* the two range-comments deftests share the same graph setup *)
let range_comments_conn () =
  let comments_uuid = gen_uuid () in
  let comment_uuid = gen_uuid () in
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks =
              [ { default_block with b_title = Some "target 1" }
              ; { default_block with b_title = Some "target 2" } ] } ]
      ()
  in
  let page = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let target_1 = Option.get (find_block_by_content (db_of conn) "target 1") in
  let target_2 = Option.get (find_block_by_content (db_of conn) "target 2") in
  let now_ms = int_of_float (now ()) in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:db/ident :logseq.class/Comments
            :block/uuid #uuid \"%s\" :block/title \"Comments\"}
           {:db/id -1
            :block/uuid #uuid \"%s\"
            :block/title \"Comments\"
            :block/page %d
            :block/parent %d
            :block/order \"a3\"
            :block/created-at %d
            :block/updated-at %d
            :block/tags #{:logseq.class/Comments}
            :logseq.property.comments/blocks #{%d %d}}
           {:block/uuid #uuid \"%s\"
            :block/title \"comment\"
            :block/page %d
            :block/parent -1
            :block/order \"a0\"
            :block/created-at %d
            :block/updated-at %d}]"
          (gen_uuid ()) comments_uuid page.id page.id now_ms now_ms
          target_1.id target_2.id comment_uuid page.id now_ms now_ms));
  conn, comments_uuid, comment_uuid, target_1, target_2

(* (deftest delete-blocks-removes-range-comments-when-all-targets-are-deleted ...) *)
let test_delete_blocks_removes_range_comments_when_all_targets_are_deleted () =
  let conn, comments_uuid, comment_uuid, target_1, target_2 =
    range_comments_conn ()
  in
  delete_blocks_bang conn [ target_1; target_2 ] ();
  check "comments area removed"
    (entity_by_uuid conn comments_uuid = None);
  check "comment removed"
    (entity_by_uuid conn comment_uuid = None)

(* (deftest delete-blocks-keeps-range-comments-when-some-targets-remain ...) *)
let test_delete_blocks_keeps_range_comments_when_some_targets_remain () =
  let conn, comments_uuid, comment_uuid, target_1, target_2 =
    range_comments_conn ()
  in
  delete_blocks_bang conn [ target_1 ] ();
  check "comments area kept"
    (entity_by_uuid conn comments_uuid <> None);
  check "comment kept"
    (entity_by_uuid conn comment_uuid <> None);
  check "target 2 kept"
    (Option.is_some (Ldb.ent_of_id (db_of conn) target_2.id))

(* (deftest delete-blocks-rejects-built-in-entities ...) *)
let test_delete_blocks_rejects_built_in_entities () =
  let conn = Db_test_util.create_conn () in
  let db = db_of conn in
  let recycle_page = Option.get (Ldb.get_page db (String "recycle")) in
  check "recycle page is built-in" (Ldb.built_in recycle_page);
  throws_with "built-in page is rejected" "Built-in nodes can't be deleted"
    (fun () -> delete_blocks_bang conn [ recycle_page ] ());
  let placeholder =
    Option.get
      (Datascript.entity db (Ident "logseq.property/empty-placeholder"))
  in
  check "placeholder has uuid" (uuid_of placeholder <> "");
  throws_with "built-in ident is rejected" "Built-in nodes can't be deleted"
    (fun () -> delete_blocks_bang conn [ placeholder ] ());
  let file =
    Option.get
      (Option.bind
         (Seq.uncons (Datascript.datoms db Avet ~a:"file/path" ()))
         (fun (d, _) -> Ldb.ent_of_id db d.e))
  in
  check "file entity has file/path"
    (Ldb.value file "file/path" <> None);
  throws_with "file entity is rejected" "Built-in nodes can't be deleted"
    (fun () -> delete_blocks_bang conn [ file ] ());
  let kv =
    Option.get (Datascript.entity db (Ident "logseq.kv/db-type"))
  in
  check "kv entity has db/id" (kv.id > 0);
  throws_with "KV entity is rejected" "Built-in nodes can't be deleted"
    (fun () -> delete_blocks_bang conn [ kv ] ())

(* (deftest save-block-rejects-built-in-entity ...) *)
let test_save_block_rejects_built_in_entity () =
  let conn = Db_test_util.create_conn () in
  let placeholder =
    Option.get
      (Datascript.entity (db_of conn) (Ident "logseq.property/description"))
  in
  throws_with "built-in entity can't be saved" "can't be modified"
    (fun () ->
      save_block_bang conn
        [ "db/id", Int64 (Int64.of_int placeholder.id)
        ; "block/title", String "hacked" ]
        ())

(* (deftest move-blocks-rejects-built-in-entity ...) *)
let test_move_blocks_rejects_built_in_entity () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [ { default_block with b_title = Some "target" } ] } ]
      ()
  in
  let placeholder =
    Option.get
      (Datascript.entity (db_of conn) (Ident "logseq.property/description"))
  in
  let target = Option.get (find_block_by_content (db_of conn) "target") in
  throws_with "built-in entity can't be moved" "can't be modified"
    (fun () ->
      move_blocks_bang conn [ placeholder ] target
        ~opts:{ Outliner_core.default_insert_opts with sibling = true }
        ())

(* (deftest move-blocks-protects-comment-blocks ...) *)
let test_move_blocks_protects_comment_blocks () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks =
              [ { default_block with b_title = Some "target" }
              ; { default_block with b_title = Some "tagged comment" }
              ; { default_block with
                  b_title = Some "normal parent"
                ; b_children =
                    [ { default_block with b_title = Some "ordinary" } ] }
              ; { default_block with b_title = Some "Comments" } ] } ]
      ()
  in
  let page = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let target = Option.get (find_block_by_content (db_of conn) "target") in
  let tagged_comment =
    Option.get (find_block_by_content (db_of conn) "tagged comment")
  in
  let ordinary = Option.get (find_block_by_content (db_of conn) "ordinary") in
  let comments_area =
    Option.get (find_block_by_content (db_of conn) "Comments")
  in
  let original_comment_parent_id =
    (Option.get (Ldb.ref_ent tagged_comment "block/parent")).id
  in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:db/id -1 :db/ident :logseq.class/Tag
            :block/uuid #uuid \"%s\" :block/title \"Tag\"
            :block/tags #{-1}}
           {:db/ident :logseq.class/Comments
            :block/uuid #uuid \"%s\" :block/title \"Comments\"
            :block/tags #{-1}}
           {:db/ident :logseq.class/Comment
            :block/uuid #uuid \"%s\" :block/title \"Comment\"
            :block/tags #{-1}}
           [:db/add %d :block/tags :logseq.class/Comments]
           [:db/add %d :block/tags :logseq.class/Comment]]"
          (gen_uuid ()) (gen_uuid ()) (gen_uuid ()) comments_area.id
          tagged_comment.id));
  let parent_id_of (e : entity) =
    Option.map (fun (p : entity) -> p.id)
      (Ldb.ref_ent e "block/parent")
  in
  move_blocks_bang conn [ tagged_comment ] target ();
  check "#Comment blocks cannot be moved after creation"
    (parent_id_of
       (Option.get (Ldb.ent_of_id (db_of conn) tagged_comment.id))
     = Some original_comment_parent_id);
  move_blocks_bang conn [ comments_area ] target ();
  check "#Comments blocks cannot be moved as children"
    (parent_id_of
       (Option.get (Ldb.ent_of_id (db_of conn) comments_area.id))
     = Some page.id);
  move_blocks_bang conn [ comments_area ] target
    ~opts:{ Outliner_core.default_insert_opts with sibling = true } ();
  let page' = Option.get (Ldb.ent_of_id (db_of conn) page.id) in
  let children =
    List.filter_map ent_title
      (Ldb.sort_by_order (Ldb.ref_ents page' "block/_parent"))
  in
  check "#Comments blocks can be moved as siblings"
    (children = [ "target"; "Comments"; "tagged comment"; "normal parent" ]);
  move_blocks_bang conn [ ordinary ] comments_area
    ~opts:{ Outliner_core.default_insert_opts with sibling = true } ();
  check "ordinary blocks can be moved as siblings of #Comments"
    (parent_id_of (Option.get (Ldb.ent_of_id (db_of conn) ordinary.id))
     = Some page.id);
  move_blocks_bang conn [ ordinary ] comments_area ();
  check "ordinary blocks cannot be moved as children of #Comments"
    (parent_id_of (Option.get (Ldb.ent_of_id (db_of conn) ordinary.id))
     = Some page.id);
  move_blocks_bang conn [ ordinary ] tagged_comment ();
  check "ordinary blocks cannot be moved to #Comment blocks"
    (parent_id_of (Option.get (Ldb.ent_of_id (db_of conn) ordinary.id))
     = Some page.id)

(* Bug repro: ⌘⇧M Move blocks to a page whose last :block/_parent child is
   a blank property-value block. cljs (:block/_parent e) filters
   created-from-property children via entity-plus; the port must use the
   filtered Ldb.get_children so the moved block lands as a top-level
   content block — never as the property's value. *)
let test_move_blocks_bottom_skips_blank_property_value () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~properties:[ "text", { default_property with p_type = "default" } ]
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "pageA" };
            blocks = [ { default_block with b_title = Some "a-content" } ] }
        ; { page = { default_page with pg_title = Some "pageB" };
            blocks = [ { default_block with b_title = Some "moving-block" } ] } ]
      ()
  in
  let page_a = Option.get (find_page conn "pageA") in
  let moving = Option.get (find_block_by_content (db_of conn) "moving-block") in
  let value_uuid = gen_uuid () in
  (* add an empty text property to pageA — the blank value block orders
     AFTER a-content, so raw :block/_parent last-child picks it *)
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:db/id -1 :block/uuid #uuid \"%s\" :block/title \"\"
             :block/parent %d :block/page %d
             :logseq.property/created-from-property :user.property/text
             :block/order \"%s\"}
            [:db/add %d :user.property/text -1]]"
          value_uuid page_a.id page_a.id (gen_order_key ()) page_a.id));
  let page_a' = Option.get (Ldb.ent_of_id (db_of conn) page_a.id) in
  let raw_children = Ldb.ref_ents page_a' "block/_parent" in
  check "value block is last raw child (bug precondition)"
    (match List.rev (Ldb.sort_by_order raw_children) with
     | last :: _ -> Ldb.uuid_value last "block/uuid" = Some value_uuid
     | [] -> false);
  move_blocks_bang conn [ moving ] page_a
    ~opts:{ Outliner_core.default_insert_opts with bottom = true } ();
  let db = db_of conn in
  let moved = Option.get (Ldb.ent_of_id db moving.id) in
  check "moved block lands at page top level"
    (Option.map (fun (p : entity) -> p.id)
       (Ldb.ref_ent moved "block/parent")
     = Some page_a.id);
  check "moved block is not a property value"
    (Ldb.value moved "logseq.property/created-from-property" = None);
  let page_a' = Option.get (Ldb.ent_of_id db page_a.id) in
  let prop_value = Ldb.ref_ent page_a' "user.property/text" in
  check "empty property row keeps its original value block"
    (Option.bind prop_value (fun v -> Ldb.uuid_value v "block/uuid")
     = Some value_uuid);
  let titles =
    List.filter_map ent_title (Ldb.get_children page_a')
  in
  check "page content order" (titles = [ "a-content"; "moving-block" ])

(* core_test.cljs — the ported deftests *)

(* cljs delete-blocks-deletes-grandchild-when-selected-page-ancestor-does-not-retract-it
   (core_test.cljs) — a page ancestor only detaches, so a nested selected
   block must remain its own delete root. *)
let test_delete_blocks_page_ancestor_keeps_nested_root () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page-a" };
            blocks = [ { default_block with b_title = Some "a-child" } ] };
          { page = { default_page with pg_title = Some "page-b" };
            blocks = [ { default_block with b_title = Some "x" } ] } ]
      ()
  in
  let page_a = Option.get (Ldb.get_page (db_of conn) (String "page-a")) in
  let page_b = Option.get (Ldb.get_page (db_of conn) (String "page-b")) in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:db/id %d :block/order \"a1\" :block/parent %d}]" page_b.id
          page_a.id));
  let x = Option.get (find_block_by_content (db_of conn) "x") in
  delete_blocks_bang conn [ page_a; x ] ();
  check "x deleted" (find_block_by_content (db_of conn) "x" = None);
  let page_a' = Option.get (Ldb.get_page (db_of conn) (String "page-a")) in
  check "page-a kept and detached"
    (Ldb.ref_ent page_a' "block/parent" = None);
  check "page-b kept" (Ldb.get_page (db_of conn) (String "page-b") <> None)

(* cljs nested-outline-conn — a (a1, a2 (a2x)), b, c *)
let nested_outline_conn () =
  Db_test_util.create_conn_with_blocks
    ~pages_and_blocks:
      [ { page = { default_page with pg_title = Some "page1" };
          blocks =
            [ { default_block with
                b_title = Some "a"
              ; b_children =
                  [ { default_block with b_title = Some "a1" };
                    { default_block with
                      b_title = Some "a2"
                    ; b_children =
                        [ { default_block with b_title = Some "a2x" } ] } ] };
            { default_block with b_title = Some "b" };
            { default_block with b_title = Some "c" } ] } ]
    ()

(* outline_child_titles (below) minus the created-from-property filter —
   these fixtures create only titled blocks. *)
let ordered_child_titles (block : entity) : string list =
  Ldb.sort_by_order (Ldb.ref_ents block "block/_parent")
  |> List.filter_map ent_title

(* Replay the selections from the Outdent Veil model in both modes. *)
let test_outdent_selection_order () =
  let block title children =
    { default_block with b_title = Some title; b_children = children }
  in
  let run logical selection lifted remaining first second =
    let inner =
      [ block "9" []; block "3" [ block "7" [] ]; block "4" [ block "8" [] ]; block "5" [] ]
    in
    let conn = create_conn_with_blocks
        ~pages_and_blocks:
          [ { page = { default_page with pg_title = Some "Outline" }
            ; blocks = [ block "1" [ block "2" inner ]; block "6" [] ] } ] ()
    in
    let selected = List.map (find_block conn) selection in
    Outliner_core.indent_outdent_blocks_conn conn selected false ~logical_outdenting:logical [];
    let children title = ordered_child_titles (find_block conn title) in
    let expect label =
      let mode = if logical then "logical" else "direct" in
      Alcotest.(check (list string)) (String.concat " " (mode :: label :: selection))
    in
    expect "page" [ "1"; "6" ] (ordered_child_titles (Option.get (find_page conn "Outline")));
    expect "lifted" ("2" :: lifted) (children "1");
    expect "remaining" ("9" :: remaining) (children "2");
    expect "first children" ("7" :: first) (children "3");
    expect "second children" ("8" :: second) (children "4")
  in
  List.iter
    (fun logical ->
       let check_case = run logical in
       check_case [ "3"; "6" ] [] [ "3"; "4"; "5" ] [] [];
       check_case [ "3"; "4"; "5"; "6" ] [ "3"; "4"; "5" ] [] [] [];
       check_case [ "3" ] [ "3" ] (if logical then [ "4"; "5" ] else [])
         (if logical then [] else [ "4"; "5" ]) [];
       check_case [ "3"; "4" ] [ "3"; "4" ] (if logical then [ "5" ] else [])
         [] (if logical then [] else [ "5" ]))
    [ false; true ]

(* Placing a beside a1 would make a its own parent in TreeIntegrity.moveBlock. *)
let test_move_beside_direct_child () =
  let conn = nested_outline_conn () in
  let move_after_a1 title =
    move_blocks_bang conn [ find_block conn title ] (find_block conn "a1")
      ~opts:{ Outliner_core.default_insert_opts with sibling = true } ()
  in
  let page_children () = ordered_child_titles (Option.get (find_page conn "page1")) in
  let children () = ordered_child_titles (find_block conn "a") in
  move_after_a1 "a";
  Alcotest.(check (list string)) "parent stays on page" [ "a"; "b"; "c" ] (page_children ());
  Alcotest.(check (list string)) "children stay put" [ "a1"; "a2" ] (children ());
  move_after_a1 "b";
  Alcotest.(check (list string)) "unrelated block leaves page level" [ "a"; "c" ] (page_children ());
  Alcotest.(check (list string)) "sibling move succeeds" [ "a1"; "b"; "a2" ] (children ())

(* cljs moves-keep-selected-descendants-under-their-ancestor — a selected
   descendant covered by a selected ancestor is not a move root. *)
let test_moves_keep_selected_descendants_under_their_ancestor () =
  let cases =
    [ ( "move", false, [ "b"; "a"; "c" ]
      , fun conn a a2x b ->
          move_blocks_bang conn [ a; a2x ] b
            ~opts:{ Outliner_core.default_insert_opts with sibling = true } () )
    ; ( "move reversed", true, [ "b"; "a"; "c" ]
      , fun conn a a2x b ->
          move_blocks_bang conn [ a2x; a ] b
            ~opts:{ Outliner_core.default_insert_opts with sibling = true } () )
    ; ( "up", false, [ "a"; "b"; "c" ]
      , fun conn a a2x _b ->
          Outliner_core.move_blocks_up_down_conn conn [ a; a2x ] true )
    ; ( "down", false, [ "b"; "a"; "c" ]
      , fun conn a a2x _b ->
          Outliner_core.move_blocks_up_down_conn conn [ a; a2x ] false ) ]
  in
  List.iter
    (fun (label, _reversed, expected, apply) ->
       let conn = nested_outline_conn () in
       let db = db_of conn in
       let page = Option.get (Ldb.get_page db (String "page1")) in
       let a = Option.get (find_block_by_content db "a") in
       let a2x = Option.get (find_block_by_content db "a2x") in
       let b = Option.get (find_block_by_content db "b") in
       apply conn a a2x b;
       let db = db_of conn in
       let page' = Option.get (Ldb.ent_of_id db page.id) in
       check (label ^ " page order")
         (ordered_child_titles page' = expected);
       let a' = Option.get (find_block_by_content db "a") in
       check (label ^ " a children kept")
         (ordered_child_titles a' = [ "a1"; "a2" ]);
       let a2' = Option.get (find_block_by_content db "a2") in
       check (label ^ " a2x stays under a2")
         (ordered_child_titles a2' = [ "a2x" ]))
    cases


(* cljs test-move-blocks-up-down-click-order (core_test.cljs) — a run of
   siblings selected in any click order moves as if selected in page
   order (db-test #1316). *)
let test_move_blocks_up_down_click_order () =
  let cases =
    [ ( [ "b43"; "b42" ], true, [ "b42"; "b43"; "b41"; "b44" ] );
      ( [ "b43"; "b42" ], false, [ "b41"; "b44"; "b42"; "b43" ] );
      ( [ "b42"; "b43" ], true, [ "b42"; "b43"; "b41"; "b44" ] );
      ( [ "b42"; "b43" ], false, [ "b41"; "b44"; "b42"; "b43" ] ) ]
  in
  List.iter
    (fun (titles, up, expected) ->
       let conn =
         Db_test_util.create_conn_with_blocks
           ~pages_and_blocks:
             [ { page = { default_page with pg_title = Some "page1" };
                 blocks =
                   [ { default_block with b_title = Some "b41" };
                     { default_block with b_title = Some "b42" };
                     { default_block with b_title = Some "b43" };
                     { default_block with b_title = Some "b44" } ] } ]
           ()
       in
       let db = db_of conn in
       let sel =
         List.map (fun t -> Option.get (find_block_by_content db t)) titles
       in
       Outliner_core.move_blocks_up_down_conn conn sel up;
       let db = db_of conn in
       let page = Option.get (Ldb.get_page db (String "page1")) in
       check (String.concat "," titles ^ (if up then " up" else " down"))
         (ordered_child_titles page = expected))
    cases


(* cljs test-move-nested-pages-up-down-click-order (core_test.cljs) —
   nested pages have no :block/page; they must move in page order too,
   alone or beside a regular block. *)
let test_move_nested_pages_up_down_click_order () =
  let cases =
    [ ( [ "nested-70"; "nested-60" ], true, [ "nested-60"; "nested-70"; "b41"; "b44" ] );
      ( [ "nested-70"; "nested-60" ], false, [ "b41"; "b44"; "nested-60"; "nested-70" ] );
      ( [ "nested-60"; "b41" ], false, [ "nested-70"; "b41"; "nested-60"; "b44" ] );
      ( [ "nested-60"; "b41" ], true, [ "b41"; "nested-60"; "nested-70"; "b44" ] ) ]
  in
  List.iter
    (fun (titles, up, expected) ->
       let conn =
         Db_test_util.create_conn_with_blocks
           ~pages_and_blocks:
             [ { page = { default_page with pg_title = Some "page1" };
                 blocks = [ { default_block with b_title = Some "b41" } ] } ]
           ()
       in
       let db = db_of conn in
       let page1 = Option.get (Ldb.get_page db (String "page1")) in
       let b41 = Option.get (find_block_by_content db "b41") in
       let order41 = Option.get (Ldb.string_value b41 "block/order") in
       let page1_uuid = Option.get (Ldb.uuid_value page1 "block/uuid") in
       let page_class = ident_ent_exn db "logseq.class/Page" in
       ignore
         (Datascript.transact_conn conn
            [ Add (Entity_id page1.id, "block/tags", Ref page_class.id) ]);
       let parent_ref = Db_test_util.(Vec [ Kw "block/uuid"; Uuid page1_uuid ]) in
       let now_ms = int_of_float (now ()) in
       let nested_page title order =
         Db_test_util.
           [ "block/uuid", Uuid (gen_uuid ());
             "block/name", Str title;
             "block/title", Str title;
             "block/created-at", Int64 now_ms;
             "block/updated-at", Int64 now_ms;
             "block/tags", Set_ [ Kw "logseq.class/Page" ];
             "block/parent", parent_ref;
             "block/order", Str order ]
       in
       transact_maps conn
         [ nested_page "nested-60" (order41 ^ "1");
           nested_page "nested-70" (order41 ^ "2");
           Db_test_util.
             [ "block/uuid", Uuid (gen_uuid ());
               "block/title", Str "b44";
               "block/page", parent_ref;
               "block/parent", parent_ref;
               "block/order", Str (order41 ^ "3") ] ];
       let db = db_of conn in
       let sel =
         List.map (fun t -> Option.get (find_page_by_title db t)) titles
       in
       Outliner_core.move_blocks_up_down_conn conn sel up;
       let db = db_of conn in
       let page = Option.get (Ldb.ent_of_id db page1.id) in
       check (String.concat "," titles ^ (if up then " up" else " down"))
         (ordered_child_titles page = expected))
    cases


let test_delete_blocks_detaching_page_rejects_duplicate_root () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "child" }; blocks = [] }
        ; { page = { default_page with pg_title = Some "Parent" }; blocks = [] } ]
      ()
  in
  let parent = Option.get (find_page conn "Parent") in
  let parent_uuid = uuid_of parent in
  let nested_uuid = gen_uuid () in
  let now_ms = int_of_float (now ()) in
  let parent_ref = Db_test_util.(Vec [ Kw "block/uuid"; Uuid parent_uuid ]) in
  transact_maps conn
    [ Db_test_util.
        [ "block/uuid", Uuid nested_uuid
        ; "block/name", Str "child"
        ; "block/title", Str "Child"
        ; "block/created-at", Int64 now_ms
        ; "block/updated-at", Int64 now_ms
        ; "block/tags", Set_ [ Kw "logseq.class/Page" ]
        ; "block/parent", parent_ref
        ; "block/order", Str "a0" ] ];
  let nested = entity_by_uuid_exn conn nested_uuid in
  expect_notification "detaching a page must not create a duplicate root"
    ~i18n_key:"page.validation/duplicate-name"
    (fun () -> delete_blocks_bang conn [ nested ] ());
  let nested_after = entity_by_uuid_exn conn nested_uuid in
  check "rejected duplicate detachment keeps the parent"
    (match Ldb.ref_ent nested_after "block/parent" with
     | Some parent_after -> parent_after.id = parent.id
     | None -> false)

let test_delete_blocks_container_nested_page_rejects_duplicate_root () =
  let container_uuid = gen_uuid () in
  let nested_uuid = gen_uuid () in
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "collision" }; blocks = [] }
        ; { page = { default_page with pg_title = Some "p1" }
          ; blocks =
              [ { default_block with
                  b_uuid = Some container_uuid
                ; b_title = Some "container" } ] } ]
      ()
  in
  let container = entity_by_uuid_exn conn container_uuid in
  let container_ref = Db_test_util.(Vec [ Kw "block/uuid"; Uuid container_uuid ]) in
  let now_ms = int_of_float (now ()) in
  transact_maps conn
    [ Db_test_util.
        [ "block/uuid", Uuid nested_uuid
        ; "block/name", Str "collision"
        ; "block/title", Str "Collision"
        ; "block/created-at", Int64 now_ms
        ; "block/updated-at", Int64 now_ms
        ; "block/tags", Set_ [ Kw "logseq.class/Page" ]
        ; "block/parent", container_ref
        ; "block/order", Str "a0" ] ];
  expect_notification "deleting a container must not detach a nested page into a duplicate root"
    ~i18n_key:"page.validation/duplicate-name"
    (fun () -> delete_blocks_bang conn [ container ] ());
  check "rejected container deletion keeps the container"
    (entity_by_uuid conn container_uuid <> None);
  let nested_after = entity_by_uuid_exn conn nested_uuid in
  check "rejected container deletion keeps the nested page parent"
    (match Ldb.ref_ent nested_after "block/parent" with
     | Some parent -> parent.id = container.id
     | None -> false)

let test_delete_blocks_discard_empty_library_page_rechecks_live_entity () =
  let library_uuid = "00000004-1294-7765-6000-000000000000" in
  let parent_ref = Db_test_util.(Vec [ Kw "block/uuid"; Uuid library_uuid ]) in
  let insert_draft conn uuid =
    let now_ms = int_of_float (now ()) in
    transact_maps conn
      [ Db_test_util.
          [ "block/uuid", Uuid uuid
          ; "block/name", Str ""
          ; "block/title", Str ""
          ; "block/created-at", Int64 now_ms
          ; "block/updated-at", Int64 now_ms
          ; "block/tags", Set_ [ Kw "logseq.class/Page" ]
          ; "block/parent", parent_ref
          ; "block/order", Str "a0" ] ];
    entity_by_uuid_exn conn uuid
  in
  let discard conn draft =
    ignore
      (Outliner_core.delete_blocks_conn conn
         [ Block_map.of_entity draft ]
         [ "discard-empty-library-page?", Bool true ])
  in
  let conn = create_conn_with_blocks () in
  let draft_uuid = gen_uuid () in
  let draft = insert_draft conn draft_uuid in
  discard conn draft;
  check "untouched Library draft is retracted"
    (entity_by_uuid conn draft_uuid = None);
  let conn = create_conn_with_blocks () in
  let saved_uuid = gen_uuid () in
  let draft = insert_draft conn saved_uuid in
  ignore
    (Outliner_core.save_block_conn conn
       [ "block/uuid", Uuid saved_uuid; "block/title", String "Saved" ]
       Outliner_core.default_save_opts []);
  discard conn draft;
  match entity_by_uuid conn saved_uuid with
  | None -> check "stale discard keeps a populated Library page" false
  | Some saved ->
      check "stale discard keeps a populated Library page"
        (Ldb.string_value saved "block/title" = Some "Saved");
      check "stale discard never detaches a populated Library page"
        (match Ldb.ref_ent saved "block/parent" with
         | Some parent -> Ldb.is_library parent
         | None -> false)

let core_cases : unit Alcotest.test_case list =
  [ Alcotest.test_case "insert-blocks-does-not-trust-stale-right-order" `Quick test_insert_blocks_does_not_trust_stale_right_order;
    Alcotest.test_case "insert-blocks-finds-right-order-on-1k-sibling-page" `Quick test_insert_blocks_finds_right_order_on_1k_sibling_page;
    Alcotest.test_case "blocks-with-level-handles-10k-deep-tree" `Quick test_blocks_with_level_handles_10k_deep_tree;
    Alcotest.test_case "existing-inline-class-uses-its-canonical-uuid" `Quick test_existing_inline_class_uses_its_canonical_uuid;
    Alcotest.test_case "insert-blocks-reuses-page-created-after-reference-parsing" `Quick test_insert_blocks_reuses_page_created_after_reference_parsing;
    Alcotest.test_case "insert-blocks-reuses-page-when-ref-tags-are-a-scalar-keyword" `Quick test_insert_blocks_reuses_page_when_ref_tags_are_a_scalar_keyword;
    Alcotest.test_case "insert-blocks-resolves-journal-class-tagged-refs" `Quick test_insert_blocks_resolves_journal_class_tagged_refs;
    Alcotest.test_case "insert-same-block-repeated-page-refs-creates-one-page" `Quick test_insert_same_block_repeated_page_refs_creates_one_page;
    Alcotest.test_case "save-block-collapses-stale-cached-ref-maps" `Quick test_save_block_collapses_stale_cached_ref_maps;
    Alcotest.test_case "save-block-resolves-namespaced-page-refs" `Quick test_save_block_resolves_namespaced_page_refs;
    Alcotest.test_case "paste-overlapping-namespace-refs" `Quick test_paste_overlapping_namespace_refs;
    Alcotest.test_case "save-block-namespace-uuid-leaf" `Quick test_save_block_namespace_uuid_leaf;
    Alcotest.test_case "save-block-independent-paths" `Quick test_save_block_independent_paths;
    Alcotest.test_case "save-block-reuses-class-leaf" `Quick test_save_block_reuses_class_leaf;
    Alcotest.test_case "save-block-namespaced-ref-matches-parent-identity" `Quick test_save_block_namespaced_ref_matches_parent_identity;
    Alcotest.test_case "save-block-sibling-namespaced-refs-share-parent" `Quick test_save_block_sibling_namespaced_refs_share_parent;
    Alcotest.test_case "save-block-nested-leaf-does-not-capture-namespace-root" `Quick test_save_block_nested_leaf_does_not_capture_namespace_root;
    Alcotest.test_case "namespaced-class-ref-reuses-root-tag" `Quick test_namespaced_class_ref_reuses_root_tag;
    Alcotest.test_case "save-block-namespaced-root-prefers-ordinary-page-over-custom-journal" `Quick test_save_block_namespaced_root_prefers_ordinary_page_over_custom_journal;
    Alcotest.test_case "paste-namespace-and-parent" `Quick test_paste_namespace_and_parent;
    Alcotest.test_case "insert-cross-block-repeated-page-refs-creates-one-page" `Quick test_insert_cross_block_repeated_page_refs_creates_one_page;
    Alcotest.test_case "insert-case-distinct-class-refs-creates-both" `Quick test_insert_case_distinct_class_refs_creates_both;
    Alcotest.test_case "all-pages-classifies-paste-created-pages-as-pages" `Quick test_all_pages_classifies_paste_created_pages_as_pages;
    Alcotest.test_case "delete-paste-created-pages" `Quick test_delete_paste_created_pages;
    Alcotest.test_case "test-delete-block-with-default-property" `Quick test_delete_block_with_default_property;
    Alcotest.test_case "test-delete-page-with-outliner-core" `Quick test_delete_page_with_outliner_core;
    Alcotest.test_case "delete-blocks-page-ancestor-keeps-nested-root" `Quick test_delete_blocks_page_ancestor_keeps_nested_root;
    Alcotest.test_case "moves-keep-selected-descendants" `Quick test_moves_keep_selected_descendants_under_their_ancestor;
    Alcotest.test_case "move-beside-direct-child" `Quick test_move_beside_direct_child;
    Alcotest.test_case "outdent-selection-order" `Quick test_outdent_selection_order;
    Alcotest.test_case "move-root-across-journals-then-delete-target" `Quick test_move_root_across_journals_then_delete_target;
    Alcotest.test_case "move-blocks-up-down-click-order" `Quick test_move_blocks_up_down_click_order;
    Alcotest.test_case "move-nested-pages-up-down-click-order" `Quick test_move_nested_pages_up_down_click_order;
    Alcotest.test_case "delete-blocks-hard-retracts-subtree" `Quick test_delete_blocks_hard_retracts_subtree;
    Alcotest.test_case "delete-blocks-detaching-page-rejects-duplicate-root" `Quick test_delete_blocks_detaching_page_rejects_duplicate_root;
    Alcotest.test_case "delete-blocks-container-nested-page-rejects-duplicate-root" `Quick test_delete_blocks_container_nested_page_rejects_duplicate_root;
    Alcotest.test_case "delete-blocks-discard-empty-library-page-rechecks-live-entity" `Quick test_delete_blocks_discard_empty_library_page_rechecks_live_entity;
    Alcotest.test_case "delete-blocks-removes-range-comments-when-all-targets-are-deleted" `Quick test_delete_blocks_removes_range_comments_when_all_targets_are_deleted;
    Alcotest.test_case "delete-blocks-keeps-range-comments-when-some-targets-remain" `Quick test_delete_blocks_keeps_range_comments_when_some_targets_remain;
    Alcotest.test_case "delete-blocks-rejects-built-in-entities" `Quick test_delete_blocks_rejects_built_in_entities;
    Alcotest.test_case "save-block-rejects-built-in-entity" `Quick test_save_block_rejects_built_in_entity;
    Alcotest.test_case "move-blocks-rejects-built-in-entity" `Quick test_move_blocks_rejects_built_in_entity;
    Alcotest.test_case "move-blocks-protects-comment-blocks" `Quick test_move_blocks_protects_comment_blocks;
    Alcotest.test_case "move-blocks-bottom-skips-blank-property-value" `Quick test_move_blocks_bottom_skips_blank_property_value ]

(* ========== deps/outliner/test/logseq/outliner/copy_paste_nested_test.cljs ==========
   1:1 translations of all 6 deftests — they exercise insert-blocks! /
   delete-blocks! / move-blocks! plus cljs clipboard-block serialization
   (entity refs -> [:block/uuid u] lookup-refs), so no op-construct
   dependency.

   ========== deps/outliner/test/logseq/outliner/cut_paste_property_test.cljs ==========
   All 8 deftests ported — undo-delete-restores-all-property-types and
   delete-inverse-includes-property-value-children live in the
   op_construct section below (they need derive-upload-ops)
   and are registered in cut_paste_undo_cases.
   op_construct_test.cljs (17) and move_property_value_undo_test.cljs (3)
   are fully ported in the sections at the end of this file.

   Reported lib divergence (not worked around): Ldb.property_value_content
   returns [string option] while cljs db-property/property-value-content
   returns the RAW value (number/bool/datetime/journal-day). The
   property-contents port below reads :block/title / :logseq.property/value
   directly, matching cljs.

   CURRENT STATUS: all 11 tests in these two groups are red on the
   negative-tempid lib/engine bug already reported for outliner-core —
   assign_temp_id writes ("db/id", Int -(idx+1)) (outliner_core.ml:1531)
   and save-block path mget_int->"db/id"->Entity_id (:967); both reach
   max_explicit_tx_entity which rejects negative Entity_id
   ("entity id must not be negative: -1"). No workaround added — same fix
   (negative Int64 db/id -> Temp_id, not Entity_id) covers all cases. *)

(* cljs ->lookup-ref *)
let uuid_lookup_ref (u : string) : value =
  Datascript.Vector [ Datascript.Keyword "block/uuid"; Datascript.Uuid u ]

let uuid_of_te (db : db) (te : tx_entity) : string option =
  match te.db_id with
  | Some (Entity_id id) -> (
      match Ldb.ent_of_id db id with
      | Some e -> Ldb.uuid_value e "block/uuid"
      | None -> None)
  | _ -> None

(* cljs clipboard-block — serialize a block the way editor copy/cut does:
   entity values become [:block/uuid u] lookup-refs. *)
let clipboard_block (db : db) (block : entity) : Block_map.t =
  let attrs =
    List.filter_map
      (fun (a, tv) ->
        (* cljs (into {} entity) yields forward attrs only *)
        if
          String.length a > 1
          && String.contains a '/'
          && a.[String.index a '/' + 1] = '_'
        then None
        else
        match tv with
        | One_value (Ref id) ->
            (* raw ref eids also serialize as [:block/uuid] lookups —
               cljs entity values become lookup-refs; raw eids would
               silently assert dangling refs on paste *)
            Option.map
              (fun u -> a, uuid_lookup_ref u)
              (Option.bind (Ldb.ent_of_id db id)
                 (fun e -> Ldb.uuid_value e "block/uuid"))
        | One_value v -> Some (a, v)
        | Many_values vs
          when vs <> []
               && List.for_all (function Ref _ -> true | _ -> false) vs ->
            Some
              ( a
              , Datascript.Set
                  (List.filter_map
                     (fun v ->
                       match v with
                       | Ref id ->
                           Option.map uuid_lookup_ref
                             (Option.bind (Ldb.ent_of_id db id)
                                (fun e -> Ldb.uuid_value e "block/uuid"))
                       | _ -> None)
                     vs))
        | Many_values vs -> Some (a, Datascript.List vs)
        | One_entity te ->
            Option.map (fun u -> a, uuid_lookup_ref u) (uuid_of_te db te)
        | Many_entities tes ->
            Some
              ( a
              , Datascript.Set
                  (List.map uuid_lookup_ref
                     (List.filter_map (uuid_of_te db) tes)) ))
      (Datascript.entity_attrs block)
  in
  ("db/id", Int64 (Int64.of_int block.id)) :: ("block/uuid", Uuid (uuid_of block)) :: attrs

(* cljs copied-blocks-for *)
let copied_blocks_for (db : db) (block : entity)
    (include_property_block : bool) : Block_map.t list =
  List.map (clipboard_block db)
    (Ldb.get_block_and_children db
       ~include_property_block:include_property_block
       (uuid_of block))

(* cljs passes the target entity to insert-blocks!; insert_blocks resolves
   it via "db/id". Prepend the Int64 eid cljs would have supplied — of_entity
   emits ("db/id", Ref id), which mget_int misses (known lib bug). *)
let target_bm (e : entity) : Block_map.t =
  ("db/id", Int64 (Int64.of_int e.id))
  :: List.remove_assoc "db/id" (Block_map.of_entity e)

(* cljs outline-child-titles — children sorted by order, property-value
   children removed, block/title projected. *)
let outline_child_titles (block : entity) : string list =
  Ldb.sort_by_order (Ldb.ref_ents block "block/_parent")
  |> List.filter (fun b -> Ldb.value b "logseq.property/created-from-property" = None)
  |> List.filter_map ent_title

(* cljs outline-sibling-titles *)
let outline_sibling_titles (block : entity) : string list =
  match Ldb.ref_ent block "block/parent" with
  | Some parent -> outline_child_titles parent
  | None -> []

(* cljs nested-copy-conn *)
let nested_copy_conn () : conn =
  Db_test_util.create_conn_with_blocks
    ~pages_and_blocks:
      [ { page = { default_page with pg_title = Some "source" }
        ; blocks =
            [ { default_block with b_title = Some "parent-1"
              ; b_children =
                  [ { default_block with b_title = Some "child-1a" }
                  ; { default_block with b_title = Some "child-1b" } ] }
            ; { default_block with b_title = Some "parent-2"
              ; b_children =
                  [ { default_block with b_title = Some "child-2a" } ] } ] }
      ; { page = { default_page with pg_title = Some "dest" }
        ; blocks =
            [ { default_block with b_title = Some "" }
            ; { default_block with b_title = Some "dest-anchor" } ] } ]
    ()

let source_parent db = find_block_by_content db "parent-1"

(* cljs paste-copied-tree! — {:sibling? true :outliner-op :paste} merged
   with per-test opts *)
let paste_copied_tree_bang conn (copied : Block_map.t list)
    (target : entity) (opts : Outliner_core.insert_opts) : unit =
  insert_blocks_bang conn copied (target_bm target)
    ~opts:{ opts with sibling = true; outliner_op = Some "paste" } ()

(* paste-copied-blocks onto an empty tail sibling (the e2e paste path):
   :replace-empty-target? must consume the empty target block. *)
let test_paste_copied_blocks_consumes_empty_target () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "p" }
          ; blocks =
              [ { default_block with b_title = Some "b1" }
              ; { default_block with b_title = Some "b2" }
              ; { default_block with b_title = Some "" } ] } ]
      ()
  in
  let db = db_of conn in
  let empty_target = Option.get (find_block_by_content db "") in
  let empty_uuid = uuid_of empty_target in
  let copied =
    List.concat_map
      (fun b ->
        List.map (clipboard_block db)
          (Ldb.get_block_and_children db ~include_property_block:true
             (uuid_of b)))
      [ Option.get (find_block_by_content db "b1")
      ; Option.get (find_block_by_content db "b2") ]
  in
  insert_blocks_bang conn copied (target_bm empty_target)
    ~opts:
      { Outliner_core.default_insert_opts with
        sibling = true; outliner_op = Some "paste"
      ; replace_empty_target = true; replace_empty_target_specified = true }
    ();
  let db = db_of conn in
  let page = Option.get (Ldb.get_page db (String "p")) in
  let top = Ldb.sort_by_order (Ldb.ref_ents page "block/_parent") in
  check "empty target consumed"
    (List.filter_map ent_title top = [ "b1"; "b2"; "b1"; "b2" ]);
  check "no blank block remains" (find_block_by_content db "" = None);
  check "pasted first block reuses target uuid"
    (match entity_by_uuid conn empty_uuid with
     | Some e -> ent_title e = Some "b1"
     | None -> false)

let test_paste_beside_embed () =
  let conn = nested_copy_conn () in
  let db = db_of conn in
  let source = Option.get (source_parent db) in
  let host = Option.get (find_block_by_content db "") in
  let copied = copied_blocks_for db (Option.get (find_block_by_content db "parent-2")) true in
  ldb_transact conn ~outliner_op:"save-block"
    [ Add (Entity_id host.id, "block/link", Ref source.id) ];
  let current block = entity_by_uuid_exn conn (uuid_of block) in
  let paste ~sibling =
    insert_blocks_bang conn copied (target_bm (current host))
      ~opts:{ Outliner_core.default_insert_opts with
              outliner_op = Some "paste"; sibling; replace_empty_target_specified = true } ()
  in
  paste ~sibling:true;
  check "sibling paste keeps the linked source unchanged"
    (outline_child_titles (current source) = ["child-1a"; "child-1b"]);
  check "sibling paste inserts after the link"
    (outline_sibling_titles (current host) = [""; "parent-2"; "dest-anchor"]);
  paste ~sibling:false;
  check "child paste still follows the link"
    (outline_child_titles (current source) = ["child-1a"; "child-1b"; "parent-2"])

(* (deftest copy-paste-keeps-original-children-when-uuids-still-exist) *)
let test_copy_paste_keeps_original_children_when_uuids_still_exist () =
  let conn = nested_copy_conn () in
  let db = db_of conn in
  let parent = Option.get (source_parent db) in
  let parent_uuid = uuid_of parent in
  let child_uuids =
    List.sort compare
      (List.map uuid_of
         (Ldb.sort_by_order (Ldb.ref_ents parent "block/_parent")))
  in
  let copied = copied_blocks_for db parent true in
  let empty_target = Option.get (find_block_by_content db "") in
  check "precondition children"
    (outline_child_titles parent = [ "child-1a"; "child-1b" ]);
  paste_copied_tree_bang conn copied empty_target
    { Outliner_core.default_insert_opts with
      keep_uuid = true; replace_empty_target = true };
  let db = db_of conn in
  let original = Option.get (entity_by_uuid conn parent_uuid) in
  let original_children =
    Ldb.sort_by_order (Ldb.ref_ents original "block/_parent")
  in
  let dest_page = Option.get (Ldb.get_page db (String "dest")) in
  let dest_top = Ldb.sort_by_order (Ldb.ref_ents dest_page "block/_parent") in
  let dest_child_titles = List.concat_map outline_child_titles dest_top in
  check "original parent remains" (uuid_of original = parent_uuid);
  check "original children stay under source parent"
    (outline_child_titles original = [ "child-1a"; "child-1b" ]);
  check "original child identities unchanged"
    (List.sort compare (List.map uuid_of original_children) = child_uuids);
  check "paste duplicates children onto destination"
    (List.mem "child-1a" dest_child_titles);
  let dest_grandchild_uuids =
    List.concat_map
      (fun b -> List.map uuid_of (Ldb.sort_by_order (Ldb.ref_ents b "block/_parent")))
      dest_top
  in
  check "destination copies use new child identities"
    (not (List.exists (fun u -> List.mem u child_uuids) dest_grandchild_uuids))

(* (deftest copy-paste-keeps-original-children-when-pasting-beside-existing-block) *)
let test_copy_paste_keeps_original_children_when_pasting_beside_existing_block
    () =
  let conn = nested_copy_conn () in
  let db = db_of conn in
  let parent = Option.get (source_parent db) in
  let parent_uuid = uuid_of parent in
  let copied = copied_blocks_for db parent true in
  let target = Option.get (find_block_by_content db "dest-anchor") in
  paste_copied_tree_bang conn copied target
    { Outliner_core.default_insert_opts with keep_uuid = true };
  let original = Option.get (entity_by_uuid conn parent_uuid) in
  check "original children stay"
    (outline_child_titles original = [ "child-1a"; "child-1b" ]);
  let page_title =
    Option.bind (Ldb.ref_ent original "block/page") (fun p ->
        Ldb.string_value p "block/title")
  in
  check "original stays on source page" (page_title = Some "source")

let test_copy_paste_into_copied_tree_clones () =
  let paste_into_self () =
    let conn = nested_copy_conn () in
    let db = db_of conn in
    let parent = Option.get (source_parent db) in
    let parent_uuid = uuid_of parent in
    let copied = copied_blocks_for db parent true in
    insert_blocks_bang conn copied (target_bm parent)
      ~opts:{ Outliner_core.default_insert_opts with
              sibling = false; keep_uuid = false; outliner_op = Some "paste" }
      ();
    let original = Option.get (entity_by_uuid conn parent_uuid) in
    let clones =
      List.filter (fun b -> ent_title b = Some "parent-1")
        (Ldb.sort_by_order (Ldb.ref_ents original "block/_parent"))
    in
    check "self paste inserts one cloned root" (List.length clones = 1);
    match clones with
    | [ clone ] ->
        check "self paste clone gets a fresh uuid" (uuid_of clone <> parent_uuid);
        check "self paste clone keeps copied children"
          (outline_child_titles clone = [ "child-1a"; "child-1b" ])
    | _ -> ()
  in
  let paste_into_descendant () =
    let conn = nested_copy_conn () in
    let db = db_of conn in
    let parent = Option.get (source_parent db) in
    let child = Option.get (find_block_by_content db "child-1a") in
    let copied = copied_blocks_for db parent true in
    insert_blocks_bang conn copied (target_bm child)
      ~opts:{ Outliner_core.default_insert_opts with
              sibling = true; keep_uuid = false; outliner_op = Some "paste" }
      ();
    let parent_after = Option.get (entity_by_uuid conn (uuid_of parent)) in
    check "descendant paste inserts the clone beside the descendant"
      (outline_child_titles parent_after = [ "child-1a"; "parent-1"; "child-1b" ])
  in
  paste_into_self ();
  paste_into_descendant ()

let test_copy_paste_replaces_empty_child_in_copied_tree () =
  let conn = nested_copy_conn () in
  let child = Option.get (find_block_by_content (db_of conn) "child-1a") in
  let child_uuid = uuid_of child in
  ldb_transact conn ~outliner_op:"save-block"
    [ Add (Entity_id child.id, "block/title", String "") ];
  let db = db_of conn in
  let parent = Option.get (source_parent db) in
  let copied = copied_blocks_for db parent true in
  paste_copied_tree_bang conn copied (entity_by_uuid_exn conn child_uuid)
    { Outliner_core.default_insert_opts with
      keep_uuid = false; replace_empty_target = true; replace_empty_target_specified = true };
  let original = entity_by_uuid_exn conn (uuid_of parent) in
  let clone = entity_by_uuid_exn conn child_uuid in
  check "replacement stays under the original parent"
    (outline_child_titles original = [ "parent-1"; "child-1b" ]);
  check "cloned root reuses the empty child's uuid" (ent_title clone = Some "parent-1");
  check "cloned root keeps both copied children"
    (outline_child_titles clone = [ ""; "child-1b" ])

(* (deftest copy-paste-with-keep-uuid-false-duplicates-nested-tree) *)
let test_copy_paste_with_keep_uuid_false_duplicates_nested_tree () =
  let conn = nested_copy_conn () in
  let db = db_of conn in
  let parent = Option.get (source_parent db) in
  let parent_uuid = uuid_of parent in
  let copied = copied_blocks_for db parent true in
  let target = Option.get (find_block_by_content db "dest-anchor") in
  paste_copied_tree_bang conn copied target
    { Outliner_core.default_insert_opts with keep_uuid = false };
  let db = db_of conn in
  let original = Option.get (entity_by_uuid conn parent_uuid) in
  let dest_page = Option.get (Ldb.get_page db (String "dest")) in
  let dest_parents =
    List.filter
      (fun b -> ent_title b = Some "parent-1")
      (Ldb.sort_by_order (Ldb.ref_ents dest_page "block/_parent"))
  in
  check "original children stay"
    (outline_child_titles original = [ "child-1a"; "child-1b" ]);
  check "one dest parent" (List.length dest_parents = 1);
  (match dest_parents with
   | [ p ] ->
       check "dest parent gets fresh uuid" (uuid_of p <> parent_uuid);
       check "dest parent children duplicated"
         (outline_child_titles p = [ "child-1a"; "child-1b" ])
   | _ -> ())

(* (deftest cut-paste-moves-nested-tree) *)
let test_cut_paste_moves_nested_tree () =
  let conn = nested_copy_conn () in
  let db = db_of conn in
  let parent = Option.get (source_parent db) in
  let parent_uuid = uuid_of parent in
  let copied = copied_blocks_for db parent true in
  let target = Option.get (find_block_by_content db "dest-anchor") in
  delete_blocks_bang conn [ parent ] ();
  paste_copied_tree_bang conn copied target
    { Outliner_core.default_insert_opts with keep_uuid = true };
  let moved = entity_by_uuid conn parent_uuid in
  check "cut paste restores original uuid" (moved <> None);
  (match moved with
   | Some m ->
       check "children moved with parent"
         (outline_child_titles m = [ "child-1a"; "child-1b" ]);
       let page_title =
         Option.bind (Ldb.ref_ent m "block/page") (fun p ->
             Ldb.string_value p "block/title")
       in
       check "moved under dest page" (page_title = Some "dest")
   | None -> ())

(* (deftest non-paste-keep-uuid-reuses-live-child-identities) *)
let test_non_paste_keep_uuid_reuses_live_child_identities () =
  let conn = nested_copy_conn () in
  let db = db_of conn in
  let parent = Option.get (source_parent db) in
  let parent_uuid = uuid_of parent in
  let child_uuids =
    List.sort compare
      (List.map uuid_of
         (Ldb.sort_by_order (Ldb.ref_ents parent "block/_parent")))
  in
  let copied = copied_blocks_for db parent true in
  let target = Option.get (find_block_by_content db "dest-anchor") in
  insert_blocks_bang conn copied (target_bm target)
    ~opts:
      { Outliner_core.default_insert_opts with
        sibling = true; keep_uuid = true; keep_block_order = true }
    ();
  let db = db_of conn in
  let moved = Option.get (entity_by_uuid conn parent_uuid) in
  let dest_page = Option.get (Ldb.get_page db (String "dest")) in
  let dest_parents =
    List.filter
      (fun b -> ent_title b = Some "parent-1")
      (Ldb.sort_by_order (Ldb.ref_ents dest_page "block/_parent"))
  in
  check "one dest parent" (List.length dest_parents = 1);
  (match dest_parents with
   | [ p ] ->
       check "dest parent reuses uuid" (uuid_of p = parent_uuid);
       check "children stay under parent"
         (outline_child_titles moved = [ "child-1a"; "child-1b" ]);
       let moved_child_uuids =
         List.sort compare
           (List.map uuid_of
              (Ldb.sort_by_order (Ldb.ref_ents moved "block/_parent")))
       in
       check "live child identities reused" (moved_child_uuids = child_uuids);
       let dest_child_uuids =
         List.sort compare
           (List.concat_map
              (fun b ->
                List.map uuid_of
                  (Ldb.sort_by_order (Ldb.ref_ents b "block/_parent")))
              dest_parents)
       in
       check "dest child identities match source" (dest_child_uuids = child_uuids);
       let page_title =
         Option.bind (Ldb.ref_ent moved "block/page") (fun p ->
             Ldb.string_value p "block/title")
       in
       check "moved to dest page" (page_title = Some "dest")
   | _ -> ())

(* (deftest undo-restore-keeps-live-child-uuid) *)
let test_undo_restore_keeps_live_child_uuid () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page" }
          ; blocks =
              [ { default_block with b_title = Some "b" }
              ; { default_block with b_title = Some "c"
                ; b_children =
                    [ { default_block with b_title = Some "d" } ] } ] } ]
      ()
  in
  let db = db_of conn in
  let b = Option.get (find_block_by_content db "b") in
  let c = Option.get (find_block_by_content db "c") in
  let d = Option.get (find_block_by_content db "d") in
  let c_uuid = uuid_of c and d_uuid = uuid_of d in
  let restore_payload = copied_blocks_for db c true in
  move_blocks_bang conn [ d ] b
    ~opts:{ Outliner_core.default_insert_opts with sibling = false } ();
  delete_blocks_bang conn [ c ] ();
  insert_blocks_bang conn restore_payload (target_bm b)
    ~opts:
      { Outliner_core.default_insert_opts with
        sibling = true; keep_uuid = true; keep_block_order = true }
    ();
  let restored = entity_by_uuid conn c_uuid in
  check "parent restored" (restored <> None);
  (match restored with
   | Some r ->
       let children =
         Ldb.sort_by_order (Ldb.ref_ents r "block/_parent")
         |> List.filter (fun x ->
                Ldb.value x "logseq.property/created-from-property" = None)
       in
       check "restored children" (List.filter_map ent_title children = [ "d" ]);
       check "live child keeps uuid on undo restore"
         (List.map uuid_of children = [ d_uuid ])
   | None -> ())

(* (deftest paste-page-entity-links-to-existing-page) — cljs 4608885d40:
   pasting a copied page entity links to the existing page instead of
   creating a duplicate page with the same name. *)
let test_paste_page_entity_links_to_existing_page () =
  let conn =
    Db_test_util.create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "PageA" }
          ; blocks = [ { default_block with b_title = Some "a-child" } ] }
        ; { page = { default_page with pg_title = Some "PageB" }
          ; blocks = [ { default_block with b_title = Some "target" } ] } ]
      ()
  in
  let db = db_of conn in
  let page_a = Option.get (Ldb.get_page db (String "pagea")) in
  let copied = [ clipboard_block db page_a ] in
  let target = Option.get (find_block_by_content db "target") in
  insert_blocks_bang conn copied (target_bm target)
    ~opts:
      { Outliner_core.default_insert_opts with
        sibling = true; outliner_op = Some "paste" }
    ();
  let db = db_of conn in
  let pagea_ids =
    Datascript.q_string db
      "[:find [?e ...] :where [?e :block/name \"pagea\"]]"
    |> List.filter_map (function
         | [ Result_entity i ] -> Some i
         | [ Result_value (Int64 i) ] -> Datascript.Util.int64_to_int i
         | _ -> None)
  in
  check "paste must not create a second page entity"
    (List.sort compare pagea_ids = [ page_a.id ]);
  let target' = Option.get (Ldb.ent_of_id db target.id) in
  let siblings =
    match Ldb.ref_ent target' "block/parent" with
    | Some p -> Ldb.sort_by_order (Ldb.ref_ents p "block/_parent")
    | None -> []
  in
  let pasted =
    List.find_opt (fun b -> Ldb.value b "block/link" <> None) siblings
  in
  check "pasted node should be a link node" (pasted <> None);
  (match pasted with
   | Some p -> (
       match Ldb.ref_ent p "block/link" with
       | Some l -> check "link points to existing page" (l.id = page_a.id)
       | None -> ())
   | None -> ())

let copy_paste_asset_fixture ?url mark_children =
  let properties, asset_properties =
    match url with
    | None -> [], []
    | Some url -> [ "url", { default_property with p_type = "url" } ], [ "url", Str url ]
  in
  let conn = create_conn_with_blocks
      ~properties
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Source" }
          ; blocks = [ { default_block with b_title = Some "Parent"
                         ; b_children = [ { default_block with b_title = Some "Image"
                           ; b_properties = asset_properties
                           ; b_children = mark_children } ] } ] }
        ; { page = { default_page with pg_title = Some "Destination" }
          ; blocks = [ { default_block with b_title = Some "Target" } ] } ] () in
  let find title = Option.get (find_block_by_content (db_of conn) title) in
  let asset = find "Image" in
  ldb_transact conn ~outliner_op:"save-block"
    [ Add (Entity_id asset.id, "logseq.property.asset/type", String "png")
    ; Add (Entity_id asset.id, "logseq.property.asset/size", Int64 1L)
    ; Add (Entity_id asset.id, "logseq.property.asset/checksum", String "abc") ];
  conn, find, asset

let test_copy_paste_links_nested_asset () =
  let conn, find, asset =
    copy_paste_asset_fixture [ { default_block with b_title = Some "Caption" } ]
  in
  let parent = find "Parent" in
  let embed_uuid = Common_uuid.new_block_id () in
  insert_blocks_bang conn
    [ [ "block/uuid", Uuid embed_uuid; "block/title", String "Image"
      ; "block/link", Ref_to (Lookup_ref ("block/uuid", Uuid (uuid_of asset))) ] ]
    (target_bm parent) ();
  let target = find "Target" in
  insert_blocks_bang conn (copied_blocks_for (db_of conn) (find "Parent") true)
    (target_bm target)
    ~opts:{ Outliner_core.default_insert_opts with
            sibling = true; outliner_op = Some "paste" } ();
  let dest = Option.get (find_page conn "Destination") in
  let copied_parent =
    List.find (fun block -> ent_title block = Some "Parent") (Ldb.get_children dest) in
  match Ldb.get_children copied_parent with
  | [ _; _ ] as links ->
      List.iter (fun link ->
          check "copied asset and existing embed both link to the original file-owning block"
            (uuid_of link <> uuid_of asset && not (Ldb.asset link)
             && Option.map uuid_of (Ldb.ref_ent link "block/link") = Some (uuid_of asset)))
        links;
      check "caption stays under the source and is not duplicated"
        (List.for_all (fun link -> Ldb.get_children link = []) links
         && outline_child_titles (entity_by_uuid_exn conn (uuid_of asset)) = [ "Caption" ])
  | _ -> Alcotest.fail "expected two asset links under the copied parent"

let test_copied_asset_list_style_is_independent_of_source () =
  let attr = "logseq.property/order-list-type" in
  List.iter (fun numbered ->
    let conn, find, asset = copy_paste_asset_fixture [] in
    let target = find "Target" in
    let number block =
      Outliner_property.set_block_property conn
        (Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid (uuid_of block) ])
        attr (Wire.String "number") in
    number target;
    if not numbered then number asset;
    let source = entity_by_uuid_exn conn (uuid_of asset) in
    let snapshot = List.hd (copied_blocks_for (db_of conn) source true) |> fun block ->
      if numbered then Block_map.put block attr (String "number")
      else Block_map.dissoc block [attr] in
    insert_blocks_bang conn [snapshot] (target_bm target)
      ~opts:{ Outliner_core.default_insert_opts with sibling = true; inherit_list_type = false;
              outliner_op = Some "paste" } ();
    let dest = Option.get (find_page conn "Destination") in
    let copy = List.find (fun b -> Ldb.value b "block/link" <> None) (Ldb.get_children dest) in
    check "paste uses the asset's copied list type" (Plain_value.order_list_type copy =
      if numbered then Some "number" else None);
    if numbered then
      check "the pasted asset takes its destination ordinal"
        (Plain_value.order_list_index copy "number" = Some (Wire.Int 2)))
    [true; false]

let test_copy_paste_skips_unavailable_asset () =
  List.iter (fun permanently_delete ->
      let url = "https://example.com/image.png" in
      let conn, find, asset =
        copy_paste_asset_fixture ~url
          [ { default_block with b_title = Some "Nested image"
            ; b_children = [ { default_block with b_title = Some "Caption" } ] } ]
      in
      let nested = find "Nested image" in
      ldb_transact conn ~outliner_op:"save-block"
        [ Add (Entity_id nested.id, "logseq.property.asset/type", String "png")
        ; Add (Entity_id nested.id, "logseq.property.asset/size", Int64 1L)
        ; Add (Entity_id nested.id, "logseq.property.asset/checksum", String "nested") ];
      let parent = find "Parent" in
      let asset_uuid = uuid_of asset in
      insert_blocks_bang conn
        [ [ "block/uuid", Uuid (Common_uuid.new_block_id ())
          ; "block/title", String "Embedded image"
          ; "block/link", Ref_to (Lookup_ref ("block/uuid", Uuid asset_uuid)) ]
        ; [ "block/uuid", Uuid (Common_uuid.new_block_id ())
          ; "block/title", String "Ordinary child" ] ]
        (target_bm asset)
        ~opts:{ Outliner_core.default_insert_opts with sibling = true } ();
      let copied = copied_blocks_for (db_of conn) parent true in
      let url_uuid = uuid_of (Option.get (Ldb.ref_ent (find "Image") "user.property/url")) in
      check "precondition: clipboard includes the asset's URL value"
        (List.exists (fun b -> Block_map.uuid_attr b "block/uuid" = Some url_uuid) copied);
      ldb_transact conn ~outliner_op:"delete-blocks"
        (Outliner_recycle.recycle_blocks_tx_data (db_of conn) [ asset ] ());
      if permanently_delete then
        check "asset removed from the destination graph"
          (Outliner_recycle.permanently_delete conn asset_uuid)
      else
        check "asset is recycled"
          (Ldb.recycled (entity_by_uuid_exn conn asset_uuid));
      paste_copied_tree_bang conn copied (find "Target") Outliner_core.default_insert_opts;
      let destination = Option.get (find_page conn "Destination") in
      match Ldb.get_children destination with
      | [ _; pasted ] ->
          check "the section retains the caption and ordinary child in order"
            (ent_title pasted = Some "Parent"
             && outline_child_titles pasted = [ "Caption"; "Ordinary child" ]);
          Alcotest.(check int) "no hidden property value under the pasted section" 2
            (List.length (Ldb.ref_ents pasted "block/_parent"))
      | _ -> Alcotest.fail "expected the target and the pasted parent")
    [ true; false ]

let test_copy_paste_asset_keeps_blank_parents_children () =
  let conn, find, asset = copy_paste_asset_fixture [] in
  let target = find "Target" in
  insert_blocks_bang conn
    [ [ "block/uuid", Uuid (Common_uuid.new_block_id ())
      ; "block/title", String "Existing child" ] ]
    (target_bm target) ();
  ldb_transact conn ~outliner_op:"save-block"
    [ Add (Entity_id target.id, "block/title", String "") ];
  let db = db_of conn in
  insert_blocks_bang conn (copied_blocks_for db asset true) (target_bm target)
    ~opts:{ Outliner_core.default_insert_opts with
            sibling = true; outliner_op = Some "paste"
          ; replace_empty_target = true; replace_empty_target_specified = true } ();
  let target = entity_by_uuid_exn conn (uuid_of target) in
  check "blank parent remains a regular block with its child"
    (Ldb.value target "block/link" = None
     && outline_child_titles target = [ "Existing child" ]);
  let page = Option.get (find_page conn "Destination") in
  check "asset paste creates a sibling pointing to the source"
    (List.exists (fun block ->
         Option.map uuid_of (Ldb.ref_ent block "block/link") = Some (uuid_of asset))
       (Ldb.get_children page))

let compensate_report conn ~undo ~kind (report : tx_report) =
  let tx, reverse = Sync_apply.normalized_local_tx_data report in
  Option.get (Sync_replay.apply_history_data conn ~undo ~kind
                (Wire.Array tx) (Wire.Array reverse) [])

let test_cut_paste_restores_asset_identity () =
  let conn, find, source = copy_paste_asset_fixture [] in
  ldb_transact conn ~outliner_op:"save-block"
    [ Add (Entity_id source.id, "block/tags", Ref_to (Ident "logseq.class/Asset"))
    ; Add (Entity_id source.id, "logseq.property.asset/size", Int64 (Int64.of_int source.id)) ];
  let asset = find "Image" in
  let uuid = uuid_of asset in
  let clipboard = List.remove_assoc "block/uuid" (clipboard_block (db_of conn) asset) in
  let target_uuid = uuid_of (find "Target") in
  ldb_transact conn ~outliner_op:"save-block"
    [ Add (Entity_id (find "Target").id, "block/title", String "") ];
  let op name args = Wire.Array [ Wire.Keyword name; Wire.Array args ] in
  apply_ops conn
    [ op "delete-blocks" [ Wire.Array [ Wire.Uuid uuid ]; Wire.Map [] ] ];
  check "cut removes the asset entity" (entity_by_uuid conn uuid = None);
  let paste target replace_empty =
    apply_ops conn
      [ op "insert-blocks"
          [ Ds_wire.transit_of_value
              (Vector [ Map (List.map (fun (a, v) -> Keyword a, v) clipboard) ])
          ; Wire.Uuid target
          ; Wire.Map
              [ Wire.Keyword "outliner-op", Wire.Keyword "paste"
              ; Wire.Keyword "keep-uuid?", Wire.Bool true
              ; Wire.Keyword "sibling?", Wire.Bool true
              ; Wire.Keyword "replace-empty-target?", Wire.Bool replace_empty ] ] ]
  in
  let report = Option.get (Test_shared.last_report_during conn (fun () -> paste target_uuid true)) in
  check "paste restores the original asset UUID" (entity_by_uuid conn uuid <> None);
  let moved = entity_by_uuid_exn conn uuid in
  List.iter (fun attr ->
      check ("preserves " ^ attr) (Ldb.value moved attr = Ldb.value asset attr))
    [ "logseq.property.asset/type"; "logseq.property.asset/checksum"
    ; "logseq.property.asset/size" ];
  let dest = Option.get (find_page conn "Destination") in
  check "asset replaces the placeholder"
    (List.map uuid_of (Ldb.get_children dest) = [ uuid ]
     && Option.map uuid_of (Ldb.ref_ent moved "block/page") = Some (uuid_of dest)
     && entity_by_uuid conn target_uuid = None);
  let replay = Datascript.conn_from_db report.db_after in
  let undone = compensate_report replay ~undo:true ~kind:"paste" report in
  check "paste inverse restores the empty destination"
    (entity_by_uuid replay uuid = None && entity_by_uuid replay target_uuid <> None);
  ignore (compensate_report replay ~undo:false ~kind:"paste" undone);
  check "paste replay restores the asset in place of the placeholder"
    (Option.exists Ldb.asset (entity_by_uuid replay uuid)
     && entity_by_uuid replay target_uuid = None);
  check "paste replay preserves the numeric asset size"
    (Ldb.value (entity_by_uuid_exn replay uuid) "logseq.property.asset/size"
     = Ldb.value asset "logseq.property.asset/size");
  paste uuid false;
  let dest = entity_by_uuid_exn conn (uuid_of dest) in
  match Ldb.get_children dest with
  | [ original; link ] ->
      check "pasting the cut packet again links to the existing asset"
        (uuid_of original = uuid && not (Ldb.asset link)
         && Option.map uuid_of (Ldb.ref_ent link "block/link") = Some uuid)
  | _ -> failwith "expected the original asset and one link"

let paste_outline text =
  let conn = Db_test_util.create_pipeline_conn_with_blocks
    ~pages_and_blocks:
      [ { page = { default_page with pg_title = Some "target" };
          blocks = [ { default_block with b_title = Some "anchor" } ] } ]
    () in
  let anchor = Option.get (find_block_by_content (db_of conn) "anchor") in
  let repo = "paste-outline" in
  Worker_state.set_datascript_conn repo conn;
  let blocks =
    Fun.protect ~finally:(fun () -> Worker_state.drop_datascript_conn repo)
      (fun () ->
        match await (Dispatcher.invoke "thread-api/paste-extract-blocks"
          [ Wire.String repo; Wire.String text; Wire.String (uuid_of anchor) ]) with
        | Wire.Array blocks -> blocks
        | _ -> Alcotest.fail "Expected extracted blocks")
  in
  let opts = Wire.Map
    [ Wire.Keyword "sibling?", Wire.Bool true
    ; Wire.Keyword "keep-uuid?", Wire.Bool true
    ; Wire.Keyword "outliner-op", Wire.Keyword "paste"
    ; Wire.Keyword "outliner-real-op", Wire.Keyword "paste-text" ] in
  apply_ops conn [Wire.Array [Wire.Keyword "insert-blocks";
    Wire.Array [Wire.Array blocks; Wire.Uuid (uuid_of anchor); opts]]];
  let saved = Array.of_list blocks |> Array.map (fun block ->
    let id = Wire.get_exn "block/uuid" block |> Wire.as_uuid |> Option.get in
    entity_by_uuid_exn conn id) in
  conn, anchor, saved

let test_paste_bold_outline_backlinks () =
  let outline link =
    [ None, "**Content**"
    ; Some 0, "**What is a " ^ link ^ "?**"
    ; Some 1, "A " ^ link ^ " is a file."
    ; Some 0, "**Why keep a " ^ link ^ "?**"
    ; Some 3, "To track releases."
    ; Some 0, "**Who needs a " ^ link ^ "?**"
    ; Some 5, "People do." ]
  in
  let text =
    outline "[[changelog]]"
    |> List.map (fun (parent, title) ->
        let indent = match parent with None -> 4 | Some 0 -> 8 | Some _ -> 12 in
        String.make indent ' ' ^ "- " ^ title)
    |> String.concat "\n"
  in
  let conn, anchor, saved = paste_outline text in
  let db = db_of conn in
  check "one changelog page" (page_count db "changelog" = 1);
  check "no emphasis in page name" (page_count db "changelog**" = 0);
  let uuid = uuid_of (Option.get (Ldb.get_page db (String "changelog"))) in
  let expected = outline (Page_ref.to_page_ref uuid) in
  Alcotest.(check int) "outline size" (List.length expected) (Array.length saved);
  List.iteri (fun i (parent, title) ->
    let block = saved.(i) in
    Alcotest.(check (option string)) "stored title" (Some title) (ent_title block);
    Alcotest.(check (list string)) "backlink target"
      (if List.mem i [1; 2; 3; 5] then [uuid] else []) (ref_uuid_set block);
    Option.iter (fun p ->
      check "outline parent" (Ldb.ref_ids block "block/parent" = [saved.(p).id])) parent)
    expected;
  let copied = copied_blocks_for db saved.(0) true in
  paste_copied_tree_bang conn copied anchor
    { Outliner_core.default_insert_opts with keep_uuid = false };
  let db = db_of conn in
  check "copy reuses the original page" (page_count db "changelog" = 1);
  let page = entity_by_uuid_exn conn uuid in
  Alcotest.(check int) "four original and four copied backlinks" 8
    (List.length (Ldb.ref_ents page "block/_refs"))

let test_seeded_outline_roundtrip () =
  for seed = 1 to 64 do
    let rng = Random.State.make [|seed|] in
    let pick = Random.State.int rng in
    let depth = ref 0 in
    let rows = List.init (5 + pick 12) (fun i ->
      depth := if i < 3 then i else 1 + pick (min 5 (!depth + 1));
      let marker = [|""; "**"; "*"; "~~"; "=="|].(pick 5) in
      let name = [|"changelog"; "release notes"; "更新"|].(pick 3) in
      !depth, marker, name)
    in
    let title marker link = marker ^ "See " ^ link ^ marker in
    let lines = List.map (fun (d, marker, name) ->
      String.make (4 * d) ' ' ^ "- " ^ title marker ("[[" ^ name ^ "]]")) rows in
    let text = String.concat "\n" (lines @ ["    - ```text\n      [[literal]]\n      ```"]) in
    let conn, anchor, saved = paste_outline text in
    let label = Printf.sprintf "seed %d" seed in
    Alcotest.(check int) label (List.length rows + 1) (Array.length saved);
    let root = saved.(0) in
    paste_copied_tree_bang conn (copied_blocks_for (db_of conn) root true) anchor
      { Outliner_core.default_insert_opts with keep_uuid = false };
    let storage = Datascript.memory_storage () in
    ignore (Datascript.store ~storage (db_of conn));
    let restored = Option.get (Datascript.restore_conn storage) in
    let db = db_of restored in
    let expected = List.map (fun (d, marker, name) ->
      let uuid = uuid_of (Option.get (Ldb.get_page db (String name))) in
      d, title marker (Page_ref.to_page_ref uuid), [uuid]) rows
      @ [1, "[[literal]]", []] in
    let rec flatten d block =
      let title = Option.get (ent_title block) in
      if title = "[[literal]]" then (
        check label (Ldb.value block "logseq.property.node/display-type" = Some (Keyword "code"));
        check label (Ldb.value block "logseq.property.code/lang" = Some (String "text")));
      let pages = Ldb.ref_ents block "block/refs"
        |> List.filter (fun e -> Ldb.ident_of e = None)
        |> List.map uuid_of in
      (d, title, pages) ::
      List.concat_map (flatten (d + 1)) (Ldb.sort_by_order (Ldb.ref_ents block "block/_parent"))
    in
    let parent = Option.get (Ldb.ref_ent (entity_by_uuid_exn restored (uuid_of anchor)) "block/parent") in
    let roots = Ldb.ref_ents parent "block/_parent"
      |> List.filter (fun b -> uuid_of b <> uuid_of anchor) in
    Alcotest.(check int) label 2 (List.length roots);
    List.iter (fun b ->
      Alcotest.(check (list (triple int string (list string)))) label expected (flatten 0 b))
      roots;
    Alcotest.(check int) label 0 (page_count db "literal")
  done

let copy_paste_cases : unit Alcotest.test_case list =
  [ Alcotest.test_case "paste-bold-outline-backlinks" `Quick test_paste_bold_outline_backlinks;
    Alcotest.test_case "seeded-outline-roundtrip" `Quick test_seeded_outline_roundtrip;
    Alcotest.test_case "copy-paste-keeps-original-children-when-uuids-still-exist" `Quick test_copy_paste_keeps_original_children_when_uuids_still_exist;
    Alcotest.test_case "copy-paste-keeps-original-children-when-pasting-beside-existing-block" `Quick test_copy_paste_keeps_original_children_when_pasting_beside_existing_block;
    Alcotest.test_case "copy-paste-with-keep-uuid-false-duplicates-nested-tree" `Quick test_copy_paste_with_keep_uuid_false_duplicates_nested_tree;
    Alcotest.test_case "copy-paste-into-copied-tree-clones" `Quick test_copy_paste_into_copied_tree_clones;
    Alcotest.test_case "copy-paste-replaces-empty-child-in-copied-tree" `Quick test_copy_paste_replaces_empty_child_in_copied_tree;
    Alcotest.test_case "cut-paste-moves-nested-tree" `Quick test_cut_paste_moves_nested_tree;
    Alcotest.test_case "cut-paste-restores-asset-identity" `Quick test_cut_paste_restores_asset_identity;
    Alcotest.test_case "non-paste-keep-uuid-reuses-live-child-identities" `Quick test_non_paste_keep_uuid_reuses_live_child_identities;
    Alcotest.test_case "undo-restore-keeps-live-child-uuid" `Quick test_undo_restore_keeps_live_child_uuid;
    Alcotest.test_case "paste-page-entity-links-to-existing-page" `Quick test_paste_page_entity_links_to_existing_page;
    Alcotest.test_case "paste-beside-embed" `Quick test_paste_beside_embed;
    Alcotest.test_case "paste-copied-blocks-consumes-empty-target" `Quick test_paste_copied_blocks_consumes_empty_target;
    Alcotest.test_case "copied-asset-list-style-is-independent-of-source" `Quick
      test_copied_asset_list_style_is_independent_of_source;
    Alcotest.test_case "copy-paste-links-nested-asset" `Quick test_copy_paste_links_nested_asset
  ; Alcotest.test_case "copy-paste-skips-unavailable-asset" `Quick
      test_copy_paste_skips_unavailable_asset
  ; Alcotest.test_case "copy-paste-asset-keeps-blank-parents-children" `Quick
      test_copy_paste_asset_keeps_blank_parents_children ]

(* ---------- cut_paste_property_test.cljs ---------- *)

(* cljs property-contents — entity -> :db/ident | :block/journal-day |
   property-value-content | :block/uuid; coll -> set of contents; scalar
   passthrough. *)
let rec value_contents (db : db) (tv : tx_value) : value option =
  match tv with
  | One_value (Ref id) ->
      entity_contents db
        { db_id = Some (Entity_id id); attrs = [] }
  | One_value v -> Some v
  | Many_values vs when List.for_all (function Ref _ -> true | _ -> false) vs ->
      Some
        (Datascript.Set
           (List.filter_map
              (fun v ->
                match v with
                | Ref id ->
                    entity_contents db
                      { db_id = Some (Entity_id id); attrs = [] }
                | _ -> None)
              vs))
  | Many_values vs -> Some (Datascript.Set vs)
  | One_entity te -> entity_contents db te
  | Many_entities tes ->
      Some (Datascript.Set (List.filter_map (entity_contents db) tes))
and entity_contents (db : db) (te : tx_entity) : value option =
  match te.db_id with
  | Some (Entity_id id) -> (
      match Ldb.ent_of_id db id with
      | Some e -> (
          match Ldb.ident_of e with
          | Some i -> Some (Datascript.Keyword i)
          | None ->
              List.find_map
                (fun f -> f ())
                [ (fun () -> Ldb.value e "block/journal-day")
                ; (fun () -> Ldb.value e "block/title")
                ; (fun () -> Ldb.value e "logseq.property/value")
                ; (fun () ->
                      Option.map
                        (fun u -> Datascript.Uuid u)
                        (Ldb.uuid_value e "block/uuid")) ] )
      | None -> None)
  | _ -> None

let property_contents (db : db) (block : entity) (a : attr) : value option =
  match List.assoc_opt a (Datascript.entity_attrs block) with
  | Some tv -> value_contents db tv
  | None -> None

(* cljs set equality is order-insensitive *)
let rec value_eq (x : value) (y : value) : bool =
  match x, y with
  | Datascript.Set xs, Datascript.Set ys ->
      List.length xs = List.length ys
      && List.for_all (fun v -> List.exists (value_eq v) ys) xs
  | Datascript.List xs, Datascript.List ys
  | Datascript.Vector xs, Datascript.Vector ys ->
      List.length xs = List.length ys && List.for_all2 value_eq xs ys
  | _, _ -> x = y

let contents_eq (db : db) (block : entity) (a : attr) (want : value) : bool =
  match property_contents db block a with
  | Some got -> value_eq got want
  | None -> false

(* cljs assert-properties *)
let assert_properties (db : db) (block : entity)
    (expected : (attr * value) list) : unit =
  List.iter
    (fun (ident, want) -> check ident (contents_eq db block ident want))
    expected

type paste_case =
  { pc_title : string
  ; pc_properties : (string * property_decl) list
  ; pc_extra_pages : page_blocks list
  ; pc_block_title : string
  ; pc_block_tags : string list
  ; pc_block_props : (string * prop_value) list
  ; pc_expected : (string * value) list }

let closed_choice_uuid = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"

(* cljs property-cases — block_props are :build/properties values (edn),
   expected are cljs property-contents results. Int/Uuid/Bool in
   pc_block_props are Db_test_util edn ctors (shadowed by open Datascript
   above); in pc_expected they are Datascript value ctors. *)
let cut_property_cases : paste_case list =
  [ { pc_title = "default cardinality-one text"
    ; pc_properties =
        [ "p1", { default_property with p_type = "default" } ]
    ; pc_extra_pages = []
    ; pc_block_title = "b1"
    ; pc_block_tags = []
    ; pc_block_props = [ "p1", Str "value" ]
    ; pc_expected = [ "user.property/p1", String "value" ] }
  ; { pc_title = "default cardinality-many text"
    ; pc_properties =
        [ "p-many"
        , { default_property with p_type = "default"
          ; p_cardinality_many = true } ]
    ; pc_extra_pages = []
    ; pc_block_title = "b1"
    ; pc_block_tags = []
    ; pc_block_props = [ "p-many", Set_ [ Str "alpha"; Str "beta" ] ]
    ; pc_expected =
        [ "user.property/p-many"
        , Set [ String "alpha"; String "beta" ] ] }
  ; { pc_title = "number cardinality-one"
    ; pc_properties =
        [ "num", { default_property with p_type = "number" } ]
    ; pc_extra_pages = []
    ; pc_block_title = "b1"
    ; pc_block_tags = []
    ; pc_block_props = [ "num", Db_test_util.Int64 2 ]
    ; pc_expected = [ "user.property/num", Int64 2L ] }
  ; { pc_title = "number cardinality-many"
    ; pc_properties =
        [ "num-many"
        , { default_property with p_type = "number"
          ; p_cardinality_many = true } ]
    ; pc_extra_pages = []
    ; pc_block_title = "b1"
    ; pc_block_tags = []
    ; pc_block_props =
        [ "num-many", Set_ [ Db_test_util.Int64 3; Db_test_util.Int64 4 ] ]
    ; pc_expected =
        [ "user.property/num-many", Set [ Int64 3L; Int64 4L ] ] }
  ; { pc_title = "url cardinality-one"
    ; pc_properties =
        [ "link", { default_property with p_type = "url" } ]
    ; pc_extra_pages = []
    ; pc_block_title = "b1"
    ; pc_block_tags = []
    ; pc_block_props = [ "link", Str "https://logseq.com" ]
    ; pc_expected =
        [ "user.property/link", String "https://logseq.com" ] }
  ; { pc_title = "url cardinality-many"
    ; pc_properties =
        [ "link-many"
        , { default_property with p_type = "url"
          ; p_cardinality_many = true } ]
    ; pc_extra_pages = []
    ; pc_block_title = "b1"
    ; pc_block_tags = []
    ; pc_block_props =
        [ "link-many"
        , Set_ [ Str "https://logseq.com"; Str "https://example.com" ] ]
    ; pc_expected =
        [ "user.property/link-many"
        , Set [ String "https://logseq.com"; String "https://example.com" ] ] }
  ; { pc_title = "checkbox"
    ; pc_properties =
        [ "done", { default_property with p_type = "checkbox" } ]
    ; pc_extra_pages = []
    ; pc_block_title = "b1"
    ; pc_block_tags = []
    ; pc_block_props = [ "done", Db_test_util.Bool true ]
    ; pc_expected = [ "user.property/done", Bool true ] }
  ; { pc_title = "datetime"
    ; pc_properties =
        [ "when", { default_property with p_type = "datetime" } ]
    ; pc_extra_pages = []
    ; pc_block_title = "b1"
    ; pc_block_tags = []
    ; pc_block_props = [ "when", Db_test_util.Int64 1700000000000 ]
    ; pc_expected = [ "user.property/when", Int64 1700000000000L ] }
  ; { pc_title = "date cardinality-one"
    ; pc_properties =
        [ "due", { default_property with p_type = "date" } ]
    ; pc_extra_pages =
        [ { page = { default_page with pg_journal = Some 20250203 }
          ; blocks = [] } ]
    ; pc_block_title = "b1"
    ; pc_block_tags = []
    ; pc_block_props = [ "due", build_page_ref ~journal:20250203 () ]
    ; pc_expected = [ "user.property/due", Int64 20250203L ] }
  ; { pc_title = "date cardinality-many"
    ; pc_properties =
        [ "due-many"
        , { default_property with p_type = "date"
          ; p_cardinality_many = true } ]
    ; pc_extra_pages =
        [ { page = { default_page with pg_journal = Some 20250203 }
          ; blocks = [] }
        ; { page = { default_page with pg_journal = Some 20250204 }
          ; blocks = [] } ]
    ; pc_block_title = "b1"
    ; pc_block_tags = []
    ; pc_block_props =
        [ "due-many"
        , Set_
            [ build_page_ref ~journal:20250203 ()
            ; build_page_ref ~journal:20250204 () ] ]
    ; pc_expected =
        [ "user.property/due-many", Set [ Int64 20250203L; Int64 20250204L ] ] }
  ; { pc_title = "node page ref"
    ; pc_properties =
        [ "page", { default_property with p_type = "node" } ]
    ; pc_extra_pages =
        [ { page = { default_page with pg_title = Some "Linked Page" }
          ; blocks = [] } ]
    ; pc_block_title = "b1"
    ; pc_block_tags = []
    ; pc_block_props =
        [ "page", build_page_ref ~title:"Linked Page" () ]
    ; pc_expected = [ "user.property/page", String "Linked Page" ] }
  ; { pc_title = "node cardinality-many"
    ; pc_properties =
        [ "pages"
        , { default_property with p_type = "node"
          ; p_cardinality_many = true } ]
    ; pc_extra_pages =
        [ { page = { default_page with pg_title = Some "Page A" }
          ; blocks = [] }
        ; { page = { default_page with pg_title = Some "Page B" }
          ; blocks = [] } ]
    ; pc_block_title = "b1"
    ; pc_block_tags = []
    ; pc_block_props =
        [ "pages"
        , Set_
            [ build_page_ref ~title:"Page A" ()
            ; build_page_ref ~title:"Page B" () ] ]
    ; pc_expected =
        [ "user.property/pages"
        , Set [ String "Page A"; String "Page B" ] ] }
  ; { pc_title = "asset ref"
    ; pc_properties =
        [ "cover", { default_property with p_type = "asset" } ]
    ; pc_extra_pages =
        [ { page =
              { default_page with pg_title = Some "poster"
              ; pg_tags = [ "logseq.class/Asset" ] }
          ; blocks = [] } ]
    ; pc_block_title = "b1"
    ; pc_block_tags = []
    ; pc_block_props =
        [ "cover", build_page_ref ~title:"poster" () ]
    ; pc_expected = [ "user.property/cover", String "poster" ] }
  ; { pc_title = "closed-value status"
    ; pc_properties = []
    ; pc_extra_pages = []
    ; pc_block_title = "b1"
    ; pc_block_tags = []
    ; pc_block_props =
        [ "logseq.property/status", Kw "logseq.property/status.doing" ]
    ; pc_expected =
        [ "logseq.property/status"
        , Keyword "logseq.property/status.doing" ] }
  ; { pc_title = "closed-value default choice"
    ; pc_properties =
        [ "choice"
        , { default_property with p_type = "default"
          ; p_closed_values =
              [ { cv_value = "red"; cv_uuid = Some closed_choice_uuid
                ; cv_ident = None; cv_icon = None; cv_properties = [] } ] } ]
    ; pc_extra_pages = []
    ; pc_block_title = "b1"
    ; pc_block_tags = []
    ; pc_block_props =
        [ "choice", Vec [ Kw "block/uuid"; Uuid closed_choice_uuid ] ]
    ; pc_expected = [ "user.property/choice", String "red" ] }
  ; { pc_title = "query property value"
    ; pc_properties = []
    ; pc_extra_pages = []
    ; pc_block_title = "query-b1"
    ; pc_block_tags = [ "logseq.class/Query" ]
    ; pc_block_props =
        [ "logseq.property/query", Str "(priority High)" ]
    ; pc_expected =
        [ "logseq.property/query", String "(priority High)" ] } ]

(* cljs create-case-conn *)
let create_case_conn (c : paste_case) : conn =
  Db_test_util.create_conn_with_blocks ~properties:c.pc_properties
    ~pages_and_blocks:
      ({ page = { default_page with pg_title = Some "page1" }
       ; blocks =
           [ { default_block with b_title = Some c.pc_block_title
             ; b_properties = c.pc_block_props
             ; b_tags = c.pc_block_tags }
           ; { default_block with b_title = Some "target" } ] }
       :: c.pc_extra_pages)
    ()

(* cljs find-source-block *)
let find_source_block (db : db) (c : paste_case) : entity =
  Option.get (find_block_by_content db c.pc_block_title)

(* cljs cut-paste! *)
let cut_paste_bang conn (block : entity) (target : entity)
    (include_property_block : bool) : Block_map.t list =
  let copied = copied_blocks_for (db_of conn) block include_property_block in
  delete_blocks_bang conn [ block ] ();
  paste_copied_tree_bang conn copied target
    { Outliner_core.default_insert_opts with keep_uuid = true };
  copied

(* (deftest omitting-property-value-children-throws-missing-entity) *)
let test_omitting_property_value_children_throws_missing_entity () =
  let c = List.hd cut_property_cases in
  let conn = create_case_conn c in
  let db = db_of conn in
  let block = find_source_block db c in
  let target = Option.get (find_block_by_content db "target") in
  let copied = copied_blocks_for db block false in
  let value_uuid =
    Option.bind (Ldb.ref_ent block "user.property/p1") (fun e ->
        Ldb.uuid_value e "block/uuid")
  in
  check "default copy omits the property-value child"
    (List.length copied = 1);
  check "value child is uuid" (value_uuid <> None);
  delete_blocks_bang conn [ block ] ();
  (match value_uuid with
   | Some u ->
       check "cut hard-retracts the property-value child"
         (Datascript.entity (db_of conn)
            (Lookup_ref ("block/uuid", Uuid u)) = None)
   | None -> ());
  throws_with "paste without value child throws"
    "Nothing found for entity id" (fun () ->
      insert_blocks_bang conn copied (target_bm target)
        ~opts:
          { Outliner_core.default_insert_opts with
            sibling = true; keep_uuid = true; outliner_op = Some "paste" }
        ())

(* (deftest cut-paste-restores-all-property-types) *)
let test_cut_paste_restores_all_property_types () =
  List.iter
    (fun (c : paste_case) ->
      let conn = create_case_conn c in
      let db = db_of conn in
      let block = find_source_block db c in
      let target = Option.get (find_block_by_content db "target") in
      let block_uuid = uuid_of block in
      check (c.pc_title ^ " source block exists") (block.id > 0);
      ignore (cut_paste_bang conn block target true);
      let db = db_of conn in
      let pasted =
        Datascript.entity db (Lookup_ref ("block/uuid", Uuid block_uuid))
      in
      check (c.pc_title ^ " pasted") (pasted <> None);
      (match pasted with
       | Some p -> assert_properties db p c.pc_expected
       | None -> ()))
    cut_property_cases

(* (deftest copy-paste-duplicates-text-property-values) *)
let test_copy_paste_duplicates_text_property_values () =
  let c = List.hd cut_property_cases in
  let conn = create_case_conn c in
  let db = db_of conn in
  let block = find_source_block db c in
  let target = Option.get (find_block_by_content db "target") in
  let original_uuid = uuid_of block in
  let original_value_uuid =
    Option.bind (Ldb.ref_ent block "user.property/p1") (fun e ->
        Ldb.uuid_value e "block/uuid")
  in
  let copied = copied_blocks_for db block true in
  insert_blocks_bang conn copied (target_bm target)
    ~opts:
      { Outliner_core.default_insert_opts with
        sibling = true; keep_uuid = false; outliner_op = Some "paste" }
    ();
  let db = db_of conn in
  let original = Option.get (entity_by_uuid conn original_uuid) in
  let pasted =
      (List.concat
         (Datascript.q_string db
            "[:find [?b ...] :where [?b :block/title \"b1\"] \
             [?b :block/parent]]")
      |> List.filter_map
           (function
             | Result_entity id -> Some id
             | Result_value (Int64 id) -> Datascript.Util.int64_to_int id
             | _ -> None))
    |> List.filter_map (Ldb.ent_of_id db)
    |> List.find_opt (fun e -> e.id <> original.id)
  in
  check "original block remains" (original.id > 0);
  check "pasted duplicate exists" (pasted <> None);
  check "original value"
    (contents_eq db original "user.property/p1" (String "value"));
  (match pasted with
   | Some p ->
       check "pasted value"
         (contents_eq db p "user.property/p1" (String "value"));
       let pasted_value_uuid =
         Option.bind (Ldb.ref_ent p "user.property/p1") (fun e ->
             Ldb.uuid_value e "block/uuid")
       in
       check "copy duplicates the text property value"
         (pasted_value_uuid <> None && pasted_value_uuid <> original_value_uuid)
   | None -> ())

(* (deftest copy-paste-text-property-value-as-regular-block) *)
let test_copy_paste_text_property_value_as_regular_block () =
  let c = List.hd cut_property_cases in
  let conn = create_case_conn c in
  let db = db_of conn in
  let block = find_source_block db c in
  let target = Option.get (find_block_by_content db "target") in
  let block_uuid = uuid_of block and target_uuid = uuid_of target in
  let value = Option.get (Ldb.ref_ent block "user.property/p1") in
  let original_value_uuid = uuid_of value in
  let copied = copied_blocks_for db value true in
  insert_blocks_bang conn copied (target_bm target)
    ~opts:
      { Outliner_core.default_insert_opts with
        sibling = true; keep_uuid = false; outliner_op = Some "paste" }
    ();
  let db = db_of conn in
  let original = Option.get (Ldb.ent_of_id db block.id) in
  let target' = Option.get (Ldb.ent_of_id db target.id) in
  let siblings =
    match Ldb.ref_ent target' "block/parent" with
    | Some p ->
        Ldb.sort_by_order (Ldb.ref_ents p "block/_parent")
        |> List.filter (fun b ->
               Ldb.value b "logseq.property/created-from-property" = None)
    | None -> []
  in
  let pasted =
    List.find_opt
      (fun b -> not (List.mem (uuid_of b) [ block_uuid; target_uuid ]))
      siblings
  in
  check "original keeps its text property value"
    (contents_eq db original "user.property/p1" (String "value"));
  check "original value uuid kept"
    (Option.bind (Ldb.ref_ent original "user.property/p1") (fun e ->
         Ldb.uuid_value e "block/uuid") = Some original_value_uuid);
  check "pasted as visible outline block" (pasted <> None);
  (match pasted with
   | Some p ->
       check "pasted title" (ent_title p = Some "value");
       check "pasted is a regular block"
         (Ldb.value p "logseq.property/created-from-property" = None);
       check "pasted gets new uuid" (uuid_of p <> original_value_uuid);
       check "outline sibling titles include value"
         (List.mem "value" (outline_sibling_titles target'))
   | None -> ())

(* (deftest cut-paste-text-property-value-as-regular-block) *)
let test_cut_paste_text_property_value_as_regular_block () =
  let c = List.hd cut_property_cases in
  let conn = create_case_conn c in
  let db = db_of conn in
  let block = find_source_block db c in
  let target = Option.get (find_block_by_content db "target") in
  let value = Option.get (Ldb.ref_ent block "user.property/p1") in
  let value_uuid = uuid_of value in
  let copied = copied_blocks_for db value true in
  delete_blocks_bang conn [ value ] ();
  insert_blocks_bang conn copied (target_bm target)
    ~opts:
      { Outliner_core.default_insert_opts with
        sibling = true; keep_uuid = true; outliner_op = Some "paste" }
    ();
  let db = db_of conn in
  let host = Option.get (Ldb.ent_of_id db block.id) in
  let target' = Option.get (Ldb.ent_of_id db target.id) in
  let pasted =
    Datascript.entity db (Lookup_ref ("block/uuid", Uuid value_uuid))
  in
  check "cut removes text property value from host"
    (property_contents db host "user.property/p1" = None);
  check "cut text property value pastes as a block" (pasted <> None);
  (match pasted with
   | Some p ->
       check "pasted title" (ent_title p = Some "value");
       check "cut+paste converts value to regular block"
         (Ldb.value p "logseq.property/created-from-property" = None);
       check "outline sibling titles include value"
         (List.mem "value" (outline_sibling_titles target'))
   | None -> ())

let cut_paste_cases : unit Alcotest.test_case list =
  [ Alcotest.test_case "omitting-property-value-children-throws-missing-entity" `Quick test_omitting_property_value_children_throws_missing_entity;
    Alcotest.test_case "cut-paste-restores-all-property-types" `Quick test_cut_paste_restores_all_property_types;
    Alcotest.test_case "copy-paste-duplicates-text-property-values" `Quick test_copy_paste_duplicates_text_property_values;
    Alcotest.test_case "copy-paste-text-property-value-as-regular-block" `Quick test_copy_paste_text_property_value_as_regular_block;
    Alcotest.test_case "cut-paste-text-property-value-as-regular-block" `Quick test_cut_paste_text_property_value_as_regular_block ]

(* Upload command canonicalization. *)

let wkw s = Wire.Keyword s
let wmap kvs = Wire.Map kvs
let warr xs = Wire.Array xs
let wop name args = Wire.Array [ Wire.Keyword name; Wire.Array args ]

let wmeta (k : string) (v : Wire.t) : Wire.t * Wire.t = (wkw k, v)

(* cljs {:outliner-op op :outliner-ops ops} tx-meta *)
let tx_meta (op : string) (ops : Wire.t list) : (Wire.t * Wire.t) list =
  [ wmeta "outliner-op" (wkw op); wmeta "outliner-ops" (Wire.Array ops) ]

(* cljs literal tx-data item {:e :a :v :added} *)
let tx_datom e a v added : Wire.t =
  wmap
    [ wkw "e", Wire.Int e
    ; wkw "a", wkw a
    ; wkw "v", v
    ; wkw "added", Wire.Bool added ]

let derive_ops before after data meta =
  Outliner_op_construct.derive_upload_ops before after data
    (Ds_wire.tx_meta_of_transit (Wire.Map meta))

(* op entry = [op-name [args]] *)
let op_name (entry : Wire.t) : string =
  match Wire.as_seq entry with
  | Wire.Keyword n :: _ -> n
  | _ -> ""

(* nth arg of an [op [args]] entry; cljs (get-in entry [1 n]) *)
let op_arg (entry : Wire.t) (n : int) : Wire.t =
  match Wire.as_seq entry with
  | [ _; args ] ->
      (match List.nth_opt (Wire.as_seq args) n with
       | Some v -> v
       | None -> Wire.Nil)
  | _ -> Wire.Nil

let wget (k : string) (w : Wire.t) : Wire.t =
  match Wire.get k w with Some v -> v | None -> Wire.Nil

(* cljs = for wire data: maps and sets compare unordered; sequential
   collections compare across vector/list. *)
let rec wire_equal (a : Wire.t) (b : Wire.t) : bool =
  match a, b with
  | Wire.Map xs, Wire.Map ys ->
      List.length xs = List.length ys
      && List.for_all
           (fun (k, v) ->
             match List.find_opt (fun (k2, _) -> wire_equal k k2) ys with
             | Some (_, v2) -> wire_equal v v2
             | None -> false)
           xs
  | (Wire.Array xs | Wire.List xs), (Wire.Array ys | Wire.List ys) ->
      List.length xs = List.length ys && List.for_all2 wire_equal xs ys
  | Wire.Set xs, Wire.Set ys ->
      List.length xs = List.length ys
      && List.for_all (fun x -> List.exists (fun y -> wire_equal x y) ys) xs
  | _ -> a = b

let wire_list_equal (xs : Wire.t list) (ys : Wire.t list) : bool =
  List.length xs = List.length ys && List.for_all2 wire_equal xs ys

(* cljs (d/transact! conn [{:db/id -1 ...}]) — tag entity tx used by the
   retracted-ref tests *)
let transact_tag conn (tag_uuid : string) : unit =
  ignore
    (Datascript.transact_conn conn
       [ Entity
           { db_id = Some (Entity_id (-1))
           ; attrs =
               [ "block/uuid", One_value (Uuid tag_uuid)
               ; "block/title", One_value (String "Tag")
               ; "block/name", One_value (String "tag")
               ; "block/tags", One_value (Keyword "logseq.class/Tag") ] } ])

(* (deftest derive-upload-ops-canonicalizes-create-page-uuid-test) *)
let test_derive_create_page_canonicalizes_uuid () =
  let conn = create_conn_with_blocks () in
  let page_uuid = gen_uuid () in
  let tx_data =
    [ tx_datom 1 "block/title" (Wire.String "Created Page") true
    ; tx_datom 1 "block/uuid" (Wire.Uuid page_uuid) true ]
  in
  let meta =
    tx_meta "create-page"
      [ wop "create-page"
          [ Wire.String "Created Page"
          ; wmap
              [ wkw "redirect?", Wire.Bool false
              ; wkw "split-namespace?", Wire.Bool true
              ; wkw "tags", Wire.List [] ] ] ]
  in
  let db = db_of conn in
  let forward = derive_ops db db tx_data meta in
  check "forward op is create-page"
    (forward <> [] && op_name (List.hd forward) = "create-page");
  check "create-page forward keeps created uuid"
    (wget "uuid" (op_arg (List.hd forward) 1) = Wire.Uuid page_uuid)
(* (deftest derive-upload-ops-delete-blocks-with-stale-id-keeps-id-test) *)
let test_derive_delete_blocks_stale_id_keeps_id () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page" }
          ; blocks =
              [ { default_block with b_title = Some "parent"
                ; b_children =
                    [ { default_block with b_title = Some "child" } ] } ] } ]
      ()
  in
  let db = db_of conn in
  let child = Option.get (find_block_by_content db "child") in
  let stale_id = 99999999 in
  let meta =
    tx_meta "delete-blocks"
      [ wop "delete-blocks"
          [ warr [ Wire.Int child.id; Wire.Int stale_id ]; wmap [] ] ]
  in
  let forward = derive_ops db db [] meta in
  check "unresolved numeric id kept in forward ops"
    (wire_list_equal forward
       [ wop "delete-blocks"
           [ warr [ Wire.Uuid (uuid_of child); Wire.Int stale_id ]
           ; wmap [] ] ])

(* (deftest derive-upload-ops-delete-blocks-prefers-retracted-tx-data-ids-test) *)
let test_derive_delete_blocks_prefers_retracted_tx_data_ids () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page" }
          ; blocks =
              [ { default_block with b_title = Some "parent"
                ; b_children =
                    [ { default_block with b_title = Some "child" } ] } ] } ]
      ()
  in
  let db = db_of conn in
  let child = Option.get (find_block_by_content db "child") in
  let stale_id = 99999999 in
  let tx_report =
    Datascript.with_tx db [ RetractEntity (Entity_id child.id) ]
  in
  let meta =
    tx_meta "delete-blocks"
      [ wop "delete-blocks"
          [ warr [ Wire.Int child.id; Wire.Int stale_id ]; wmap [] ] ]
  in
  let forward =
    derive_ops db tx_report.db_after
      (Db_normalize.wire_of_datoms tx_report.tx_data)
      meta
  in
  check "forward prefers retracted tx-data ids"
    (wire_list_equal forward
       [ wop "delete-blocks"
           [ warr [ Wire.Uuid (uuid_of child) ]; wmap [] ] ])

(* (deftest derive-upload-ops-move-blocks-resolves-target-id-from-tx-data-test) *)
let test_derive_move_blocks_resolves_target_id_from_tx_data () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page" }
          ; blocks = [ { default_block with b_title = Some "child" } ] } ]
      ()
  in
  let db = db_of conn in
  let child = Option.get (find_block_by_content db "child") in
  let stale_target_id = 9999999 in
  let target_uuid = gen_uuid () in
  let tx_data =
    [ tx_datom stale_target_id "block/uuid" (Wire.Uuid target_uuid) false ]
  in
  let meta =
    tx_meta "move-blocks"
      [ wop "move-blocks"
          [ warr [ Wire.Int child.id ]
          ; Wire.Int stale_target_id
          ; wmap [ wkw "sibling?", Wire.Bool true ] ] ]
  in
  let forward = derive_ops db db tx_data meta in
  check "stale numeric target id resolves via tx-data uuid"
    (match forward with
     | entry :: _ -> op_arg entry 1 = Wire.Uuid target_uuid
     | [] -> false)

(* (deftest derive-upload-ops-save-block-resolves-retracted-ref-id-from-db-before-test) *)
let test_derive_save_block_resolves_retracted_ref_from_db_before () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page" }
          ; blocks = [ { default_block with b_title = Some "child" } ] } ]
      ()
  in
  let db = db_of conn in
  let child = Option.get (find_block_by_content db "child") in
  let child_uuid = uuid_of child in
  let tag_uuid = gen_uuid () in
  transact_tag conn tag_uuid;
  let db = db_of conn in
  let tag =
    Option.get
      (Datascript.entity db (Lookup_ref ("block/uuid", Uuid tag_uuid)))
  in
  let tx_report =
    Datascript.with_tx db [ RetractEntity (Entity_id tag.id) ]
  in
  let meta =
    tx_meta "save-block"
      [ wop "save-block"
          [ wmap
              [ wkw "block/uuid", Wire.Uuid child_uuid
              ; wkw "block/tags", Wire.Set [ Wire.Int tag.id ] ]
          ; wmap [] ] ]
  in
  let forward =
    derive_ops db tx_report.db_after
      (Db_normalize.wire_of_datoms tx_report.tx_data)
      meta
  in
  check "save-block ref canonicalized via db-before"
    (match forward with
     | entry :: _ ->
         wire_equal
           (wget "block/tags" (op_arg entry 0))
           (Wire.Set [ warr [ wkw "block/uuid"; Wire.Uuid tag_uuid ] ])
     | [] -> false)

(* (deftest derive-upload-ops-insert-blocks-resolves-retracted-ref-id-from-tx-data-test) *)
let test_derive_insert_blocks_resolves_retracted_ref_from_tx_data () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page" }
          ; blocks = [ { default_block with b_title = Some "target" } ] } ]
      ()
  in
  let db = db_of conn in
  let target = Option.get (find_block_by_content db "target") in
  let tag_uuid = gen_uuid () in
  transact_tag conn tag_uuid;
  let db = db_of conn in
  let tag =
    Option.get
      (Datascript.entity db (Lookup_ref ("block/uuid", Uuid tag_uuid)))
  in
  let tx_report =
    Datascript.with_tx db [ RetractEntity (Entity_id tag.id) ]
  in
  let meta =
    tx_meta "insert-blocks"
      [ wop "insert-blocks"
          [ warr
              [ wmap
                  [ wkw "block/uuid", Wire.Uuid (gen_uuid ())
                  ; wkw "block/title", Wire.String "new child"
                  ; wkw "block/tags", Wire.Set [ Wire.Int tag.id ] ] ]
          ; Wire.Int target.id
          ; wmap [ wkw "sibling?", Wire.Bool true ] ] ]
  in
  let forward =
    derive_ops db tx_report.db_after
      (Db_normalize.wire_of_datoms tx_report.tx_data)
      meta
  in
  check "insert-blocks ref canonicalized via tx-data"
    (match forward with
     | entry :: _ ->
         (match Wire.as_seq (op_arg entry 0) with
          | first_block :: _ ->
              wire_equal
                (wget "block/tags" first_block)
                (Wire.Set [ warr [ wkw "block/uuid"; Wire.Uuid tag_uuid ] ])
          | [] -> false)
     | [] -> false)

(* (deftest derive-upload-ops-apply-template-canonicalizes-template-block-refs-test) *)
let test_derive_apply_template_canonicalizes_template_block_refs () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page" }
          ; blocks =
              [ { default_block with b_title = Some "template" }
              ; { default_block with b_title = Some "target" } ] } ]
      ()
  in
  let db = db_of conn in
  let template = Option.get (find_block_by_content db "template") in
  let target = Option.get (find_block_by_content db "target") in
  let template_uuid = uuid_of template in
  let target_uuid = uuid_of target in
  let inserted_uuid = gen_uuid () in
  let tag_uuid = gen_uuid () in
  transact_tag conn tag_uuid;
  let db = db_of conn in
  let tag =
    Option.get
      (Datascript.entity db (Lookup_ref ("block/uuid", Uuid tag_uuid)))
  in
  let tx_report =
    Datascript.with_tx db [ RetractEntity (Entity_id tag.id) ]
  in
  let meta =
    [ wmeta "outliner-op" (wkw "apply-template")
    ; ( wmeta "outliner-ops"
          (warr
             [ wop "apply-template"
                 [ Wire.Uuid template_uuid
                 ; Wire.Uuid target_uuid
                 ; wmap
                     [ ( wkw "template-blocks"
                       , warr
                           [ wmap
                               [ wkw "block/uuid", Wire.Uuid inserted_uuid
                               ; wkw "block/title", Wire.String "inserted"
                               ; wkw "block/tags"
                               , Wire.Set [ Wire.Int tag.id ] ] ] )
                     ; wkw "sibling?", Wire.Bool true ] ] ]) ) ]
  in
  let forward =
    derive_ops db tx_report.db_after
      (Db_normalize.wire_of_datoms tx_report.tx_data)
      meta
  in
  check "apply-template canonicalizes nested template-block refs"
    (match forward with
     | entry :: _ ->
         (match Wire.as_seq (wget "template-blocks" (op_arg entry 2)) with
          | tb :: _ ->
              wire_equal
                (wget "block/tags" tb)
                (Wire.Set [ warr [ wkw "block/uuid"; Wire.Uuid tag_uuid ] ])
          | [] -> false)
     | [] -> false)

(* (deftest derive-upload-ops-apply-template-captures-template-blocks-when-missing-in-op-test) *)
let test_derive_apply_template_captures_template_blocks () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page" }
          ; blocks =
              [ { default_block with b_title = Some "template"
                ; b_children =
                    [ { default_block with b_title = Some "template child 1" }
                    ; { default_block with b_title = Some "template child 2" } ] }
              ; { default_block with b_title = Some "target" } ] } ]
      ()
  in
  let db = db_of conn in
  let template = Option.get (find_block_by_content db "template") in
  let template_child_1 =
    Option.get (find_block_by_content db "template child 1")
  in
  let template_child_2 =
    Option.get (find_block_by_content db "template child 2")
  in
  let target = Option.get (find_block_by_content db "target") in
  let inserted_child_1_uuid = gen_uuid () in
  let inserted_child_2_uuid = gen_uuid () in
  let target_parent_id =
    match Ldb.ref_ent target "block/parent" with
    | Some p -> p.id
    | None -> failwith "target parent"
  in
  let tx_data =
    [ tx_datom 900001 "block/uuid" (Wire.Uuid inserted_child_1_uuid) true
    ; tx_datom 900001 "block/parent" (Wire.Int target_parent_id) true
    ; tx_datom 900002 "block/uuid" (Wire.Uuid inserted_child_2_uuid) true
    ; tx_datom 900002 "block/parent" (Wire.Int target_parent_id) true ]
  in
  ignore
    (Datascript.transact_conn conn
       [ Add
           ( Entity_id template_child_1.id
           , "block/refs"
           , Ref template_child_2.id ) ]);
  let db = db_of conn in
  let meta =
    tx_meta "apply-template"
      [ wop "apply-template"
          [ Wire.Int template.id
          ; Wire.Int target.id
          ; wmap [ wkw "sibling?", Wire.Bool true ] ] ]
  in
  let forward = derive_ops db db tx_data meta in
  check "forward op is apply-template"
    (forward <> [] && op_name (List.hd forward) = "apply-template");
  check "apply-template keep-uuid? true"
    (wget "keep-uuid?" (op_arg (List.hd forward) 2) = Wire.Bool true);
  (match
     Wire.as_seq (wget "template-blocks" (op_arg (List.hd forward) 2))
   with
   | tbs ->
       check "template-blocks captured in order"
         (List.map (fun b -> wget "block/uuid" b) tbs
          = [ Wire.Uuid inserted_child_1_uuid
            ; Wire.Uuid inserted_child_2_uuid ]);
       (match tbs with
        | tb0 :: _ ->
            check "first template-block refs captured"
              (wire_equal
                 (wget "block/refs" tb0)
                 (Wire.Set
                    [ warr
                        [ wkw "block/uuid"
                        ; Wire.Uuid inserted_child_2_uuid ] ]))
        | [] -> check "template-blocks nonempty" false))

(* cljs run-direct-outdent: the non-bang indent-outdent-blocks performs
   its moves via transact-move-blocks! (committed on conn) and returns nil;
   the test then does (d/with @conn nil {}) → tx-data [], db-after @conn. *)
let run_direct_outdent conn (block : entity) : Wire.t list * db =
  ignore (Outliner_core.indent_outdent_blocks conn [ block ] false ());
  let report = Datascript.with_tx (db_of conn) [] in
  (Db_normalize.wire_of_datoms report.tx_data, report.db_after)

(* (deftest derive-upload-ops-direct-outdent-builds-indent-outdent-forward-test) *)
let test_direct_outdent_builds_indent_outdent_forward () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page" }
          ; blocks =
              [ { default_block with b_title = Some "parent"
                ; b_children =
                    [ { default_block with b_title = Some "child-1" }
                    ; { default_block with b_title = Some "child-2" }
                    ; { default_block with b_title = Some "child-3" } ] } ] } ]
      ()
  in
  let db = db_of conn in
  let child_3 = Option.get (find_block_by_content db "child-3") in
  let tx_data, db_after = run_direct_outdent conn child_3 in
  let io_opts =
    wmap [ wkw "parent-original", Wire.Nil; wkw "logical-outdenting?", Wire.Nil ]
  in
  let meta =
    tx_meta "move-blocks"
      [ wop "indent-outdent-blocks"
          [ warr [ Wire.Int child_3.id ]; Wire.Bool false; io_opts ] ]
  in
  let forward = derive_ops (db_of conn) db_after tx_data meta in
  check "direct outdent forward op"
    (wire_list_equal forward
       [ wop "indent-outdent-blocks"
           [ warr [ Wire.Uuid (uuid_of child_3) ]; Wire.Bool false; io_opts ] ])

(* (deftest derive-upload-ops-direct-outdent-with-extra-moved-blocks-keeps-semantic-ops-test) *)
let test_direct_outdent_with_extra_moved_blocks_keeps_semantic_ops () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page" }
          ; blocks =
              [ { default_block with b_title = Some "parent"
                ; b_children =
                    [ { default_block with b_title = Some "child-1" }
                    ; { default_block with b_title = Some "child-2" }
                    ; { default_block with b_title = Some "child-3" } ] } ] } ]
      ()
  in
  let db = db_of conn in
  let child_2 = Option.get (find_block_by_content db "child-2") in
  let tx_data, db_after = run_direct_outdent conn child_2 in
  let io_opts =
    wmap [ wkw "parent-original", Wire.Nil; wkw "logical-outdenting?", Wire.Nil ]
  in
  let meta =
    tx_meta "move-blocks"
      [ wop "indent-outdent-blocks"
          [ warr [ Wire.Int child_2.id ]; Wire.Bool false; io_opts ] ]
  in
  let forward = derive_ops (db_of conn) db_after tx_data meta in
  check "outdent with extra moved blocks forward op"
    (wire_list_equal forward
       [ wop "indent-outdent-blocks"
           [ warr [ Wire.Uuid (uuid_of child_2) ]; Wire.Bool false; io_opts ] ])

let test_insert_asset_canonicalizes_vector_tags () =
  let conn = create_conn_with_blocks ~classes:[ "Image", default_class ] () in
  let db = db_of conn in
  let asset_class = Option.get (Ldb.get_page db (String "Image")) in
  let lookup = warr [ wkw "block/uuid"; Wire.Uuid (uuid_of asset_class) ] in
  List.iter
    (fun refs ->
      let block =
        Outliner_op_construct.sanitize_insert_block_payload db []
          (wmap [ wkw "block/tags", refs ])
      in
      check "asset tags use stable references"
        (wire_equal (wget "block/tags" block) (Wire.Set [ lookup ])))
    [ warr [ Wire.Int asset_class.id ]; Wire.Set [ Wire.Int asset_class.id ] ];
  check "a lookup reference remains a lookup reference"
    (wire_equal (Outliner_op_construct.sanitize_ref_value db lookup) lookup)

let test_insert_batch_properties_survive_canonical_replay () =
  let conn = create_conn_with_blocks ~pages_and_blocks:
    [{page = {default_page with pg_title = Some "Views"};
      blocks = [{default_block with b_title = Some "Owner"}]}] () in
  let page = Option.get (find_page conn "Views") in
  let owner = find_block conn "Owner" in
  let view_uuid = gen_uuid () in
  let report = Option.get (Test_shared.last_report_during conn (fun () ->
    apply_ops conn [
      wop "insert-blocks" [warr [wmap [wkw "block/uuid", Wire.Uuid view_uuid;
        wkw "block/title", Wire.String "Table"]]; Wire.Uuid (uuid_of page);
        wmap [wkw "keep-uuid?", Wire.Bool true; wkw "sibling?", Wire.Bool false]];
      wop "batch-set-property" [warr [Wire.Uuid view_uuid]; wkw "logseq.property/view-for";
        Wire.Int owner.id; wmap []];
      wop "batch-set-property" [warr [Wire.Uuid view_uuid]; wkw "logseq.property.view/feature-type";
        wkw "query-result"; wmap []]])) in
  let forward = Outliner_op_construct.derive_upload_ops report.db_before report.db_after
    (Db_normalize.wire_of_datoms report.tx_data) report.tx_meta in
  let replay = Datascript.conn_from_db report.db_before in
  List.iter (fun entry -> ignore (Sync_replay.replay_canonical_outliner_op replay entry ~repo:"outliner")) forward;
  let view = entity_by_uuid_exn replay view_uuid in
  check "inserted view retains its owner after canonical replay"
    (match Ldb.ref_ent view "logseq.property/view-for" with
      | Some target -> uuid_of target = uuid_of owner | None -> false);
  check "inserted view retains its feature after canonical replay"
    (Ldb.value view "logseq.property.view/feature-type" = Some (Keyword "query-result"))

let test_insert_view_missing_owner_is_cancelled () =
  let conn = create_conn_with_blocks ~pages_and_blocks:
    [{page = {default_page with pg_title = Some "Views"}; blocks = []}] () in
  let page = Option.get (find_page conn "Views") in
  let missing_owner = gen_uuid () in
  let view_uuid = gen_uuid () in
  apply_ops conn [
    wop "insert-blocks" [warr [wmap [wkw "block/uuid", Wire.Uuid view_uuid;
      wkw "block/title", Wire.String "Linked references";
      wkw "logseq.property/view-for", warr [wkw "block/uuid"; Wire.Uuid missing_owner]]];
      Wire.Uuid (uuid_of page);
      wmap [wkw "keep-uuid?", Wire.Bool true; wkw "sibling?", Wire.Bool false;
        wkw "outliner-op", wkw "insert-blocks"]]];
  check "canonical replayed view for a missing owner is cancelled" (entity_by_uuid conn view_uuid = None)

let op_construct_cases : unit Alcotest.test_case list =
  [ Alcotest.test_case "insert-view-missing-owner-is-cancelled" `Quick test_insert_view_missing_owner_is_cancelled;
    Alcotest.test_case "insert-batch-properties-survive-canonical-replay" `Quick test_insert_batch_properties_survive_canonical_replay;
    Alcotest.test_case "insert-asset-canonicalizes-vector-tags" `Quick test_insert_asset_canonicalizes_vector_tags;
    Alcotest.test_case "derive-upload-ops-canonicalizes-create-page-uuid" `Quick test_derive_create_page_canonicalizes_uuid;
    Alcotest.test_case "derive-upload-ops-delete-blocks-with-stale-id-keeps-id" `Quick test_derive_delete_blocks_stale_id_keeps_id;
    Alcotest.test_case "derive-upload-ops-delete-blocks-prefers-retracted-tx-data-ids" `Quick test_derive_delete_blocks_prefers_retracted_tx_data_ids;
    Alcotest.test_case "derive-upload-ops-move-blocks-resolves-target-id-from-tx-data" `Quick test_derive_move_blocks_resolves_target_id_from_tx_data;
    Alcotest.test_case "derive-upload-ops-save-block-resolves-retracted-ref-id-from-db-before" `Quick test_derive_save_block_resolves_retracted_ref_from_db_before;
    Alcotest.test_case "derive-upload-ops-insert-blocks-resolves-retracted-ref-id-from-tx-data" `Quick test_derive_insert_blocks_resolves_retracted_ref_from_tx_data;
    Alcotest.test_case "derive-upload-ops-apply-template-canonicalizes-template-block-refs" `Quick test_derive_apply_template_canonicalizes_template_block_refs;
    Alcotest.test_case "derive-upload-ops-apply-template-captures-template-blocks-when-missing-in-op" `Quick test_derive_apply_template_captures_template_blocks;
    Alcotest.test_case "derive-upload-ops-direct-outdent-builds-indent-outdent-forward" `Quick test_direct_outdent_builds_indent_outdent_forward;
    Alcotest.test_case "derive-upload-ops-direct-outdent-with-extra-moved-blocks-keeps-semantic-ops" `Quick test_direct_outdent_with_extra_moved_blocks_keeps_semantic_ops ]

(* ---------- deps/outliner/test/logseq/outliner/move_property_value_undo_test.cljs ---------- *)

(* cljs child-titles is outline_child_titles (defined in the
   cut-paste section above). *)

let undo_op_bang conn kind forward =
  let report = Option.get (Test_shared.last_report_during conn forward) in
  ignore (compensate_report conn ~undo:true ~kind report)

let undo_move_bang conn (value : entity) (dest : entity) =
  undo_op_bang conn "move-blocks" (fun () ->
      move_blocks_bang conn [ value ] dest
        ~opts:{ Outliner_core.default_insert_opts with sibling = false } ())

let undo_move_delete_bang conn (value : entity) =
  undo_op_bang conn "delete-blocks" (fun () -> delete_blocks_bang conn [ value ] ())

let created_from_property_ident (db : db) (e : entity) : string option =
  match Ldb.ref_ent e "logseq.property/created-from-property" with
  | Some p -> Ldb.ident_of p
  | None -> None

(* (deftest undo-move-restores-text-and-url-property-values) *)
let test_undo_move_restores_text_and_url_property_values () =
  List.iter
    (fun (property_type, property_key, value_title) ->
      let conn =
        create_conn_with_blocks
          ~properties:
            [ property_key
            , { default_property with p_type = property_type } ]
          ~pages_and_blocks:
            [ { page = { default_page with pg_title = Some "page" }
              ; blocks =
                  [ { default_block with b_title = Some "node"
                    ; b_properties = [ property_key, Str value_title ]
                    ; b_children =
                        [ { default_block with b_title = Some "child" } ] }
                  ; { default_block with b_title = Some "dest" } ] } ]
          ()
      in
      let property_ident = "user.property/" ^ property_key in
      let db = db_of conn in
      let node = Option.get (find_block_by_content db "node") in
      let dest = Option.get (find_block_by_content db "dest") in
      let value = Option.get (Ldb.ref_ent node property_ident) in
      let value_uuid = uuid_of value in
      check (property_type ^ " value has db/id") (value.id > 0);
      check (property_type ^ " created-from-property ident")
        (created_from_property_ident db value = Some property_ident);
      check (property_type ^ " node children")
        (outline_child_titles node = [ "child" ]);
      undo_move_bang conn value dest;
      let db = db_of conn in
      let restored =
        Option.get
          (Datascript.entity db
             (Lookup_ref ("block/uuid", Uuid value_uuid)))
      in
      let node' = Option.get (Datascript.entity db (Entity_id node.id)) in
      let dest' = Option.get (Datascript.entity db (Entity_id dest.id)) in
      check (property_type ^ " restored is a property value")
        (created_from_property_ident db restored = Some property_ident);
      check (property_type ^ " node still owns the property value")
        (match Ldb.ref_ent node' property_ident with
         | Some v -> v.id = restored.id
         | None -> false);
      check (property_type ^ " restored parent is node")
        (match Ldb.ref_ent restored "block/parent" with
         | Some p -> p.id = node'.id
         | None -> false);
      check (property_type ^ " restored value not a normal child")
        (outline_child_titles node' = [ "child" ]);
      check (property_type ^ " restored parent is not dest")
        (match Ldb.ref_ent restored "block/parent" with
         | Some p -> p.id <> dest'.id
         | None -> false))
    [ "default", "p-text", "text property value"
    ; "url", "p-url", "https://logseq.com" ]

(* (deftest undo-delete-restores-text-and-url-property-values) *)
let test_undo_delete_restores_text_and_url_property_values () =
  List.iter
    (fun (property_type, property_key, value_title) ->
      let conn =
        create_conn_with_blocks
          ~properties:
            [ property_key
            , { default_property with p_type = property_type } ]
          ~pages_and_blocks:
            [ { page = { default_page with pg_title = Some "page" }
              ; blocks =
                  [ { default_block with b_title = Some "node"
                    ; b_properties = [ property_key, Str value_title ]
                    ; b_children =
                        [ { default_block with b_title = Some "child" } ] } ] } ]
          ()
      in
      let property_ident = "user.property/" ^ property_key in
      let db = db_of conn in
      let node = Option.get (find_block_by_content db "node") in
      let value = Option.get (Ldb.ref_ent node property_ident) in
      let value_uuid = uuid_of value in
      check (property_type ^ " value has db/id") (value.id > 0);
      check (property_type ^ " created-from-property ident")
        (created_from_property_ident db value = Some property_ident);
      check (property_type ^ " node children")
        (outline_child_titles node = [ "child" ]);
      undo_move_delete_bang conn value;
      let db = db_of conn in
      let restored =
        Option.get
          (Datascript.entity db
             (Lookup_ref ("block/uuid", Uuid value_uuid)))
      in
      let node' = Option.get (Datascript.entity db (Entity_id node.id)) in
      check (property_type ^ " restored is a property value")
        (created_from_property_ident db restored = Some property_ident);
      check (property_type ^ " node still owns the property value")
        (match Ldb.ref_ent node' property_ident with
         | Some v -> v.id = restored.id
         | None -> false);
      check (property_type ^ " restored parent is node")
        (match Ldb.ref_ent restored "block/parent" with
         | Some p -> p.id = node'.id
         | None -> false);
      check (property_type ^ " restored value not a normal child")
        (outline_child_titles node' = [ "child" ]))
    [ "default", "p-text", "text property value"
    ; "url", "p-url", "https://logseq.com" ]

(* (deftest undo-delete-restores-many-text-property-values) *)
let test_undo_delete_restores_many_text_property_values () =
  List.iter
    (fun value_title ->
      let conn =
        create_conn_with_blocks
          ~properties:
            [ "p-many"
            , { default_property with p_type = "default"
              ; p_cardinality_many = true } ]
          ~pages_and_blocks:
            [ { page = { default_page with pg_title = Some "page" }
              ; blocks =
                  [ { default_block with b_title = Some "node"
                    ; b_properties =
                        [ "p-many", Set_ [ Str "alpha"; Str "beta" ] ]
                    ; b_children =
                        [ { default_block with b_title = Some "child" } ] } ] } ]
          ()
      in
      let db = db_of conn in
      let node = Option.get (find_block_by_content db "node") in
      let values = Ldb.ref_ents node "user.property/p-many" in
      let value =
        match
          List.find_opt
            (fun v -> ent_title v = Some value_title)
            values
        with
        | Some v -> v
        | None -> failwith "value not found"
      in
      let value_uuid = uuid_of value in
      check (value_title ^ " value has db/id") (value.id > 0);
      undo_move_delete_bang conn value;
      let db = db_of conn in
      let restored =
        Option.get
          (Datascript.entity db
             (Lookup_ref ("block/uuid", Uuid value_uuid)))
      in
      let node' = Option.get (Datascript.entity db (Entity_id node.id)) in
      check (value_title ^ " restored is a property value")
        (created_from_property_ident db restored
         = Some "user.property/p-many");
      check (value_title ^ " node owns restored value")
        (List.exists
           (fun v ->
             v.id = restored.id && ent_title v = Some value_title)
           (Ldb.ref_ents node' "user.property/p-many"));
      check (value_title ^ " node keeps both values")
        (List.length (Ldb.ref_ents node' "user.property/p-many") = 2);
      check (value_title ^ " restored value not a normal child")
        (outline_child_titles node' = [ "child" ]))
    [ "alpha"; "beta" ]

let test_move_many_text_value_to_top () =
  let property = { default_property with p_type = "default"; p_cardinality_many = true } in
  let conn = create_conn_with_blocks
      ~properties:[ "notes", property; "other", property ]
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page" }
          ; blocks = [ { default_block with b_title = Some "owner"
                      ; b_properties = [ "notes", Set_ [ Str "alpha"; Str "beta"; Str "gamma" ]
                                       ; "other", Set_ [ Str "delta" ] ] } ] } ]
      () in
  let owner () = find_block conn "owner" in
  let values () = Ldb.sort_by_order (Ldb.ref_ents (owner ()) "user.property/notes") in
  let first, second, last = match values () with
    | [a; b; c] -> a, b, c
    | _ -> failwith "Expected three text values" in
  let ids () = List.map uuid_of (values ()) in
  move_blocks_bang conn [last] (owner ())
    ~opts:{ Outliner_core.default_insert_opts with top = true; sibling = false;
            created_from_property = Some (Keyword "user.property/notes") } ();
  check "top drop orders the value before the first property sibling"
    (ids () = List.map uuid_of [last; first; second]);
  Outliner_core.move_blocks_up_down_conn conn [first] true;
  check "keyboard move to the top preserves membership and order"
    (ids () = List.map uuid_of [first; last; second]);
  move_blocks_bang conn [first] (owner ())
    ~opts:{ Outliner_core.default_insert_opts with top = true; sibling = false;
            created_from_property = Some (Keyword "user.property/other") } ();
  check "the first value can move to the top of another property on the same owner"
    (ids () = List.map uuid_of [last; second]
     && List.map ent_title (Ldb.sort_by_order (Ldb.ref_ents (owner ()) "user.property/other"))
        = [ent_title first; Some "delta"]);
  check "no value became an ordinary child" (outline_child_titles (owner ()) = [])

let move_undo_cases : unit Alcotest.test_case list =
  [ Alcotest.test_case "move-many-text-value-to-top" `Quick test_move_many_text_value_to_top;
    Alcotest.test_case "undo-move-restores-text-and-url-property-values" `Quick test_undo_move_restores_text_and_url_property_values;
    Alcotest.test_case "undo-delete-restores-text-and-url-property-values" `Quick test_undo_delete_restores_text_and_url_property_values;
    Alcotest.test_case "undo-delete-restores-many-text-property-values" `Quick test_undo_delete_restores_many_text_property_values ]

(* ---------- cut_paste_property_test.cljs remaining deftests ---------- *)

let undo_delete_blocks_bang conn (block : entity) =
  let db_before = db_of conn in
  let r = Outliner_core.delete_blocks db_before [ Block_map.of_entity block ] in
  let report = Datascript.with_tx db_before r.tx_data in
  ignore (Datascript.apply_report conn report);
  ignore (compensate_report conn ~undo:true ~kind:"delete-blocks" report)

(* (deftest undo-delete-restores-all-property-types) *)
let test_undo_delete_restores_all_property_types () =
  List.iter
    (fun (c : paste_case) ->
      let conn = create_case_conn c in
      let db = db_of conn in
      let block = find_source_block db c in
      let block_uuid = uuid_of block in
      check (c.pc_title ^ " source block exists") (block.id > 0);
      ignore (undo_delete_blocks_bang conn block);
      let restored =
        Datascript.entity (db_of conn)
          (Lookup_ref ("block/uuid", Uuid block_uuid))
      in
      check (c.pc_title ^ " restored") (restored <> None);
      (match restored with
       | Some p -> assert_properties (db_of conn) p c.pc_expected
       | None -> ()))
    cut_property_cases

(* (deftest delete-inverse-includes-property-value-children) *)
let test_delete_inverse_includes_property_value_children () =
  let c = List.hd cut_property_cases in
  let conn = create_case_conn c in
  let db = db_of conn in
  let block = find_source_block db c in
  let value_uuid =
    match Ldb.ref_ent block "user.property/p1" with
    | Some v -> uuid_of v
    | None -> ""
  in
  undo_delete_blocks_bang conn block;
  let restored = entity_by_uuid_exn conn (uuid_of block) in
  check "restored property child keeps its UUID"
    (Option.map uuid_of (Ldb.ref_ent restored "user.property/p1") = Some value_uuid)

let test_undo_restores_a_bullet_between_numbered_lists () =
  let attr = "logseq.property/order-list-type" in
  let conn = create_conn_with_blocks
      ~pages_and_blocks:[{page = {default_page with pg_title = Some "Ordered"};
        blocks = List.map (fun title -> {default_block with b_title = Some title})
          ["First"; "Separator"; "Second"]}] () in
  List.iter (fun title ->
    let block = find_block conn title in
    Outliner_property.set_block_property conn
      (Wire.Array [Wire.Keyword "block/uuid"; Wire.Uuid (uuid_of block)])
      attr (Wire.String "number")) ["First"; "Second"];
  let separator = find_block conn "Separator" in
  ignore (undo_delete_blocks_bang conn separator);
  check "undo restores the bullet without inheriting list style"
    (Plain_value.order_list_type (entity_by_uuid_exn conn (uuid_of separator)) = None);
  check "the ordered list after the restored bullet starts at one"
    (Plain_value.order_list_index (find_block conn "Second") "number" = Some (Wire.Int 1))

let cut_paste_undo_cases : unit Alcotest.test_case list =
  [ Alcotest.test_case "undo-delete-restores-all-property-types" `Quick test_undo_delete_restores_all_property_types;
    Alcotest.test_case "undo-restores-a-bullet-between-numbered-lists" `Quick
      test_undo_restores_a_bullet_between_numbered_lists;
    Alcotest.test_case "delete-inverse-includes-property-value-children" `Quick test_delete_inverse_includes_property_value_children ]

(* ========== src/test/logseq/outliner/page_updated_at_test.cljs ==========
   (same deftests also appear in core_test.cljs; ported once) *)

(* cljs test-helper page-updated-at *)
let page_updated_at conn (page : entity) : int =
  match Datascript.entity (db_of conn) (Entity_id page.id) with
  | Some e -> (match Ldb.int_value e "block/updated-at" with
      | Some v -> v
      | None -> 0)
  | None -> 0

(* cljs test-helper reset-page-updated-at! *)
let reset_page_updated_at conn (page : entity) : int =
  transact_maps conn
    [ [ "db/id", Int64 page.id; "block/updated-at", Int64 1 ] ];
  page_updated_at conn page

(* (deftest page-updated-at-bumps-on-child-insert-reorder-and-move ...) *)
let test_page_updated_at_child_insert_reorder_and_move () =
  (* (testing "inserting a child block bumps the page updated-at") *)
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [ { default_block with b_title = Some "parent" } ] } ]
      ()
  in
  let page = Option.get (find_page conn "page1") in
  let parent = find_block conn "parent" in
  let before = reset_page_updated_at conn page in
  insert_blocks_bang conn
    [ [ "block/uuid", Uuid (gen_uuid ())
      ; "block/title", String "inserted-child" ] ]
    (Block_map.of_entity parent)
    ~opts:{ Outliner_core.default_insert_opts with
            sibling = false; keep_uuid = true }
    ();
  check "inserted-child created"
    (find_block_by_content (db_of conn) "inserted-child" <> None);
  check "Adding a child block must bump the page :block/updated-at"
    (page_updated_at conn page > before);
  (* (testing "reordering sibling blocks bumps the page updated-at") *)
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [ { default_block with b_title = Some "first" }
                     ; { default_block with b_title = Some "second" } ] } ]
      ()
  in
  let page = Option.get (find_page conn "page1") in
  let second_block = find_block conn "second" in
  let before = reset_page_updated_at conn page in
  Outliner_core.move_blocks_up_down_conn conn [ second_block ] true;
  let first_child =
    List.hd
      (Ldb.sort_by_order
         (Ldb.ref_ents
            (Option.get (Datascript.entity (db_of conn) (Entity_id page.id)))
            "block/_parent"))
  in
  check "second is first child" (ent_title first_child = Some "second");
  check "Changing block order must bump the page :block/updated-at"
    (page_updated_at conn page > before);
  (* (testing "move-blocks bumps source and destination page updated-at") *)
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [ { default_block with b_title = Some "moved" } ] }
        ; { page = { default_page with pg_title = Some "page2" };
            blocks = [ { default_block with b_title = Some "dest" } ] } ]
      ()
  in
  let page1 = Option.get (find_page conn "page1") in
  let page2 = Option.get (find_page conn "page2") in
  let moved = find_block conn "moved" in
  let dest = find_block conn "dest" in
  let before_src = reset_page_updated_at conn page1 in
  let before_dest = reset_page_updated_at conn page2 in
  move_blocks_bang conn [ moved ] dest ();
  check "moved reparented under dest"
    (match Ldb.ref_ent (find_block conn "moved") "block/parent" with
     | Some p -> p.id = dest.id
     | None -> false);
  check "Removing a block must bump the source page :block/updated-at"
    (page_updated_at conn page1 > before_src);
  check "Adding a block must bump the destination page :block/updated-at"
    (page_updated_at conn page2 > before_dest);
  (* (testing "apply-ops move-blocks bumps page updated-at") *)
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [ { default_block with b_title = Some "first" }
                     ; { default_block with b_title = Some "second" } ] } ]
      ()
  in
  let page = Option.get (find_page conn "page1") in
  let first_block = find_block conn "first" in
  let second_block = find_block conn "second" in
  let before = reset_page_updated_at conn page in
  apply_ops conn
    [ Wire.List
        [ Wire.Keyword "move-blocks"
        ; Wire.List
            [ Wire.List [ Wire.Uuid (uuid_of second_block) ]
            ; Wire.Uuid (uuid_of first_block)
            ; Wire.Map [ Wire.Keyword "sibling?", Wire.Bool false ] ] ] ];
  check "second reparented under first"
    (match Ldb.ref_ent (find_block conn "second") "block/parent" with
     | Some p -> p.id = first_block.id
     | None -> false);
  check "move-blocks via apply-ops must bump the page :block/updated-at"
    (page_updated_at conn page > before);
  (* (testing "moving a page between parent pages bumps both parents") *)
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Projects" };
            blocks = [] }
        ; { page = { default_page with pg_title = Some "Alpha" };
            blocks = [] }
        ; { page = { default_page with pg_title = Some "Archive" };
            blocks = [] } ]
      ()
  in
  let projects = Option.get (find_page conn "Projects") in
  let alpha = Option.get (find_page conn "Alpha") in
  let archive = Option.get (find_page conn "Archive") in
  let alpha' () =
    Option.get (Datascript.entity (db_of conn) (Entity_id alpha.id))
  in
  move_blocks_bang conn [ alpha ] projects ();
  check "alpha under projects"
    (match Ldb.ref_ent (alpha' ()) "block/parent" with
     | Some p -> p.id = projects.id
     | None -> false);
  let before_src = reset_page_updated_at conn projects in
  let before_dest = reset_page_updated_at conn archive in
  let before_moved = reset_page_updated_at conn alpha in
  move_blocks_bang conn [ alpha ] archive ();
  check "alpha under archive"
    (match Ldb.ref_ent (alpha' ()) "block/parent" with
     | Some p -> p.id = archive.id
     | None -> false);
  check "Removing a nested page must bump the former parent page :block/updated-at"
    (page_updated_at conn projects > before_src);
  check "Adding a nested page must bump the destination page :block/updated-at"
    (page_updated_at conn archive > before_dest);
  check "Relocating a page does not rewrite that page's own :block/updated-at"
    (page_updated_at conn alpha = before_moved)

(* (deftest page-updated-at-bumps-source-page-on-keep-uuid-reparent ...) *)
let test_page_updated_at_source_page_on_keep_uuid_reparent () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "source" };
            blocks = [ { default_block with b_title = Some "moved" } ] }
        ; { page = { default_page with pg_title = Some "dest" };
            blocks = [ { default_block with b_title = Some "anchor" } ] } ]
      ()
  in
  let source = Option.get (find_page conn "source") in
  let dest = Option.get (find_page conn "dest") in
  let moved = find_block conn "moved" in
  let dest_anchor = find_block conn "anchor" in
  let before_src = reset_page_updated_at conn source in
  let before_dest = reset_page_updated_at conn dest in
  insert_blocks_bang conn
    [ Block_map.of_entity moved ]
    (Block_map.of_entity dest_anchor)
    ~opts:{ Outliner_core.default_insert_opts with
            sibling = true; keep_uuid = true }
    ();
  check "moved under dest page"
    (match Ldb.ref_ent
             (Option.get (Datascript.entity (db_of conn) (Entity_id moved.id)))
             "block/page" with
     | Some p -> p.id = dest.id
     | None -> false);
  check "Reparenting a live block must bump the source page :block/updated-at"
    (page_updated_at conn source > before_src);
  check "Reparenting a live block must bump the destination page :block/updated-at"
    (page_updated_at conn dest > before_dest)

(* (deftest page-updated-at-bumps-on-child-delete ...) *)
let test_page_updated_at_bumps_on_child_delete () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page1" };
            blocks = [ { default_block with b_title = Some "doomed" } ] } ]
      ()
  in
  let page = Option.get (find_page conn "page1") in
  let doomed = find_block conn "doomed" in
  let before = reset_page_updated_at conn page in
  delete_blocks_bang conn [ doomed ] ();
  check "doomed deleted"
    (find_block_by_content (db_of conn) "doomed" = None);
  check "Deleting a child block must bump the page :block/updated-at"
    (page_updated_at conn page > before)

let page_updated_at_cases : unit Alcotest.test_case list =
  [ Alcotest.test_case "page-updated-at-bumps-on-child-insert-reorder-and-move" `Quick test_page_updated_at_child_insert_reorder_and_move;
    Alcotest.test_case "page-updated-at-bumps-source-page-on-keep-uuid-reparent" `Quick test_page_updated_at_source_page_on_keep_uuid_reparent;
    Alcotest.test_case "page-updated-at-bumps-on-child-delete" `Quick test_page_updated_at_bumps_on_child_delete ]
