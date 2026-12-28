(* 1:1 translations of cljs unit tests for the worker transact pipeline.

   Source: src/test/frontend/worker/pipeline_test.cljs
   cljs deftest names are kept as OCaml test names.

   Every pipeline_test.cljs deftest is ported below, including
   built-journals-use-current-title-format-test,
   custom-title-format-date-reference-preserves-journal-test,
   apply-template-weekly-journal-refs-test,
   repeating-task-completion-rebuilds-journal-refs-test,
   repeating-task-keeps-content-journal-refs-test,
   import-ordinary-page-does-not-merge-into-older-journal-with-same-title-test,
   converting-namespaced-page-to-property-is-refused-before-write-test,
   converting-plain-page-to-property-still-works-with-pipeline-test,
   user-page-is-created-only-by-a-tx-that-references-it-test and
   preferred-date-format-updates-all-journal-headings-test.

   Post-base upstream changes folded in (latest origin/master):
   - 062343d463 rewrote the Library test as
     move-page-to-library-then-delete-clears-stale-namespace-test (a page is
     moved to Library, not a block) and 43a540f350 added
     move-page-under-page-registers-namespace-in-library-test; both are
     ported here against master semantics.

   Known cljs-vs-OCaml divergences surfaced by these tests (asserted where
   observable, not papered over):
   - cljs (:affected-keys result) is a set of key vectors; OCaml
     Worker_pipeline.invoke_hooks returns a record — the affected-keys set
     is compared as sorted transit strings. The two (contains? result ...)
     asserts have no OCaml analogue (closed record has no such fields).
   - cljs exception ex-data {:type :journal-page-protected-attr-updated
     :attr ...} becomes Worker_pipeline.Journal_protected_attr_updated
     carrying (attr, old-v, new-v, journal-day).
   - cljs with-redefs d/datoms scan counters have no OCaml equivalent; the
     reference-attrs cache tests assert the observable outcomes only.
   - cljs pins t/now for the reschedule test; OCaml computes the expected
     journal day from the real clock (commands/utc_now uses
     Date_time_util.time_ms, not overridable).
   - cljs passes pre-computed :template-blocks to the :apply-template op;
     OCaml apply_template_op derives the same block maps via
     template_children_blocks when "template-blocks" is absent, so the
     apply-template tests pass empty opts.
   - cljs (:block/title e) goes through entity-plus lookup-kv-then-entity,
     which returns the display title (id-ref->title-ref over raw title +
     :block/refs); OCaml entity attr reads stay raw, so
     save-block-resolves-page-refs-in-worker-test applies
     Db_content.id_ref_to_title_ref explicitly for the [[foo]] assert.


   *)

open Datascript

let check (name : string) (ok : bool) =
  Alcotest.(check bool) name true ok

let db_of = Datascript.db

(* cljs raw-block-title *)
let raw_block_title (db : db) (block : entity option) : string option =
  match block with
  | None -> None
  | Some b ->
      (match
         List.of_seq
           (datoms db Eavt ~e:b.id ~a:"block/title" ())
       with
       | { v; _ } :: _ -> (match v with String s -> Some s | _ -> None)
       | [] -> None)

(* cljs (fn [] (register pipeline) (f) (finally register identity)) *)
let with_transact_pipeline (f : unit -> 'a) : 'a =
  Db_tx.transact_pipeline_fn := Some Worker_pipeline.transact_pipeline;
  match f () with
  | r ->
      Db_tx.transact_pipeline_fn := Some (fun r -> r);
      r
  | exception e ->
      Db_tx.transact_pipeline_fn := Some (fun r -> r);
      raise e

(* cljs revision — (:block/tx-id (d/entity db (:db/id entity))) *)
let revision (db : db) (e : entity) : value option =
  match entity db (Entity_id e.id) with
  | Some e -> Ldb.value e "block/tx-id"
  | None -> None

(* cljs date-time-util/ms->journal-day *)
let ms_to_journal_day (ms : int64) : int = Date_time_util.ms_to_journal_day ms

let ent_title (e : entity) = Db_content.block_title e

(* cljs [:db/add id attr value] *)
let add (id : entity_id) (a : attr) (v : value) : tx_op =
  Add (Entity_id id, a, v)

(* cljs {:db/id id ...attrs} *)
let ent_op (id : entity_id) (attrs : (attr * tx_value) list) : tx_op =
  Entity { db_id = Some (Entity_id id); attrs }

let ov (v : value) : tx_value = One_value v

let ref_ent_attr (r : entity_ref) : tx_value =
  One_entity { db_id = Some r; attrs = [] }

(* cljs ldb/transact! *)
let transact ?(tx_meta : tx_meta = []) (conn : conn) (ops : tx_op list)
    : tx_report =
  Db_tx.transact ~tx_meta conn ops

let uuid_of (e : entity) : string =
  match Ldb.value e "block/uuid" with
  | Some (Uuid u) -> u
  | _ -> failwith "entity has no uuid"

(* cljs (into {} block-map) — nested block map as a value *)
let bm_as_value (m : Block_map.t) : value =
  Datascript.Map (List.map (fun (a, v) -> Datascript.Keyword a, v) m)

(* cljs outliner-core/save-block! *)
let save_block_bang conn (block : Block_map.t) () : unit =
  ignore
    (Outliner_core.save_block_conn conn block
       Outliner_core.default_save_opts [])

(* cljs outliner-core/delete-blocks! *)
let delete_blocks_bang conn (blocks : entity list) () : unit =
  ignore
    (Outliner_core.delete_blocks_conn conn
       (List.map Block_map.of_entity blocks) [])

(* cljs outliner-core/move-blocks! (all call sites here pass
   {:sibling? false}, the cljs insert-blocks default) *)
let move_blocks_bang conn (blocks : entity list) (target : entity) () : unit =
  Outliner_core.move_blocks_conn conn blocks target
    Outliner_core.default_insert_opts []

(* cljs outliner-core/move-blocks-up-down! *)
let move_blocks_up_down_bang conn (blocks : entity list) (up : bool) () : unit =
  Outliner_core.move_blocks_up_down_conn conn blocks up

(* cljs (:block/page e) / (:block/parent e) — single ref entity *)
let ref_ent_of (e : entity) (a : attr) : entity option = Ldb.ref_ent e a

(* sorted transit strings for set-of-keys comparisons *)
let key_strings (keys : Wire.t list) : string list =
  List.sort String.compare
    (List.map (fun k -> Transit_codec.to_string k) keys)

(* ---------- nested-insert-keeps-parent-revision-test ---------- *)
let test_nested_insert_keeps_parent_revision_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks =
                [ { default_block with
                    b_title = Some "ancestor"
                  ; b_children =
                      [ { default_block with
                          b_title = Some "parent"
                        ; b_children =
                            [ { default_block with
                                b_title = Some "target" } ] } ] } ] } ]
      ()
  in
  let db_before = db_of conn in
  let ancestor =
    Option.get (Db_test_util.find_block_by_content db_before "ancestor")
  in
  let parent =
    Option.get (Db_test_util.find_block_by_content db_before "parent")
  in
  let target =
    Option.get (Db_test_util.find_block_by_content db_before "target")
  in
  let page =
    match Ldb.ref_ent target "block/page" with
    | Some p -> p
    | None -> failwith "target has no page"
  in
  let inserted_uuid = Common_uuid.new_block_id () in
  ignore
    (with_transact_pipeline (fun () ->
         let tx_result, _ =
             Outliner_core.insert_blocks db_before
               [ [ "block/uuid", Uuid inserted_uuid
                 ; "block/title", String "inserted"
                 ; "block/page", Int64 (Int64.of_int page.id) ] ]
               (Block_map.of_entity target)
               { Outliner_core.default_insert_opts with
                 sibling = true
               ; keep_uuid = true }
           in
           transact conn tx_result.tx_data));
  check "nested-insert-keeps-parent-revision parent"
    (revision db_before parent = revision (db_of conn) parent);
  check "nested-insert-keeps-parent-revision inserted-tx-id"
    (match entity (db_of conn) (Lookup_ref ("block/uuid", Uuid inserted_uuid)) with
     | Some e -> Ldb.value e "block/tx-id" <> None
     | None -> false);
  check "nested-insert-keeps-parent-revision ancestor"
    (revision db_before ancestor = revision (db_of conn) ancestor);
  check "nested-insert-keeps-parent-revision page"
    (revision db_before page = revision (db_of conn) page)

(* ---------- top-level-insert-keeps-page-revision-test ---------- *)
let test_top_level_insert_keeps_page_revision_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [ { default_block with b_title = Some "target" } ] } ]
      ()
  in
  let db_before = db_of conn in
  let target =
    Option.get (Db_test_util.find_block_by_content db_before "target")
  in
  let page = Option.get (Ldb.ref_ent target "block/page") in
  let inserted_uuid = Common_uuid.new_block_id () in
  ignore
    (with_transact_pipeline (fun () ->
         let tx_result, _ =
             Outliner_core.insert_blocks db_before
               [ [ "block/uuid", Uuid inserted_uuid
                 ; "block/title", String "inserted"
                 ; "block/page", Int64 (Int64.of_int page.id) ] ]
               (Block_map.of_entity target)
               { Outliner_core.default_insert_opts with
                 sibling = true
               ; keep_uuid = true }
           in
           transact conn tx_result.tx_data));
  check "top-level-insert-keeps-page-revision page"
    (revision db_before page = revision (db_of conn) page)

(* ---------- referenced-entity-content-change-invalidates-owning-block-test
   cljs builds the fixture reports with d/with; Datascript.with_tx is the
   same non-committing transact. ---------- *)
let test_referenced_entity_content_change_invalidates_owning_block_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~properties:
        [ "logseq.property/order-list-type", Db_test_util.default_property ]
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [ { default_block with b_title = Some "ordered" } ] } ]
      ()
  in
  let block =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "ordered")
  in
  let value_uuid = Common_uuid.new_block_id () in
  let value_report =
    Datascript.with_tx (db_of conn)
      [ Entity
          { db_id = None
          ; attrs =
              [ "block/uuid", One_value (Uuid value_uuid)
              ; "block/title", One_value (String "before")
              ; "logseq.property/created-from-property",
                ref_ent_attr (Ident "logseq.property/order-list-type") ] } ]
  in
  let db_with_value = value_report.db_after in
  let value =
    match
      entity db_with_value (Lookup_ref ("block/uuid", Uuid value_uuid))
    with
    | Some v -> v
    | None -> failwith "referenced value entity missing"
  in
  let reference_report =
    Datascript.with_tx db_with_value
      [ add block.id "logseq.property/order-list-type"
          (Ref_to (Entity_id value.id)) ]
  in
  let db_before = reference_report.db_after in
  let tx_report =
    Datascript.with_tx ~tx_meta:[] db_before
      [ add value.id "block/title" (String "number") ]
  in
  let result = Worker_pipeline.transact_pipeline tx_report in
  check "referenced-entity content revises owning block"
    (revision db_before block <> revision result.db_after block)

(* ---------- referenced-entity-timestamp-change-does-not-revise-rendered-blocks-test
   ---------- *)
let test_referenced_entity_timestamp_change_does_not_revise_rendered_blocks_test
    () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [ { default_block with b_title = Some "owner" } ] } ]
      ()
  in
  let page = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let owner =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "owner")
  in
  ignore
    (Datascript.transact_conn conn
       [ add owner.id "block/refs" (Ref_to (Entity_id page.id))
       ; add page.id "block/tx-id" (Int64 10L)
       ; add owner.id "block/tx-id" (Int64 10L) ]);
  let db_before = db_of conn in
  let tx_report =
    Datascript.with_tx ~tx_meta:[] db_before
      [ add page.id "block/updated-at"
          (Int64 (Int64.of_int (Int64.to_int (Date_time_util.time_ms ())))) ]
  in
  let result = Worker_pipeline.transact_pipeline tx_report in
  check "referenced-entity timestamp keeps page revision"
    (revision db_before page = revision result.db_after page);
  check "referenced-entity timestamp keeps owner revision"
    (revision db_before owner = revision result.db_after owner)

(* ---------- property-assignment-revises-block-only-test ---------- *)
let test_property_assignment_revises_block_only_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks =
                [ { default_block with
                    b_title = Some "parent"
                  ; b_children =
                      [ { default_block with b_title = Some "block" } ] } ] } ]
      ()
  in
  let db_before = db_of conn in
  let block =
    Option.get (Db_test_util.find_block_by_content db_before "block")
  in
  let parent = Option.get (Ldb.ref_ent block "block/parent") in
  let page = Option.get (Ldb.ref_ent block "block/page") in
  ignore
    (with_transact_pipeline (fun () ->
         transact conn
           [ add block.id "logseq.property/publishing-public?" (Bool true) ]));
  check "property-assignment-revises-block-only block"
    (revision db_before block <> revision (db_of conn) block);
  check "property-assignment-revises-block-only parent"
    (revision db_before parent = revision (db_of conn) parent);
  check "property-assignment-revises-block-only page"
    (revision db_before page = revision (db_of conn) page)

(* ---------- collapsed-state-revises-parent-test ---------- *)
let test_collapsed_state_revises_parent_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [ { default_block with b_title = Some "parent" } ] } ]
      ()
  in
  let db_before = db_of conn in
  let parent =
    Option.get (Db_test_util.find_block_by_content db_before "parent")
  in
  ignore
    (with_transact_pipeline (fun () ->
         transact conn [ add parent.id "block/collapsed?" (Bool true) ]));
  check "collapsed-state-revises-parent"
    (revision db_before parent <> revision (db_of conn) parent)

(* ---------- direct-page-update-revises-page-test ---------- *)
let test_direct_page_update_revises_page_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "before" }
            ; blocks = [] } ]
      ()
  in
  let db_before = db_of conn in
  let page =
    match Ldb.get_page db_before (String "before") with
    | Some p -> p
    | None -> failwith "page not found"
  in
  ignore
    (with_transact_pipeline (fun () ->
         transact conn [ add page.id "block/title" (String "after") ]));
  check "direct-page-update-revises-page"
    (revision db_before page <> revision (db_of conn) page)

(* ---------- direct-child-visibility-keeps-its-membership-owner-revision-test
   block-handler/direct-children-membership is not ported; the revision
   assertions are kept, membership assertions dropped. ---------- *)
let test_direct_child_visibility_keeps_its_membership_owner_revision_test () =
  List.iter
    (fun (label, attr, mk_value) ->
      let conn =
        Db_test_util.create_pipeline_conn_with_blocks
          ~pages_and_blocks:
            [ Db_test_util.
                { page = { default_page with pg_title = Some "page1" }
                ; blocks =
                    [ { default_block with
                        b_title = Some "ancestor"
                      ; b_children =
                          [ { default_block with
                              b_title = Some "parent"
                            ; b_children =
                                [ { default_block with
                                    b_title = Some "child" } ] } ] } ] } ]
          ()
      in
      let initial_db = db_of conn in
      let ancestor =
        Option.get
          (Db_test_util.find_block_by_content initial_db "ancestor")
      in
      let parent =
        Option.get (Db_test_util.find_block_by_content initial_db "parent")
      in
      let child =
        Option.get (Db_test_util.find_block_by_content initial_db "child")
      in
      let page = Option.get (Ldb.ref_ent child "block/page") in
      let value = mk_value initial_db in
      ignore
        (Datascript.transact_conn conn
           [ Add (Entity_id page.id, "block/tx-id", Int64 10L)
           ; Add (Entity_id ancestor.id, "block/tx-id", Int64 10L)
           ; Add (Entity_id parent.id, "block/tx-id", Int64 10L)
           ; Add (Entity_id child.id, "block/tx-id", Int64 10L) ]);
      let db_before = db_of conn in
      ignore
        (with_transact_pipeline (fun () ->
             transact conn [ add child.id attr value ]));
      let hidden_db = db_of conn in
      let hidden_parent_revision = revision hidden_db parent in
      check
        (Printf.sprintf
           "direct-child-visibility %s: hiding keeps parent revision" label)
        (revision db_before parent = hidden_parent_revision);
      check
        (Printf.sprintf
           "direct-child-visibility %s: hiding keeps ancestor revision"
           label)
        (revision db_before ancestor = revision hidden_db ancestor);
      check
        (Printf.sprintf
           "direct-child-visibility %s: hiding keeps page revision" label)
        (revision db_before page = revision hidden_db page);
      ignore
        (with_transact_pipeline (fun () ->
             transact conn [ Retract (Entity_id child.id, attr, Some value) ]));
      check
        (Printf.sprintf
           "direct-child-visibility %s: showing keeps parent revision" label)
        (hidden_parent_revision = revision (db_of conn) parent))
    [ ("recycled child", "logseq.property/deleted-at",
       fun _ -> Int64 1000L)
    ; ("text property value", "logseq.property/created-from-property",
       fun db ->
         (match entity db (Ident "logseq.property/query") with
          | Some p -> Ref p.id
          | None -> failwith "logseq.property/query missing")) ]

(* ---------- temp-inner-mutations-enter-the-pipeline-once-at-the-final-live-commit-test
   cljs records pipeline-metas via a wrapper fn and listens for live
   reports; OCaml mirrors that with the same ref + Datascript.listen. ---- *)
let test_temp_inner_mutations_enter_the_pipeline_once_at_the_final_live_commit_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [ { default_block with b_title = Some "before" } ] } ]
      ()
  in
  let block =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "before")
  in
  let block_id = block.id in
  ignore (Datascript.transact_conn conn [ add block_id "block/tx-id" (Int64 10L) ]);
  let db_before = db_of conn in
  let outer_tx_meta : tx_meta =
    [ "rtc-tx?", Bool true; "with-local-changes?", Bool true ]
  in
  let original_pipeline = !Db_tx.transact_pipeline_fn in
  let pipeline_metas : tx_meta list ref = ref [] in
  let live_reports : tx_report list ref = ref [] in
  ignore
    (Datascript.listen conn "capture-formal-outer-commit"
       (fun r -> live_reports := !live_reports @ [ r ]));
  (match
     (try
        Db_tx.transact_pipeline_fn :=
          Some
            (fun (r : tx_report) ->
              pipeline_metas := !pipeline_metas @ [ r.tx_meta ];
              Worker_pipeline.transact_pipeline r);
        ignore
          (Db_tx.batch_transact_with_temp_conn ~tx_meta:outer_tx_meta conn
             (fun temp_conn ->
               ignore
                 (Db_tx.transact
                    ~tx_meta:[ "reverse?", Bool true
                             ; "skip-validate-db?", Bool true ]
                    temp_conn
                    [ add block_id "block/title" (String "reversed") ]);
               ignore
                 (Db_tx.transact
                    ~tx_meta:[ "transact-remote?", Bool true ]
                    temp_conn
                    [ add block_id "block/title" (String "remote") ]);
               ignore
                 (Db_tx.transact
                    ~tx_meta:[ "outliner-op", Keyword "rebase" ]
                    temp_conn
                    [ add block_id "block/title" (String "rebased") ])));
        `Ok
      with e -> `Exn e)
   with
   | `Ok -> ()
   | `Exn e -> raise e);
  Datascript.unlisten conn "capture-formal-outer-commit";
  Db_tx.transact_pipeline_fn := original_pipeline;
  check "temp-inner-mutations pipeline-metas"
    (!pipeline_metas = [ outer_tx_meta ]);
  check "temp-inner-mutations live-reports count"
    (List.length !live_reports = 1);
  (match !live_reports with
   | r :: _ -> check "temp-inner-mutations tx-meta" (r.tx_meta = outer_tx_meta)
   | [] -> check "temp-inner-mutations tx-meta" false);
  (match entity (db_of conn) (Entity_id block_id) with
   | Some e -> check "temp-inner-mutations title" (ent_title e = Some "rebased")
   | None -> check "temp-inner-mutations title" false);
  check "temp-inner-mutations revision changed"
    (revision db_before block <> revision (db_of conn) block);
  (match !live_reports with
   | r :: _ ->
       let current_tx =
         List.find_map
           (fun (k, v) -> if k = "db/current-tx" then Some v else None)
           r.tempids
       in
       check "temp-inner-mutations canonical revision"
         (match revision (db_of conn) block, current_tx with
          | Some (Int64 i), Some t -> Int64.equal i (Int64.of_int t)
          | _ -> false)
   | [] -> check "temp-inner-mutations canonical revision" false)

(* ---------- test-built-in-page-updates-that-should-be-reverted ---------- *)
let test_test_built_in_page_updates_that_should_be_reverted () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks =
                [ { default_block with b_title = Some "b1" }
                ; { default_block with
                    b_title = Some "b2"
                  ; b_tags = [ "tag1" ] } ] } ]
      ()
  in
  let library =
    match Ldb.get_built_in_page (db_of conn) "Library" with
    | Some p -> p
    | None -> failwith "Library built-in page missing"
  in
  Db_tx.transact_pipeline_fn := Some (fun r -> Worker_pipeline.transact_pipeline r);
  (* "Using built-in pages as tags" *)
  let page1 =
    match Ldb.get_page (db_of conn) (String "page1") with
    | Some p -> p
    | None -> failwith "page1 missing"
  in
  let b1 =
    match List.find_opt
            (fun e -> ent_title e = Some "b1")
            (Ldb.ref_ents page1 "block/_page")
    with
    | Some b -> b
    | None -> failwith "b1 missing"
  in
  ignore
    (transact conn
       [ ent_op b1.id
           [ "block/title", ov (String "b1 #Library")
           ; "block/tags", ref_ent_attr (Entity_id library.id) ] ]);
  check "built-in-page-as-tag library not a class" (not (Ldb.is_class library));
  (match entity (db_of conn) (Entity_id b1.id) with
   | Some b ->
       check "built-in-page-as-tag tags empty"
         (Ldb.ref_ents b "block/tags" = [])
   | None -> check "built-in-page-as-tag tags empty" false);
  (* "Updating protected properties for built-in nodes" *)
  ignore
    (transact conn
       [ ent_op library.id
           [ "block/title", ov (String "newlibrary")
           ; "db/ident", ov (Keyword "test/ident") ] ]);
  let library =
    match Ldb.get_built_in_page (db_of conn) "Library" with
    | Some p -> p
    | None -> failwith "Library gone"
  in
  check "built-in ident reverted"
    (Ldb.value library "db/ident" = None);
  check "built-in title reverted" (ent_title library = Some "Library");
  let task =
    match entity (db_of conn) (Ident "logseq.class/Task") with
    | Some t -> t
    | None -> failwith "Task class missing"
  in
  ignore
    (transact conn
       [ ent_op task.id
           [ "db/ident", ov (Keyword "logseq.class/task-new-ident")
           ; "block/title", ov (String "task") ] ]);
  (match entity (db_of conn) (Entity_id task.id) with
   | Some task ->
       check "task ident reverted"
         (Ldb.value task "db/ident" = Some (Keyword "logseq.class/Task"));
       check "task title reverted" (ent_title task = Some "Task")
   | None ->
       check "task ident reverted" false;
       check "task title reverted" false);
  ignore
    (transact conn
       [ add task.id "logseq.property.class/extends"
            (Ref_to (Ident "logseq.class/Journal")) ]);
  (match entity (db_of conn) (Entity_id task.id) with
   | Some task ->
       let exts =
         List.map
            (fun (e : entity) -> Ldb.ident_of e)
            (Ldb.ref_ents task "logseq.property.class/extends")
       in
       check "task extends reverted to Root"
         (exts = [ Some "logseq.class/Root" ])
   | None -> check "task extends reverted to Root" false);
  (* "User class extends unexpected built-in classes" *)
  (match Ldb.get_page (db_of conn) (String "tag1") with
   | Some t1 ->
       ignore
         (transact conn
            [ add t1.id "logseq.property.class/extends"
                 (Ref_to (Ident "logseq.class/Journal")) ]);
       (match entity (db_of conn) (Entity_id t1.id) with
        | Some t1 ->
            let exts =
              List.map
                 (fun (e : entity) -> Ldb.ident_of e)
                 (Ldb.ref_ents t1 "logseq.property.class/extends")
            in
            check "user class extends reverted to Root"
              (exts = [ Some "logseq.class/Root" ])
        | None -> check "user class extends reverted to Root" false)
   | None -> check "user class extends reverted to Root" false);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)

(* ---------- ensure-query-property-on-tag-additions-test ---------- *)
let test_ensure_query_property_on_tag_additions_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks =
                [ { default_block with b_title = Some "b1" }
                ; { default_block with b_title = Some "b2" } ] } ]
      ~classes:
        [ "QueryChild",
          Db_test_util.
            { default_class with c_extends = [ "logseq.class/Query" ] } ]
      ()
  in
  let page =
    match Ldb.get_page (db_of conn) (String "page1") with
    | Some p -> p
    | None -> failwith "page1 missing"
  in
  let blocks = Ldb.ref_ents page "block/_page" in
  let find t = List.find_opt (fun e -> ent_title e = Some t) blocks in
  let b1 = Option.get (find "b1") in
  let b2 = Option.get (find "b2") in
  let query_child =
    match Ldb.get_page (db_of conn) (String "QueryChild") with
    | Some p -> p
    | None -> failwith "QueryChild missing"
  in
  Db_tx.transact_pipeline_fn := Some (fun r -> Worker_pipeline.transact_pipeline r);
  ignore
    (transact conn
       [ add b1.id "block/tags" (Ref_to (Ident "logseq.class/Query")) ]);
  (match entity (db_of conn) (Entity_id b1.id) with
   | Some block ->
       (match Ldb.ref_ent block "logseq.property/query" with
        | Some q ->
            check "ensure-query tag-add query uuid"
              (Ldb.value q "block/uuid" <> None);
            check "ensure-query tag-add query title"
              (ent_title q = Some "")
        | None ->
            check "ensure-query tag-add query uuid" false;
            check "ensure-query tag-add query title" false)
   | None -> check "ensure-query tag-add query uuid" false);
  ignore
    (transact conn [ add b2.id "block/tags" (Ref_to (Entity_id query_child.id)) ]);
  (match entity (db_of conn) (Entity_id b2.id) with
   | Some block ->
       (match Ldb.ref_ent block "logseq.property/query" with
        | Some q ->
            check "ensure-query extends-query uuid"
              (Ldb.value q "block/uuid" <> None);
            check "ensure-query extends-query title"
              (ent_title q = Some "")
        | None -> check "ensure-query extends-query uuid" false)
   | None -> check "ensure-query extends-query uuid" false);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)

(* ---------- ensure-comments-blocks-property-on-tag-additions-test ---------- *)
let test_ensure_comments_blocks_property_on_tag_additions_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks =
                [ { default_block with
                    b_title = Some "target"
                  ; b_children =
                      [ { default_block with b_title = Some "" } ] } ] } ]
      ()
  in
  let target =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "target")
  in
  let empty_block =
    match Ldb.ref_ents target "block/_parent" with
    | b :: _ -> b
    | [] -> failwith "empty child missing"
  in
  Db_tx.transact_pipeline_fn := Some (fun r -> Worker_pipeline.transact_pipeline r);
  (try
     ignore
       (transact conn
          [ add empty_block.id "block/tags"
               (Ref_to (Ident "logseq.class/Comments")) ]);
     (match entity (db_of conn) (Entity_id empty_block.id) with
      | Some comments_area ->
          let ids =
            Ldb.ref_ents comments_area "logseq.property.comments/blocks"
            |> List.map (fun (e : entity) -> e.id)
          in
          check "ensure-comments-blocks targets parent"
            (ids = [ target.id ])
      | None -> check "ensure-comments-blocks targets parent" false)
   with e ->
     Db_tx.transact_pipeline_fn := Some (fun r -> r);
     raise e);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)

(* ---------- imported-data-rebuilds-block-refs-in-the-formal-pipeline-test ---- *)
let test_imported_data_rebuilds_block_refs_in_the_formal_pipeline_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "target" }
            ; blocks = [] } ]
      ()
  in
  let page = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let target = Option.get (Ldb.get_page (db_of conn) (String "target")) in
  let block_uuid = Common_uuid.new_block_id () in
  Db_tx.transact_pipeline_fn := Some (fun r -> Worker_pipeline.transact_pipeline r);
  (try
     ignore
       (transact
          ~tx_meta:[ "logseq.db.sqlite.export/imported-data?", Bool true ]
          conn
          [ Entity
              { db_id = Some (Temp_id "imported-block")
              ; attrs =
                  [ "block/uuid", ov (Uuid block_uuid)
                  ; "block/title",
                    ov (String (Page_ref.to_page_ref (uuid_of target)))
                  ; "block/created-at", ov (Int64 1000L)
                  ; "block/updated-at", ov (Int64 1000L)
                  ; "block/page", ref_ent_attr (Entity_id page.id)
                  ; "block/parent", ref_ent_attr (Entity_id page.id)
                  ; "block/order", ov (String "a0") ] } ]);
     (match
        entity (db_of conn) (Lookup_ref ("block/uuid", Uuid block_uuid))
      with
      | Some block ->
          let ref_uuids =
            Ldb.ref_ents block "block/refs" |> List.map uuid_of
          in
          check "imported-data-rebuilds-block-refs"
            (ref_uuids = [ uuid_of target ])
      | None -> check "imported-data-rebuilds-block-refs" false)
   with e ->
     Db_tx.transact_pipeline_fn := Some (fun r -> r);
     raise e);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)

