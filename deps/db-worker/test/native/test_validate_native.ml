(* OCaml port of src/test/frontend/worker/db_validate_test.cljs
   (frontend.worker.db-validate-test) — all 3 deftests in the file:

   - validate-db-returns-count-fields-without-counts-wrapper
   - validate-db-repairs-block-missing-uuid
   - validate-db-repairs-invalid-pages-properties-and-classes

   cljs with-redefs / plumbing:
   - shared-service/broadcast-to-clients!: Broadcast.to_clients is a
     no-op post_fn in the native runtime — comes for free.
   - ldb/register-transact-pipeline-fn!: Db_tx.transact_pipeline_fn
     saved/set/restored via with_transact_pipeline below. The cljs test
     registers worker-pipeline/transact-pipeline so fix txs get
     :block/tx-id stamped ("live repair must be canonically readable").

   cljs-vs-OCaml port divergence fixed for these tests:
   - cljs fix-invalid-blocks!/fix-* call (ldb/transact! conn tx-data
     {:fix-db? true}) which runs the worker pipeline via transact-sync
     (should-run-transact-pipeline? does not exclude :fix-db?). The
     OCaml fix helpers previously used Db_transact.transact (no
     pipeline), so repaired entities never received block/tx-id. They
     now go through Worker_db_validate.transact_fix -> Db_tx.transact.

   Skipped cases: none — all deftests ported. *)

open Datascript
open Test_shared

(* cljs create-db-graph-conn: (d/create-conn db-schema/schema) +
   (d/transact! conn (sqlite-create-graph/build-db-initial-data "")) *)
let create_db_graph_conn () : conn =
  let conn = Datascript.create_conn ~schema:(Db_schema.schema ()) () in
  ignore
    (Datascript.transact_conn conn
       (Sqlite_create_graph.initial_tx_data ~db:(Datascript.db conn)
          ~config_content:"" ()));
  conn