(* ---------- permanent-delete-recycled-page-with-transact-pipeline-test ---- *)
let test_permanent_delete_recycled_page_with_transact_pipeline_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [ { default_block with b_title = Some "b1" } ] } ]
      ()
  in
  let page = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let block =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "b1")
  in
  let page_uuid = uuid_of page in
  let block_uuid = uuid_of block in
  Db_tx.transact_pipeline_fn := Some (fun r -> Worker_pipeline.transact_pipeline r);
  (try
     (* cljs outliner-page/delete! — recycle page *)
     ignore
       (transact ~tx_meta:[ "outliner-op", Keyword "delete-page" ] conn
          (Outliner_recycle.recycle_page_tx_data (db_of conn) page ()));
     (match
        entity (db_of conn) (Lookup_ref ("block/uuid", Uuid page_uuid))
      with
      | Some e ->
          check "permanent-delete-recycled-page recycled"
            (Outliner_recycle.recycled e)
      | None -> check "permanent-delete-recycled-page recycled" false);
     (* cljs apply-ops! :recycle-delete-permanently *)
     ignore (Outliner_recycle.permanently_delete conn page_uuid);
     check "permanent-delete-recycled-page page gone"
       (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid page_uuid))
        = None);
     check "permanent-delete-recycled-page block gone"
       (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid block_uuid))
        = None)
   with e ->
     Db_tx.transact_pipeline_fn := Some (fun r -> r);
     raise e);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)

(* ---------- recycle-ops-return-apply-result-test ---------- *)
let test_recycle_ops_return_apply_result_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [] } ]
      ()
  in
  let page = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let page_uuid = uuid_of page in
  Db_tx.transact_pipeline_fn := Some (fun r -> Worker_pipeline.transact_pipeline r);
  (try
     ignore
       (transact ~tx_meta:[ "outliner-op", Keyword "delete-page" ] conn
          (Outliner_recycle.recycle_page_tx_data (db_of conn) page ()));
     check "recycle-ops restore returns true"
       (Outliner_recycle.restore conn page_uuid);
     (match
        entity (db_of conn) (Lookup_ref ("block/uuid", Uuid page_uuid))
      with
      | Some e ->
          check "recycle-ops restored" (not (Outliner_recycle.recycled e))
      | None -> check "recycle-ops restored" false);
     ignore
       (transact ~tx_meta:[ "outliner-op", Keyword "delete-page" ] conn
          (Outliner_recycle.recycle_page_tx_data (db_of conn) page ()));
     check "recycle-ops permanently-delete returns true"
       (Outliner_recycle.permanently_delete conn page_uuid);
     check "recycle-ops page gone"
       (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid page_uuid))
        = None)
   with e ->
     Db_tx.transact_pipeline_fn := Some (fun r -> r);
     raise e);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)

(* ---------- permanent-delete-recycled-page-removes-blocks-parented-by-page-test ---- *)
let test_permanent_delete_recycled_page_removes_blocks_parented_by_page_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "page2" }
            ; blocks = [] } ]
      ()
  in
  let page1 = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let page2 = Option.get (Ldb.get_page (db_of conn) (String "page2")) in
  let block_uuid = Common_uuid.new_block_id () in
  let now = Int64.to_int (Time.epoch_ms_to_int64 (Time.now ())) in
  ignore
    (Datascript.transact_conn conn
       [ Entity
           { db_id = Some (Temp_id "parented-block")
           ; attrs =
               [ "block/uuid", ov (Uuid block_uuid)
               ; "block/title", ov (String "parented by page1")
               ; "block/created-at", ov (Int64 (Int64.of_int now))
               ; "block/updated-at", ov (Int64 (Int64.of_int now))
               ; "block/parent", ref_ent_attr (Entity_id page1.id)
               ; "block/page", ref_ent_attr (Entity_id page2.id)
               ; "block/order", ov (String "a0") ] } ]);
  Db_tx.transact_pipeline_fn := Some (fun r -> Worker_pipeline.transact_pipeline r);
  (try
     ignore
       (transact ~tx_meta:[ "outliner-op", Keyword "delete-page" ] conn
          (Outliner_recycle.recycle_page_tx_data (db_of conn) page1 ()));
     (match entity (db_of conn) (Entity_id page1.id) with
      | Some e ->
          check "parented-by-page recycled" (Outliner_recycle.recycled e)
      | None -> check "parented-by-page recycled" false);
     check "permanent-delete parented returns true"
       (Outliner_recycle.permanently_delete conn (uuid_of page1));
     check "parented block gone"
       (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid block_uuid))
        = None)
   with e ->
     Db_tx.transact_pipeline_fn := Some (fun r -> r);
     raise e);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)

(* ---------- permanent-delete-recycled-block-with-transact-pipeline-test ---- *)
let test_permanent_delete_recycled_block_with_transact_pipeline_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks =
                [ { default_block with
                    b_title = Some "parent"
                  ; b_children =
                      [ { default_block with b_title = Some "child" } ] } ] } ]
      ()
  in
  let parent =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "parent")
  in
  let child =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "child")
  in
  let parent_uuid = uuid_of parent in
  let child_uuid = uuid_of child in
  Db_tx.transact_pipeline_fn := Some (fun r -> Worker_pipeline.transact_pipeline r);
  (try
     ignore
       (transact ~tx_meta:[ "outliner-op", Keyword "delete-blocks" ] conn
          (Outliner_recycle.recycle_blocks_tx_data (db_of conn) [ parent ] ()));
     (match
        entity (db_of conn) (Lookup_ref ("block/uuid", Uuid parent_uuid))
      with
      | Some e ->
          check "permanent-delete-recycled-block recycled"
            (Outliner_recycle.recycled e)
      | None -> check "permanent-delete-recycled-block recycled" false);
     ignore (Outliner_recycle.permanently_delete conn parent_uuid);
     check "permanent-delete-recycled-block parent gone"
       (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid parent_uuid))
        = None);
     check "permanent-delete-recycled-block child gone"
       (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid child_uuid))
        = None)
   with e ->
     Db_tx.transact_pipeline_fn := Some (fun r -> r);
     raise e);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)

(* ---------- code-block-tag-addition-preserves-explicit-code-lang-test ---- *)
let test_code_block_tag_addition_preserves_explicit_code_lang_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [] } ]
      ()
  in
  let page = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let now = Int64.to_int (Time.epoch_ms_to_int64 (Time.now ())) in
  let code_block_uuid = Common_uuid.new_block_id () in
  let code_block_without_lang_uuid = Common_uuid.new_block_id () in
  Db_tx.transact_pipeline_fn := Some (fun r -> Worker_pipeline.transact_pipeline r);
  (try
     ignore
       (transact conn
          [ Entity
              { db_id = Some (Temp_id "kv-latest-code-lang")
              ; attrs =
                  [ "db/ident", ov (Keyword "logseq.kv/latest-code-lang")
                  ; "kv/value", ov (String "pascal") ] } ]);
     ignore
       (transact conn
          [ Entity
              { db_id = Some (Temp_id "code-block")
              ; attrs =
                  [ "block/uuid", ov (Uuid code_block_uuid)
                  ; "block/title", ov (String "1 + 2")
                  ; "block/created-at", ov (Int64 (Int64.of_int now))
                  ; "block/updated-at", ov (Int64 (Int64.of_int now))
                  ; "block/page", ref_ent_attr (Entity_id page.id)
                  ; "block/parent", ref_ent_attr (Entity_id page.id)
                  ; "block/order",
                    ov (String (Db_order.gen_key_from_max ()))
                  ; "block/tags",
                    Many_entities
                      [ { db_id = Some (Ident "logseq.class/Code-block")
                        ; attrs = [] } ]
                  ; "logseq.property.code/lang", ov (String "calc") ] } ]);
     (match
        entity (db_of conn) (Lookup_ref ("block/uuid", Uuid code_block_uuid))
      with
      | Some block ->
          check "code-block display-type"
            (Ldb.value block "logseq.property.node/display-type"
             = Some (Keyword "code"));
          check "code-block explicit lang"
            (Ldb.string_value block "logseq.property.code/lang"
             = Some "calc")
      | None ->
          check "code-block display-type" false;
          check "code-block explicit lang" false);
     ignore
       (transact conn
          [ Entity
              { db_id = Some (Temp_id "code-block-no-lang")
              ; attrs =
                  [ "block/uuid",
                    ov (Uuid code_block_without_lang_uuid)
                  ; "block/title", ov (String "plain code")
                  ; "block/created-at", ov (Int64 (Int64.of_int now))
                  ; "block/updated-at", ov (Int64 (Int64.of_int now))
                  ; "block/page", ref_ent_attr (Entity_id page.id)
                  ; "block/parent", ref_ent_attr (Entity_id page.id)
                  ; "block/order",
                    ov (String (Db_order.gen_key_from_max ()))
                  ; "block/tags",
                    Many_entities
                      [ { db_id = Some (Ident "logseq.class/Code-block")
                        ; attrs = [] } ] ] } ]);
     (match
        entity (db_of conn)
          (Lookup_ref ("block/uuid", Uuid code_block_without_lang_uuid))
      with
      | Some block ->
          check "code-block default display-type"
            (Ldb.value block "logseq.property.node/display-type"
             = Some (Keyword "code"));
          check "code-block default lang"
            (Ldb.string_value block "logseq.property.code/lang"
             = Some "pascal")
      | None ->
          check "code-block default display-type" false;
          check "code-block default lang" false)
   with e ->
     Db_tx.transact_pipeline_fn := Some (fun r -> r);
     raise e);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)

let test_journal_title_format () =
  let conn = Db_test_util.create_pipeline_conn_with_blocks
    ~pages_and_blocks:[Db_test_util.
      {page = {default_page with pg_journal = Some 20250203}; blocks = []}] () in
  let db = db_of conn in
  let journal = Option.get (Db_test_util.find_journal_by_journal_day db 20250203) in
  let format = "logseq.property.journal/title-format" in
  let change = Add (Ident "logseq.class/Journal", format, String "dd.MM.yyyy") in
  let run db ops = (Worker_pipeline.transact_pipeline (Db_tx.with_report ~tx_meta:[] db ops)).db_after in
  let verify label db =
    let page = Option.get (entity db (Entity_id journal.id)) in
    check label (Ldb.string_value page "block/title" = Some "03.02.2025"
                 && Ldb.string_value page "block/name" = Some "03.02.2025") in
  verify "Changing format updates stored journal title and name" (run db [change]);
  let deleted = "logseq.property/deleted-at" in
  let stale = (Db_tx.with_report ~tx_meta:[] db
    [change; add journal.id deleted (Int64 1L)]).db_after in
  verify "Restoring a journal uses the current format"
    (run stale [Retract (Entity_id journal.id, deleted, None)])

let test_api_tree_and_move () =
  let conn = Db_test_util.create_pipeline_conn_with_blocks
    ~pages_and_blocks:[Db_test_util.
      {page = {default_page with pg_title = Some "page1"};
       blocks = [{default_block with b_title = Some "target"}]}] () in
  let db () = db_of conn in
  let target = Option.get (Db_test_util.find_block_by_content (db ()) "target") in
  let page = uuid_of (Option.get (Ldb.ref_ent target "block/page")) in
  let parent = Common_uuid.new_block_id () and child = Common_uuid.new_block_id () in
  let lookup id = Option.get (entity (db ()) (Lookup_ref ("block/uuid", Uuid id))) in
  let children id = List.map uuid_of (Ldb.get_children (lookup id)) in
  let field obj key = Wire.get_exn key obj in
  let entries obj key = match field obj key with
    | Wire.Array xs -> xs | _ -> Alcotest.fail key in
  let op name args = Wire.Array [Wire.Keyword name; Wire.Array args] in
  let commit ops = with_transact_pipeline (fun () ->
    ignore (Outliner_op.apply_ops_batch conn ops (Wire.Map []))) in
  let block uuid title children = Wire.kw_map
    (["uuid", Wire.String uuid; "title", Wire.String title] @ children) in
  check "explicit malformed position is rejected"
    (try ignore (Api_tools.build_insert_block_tree (db ()) (Wire.kw_map
       ["targetId", Wire.String page; "position", Wire.Int 42;
        "blocks", Wire.Array [block parent "invalid" []]])); false
     with Dispatcher.Exn_info (message, _) -> message = "position must be a string");
  check "explicit null UUID is rejected"
    (try ignore (Api_tools.build_insert_block_tree (db ()) (Wire.kw_map
       ["targetId", Wire.String page; "blocks", Wire.Array
         [Wire.kw_map ["uuid", Wire.Nil; "title", Wire.String "invalid"]]])); false
     with Dispatcher.Exn_info _ -> true);
  let plan = Api_tools.build_insert_block_tree (db ()) (Wire.kw_map
    ["targetId", Wire.String page;
     "blocks", Wire.Array [block parent ("[[" ^ uuid_of target ^ "]] [[New/Page]]")
       ["children", Wire.Array [block child "[[New One]] #[[Tagged Thing]] #literaltag" []]]]]) in
  check "planning keeps the graph unchanged"
    (children page = [uuid_of target] && Ldb.get_page (db ()) (String "New") = None);
  let pages = List.map (fun item ->
    op "create-page" [field item "title"; Wire.kw_map
      ["uuid", field item "uuid"; "split-namespace?", Wire.Bool true;
       "require-planned-uuid?", Wire.Bool true]]) (entries plan "pages") in
  let inserts = List.map (fun item ->
    op "insert-blocks" (List.map (field item) ["blocks"; "target-id"; "opts"]))
    (entries plan "inserts") in
  commit (pages @ inserts);
  check "tree inserted at the end" (children page = [uuid_of target; parent]
                                    && children parent = [child]);
  check "UUID reference keeps its target" (List.mem target.id (Ldb.ref_ids (lookup parent) "block/refs")
    && Ldb.string_value (lookup (uuid_of target)) "block/title" = Some "target");
  check "planned refs exclude tag syntax"
    (List.length (Ldb.ref_ids (lookup child) "block/refs") = 1
     && Ldb.get_page (db ()) (String "Tagged Thing") = None
     && Ldb.get_page (db ()) (String "literaltag") = None
     && String.ends_with ~suffix:" #[[Tagged Thing]] #literaltag"
          (Option.get (Ldb.string_value (lookup child) "block/title")));
  check "namespace reference created" (Option.is_some (Ldb.get_page_by_ns_path (db ()) "New/Page"));
  let move id to_id position =
    let plan = Api_tools.build_move_blocks (db ()) (Wire.kw_map
      ["targetId", Wire.String to_id; "blockIds", Wire.Array [Wire.String id];
       "position", Wire.String position]) in
    op "move-blocks" (List.map (field plan) ["block-ids"; "target-id"; "opts"]) in
  check "moving into a descendant is rejected"
    (try ignore (move parent child "first-child"); false with Dispatcher.Exn_info _ -> true);
  let before = move parent (uuid_of target) "before" in
  commit [move child (uuid_of target) "before"; before];
  check "second move resolves its anchor against the first move"
    (children page = [child; parent; uuid_of target])

let test_adjacent_references () =
  check "Adjacent references preserve text and leave tags alone"
    (Db_content.replace_page_ref "é[[Page]][[page]]#[[Page]]" "Page" "id"
     = "é[[id]][[id]]#[[Page]]")

(* ---------- journal-name-title-updates-throw-in-transact-pipeline-test ---- *)
let test_journal_name_title_updates_throw_in_transact_pipeline_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some 20250203 }
            ; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [] } ]
      ()
  in
  let journal =
    Option.get
      (Db_test_util.find_journal_by_journal_day (db_of conn) 20250203)
  in
  let page1 = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let run_pipeline ops =
    Worker_pipeline.transact_pipeline
      (Db_tx.with_report ~tx_meta:[] (db_of conn) ops)
  in
  let expect_throw name ops =
    match
      (try `Ok (run_pipeline ops)
       with Worker_pipeline.Journal_protected_attr_updated (a, _, _, _) ->
         `Attr a)
    with
    | `Attr a -> check name (a = "block/title" || a = "block/name")
    | `Ok _ -> check name false
    | exception _ -> check name false
  in
  expect_throw "journal title map update throws"
    [ ent_op journal.id [ "block/title", ov (String "journal title changed") ] ];
  expect_throw "journal name map update throws"
    [ ent_op journal.id [ "block/name", ov (String "journal-name-changed") ] ];
  (match
     (try `Ok (run_pipeline [ add journal.id "block/title"
                                   (String "journal-title-via-datom") ])
       with Worker_pipeline.Journal_protected_attr_updated (a, _, _, _) ->
         `Attr a)
   with
   | `Attr a -> check "journal title datom add throws" (a = "block/title")
   | `Ok _ -> check "journal title datom add throws" false
   | exception _ -> check "journal title datom add throws" false);
  (match
     (try `Ok (run_pipeline [ add journal.id "block/name"
                                   (String "journal-name-via-datom") ])
       with Worker_pipeline.Journal_protected_attr_updated (a, _, _, _) ->
         `Attr a)
   with
   | `Attr a -> check "journal name datom add throws" (a = "block/name")
   | `Ok _ -> check "journal name datom add throws" false
   | exception _ -> check "journal name datom add throws" false);
  let result =
    run_pipeline [ ent_op page1.id [ "block/title", ov (String "page1-renamed") ] ]
  in
  (match entity result.db_after (Entity_id page1.id) with
   | Some e ->
       check "non-journal title allowed" (ent_title e = Some "page1-renamed")
   | None -> check "non-journal title allowed" false)

(* ---------- legacy-journal-reference-does-not-update-protected-attributes-test ---- *)
let test_legacy_journal_reference_does_not_update_protected_attributes_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some 20260727 }
            ; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [ { default_block with b_title = Some "target" } ] } ]
      ()
  in
  let journal =
    Option.get
      (Db_test_util.find_journal_by_journal_day (db_of conn) 20260727)
  in
  let target =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "target")
  in
  ignore
    (Datascript.transact_conn conn
       [ Add (Ident "logseq.class/Journal",
              "logseq.property.journal/title-format", String "yyyy-MM-dd")
       ; ent_op journal.id
           [ "block/title", ov (String "2026-07-27")
           ; "block/name", ov (String "2026-07-27") ] ]);
  (* cljs gp-block/page-name->map *)
  (match
     Gp_block.page_name_to_map "2026-07-27" (db_of conn) true
       (Some "yyyy-MM-dd") ()
   with
   | None -> check "legacy-journal-reference page-name->map" false
   | Some reference ->
       Db_tx.transact_pipeline_fn :=
         Some (fun r -> Worker_pipeline.transact_pipeline r);
       (try
          let error =
            try
              ignore
                (transact conn
                   [ ent_op target.id
                       [ "block/title", ov (String "target")
                       ; "block/refs",
                         Many_entities
                           [ Block_map.to_tx_entity (db_of conn) reference ] ] ]);
              None
            with e -> Some e
          in
          (match
             Db_test_util.find_journal_by_journal_day (db_of conn) 20260727
           with
           | Some journal_after ->
               check "legacy-journal no throw" (error = None);
               check "legacy-journal title intact"
                 (ent_title journal_after = Some "2026-07-27");
               check "legacy-journal name intact"
                 (Ldb.string_value journal_after "block/name"
                  = Some "2026-07-27");
               (match entity (db_of conn) (Entity_id target.id) with
                | Some t ->
                    let ref_uuids =
                      Ldb.ref_ents t "block/refs" |> List.map uuid_of
                    in
                    check "legacy-journal ref points to journal"
                      (ref_uuids = [ uuid_of journal ])
                | None ->
                    check "legacy-journal ref points to journal" false)
           | None -> check "legacy-journal no throw" false)
        with e ->
          Db_tx.transact_pipeline_fn := Some (fun r -> r);
          raise e);
       Db_tx.transact_pipeline_fn := Some (fun r -> r))

let test_save_date_alias_preserves_existing_journal () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some 20261025 }
            ; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [ { default_block with b_title = Some "target" } ] } ]
      ()
  in
  let journal =
    Option.get (Ldb.get_journal_page_by_day (db_of conn) 20261025)
  in
  let target =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "target")
  in
  let parsed_uuid = Common_uuid.new_block_id () in
  with_transact_pipeline (fun () ->
      save_block_bang conn
        [ "block/uuid", Uuid (uuid_of target)
        ; "block/title", String (Page_ref.to_page_ref parsed_uuid)
        ; "block/refs",
          List
            [ bm_as_value
                [ "block/uuid", Uuid parsed_uuid
                ; "block/title", String "2026-10-25"
                ; "block/name", String "2026-10-25"
                ; "block/tags", List [ Keyword "logseq.class/Page" ] ] ] ]
        ());
  let saved = Option.get (entity (db_of conn) (Entity_id target.id)) in
  let journal_after =
    Option.get (Ldb.get_journal_page_by_day (db_of conn) 20261025)
  in
  check "date alias references the existing journal"
    (Ldb.ref_ids saved "block/refs" = [ journal.id ]);
  Alcotest.(check (option string)) "date alias stores the canonical journal uuid"
    (Some (Page_ref.to_page_ref (uuid_of journal)))
    (Ldb.string_value saved "block/title");
  check "date alias preserves journal title"
    (Ldb.string_value journal_after "block/title"
     = Ldb.string_value journal "block/title");
  check "date alias preserves journal name"
    (Ldb.string_value journal_after "block/name"
     = Ldb.string_value journal "block/name")

(* ---------- custom-title-format-date-reference-preserves-journal-test ------
   The format datom is transacted before the pipeline is registered, so the
   existing journal intentionally keeps its default-format stored title/name.
   Both reference shapes must resolve by journal day without rewriting those
   protected stored attributes. *)
let test_custom_title_format_date_reference_preserves_journal_test () =
  let journal_day = 20240212 in
  let title_format = "E, dd.MM.yyyy" in
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some journal_day }
            ; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [ { default_block with b_title = Some "target" } ] } ]
      ()
  in
  let journal =
    Option.get (Db_test_util.find_journal_by_journal_day (db_of conn) journal_day)
  in
  let target =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "target")
  in
  let stored_name = Ldb.string_value journal "block/name" in
  let stored_title = Ldb.string_value journal "block/title" in
  let custom_title = Ldb.journal_title_of_day journal_day title_format in
  ignore
    (Datascript.transact_conn conn
       [ Add (Ident "logseq.class/Journal",
              "logseq.property.journal/title-format", String title_format) ]);
  let page_name_reference =
    match
      Gp_block.page_name_to_map custom_title (db_of conn) true
        (Some title_format) ()
    with
    | Some bm -> bm_as_value bm
    | None -> failwith "custom journal page-name->map returned nil"
  in
  let loose_uuid = Common_uuid.new_block_id () in
  let loose_reference =
    bm_as_value
      [ "block/uuid", Uuid loose_uuid
      ; "block/title", String custom_title
      ; "block/name", String (Ldb.page_name_sanity_lc custom_title)
      ; "block/tags", List [ Keyword "logseq.class/Page" ] ]
  in
  with_transact_pipeline (fun () ->
      List.iteri
        (fun i reference ->
          let reference_uuid =
            match Outliner_core.uuid_of_value reference with
            | Some uuid -> uuid
            | None -> failwith "journal reference has no uuid"
          in
          (* cljs outliner-op/apply-ops! [[:save-block [... nil]]] — the
             canonical save op, including its shared parse preparation. *)
          ignore
            (Outliner_op.apply_ops_batch conn
               [ Wire.Array
                   [ Wire.Keyword "save-block"
                   ; Wire.Array
                       [ Wire.kw_map
                           [ "db/id", Wire.Int target.id
                           ; "block/uuid", Wire.Uuid (uuid_of target)
                           ; "block/title",
                             Wire.String (Page_ref.to_page_ref reference_uuid)
                           ; "block/refs",
                             Wire.Array [ Ds_wire.transit_of_value reference ] ]
                       ; Wire.Map [] ] ] ]
               (Wire.Map []));
          let label = Printf.sprintf "custom-date-ref-%d" (i + 1) in
          let journal_after =
            Option.get
              (Db_test_util.find_journal_by_journal_day (db_of conn) journal_day)
          in
          let saved =
            Option.get (entity (db_of conn) (Entity_id target.id))
          in
          check (label ^ " preserves journal stored name")
            (Ldb.string_value journal_after "block/name" = stored_name);
          check (label ^ " preserves journal stored title")
            (Ldb.string_value journal_after "block/title" = stored_title);
          Alcotest.(check (option string)) (label ^ " canonical raw title")
            (Some (Page_ref.to_page_ref (uuid_of journal)))
            (raw_block_title (db_of conn) (Some saved));
          check (label ^ " resolves to existing journal")
            (match Ldb.ref_ents saved "block/refs" with
             | first :: _ -> first.id = journal.id
             | [] -> false))
        [ page_name_reference; loose_reference ])

let test_create_journal_page_name_uses_current_formatter () =
  let conn = Db_test_util.create_pipeline_conn () in
  ignore
    (Datascript.transact_conn conn
       [ Add (Ident "logseq.class/Journal",
              "logseq.property.journal/title-format",
              String "yyyy-MM-dd EEEE") ]);
  (* cljs outliner-page/create! — create tx then transact *)
  let res =
    Outliner_page.create (db_of conn) "Dec 16th, 2024" ~journal:true ()
  in
  ignore
    (transact conn
       (Datascript.parse_tx_data_string
          (Db_transact.tx_edn res.tx_data)));
  let page_uuid = Option.get res.page_uuid in
  (match entity (db_of conn) (Lookup_ref ("block/uuid", Uuid page_uuid)) with
   | Some page ->
       (match Ldb.int_value page "block/journal-day" with
        | Some day ->
            let expected_title =
              Ldb.journal_title_of_day day "yyyy-MM-dd EEEE"
            in
            let expected_name = Ldb.page_name_sanity_lc expected_title in
            check "create-journal title uses configured format"
              (ent_title page = Some expected_title);
            check "create-journal name uses configured format"
              (Ldb.string_value page "block/name" = Some expected_name)
        | None -> check "create-journal title uses configured format" false)
   | None -> check "create-journal title uses configured format" false)

(* ---------- apply-template-today-dynamic-variable-persists-journal-ref-test
   cljs passes pre-computed :template-blocks (get-block-and-children rest +
   :logseq.property/used-template on the first child); OCaml apply_template_op
   derives the same block maps via template_children_blocks when
   "template-blocks" is absent from the op opts. ---------- *)
let test_apply_template_today_dynamic_variable_persists_journal_ref_test () =
  let today = ms_to_journal_day (Date_time_util.time_ms ()) in
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some today }
            ; blocks = [ { default_block with b_title = Some "target block" } ] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Templates" }
            ; blocks =
                [ { default_block with
                    b_title = Some "template root"
                  ; b_children =
                      [ { default_block with
                          b_title = Some "date <% today %>" } ] } ] } ]
      ()
  in
  let today_page =
    Option.get
      (Db_test_util.find_journal_by_journal_day (db_of conn) today)
  in
  let template_root =
    Option.get
      (Db_test_util.find_block_by_content (db_of conn) "template root")
  in
  let target_block =
    Option.get
      (Db_test_util.find_block_by_content (db_of conn) "target block")
  in
  Db_tx.transact_pipeline_fn := Some Worker_pipeline.transact_pipeline;
  (try
     ignore
       (Outliner_op.apply_ops conn
          (Wire.List
             [ Wire.List
                 [ Wire.Keyword "apply-template"
                 ; Wire.List
                     [ Wire.Uuid (uuid_of template_root)
                     ; Wire.Uuid (uuid_of target_block)
                     ; Wire.Map [] ] ] ])
          (Wire.Map []));
     let expected_raw =
       "date " ^ Page_ref.to_page_ref (uuid_of today_page)
     in
     (match
        Db_test_util.find_block_by_content (db_of conn) expected_raw
      with
      | Some b ->
          check "apply-template-today inserted exists" true;
          check "apply-template-today raw-title"
            (raw_block_title (db_of conn) (Some b) = Some expected_raw);
          check "apply-template-today resolved title"
            (ent_title b
             = Some
                 ("date "
                  ^ Page_ref.to_page_ref
                      (Option.get (ent_title today_page))));
          check "apply-template-today refs"
            (List.map uuid_of (Ldb.ref_ents b "block/refs")
             = [ uuid_of today_page ])
      | None ->
          check "apply-template-today inserted exists" false;
          check "apply-template-today raw-title" false;
          check "apply-template-today resolved title" false;
          check "apply-template-today refs" false)
   with e ->
     Db_tx.transact_pipeline_fn := Some (fun r -> r);
     raise e);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)

(* ---------- apply-template-tomorrow-dynamic-variable-creates-missing-journal-ref-test
   Same :template-blocks derivation note as the today variant. ---------- *)
let test_apply_template_tomorrow_dynamic_variable_creates_missing_journal_ref_test
    () =
  let today = ms_to_journal_day (Date_time_util.time_ms ()) in
  let tomorrow =
    ms_to_journal_day (Int64.add (Date_time_util.time_ms ()) 86_400_000L)
  in
  let journal_title_format = "yyyy-MM-dd" in
  let expected_tomorrow_title =
    Ldb.journal_title_of_day tomorrow journal_title_format
  in
  let expected_tomorrow_name = Ldb.page_name_sanity_lc expected_tomorrow_title in
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some today }
            ; blocks = [ { default_block with b_title = Some "target block" } ] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Templates" }
            ; blocks =
                [ { default_block with
                    b_title = Some "template root"
                  ; b_children =
                      [ { default_block with
                          b_title = Some "date <% tomorrow %>" } ] } ] } ]
      ()
  in
  let template_root =
    Option.get
      (Db_test_util.find_block_by_content (db_of conn) "template root")
  in
  let target_block =
    Option.get
      (Db_test_util.find_block_by_content (db_of conn) "target block")
  in
  Db_tx.transact_pipeline_fn := Some (fun r -> Worker_pipeline.transact_pipeline r);
  (try
     ignore
       (transact conn
          [ Add
              ( Ident "logseq.class/Journal"
              , "logseq.property.journal/title-format"
              , String journal_title_format ) ]);
     check "apply-template-tomorrow journal absent"
       (Db_test_util.find_journal_by_journal_day (db_of conn) tomorrow
        = None);
     ignore
       (Outliner_op.apply_ops conn
          (Wire.List
             [ Wire.List
                 [ Wire.Keyword "apply-template"
                 ; Wire.List
                     [ Wire.Uuid (uuid_of template_root)
                     ; Wire.Uuid (uuid_of target_block)
                     ; Wire.Map [] ] ] ])
          (Wire.Map []));
     (match
        Db_test_util.find_journal_by_journal_day (db_of conn) tomorrow
      with
      | Some tomorrow_page ->
          check "apply-template-tomorrow journal title"
            (ent_title tomorrow_page = Some expected_tomorrow_title);
          check "apply-template-tomorrow journal name"
            (Ldb.string_value tomorrow_page "block/name"
             = Some expected_tomorrow_name);
          let expected_raw =
            "date " ^ Page_ref.to_page_ref (uuid_of tomorrow_page)
          in
          (match
             Db_test_util.find_block_by_content (db_of conn) expected_raw
           with
           | Some b ->
               check "apply-template-tomorrow inserted exists" true;
               check "apply-template-tomorrow raw-title"
                 (raw_block_title (db_of conn) (Some b) = Some expected_raw);
               check "apply-template-tomorrow resolved title"
                 (ent_title b
                  = Some
                      ("date "
                       ^ Page_ref.to_page_ref
                           (Option.get (ent_title tomorrow_page))));
               check "apply-template-tomorrow refs"
                 (List.map uuid_of (Ldb.ref_ents b "block/refs")
                  = [ uuid_of tomorrow_page ])
           | None ->
               check "apply-template-tomorrow inserted exists" false;
               check "apply-template-tomorrow raw-title" false;
               check "apply-template-tomorrow resolved title" false;
               check "apply-template-tomorrow refs" false)
      | None -> check "apply-template-tomorrow journal title" false)
   with e ->
     Db_tx.transact_pipeline_fn := Some (fun r -> r);
     raise e);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)

(* ---------- built-in-tag-must-not-convert-page-child-block-to-class-test ---- *)
let test_built_in_tag_must_not_convert_page_child_block_to_class_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [] } ]
      ()
  in
  let page1 = Option.get (Ldb.get_page (db_of conn) (String "page1")) in
  let now = Int64.to_int (Time.epoch_ms_to_int64 (Time.now ())) in
  let bad_block_uuid = Common_uuid.new_block_id () in
  let new_tag_uuid = Common_uuid.new_block_id () in
  Db_tx.transact_pipeline_fn := Some (fun r -> Worker_pipeline.transact_pipeline r);
  (try
     ignore
       (transact conn
          [ Entity
              { db_id = Some (Temp_id "bad-block")
              ; attrs =
                  [ "block/uuid", ov (Uuid bad_block_uuid)
                  ; "block/title", ov (String "charlie")
                  ; "block/created-at", ov (Int64 (Int64.of_int now))
                  ; "block/updated-at", ov (Int64 (Int64.of_int now))
                  ; "block/page", ref_ent_attr (Entity_id page1.id)
                  ; "block/parent", ref_ent_attr (Entity_id page1.id)
                  ; "block/order",
                    ov (String (Db_order.gen_key_from_max ()))
                  ; "block/tags",
                    Many_entities
                      [ { db_id = Some (Ident "logseq.class/Tag")
                        ; attrs = [] } ] ] } ]);
     (match
        entity (db_of conn) (Lookup_ref ("block/uuid", Uuid bad_block_uuid))
      with
      | Some block ->
          check "page-child block kept" true;
          check "page-child no ident" (Ldb.value block "db/ident" = None);
          check "page-child no extends"
            (Ldb.value block "logseq.property.class/extends" = None);
          check "page-child not a class" (not (Ldb.is_class block));
          check "page-child parent intact"
            (Ldb.ref_ids block "block/parent" = [ page1.id ]);
          check "page-child tags stripped"
            (Ldb.ref_ents block "block/tags" = [])
      | None -> check "page-child block kept" false);
     ignore
       (transact conn
          [ Entity
              { db_id = Some (Temp_id "new-tag")
              ; attrs =
                  [ "block/uuid", ov (Uuid new_tag_uuid)
                  ; "block/name", ov (String "standalone-tag")
                  ; "block/title", ov (String "standalone-tag")
                  ; "block/created-at", ov (Int64 (Int64.of_int now))
                  ; "block/updated-at", ov (Int64 (Int64.of_int now))
                  ; "block/tags",
                    Many_entities
                      [ { db_id = Some (Ident "logseq.class/Tag")
                        ; attrs = [] } ] ] } ]);
     (match
        entity (db_of conn) (Lookup_ref ("block/uuid", Uuid new_tag_uuid))
      with
      | Some tag_page ->
          check "standalone is a class" (Ldb.is_class tag_page);
          (match Ldb.ident_of tag_page with
           | Some ident ->
               check "standalone ident present" true;
               check "standalone ident ns user.class"
                 (String.length ident > 11
                  && String.sub ident 0 11 = "user.class/")
           | None -> check "standalone ident present" false);
          check "standalone extends Root"
            (List.map
               (fun (e : entity) -> Ldb.ident_of e)
               (Ldb.ref_ents tag_page "logseq.property.class/extends")
             = [ Some "logseq.class/Root" ])
      | None -> check "standalone is a class" false)
   with e ->
     Db_tx.transact_pipeline_fn := Some (fun r -> r);
     raise e);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)

let test_automatic_templates ~templates ~batches ~hidden =
  let targets = List.concat batches in
  let block title children =
    Db_test_util.{ default_block with b_title = Some title; b_children = children }
  in
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "Destination" }
            ; blocks = List.map (fun title -> block title []) targets }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Templates" }
            ; blocks =
                [ block "Folder"
                    [ block "Second" [block "Summary" []]
                    ; block "First" [block "Notes" [block "For <% current page %>" []]] ] ] } ]
      ~classes:["Entry", Db_test_util.default_class] ()
  in
  let find title = Option.get (Db_test_util.find_block_by_content (db_of conn) title) in
  let page title = Option.get (Ldb.get_page (db_of conn) (String title)) in
  let tag = Ref_to (Entity_id (page "Entry").id) in
  let setup =
    List.mapi (fun i title ->
        let root = find title in
        [ add root.id "logseq.property/template-applied-to" tag
        ; add root.id "block/created-at" (Int64 (Int64.of_int (i + 1))) ]) templates
    |> List.concat
  in
  let setup =
    match hidden with
    | None -> setup
    | Some (attr, value) -> add (find "Folder").id attr value :: setup
  in
  ignore (transact conn setup);
  with_transact_pipeline (fun () ->
    List.iter (fun batch ->
      ignore (transact conn (List.map (fun title -> add (find title).id "block/tags" tag) batch)))
      batches);
  check "only the original templates remain assigned to the tag"
    (List.length (Ldb.ref_ids (page "Entry") "logseq.property/_template-applied-to")
     = List.length templates);
  List.iter (fun title ->
    let copies = Ldb.get_children (find title) in
    if Option.is_some hidden then check "excluded template has no copies" (copies = [])
    else begin
      let source copy = Option.bind (Ldb.ref_ent copy "logseq.property/used-template") ent_title in
      check "copies follow template creation order"
        (List.map source copies = List.map Option.some templates);
      check "each sibling has its own order"
        (List.length (List.sort_uniq compare (List.map (fun b -> Ldb.string_value b "block/order") copies))
         = List.length templates);
      let nested = Ldb.get_children (List.hd copies) in
      check "nested copy references its destination"
        (match nested with
         | [child] -> Ldb.ref_ids child "block/refs" = [(page "Destination").id]
         | _ -> false)
    end) targets

(* ---------- tag-template-insertion-resolves-dynamic-variable-test ---- *)
let test_tag_template_insertion_resolves_dynamic_variable_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "Target Page" }
            ; blocks = [ { default_block with b_title = Some "target block" } ] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Templates" }
            ; blocks =
                [ { default_block with
                    b_title = Some "tag template root"
                  ; b_children =
                      [ { default_block with
                          b_title = Some "auto <% current page %>" } ] } ] } ]
      ~classes: [ "DiaryEntry", Db_test_util.default_class ]
      ()
  in
  let target_block =
    Option.get
      (Db_test_util.find_block_by_content (db_of conn) "target block")
  in
  let target_page =
    Option.get (Ldb.get_page (db_of conn) (String "Target Page"))
  in
  let template_root =
    Option.get
      (Db_test_util.find_block_by_content (db_of conn) "tag template root")
  in
  let diary_entry =
    Option.get (Ldb.get_page (db_of conn) (String "DiaryEntry"))
  in
  ignore
    (transact conn
       [ add template_root.id "logseq.property/template-applied-to"
            (Ref_to (Entity_id diary_entry.id)) ]);
  Db_tx.transact_pipeline_fn := Some (fun r -> Worker_pipeline.transact_pipeline r);
  (try
     ignore
       (transact conn
          [ add target_block.id "block/tags" (Ref_to (Entity_id diary_entry.id)) ]);
     let expected_raw =
       "auto " ^ Page_ref.to_page_ref (uuid_of target_page)
     in
     let inserted_block =
       Db_test_util.find_block_by_content (db_of conn) expected_raw
     in
     (match inserted_block with
      | Some b ->
          check "tag-template inserted exists" true;
          check "tag-template raw-title"
            (raw_block_title (db_of conn) inserted_block = Some expected_raw);
          check "tag-template resolved title"
            (ent_title b = Some "auto [[Target Page]]");
          check "tag-template refs"
            (List.map uuid_of (Ldb.ref_ents b "block/refs")
             = [ uuid_of target_page ])
      | None ->
          check "tag-template inserted exists" false;
          check "tag-template raw-title" false;
          check "tag-template resolved title" false;
          check "tag-template refs" false)
   with e ->
     Db_tx.transact_pipeline_fn := Some (fun r -> r);
     raise e);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)

(* ---------- tag-template-insertion-creates-missing-journal-ref-test ---- *)
let test_tag_template_insertion_creates_missing_journal_ref_test () =
  let today = ms_to_journal_day (Date_time_util.time_ms ()) in
  let tomorrow =
    ms_to_journal_day (Int64.add (Date_time_util.time_ms ()) 86_400_000L)
  in
  let journal_title_format = "yyyy-MM-dd" in
  let expected_tomorrow_title =
    Ldb.journal_title_of_day tomorrow journal_title_format
  in
  let expected_tomorrow_name = Ldb.page_name_sanity_lc expected_tomorrow_title in
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some today }
            ; blocks = [ { default_block with b_title = Some "target block" } ] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Templates" }
            ; blocks =
                [ { default_block with
                    b_title = Some "tag template root"
                  ; b_children =
                      [ { default_block with
                          b_title = Some "auto <% tomorrow %>" } ] } ] } ]
      ~classes: [ "DiaryEntry", Db_test_util.default_class ]
      ()
  in
  let target_block =
    Option.get
      (Db_test_util.find_block_by_content (db_of conn) "target block")
  in
  let template_root =
    Option.get
      (Db_test_util.find_block_by_content (db_of conn) "tag template root")
  in
  let diary_entry =
    Option.get (Ldb.get_page (db_of conn) (String "DiaryEntry"))
  in
  ignore
    (transact conn
       [ Add (Ident "logseq.class/Journal",
              "logseq.property.journal/title-format",
              String journal_title_format)
       ; add template_root.id "logseq.property/template-applied-to"
            (Ref_to (Entity_id diary_entry.id)) ]);
  Db_tx.transact_pipeline_fn := Some (fun r -> Worker_pipeline.transact_pipeline r);
  (try
     check "tomorrow journal absent"
       (Db_test_util.find_journal_by_journal_day (db_of conn) tomorrow
        = None);
     ignore
       (transact conn
          [ add target_block.id "block/tags" (Ref_to (Entity_id diary_entry.id)) ]);
     (match
        Db_test_util.find_journal_by_journal_day (db_of conn) tomorrow
      with
      | Some tomorrow_page ->
          check "tomorrow journal title"
            (ent_title tomorrow_page = Some expected_tomorrow_title);
          check "tomorrow journal name"
            (Ldb.string_value tomorrow_page "block/name"
             = Some expected_tomorrow_name);
          let expected_raw =
            "auto " ^ Page_ref.to_page_ref (uuid_of tomorrow_page)
          in
          (match
             Db_test_util.find_block_by_content (db_of conn) expected_raw
           with
           | Some b ->
               check "tag-template journal inserted exists" true;
               check "tag-template journal raw-title"
                 (raw_block_title (db_of conn) (Some b) = Some expected_raw);
               check "tag-template journal resolved title"
                 (ent_title b
                  = Some
                      ("auto "
                       ^ Page_ref.to_page_ref
                           (Option.get (ent_title tomorrow_page))));
               check "tag-template journal refs"
                 (List.map uuid_of (Ldb.ref_ents b "block/refs")
                  = [ uuid_of tomorrow_page ])
           | None ->
               check "tag-template journal inserted exists" false;
               check "tag-template journal raw-title" false;
               check "tag-template journal resolved title" false;
               check "tag-template journal refs" false)
      | None -> check "tomorrow journal title" false)
   with e ->
     Db_tx.transact_pipeline_fn := Some (fun r -> r);
     raise e);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)

(* ---------- tag-template-journal-ref-survives-cli-upsert-property-history-tx-test
   cljs uses outliner-op/apply-ops! with :insert-blocks + :batch-set-property;
   OCaml runs the same three txs: insert-blocks, status property, tags. ---- *)
let test_tag_template_journal_ref_survives_cli_upsert_property_history_tx_test () =
  let today = ms_to_journal_day (Date_time_util.time_ms ()) in
  let tomorrow =
    ms_to_journal_day (Int64.add (Date_time_util.time_ms ()) 86_400_000L)
  in
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some today }
            ; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Templates" }
            ; blocks =
                [ { default_block with
                    b_title = Some "tag template root"
                  ; b_children =
                      [ { default_block with
                          b_title = Some "auto <% tomorrow %>" } ] } ] } ]
      ~classes: [ "DiaryEntry", Db_test_util.default_class ]
      ()
  in
  let today_page =
    Option.get
      (Db_test_util.find_journal_by_journal_day (db_of conn) today)
  in
  let target_block_uuid = Common_uuid.new_block_id () in
  let template_root =
    Option.get
      (Db_test_util.find_block_by_content (db_of conn) "tag template root")
  in
  let diary_entry =
    Option.get (Ldb.get_page (db_of conn) (String "DiaryEntry"))
  in
  ignore
    (transact conn
       [ add template_root.id "logseq.property/template-applied-to"
            (Ref_to (Entity_id diary_entry.id)) ]);
  Db_tx.transact_pipeline_fn := Some (fun r -> Worker_pipeline.transact_pipeline r);
  (try
     let tx_result, _ =
       Outliner_core.insert_blocks (db_of conn)
            [ [ "block/uuid", Uuid target_block_uuid
              ; "block/title", String "target block" ] ]
            (Block_map.of_entity today_page)
            { Outliner_core.default_insert_opts with
              keep_uuid = true
            ; bottom = true
            ; outliner_op = Some "insert-blocks" }
        in
        ignore
          (transact ~tx_meta:[ "outliner-op", Keyword "insert-blocks" ]
             conn tx_result.tx_data);
     (* cljs :batch-set-property status done *)
     (match
        entity (db_of conn) (Lookup_ref ("block/uuid", Uuid target_block_uuid))
      with
      | Some target_block ->
          ignore
            (transact conn
               [ add target_block.id "logseq.property/status"
                    (Ref_to (Ident "logseq.property/status.done")) ]);
          ignore
            (transact conn
               [ add target_block.id "block/tags"
                    (Ref_to (Entity_id diary_entry.id)) ]);
          (match
             Db_test_util.find_block_by_content (db_of conn) "target block"
           with
           | Some target ->
               let history =
                 Ldb.ref_ents target "logseq.property.history/_block"
               in
               check "cli-upsert property history recorded"
                 (List.length history = 1)
           | None -> check "cli-upsert property history recorded" false);
          (match
             Db_test_util.find_journal_by_journal_day (db_of conn) tomorrow
           with
           | Some tomorrow_page ->
               let expected_raw =
                 "auto " ^ Page_ref.to_page_ref (uuid_of tomorrow_page)
               in
               (match
                  Db_test_util.find_block_by_content (db_of conn) expected_raw
                with
                | Some b ->
                    check "cli-upsert template refs"
                      (List.map uuid_of (Ldb.ref_ents b "block/refs")
                       = [ uuid_of tomorrow_page ])
                | None -> check "cli-upsert template refs" false)
           | None -> check "cli-upsert template refs" false)
      | None -> check "cli-upsert property history recorded" false)
   with e ->
     Db_tx.transact_pipeline_fn := Some (fun r -> r);
     raise e);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)

(* ---------- import-tx-skips-property-history-recording-test ---- *)
let test_import_tx_skips_property_history_recording_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [ { default_block with b_title = Some "task block" } ] } ]
      ()
  in
  let block =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "task block")
  in
  let history_count () =
    List.length
      (List.of_seq
         (datoms (db_of conn) Avet ~a:"logseq.property.history/property" ()))
  in
  Db_tx.transact_pipeline_fn := Some (fun r -> Worker_pipeline.transact_pipeline r);
  (try
     let before = history_count () in
     ignore
       (transact conn
          [ add block.id "logseq.property/status"
               (Ref_to (Ident "logseq.property/status.todo")) ]);
     check "import-tx baseline history"
       (history_count () = before + 1);
     let before = history_count () in
     ignore
       (transact
          ~tx_meta:[ "logseq.db.sqlite.export/imported-data?", Bool true ]
          conn
          [ add block.id "logseq.property/status"
               (Ref_to (Ident "logseq.property/status.doing")) ]);
     check "import-tx skips history" (history_count () = before)
   with e ->
     Db_tx.transact_pipeline_fn := Some (fun r -> r);
     raise e);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)

(* ---------- empty-tag-template-on-asset-allows-asset-create-test ---- *)
let test_empty_tag_template_on_asset_allows_asset_create_test () =
  let mk_conn template_children =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "Home" }
            ; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Templates" }
            ; blocks =
                [ { default_block with
                    b_title = Some "asset template"
                  ; b_tags = [ "logseq.class/Template" ]
                  ; b_children = template_children } ] } ]
      ()
  in
  let run_asset_insert label template_children =
    let conn = mk_conn template_children in
    let home = Option.get (Ldb.get_page (db_of conn) (String "Home")) in
    let template_root =
      Option.get
        (Db_test_util.find_block_by_content (db_of conn) "asset template")
    in
    let asset_class =
      match entity (db_of conn) (Ident "logseq.class/Asset") with
      | Some e -> e
      | None -> failwith "Asset class missing"
    in
    let asset_uuid = Common_uuid.new_block_id () in
    ignore
      (transact conn
         [ add template_root.id "logseq.property/template-applied-to"
              (Ref_to (Entity_id asset_class.id)) ]);
    Db_tx.transact_pipeline_fn :=
      Some (fun r -> Worker_pipeline.transact_pipeline r);
    (try
       let tx_result, _ =
         Outliner_core.insert_blocks (db_of conn)
              [ [ "block/uuid", Uuid asset_uuid
                ; "block/title", String "ableton"
                ; "block/tags", Vector [ Keyword "logseq.class/Asset" ]
                ; "logseq.property.asset/type", String "png"
                ; "logseq.property.asset/size", Int64 10L
                ; "logseq.property.asset/checksum", String "abc123" ] ]
              (Block_map.of_entity home)
              { Outliner_core.default_insert_opts with
                keep_uuid = true
              ; bottom = true
              ; outliner_op = Some "insert-blocks" }
          in
          ignore
            (transact ~tx_meta:[ "outliner-op", Keyword "insert-blocks" ]
               conn tx_result.tx_data);
       (match
          entity (db_of conn) (Lookup_ref ("block/uuid", Uuid asset_uuid))
        with
        | Some asset ->
            check (label ^ ": asset stored") true;
            check (label ^ ": asset title")
              (ent_title asset = Some "ableton");
            check (label ^ ": asset type")
              (Ldb.string_value asset "logseq.property.asset/type"
               = Some "png");
            check (label ^ ": asset tag")
              (List.exists
                 (fun (e : entity) ->
                    Ldb.ident_of e
                    = Some "logseq.class/Asset")
                 (Ldb.ref_ents asset "block/tags"));
            let children = Ldb.ref_ents asset "block/_parent" in
            if template_children = [] then begin
              check (label ^ ": no used-template child")
                (not
                   (List.exists
                      (fun (c : entity) ->
                        Ldb.value c "logseq.property/used-template" <> None)
                      children));
              check (label ^ ": no nil-title child")
                (List.for_all
                   (fun (c : entity) -> ent_title c <> None)
                   children)
            end else begin
              (match
                 List.find_opt
                   (fun (c : entity) -> ent_title c = Some "caption")
                   children
               with
               | Some inserted ->
                   check (label ^ ": template child inserted")
                     (match
                        Ldb.ref_ent inserted
                          "logseq.property/used-template"
                      with
                      | Some t -> t.id = template_root.id
                      | None -> false)
               | None -> check (label ^ ": template child inserted" )
                         false)
            end
        | None -> check (label ^ ": asset stored") false)
     with e ->
       Db_tx.transact_pipeline_fn := Some (fun r -> r);
       raise e);
    Db_tx.transact_pipeline_fn := Some (fun r -> r)
  in
  run_asset_insert "empty-tag-template-on-asset" [];
  run_asset_insert "asset-template-with-children"
    [ Db_test_util.{ default_block with b_title = Some "caption" } ]

(* ---------- journal-tag-template-applied-on-repeating-task-reschedule-test
   cljs pins t/now to 2026-09-20 12:00; OCaml uses the real clock, so the
   expected next day is computed as today + recur-frequency (6 days). ---- *)
let test_journal_tag_template_applied_on_repeating_task_reschedule_test () =
  let scheduled_ms = Date_time_util.time_ms () in
  let expected_next_day =
    ms_to_journal_day (Int64.add scheduled_ms (Int64.of_int (6 * 86_400_000)))
  in
  (* cljs sets the repeated-task props via :build/properties; the OCaml
     equivalent sets them with plain txs below (same datoms). *)
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "Inbox" }
            ; blocks =
                [ { default_block with
                    b_title = Some "repeating task"
                  ; b_tags = [ "logseq.class/Task" ] } ] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Templates" }
            ; blocks =
                [ { default_block with
                    b_title = Some "journal template"
                  ; b_tags = [ "logseq.class/Template" ]
                  ; b_children =
                      [ { default_block with
                          b_title = Some "journal template body"
                        ; b_tags = [ "logseq.class/Template" ]
                        ; b_children = [{ default_block with b_title = Some "shared leaf" }] } ] } ] } ]
      ()
  in
  let task =
    Option.get
      (Db_test_util.find_block_by_content (db_of conn) "repeating task")
  in
  let template_root =
    Option.get
      (Db_test_util.find_block_by_content (db_of conn) "journal template")
  in
  let inner = List.hd (Ldb.get_children template_root) in
  let leaf = List.hd (Ldb.get_children inner) in
  let journal_class =
    match entity (db_of conn) (Ident "logseq.class/Journal") with
    | Some e -> e
    | None -> failwith "Journal class missing"
  in
  let now_i = Int64.to_int scheduled_ms in
  let recur_uuid = Common_uuid.new_block_id () in
  ignore
    (Datascript.transact_conn conn
       [ Datascript.Entity
           { db_id = Some (Datascript.Temp_id "recur-freq")
           ; attrs =
               [ "block/uuid", One_value (Uuid recur_uuid)
               ; "block/page", One_value (Ref_to (Entity_id task.id))
               ; "block/parent", One_value (Ref_to (Entity_id task.id))
               ; "block/order", One_value (String "a1")
               ; "block/created-at", One_value (Int64 (Int64.of_int now_i))
               ; "block/updated-at", One_value (Int64 (Int64.of_int now_i))
               ; "logseq.property/created-from-property",
                 One_value (Ref_to (Ident "logseq.property.repeat/recur-frequency"))
               ; "logseq.property/value", One_value (Int64 6L) ] }
       ; ent_op task.id
           [ "logseq.property/status",
             ref_ent_attr (Ident "logseq.property/status.todo")
           ; "logseq.property/scheduled", ov (Int64 (Int64.of_int now_i))
           ; "logseq.property.repeat/repeated?", ov (Bool true)
           ; "logseq.property.repeat/recur-frequency",
             ref_ent_attr (Temp_id "recur-freq")
           ; "logseq.property.repeat/recur-unit",
             ref_ent_attr
               (Ident "logseq.property.repeat/recur-unit.day") ]
       ; add task.id "logseq.property.repeat/repeat-type"
            (Ref_to (Ident "logseq.property.repeat/repeat-type.double-plus"))
       ; add inner.id "logseq.property/template-applied-to"
            (Ref_to (Entity_id journal_class.id))
       ; add template_root.id "logseq.property/template-applied-to"
            (Ref_to (Entity_id journal_class.id)) ]);
  Db_tx.transact_pipeline_fn := Some (fun r -> Worker_pipeline.transact_pipeline r);
  (try
     check "reschedule next journal absent"
       (Db_test_util.find_journal_by_journal_day (db_of conn)
          expected_next_day
        = None);
     ignore
       (transact conn
          [ add task.id "logseq.property/status"
               (Ref_to (Ident "logseq.property/status.done")) ]);
     (match
        Db_test_util.find_journal_by_journal_day (db_of conn)
          expected_next_day
      with
      | Some next_journal ->
          check "reschedule journal created" true;
          check "reschedule journal tagged"
            (List.exists
               (fun (e : entity) ->
                  Ldb.ident_of e
                  = Some "logseq.class/Journal")
               (Ldb.ref_ents next_journal "block/tags"));
          (match
             List.find_opt
               (fun (c : entity) ->
                  ent_title c = Some "journal template body")
               (Ldb.ref_ents next_journal "block/_parent")
           with
           | Some inserted ->
               let journal_uuid = uuid_of next_journal in
               check "journal copy has a deterministic UUID"
                 (uuid_of inserted = Common_uuid.gen_journal_template_block journal_uuid (uuid_of inner));
               let direct = List.find (fun b -> ent_title b = Some "shared leaf")
                   (Ldb.get_children next_journal) in
               let nested = List.hd (Ldb.get_children inserted) in
               let copy_id copy =
                 Common_uuid.gen_journal_template_block ~copy journal_uuid (uuid_of leaf) in
               check "nested journal templates have independent deterministic copies"
                 (uuid_of direct <> uuid_of nested &&
                  List.sort String.compare [uuid_of direct; uuid_of nested] =
                  List.sort String.compare [copy_id 0; copy_id 1]);
               check "reschedule template child used-template"
                 (match
                    Ldb.ref_ent inserted "logseq.property/used-template"
                  with
                  | Some t -> t.id = template_root.id
                  | None -> false)
           | None ->
               check "reschedule template child used-template" false)
      | None -> check "reschedule journal created" false)
   with e ->
     Db_tx.transact_pipeline_fn := Some (fun r -> r);
     raise e);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)