(* cljs with-transact-pipeline *)
let with_transact_pipeline (f : unit -> 'a) : 'a =
  let before = !Db_tx.transact_pipeline_fn in
  Db_tx.transact_pipeline_fn := Some Worker_pipeline.transact_pipeline;
  Fun.protect
    ~finally:(fun () -> Db_tx.transact_pipeline_fn := before)
    f

let wire_kvs (w : Wire.t) : (Wire.t * Wire.t) list =
  match w with Wire.Map kvs -> kvs | _ -> []

(* cljs (empty? (:errors (worker-db-validate/validate-db conn))) —
   empty? is true for nil and empty collections; validate-db leaves
   :errors nil when the graph is valid *)
let errors_empty (result : Wire.t) : bool =
  match wire_get "errors" (wire_kvs result) with
  | Some (Wire.Array []) | Some (Wire.List []) | Some Wire.Nil | None -> true
  | _ -> false

let db_error_count (db : db) : int =
  List.length (Db_validate.validate_db db).errors

let test_property_type_value_contracts () =
  let conn = create_db_graph_conn () in
  let db = Datascript.db conn in
  let validate type_ value =
    Db_property_type.validate_value ~type_ ~db
      ~opts:Db_property_type.default_validate_opts value
  in
  check "property validators enforce primitive value shapes"
    (validate "keyword" (Keyword "x")
     && not (validate "keyword" (String "x"))
     && validate "coll" (Vector [])
     && not (validate "coll" (Int64 1L))
     && not (validate "any" Nil)
     && validate "any" (Bool true)
     && validate "datetime" (Int64 1L)
     && validate "class" (Keyword "logseq.class/Page")
     && not (validate "class" (Keyword "missing.class/NoSuchClass"))
     && not (validate "unknown" (Int64 1L)));
  let new_closed_opts =
    { Db_property_type.default_validate_opts with new_closed_value = true }
  in
  check "new closed number values are direct numbers"
    (Db_property_type.validate_value ~type_:"number" ~db
       ~opts:new_closed_opts (Int64 1L)
     && not
          (Db_property_type.validate_value ~type_:"number" ~db
             ~opts:new_closed_opts (String "1")));
  check "property error messages are stable"
    (Db_property_type.error_message_of_type "date"
     = Some "should be a journal date"
     && Db_property_type.error_message_of_type "unknown" = None
     && Db_property_type.error_message_of_type "any" = None);
  check "property type inference follows value precedence"
    (Db_property_type.infer_property_type_from_value (Int64 1L) = "number"
     && Db_property_type.infer_property_type_from_value
          (String "https://example.com") = "url"
     && Db_property_type.infer_property_type_from_value (Bool true) = "checkbox"
     && Db_property_type.infer_property_type_from_value (String "plain") = "default")

(* validate-db-returns-count-fields-without-counts-wrapper *)
let test_count_fields_without_counts_wrapper () =
  let conn = create_db_graph_conn () in
  let notification = ref None in
  Broadcast.set_post_fn (fun ~kind ~payload ->
    if kind = "notification" then notification := Some (Transit_codec.of_string payload));
  let result = Fun.protect
      ~finally:(fun () -> Broadcast.set_post_fn (fun ~kind:_ ~payload:_ -> ()))
      (fun () -> Worker_db_validate.validate_db ~fix:false conn) in
  let db = Datascript.db conn in
  let validation_result = Db_validate.validate_db db in
  let counts =
    Db_validate.graph_counts db validation_result.entities
      validation_result.datom_count
  in
  let expected =
    [ "entities", counts.entities
    ; "pages", counts.pages
    ; "blocks", counts.blocks
    ; "classes", counts.classes
    ; "properties", counts.properties
    ; "objects", counts.objects
    ; "property-pairs", counts.property_pairs
    ; "datoms", counts.datoms ]
  in
  let summary = String.concat ", "
      (List.map (fun (name, n) -> Printf.sprintf ":%s %d" name n) expected) in
  check "validation copies a compact summary and stays open"
    (!notification = Some (Wire.Array [Wire.keyword "notification";
      Wire.Array [Wire.String ("Your graph is valid! {" ^ summary ^ "}");
                  Wire.keyword "success"; Wire.Bool false; Wire.Nil; Wire.Nil;
                  Wire.Map [Wire.keyword "i18n-key", Wire.keyword "graph.validation/valid";
                    Wire.keyword "i18n-args", Wire.Array [Wire.String ("{" ^ summary ^ "}")]]]]));
  let kvs = wire_kvs result in
  List.iter
    (fun (k, n) -> check ("count :" ^ k) (wire_get k kvs = Some (Wire.Int n)))
    expected;
  check "no :counts key" (wire_get "counts" kvs = None);
  check "no :datom-count key" (wire_get "datom-count" kvs = None);
  check "count fields are numbers"
    (List.for_all
       (fun (k, _) ->
          match wire_get k kvs with
          | Some (Wire.Int _) | Some (Wire.Int64 _) | Some (Wire.Float _) ->
              true
          | _ -> false)
       expected)

(* validate-db-repairs-block-missing-uuid *)
let test_repairs_block_missing_uuid () =
  let conn = create_db_graph_conn () in
  let page_uuid = Db_test_util.gen_uuid () in
  let page_tx =
    Datascript.transact_conn_string conn
      (Printf.sprintf
         "[{:db/id \"page\" :block/uuid #uuid \"%s\" :block/created-at 1 :block/updated-at 1 :block/name \"test page\" :block/title \"Test Page\" :block/tags :logseq.class/Page}]"
         page_uuid)
  in
  let page_id = List.assoc "page" page_tx.tempids in
  let block_tx =
    Datascript.transact_conn_string conn
      (Printf.sprintf
         "[{:db/id \"block\" :block/created-at 1 :block/updated-at 2 :block/page %d :block/parent %d :block/order \"a0\" :block/title \"\"}]"
         page_id page_id)
  in
  let block_id = List.assoc "block" block_tx.tempids in
  check "uuid-less block is invalid"
    (db_error_count (Datascript.db conn) > 0);
  ignore
    (with_transact_pipeline (fun () -> Worker_db_validate.validate_db conn));
  let db = Datascript.db conn in
  let repaired_block = ent_of_ref_exn db (Entity_id block_id) in
  check "repaired block has block/uuid"
    (Ldb.uuid_value repaired_block "block/uuid" <> None);
  check "repaired block canonically readable (nat-int block/tx-id)"
    (match Ldb.int_value repaired_block "block/tx-id" with
     | Some n -> n >= 0
     | None -> false);
  check "block/page intact"
    (match Ldb.ref_ent repaired_block "block/page" with
     | Some p -> p.id = page_id
     | None -> false);
  check "block/parent intact"
    (match Ldb.ref_ent repaired_block "block/parent" with
     | Some p -> p.id = page_id
     | None -> false);
  check "no errors after repair"
    (errors_empty (Worker_db_validate.validate_db conn))

let test_repairs_file_entity_created_by_without_deleting_file () =
  let conn = create_db_graph_conn () in
  let root = ident_ent_exn (Datascript.db conn) "logseq.class/Root" in
  let file_uuid = Db_test_util.gen_uuid () in
  let file_tx =
    Datascript.transact_conn_string conn
      (Printf.sprintf
         {|[{:db/id "file" :block/uuid #uuid "%s" :file/path "logseq/custom.css" :file/content "body{}" :file/created-at #inst "2020-01-01T00:00:00.000Z" :file/last-modified-at #inst "2020-01-01T00:00:00.000Z" :block/tx-id 1 :logseq.property/created-by-ref %d}]|}
         file_uuid root.id)
  in
  let file_id = List.assoc "file" file_tx.tempids in
  check "created-by-stamped file entity is invalid"
    (db_error_count (Datascript.db conn) > 0);
  let result =
    with_transact_pipeline (fun () -> Worker_db_validate.validate_db conn)
  in
  let db = Datascript.db conn in
  let file = ent_of_ref_exn db (Entity_id file_id) in
  check "no errors in result" (errors_empty result);
  check "file entity survives repair"
    (Ldb.string_value file "file/path" = Some "logseq/custom.css");
  check "created-by-ref removed from file entity"
    (Ldb.value file "logseq.property/created-by-ref" = None);
  check "no errors after repair"
    (errors_empty (Worker_db_validate.validate_db conn))

let insert_asset_hybrid conn placement =
  let uuid = Db_test_util.gen_uuid () in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          {|[{:block/uuid #uuid "%s" :block/created-at 1 :block/updated-at 1 :block/title "asset" :block/name "asset" :block/tags [:logseq.class/Asset :logseq.class/Page] %s :logseq.property.asset/type "txt" :logseq.property.asset/size 3 :logseq.property.asset/checksum "abc"}]|}
          uuid placement));
  Lookup_ref ("block/uuid", Uuid uuid)

let library_id conn =
  match Ldb.get_library_page (Datascript.db conn) with
  | Some page -> page.id
  | None -> failwith "Library page missing"

let validate_with_pipeline conn =
  with_transact_pipeline (fun () -> Worker_db_validate.validate_db conn)

let test_validate_repairs_asset_page_hybrid ~has_page () =
  let conn = create_db_graph_conn () in
  let library = library_id conn in
  let placement =
    Printf.sprintf {|:block/parent %d :block/order "a0" %s|} library
      (if has_page then Printf.sprintf ":block/page %d" library else "")
  in
  let asset_ref = insert_asset_hybrid conn placement in
  let asset_id = (ent_of_ref_exn (Datascript.db conn) asset_ref).id in
  let child_uuid = Db_test_util.gen_uuid () in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          {|[{:block/uuid #uuid "%s" :block/created-at 1 :block/updated-at 1 :block/title "Note" :block/page %d :block/parent %d :block/order "a0"}]|}
          child_uuid asset_id asset_id));
  check "asset page hybrid is invalid" (db_error_count (Datascript.db conn) > 0);
  check "no errors in result" (errors_empty (validate_with_pipeline conn));
  let db = Datascript.db conn in
  let asset = ent_of_ref_exn db asset_ref in
  let child = ent_of_ref_exn db (Lookup_ref ("block/uuid", Uuid child_uuid)) in
  check "asset metadata survives repair"
    (Ldb.string_value asset "logseq.property.asset/type" = Some "txt"
     && Ldb.string_value asset "logseq.property.asset/checksum" = Some "abc"
     && Ldb.int64_value asset "logseq.property.asset/size" = Some 3L);
  check "asset and note belong to Library"
    (Ldb.value asset "block/page" = Some (Ref library)
     && Ldb.value child "block/page" = Some (Ref library));
  check "note remains under the asset"
    (Ldb.value child "block/parent" = Some (Ref asset_id));
  check "page identity removed from asset"
    (Ldb.value asset "block/name" = None && not (Ldb.is_page asset));
  check "asset tag survives repair" (Ldb.has_tag asset "logseq.class/Asset");
  check "no errors after repair" (errors_empty (validate_with_pipeline conn))

let check_unresolved_hybrid conn asset_ref =
  let result = validate_with_pipeline conn in
  let asset = ent_of_ref_exn (Datascript.db conn) asset_ref in
  check "ambiguous hybrid is reported" (not (errors_empty result));
  check "asset keeps its page identity and metadata"
    (Ldb.string_value asset "block/name" = Some "asset"
     && Ldb.internal_page asset
     && Ldb.string_value asset "logseq.property.asset/type" = Some "txt")

let test_parentless_asset_survives_validation () =
  let conn = create_db_graph_conn () in
  let asset_ref = insert_asset_hybrid conn "" in
  check_unresolved_hybrid conn asset_ref

let test_asset_with_namespace_child child_attrs () =
  let conn = create_db_graph_conn () in
  let library = library_id conn in
  let asset_ref =
    insert_asset_hybrid conn
      (Printf.sprintf {|:block/page %d :block/parent %d :block/order "a0"|}
         library library)
  in
  let asset_id = (ent_of_ref_exn (Datascript.db conn) asset_ref).id in
  let child_uuid = Db_test_util.gen_uuid () in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          {|[{:block/uuid #uuid "%s" :block/created-at 1 :block/updated-at 1 :block/title "Child" :block/name "child" %s :block/parent %d :block/order "a0"}]|}
          child_uuid child_attrs asset_id));
  check_unresolved_hybrid conn asset_ref;
  let child = ent_of_ref_exn (Datascript.db conn) (Lookup_ref ("block/uuid", Uuid child_uuid)) in
  check "namespace child remains under the hybrid"
    (Ldb.value child "block/parent" = Some (Ref asset_id))

let test_asset_with_nested_page_content () =
  let conn = create_db_graph_conn () in
  let asset_ref =
    insert_asset_hybrid conn
      (Printf.sprintf {|:block/parent %d :block/order "a0"|} (library_id conn))
  in
  let asset_id = (ent_of_ref_exn (Datascript.db conn) asset_ref).id in
  let tx =
    Datascript.transact_conn_string conn
      (Printf.sprintf
         {|[{:db/id "note" :block/uuid #uuid "%s" :block/created-at 1 :block/updated-at 1 :block/title "Note" :block/parent %d :block/page %d :block/order "a0"}
            {:db/id "page" :block/uuid #uuid "%s" :block/created-at 1 :block/updated-at 1 :block/title "Nested" :block/name "nested" :block/tags :logseq.class/Page :block/parent "note" :block/order "a0"}
            {:db/id "text" :block/uuid #uuid "%s" :block/created-at 1 :block/updated-at 1 :block/title "Content" :block/parent "page" :block/page "page" :block/order "a0"}]|}
         (Db_test_util.gen_uuid ()) asset_id asset_id
         (Db_test_util.gen_uuid ()) (Db_test_util.gen_uuid ()))
  in
  let result = validate_with_pipeline conn in
  let text =
    ent_of_ref_exn (Datascript.db conn) (Entity_id (List.assoc "text" tx.tempids))
  in
  check "nested page retains its content"
    (Ldb.value text "block/page" = Some (Ref (List.assoc "page" tx.tempids)));
  check "nested page prevents automatic repair" (not (errors_empty result))

(* validate-db-repairs-invalid-pages-properties-and-classes *)
let test_repairs_invalid_pages_properties_and_classes () =
  let conn = create_db_graph_conn () in
  let journal_tx =
    Datascript.transact_conn_string conn
      (Printf.sprintf
         "[{:db/id \"journal\" :block/uuid #uuid \"%s\" :block/created-at 1 :block/journal-day 20260504 :block/name \"2026-05-04\" :block/title \"2026-05-04\" :block/tags :logseq.class/Journal}]"
         (Db_test_util.gen_uuid ()))
  in
  let journal_id = List.assoc "journal" journal_tx.tempids in
  let class_tx =
    Datascript.transact_conn_string conn
      (Printf.sprintf
         "[{:db/id \"class\" :block/uuid #uuid \"%s\" :block/created-at 1 :block/updated-at 2 :block/name \"imported\" :block/title \"imported\" :block/tags :logseq.class/Tag :db/ident :user.class/imported :logseq.property.class/extends :logseq.class/Root :kv/value 1}]"
         (Db_test_util.gen_uuid ()))
  in
  let class_id = List.assoc "class" class_tx.tempids in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[[:db/add :logseq.property.class/extends :block/tags :logseq.class/Tag] [:db/add :logseq.property.class/extends :logseq.property.class/extends :logseq.class/Root] [:db/add :logseq.property.class/extends :block/tx-id 1] [:db/add %d :block/tx-id 1] [:db/add %d :block/tx-id 1]]"
          journal_id class_id));
  check "3 invalid entities"
    (db_error_count (Datascript.db conn) = 3);
  let result =
    with_transact_pipeline (fun () -> Worker_db_validate.validate_db conn)
  in
  let db = Datascript.db conn in
  let journal = ent_of_ref_exn db (Entity_id journal_id) in
  let property = ident_ent_exn db "logseq.property.class/extends" in
  let class_ = ent_of_ref_exn db (Entity_id class_id) in
  check "no errors in result" (errors_empty result);
  List.iter
    (fun (name, e) ->
       check (name ^ " received a new block/tx-id")
         (match Ldb.int_value e "block/tx-id" with
          | Some n -> n <> 1
          | None -> false))
    [ "journal", journal; "property", property; "class", class_ ];
  check "journal updated-at = created-at"
    (Ldb.int_value journal "block/updated-at" = Some 1);
  check "property tags = [:logseq.class/Property]"
    (List.filter_map Ldb.ident_of (Ldb.ref_ents property "block/tags")
     = [ "logseq.class/Property" ]);
  check "property extends removed"
    (Ldb.value property "logseq.property.class/extends" = None);
  check "class kv/value removed" (Ldb.value class_ "kv/value" = None);
  check "no errors after repair"
    (errors_empty (Worker_db_validate.validate_db conn))

(* Set-wrapped single values on cardinality-one property attrs of
   built-in class entities (e.g. :logseq.property.class/hide-from-node
   #{true}) — the old-graph data shape behind bug 9 / bug 14. cljs flags
   them identically and has no repair case; the port heals them through
   db-migrate/ensure-built-in-data-exists (invoked by validate-db's fix
   phase), whose update path unwraps single-element collections to their
   scalar. Multi-element collections stay invalid. *)
let test_repairs_set_wrapped_single_property_values () =
  Worker_core.init ();
  let conn = create_db_graph_conn () in
  let comments = ident_ent_exn (Datascript.db conn) "logseq.class/Comments" in
  let comment = ident_ent_exn (Datascript.db conn) "logseq.class/Comment" in
  let journal_class =
    ident_ent_exn (Datascript.db conn) "logseq.class/Journal"
  in
  ignore
    (Datascript.transact_conn conn
       [ Add
           ( Entity_id comments.id
           , "logseq.property.class/hide-from-node"
           , Set [ Bool true ] )
       ; Add
           ( Entity_id journal_class.id
           , "logseq.property.journal/title-format"
           , Set [ String "MMM do, yyyy" ] )
       ; Add
           ( Entity_id comment.id
           , "logseq.property.class/hide-from-node"
           , Set [ Bool true; Bool false ] ) ]);
  check "set-wrapped singles flagged"
    (db_error_count (Datascript.db conn) = 3);
  (* a tx writing the class revalidates the whole entity and raises
     Invalid_tx while #{v} remains *)
  check "class-touch tx raises Invalid_tx"
    (try
       ignore
         (with_transact_pipeline (fun () ->
              Db_tx.transact conn
                [ Add (Entity_id comments.id, "block/tx-id", Int64 7L) ]));
       false
     with Db_tx.Invalid_tx _ -> true);
  ignore
    (with_transact_pipeline (fun () -> Worker_db_validate.validate_db conn));
  let db = Datascript.db conn in
  check "singles healed, multi-element left invalid"
    (db_error_count db = 1);
  check "hide-from-node healed to scalar"
    (Ldb.value (ident_ent_exn db "logseq.class/Comments")
       "logseq.property.class/hide-from-node" = Some (Bool true));
  check "title-format healed to scalar"
    (Ldb.value (ident_ent_exn db "logseq.class/Journal")
       "logseq.property.journal/title-format"
     = Some (String "MMM do, yyyy"));
  check "multi-element set stays a collection"
    (match
       Ldb.value (ident_ent_exn db "logseq.class/Comment")
         "logseq.property.class/hide-from-node"
     with
     | Some (List _) -> true
     | _ -> false);
  check "class-touch tx succeeds after heal"
    (try
       ignore
         (with_transact_pipeline (fun () ->
              Db_tx.transact conn
                [ Add (Entity_id comments.id, "block/tx-id", Int64 8L) ]));
       true
     with _ -> false)

(* cljs wiring for db-validate/validate-tx-report (worker_core.ml) *)
let with_validate_tx_report (f : unit -> 'a) : 'a =
  let before = !Db_tx.validate_tx_report_fn in
  Db_tx.validate_tx_report_fn
  := Some
       (fun (r : tx_report) ->
         let ok, errs =
           Db_validate.validate_tx_report ~closed_schema:false r.db_after
             r.tx_data
         in
         ( ok
         , List.map
             (fun (_ : Db_validate.tx_entity_error) -> "invalid entity")
             errs ));
  Fun.protect
    ~finally:(fun () -> Db_tx.validate_tx_report_fn := before)
    f

(* Legacy kvs data stored epoch-ms scalars (block/created-at,
   updated-at) as Instant (~m). On open, worker-db-fix/heal-instant-values
   rewrites them to Int64 (the numeric rep cljs stores); only real
   instant attrs (file/created-at, file/last-modified-at) keep Instant.
   After the heal a tx touching the entity must not fail
   validate-tx-report on its scalar attrs. *)
let test_instant_scalar_attrs_validate_as_int () =
  let open Db_test_util in
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page 1" };
            blocks = [ { default_block with b_title = Some "b1" } ] } ]
      ()
  in
  let block = Option.get (find_block_by_content (db_of conn) "b1") in
  let legacy_db = Datascript.db conn in
  (* plant legacy-Instant scalars directly as raw datoms *)
  ignore
    (Datascript.transact_bang conn
       [ Raw_datom
           (Datascript.datom ~e:block.id ~a:"block/created-at"
              ~v:(Instant 1790330703454L) ~tx:(legacy_db.max_tx + 1) ())
       ; Raw_datom
           (Datascript.datom ~e:block.id ~a:"block/updated-at"
              ~v:(Instant 1790330703454L) ~tx:(legacy_db.max_tx + 1) ()) ]);
  Worker_db_fix.heal_instant_values conn;
  with_validate_tx_report (fun () ->
      (* a tx touching the entity pulls the healed Int64 datoms into
         the validated entity-map (the reported failure shape) *)
      ignore
        (Db_tx.transact conn
           [ Add (Entity_id block.id, "block/title", String "b1'") ]));
  let e = ent_of_ref_exn (db_of conn) (Entity_id block.id) in
  check "created-at healed to Int64"
    (Ldb.value e "block/created-at" = Some (Int64 1790330703454L));
  check "updated-at healed to Int64"
    (Ldb.value e "block/updated-at" = Some (Int64 1790330703454L));
  check "title updated"
    (Ldb.string_value e "block/title" = Some "b1'")

(* datascript-ocaml keeps re-added (e a v) facts as duplicate datoms at
   different txs (tx-report fidelity; init_db also preserves them), so
   `datoms db :eavt e` can return the same fact twice where upstream
   cljs returns one. A tx touching such an entity folds card-one attrs
   into #{v} sets in datoms->entity-maps; entity-dispatch-key then sees
   e.g. a set at block/uuid -> "invalid dispatch value" on every write.
   First seen as an RTC regression: a pending-created page carried dup
   datoms and its :delete-page tx failed validation. *)
let test_validate_tolerates_duplicate_fact_datoms () =
  let open Db_test_util in
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "page 1" };
            blocks = [ { default_block with b_title = Some "b1" } ] } ]
      ()
  in
  let block = Option.get (find_block_by_content (db_of conn) "b1") in
  let uuid =
    match Ldb.value block "block/uuid" with
    | Some (Uuid u) -> Uuid u
    | _ -> failwith "block missing block/uuid"
  in
  let uuid = Datascript.Uuid (match uuid with Uuid s -> s | _ -> assert false) in
  (* rebuild the db with the same (e a v) fact present at two txs — the
     state init_db/snapshot-restore produces (tracked in
     duplicate_datoms and surfaced by datoms :eavt e) *)
  let db = db_of conn in
  let all = List.of_seq (datoms db Eavt ()) in
  let dup =
    Datascript.datom ~e:block.id ~a:"block/uuid" ~v:uuid
      ~tx:(db.max_tx + 1) ()
  in
  let conn =
    Datascript.conn_from_db
      (Datascript.init_db ~schema:db.schema (all @ [ dup ]))
  in
  let dup_count =
    List.length
      (List.of_seq
         (datoms (db_of conn) Eavt ~e:block.id ~a:"block/uuid" ()))
  in
  check "duplicate uuid datom surfaced" (dup_count = 2);
  with_validate_tx_report (fun () ->
      (* any tx touching the entity validates its whole ent-map —
         without the dedup this raises Invalid_tx with "invalid
         dispatch value" *)
      ignore
        (Db_tx.transact conn
           [ Add (Entity_id block.id, "block/updated-at", Int64 1791097664708L) ]));
  let e = Option.get (Ldb.ent_of_id (db_of conn) block.id) in
  check "block still intact"
    (Ldb.string_value e "block/title" = Some "b1")

let () =
  Alcotest.run "db-validate-test"
    [ ( "db_validate_test",
        [ Alcotest.test_case
            "validate-db-returns-count-fields-without-counts-wrapper"
            `Quick test_count_fields_without_counts_wrapper
        ; Alcotest.test_case "validate-db-repairs-block-missing-uuid"
            `Quick test_repairs_block_missing_uuid
        ; Alcotest.test_case
            "validate-db-repairs-file-entity-created-by-without-deleting-file"
            `Quick test_repairs_file_entity_created_by_without_deleting_file
        ; Alcotest.test_case "repair asset with existing page" `Quick
            (test_validate_repairs_asset_page_hybrid ~has_page:true)
        ; Alcotest.test_case "restore missing page of asset and its note" `Quick
            (test_validate_repairs_asset_page_hybrid ~has_page:false)
        ; Alcotest.test_case "keep parentless asset" `Quick
            test_parentless_asset_survives_validation
        ; Alcotest.test_case "keep asset with child page" `Quick
            (test_asset_with_namespace_child ":block/tags :logseq.class/Page")
        ; Alcotest.test_case "keep asset with child journal" `Quick
            (test_asset_with_namespace_child
               ":block/tags :logseq.class/Journal :block/journal-day 20260101")
        ; Alcotest.test_case "keep nested page content on its page" `Quick
            test_asset_with_nested_page_content
        ; Alcotest.test_case
            "validate-db-repairs-invalid-pages-properties-and-classes"
            `Quick test_repairs_invalid_pages_properties_and_classes
        ; Alcotest.test_case
            "validate-db-repairs-set-wrapped-single-property-values"
            `Quick test_repairs_set_wrapped_single_property_values
        ; Alcotest.test_case "instant-scalar-attrs-validate-as-int"
            `Quick test_instant_scalar_attrs_validate_as_int
        ; Alcotest.test_case "validate-tolerates-duplicate-fact-datoms"
            `Quick test_validate_tolerates_duplicate_fact_datoms
        ; Alcotest.test_case "property-type-value-contracts" `Quick
            test_property_type_value_contracts ] ) ]