(* ---------- interleaved-graphs-reuse-their-own-reference-attrs-test
   cljs counts d/datoms scans via with-redefs; no OCaml equivalent — the
   observable cache-correctness outcome is asserted. ---- *)
let test_interleaved_graphs_reuse_their_own_reference_attrs_test () =
  let conns =
    List.map
      (fun title ->
        Db_test_util.create_pipeline_conn_with_blocks
          ~pages_and_blocks:
            [ Db_test_util.
                { page = { default_page with pg_title = Some title }
                ; blocks = [ { default_block with b_title = Some "block" } ] } ]
          ())
      [ "first graph"; "second graph" ]
  in
  let ids =
    List.map
      (fun conn ->
        (Option.get
           (Db_test_util.find_block_by_content (db_of conn) "block")).id)
      conns
  in
  Db_tx.transact_pipeline_fn := Some (fun r -> Worker_pipeline.transact_pipeline r);
  (try
     List.iter2
       (fun conn id ->
         ignore (transact conn [ add id "block/title" (String "warm cache") ]))
       conns ids;
     List.iter2
       (fun conn id ->
         ignore
           (transact conn
              [ add id "block/title" (String "after interleaving") ]);
         (match entity (db_of conn) (Entity_id id) with
          | Some e ->
              check "interleaved-graphs title"
                (ent_title e = Some "after interleaving")
          | None -> check "interleaved-graphs title" false))
       conns ids
   with e ->
     Db_tx.transact_pipeline_fn := Some (fun r -> r);
     raise e);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)

(* ---------- ordinary-transactions-reuse-cached-reference-attrs-test ---- *)
let test_ordinary_transactions_reuse_cached_reference_attrs_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [ { default_block with b_title = Some "block" } ] } ]
      ()
  in
  let block_id =
    (Option.get
       (Db_test_util.find_block_by_content (db_of conn) "block")).id
  in
  Db_tx.transact_pipeline_fn := Some (fun r -> Worker_pipeline.transact_pipeline r);
  (try
     ignore (transact conn [ add block_id "block/title" (String "one") ]);
     ignore (transact conn [ add block_id "block/title" (String "two") ]);
     (match entity (db_of conn) (Ident "logseq.property/publishing-public?") with
      | Some p ->
          ignore
            (transact conn
               [ add p.id "logseq.property/public?" (Bool false) ]);
          ignore (transact conn [ add block_id "block/title" (String "three") ]);
          (match entity (db_of conn) (Entity_id block_id) with
           | Some e ->
               check "ordinary-transactions title"
                 (ent_title e = Some "three")
           | None -> check "ordinary-transactions title" false)
      | None -> check "ordinary-transactions title" false)
   with e ->
     Db_tx.transact_pipeline_fn := Some (fun r -> r);
     raise e);
  Db_tx.transact_pipeline_fn := Some (fun r -> r)


(* ---------- sibling-reorder-keeps-parent-revision-test ---------- *)
let test_sibling_reorder_keeps_parent_revision_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks =
                [ { default_block with
                    b_title = Some "ancestor"
                  ; b_children =
                      [ { default_block with
                          b_title = Some "parent"
                        ; b_children =
                            [ { default_block with b_title = Some "first" }
                            ; { default_block with b_title = Some "second" } ] }
                      ] } ] } ]
      ()
  in
  let db_before = db_of conn in
  let ancestor =
    Option.get (Db_test_util.find_block_by_content db_before "ancestor")
  in
  let parent =
    Option.get (Db_test_util.find_block_by_content db_before "parent")
  in
  let second_block =
    Option.get (Db_test_util.find_block_by_content db_before "second")
  in
  let page = Option.get (ref_ent_of second_block "block/page") in
  with_transact_pipeline (fun () ->
      move_blocks_up_down_bang conn [ second_block ] true ());
  check "reordering children does not revise their direct parent"
    (revision db_before parent = revision (db_of conn) parent);
  check "reordering does not revise ancestor"
    (revision db_before ancestor = revision (db_of conn) ancestor);
  check "reordering does not revise page"
    (revision db_before page = revision (db_of conn) page)

(* ---------- nested-move-keeps-old-and-new-parent-revisions-test ---------- *)
let test_nested_move_keeps_old_and_new_parent_revisions_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks =
                [ { default_block with
                    b_title = Some "ancestor"
                  ; b_children =
                      [ { default_block with
                          b_title = Some "old parent"
                        ; b_children =
                            [ { default_block with b_title = Some "moved" } ] }
                      ; { default_block with
                          b_title = Some "new parent"
                        ; b_children =
                            [ { default_block with b_title = Some "existing" }
                            ] } ] } ] } ]
      ()
  in
  let db_before = db_of conn in
  let ancestor =
    Option.get (Db_test_util.find_block_by_content db_before "ancestor")
  in
  let old_parent =
    Option.get (Db_test_util.find_block_by_content db_before "old parent")
  in
  let new_parent =
    Option.get (Db_test_util.find_block_by_content db_before "new parent")
  in
  let moved =
    Option.get (Db_test_util.find_block_by_content db_before "moved")
  in
  let page = Option.get (ref_ent_of moved "block/page") in
  with_transact_pipeline (fun () -> move_blocks_bang conn [ moved ] new_parent ());
  check "removing a child does not revise its old direct parent"
    (revision db_before old_parent = revision (db_of conn) old_parent);
  check "adding a child does not revise its new direct parent"
    (revision db_before new_parent = revision (db_of conn) new_parent);
  check "moving does not revise ancestor"
    (revision db_before ancestor = revision (db_of conn) ancestor);
  check "moving does not revise page"
    (revision db_before page = revision (db_of conn) page)

(* ---------- nested-delete-keeps-surviving-parent-revision-test ---------- *)
let test_nested_delete_keeps_surviving_parent_revision_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks =
                [ { default_block with
                    b_title = Some "ancestor"
                  ; b_children =
                      [ { default_block with
                          b_title = Some "parent"
                        ; b_children =
                            [ { default_block with b_title = Some "deleted" } ] }
                      ] } ] } ]
      ()
  in
  let db_before = db_of conn in
  let ancestor =
    Option.get (Db_test_util.find_block_by_content db_before "ancestor")
  in
  let parent =
    Option.get (Db_test_util.find_block_by_content db_before "parent")
  in
  let deleted =
    Option.get (Db_test_util.find_block_by_content db_before "deleted")
  in
  let page = Option.get (ref_ent_of deleted "block/page") in
  with_transact_pipeline (fun () -> delete_blocks_bang conn [ deleted ] ());
  check "deleted block is gone"
    (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid (uuid_of deleted)))
    = None);
  check "deleting a child does not revise its surviving direct parent"
    (revision db_before parent = revision (db_of conn) parent);
  check "deleting does not revise ancestor"
    (revision db_before ancestor = revision (db_of conn) ancestor);
  check "deleting does not revise page"
    (revision db_before page = revision (db_of conn) page)

(* ---------- save-block-resolves-page-refs-in-worker-test ---------- *)
let test_save_block_resolves_page_refs_in_worker_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks =
                [ { default_block with b_title = Some "first" }
                ; { default_block with b_title = Some "second" } ] } ]
      ()
  in
  let db0 = db_of conn in
  let first_block =
    Option.get (Db_test_util.find_block_by_content db0 "first")
  in
  let second_block =
    Option.get (Db_test_util.find_block_by_content db0 "second")
  in
  let first_page_uuid = Common_uuid.new_block_id () in
  let second_page_uuid = Common_uuid.new_block_id () in
  let tag_uuid = Common_uuid.new_block_id () in
  let tag_ref_uuid = Common_uuid.new_block_id () in
  let journal_uuid = Common_uuid.new_block_id () in
  (* cljs (gp-block/page-name->map "foo" @conn true
     date-time-util/default-journal-title-formatter
     {:page-uuid u :skip-existing-page-check? true}) *)
  let page_ref_map (page_uuid : string) : value =
    match
      Gp_block.page_name_to_map "foo" (db_of conn) true
        (Some Date_time_util.default_journal_title_formatter)
        ~opts:
          { Gp_block.default_page_map_opts with
            page_uuid = Some page_uuid
          ; skip_existing_page_check = true }
        ()
    with
    | Some bm -> bm_as_value bm
    | None -> failwith "page-name->map returned nil"
  in
  with_transact_pipeline (fun () ->
      save_block_bang conn
        [ "db/id", Int64 (Int64.of_int first_block.id)
        ; "block/uuid", Uuid (uuid_of first_block)
        ; "block/title", String (Page_ref.to_page_ref first_page_uuid)
        ; "block/refs", Vector [ page_ref_map first_page_uuid ] ]
        ();
      let page =
        match Ldb.get_page (db_of conn) (String "foo") with
        | Some p -> p
        | None -> failwith "page foo missing"
      in
      check "page foo tagged Page class"
        (match Ldb.ref_ents page "block/tags" with
         | [ t ] -> Ldb.ident_of t = Some "logseq.class/Page"
         | _ -> false);
      save_block_bang conn
        [ "db/id", Int64 (Int64.of_int second_block.id)
        ; "block/uuid", Uuid (uuid_of second_block)
        ; "block/title", String (Page_ref.to_page_ref second_page_uuid)
        ; "block/refs", Vector [ page_ref_map second_page_uuid ] ]
        ();
      let second_block' =
        Option.get (entity (db_of conn) (Entity_id second_block.id))
      in
      check "second block ref resolves to the same foo page"
        (match Ldb.ref_ents second_block' "block/refs" with
         | r :: _ -> uuid_of r = uuid_of page
         | [] -> false);
      check "single :block/name foo datom"
        (List.length
           (List.of_seq
              (datoms (db_of conn) Avet ~a:"block/name" ~v:(String "foo") ()))
        = 1);
      (* cljs `(:block/title e)` goes through entity-plus lookup-kv-then-entity,
         which computes the display title via id-ref->title-ref over the raw
         title + :block/refs. The port keeps entity attr reads raw, so apply the
         same computation explicitly. *)
      let raw_title =
        Option.value ~default:"" (Ldb.string_value second_block' "block/title")
      in
      let display_title =
        Db_content.id_ref_to_title_ref raw_title
          (Ldb.ref_ents second_block' "block/refs")
      in
      check "second block title rewritten to [[foo]]" (display_title = "[[foo]]");
      (* tag-refs: a tag map also resolves to a class *)
      save_block_bang conn
        [ "db/id", Int64 (Int64.of_int second_block.id)
        ; "block/uuid", Uuid (uuid_of second_block)
        ; "block/title", String ("#" ^ Page_ref.to_page_ref tag_ref_uuid)
        ; ( "block/tags"
          , Vector
              [ bm_as_value
                  [ "block/uuid", Uuid tag_uuid
                  ; "block/title", String "tag"
                  ; "block/name", String "tag"
                  ; "block/type", String "page" ] ] )
        ; ( "block/refs"
          , Vector
              [ bm_as_value
                  [ "block/uuid", Uuid tag_ref_uuid
                  ; "block/title", String "tag"
                  ; "block/name", String "tag"
                  ; "block/type", String "page" ] ] ) ]
        ();
      let second_block'' =
        Option.get (entity (db_of conn) (Entity_id second_block.id))
      in
      let tag =
        match Ldb.ref_ents second_block'' "block/tags" with
        | t :: _ -> t
        | [] -> failwith "tag missing on second block"
      in
      check "tag is a class" (Ldb.is_class tag);
      check "tag is also a block ref"
        (List.exists
           (fun (r : entity) -> uuid_of r = uuid_of tag)
           (Ldb.ref_ents second_block'' "block/refs"));
      (* cljs (empty? (:errors (validate-db conn :fix false))) *)
      let vres = Worker_db_validate.validate_db conn ~fix:false in
      check "validate-db reports no errors"
        (match vres with
         | Wire.Map kvs -> (
             match List.assoc_opt (Wire.Keyword "errors") kvs with
             | Some (Wire.Array []) | Some (Wire.List []) | Some Wire.Nil ->
                 true
             | None -> true
             | _ -> false)
         | _ -> false);
      (* journal page refs get the Journal class *)
      let now = Date_time_util.time_ms () in
      save_block_bang conn
        [ "db/id", Int64 (Int64.of_int second_block.id)
        ; "block/uuid", Uuid (uuid_of second_block)
        ; "block/title", String (Page_ref.to_page_ref journal_uuid)
        ; ( "block/refs"
          , Vector
              [ bm_as_value
                  [ "block/uuid", Uuid journal_uuid
                  ; "block/title", String "Jul 9th, 2026"
                  ; "block/name", String "jul 9th, 2026"
                  ; "block/journal-day", Int64 20260709L
                  ; "block/created-at", Instant now
                  ; "block/updated-at", Instant now
                  ; "block/type", String "journal" ] ] ) ]
        ();
      let journal =
        match Ldb.get_page (db_of conn) (String "jul 9th, 2026") with
        | Some j -> j
        | None -> failwith "journal page missing"
      in
      check "journal-day kept"
        (Ldb.value journal "block/journal-day" = Some (Int64 20260709L));
      check "journal tagged Journal class"
        (match Ldb.ref_ents journal "block/tags" with
         | [ t ] -> Ldb.ident_of t = Some "logseq.class/Journal"
         | _ -> false))

(* ---------- renderer-hook-uses-explicit-resource-affected-keys-test ---------- *)
let test_renderer_hook_uses_explicit_resource_affected_keys_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [ { default_block with b_title = Some "before" } ] } ]
      ()
  in
  let block =
    Option.get
      (Db_test_util.find_block_by_content (db_of conn) "before")
  in
  let block_uuid = uuid_of block in
  let tx_report =
    Db_tx.with_report ~tx_meta:[] (db_of conn)
      [ add block.id "block/title" (String "after") ]
  in
  let result = Worker_pipeline.invoke_hooks conn tx_report in
  let expected =
    key_strings
      [ Wire.Array [ Wire.Keyword "entity"; Wire.Uuid block_uuid ]
      ; Wire.Array [ Wire.Keyword "attr"; Wire.Keyword "block/title" ]
      ; Wire.Array
          [ Wire.Keyword "display-properties"; Wire.Uuid block_uuid ]
      ; Wire.Array
          [ Wire.Keyword "property-membership"
          ; Wire.Keyword "block/title" ] ]
  in
  check "affected keys"
    (key_strings result.Worker_pipeline.hooks_affected_keys = expected)

(* ---------- batch-import-edn-datom-format-with-shifted-builtin-eids-test ---------- *)
let test_batch_import_edn_datom_format_with_shifted_builtin_eids_test () =
  let source_conn = Datascript.create_conn ~schema:(Db_schema.schema ()) () in
  (* Shift subsequent built-in eids without leaving invalid datoms in the
     export. *)
  ignore
    (Datascript.transact_conn source_conn
       [ Datascript.Entity
           { db_id = Some (Entity_id 1)
           ; attrs =
               [ ( "block/uuid"
                 , One_value (Uuid (Common_uuid.new_block_id ())) ) ] }
       ]);
  ignore
    (Datascript.transact_conn source_conn
       [ Datascript.RetractEntity (Entity_id 1) ]);
  ignore
    (Datascript.transact_conn source_conn
       (Sqlite_create_graph.initial_tx_data
          ~db:(Datascript.db source_conn) ~config_content:"{}" ()));
  let export_edn =
    Sqlite_export.build_export (Datascript.db source_conn)
      (Map [ Keyword "export-type", Keyword "graph" ])
  in
  let source_purple_eid =
    match export_edn with
    | Map kvs -> (
        match List.assoc_opt (Keyword "datoms") kvs with
        | Some (Vector ds) | Some (List ds) ->
            List.find_map
              (fun d ->
                match d with
                | Vector
                    [ Int64 e
                    ; Keyword "db/ident"
                    ; Keyword "logseq.property/color.purple" ]
                | List
                    [ Int64 e
                    ; Keyword "db/ident"
                    ; Keyword "logseq.property/color.purple" ] ->
                    Some e
                | _ -> None)
              ds
        | _ -> None)
    | _ -> None
  in
  let conn = Sqlite_export.create_conn () in
  let dest_purple_eid =
    match
      entity (db_of conn) (Ident "logseq.property/color.purple")
    with
    | Some e -> Some e.id
    | None -> None
  in
  check "test relies on a datom-format export"
    (match export_edn with
     | Map kvs ->
         List.assoc_opt
           (Keyword "logseq.db.sqlite.export/graph-format") kvs
         = Some (Keyword "datoms")
     | _ -> false);
  check "test relies on shifted built-in eids between source and dest"
    (match source_purple_eid, dest_purple_eid with
     | Some s, Some d -> not (Int64.equal s (Int64.of_int d))
     | _ -> false);
  let result =
    with_transact_pipeline (fun () ->
        Outliner_op.apply_ops conn
          (Wire.List
             [ Wire.List
                 [ Wire.Keyword "batch-import-edn"
                 ; Wire.List
                     [ Ds_wire.transit_of_value export_edn
                     ; Wire.Map
                         [ ( Wire.Keyword "tx-meta"
                           , Wire.Map
                               [ Wire.Keyword "import-db?", Wire.Bool true ]
                           ) ] ] ] ])
          (Wire.Map []))
  in
  check "no error" (Cljs_map.get result "error" = None);
  check "color.purple ident preserved after datom import despite eid shift"
    (match
       entity (db_of conn) (Ident "logseq.property/color.purple")
     with
     | Some e -> Ldb.ident_of e = Some "logseq.property/color.purple"
     | None -> false)

(* ---------- batch-import-edn-invalid-datom-format-does-not-change-db-test ---------- *)
let test_batch_import_edn_invalid_datom_format_does_not_change_db_test () =
  let conn = Sqlite_export.create_conn () in
  let page_class_id =
    (Option.get
       (entity (db_of conn) (Ident "logseq.class/Page"))).id
  in
  let vec (xs : value list) = Vector xs in
  let invalid_export_edn =
    Map
      [ ( Keyword "logseq.db.sqlite.export/export-type"
        , Keyword "graph" )
      ; ( Keyword "logseq.db.sqlite.export/graph-format"
        , Keyword "datoms" )
      ; ( Keyword "datoms"
        , Vector
            [ vec [ Int64 1L; Keyword "block/title"; String "Orphan Page" ]
            ; vec [ Int64 1L; Keyword "block/name"; String "orphan page" ]
            ; vec
                [ Int64 1L
                ; Keyword "block/uuid"
                ; Uuid "33333333-3333-4333-8333-000000000001" ]
            ; vec [ Int64 1L; Keyword "block/tags"; Int64 2L ]
            ; vec [ Int64 2L; Keyword "block/title"; String "Page" ]
            ; vec [ Int64 2L; Keyword "block/name"; String "page" ]
            ; vec [ Int64 2L; Keyword "db/ident"; Keyword "logseq.class/Page" ]
            ; vec
                [ Int64 2L
                ; Keyword "block/uuid"
                ; Uuid "33333333-3333-4333-8333-000000000002" ] ] ) ]
  in
  let result =
    with_transact_pipeline (fun () ->
        Outliner_op.apply_ops conn
          (Wire.List
             [ Wire.List
                 [ Wire.Keyword "batch-import-edn"
                 ; Wire.List
                     [ Ds_wire.transit_of_value invalid_export_edn
                     ; Wire.Map
                         [ ( Wire.Keyword "tx-meta"
                           , Wire.Map
                               [ Wire.Keyword "import-db?", Wire.Bool true ]
                           ) ] ] ] ])
          (Wire.Map []))
  in
  check "error is a string"
    (match Cljs_map.get result "error" with
     | Some (Wire.String _) -> true
     | _ -> false);
  check "invalid datom import does not replace the existing graph"
    (match entity (db_of conn) (Ident "logseq.class/Page") with
     | Some e -> e.id = page_class_id
     | None -> false)

(* ---------- move-page-to-library-then-delete-clears-stale-namespace-test ---------- *)
let test_move_page_to_library_then_delete_clears_stale_namespace_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [ { default_block with b_title = Some "Block 2" } ] }
        ]
      ()
  in
  let library =
    match Ldb.get_library_page (db_of conn) with
    | Some l -> l
    | None -> failwith "Library page missing"
  in
  with_transact_pipeline (fun () ->
      let page1 =
        Option.get
          (Db_test_util.find_page_by_title (db_of conn) "page1")
      in
      (* Move page1 to the Library page (mod+shift+m "Move to") *)
      move_blocks_bang conn [ page1 ] library ();
      let page1' = Option.get (entity (db_of conn) (Entity_id page1.id)) in
      let block2 =
        Option.get
          (Db_test_util.find_block_by_content (db_of conn) "Block 2")
      in
      check "page is a namespace child of Library"
        (match ref_ent_of page1' "block/parent" with
         | Some p -> p.id = library.id
         | None -> false);
      check "child block's block/page still points to the page"
        (match ref_ent_of block2 "block/page" with
         | Some p -> p.id = page1'.id
         | None -> false);
      (* Delete page1 from the Library page: un-parents the page *)
      delete_blocks_bang conn [ page1' ] ();
      let page1'' = Option.get (entity (db_of conn) (Entity_id page1'.id)) in
      let block2' = Option.get (entity (db_of conn) (Entity_id block2.id)) in
      check "Library/page1 namespace is removed"
        (ref_ent_of page1'' "block/parent" = None);
      check "child block's block/page still points to its own page, not Library"
        (match ref_ent_of block2' "block/page" with
         | Some p -> p.id = page1''.id
         | None -> false);
      check "stale Library block/page is cleared"
        (match ref_ent_of block2' "block/page" with
         | Some p -> p.id <> library.id
         | None -> false))

(* ---------- move-page-under-page-registers-namespace-in-library-test ---------- *)
let test_move_page_under_page_registers_namespace_in_library_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "Parent" }; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Child" }; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Grandparent" }
            ; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Nested" }; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Leaf" }; blocks = [] }
        ]
      ()
  in
  let library =
    match Ldb.get_library_page (db_of conn) with
    | Some l -> l
    | None -> failwith "Library page missing"
  in
  with_transact_pipeline (fun () ->
      let parent =
        Option.get
          (Db_test_util.find_page_by_title (db_of conn) "Parent")
      in
      let child =
        Option.get
          (Db_test_util.find_page_by_title (db_of conn) "Child")
      in
      check "precondition: Parent has no parent"
        (ref_ent_of parent "block/parent" = None);
      (* Move Child under Parent (mod+shift+m "Move to") *)
      move_blocks_bang conn [ child ] parent ();
      let parent' = Option.get (entity (db_of conn) (Entity_id parent.id)) in
      let child' = Option.get (entity (db_of conn) (Entity_id child.id)) in
      check "Child is a namespace child of Parent"
        (match ref_ent_of child' "block/parent" with
         | Some p -> p.id = parent'.id
         | None -> false);
      check "Parent is registered in Library"
        (match ref_ent_of parent' "block/parent" with
         | Some p -> p.id = library.id
         | None -> false);
      check "Parent/Child namespace shows up in Library"
        (Entity_view.page_in_library (db_of conn)
           (Entity_view.of_entity child'));
      (* nested move registers the topmost parentless root *)
      let grandparent =
        Option.get
          (Db_test_util.find_page_by_title (db_of conn) "Grandparent")
      in
      let nested =
        Option.get
          (Db_test_util.find_page_by_title (db_of conn) "Nested")
      in
      let leaf =
        Option.get
          (Db_test_util.find_page_by_title (db_of conn) "Leaf")
      in
      (* Simulate a namespace created before this fix: Nested is under
         Grandparent, but Grandparent was never registered in Library. Raw
         d/transact! bypasses the pipeline like legacy data did. *)
      ignore
        (Datascript.transact_conn conn
           [ Datascript.Entity
               { db_id = Some (Entity_id nested.id)
               ; attrs =
                   [ ( "block/parent"
                     , One_entity
                         { db_id = Some (Entity_id grandparent.id)
                         ; attrs = [] } ) ] } ]);
      move_blocks_bang conn [ leaf ] nested ();
      let grandparent' =
        Option.get (entity (db_of conn) (Entity_id grandparent.id))
      in
      let leaf' = Option.get (entity (db_of conn) (Entity_id leaf.id)) in
      check "topmost parentless page ancestor is registered in Library"
        (match ref_ent_of grandparent' "block/parent" with
         | Some p -> p.id = library.id
         | None -> false);
      check "Grandparent/Nested/Leaf shows up in Library"
        (Entity_view.page_in_library (db_of conn)
           (Entity_view.of_entity leaf')))


(* ---------- fdde4679b7 additions ----------
   pipeline_test.cljs clearing-past-deadline-removes-journal-linked-ref-test
   and date_property_test.cljs clearing-past-deadline-drops-journal-ref-from-rebuild. *)

(* cljs test-helper block-ref-ids *)
let block_ref_ids (b : entity) : int list = Ldb.ref_ids b "block/refs"

(* cljs test-helper linked-ref-ids *)
let linked_ref_ids (db : db) (page : entity) : int list =
  List.map
    (fun (e : entity) -> e.id)
    (Db_reference.get_linked_references db page.id).ref_blocks

let entity_by_uuid_exn conn (uuid : string) : entity =
  Option.get
    (Datascript.entity (db_of conn) (Lookup_ref ("block/uuid", Uuid uuid)))

(* (deftest clearing-past-deadline-removes-journal-linked-ref-test ...) *)
let test_clearing_past_deadline_removes_journal_linked_ref () =
  let past_day = 20260923 and today_day = 20260924 in
  let past_ms = Date_time_util.int_to_local_ms past_day in
  let today_ms = Date_time_util.int_to_local_ms today_day in
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some past_day };
            blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_journal = Some today_day };
            blocks =
              [ { default_block with
                    b_title = Some "task"; b_tags = [ "logseq.class/Task" ] } ] } ]
      ()
  in
  let task = Option.get (Db_test_util.find_block_by_content (db_of conn) "task") in
  let past_journal =
    Option.get (Db_test_util.find_journal_by_journal_day (db_of conn) past_day)
  in
  let today_journal =
    Option.get (Db_test_util.find_journal_by_journal_day (db_of conn) today_day)
  in
  let task' () = entity_by_uuid_exn conn (uuid_of task) in
  with_transact_pipeline (fun () ->
      (* (testing "Clearing a past Deadline to empty-placeholder drops the journal ref") *)
      Outliner_property.batch_set_property conn
        [ Wire.Uuid (uuid_of task) ] "logseq.property/deadline"
        (Wire.Int64 past_ms) ();
      check "Setting a past Deadline adds the journal to :block/refs"
        (List.mem past_journal.id (block_ref_ids (task' ())));
      check "The past journal lists the task as a linked reference"
        (List.mem task.id (linked_ref_ids (db_of conn) past_journal));
      Outliner_property.batch_set_property conn
        [ Wire.Uuid (uuid_of task) ] "logseq.property/deadline"
        (Wire.Keyword "logseq.property/empty-placeholder") ();
      check "UI clear keeps Deadline on the node"
        (Ldb.value (task' ()) "logseq.property/deadline"
         = Some (Keyword "logseq.property/empty-placeholder"));
      check "Clearing a past Deadline retracts the journal from :block/refs"
        (not (List.mem past_journal.id (block_ref_ids (task' ()))));
      check "The past journal no longer lists the task as a linked reference"
        (not (List.mem task.id (linked_ref_ids (db_of conn) past_journal)));
      (* (testing "Clearing today's Deadline also drops the journal ref") *)
      Outliner_property.batch_set_property conn
        [ Wire.Uuid (uuid_of task) ] "logseq.property/deadline"
        (Wire.Int64 today_ms) ();
      check "today's Deadline adds today's journal to :block/refs"
        (List.mem today_journal.id (block_ref_ids (task' ())));
      Outliner_property.batch_set_property conn
        [ Wire.Uuid (uuid_of task) ] "logseq.property/deadline"
        (Wire.Keyword "logseq.property/empty-placeholder") ();
      check "Clearing today's Deadline retracts today's journal from :block/refs"
        (not (List.mem today_journal.id (block_ref_ids (task' ()))));
      (* (testing "Removing the property still clears the journal ref") *)
      Outliner_property.batch_set_property conn
        [ Wire.Uuid (uuid_of task) ] "logseq.property/deadline"
        (Wire.Int64 past_ms) ();
      check "re-setting past Deadline re-adds the journal ref"
        (List.mem past_journal.id (block_ref_ids (task' ())));
      Outliner_property.remove_block_property conn
        (Wire.Uuid (uuid_of task)) "logseq.property/deadline";
      check "deadline removed"
        (Ldb.value (task' ()) "logseq.property/deadline" = None);
      check "Fully removing Deadline retracts the past journal from :block/refs"
        (not (List.mem past_journal.id (block_ref_ids (task' ())))))

(* cljs keyword name segment (cljs.core/name) *)
let kw_name (k : string) : string =
  match String.rindex_opt k '/' with
  | Some i -> String.sub k (i + 1) (String.length k - i - 1)
  | None -> k

(* (deftest clearing-past-deadline-drops-journal-ref-from-rebuild ...) *)
let test_clearing_past_deadline_drops_journal_ref_from_rebuild () =
  (* (testing "Set a past Deadline, then clear it the same way the UI does") *)
  let past_day = 20260923 in
  let timestamp = Date_time_util.int_to_local_ms past_day in
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some past_day };
            blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "today" };
            blocks =
              [ { default_block with
                    b_title = Some "task"
                  ; b_tags = [ "logseq.class/Task" ]
                  ; b_properties =
                      [ "logseq.property/deadline", Int64 (Int64.to_int timestamp) ] } ] } ]
      ()
  in
  let block = Option.get (Db_test_util.find_block_by_content (db_of conn) "task") in
  let journal_id =
    (Option.get
       (Db_test_util.find_journal_by_journal_day (db_of conn) past_day)).id
  in
  check "A past Deadline creates a journal ref"
    (List.mem journal_id
       (Outliner_pipeline.db_rebuild_block_refs (db_of conn) block ()));
  check "Bulk rebuild also creates the past Deadline journal ref"
    (List.mem journal_id
       ((Outliner_pipeline.db_rebuild_block_refs_fn (db_of conn)) block));
  Outliner_property.set_block_property conn
    (Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid (uuid_of block) ])
    "logseq.property/deadline"
    (Wire.Keyword "logseq.property/empty-placeholder");
  let cleared = entity_by_uuid_exn conn (uuid_of block) in
  let rebuilt = Outliner_pipeline.db_rebuild_block_refs (db_of conn) cleared () in
  let rebuilt_bulk =
    (Outliner_pipeline.db_rebuild_block_refs_fn (db_of conn)) cleared
  in
  check "cleared deadline keeps empty-placeholder on the node"
    (Ldb.value cleared "logseq.property/deadline"
     = Some (Keyword "logseq.property/empty-placeholder"));
  check "empty-placeholder must not resolve to any journal page"
    (Outliner_pipeline.get_journal_day_from_long (db_of conn)
       (Keyword "logseq.property/empty-placeholder")
     = None);
  check "Clearing a past Deadline to empty-placeholder drops the journal ref"
    (not (List.mem journal_id rebuilt));
  check "Bulk rebuild also drops the past Deadline journal ref"
    (not (List.mem journal_id rebuilt_bulk));
  (* (testing "Clearing a date property to empty-placeholder also drops the journal ref") *)
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~properties:
        [ "due", { Db_test_util.default_property with p_type = "date" } ]
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some past_day };
            blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "today" };
            blocks =
              [ { default_block with
                    b_title = Some "dated"
                  ; b_properties =
                      [ ( "due"
                        , Vec
                            [ Kw "build/page"
                            ; Map [ "build/journal", Int64 past_day ] ] ) ] } ] } ]
      ()
  in
  let block = Option.get (Db_test_util.find_block_by_content (db_of conn) "dated") in
  let journal_id =
    (Option.get
       (Db_test_util.find_journal_by_journal_day (db_of conn) past_day)).id
  in
  let due_ident =
    Outliner_pipeline.properties_of block
    |> List.find_map (fun (k, _) -> if kw_name k = "due" then Some k else None)
  in
  check "due-ident exists" (Option.is_some due_ident);
  check "date property creates a journal ref"
    (List.mem journal_id
       (Outliner_pipeline.db_rebuild_block_refs (db_of conn) block ()));
  Outliner_property.set_block_property conn
    (Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid (uuid_of block) ])
    (Option.get due_ident)
    (Wire.Keyword "logseq.property/empty-placeholder");
  check "Clearing a date property to empty-placeholder drops the journal ref"
    (not
       (List.mem journal_id
          (Outliner_pipeline.db_rebuild_block_refs (db_of conn)
             (entity_by_uuid_exn conn (uuid_of block))
             ())))


let test_page_to_block_repoints_descendants () =
  let conn = Db_test_util.create_pipeline_conn_with_blocks
    ~pages_and_blocks:Db_test_util.
      [ { page = { default_page with pg_title = Some "Alpha" }; blocks = [] }
      ; { page = { default_page with pg_title = Some "Beta" }
        ; blocks =
            [ { default_block with b_title = Some "First"
              ; b_children = [ { default_block with b_title = Some "Second" } ] } ] } ]
    ()
  in
  let alpha = Option.get (Db_test_util.find_page_by_title (db_of conn) "Alpha") in
  let beta = Option.get (Db_test_util.find_page_by_title (db_of conn) "Beta") in
  let first = Option.get (Db_test_util.find_block_by_content (db_of conn) "First") in
  let second = Option.get (Db_test_util.find_block_by_content (db_of conn) "Second") in
  let current id = Option.get (entity (db_of conn) (Entity_id id)) in
  let ref_id attr block = Option.map (fun e -> e.id) (Ldb.ref_ent block attr) in
  with_transact_pipeline (fun () ->
      move_blocks_bang conn [ beta ] alpha ();
      check "nested page initially owns both descendants"
        (Ldb.internal_page (current beta.id)
         && List.for_all (fun id -> ref_id "block/page" (current id) = Some beta.id)
              [ first.id; second.id ]);
      Outliner_property.delete_property_value conn (Wire.Int beta.id) "block/tags"
        (Wire.Keyword "logseq.class/Page");
      let blocks = List.map current [ beta.id; first.id; second.id ] in
      check "the former page is now an ordinary block" (not (Ldb.is_page (current beta.id)));
      Alcotest.(check (list (option int))) "demotion preserves the outline structure"
        [ Some alpha.id; Some beta.id; Some first.id ] (List.map (ref_id "block/parent") blocks);
      Alcotest.(check (list (option int))) "demotion repoints each block to the containing page"
        [ Some alpha.id; Some alpha.id; Some alpha.id ] (List.map (ref_id "block/page") blocks))

(* =====================================================================
   Journal-format / reference / CLI-refs ports (master pipeline_test.cljs
   + pipeline_cli_refs_test.cljs). Master deftest names kept; adaptations
   for LUI are noted per test.
   ===================================================================== *)

let journal_format_attr = "logseq.property.journal/title-format"

let journal_class_format_tx fmt =
  Add (Ident "logseq.class/Journal", journal_format_attr, String fmt)

let stored_title db (e : entity) = raw_block_title db (Some e)

let stored_name (e : entity) = Ldb.string_value e "block/name"

let journal_day_of (e : entity) =
  match Ldb.value e "block/journal-day" with
  | Some (Int64 d) -> Some (Int64.to_int d)
  | _ -> None

(* ---------- built-journals-use-current-title-format-test --------------
   cljs sqlite-build/create-blocks is sequenced explicitly here so the
   journal title-format datom lands first, as in master. build/journal
   expansion itself uses the default formatter. Master appends the import
   repair in sqlite-build/build-blocks-tx's db-aware arity; LUI centralizes
   created-journal rewrites in worker_pipeline instead, so this test asserts
   the same observable stored titles/names rather than the repair's location.
   The rewrite must apply even when the formatted title/name is already
   occupied. *)
let test_built_journals_use_current_title_format_test () =
  let conn = Db_test_util.create_pipeline_conn () in
  ignore (transact conn [ journal_class_format_tx "yyyy/MM/dd" ]);
  let create_options =
    { Db_test_util.default_options with
      pages_and_blocks =
        [ Db_test_util.
            { page = { default_page with pg_title = Some "2024/01/03" }
            ; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_journal = Some 20240201 }
            ; blocks = [] } ] }
  in
  let init_tx, block_props_tx = Db_test_util.build_blocks_tx create_options in
  Db_test_util.transact_maps conn init_tx;
  if block_props_tx <> [] then Db_test_util.transact_maps conn block_props_tx;
  let existing_20240201 =
    Option.get (Ldb.get_journal_page_by_day (db_of conn) 20240201)
  in
  let collision_page =
    Option.get (Ldb.get_page (db_of conn) (String "2024/01/03"))
  in
  (* Master rewrites this pre-existing journal before registering the
     pipeline, so it occupies the formatted title of journal day
     20240104 without itself being eligible for the import-time rewrite. *)
  ignore
    (Datascript.transact_conn conn
       [ Add (Entity_id existing_20240201.id, "block/title", String "2024/01/04")
       ; Add (Entity_id existing_20240201.id, "block/name", String "2024/01/04") ]);
  let export_map =
    let built_journal day =
      Datascript.Map
        [ ( Datascript.Keyword "page"
          , Datascript.Map
              [ Datascript.Keyword "build/journal"
              , Int64 (Int64.of_int day) ] ) ]
    in
    Datascript.Map
      [ ( Datascript.Keyword "pages-and-blocks"
        , Vector
            [ built_journal 20240102
            ; built_journal 20240103
            ; built_journal 20240104 ] ) ]
  in
  with_transact_pipeline (fun () ->
      match Sqlite_export.build_import export_map (db_of conn) None with
      | Error e -> check ("built-journal import builds: " ^ e) false
      | Ok txs ->
          ignore
            (transact
               ~tx_meta:[ "logseq.db.sqlite.export/imported-data?", Bool true ]
               conn
               (Sqlite_build.tx_ops_of_values (db_of conn)
                  (Sqlite_export.import_tx_data txs)));
          let journal day =
            Option.get (Ldb.get_journal_page_by_day (db_of conn) day)
          in
          let journal_20240102 = journal 20240102 in
          let collision = journal 20240103 in
          let journal_20240104 = journal 20240104 in
          let existing_now =
            Option.get
              (entity (db_of conn) (Entity_id existing_20240201.id))
          in
          check "built-journal Jan 2 title uses current format"
            (stored_title (db_of conn) journal_20240102 = Some "2024/01/02");
          check "built-journal Jan 2 name uses current format"
            (stored_name journal_20240102 = Some "2024/01/02");
          check "built-journal Jan 2 keeps deterministic build uuid"
            (uuid_of journal_20240102
             = "00000001-2024-0102-0000-000000000000");
          check "built-journal collision title still uses current format"
            (stored_title (db_of conn) collision = Some "2024/01/03");
          check "built-journal collision name still uses current format"
            (stored_name collision = Some "2024/01/03");
          check "built-journal Jan 4 title uses current format"
            (stored_title (db_of conn) journal_20240104 = Some "2024/01/04");
          check "built-journal Jan 4 name uses current format"
            (stored_name journal_20240104 = Some "2024/01/04");
          check "pre-existing journal title is not rewritten by import"
            (stored_title (db_of conn) existing_now = Some "2024/01/04");
          check "formatted-name lookup is not the colliding journal"
            (match Ldb.get_page (db_of conn) (String "2024/01/03") with
             | Some page -> page.id <> collision.id
             | None -> false);
          check "formatted-name lookup keeps the ordinary page authoritative"
            (match Ldb.get_page (db_of conn) (String "2024/01/03") with
             | Some page -> page.id = collision_page.id
             | None -> false))

(* ---------- insert-remaps-entity-refs-within-copied-blocks-test --------
   cljs passes entities as the copied block maps; Block_map.of_entity is
   the same data. The copy tx is applied non-committing (d/db-with) like
   upstream. ---------- *)
let test_insert_remaps_entity_refs_within_copied_blocks_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "Source" }
            ; blocks =
                [ { default_block with b_title = Some "target" }
                ; { default_block with b_title = Some "owner" } ] } ]
      ()
  in
  let target =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "target")
  in
  let owner =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "owner")
  in
  let db =
    (Datascript.with_tx (db_of conn)
       [ add owner.id "block/refs" (Ref_to (Entity_id target.id)) ])
      .db_after
  in
  (* cljs passes datascript entities, which carry their full attribute map
     into the copy; the OCaml entity marker (db/id = Ref _) takes the
     minimal-map path, so the copies are built as clipboard-style maps:
     full attributes with db/id as a plain integer (the shape cljs
     clipboard blocks have), which is what id->new-uuid remapping keys
     off. *)
  let clipboard_map (e : entity) : Block_map.t =
    List.map
      (fun (a, v) ->
        if a = "db/id" then
          match v with
          | Ref id -> (a, Int64 (Int64.of_int id))
          | _ -> (a, v)
        else (a, v))
      (Block_map.of_entity e)
  in
  let tx_result, blocks =
    Outliner_core.insert_blocks db
      [ clipboard_map target; clipboard_map owner ]
      (Block_map.of_entity owner)
      { Outliner_core.default_insert_opts with sibling = true }
  in
  let after = (Datascript.with_tx db tx_result.tx_data).db_after in
  let copy_of bm =
    match Block_map.attr_value bm "block/uuid" with
    | Some (Uuid u) -> entity after (Lookup_ref ("block/uuid", Uuid u))
    | _ -> None
  in
  match blocks with
  | [ target_bm; owner_bm ] -> (
      match copy_of target_bm, copy_of owner_bm with
      | Some target_copy, Some owner_copy ->
          check "copy gets a fresh eid" (target_copy.id <> target.id);
          check "refs within copies remapped to the copy"
            (Ldb.ref_ids owner_copy "block/refs" = [ target_copy.id ])
      | _ -> check "copy gets a fresh eid" false)
  | _ -> check "copy gets a fresh eid" false

(* ---------- journal-title-format-name-swap-test ---------- *)
let test_journal_title_format_name_swap_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some 20240102 }
            ; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_journal = Some 20240201 }
            ; blocks = [] } ]
      ()
  in
  let journals =
    List.map
      (fun day ->
        Option.get (Ldb.get_journal_page_by_day (db_of conn) day))
      [ 20240102; 20240201 ]
  in
  let current (e : entity) =
    Option.get (entity (db_of conn) (Entity_id e.id))
  in
  let names () = List.map (fun j -> stored_name (current j)) journals in
  let titles () = List.map (fun j -> stored_title (db_of conn) (current j)) journals in
  with_transact_pipeline (fun () ->
      ignore (transact conn [ journal_class_format_tx "yyyy/MM/dd" ]);
      Alcotest.(check (list (option string))) "name-swap first format names"
        [ Some "2024/01/02"; Some "2024/02/01" ] (names ());
      Alcotest.(check (list (option string))) "name-swap first format titles"
        [ Some "2024/01/02"; Some "2024/02/01" ] (titles ());
      ignore (transact conn [ journal_class_format_tx "yyyy/dd/MM" ]);
      Alcotest.(check (list (option string))) "name-swap swapped names"
        [ Some "2024/02/01"; Some "2024/01/02" ] (names ());
      Alcotest.(check (list (option string))) "name-swap swapped titles"
        [ Some "2024/02/01"; Some "2024/01/02" ] (titles ()));
  let lookup_day name =
    match Ldb.get_page (db_of conn) (String name) with
    | Some e -> journal_day_of e
    | None -> None
  in
  Alcotest.(check (option int)) "name-swap default-name lookup Jan 2nd"
    (Some 20240102) (lookup_day "Jan 2nd, 2024");
  Alcotest.(check (option int)) "name-swap default-name lookup Feb 1st"
    (Some 20240201) (lookup_day "Feb 1st, 2024");
  Alcotest.(check (option int)) "name-swap stored-name lookup 2024/02/01"
    (Some 20240102) (lookup_day "2024/02/01");
  Alcotest.(check (option int)) "name-swap stored-name lookup 2024/01/02"
    (Some 20240201) (lookup_day "2024/01/02")

(* ---------- journal-title-format-change-updates-stored-titles-and-names-test
   LUI adaptation: the cljs remote-replay (d/conn-from-db :rtc-tx?) and
   reverse-tx undo portions exercise sync/undo machinery outside the
   pipeline; the forward pipeline semantics — stored title/name rewrites,
   collision with an ordinary page, lookup behavior, protected-attr
   throws (covered by journal-name-title-updates-throw-…) and the
   set-block-property op path — are ported here. ---------- *)
let test_journal_title_format_change_updates_stored_titles_and_names_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some 20241216 }
            ; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_journal = Some 20241217 }
            ; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_journal = Some 20241218 }
            ; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "2024-12-18 Wednesday" }
            ; blocks = [] } ]
      ()
  in
  let journal = Option.get (Ldb.get_journal_page_by_day (db_of conn) 20241216) in
  let other = Option.get (Ldb.get_journal_page_by_day (db_of conn) 20241217) in
  let collision = Option.get (Ldb.get_journal_page_by_day (db_of conn) 20241218) in
  let owner = Option.get (Ldb.get_page (db_of conn) (String "2024-12-18 wednesday")) in
  let current (e : entity) = Option.get (entity (db_of conn) (Entity_id e.id)) in
  let titles () =
    List.map (fun j -> stored_title (db_of conn) (current j)) [ journal; other; collision ]
  in
  let names () =
    List.map (fun j -> stored_name (current j)) [ journal; other; collision ]
  in
  with_transact_pipeline (fun () ->
      ignore (transact conn [ journal_class_format_tx "yyyy-MM-dd EEEE" ]);
      Alcotest.(check (list (option string))) "format-change stored titles"
        [ Some "2024-12-16 Monday"; Some "2024-12-17 Tuesday"; Some "2024-12-18 Wednesday" ]
        (titles ());
      Alcotest.(check (list (option string))) "format-change stored names"
        [ Some "2024-12-16 monday"; Some "2024-12-17 tuesday"; Some "2024-12-18 wednesday" ]
        (names ());
      check "format-change entity title follows format"
        (ent_title (current journal) = Some "2024-12-16 Monday");
      check "format-change collision journal retitled despite name collision"
        (ent_title (current collision) = Some "2024-12-18 Wednesday");
      check "format-change ordinary page owns the colliding name"
        (match Ldb.get_page (db_of conn) (String "2024-12-18 Wednesday") with
         | Some e -> e.id = owner.id
         | None -> false);
      check "format-change default-format lookup resolves the journal by day"
        (match Ldb.get_page (db_of conn) (String "Dec 16th, 2024") with
         | Some e -> e.id = journal.id
         | None -> false);
      (* cljs outliner-op :set-block-property path — same format change
         driven through the ops batch machinery *)
      let journal_class =
        Option.get (entity (db_of conn) (Ident "logseq.class/Journal"))
      in
      ignore
        (Outliner_op.apply_ops_batch conn
           [ Wire.Array
               [ Wire.Keyword "set-block-property"
               ; Wire.Array
                   [ Wire.Uuid (uuid_of journal_class)
                   ; Wire.Keyword journal_format_attr
                   ; Wire.String "yyyy/MM/dd" ] ] ]
           (Wire.Map []));
      Alcotest.(check (list (option string))) "format-change op-path titles"
        [ Some "2024/12/16"; Some "2024/12/17"; Some "2024/12/18" ] (titles ());
      Alcotest.(check (list (option string))) "format-change op-path names"
        [ Some "2024/12/16"; Some "2024/12/17"; Some "2024/12/18" ] (names ()))

(* ---------- get-page-resolves-current-journal-format-test ----------
   cljs uses plain d/transact! (no pipeline) — lookups must resolve the
   configured format even when stored titles were never rewritten. *)
let test_get_page_resolves_current_journal_format_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some 20241216 }
            ; blocks = [] } ]
      ()
  in
  let journal = Option.get (Ldb.get_journal_page_by_day (db_of conn) 20241216) in
  ignore
    (Datascript.transact_conn conn
       [ journal_class_format_tx "yyyy-MM-dd EEEE" ]);
  let lookup name = Option.map (fun (e : entity) -> e.id) (Ldb.get_page (db_of conn) (String name)) in
  Alcotest.(check (option int)) "get-page resolves configured journal format"
    (Some journal.id) (lookup "2024-12-16 Monday");
  Alcotest.(check (option int)) "get-page resolves default journal format"
    (Some journal.id) (lookup "Dec 16th, 2024");
  check "get-page misses unoccupied formatted name"
    (lookup "2024-12-18 Wednesday" = None);
  check "get-page misses non-page strings" (lookup "not a page" = None);
  check "get-page misses empty string" (lookup "" = None);
  let conn2 =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "2021Q4" }; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_journal = Some 20040120 }; blocks = [] } ]
      ()
  in
  let page = Option.get (Ldb.get_page (db_of conn2) (String "2021Q4")) in
  let journal2 = Option.get (Ldb.get_journal_page_by_day (db_of conn2) 20040120) in
  ignore
    (Datascript.transact_conn conn2
       [ journal_class_format_tx "dd.MM.yyyy" ]);
  let lookup2 name = Option.map (fun (e : entity) -> e.id) (Ldb.get_page (db_of conn2) (String name)) in
  Alcotest.(check (option int)) "get-page still resolves ordinary page"
    (Some page.id) (lookup2 "2021Q4");
  Alcotest.(check (option int)) "get-page resolves dd.MM.yyyy journal"
    (Some journal2.id) (lookup2 "20.01.2004")

(* ---------- get-case-page-prefers-ordinary-page-over-journal-title-test
   ---------- *)
let test_get_case_page_prefers_ordinary_page_over_journal_title_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some 20241218 }; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Dec 18th, 2024" }; blocks = [] } ]
      ()
  in
  let journal = Option.get (Ldb.get_journal_page_by_day (db_of conn) 20241218) in
  check "fixture journal is a journal" (Ldb.is_journal journal);
  (match Ldb.get_case_page (db_of conn) (String "Dec 18th, 2024") with
   | Some page ->
       check "get-case-page finds the ordinary page" (not (Ldb.is_journal page));
       check "get-case-page exact-title lookup skips journals"
         (match Ldb.get_case_page (db_of conn) (String "Dec 18th, 2024") with
          | Some again -> again.id = page.id
          | None -> false)
   | None -> check "get-case-page finds the ordinary page" false);
  check "get-page still resolves the journal by default name"
    (match Ldb.get_page (db_of conn) (String "Dec 18th, 2024") with
     | Some e -> e.id = journal.id
     | None -> false)

(* ---------- configured-journal-format-create-delete-restore-test ------
   LUI adaptation: block-handler/renderer-display-title and cli list-pages
   view paths are not part of the db-worker pipeline surface; the stored
   title/name, lookup, recycle and restore assertions are ported. ---- *)
let test_configured_journal_format_create_delete_restore_test () =
  let formatter = "dd-MM-yyyy" in
  let expected_title = "15-01-2026" in
  let default_title = "Jan 15th, 2026" in
  let conn = Db_test_util.create_pipeline_conn () in
  with_transact_pipeline (fun () ->
      ignore
        (transact conn [ journal_class_format_tx formatter ]);
      let res = Outliner_page.create (db_of conn) default_title ~journal:true () in
      ignore
        (transact conn
           (Datascript.parse_tx_data_string (Db_transact.tx_edn res.tx_data)));
      let page_uuid = Option.get res.page_uuid in
      let page =
        Option.get (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid page_uuid)))
      in
      Alcotest.(check (option int)) "configured-format journal day"
        (Some 20260115) (journal_day_of page);
      check "configured-format first create title"
        (stored_title (db_of conn) page = Some expected_title);
      check "configured-format first create name"
        (stored_name page = Some expected_title);
      check "configured-format lookup by formatted title"
        (match Ldb.get_page (db_of conn) (String expected_title) with
         | Some e -> e.id = page.id
         | None -> false);
      check "configured-format lookup by default title resolves by day"
        (match Ldb.get_page (db_of conn) (String default_title) with
         | Some e -> e.id = page.id
         | None -> false);
      ignore (Outliner_page.delete_conn conn page_uuid (Wire.Map []));
      let deleted = Option.get (entity (db_of conn) (Entity_id page.id)) in
      check "configured-format journal recycled after delete" (Ldb.recycled deleted);
      let res2 = Outliner_page.create (db_of conn) expected_title ~journal:true () in
      ignore
        (transact conn
           (Datascript.parse_tx_data_string (Db_transact.tx_edn res2.tx_data)));
      let restored_uuid = Option.get res2.page_uuid in
      check "recycle restore reuses the deterministic journal uuid"
        (restored_uuid = page_uuid);
      let restored =
        Option.get (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid restored_uuid)))
      in
      check "restored journal not recycled" (not (Ldb.recycled restored));
      check "restored journal title uses current format"
        (stored_title (db_of conn) restored = Some expected_title);
      check "restored journal name uses current format"
        (stored_name restored = Some expected_title));
  (* restore retitles a recycled journal whose stored name is still the
     default formatter *)
  let conn2 = Db_test_util.create_pipeline_conn () in
  let res = Outliner_page.create (db_of conn2) "Jan 15th, 2026" ~journal:true () in
  ignore
    (transact conn2
       (Datascript.parse_tx_data_string (Db_transact.tx_edn res.tx_data)));
  let page_uuid = Option.get res.page_uuid in
  ignore
    (Datascript.transact_conn conn2 [ journal_class_format_tx "dd-MM-yyyy" ]);
  let page =
    Option.get (entity (db_of conn2) (Lookup_ref ("block/uuid", Uuid page_uuid)))
  in
  check "pre-restore stored title unchanged without pipeline rewrite"
    (stored_title (db_of conn2) page = Some "Jan 15th, 2026");
  check "pre-restore stored name unchanged"
    (stored_name page = Some "jan 15th, 2026");
  with_transact_pipeline (fun () ->
      ignore (Outliner_page.delete_conn conn2 page_uuid (Wire.Map []));
      let res2 = Outliner_page.create (db_of conn2) "15-01-2026" ~journal:true () in
      ignore
        (transact conn2
           (Datascript.parse_tx_data_string (Db_transact.tx_edn res2.tx_data)));
      let restored =
        Option.get (entity (db_of conn2) (Lookup_ref ("block/uuid", Uuid page_uuid)))
      in
      check "restore retitles recycled journal" (not (Ldb.recycled restored));
      check "restore retitles recycled journal stored title"
        (stored_title (db_of conn2) restored = Some "15-01-2026");
      check "restore retitles recycled journal stored name"
        (stored_name restored = Some "15-01-2026");
      check "restored journal resolves by configured title"
        (match Ldb.get_page (db_of conn2) (String "15-01-2026") with
         | Some e -> e.id = restored.id
         | None -> false);
      check "restored journal resolves by default title"
        (match Ldb.get_page (db_of conn2) (String "Jan 15th, 2026") with
         | Some e -> e.id = restored.id
         | None -> false))

(* ---------- save-reference-restores-recycled-journal-test ------------- *)
let test_save_reference_restores_recycled_journal_test () =
  List.iter
    (fun match_by ->
      let journal_day = 20240212 in
      let title_format = "E, dd.MM.yyyy" in
      let conn =
        Db_test_util.create_pipeline_conn_with_blocks
          ~pages_and_blocks:
            [ Db_test_util.
                { page = { default_page with pg_journal = Some journal_day }
                ; blocks = [] }
            ; Db_test_util.
                { page = { default_page with pg_title = Some "page1" }
                ; blocks = [ { default_block with b_title = Some "target" } ] } ]
          ()
      in
      let journal =
        Option.get (Db_test_util.find_journal_by_journal_day (db_of conn) journal_day)
      in
      let target =
        Option.get (Db_test_util.find_block_by_content (db_of conn) "target")
      in
      let stored = Option.get (stored_title (db_of conn) journal) in
      ignore
        (Datascript.transact_conn conn [ journal_class_format_tx title_format ]);
      ignore (Outliner_page.delete_conn conn (uuid_of journal) (Wire.Map []));
      let deleted = Option.get (entity (db_of conn) (Entity_id journal.id)) in
      check
        (Printf.sprintf "recycled-journal %s recycled after delete" match_by)
        (Ldb.recycled deleted);
      let parsed_uuid = Common_uuid.new_block_id () in
      let title =
        if match_by = "day"
        then Ldb.journal_title_of_day journal_day title_format
        else stored
      in
      let ref_attrs =
        [ "block/uuid", Uuid parsed_uuid
        ; "block/title", String title
        ; "block/name", String (Ldb.page_name_sanity_lc title)
        ; "block/tags", List [ Keyword "logseq.class/Page" ] ]
      in
      let ref_attrs =
        if match_by = "day"
        then ref_attrs @ [ "block/journal-day", Int64 (Int64.of_int journal_day) ]
        else ref_attrs
      in
      with_transact_pipeline (fun () ->
          save_block_bang conn
            [ "db/id", Int64 (Int64.of_int target.id)
            ; "block/uuid", Uuid (uuid_of target)
            ; "block/title", String (Page_ref.to_page_ref parsed_uuid)
            ; "block/refs", List [ bm_as_value ref_attrs ] ]
            ());
      let journal_after = Option.get (entity (db_of conn) (Entity_id journal.id)) in
      check
        (Printf.sprintf "recycled-journal %s restored by reference" match_by)
        (not (Ldb.recycled journal_after));
      let saved = Option.get (entity (db_of conn) (Entity_id target.id)) in
      check
        (Printf.sprintf "recycled-journal %s ref resolves to the journal" match_by)
        (match Ldb.ref_ents saved "block/refs" with
         | r :: _ -> uuid_of r = uuid_of journal
         | [] -> false))
    [ "day"; "stored-name" ]

(* ---------- save-reference-with-same-name-journal-and-class-test ------ *)
let test_save_reference_with_same_name_journal_and_class_test () =
  List.iter
    (fun reference_kind ->
      let conn =
        Db_test_util.create_pipeline_conn_with_blocks
          ~pages_and_blocks:
            [ Db_test_util.
                { page = { default_page with pg_journal = Some 20240212 }
                ; blocks = [] }
            ; Db_test_util.
                { page = { default_page with pg_title = Some "page1" }
                ; blocks = [ { default_block with b_title = Some "target" } ] } ]
          ()
      in
      let journal =
        Option.get (Db_test_util.find_journal_by_journal_day (db_of conn) 20240212)
      in
      (* cljs (outliner-page/create! conn "category" {:class? true}) *)
      let class_res = Outliner_page.create (db_of conn) "category" ~class_:true () in
      ignore
        (transact conn
           (Datascript.parse_tx_data_string (Db_transact.tx_edn class_res.tx_data)));
      let class_uuid = Option.get class_res.page_uuid in
      let target =
        Option.get (Db_test_util.find_block_by_content (db_of conn) "target")
      in
      let reference_uuid =
        if reference_kind = "journal-with-class-tag" then uuid_of journal else class_uuid
      in
      let title =
        (if reference_kind = "class-tag" then "#" else "")
        ^ Page_ref.to_page_ref reference_uuid
      in
      (* cljs transacts the journal's title/name onto the class so both
         share the same stored name *)
      let journal_title = Option.get (stored_title (db_of conn) journal) in
      let journal_name = Option.get (stored_name journal) in
      ignore
        (Datascript.transact_conn conn
           [ ent_op
               (match entity (db_of conn) (Lookup_ref ("block/uuid", Uuid class_uuid)) with
                | Some c -> c.id
                | None -> failwith "class missing")
               [ "block/title", ov (String journal_title)
               ; "block/name", ov (String journal_name) ] ]);
      let class_ent =
        Option.get (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid class_uuid)))
      in
      let summary (e : entity) =
        (* cljs: (select-keys entity [:db/id :db/ident :block/uuid :block/title :block/name]) *)
        [ "db/id", Int64 (Int64.of_int e.id) ]
        @ (match Ldb.value e "db/ident" with
           | Some v -> [ "db/ident", v ]
           | None -> [])
        @ [ "block/uuid", Uuid (uuid_of e)
          ; "block/title", String (Option.get (stored_title (db_of conn) e))
          ; "block/name", String (Option.get (stored_name e)) ]
      in
      let reference, tagged =
        if reference_kind = "journal-with-class-tag" then
          (* cljs gp-block/page-name->map of the journal title *)
          (match
             Gp_block.page_name_to_map journal_title (db_of conn) false
               (Some Date_time_util.default_journal_title_formatter) ()
           with
           | Some bm -> (bm_as_value bm, true)
           | None -> failwith "page-name->map for journal returned nil")
        else
          ( bm_as_value
              (summary
                 (Option.get
                    (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid reference_uuid)))))
          , reference_kind = "class-tag" )
      in
      let tag = bm_as_value (summary class_ent) in
      with_transact_pipeline (fun () ->
          save_block_bang conn
            ([ "db/id", Int64 (Int64.of_int target.id)
             ; "block/uuid", Uuid (uuid_of target)
             ; "block/title", String title
             ; "block/refs", List [ reference ] ]
             @ if tagged then [ "block/tags", List [ tag ] ] else [])
            ());
      let saved = Option.get (entity (db_of conn) (Entity_id target.id)) in
      check
        (Printf.sprintf "same-name %s raw title preserved" reference_kind)
        (raw_block_title (db_of conn) (Some saved) = Some title);
      let ref_uuids = List.map uuid_of (Ldb.ref_ents saved "block/refs") in
      check
        (Printf.sprintf "same-name %s reference uuid present" reference_kind)
        (List.mem reference_uuid ref_uuids);
      if reference_kind <> "journal-with-class-tag" then
        check
          (Printf.sprintf "same-name %s journal not pulled into refs" reference_kind)
          (not (List.mem (uuid_of journal) ref_uuids));
      if tagged then
        check
          (Printf.sprintf "same-name %s tag resolved to class" reference_kind)
          (List.mem class_uuid (List.map uuid_of (Ldb.ref_ents saved "block/tags"))))
    [ "class-link"; "class-tag"; "journal-with-class-tag" ]

(* ---------- pipeline_cli_refs_test.cljs ports ------------------------
   cljs input-test-helper/apply-ops! rewrites :insert-blocks /
   :save-block into the input ops and submits them through
   logseq.outliner.input/apply-ops!; Outliner_op.apply_ops_batch is the
   same dispatch. Process-level CLI behavior (arg parsing, output) is
   outside db-worker and not ported — the parser/ref invariants are.
   The cljs :block/refs lookup-ref inputs are dropped here because
   prepare_input_block deletes input refs and re-parses the title
   anyway (same observable outcome). *)

let cli_op name args = Wire.Array [ Wire.Keyword name; Wire.Array args ]

let cli_insert_input_op blocks target_uuid =
  cli_op "logseq.outliner/insert-blocks-input"
    [ Wire.Array blocks; Wire.Uuid target_uuid
    ; Wire.kw_map [ "keep-uuid?", Wire.Bool true; "bottom?", Wire.Bool true ] ]

let cli_save_input_op uuid title extra =
  cli_op "logseq.outliner/save-block-input"
    [ Wire.kw_map
        ([ "block/uuid", Wire.Uuid uuid; "block/title", Wire.String title ] @ extra)
    ; Wire.kw_map [] ]

let cli_block_wire uuid title extra =
  Wire.kw_map
    ([ "block/uuid", Wire.Uuid uuid; "block/title", Wire.String title ] @ extra)

(* cljs input-test-helper/apply-ops! assoc':s :outliner-op
   :apply-outliner-ops for multi-op batches; without it apply_ops_batch
   labels non-raw multi-op batches db-sync/history-op and the pipeline
   never rebuilds refs. *)
let cli_apply conn ops =
  let opts =
    if List.length ops > 1
    then Wire.kw_map [ "outliner-op", Wire.Keyword "apply-outliner-ops" ]
    else Wire.Map []
  in
  ignore (Outliner_op.apply_ops_batch conn ops opts)

let refs_sorted db uuid =
  match entity db (Lookup_ref ("block/uuid", Uuid uuid)) with
  | Some e -> List.sort compare (Ldb.ref_ids e "block/refs")
  | None -> []

let raw_title_of_uuid db uuid =
  match entity db (Lookup_ref ("block/uuid", Uuid uuid)) with
  | Some e -> raw_block_title db (Some e)
  | None -> None

(* ---------- cli-page-block-and-missing-uuid-links ---------- *)
let test_cli_page_block_and_missing_uuid_links () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "Home" }
            ; blocks = [ { default_block with b_title = Some "Target" } ] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Alpha" }; blocks = [] } ]
      ()
  in
  let home = Option.get (Ldb.get_page (db_of conn) (String "Home")) in
  let alpha = Option.get (Ldb.get_page (db_of conn) (String "Alpha")) in
  let target = Option.get (Db_test_util.find_block_by_content (db_of conn) "Target") in
  with_transact_pipeline (fun () ->
      List.iter
        (fun (uuid, expected) ->
          let id = Common_uuid.new_block_id () in
          let title = "Link " ^ Page_ref.to_page_ref uuid in
          cli_apply conn
            [ cli_insert_input_op [ cli_block_wire id title [] ] (uuid_of home) ];
          Alcotest.(check (list int)) "cli missing-uuid insert refs"
            expected (refs_sorted (db_of conn) id);
          check "cli uuid link does not materialize a page titled by the uuid"
            (List.length
               (List.of_seq
                  (datoms (db_of conn) Avet ~a:"block/title" ~v:(String uuid) ()))
            = 0);
          let updated = "Updated " ^ title in
          cli_apply conn [ cli_save_input_op id updated [] ];
          Alcotest.(check (list int)) "cli missing-uuid update refs"
            expected (refs_sorted (db_of conn) id);
          Alcotest.(check (option string)) "cli missing-uuid update raw title"
            (Some updated) (raw_title_of_uuid (db_of conn) id))
        [ (uuid_of alpha, [ alpha.id ])
        ; (uuid_of target, [ target.id ])
        ; (Common_uuid.new_block_id (), []) ])

(* ---------- cli-unfinished-brackets-avoid-full-parser-timeout ---------
   The cljs wall-clock bound (< 2000ms) is a JS-parser timeout regression
   guard; the invariant ported here is that unfinished brackets neither
   create refs nor rewrite the title. ---------- *)
let test_cli_unfinished_brackets_avoid_full_parser_timeout () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "Home" }; blocks = [] } ]
      ()
  in
  let home = Option.get (Ldb.get_page (db_of conn) (String "Home")) in
  let id = Common_uuid.new_block_id () in
  let title = String.make 1024 '[' in
  with_transact_pipeline (fun () ->
      cli_apply conn
        [ cli_insert_input_op [ cli_block_wire id title [] ] (uuid_of home) ]);
  Alcotest.(check (option string)) "cli unfinished brackets title verbatim"
    (Some title) (raw_title_of_uuid (db_of conn) id);
  check "cli unfinished brackets no refs" (refs_sorted (db_of conn) id = [])

(* ---------- cli-missing-source-or-target-does-not-materialize-pages --- *)
let test_cli_missing_source_or_target_does_not_materialize_pages () =
  List.iter
    (fun use_insert ->
      let conn =
        Db_test_util.create_pipeline_conn_with_blocks
          ~pages_and_blocks:
            [ Db_test_util.
                { page = { default_page with pg_title = Some "Home" }; blocks = [] } ]
          ()
      in
      let missing = Common_uuid.new_block_id () in
      let block_uuid = Common_uuid.new_block_id () in
      let entry =
        if use_insert then
          cli_op "logseq.outliner/insert-blocks-input"
            [ Wire.Array [ cli_block_wire block_uuid "[[Must not leak]]" [] ]
            ; Wire.Uuid missing
            ; Wire.kw_map [ "keep-uuid?", Wire.Bool true ] ]
        else
          cli_save_input_op missing "[[Must not leak]]" []
      in
      with_transact_pipeline (fun () ->
          check
            (if use_insert then "cli missing insert target throws"
             else "cli missing save source throws")
            (try
               cli_apply conn [ entry ];
               false
             with Outliner_op.Invalid_outliner_op _ -> true);
          check "cli missing endpoint materializes no page"
            (Ldb.get_page (db_of conn) (String "Must not leak") = None)))
    [ true; false ]

(* ---------- cli-updates-preserve-uuid-links-and-display-literals ------ *)
let test_cli_updates_preserve_uuid_links_and_display_literals () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "Home" }; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Alpha" }; blocks = [] } ]
      ()
  in
  let home = Option.get (Ldb.get_page (db_of conn) (String "Home")) in
  let alpha = Option.get (Ldb.get_page (db_of conn) (String "Alpha")) in
  let id = Common_uuid.new_block_id () in
  with_transact_pipeline (fun () ->
      let uuid_link = Page_ref.to_page_ref (uuid_of alpha) in
      cli_apply conn
        [ cli_insert_input_op [ cli_block_wire id uuid_link [] ] (uuid_of home) ];
      Alcotest.(check (list int)) "cli uuid link refs alpha"
        [ alpha.id ] (refs_sorted (db_of conn) id);
      check "cli uuid link creates no uuid-titled page"
        (List.length
           (List.of_seq
              (datoms (db_of conn) Avet ~a:"block/title" ~v:(String (uuid_of alpha)) ()))
        = 0);
      (* cljs outliner-op/apply-ops! canonical :save-block — stores the
         display-type literally without re-parsing *)
      cli_apply conn
        [ cli_op "save-block"
            [ cli_block_wire id uuid_link
                [ "logseq.property.node/display-type", Wire.Keyword "code" ]
            ; Wire.kw_map [] ] ];
      cli_apply conn [ cli_save_input_op id "literal [[Alpha]]" [] ];
      Alcotest.(check (option string)) "cli display literal stored verbatim"
        (Some "literal [[Alpha]]") (raw_title_of_uuid (db_of conn) id);
      check "cli display literal drops content refs"
        (not (List.mem alpha.id (refs_sorted (db_of conn) id))))

(* ---------- display-type-content-ref-semantics ---------- *)
let test_display_type_content_ref_semantics () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "Home" }; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Alpha" }; blocks = [] } ]
      ()
  in
  let home = Option.get (Ldb.get_page (db_of conn) (String "Home")) in
  let alpha = Option.get (Ldb.get_page (db_of conn) (String "Alpha")) in
  with_transact_pipeline (fun () ->
      List.iter
        (fun (display_type, expect_ref) ->
          let id = Common_uuid.new_block_id () in
          let title = display_type ^ " content [[Alpha]]" in
          cli_apply conn
            [ cli_insert_input_op
                [ cli_block_wire id title
                    [ "logseq.property.node/display-type", Wire.Keyword display_type ] ]
                (uuid_of home) ];
          check
            (Printf.sprintf "display-type %s canonical uuid content ref" display_type)
            (List.mem alpha.id (refs_sorted (db_of conn) id) = expect_ref))
        [ "code", false; "math", false; "quote", true ];
      let formula_id = Common_uuid.new_block_id () in
      cli_apply conn
        [ cli_insert_input_op
            [ cli_block_wire formula_id "$$x^2$$"
                [ "logseq.property.node/display-type", Wire.Keyword "quote" ] ]
            (uuid_of home) ];
      (match entity (db_of conn) (Lookup_ref ("block/uuid", Uuid formula_id)) with
       | Some block ->
           check "quote formula keeps quote display type"
             (Ldb.value block "logseq.property.node/display-type" = Some (Keyword "quote"))
       | None -> check "quote formula keeps quote display type" false))

(* ---------- cli-autocomplete-draft-preserves-existing-relations ---------- *)
let test_cli_autocomplete_draft_preserves_existing_relations () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "Home" }; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Alpha" }; blocks = [] } ]
      ()
  in
  let home = Option.get (Ldb.get_page (db_of conn) (String "Home")) in
  let alpha = Option.get (Ldb.get_page (db_of conn) (String "Alpha")) in
  let id = Common_uuid.new_block_id () in
  let draft_title = "[[Alpha]] draft #DraftTag" in
  with_transact_pipeline (fun () ->
      cli_apply conn
        [ cli_insert_input_op [ cli_block_wire id "[[Alpha]]" [] ] (uuid_of home) ];
      Alcotest.(check (list int)) "draft fixture starts with alpha ref"
        [ alpha.id ] (refs_sorted (db_of conn) id);
      let draft_opts =
        Wire.kw_map
          [ "outliner-op", Wire.Keyword "save-block"
          ; "logseq.outliner.input/parse-options",
            Wire.kw_map
              [ "logseq.outliner.input/preserve-existing-relations?", Wire.Bool true ] ]
      in
      ignore
        (Outliner_op.apply_ops_batch conn
           [ cli_save_input_op id draft_title [] ] draft_opts);
      let expected_title = Page_ref.to_page_ref (uuid_of alpha) ^ " draft #DraftTag" in
      Alcotest.(check (option string)) "autocomplete draft title keeps the unconfirmed query"
        (Some expected_title) (raw_title_of_uuid (db_of conn) id);
      Alcotest.(check (list int)) "autocomplete draft preserves existing refs"
        [ alpha.id ] (refs_sorted (db_of conn) id);
      check "autocomplete draft does not materialize its tag query"
        (List.length
           (List.of_seq
              (datoms (db_of conn) Avet ~a:"block/title" ~v:(String "DraftTag") ()))
        = 0))

(* ---------- cli-batch-creates-task-and-tag-refs ---------- *)
let test_cli_batch_creates_task_and_tag_refs () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~classes:[ "Topic", Db_test_util.default_class ]
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "Home" }; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Project A" }; blocks = [] } ]
      ()
  in
  let home = Option.get (Ldb.get_page (db_of conn) (String "Home")) in
  let project = Option.get (Ldb.get_page (db_of conn) (String "Project A")) in
  let topic = Option.get (entity (db_of conn) (Ident "user.class/Topic")) in
  let block_tags_id =
    match entity (db_of conn) (Ident "block/tags") with
    | Some e -> Some e.id
    | None -> (
        (* block/tags is schema-only; its entid is the attribute id *)
        match List.of_seq (datoms (db_of conn) Avet ~a:"db/ident" ~v:(Keyword "block/tags") ()) with
        | d :: _ -> Some d.e
        | [] -> None)
  in
  let entid_of_ident ident =
    match List.of_seq (datoms (db_of conn) Avet ~a:"db/ident" ~v:(Keyword ident) ()) with
    | d :: _ -> d.e
    | [] -> -1
  in
  let tagged_id = Common_uuid.new_block_id () in
  let task_id = Common_uuid.new_block_id () in
  with_transact_pipeline (fun () ->
      (* insert plus tag preserves the inline page ref and adds metadata refs *)
      cli_apply conn
        [ cli_insert_input_op
            [ cli_block_wire tagged_id
                ("See " ^ Page_ref.to_page_ref (uuid_of project)) [] ]
            (uuid_of home)
        ; cli_op "batch-set-property"
            [ Wire.Array [ Wire.Uuid tagged_id ]; Wire.Keyword "block/tags"
            ; Wire.Int topic.id; Wire.kw_map [] ] ];
      let refs = refs_sorted (db_of conn) tagged_id in
      check "cli batch tag ref keeps project ref" (List.mem project.id refs);
      check "cli batch tag ref includes the tag" (List.mem topic.id refs);
      check "cli batch tag ref includes the block/tags property entity"
        (match block_tags_id with Some id -> List.mem id refs | None -> false);
      (* insert plus task tag and status builds all public metadata refs *)
      cli_apply conn
        [ cli_insert_input_op [ cli_block_wire task_id "Write brief" [] ] (uuid_of home)
        ; cli_op "batch-set-property"
            [ Wire.Array [ Wire.Uuid task_id ]; Wire.Keyword "block/tags"
            ; Wire.Keyword "logseq.class/Task"; Wire.kw_map [] ]
        ; cli_op "batch-set-property"
            [ Wire.Array [ Wire.Uuid task_id ]; Wire.Keyword "logseq.property/status"
            ; Wire.Keyword "logseq.property/status.todo"; Wire.kw_map [] ] ];
      let refs = refs_sorted (db_of conn) task_id in
      check "cli task refs include block/tags property"
        (List.mem (entid_of_ident "block/tags") refs);
      check "cli task refs include the Task class"
        (List.mem (entid_of_ident "logseq.class/Task") refs);
      check "cli task refs include the status property"
        (List.mem (entid_of_ident "logseq.property/status") refs);
      (* status update keeps task metadata refs *)
      cli_apply conn
        [ cli_op "batch-set-property"
            [ Wire.Array [ Wire.Uuid task_id ]; Wire.Keyword "block/tags"
            ; Wire.Keyword "logseq.class/Task"; Wire.kw_map [] ]
        ; cli_op "batch-set-property"
            [ Wire.Array [ Wire.Uuid task_id ]; Wire.Keyword "logseq.property/status"
            ; Wire.Keyword "logseq.property/status.doing"; Wire.kw_map [] ] ];
      let refs = refs_sorted (db_of conn) task_id in
      check "cli status update keeps block/tags ref"
        (List.mem (entid_of_ident "block/tags") refs);
      check "cli status update keeps the Task class ref"
        (List.mem (entid_of_ident "logseq.class/Task") refs);
      check "cli status update keeps the status property ref"
        (List.mem (entid_of_ident "logseq.property/status") refs))

(* ---------- cli-batch-rebuilds-multiple-node-properties-and-retracts-old-refs
   ---------- *)
let test_cli_batch_rebuilds_multiple_node_properties_and_retracts_old_refs () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~properties:
        [ "p1", { Db_test_util.default_property with p_type = "node" }
        ; "p2", { Db_test_util.default_property with p_type = "node" } ]
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "Home" }
            ; blocks = [ { default_block with b_title = Some "Existing" } ] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "T1" }; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "T2" }; blocks = [] } ]
      ()
  in
  let block = Option.get (Db_test_util.find_block_by_content (db_of conn) "Existing") in
  let block_id = uuid_of block in
  let t1 = Option.get (Ldb.get_page (db_of conn) (String "T1")) in
  let t2 = Option.get (Ldb.get_page (db_of conn) (String "T2")) in
  let entid_of_ident ident =
    match List.of_seq (datoms (db_of conn) Avet ~a:"db/ident" ~v:(Keyword ident) ()) with
    | d :: _ -> d.e
    | [] -> -1
  in
  let p1 = entid_of_ident "user.property/p1" in
  let p2 = entid_of_ident "user.property/p2" in
  let set_prop uuid prop v =
    cli_op "batch-set-property"
      [ Wire.Array [ Wire.Uuid uuid ]; Wire.Keyword prop; v; Wire.kw_map [] ]
  in
  let remove_prop uuid prop =
    cli_op "batch-remove-property" [ Wire.Array [ Wire.Uuid uuid ]; Wire.Keyword prop ]
  in
  with_transact_pipeline (fun () ->
      cli_apply conn
        [ set_prop block_id "user.property/p1" (Wire.Int t1.id)
        ; set_prop block_id "user.property/p2" (Wire.Int t2.id) ];
      Alcotest.(check (list int)) "cli batch node props initial refs"
        (List.sort compare [ p1; p2; t1.id; t2.id ])
        (refs_sorted (db_of conn) block_id);
      cli_apply conn
        [ set_prop block_id "user.property/p1" (Wire.Int t2.id)
        ; remove_prop block_id "user.property/p2" ];
      Alcotest.(check (list int)) "cli batch node props rebuilt refs"
        (List.sort compare [ p1; t2.id ])
        (refs_sorted (db_of conn) block_id);
      cli_apply conn
        [ remove_prop block_id "user.property/p1"
        ; cli_op "save-block"
            [ Wire.kw_map
                [ "block/uuid", Wire.Uuid block_id; "block/title", Wire.String "Plain" ]
            ; Wire.kw_map [] ] ];
      check "cli batch refs empty after removal and plain save"
        (refs_sorted (db_of conn) block_id = []))

(* ---------- cli-canonical-links-survive-ref-rebuilding ---------- *)
let test_cli_canonical_links_survive_ref_rebuilding () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~classes: [ "Topic", Db_test_util.default_class ]
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "Home" }; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Project A" }; blocks = [] } ]
      ()
  in
  let res =
    Outliner_page.create (db_of conn) "Namespace/Child" ~split_namespace:true ()
  in
  ignore (transact conn (Datascript.parse_tx_data_string (Db_transact.tx_edn res.tx_data)));
  let nested_id = Option.get res.page_uuid in
  let nested =
    Option.get (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid nested_id)))
  in
  let home = Option.get (Ldb.get_page (db_of conn) (String "Home")) in
  let project = Option.get (Ldb.get_page (db_of conn) (String "Project A")) in
  let topic =
    match List.of_seq (datoms (db_of conn) Avet ~a:"db/ident" ~v:(Keyword "user.class/Topic") ()) with
    | d :: _ -> d.e
    | [] -> failwith "topic class missing"
  in
  let block_id = Common_uuid.new_block_id () in
  let home_uuid = uuid_of home in
  with_transact_pipeline (fun () ->
      cli_apply conn
        [ cli_insert_input_op
            [ cli_block_wire block_id "See [[project a]] and [[Namespace/Child]]" [] ]
            home_uuid
        ; cli_op "batch-set-property"
            [ Wire.Array [ Wire.Uuid block_id ]; Wire.Keyword "block/tags"
            ; Wire.Int topic; Wire.kw_map [] ] ];
      let entid_of_ident ident =
        match List.of_seq (datoms (db_of conn) Avet ~a:"db/ident" ~v:(Keyword ident) ()) with
        | d :: _ -> d.e
        | [] -> -1
      in
      Alcotest.(check (list int)) "cli canonical initial refs"
        (List.sort compare [ project.id; nested.id; topic; entid_of_ident "block/tags" ])
        (refs_sorted (db_of conn) block_id);
      cli_apply conn
        [ cli_op "batch-delete-property-value"
            [ Wire.Array [ Wire.Uuid block_id ]; Wire.Keyword "block/tags"; Wire.Int topic ] ];
      Alcotest.(check (list int)) "cli canonical refs survive tag removal rebuild"
        (List.sort compare [ project.id; nested.id ])
        (refs_sorted (db_of conn) block_id);
      Alcotest.(check (option string)) "cli canonical raw title rewritten to uuid links"
        (Some (Printf.sprintf "See [[%s]] and [[%s]]" (uuid_of project) nested_id))
        (raw_title_of_uuid (db_of conn) block_id);
      cli_apply conn
        [ cli_op "save-block"
            [ Wire.kw_map
                [ "block/uuid", Wire.Uuid block_id; "block/title", Wire.String "Plain" ]
            ; Wire.kw_map [] ]
        ; cli_op "batch-set-property"
            [ Wire.Array [ Wire.Uuid block_id ]; Wire.Keyword "block/tags"
            ; Wire.Int topic; Wire.kw_map [] ] ];
      Alcotest.(check (list int)) "cli canonical plain save keeps only tag refs"
        (List.sort compare [ topic; entid_of_ident "block/tags" ])
        (refs_sorted (db_of conn) block_id))

let test_cli_ideographic_comma_tags () =
  let conn = Db_test_util.create_pipeline_conn_with_blocks
    ~pages_and_blocks:[ Db_test_util.
      { page = { default_page with pg_title = Some "Home" }; blocks = [] } ] () in
  let home = Option.get (Ldb.get_page (db_of conn) (String "Home")) in
  let uuid () = Common_uuid.new_block_id () in
  let first = uuid () and pair = uuid () and trailing = uuid () and repeated = uuid () in
  let prose = uuid () and separators = uuid () in
  let nested = uuid () and quoted = uuid () and adjacent = uuid () in
  let mixed = uuid () and code = uuid () and ordinary = uuid () and bracketed = uuid () in
  with_transact_pipeline (fun () ->
      cli_apply conn
        [ cli_insert_input_op
            [ cli_block_wire first "First" []
            ; cli_block_wire pair "#Red、#Blue" []
            ; cli_block_wire trailing "#Red、" []
            ; cli_block_wire repeated "😀 #藍、#藍、" []
            ; cli_block_wire code "`#Code、#Example`" []
            ; cli_block_wire mixed "#Red、#Blue `foo、#Red、bar`" []
            ; cli_block_wire ordinary "#Red #Blue" []
            ; cli_block_wire nested "😀 #Red、#Blue **`foo、#Red、bar`**" []
            ; cli_block_wire quoted "\"#Red、#Blue\"" []
            ; cli_block_wire adjacent "#[[Red Sky]]、#Blue" []
            ; cli_block_wire prose "#Red、説明、#Blue" []
            ; cli_block_wire separators "#Red、#Blue #Blue" []
            ; cli_block_wire bracketed "#[[Red、Blue sky]]" [] ]
            (uuid_of home) ];
      let db = db_of conn in
      let check_block id expected title =
        let block = Option.get (entity db (Lookup_ref ("block/uuid", Uuid id))) in
        let tags = Ldb.ref_ents block "block/tags" in
        let names = List.map (fun tag -> Option.get (Ldb.string_value tag "block/title")) tags in
        Alcotest.(check (list string)) "tag names" expected (List.sort String.compare names);
        let tag_ref name =
          let tag = List.find (fun t -> Ldb.string_value t "block/title" = Some name) tags in
          "#" ^ Page_ref.to_page_ref (uuid_of tag)
        in
        Alcotest.(check (option string)) "canonical title preserves punctuation"
          (Some (title tag_ref)) (raw_block_title db (Some block))
      in
      check_block first [] (fun _ -> "First");
      check_block pair ["Blue"; "Red"] (fun tag -> tag "Red" ^ "、" ^ tag "Blue");
      check_block trailing ["Red"] (fun tag -> tag "Red" ^ "、");
      check_block code [] (fun _ -> "`#Code、#Example`");
      check_block mixed ["Blue"; "Red"] (fun tag ->
          tag "Red" ^ "、" ^ tag "Blue" ^ " `foo、#Red、bar`");
      check_block ordinary ["Blue"; "Red"] (fun tag -> tag "Red" ^ " " ^ tag "Blue");
      check_block nested ["Blue"; "Red"] (fun tag ->
          "😀 " ^ tag "Red" ^ "、" ^ tag "Blue" ^ " **`foo、#Red、bar`**");
      check_block quoted ["Blue"; "Red"] (fun tag ->
          "\"" ^ tag "Red" ^ "、" ^ tag "Blue" ^ "\"");
      check_block adjacent ["Blue"; "Red Sky"] (fun tag -> tag "Red Sky" ^ "、" ^ tag "Blue");
      check_block prose ["Blue"; "Red"] (fun tag -> tag "Red" ^ "、説明、" ^ tag "Blue");
      check_block separators ["Blue"; "Red"] (fun tag ->
          tag "Red" ^ "、" ^ tag "Blue" ^ " " ^ tag "Blue");
      check_block bracketed ["Red、Blue sky"] (fun tag -> tag "Red、Blue sky");
      check_block repeated ["藍"] (fun tag -> "😀 " ^ tag "藍" ^ "、" ^ tag "藍" ^ "、"))

(* ---------- cli-input-matches-desktop-db-editor -----------------------
   Master compares each input result with db-editor-handler/wrap-parse-block.
   LUI's input path itself uses the same shared parser as parse-block, so the
   oracle is redundant here; assert the observable canonical raw title,
   heading/display-type/code-lang and ref behavior directly. *)
let test_cli_input_matches_desktop_db_editor () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "Home" }; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Alpha" }; blocks = [] } ]
      ()
  in
  let home = Option.get (Ldb.get_page (db_of conn) (String "Home")) in
  let alpha = Option.get (Ldb.get_page (db_of conn) (String "Alpha")) in
  let alpha_link = Page_ref.to_page_ref (uuid_of alpha) in
  with_transact_pipeline (fun () ->
      List.iter
        (fun (title, expected_raw, heading, display_type, code_lang, alpha_ref) ->
          let id = Common_uuid.new_block_id () in
          cli_apply conn
            [ cli_insert_input_op [ cli_block_wire id title [] ] (uuid_of home) ];
          let block =
            Option.get
              (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid id)))
          in
          Alcotest.(check (option string)) (title ^ " canonical raw title")
            (Some expected_raw) (raw_block_title (db_of conn) (Some block));
          check (title ^ " heading")
            (Ldb.value block "logseq.property/heading" = heading);
          check (title ^ " display-type")
            (Ldb.value block "logseq.property.node/display-type" = display_type);
          check (title ^ " code-lang")
            (Ldb.value block "logseq.property.code/lang" = code_lang);
          check (title ^ " alpha ref")
            (List.mem alpha.id (refs_sorted (db_of conn) id) = alpha_ref))
        [ ( "Created [[Alpha]]"
          , "Created " ^ alpha_link
          , None, None, None, true )
        ; ( "## Heading [[Alpha]]"
          , "Heading " ^ alpha_link
          , Some (Int64 2L), None, None, true )
        ; ( "```clojure\n[[Alpha]]\n```"
          , "[[Alpha]]"
          , None, Some (Keyword "code"), Some (String "clojure"), false )
        ; ( "$$E=mc^2$$"
          , "E=mc^2"
          , None, Some (Keyword "math"), None, false ) ];
      (* Inline hashtags resolve to a class and canonicalize to #[[uuid]]. *)
      let tag_block_id = Common_uuid.new_block_id () in
      cli_apply conn
        [ cli_insert_input_op
            [ cli_block_wire tag_block_id "note #InlineTag" [] ]
            (uuid_of home) ];
      let tagged =
        Option.get
          (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid tag_block_id)))
      in
      (match Ldb.ref_ents tagged "block/tags" with
       | tag :: _ ->
           check "inline tag title"
             (Ldb.string_value tag "block/title" = Some "InlineTag");
           Alcotest.(check (option string)) "inline tag canonical raw title"
             (Some ("note #" ^ Page_ref.to_page_ref (uuid_of tag)))
             (raw_block_title (db_of conn) (Some tagged));
           check "inline tag is a content ref"
             (List.mem tag.id (refs_sorted (db_of conn) tag_block_id))
       | [] -> check "inline tag created" false);
      (* Saves use the same parser and namespace refs resolve to their leaf
         page without materializing a uuid-titled page. *)
      let edit_id = Common_uuid.new_block_id () in
      cli_apply conn
        [ cli_insert_input_op [ cli_block_wire edit_id "old" [] ] (uuid_of home) ];
      cli_apply conn [ cli_save_input_op edit_id "## Updated [[Alpha]]" [] ];
      Alcotest.(check (option string)) "save canonical heading raw title"
        (Some ("Updated " ^ alpha_link))
        (raw_title_of_uuid (db_of conn) edit_id);
      let edited =
        Option.get
          (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid edit_id)))
      in
      check "save heading level"
        (Ldb.value edited "logseq.property/heading" = Some (Int64 2L));
      check "save alpha ref"
        (List.mem alpha.id (refs_sorted (db_of conn) edit_id));
      cli_apply conn [ cli_save_input_op edit_id "[[Namespace/Child]]" [] ];
      let child =
        match Ldb.get_page (db_of conn) (String "Namespace/Child") with
        | Some child -> child
        | None -> failwith "Namespace/Child was not created"
      in
      Alcotest.(check (option string)) "namespace save canonical raw title"
        (Some (Page_ref.to_page_ref (uuid_of child)))
        (raw_title_of_uuid (db_of conn) edit_id);
      check "namespace save refs the leaf page"
        (List.mem child.id (refs_sorted (db_of conn) edit_id));
      (* An existing code display type is inherited by partial input saves,
         so the shell-looking title remains literal and refs stay disabled. *)
      let code_id = Common_uuid.new_block_id () in
      cli_apply conn
        [ cli_insert_input_op [ cli_block_wire code_id "```\nplain\n```" [] ]
            (uuid_of home) ];
      cli_apply conn [ cli_save_input_op code_id "# shell [[Alpha]]" [] ];
      let code_block =
        Option.get
          (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid code_id)))
      in
      Alcotest.(check (option string)) "code display save remains literal"
        (Some "# shell [[Alpha]]")
        (raw_block_title (db_of conn) (Some code_block));
      check "code display type survives input save"
        (Ldb.value code_block "logseq.property.node/display-type"
         = Some (Keyword "code"));
      check "code display save parses no heading"
        (Ldb.value code_block "logseq.property/heading" = None);
      check "code display save has no alpha content ref"
        (not (List.mem alpha.id (refs_sorted (db_of conn) code_id))))

(* ---------- cli-dry-run-uses-live-parser-without-committing ----------
   cljs input.cljs apply-ops! maps {:preview? true} onto a
   [:logseq.outliner/preview-ops [ops]] request; the OCaml caller
   constructs the preview-ops op directly. *)
let test_cli_dry_run_uses_live_parser_without_committing () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "Home" }; blocks = [] } ]
      ()
  in
  let home = Option.get (Ldb.get_page (db_of conn) (String "Home")) in
  let id = Common_uuid.new_block_id () in
  let inner_ops =
    [ cli_insert_input_op
        [ cli_block_wire id "note #PreviewTag [[PreviewPage]]" [] ]
        (uuid_of home) ]
  in
  let plan =
    Outliner_op.apply_ops conn
      (Wire.Array
         [ Wire.Array
             [ Wire.Keyword "logseq.outliner/preview-ops"; Wire.Array [ Wire.Array inner_ops ] ] ])
      (Wire.Map [])
  in
  let pages =
    match plan with
    | Wire.Map kvs ->
        (match List.assoc_opt (Wire.Keyword "would-create-pages") kvs with
         | Some (Wire.Array xs | Wire.List xs) ->
             List.filter_map (fun w -> match w with Wire.String s -> Some s | _ -> None) xs
         | _ -> [])
    | _ -> []
  in
  Alcotest.(check (list string)) "cli dry-run would-create pages"
    (List.sort compare [ "PreviewTag"; "PreviewPage" ])
    (List.sort compare pages);
  check "cli dry-run does not commit the block"
    (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid id)) = None)

(* ---------- cli-preview-rejects-recycled-named-property-values ---------- *)
let test_cli_preview_rejects_recycled_named_property_values () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~properties: [ "p", { Db_test_util.default_property with p_type = "node" } ]
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "Home" }; blocks = [] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Gone" }; blocks = [] } ]
      ()
  in
  let gone = Option.get (Ldb.get_page (db_of conn) (String "Gone")) in
  let home = Option.get (Ldb.get_page (db_of conn) (String "Home")) in
  let id = Common_uuid.new_block_id () in
  let deleted_at = Int64.of_float (Unix.gettimeofday () *. 1000.) in
  ignore
    (transact conn
       [ ent_op gone.id
           [ "logseq.property/deleted-at", ov (Int64 deleted_at) ] ]);
  let inner_ops =
    [ cli_insert_input_op [ cli_block_wire id "Preview" [] ] (uuid_of home)
    ; cli_op "batch-set-property"
        [ Wire.Array [ Wire.Uuid id ]; Wire.Keyword "user.property/p"
        ; Wire.Array [ Wire.Keyword "block/name"; Wire.String "gone" ]; Wire.kw_map [] ] ]
  in
  let raised =
    try
      ignore
        (Outliner_op.apply_ops conn
           (Wire.Array
              [ Wire.Array
                  [ Wire.Keyword "logseq.outliner/preview-ops"; Wire.Array [ Wire.Array inner_ops ] ] ])
           (Wire.Map []));
      false
    with _ -> true
  in
  check "cli preview rejects recycled named property value" raised;
  let gone_after = Option.get (entity (db_of conn) (Entity_id gone.id)) in
  check "cli preview leaves recycled page untouched"
    (match Ldb.value gone_after "logseq.property/deleted-at" with
     | Some (Int64 v) -> v = deleted_at
     | _ -> false);
  check "cli preview does not commit the block"
    (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid id)) = None)

(* ---------- apply-template-weekly-journal-refs-test ----------
   Same :template-blocks derivation note as the today/tomorrow variants:
   OCaml apply_template_op derives the block maps itself, so the op is
   applied with empty opts. cljs date-time-util/journal-day-plus becomes
   civil day arithmetic over the local midnight of the day int. ---- *)
let add_journal_days (day : int) (n : int) : int =
  Date_time_util.date_to_int
    (Date_time_util.plus Date_time_util.Days n
       (Date_time_util.journal_day_to_local_ms day))

let test_apply_template_weekly_journal_refs_test () =
  let today = ms_to_journal_day (Date_time_util.time_ms ()) in
  let headings =
    { Db_test_util.default_block with b_title = Some "## <%today%>" }
    :: List.init 6 (fun i ->
           { Db_test_util.default_block with
             b_title = Some (Printf.sprintf "## <%%in %d days%%>" (i + 1)) })
  in
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some today }
            ; blocks = [ { default_block with b_title = Some "target block" } ] }
        ; Db_test_util.
            { page = { default_page with pg_title = Some "Templates" }
            ; blocks =
                [ { default_block with
                    b_title = Some "template root"
                  ; b_children = headings } ] } ]
      ()
  in
  let template_root =
    Option.get
      (Db_test_util.find_block_by_content (db_of conn) "template root")
  in
  let target_block =
    Option.get
      (Db_test_util.find_block_by_content (db_of conn) "target block")
  in
  with_transact_pipeline (fun () ->
      ignore
        (Outliner_op.apply_ops conn
           (Wire.List
              [ Wire.List
                  [ Wire.Keyword "apply-template"
                  ; Wire.List
                      [ Wire.Uuid (uuid_of template_root)
                      ; Wire.Uuid (uuid_of target_block)
                      ; Wire.Map [] ] ] ])
           (Wire.Map []));
      for n = 0 to 6 do
        let day = add_journal_days today n in
        match
          Db_test_util.find_journal_by_journal_day (db_of conn) day
        with
        | None ->
            check
              (Printf.sprintf "weekly-template journal for %d exists" day)
              false
        | Some journal ->
            check
              (Printf.sprintf "weekly-template journal for %d exists" day)
              true;
            let expected_raw =
              "## " ^ Page_ref.to_page_ref (uuid_of journal)
            in
            (match
               Db_test_util.find_block_by_content (db_of conn) expected_raw
             with
             | Some inserted ->
                 check
                   (Printf.sprintf "weekly-template day+%d inserted exists" n)
                   true;
                 check
                   (Printf.sprintf "weekly-template day+%d raw-title" n)
                   (raw_block_title (db_of conn) (Some inserted)
                    = Some expected_raw);
                 check
                   (Printf.sprintf "weekly-template day+%d resolved title" n)
                   (ent_title inserted
                    = Some
                        ("## "
                         ^ Page_ref.to_page_ref
                             (Option.get (ent_title journal))));
                 check
                   (Printf.sprintf "weekly-template day+%d refs" n)
                   (List.map uuid_of (Ldb.ref_ents inserted "block/refs")
                    = [ uuid_of journal ])
             | None ->
                 check
                   (Printf.sprintf "weekly-template day+%d inserted exists" n)
                   false)
      done)

(* ---------- repeating-task-completion-rebuilds-journal-refs-test ----------
   cljs pins t/now to 2026-11-08 12:00; repeat-type.plus reschedules from
   the stored datetime rather than the completion time, so the real clock
   is used here and the expected days are day0 + 7/14 civil days (same
   adaptation as journal-tag-template-applied-on-repeating-task-reschedule).
   cljs :build/properties for the repeat props becomes plain txs — same
   datoms — as in the other reschedule test. ---- *)

(* cljs complete-task-with-cli-ops! — input-helper/apply-ops! over
   batch-set-property ops. The cljs helper associates :outliner-op
   :apply-outliner-ops for multi-op batches; cli_apply does the same so the
   final batch commit runs the refs pipeline. *)
let complete_task_with_cli_ops conn (task : entity) =
  cli_apply conn
    [ cli_op "batch-set-property"
        [ Wire.Array [ Wire.Uuid (uuid_of task) ]; Wire.Keyword "block/tags"
        ; Wire.Keyword "logseq.class/Task"; Wire.kw_map [] ]
    ; cli_op "batch-set-property"
        [ Wire.Array [ Wire.Uuid (uuid_of task) ]
        ; Wire.Keyword "logseq.property/status"
        ; Wire.Keyword "logseq.property/status.done"; Wire.kw_map [] ] ]

(* The db_test_util initial data carries only the recur-unit.day and
   repeat-type.double-plus closed values and no temporal-property ident
   (db_test_util is shared harness; cljs initial data has every built-in).
   Seed the missing built-ins here with the same shapes the harness
   closed_value/property_ident helpers emit. *)
let ensure_repeat_builtins conn =
  let cv parent_ident ident title =
    Datascript.Entity
      { db_id = None
      ; attrs =
          [ "db/ident", One_value (Keyword ident)
          ; "block/closed-value-property", One_value (Ref_to (Ident parent_ident))
          ; "logseq.property/created-from-property", One_value (Ref_to (Ident parent_ident))
          ; "block/page", One_value (Ref_to (Ident parent_ident))
          ; "block/parent", One_value (Ref_to (Ident parent_ident))
          ; "block/order", One_value (String "a0")
          ; "block/uuid",
            One_value (Uuid (Common_uuid.gen_uuid "db-ident-block-uuid" ident))
          ; "block/title", One_value (String title)
          ; "block/created-at", One_value (Int64 1700000000000L)
          ; "block/updated-at", One_value (Int64 1700000000000L) ] }
  in
  let ensure ident tx =
    if entity (db_of conn) (Ident ident) = None then
      ignore (Datascript.transact_conn conn [ tx ])
  in
  ensure "logseq.property.repeat/temporal-property"
    (Datascript.Entity
       { db_id = None
       ; attrs =
           [ "db/ident", One_value (Keyword "logseq.property.repeat/temporal-property")
           ; "block/tags", One_value (Ref_to (Ident "logseq.class/Property"))
           ; "logseq.property/built-in?", One_value (Bool true)
           ; "logseq.property/type", One_value (Keyword "property")
           ; "logseq.property/hide?", One_value (Bool true)
           ; "db/valueType", One_value (Keyword "db.type/ref")
           ; "db/cardinality", One_value (Keyword "db.cardinality/one")
           ; "block/uuid",
             One_value
               (Uuid
                  (Common_uuid.gen_uuid "db-ident-block-uuid"
                     "logseq.property.repeat/temporal-property"))
           ; "block/name", One_value (String "repeating temporal property")
           ; "block/title", One_value (String "Repeating Temporal Property")
           ; "block/created-at", One_value (Int64 1700000000000L)
           ; "block/updated-at", One_value (Int64 1700000000000L) ] });
  ensure "logseq.property.repeat/recur-unit.week"
    (cv "logseq.property.repeat/recur-unit"
       "logseq.property.repeat/recur-unit.week" "Week");
  ensure "logseq.property.repeat/repeat-type.plus"
    (cv "logseq.property.repeat/repeat-type"
       "logseq.property.repeat/repeat-type.plus" "Plus")

let repeating_task_conn ~(property : string) ~(existing_journals : bool)
    ~(scheduled_ms : int64) ~(day0 : int) ~(day1 : int) : conn * entity =
  let journal_pages =
    if existing_journals then
      [ Db_test_util.
          { page = { default_page with pg_journal = Some day0 }; blocks = [] }
      ; Db_test_util.
          { page = { default_page with pg_journal = Some day1 }; blocks = [] } ]
    else []
  in
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        (Db_test_util.
           { page = { default_page with pg_title = Some "Inbox" }
           ; blocks =
               [ { default_block with
                   b_title = Some "weekly chore"
                 ; b_tags = [ "logseq.class/Task" ] } ] }
         :: journal_pages)
      ()
  in
  ensure_repeat_builtins conn;
  let task =
    Option.get
      (Db_test_util.find_block_by_content (db_of conn) "weekly chore")
  in
  let now_i = Int64.to_int scheduled_ms in
  let recur_uuid = Common_uuid.new_block_id () in
  ignore
    (Datascript.transact_conn conn
       [ Datascript.Entity
           { db_id = Some (Datascript.Temp_id "recur-freq")
           ; attrs =
               [ "block/uuid", One_value (Uuid recur_uuid)
               ; "block/page", One_value (Ref_to (Entity_id task.id))
               ; "block/parent", One_value (Ref_to (Entity_id task.id))
               ; "block/order", One_value (String "a1")
               ; "block/created-at", One_value (Int64 (Int64.of_int now_i))
               ; "block/updated-at", One_value (Int64 (Int64.of_int now_i))
               ; "logseq.property/created-from-property",
                 One_value (Ref_to (Ident "logseq.property.repeat/recur-frequency"))
               ; "logseq.property/value", One_value (Int64 1L) ] }
       ; ent_op task.id
           [ "logseq.property/status",
             ref_ent_attr (Ident "logseq.property/status.todo")
           ; property, ov (Int64 scheduled_ms)
           ; "logseq.property.repeat/repeated?", ov (Bool true)
           ; "logseq.property.repeat/recur-frequency",
             ref_ent_attr (Temp_id "recur-freq")
           ; "logseq.property.repeat/recur-unit",
             ref_ent_attr
               (Ident "logseq.property.repeat/recur-unit.week") ]
       ; add task.id "logseq.property.repeat/repeat-type"
            (Ref_to (Ident "logseq.property.repeat/repeat-type.plus"))
       ; add task.id "logseq.property.repeat/temporal-property"
            (Ref_to (Ident property)) ]);
  (conn, task)

let journal_days_of_refs (db : db) (task_id : entity_id) : int list =
  match entity db (Entity_id task_id) with
  | None -> []
  | Some task ->
      Ldb.ref_ents task "block/refs"
      |> List.filter_map (fun (r : entity) ->
             match Ldb.value r "block/journal-day" with
             | Some (Int64 d) -> Some (Int64.to_int d)
             | _ -> None)
      |> List.sort_uniq compare

let test_repeating_task_completion_rebuilds_journal_refs_test () =
  List.iter
    (fun property ->
      List.iter
        (fun existing_journals ->
          let label =
            Printf.sprintf "%s, existing journals: %b" property
              existing_journals
          in
          let scheduled_ms = Date_time_util.time_ms () in
          let day0 = ms_to_journal_day scheduled_ms in
          let day1 = add_journal_days day0 7 in
          let day2 = add_journal_days day0 14 in
          let conn, task =
            repeating_task_conn ~property ~existing_journals ~scheduled_ms
              ~day0 ~day1
          in
          with_transact_pipeline (fun () ->
              (* Saving once establishes the starting refs when the old
                 journal exists. *)
              save_block_bang conn
                [ "db/id", Int64 (Int64.of_int task.id)
                ; "block/uuid", Uuid (uuid_of task)
                ; "block/title", String "weekly chore" ]
                ();
              check
                (label ^ ": initial refs")
                (journal_days_of_refs (db_of conn) task.id
                 = if existing_journals then [ day0 ] else []);
              List.iter
                (fun (previous_day, next_day) ->
                  complete_task_with_cli_ops conn task;
                  let updated_task =
                    Option.get (entity (db_of conn) (Entity_id task.id))
                  in
                  let next_journal =
                    Db_test_util.find_journal_by_journal_day (db_of conn)
                      next_day
                  in
                  let previous_journal =
                    Db_test_util.find_journal_by_journal_day (db_of conn)
                      previous_day
                  in
                  check
                    (label ^ ": property rescheduled to next day")
                    (match Ldb.value updated_task property with
                     | Some (Int64 ms) -> ms_to_journal_day ms = next_day
                     | _ -> false);
                  check
                    (label ^ ": status returns to todo")
                    (match Ldb.ref_ent updated_task "logseq.property/status" with
                     | Some s ->
                         Ldb.ident_of s = Some "logseq.property/status.todo"
                     | None -> false);
                  check
                    (label ^ ": refs follow the rescheduled date immediately")
                    (journal_days_of_refs (db_of conn) task.id = [ next_day ]);
                  (match next_journal with
                   | Some j ->
                       check
                         (label ^ ": next journal lists the task")
                         (List.mem task.id (linked_ref_ids (db_of conn) j))
                   | None ->
                       check
                         (label ^ ": next journal lists the task") false);
                  match previous_journal with
                  | Some j ->
                      check
                        (label ^ ": previous journal drops the task")
                        (not (List.mem task.id (linked_ref_ids (db_of conn) j)))
                  | None -> ())
                [ day0, day1; day1, day2 ]))
        [ false; true ])
    [ "logseq.property/scheduled"; "logseq.property/deadline" ]

(* ---------- repeating-task-keeps-content-journal-refs-test ---------- *)
let test_repeating_task_keeps_content_journal_refs_test () =
  let scheduled_ms = Date_time_util.time_ms () in
  let day0 = ms_to_journal_day scheduled_ms in
  let day1 = add_journal_days day0 7 in
  let conn, task =
    repeating_task_conn ~property:"logseq.property/scheduled"
      ~existing_journals:true ~scheduled_ms ~day0 ~day1
  in
  let old_journal =
    Option.get
      (Db_test_util.find_journal_by_journal_day (db_of conn) day0)
  in
  with_transact_pipeline (fun () ->
      save_block_bang conn
        [ "db/id", Int64 (Int64.of_int task.id)
        ; "block/uuid", Uuid (uuid_of task)
        ; "block/title",
          String ("weekly chore " ^ Page_ref.to_page_ref (uuid_of old_journal)) ]
        ();
      complete_task_with_cli_ops conn task;
      let next_journal =
        Db_test_util.find_journal_by_journal_day (db_of conn) day1
      in
      check "content journal refs kept alongside rescheduled ref"
        (journal_days_of_refs (db_of conn) task.id = [ day0; day1 ]);
      check "the title still references the old journal"
        (List.mem task.id (linked_ref_ids (db_of conn) old_journal));
      match next_journal with
      | Some j ->
          check "the next journal lists the task"
            (List.mem task.id (linked_ref_ids (db_of conn) j))
      | None -> check "the next journal lists the task" false)

(* ---------- import-ordinary-page-does-not-merge-into-older-journal-with-same-title-test
   ---- *)
let test_import_ordinary_page_does_not_merge_into_older_journal_with_same_title_test
    () =
  let page_uuid = Common_uuid.new_block_id () in
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some 20241218 }
            ; blocks = [] }
        ; Db_test_util.
            { page =
                { default_page with
                  pg_title = Some "Dec 18th, 2024"
                ; pg_uuid = Some page_uuid }
            ; blocks = [] } ]
      ()
  in
  let journal =
    Option.get (Ldb.get_journal_page_by_day (db_of conn) 20241218)
  in
  let export_map =
    Datascript.Map
      [ ( Datascript.Keyword "pages-and-blocks"
        , Vector
            [ Datascript.Map
                [ ( Datascript.Keyword "page"
                  , Datascript.Map
                      [ Datascript.Keyword "block/title", String "Dec 18th, 2024" ] )
                ; ( Datascript.Keyword "blocks"
                  , Vector
                      [ Datascript.Map
                          [ Datascript.Keyword "block/title",
                            String "imported ordinary page block" ] ] ) ] ] ) ]
  in
  with_transact_pipeline (fun () ->
      match Sqlite_export.build_import export_map (db_of conn) None with
      | Error e -> check ("import builds: " ^ e) false
      | Ok txs ->
          ignore
            (transact
               ~tx_meta:[ "logseq.db.sqlite.export/imported-data?", Bool true ]
               conn
               (Sqlite_build.tx_ops_of_values (db_of conn)
                  (Sqlite_export.import_tx_data txs)));
          (match
             Db_test_util.find_block_by_content (db_of conn)
               "imported ordinary page block"
           with
           | None -> check "imported block exists" false
           | Some imported ->
               check "imported block exists" true;
               let imported_page_uuid =
                 match ref_ent_of imported "block/page" with
                 | Some p -> uuid_of p
                 | None -> ""
               in
               check "ordinary-page import matches the non-journal page"
                 (imported_page_uuid = page_uuid);
               check "import does not merge into the older journal"
                 (imported_page_uuid <> uuid_of journal)))

(* ---------- converting-namespaced-page-to-property-is-refused-before-write-test
   cljs ex-data {:type :notification :payload {:i18n-key ...}} is the
   OCaml Outliner_validate.Notification wire map. ---- *)
let convert_page_to_property_error conn (page : entity) (property_name : string)
    : Wire.t option =
  try
    ignore
      (Outliner_property.upsert_property conn None
         (Wire.Map [ Wire.Keyword "logseq.property/type", Wire.Keyword "default" ])
         ~property_name:(Some property_name)
         ~properties:[ "db/id", Wire.Int page.id ]);
    None
  with
  | Outliner_validate.Notification w -> Some w

let notification_i18n_key (w : Wire.t) : string option =
  match Wire.get "payload" w with
  | Some payload ->
      (match Wire.get "i18n-key" payload with
       | Some (Wire.Keyword k) -> Some k
       | _ -> None)
  | None -> None

let test_converting_namespaced_page_to_property_is_refused_before_write_test
    () =
  let conn = Db_test_util.create_pipeline_conn () in
  let _, bar_uuid =
    Outliner_page.create_bang conn "Foo/Bar"
      ~opts:(fun () ->
        Outliner_page.create (db_of conn) "Foo/Bar" ~split_namespace:true ())
      ()
  in
  let bar =
    Option.get
      (entity (db_of conn)
         (Lookup_ref ("block/uuid", Uuid (Option.get bar_uuid))))
  in
  let foo = Option.get (Ldb.get_page (db_of conn) (String "foo")) in
  check "namespace child has a parent"
    (ref_ent_of bar "block/parent" <> None);
  check "namespace root is parented under Library"
    (ref_ent_of foo "block/parent" <> None);
  with_transact_pipeline (fun () ->
      List.iter
        (fun (page, name, label) ->
          let err = convert_page_to_property_error conn page name in
          check (label ^ ": conversion refused") (err <> None);
          check (label ^ ": refused with the namespaced i18n key")
            (match err with
             | Some w ->
                 notification_i18n_key w
                 = Some "page.convert/page-to-property-namespaced"
             | None -> false);
          let page' = Option.get (entity (db_of conn) (Entity_id page.id)) in
          check (label ^ ": still an internal page")
            (Entity_util.internal_page page');
          check (label ^ ": not converted to a property")
            (not (Ldb.is_property page'));
          check (label ^ ": block/name untouched")
            (Ldb.string_value page' "block/name" <> None))
        [ bar, "Bar", "namespace child Bar"; foo, "Foo", "namespace root Foo" ])

(* ---------- converting-plain-page-to-property-still-works-with-pipeline-test
   ---- *)
let test_converting_plain_page_to_property_still_works_with_pipeline_test () =
  let conn = Db_test_util.create_pipeline_conn () in
  let _, page_uuid = Outliner_page.create_bang conn "PlainPage" () in
  let page =
    Option.get
      (entity (db_of conn)
         (Lookup_ref ("block/uuid", Uuid (Option.get page_uuid))))
  in
  check "plain page has no parent" (ref_ent_of page "block/parent" = None);
  with_transact_pipeline (fun () ->
      let property =
        Outliner_property.upsert_property conn None
          (Wire.Map [ Wire.Keyword "logseq.property/type", Wire.Keyword "default" ])
          ~property_name:(Some "PlainPage")
          ~properties:[ "db/id", Wire.Int page.id ]
      in
      let converted = Option.get (entity (db_of conn) (Entity_id page.id)) in
      check "upsert returns a property" (Ldb.is_property property);
      check "converted page is a property" (Ldb.is_property converted);
      check "converted page is no longer an internal page"
        (not (Entity_util.internal_page converted));
      check "conversion keeps the same entity" (converted.id = page.id);
      check "converted property keeps block/name"
        (Ldb.string_value converted "block/name" <> None))

(* ---------- user-page-is-created-only-by-a-tx-that-references-it-test ---- *)

(* base64url-encode (url-safe alphabet, no padding) — inverse of
   Worker_util.decode_base64url *)
let encode_base64url (s : string) : string =
  let alpha =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
  in
  let n = String.length s in
  let b = Buffer.create (((n + 2) / 3) * 4) in
  let byte i = if i < n then Char.code s.[i] else 0 in
  let rec loop i =
    if i < n then begin
      let bits = (byte i lsl 16) lor (byte (i + 1) lsl 8) lor byte (i + 2) in
      let rem = n - i in
      let nchars = if rem >= 3 then 4 else rem + 1 in
      for k = 0 to nchars - 1 do
        Buffer.add_char b alpha.[(bits lsr (18 - (6 * k))) land 63]
      done;
      loop (i + 3)
    end
  in
  loop 0;
  Buffer.contents b

let test_user_page_is_created_only_by_a_tx_that_references_it_test () =
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_title = Some "page1" }
            ; blocks = [ { default_block with b_title = Some "target" } ] } ]
      ()
  in
  let user_uuid = "11111111-2222-3333-4444-555555555555" in
  let payload =
    Printf.sprintf
      "{\"sub\":\"%s\",\"cognito:username\":\"member\",\"email\":\"member@example.com\"}"
      user_uuid
  in
  let id_token = "header." ^ encode_base64url payload ^ ".signature" in
  let target =
    Option.get (Db_test_util.find_block_by_content (db_of conn) "target")
  in
  let inserted_uuid = Common_uuid.new_block_id () in
  let prev_token = Hashtbl.find_opt Worker_state.app_state "auth/id-token" in
  Hashtbl.replace Worker_state.app_state "auth/id-token"
    (Wire.String id_token);
  Fun.protect
    ~finally:(fun () ->
      match prev_token with
      | Some t -> Hashtbl.replace Worker_state.app_state "auth/id-token" t
      | None -> Hashtbl.remove Worker_state.app_state "auth/id-token")
    (fun () ->
      with_transact_pipeline (fun () ->
          ignore
            (transact
               ~tx_meta:[ "persist-op?", Bool false ]
               conn
               [ Entity
                   { db_id = None
                   ; attrs =
                       [ "db/ident", One_value (Keyword "logseq.kv/graph-remote?")
                       ; "kv/value", One_value (Bool true) ] } ]));
      check "a tx without new blocks must not create the user page"
        (entity (db_of conn) (Lookup_ref ("block/uuid", Uuid user_uuid))
         = None);
      let captured = ref None in
      let key =
        Datascript.listen conn "capture-user-page-tx"
          (fun r -> captured := Some r)
      in
      with_transact_pipeline (fun () ->
          ignore
            (Outliner_core.insert_blocks_conn conn
               [ Block_map.of_transit
                   (Wire.Map
                      [ Wire.Keyword "block/uuid", Wire.Uuid inserted_uuid
                      ; Wire.Keyword "block/title", Wire.String "inserted"
                      ; ( Wire.Keyword "block/page"
                        , Wire.Int
                            (match ref_ent_of target "block/page" with
                             | Some p -> p.id
                             | None -> 0) ) ]) ]
               (Block_map.of_entity target)
               { Outliner_core.default_insert_opts with
                 sibling = true; keep_uuid = true }
               Block_map.empty));
      Datascript.unlisten conn key;
      let user_page =
        entity (db_of conn) (Lookup_ref ("block/uuid", Uuid user_uuid))
      in
      (match user_page with
       | None ->
           check "user page created by the inserting tx" false;
           check "user page created in the same tx as its first reference"
             false
       | Some up ->
           let inserted =
             entity (db_of conn) (Lookup_ref ("block/uuid", Uuid inserted_uuid))
           in
           check "inserted block created-by-ref is the user page"
             (match inserted with
              | Some b ->
                  (match Ldb.ref_ent b "logseq.property/created-by-ref" with
                   | Some creator -> creator.id = up.id
                   | None -> false)
              | None -> false);
           check "user page created in the same tx as its first reference"
             (match !captured with
              | Some r ->
                  List.exists
                    (fun (d : datom) ->
                      d.e = up.id && d.a = "block/uuid" && d.added)
                    r.tx_data
              | None -> false)))

(* ---------- preferred-date-format-updates-all-journal-headings-test ----------
   Overlapping assertions already ported in
   journal-title-format-change-updates-stored-titles-and-names-test are not
   duplicated; this test covers the remaining master assertions: pre-change
   default-format stored titles, block/name following the format, CLI
   list-pages --journal-only, journal creation after the change, and the
   no-pipeline display-title part. cljs entity-plus (:block/title e) is a
   virtual display-title lookup with no OCaml analogue — the format-aware
   journal display title is asserted through Ldb.raw_title, which ports
   entity-plus :block/raw-title (documented divergence in the file
   header). ---- *)
let test_preferred_date_format_updates_all_journal_headings_test () =
  let days = [ 20261129; 20261128; 20261101; 20261015 ] in
  let conn =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        (List.map
           (fun day ->
             Db_test_util.
               { page = { default_page with pg_journal = Some day }
               ; blocks = [] })
           days)
      ()
  in
  let journals =
    List.map
      (fun day -> Option.get (Ldb.get_journal_page_by_day (db_of conn) day))
      days
  in
  let formatter = "yyyy-MM-dd" in
  let expected_titles =
    List.map (fun day -> Ldb.journal_title_of_day day formatter) days
  in
  let default_titles =
    List.map
      (fun day ->
        Ldb.journal_title_of_day day
          Date_time_util.default_journal_title_formatter)
      days
  in
  let current (e : entity) = Option.get (entity (db_of conn) (Entity_id e.id)) in
  check "pre-change stored titles use the default formatter"
    (List.map (fun j -> stored_title (db_of conn) (current j)) journals
     = List.map (fun t -> Some t) default_titles);
  with_transact_pipeline (fun () ->
      let journal_class =
        Option.get (entity (db_of conn) (Ident "logseq.class/Journal"))
      in
      ignore
        (Outliner_op.apply_ops_batch conn
           [ Wire.Array
               [ Wire.Keyword "set-block-property"
               ; Wire.Array
                   [ Wire.Uuid (uuid_of journal_class)
                   ; Wire.Keyword journal_format_attr
                   ; Wire.String formatter ] ] ]
           (Wire.Map []));
      check "stored titles follow the new format for every existing journal"
        (List.map (fun j -> stored_title (db_of conn) (current j)) journals
         = List.map (fun t -> Some t) expected_titles);
      check "block/name follows the new format"
        (List.map (fun j -> stored_name (current j)) journals
         = List.map (fun t -> Some t) expected_titles);
      let listed =
        match
          Endpoint_cli.cli_list_pages (db_of conn)
            (Some (Wire.Map [ Wire.Keyword "journal-only", Wire.Bool true ]))
        with
        | Wire.List pages ->
            List.filter_map
              (fun p ->
                match Wire.get "block/title" p with
                | Some (Wire.String s) -> Some s
                | _ -> None)
              pages
        | _ -> []
      in
      check "cli list-pages journal-only shows the new format"
        (List.sort compare listed = List.sort compare expected_titles);
      let _title, created_uuid =
        Outliner_page.create_bang conn "Dec 1st, 2026"
          ~opts:(fun () ->
            Outliner_page.create (db_of conn) "Dec 1st, 2026" ~journal:true ())
          ()
      in
      let created =
        Option.get
          (entity (db_of conn)
             (Lookup_ref ("block/uuid", Uuid (Option.get created_uuid))))
      in
      check "journal created after the change uses the new format title"
        (ent_title created = Some "2026-12-01");
      check "journal created after the change uses the new format name"
        (Ldb.string_value created "block/name" = Some "2026-12-01"));
  (* (testing "display headings follow the new format even if stored titles
      were not rewritten") — plain transact, no pipeline *)
  let conn2 =
    Db_test_util.create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ Db_test_util.
            { page = { default_page with pg_journal = Some 20261118 }
            ; blocks = [] } ]
      ()
  in
  let journal2 =
    Option.get (Ldb.get_journal_page_by_day (db_of conn2) 20261118)
  in
  ignore
    (Datascript.transact_conn conn2
       [ journal_class_format_tx formatter ]);
  let j2 = Option.get (entity (db_of conn2) (Entity_id journal2.id)) in
  check "unrewritten stored title keeps the default format"
    (stored_title (db_of conn2) j2 = Some "Nov 18th, 2026");
  check "display raw-title follows the new format without a rewrite"
    (Ldb.raw_title (db_of conn2) j2 = Some (String "2026-11-18"));
  check "block/name is unchanged without a rewrite"
    (stored_name j2
     = Some
         (Ldb.page_name_sanity_lc
            (Ldb.journal_title_of_day 20261118
               Date_time_util.default_journal_title_formatter)))

let test_cli_lookup_named_live_page_namespaces_and_recycled_ancestors () =
  let selector = Wire.Array [ Wire.Keyword "db/id"; Wire.Keyword "block/name" ] in
  let lookup_ids db name =
    match Endpoint_cli.lookup_named db "live-page" name selector with
    | Wire.Array rows ->
        List.filter_map
          (fun row ->
            match Wire.get "db/id" row with
            | Some (Wire.Int id) -> Some id
            | _ -> None)
          rows
    | _ -> []
  in
  let conn = Db_test_util.create_pipeline_conn () in
  let _t, nested_uuid =
    Outliner_page.create_bang conn "Projects/Alpha"
      ~opts:(fun () ->
        Outliner_page.create (db_of conn) "Projects/Alpha"
          ~split_namespace:true ())
      ()
  in
  let nested_alpha =
    Option.get
      (entity (db_of conn)
         (Lookup_ref ("block/uuid", Uuid (Option.get nested_uuid))))
  in
  let projects =
    Option.get (Ldb.ref_ent nested_alpha "block/parent")
  in
  let _t, root_uuid =
    Outliner_page.create_bang conn "Alpha"
      ~opts:(fun () -> Outliner_page.create (db_of conn) "Alpha" ())
      ()
  in
  let root_alpha =
    Option.get
      (entity (db_of conn)
         (Lookup_ref ("block/uuid", Uuid (Option.get root_uuid))))
  in
  check "namespace path resolves to nested page"
    (lookup_ids (db_of conn) "Projects/Alpha" = [ nested_alpha.id ]);
  check "bare name prefers root page over earlier nested page"
    (lookup_ids (db_of conn) "Alpha" = [ root_alpha.id ]);
  ignore
    (transact conn
       (Outliner_recycle.recycle_page_tx_data (db_of conn) projects ()));
  check "recycled ancestor excludes namespace path"
    (lookup_ids (db_of conn) "Projects/Alpha" = []);
  check "recycled ancestor still resolves live root page by bare name"
    (lookup_ids (db_of conn) "Alpha" = [ root_alpha.id ]);
  let conn2 = Db_test_util.create_pipeline_conn () in
  let _t, orphan_uuid =
    Outliner_page.create_bang conn2 "Projects/Alpha"
      ~opts:(fun () ->
        Outliner_page.create (db_of conn2) "Projects/Alpha"
          ~split_namespace:true ())
      ()
  in
  let orphan_alpha =
    Option.get
      (entity (db_of conn2)
         (Lookup_ref ("block/uuid", Uuid (Option.get orphan_uuid))))
  in
  let projects2 =
    Option.get (Ldb.ref_ent orphan_alpha "block/parent")
  in
  ignore
    (transact conn2
       (Outliner_recycle.recycle_page_tx_data (db_of conn2) projects2 ()));
  check "child under recycled ancestor is rejected by bare name when no live sibling exists"
    (lookup_ids (db_of conn2) "Alpha" = []);
  check "child under recycled ancestor is rejected by namespace path"
    (lookup_ids (db_of conn2) "Projects/Alpha" = []);
  let _t, live_nested_uuid =
    Outliner_page.create_bang conn2 "Work/Alpha"
      ~opts:(fun () ->
        Outliner_page.create (db_of conn2) "Work/Alpha"
          ~split_namespace:true ())
      ()
  in
  let live_nested_alpha =
    Option.get
      (entity (db_of conn2)
         (Lookup_ref ("block/uuid", Uuid (Option.get live_nested_uuid))))
  in
  check "bare name finds live nested page when another ancestor is recycled"
    (lookup_ids (db_of conn2) "Alpha" = [ live_nested_alpha.id ])


(* ---------- asset-inserted-under-library-stays-asset-block-test ---------- *)
let test_asset_inserted_under_library_stays_asset_block_test () =
  let conn = Db_test_util.create_pipeline_conn () in
  let library =
    match Ldb.get_library_page (db_of conn) with
    | Some l -> l
    | None -> failwith "Library page missing"
  in
  let asset_uuid = Common_uuid.new_block_id () in
  with_transact_pipeline (fun () ->
      let tx_result, _ =
        Outliner_core.insert_blocks (db_of conn)
          [ [ "block/uuid", Uuid asset_uuid
            ; "block/title", String "asset-under-library"
            ; "block/tags", Vector [ Keyword "logseq.class/Asset" ]
            ; "logseq.property.asset/type", String "txt"
            ; "logseq.property.asset/size", Int64 10L
            ; "logseq.property.asset/checksum", String "abc123" ] ]
          (Block_map.of_entity library)
          { Outliner_core.default_insert_opts with
            keep_uuid = true
          ; bottom = true
          ; outliner_op = Some "insert-blocks" }
      in
      ignore
        (transact ~tx_meta:[ "outliner-op", Keyword "insert-blocks" ]
           conn tx_result.tx_data));
  match entity (db_of conn) (Lookup_ref ("block/uuid", Uuid asset_uuid)) with
  | None -> Alcotest.fail "asset missing"
  | Some asset ->
      check "library asset keeps asset type"
        (Ldb.string_value asset "logseq.property.asset/type" = Some "txt");
      check "library asset remains in Library as a block"
        (match Ldb.ref_ent asset "block/page" with
         | Some page -> page.id = library.id
         | None -> false);
      check "library asset does not become a page"
        (Ldb.value asset "block/name" = None
         && not (Ldb.internal_page asset))

let cases : unit Alcotest.test_case list =
  [ Alcotest.test_case "page-to-block-repoints-descendants" `Quick test_page_to_block_repoints_descendants;
    Alcotest.test_case "nested-insert-keeps-parent-revision-test" `Quick test_nested_insert_keeps_parent_revision_test;
    Alcotest.test_case "sibling-reorder-keeps-parent-revision-test" `Quick test_sibling_reorder_keeps_parent_revision_test;
    Alcotest.test_case "nested-move-keeps-old-and-new-parent-revisions-test" `Quick test_nested_move_keeps_old_and_new_parent_revisions_test;
    Alcotest.test_case "nested-delete-keeps-surviving-parent-revision-test" `Quick test_nested_delete_keeps_surviving_parent_revision_test;
    Alcotest.test_case "save-block-resolves-page-refs-in-worker-test" `Quick test_save_block_resolves_page_refs_in_worker_test;
    Alcotest.test_case "renderer-hook-uses-explicit-resource-affected-keys-test" `Quick test_renderer_hook_uses_explicit_resource_affected_keys_test;
    Alcotest.test_case "batch-import-edn-datom-format-with-shifted-builtin-eids-test" `Quick test_batch_import_edn_datom_format_with_shifted_builtin_eids_test;
    Alcotest.test_case "batch-import-edn-invalid-datom-format-does-not-change-db-test" `Quick test_batch_import_edn_invalid_datom_format_does_not_change_db_test;
    Alcotest.test_case "move-page-to-library-then-delete-clears-stale-namespace-test" `Quick test_move_page_to_library_then_delete_clears_stale_namespace_test;
    Alcotest.test_case "asset-inserted-under-library-stays-asset-block-test" `Quick test_asset_inserted_under_library_stays_asset_block_test;
    Alcotest.test_case "move-page-under-page-registers-namespace-in-library-test" `Quick test_move_page_under_page_registers_namespace_in_library_test;
    Alcotest.test_case "top-level-insert-keeps-page-revision-test" `Quick test_top_level_insert_keeps_page_revision_test;
    Alcotest.test_case "referenced-entity-content-change-invalidates-owning-block-test" `Quick test_referenced_entity_content_change_invalidates_owning_block_test;
    Alcotest.test_case "referenced-entity-timestamp-change-does-not-revise-rendered-blocks-test" `Quick test_referenced_entity_timestamp_change_does_not_revise_rendered_blocks_test;
    Alcotest.test_case "property-assignment-revises-block-only-test" `Quick test_property_assignment_revises_block_only_test;
    Alcotest.test_case "collapsed-state-revises-parent-test" `Quick test_collapsed_state_revises_parent_test;
    Alcotest.test_case "direct-page-update-revises-page-test" `Quick test_direct_page_update_revises_page_test;
    Alcotest.test_case "direct-child-visibility-keeps-its-membership-owner-revision-test" `Quick test_direct_child_visibility_keeps_its_membership_owner_revision_test;
    Alcotest.test_case "temp-inner-mutations-enter-the-pipeline-once-at-the-final-live-commit-test" `Quick test_temp_inner_mutations_enter_the_pipeline_once_at_the_final_live_commit_test;
    Alcotest.test_case "test-built-in-page-updates-that-should-be-reverted" `Quick test_test_built_in_page_updates_that_should_be_reverted;
    Alcotest.test_case "ensure-query-property-on-tag-additions-test" `Quick test_ensure_query_property_on_tag_additions_test;
    Alcotest.test_case "ensure-comments-blocks-property-on-tag-additions-test" `Quick test_ensure_comments_blocks_property_on_tag_additions_test;
    Alcotest.test_case "imported-data-rebuilds-block-refs-in-the-formal-pipeline-test" `Quick test_imported_data_rebuilds_block_refs_in_the_formal_pipeline_test;
    Alcotest.test_case "permanent-delete-recycled-page-with-transact-pipeline-test" `Quick test_permanent_delete_recycled_page_with_transact_pipeline_test;
    Alcotest.test_case "recycle-ops-return-apply-result-test" `Quick test_recycle_ops_return_apply_result_test;
    Alcotest.test_case "permanent-delete-recycled-page-removes-blocks-parented-by-page-test" `Quick test_permanent_delete_recycled_page_removes_blocks_parented_by_page_test;
    Alcotest.test_case "permanent-delete-recycled-block-with-transact-pipeline-test" `Quick test_permanent_delete_recycled_block_with_transact_pipeline_test;
    Alcotest.test_case "code-block-tag-addition-preserves-explicit-code-lang-test" `Quick test_code_block_tag_addition_preserves_explicit_code_lang_test;
    Alcotest.test_case "api-tree-and-move" `Quick test_api_tree_and_move;
    Alcotest.test_case "journal-title-format" `Quick test_journal_title_format;
    Alcotest.test_case "adjacent-references" `Quick test_adjacent_references;
    Alcotest.test_case "journal-name-title-updates-throw-in-transact-pipeline-test" `Quick test_journal_name_title_updates_throw_in_transact_pipeline_test;
    Alcotest.test_case "legacy-journal-reference-does-not-update-protected-attributes-test" `Quick test_legacy_journal_reference_does_not_update_protected_attributes_test;
    Alcotest.test_case "save-date-alias-preserves-existing-journal" `Quick test_save_date_alias_preserves_existing_journal;
    Alcotest.test_case "custom-title-format-date-reference-preserves-journal-test" `Quick test_custom_title_format_date_reference_preserves_journal_test;
    Alcotest.test_case "create-journal-page-name-uses-current-formatter" `Quick test_create_journal_page_name_uses_current_formatter;
    Alcotest.test_case "apply-template-today-dynamic-variable-persists-journal-ref-test" `Quick test_apply_template_today_dynamic_variable_persists_journal_ref_test;
    Alcotest.test_case "apply-template-tomorrow-dynamic-variable-creates-missing-journal-ref-test" `Quick test_apply_template_tomorrow_dynamic_variable_creates_missing_journal_ref_test;
    Alcotest.test_case "built-in-tag-must-not-convert-page-child-block-to-class-test" `Quick test_built_in_tag_must_not_convert_page_child_block_to_class_test;
    Alcotest.test_case "automatic templates on one target" `Quick (fun () ->
      test_automatic_templates ~templates:["First"; "Second"] ~batches:[["A"]] ~hidden:None);
    Alcotest.test_case "nested templates stay independent across successive tag additions" `Quick (fun () ->
      test_automatic_templates ~templates:["First"; "Notes"] ~batches:[["A"]; ["B"]] ~hidden:None);
    Alcotest.test_case "automatic templates on multiple targets" `Quick (fun () ->
      test_automatic_templates ~templates:["First"] ~batches:[["A"; "B"]] ~hidden:None);
    Alcotest.test_case "automatic templates under hidden ancestor" `Quick (fun () ->
      test_automatic_templates ~templates:["First"] ~batches:[["A"]]
        ~hidden:(Some ("logseq.property/hide?", Bool true)));
    Alcotest.test_case "automatic templates under deleted ancestor" `Quick (fun () ->
      test_automatic_templates ~templates:["First"] ~batches:[["A"]]
        ~hidden:(Some ("logseq.property/deleted-at", Int64 1L)));
    Alcotest.test_case "tag-template-insertion-resolves-dynamic-variable-test" `Quick test_tag_template_insertion_resolves_dynamic_variable_test;
    Alcotest.test_case "tag-template-insertion-creates-missing-journal-ref-test" `Quick test_tag_template_insertion_creates_missing_journal_ref_test;
    Alcotest.test_case "tag-template-journal-ref-survives-cli-upsert-property-history-tx-test" `Quick test_tag_template_journal_ref_survives_cli_upsert_property_history_tx_test;
    Alcotest.test_case "import-tx-skips-property-history-recording-test" `Quick test_import_tx_skips_property_history_recording_test;
    Alcotest.test_case "empty-tag-template-on-asset-allows-asset-create-test" `Quick test_empty_tag_template_on_asset_allows_asset_create_test;
    Alcotest.test_case "journal-tag-template-applied-on-repeating-task-reschedule-test" `Quick test_journal_tag_template_applied_on_repeating_task_reschedule_test;
    Alcotest.test_case "interleaved-graphs-reuse-their-own-reference-attrs-test" `Quick test_interleaved_graphs_reuse_their_own_reference_attrs_test;
    Alcotest.test_case "ordinary-transactions-reuse-cached-reference-attrs-test" `Quick test_ordinary_transactions_reuse_cached_reference_attrs_test;
    Alcotest.test_case "clearing-past-deadline-removes-journal-linked-ref-test" `Quick test_clearing_past_deadline_removes_journal_linked_ref;
    Alcotest.test_case "clearing-past-deadline-drops-journal-ref-from-rebuild" `Quick test_clearing_past_deadline_drops_journal_ref_from_rebuild;
    Alcotest.test_case "insert-remaps-entity-refs-within-copied-blocks-test" `Quick test_insert_remaps_entity_refs_within_copied_blocks_test;
    Alcotest.test_case "built-journals-use-current-title-format-test" `Quick test_built_journals_use_current_title_format_test;
    Alcotest.test_case "journal-title-format-name-swap-test" `Quick test_journal_title_format_name_swap_test;
    Alcotest.test_case "journal-title-format-change-updates-stored-titles-and-names-test" `Quick test_journal_title_format_change_updates_stored_titles_and_names_test;
    Alcotest.test_case "get-page-resolves-current-journal-format-test" `Quick test_get_page_resolves_current_journal_format_test;
    Alcotest.test_case "get-case-page-prefers-ordinary-page-over-journal-title-test" `Quick test_get_case_page_prefers_ordinary_page_over_journal_title_test;
    Alcotest.test_case "configured-journal-format-create-delete-restore-test" `Quick test_configured_journal_format_create_delete_restore_test;
    Alcotest.test_case "save-reference-restores-recycled-journal-test" `Quick test_save_reference_restores_recycled_journal_test;
    Alcotest.test_case "save-reference-with-same-name-journal-and-class-test" `Quick test_save_reference_with_same_name_journal_and_class_test;
    Alcotest.test_case "cli-page-block-and-missing-uuid-links" `Quick test_cli_page_block_and_missing_uuid_links;
    Alcotest.test_case "cli-unfinished-brackets-avoid-full-parser-timeout" `Quick test_cli_unfinished_brackets_avoid_full_parser_timeout;
    Alcotest.test_case "cli-missing-source-or-target-does-not-materialize-pages" `Quick test_cli_missing_source_or_target_does_not_materialize_pages;
    Alcotest.test_case "cli-updates-preserve-uuid-links-and-display-literals" `Quick test_cli_updates_preserve_uuid_links_and_display_literals;
    Alcotest.test_case "display-type-content-ref-semantics" `Quick test_display_type_content_ref_semantics;
    Alcotest.test_case "cli-autocomplete-draft-preserves-existing-relations" `Quick test_cli_autocomplete_draft_preserves_existing_relations;
    Alcotest.test_case "cli-batch-creates-task-and-tag-refs" `Quick test_cli_batch_creates_task_and_tag_refs;
    Alcotest.test_case "cli-batch-rebuilds-multiple-node-properties-and-retracts-old-refs" `Quick test_cli_batch_rebuilds_multiple_node_properties_and_retracts_old_refs;
    Alcotest.test_case "cli-canonical-links-survive-ref-rebuilding" `Quick test_cli_canonical_links_survive_ref_rebuilding;
    Alcotest.test_case "cli-ideographic-comma-tags" `Quick test_cli_ideographic_comma_tags;
    Alcotest.test_case "cli-input-matches-desktop-db-editor" `Quick test_cli_input_matches_desktop_db_editor;
    Alcotest.test_case "cli-dry-run-uses-live-parser-without-committing" `Quick test_cli_dry_run_uses_live_parser_without_committing;
    Alcotest.test_case "cli-preview-rejects-recycled-named-property-values" `Quick test_cli_preview_rejects_recycled_named_property_values;
    Alcotest.test_case "apply-template-weekly-journal-refs-test" `Quick test_apply_template_weekly_journal_refs_test;
    Alcotest.test_case "repeating-task-completion-rebuilds-journal-refs-test" `Quick test_repeating_task_completion_rebuilds_journal_refs_test;
    Alcotest.test_case "repeating-task-keeps-content-journal-refs-test" `Quick test_repeating_task_keeps_content_journal_refs_test;
    Alcotest.test_case "import-ordinary-page-does-not-merge-into-older-journal-with-same-title-test" `Quick test_import_ordinary_page_does_not_merge_into_older_journal_with_same_title_test;
    Alcotest.test_case "converting-namespaced-page-to-property-is-refused-before-write-test" `Quick test_converting_namespaced_page_to_property_is_refused_before_write_test;
    Alcotest.test_case "converting-plain-page-to-property-still-works-with-pipeline-test" `Quick test_converting_plain_page_to_property_still_works_with_pipeline_test;
    Alcotest.test_case "user-page-is-created-only-by-a-tx-that-references-it-test" `Quick test_user_page_is_created_only_by_a_tx_that_references_it_test;
    Alcotest.test_case "preferred-date-format-updates-all-journal-headings-test" `Quick test_preferred_date_format_updates_all_journal_headings_test;
    Alcotest.test_case "cli-lookup-named-live-page-namespaces-and-recycled-ancestors" `Quick test_cli_lookup_named_live_page_namespaces_and_recycled_ancestors ]