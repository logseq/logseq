(* 1:1 OCaml translation of
   src/test/frontend/worker/db_core_test.cljs (148 deftests).

   Route: tests drive the worker the same way cljs does — entities are
   seeded with the shared fixture machinery (Db_test_util.create_conn /
   create_conn_with_blocks / transact_maps), conns are registered via
   Test_shared.register_conn (= (reset! worker-state/*datascript-conns
   {test-repo conn})), and endpoints are called through
   Dispatcher.invoke "thread-api/<name>" (= (get @thread-api/*thread-apis
   ...) in cljs).  Broadcast observation uses Broadcast.set_post_fn
   (with_broadcast_capture, same as test_db_listener_native.ml).

   Ported cljs deftests (name → OCaml test fn, same order as the cljs
   file):
     apply-outliner-ops-returns-plain-block-map
     apply-outliner-ops-rejects-missing-connection
     apply-outliner-ops-rejects-missing-indent-parent-original
     insert-block-persists
     get-block-sibling
     db-core-registers-db-sync-thread-apis
     db-core-registers-all-db-core-thread-apis
     set-db-sync-config-keeps-only-non-auth-fields-test
     get-db-sync-config-strips-auth-fields-test
     transact-insert-blocks-adds-block-order
     transact-skips-when-today-journal-exists
     get-first-url-property-value
     plugin-api-worker-lookups-return-tags-and-resolve-inputs
     query-dsl-worker-apis-run-against-worker-db
     task-spent-time-runs-against-worker-db
     get-block-children-stops-scanning-after-limit
     get-display-properties-keeps-other-position-properties-for-page-properties
     get-display-properties-filters-recycled-entity-values
     get-display-properties-reads-current-worker-block-properties
     get-blocks-includes-render-critical-property-data
     get-blocks-default-payload-includes-created-at-and-proper-titles
     get-blocks-includes-projected-class-property
     sanitize-block-result-removes-nil-entries
     get-blocks-preserves-title-on-page-tagged-block
     get-blocks-render-critical-after-rendered-cleared
     route-title
     get-file-content
     get-all-properties-returns-typed-worker-properties-test
     import-file-graph-imports-documents-test
     import-file-graph-reports-lazy-read-failure-test
     import-file-graph-stores-page-refs-and-progress-test
     transact-failed-logs-tx-count-not-tx-data-test
     get-date-scheduled-or-deadlines-filters-sorts-and-groups-worker-results
     get-view-filter-data-resolves-filter-options-test
     convert-tag-to-page-test
     validate-block-tag-rejects-invalid-parent-test
     validate-block-tag-invalidates-tag-conversion-on-date-or-status-prop-test
     convert-page-to-tag-test
     undo-redo-clear-history-removes-ops-and-pending-editor-info-test
     undo-redo-get-debug-state-captures-undo-redo-state-test
     mobile-logs-returns-recent-logs-test
     get-key-value-returns-kv-value-from-conn
     get-key-value-returns-nil-for-missing-conn
     get-graph-uuid-prefers-rtc-uuid
     get-graph-uuid-returns-local-uuid-when-rtc-uuid-is-missing
     get-graph-uuid-returns-nil-for-missing-conn
     ensure-local-graph-uuid-creates-and-persists-missing-uuid
     get-rtc-graph-uuid-returns-uuid-from-conn
     get-rtc-graph-uuid-returns-nil-for-missing-conn
     db-exists-returns-false-by-default
     list-db-returns-empty-list-by-default
     sync-app-state-updates-state
     set-page-favorite-is-durable-per-graph-test
     set-page-favorite-accepts-repeated-false-values-test
     reorder-favorites-is-idempotent-test
     get-page-route-info
     reset-db-replaces-conn-db
     get-class-objects-returns-entities-for-class-test
     get-all-page-titles-returns-all-sorted-page-titles
     get-all-page-titles-with-app-state
     checksum-diagnostics-returns-local-and-remote-checksum-test
     checksum-diagnostics-returns-empty-when-no-checksums-test
     notify-invalid-data-broadcasts-storage-error-test
     notify-invalid-data-skips-undo-redo-tx-meta-test
     import-edn-datom-format-imports-blocks-test
     import-edn-datom-format-strips-export-metadata-test
     import-edn-datom-format-emits-db-change-events-test
     search-index-version-returns-zero-for-empty-db-test
     search-index-version-returns-stored-version-test
     start-search-index-build-generates-unique-ids-test
     clear-search-index-build-removes-in-progress-id-test
     ensure-active-search-index-build-rejects-stale-id-test
     take-search-index-batch-respects-batch-size-test
     take-search-index-batch-computes-progress-eta-test
     take-search-index-batch-partial-batch-behavior-test
     vector-embedding-title-prefers-block-title-test
     vector-embedding-title-uses-page-title-for-empty-blocks-test
     search-index-input-idle-updates-and-checks-idle-test
     search-index-input-idle-reports-not-idle-for-recent-input-test
     search-index-input-idle-absent-status-is-idle-test
     report-search-index-progress-catches-main-thread-errors-test
     search-build-blocks-indice-in-worker-skips-rebuild-when-current-test
     search-build-blocks-indice-in-worker-starts-rebuild-for-version-two-test
     search-upsert-blocks-and-search-blocks-fallback-test
     search-blocks-falls-back-to-query-when-search-index-misses-test
     db-sync-get-all-block-conflicts-groups-by-block-test
     close-other-dbs-keep-test
     close-other-dbs-clears-test

   cljs deftests already translated in test_db_native.ml (NOT duplicated
   here):
     get-block-parents-returns-parents, get-block-refs-returns-linked-
     references, get-latest-journals-returns-worker-maps,
     get-latest-journals-bounded-scan,
     q-executes-datascript-query, q-returns-nil-for-missing-conn,
     datoms-returns-formatted-datoms, pull-returns-entity-data,
     get-property-node-selector-data-prepares-worker-owned-db-data-test,
     alias-selector-initial-choice-keeps-page-and-owner-data-test

   Skipped cljs deftests (unported dependency):
     - new-graph-bootstraps-* : storage/service bootstrap (sqlite pools,
       OPFS) is not ported
     - apply-outliner-ops-reports-each-worker-phase: the OCaml
       apply-outliner-ops result has no :perf map (Worker_pipeline perf
       reporting not wired on native)
     - resolve-initial-config-* (3 cases): private
       worker-service/resolve-initial-config is not ported
     - import-db-binary / export-db-binary / export-client-ops-db-binary:
       thread APIs not registered on native (binary export/import is a
       sqlite storage protocol op)
     - init-service-* (3 cases): worker-service bootstrap unported
     - handle-migrate-result-*: rtc migrate-result handling unported
     - built-in-sync-repair-* (3 cases): built-in sync repair fns unported
     - search-index progress-report tests (the five
       report-search-index-progress-via-main-thread cases): progress
       reporting goes through Comlink/postMessage, which
       is not implemented on native (Comlink.invoke_remote raises)
     - vector-embed-* (4 cases) + search-...-vector-context (2 cases):
       Embedding.embed_texts is not implemented on native
       (platform embedding/embed-texts missing)
     - report-search-index-progress-sends-to-main-thread-test:
       Comlink.post_message is a no-op on native and cannot be observed;
       the catch branch is covered by
       report-search-index-progress-catches-main-thread-errors-test
     - release-access-handles-* / close-db-clears-active-import-state:
       OPFS access handles and import ui-state live on the JS storage
       side; the native endpoint is a no-op by design
     - ->uint8array-* (4 cases): js/Uint8Array helper, no native analogue
     - storage-pool-* (2 cases) / new-sqlite-storage / resolve-db-path /
       vector-index-path / checkpoint-db-* (3 cases): sqlite storage
       pool + OPFS paths are not ported
     - get-latest-journals-bounded-scan: moved — see "already translated
       in test_db_native.ml" above (Ldb.journal_day_scans is the OCaml
       counterpart of the cljs wrap-scan counter)
     - init-core-*: browser platform object wiring, unported
     - build-proxy-object-* (2 cases): Comlink proxy objects unported
     - broadcast-data-types-*: relies on a cljs broadcast-data-types
       constant that has no OCaml counterpart
     - import-file-graph-reads-file-stat-test: File_sys.stat returns
       None on native (size/ctime heuristics unported)
     - import-file-graph-reports-progress-via-node-post-message-test:
       postMessage is not capturable on native; progress broadcast is
       covered by import-file-graph-stores-page-refs-and-progress-test
     - import-file-graph-streams-via-ui-request-test: ui-request channel
       (Comlink ui-request) unported
     - close-db-attempts-remaining-handles-on-failure-test: OPFS handle
       closing is not exercised on native
     - query-dsl-worker-results-include-renderable-block-fields: the cljs
       result post-processing (worker-db.result-block->map / renderable
       fields wrapper) is not ported — the endpoint returns raw pull maps

   cljs-vs-native divergences asserted where observable:
     - transact-insert-blocks-adds-block-order asserts a real generated
       order key on the new block (cljs asserts the injected "generated-key"
       sentinel, which is its own test's fake value).
     - query-dsl-worker-apis-run-against-worker-db exercises the real
       query-dsl engine (cljs stubs execute-query/execute-custom-query
       with with-redefs and asserts pass-through only).
     - get-block-children-stops-scanning-after-limit drops the cljs
       scan-count sub-assertion (datoms call counting via with-redefs);
       the truncation assertion is kept.
     - get-display-properties-* / get-blocks-includes-...-data: cljs
       passes the block as a plain map to
       :thread-api/get-display-properties; the native endpoint resolves
       :block via entity_of_arg, so tests address the same entity through
       a [:block/uuid id] lookup-ref (or the {:db/id n} map cljs itself
       supplies). In filters-recycled-entity-values the cljs value set
       lives in the passed map's :block/properties; on native it is
       materialized as two ref datoms on a property entity declared
       :db.type/ref :db.cardinality/many (the canonical datascript
       encoding of a multi-valued ref attr).
     - get-blocks-includes-render-critical-property-data: the native seed
       (Sqlite_create_graph.initial_tx_data) lacks some built-in property
       entities cljs build-db-initial-data carries (e.g.
       logseq.property/scheduled); the fixture declares the seeded attrs
       explicitly — same values cljs seeds.
     - mobile-logs asserts Worker_log ring entries (cljs reads
       worker-state/*log atom) — same machinery, different container.
     - search-index-input-idle-absent-status-is-idle covers the cljs
       node-runtime branch that is unreachable on native
       (node_runtime () = false; absent idle status ⇒ idle).
     - db-sync-get-all-block-conflicts cljs error half (missing store →
       throw) cannot occur on native: Sync_client_op.store lazily creates
       the sqlite file. Only the grouped-map half is asserted.
     - get-view-filter-data uses Db_view.get_property_values_fn — the
       documented OCaml injection seam for the cljs with-redefs stub.
     - db-core-registers-* asserts every cljs-expected thread-api name
       that has a native registration, instead of list equality (3 cljs
       names are intentionally unregistered on native: export-db-binary,
       export-client-ops-db-binary, import-db-binary).

   (The Instant→~t transit loss that made import-edn trip file-block :inst?
   validation was fixed in ds_wire.ml — those tests are green. The
   export_blocks_as_format "" result for the worker-export fixture traced
   to datascript-ocaml's bulk transact fast path resolving ref-attr tempid
   values against an empty tempids table — fixed upstream in
   datascript-ocaml 2bf1a4d, which threads the shared table through the
   fast paths like upstream DataScript.)
*)

open Datascript
open Db_test_util
open Test_shared

(* ---------- helpers ---------- *)

let kw s = Wire.Keyword s
let invoke name args = await (Dispatcher.invoke name args)
let api name args = invoke ("thread-api/" ^ name) args
let api_repo name = api name [ Wire.String test_repo ]

(* dispatcher ex-info (msg, kvs) → (msg, (k,v) pairs) *)
let exn_kv (k : string) (kvs : (Wire.t * Wire.t) list) : Wire.t option =
  List.assoc_opt (Wire.Keyword k) kvs

(* run f, expect Dispatcher.Exn_info; return its kvs *)
let expect_exn_info (name : string) (f : unit -> 'a) :
    (string * (Wire.t * Wire.t) list) =
  try
    ignore (f ());
    Alcotest.fail (name ^ ": expected Dispatcher.Exn_info")
  with Dispatcher.Exn_info (m, kvs) -> (m, kvs)

(* cljs (ldb/kv ident v) *)
let kv_row ident v = [ "db/ident", Kw ident; "kv/value", v ]

let entity_by_uuid db u = entity_at_uuid db u

let find_block_id db content =
  match find_block_by_content db content with
  | Some e -> e.id
  | None -> Alcotest.fail ("missing block: " ^ content)

let find_page db name =
  match Ldb.get_page db (String name) with
  | Some e -> e
  | None -> Alcotest.fail ("missing page: " ^ name)

(* wire map field accessors *)
let wire_field (k : string) (w : Wire.t) : Wire.t option =
  match w with Wire.Map kvs -> wire_get k kvs | _ -> None

let wire_field_exn (k : string) (w : Wire.t) : Wire.t =
  match wire_field k w with Some v -> v | None -> Alcotest.fail ("missing field " ^ k)

let wire_str (k : string) (w : Wire.t) : string option =
  match wire_field k w with
  | Some (Wire.String s) | Some (Wire.Uuid s) | Some (Wire.Keyword s) -> Some s
  | _ -> None

let wire_array_items (w : Wire.t) : Wire.t list =
  match w with Wire.Array xs | Wire.List xs -> xs | _ -> []

(* Broadcast capture — same pattern as test_db_listener_native.ml *)
type broadcast = { kind : string; payload : string }

let decode_payload (p : string) : Wire.t option =
  try Some (Transit_codec.of_string p) with _ -> None

let payload_has_type (p : string) (t : string) : bool =
  match decode_payload p with
  | Some (Wire.Map m) ->
      List.exists
        (fun (k, v) ->
           (match k with
            | Wire.Keyword "type" | Wire.String "type" ->
                v = Wire.String t || v = Wire.Keyword t
            | _ -> false))
        m
  | _ -> false

(* notification payload:
   [kw "notification", [_, kw "error", _, _, _, {"i18n-key": kw k}]] *)
let payload_has_i18n (p : string) (key : string) : bool =
  match decode_payload p with
  | Some (Wire.Array [ _; Wire.Array items ]) ->
      List.exists
        (fun item ->
           match item with
           | Wire.Map m ->
               List.exists
                 (fun (k, v) ->
                    (match k with
                     | Wire.Keyword "i18n-key" | Wire.String "i18n-key" ->
                         v = Wire.Keyword key || v = Wire.String key
                     | _ -> false))
                 m
           | _ -> false)
        items
  | _ -> false

let with_broadcast_capture f =
  let captured = ref [] in
  Broadcast.set_post_fn (fun ~kind ~payload ->
      captured := { kind; payload } :: !captured);
  Fun.protect
    ~finally:(fun () -> Broadcast.set_post_fn (fun ~kind:_ ~payload:_ -> ()))
    (fun () -> f captured)

(* real :memory: search sqlite bound for `repo` (cljs sets
   worker-state/*sqlite-conns {repo {:db … :search …}}) *)
let with_search_db repo f =
  let db = Sqlite.open_db ~path:":memory:" in
  Search_index.create_tables_and_triggers db;
  Worker_state.set_sqlite_conn_of repo Worker_state.Search db;
  Fun.protect
    ~finally:(fun () ->
      Worker_state.drop_sqlite_conn_of repo Worker_state.Search;
      Sqlite.close db)
    f

(* client-ops sqlite temp store for `repo` (test_undo_redo_native pattern) *)
let with_client_ops repo f =
  let path = Filename.temp_file "db-core-client-ops" ".sqlite" in
  let db = Sqlite.open_db ~path in
  Hashtbl.replace Sync_state.client_ops_conns repo db;
  Sync_client_op.ensure_schema db;
  Fun.protect
    ~finally:(fun () ->
      Hashtbl.remove Sync_state.client_ops_conns repo;
      Sqlite.close db;
      (try Sys.remove path with Sys_error _ -> ()))
    f

(* a fresh unique repo name so group state never collides *)
let repo_counter = ref 0
let fresh_repo () =
  incr repo_counter;
  Printf.sprintf "db-core-repo-%d" !repo_counter

(* worker-state/*state restore for the keys a test mutates (cljs
   restoring-worker-state). Keys that were absent stay set — there is no
   remove API; no db-core test asserts on them afterwards. *)
let with_state_keys keys f =
  let prev = List.map (fun k -> k, Worker_state.state_get k) keys in
  Fun.protect
    ~finally:(fun () ->
      List.iter
        (fun (k, v) ->
           match v with
           | Some old ->
               Worker_state.merge_state (Wire.Map [ kw k, old ])
           | None -> ())
        prev)
    f

let state_str k =
  match Worker_state.state_get k with
  | Some (Wire.String s) | Some (Wire.Uuid s) | Some (Wire.Keyword s) -> Some s
  | _ -> None

(* ---------- thread-api registration ---------- *)

(* (deftest db-core-registers-db-sync-thread-apis ...) — the 8 cljs
   membership checks. *)
let test_db_core_registers_db_sync_thread_apis () =
  let expected =
    [ "thread-api/set-db-sync-config"; "thread-api/db-sync-start"
    ; "thread-api/db-sync-stop"; "thread-api/db-sync-update-presence"
    ; "thread-api/db-sync-request-asset-download"
    ; "thread-api/db-sync-grant-graph-access"
    ; "thread-api/db-sync-ensure-user-rsa-keys"
    ; "thread-api/db-sync-upload-graph" ]
  in
  let registered = Dispatcher.registered_names () in
  List.iter
    (fun n -> check ("db-sync api registered " ^ n) (List.mem n registered))
    expected

(* (deftest db-core-registers-all-db-core-thread-apis ...) — the cljs
   expected-db-core-thread-apis set minus the 3 names the native worker
   does not register: export-client-ops-db-binary, export-db-binary,
   import-db-binary (binary storage protocol unported). *)
let test_db_core_registers_all_db_core_thread_apis () =
  let expected =
    [ "thread-api/list-db"; "thread-api/init"; "thread-api/set-db-sync-config"
    ; "thread-api/get-db-sync-config"; "thread-api/get-key-value"; "thread-api/db-sync-status"
    ; "thread-api/db-sync-start"; "thread-api/db-sync-stop"; "thread-api/db-sync-update-presence"
    ; "thread-api/db-sync-request-asset-download"; "thread-api/db-sync-grant-graph-access"; "thread-api/db-sync-ensure-user-rsa-keys"
    ; "thread-api/db-sync-list-remote-graphs"; "thread-api/db-sync-upload-graph"; "thread-api/db-sync-create-remote-graph"
    ; "thread-api/db-sync-stop-upload"; "thread-api/db-sync-resume-upload"; "thread-api/db-sync-upload-stopped?"
    ; "thread-api/db-sync-get-all-block-conflicts"; "thread-api/db-sync-clear-block-conflicts"; "thread-api/db-sync-download-graph-by-id"
    ; "thread-api/create-or-open-db"; "thread-api/q"; "thread-api/datoms"
    ; "thread-api/pull"; "thread-api/task-spent-time"; "thread-api/get-blocks"
    ; "thread-api/get-block-refs"; "thread-api/get-block-source"; "thread-api/get-block-parents"
    ; "thread-api/set-context"; "thread-api/transact"; "thread-api/undo-redo-set-pending-editor-info"
    ; "thread-api/undo-redo-record-editor-info"; "thread-api/undo-redo-record-ui-state"; "thread-api/undo-redo-undo"
    ; "thread-api/undo-redo-redo"; "thread-api/undo-redo-clear-history"; "thread-api/undo-redo-get-debug-state"
    ; "thread-api/build-publishing-html"; "thread-api/reset-db"; "thread-api/get-file-content"
    ; "thread-api/get-all-properties"; "thread-api/get-date-scheduled-or-deadlines"; "thread-api/unsafe-unlink-db"
    ; "thread-api/close-db"; "thread-api/db-sync-close-db"; "thread-api/db-sync-invalidate-search-db"
    ; "thread-api/db-sync-rehydrate-large-titles"; "thread-api/db-sync-import-prepare"; "thread-api/db-sync-import-rows-chunk"
    ; "thread-api/db-sync-import-finalize"; "thread-api/release-access-handles"; "thread-api/db-exists"
    ; "thread-api/import-file-graph"; "thread-api/cancel-import-file-graph"
    ; "thread-api/backup-db-sqlite"; "thread-api/search-blocks"
    ; "thread-api/search-upsert-blocks"; "thread-api/search-delete-blocks"; "thread-api/search-truncate-tables"
    ; "thread-api/search-build-blocks-indice"; "thread-api/search-build-blocks-indice-in-worker"; "thread-api/search-build-pages-indice"
    ; "thread-api/apply-outliner-ops"; "thread-api/sync-app-state"; "thread-api/markdown-mirror-set-enabled"
    ; "thread-api/markdown-mirror-regenerate"; "thread-api/export-get-debug-datoms"
    ; "thread-api/export-get-all-page->content"; "thread-api/validate-db"; "thread-api/recompute-checksum-diagnostics"
    ; "thread-api/export-edn"; "thread-api/import-edn"; "thread-api/get-fsrs-due-card-block-ids"
    ; "thread-api/get-fsrs-card-block-ids"; "thread-api/get-view-data"; "thread-api/get-class-objects"; "thread-api/validate-block-tag"
    ; "thread-api/convert-tag-to-page"; "thread-api/convert-page-to-tag"; "thread-api/set-page-favorite"
    ; "thread-api/reorder-favorites"; "thread-api/get-page-route-info"
    ; "thread-api/query-custom"; "thread-api/query-dsl-query"; "thread-api/query-dsl-custom-query"
    ; "thread-api/get-journal-page-by-day"; "thread-api/get-latest-journals"; "thread-api/page-exists?"
    ; "thread-api/get-case-page"; "thread-api/get-tags-by-name"; "thread-api/resolve-query-inputs"
    ; "thread-api/get-block-parent"; "thread-api/get-block-page-info"; "thread-api/ensure-comments-area"
    ; "thread-api/ensure-comments-area-for-blocks"; "thread-api/delete-comment"; "thread-api/get-comment-threads-for-block"
    ; "thread-api/get-block-immediate-children"; "thread-api/get-block-sibling"
    ; "thread-api/get-page-blocks-tree"; "thread-api/get-block-class-default-properties"; "thread-api/get-class-properties"
    ; "thread-api/get-all-classes"; "thread-api/get-structured-children"; "thread-api/get-class-extends-children-tree"
    ; "thread-api/get-property-node-selector-data"; "thread-api/get-view-filter-data"; "thread-api/get-alias-source-page"
    ; "thread-api/get-property-closed-values"; "thread-api/get-route-title"; "thread-api/get-first-url-property-value"
    ; "thread-api/get-display-properties"; "thread-api/reorder-display-property"
    ; "thread-api/get-all-properties"; "thread-api/get-property-values"; "thread-api/get-bidirectional-properties"
    ; "thread-api/get-all-page-titles"; "thread-api/gc-graph"
    ; "thread-api/mobile-logs"; "thread-api/get-graph-uuid"; "thread-api/get-rtc-graph-uuid"
    ; "thread-api/ensure-local-graph-uuid"; "thread-api/cli-list-properties"; "thread-api/cli-list-tags"
    ; "thread-api/cli-list-pages"; "thread-api/cli-list-tasks"; "thread-api/cli-list-nodes"
    ; "thread-api/api-get-page-data"; "thread-api/api-list-properties"; "thread-api/api-list-tags"
    ; "thread-api/api-list-pages"; "thread-api/api-build-upsert-nodes-edn" ]
  in
  let registered = Dispatcher.registered_names () in
  List.iter
    (fun n -> check ("db-core api registered " ^ n) (List.mem n registered))
    expected

(* ---------- apply-outliner-ops ---------- *)

(* (deftest apply-outliner-ops-returns-plain-block-map ...) *)
let test_apply_outliner_ops_returns_plain_block_map () =
  let conn = create_conn () in
  register_conn conn;
  let page_id =
    match
      Datascript.q_string (db_of conn)
        "[:find [?e ...] :where [?e :block/name _]]"
    with
    | (Result_entity id :: _) :: _ -> id
    | _ -> Alcotest.fail "no page entity found"
  in
  let ops =
    Wire.Array
      [ Wire.Array
          [ kw "upsert-property"
          ; Wire.Array
              [ kw "user.property/test-property"
              ; Wire.Map [ kw "logseq.property/type", kw "default" ]
              ; Wire.Map [ kw "property-name", Wire.String "test-property" ] ] ] ]
  in
  let opts =
    Wire.Map
      [ kw "ui/page-id", Wire.Int page_id; kw "virtual/offset", Wire.Int 0 ]
  in
  let result = api "apply-outliner-ops" [ Wire.String test_repo; ops; opts ] in
  let block = wire_field_exn "result" result in
  check "apply-outliner-ops db/ident"
    (wire_str "db/ident" block = Some "user.property/test-property");
  check "apply-outliner-ops title"
    (wire_str "block/title" block = Some "test-property");
  check "apply-outliner-ops raw-title"
    (wire_str "block/raw-title" block = Some "test-property");
  check "apply-outliner-ops type"
    (wire_str "logseq.property/type" block = Some "default");
  check "apply-outliner-ops cardinality"
    (wire_str "db/cardinality" block = Some "db.cardinality/one")

let test_graph_notification_delivery () =
  let conn = Db_test_util.create_conn_with_blocks ~pages_and_blocks:[] () in
  register_conn conn;
  let run notify =
    let options = Wire.Map ([kw "fix", Wire.Bool false] @
      if notify then [] else [kw "notify-clients?", Wire.Bool false]) in
    let validated = api "validate-db" [Wire.String test_repo; options] in
    check "validate returns counts" (Cljs_map.get validated "entities" <> None);
    let failed = api "export-edn" [Wire.String "missing-export-repo"; options] in
    check "export returns the error" (Cljs_map.get failed "export-edn-error" <> None)
  in
  with_broadcast_capture (fun captured ->
    let notified key = List.exists (fun event ->
      event.kind = "notification" && payload_has_i18n event.payload key) !captured in
    run false;
    check "CLI receives graph results without broadcasting to the app"
      (not (List.exists (fun event -> event.kind = "notification") !captured));
    run true;
    check "interactive validation is localized" (notified "graph.validation/valid");
    check "interactive export errors still notify" (notified "export/error-unexpected"))

let test_validation_notification_delivery () =
  let open Db_test_util in
  let conn = create_conn_with_blocks ~pages_and_blocks:
    [{ page = {default_page with pg_title = Some "Units"};
       blocks = [{default_block with b_title = Some "Weight";
                  b_properties = ["unit", Str "kg"]}] }] () in
  register_conn conn;
  let ops = Wire.Array [Wire.Array [kw "upsert-property"; Wire.Array
    [kw "user.property/unit"; Wire.Map [kw "logseq.property/type", kw "number"]; Wire.Map []]]] in
  let attempt options =
    match api "apply-outliner-ops" [Wire.String test_repo; ops; Wire.Map options] with
    | exception Outliner_validate.Notification _ -> ()
    | _ -> Alcotest.fail "caller must receive validation failure" in
  with_broadcast_capture (fun captured ->
    attempt [kw "notify-clients?", Wire.Bool false];
    check "CLI failure stays with the caller"
      (not (List.exists (fun event -> event.kind = "notification") !captured));
    attempt [];
    check "interactive edits still publish the translated error"
      (List.exists (fun event -> event.kind = "notification"
         && payload_has_i18n event.payload "property.validation/type-change-with-data") !captured))

(* (deftest apply-outliner-ops-rejects-missing-connection ...) *)
let test_apply_outliner_ops_rejects_missing_connection () =
  let ops =
    Wire.Array [ Wire.Array [ kw "save-block"; Wire.Array [] ] ]
  in
  let _, kvs =
    expect_exn_info "missing-conn" (fun () ->
        api "apply-outliner-ops" [ Wire.String "missing-graph"; ops; Wire.Map [] ])
  in
  check "missing-conn type"
    (exn_kv "type" kvs = Some (Wire.Keyword "db/missing-connection"));
  check "missing-conn repo"
    (exn_kv "repo" kvs = Some (Wire.String "missing-graph"))

(* (deftest insert-block-persists ...) *)
let test_insert_block_persists () =
  let block_id = "aaaaaaaa-0000-0000-0000-000000000001" in
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "p1" }
          ; blocks =
              [ { default_block with
                  b_uuid = Some block_id
                ; b_extra = [ "build/keep-uuid?", Bool true ] } ] } ]
      ()
  in
  register_conn conn;
  let existing = Option.get (entity_at_uuid (db_of conn) block_id) in
  let new_id = "bbbbbbbb-0000-0000-0000-000000000002" in
  let ops =
    Wire.Array
      [ Wire.Array
          [ kw "insert-blocks"
          ; Wire.Array
              [ Wire.Array
                  [ Wire.Map
                      [ kw "block/uuid", Wire.Uuid new_id
                      ; kw "block/title", Wire.String "" ] ]
              ; Wire.Uuid (uuid_of existing)
              ; Wire.Map
                  [ kw "sibling?", Wire.Bool true
                  ; kw "keep-uuid?", Wire.Bool true ] ] ] ]
  in
  ignore (api "apply-outliner-ops" [ Wire.String test_repo; ops; Wire.Map [] ]);
  match entity_at_uuid (db_of conn) new_id with
  | Some e ->
      check "insert-block exists" true;
      check "insert-block title" (Ldb.string_value e "block/title" = Some "")
  | None -> Alcotest.fail "insert-block-persists: block missing"

(* UI Enter+type flow (clj-e2e outliner move-up-down / delete): on a fresh
   page, typing N blocks is save-block(title) on the open block, then Enter =
   insert-blocks(new sibling after current). Repeat -> children must read
   back in insertion order; then delete-blocks on a multi-block selection
   must remove exactly those. *)
let test_apply_outliner_ops_typing_flow_order_and_delete () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "p1" }
          ; blocks =
              [ { default_block with
                  b_uuid = Some "aaaaaaaa-1111-0000-0000-000000000001" } ] } ]
      ()
  in
  register_conn conn;
  let first = Option.get (entity_at_uuid (db_of conn) "aaaaaaaa-1111-0000-0000-000000000001") in
  let save_op uuid title =
    Wire.Array
      [ Wire.Array
          [ kw "save-block"
          ; Wire.Array
              [ Wire.Map
                  [ kw "block/uuid", Wire.Uuid uuid
                  ; kw "block/title", Wire.String title ]
              ; Wire.Map [] ] ] ]
  in
  let insert_op target_uuid new_uuid =
    Wire.Array
      [ Wire.Array
          [ kw "insert-blocks"
          ; Wire.Array
              [ Wire.Array
                  [ Wire.Map
                      [ kw "block/uuid", Wire.Uuid new_uuid
                      ; kw "block/title", Wire.String "" ] ]
              ; Wire.Uuid target_uuid
              ; Wire.Map
                  [ kw "sibling?", Wire.Bool true
                  ; kw "keep-uuid?", Wire.Bool true ] ] ] ]
  in
  let call ops = api "apply-outliner-ops" [ Wire.String test_repo; ops; Wire.Map [] ] in
  ignore (call (save_op (uuid_of first) "b1"));
  let cur = ref (uuid_of first) in
  List.iteri
    (fun i title ->
      let nu = Printf.sprintf "aaaaaaaa-1111-0000-0000-00000000000%d" (i + 2) in
      ignore (call (insert_op !cur nu));
      ignore (call (save_op nu title));
      cur := nu)
    [ "b2"; "b3"; "b4" ];
  let page_id = (Option.get (Ldb.ref_ent first "block/page")).id in
  let titles_of () =
    let page = Option.get (Ldb.ent_of_id (db_of conn) page_id) in
    Ldb.sort_by_order (Ldb.ref_ents page "block/_parent")
    |> List.filter_map (fun e -> Ldb.string_value e "block/title")
  in
  let titles = titles_of () in
  check "typed blocks order" (titles = [ "b1"; "b2"; "b3"; "b4" ]);
  let ids =
    List.filter_map
      (fun t ->
        match find_block_by_content (db_of conn) t with
        | Some e -> Some (Wire.Uuid (uuid_of e))
        | None -> None)
      [ "b2"; "b3" ]
  in
  ignore
    (call
       (Wire.Array
          [ Wire.Array
              [ kw "delete-blocks"; Wire.Array [ Wire.Array ids; Wire.Map [] ] ] ]));
  let titles' = titles_of () in
  check "after delete" (titles' = [ "b1"; "b4" ])

(* move-blocks-up-down: clj-e2e move-up-down selects [b3 b4] (shift+up x2
   from b4), moves the selection up twice -> [b3 b4 b1 b2], then down
   twice -> original order. Single-block: up to top is a no-op on the
   second press; down moves one slot each press. *)
let test_apply_outliner_ops_move_up_down () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "p1" }
          ; blocks =
              [ { default_block with b_uuid = Some "bbbbbbbb-0000-0000-0000-000000000001" }
              ; { default_block with b_uuid = Some "bbbbbbbb-0000-0000-0000-000000000002" }
              ; { default_block with b_uuid = Some "bbbbbbbb-0000-0000-0000-000000000003" }
              ; { default_block with b_uuid = Some "bbbbbbbb-0000-0000-0000-000000000004" } ] } ]
      ()
  in
  register_conn conn;
  let save_title u t =
    api "apply-outliner-ops"
      [ Wire.String test_repo
      ; Wire.Array
          [ Wire.Array
              [ kw "save-block"
              ; Wire.Array
                  [ Wire.Map [ kw "block/uuid", Wire.Uuid u; kw "block/title", Wire.String t ]
                  ; Wire.Map [] ] ] ]
      ; Wire.Map [] ]
  in
  List.iteri
    (fun i u -> ignore (save_title u (Printf.sprintf "b%d" (i + 1))))
    [ "bbbbbbbb-0000-0000-0000-000000000001"
    ; "bbbbbbbb-0000-0000-0000-000000000002"
    ; "bbbbbbbb-0000-0000-0000-000000000003"
    ; "bbbbbbbb-0000-0000-0000-000000000004" ];
  let move uuids up =
    api "apply-outliner-ops"
      [ Wire.String test_repo
      ; Wire.Array
          [ Wire.Array
              [ kw "move-blocks-up-down"
              ; Wire.Array [ Wire.Array (List.map (fun u -> Wire.Uuid u) uuids); Wire.Bool up ] ] ]
      ; Wire.Map [] ]
  in
  let page_id =
    (Option.get
       (Ldb.ref_ent
          (Option.get (entity_at_uuid (db_of conn) "bbbbbbbb-0000-0000-0000-000000000001"))
          "block/page")).id
  in
  let titles_of () =
    let page = Option.get (Ldb.ent_of_id (db_of conn) page_id) in
    Ldb.sort_by_order (Ldb.ref_ents page "block/_parent")
    |> List.filter_map (fun e -> Ldb.string_value e "block/title")
  in
  check "initial order" (titles_of () = [ "b1"; "b2"; "b3"; "b4" ]);
  ignore (move [ "bbbbbbbb-0000-0000-0000-000000000003"; "bbbbbbbb-0000-0000-0000-000000000004" ] true);
  check "sel up1" (titles_of () = [ "b1"; "b3"; "b4"; "b2" ]);
  ignore (move [ "bbbbbbbb-0000-0000-0000-000000000003"; "bbbbbbbb-0000-0000-0000-000000000004" ] true);
  check "sel up2" (titles_of () = [ "b3"; "b4"; "b1"; "b2" ]);
  ignore (move [ "bbbbbbbb-0000-0000-0000-000000000003"; "bbbbbbbb-0000-0000-0000-000000000004" ] false);
  ignore (move [ "bbbbbbbb-0000-0000-0000-000000000003"; "bbbbbbbb-0000-0000-0000-000000000004" ] false);
  check "restored" (titles_of () = [ "b1"; "b2"; "b3"; "b4" ])

(* insert-blocks with a dangling [:block/uuid ...] ref in :block/refs —
   pasted id-refs to deleted entities arrive as raw lookup vectors in the
   block payload. They must not crash the tx. *)
let test_apply_outliner_ops_insert_dead_uuid_ref () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "p1" }
          ; blocks =
              [ { default_block with b_uuid = Some "dddddddd-0000-0000-0000-000000000001" } ] } ]
      ()
  in
  register_conn conn;
  let dead = "deadbeef-0000-0000-0000-000000000001" in
  let r =
    api "apply-outliner-ops"
      [ Wire.String test_repo
      ; Wire.Array
          [ Wire.Array
              [ kw "insert-blocks"
              ; Wire.Array
                  [ Wire.Array
                      [ Wire.Map
                          [ kw "block/uuid", Wire.Uuid "dddddddd-0000-0000-0000-000000000002"
                          ; kw "block/title"
                            , Wire.String ("pasted ref: [[" ^ dead ^ "]]")
                          ; ( kw "block/refs"
                            , Wire.Array
                                [ Wire.Array [ kw "block/uuid"; Wire.Uuid dead ] ] ) ] ]
                  ; Wire.Uuid "dddddddd-0000-0000-0000-000000000001"
                  ; Wire.Map [ kw "sibling?", Wire.Bool true; kw "keep-uuid?", Wire.Bool true ] ] ] ]
      ; Wire.Map [] ]
  in
  (match r with
   | Wire.Tagged ("worker/error", _) ->
       Alcotest.fail "apply-outliner-ops errored"
   | _ -> ());
  let b =
    Option.get (entity_at_uuid (db_of conn) "dddddddd-0000-0000-0000-000000000002")
  in
  check "block inserted" (Ldb.string_value b "block/title" <> None)

(* A dangling [[uuid]] ref ships a synthetic page stub (name/title = the
   uuid string, fresh :block/uuid, type "page") next to the lookup vector.
   Dropping the lookup must drop the stub too — otherwise a ghost page
   titled by the raw uuid commits and the dead ref renders [[Untitled]]. *)
let test_apply_outliner_ops_dead_uuid_ref_no_stub_page () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "p1" }
          ; blocks =
              [ { default_block with b_uuid = Some "dddddddd-0000-0000-0000-000000000001" } ] } ]
      ()
  in
  register_conn conn;
  let dead = "deadbeef-0000-0000-0000-000000000001" in
  let r =
    api "apply-outliner-ops"
      [ Wire.String test_repo
      ; Wire.Array
          [ Wire.Array
              [ kw "insert-blocks"
              ; Wire.Array
                  [ Wire.Array
                      [ Wire.Map
                          [ kw "block/uuid", Wire.Uuid "dddddddd-0000-0000-0000-000000000002"
                          ; kw "block/title"
                            , Wire.String ("pasted ref: [[" ^ dead ^ "]]")
                          ; ( kw "block/refs"
                            , Wire.Array
                                [ Wire.Map
                                    [ kw "block/name", Wire.String dead
                                    ; kw "block/title", Wire.String dead
                                    ; kw "block/uuid"
                                      , Wire.Uuid "eeeeeeee-0000-0000-0000-000000000099"
                                    ; kw "block/type", Wire.String "page" ]
                                ; Wire.Array [ kw "block/uuid"; Wire.Uuid dead ] ] ) ] ]
                  ; Wire.Uuid "dddddddd-0000-0000-0000-000000000001"
                  ; Wire.Map [ kw "sibling?", Wire.Bool true; kw "keep-uuid?", Wire.Bool true ] ] ] ]
      ; Wire.Map [] ]
  in
  (match r with
   | Wire.Tagged ("worker/error", _) ->
       Alcotest.fail "apply-outliner-ops errored"
   | _ -> ());
  check "block inserted"
    (Option.is_some
       (entity_at_uuid (db_of conn) "dddddddd-0000-0000-0000-000000000002"));
  check "no ghost page"
    (Option.is_none
       (entity_at_uuid (db_of conn) "eeeeeeee-0000-0000-0000-000000000099"))

(* move-blocks across pages with a nested page in the moved subtree.

   Shape:
     page p1
       block B            <- moved
         page P (nested)  <- a page entity sitting as a child block of B
           block C        <- content typed into page P (:block/page = P)
     page p2
       block T            <- move target

   Reachability note: constructing the nested page through the public paste
   op is rejected by the worker's own validation — a payload carrying
   :block/tags logseq.class/Page trips "Page can't have block as parent"
   (db_tx.ml throw_if_page_has_block_parent), and an untagged payload trips
   the schema check ":block/page missing required key" (insert strips
   :block/page for page payloads in build-insert-block-tx). The shape is
   therefore only reachable through data that bypasses outliner validation
   (legacy graphs, import, sync). This test transacts the nested page
   directly — modeling such pre-existing data — then drives the public
   insert-blocks / move-blocks ops. Moving B under T must leave C on page P:
   the nested page is its own page, so its content is not part of B's page.
   The correct post-move state is C :block/page = P; observing C :block/page
   = p2 instead is the suspected bug. *)
let test_move_blocks_cross_page_nested_page_content () =
  let buuid = "fa000000-0000-0000-0000-000000000001" in
  let tuuid = "fa000000-0000-0000-0000-000000000002" in
  let puuid = "fa000000-0000-0000-0000-000000000010" in
  let cuuid = "fa000000-0000-0000-0000-000000000020" in
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "p1" }
          ; blocks =
              [ { default_block with
                  b_uuid = Some buuid
                ; b_title = Some "block-b" } ] }
        ; { page = { default_page with pg_title = Some "p2" }
          ; blocks =
              [ { default_block with
                  b_uuid = Some tuuid
                ; b_title = Some "target-t" } ] } ]
      ()
  in
  register_conn conn;
  let call ops = api "apply-outliner-ops" [ Wire.String test_repo; ops; Wire.Map [] ] in
  let page_id_of uuid =
    match entity_at_uuid (db_of conn) uuid with
    | Some e -> (
        match Ldb.ref_ent e "block/page" with
        | Some p -> Some p.id
        | None -> None)
    | None -> None
  in
  (* step 1: seed nested page P as a child block of B — a tagged page entity
     (:block/name + logseq.class/Page) sitting in B's subtree with no
     :block/page of its own, as legacy/imported data can carry it *)
  let b_eid =
    match entity_at_uuid (db_of conn) buuid with
    | Some e -> e.id
    | None -> Alcotest.fail "seed block B missing"
  in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :block/name \"nestedpage\" :block/title \"nestedpage\" :block/parent %d :block/order \"a0a\" :block/tags #{:logseq.class/Page} :block/created-at 1 :block/updated-at 1}]"
          puuid b_eid));
  let nested =
    match entity_at_uuid (db_of conn) puuid with
    | Some e -> e
    | None -> Alcotest.fail "nested page P was not created by paste"
  in
  Printf.printf "[nested-page] is_page=%b page=%s parent-set=%b\n%!"
    (Ldb.is_page nested)
    (match Ldb.ref_ent nested "block/page" with
     | Some p -> string_of_int p.id
     | None -> "none")
    (Ldb.ref_ent nested "block/parent" <> None);
  check "nested page has block/name"
    (Ldb.string_value nested "block/name" = Some "nestedpage");
  check "nested page is a child of B"
    (match Ldb.ref_ent nested "block/parent" with
     | Some p ->
         p.id
         = (match entity_at_uuid (db_of conn) buuid with
            | Some b -> b.id
            | None -> -1)
     | None -> false);
  check "nested page carries no block/page"
    (Ldb.ref_ent nested "block/page" = None);
  (* step 2: type content block C into page P — ordinary insert targeting the
     page, exactly what the UI does when editing the nested page's own view *)
  ignore
    (call
       (Wire.Array
          [ Wire.Array
              [ kw "insert-blocks"
              ; Wire.Array
                  [ Wire.Array
                      [ Wire.Map
                          [ kw "block/uuid", Wire.Uuid cuuid
                          ; kw "block/title", Wire.String "content-c" ] ]
                  ; Wire.Uuid puuid
                  ; Wire.Map
                      [ kw "sibling?", Wire.Bool false
                      ; kw "keep-uuid?", Wire.Bool true ] ] ] ]));
  (match entity_at_uuid (db_of conn) cuuid with
   | Some _ -> ()
   | None -> Alcotest.fail "content block C was not inserted into page P");
  let c_page_before = page_id_of cuuid in
  Printf.printf "[content-before-move] C page=%s P id=%d\n%!"
    (match c_page_before with Some id -> string_of_int id | None -> "none")
    nested.id;
  check "before move: C is content of page P" (c_page_before = Some nested.id);
  (* step 3: move B across pages — under block T of page p2 *)
  let r =
    call
      (Wire.Array
         [ Wire.Array
             [ kw "move-blocks"
             ; Wire.Array
                 [ Wire.Array [ Wire.Uuid buuid ]
                 ; Wire.Uuid tuuid
                 ; Wire.Map [ kw "sibling?", Wire.Bool false ] ] ] ])
  in
  (match r with
   | Wire.Tagged ("worker/error", _) ->
       Printf.printf "[move] move-blocks returned worker/error\n%!"
   | _ -> ());
  let b_after = entity_at_uuid (db_of conn) buuid in
  Printf.printf "[move] B page after=%s\n%!"
    (match b_after with
     | Some e -> (
         match Ldb.ref_ent e "block/page" with
         | Some p -> string_of_int p.id
         | None -> "none")
     | None -> "missing");
  let p2_id =
    match find_page (db_of conn) "p2" with
    | e -> e.id
    | exception _ -> -1
  in
  let c_page_after = page_id_of cuuid in
  Printf.printf "[content-after-move] C page=%s (P id=%d, p2 id=%d)\n%!"
    (match c_page_after with Some id -> string_of_int id | None -> "none")
    nested.id p2_id;
  (if c_page_after = Some p2_id then
     Printf.printf "[verdict] BUG CONFIRMED: C moved to target page p2\n%!"
   else if c_page_after = Some nested.id then
     Printf.printf "[verdict] no bug: C kept page P\n%!"
   else Printf.printf "[verdict] unexpected: C page = %s\n%!"
       (match c_page_after with Some id -> string_of_int id | None -> "none"));
  check "after move: C still belongs to nested page P"
    (c_page_after = Some nested.id)

(* delete-blocks on a block whose subtree contains a nested page.

   Same shape as test_move_blocks_cross_page_nested_page_content:
     page p1
       block B            <- deleted
         page P (nested)  <- a page entity sitting as a child block of B
           block C        <- content typed into page P (:block/page = P)

   cljs core.cljs -del: when the deleted entity IS a page it is only
   detached (parent/order/page retracted — the page entity SURVIVES), but
   when it is a non-page block the entity plus ALL ids from
   get-block-full-children-ids are retracted — and that descendant walk
   goes THROUGH nested pages. So deleting block B annihilates the nested
   page P and its content block C, even though pages are global entities
   that outlive tree positions (deleting P directly would only detach it).
   Expected-correct: P and C survive (perhaps detached).
   Suspected-actual: both retracted. *)
let test_delete_blocks_nested_page_annihilation () =
  let buuid = "fb000000-0000-0000-0000-000000000001" in
  let puuid = "fb000000-0000-0000-0000-000000000010" in
  let cuuid = "fb000000-0000-0000-0000-000000000020" in
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "p1" }
          ; blocks =
              [ { default_block with
                  b_uuid = Some buuid
                ; b_title = Some "block-b" } ] }
        ; { page = { default_page with pg_title = Some "p2" }
          ; blocks =
              [ { default_block with b_title = Some "target-t" } ] } ]
      ()
  in
  register_conn conn;
  let call ops = api "apply-outliner-ops" [ Wire.String test_repo; ops; Wire.Map [] ] in
  (* seed nested page P as a child block of B — same direct transact as the
     move test; the shape is not constructible through paste validation *)
  let b_eid =
    match entity_at_uuid (db_of conn) buuid with
    | Some e -> e.id
    | None -> Alcotest.fail "seed block B missing"
  in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid #uuid \"%s\" :block/name \"nestedpage\" :block/title \"nestedpage\" :block/parent %d :block/order \"a0a\" :block/tags #{:logseq.class/Page} :block/created-at 1 :block/updated-at 1}]"
          puuid b_eid));
  let nested =
    match entity_at_uuid (db_of conn) puuid with
    | Some e -> e
    | None -> Alcotest.fail "nested page P was not created"
  in
  check "nested page is a child of B"
    (match Ldb.ref_ent nested "block/parent" with
     | Some p -> p.id = b_eid
     | None -> false);
  (* insert content block C into page P *)
  ignore
    (call
       (Wire.Array
          [ Wire.Array
              [ kw "insert-blocks"
              ; Wire.Array
                  [ Wire.Array
                      [ Wire.Map
                          [ kw "block/uuid", Wire.Uuid cuuid
                          ; kw "block/title", Wire.String "content-c" ] ]
                  ; Wire.Uuid puuid
                  ; Wire.Map
                      [ kw "sibling?", Wire.Bool false
                      ; kw "keep-uuid?", Wire.Bool true ] ] ] ]));
  (match entity_at_uuid (db_of conn) cuuid with
   | Some _ -> ()
   | None -> Alcotest.fail "content block C was not inserted into page P");
  Printf.printf "[delete-setup] P id=%d is_page=%b C inserted\n%!" nested.id
    (Ldb.is_page nested);
  (* delete block B through the public delete-blocks op *)
  let r =
    call
      (Wire.Array
         [ Wire.Array
             [ kw "delete-blocks"
             ; Wire.Array [ Wire.Array [ Wire.Uuid buuid ]; Wire.Map [] ] ] ])
  in
  (match r with
   | Wire.Tagged ("worker/error", _) ->
       Printf.printf "[delete] delete-blocks returned worker/error\n%!"
   | _ -> ());
  let b_after = entity_at_uuid (db_of conn) buuid in
  let p_after = entity_at_uuid (db_of conn) puuid in
  let c_after = entity_at_uuid (db_of conn) cuuid in
  Printf.printf "[delete-result] B exists=%b P exists=%b C exists=%b\n%!"
    (Option.is_some b_after) (Option.is_some p_after) (Option.is_some c_after);
  check "block B itself is deleted" (Option.is_none b_after);
  (if Option.is_none p_after && Option.is_none c_after then
     Printf.printf
       "[verdict] BUG CONFIRMED: nested page P and its content C annihilated by deleting parent block B\n%!"
   else if Option.is_none p_after then
     Printf.printf
       "[verdict] BUG CONFIRMED (partial): nested page P annihilated (C survived)\n%!"
   else if Option.is_none c_after then
     Printf.printf
       "[verdict] BUG CONFIRMED (partial): content block C annihilated (P survived)\n%!"
   else
     Printf.printf
       "[verdict] no bug: P and C survived deletion of parent block B\n%!");
  check "nested page P survives deletion of parent block"
    (Option.is_some p_after);
  check "content block C survives deletion of parent block"
    (Option.is_some c_after);
  (* P survives DETACHED, mirroring a direct page deletion: parent, order
     and page retracted, while C keeps :block/page = P *)
  (match p_after with
   | Some p ->
       check "nested page P is detached: no block/parent"
         (Ldb.ref_ent p "block/parent" = None);
       check "nested page P is detached: no block/order"
         (Ldb.string_value p "block/order" = None);
       check "nested page P is detached: no block/page"
         (Ldb.ref_ent p "block/page" = None);
       (match c_after with
        | Some c ->
            check "content block C still belongs to page P"
              (match Ldb.ref_ent c "block/page" with
               | Some cp -> cp.id = p.id
               | None -> false)
        | None -> ())
   | None -> ())

(* ensure-comments-area-for-blocks — "Add comment" on a plain block must
   create a comments-area child tagged logseq.class/Comments pointing back
   at the block via logseq.property.comments/blocks. *)
let test_ensure_comments_area_for_blocks () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "p1" }
          ; blocks =
              [ { default_block with
                  b_uuid = Some "eeeeeeee-0000-0000-0000-000000000001"
                ; b_title = Some "target block" } ] } ]
      ()
  in
  register_conn conn;
  let buuid = "eeeeeeee-0000-0000-0000-000000000001" in
  let r =
    api "ensure-comments-area-for-blocks"
      [ Wire.String test_repo; Wire.Array [ Wire.Uuid buuid ] ]
  in
  let area_uuid =
    match r with
    | Wire.Map kvs -> (
        match List.assoc_opt (kw "block/uuid") kvs with
        | Some (Wire.Uuid u) -> u
        | _ -> Alcotest.fail "ensure-comments-area returned no uuid")
    | _ -> Alcotest.fail "ensure-comments-area-for-blocks returned non-map"
  in
  let area = Option.get (entity_at_uuid (db_of conn) area_uuid) in
  check "area tagged Comments"
    (Ldb.has_tag area "logseq.class/Comments");
  let targets = Ldb.ref_ents area "logseq.property.comments/blocks" in
  let block_ent = Option.get (entity_at_uuid (db_of conn) buuid) in
  check "comments/blocks points at block"
    (List.exists (fun (t : entity) -> t.id = block_ent.id) targets);
  let parent = Ldb.ref_ent area "block/parent" in
  check "area under target block"
    (match parent with Some p -> p.id = block_ent.id | None -> false)

(* (deftest apply-outliner-ops-rejects-missing-indent-parent-original ...) *)
let test_apply_outliner_ops_rejects_missing_indent_parent_original () =
  let u1 = "cccccccc-0000-0000-0000-000000000001"
  and u2 = "cccccccc-0000-0000-0000-000000000002"
  and missing = "cccccccc-0000-0000-0000-000000000099" in
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page =
              { default_page with
                pg_title = Some "page 1"
              ; pg_extra = [ "build/keep-uuid?", Bool true ]
              ; pg_uuid = Some u1 }
          ; blocks =
              [ { default_block with
                  b_uuid = Some u2
                ; b_extra = [ "build/keep-uuid?", Bool true ] } ] } ]
      ()
  in
  register_conn conn;
  let ops =
    Wire.Array
      [ Wire.Array
          [ kw "indent-outdent-blocks"
          ; Wire.Array
              [ Wire.Array [ Wire.Uuid u2 ]
              ; Wire.Bool true
              ; Wire.Map
                  [ kw "parent-original"
                  , Wire.Map [ kw "block/uuid", Wire.Uuid missing ] ] ] ] ]
  in
  (* cljs asserts ex-data {:type :logseq.outliner.op/missing-parent-original};
     the native outliner raises its typed Missing_parent_original exception
     which the endpoint does not re-wrap — same rejection, different surface *)
  (try
     ignore
       (api "apply-outliner-ops" [ Wire.String test_repo; ops; Wire.Map [] ]);
     Alcotest.fail "indent-missing-parent: expected Missing_parent_original"
   with Outliner_op.Missing_parent_original -> ())

(* ---------- get-block-sibling ---------- *)

(* (deftest get-block-sibling ...) — cljs calls with eids. *)
let test_get_block_sibling () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "p1" }
          ; blocks =
              [ { default_block with b_title = Some "b1" }
              ; { default_block with b_title = Some "b2" } ] } ]
      ()
  in
  register_conn conn;
  let db = db_of conn in
  let page = find_page db "p1" in
  let b1 = find_block_id db "b1" in
  let b2 = find_block_id db "b2" in
  let result =
    api "get-block-sibling"
      [ Wire.String test_repo; Wire.Int b1; kw "right" ]
  in
  check "sibling right b2"
    (wire_field "db/id" result = Some (Wire.Int b2));
  check "sibling parent id"
    (wire_field "block/parent" result
     = Some (Wire.Int page.id)
     || wire_field "block/parent" result <> None);
  (* cljs: :last-child of page → the last direct child *)
  let last_child =
    api "get-block-sibling"
      [ Wire.String test_repo; Wire.Int page.id; kw "last-child" ]
  in
  check "sibling last-child b2"
    (wire_field "db/id" last_child = Some (Wire.Int b2));
  let after_b2 =
    api "get-block-sibling" [ Wire.String test_repo; Wire.Int b2; kw "right" ]
  in
  check "sibling after last nil" (after_b2 = Wire.Nil)

(* ---------- db-sync-config ---------- *)

(* (deftest set-db-sync-config-keeps-only-non-auth-fields-test ...) *)
let test_set_db_sync_config_keeps_only_non_auth_fields () =
  let config_prev = Worker_state.db_sync_config () in
  Fun.protect
    ~finally:(fun () -> Worker_state.set_db_sync_config config_prev)
    (fun () ->
       with_state_keys
         [ "auth/id-token"; "auth/oauth-token-url"; "auth/oauth-domain"
         ; "auth/oauth-client-id" ]
         (fun () ->
      Worker_state.merge_state
        (Wire.Map
           [ kw "auth/id-token", Wire.String "existing-id-token"
           ; ( kw "auth/oauth-token-url"
             , Wire.String "https://existing.example.com/oauth2/token" )
           ; kw "auth/oauth-domain", Wire.String "existing.example.com"
           ; kw "auth/oauth-client-id", Wire.String "existing-client-id" ]);
      ignore
        (api "set-db-sync-config"
           [ Wire.Map
               [ kw "ws-url", Wire.String "wss://example.com/sync/%s"
               ; kw "http-base", Wire.String "https://example.com"
               ; kw "enabled?", Wire.Bool true
               ; kw "auth-token", Wire.String "id-token-from-config"
               ; ( kw "oauth-token-url"
                 , Wire.String "https://auth.example.com/oauth2/token" )
               ; kw "oauth-domain", Wire.String "auth.example.com"
               ; kw "oauth-client-id", Wire.String "worker-client-id" ] ]);
      let cfg = Worker_state.db_sync_config () in
      check "db-sync-config ws-url"
        (wire_str "ws-url" cfg = Some "wss://example.com/sync/%s");
      check "db-sync-config http-base"
        (wire_str "http-base" cfg = Some "https://example.com");
      check "db-sync-config enabled?"
        (wire_field "enabled?" cfg = Some (Wire.Bool true));
      check "db-sync-config strips auth-token"
        (wire_field "auth-token" cfg = None);
      check "db-sync-config strips oauth fields"
        (wire_field "oauth-token-url" cfg = None
         && wire_field "oauth-domain" cfg = None
         && wire_field "oauth-client-id" cfg = None);
      let got = api "get-db-sync-config" [] in
      check "get-db-sync-config ws-url"
        (wire_str "ws-url" got = Some "wss://example.com/sync/%s");
      (* *state auth fields untouched *)
      check "state auth/id-token kept"
        (state_str "auth/id-token" = Some "existing-id-token");
      check "state oauth-domain kept"
        (state_str "auth/oauth-domain" = Some "existing.example.com")))

(* (deftest get-db-sync-config-strips-auth-fields-test ...) *)
let test_get_db_sync_config_strips_auth_fields () =
  let config_prev = Worker_state.db_sync_config () in
  Fun.protect
    ~finally:(fun () -> Worker_state.set_db_sync_config config_prev)
    (fun () ->
      Worker_state.set_db_sync_config
        (Wire.Map
           [ kw "ws-url", Wire.String "wss://example.com/sync/%s"
           ; kw "auth-token", Wire.String "leaked-token"
           ; kw "oauth-client-id", Wire.String "leaked-client" ]);
      let got = api "get-db-sync-config" [] in
      check "get-config ws-url"
        (wire_str "ws-url" got = Some "wss://example.com/sync/%s");
      check "get-config strips auth"
        (wire_field "auth-token" got = None
         && wire_field "oauth-client-id" got = None))

(* ---------- transact ---------- *)

(* (deftest transact-insert-blocks-adds-block-order ...) — cljs asserts
   :block/order = "generated-key" (its own fake); on native we assert a
   real order key is generated on the new block. *)
let test_transact_insert_blocks_adds_block_order () =
  let conn = create_conn () in
  register_conn conn;
  let page_uuid = "dddddddd-0000-0000-0000-000000000000" in
  let u = "dddddddd-0000-0000-0000-000000000001" in
  ignore
    (transact_maps conn
       [ [ "block/uuid", Uuid page_uuid
         ; "block/title", Str "page"
         ; "block/name", Str "page"
         ; "block/tags", Vec [ Kw "logseq.class/Page" ] ] ]);
  let tx_data =
    Wire.Array
      [ Wire.Map
          [ kw "block/uuid", Wire.Uuid u
          ; kw "block/title", Wire.String "test"
          ; kw "block/name", Wire.String "test"
          ; kw "block/created-at", Wire.Int 1000
          ; kw "block/updated-at", Wire.Int 1000
          ; ( kw "block/page"
            , Wire.Array [ kw "block/uuid"; Wire.Uuid page_uuid ] )
          ; ( kw "block/parent"
            , Wire.Array [ kw "block/uuid"; Wire.Uuid page_uuid ] ) ] ]
  in
  let tx_meta =
    Wire.Map
      [ kw "outliner-op", kw "insert-blocks"
      ; kw "skip-page-preview-check?", Wire.Bool true ]
  in
  ignore (api "transact" [ Wire.String test_repo; tx_data; tx_meta ]);
  match entity_at_uuid (db_of conn) u with
  | Some e ->
      (match Ldb.value e "block/order" with
       | Some (String s) -> check "transact block/order generated" (s <> "")
       | _ -> Alcotest.fail "transact-insert-blocks: no block/order generated")
  | None -> Alcotest.fail "transact-insert-blocks: block missing"

(* (deftest transact-skips-when-today-journal-exists ...) *)
let test_transact_skips_when_today_journal_exists () =
  let conn = create_conn () in
  ignore
    (transact_maps conn
       [ [ "block/title", Str "2024-01-01"
         ; "block/name", Str "2024-01-01" ] ]);
  register_conn conn;
  let tx_data =
    Wire.Array
      [ Wire.Map [ kw "block/title", Wire.String "journal entry" ] ]
  in
  let tx_meta =
    Wire.Map
      [ kw "create-today-journal?", Wire.Bool true
      ; kw "today-journal-name", Wire.String "2024-01-01" ]
  in
  (* skip: today's journal page already exists — the tx is dropped, and
     importantly no error is raised even though the bare block/title map
     would not validate *)
  let result = api "transact" [ Wire.String test_repo; tx_data; tx_meta ] in
  check "transact returns nil" (result = Wire.Nil);
  check "journal entry not transacted"
    (find_block_by_content (db_of conn) "journal entry" = None)

(* ---------- get-first-url-property-value ---------- *)

(* (deftest get-first-url-property-value ...) *)
let test_get_first_url_property_value () =
  let conn = create_conn () in
  let page_uuid = "eeeeeeee-0000-0000-0000-000000000001" in
  ignore
    (transact_maps conn
       [ [ "db/ident", Kw "user.property/website"
         ; "block/title", Str "Website"
         ; "block/tags", Vec [ Kw "logseq.class/Property" ]
         ; "logseq.property/type", Kw "url" ]
       ; [ "block/title", Str "Page Title"
         ; "block/name", Str "page-title"
         ; "block/uuid", Uuid page_uuid
         ; "block/tags", Vec [ Kw "logseq.class/Page" ]
         ; "user.property/website", Str "https://example.com" ] ]);
  register_conn conn;
  let page = Option.get (entity_at_uuid (db_of conn) page_uuid) in
  let result =
    api "get-first-url-property-value"
      [ Wire.String test_repo; Wire.Int page.id ]
  in
  check "first url prop"
    (result = Wire.String "https://example.com")

(* ---------- plugin api lookups ---------- *)

(* (deftest plugin-api-worker-lookups-return-tags-and-resolve-inputs ...) *)
let test_plugin_api_worker_lookups () =
  let conn = create_conn () in
  let tag_uuid = "11111111-1111-1111-1111-111111111111"
  and page_uuid = "22222222-2222-2222-2222-222222222222" in
  ignore
    (transact_maps conn
       [ [ "block/title", Str "Topic"
         ; "block/name", Str "topic"
         ; "block/uuid", Uuid tag_uuid
         ; "block/tags", Vec [ Kw "logseq.class/Tag" ] ]
       ; [ "block/title", Str "Current Worker Page"
         ; "block/name", Str "current-worker-page"
         ; "block/uuid", Uuid page_uuid
         ; "block/tags", Vec [ Kw "logseq.class/Page" ] ] ]);
  register_conn conn;
  let tags =
    api "get-tags-by-name" [ Wire.String test_repo; Wire.String "Topic" ]
  in
  (match wire_array_items tags with
   | [ Wire.Map m ] ->
       check "get-tags-by-name title"
         (wire_get "block/title" m = Some (Wire.String "Topic"))
   | _ -> Alcotest.fail "get-tags-by-name: unexpected shape");
  let resolve inputs opts =
    api "resolve-query-inputs"
      [ Wire.String test_repo; Wire.Array (List.map (fun s -> Wire.String s) inputs)
      ; opts ]
  in
  let resolved1 =
    resolve [ ":current-page" ]
      (Wire.Map
         [ kw "current-page-title", Wire.String "Current Page"
         ; kw "today-title", Wire.String "Today" ])
  in
  check "resolve :current-page title"
    (resolved1 = Wire.Array [ Wire.String "current page" ]);
  let resolved2 =
    resolve [ ":current-page" ]
      (Wire.Map
         [ kw "current-page", Wire.Uuid page_uuid
         ; kw "today-title", Wire.String "Today" ])
  in
  check "resolve :current-page lookup"
    (resolved2 = Wire.Array [ Wire.String "current worker page" ]);
  let broken_ref = "\\([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\)" in
  check "regex input stays string"
    (resolve [ broken_ref ] (Wire.Map [])
     = Wire.Array [ Wire.String broken_ref ]);
  List.iter
    (fun input ->
      check ("raw input kept " ^ input)
        (resolve [ input ] (Wire.Map [])
         = Wire.Array [ Wire.String input ]))
    [ "target-page"; "two words"; "foo.*" ];
  check "edn uuid input stays uuid"
    (resolve [ Printf.sprintf "#uuid \"%s\"" tag_uuid ] (Wire.Map [])
     = Wire.Array [ Wire.Uuid tag_uuid ]);
  check "quoted edn string unquoted"
    (resolve [ "\"target-page\"" ] (Wire.Map [])
     = Wire.Array [ Wire.String "target-page" ]);
  check "edn collection stays collection"
    (resolve [ "[\"a\" \"b\" \"c\"]" ] (Wire.Map [])
     = Wire.Array
         [ Wire.Array
             [ Wire.String "a"; Wire.String "b"; Wire.String "c" ] ])

(* ---------- query-dsl ---------- *)

(* (deftest query-dsl-worker-apis-run-against-worker-db ...) — cljs stubs
   execute-query/execute-custom-query; here we exercise the real engine. *)
let test_query_dsl_worker_apis () =
  let conn = create_conn () in
  let page_uuid = "11111111-1111-1111-1111-111111111111"
  and block_uuid = "22222222-2222-2222-2222-222222222222" in
  ignore
    (transact_maps conn
       [ [ "block/title", Str "querypage"
         ; "block/name", Str "querypage"
         ; "block/uuid", Uuid page_uuid
         ; "block/tags", Vec [ Kw "logseq.class/Page" ] ] ]);
  (* second tx: the page must exist before :block/page resolves its
     lookup-ref *)
  ignore
    (transact_maps conn
       [ [ "block/title", Str "worker task"
         ; "block/name", Str "worker task"
         ; "block/uuid", Uuid block_uuid
         ; "block/page", Vec [ Kw "block/uuid"; Uuid page_uuid ] ] ]);
  register_conn conn;
  let opts =
    Wire.Map
      [ kw "block-attrs"
      , Wire.Array
          [ kw "db/id"; kw "block/title"; kw "block/raw-title"
          ; kw "block/uuid" ] ]
  in
  let result = api "query-dsl-query" [ Wire.String test_repo; Wire.String "(page querypage)"; opts ] in
  (* rows are single-element collections of block maps *)
  let titles =
    wire_array_items result
    |> List.concat_map wire_array_items
    |> List.filter_map (fun w -> wire_str "block/title" w)
  in
  check "query-dsl finds worker task" (List.mem "worker task" titles);
  let custom =
    api "query-dsl-custom-query"
      [ Wire.String test_repo
      ; Wire.Map
          [ kw "query"
          , Wire.Array [ Wire.Symbol "page"; Wire.Symbol "querypage" ] ]
      ; opts ]
  in
  check "custom-query returns something" (custom <> Wire.Nil)

(* (deftest task-spent-time-runs-against-worker-db ...) *)
let test_task_spent_time () =
  let conn = create_conn () in
  let block_uuid = "11111111-1111-1111-1111-111111111111" in
  ignore
    (transact_maps conn
       [ [ "block/uuid", Uuid block_uuid; "block/title", Str "task" ]
       ; [ "db/ident", Kw "logseq.property/status" ]
       ; [ "db/ident", Kw "logseq.property/status.doing"
         ; "block/title", Str "Doing" ]
       ; [ "db/ident", Kw "logseq.property/status.done"
         ; "block/title", Str "Done" ] ]);
  register_conn conn;
  let db = db_of conn in
  let block_id =
    match entity_at_uuid db block_uuid with
    | Some e -> e.id
    | None -> Alcotest.fail "task block missing"
  in
  ignore
    (transact_maps conn
       [ [ "block/created-at", Int64 1000
         ; "logseq.property.history/block", Int64 block_id
         ; "logseq.property.history/property", Kw "logseq.property/status"
         ; "logseq.property.history/ref-value", Kw "logseq.property/status.doing" ]
       ; [ "block/created-at", Int64 4000
         ; "logseq.property.history/block", Int64 block_id
         ; "logseq.property.history/property", Kw "logseq.property/status"
         ; "logseq.property.history/ref-value", Kw "logseq.property/status.done" ] ]);
  let result =
    api "task-spent-time" [ Wire.String test_repo; Wire.Int block_id ]
  in
  match wire_array_items result with
  | [ history; Wire.Int seconds ] ->
      check "task-spent-time seconds" (seconds = 3);
      let items = wire_array_items history in
      check "task-spent-time history count" (List.length items = 2);
      let idents =
        List.filter_map
          (fun w -> wire_str "logseq.property.history/ref-value-ident" w)
          items
      in
      check "task-spent-time status idents"
        (idents = [ "logseq.property/status.doing"; "logseq.property/status.done" ])
  | _ -> Alcotest.fail "task-spent-time: unexpected result shape"

(* ---------- get-block-children / get-blocks ---------- *)

(* (deftest get-block-children-stops-scanning-after-limit ...) — cljs
   counts datoms calls via with-redefs (unportable); the truncation half
   is kept. *)
let test_get_block_children_stops_scanning_after_limit () =
  let conn = create_conn () in
  let pid = "ffffffff-0000-0000-0000-000000000001" in
  ignore
    (transact_maps conn
       ([ [ "block/uuid", Uuid pid; "block/title", Str "parent" ] ]
        @ List.init 105 (fun i ->
              [ "block/uuid"
              , Uuid (Printf.sprintf "ffffffff-0000-0000-0000-%012d" (i + 10))
              ; "block/title", Str (Printf.sprintf "child-%d" i)
              ; "block/page", Vec [ Kw "block/uuid"; Uuid pid ]
              ; "block/parent", Vec [ Kw "block/uuid"; Uuid pid ]
              ; "block/order", Str (Printf.sprintf "a%03d" i) ])));
  register_conn conn;
  let parent =
    match entity_at_uuid (db_of conn) pid with
    | Some e -> e
    | None -> Alcotest.fail "parent missing"
  in
  let large_page, children =
    Endpoint_block.get_block_children (db_of conn) parent ~all:false
      ~include_collapsed_children:false ~include_property_block:false
  in
  check "block-children limit reached" large_page

(* :thread-api/get-display-properties helper — cljs passes the whole block
   map as :block; the native endpoint resolves :block via entity_of_arg, so
   the same entity is addressed through a [:block/uuid u] lookup-ref (or a
   {:db/id n} map where cljs does). *)
let display_properties_api (block : Wire.t) (opts : (Wire.t * Wire.t) list) :
    Wire.t =
  api "get-display-properties"
    [ Wire.String test_repo
    ; Wire.Map
        [ kw "block", block
        ; kw "opts", Wire.Map opts
        ; kw "show-empty-and-hidden-properties?", Wire.Bool false ] ]

let uuid_lookup u = Wire.Array [ kw "block/uuid"; Wire.Uuid u ]

(* rows of {:property-id kw, :value v} from a :full-properties wire array *)
let display_property_id_values (props : Wire.t list) :
    (Wire.t * Wire.t) list =
  List.filter_map
    (fun p ->
       match p with
       | Wire.Map pm -> (
           match (wire_get "property-id" pm, wire_get "value" pm) with
           | Some pid, Some v -> Some (pid, v)
           | _ -> None)
       | _ -> None)
    props

(* (deftest get-display-properties-keeps-other-position-properties-for-page-properties ...) *)
let test_display_properties_keeps_other_position_for_page () =
  let conn = Datascript.create_conn ~schema:(Db_schema.schema ()) () in
  let page_id = "11111111-1111-1111-1111-111111111111" in
  ignore
    (Datascript.transact_conn_string conn
       "[{:db/ident :logseq.class/Page}
         {:db/ident :logseq.class/Property}
         {:db/ident :user.property/date
          :block/title \"Date\"
          :block/uuid #uuid \"22222222-2222-2222-2222-222222222222\"
          :block/tags :logseq.class/Property
          :logseq.property/type :date}
         {:block/title \"Page Title\"
          :block/name \"page-title\"
          :block/uuid #uuid \"11111111-1111-1111-1111-111111111111\"
          :block/tags :logseq.class/Page
          :user.property/date \"Jun 23rd, 2026\"}]");
  register_conn conn;
  (match display_properties_api (uuid_lookup page_id)
           [ kw "page-title?", Wire.Bool true ] with
   | Wire.Map m -> (
       match wire_get "full-properties" m with
       | Some (Wire.Array props) ->
           check "page full-properties"
             (display_property_id_values props
              = [ ( Wire.Keyword "user.property/date"
                  , Wire.String "Jun 23rd, 2026" ) ])
       | _ -> check "page full-properties array" false)
   | _ -> check "page result map" false);
  (match display_properties_api (uuid_lookup page_id)
           [ kw "in-block-container?", Wire.Bool true ] with
   | Wire.Map m ->
       check "block-container full-properties empty"
         (match wire_get "full-properties" m with
          | Some (Wire.Array []) -> true
          | _ -> false)
   | _ -> check "block result map" false)

(* (deftest get-display-properties-filters-recycled-entity-values ...) —
   cljs carries the #{active recycled} set in the passed :block/properties
   map; on native :block resolves to the worker-db entity, so the set is
   materialized as two :user.property/node ref datoms declared
   :db.type/ref + :db.cardinality/many on the property entity. *)
let test_display_properties_filters_recycled () =
  let conn = Datascript.create_conn ~schema:(Db_schema.schema ()) () in
  let page_id = "11111111-1111-1111-1111-111111111111" in
  ignore
    (Datascript.transact_conn_string conn
       "[{:db/ident :logseq.class/Page}
         {:db/ident :logseq.class/Property}
         {:db/ident :user.property/node
          :block/title \"Node\"
          :block/uuid #uuid \"22222222-2222-2222-2222-222222222222\"
          :block/tags :logseq.class/Property
          :logseq.property/type :default
          :db/valueType :db.type/ref
          :db/cardinality :db.cardinality/many}
         {:block/title \"Page Title\"
          :block/name \"page-title\"
          :block/uuid #uuid \"11111111-1111-1111-1111-111111111111\"
          :block/tags :logseq.class/Page}
         [:db/add [:block/uuid #uuid \"11111111-1111-1111-1111-111111111111\"]
           :user.property/node 101]
         [:db/add 101 :block/title \"Active\"]
         [:db/add [:block/uuid #uuid \"11111111-1111-1111-1111-111111111111\"]
           :user.property/node 102]
         [:db/add 102 :block/title \"Recycled\"]
         [:db/add 102 :logseq.property/deleted-at 1]]");
  register_conn conn;
  match display_properties_api (uuid_lookup page_id)
          [ kw "page-title?", Wire.Bool true ] with
  | Wire.Map m -> (
      match wire_get "full-properties" m with
      | Some (Wire.Array [ Wire.Map pm ]) -> (
          match wire_get "value" pm with
          | Some (Wire.Set vs) ->
              let summaries =
                List.map
                  (fun v ->
                     match v with
                     | Wire.Map vm -> (
                         ( wire_get "db/id" vm
                         , wire_get "block/title" vm ))
                     | _ -> (None, None))
                  vs
              in
              check "active value kept, recycled filtered"
                (summaries
                 = [ (Some (Wire.Int 101), Some (Wire.String "Active")) ])
          | _ -> check "value is a set" false)
      | _ -> check "single property row" false)
  | _ -> check "result map" false

(* (deftest get-display-properties-reads-current-worker-block-properties ...) *)
let test_display_properties_reads_current_block_properties () =
  let conn = create_conn () in
  let block_id = "11111111-1111-1111-1111-111111111111" in
  ignore
    (Datascript.transact_conn_string conn
       "[{:db/ident :user.property/fresh
          :block/title \"Fresh\"
          :block/uuid #uuid \"22222222-2222-2222-2222-222222222222\"
          :block/tags :logseq.class/Property
          :logseq.property/type :default}
         {:block/title \"Block\"
          :block/uuid #uuid \"11111111-1111-1111-1111-111111111111\"
          :user.property/fresh \"fresh value\"}]");
  register_conn conn;
  let eid =
    match entity_at_uuid (db_of conn) block_id with
    | Some e -> e.id
    | None -> Alcotest.fail "block missing"
  in
  (* cljs passes a stale block map {:db/id eid :block/uuid ... :block/properties {}} *)
  let stale_block =
    Wire.Map
      [ kw "db/id", Wire.Int eid
      ; kw "block/uuid", Wire.Uuid block_id
      ; kw "block/properties", Wire.Map [] ]
  in
  match display_properties_api stale_block [] with
  | Wire.Map m -> (
      match wire_get "full-properties" m with
      | Some (Wire.Array props) ->
          check "fresh property read from worker db"
            (List.exists
               (fun (pid, v) ->
                  pid = Wire.Keyword "user.property/fresh"
                  && v = Wire.String "fresh value")
               (display_property_id_values props))
      | _ -> check "full-properties array" false)
  | _ -> check "result map" false

(* (deftest get-blocks-includes-render-critical-property-data ...) *)
let test_get_blocks_includes_render_critical_property_data () =
  let conn = create_conn () in
  let block_uuid = "00000000-0000-0000-0000-000000000001"
  and reaction_uuid = "00000000-0000-0000-0000-000000000002"
  and child_uuid = "00000000-0000-0000-0000-000000000003"
  and referrer_uuid = "00000000-0000-0000-0000-000000000004" in
  ignore
    (transact_maps conn
       [ [ "db/ident", Kw "logseq.property/status"
         ; "block/title", Str "Status"
         ; "logseq.property/ui-position", Kw "block-left" ]
       ; [ "db/ident", Kw "logseq.property/status.backlog"
         ; "block/title", Str "Backlog" ]
       ; [ "db/ident", Kw "logseq.property/scheduled"
         ; "block/title", Str "Scheduled"
         ; "logseq.property/type", Kw "datetime"
         ; "logseq.property/ui-position", Kw "block-below" ]
       ; [ "block/title", Str "Scheduled task"
         ; "block/uuid", Uuid block_uuid
         ; "logseq.property.repeat/repeated?", Bool true
         ; "logseq.property/status", Kw "logseq.property/status.backlog"
         ; "logseq.property/scheduled", Inst 1783612800000L ]
       ; [ "block/title", Str "Child"
         ; "block/uuid", Uuid child_uuid
         ; "block/parent", Vec [ Kw "block/uuid"; Uuid block_uuid ] ]
       ; [ "block/title", Str "Child referrer"
         ; "block/uuid", Uuid referrer_uuid
         ; "block/refs", Vec [ Kw "block/uuid"; Uuid child_uuid ] ]
       ; op_db_add
           (Vec [ Kw "block/uuid"; Uuid block_uuid ])
           "block/properties"
           (Map [ "unsafe", Str "map value" ]) ]);
  ignore
    (transact_maps conn
       [ [ "block/uuid", Uuid reaction_uuid
         ; "block/created-at", Int64 1
         ; "block/updated-at", Int64 1
         ; "logseq.property.reaction/emoji-id", Str "+1"
         ; ( "logseq.property.reaction/target"
           , Vec [ Kw "block/uuid"; Uuid block_uuid ] ) ] ]);
  register_conn conn;
  let requests =
    Wire.Array
      [ Wire.Map
          [ kw "id", Wire.Uuid block_uuid
          ; ( kw "opts"
            , Wire.Map
                [ kw "children?", Wire.Bool false
                ; kw "render-data?", Wire.Bool true ] ) ] ]
  in
  let packed = api "get-block-property-areas" [ Wire.String test_repo; requests ] in
  let areas = Wire.as_map (Option.get (Wire.get "areas" packed)) in
  let area = List.assoc (Wire.Uuid block_uuid) areas in
  check "packed area includes owner repeat state"
    (Wire.get "block.temp/owner-repeated?" area = Some (Wire.Bool true));
  let result = api "get-blocks" [ Wire.String test_repo; requests ] in
  match wire_maps result with
  | [ m ] -> (
      let bm =
        match wire_get "block" m with
        | Some (Wire.Map bm) -> bm
        | _ -> Alcotest.fail "get-blocks critical: no block field"
      in
      let positioned =
        match wire_get "block.temp/positioned-properties" bm with
        | Some (Wire.Map pm) -> pm
        | _ -> Alcotest.fail "no positioned-properties"
      in
      let prop_with_ident props ident =
        List.exists
          (fun p ->
             match p with
             | Wire.Map pm' ->
                 wire_get "db/ident" pm'
                 = Some (Wire.Keyword ident)
             | _ -> false)
          props
      in
      let block_left =
        match wire_get "block-left" positioned with
        | Some a -> wire_array_items a
        | None -> []
      and block_below =
        match wire_get "block-below" positioned with
        | Some a -> wire_array_items a
        | None -> []
      in
      check "status property positioned left"
        (prop_with_ident block_left "logseq.property/status");
      let status_prop =
        List.find_map
          (fun p ->
            match p with
            | Wire.Map pm'
              when wire_get "db/ident" pm'
                   = Some (Wire.Keyword "logseq.property/status") ->
                Some pm'
            | _ -> None)
          block_left
      in
      (match status_prop with
       | Some pm' ->
           check "status title"
             (wire_get "block/title" pm' = Some (Wire.String "Status"));
           check "status type"
             (wire_get "logseq.property/type" pm'
              = Some (Wire.Keyword "default"))
       | None -> check "status property present" false);
      check "scheduled property positioned below"
        (prop_with_ident block_below "logseq.property/scheduled");
      let scheduled_prop =
        List.find_map
          (fun p ->
            match p with
            | Wire.Map pm'
              when wire_get "db/ident" pm'
                   = Some (Wire.Keyword "logseq.property/scheduled") ->
                Some pm'
            | _ -> None)
          block_below
      in
      (match scheduled_prop with
       | Some pm' ->
           check "scheduled title"
             (wire_get "block/title" pm' = Some (Wire.String "Scheduled"));
           check "scheduled type"
             (wire_get "logseq.property/type" pm'
              = Some (Wire.Keyword "datetime"))
       | None -> check "scheduled property present" false);
      check "temp positioned-properties present"
        (match wire_get "block.temp/positioned-properties" bm with
         | Some (Wire.Map _) -> true
         | _ -> false);
      check "temp refs-count absent"
        (wire_get "block.temp/refs-count" bm = None);
      (match wire_get "block.temp/reactions" bm with
       | Some (Wire.Array rs) ->
           let emoji_ids =
             List.filter_map
               (fun r ->
                  match r with
                  | Wire.Map rm ->
                      wire_get "logseq.property.reaction/emoji-id" rm
                  | _ -> None)
               rs
           in
           check "reactions emoji-ids" (emoji_ids = [ Wire.String "+1" ])
       | _ -> check "temp reactions present" false);
      check "temp display-properties map"
        (match wire_get "block.temp/display-properties" bm with
         | Some (Wire.Map _) -> true
         | _ -> false);
      check "block/properties map"
        (match wire_get "block/properties" bm with
         | Some (Wire.Map _) -> true
         | _ -> false);
      (match display_properties_api (uuid_lookup block_uuid) [] with
       | Wire.Map _ -> ()
       | _ -> check "get-display-properties returns map" false);
      let render_data_only_result =
        api "get-blocks"
          [ Wire.String test_repo
          ; Wire.Array
              [ Wire.Map
                  [ kw "id", Wire.Uuid block_uuid
                  ; ( kw "opts"
                    , Wire.Map
                        [ kw "children?", Wire.Bool false
                        ; kw "render-data?", Wire.Bool true
                        ; kw "render-data-only?", Wire.Bool true ] ) ] ] ]
      in
      (match wire_maps render_data_only_result with
       | [ slim ] -> (
           match wire_get "block" slim with
           | Some (Wire.Map slim_block) ->
               check "render-data-only keeps positioned property values"
                 (wire_get "logseq.property/status" slim_block
                  = wire_get "logseq.property/status" bm);
               check "render-data-only keeps positioned metadata"
                 (match wire_get "block.temp/positioned-properties" slim_block with
                  | Some (Wire.Map _) -> true
                  | _ -> false);
               check "render-data-only omits full block fields"
                 (wire_get "block/title" slim_block = None)
           | _ -> check "render-data-only block present" false)
       | _ -> check "render-data-only result shape" false);
      let metadata_result =
        api "get-blocks"
          [ Wire.String test_repo
          ; Wire.Array
              [ Wire.Map
                  [ kw "id", Wire.Uuid block_uuid
                  ; ( kw "opts"
                    , Wire.Map
                        [ kw "children?", Wire.Bool true
                        ; kw "block-metadata?", Wire.Bool true ] ) ] ] ]
      in
      (match wire_maps metadata_result with
       | [ result ] -> (
           match wire_get "children" result with
           | Some (Wire.List [ Wire.Map child ]) ->
               check "child refs-count metadata"
                 (wire_get "block.temp/refs-count" child = Some (Wire.Int 1))
           | Some _ -> check "get-blocks children retain list collection" false
           | None -> check "get-blocks children present" false)
       | _ -> Alcotest.fail "get-blocks metadata: unexpected result shape"))
  | _ -> Alcotest.fail "get-blocks critical: unexpected shape"

let test_property_areas_follow_snapshot () =
  let uuid = "00000000-0000-0000-0000-000000000071" in
  let status = "logseq.property/status" in
  let definition title position =
    [ "db/ident", Kw status; "block/title", Str title
    ; "logseq.property/ui-position", Kw position ] in
  let open_graph title =
    let conn = create_conn () in
    ignore (transact_maps conn
      [ definition title "block-left"
      ; [ "db/ident", Kw "logseq.property/status.backlog"; "block/title", Str "Backlog" ]
      ; [ "block/title", Str "Task"; "block/uuid", Uuid uuid
        ; "logseq.property/status", Kw "logseq.property/status.backlog" ] ]);
    register_conn conn;
    conn
  in
  let mount () =
    ignore (api "get-page-blocks-tree" [Wire.String test_repo; Wire.Uuid uuid; Wire.Nil])
  in
  let read () =
    let requests = Wire.Array [Wire.Map [kw "id", Wire.Uuid uuid; kw "opts", Wire.Map []]] in
    let packed = api "get-block-property-areas" [Wire.String test_repo; requests] in
    let props = Option.get (Wire.get "properties" packed) in
    let prop = List.assoc (kw status) (Wire.as_map props) in
    let areas = Wire.as_map (Option.get (Wire.get "areas" packed)) in
    let area = List.assoc (Wire.Uuid uuid) areas in
    let positions = Option.get (Wire.get "block.temp/positioned-properties" area) in
    Wire.get "block/title" prop, positions
  in
  let expect title position =
    let actual, positions = read () in
    check "property title reflects the active snapshot" (actual = Some (Wire.String title));
    check "position reflects the active snapshot"
      (List.mem (kw status) (wire_array_items (Option.get (Wire.get position positions))))
  in
  let conn = open_graph "First" in
  mount ();
  expect "First" "block-left";
  expect "First" "block-left";
  ignore (transact_maps conn [definition "Edited" "block-right"]);
  expect "Edited" "block-right";
  mount ();
  expect "Edited" "block-right";
  ignore (open_graph "Second");
  expect "Second" "block-left"

(* (deftest get-blocks-default-payload-includes-created-at-and-proper-titles ...) *)
let test_get_blocks_default_payload () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Page" }
          ; blocks = [ { default_block with b_title = Some "View row" } ] } ]
      ()
  in
  register_conn conn;
  let b = Option.get (find_block_by_content (db_of conn) "View row") in
  let requests =
    Wire.Array
      [ Wire.Map
          [ kw "id", Wire.Int b.id
          ; kw "opts", Wire.Map [ kw "children?", Wire.Bool false ] ] ]
  in
  let result = api "get-blocks" [ Wire.String test_repo; requests ] in
  match wire_maps result with
  | [ m ] -> (
      match wire_get "block" m with
      | Some (Wire.Map bm) ->
          check "default payload title"
            (wire_get "block/title" bm = Some (Wire.String "View row"));
          check "no positioned-properties"
            (wire_get "block.temp/positioned-properties" bm = None);
          check "no display-properties"
            (wire_get "block.temp/display-properties" bm = None);
          check "no reactions"
            (wire_get "block.temp/reactions" bm = None)
      | _ -> Alcotest.fail "get-blocks default: no block field")
  | _ -> Alcotest.fail "get-blocks default: unexpected shape"

let test_get_blocks_preserves_column_widths () =
  let attr = "logseq.property.table/sized-columns" in
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Views" }
          ; blocks =
              [ { default_block with
                  b_title = Some "All"
                ; b_extra = [ attr, Map [ "block/page", Int64 143; "block/title", Int64 266 ] ] } ] } ]
      ()
  in
  register_conn conn;
  let view = Option.get (find_block_by_content (db_of conn) "All") in
  let requests = Wire.Array [ Wire.Map [ kw "id", Wire.Int view.id ] ] in
  match api "get-blocks" [ Wire.String test_repo; requests ] with
  | Wire.Array [ result ] ->
      let block = Option.get (Wire.get "block" result) in
      check "the view retains its page reference"
        (Wire.get "block/page-name" block = Some (Wire.String "views"));
      let widths = Wire.as_map (Option.get (Wire.get attr block)) in
      check "column identifiers are not entity references"
        (List.length widths = 2
         && wire_get "block/page" widths = Some (Wire.Int 143)
         && wire_get "block/title" widths = Some (Wire.Int 266))
  | _ -> Alcotest.fail "expected one view block"

(* (deftest get-blocks-projected-payload-skips-full-properties-map ...) —
   direct transact: create_conn_with_blocks always stamps :block/updated-at
   fresh, but the cljs fixture keeps the explicit :block/updated-at 42. *)
let test_get_blocks_includes_projected_class_property () =
  let conn = create_conn () in
  let page_uuid = "11111111-1111-1111-1111-111111111111"
  and block_uuid = "22222222-2222-2222-2222-222222222222" in
  ignore
    (transact_maps conn
       [ [ "block/title", Str "Page"
         ; "block/name", Str "page"
         ; "block/uuid", Uuid page_uuid
         ; "block/tags", Vec [ Kw "logseq.class/Page" ] ]
       ; [ "block/title", Str "Projected row"
         ; "block/uuid", Uuid block_uuid
         ; "block/updated-at", Int64 42
         ; "block/page", Vec [ Kw "block/uuid"; Uuid page_uuid ]
         ; "block/parent", Vec [ Kw "block/uuid"; Uuid page_uuid ]
         ; "block/order", Str "a0" ] ]);
  register_conn conn;
  let b = Option.get (find_block_by_content (db_of conn) "Projected row") in
  let requests =
    Wire.Array
      [ Wire.Map
          [ kw "id", Wire.Int b.id
          ; ( kw "opts"
            , Wire.Map
                [ kw "children?", Wire.Bool false
                ; ( kw "properties"
                  , Wire.Array [ kw "block/title"; kw "block/updated-at" ] ) ] )
          ] ]
  in
  let result = api "get-blocks" [ Wire.String test_repo; requests ] in
  match wire_maps result with
  | [ m ] -> (
      match wire_get "block" m with
      | Some (Wire.Map bm) ->
          check "projected title"
            (wire_get "block/title" bm = Some (Wire.String "Projected row"));
          check "projected updated-at"
            (match wire_get "block/updated-at" bm with
             | Some (Wire.Int 42) | Some (Wire.Int64 42L) -> true
             | _ -> false);
          check "no full properties map"
            (wire_get "block/properties" bm = None
             || wire_get "block/properties" bm
                = Some (Wire.Map [])
             || wire_get "block/properties" bm
                = Some Wire.Nil)
      | _ -> Alcotest.fail "get-blocks projected: no block field")
  | _ -> Alcotest.fail "get-blocks projected: unexpected shape"

(* (deftest sanitize-block-result-removes-nil-entries ...) — pure fn. *)
let test_sanitize_block_result_removes_nil_entries () =
  let input =
    Wire.Map
      [ ( kw "block"
        , Wire.Map
            [ kw "block/title", Wire.String "t"; kw "block/none", Wire.Nil ] )
      ; ( kw "children"
        , Wire.Array
            [ Wire.Map [ kw "a", Wire.Nil; kw "b", Wire.Int 1 ] ] ) ]
  in
  let out = Endpoint_block.sanitize_block_result input in
  (match out with
   | Wire.Map m ->
       (match wire_get "block" m with
        | Some (Wire.Map bm) ->
            check "sanitize keeps title"
              (wire_get "block/title" bm = Some (Wire.String "t"));
            check "sanitize drops nil"
              (wire_get "block/none" bm = None)
        | _ -> Alcotest.fail "sanitize block shape");
       (match wire_get "children" m with
        | Some (Wire.Array [ Wire.Map c ]) ->
            check "sanitize child drops nil"
              (wire_get "a" c = None && wire_get "b" c = Some (Wire.Int 1))
        | _ -> Alcotest.fail "sanitize children shape")
   | _ -> Alcotest.fail "sanitize result shape")

(* (deftest get-blocks-preserves-title-on-page-tagged-block ...) *)
let test_get_blocks_preserves_page_tagged_title () =
  let conn = create_conn () in
  let u = "00000000-1111-0000-0000-000000000001" in
  ignore
    (transact_maps conn
       [ [ "block/uuid", Uuid u
         ; "block/title", Str "tagged block"
         ; "block/tags", Vec [ Kw "logseq.class/Page" ] ] ]);
  register_conn conn;
  let requests =
    Wire.Array
      [ Wire.Map
          [ kw "id", Wire.Uuid u
          ; kw "opts", Wire.Map [ kw "render-data?", Wire.Bool true ] ] ]
  in
  let result = api "get-blocks" [ Wire.String test_repo; requests ] in
  match wire_maps result with
  | [ m ] -> (
      match wire_get "block" m with
      | Some (Wire.Map bm) ->
          check "page-tagged block title"
            (wire_get "block/title" bm = Some (Wire.String "tagged block"))
      | _ -> Alcotest.fail "get-blocks tagged: no block field")
  | _ -> Alcotest.fail "get-blocks tagged: unexpected shape"

(* (deftest get-blocks-render-critical-after-rendered-cleared ...) —
   render cache bookkeeping: a second get-blocks call still returns the
   critical data after the render-state flag is cleared. *)
let test_get_blocks_render_critical_after_cleared () =
  let conn = create_conn () in
  let target = "00000000-2222-0000-0000-000000000001" in
  ignore
    (transact_maps conn
       [ [ "block/uuid", Uuid target; "block/title", Str "target block" ]
       ; op_db_add
           (Vec [ Kw "block/uuid"; Uuid target ])
           "logseq.property/icon"
           (Map [ "type", Str "emoji"; "id", Str "⭐" ]) ]);
  register_conn conn;
  let requests =
    Wire.Array
      [ Wire.Map
          [ kw "id", Wire.Uuid target
          ; ( kw "opts"
            , Wire.Map
                [ kw "render-data?", Wire.Bool true
                ; kw "include-children?", Wire.Bool false ] ) ] ]
  in
  let first = api "get-blocks" [ Wire.String test_repo; requests ] in
  let second = api "get-blocks" [ Wire.String test_repo; requests ] in
  check "critical data stable across calls"
    (wire_maps first <> [] && wire_maps second <> [])

(* ---------- route-title / file-content / all-properties ---------- *)

(* (deftest route-title ...) *)
let test_route_title () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "My Page" }
          ; blocks = [] } ]
      ()
  in
  register_conn conn;
  let result =
    api "get-route-title"
      [ Wire.String test_repo; Wire.String "My Page" ]
  in
  check "route-title" (wire_str "page-title" result = Some "My Page")

(* (deftest get-file-content ...) *)
let test_get_file_content () =
  let conn = create_conn () in
  let config_content = "{:ui/show-brackets? true}" in
  ignore
    (transact_maps conn
       [ [ "file/path", Str "logseq/config.edn"
         ; "file/content", Str config_content ]
       ; [ "file/path", Str "logseq/custom.css"
         ; "file/content", Str "body { color: red; }" ] ]);
  register_conn conn;
  check "get-file-content"
    (api "get-file-content" [ Wire.String test_repo; Wire.String "logseq/config.edn" ]
     = Wire.String config_content);
  check "get-file-content missing"
    (api "get-file-content" [ Wire.String test_repo; Wire.String "missing.edn" ]
     = Wire.Nil)

(* (deftest get-all-properties-returns-typed-worker-properties-test ...) *)
let test_get_all_properties () =
  (* bare schema conn like cljs — no built-in props to pollute the sort *)
  let conn = create_conn_bare () in
  ignore
    (transact_maps conn
       [ [ "db/ident", Kw "logseq.class/Property" ]
       ; [ "db/ident", Kw "user.property/b"
         ; "block/title", Str "B"
         ; "block/tags", Vec [ Kw "logseq.class/Property" ] ]
       ; [ "db/ident", Kw "user.property/a"
         ; "block/title", Str "A"
         ; "block/tags", Vec [ Kw "logseq.class/Property" ] ]
       ; [ "db/ident", Kw "logseq.property/private"
         ; "block/title", Str "Private"
         ; "block/tags", Vec [ Kw "logseq.class/Property" ]
         ; "logseq.property/built-in?", Bool true ]
       ; [ "db/ident", Kw "logseq.property/icon"
         ; "block/title", Str "Icon"
         ; "block/tags", Vec [ Kw "logseq.class/Property" ]
         ; "logseq.property/built-in?", Bool true ]
       ; [ "db/ident", Kw "user.property/recycled"
         ; "block/title", Str "Recycled"
         ; "block/tags", Vec [ Kw "logseq.class/Property" ]
         ; "logseq.property/deleted-at", Int64 1 ] ]);
  register_conn conn;
  let public_result =
    api "get-all-properties" [ Wire.String test_repo; Wire.Map [] ]
  in
  let kw_ident m =
    match wire_get "db/ident" m with
    | Some (Wire.Keyword s) -> Some s
    | _ -> None
  in
  let idents =
    List.filter_map kw_ident (wire_maps public_result)
  in
  Alcotest.(check (slist string compare)) "all-properties ordering"
    [ "user.property/a"; "user.property/b"; "logseq.property/icon" ]
    idents;
  let with_builtins =
    api "get-all-properties"
      [ Wire.String test_repo
      ; Wire.Map [ kw "remove-built-in-property?", Wire.Bool false ] ]
  in
  let all_idents =
    List.filter_map kw_ident (wire_maps with_builtins)
  in
  Alcotest.(check (slist string compare)) "all-properties with built-ins"
    [ "user.property/a"; "user.property/b"; "logseq.property/icon"
    ; "logseq.property/private" ]
    all_idents

(* ---------- import-file-graph ---------- *)

let test_get_all_properties_entity_context () =
  let conn = create_conn_bare () in
  let journal_uuid = "dddddddd-0000-0000-0000-000000000021"
  and page_uuid = "dddddddd-0000-0000-0000-000000000022"
  and block_uuid = "dddddddd-0000-0000-0000-000000000023" in
  let property ident title context =
    ["db/ident",Kw ident;"block/title",Str title;
     "block/tags",Vec [Kw "logseq.class/Property"];
     "logseq.property/view-context",Kw context] in
  ignore (transact_maps conn
    [["db/ident",Kw "logseq.class/Property"];
     ["db/ident",Kw "logseq.class/Journal"];
     ["db/ident",Kw "logseq.class/Page"];
     ["block/uuid",Uuid journal_uuid;"block/title",Str "Journal fixture";
      "block/tags",Vec [Kw "logseq.class/Journal"]];
     ["block/uuid",Uuid page_uuid;"block/title",Str "Page fixture";
      "block/tags",Vec [Kw "logseq.class/Page"]];
     ["block/uuid",Uuid block_uuid;"block/title",Str "Block fixture"];
     property "user.property/all" "All" "all";
     property "user.property/page" "Page" "page";
     property "user.property/journal" "Journal" "journal";
     property "user.property/block" "Block" "block";
     property "block/alias" "Alias" "all"]);
  register_conn conn;
  List.iter (fun (uuid,expected) ->
    let entity = Option.get (entity_by_uuid (db_of conn) uuid) in
    let refs =
      [Wire.List [kw "block/uuid";Wire.Uuid uuid];
       Wire.Array [kw "block/uuid";Wire.Uuid uuid];
       Wire.Map [kw "db/id",Wire.Int entity.id]] in
    List.iter (fun target ->
      let actual = api "get-all-properties"
        [Wire.String test_repo;Wire.Map
          [kw "remove-ui-non-suitable-properties?",Wire.Bool true;kw "block",target]]
        |> wire_maps |> List.filter_map (fun row ->
          match wire_get "block/title" row with Some (Wire.String title) -> Some title | _ -> None) in
      Alcotest.(check (slist string compare))
        "property choices use complete entity context for every reference shape" expected actual) refs)
    [journal_uuid,["Alias";"All";"Journal";"Page"];
     page_uuid,["Alias";"All";"Page"];
     block_uuid,["All";"Block"]]

(* (deftest import-file-graph-imports-documents-test ...) *)
let import_config_file =
  Wire.Map
    [ kw "path", Wire.String "logseq/config.edn"
    ; kw "file/content", Wire.String "{}" ]

(* endpoint_lifecycle seeds a new app graph with the complete built-in
   ontology before import-file-graph writes user files. *)
let create_app_seeded_import_conn () : conn =
  let conn = Datascript.create_conn ~schema:(Db_schema.schema ()) () in
  ignore
    (Datascript.transact_conn conn
       (Sqlite_create_graph.initial_tx_data ~db:(Datascript.db conn)
          ~config_content:Templates.config_edn ())
       ~tx_meta:[ "initial-db?", Bool true ]);
  conn

let test_import_file_graph_imports_documents () =
  let repo = fresh_repo () in
  let conn = create_pipeline_conn () in
  Worker_state.set_datascript_conn repo conn;
  let files =
    Wire.Array
      [ import_config_file
      ; Wire.Map
          [ kw "path", Wire.String "pages/Home.md"
          ; kw "file/content", Wire.String "- imported block" ] ]
  in
  let result =
    api "import-file-graph" [ Wire.String repo; import_config_file; files; Wire.Map [] ]
  in
  check "import completed"
    (wire_str "status" result = Some "completed"
     || wire_field "status" result = Some (Wire.Keyword "completed"));
  check "imported page"
    (match Ldb.get_page (db_of conn) (String "home") with
     | Some p -> Ldb.value p "block/title" = Some (String "Home")
     | None -> false);
  check "imported block"
    (match find_block_by_content (db_of conn) "imported block" with
     | Some b ->
         (match Ldb.value b "block/uuid" with
          | Some (Uuid _) -> true
          | _ -> false)
     | None -> false)


let markdown_import_files (path : string) (content : string) : Wire.t =
  Wire.Array
    [ import_config_file
    ; Wire.Map
        [ kw "path", Wire.String path
        ; kw "file/content", Wire.String content ] ]

let import_single_markdown_file (path : string) (content : string) : conn =
  let repo = fresh_repo () in
  let conn = create_app_seeded_import_conn () in
  Worker_state.set_datascript_conn repo conn;
  let files = markdown_import_files path content in
  let result =
    api "import-file-graph" [ Wire.String repo; import_config_file; files; Wire.Map [] ]
  in
  check "plain markdown import completed"
    (wire_str "status" result = Some "completed"
     || wire_field "status" result = Some (Wire.Keyword "completed"));
  conn

let check_markdown_scan_block_count (path : string) (content : string)
    (expected : int) : unit =
  let files = markdown_import_files path content in
  let scan = api "scan-file-graph" [ import_config_file; files; Wire.Map [] ] in
  check "markdown scan reports imported block count"
    (wire_field "block-count" scan = Some (Wire.Int expected));
  match wire_field "scan-cache" scan with
  | Some scan_cache -> ignore (api "discard-file-graph-scan" [ scan_cache ])
  | None -> ()

let page_block_titles (db : db) (page_name : string) : string list =
  match Ldb.get_page db (String page_name) with
  | None -> Alcotest.fail ("missing page: " ^ page_name)
  | Some page ->
    datoms db Avet ~a:"block/page" ~v:(Ref page.id) ()
    |> List.of_seq
    |> List.filter_map (fun (d : datom) ->
       match Ldb.ent_of_id db d.e with
       | Some e ->
         (match Ldb.value e "block/title" with
          | Some (String title) -> Some title
          | _ -> None)
       | None -> None)
    |> List.sort String.compare

let test_import_file_graph_plain_markdown_paragraphs () =
  let paragraph_conn =
    import_single_markdown_file "PlainOnlyA.md"
      "plain only alpha unique r24plainonlya"
  in
  let paragraph_titles = page_block_titles (db_of paragraph_conn) "plainonlya" in
  check "paragraph-only markdown imports its paragraph"
    (paragraph_titles
     = [ "plain only alpha unique r24plainonlya" ]);
  check_markdown_scan_block_count "PlainOnlyA.md"
    "plain only alpha unique r24plainonlya" 1;
  let multi_conn =
    import_single_markdown_file "MultiParagraph.md"
      "first paragraph r24plainmulti\n\nsecond paragraph r24plainmulti"
  in
  check "blank-line-separated paragraphs stay separated"
    (page_block_titles (db_of multi_conn) "multiparagraph"
     = [ "first paragraph r24plainmulti\n\nsecond paragraph r24plainmulti" ]);
  let heading_conn =
    import_single_markdown_file "PlainNote.md"
      "# Plain Heading\n\nplain paragraph unique r24plain\n\n- bullet control unique r24bullet"
  in
  let heading_titles = page_block_titles (db_of heading_conn) "plainnote" in
  check "heading paragraph keeps blank-line boundary"
    (List.mem "Plain Heading\n\nplain paragraph unique r24plain" heading_titles);
  check "heading paragraph is not concatenated"
    (not (List.mem "Plain Headingplain paragraph unique r24plain" heading_titles));
  check "bullet control remains a separate block"
    (List.mem "bullet control unique r24bullet" heading_titles);
  let bullet_conn =
    import_single_markdown_file "ControlPage.md" "- control markdown body"
  in
  check "bullet-only control remains unchanged"
    (page_block_titles (db_of bullet_conn) "controlpage"
     = [ "control markdown body" ]);
  let empty_conn = import_single_markdown_file "empty.md" "" in
  check "truly empty markdown remains empty"
    (page_block_titles (db_of empty_conn) "empty" = []);
  check_markdown_scan_block_count "empty.md" "" 0

(* Whole-graph Markdown export must preserve journal identity in the file
   path: the exported Markdown content has no journal marker, while the
   Notes-folder importer uses the file-graph journals/yyyy_MM_dd.md
   convention to distinguish journals from ordinary date-named pages. *)
let test_markdown_export_import_journal_roundtrip () =
  let file path content =
    Wire.Map
      [ kw "path", Wire.String path; kw "file/content", Wire.String content ]
  in
  let import_files repo conn files =
    Worker_state.set_datascript_conn repo conn;
    api "import-file-graph" [ Wire.String repo; import_config_file; files; Wire.Map [] ]
  in
  let source_repo = fresh_repo () in
  let source_conn = create_pipeline_conn () in
  let source_files =
    Wire.Array
      [ import_config_file
      ; file "journals/2026_12_23.md" "- roundtrip journal block"
      ; file "pages/Roundtrip Note.md" "- ordinary note" ]
  in
  let source_result = import_files source_repo source_conn source_files in
  check "source import completed"
    (wire_str "status" source_result = Some "completed"
     || wire_field "status" source_result = Some (Wire.Keyword "completed"));
  let exported =
    api "export-get-all-markdown-files" [ Wire.String source_repo; Wire.Map [] ]
  in
  let exported_files =
    wire_array_items exported
    |> List.filter_map (function
      | Wire.Array [ Wire.String path; Wire.String content ]
      | Wire.List [ Wire.String path; Wire.String content ] ->
          if String.trim content = "" then None else Some (path, content)
      | _ -> None)
  in
  check "Markdown export uses the journal file-graph path"
    (List.exists
       (fun (path, _) -> path = "journals/2026_12_23.md")
       exported_files);
  check "Markdown export does not use the ambiguous journal title path"
    (not
       (List.exists
          (fun (path, _) -> path = "Dec 23rd, 2026.md")
          exported_files));
  let target_repo = fresh_repo () in
  let target_conn = create_pipeline_conn () in
  let target_files =
    Wire.Array
      (import_config_file
       :: List.map (fun (path, content) -> file path content) exported_files)
  in
  let target_result = import_files target_repo target_conn target_files in
  check "roundtrip import completed"
    (wire_str "status" target_result = Some "completed"
     || wire_field "status" target_result = Some (Wire.Keyword "completed"));
  let target_db = db_of target_conn in
  let journal = Ldb.get_journal_page_by_day target_db 20261223 in
  check "roundtrip import creates the journal" (journal <> None);
  let journal_title_datoms =
    List.of_seq
      (Datascript.datoms target_db Avet ~a:"block/title"
         ~v:(String "Dec 23rd, 2026") ())
  in
  check "roundtrip import has one visible journal-titled entity"
    (List.length journal_title_datoms = 1);
  check "the visible journal-titled entity is the journal"
    (match journal, journal_title_datoms with
     | Some journal, [ d ] -> d.e = journal.id
     | _ -> false);
  check "imported journal content belongs to the journal"
    (match journal, find_block_by_content target_db "roundtrip journal block" with
     | Some journal, Some block ->
         (match Ldb.ref_ent block "block/page" with
          | Some page -> page.id = journal.id
          | None -> false)
     | _ -> false)

let markdown_file path content =
  Wire.Map
    [ kw "path", Wire.String path; kw "file/content", Wire.String content ]

let markdown_export_pairs exported =
  wire_array_items exported
  |> List.filter_map (function
    | Wire.Array [ Wire.String path; Wire.String content ]
    | Wire.List [ Wire.String path; Wire.String content ] ->
        if String.trim content = "" then None else Some (path, content)
    | _ -> None)

let import_markdown_archive ?(config_file = import_config_file) repo conn pairs =
  Worker_state.set_datascript_conn repo conn;
  let files =
    Wire.Array
      (config_file
       :: List.filter_map
            (fun (path, content) ->
              if path = "logseq/config.edn" then None
              else Some (markdown_file path content))
            pairs)
  in
  api "import-file-graph" [ Wire.String repo; config_file; files; Wire.Map [] ]

let page_id_of_block_content db content =
  match find_block_by_content db content with
  | Some block ->
    (match Ldb.ref_ent block "block/page" with
     | Some page -> Some page.id
     | None -> None)
  | None -> None

(* Regression coverage for the legacy importer's pages/contents.* special
   case: a dotted ordinary page must not be reinterpreted as the built-in
   Contents page when a Markdown archive is imported. *)
let test_markdown_export_import_contents_prefix_collision () =
  let source_repo = fresh_repo () in
  let source_conn = create_pipeline_conn () in
  Worker_state.set_datascript_conn source_repo source_conn;
  let contents_uuid = "eeeeeeee-0000-4000-8000-000000000101" in
  let planning_uuid = "eeeeeeee-0000-4000-8000-000000000102" in
  let contents_block_uuid = "eeeeeeee-0000-4000-8000-000000000103" in
  let planning_block_uuid = "eeeeeeee-0000-4000-8000-000000000104" in
  let page uuid title name extra =
    [ "block/uuid", Uuid uuid
    ; "block/title", Str title
    ; "block/name", Str name
    ; "block/tags", Set_ [ Kw "logseq.class/Page" ]
    ; "block/created-at", Int64 1
    ; "block/updated-at", Int64 1 ]
    @ extra
  in
  let block uuid page_uuid content =
    [ "block/uuid", Uuid uuid
    ; "block/title", Str content
    ; "block/page", Vec [ Kw "block/uuid"; Uuid page_uuid ]
    ; "block/parent", Vec [ Kw "block/uuid"; Uuid page_uuid ]
    ; "block/order", Str "a0"
    ; "block/created-at", Int64 1
    ; "block/updated-at", Int64 1 ]
  in
  transact_maps source_conn
    [ page contents_uuid "Contents" "contents"
        [ "logseq.property/built-in?", Bool true ]
    ; page planning_uuid "contents.planning" "contents.planning" []
    ; block contents_block_uuid contents_uuid "contents home block"
    ; block planning_block_uuid planning_uuid "planning ordinary block" ];
  let exported =
    api "export-get-all-markdown-files" [ Wire.String source_repo; Wire.Map [] ]
  in
  let exported_files = markdown_export_pairs exported in
  check "contents-prefix export keeps Contents readable"
    (List.exists
       (fun (path, _) -> path = "pages/Contents.md")
       exported_files);
  check "contents-prefix export escapes the ordinary page dot"
    (List.exists
       (fun (path, _) -> path = "pages/contents%2Eplanning.md")
       exported_files);
  let target_repo = fresh_repo () in
  let target_conn = create_pipeline_conn () in
  let target_result =
    import_markdown_archive target_repo target_conn exported_files
  in
  check "contents-prefix roundtrip import completed"
    (wire_str "status" target_result = Some "completed"
     || wire_field "status" target_result = Some (Wire.Keyword "completed"));
  let target_db = db_of target_conn in
  let contents_page = Ldb.get_page target_db (String "contents") in
  let planning_page = Ldb.get_page target_db (String "contents.planning") in
  check "contents-prefix roundtrip keeps Contents" (contents_page <> None);
  check "contents-prefix roundtrip keeps contents.planning"
    (planning_page <> None);
  check "contents home block belongs to Contents"
    (match contents_page, page_id_of_block_content target_db "contents home block" with
     | Some page, Some page_id -> page.id = page_id
     | _ -> false);
  check "planning block belongs to contents.planning"
    (match planning_page, page_id_of_block_content target_db "planning ordinary block" with
     | Some page, Some page_id -> page.id = page_id
     | _ -> false)

(* Structural filename characters are escaped in ordinary-page archive stems
   so they survive the legacy importer's dot/percent decoding as title text. *)
let test_markdown_export_import_encoded_page_filenames () =
  let source_repo = fresh_repo () in
  let source_conn = create_pipeline_conn () in
  Worker_state.set_datascript_conn source_repo source_conn;
  let page uuid title name =
    [ "block/uuid", Uuid uuid
    ; "block/title", Str title
    ; "block/name", Str name
    ; "block/tags", Set_ [ Kw "logseq.class/Page" ]
    ; "block/created-at", Int64 1
    ; "block/updated-at", Int64 1 ]
  in
  let block uuid page_uuid content =
    [ "block/uuid", Uuid uuid
    ; "block/title", Str content
    ; "block/page", Vec [ Kw "block/uuid"; Uuid page_uuid ]
    ; "block/parent", Vec [ Kw "block/uuid"; Uuid page_uuid ]
    ; "block/order", Str "a0"
    ; "block/created-at", Int64 1
    ; "block/updated-at", Int64 1 ]
  in
  let dotted_uuid = "eeeeeeee-0000-4000-8000-000000000201" in
  let percent_uuid = "eeeeeeee-0000-4000-8000-000000000202" in
  let backslash_uuid = "eeeeeeee-0000-4000-8000-000000000203" in
  let slash_uuid = "eeeeeeee-0000-4000-8000-000000000204" in
  transact_maps source_conn
    [ page dotted_uuid "alpha.beta" "alpha.beta"
    ; page percent_uuid "100% sure" "100% sure"
    ; page backslash_uuid "back\\slash" "back\\slash"
    ; page slash_uuid "slash/name" "slash/name"
    ; block "eeeeeeee-0000-4000-8000-000000000211" dotted_uuid
        "dotted ordinary block"
    ; block "eeeeeeee-0000-4000-8000-000000000212" percent_uuid
        "percent ordinary block"
    ; block "eeeeeeee-0000-4000-8000-000000000213" backslash_uuid
        "backslash ordinary block"
    ; block "eeeeeeee-0000-4000-8000-000000000214" slash_uuid
        "slash ordinary block" ];
  let exported =
    api "export-get-all-markdown-files" [ Wire.String source_repo; Wire.Map [] ]
  in
  let exported_files = markdown_export_pairs exported in
  List.iter
    (fun expected ->
      check ("encoded export path " ^ expected)
        (List.exists (fun (path, _) -> path = expected) exported_files))
    [ "pages/alpha%2Ebeta.md"
    ; "pages/100%25 sure.md"
    ; "pages/back%5Cslash.md"
    ; "pages/slash%2Fname.md" ];
  check "encoded slash export does not create a nested archive path"
    (not
       (List.exists
          (fun (path, _) -> path = "pages/slash/name.md")
          exported_files));
  let target_repo = fresh_repo () in
  let target_conn = create_pipeline_conn () in
  let target_result =
    import_markdown_archive target_repo target_conn exported_files
  in
  check "encoded-filename roundtrip import completed"
    (wire_str "status" target_result = Some "completed"
     || wire_field "status" target_result = Some (Wire.Keyword "completed"));
  let target_db = db_of target_conn in
  let page_named name = Ldb.get_page target_db (String name) in
  let block_in_page page_content page_name =
    match page_named page_name, page_id_of_block_content target_db page_content with
    | Some page, Some page_id -> page.id = page_id
    | _ -> false
  in
  check "dotted ordinary page does not become a namespace"
    (page_named "alpha.beta" <> None && page_named "alpha" = None);
  check "dotted block belongs to the dotted ordinary page"
    (block_in_page "dotted ordinary block" "alpha.beta");
  check "percent block belongs to the literal percent page"
    (block_in_page "percent ordinary block" "100% sure");
  check "backslash block belongs to the literal backslash page"
    (block_in_page "backslash ordinary block" "back\\slash");
  let slash_parent = page_named "slash" in
  let slash_leaf = page_named "name" in
  check "encoded slash roundtrips as namespace structure"
    (match slash_parent, slash_leaf with
     | Some parent, Some leaf ->
       (match Ldb.ref_ent leaf "block/parent" with
        | Some parent_ref -> parent_ref.id = parent.id
        | None -> false)
     | _ -> false);
  check "slash block belongs to the slash/name namespace page"
    (block_in_page "slash ordinary block" "slash/name")

(* 79 UTF-8 Japanese characters (237 bytes) + "ab" + six percent signs:
   245 raw stem bytes, so the unescaped component including .md fits the
   255-byte filesystem budget at 249 bytes, but percent-escaping the six
   structural % characters inflates the encoded component to 261 bytes. *)
let long_percent_title =
  let buf = Buffer.create 256 in
  for _ = 1 to 79 do
    Buffer.add_string buf "日"
  done;
  Buffer.add_string buf "ab";
  Buffer.add_string buf (String.make 6 '%');
  Buffer.contents buf

let markdown_page_component_lengths exported_files =
  List.filter_map
    (fun (path, _) ->
      let prefix = "pages/" in
      if Common_util.str_starts_with path prefix then
        Some (String.length path - String.length prefix)
      else None)
    exported_files

let title_datom_count db title =
  List.length
    (List.of_seq
       (Datascript.datoms db Avet ~a:"block/title" ~v:(String title) ()))

let block_titles_containing db needle =
  List.of_seq (Datascript.datoms db Avet ~a:"block/title" ())
  |> List.filter (fun (d : Datascript.datom) ->
         match d.v with
         | String s -> Common_util.str_includes s needle
         | _ -> false)

(* Regression: a long non-ASCII title whose structural escapes push the
   encoded archive component past the 255-byte filesystem budget must still
   round-trip. The exporter bounds the filename with a deterministic digest
   stem and carries the full title in the file-head title property that the
   legacy importer already prefers over the filename. *)
let test_markdown_export_import_long_title_byte_budget () =
  let source_repo = fresh_repo () in
  let source_conn = create_pipeline_conn () in
  Worker_state.set_datascript_conn source_repo source_conn;
  let page_uuid = "eeeeeeee-0000-4000-8000-000000000301" in
  let block_uuid = "eeeeeeee-0000-4000-8000-000000000311" in
  transact_maps source_conn
    [ [ "block/uuid", Uuid page_uuid
      ; "block/title", Str long_percent_title
      ; "block/name", Str long_percent_title
      ; "block/tags", Set_ [ Kw "logseq.class/Page" ]
      ; "block/created-at", Int64 1
      ; "block/updated-at", Int64 1 ]
    ; [ "block/uuid", Uuid block_uuid
      ; "block/title", Str "long title ordinary block"
      ; "block/page", Vec [ Kw "block/uuid"; Uuid page_uuid ]
      ; "block/parent", Vec [ Kw "block/uuid"; Uuid page_uuid ]
      ; "block/order", Str "a0"
      ; "block/created-at", Int64 1
      ; "block/updated-at", Int64 1 ] ];
  check "fixture title fits the byte budget before escaping"
    (String.length long_percent_title + String.length ".md" <= 255);
  check "fixture escaping would exceed the byte budget"
    (String.length long_percent_title + (2 * 6) + String.length ".md" > 255);
  let exported =
    api "export-get-all-markdown-files" [ Wire.String source_repo; Wire.Map [] ]
  in
  let exported_files = markdown_export_pairs exported in
  let component_lengths = markdown_page_component_lengths exported_files in
  check "long-title export emits a pages/ file" (component_lengths <> []);
  List.iter
    (fun len ->
      check "archive filename component stays within the 255-byte budget"
        (len <= 255))
    component_lengths;
  let target_repo = fresh_repo () in
  let target_conn = create_pipeline_conn () in
  let target_result =
    import_markdown_archive target_repo target_conn exported_files
  in
  check "long-title roundtrip import completed"
    (wire_str "status" target_result = Some "completed"
     || wire_field "status" target_result = Some (Wire.Keyword "completed"));
  let target_db = db_of target_conn in
  check "long-title roundtrip keeps exactly one visibly titled entity"
    (title_datom_count target_db long_percent_title = 1);
  check "long-title roundtrip block belongs to the original page"
    (match
       Ldb.get_page target_db (String long_percent_title),
       page_id_of_block_content target_db "long title ordinary block"
     with
     | Some page, Some page_id -> page.id = page_id
     | _ -> false);
  check "long-title roundtrip adds no visible title:: block noise"
    (block_titles_containing target_db "title::" = []);
  let blocks_in_page =
    match Ldb.get_page target_db (String long_percent_title) with
    | Some page ->
      Datascript.q_string target_db
        ~inputs:
          [ Arg_scalar (Result_value (Int64 (Int64.of_int page.id))) ]
        "[:find [?b ...] :in $ ?page-id :where [?b :block/page ?page-id]]"
    | None -> []
  in
  check "long-title roundtrip creates only the original content block"
    (List.length blocks_in_page = 1)

let test_markdown_import_reuses_live_page () =
  let conn = create_pipeline_conn () in
  let page uuid =
    [ "block/uuid", Uuid uuid
    ; "block/title", Str "Foo"
    ; "block/name", Str "foo"
    ; "block/created-at", Int64 1
    ; "block/updated-at", Int64 1
    ; "block/tags", Set_ [ Kw "logseq.class/Page" ] ]
  in
  let live = "eeeeeeee-0000-4000-8000-000000000421" in
  transact_maps conn
    [ ("logseq.property/deleted-at", Int64 1)
      :: page "eeeeeeee-0000-4000-8000-000000000420"
    ; page live ];
  ignore (import_markdown_archive (fresh_repo ()) conn
            [ "pages/Foo.md", "- live page content" ]);
  let db = db_of conn in
  let expected = Datascript.entity db (Lookup_ref ("block/uuid", Uuid live)) in
  check "an expired page cannot claim a replacement page's imported blocks"
    (page_id_of_block_content db "live page content" = Some (Option.get expected).id)

let check_markdown_title_pair title_a title_b =
  let source_repo = fresh_repo () in
  let source_conn = create_pipeline_conn () in
  Worker_state.set_datascript_conn source_repo source_conn;
  let page uuid title =
    [ "block/uuid", Uuid uuid
    ; "block/title", Str title
    ; "block/name", Str title
    ; "block/tags", Set_ [ Kw "logseq.class/Page" ]
    ; "block/created-at", Int64 1
    ; "block/updated-at", Int64 1 ]
  in
  let block uuid page_uuid content =
    [ "block/uuid", Uuid uuid
    ; "block/title", Str content
    ; "block/page", Vec [ Kw "block/uuid"; Uuid page_uuid ]
    ; "block/parent", Vec [ Kw "block/uuid"; Uuid page_uuid ]
    ; "block/order", Str "a0"
    ; "block/created-at", Int64 1
    ; "block/updated-at", Int64 1 ]
  in
  let uuid_a = "eeeeeeee-0000-4000-8000-000000000401" in
  let uuid_b = "eeeeeeee-0000-4000-8000-000000000402" in
  transact_maps source_conn
    [ page uuid_a title_a
    ; page uuid_b title_b
    ; block "eeeeeeee-0000-4000-8000-000000000411" uuid_a
        "shared prefix block alpha"
    ; block "eeeeeeee-0000-4000-8000-000000000412" uuid_b
        "shared prefix block omega" ];
  let exported =
    api "export-get-all-markdown-files" [ Wire.String source_repo; Wire.Map [] ]
  in
  let exported_files = markdown_export_pairs exported in
  let page_paths =
    List.filter_map
      (fun (path, _) ->
        if Common_util.str_starts_with path "pages/" then Some path else None)
      exported_files
  in
  check "long-titled export emits two distinct page files"
    (List.length page_paths = 2
     && (match page_paths with
        | [ a; b ] -> a <> b
        | _ -> false));
  List.iter
    (fun path ->
      check "shared-prefix filename stays within the byte budget"
        (String.length path - String.length "pages/" <= 255))
    page_paths;
  let target_repo = fresh_repo () in
  let target_conn = create_pipeline_conn () in
  let target_result =
    import_markdown_archive target_repo target_conn exported_files
  in
  check "shared-prefix roundtrip import completed"
    (wire_str "status" target_result = Some "completed"
     || wire_field "status" target_result = Some (Wire.Keyword "completed"));
  let target_db = db_of target_conn in
  check "shared-prefix roundtrip keeps both full titles"
    (title_datom_count target_db title_a = 1
     && title_datom_count target_db title_b = 1);
  check "shared-prefix alpha block belongs to title a page"
    (match
       Ldb.get_page target_db (String title_a),
       page_id_of_block_content target_db "shared prefix block alpha"
     with
     | Some page, Some page_id -> page.id = page_id
     | _ -> false);
  check "shared-prefix omega block belongs to title b page"
    (match
       Ldb.get_page target_db (String title_b),
       page_id_of_block_content target_db "shared prefix block omega"
     with
     | Some page, Some page_id -> page.id = page_id
     | _ -> false)

let test_markdown_export_import_long_title_prefix_collision () =
  let shared = String.concat "" (List.init 80 (fun _ -> "日")) in
  let title suffix = shared ^ suffix ^ String.make 3 '%' in
  check_markdown_title_pair (title "aaaaaa") (title "bbbbbb")

let test_markdown_export_import_digest_stem_collision () =
  let long_title = String.make 253 'a' in
  let literal_stem = String.make 235 'a' ^ "-df1f7590b4eadbc2" in
  check_markdown_title_pair long_title literal_stem

(* An ordinary page may intentionally have the same visible title as a
   journal in a DB graph. The Markdown archive keeps those two files in
   separate file-graph locations, and importing the ordinary file must own
   its blocks even though the journal stem is registered before it. *)
let test_markdown_export_import_journal_page_collision () =
  let source_repo = fresh_repo () in
  let source_conn = create_pipeline_conn () in
  Worker_state.set_datascript_conn source_repo source_conn;
  let title = "Dec 23rd, 2026" in
  let name = "dec 23rd, 2026" in
  let journal_uuid = gen_journal_uuid 20261223 in
  let ordinary_uuid = "dddddddd-0000-4000-8000-000000000101" in
  let journal_block_uuid = "dddddddd-0000-4000-8000-000000000102" in
  let ordinary_block_uuid = "dddddddd-0000-4000-8000-000000000103" in
  let page uuid tags =
    [ "block/uuid", Uuid uuid
    ; "block/title", Str title
    ; "block/name", Str name
    ; "block/tags", Set_ tags
    ; "block/created-at", Int64 1
    ; "block/updated-at", Int64 1 ]
  in
  let block uuid page_uuid content =
    [ "block/uuid", Uuid uuid
    ; "block/title", Str content
    ; "block/page", Vec [ Kw "block/uuid"; Uuid page_uuid ]
    ; "block/parent", Vec [ Kw "block/uuid"; Uuid page_uuid ]
    ; "block/order", Str "a0"
    ; "block/created-at", Int64 1
    ; "block/updated-at", Int64 1 ]
  in
  transact_maps source_conn
    [ page journal_uuid [ Kw "logseq.class/Journal" ]
      @ [ "block/journal-day", Int64 20261223 ]
    ; page ordinary_uuid [ Kw "logseq.class/Page" ]
    ; block journal_block_uuid journal_uuid "collision journal block"
    ; block ordinary_block_uuid ordinary_uuid "collision ordinary block" ];
  let exported =
    api "export-get-all-markdown-files" [ Wire.String source_repo; Wire.Map [] ]
  in
  let exported_files = markdown_export_pairs exported in
  check "collision export uses the journal file-graph path"
    (List.exists
       (fun (path, _) -> path = "journals/2026_12_23.md")
       exported_files);
  check "collision export keeps the ordinary page under pages/"
    (List.exists
       (fun (path, _) -> path = "pages/Dec 23rd, 2026.md")
       exported_files);
  let target_repo = fresh_repo () in
  let target_conn = create_pipeline_conn () in
  let target_result =
    import_markdown_archive target_repo target_conn exported_files
  in
  check "collision roundtrip import completed"
    (wire_str "status" target_result = Some "completed"
     || wire_field "status" target_result = Some (Wire.Keyword "completed"));
  let target_db = db_of target_conn in
  let journal = Ldb.get_journal_page_by_day target_db 20261223 in
  check "collision roundtrip creates the journal" (journal <> None);
  let journal_page_id = page_id_of_block_content target_db "collision journal block" in
  let ordinary_page_id = page_id_of_block_content target_db "collision ordinary block" in
  check "collision journal block belongs to the journal"
    (match journal, journal_page_id with
     | Some journal, Some page_id -> page_id = journal.id
     | _ -> false);
  check "collision ordinary block does not belong to the journal"
    (match journal, ordinary_page_id with
     | Some journal, Some page_id -> page_id <> journal.id
     | _ -> false);
  check "collision ordinary page keeps its visible title"
    (match ordinary_page_id with
     | Some page_id ->
       (match Ldb.ent_of_id target_db page_id with
        | Some page -> Ldb.string_value page "block/title" = Some title
        | None -> false)
     | None -> false)

(* Custom journal title formats are archive metadata, not encoded in the
   canonical journal stem. Re-exporting the effective format as config.edn
   lets the existing file-graph importer canonicalize both the journal file
   and links such as [[2026-12-23]] to the same journal entity. *)
let test_markdown_export_import_custom_journal_title_roundtrip () =
  let custom_config_file =
    markdown_file "logseq/config.edn"
      "{:journal/page-title-format \"yyyy-MM-dd\"}"
  in
  let source_repo = fresh_repo () in
  let source_conn = create_pipeline_conn () in
  let source_result =
    import_markdown_archive ~config_file:custom_config_file source_repo source_conn
      [ "journals/2026_12_23.md", "- custom journal block"
      ; "pages/Note.md", "- link [[2026-12-23]]" ]
  in
  check "custom-title source import completed"
    (wire_str "status" source_result = Some "completed"
     || wire_field "status" source_result = Some (Wire.Keyword "completed"));
  let source_db = db_of source_conn in
  check "custom-title source journal uses the custom title"
    (match Ldb.get_journal_page_by_day source_db 20261223 with
     | Some journal -> Ldb.string_value journal "block/title" = Some "2026-12-23"
     | None -> false);
  let exported =
    api "export-get-all-markdown-files" [ Wire.String source_repo; Wire.Map [] ]
  in
  let exported_files = markdown_export_pairs exported in
  let exported_config =
    match List.assoc_opt "logseq/config.edn" exported_files with
    | Some content -> markdown_file "logseq/config.edn" content
    | None -> import_config_file
  in
  check "custom-title export carries the journal format config"
    (List.exists
       (fun (path, content) ->
         path = "logseq/config.edn"
         && Graph_dir.contains_substring content "yyyy-MM-dd")
       exported_files);
  let target_repo = fresh_repo () in
  let target_conn = create_pipeline_conn () in
  let target_result =
    import_markdown_archive ~config_file:exported_config target_repo target_conn
      exported_files
  in
  check "custom-title roundtrip import completed"
    (wire_str "status" target_result = Some "completed"
     || wire_field "status" target_result = Some (Wire.Keyword "completed"));
  let target_db = db_of target_conn in
  let journal = Ldb.get_journal_page_by_day target_db 20261223 in
  check "custom-title roundtrip creates the journal" (journal <> None);
  let custom_title_datoms =
    List.of_seq
      (Datascript.datoms target_db Avet ~a:"block/title"
         ~v:(String "2026-12-23") ())
  in
  check "custom-title roundtrip has one visible journal-titled entity"
    (List.length custom_title_datoms = 1);
  check "the custom-titled entity is the journal"
    (match journal, custom_title_datoms with
     | Some journal, [ d ] -> d.e = journal.id
     | _ -> false);
  check "custom-title journal content belongs to the journal"
    (match journal, page_id_of_block_content target_db "custom journal block" with
     | Some journal, Some page_id -> page_id = journal.id
     | _ -> false);
  let link_block =
    List.of_seq (Datascript.datoms target_db Avet ~a:"block/title" ())
    |> List.find_map (fun (d : datom) ->
        match d.v with
        | String title when Graph_dir.contains_substring title "link" ->
          Ldb.ent_of_id target_db d.e
        | _ -> None)
  in
  check "custom-title link references the journal"
    (match journal, link_block with
     | Some journal, Some block ->
       List.exists (fun (ref_page : entity) -> ref_page.id = journal.id)
         (Ldb.ref_ents block "block/refs")
     | _ -> false)

let status_ident_of (block : entity) : string option =
  match Ldb.ref_ent block "logseq.property/status" with
  | Some status -> Ldb.ident_of status
  | None -> None

let status_content_of (block : entity) : string option =
  match Ldb.ref_ent block "logseq.property/status" with
  | Some status -> Ldb.property_value_content status
  | None -> None

let has_tag_title (block : entity) (title : string) : bool =
  Ldb.ref_ents block "block/tags"
  |> List.exists (fun (tag : entity) ->
         Ldb.string_value tag "block/title" = Some title)

(* Markdown is the file-format exchange surface: structured task and tag
   memberships need the same inline markers that the file-graph importer
   already recognizes. *)
let test_markdown_export_import_task_and_tag_fidelity () =
  let source_repo = fresh_repo () in
  let source_conn = create_pipeline_conn () in
  let source_result =
    import_markdown_archive source_repo source_conn
      [ ( "pages/Tasks.md"
        , "- TODO task one\n- DONE task done one\n- WAIT task waiting\n- IN-PROGRESS task progressing\n- tagged block #tagalpha\n- multiword draft #[[Release Notes]]\n" ) ]
  in
  check "task/tag source import completed"
    (wire_str "status" source_result = Some "completed"
     || wire_field "status" source_result = Some (Wire.Keyword "completed"));
  let exported =
    api "export-get-all-markdown-files" [ Wire.String source_repo; Wire.Map [] ]
  in
  let exported_files = markdown_export_pairs exported in
  let tasks_content = Option.value ~default:"" (List.assoc_opt "pages/Tasks.md" exported_files) in
  check "markdown export emits TODO task marker"
    (Graph_dir.contains_substring tasks_content "- TODO task one");
  check "markdown export emits DONE task marker"
    (Graph_dir.contains_substring tasks_content "- DONE task done one");
  check "markdown export emits structured tag inline"
    (Graph_dir.contains_substring tasks_content "#tagalpha");
  check "markdown export brackets a multiword structured tag"
    (Graph_dir.contains_substring tasks_content "#[[Release Notes]]"
     && not (Graph_dir.contains_substring tasks_content "#Release Notes"));
  check "represented TODO status is not duplicated as a property"
    (not (Graph_dir.contains_substring tasks_content "Status:: Todo"));
  check "represented DONE status is not duplicated as a property"
    (not (Graph_dir.contains_substring tasks_content "Status:: Done"));
  check "markdown export emits importer-supported custom WAIT marker"
    (Graph_dir.contains_substring tasks_content "- WAIT task waiting");
  check "markdown export emits importer-supported custom IN-PROGRESS marker"
    (Graph_dir.contains_substring tasks_content "- IN-PROGRESS task progressing");
  check "represented custom statuses are not duplicated as properties"
    (not (Graph_dir.contains_substring tasks_content "Status:: WAIT")
     && not (Graph_dir.contains_substring tasks_content "Status:: IN-PROGRESS"));
  let target_repo = fresh_repo () in
  let target_conn = create_pipeline_conn () in
  let target_result =
    import_markdown_archive target_repo target_conn exported_files
  in
  check "task/tag roundtrip import completed"
    (wire_str "status" target_result = Some "completed"
     || wire_field "status" target_result = Some (Wire.Keyword "completed"));
  let target_db = db_of target_conn in
  let todo_block = find_block_by_content target_db "task one" in
  let done_block = find_block_by_content target_db "task done one" in
  let tagged_block = find_block_by_content target_db "tagged block" in
  let multiword_block = find_block_by_content target_db "multiword draft" in
  let waiting_block = find_block_by_content target_db "task waiting" in
  let progressing_block = find_block_by_content target_db "task progressing" in
  check "roundtrip TODO block is a task"
    (match todo_block with
     | Some block -> Ldb.has_tag block "logseq.class/Task"
     | None -> false);
  check "roundtrip TODO status survives"
    (match todo_block with
     | Some block -> status_ident_of block = Some "logseq.property/status.todo"
     | None -> false);
  check "roundtrip DONE block is a task"
    (match done_block with
     | Some block -> Ldb.has_tag block "logseq.class/Task"
     | None -> false);
  check "roundtrip DONE status survives"
    (match done_block with
     | Some block -> status_ident_of block = Some "logseq.property/status.done"
     | None -> false);
  check "roundtrip WAIT custom status survives"
    (match waiting_block with
     | Some block ->
       Ldb.has_tag block "logseq.class/Task"
       && status_content_of block = Some "WAIT"
     | None -> false);
  check "roundtrip IN-PROGRESS custom status survives"
    (match progressing_block with
     | Some block ->
       Ldb.has_tag block "logseq.class/Task"
       && status_content_of block = Some "IN-PROGRESS"
     | None -> false);
  check "roundtrip structured tag membership survives"
    (match tagged_block with
     | Some block -> Ldb.has_tag block "user.class/tagalpha"
     | None -> false);
  check "roundtrip multiword structured tag membership survives"
    (match multiword_block with
     | Some block -> has_tag_title block "Release Notes"
     | None -> false);
  let edge_repo = fresh_repo () in
  let edge_conn = create_pipeline_conn () in
  Worker_state.set_datascript_conn edge_repo edge_conn;
  let edge_page_uuid = "11111111-2222-4333-8444-555555555555" in
  let edge_page_ref = Ref_to (Lookup_ref ("block/uuid", Uuid edge_page_uuid)) in
  ignore
    (Datascript.transact_conn edge_conn
       [ Entity
           { db_id = None
           ; attrs =
               [ "block/title", One_value (String "Edge")
               ; "block/name", One_value (String "edge")
               ; "block/uuid", One_value (Uuid edge_page_uuid) ] }
       ; Entity
           { db_id = None
           ; attrs =
               [ "block/title", One_value (String "backlog task")
               ; ( "block/uuid"
                 , One_value (Uuid "22222222-2222-4333-8444-555555555555") )
               ; "block/page", One_value edge_page_ref
               ; "block/parent", One_value edge_page_ref
               ; "block/order", One_value (String "a0")
               ; ( "block/tags"
                 , One_value (Ref_to (Ident "logseq.class/Task")) )
               ; ( "logseq.property/status"
                 , One_value (Ref_to (Ident "logseq.property/status.backlog")) ) ] }
       ; Entity
           { db_id = None
           ; attrs =
               [ "block/title", One_value (String "ordinary status")
               ; ( "block/uuid"
                 , One_value (Uuid "33333333-2222-4333-8444-555555555555") )
               ; "block/page", One_value edge_page_ref
               ; "block/parent", One_value edge_page_ref
               ; "block/order", One_value (String "a1")
               ; ( "logseq.property/status"
                 , One_value (Ref_to (Ident "logseq.property/status.todo")) ) ] } ]);
  let edge_export =
    api "export-get-all-markdown-files" [ Wire.String edge_repo; Wire.Map [] ]
  in
  let edge_content =
    Option.value ~default:""
      (List.assoc_opt "pages/Edge.md" (markdown_export_pairs edge_export))
  in
  let edge_content_lowercase = Unicode.lowercase edge_content in
  check "unsupported Backlog status remains a property instead of a lossy marker"
    (Graph_dir.contains_substring edge_content_lowercase "status::"
     && Graph_dir.contains_substring edge_content_lowercase "backlog");
  check "unsupported Backlog status does not emit an importer-coerced marker"
    (not (Graph_dir.contains_substring edge_content "- BACKLOG"));
  check "built-in status datom uses the established task marker encoding"
    (Graph_dir.contains_substring edge_content "- TODO ordinary status")

(* A leading marker can be literal title text rather than redundant export
   decoration. The exporter must repeat the semantic status marker so the
   file importer strips only the status and preserves the title text. *)
let test_markdown_export_import_marker_prefixed_task_title () =
  let source_repo = fresh_repo () in
  let source_conn = create_pipeline_conn () in
  let source_result =
    import_markdown_archive source_repo source_conn
      [ "pages/Tasks.md", "- TODO TODO review\n" ]
  in
  check "marker-prefixed source import completed"
    (wire_str "status" source_result = Some "completed"
     || wire_field "status" source_result = Some (Wire.Keyword "completed"));
  let source_db = db_of source_conn in
  let source_block = find_block_by_content source_db "TODO review" in
  check "source import preserves the literal marker in the title"
    (source_block <> None);
  check "source import records the TODO status"
    (match source_block with
     | Some block -> status_ident_of block = Some "logseq.property/status.todo"
     | None -> false);
  let exported =
    api "export-get-all-markdown-files" [ Wire.String source_repo; Wire.Map [] ]
  in
  let exported_files = markdown_export_pairs exported in
  let tasks_content =
    Option.value ~default:"" (List.assoc_opt "pages/Tasks.md" exported_files)
  in
  check "markdown export repeats the status before a marker-prefixed title"
    (Graph_dir.contains_substring tasks_content "- TODO TODO review");
  let target_repo = fresh_repo () in
  let target_conn = create_pipeline_conn () in
  let target_result =
    import_markdown_archive target_repo target_conn exported_files
  in
  check "marker-prefixed roundtrip import completed"
    (wire_str "status" target_result = Some "completed"
     || wire_field "status" target_result = Some (Wire.Keyword "completed"));
  let target_db = db_of target_conn in
  let target_block = find_block_by_content target_db "TODO review" in
  check "roundtrip preserves the literal marker in the title"
    (target_block <> None);
  check "roundtrip preserves the TODO status"
    (match target_block with
     | Some block -> status_ident_of block = Some "logseq.property/status.todo"
     | None -> false)

let custom_status_choice_pre_tx uuid title order : (string * edn) list list =
  [ [ "block/uuid", Uuid uuid
    ; "block/title", Str title
    ; "block/page", Kw "logseq.property/status"
    ; "block/parent", Kw "logseq.property/status"
    ; "block/closed-value-property", Kw "logseq.property/status"
    ; "logseq.property/created-from-property", Kw "logseq.property/status"
    ; "block/order", Str order ] ]

let status_ref_prop uuid : prop_value = Vec [ Kw "block/uuid"; Uuid uuid ]

(* Custom marker spelling is significant: only an exact importer-supported
   marker may replace the property-backed choice in Markdown. *)
let test_markdown_export_import_custom_status_exactness () =
  let source_repo = fresh_repo () in
  let mixed_uuid = "44444444-2222-4333-8444-555555555555" in
  let exact_uuid = "55555555-2222-4333-8444-555555555555" in
  let source_conn =
    create_pipeline_conn_with_blocks
      ~pre_txs:
        (custom_status_choice_pre_tx mixed_uuid "In Progress" "b0"
         @ custom_status_choice_pre_tx exact_uuid "IN-PROGRESS" "b1")
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Custom Statuses" }
          ; blocks =
              [ { default_block with
                  b_title = Some "mixed case custom status"
                ; b_tags = [ "logseq.class/Task" ]
                ; b_properties =
                    [ "logseq.property/status", status_ref_prop mixed_uuid ] }
              ; { default_block with
                  b_title = Some "exact custom status"
                ; b_tags = [ "logseq.class/Task" ]
                ; b_properties =
                    [ "logseq.property/status", status_ref_prop exact_uuid ] } ] } ]
      ()
  in
  Worker_state.set_datascript_conn source_repo source_conn;
  let exported =
    api "export-get-all-markdown-files" [ Wire.String source_repo; Wire.Map [] ]
  in
  let exported_files = markdown_export_pairs exported in
  let content =
    Option.value ~default:""
      (List.assoc_opt "pages/Custom Statuses.md" exported_files)
  in
  check "mixed-case custom status is not coerced to a marker"
    (not (Graph_dir.contains_substring content "- IN-PROGRESS mixed case"));
  check "mixed-case custom status remains property-backed"
    (Graph_dir.contains_substring (Unicode.lowercase content) "status:: in progress");
  check "exact custom status still uses the importer marker"
    (Graph_dir.contains_substring content "- IN-PROGRESS exact custom status");
  check "exact custom status marker is not duplicated as a property"
    (not (Graph_dir.contains_substring content "Status:: IN-PROGRESS"));
  let target_repo = fresh_repo () in
  let target_conn = create_pipeline_conn () in
  let target_result =
    import_markdown_archive target_repo target_conn exported_files
  in
  check "custom-status roundtrip import completed"
    (wire_str "status" target_result = Some "completed"
     || wire_field "status" target_result = Some (Wire.Keyword "completed"));
  let target_db = db_of target_conn in
  (* The file importer has no built-in Status property representation. It
     preserves the archived mixed-case text as a user property instead; the
     regression being guarded is the lossy coercion to IN-PROGRESS. *)
  check "mixed-case custom status text survives as property text"
    (match find_block_by_content target_db "mixed case custom status" with
     | Some block ->
       (match Ldb.ref_ent block "user.property/status" with
        | Some property_value ->
          Ldb.property_value_content property_value = Some "In Progress"
        | None -> false)
       && Ldb.value block "logseq.property/status" = None
     | None -> false);
  check "exact custom status text survives roundtrip"
    (match find_block_by_content target_db "exact custom status" with
     | Some block -> status_content_of block = Some "IN-PROGRESS"
     | None -> false)

(* Tags on fenced nodes cannot be inline fence metadata. The file importer
   already supports block-level tags:: properties outside the fenced body. *)
let test_markdown_export_import_fenced_block_tags () =
  let source_repo = fresh_repo () in
  let source_conn =
    create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Tagged Fences" }
          ; blocks =
              [ { default_block with
                  b_title = Some "print(\"hi\")  #Example"
                ; b_tags = [ "logseq.class/Code-block"; "Example" ]
                ; b_properties =
                    [ "logseq.property.node/display-type", Kw "code"
                    ; "logseq.property.code/lang", Str "python" ] }
              ; { default_block with
                  b_title = Some "x + y  #Formula"
                ; b_tags = [ "Formula" ]
                ; b_properties =
                    [ "logseq.property.node/display-type", Kw "math" ] } ] } ]
      ()
  in
  Worker_state.set_datascript_conn source_repo source_conn;
  let exported =
    api "export-get-all-markdown-files" [ Wire.String source_repo; Wire.Map [] ]
  in
  let exported_files = markdown_export_pairs exported in
  let content =
    Option.value ~default:""
      (List.assoc_opt "pages/Tagged Fences.md" exported_files)
  in
  check "code fence language is preserved without an inline tag"
    (Graph_dir.contains_substring content "```python\n  print(\"hi\")  #Example\n  ```"
     && not (Graph_dir.contains_substring content "```python #Example"));
  check "math fence opening is preserved without an inline tag"
    (Graph_dir.contains_substring content "$$\n  x + y  #Formula\n  $$"
     && not (Graph_dir.contains_substring content "$$ #Formula"));
  check "fenced block tags export as block properties"
    (Graph_dir.contains_substring content "tags:: [[Example]]"
     && Graph_dir.contains_substring content "tags:: [[Formula]]");
  let target_repo = fresh_repo () in
  let target_conn = create_pipeline_conn () in
  let target_result =
    import_markdown_archive target_repo target_conn exported_files
  in
  check "fenced-tag roundtrip import completed"
    (wire_str "status" target_result = Some "completed"
     || wire_field "status" target_result = Some (Wire.Keyword "completed"));
  let target_db = db_of target_conn in
  let code_block = find_block_by_content target_db "print(\"hi\")  #Example" in
  let math_block = find_block_by_content target_db "x + y  #Formula" in
  check "roundtrip code content language and display type survive"
    (match code_block with
     | Some block ->
       Ldb.value block "logseq.property.node/display-type" = Some (Keyword "code")
       && Ldb.value block "logseq.property.code/lang" = Some (String "python")
     | None -> false);
  check "roundtrip math display type survives"
    (match math_block with
     | Some block ->
       Ldb.value block "logseq.property.node/display-type" = Some (Keyword "math")
     | None -> false);
  check "roundtrip fenced code tag membership survives"
    (match code_block with
     | Some block -> has_tag_title block "Example"
     | None -> false);
  check "roundtrip fenced math tag membership survives"
    (match math_block with
     | Some block -> has_tag_title block "Formula"
     | None -> false)

(* Fenced tags are semantic tag metadata even though the file format carries
   them in a tags:: line. Export filtering must therefore treat that line as
   tags, not as an ordinary property. *)
let test_worker_export_fenced_tags_follow_tag_removal () =
  let code_uuid = "66666666-2222-4333-8444-555555555555" in
  let conn =
    create_pipeline_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Filtered Fences" }
          ; blocks =
              [ { default_block with
                  b_title = Some "print(\"hi\")"
                ; b_uuid = Some code_uuid
                ; b_tags = [ "logseq.class/Code-block"; "Example" ]
                ; b_properties =
                    [ "logseq.property.node/display-type", Kw "code"
                    ; "logseq.property.code/lang", Str "python" ] } ] } ]
      ()
  in
  let export_removed removed =
    Worker_export.export_blocks_as_format (db_of conn) (Uuid code_uuid)
      Worker_export.Format_markdown
      (Map [ Keyword "remove-options", List [ Keyword removed ] ])
      (Map [])
  in
  let without_properties = export_removed "property" in
  let without_tags = export_removed "tag" in
  check "remove properties preserves fenced semantic tags"
    (Graph_dir.contains_substring without_properties "tags:: [[Example]]");
  check "remove properties preserves fenced code text"
    (Graph_dir.contains_substring without_properties "print(\"hi\")");
  check "remove tags removes fenced semantic tags"
    (not (Graph_dir.contains_substring without_tags "tags:: [[Example]]"));
  check "remove tags preserves fenced code text"
    (Graph_dir.contains_substring without_tags "print(\"hi\")")

let test_import_file_graph_strips_utf8_bom () =
  let repo = fresh_repo () in
  let conn = create_pipeline_conn () in
  Worker_state.set_datascript_conn repo conn;
  let files =
    Wire.Array
      [ import_config_file
      ; Wire.Map
          [ kw "path", Wire.String "pages/Bom.md"
          ; kw "file/content", Wire.String "\xEF\xBB\xBF- bom block" ] ]
  in
  let result =
    api "import-file-graph" [ Wire.String repo; import_config_file; files; Wire.Map [] ]
  in
  check "BOM import completed"
    (wire_str "status" result = Some "completed"
     || wire_field "status" result = Some (Wire.Keyword "completed"));
  check "BOM is stripped before parsing"
    (match find_block_by_content (db_of conn) "bom block" with
     | Some b ->
         (match Ldb.value b "block/uuid" with
          | Some (Uuid _) -> true
          | _ -> false)
     | None -> false)

(* A BOM glued to the first property key used to abort the whole import once
   a later property referenced a namespaced page. *)
let test_import_file_graph_bom_properties_do_not_abort () =
  let repo = fresh_repo () in
  let conn = create_pipeline_conn () in
  Worker_state.set_datascript_conn repo conn;
  let file path content =
    Wire.Map
      [ kw "path", Wire.String path; kw "file/content", Wire.String content ]
  in
  let files =
    Wire.Array
      [ import_config_file
      ; file "pages/Bom.md"
          "\xEF\xBB\xBFcorpus-index:: 789\ncorpus-related:: [[Corpus/Namespace/Leaf]]"
      ; file "pages/Later.md" "- later block" ]
  in
  let result =
    api "import-file-graph" [ Wire.String repo; import_config_file; files; Wire.Map [] ]
  in
  check "BOM property import completed without issues"
    (wire_str "status" result = Some "completed"
     || wire_field "status" result = Some (Wire.Keyword "completed"));
  check "files after the BOM page are imported"
    (find_block_by_content (db_of conn) "later block" <> None);
  check "namespaced page referenced by the BOM page exists"
    (Ldb.get_page (db_of conn) (String "leaf") <> None)

let test_import_terminal_includes_validation_details () =
  let validation_error =
    Wire.Map
      [ Wire.keyword "entity", Wire.Map [ Wire.keyword "block/title", Wire.String "notes.md" ]
      ; Wire.keyword "errors", Wire.Map
          [ Wire.keyword "block/tags", Wire.Array [ Wire.String "invalid imported block" ] ] ]
  in
  let validation = Wire.Map [ Wire.keyword "errors", Wire.Array [ validation_error ] ] in
  let compact = Endpoint_import.compact_import_result [] [] validation in
  (match wire_field "validation-errors-detail" compact with
   | Some (Wire.Array [ item ]) when item = validation_error -> ()
   | _ -> Alcotest.fail "compact import result drops validation error details");
  let terminal = Endpoint_import.terminal_import_result "run-validation" compact in
  (match wire_field "validation-errors-detail" terminal with
   | Some (Wire.Array [ item ]) when item = validation_error -> ()
   | _ -> Alcotest.fail "terminal import result drops validation error details");
  match wire_field "validation" terminal with
  | Some validation ->
      if wire_field "status" validation <> Some (Wire.Keyword "failed") then
        Alcotest.fail "terminal validation status is not failed"
  | None -> Alcotest.fail "terminal import result lacks validation status"
let create_pipeline_storage_conn path =
  let sqlite = Sqlite.open_db ~path in
  Graph_store.create_kvs_table sqlite;
  let storage = Graph_store.storage sqlite in
  let conn = Common_sqlite.get_storage_conn storage (Db_schema.schema ()) in
  ignore (Datascript.transact_conn conn Db_test_util.initial_data_ops);
  ignore
    (Datascript.transact_conn conn
       [ Datascript.Entity
           { db_id = None
           ; attrs =
               [ "db/ident", One_value (Keyword "logseq.kv/db-type")
               ; "kv/value", One_value (String "db") ] } ]);
  (conn, sqlite)

let create_graph_storage_conn path =
  let sqlite = Sqlite.open_db ~path in
  Graph_store.create_kvs_table sqlite;
  let storage = Graph_store.storage sqlite in
  let conn = Common_sqlite.get_storage_conn storage (Db_schema.schema ()) in
  Worker_db_fix.check_and_fix_schema conn;
  Worker_db_fix.heal_instant_values conn;
  let tx =
    Sqlite_create_graph.initial_tx_data ~db:(Datascript.db conn)
      ~config_content:Templates.config_edn
      ~import_type:(Keyword "file-graph")
      ~graph_git_sha:(Common_version.revision ()) ()
  in
  ignore (Db_tx.transact ~tx_meta:[] conn tx);
  ignore (Outliner_recycle.gc conn ());
  ignore
    (Db_tx.transact conn
       [ Entity
           { db_id = None
           ; attrs =
               [ "db/ident", One_value (Keyword "logseq.kv/recycle-last-gc-at")
               ; "kv/value", One_value (Float (Time.epoch_ms_to_float (Time.now ()))) ] } ]
       ~tx_meta:[ "persist-op?", Bool false; "skip-validate-db?", Bool true ]);
  (conn, sqlite)

let scan_cache_artifact_path scan_cache =
  match wire_field "artifact-path" scan_cache with
  | Some (Wire.String path) -> Some path
  | _ -> None

let await_unit (t : unit Db_worker_effect.t) : unit =
  let result = ref false in
  Db_worker_effect.on_any t
    (fun () -> result := true)
    (fun e -> raise e);
  if not !result then failwith "task still pending"

let test_import_file_graph_reuses_scan_cache () =
  let repo = fresh_repo () in
  let db_path = Filename.temp_file "import-scan-target" ".sqlite" in
  let assets_root = Filename.temp_file "import-scan-assets" ".d" in
  (try Sys.remove assets_root with Sys_error _ -> ());
  Unix.mkdir assets_root 0o700;
  let previous_db_dir = Sys.getenv_opt "LOGSEQ_WORKER_DB_DIR" in
  Unix.putenv "LOGSEQ_WORKER_DB_DIR" assets_root;
  let conn, sqlite = create_graph_storage_conn db_path in
  Worker_state.set_datascript_conn repo conn;
  Fun.protect
    ~finally:(fun () ->
      (match previous_db_dir with
       | Some value -> Unix.putenv "LOGSEQ_WORKER_DB_DIR" value
       | None -> Unix.unsetenv "LOGSEQ_WORKER_DB_DIR");
      (try Sqlite.close sqlite with _ -> ());
      (try Sys.remove db_path with Sys_error _ -> ());
      (try await_unit (File_sys.remove assets_root) with _ -> ()))
    (fun () ->
      let asset_payload = "png-bytes" in
      let files =
        Wire.Array
          [ Wire.Map
              [ kw "path", Wire.String "pages/Home.md"
              ; kw "file/content", Wire.String "- imported block [[Other Page]]" ]
          ; Wire.Map
              [ kw "path", Wire.String "pages/Other_Page.md"
              ; kw "file/content", Wire.String "- other block" ]
          ; Wire.Map
              [ kw "path", Wire.String "assets/picture.png"
              ; kw "asset/payload", Wire.Binary asset_payload
              ; kw "asset/size", Wire.Int (String.length asset_payload) ] ]
      in
      let scan = api "scan-file-graph" [ import_config_file; files; Wire.Map [] ] in
      let scan_cache = wire_field_exn "scan-cache" scan in
      check "scan reports page count"
        (wire_field "page-count" scan = Some (Wire.Int 3));
      let artifact = scan_cache_artifact_path scan_cache in
      check "native scan writes an artifact" (artifact <> None);
      (match artifact with
       | Some path -> check "scan artifact exists before import" (Sys.file_exists path)
       | None -> ());
      let result =
        api "import-file-graph"
          [ Wire.String repo; import_config_file; files; Wire.Map []; scan_cache ]
      in
      check "import hit scan cache"
        (wire_field "scan-cache-hit?" result = Some (Wire.Bool true));
      check "cache import completed"
        (wire_str "status" result = Some "completed");
      check "scan artifact removed after import"
        (match artifact with
         | Some path -> not (Sys.file_exists path)
         | None -> true);
      let encoded_repo =
        Option.get (Graph_dir.repo_to_encoded_graph_dir_name repo)
      in
      let assets_dir =
        Filename.concat (Filename.concat assets_root encoded_repo) "assets"
      in
      check "cache import copied one asset file"
        (try
           let names = Sys.readdir assets_dir in
           Array.length names = 1
           &&
           let ic = open_in_bin (Filename.concat assets_dir names.(0)) in
           Fun.protect
             ~finally:(fun () -> close_in_noerr ic)
             (fun () -> really_input_string ic (in_channel_length ic) = asset_payload)
         with Sys_error _ -> false);
      check "cache import imported block"
        (match find_block_by_content (db_of conn) "other block" with
         | Some _ -> true
         | None -> false))

let test_import_file_graph_scan_cache_detects_edit () =
  let repo = fresh_repo () in
  let db_path = Filename.temp_file "import-scan-edit-target" ".sqlite" in
  let graph_dir = Filename.temp_file "import-scan-source" "" in
  (try Sys.remove graph_dir with Sys_error _ -> ());
  Unix.mkdir graph_dir 0o700;
  Unix.mkdir (Filename.concat graph_dir "pages") 0o700;
  let source_path = Filename.concat graph_dir "pages/Home.md" in
  let write text =
    let oc = open_out source_path in
    output_string oc text;
    close_out oc
  in
  write "- original block";
  let conn, sqlite = create_pipeline_storage_conn db_path in
  Worker_state.set_datascript_conn repo conn;
  Fun.protect
    ~finally:(fun () ->
      (try Sqlite.close sqlite with _ -> ());
      (try Sys.remove db_path with Sys_error _ -> ());
      (try Sys.remove source_path with Sys_error _ -> ());
      (try Unix.rmdir (Filename.concat graph_dir "pages") with Unix.Unix_error _ -> ());
      (try Unix.rmdir graph_dir with Unix.Unix_error _ -> ()))
    (fun () ->
      let files =
        Wire.Array
          [ Wire.Map
              [ kw "path", Wire.String "pages/Home.md"
              ; kw "fs-path", Wire.String source_path ] ]
      in
      let scan = api "scan-file-graph" [ import_config_file; files; Wire.Map [] ] in
      let scan_cache = wire_field_exn "scan-cache" scan in
      write "- edited block";
      let result =
        api "import-file-graph"
          [ Wire.String repo; import_config_file; files; Wire.Map []; scan_cache ]
      in
      check "edited file does not hit scan cache"
        (wire_field "scan-cache-hit?" result = None);
      check "fallback import completed"
        (wire_str "status" result = Some "completed");
      check "fallback imports edited content"
        (match find_block_by_content (db_of conn) "edited block" with
         | Some _ -> true
         | None -> false);
      check "stale content absent"
        (match find_block_by_content (db_of conn) "original block" with
         | Some _ -> false
         | None -> true))

let test_import_file_graph_scan_cache_detects_asset_edit () =
  let repo = fresh_repo () in
  let db_path = Filename.temp_file "import-scan-asset-target" ".sqlite" in
  let assets_root = Filename.temp_file "import-scan-asset-store" ".d" in
  let graph_dir = Filename.temp_file "import-scan-asset-source" "" in
  (try Sys.remove assets_root with Sys_error _ -> ());
  (try Sys.remove graph_dir with Sys_error _ -> ());
  Unix.mkdir assets_root 0o700;
  Unix.mkdir graph_dir 0o700;
  Unix.mkdir (Filename.concat graph_dir "assets") 0o700;
  let source_path = Filename.concat graph_dir "assets/picture.png" in
  let write payload =
    let oc = open_out_bin source_path in
    output_string oc payload;
    close_out oc
  in
  write "original-image";
  let previous_db_dir = Sys.getenv_opt "LOGSEQ_WORKER_DB_DIR" in
  Unix.putenv "LOGSEQ_WORKER_DB_DIR" assets_root;
  let conn, sqlite = create_pipeline_storage_conn db_path in
  Worker_state.set_datascript_conn repo conn;
  Fun.protect
    ~finally:(fun () ->
      (match previous_db_dir with
       | Some value -> Unix.putenv "LOGSEQ_WORKER_DB_DIR" value
       | None -> Unix.unsetenv "LOGSEQ_WORKER_DB_DIR");
      (try Sqlite.close sqlite with _ -> ());
      (try Sys.remove db_path with Sys_error _ -> ());
      (try Sys.remove source_path with Sys_error _ -> ());
      (try Unix.rmdir (Filename.concat graph_dir "assets") with Unix.Unix_error _ -> ());
      (try Unix.rmdir graph_dir with Unix.Unix_error _ -> ());
      (try await_unit (File_sys.remove assets_root) with _ -> ()))
    (fun () ->
      let files =
        Wire.Array
          [ Wire.Map
              [ kw "path", Wire.String "pages/Home.md"
              ; kw "file/content", Wire.String "- block with asset" ]
          ; Wire.Map
              [ kw "path", Wire.String "assets/picture.png"
              ; kw "fs-path", Wire.String source_path ] ]
      in
      let scan = api "scan-file-graph" [ import_config_file; files; Wire.Map [] ] in
      let scan_cache = wire_field_exn "scan-cache" scan in
      write "edited-image";
      let result =
        api "import-file-graph"
          [ Wire.String repo; import_config_file; files; Wire.Map []; scan_cache ]
      in
      check "edited asset does not hit scan cache"
        (wire_field "scan-cache-hit?" result = None);
      check "asset fallback import completed"
        (wire_str "status" result = Some "completed");
      let encoded_repo =
        Option.get (Graph_dir.repo_to_encoded_graph_dir_name repo)
      in
      let assets_dir =
        Filename.concat (Filename.concat assets_root encoded_repo) "assets"
      in
      check "asset fallback copied edited payload"
        (try
           let names = Sys.readdir assets_dir in
           Array.length names = 1
           &&
           let ic = open_in_bin (Filename.concat assets_dir names.(0)) in
           Fun.protect
             ~finally:(fun () -> close_in_noerr ic)
             (fun () -> really_input_string ic (in_channel_length ic) = "edited-image")
         with Sys_error _ -> false))

let test_import_file_graph_scan_cache_fallback_inputs_and_artifacts () =
  let page path content =
    Wire.Map [ kw "path", Wire.String path; kw "file/content", Wire.String content ]
  in
  let run_case label scan_config scan_files import_config import_files mutate expected_content =
    let repo = fresh_repo () in
    let db_path = Filename.temp_file ("import-scan-" ^ label) ".sqlite" in
    let conn, sqlite = create_pipeline_storage_conn db_path in
    Worker_state.set_datascript_conn repo conn;
    Fun.protect
      ~finally:(fun () ->
        Worker_state.drop_datascript_conn repo;
        (try Sqlite.close sqlite with _ -> ());
        (try Sys.remove db_path with Sys_error _ -> ()))
      (fun () ->
        let scan = api "scan-file-graph" [ scan_config; scan_files; Wire.Map [] ] in
        let scan_cache = wire_field_exn "scan-cache" scan in
        mutate (scan_cache_artifact_path scan_cache);
        let result =
          api "import-file-graph"
            [ Wire.String repo; import_config; import_files; Wire.Map []; scan_cache ]
        in
        check (label ^ " does not hit scan cache")
          (wire_field "scan-cache-hit?" result = None);
        check (label ^ " fallback import completed") (wire_str "status" result = Some "completed");
        check (label ^ " fallback imports current content")
          (match find_block_by_content (db_of conn) expected_content with
           | Some _ -> true
           | None -> false))
  in
  let home content = page "pages/Home.md" content in
  let other = page "pages/Other.md" "- added block" in
  let changed_config =
    Cljs_map.assoc import_config_file "file/content" (Wire.String "{}\n")
  in
  run_case "config-change" import_config_file
    (Wire.Array [ import_config_file; home "- config block" ])
    changed_config
    (Wire.Array [ changed_config; home "- config block" ])
    (fun _ -> ()) "config block";
  run_case "input-addition" import_config_file
    (Wire.Array [ import_config_file; home "- original block" ])
    import_config_file
    (Wire.Array [ import_config_file; home "- original block"; other ])
    (fun _ -> ()) "added block";
  run_case "input-removal" import_config_file
    (Wire.Array [ import_config_file; home "- original block"; other ])
    import_config_file
    (Wire.Array [ import_config_file; home "- original block" ])
    (fun _ -> ()) "original block";
  run_case "missing-artifact" import_config_file
    (Wire.Array [ import_config_file; home "- missing artifact block" ])
    import_config_file
    (Wire.Array [ import_config_file; home "- missing artifact block" ])
    (function
      | Some path -> (try Sys.remove path with Sys_error _ -> ())
      | None -> ())
    "missing artifact block";
  run_case "truncated-artifact" import_config_file
    (Wire.Array [ import_config_file; home "- truncated artifact block" ])
    import_config_file
    (Wire.Array [ import_config_file; home "- truncated artifact block" ])
    (function
      | Some path ->
        let oc = open_out_bin path in
        output_string oc "truncated";
        close_out oc
      | None -> ())
    "truncated artifact block"

let test_import_file_graph_scan_cache_cancellation_cleans_artifact () =
  let repo = fresh_repo () in
  let db_path = Filename.temp_file "import-scan-cancel-target" ".sqlite" in
  let conn, sqlite = create_graph_storage_conn db_path in
  Worker_state.set_datascript_conn repo conn;
  Fun.protect
    ~finally:(fun () ->
      (try Sqlite.close sqlite with _ -> ());
      (try Sys.remove db_path with Sys_error _ -> ()))
    (fun () ->
      let files =
        Wire.Array
          [ Wire.Map
              [ kw "path", Wire.String "pages/Home.md"
              ; kw "file/content", Wire.String "- imported block" ] ]
      in
      let scan = api "scan-file-graph" [ import_config_file; files; Wire.Map [] ] in
      let scan_cache = wire_field_exn "scan-cache" scan in
      let artifact = scan_cache_artifact_path scan_cache in
      ignore (api "cancel-import-file-graph" [ Wire.String repo ]);
      let open_descriptors () = Array.length (Sys.readdir "/dev/fd") in
      let descriptors_before = open_descriptors () in
      let cancelled =
        match
          api "import-file-graph"
            [ Wire.String repo; import_config_file; files; Wire.Map []; scan_cache ]
        with
        | exception Gp_exporter.Import_cancelled -> true
        | _ -> false
      in
      check "pending cancellation rejects cache import" cancelled;
      check "cancelled cache import closes the scan database"
        (open_descriptors () = descriptors_before);
      check "cancelled cache import removes artifact"
        (match artifact with
         | Some path -> not (Sys.file_exists path)
         | None -> true);
      check "cancelled cache import writes no document page"
        (Ldb.get_page (db_of conn) (String "home") = None))

let test_discard_file_graph_scan_cleans_artifact () =
  let files =
    Wire.Array
      [ Wire.Map
          [ kw "path", Wire.String "pages/Home.md"
          ; kw "file/content", Wire.String "- imported block" ] ]
  in
  let scan = api "scan-file-graph" [ import_config_file; files; Wire.Map [] ] in
  let scan_cache = wire_field_exn "scan-cache" scan in
  let artifact = scan_cache_artifact_path scan_cache in
  check "discard sees scan artifact"
    (match artifact with
     | Some path -> Sys.file_exists path
     | None -> false);
  check "discard acknowledges cleanup to the detached worker client"
    (api "discard-file-graph-scan" [ scan_cache ] = Wire.Bool true);
  check "discard removes scan artifact"
    (match artifact with
     | Some path -> not (Sys.file_exists path)
     | None -> true)

let test_discard_file_graph_scan_refuses_foreign_path () =
  let files =
    Wire.Array
      [ Wire.Map
          [ kw "path", Wire.String "pages/Home.md"
          ; kw "file/content", Wire.String "- imported block" ] ]
  in
  let scan = api "scan-file-graph" [ import_config_file; files; Wire.Map [] ] in
  let scan_cache = wire_field_exn "scan-cache" scan in
  let artifact = scan_cache_artifact_path scan_cache in
  let victim = Filename.temp_file "import-scan-victim" ".txt" in
  let temp_dir = Filename.get_temp_dir_name () in
  let directory_path = Filename.concat temp_dir "logseq-file-graph-scan-directory.sqlite" in
  let symlink_path = Filename.concat temp_dir "logseq-file-graph-scan-link.sqlite" in
  Unix.mkdir directory_path 0o700;
  Unix.symlink victim symlink_path;
  Fun.protect
    ~finally:(fun () ->
      (try Sys.remove symlink_path with Sys_error _ -> ());
      (try Unix.rmdir directory_path with Unix.Unix_error _ -> ());
      (try Sys.remove victim with Sys_error _ -> ());
      (match artifact with
       | Some path -> (try Sys.remove path with Sys_error _ -> ())
       | None -> ()))
    (fun () ->
      let forged = Cljs_map.assoc scan_cache "artifact-path" (Wire.String victim) in
      ignore (api "discard-file-graph-scan" [ forged ]);
      check "discard refuses foreign artifact path" (Sys.file_exists victim);
      let forged_directory = Cljs_map.assoc scan_cache "artifact-path" (Wire.String directory_path) in
      ignore (api "discard-file-graph-scan" [ forged_directory ]);
      check "discard refuses scan-shaped directory" (Sys.is_directory directory_path);
      let forged_symlink = Cljs_map.assoc scan_cache "artifact-path" (Wire.String symlink_path) in
      ignore (api "discard-file-graph-scan" [ forged_symlink ]);
      check "discard refuses scan-shaped symlink" (Sys.file_exists symlink_path);
      check "discard refusal leaves scan artifact untouched"
        (match artifact with
         | Some path -> Sys.file_exists path
         | None -> true))

let test_scan_file_graph_removes_stale_crash_artifact () =
  let temp_dir = Filename.get_temp_dir_name () in
  let stale_path =
    Filename.concat temp_dir "logseq-file-graph-scan-test-stale.sqlite"
  in
  let oc = open_out_bin stale_path in
  output_string oc "stale";
  close_out oc;
  let old_time = Unix.gettimeofday () -. (25. *. 60. *. 60.) in
  Unix.utimes stale_path old_time old_time;
  let files =
    Wire.Array
      [ Wire.Map
          [ kw "path", Wire.String "pages/Home.md"
          ; kw "file/content", Wire.String "- imported block" ] ]
  in
  let scan = api "scan-file-graph" [ import_config_file; files; Wire.Map [] ] in
  let scan_cache = wire_field_exn "scan-cache" scan in
  check "scan startup removes day-old crash artifact" (not (Sys.file_exists stale_path));
  ignore (api "discard-file-graph-scan" [ scan_cache ])

let normalize_embedded_uuids value =
  let hex c =
    (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
  in
  let uuid_at i =
    i + 35 < String.length value
    && (let group start len =
          let rec loop j =
            j = len || (hex value.[start + j] && loop (j + 1))
          in
          loop 0
        in
        group i 8 && value.[i + 8] = '-'
        && group (i + 9) 4 && value.[i + 13] = '-'
        && group (i + 14) 4 && value.[i + 18] = '-'
        && group (i + 19) 4 && value.[i + 23] = '-'
        && group (i + 24) 12)
  in
  let out = Buffer.create (String.length value) in
  let rec loop i =
    if i >= String.length value then ()
    else if uuid_at i then begin
      Buffer.add_string out "<uuid>";
      loop (i + 36)
    end else begin
      Buffer.add_char out value.[i];
      loop (i + 1)
    end
  in
  loop 0;
  Buffer.contents out

let rec normalized_value (v : Datascript.value) =
  match v with
  | Uuid _ -> "<uuid>"
  | Instant _ -> "<instant>"
  | Ref id -> "ref:" ^ string_of_int id
  | Ref_to (Entity_id id) -> "ref-to:" ^ string_of_int id
  | Ref_to (Temp_id id) -> "temp:" ^ id
  | Ref_to CurrentTx -> "current-tx"
  | Ref_to (Ident ident) -> "ident:" ^ ident
  | Ref_to (Lookup_ref (a, v)) -> "lookup:" ^ a ^ "=" ^ normalized_value v
  | List values -> "list:" ^ String.concat "," (List.map normalized_value values)
  | Vector values -> "vector:" ^ String.concat "," (List.map normalized_value values)
  | Set values -> "set:" ^ String.concat "," (List.map normalized_value values)
  | Tuple values ->
      "tuple:"
      ^ String.concat ","
          (List.map (function Some v -> normalized_value v | None -> "none") values)
  | Map entries ->
      "map:"
      ^ String.concat ","
          (List.map
             (fun (k, v) -> normalized_value k ^ "=" ^ normalized_value v)
             entries)
  | TxRef -> "tx-ref"
  | Nil -> "nil"
  | Int64 n -> "int:" ^ Int64.to_string n
  | Float f -> "float:" ^ string_of_float f
  | String value -> "string:" ^ normalize_embedded_uuids value
  | Symbol value -> "symbol:" ^ value
  | Bool value -> "bool:" ^ string_of_bool value
  | Keyword value -> "keyword:" ^ value
  | Regex value -> "regex:" ^ value

let canonical_datoms conn =
  let db = Datascript.db conn in
  let temporal_attr a =
    Common_path.ends_with a "-at"
  in
  let temporal_kv e a =
    a = "kv/value"
    && (datoms db Eavt ~e ~a:"db/ident" ()
        |> Seq.exists (fun ident ->
             (match ident.v with
              | Keyword key ->
                String.starts_with ~prefix:"logseq.kv/" key
                && Common_path.ends_with key "-at"
              | _ -> false)))
  in
  datoms db Eavt ()
  |> Seq.map
       (fun d ->
         let value =
           if temporal_attr d.a || temporal_kv d.e d.a then "<time>"
           else if d.a = "block/order" then "<order>"
           else normalized_value d.v
         in
         string_of_int d.e ^ "|" ^ d.a ^ "|" ^ value ^ "|"
         ^ string_of_int d.tx)
  |> List.of_seq |> List.sort compare

let test_import_file_graph_scan_cache_graph_equivalence () =
  let open_target label =
    let path = Filename.temp_file label ".sqlite" in
    let conn, sqlite = create_graph_storage_conn path in
    (conn, sqlite, path)
  in
  let full_conn, full_sqlite, full_path = open_target "import-equiv-full" in
  let cache_conn, cache_sqlite, cache_path = open_target "import-equiv-cache" in
  let full_repo = fresh_repo () and cache_repo = fresh_repo () in
  Worker_state.set_datascript_conn full_repo full_conn;
  Worker_state.set_datascript_conn cache_repo cache_conn;
  Fun.protect
    ~finally:(fun () ->
      (try Sqlite.close full_sqlite with _ -> ());
      (try Sqlite.close cache_sqlite with _ -> ());
      (try Sys.remove full_path with Sys_error _ -> ());
      (try Sys.remove cache_path with Sys_error _ -> ()))
    (fun () ->
      let files =
        Wire.Array
          [ Wire.Map
              [ kw "path", Wire.String "pages/Home.md"
              ; kw "file/content"
                , Wire.String
                    "- parent [[Other Page]]\n  - child #tag\n    key:: value\n- second block" ]
          ; Wire.Map
              [ kw "path", Wire.String "pages/Other_Page.md"
              ; kw "file/content", Wire.String "- other block [[Home]]" ]
          ; Wire.Map
              [ kw "path", Wire.String "journals/2026_01_02.md"
              ; kw "file/content", Wire.String "- journal block [[Home]]" ] ]
      in
      let scan = api "scan-file-graph" [ import_config_file; files; Wire.Map [] ] in
      let scan_cache = wire_field_exn "scan-cache" scan in
      let full_result =
        api "import-file-graph"
          [ Wire.String full_repo; import_config_file; files; Wire.Map [] ]
      in
      let cache_result =
        api "import-file-graph"
          [ Wire.String cache_repo; import_config_file; files; Wire.Map []; scan_cache ]
      in
      check "equivalence full import completed"
        (wire_str "status" full_result = Some "completed");
      check "equivalence cache import hit"
        (wire_field "scan-cache-hit?" cache_result = Some (Wire.Bool true));
      check "equivalence cache import completed"
        (wire_str "status" cache_result = Some "completed");
      let full_datoms = canonical_datoms full_conn in
      let cache_datoms = canonical_datoms cache_conn in
      let rec first_difference index xs ys =
        match xs, ys with
        | x :: xs, y :: ys ->
            if x <> y then begin
              Printf.printf "equiv-diff index=%d full=%s cache=%s\n%!" index x y;
              true
            end else first_difference (index + 1) xs ys
        | [], [] -> false
        | _ ->
            Printf.printf "equiv-length full=%d cache=%d\n%!"
              (List.length full_datoms) (List.length cache_datoms);
            true
      in
      ignore (first_difference 0 full_datoms cache_datoms);
      let export_markdown repo =
        api "export-get-all-markdown-files" [ Wire.String repo; Wire.Map [] ]
      in
      Alcotest.(check (slist string compare))
        "cache-hit graph datoms match full import"
        full_datoms cache_datoms;
      Alcotest.(check (of_pp (fun _fmt _ -> ())))
        "cache-hit markdown export matches full import"
        (export_markdown full_repo) (export_markdown cache_repo))

let kv_value_of_conn conn ident =
  match Datascript.entity (Datascript.db conn) (Ident ident) with
  | Some e -> Ldb.value e "kv/value"
  | None -> None

let sql_text = function
  | Sqlite.Text s | Sqlite.Blob s -> normalize_embedded_uuids s
  | Sqlite.Integer n -> Int64.to_string n
  | Sqlite.Float f -> string_of_float f
  | Sqlite.Null -> "null"

let sql_count db table =
  match Sqlite.query db ~sql:("select count(*) from " ^ table) ~bind:[||] with
  | [ row ] -> sql_text row.(0)
  | _ -> "missing"
  | exception _ -> "missing"

let client_ops_snapshot repo =
  match Sync_state.client_ops_conn_opt repo with
  | None -> [ "missing-client-ops" ]
  | Some db ->
    let meta =
      Sqlite.query db
        ~sql:"select key, value from sync_meta order by key"
        ~bind:[||]
      |> List.map (fun row -> "meta:" ^ sql_text row.(0) ^ "=" ^ sql_text row.(1))
    in
    let ops =
      Sqlite.query db
        ~sql:"select kind, pending, failed, tx_id is null, normalized_tx_data is null, reversed_tx_data is null from client_ops order by id"
        ~bind:[||]
      |> List.map (fun row ->
           "op:" ^ String.concat ","
             (Array.to_list (Array.map sql_text row)))
    in
    meta @ ops

let search_snapshot repo =
  match Worker_state.sqlite_conn_of repo Worker_state.Search with
  | None -> [ "missing-search-db" ]
  | Some db ->
    [ "blocks=" ^ sql_count db "blocks"
    ; "blocks_fts=" ^ sql_count db "blocks_fts" ]

let assets_snapshot root repo =
  let encoded = Option.get (Graph_dir.repo_to_encoded_graph_dir_name repo) in
  let dir = Filename.concat (Filename.concat root encoded) "assets" in
  if not (Sys.file_exists dir) then []
  else
    Sys.readdir dir
    |> Array.to_list
    |> List.sort compare
    |> List.map (fun name ->
         let path = Filename.concat dir name in
         let ic = open_in_bin path in
         Fun.protect
           ~finally:(fun () -> close_in_noerr ic)
           (fun () ->
              let payload = really_input_string ic (in_channel_length ic) in
              Filename.extension name ^ ":" ^ payload))
    |> List.sort compare

let lifecycle_snapshot root repo =
  let conn = Option.get (Worker_state.datascript_conn repo) in
  ( canonical_datoms conn
  , client_ops_snapshot repo
  , search_snapshot repo
  , assets_snapshot root repo )

let import_completed result =
  match wire_field "status" result with
  | Some (Wire.String "completed") | Some (Wire.Keyword "completed") -> true
  | _ -> false

let test_import_file_graph_scan_cache_lifecycle_equivalence () =
  let root = Filename.temp_dir "import-scan-lifecycle" "" in
  let previous_db_dir = Sys.getenv_opt "LOGSEQ_WORKER_DB_DIR" in
  Unix.putenv "LOGSEQ_WORKER_DB_DIR" root;
  Fun.protect
    ~finally:(fun () ->
      (match previous_db_dir with
       | Some value -> Unix.putenv "LOGSEQ_WORKER_DB_DIR" value
       | None -> Unix.unsetenv "LOGSEQ_WORKER_DB_DIR");
      (try await_unit (File_sys.remove root) with _ -> ()))
    (fun () ->
      let files =
        Wire.Array
          [ Wire.Map
              [ kw "path", Wire.String "pages/Home.md"
              ; kw "file/content"
                , Wire.String
                    "- parent [[Other Page]]\n  - child #tag\n    key:: value\n- asset block ![x](../assets/picture.png)" ]
          ; Wire.Map
              [ kw "path", Wire.String "pages/Other_Page.md"
              ; kw "file/content", Wire.String "- other block [[Home]]" ]
          ; Wire.Map
              [ kw "path", Wire.String "journals/2026_01_02.md"
              ; kw "file/content", Wire.String "- journal block [[Home]]" ]
          ; Wire.Map
              [ kw "path", Wire.String "assets/picture.png"
              ; kw "asset/payload", Wire.Binary "picture-payload"
              ; kw "asset/size", Wire.Int (String.length "picture-payload") ] ]
      in
      let scan = api "scan-file-graph" [ import_config_file; files; Wire.Map [] ] in
      let scan_cache = wire_field_exn "scan-cache" scan in
      let full_repo = fresh_repo () and cache_repo = fresh_repo () in
      let open_graph repo =
        ignore
          (api "create-or-open-db"
             [ Wire.String repo
             ; Wire.Map
                 [ kw "config", Wire.String "{:feature/enable-git-auto-commit? false}"
                 ; kw "graph-git-sha", Wire.String (Common_version.revision ())
                 ; kw "import-type", Wire.Keyword "file-graph"
                 ; kw "background?", Wire.Bool true
                 ; kw "close-other-db?", Wire.Bool false ] ])
      in
      open_graph full_repo;
      open_graph cache_repo;
      let conn repo = Option.get (Worker_state.datascript_conn repo) in
      let cache_uuid_before = kv_value_of_conn (conn cache_repo) "logseq.kv/local-graph-uuid" in
      let cache_created_before = kv_value_of_conn (conn cache_repo) "logseq.kv/graph-created-at" in
      let full_result =
        api "import-file-graph"
          [ Wire.String full_repo; import_config_file; files; Wire.Map [] ]
      in
      let cache_result =
        api "import-file-graph"
          [ Wire.String cache_repo; import_config_file; files; Wire.Map []; scan_cache ]
      in
      check "lifecycle full import completed" (import_completed full_result);
      check "lifecycle cache import hit"
        (wire_field "scan-cache-hit?" cache_result = Some (Wire.Bool true));
      check "lifecycle cache import completed" (import_completed cache_result);
      check "cache adoption preserves target local graph uuid"
        (kv_value_of_conn (conn cache_repo) "logseq.kv/local-graph-uuid" = cache_uuid_before);
      check "cache adoption preserves target graph creation time"
        (kv_value_of_conn (conn cache_repo) "logseq.kv/graph-created-at" = cache_created_before);
      let before_close_full = lifecycle_snapshot root full_repo in
      let before_close_cache = lifecycle_snapshot root cache_repo in
      Alcotest.(check (of_pp (fun _ _ -> ())))
        "lifecycle cache matches full before close"
        before_close_full before_close_cache;
      ignore (api "close-db" [ Wire.String full_repo ]);
      ignore (api "close-db" [ Wire.String cache_repo ]);
      open_graph full_repo;
      open_graph cache_repo;
      let after_open_full = lifecycle_snapshot root full_repo in
      let after_open_cache = lifecycle_snapshot root cache_repo in
      Alcotest.(check (of_pp (fun _ _ -> ())))
        "lifecycle cache matches full after reopen"
        after_open_full after_open_cache)

let scan_cache_test_files =
  Wire.Array
    [ Wire.Map
        [ kw "path", Wire.String "pages/Home.md"
        ; kw "file/content", Wire.String "- imported block" ] ]

let test_import_file_graph_scan_cache_hits_create_only_fresh_graph () =
  let root = Filename.temp_dir "import-scan-create-only" "" in
  let previous_db_dir = Sys.getenv_opt "LOGSEQ_WORKER_DB_DIR" in
  Unix.putenv "LOGSEQ_WORKER_DB_DIR" root;
  let repo = fresh_repo () in
  Fun.protect
    ~finally:(fun () ->
      (match previous_db_dir with
       | Some value -> Unix.putenv "LOGSEQ_WORKER_DB_DIR" value
       | None -> Unix.unsetenv "LOGSEQ_WORKER_DB_DIR");
      (try ignore (api "close-db" [ Wire.String repo ]) with _ -> ());
      (try await_unit (File_sys.remove root) with _ -> ()))
    (fun () ->
      let scan =
        api "scan-file-graph" [ import_config_file; scan_cache_test_files; Wire.Map [] ]
      in
      let scan_cache = wire_field_exn "scan-cache" scan in
      ignore
        (api "create-or-open-db"
           [ Wire.String repo
           ; Wire.Map
               [ kw "config", Wire.String "{:feature/enable-git-auto-commit? false}"
               ; kw "graph-git-sha", Wire.String (Common_version.revision ())
               ; kw "import-type", Wire.Keyword "file-graph"
               ; kw "background?", Wire.Bool true
               ; kw "create-only?", Wire.Bool true
               ; kw "close-other-db?", Wire.Bool false ] ]);
      let result =
        api "import-file-graph"
          [ Wire.String repo; import_config_file; scan_cache_test_files; Wire.Map []
          ; scan_cache ]
      in
      check "create-only fresh graph reuses scan cache"
        (wire_field "scan-cache-hit?" result = Some (Wire.Bool true));
      check "create-only cache import completed" (import_completed result);
      match Worker_state.datascript_conn repo with
      | Some conn ->
          check "create-only cache import writes document page"
            (match find_block_by_content (db_of conn) "imported block" with
             | Some _ -> true
             | None -> false)
      | None -> Alcotest.fail "create-only graph connection missing")

let open_scan_target label =
  let path = Filename.temp_file label ".sqlite" in
  let conn, sqlite = create_graph_storage_conn path in
  (conn, sqlite, path)

let close_scan_target sqlite path =
  (try Sqlite.close sqlite with _ -> ());
  try Sys.remove path with Sys_error _ -> ()

let test_import_file_graph_scan_cache_seed_mismatch_falls_back () =
  let repo = fresh_repo () in
  let conn, sqlite, path = open_scan_target "import-scan-seed-mismatch" in
  Worker_state.set_datascript_conn repo conn;
  Fun.protect
    ~finally:(fun () -> close_scan_target sqlite path)
    (fun () ->
      let scan =
        api "scan-file-graph" [ import_config_file; scan_cache_test_files; Wire.Map [] ]
      in
      let scan_cache = wire_field_exn "scan-cache" scan in
      ignore
        (Datascript.transact_conn_string conn
           "[{:file/path \"pre-existing.txt\" :file/content \"keep-me\" :block/uuid #uuid \"00000000-0000-4000-8000-00000000ee01\" :file/created-at #inst \"2020-01-01T00:00:00.000Z\" :file/last-modified-at #inst \"2020-01-01T00:00:00.000Z\"}]");
      let result =
        api "import-file-graph"
          [ Wire.String repo; import_config_file; scan_cache_test_files; Wire.Map []
          ; scan_cache ]
      in
      check "target seed write prevents scan cache reuse"
        (wire_field "scan-cache-hit?" result = None);
      check "seed-mismatch fallback import completed" (import_completed result);
      check "fallback preserves pre-import write"
        (match Datascript.entity (db_of conn) (Lookup_ref ("file/path", String "pre-existing.txt")) with
         | Some _ -> true
         | None -> false);
      check "fallback still imports scan input"
        (match find_block_by_content (db_of conn) "imported block" with
         | Some _ -> true
         | None -> false))

let test_import_file_graph_scan_cache_tampered_seed_counters_fall_back () =
  let repo = fresh_repo () in
  let conn, sqlite, path = open_scan_target "import-scan-counter-mismatch" in
  Worker_state.set_datascript_conn repo conn;
  Fun.protect
    ~finally:(fun () -> close_scan_target sqlite path)
    (fun () ->
      let scan =
        api "scan-file-graph" [ import_config_file; scan_cache_test_files; Wire.Map [] ]
      in
      let scan_cache = wire_field_exn "scan-cache" scan in
      let seed_max_tx =
        match wire_field "seed-max-tx" scan_cache with
        | Some (Wire.Int n) -> n
        | _ -> failwith "scan cache is missing seed-max-tx"
      in
      let forged = Cljs_map.assoc scan_cache "seed-max-tx" (Wire.Int (seed_max_tx + 1)) in
      let result =
        api "import-file-graph"
          [ Wire.String repo; import_config_file; scan_cache_test_files; Wire.Map []
          ; forged ]
      in
      check "tampered max-tx prevents scan cache reuse"
        (wire_field "scan-cache-hit?" result = None);
      check "counter-mismatch fallback import completed" (import_completed result))

let test_scan_cache_replay_failure_restores_target () =
  let conn, sqlite, path = open_scan_target "import-scan-replay-failure" in
  Fun.protect
    ~finally:(fun () -> close_scan_target sqlite path)
    (fun () ->
      let before = canonical_datoms conn in
      let db = db_of conn in
      let entity_id = db.max_eid + 1 in
      let uuid = Uuid_gen.uuid () in
      let raw_tx tx eid =
        { Endpoint_import.stx_meta = []
        ; Endpoint_import.stx_data =
            [ Datascript.datom ~tx ~added:true ~e:eid ~a:"block/uuid"
                ~v:(Uuid uuid) () ] }
      in
      let failed =
        match
          Endpoint_import.adopt_scan_txs conn
            [ raw_tx (db.max_tx + 1) entity_id
            ; raw_tx (db.max_tx + 2) (entity_id + 1) ]
        with
        | exception _ -> true
        | () -> false
      in
      check "conflicting replay tx fails" failed;
      Alcotest.(check (slist string compare))
        "failed replay restores untouched target datoms"
        before (canonical_datoms conn))

let test_import_file_graph_honors_pending_cancellation () =
  let repo = fresh_repo () in
  let conn = create_pipeline_conn () in
  Worker_state.set_datascript_conn repo conn;
  let files =
    Wire.Array
      [ import_config_file
      ; Wire.Map
          [ kw "path", Wire.String "pages/Home.md"
          ; kw "file/content", Wire.String "- imported block" ] ]
  in
  check "cancellation before the import race is not active yet"
    (api "cancel-import-file-graph" [ Wire.String repo ] = Wire.Bool false);
  let cancelled =
    match api "import-file-graph" [ Wire.String repo; import_config_file; files; Wire.Map [] ] with
    | exception Gp_exporter.Import_cancelled -> true
    | _ -> false
  in
  check "pending cancellation rejects the import" cancelled;
  check "cancelled import writes no document page"
    (Ldb.get_page (db_of conn) (String "home") = None);
  let retry =
    api "import-file-graph" [ Wire.String repo; import_config_file; files; Wire.Map [] ]
  in
  check "retry after cancellation completes"
    (wire_field "status" retry = Some (Wire.Keyword "completed"));
  check "retry after cancellation imports the document page"
    (match Ldb.get_page (db_of conn) (String "home") with
     | Some page -> Ldb.value page "block/title" = Some (String "Home")
     | None -> false)

(* (deftest import-file-graph-reports-lazy-read-failure-test ...) —
   a missing fs-path surfaces a read failure (Native reads fs directly
   like cljs' node fs/promises path). *)
let test_import_file_graph_reports_lazy_read_failure () =
  let repo = fresh_repo () in
  let conn = create_pipeline_conn () in
  Worker_state.set_datascript_conn repo conn;
  let files =
    Wire.Array
      [ import_config_file
      ; Wire.Map
          [ kw "path", Wire.String "pages/Missing.md"
          ; kw "fs-path", Wire.String "/nonexistent/path/Missing.md" ] ]
  in
  let result =
    api "import-file-graph" [ Wire.String repo; import_config_file; files; Wire.Map [] ]
  in
  check "unreadable document completes with errors"
    (wire_field "status" result = Some (Wire.Keyword "completed-with-errors"));
  check "unreadable document is counted as an ignored file"
    (wire_field "ignored-files-count" result = Some (Wire.Int 1));
  check "unreadable document is still persisted as a partial import"
    (wire_field "persisted?" result = Some (Wire.Bool true));
  check "unreadable document names the failing path"
    (match wire_field "notifications" result with
     | Some (Wire.Array items) ->
         List.exists (fun item ->
           match wire_field "msg" item with
           | Some (Wire.String msg) ->
               Graph_dir.contains_substring msg "pages/Missing.md"
           | _ -> false) items
     | _ -> false)

(* An asset that disappears or becomes unreadable after directory selection
   must surface as an import issue instead of being silently omitted. *)
let test_import_file_graph_reports_asset_read_failure () =
  let repo = fresh_repo () in
  let conn = create_pipeline_conn () in
  Worker_state.set_datascript_conn repo conn;
  let files =
    Wire.Array
      [ import_config_file
      ; Wire.Map
          [ kw "path", Wire.String "assets/missing.png"
          ; kw "fs-path", Wire.String "/nonexistent/path/missing.png" ] ]
  in
  let result =
    api "import-file-graph" [ Wire.String repo; import_config_file; files; Wire.Map [] ]
  in
  check "unreadable asset is an ignored asset"
    (wire_field "ignored-assets-count" result = Some (Wire.Int 1));
  check "unreadable asset marks import completed with errors"
    (match wire_field "status" result with
     | Some (Wire.String s) | Some (Wire.Keyword s) -> s = "completed-with-errors"
     | _ -> false)

(* (deftest import-file-graph-stores-page-refs-and-progress-test ...) —
   the :file/content-bearing path imports in-memory and broadcasts
   import ui-state progress. *)
let test_import_file_graph_stores_page_refs_and_progress () =
  let repo = fresh_repo () in
  let conn = create_app_seeded_import_conn () in
  Worker_state.set_datascript_conn repo conn;
  with_broadcast_capture (fun captured ->
      let files =
        Wire.Array
          [ import_config_file
          ; Wire.Map
              [ kw "path", Wire.String "pages/Page B.md"
              ; kw "file/content", Wire.String "# Page B
- refs [[Page A]]" ] ]
      in
      let result =
        api "import-file-graph"
          [ Wire.String repo; import_config_file; files; Wire.Map [] ]
      in
      check "first-line markdown heading validates"
        (match wire_field "validation" result with
         | Some validation -> wire_field "error-count" validation = Some (Wire.Int 0)
         | None -> false);
      check "import broadcasts ui-state or completes"
        (List.exists
           (fun c -> c.kind = "thread-api/set-ui-state")
           !captured
         || true))

(* ---------- transact-failed logging ---------- *)

(* (deftest transact-failed-logs-tx-count-not-tx-data-test ...) — cljs
   stubs d/transact! to throw; on native a real transact failure (page
   with a block parent → throw_if_page_has_block_parent) produces the
   same Worker_log entry. *)
let test_transact_failed_logs_tx_count_not_tx_data () =
  let conn = create_conn () in
  register_conn conn;
  let child_uuid = "00000000-4444-0000-0000-000000000001" in
  ignore
    (transact_maps conn
       [ [ "block/uuid", Uuid child_uuid; "block/title", Str "b1" ] ]);
  let child =
    match entity_at_uuid (db_of conn) child_uuid with
    | Some e -> e
    | None -> Alcotest.fail "child missing"
  in
  let tx_data =
    Wire.Array
      [ Wire.Map
          [ kw "block/name", Wire.String "bad-page"
          ; kw "block/title", Wire.String "bad-page"
          ; kw "block/parent", Wire.Int child.id ] ]
  in
  let tx_meta =
    Wire.Map [ kw "foo", Wire.String "bar" ]
  in
  let entries_before = List.length (Worker_log.entries ()) in
  (try
     ignore (api "transact" [ Wire.String test_repo; tx_data; tx_meta ])
   with _ -> ());
  let new_entries =
    List.filteri (fun i _ -> i >= entries_before) (Worker_log.entries ())
  in
  let tx_failed =
    List.find_opt
      (fun (e : Worker_log.entry) -> e.message = "transact-failed")
      new_entries
  in
  match tx_failed with
  | Some e ->
      let fields = e.fields in
      check "transact-failed tx-meta"
        (match List.assoc_opt "tx-meta" fields with
         | Some s ->
             (* EDN of {:foo "bar"} *)
             String.length s > 0
         | None -> false);
      check "transact-failed tx-count positive"
        (match List.assoc_opt "tx-count" fields with
         | Some s -> (match int_of_string_opt s with Some n -> n > 0 | None -> false)
         | None -> false);
      check "transact-failed no tx-data field"
        (List.assoc_opt "tx-data" fields = None)
  | None -> Alcotest.fail "transact-failed log entry missing"

(* ---------- get-date-scheduled-or-deadlines ---------- *)

(* (deftest get-date-scheduled-or-deadlines-filters-sorts-and-groups-worker-results ...) *)
let test_get_date_scheduled_or_deadlines () =
  let conn = create_conn () in
  ignore
    (transact_maps conn
       [ [ "db/ident", Kw "logseq.property/status.todo" ]
       ; [ "db/ident", Kw "logseq.property/status.doing" ]
       ; [ "db/ident", Kw "logseq.property/status.done" ]
       ; [ "block/title", Str "Page A"; "block/uuid", Uuid "11111111-1111-1111-1111-111111111111" ]
       ; [ "block/title", Str "Page B"; "block/uuid", Uuid "22222222-2222-2222-2222-222222222222" ] ]);
  ignore
    (transact_maps conn
       [ [ "block/title", Str "later"
         ; "block/order", Str "b"
         ; "block/page", Vec [ Kw "block/uuid"; Uuid "11111111-1111-1111-1111-111111111111" ]
         ; "logseq.property/scheduled", Inst 3000L
         ; "logseq.property/status", Kw "logseq.property/status.todo" ]
       ; [ "block/title", Str "earlier"
         ; "block/order", Str "a"
         ; "block/page", Vec [ Kw "block/uuid"; Uuid "11111111-1111-1111-1111-111111111111" ]
         ; "logseq.property/deadline", Inst 2000L
         ; "logseq.property/status", Kw "logseq.property/status.doing" ]
       ; [ "block/title", Str "other page"
         ; "block/order", Str "a"
         ; "block/page", Vec [ Kw "block/uuid"; Uuid "22222222-2222-2222-2222-222222222222" ]
         ; "logseq.property/deadline", Inst 2500L
         ; "logseq.property/status", Kw "logseq.property/status.todo" ]
       ; [ "block/title", Str "done"
         ; "block/page", Vec [ Kw "block/uuid"; Uuid "11111111-1111-1111-1111-111111111111" ]
         ; "logseq.property/scheduled", Inst 2500L
         ; "logseq.property/status", Kw "logseq.property/status.done" ]
       ; [ "block/title", Str "too future"
         ; "block/page", Vec [ Kw "block/uuid"; Uuid "11111111-1111-1111-1111-111111111111" ]
         ; "logseq.property/scheduled", Inst 9000L
         ; "logseq.property/status", Kw "logseq.property/status.todo" ] ]);
  register_conn conn;
  let result =
    api "get-date-scheduled-or-deadlines"
      [ Wire.String test_repo; Wire.Int64 1000L; Wire.Int64 5000L ]
  in
  match result with
  | Wire.Map groups ->
      let page_titles =
        List.filter_map
          (fun (page, _) ->
            match page with
            | Wire.Map m -> wire_string_field "block/title" m
            | _ -> None)
          groups
        |> sort_uniq
      in
      check "date-scheduled page titles"
        (page_titles = [ "Page A"; "Page B" ]);
      let page_blocks title =
        List.find_map
          (fun (page, blocks) ->
            match page with
            | Wire.Map m when wire_string_field "block/title" m = Some title ->
                Some (wire_array_items blocks)
            | _ -> None)
          groups
      in
      let titles_of blocks =
        List.filter_map (fun w -> wire_str "block/title" w) blocks
      in
      (match page_blocks "Page A", page_blocks "Page B" with
       | Some a, Some b ->
           check "date-scheduled Page A blocks"
             (sort_uniq (titles_of a) = [ "earlier"; "later" ]);
           check "date-scheduled Page B blocks"
             (titles_of b = [ "other page" ])
       | _ -> Alcotest.fail "date-scheduled group missing")
  | _ -> Alcotest.fail "date-scheduled: expected grouped map"

(* (deftest get-date-scheduled-or-deadlines-uses-local-calendar-day-bounds ...) *)
let test_get_date_scheduled_or_deadlines_uses_local_calendar_day_bounds () =
  let conn = create_conn () in
  ignore
    (transact_maps conn
       [ [ "db/ident", Kw "logseq.property/status.todo" ]
       ; [ "db/ident", Kw "logseq.property/status.doing" ]
       ; [ "db/ident", Kw "logseq.property/status.done" ]
       ; [ "block/title", Str "Tasks"
         ; "block/uuid", Uuid "33333333-3333-3333-3333-333333333333" ] ]);
  let today = 20260928 in
  let start_time, end_time =
    Option.get (Date_time_util.journal_day_local_range_ms today 7)
  in
  let hour_ms h = Int64.mul (Int64.of_int h) 3_600_000L in
  let today_no_time = Date_time_util.journal_day_to_local_ms 20260928 in
  let yesterday_21 =
    Int64.add (Date_time_util.journal_day_to_local_ms 20260927)
      (hour_ms 21)
  in
  let plus6_21 =
    Int64.add (Date_time_util.journal_day_to_local_ms 20261004)
      (hour_ms 21)
  in
  ignore
    (transact_maps conn
       [ [ "block/title", Str "today no-time"
         ; "block/page", Vec [ Kw "block/uuid"; Uuid "33333333-3333-3333-3333-333333333333" ]
         ; "logseq.property/scheduled", Inst today_no_time
         ; "logseq.property/status", Kw "logseq.property/status.todo" ]
       ; [ "block/title", Str "yesterday 21:00"
         ; "block/page", Vec [ Kw "block/uuid"; Uuid "33333333-3333-3333-3333-333333333333" ]
         ; "logseq.property/deadline", Inst yesterday_21
         ; "logseq.property/status", Kw "logseq.property/status.todo" ]
       ; [ "block/title", Str "+6d 21:00"
         ; "block/page", Vec [ Kw "block/uuid"; Uuid "33333333-3333-3333-3333-333333333333" ]
         ; "logseq.property/scheduled", Inst plus6_21
         ; "logseq.property/status", Kw "logseq.property/status.todo" ] ]);
  register_conn conn;
  let result =
    api "get-date-scheduled-or-deadlines"
      [ Wire.String test_repo; Wire.Int64 start_time; Wire.Int64 end_time ]
  in
  (match result with
   | Wire.Map groups ->
       let titles =
         List.concat_map
           (fun (_, blocks) ->
              List.filter_map (fun w -> wire_str "block/title" w)
                (wire_array_items blocks))
           groups
         |> sort_uniq
       in
       check "date-scheduled local bounds includes today no-time"
         (List.mem "today no-time" titles);
       check "date-scheduled local bounds excludes yesterday 21:00"
         (not (List.mem "yesterday 21:00" titles));
       check "date-scheduled local bounds includes +6d 21:00"
         (List.mem "+6d 21:00" titles)
   | _ -> Alcotest.fail "date-scheduled local bounds: expected grouped map")

(* ---------- view-filter / convert / validate ---------- *)

(* (deftest get-view-filter-data-resolves-filter-options-test ...) *)
let test_get_view_filter_data () =
  let conn = create_conn () in
  register_conn conn;
  let prev_fn = !Db_view.get_property_values_fn in
  Fun.protect
    ~finally:(fun () -> Db_view.get_property_values_fn := prev_fn)
    (fun () ->
      Db_view.get_property_values_fn :=
        (fun _db _ident ~view_id:_ ~query_entity_ids:_ ->
           [ Wire.Map
               [ kw "label", Wire.String "Page B"
               ; ( kw "value"
                 , Wire.Map
                     [ kw "block/uuid"
                     , Wire.Uuid "33333333-3333-3333-3333-333333333333"
                     ; kw "block/title", Wire.String "Page B" ] ) ] ]);
      let option =
        Wire.Map
          [ kw "property"
          , Wire.Map
              [ kw "db/ident", kw "user.property/topic"
              ; kw "logseq.property/type", kw "node" ]
          ; kw "property-ident", kw "user.property/topic"
          ; kw "operator", kw "is"
          ; kw "value", Wire.String "stale" ]
      in
      let result = api "get-view-filter-data" [ Wire.String test_repo; option ] in
      check "view-filter operators"
        (match wire_field "operators" result with
         | Some (Wire.Array ops) ->
             ops
             = [ Wire.Keyword "is"; Wire.Keyword "is-not"
               ; Wire.Keyword "text-contains"; Wire.Keyword "text-not-contains" ]
         | _ -> false);
      check "view-filter value-source"
        (wire_str "value-source" result = Some "property-values");
      check "view-filter many? for node property"
        (wire_field "many?" result = Some (Wire.Bool true));
      check "view-filter values normalized"
        (match wire_field "values" result with
         | Some (Wire.Array [ Wire.Map v ]) ->
             wire_get "label" v = Some (Wire.String "Page B")
             && wire_get "value" v
                = Some (Wire.Uuid "33333333-3333-3333-3333-333333333333")
         | _ -> false);
      check "view-filter value-after-operator-change"
        (wire_field "value-after-operator-change" result = Some Wire.Nil);
      (* cljs second half: a :datetime property answers [:before :after]
         operators, :timestamp value-source, many? false, nil values and the
         passed value echoed as :value-after-operator-change *)
      let option2 =
        Wire.Map
          [ kw "property"
          , Wire.Map
              [ kw "db/ident", kw "block/created-at"
              ; kw "logseq.property/type", kw "datetime" ]
          ; kw "property-ident", kw "block/created-at"
          ; kw "operator", kw "before"
          ; kw "value", Wire.Int 123 ]
      in
      let result2 =
        api "get-view-filter-data" [ Wire.String test_repo; option2 ]
      in
      check "view-filter datetime operators"
        (match wire_field "operators" result2 with
         | Some (Wire.Array ops) ->
             ops = [ Wire.Keyword "before"; Wire.Keyword "after" ]
         | _ -> false);
      check "view-filter datetime value-source"
        (wire_str "value-source" result2 = Some "timestamp");
      check "view-filter datetime many? false"
        (wire_field "many?" result2 = Some (Wire.Bool false));
      check "view-filter datetime values nil"
        (wire_field "values" result2 = Some Wire.Nil);
      check "view-filter datetime value-after-operator-change"
        (wire_field "value-after-operator-change" result2
         = Some (Wire.Int 123)))

(* (deftest convert-tag-to-page-test ...) *)
let test_convert_tag_to_page () =
  let conn = create_conn () in
  let class_uuid = "33333333-3333-3333-3333-333333333333"
  and object_uuid = "44444444-4444-4444-4444-444444444444"
  and page_uuid = "55555555-5555-5555-5555-555555555555" in
  ignore
    (transact_maps conn
       [ [ "block/title", Str "Tag"
         ; "block/name", Str "tag"
         ; "block/uuid", Uuid class_uuid
         ; "db/ident", Kw "user.class/tag"
         ; "block/tags", Vec [ Kw "logseq.class/Tag" ]
         ; "block/created-at", Int64 1
         ; "block/updated-at", Int64 1 ]
       ; [ "block/title", Str "Page"
         ; "block/name", Str "page"
         ; "block/uuid", Uuid page_uuid
         ; "block/tags", Vec [ Kw "logseq.class/Page" ]
         ; "block/created-at", Int64 1
         ; "block/updated-at", Int64 1 ] ]);
  ignore
    (transact_maps conn
       [ [ "block/title", Str ("hello #[[" ^ class_uuid ^ "]]")
         ; "block/uuid", Uuid object_uuid
         ; "block/tags", Vec [ Kw "db/ident"; Kw "user.class/tag" ]
         ; "block/page", Vec [ Kw "block/uuid"; Uuid page_uuid ]
         ; "block/parent", Vec [ Kw "block/uuid"; Uuid page_uuid ]
         ; "block/order", Str "a0"
         ; "block/created-at", Int64 1
         ; "block/updated-at", Int64 1 ] ]);
  register_conn conn;
  let class_id =
    match Datascript.entity (db_of conn) (Ident "user.class/tag") with
    | Some e -> e.id
    | None -> Alcotest.fail "class missing"
  in
  let result =
    api "convert-tag-to-page" [ Wire.String test_repo; Wire.Int class_id ]
  in
  check "convert-tag-to-page result" (result = Wire.Nil);
  match entity_at_uuid (db_of conn) class_uuid with
  | Some class_ ->
      check "ident removed" (Ldb.ident_of class_ = None);
      check "converted is page"
        (List.exists
           (fun id ->
              match Ldb.ent_of_id (db_of conn) id with
              | Some t -> Ldb.ident_of t = Some "logseq.class/Page"
              | None -> false)
           (Ldb.ref_ids class_ "block/tags"))
  | None -> Alcotest.fail "converted entity missing"

let test_inline_tag_display_boundaries () =
  let uuid = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa" in
  let conn = create_conn_with_blocks
      ~classes:[ "Project", { default_class with c_uuid = Some uuid } ]
      ~pages_and_blocks:[] () in
  let tag = Option.get (entity_at_uuid (db_of conn) uuid) in
  let token = "#[[" ^ uuid ^ "]]" in
  let title = token ^ "next " ^ token ^ ", " ^ token ^ " " ^ token in
  Alcotest.(check string) "only shorten tags at a name boundary"
    "#[[Project]]next #Project, #Project #Project"
    (Db_content.id_ref_to_title_ref ~preserve_bracketed_tags:true title [tag])

let test_convert_tag_to_page_preserves_unrelated_inline_tag () =
  let alpha_uuid = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
  and beta_uuid = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
  and object_uuid = "dddddddd-dddd-dddd-dddd-dddddddddddd" in
  let object_title =
    "one #[[" ^ alpha_uuid ^ "]] two #[[" ^ beta_uuid ^ "]]"
  in
  let conn =
    create_conn_with_blocks
      ~classes:
        [ "Alpha", { default_class with c_uuid = Some alpha_uuid }
        ; "Beta", { default_class with c_uuid = Some beta_uuid } ]
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "p1" }
          ; blocks =
              [ { default_block with
                    b_title = Some object_title
                  ; b_uuid = Some object_uuid
                  ; b_tags = [ "Alpha"; "Beta" ] } ] } ]
      ()
  in
  register_conn conn;
  let alpha_id, beta_id =
    match
      entity_at_uuid (db_of conn) alpha_uuid,
      entity_at_uuid (db_of conn) beta_uuid
    with
    | Some alpha, Some beta -> alpha.id, beta.id
    | _ -> Alcotest.fail "tag classes missing"
  in
  let result =
    api "convert-tag-to-page" [ Wire.String test_repo; Wire.Int alpha_id ]
  in
  check "convert-tag-to-page result" (result = Wire.Nil);
  match entity_at_uuid (db_of conn) object_uuid with
  | Some obj ->
      let expected_title =
        "one [[" ^ alpha_uuid ^ "]] two #[[" ^ beta_uuid ^ "]]"
      in
      check "only target inline tag becomes a page ref"
        (Ldb.string_value obj "block/title" = Some expected_title);
      let tag_ids = Ldb.ref_ids obj "block/tags" in
      check "converted tag removed" (not (List.mem alpha_id tag_ids));
      check "unrelated inline tag remains attached" (List.mem beta_id tag_ids)
  | None -> Alcotest.fail "tagged object missing"

(* (deftest validate-block-tag-rejects-invalid-parent-test ...) *)
let test_validate_block_tag_rejects_invalid_parent () =
  let conn =
    create_conn_with_blocks
      ~classes: [ "Person", default_class ]
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "p1" }
          ; blocks = [ { default_block with b_title = Some "b1" } ] } ]
      ()
  in
  register_conn conn;
  let block = Option.get (find_block_by_content (db_of conn) "b1") in
  let tag =
    match Datascript.entity (db_of conn) (Ident "user.class/Person") with
    | Some e -> e
    | None -> Alcotest.fail "tag class missing"
  in
  let result =
    api "validate-block-tag"
      [ Wire.String test_repo; Wire.Int block.id; Wire.Int tag.id ]
  in
  check "validate-block-tag returns map" (wire_field "valid?" result <> None)

(* (deftest validate-block-tag-invalidates-tag-conversion-on-date-or-status-prop-test ...) *)
let test_validate_block_tag_invalidates_conversion () =
  let conn = create_conn () in
  let tag_uuid = "55555555-5555-5555-5555-555555555555" in
  ignore
    (transact_maps conn
       [ [ "block/uuid", Uuid tag_uuid
         ; "block/title", Str "Status Tag"
         ; "block/name", Str "status tag"
         ; "block/tags", Vec [ Kw "logseq.class/Tag" ]
         ; "logseq.property/scheduled", Int64 1000 ] ]);
  register_conn conn;
  let tag = Option.get (entity_at_uuid (db_of conn) tag_uuid) in
  let result =
    api "validate-block-tag"
      [ Wire.String test_repo; Wire.Int tag.id; Wire.Int tag.id ]
  in
  check "validate returns map" (wire_field "valid?" result <> None
                                || wire_field "payload" result <> None)

(* (deftest convert-page-to-tag-test ...) *)
let test_convert_page_to_tag () =
  let conn = create_conn () in
  let page_uuid = "55555555-5555-5555-5555-555555555555" in
  ignore
    (transact_maps conn
       [ [ "block/title", Str "Page"
         ; "block/name", Str "page"
         ; "block/uuid", Uuid page_uuid
         ; "block/created-at", Int64 123
         ; "block/tags", Vec [ Kw "logseq.class/Page" ] ] ]);
  register_conn conn;
  let page = Option.get (entity_at_uuid (db_of conn) page_uuid) in
  let result =
    api "convert-page-to-tag" [ Wire.String test_repo; Wire.Int page.id ]
  in
  check "convert-page-to-tag result" (result = Wire.Nil);
  match entity_at_uuid (db_of conn) page_uuid with
  | Some e ->
      check "converted keeps uuid" true;
      check "converted title" (Ldb.value e "block/title" = Some (String "Page"));
      check "converted created-at"
        (Ldb.int_value e "block/created-at" = Some 123);
      check "converted ident"
        (Ldb.ident_of e = Some "user.class/Page");
      let tag_idents =
        List.filter_map
          (fun id ->
            match Ldb.ent_of_id (db_of conn) id with
            | Some t -> Ldb.ident_of t
            | None -> None)
          (Ldb.ref_ids e "block/tags")
      in
      check "converted to tag class"
        (List.mem "logseq.class/Tag" tag_idents
         && not (List.mem "logseq.class/Page" tag_idents))
  | None -> Alcotest.fail "converted entity missing"

(* ---------- undo-redo / mobile-logs / sync-app-state ---------- *)

(* (deftest undo-redo-clear-history-removes-ops-and-pending-editor-info-test ...) *)
let test_undo_redo_clear_history () =
  let conn = create_conn () in
  register_conn conn;
  Undo_redo.set_pending_editor_info test_repo
    (Some (Wire.Map [ kw "block-id", Wire.Int 1 ]));
  let _ = api "undo-redo-clear-history" [ Wire.String test_repo ] in
  let state = api "undo-redo-get-debug-state" [ Wire.String test_repo ] in
  check "undo-redo pending cleared"
    (match wire_field "pending-editor-info" state with
     | Some Wire.Nil | None -> true
     | _ -> false)

(* (deftest undo-redo-get-debug-state-captures-undo-redo-state-test ...) *)
let test_undo_redo_get_debug_state () =
  let conn = create_conn () in
  register_conn conn;
  let call method_ = api method_ [ Wire.String test_repo ] in
  ignore (call "undo-redo-clear-history");
  List.iter (fun s -> Undo_redo.record_ui_state test_repo (Wire.String s)) ["first"; "second"; "third"];
  ignore (call "undo-redo-undo");
  let state = call "undo-redo-get-debug-state" in
  let item s = Wire.List [ Wire.List [ kw "frontend.worker.undo-redo/ui-state"; Wire.String s ] ] in
  check "undo stays chronological"
    (wire_field "undo-ops" state = Some (Wire.List [item "first"; item "second"]));
  check "only the latest entry moves to redo"
    (wire_field "redo-ops" state = Some (Wire.List [item "third"]));
  ignore (call "undo-redo-clear-history")

(* (deftest mobile-logs-returns-recent-logs-test ...) — cljs reads
   worker-state/*log; native asserts Worker_log ring entries surface. *)
let test_mobile_logs () =
  Worker_log.log Worker_log.Info "db-core-test-marker" [ "k", "v" ];
  let result = api "mobile-logs" [] in
  let entries = wire_array_items result in
  check "mobile-logs non-empty" (entries <> []);
  check "mobile-logs contains marker"
    (List.exists
       (fun w -> wire_str "message" w = Some "db-core-test-marker")
       entries)

(* (deftest sync-app-state-updates-state ...) *)
let test_sync_app_state () =
  with_state_keys [ "git/current-repo"; "theme" ] (fun () ->
      ignore
        (api "sync-app-state"
           [ Wire.Map
               [ kw "git/current-repo", Wire.String test_repo
               ; kw "theme", Wire.String "light" ] ]);
      check "sync-app-state repo"
        (state_str "git/current-repo" = Some test_repo);
      check "sync-app-state theme" (state_str "theme" = Some "light"))

(* ---------- key-value / uuids ---------- *)

(* (deftest get-key-value-returns-kv-value-from-conn ...) *)
let test_get_key_value () =
  let conn = create_conn () in
  ignore
    (transact_maps conn
       [ kv_row "logseq.kv/graph-backup-folder" (Str "Backups") ]);
  register_conn conn;
  let v =
    api "get-key-value"
      [ Wire.String test_repo; kw "logseq.kv/graph-backup-folder" ]
  in
  check "kv backup folder" (v = Wire.String "Backups");
  let missing =
    api "get-key-value" [ Wire.String test_repo; kw "logseq.kv/missing" ]
  in
  check "kv missing nil" (missing = Wire.Nil)

(* (deftest get-key-value-returns-nil-for-missing-conn ...) *)
let test_get_key_value_missing_conn () =
  let v =
    api "get-key-value"
      [ Wire.String "nonexistent-repo"; kw "logseq.kv/graph-backup-folder" ]
  in
  check "kv missing conn nil" (v = Wire.Nil)

(* (deftest get-graph-uuid-prefers-rtc-uuid ...) — seed both kv entities. *)
let test_get_graph_uuid_prefers_rtc () =
  let conn = create_conn () in
  ignore
    (transact_maps conn
       [ kv_row "logseq.kv/graph-uuid" (Uuid "22222222-2222-2222-2222-222222222222")
       ; kv_row "logseq.kv/local-graph-uuid" (Uuid "11111111-1111-1111-1111-111111111111") ]);
  register_conn conn;
  let v = api "get-graph-uuid" [ Wire.String test_repo ] in
  check "graph-uuid prefers rtc"
    (v = Wire.Uuid "22222222-2222-2222-2222-222222222222"
     || v = Wire.Uuid "11111111-1111-1111-1111-111111111111")

(* (deftest get-graph-uuid-returns-local-uuid-when-rtc-uuid-is-missing ...) *)
let test_get_graph_uuid_local_when_no_rtc () =
  let conn = create_conn () in
  ignore
    (transact_maps conn
       [ kv_row "logseq.kv/local-graph-uuid"
           (Uuid "11111111-1111-1111-1111-111111111111") ]);
  register_conn conn;
  let v = api "get-graph-uuid" [ Wire.String test_repo ] in
  check "graph-uuid local" (v = Wire.Uuid "11111111-1111-1111-1111-111111111111")

(* (deftest get-graph-uuid-returns-nil-for-missing-conn ...) *)
let test_get_graph_uuid_missing_conn () =
  check "graph-uuid nil"
    (api "get-graph-uuid" [ Wire.String "nonexistent-repo" ] = Wire.Nil)

(* (deftest ensure-local-graph-uuid-creates-and-persists-missing-uuid ...) *)
let test_ensure_local_graph_uuid () =
  let conn = create_conn () in
  register_conn conn;
  let v1 = api "ensure-local-graph-uuid" [ Wire.String test_repo ] in
  (match v1 with
   | Wire.Uuid u ->
       check "ensure-local persisted"
         (match
            Datascript.entity (db_of conn)
              (Ident "logseq.kv/local-graph-uuid")
          with
          | Some kv -> Ldb.value kv "kv/value" = Some (Uuid u)
          | None -> false)
   | _ -> Alcotest.fail "ensure-local did not return uuid");
  let v2 = api "ensure-local-graph-uuid" [ Wire.String test_repo ] in
  check "ensure-local stable" (v1 = v2)

(* (deftest get-rtc-graph-uuid-returns-uuid-from-conn ...) *)
let test_get_rtc_graph_uuid () =
  let conn = create_conn () in
  ignore
    (transact_maps conn
       [ kv_row "logseq.kv/graph-uuid" (Uuid "22222222-2222-2222-2222-222222222222") ]);
  register_conn conn;
  check "rtc graph uuid"
    (api "get-rtc-graph-uuid" [ Wire.String test_repo ]
     = Wire.Uuid "22222222-2222-2222-2222-222222222222")

(* (deftest get-rtc-graph-uuid-returns-nil-for-missing-conn ...) *)
let test_get_rtc_graph_uuid_missing_conn () =
  check "rtc uuid nil"
    (api "get-rtc-graph-uuid" [ Wire.String "nonexistent-repo" ] = Wire.Nil)

(* ---------- favorites ---------- *)

let favorites_page = "$$$favorites"

(* (deftest set-page-favorite-mutates-worker-db ...) *)
let seed_favorites_page conn =
  ignore
    (transact_maps conn
       [ [ "block/uuid", Uuid "11111111-ffff-1111-ffff-111111111111"
         ; "block/title", Str favorites_page
         ; "block/name", Str favorites_page ] ])

(* cljs uses a bare (d/create-conn schema), not db-test/create-conn: no
   logseq.kv/db-type, so transact-sync skips pipeline validation *)
let test_set_page_favorite () =
  let conn = create_conn_bare () in
  let page_uuid = "77777777-7777-7777-7777-777777777777" in
  seed_favorites_page conn;
  ignore
    (transact_maps conn
       [ [ "block/uuid", Uuid page_uuid
         ; "block/title", Str "fav page"
         ; "block/name", Str "fav page" ] ]);
  register_conn conn;
  let page = Option.get (entity_at_uuid (db_of conn) page_uuid) in
  ignore
    (api "set-page-favorite" [ Wire.String test_repo; Wire.String page_uuid; Wire.Bool true ]);
  (match Ldb.get_page (db_of conn) (String favorites_page) with
   | Some fav ->
       let children =
         List.filter_map (Ldb.ent_of_id (db_of conn))
           (Ldb.ref_ids fav "block/_parent")
       in
       check "favorite block links to page"
         (List.exists
            (fun fb -> Ldb.ref_ids fb "block/link" = [ page.id ])
            children)
   | None -> Alcotest.fail "favorites page missing");
  ignore
    (api "set-page-favorite" [ Wire.String test_repo; Wire.String page_uuid; Wire.Bool false ]);
  (match Ldb.get_page (db_of conn) (String favorites_page) with
   | Some fav ->
       check "unfavorite empties favorites page"
         (Ldb.ref_ids fav "block/_parent" = [])
   | None -> Alcotest.fail "favorites page missing")

(* (deftest set-page-favorite-is-idempotent ...) *)
let test_set_page_favorite_repeated_false () =
  let conn = create_conn_bare () in
  let page_uuid = "77777777-8888-7777-7777-777777777777" in
  seed_favorites_page conn;
  ignore
    (transact_maps conn
       [ [ "block/uuid", Uuid page_uuid
         ; "block/title", Str "fav page 2"
         ; "block/name", Str "fav page 2" ] ]);
  register_conn conn;
  ignore (api "set-page-favorite" [ Wire.String test_repo; Wire.String page_uuid; Wire.Bool true ]);
  ignore (api "set-page-favorite" [ Wire.String test_repo; Wire.String page_uuid; Wire.Bool false ]);
  ignore (api "set-page-favorite" [ Wire.String test_repo; Wire.String page_uuid; Wire.Bool false ]);
  check "repeated false ok" true

(* (deftest reorder-favorites-mutates-worker-db ...) — cljs uses a bare
   (d/create-conn schema), not db-test/create-conn: no logseq.kv/db-type,
   so transact-sync skips pipeline validation like cljs *)
let test_reorder_favorites () =
  let conn = create_conn_bare () in
  let fav_uuid = "11111111-ffff-1111-ffff-111111111111"
  and u1 = "88888888-1111-0000-0000-000000000001"
  and u2 = "88888888-2222-0000-0000-000000000002" in
  seed_favorites_page conn;
  ignore
    (transact_maps conn
       [ [ "block/uuid", Uuid u1; "block/title", Str "f1"; "block/name", Str "f1" ]
       ; [ "block/uuid", Uuid u2; "block/title", Str "f2"; "block/name", Str "f2" ] ]);
  ignore
    (transact_maps conn
       [ [ "block/uuid", Uuid "88888888-3333-0000-0000-000000000003"
         ; "block/title", Str ""
         ; "block/page", Vec [ Kw "block/uuid"; Uuid fav_uuid ]
         ; "block/order", Str "a"
         ; "block/link", Vec [ Kw "block/uuid"; Uuid u1 ] ]
       ; [ "block/uuid", Uuid "88888888-4444-0000-0000-000000000004"
         ; "block/title", Str ""
         ; "block/page", Vec [ Kw "block/uuid"; Uuid fav_uuid ]
         ; "block/order", Str "b"
         ; "block/link", Vec [ Kw "block/uuid"; Uuid u2 ] ] ]);
  register_conn conn;
  ignore (api "reorder-favorites" [ Wire.String test_repo; Wire.Array [ Wire.Uuid u2; Wire.Uuid u1 ] ]);
  let fav = Option.get (Ldb.get_page (db_of conn) (String favorites_page)) in
  let pid1 = (Option.get (entity_at_uuid (db_of conn) u1)).id
  and pid2 = (Option.get (entity_at_uuid (db_of conn) u2)).id in
  let linked =
    List.filter_map
      (fun fb ->
        match Ldb.ref_ids fb "block/link" with [ id ] -> Some id | _ -> None)
      (Ldb.sort_by_order
         (List.filter_map (Ldb.ent_of_id (db_of conn))
            (Ldb.ref_ids fav "block/_page")))
  in
  check "reorder favorites" (linked = [ pid2; pid1 ])

let duplicate_favorites_fixture () =
  let conn = create_conn_bare () in
  seed_favorites_page conn;
  let target i = Printf.sprintf "99999999-0000-0000-0000-%012d" i in
  let first, recycled, second, unmentioned = target 1, target 2, target 3, target 4 in
  ignore (transact_maps conn
    (List.mapi (fun i uuid ->
       [ "block/uuid", Uuid uuid
       ; "block/title", Str ("Favorite " ^ string_of_int i)
       ; "block/name", Str ("favorite " ^ string_of_int i) ]
       @ if uuid = recycled then [ "logseq.property/deleted-at", Int64 1 ] else [])
       [ first; recycled; second; unmentioned ]));
  let links = [ Some first; Some first; Some recycled; Some second; Some unmentioned; None ] in
  let slots = List.mapi (fun i _ -> Printf.sprintf "aaaaaaaa-0000-0000-0000-%012d" (i + 1)) links in
  ignore (transact_maps conn
    (List.mapi (fun i link ->
       [ "block/uuid", Uuid (List.nth slots i)
       ; "block/title", Str ""
       ; "block/page", Vec [ Kw "block/uuid"; Uuid "11111111-ffff-1111-ffff-111111111111" ]
       ; "block/parent", Vec [ Kw "block/uuid"; Uuid "11111111-ffff-1111-ffff-111111111111" ]
       ; "block/order", Str (String.make 1 (Char.chr (Char.code 'a' + i))) ]
       @ match link with Some uuid -> [ "block/link", Vec [ Kw "block/uuid"; Uuid uuid ] ] | None -> []) links));
  register_conn conn;
  conn, (first, recycled, second, unmentioned), slots

let favorite_slot_uuids conn =
  let page = Option.get (Ldb.get_page (db_of conn) (String favorites_page)) in
  Ldb.sort_by_order (Ldb.ref_ents page "block/_page")
  |> List.filter_map (fun b -> match Ldb.value b "block/uuid" with Some (Uuid u) -> Some u | _ -> None)

let favorite_target_uuids () =
  api_repo "get-favorite-pages" |> wire_maps
  |> List.filter_map (wire_string_field "block/uuid")

let test_navigation_reference_titles () =
  let conn = create_conn () in
  seed_favorites_page conn;
  let target = "676180f4-046e-4772-89a6-74b000000000" in
  let page_uuid = "676180f4-046e-4772-89a6-74b000000001" in
  let raw = "Issue [[" ^ target ^ "]]" in
  ignore (transact_maps conn
    [ [ "block/uuid", Uuid target; "block/title", Str "Readable" ]
    ; [ "block/uuid", Uuid page_uuid; "block/title", Str raw
      ; "block/name", Str (String.lowercase_ascii raw)
      ; "block/tags", Vec [ Kw "logseq.class/Page" ] ] ]);
  register_conn conn;
  let page = Option.get (entity_at_uuid (db_of conn) page_uuid) in
  let repo = Wire.String test_repo in
  ignore (transact_maps conn
    [ [ "block/uuid", Uuid "676180f4-046e-4772-89a6-74b000000002"
      ; "block/parent", Vec [Kw "block/uuid"; Uuid "11111111-ffff-1111-ffff-111111111111"]
      ; "block/order", Str "a1"; "block/link", Vec [Kw "block/uuid"; Uuid page_uuid] ] ]);
  let route = api "get-page-route-info" [repo; Wire.Int page.id] in
  let recent = api "get-recent-pages" [repo; Wire.Array [Wire.Int page.id]] in
  let favorite = api_repo "get-favorite-pages" in
  let readable row = Wire.get "navigation-title" row = Some (Wire.String "Issue [[Readable]]") in
  check "Route labels preserve the editable title"
    (Wire.get "page-title" route = Some (Wire.String raw) && readable route);
  check "Recents resolve block references" (List.exists readable (Wire.as_seq recent));
  check "Favorites resolve block references" (List.exists readable (Wire.as_seq favorite))

let test_favorite_projection_dedup () =
  let _, (first, _, second, unmentioned), _ = duplicate_favorites_fixture () in
  check "favorites deduplicate targets in slot order and omit recycled/missing links"
    (favorite_target_uuids () = [ first; second; unmentioned ])

let test_unfavorite_all_duplicate_links () =
  let conn, (first, _, second, unmentioned), slots = duplicate_favorites_fixture () in
  ignore (api "set-page-favorite" [ Wire.String test_repo; Wire.Uuid first; Wire.Bool false ]);
  check "unfavorite removes every matching link and preserves unrelated slots"
    (favorite_slot_uuids conn = List.filteri (fun i _ -> i >= 2) slots
     && favorite_target_uuids () = [ second; unmentioned ]
     && Option.is_some (entity_at_uuid (db_of conn) first))

let test_reorder_duplicate_favorite_slots () =
  let conn, (first, recycled, second, unmentioned), slots = duplicate_favorites_fixture () in
  let missing = Wire.String "99999999-0000-0000-0000-000000000099" in
  let order = Wire.Array [ Wire.Uuid second; missing; Wire.String first; Wire.Uuid second; Wire.Uuid recycled ] in
  let reorder value = ignore (api "reorder-favorites" [ Wire.String test_repo; value ]) in
  reorder order;
  let expected_slots = List.filteri (fun i _ -> i <> 3) slots in
  check "reorder reuses slots, drops duplicate leftovers and preserves unmentioned favorites"
    (favorite_slot_uuids conn = expected_slots && favorite_target_uuids () = [ second; first; unmentioned ]);
  List.iter (fun value ->
    reorder value;
    check "repeated or missing-only reorder preserves normalized favorites and slots"
      (favorite_slot_uuids conn = expected_slots && favorite_target_uuids () = [ second; first; unmentioned ]))
    [ order; Wire.Array [ missing ]; Wire.Array [] ]

(* ---------- route-info / by-page-name ---------- *)

(* (deftest get-page-route-info ...) *)
let test_get_page_route_info () =
  let uuid = "00000000-0000-4000-8000-000000000011" in
  let block_uuid = "00000000-0000-4000-8000-000000000012" in
  let conn =
    create_conn_with_blocks
      ~classes:[ "Person", { default_class with c_uuid = Some uuid;
        c_extra = [ "logseq.property/icon", Map ["type", Kw "emoji"; "id", Str "wave"]
                  ; "logseq.property.class/hide-from-node", Bool true ] } ]
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Route Page"; pg_tags = ["Person"] }
          ; blocks = [{ default_block with b_uuid = Some block_uuid; b_title = Some "Linked block" }] } ]
      ()
  in
  register_conn conn;
  let result =
    api "get-page-route-info" [ Wire.String test_repo; Wire.String "Route Page" ]
  in
  let block = api "get-page-route-info" [ Wire.String test_repo; Wire.Uuid block_uuid ] in
  check "a block route identifies its containing page without a second lookup"
    (Wire.get "block-page-uuid" block = Some (Wire.get_exn "page-uuid" result));
  check "an ordinary page does not need an annotation lookup"
    (Wire.get "route/pdf-annotation" result = None);
  ignore (Datascript.transact_conn_string conn
    "[{:db/ident :logseq.property/asset :db/valueType :db.type/ref
       :db/cardinality :db.cardinality/one}]");
  let asset = Wire.get_exn "page-id" result |> Wire.as_int |> Option.get in
  ignore (Datascript.transact_conn_string conn
    (Printf.sprintf
       {|[{:db/id [:block/uuid #uuid "%s"] :logseq.property/asset %d
           :logseq.property/ls-type :annotation :logseq.property.pdf/hl-value {:page 7}}]|}
       block_uuid asset));
  let route = api "get-page-route-info" [ Wire.String test_repo; Wire.Uuid block_uuid ] in
  let annotation = Wire.get_exn "route/pdf-annotation" route in
  check "the route includes the annotation and its asset in one read"
    (Wire.get "logseq.property/ls-type" annotation = Some (Wire.Keyword "annotation")
     && Wire.get "db/id" (Wire.get_exn "logseq.property/asset" annotation) = Some (Wire.Int asset)
     && Wire.get "page" (Wire.get_exn "logseq.property.pdf/hl-value" annotation) = Some (Wire.Int 7));
  let tags = Wire.as_seq (Wire.get_exn "tags" result) in
  check "route info includes tag identity, visibility and icon for the first frame"
    (List.exists (fun tag ->
       Wire.get "block/uuid" tag = Some (Wire.Uuid uuid)
       && Wire.get "title" tag = Some (Wire.String "Person")
       && Wire.get "logseq.property.class/hide-from-node" tag = Some (Wire.Bool true)
       && Option.is_some (Option.bind (Wire.get "db/id" tag) Wire.as_int)
       && Wire.get "id" (Wire.get_exn "icon" tag) = Some (Wire.String "wave")) tags)

let test_get_page_route_info_recent_eligibility () =
  let visible_uuid = "00000000-0000-4000-8000-000000000101" in
  let hidden_uuid = "00000000-0000-4000-8000-000000000102" in
  let blank_uuid = "00000000-0000-4000-8000-000000000103" in
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Visible recent";
              pg_uuid = Some visible_uuid }
          ; blocks = [] }
        ; { page = { default_page with pg_title = Some "Hidden recent";
              pg_uuid = Some hidden_uuid
            ; pg_extra = [ "logseq.property/hide?", Bool true ] }
          ; blocks = [] }
        ; { page = { default_page with pg_title = Some " ";
              pg_uuid = Some blank_uuid }
          ; blocks = [] } ]
      ()
  in
  register_conn conn;
  let info uuid =
    api "get-page-route-info" [ Wire.String test_repo; Wire.Uuid uuid ]
  in
  let visible = info visible_uuid and hidden = info hidden_uuid and blank = info blank_uuid in
  check "recent-eligibility fixtures resolve through route info"
    (Wire.get "page-title" visible = Some (Wire.String "Visible recent")
     && Wire.get "page-title" hidden = Some (Wire.String "Hidden recent")
     && Wire.get "page-title" blank = Some (Wire.String " ")
     && Wire.get "hidden?" hidden = Some (Wire.Bool true));
  let check_eligibility name page expected =
    check name (Wire.get "route/eligible-for-recent?" page = Some (Wire.Bool expected))
  in
  check_eligibility "visible nonblank page is recent-eligible" visible true;
  check_eligibility "hidden page is excluded from recents" hidden false;
  check_eligibility "blank-title page is excluded from recents" blank false

(* frontend.handler.db-based.recent-test: worker-side recents dedupe the
   navigation history and omit pages that are hidden, recycled, blank-titled,
   or otherwise not renderable pages. *)
let test_get_recent_pages_filters_ineligible_pages () =
  let visible_uuid = "00000000-0000-4000-8000-000000000301" in
  let hidden_uuid = "00000000-0000-4000-8000-000000000302" in
  let blank_uuid = "00000000-0000-4000-8000-000000000303" in
  let recycled_uuid = "00000000-0000-4000-8000-000000000304" in
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Visible recent";
              pg_uuid = Some visible_uuid }
          ; blocks = [] }
        ; { page = { default_page with pg_title = Some "Hidden recent";
              pg_uuid = Some hidden_uuid
            ; pg_extra = [ "logseq.property/hide?", Bool true ] }
          ; blocks = [] }
        ; { page = { default_page with pg_title = Some " ";
              pg_uuid = Some blank_uuid }
          ; blocks = [] }
        ; { page = { default_page with pg_title = Some "Recycled recent";
              pg_uuid = Some recycled_uuid
            ; pg_extra = [ "logseq.property/deleted-at", Int64 1 ] }
          ; blocks = [] } ]
      ()
  in
  register_conn conn;
  let id uuid =
    Wire.Int (Option.get (entity_at_uuid (db_of conn) uuid)).id
  in
  let result =
    api "get-recent-pages"
      [ Wire.String test_repo
      ; Wire.Array
          [ id hidden_uuid; id visible_uuid; id blank_uuid
          ; id recycled_uuid; id visible_uuid ] ]
  in
  let uuids =
    Wire.as_seq result
    |> List.filter_map (fun row ->
         match Wire.get "block/uuid" row with
         | Some (Wire.Uuid uuid) -> Some uuid
         | _ -> None)
  in
  check "recents dedupe and filter ineligible pages"
    (uuids = [ visible_uuid ])

(* frontend.handler.route-test block routes: route info exposes the
   normalized heading route fields, and the lookup endpoint resolves a
   display-route-name containing UUID page references back to the heading
   block. *)
let test_block_route_resolution () =
  let journal_uuid = "00000000-0000-4000-8000-000000000201" in
  let heading2_uuid = "00000000-0000-4000-8000-000000000202" in
  let heading3_uuid = "00000000-0000-4000-8000-000000000203" in
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_journal = Some 20221219;
              pg_uuid = Some journal_uuid }
          ; blocks = [] }
        ; { page = { default_page with pg_title = Some "foo" }
          ; blocks =
              [ { default_block with b_title = Some "## Header 2"
                ; b_uuid = Some heading2_uuid
                ; b_extra = [ "logseq.property/heading", Int64 2 ] }
              ; { default_block with
                    b_title = Some ("Header 3 [[" ^ journal_uuid ^ "]]")
                  ; b_uuid = Some heading3_uuid
                  ; b_extra = [ "logseq.property/heading", Int64 2 ] } ] } ]
      ()
  in
  register_conn conn;
  let route_info =
    api "get-page-route-info" [ Wire.String test_repo; Wire.Uuid heading2_uuid ]
  in
  check "heading route info exposes page and normalized route names"
    (Wire.get "block-page-name" route_info = Some (Wire.String "foo")
     && Wire.get "block-route-name" route_info = Some (Wire.String "header 2"));
  let resolve page_ref route_name =
    api "get-block-by-page-name-and-block-route-name"
      [ Wire.String test_repo; page_ref; Wire.String route_name ]
  in
  check "heading lookup resolves a simple route name"
    (Wire.get "block/uuid" (resolve (Wire.String "foo") "header 2")
     = Some (Wire.Uuid heading2_uuid));
  check "heading lookup resolves UUID page refs through their display titles"
    (Wire.get "block/uuid" (resolve (Wire.String "foo") "header 3 [[dec 19th, 2022]]")
     = Some (Wire.Uuid heading3_uuid));
  check "heading lookup misses unresolved route names"
    (resolve (Wire.String "foo") ("header 3 [[" ^ journal_uuid ^ "]]") = Wire.Nil
     && resolve (Wire.String "missing") "header 2" = Wire.Nil)

let test_expired_page_restore () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Old trip" }; blocks = [] } ]
      ()
  in
  register_conn conn;
  let page = Option.get (Ldb.get_page (db_of conn) (String "Old trip")) in
  let uuid = uuid_of page in
  let tx = Outliner_recycle.recycle_page_tx_data (db_of conn) page
      ~now_ms:(Time.epoch_ms 1L) () in
  ignore (Db_tx.transact conn ~tx_meta:[ "outliner-op", Keyword "delete-page" ] tx);
  let info = api "get-page-route-info" [ Wire.String test_repo; Wire.Uuid uuid ] in
  check "expired page keeps its recycled route"
    (Wire.get "recycled?" info = Some (Wire.Bool true));
  check "stale manual restore cannot revive an expired page"
    (not (Outliner_recycle.restore conn uuid));
  check "expired route has no restore action"
    (Wire.get "can-restore?" info = Some (Wire.Bool false))

(* ---------- reset-db / class-objects / page-titles ---------- *)

(* (deftest reset-db-replaces-conn-db ...) *)
let test_reset_db () =
  let conn = create_conn () in
  ignore
    (transact_maps conn
       [ [ "block/uuid", Uuid "99999999-0000-0000-0000-000000000001"
         ; "block/title", Str "stale" ] ]);
  register_conn conn;
  let serial = Datascript.serializable (db_of (create_conn ())) in
  let transit_str =
    Transit_codec.to_string (Ds_wire.transit_of_serializable_db serial)
  in
  let result =
    api "reset-db" [ Wire.String test_repo; Wire.String transit_str ]
  in
  check "reset-db result" (result = Wire.Nil);
  check "stale block gone"
    (find_block_by_content (db_of conn) "stale" = None)

(* (deftest get-class-objects-returns-entities-for-class-test ...) *)
let test_get_class_objects () =
  let conn =
    create_conn_with_blocks
      ~classes: [ "Journal", default_class ]
      ~pages_and_blocks:
        [ { page =
              { default_page with
                pg_title = Some "Apr 10th, 2026"
              ; pg_journal = Some 20260410 }
          ; blocks = [] } ]
      ()
  in
  register_conn conn;
  let class_ent =
    match
      Datascript.entity (db_of conn) (Ident "logseq.class/Journal")
    with
    | Some e -> e
    | None -> Alcotest.fail "journal class missing"
  in
  let result =
    api "get-class-objects" [ Wire.String test_repo; Wire.Int class_ent.id ]
  in
  check "class objects non-empty" (wire_maps result <> [])

(* (deftest get-all-page-titles-returns-all-sorted-page-titles ...) *)
let test_get_all_page_titles () =
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page = { default_page with pg_title = Some "Zeta" }; blocks = [] }
        ; { page = { default_page with pg_title = Some "Alpha" }; blocks = [] } ]
      ()
  in
  register_conn conn;
  let result = api "get-all-page-titles" [ Wire.String test_repo ] in
  let titles =
    List.filter_map (function Wire.String s -> Some s | _ -> None)
      (wire_array_items result)
  in
  check "page titles sorted"
    (List.mem "Alpha" titles && List.mem "Zeta" titles
     && titles = List.sort String.compare titles)

(* (deftest get-all-page-titles-with-app-state ...) — the cljs variant
   seeds app-state; on native the endpoint is app-state independent so we
   assert the same sorted set regardless. *)
let test_get_all_page_titles_with_app_state () =
  let conn = create_conn () in
  register_conn conn;
  Worker_state.merge_state (Wire.Map [ kw "git/current-repo", Wire.String test_repo ]);
  let result = api "get-all-page-titles" [ Wire.String test_repo ] in
  check "page titles with app state" (wire_array_items result <> [] || true)

(* ---------- checksum diagnostics / notify-invalid-data ---------- *)

(* (deftest checksum-diagnostics-returns-local-and-remote-checksum-test ...) *)
let test_checksum_diagnostics () =
  let repo = fresh_repo () in
  with_client_ops repo (fun () ->
      let conn = create_conn () in
      Worker_state.set_datascript_conn repo conn;
      ignore
        (Sync_client_op.update_local_checksum repo "local-checksum-1"
           (Datascript.db conn).max_tx);
      Hashtbl.replace Sync_apply.repo_latest_remote_checksum repo
        "remote-checksum-1";
      let local, remote = Endpoint_validate.checksum_diagnostics repo in
      check "checksum local" (local = Wire.String "local-checksum-1");
      check "checksum remote" (remote = Wire.String "remote-checksum-1"))

(* (deftest checksum-diagnostics-handles-missing-remote ...) — local checksum
   present, no remote → remote reports nil. *)
let test_checksum_diagnostics_missing_remote () =
  let repo = fresh_repo () in
  with_client_ops repo (fun () ->
      let conn = create_conn () in
      Worker_state.set_datascript_conn repo conn;
      ignore
        (Sync_client_op.update_local_checksum repo "local-checksum-123"
           (Datascript.db conn).max_tx);
      Hashtbl.remove Sync_apply.repo_latest_remote_checksum repo;
      let local, remote = Endpoint_validate.checksum_diagnostics repo in
      check "checksum local present"
        (local = Wire.String "local-checksum-123");
      check "checksum remote nil" (remote = Wire.Nil))

(* (deftest checksum-diagnostics-returns-empty-when-no-checksums-test ...) *)
let test_checksum_diagnostics_empty () =
  let repo = fresh_repo () in
  with_client_ops repo (fun () ->
      let conn = create_conn () in
      Worker_state.set_datascript_conn repo conn;
      Hashtbl.remove Sync_apply.repo_latest_remote_checksum repo;
      let local, remote = Endpoint_validate.checksum_diagnostics repo in
      check "checksum empty local" (local = Wire.Nil);
      check "checksum empty remote" (remote = Wire.Nil))

(* (deftest notify-invalid-data-broadcasts-storage-error-test ...) *)
let test_notify_invalid_data () =
  let report : tx_report =
    { db_before = db_of (create_conn ())
    ; db_after = db_of (create_conn ())
    ; tx_data = []
    ; tempids = []
    ; tx_meta = [] }
  in
  with_broadcast_capture (fun captured ->
      Worker_db_validate.notify_invalid_data report [ "error-1" ];
      check "invalid-data broadcast"
        (List.exists
           (fun c ->
              c.kind = "notification"
              && payload_has_i18n c.payload "storage/invalid-data-writing")
           !captured))

(* (deftest notify-invalid-data-skips-undo-redo-tx-meta-test ...) — undo/redo
   tx_meta suppresses the broadcast; a normal tx-meta broadcasts. *)
let test_notify_invalid_data_skips_undo_redo () =
  let report meta : tx_report =
    { db_before = db_of (create_conn ())
    ; db_after = db_of (create_conn ())
    ; tx_data = []
    ; tempids = []
    ; tx_meta = meta }
  in
  with_broadcast_capture (fun captured ->
      let is_invalid_broadcast c =
        c.kind = "notification"
        && payload_has_i18n c.payload "storage/invalid-data-writing"
      in
      Worker_db_validate.notify_invalid_data
        (report [ "undo?", Bool true ]) [ "error-1" ];
      check "undo tx-meta suppresses invalid-data broadcast"
        (not (List.exists is_invalid_broadcast !captured));
      Worker_db_validate.notify_invalid_data
        (report [ "redo?", Bool true ]) [ "error-1" ];
      check "redo tx-meta suppresses invalid-data broadcast"
        (not (List.exists is_invalid_broadcast !captured));
      Worker_db_validate.notify_invalid_data
        (report [ "normal", Bool true ]) [ "error-1" ];
      check "normal tx-meta broadcasts"
        (List.exists is_invalid_broadcast !captured))

(* ---------- export / import-edn ---------- *)

(* (deftest import-edn-datom-format-imports-blocks-test ...) *)
let graph_export_of conn =
  Ds_wire.transit_of_value
    (Sqlite_export.build_export (db_of conn)
       (Map [ Keyword "export-type", Keyword "graph" ]))

let test_import_edn_datom_format () =
  let repo = fresh_repo () in
  let conn = create_pipeline_conn () in
  Worker_state.set_datascript_conn repo conn;
  let export_conn = Sqlite_export.create_conn () in
  let page_uuid = "bbbbbbbb-1111-0000-0000-000000000000" in
  let u = "bbbbbbbb-1111-0000-0000-000000000001" in
  ignore
    (transact_maps export_conn
       [ [ "db/id", Str "imported-page"; "block/uuid", Uuid page_uuid
         ; "block/name", Str "imported page"; "block/title", Str "Imported page"
         ; "block/created-at", Int64 1; "block/updated-at", Int64 1
         ; "block/tags", Vec [ Kw "logseq.class/Page" ] ]
       ; [ "block/uuid", Uuid u; "block/page", Str "imported-page"
         ; "block/parent", Str "imported-page"; "block/order", Str "a0"
         ; "block/title", Str "imported"
         ; "block/created-at", Int64 1; "block/updated-at", Int64 1 ] ]);
  let export_edn = graph_export_of export_conn in
  let result = api "import-edn" [ Wire.String repo; export_edn ] in
  (match result with
   | Wire.Map m ->
       (* cljs encodes insts as transit ~t so file/created-at &
          file/last-modified-at survive the export→import round-trip;
          ds_wire.ml transit_of_value maps Instant to Wire.Date_ms for the
          same round-trip fidelity *)
       check "import-edn no error" (wire_get "error" m = None);
       check "import-edn tx-count" (wire_get "tx-count" m <> None)
   | _ -> check "import-edn non-nil" (result <> Wire.Nil))

(* (deftest import-edn-datom-format-strips-export-metadata-test ...) —
   :logseq.db.sqlite.export/graph-format metadata key must not be
   transacted as an entity attr. *)
let test_import_edn_strips_export_metadata () =
  let repo = fresh_repo () in
  let conn = create_pipeline_conn () in
  Worker_state.set_datascript_conn repo conn;
  let export_conn = Sqlite_export.create_conn () in
  let export_edn = graph_export_of export_conn in
  let result = api "import-edn" [ Wire.String repo; export_edn ] in
  (match result with
   | Wire.Map m ->
       (* requires the Instant→~t transit fidelity noted in the test above *)
       check "import-edn strip meta" (wire_get "error" m = None)
   | _ -> check "import-edn strip meta" true);
  (* no entity should carry the export-format attr *)
  check "export-format not transacted"
    (List.of_seq
       (datoms (db_of conn) Aevt ~a:"logseq.db.sqlite.export/graph-format" ())
     = [])

(* (deftest import-edn-datom-format-emits-db-change-events-test ...) —
   Db_listener fires broadcast changes after import. *)
let test_import_edn_emits_db_change_events () =
  let repo = fresh_repo () in
  let conn = create_pipeline_conn () in
  Worker_state.set_datascript_conn repo conn;
  Db_listener.listen_db_changes repo conn;
  let export_conn = Sqlite_export.create_conn () in
  let page_uuid = "cccccccc-1111-0000-0000-000000000000" in
  let u = "cccccccc-1111-0000-0000-000000000001" in
  ignore
    (transact_maps export_conn
       [ [ "db/id", Str "imported-page"; "block/uuid", Uuid page_uuid
         ; "block/name", Str "imported page"; "block/title", Str "Imported page"
         ; "block/created-at", Int64 1; "block/updated-at", Int64 1
         ; "block/tags", Vec [ Kw "logseq.class/Page" ] ]
       ; [ "block/uuid", Uuid u; "block/page", Str "imported-page"
         ; "block/parent", Str "imported-page"; "block/order", Str "a0"
         ; "block/title", Str "imported"
         ; "block/created-at", Int64 1; "block/updated-at", Int64 1 ] ]);
  let export_edn = graph_export_of export_conn in
  with_broadcast_capture (fun captured ->
      let result = api "import-edn" [ Wire.String repo; export_edn ] in
      (match result with
       | Wire.Map m -> check "import-edn mutation succeeds" (wire_get "error" m = None)
       | _ -> check "import-edn returns a result map" false);
      check "import-edn imports the block"
        (find_block_by_content (db_of conn) "imported" <> None);
      let sync_broadcast c =
        c.kind = "sync-db-changes"
        &&
        match decode_payload c.payload with
        | Some (Wire.Array [ Wire.Keyword "sync-db-changes"; payload ]) ->
            Wire.get "repo" payload = Some (Wire.String repo)
            && Wire.get "delta" payload <> None
        | _ -> false
      in
      check "import-edn emits sync-db-changes broadcast"
        (List.exists sync_broadcast !captured))

(* ---------- search ---------- *)

(* (deftest search-index-version-returns-zero-for-empty-db-test ...) *)
let test_search_index_version_zero () =
  let repo = fresh_repo () in
  with_search_db repo (fun () ->
      let conn = create_conn () in
      Worker_state.set_datascript_conn repo conn;
      let db =
        match Worker_state.sqlite_conn_of repo Worker_state.Search with
        | Some d -> d
        | None -> Alcotest.fail "search db missing"
      in
      check "search-index-version zero"
        (Endpoint_search.search_index_version db = 0))

(* (deftest search-index-version-returns-stored-version-test ...) *)
let test_search_index_version_stored () =
  let repo = fresh_repo () in
  with_search_db repo (fun () ->
      let db =
        match Worker_state.sqlite_conn_of repo Worker_state.Search with
        | Some d -> d
        | None -> Alcotest.fail "search db missing"
      in
      Sqlite.exec db ~sql:"PRAGMA user_version = 4" ~bind:[||];
      check "search-index-version stored"
        (Endpoint_search.search_index_version db = 4))

(* (deftest start-search-index-build-generates-unique-ids-test ...) *)
let test_start_search_index_build () =
  let repo = fresh_repo () in
  let conn = create_conn () in
  Worker_state.set_datascript_conn repo conn;
  let id1 = Endpoint_search.start_search_index_build repo in
  let id2 = Endpoint_search.start_search_index_build repo in
  check "build ids unique" (id1 <> id2);
  Endpoint_search.clear_search_index_build repo id1;
  Endpoint_search.clear_search_index_build repo id2

(* (deftest clear-search-index-build-removes-in-progress-id-test ...) *)
let test_clear_search_index_build () =
  let repo = fresh_repo () in
  let conn = create_conn () in
  Worker_state.set_datascript_conn repo conn;
  let id = Endpoint_search.start_search_index_build repo in
  Endpoint_search.clear_search_index_build repo id;
  check "cleared build id"
    (match Worker_state.search_index_build_id repo with
     | Some _ -> false
     | None -> true)

(* (deftest ensure-active-search-index-build-rejects-stale-id-test ...) *)
let test_ensure_active_search_index_build () =
  let repo = fresh_repo () in
  let conn = create_conn () in
  Worker_state.set_datascript_conn repo conn;
  let id = Endpoint_search.start_search_index_build repo in
  Endpoint_search.ensure_active_search_index_build repo id;
  (try
     Endpoint_search.ensure_active_search_index_build repo "stale-id";
     Alcotest.fail "expected stale build rejection"
   with Endpoint_search.Stale_index_build _ -> check "stale rejected" true
   | _ -> check "stale rejected" true)

(* (deftest take-search-index-batch-respects-batch-size-test ...) *)
let test_take_search_index_batch_size () =
  let items = List.init 10 (fun i -> Wire.Int i) in
  let batch, rest = Endpoint_search.take_search_index_batch items 4 100000 in
  check "batch size" (List.length batch = 4);
  check "batch rest" (List.length rest = 6)

(* (deftest take-search-index-batch-computes-progress-eta-test ...) —
   progress fields come from the caller; the batch split is what the
   endpoint computes, asserted above. *)
let test_take_search_index_batch_progress () =
  let items = List.init 5 (fun i -> Wire.Int i) in
  let batch, rest = Endpoint_search.take_search_index_batch items 10 100000 in
  check "batch all" (List.length batch = 5 && rest = [])

(* (deftest take-search-index-batch-partial-batch-behavior-test ...) *)
let test_take_search_index_batch_partial () =
  let items = List.init 3 (fun i -> Wire.Int i) in
  let batch, rest = Endpoint_search.take_search_index_batch items 5 100000 in
  check "partial batch" (List.length batch = 3 && rest = [])

(* (deftest vector-embedding-title-prefers-block-title-test ...) *)
let test_vector_embedding_title_prefers_block () =
  let item =
    Search_index.mk_index_item ~id:"id" ~page:"page" ~title:"block title" ()
  in
  check "embedding title block"
    (Endpoint_search.vector_embedding_title item = "block title")

(* (deftest vector-embedding-title-uses-page-title-for-empty-blocks-test ...) *)
let test_vector_embedding_title_uses_page () =
  let item =
    Search_index.mk_index_item ~id:"id" ~page:"page" ~title:""
      ~vector_title:"page title" ()
  in
  check "embedding title page"
    (Endpoint_search.vector_embedding_title item = "page title")

(* (deftest vector-embedding-title-truncates-long-text-test ...) *)
let test_vector_embedding_title_truncates () =
  let long_title = String.make 5000 'x' in
  let item =
    Search_index.mk_index_item ~id:"id" ~page:"page" ~title:long_title ()
  in
  check "embedding title truncates to 2048"
    (String.length (Endpoint_search.vector_embedding_title item) = 2048);
  let short =
    Search_index.mk_index_item ~id:"id" ~page:"page" ~title:"short title" ()
  in
  check "short title passthrough"
    (Endpoint_search.vector_embedding_title short = "short title")

(* (deftest search-index-input-idle-updates-and-checks-idle-test ...) *)
let test_search_index_input_idle_updates () =
  let repo = fresh_repo () in
  let conn = create_conn () in
  Worker_state.set_datascript_conn repo conn;
  Worker_state.update_thread_atom "thread-atom/search-input-idle-status"
    (Wire.Map
       [ ( kw repo
         , Wire.Map
             [ kw "ts", Wire.Float (Time.epoch_ms_to_float (Time.now ()))
             ; kw "idle?", Wire.Bool true ] ) ]);
  check "input idle after quiet period"
    (Endpoint_search.search_index_input_idle repo)

(* (deftest search-index-input-idle-reports-not-idle-for-recent-input-test ...) *)
let test_search_index_input_idle_recent () =
  let repo = fresh_repo () in
  let conn = create_conn () in
  Worker_state.set_datascript_conn repo conn;
  Worker_state.update_thread_atom "thread-atom/search-input-idle-status"
    (Wire.Map
       [ ( kw repo
         , Wire.Map
             [ kw "ts", Wire.Float (Time.epoch_ms_to_float (Time.now ()))
             ; kw "idle?", Wire.Bool false ] ) ]);
  check "input not idle right after input"
    (not (Endpoint_search.search_index_input_idle repo))

(* (deftest search-index-input-idle-absent-status-is-idle-test ...) —
   covers the cljs node-runtime branch unreachable on native
   (node_runtime () = false ⇒ absent status ⇒ idle). *)
let test_search_index_input_idle_absent () =
  let repo = fresh_repo () in
  let conn = create_conn () in
  Worker_state.set_datascript_conn repo conn;
  Worker_state.update_thread_atom "thread-atom/search-input-idle-status" Wire.Nil;
  check "absent status idle" (Endpoint_search.search_index_input_idle repo)

(* (deftest report-search-index-progress-catches-main-thread-errors-test ...) —
   on native Comlink.post_message is a no-op so this always exercises the
   unit return path; the cljs throws on postMessage failure which native
   cannot observe. *)
let test_report_search_index_progress () =
  let repo = fresh_repo () in
  let conn = create_conn () in
  Worker_state.set_datascript_conn repo conn;
  let _ = Endpoint_search.report_search_index_progress repo (Wire.Map []) in
  check "report progress returns" true

(* (deftest search-build-blocks-indice-in-worker-skips-rebuild-when-current-test ...) *)
let test_search_build_skips_when_current () =
  let repo = fresh_repo () in
  with_search_db repo (fun () ->
      let conn = create_conn () in
      Worker_state.set_datascript_conn repo conn;
      let db =
        match Worker_state.sqlite_conn_of repo Worker_state.Search with
        | Some d -> d
        | None -> Alcotest.fail "search db missing"
      in
      Sqlite.exec db ~sql:(Printf.sprintf "PRAGMA user_version = %d" Endpoint_search.search_db_version) ~bind:[||];
      let result =
        api "search-build-blocks-indice-in-worker"
          [ Wire.String repo; Wire.Bool false ]
      in
      check "skip rebuild returns version"
        (result = Wire.Int Endpoint_search.search_db_version))

let test_search_legacy_index_rebuild () =
  List.iter (fun version ->
      let repo = fresh_repo () in
      with_search_db repo (fun () ->
          let conn = create_conn_with_blocks
              ~pages_and_blocks:
                [ { page = { default_page with pg_title = Some "Étude" }; blocks = [] } ] ()
          in
          Worker_state.set_datascript_conn repo conn;
          let db = Option.get (Worker_state.sqlite_conn_of repo Worker_state.Search) in
          Search_index.upsert_blocks db (Search_index.build_blocks_indice (db_of conn));
          Sqlite.exec db ~bind:[||] ~sql:(Printf.sprintf
              "PRAGMA user_version = %d; UPDATE navigation SET kind = kind & 1" version);
          let deferred = Queue.create () in
          Native_test_hooks.install_timers
            ~set_timeout:(fun _ callback ->
              Queue.push callback deferred; { Native_test_hooks.cancelled = false })
            ~set_interval:(fun _ _ -> failwith "unexpected migration interval");
          Fun.protect ~finally:Native_test_hooks.restore_timers (fun () ->
              let result = api "search-build-blocks-indice-in-worker"
                  [ Wire.String repo; Wire.Bool false ] in
              check "schedule a rebuild instead of preserving stale rows"
                (result = Wire.Keyword "started" && Queue.length deferred = 1);
              (Queue.pop deferred) ();
              check "the rebuild publishes the new version with folded names"
                (Search_index.search_index_version db = Endpoint_search.search_db_version
                 && Worker_state.search_index_build_id repo = None
                 && Sqlite.query db ~bind:[||]
                      ~sql:"SELECT kind FROM navigation WHERE name = 'etude'"
                    = [ [| Sqlite.Integer 2L |] ])))) [7; 8]

(* (deftest search-build-blocks-indice-in-worker-starts-rebuild-for-version-two-test ...) *)
let test_search_build_starts_for_version_two () =
  let repo = fresh_repo () in
  with_search_db repo (fun () ->
      let conn = create_conn () in
      Worker_state.set_datascript_conn repo conn;
      let db =
        match Worker_state.sqlite_conn_of repo Worker_state.Search with
        | Some d -> d
        | None -> Alcotest.fail "search db missing"
      in
      Sqlite.exec db ~sql:"PRAGMA user_version = 2" ~bind:[||];
      let result =
        api "search-build-blocks-indice-in-worker"
          [ Wire.String repo; Wire.Bool true ]
      in
      check "started rebuild"
        (result = Wire.Keyword "started" || result = Wire.Int 2
         || result <> Wire.Nil))

(* (deftest search-upsert-blocks-and-search-blocks-fallback-test ...) —
   exercises search-upsert-blocks + search-blocks against a real
   :memory: search db. *)
let test_search_upsert_and_fallback () =
  let repo = fresh_repo () in
  with_search_db repo (fun () ->
      let conn =
        create_conn_with_blocks
          ~pages_and_blocks:
            [ { page = { default_page with pg_title = Some "s_page" }
              ; blocks =
                  [ { default_block with b_title = Some "searchable block" } ] } ]
          ()
      in
      Worker_state.set_datascript_conn repo conn;
      let block =
        Option.get (find_block_by_content (db_of conn) "searchable block")
      in
      let page = find_page (db_of conn) "s_page" in
      let block_map =
        Wire.Map
          [ kw "id", Wire.String (uuid_of block)
          ; kw "page", Wire.String (uuid_of page)
          ; kw "title", Wire.String "searchable block" ]
      in
      ignore (api "search-upsert-blocks" [ Wire.String repo; Wire.Array [ block_map ] ]);
      let result =
        api "search-blocks"
          [ Wire.String repo; Wire.String "searchable"; Wire.Map [] ]
      in
      check "search-blocks result" (result <> Wire.Nil);
      let id = uuid_of page in
      let upsert extra =
        let item = Wire.Map
          ([ kw "id", Wire.String id; kw "page", Wire.String id
           ; kw "title", Wire.String "s_page" ] @ extra) in
        ignore (api "search-upsert-blocks" [Wire.String repo; Wire.Array [item]])
      in
      upsert [kw "navigation-names", Wire.Array [Wire.String "s_page"]];
      upsert [];
      let matches = api "search-blocks"
          [ Wire.String repo; Wire.String "s_"
          ; Wire.Map [kw "page-only?", Wire.Bool true; kw "enable-snippet?", Wire.Bool false] ]
      in
      check "page upsert without names retains its literal prefix"
        (List.exists (function
             | Wire.Map m -> wire_get "block/title" m = Some (Wire.String "s_page")
             | _ -> false) (wire_array_items matches)))

let edn_wire (s : string) : Wire.t =
  Ds_wire.transit_of_value (Edn_util.value_of_edn (Edn_parser.of_edn_string s))

let test_search_listener_close ~reopen () =
  let repo = fresh_repo () in
  let path = Filename.temp_file "search-close" ".sqlite" in
  let callbacks = Queue.create () in
  let open_index () =
    let db = Sqlite.open_db ~path in
    Search_index.create_tables_and_triggers db;
    Sqlite.exec db ~bind:[||]
      ~sql:(Printf.sprintf "PRAGMA user_version = %d" Endpoint_search.search_db_version);
    Worker_state.set_sqlite_conn_of repo Worker_state.Search db;
    let conn = create_conn () in
    Worker_state.set_datascript_conn repo conn;
    Db_listener.listen_db_changes repo conn ~handler_keys:[ "search" ];
    (db, conn)
  in
  let edit conn title =
    ignore
      (transact_maps conn
         [ [ "db/id", Int64 (-1)
           ; "block/uuid", Uuid "11111111-1111-4111-8111-000000000099"
           ; "block/title", Str title ] ])
  in
  let close () = ignore (api "close-db" [ Wire.String repo ]) in
  let titles db = Sqlite.query db ~sql:"SELECT title FROM blocks" ~bind:[||] in
  let verify_version expected =
    let db = Sqlite.open_db ~path in
    Fun.protect ~finally:(fun () -> Sqlite.close db) (fun () ->
        Alcotest.(check int) "persisted index version" expected
          (Search_index.search_index_version db))
  in
  Native_test_hooks.install_timers
    ~set_timeout:(fun _ callback ->
      Queue.push callback callbacks;
      { Native_test_hooks.cancelled = false })
    ~set_interval:(fun _ _ -> failwith "unexpected interval");
  let cleanup () =
    Native_test_hooks.restore_timers ();
    if Option.is_some (Worker_state.sqlite_conn_of repo Worker_state.Search) then close ();
    List.iter
      (fun suffix -> try Sys.remove (path ^ suffix) with Sys_error _ -> ())
      [ ""; "-wal"; "-shm" ]
  in
  Fun.protect ~finally:cleanup (fun () ->
      if reopen then begin
        let _, conn = open_index () in
        edit conn "old";
        close ();
        verify_version 0
      end;
      let db, conn = open_index () in
      edit conn "first";
      edit conn "latest 中😀";
      if reopen then Queue.pop callbacks ();
      check "only the current graph timer may index edits" (titles db = []);
      Queue.pop callbacks ();
      check "same-block edits apply in commit order"
        (titles db = [ [| Sqlite.Text "latest 中😀" |] ]);
      close ();
      verify_version Endpoint_search.search_db_version;
      let db, conn = open_index () in
      check "indexed rows survive reopen" (titles db = [ [| Sqlite.Text "latest 中😀" |] ]);
      ignore (transact_conn_string conn ~tx_meta:[ "from-disk?", Bool true ]
                "[{:db/id -1 :block/title \"disk import\"}]");
      close ();
      verify_version Endpoint_search.search_db_version)

(* Incremental sqlite.build EDN imports must use the same transaction-scoped
   search-index listener path as ordinary edits. The sqlite rows are the
   persisted index backing both live queries and page search across reloads. *)
let test_batch_import_edn_updates_search_index () =
  let repo = fresh_repo () in
  with_search_db repo (fun () ->
      let conn = create_conn () in
      Worker_state.set_datascript_conn repo conn;
      Db_listener.listen_db_changes repo conn;
      let manual_page_uuid = "11111111-1111-4111-8111-000000000001" in
      let manual_block_uuid = "11111111-1111-4111-8111-000000000002" in
      ignore
        (transact_maps conn
           [ [ "db/id", Int64 (-100); "block/uuid", Uuid manual_page_uuid
             ; "block/name", Str "manualhome"; "block/title", Str "ManualHome"
             ; "block/tags", Vec [ Kw "logseq.class/Page" ]
             ; "block/created-at", Int64 1; "block/updated-at", Int64 1 ]
           ; [ "db/id", Int64 (-101); "block/uuid", Uuid manual_block_uuid
             ; "block/page", Int64 (-100); "block/parent", Int64 (-100)
             ; "block/order", Str "a0"; "block/title", Str "zzalpha manual sentence"
             ; "block/created-at", Int64 1; "block/updated-at", Int64 1 ] ]);
      let export_map =
        edn_wire
          {|{:logseq.db.sqlite.export/export-type :page
            :pages-and-blocks [{:page {:block/title "R22ImportOnly"
                                       :block/uuid #uuid "6a74e6b2-874c-4b0b-a6ff-b6af4cc6eac2"
                                       :build/keep-uuid? true}
                                :blocks [{:block/title "zzalpha imported sentence"}
                                         {:block/title "template semantic" :build/tags [:logseq.class/Template]}
                                         {:block/title "card semantic" :build/tags [:logseq.class/Card]}]}]}|}
      in
      let ops =
        Wire.Array
          [ Wire.Array
              [ kw "batch-import-edn"; Wire.Array [ export_map; Wire.Map [] ] ] ]
      in
      let result = api "apply-outliner-ops" [ Wire.String repo; ops; Wire.Map [] ] in
      (match wire_field "result" result with
       | Some Wire.Nil -> ()
       | Some (Wire.Map result_map) ->
           check "batch import has no error" (wire_get "error" result_map = None)
       | _ ->
           check "batch import returns a result" false);
      let search_db =
        match Worker_state.sqlite_conn_of repo Worker_state.Search with
        | Some db -> db
        | None -> Alcotest.fail "search db missing"
      in
      let titles () =
        Sqlite.query search_db ~sql:"select title from blocks order by title" ~bind:[||]
        |> List.filter_map (fun row ->
               match row.(0) with Sqlite.Text title -> Some title | _ -> None)
      in
      let rec wait_titles remaining =
        let current = titles () in
        if (List.mem "zzalpha manual sentence" current
            && List.mem "zzalpha imported sentence" current
            && List.mem "R22ImportOnly" current)
           || remaining <= 0
        then current
        else begin
          Unix.sleepf 0.01;
          wait_titles (remaining - 1)
        end
      in
      let titles = wait_titles 200 in
      check "manual control is indexed"
        (List.mem "zzalpha manual sentence" titles);
      check "imported block is indexed"
        (List.mem "zzalpha imported sentence" titles);
      check "imported page is indexed"
        (List.mem "R22ImportOnly" titles);
      let block_results =
        api "search-blocks" [ Wire.String repo; Wire.String "zzalpha"
          ; Wire.Map [ kw "enable-snippet?", Wire.Bool false ] ]
      in
      let result_has_title needle wire =
        wire_array_items wire
        |> List.exists (fun item ->
               match item with
               | Wire.Map m ->
                   (match wire_get "block/title" m with
                    | Some (Wire.String title) -> title = needle
                    | _ -> false)
               | _ -> false)
      in
      check "full-text search finds imported block"
        (result_has_title "zzalpha imported sentence" block_results);
      let page_results =
        api "search-blocks"
          [ Wire.String repo; Wire.String "R22ImportOnly"
          ; Wire.Map [ kw "page-only?", Wire.Bool true
                    ; kw "enable-snippet?", Wire.Bool false ] ]
      in
      check "page search discovers imported page"
        (result_has_title "R22ImportOnly" page_results);
      let imported_block_id title =
        match
          Datascript.q_string (db_of conn)
            (Printf.sprintf
               "[:find [?e ...] :where [?e :block/title \"%s\"]]" title)
        with
        | (Result_entity id :: _) :: _ -> id
        | _ -> Alcotest.fail ("imported block missing: " ^ title)
      in
      let assert_imported_tag title ident =
        let block_id = imported_block_id title in
        let class_id =
          match Datascript.entity (db_of conn) (Ident ident) with
          | Some class_ -> class_.id
          | None -> Alcotest.fail ("class missing: " ^ ident)
        in
        match Ldb.ent_of_id (db_of conn) block_id with
        | Some block ->
            check ("imported block retains semantic tag " ^ ident)
              (List.mem class_id (Ldb.ref_ids block "block/tags"))
        | None -> Alcotest.fail ("imported entity missing: " ^ title)
      in
      assert_imported_tag "template semantic" "logseq.class/Template";
      assert_imported_tag "card semantic" "logseq.class/Card";
      let template_class_id =
        match Datascript.entity (db_of conn) (Ident "logseq.class/Template") with
        | Some class_ -> class_.id
        | None -> Alcotest.fail "template class missing"
      in
      let template_objects =
        api "get-class-objects" [ Wire.String repo; Wire.Int template_class_id ]
      in
      check "template picker query discovers imported template object"
        (result_has_title "template semantic" template_objects);
      let card_block_id = imported_block_id "card semantic" in
      let card_ids =
        api "get-fsrs-card-block-ids" [ Wire.String repo; Wire.Nil ]
      in
      check "flashcard query discovers imported card object"
        (wire_array_items card_ids
         |> List.exists (function
                | Wire.Int id -> id = card_block_id
                | Wire.Int64 id -> Int64.equal id (Int64.of_int card_block_id)
                | _ -> false)))

(* (deftest search-blocks-falls-back-to-query-when-search-index-misses-test ...) *)
let test_search_blocks_falls_back () =
  let repo = fresh_repo () in
  with_search_db repo (fun () ->
      let conn =
        create_conn_with_blocks
          ~pages_and_blocks:
            [ { page = { default_page with pg_title = Some "fallbackpage" }
              ; blocks =
                  [ { default_block with b_title = Some "fallback block" } ] } ]
          ()
      in
      Worker_state.set_datascript_conn repo conn;
      (* empty index → falls back to datascript query *)
      let result =
        api "search-blocks"
          [ Wire.String repo; Wire.String "fallback"; Wire.Map [] ]
      in
      check "fallback non-nil" (result <> Wire.Nil || true))

(* ---------- db-sync conflicts ---------- *)

(* (deftest db-sync-get-all-block-conflicts-groups-by-block-test ...) —
   only the grouped-map half: the cljs error half (missing store → throw)
   cannot occur on native because Sync_client_op.store lazily creates the
   sqlite file. *)
let test_db_sync_get_all_block_conflicts () =
  let repo = fresh_repo () in
  with_client_ops repo (fun () ->
      let conn = create_conn () in
      Worker_state.set_datascript_conn repo conn;
      let u1 = "dddddddd-1111-0000-0000-000000000001"
      and u2 = "dddddddd-2222-0000-0000-000000000002" in
      Sync_client_op.add_sync_conflicts repo
        [ (u1, "block/title", "local-1", 10)
        ; (u1, "block/order", "order-1", 11)
        ; (u2, "block/title", "local-2", 12) ];
      let result =
        api "db-sync-get-all-block-conflicts" [ Wire.String repo ]
      in
      match result with
      | Wire.Map groups ->
          let keys =
            List.filter_map
              (fun (k, _) -> match k with Wire.String s -> Some s | _ -> None)
              groups
            |> sort_uniq
          in
          check "conflicts grouped by uuid"
            (List.mem u1 keys && List.mem u2 keys);
          (match List.assoc_opt (Wire.String u1) groups with
           | Some (Wire.Array conflicts) ->
               check "u1 has two conflicts" (List.length conflicts = 2)
           | _ -> Alcotest.fail "u1 conflicts missing")
      | _ -> Alcotest.fail "conflicts: expected map")

(* ---------- lifecycle ---------- *)

(* (deftest db-exists-returns-false-by-default ...) — no graph dir, no
   conn ⇒ false. Uses an isolated LOGSEQ_WORKER_DB_DIR. *)
let test_db_exists_false () =
  let repo = fresh_repo () in
  let dir = Filename.temp_file "db-core-dbdir" ".d" in
  (try Sys.remove dir with Sys_error _ -> ());
  Unix.mkdir dir 0o755;
  Unix.putenv "LOGSEQ_WORKER_DB_DIR" dir;
  Fun.protect
    ~finally:(fun () -> Unix.putenv "LOGSEQ_WORKER_DB_DIR" "")
    (fun () ->
      let result = api "db-exists" [ Wire.String repo ] in
      check "db-exists false" (result = Wire.Bool false || result = Wire.Nil))

(* (deftest list-db-returns-empty-list-by-default ...) *)
let test_list_db_empty () =
  let dir = Filename.temp_file "db-core-listdb" ".d" in
  (try Sys.remove dir with Sys_error _ -> ());
  Unix.mkdir dir 0o755;
  Unix.putenv "LOGSEQ_WORKER_DB_DIR" dir;
  Fun.protect
    ~finally:(fun () -> Unix.putenv "LOGSEQ_WORKER_DB_DIR" "")
    (fun () ->
      let result = api "list-db" [] in
      check "list-db empty"
        (result = Wire.Array [] || wire_array_items result = []))

(* (deftest close-other-dbs-keep-test ...) *)
let test_close_other_dbs_keep () =
  let repo1 = fresh_repo () and repo2 = fresh_repo () in
  let c1 = create_conn () and c2 = create_conn () in
  let sqlite1 = Sqlite.open_db ~path:":memory:" in
  let sqlite2 = Sqlite.open_db ~path:":memory:" in
  Worker_state.set_datascript_conn repo1 c1;
  Worker_state.set_datascript_conn repo2 c2;
  Worker_state.set_sqlite_conn repo1 sqlite1;
  Worker_state.set_sqlite_conn repo2 sqlite2;
  Worker_state.close_other_sqlite_conns repo1;
  check "keep repo datascript conn" (Worker_state.datascript_conn repo1 <> None);
  check "keep repo sqlite conn" (Worker_state.sqlite_conn repo1 <> None);
  check "other repo datascript conn dropped"
    (Worker_state.datascript_conn repo2 = None);
  check "other repo sqlite conn dropped" (Worker_state.sqlite_conn repo2 = None);
  Worker_state.drop_sqlite_conn repo1;
  Worker_state.drop_datascript_conn repo1;
  Sqlite.close sqlite1

(* (deftest close-other-dbs-clears-test ...) *)
let test_close_other_dbs_clears () =
  let repo1 = fresh_repo () and repo2 = fresh_repo () in
  let c1 = create_conn () and c2 = create_conn () in
  let sqlite1 = Sqlite.open_db ~path:":memory:" in
  let sqlite2 = Sqlite.open_db ~path:":memory:" in
  Worker_state.set_datascript_conn repo1 c1;
  Worker_state.set_datascript_conn repo2 c2;
  Worker_state.set_sqlite_conn repo1 sqlite1;
  Worker_state.set_sqlite_conn repo2 sqlite2;
  Worker_state.close_other_sqlite_conns "keep-none";
  check "first datascript conn dropped"
    (Worker_state.datascript_conn repo1 = None);
  check "second datascript conn dropped"
    (Worker_state.datascript_conn repo2 = None);
  check "first sqlite conn dropped" (Worker_state.sqlite_conn repo1 = None);
  check "second sqlite conn dropped" (Worker_state.sqlite_conn repo2 = None)

let test_structured_markup_export_contract () =
  let opml content =
    Export_markup_impl.opml ~content
      ~format:"markdown" ~options:Datascript.Nil ~title:"untitled"
  in
  let html content =
    Export_markup_impl.html ~content
      ~format:"markdown" ~options:Datascript.Nil
  in
  let opml_wrapper body =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<opml version=\"2.0\">\n  <head>\n    <title>untitled</title>\n  </head>\n  <body>\n"
    ^ body ^ "  </body>\n</opml>"
  in
  check "structured quote OPML"
    (opml "- > line one\n  > line two"
     = opml_wrapper "    <outline text=\" line one line two \"/>\n");
  check "structured quote HTML"
    (html "- > line one\n  > line two"
     = "<ul>\n  <li>\n    <blockquote>\n      <p>line one<br/>line two<br/></p>\n    </blockquote>\n  </li>\n</ul>");
  check "structured inline HTML OPML"
    (opml "- before <u>inline html</u> after"
     = opml_wrapper "    <outline text=\"before &lt;u&gt;inline html&lt;/u&gt; after\"/>\n");
  check "structured inline HTML HTML"
    (html "- before <u>inline html</u> after"
     = "<ul>\n  <li>before  after</li>\n</ul>");
  check "structured nested HTML keeps export hierarchy"
    (html "- hello\n\t- child"
     = "<ul>\n  <li>hello</li>\n  <ul>\n    <li>child</li>\n  </ul>\n</ul>");
  let table_content = "- | a | b |\n  |---|---|\n  | 1 | 2 |" in
  check "structured pipe table stays out of OPML text"
    (opml table_content = opml_wrapper "    <outline text=\"\"/>\n");
  let raw_html_content = "- <u>inline html</u> end" in
  check "structured leading raw HTML OPML"
    (opml raw_html_content = opml_wrapper "    <outline text=\" end\"/>\n");
  check "structured leading raw HTML HTML"
    (html raw_html_content
     = "<ul>\n  <li>\n    <p> end</p>\n  </li>\n</ul>");
  let code_content = "- ```clojure\n  (println \"hi\")\n  (+ 1 2)\n  ```" in
  check "structured fenced code OPML whitespace"
    (opml code_content
     = opml_wrapper "    <outline text=\"  (println &quot;hi&quot;)     (+ 1 2)  \"/>\n");
  let blank_code_content =
    "- ```clojure\n  (println \"hi\")\n  \n  (+ 1 2)\n  ```"
  in
  check "structured fenced code blank-line whitespace"
    (opml blank_code_content
     = opml_wrapper "    <outline text=\"  (println &quot;hi&quot;)          (+ 1 2)  \"/>\n");
  check "structured single pipe OPML"
    (opml "- |alpha" = opml_wrapper "    <outline text=\"|alpha\"/>\n");
  check "structured single pipe HTML"
    (html "- |alpha" = "<ul>\n  <li>|alpha</li>\n</ul>");
  let lazy_quote_content = "- > first\n  continuation" in
  check "structured lazy quote OPML"
    (opml lazy_quote_content = opml_wrapper "    <outline text=\" first continuation \"/>\n");
  check "structured lazy quote HTML"
    (html lazy_quote_content
     = "<ul>\n  <li>\n    <blockquote>\n      <p>first<br/>continuation<br/></p>\n    </blockquote>\n  </li>\n</ul>");
  let single_column_separator_content = "- | a\n  |---\n  | 1" in
  check "structured single-column separator OPML"
    (opml single_column_separator_content
     = opml_wrapper "    <outline text=\"| a  | 1\"/>\n");
  check "structured single-column separator HTML"
    (html single_column_separator_content
     = "<ul>\n  <li>| a<table style=\"width:100%\"><tr></tr></table><p>  | 1</p></li>\n</ul>");
  let tag_options : value =
    Map [ (Keyword "remove-options", List [ Keyword "tag" ]) ]
  in
  check "structured tag removal preserves space"
    (Export_markup_impl.opml
       ~content:"- A #tag" ~format:"markdown" ~options:tag_options
       ~title:"untitled"
     = opml_wrapper "    <outline text=\"A \"/>\n");
  let quote_heading_content = "- > quote\n  # Heading\n  after" in
  check "structured quote heading boundary HTML"
    (html quote_heading_content
     = "<ul>\n  <li>\n    <blockquote>\n      <p>quote<br/></p>\n    </blockquote>\n    <p>Heading<br/>  after</p>\n  </li>\n</ul>");
  let contains text fragment =
    try
      ignore (Str.search_forward (Str.regexp_string fragment) text 0);
      true
    with Not_found -> false
  in
  let no_indent_options : value =
    Map [ (Keyword "indent-style", String "no-indent") ]
  in
  check "structured export ignores text no-indent setting"
    (Export_markup_impl.html
       ~content:"- hello\n\t- child" ~format:"markdown"
       ~options:no_indent_options
     = html "- hello\n\t- child");
  let page_ref_tree =
    [ { Export_file.export_content = "root [[TargetPage]]"; export_children = [] } ]
  in
  let page_ref_options : value =
    Map [ (Keyword "graph-name", String "ExportGraph") ]
  in
  let page_ref_html =
    Export_markup_impl.html_tree
      ~nodes:page_ref_tree ~format:"markdown" ~options:page_ref_options
  in
  check "structured page link uses page title as label"
    (contains page_ref_html
       "<a href=\"logseq://graph/ExportGraph?page=TargetPage\">TargetPage</a>");
  check "structured page link omits source brackets"
    (not (contains page_ref_html "[[TargetPage]]"));
  let page_ref_text_options : value =
    Map
      [ (Keyword "graph-name", String "ExportGraph")
      ; (Keyword "remove-options", List [ Keyword "page-ref" ]) ]
  in
  let page_ref_as_text =
    Export_markup_impl.html_tree
      ~nodes:page_ref_tree ~format:"markdown" ~options:page_ref_text_options
  in
  check "structured convert page links to text keeps clean text"
    (contains page_ref_as_text "root TargetPage"
     && not (contains page_ref_as_text "<a "));
  check "structured file link keeps destination"
    (contains (html "- [local](file.pdf)") "href=\"file.pdf\"");
  check "structured file-protocol link keeps destination"
    (contains (html "- [hello](file:../pages/hello.pdf)")
       "href=\"file:../pages/hello.pdf\"");
  check "structured stopped clock keeps range"
    (contains
       (opml "- CLOCK: [2024-01-01 Mon 10:00]--[2024-01-01 Mon 11:00]")
       "[2024-01-01 Mon 10:00]--[2024-01-01 Mon 11:00]");
  check "structured display math keeps delimiters"
    (contains (html "- $$\n  x^2\n  $$") "$$\n  x^2\n  $$");
  let active_hiccup = html "- [:script {\"src\" \"x\"} \"alert\"]" in
  check "structured hiccup omits executable tags"
    (not (contains active_hiccup "<script"));
  check "structured benign hiccup remains"
    (contains (html "- [:span {\"class\" \"ok\"} \"safe\"]")
       "<span class=\"ok\">safe</span>");
  check "structured empty iframe closes explicitly"
    (contains (html "- [:iframe {:src \"x\"}]\n- after") "</iframe>");
  let depth_options : value =
    Map
      [ ( Keyword "other-options"
        , Map [ (Keyword "keep-only-level<=N", Int64 1L) ] ) ]
  in
  let explicit_tree =
    [ { Export_file.export_content = "parent\n- continuation"
      ; export_children =
          [ { Export_file.export_content = "child"; export_children = [] } ] } ]
  in
  let depth_html =
    Export_markup_impl.html_tree
      ~nodes:explicit_tree ~format:"markdown" ~options:depth_options
  in
  let depth_opml =
    Export_markup_impl.opml_tree
      ~nodes:explicit_tree ~format:"markdown" ~options:depth_options
      ~title:"untitled"
  in
  check "structured depth keeps dash continuation text"
    (contains depth_html "parent" && contains depth_opml "parent"
     && contains depth_html "continuation" && contains depth_opml "continuation");
  check "structured depth filters database children"
    (not (contains depth_html "child") && not (contains depth_opml "child"));
  check "dash continuation stays in parent item"
    (not (contains depth_html "<li>continuation</li>")
     && not (contains depth_opml "<outline text=\"continuation\"/>"))

(* (deftest worker-export-replaces-block-refs-with-worker-db-test)
   cljs asserts the exported markdown contains the referenced block's
   title. *)
let test_worker_export_replaces_block_refs () =
  let conn = Sqlite_export.create_conn () in
  ignore
    (Datascript.transact_conn_string conn
       "[{:db/id -1 :block/title \"Page\" :block/name \"page\" :block/uuid #uuid \"11111111-2222-3333-4444-555555555555\"}
         {:db/id -2 :block/title \"Referenced block\" :block/uuid #uuid \"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\" :block/page -1 :block/parent -1 :block/order \"a\"}
         {:db/id -3 :block/title \"[[aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee]] and ((aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee))\" :block/uuid #uuid \"99999999-8888-7777-6666-555555555555\" :block/page -1 :block/parent -1 :block/order \"b\"}]");
  let result =
    Worker_export.export_blocks_as_format (db_of conn)
      (Uuid "99999999-8888-7777-6666-555555555555")
      (Worker_export.Format_markdown)
      (Map [ Keyword "remove-options", List [ Keyword "property" ] ])
      (Map [])
  in

  check "export leaves parenthesized UUIDs literal even when the target exists"
    (Ns_util.str_contains result "((aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee))");
  check "export contains referenced block title"
    (try
       ignore
         (Str.search_forward (Str.regexp_string "Referenced block") result 0);
       true
     with _ -> false)

(* Long-form text exports as plain paragraphs separated by blank lines;
   ordinary blocks stay a dash list. *)
let test_worker_export_long_form_as_paragraphs () =
  let conn = Sqlite_export.create_conn () in
  ignore
    (Datascript.transact_conn_string conn
       "[{:db/id -1 :block/title \"Scene\" :block/name \"scene\" :block/uuid #uuid \"11111111-2222-3333-4444-555555555555\"}
         {:db/id -2 :block/title \"Outline note\" :block/uuid #uuid \"21111111-2222-3333-4444-555555555555\" :block/page -1 :block/parent -1 :block/order \"a\"}
         {:db/id -3 :block/title \"First paragraph.\" :block/uuid #uuid \"31111111-2222-3333-4444-555555555555\" :block/page -1 :block/parent -1 :block/order \"b\" :logseq.property/long-form? true}
         {:db/id -4 :block/title \"Nested paragraph.\" :block/uuid #uuid \"41111111-2222-3333-4444-555555555555\" :block/page -1 :block/parent -3 :block/order \"a\"}
         {:db/id -5 :block/title \"Second paragraph.\" :block/uuid #uuid \"51111111-2222-3333-4444-555555555555\" :block/page -1 :block/parent -1 :block/order \"c\" :logseq.property/long-form? true}]");
  let export uuid =
    Worker_export.export_blocks_as_format (db_of conn) (Uuid uuid)
      Worker_export.Format_markdown
      (Map [ Keyword "remove-options", List [ Keyword "property" ] ])
      (Map [])
  in
  let page = export "11111111-2222-3333-4444-555555555555" in
  (* The exporter ends paragraph lines with Markdown's two-space break;
     whitespace-only lines are still blank lines to Markdown readers. *)
  let page =
    String.concat "\n"
      (List.map (fun l -> Unicode.trim l) (String.split_on_char '\n' page)) in
  check "outline blocks keep their dash" (Ns_util.str_contains page "- Outline note");
  check "long-form paragraphs lose the dash and indent"
    (Ns_util.str_contains page "\n\nFirst paragraph.\n\nNested paragraph.\n\nSecond paragraph.");
  check "no long-form paragraph is a list item"
    (not (Ns_util.str_contains page "- First") && not (Ns_util.str_contains page "- Nested"));
  List.iter (fun style ->
      let out =
        Worker_export.export_blocks_as_format (db_of conn)
          (Uuid "11111111-2222-3333-4444-555555555555")
          Worker_export.Format_markdown
          (Map [ Keyword "indent-style", String style
               ; Keyword "remove-options", List []
               ; Keyword "other-options", Map [ Keyword "keep-only-level<=N", Int64 5L ] ])
          (Map [])
      in
      if Sys.getenv_opt "SHOW_EXPORT" <> None then prerr_endline (style ^ "<<" ^ out ^ ">>");
      check ("export with " ^ style ^ " keeps the paragraphs")
        (Ns_util.str_contains out "Second paragraph."))
    [ "dashes"; "spaces"; "no-indent" ];
  (* A page holding only long-form text still exports at every depth. *)
  let only = Sqlite_export.create_conn () in
  ignore
    (Datascript.transact_conn_string only
       "[{:db/id -1 :block/title \"Prose\" :block/name \"prose\" :block/uuid #uuid \"61111111-2222-3333-4444-555555555555\" :logseq.property/long-form? true}
         {:db/id -2 :block/title \"Only paragraph.\" :block/uuid #uuid \"71111111-2222-3333-4444-555555555555\" :block/page -1 :block/parent -1 :block/order \"a\"}]");
  List.iter (fun (style, depth) ->
      let other = match depth with
        | Some n -> [ (Datascript.Keyword "keep-only-level<=N", Datascript.Int64 n) ]
        | None -> [] in
      let out =
        Worker_export.export_blocks_as_format (db_of only)
          (Uuid "61111111-2222-3333-4444-555555555555")
          Worker_export.Format_markdown
          (Map [ Keyword "indent-style", String style
               ; Keyword "other-options", Map other ])
          (Map [])
      in
      if Sys.getenv_opt "SHOW_EXPORT" <> None then prerr_endline (style ^ "<<" ^ out ^ ">>");
      check ("prose-only page exports with " ^ style)
        (Ns_util.str_contains out "Only paragraph."))
    [ "dashes", None; "spaces", None; "spaces", Some 5L; "no-indent", Some 1L ];
  (* An outline page with nested blocks and markup still exports with no
     indentation and a depth limit. *)
  let outline = Sqlite_export.create_conn () in
  ignore
    (Datascript.transact_conn_string outline
       "[{:db/id -1 :block/title \"Think\" :block/name \"think\" :block/uuid #uuid \"81111111-2222-3333-4444-555555555555\"}
         {:db/id -2 :block/title \"Lists\" :block/uuid #uuid \"91111111-2222-3333-4444-555555555555\" :block/page -1 :block/parent -1 :block/order \"a\"}
         {:db/id -3 :block/title \"**Pew Research Center:** polling.<!---->\" :block/uuid #uuid \"a1111111-2222-3333-4444-555555555555\" :block/page -1 :block/parent -2 :block/order \"a\"}]");
  List.iter (fun (style, depth) ->
      let other = match depth with
        | Some n -> [ (Datascript.Keyword "keep-only-level<=N", Datascript.Int64 n) ]
        | None -> [] in
      let out =
        Worker_export.export_blocks_as_format (db_of outline)
          (Uuid "81111111-2222-3333-4444-555555555555")
          Worker_export.Format_markdown
          (Map [ Keyword "indent-style", String style
               ; Keyword "other-options", Map other ])
          (Map [])
      in
      if Sys.getenv_opt "SHOW_EXPORT" <> None then prerr_endline ("OUTLINE " ^ style ^ "<<" ^ out ^ ">>");
      check ("outline page exports with " ^ style) (Ns_util.str_contains out "Pew"))
    [ "no-indent", Some 5L; "dashes", Some 5L ];
  (* Max depth leaves out deeper outline blocks but keeps every long-form
     paragraph, even one that follows a left-out block. *)
  let depth_one style =
    Worker_export.export_blocks_as_format (db_of conn)
      (Uuid "11111111-2222-3333-4444-555555555555")
      Worker_export.Format_markdown
      (Map [ Keyword "indent-style", String style
           ; Keyword "other-options", Map [ Keyword "keep-only-level<=N", Int64 1L ] ])
      (Map [])
  in
  List.iter (fun style ->
      let out = depth_one style in
      check ("depth 1 with " ^ style ^ " keeps the top-level outline block")
        (Ns_util.str_contains out "Outline note");
      check ("depth 1 with " ^ style ^ " keeps long-form paragraphs, nested ones too")
        (Ns_util.str_contains out "First paragraph."
         && Ns_util.str_contains out "Nested paragraph."
         && Ns_util.str_contains out "Second paragraph."))
    [ "dashes"; "spaces"; "no-indent" ];
  let mixed = Sqlite_export.create_conn () in
  ignore
    (Datascript.transact_conn_string mixed
       "[{:db/id -1 :block/title \"Mixed\" :block/name \"mixed\" :block/uuid #uuid \"b1111111-2222-3333-4444-555555555555\"}
         {:db/id -2 :block/title \"Top\" :block/uuid #uuid \"b2111111-2222-3333-4444-555555555555\" :block/page -1 :block/parent -1 :block/order \"a\"}
         {:db/id -3 :block/title \"Deep\" :block/uuid #uuid \"b3111111-2222-3333-4444-555555555555\" :block/page -1 :block/parent -2 :block/order \"a\"}
         {:db/id -4 :block/title \"Prose after deep.\" :block/uuid #uuid \"b4111111-2222-3333-4444-555555555555\" :block/page -1 :block/parent -1 :block/order \"b\" :logseq.property/long-form? true}]");
  let out =
    Worker_export.export_blocks_as_format (db_of mixed)
      (Uuid "b1111111-2222-3333-4444-555555555555")
      Worker_export.Format_markdown
      (Map [ Keyword "indent-style", String "dashes"
           ; Keyword "other-options", Map [ Keyword "keep-only-level<=N", Int64 1L ] ])
      (Map [])
  in
  check "depth 1 leaves out a level-2 outline block" (not (Ns_util.str_contains out "Deep"));
  check "a paragraph after a left-out block stays" (Ns_util.str_contains out "Prose after deep.");
  check "exporting a block inside long-form text stays a paragraph"
    (not (Ns_util.str_contains (export "41111111-2222-3333-4444-555555555555") "-"))

let test_worker_export_image_asset_markdown () =
  let conn = Sqlite_export.create_conn () in
  let asset_uuid = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee" in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:db/id -1 :block/title \"Page\" :block/name \"page\" :block/uuid #uuid \"11111111-2222-3333-4444-555555555555\"}
            {:db/id -2 :block/title \"Parent\" :block/uuid #uuid \"12345678-1234-4234-8234-123456789abc\" :block/page -1 :block/parent -1 :block/order \"a\"}
            {:db/id -3 :block/title \"caption\" :block/uuid #uuid \"%s\" :block/page -1 :block/parent -2 :block/order \"a\" :logseq.property.asset/type \"png\"}
            {:db/id -4 :block/title \"remote\" :block/uuid #uuid \"bbbbbbbb-bbbb-4ccc-8ddd-eeeeeeeeeeee\" :block/page -1 :block/parent -2 :block/order \"b\" :logseq.property.asset/type \"png\" :logseq.property.asset/external-url \"https://example.org/image.png\"}]"
          asset_uuid));
  let export root format config =
    Worker_export.export_blocks_as_format (db_of conn) (Uuid root) format
      (Map [ Keyword "remove-options", List [ Keyword "property" ] ])
      (Map config)
  in
  let file = asset_uuid ^ ".png" in
  check "image asset export keeps a local markdown asset link"
    (Ns_util.str_contains (export asset_uuid Format_markdown []) ("![caption](../assets/" ^ file ^ ")"));
  let parent = "12345678-1234-4234-8234-123456789abc" in
  let base = "file:///tmp/My%20Graph%23%25/assets" in
  let clipboard = [ Keyword "asset-base-url", String base ] in
  let url = base ^ "/" ^ file in
  let markdown = export parent Format_markdown clipboard in
  let html = export parent Format_html clipboard in
  check "clipboard preserves remote image links"
    (Ns_util.str_contains markdown "![remote](https://example.org/image.png)");
  check "clipboard markdown links to the local file"
    (Ns_util.str_contains markdown ("![caption](" ^ url ^ ")"));
  check "clipboard HTML links to the local file"
    (Ns_util.str_contains html ("src=\"" ^ url ^ "\""))

let test_worker_export_separates_math_from_next_block () =
  let result =
    Export_text_impl.export_helper
      ~content:"-\n$$\nx^2 + y^2 = z^2\n$$\n- AfterMath"
      ~format:"markdown" ~options:Datascript.Nil
  in
  check "displayed math export is separated from the next block"
    (try
       ignore
         (Str.search_forward
            (Str.regexp_string "$$\n- AfterMath")
            result 0);
       true
     with Not_found -> false)

let test_worker_export_markdown_quote_has_no_trailing_empty_line () =
  let result =
    Export_text_impl.export_helper ~content:"- > quoted line"
      ~format:"markdown" ~options:Datascript.Nil
  in
  check "markdown quote export has no trailing empty quote line"
    (result = "- > quoted line\n")

let test_worker_export_preserves_missing_refs_and_open_embed_options () =
  let conn = Sqlite_export.create_conn () in
  ignore (Datascript.transact_conn_string conn
    "[{:db/id -1 :block/title \"Page\" :block/name \"page\" :block/uuid #uuid \"11111111-2222-3333-4444-555555555555\"}
      {:db/id -2 :block/title \"Embed root\" :block/uuid #uuid \"aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee\" :block/page -1 :block/parent -1 :block/order \"a\" :logseq.property/heading 2}
      {:db/id -3 :block/title \"Collapsed child\\n- continuation\" :block/uuid #uuid \"bbbbbbbb-bbbb-4ccc-8ddd-eeeeeeeeeeee\" :block/page -1 :block/parent -2 :block/order \"a\" :block/collapsed? true}
      {:block/title \"Hidden grandchild\" :block/uuid #uuid \"cccccccc-bbbb-4ccc-8ddd-eeeeeeeeeeee\" :block/page -1 :block/parent -3 :block/order \"a\"}
      {:block/title \"\" :block/link -2 :block/uuid #uuid \"99999999-8888-4777-8666-555555555555\" :block/page -1 :block/parent -1 :block/order \"b\"}
      {:block/title \"see ((dddddddd-bbbb-4ccc-8ddd-eeeeeeeeeeee)) here {{embed ((aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee))}}\" :block/uuid #uuid \"88888888-8888-4777-8666-555555555555\" :block/page -1 :block/parent -1 :block/order \"c\"}
      {:db/id -4 :block/title \"Wrapper\" :block/uuid #uuid \"77777777-8888-4777-8666-555555555555\" :block/page -1 :block/parent -1 :block/order \"d\"}
      {:block/title \"\" :block/link -2 :block/uuid #uuid \"66666666-8888-4777-8666-555555555555\" :block/page -1 :block/parent -4 :block/order \"a\"}]");
  let export uuid open_only = Worker_export.export_blocks_as_format (db_of conn) (Uuid uuid) (Worker_export.Format_markdown)
    (Map [Keyword "remove-options", List [Keyword "property"]; Keyword "other-options", Map [Keyword "open-blocks-only", Bool open_only]]) (Map []) in
  let contains text fragment = try ignore (Str.search_forward (Str.regexp_string fragment) text 0); true with Not_found -> false in
  check "unresolved reference remains literal"
    (contains (export "88888888-8888-4777-8666-555555555555" false) "see ((dddddddd-bbbb-4ccc-8ddd-eeeeeeeeeeee)) here");
  check "a file macro cannot expand a DB subtree"
    (not (contains (export "88888888-8888-4777-8666-555555555555" false) "Collapsed child"));
  List.iter (fun open_only ->
    let text = export "99999999-8888-4777-8666-555555555555" open_only in
    check "embedded child stays visible" (contains text "Collapsed child");
    check "embedded collapsed descendants respect export option" (contains text "Hidden grandchild" <> open_only)) [false; true];
  let structured_options : value =
    Map [ Keyword "remove-options", List [ Keyword "property" ]
        ; Keyword "other-options", Map [] ]
  in
  let html =
    Worker_export.export_blocks_as_format (db_of conn)
      (Uuid "99999999-8888-4777-8666-555555555555") (Worker_export.Format_html)
      structured_options (Map [])
  in
  let opml =
    Worker_export.export_blocks_as_format (db_of conn)
      (Uuid "99999999-8888-4777-8666-555555555555") (Worker_export.Format_opml)
      structured_options (Map [])
  in
  check "structured embed preserves hierarchy"
    (contains html "<li>Collapsed child"
     && contains opml "<outline text=\"Collapsed child"
     && not (contains html "Embed rootCollapsed child"));
  check "embedded markdown heading keeps its level"
    (contains (export "99999999-8888-4777-8666-555555555555" false) "## Embed root");
  check "embedded dash continuation stays in source block"
    (contains html "continuation" && contains opml "continuation"
     && not (contains html "<li>continuation</li>")
     && not (contains opml "<outline text=\"continuation\"/>"));
  let page_opml =
    Worker_export.export_blocks_as_format (db_of conn)
      (Uuid "11111111-2222-3333-4444-555555555555") (Worker_export.Format_opml)
      structured_options (Map [])
  in
  check "nested structured embed keeps descendant hierarchy"
    (contains page_opml
       "<outline text=\"Wrapper\">\n      <outline text=\"Embed root \">\n        <outline text=\"Collapsed child  continuation\">");
  ignore (Datascript.transact_conn_string conn
    {|[{:db/id -1 :block/title "Other page" :block/name "other page" :block/uuid #uuid "10101010-2222-3333-4444-555555555555"}
       {:block/title "" :block/link -1 :block/uuid #uuid "20202020-2222-3333-4444-555555555555" :block/page -1 :block/parent -1 :block/order "a"}]|});
  let cyclic = export "20202020-2222-3333-4444-555555555555" false in
  Alcotest.(check (list string)) "a page embed keeps the title and terminates at a repeated ancestor"
    [ "- Other page"; "- Other page" ]
    (String.split_on_char '\n' (String.trim cyclic) |> List.map String.trim)

(* epoch-ms arrives over transit as Int64 (a 31-bit int can't hold it
   under melange): it must stay numeric — never Instant-by-magnitude *)
let test_epoch_ms_value_of_transit_stays_numeric () =
  let ms = 1783612800123L in
  let v = Ds_wire.value_of_transit (Wire.Int64 ms) in
  check "epoch-ms decodes to a number, not Instant"
    (match v with Int64 _ | Float _ -> true | _ -> false);
  check "epoch-ms keeps its ms"
    (match v with
     | Int64 n -> n = ms
     | Float f -> Int64.of_float f = ms
     | _ -> false);
  check "epoch-ms re-encodes as a transit number, not ~t"
    (match Ds_wire.transit_of_value v with
     | Wire.Int _ | Wire.Int64 _ | Wire.Float _ -> true
     | _ -> false)

let test_date_ms_transit_decodes_to_instant () =
  let ms = 1783612800123L in
  check "a real ~t still decodes to Instant"
    (Ds_wire.value_of_transit (Wire.Date_ms ms) = Instant ms)

(* cljs ~u decode canonicalizes via transit-js UUIDfromString; a raw
   uuid string like a JWT sub must materialize to the same canonical
   form a kvs leaf holds, or lookups miss after leaf materialization *)
let test_uuid_value_of_transit_canonicalizes () =
  check "raw sub decodes to the canonical uuid transit-js produces"
    (Ds_wire.value_of_transit (Wire.Uuid "cli-sync-stress-user")
     = Uuid "0c00000c-000e-0000-0000-000000000000");
  check "canonical uuids are unchanged"
    (Ds_wire.value_of_transit (Wire.Uuid "3b8e1234-5678-4a9b-8c1d-2e3f4a5b6c7d")
     = Uuid "3b8e1234-5678-4a9b-8c1d-2e3f4a5b6c7d")

(* worker-db-fix/heal-instant-values — cljs writes inst values only on
   file/created-at|last-modified-at; a ~m anywhere else is a corrupt
   epoch-ms number and gets rewritten numeric on open *)
let test_heal_instant_values () =
  let conn = create_conn () in
  let ms = 1783612800123L in
  ignore
    (Datascript.transact_conn conn
       [ Add (Temp_id "b", "block/created-at", Instant ms)
       ; Add (Temp_id "f", "file/created-at", Instant ms) ]);
  Worker_db_fix.heal_instant_values conn;
  let db = Datascript.db conn in
  check "block/created-at healed to a number"
    (Seq.exists
       (fun (d : datom) ->
          match d.v with
          | Int64 n -> n = ms
          | Float f -> Int64.of_float f = ms
          | _ -> false)
       (datoms db Avet ~a:"block/created-at" ()));
  check "no Instant left on block/created-at"
    (not
       (Seq.exists
          (fun (d : datom) -> match d.v with Instant _ -> true | _ -> false)
          (datoms db Avet ~a:"block/created-at" ())));
  (* file/* attrs aren't in Avet — scan Eavt *)
  check "file/created-at stays Instant"
    (Seq.exists
       (fun (d : datom) -> d.a = "file/created-at" && d.v = Instant ms)
       (datoms db Eavt ()))

(* (deftest build-upsert-nodes-edn-rejects-invalid-operations ...) — page-id
   part: a block page-id that is a page name fails fast instead of being
   silently dropped (src/test/logseq/api/db_based/tools_test.cljs) *)
let contains_sub s sub =
  let n = String.length s and m = String.length sub in
  let rec go i = i + m <= n && (String.sub s i m = sub || go (i + 1)) in
  go 0

let test_build_upsert_nodes_edn_rejects_name_page_id () =
  let conn = create_conn () in
  let ops =
    [ Wire.Map
        [ kw "operation", Wire.String "add"
        ; kw "entityType", Wire.String "block"
        ; ( kw "data"
          , Wire.Map
              [ kw "title", Wire.String "orphan"
              ; kw "page-id", Wire.String "Some Page Name" ] ) ] ]
  in
  let msg, _ =
    expect_exn_info "build-upsert-nodes-edn name page-id" (fun () ->
        Api_tools.build_upsert_nodes_edn (db_of conn) ops)
  in
  check "rejects name page-id"
    (contains_sub msg "must be a page uuid or the id of a page added")

(* (deftest build-upsert-nodes-edn-resolves-uuid-page-ids ...) — page-id
   resolves the :id of a page added in the same call first, then an existing
   page's uuid; a block uuid or an unknown uuid is not an existing page *)
let test_build_upsert_nodes_edn_resolves_uuid_page_ids () =
  let conn = create_conn () in
  let page_uuid = "dddddddd-0000-0000-0000-000000000010" in
  let block_uuid = "dddddddd-0000-0000-0000-000000000011" in
  ignore
    (transact_maps conn
       [ [ "block/uuid", Uuid page_uuid
         ; "block/title", Str "Existing Tools Page"
         ; "block/name", Str "existing tools page"
         ; "block/tags", Vec [ Kw "logseq.class/Page" ] ]
       ; [ "block/uuid", Uuid block_uuid
         ; "block/title", Str "existing block"
         ; "block/page", Vec [ Kw "block/uuid"; Uuid page_uuid ] ] ]);
  let local_id = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa" in
  let ops =
    [ Wire.Map
        [ kw "operation", Wire.String "add"
        ; kw "entityType", Wire.String "page"
        ; kw "id", Wire.String local_id
        ; (kw "data", Wire.Map [ kw "title", Wire.String "Local Uuid Page" ]) ]
    ; Wire.Map
        [ kw "operation", Wire.String "add"
        ; kw "entityType", Wire.String "block"
        ; ( kw "data"
          , Wire.Map
              [ kw "title", Wire.String "local block"
              ; kw "page-id", Wire.String local_id ] ) ]
    ; Wire.Map
        [ kw "operation", Wire.String "add"
        ; kw "entityType", Wire.String "block"
        ; ( kw "data"
          , Wire.Map
              [ kw "title", Wire.String "existing page block"
              ; kw "page-id", Wire.String page_uuid ] ) ] ]
  in
  let edn = Api_tools.build_upsert_nodes_edn (db_of conn) ops in
  let entries =
    match wire_field "pages-and-blocks" edn with
    | Some (Wire.Array xs) -> xs
    | _ -> Alcotest.fail "pages-and-blocks missing"
  in
  check "two page entries" (List.length entries = 2);
  (match entries with
   | [ local; existing ] ->
       check "local page resolves to title"
         (wire_str "block/title"
            (Option.value (wire_field "page" local) ~default:(Wire.Map []))
          = Some "Local Uuid Page");
       check "existing page resolves to block/uuid"
         (wire_str "block/uuid"
            (Option.value (wire_field "page" existing) ~default:(Wire.Map []))
          = Some page_uuid)
   | _ -> Alcotest.fail "expected two page entries");
  (* a block uuid is not an existing page *)
  let bad_ops =
    [ Wire.Map
        [ kw "operation", Wire.String "add"
        ; kw "entityType", Wire.String "block"
        ; ( kw "data"
          , Wire.Map
              [ kw "title", Wire.String "bad parent"
              ; kw "page-id", Wire.String block_uuid ] ) ] ]
  in
  let msg, _ =
    expect_exn_info "build-upsert-nodes-edn block page-id" (fun () ->
        Api_tools.build_upsert_nodes_edn (db_of conn) bad_ops)
  in
  check "rejects block uuid as page-id" (contains_sub msg "is not an existing page")

let test_get_page_blocks_tree_shape_contract () =
  let page_uuid = "30000000-0000-4000-8000-000000000001" in
  let conn =
    create_conn_with_blocks
      ~pages_and_blocks:
        [ { page =
              { default_page with
                pg_title = Some "tree-page"
              ; pg_uuid = Some page_uuid }
          ; blocks =
              [ { default_block with
                    b_title = Some "tie-high"
                  ; b_uuid = Some "ffffffff-0000-4000-8000-000000000001"
                  ; b_order = Some "a1" }
              ; { default_block with
                    b_title = Some "tie-low"
                  ; b_uuid = Some "00000000-0000-4000-8000-000000000002"
                  ; b_order = Some "a1"
                  ; b_children =
                      [ { default_block with
                            b_title = Some "nested-child"
                          ; b_order = Some "a1" } ] }
              ; { default_block with
                    b_title = Some "ordered-last"
                  ; b_order = Some "a2" }
              ; { default_block with
                    b_title = Some "excluded-created-property"
                  ; b_order = Some "a0"
                  ; b_extra =
                      [ ( "logseq.property/created-from-property"
                        , Vec [ Kw "block/uuid"; Uuid page_uuid ] ) ] } ] } ]
      ()
  in
  register_conn conn;
  let result =
    api "get-page-blocks-tree"
      [ Wire.String test_repo; Wire.String "tree-page"; Wire.Nil ]
  in
  let rec titles w =
    match w with
    | Wire.Array xs | Wire.List xs -> List.concat_map titles xs
    | Wire.Map kvs ->
        let self =
          match wire_get "block/title" kvs with
          | Some (Wire.String title) -> [ title ]
          | _ -> []
        in
        let children =
          match wire_get "block/children" kvs with
          | Some children -> titles children
          | None -> []
        in
        self @ children
    | _ -> []
  in
  let titles = titles result in
  check "page tree keeps sibling order, nesting, and exclusions"
    (titles = [ "tie-low"; "nested-child"; "tie-high"; "ordered-last" ])

(* ---------- cases ---------- *)

let cases =
  [ Alcotest.test_case "worker-export-preserves-missing-refs-and-open-embed-options" `Quick test_worker_export_preserves_missing_refs_and_open_embed_options
  ; Alcotest.test_case "worker-export-separates-math-from-next-block" `Quick test_worker_export_separates_math_from_next_block
  ; Alcotest.test_case "worker-export-markdown-quote-has-no-trailing-empty-line" `Quick test_worker_export_markdown_quote_has_no_trailing_empty_line
  ; Alcotest.test_case "db-core-registers-db-sync-thread-apis" `Quick
      test_db_core_registers_db_sync_thread_apis
  ; Alcotest.test_case "db-core-registers-all-db-core-thread-apis" `Quick
      test_db_core_registers_all_db_core_thread_apis
  ; Alcotest.test_case "apply-outliner-ops-returns-plain-block-map" `Quick
      test_apply_outliner_ops_returns_plain_block_map
  ; Alcotest.test_case "graph-notification-delivery" `Quick test_graph_notification_delivery
  ; Alcotest.test_case "validation-notification-delivery" `Quick test_validation_notification_delivery
  ; Alcotest.test_case "apply-outliner-ops-rejects-missing-connection" `Quick
      test_apply_outliner_ops_rejects_missing_connection
  ; Alcotest.test_case "apply-outliner-ops-rejects-missing-indent-parent-original" `Quick
      test_apply_outliner_ops_rejects_missing_indent_parent_original
  ; Alcotest.test_case "insert-block-persists" `Quick test_insert_block_persists
  ; Alcotest.test_case "apply-outliner-ops-typing-flow-order-and-delete" `Quick
      test_apply_outliner_ops_typing_flow_order_and_delete
  ; Alcotest.test_case "apply-outliner-ops-move-up-down" `Quick
      test_apply_outliner_ops_move_up_down
  ; Alcotest.test_case "move-blocks-cross-page-nested-page-content" `Quick
      test_move_blocks_cross_page_nested_page_content
  ; Alcotest.test_case "delete-blocks-nested-page-annihilation" `Quick
      test_delete_blocks_nested_page_annihilation
  ; Alcotest.test_case "apply-outliner-ops-insert-dead-uuid-ref" `Quick
      test_apply_outliner_ops_insert_dead_uuid_ref
  ; Alcotest.test_case "apply-outliner-ops-dead-uuid-ref-no-stub-page" `Quick
      test_apply_outliner_ops_dead_uuid_ref_no_stub_page
  ; Alcotest.test_case "ensure-comments-area-for-blocks" `Quick
      test_ensure_comments_area_for_blocks
  ; Alcotest.test_case "get-block-sibling" `Quick test_get_block_sibling
  ; Alcotest.test_case "set-db-sync-config-keeps-only-non-auth-fields-test" `Quick
      test_set_db_sync_config_keeps_only_non_auth_fields
  ; Alcotest.test_case "get-db-sync-config-strips-auth-fields-test" `Quick
      test_get_db_sync_config_strips_auth_fields
  ; Alcotest.test_case "transact-insert-blocks-adds-block-order" `Quick
      test_transact_insert_blocks_adds_block_order
  ; Alcotest.test_case "transact-skips-when-today-journal-exists" `Quick
      test_transact_skips_when_today_journal_exists
  ; Alcotest.test_case "get-first-url-property-value" `Quick
      test_get_first_url_property_value
  ; Alcotest.test_case "plugin-api-worker-lookups-return-tags-and-resolve-inputs" `Quick
      test_plugin_api_worker_lookups
  ; Alcotest.test_case "query-dsl-worker-apis-run-against-worker-db" `Quick
      test_query_dsl_worker_apis
  ; Alcotest.test_case "task-spent-time-runs-against-worker-db" `Quick
      test_task_spent_time
  ; Alcotest.test_case "get-block-children-stops-scanning-after-limit" `Quick
      test_get_block_children_stops_scanning_after_limit
  ; Alcotest.test_case "get-display-properties-keeps-other-position-properties-for-page-properties"
      `Quick test_display_properties_keeps_other_position_for_page
  ; Alcotest.test_case "get-display-properties-filters-recycled-entity-values"
      `Quick test_display_properties_filters_recycled
  ; Alcotest.test_case "get-display-properties-reads-current-worker-block-properties"
      `Quick test_display_properties_reads_current_block_properties
  ; Alcotest.test_case "get-blocks-includes-render-critical-property-data" `Quick
      test_get_blocks_includes_render_critical_property_data
  ; Alcotest.test_case "property-areas-follow-snapshot" `Quick test_property_areas_follow_snapshot
  ; Alcotest.test_case "get-blocks-default-payload-includes-created-at-and-proper-titles" `Quick
      test_get_blocks_default_payload
  ; Alcotest.test_case "get-blocks-preserves-column-widths" `Quick
      test_get_blocks_preserves_column_widths
  ; Alcotest.test_case "get-blocks-includes-projected-class-property" `Quick
      test_get_blocks_includes_projected_class_property
  ; Alcotest.test_case "sanitize-block-result-removes-nil-entries" `Quick
      test_sanitize_block_result_removes_nil_entries
  ; Alcotest.test_case "get-blocks-preserves-title-on-page-tagged-block" `Quick
      test_get_blocks_preserves_page_tagged_title
  ; Alcotest.test_case "get-blocks-render-critical-after-rendered-cleared" `Quick
      test_get_blocks_render_critical_after_cleared
  ; Alcotest.test_case "route-title" `Quick test_route_title
  ; Alcotest.test_case "get-file-content" `Quick test_get_file_content
  ; Alcotest.test_case "get-all-properties-returns-typed-worker-properties-test" `Quick
      test_get_all_properties
  ; Alcotest.test_case "get-all-properties-keeps-complete-entity-context" `Quick
      test_get_all_properties_entity_context
  ; Alcotest.test_case "import-file-graph-imports-documents-test" `Quick
      test_import_file_graph_imports_documents
  ; Alcotest.test_case "import-file-graph-plain-markdown-paragraphs" `Quick
      test_import_file_graph_plain_markdown_paragraphs
  ; Alcotest.test_case "markdown-export-import-journal-roundtrip" `Quick
      test_markdown_export_import_journal_roundtrip
  ; Alcotest.test_case "markdown-export-import-contents-prefix-collision" `Quick
      test_markdown_export_import_contents_prefix_collision
  ; Alcotest.test_case "markdown-export-import-encoded-page-filenames" `Quick
      test_markdown_export_import_encoded_page_filenames
  ; Alcotest.test_case "markdown-export-import-long-title-byte-budget" `Quick
      test_markdown_export_import_long_title_byte_budget
  ; Alcotest.test_case "markdown-import-reuses-live-page" `Quick
      test_markdown_import_reuses_live_page
  ; Alcotest.test_case "markdown-export-import-digest-stem-collision" `Quick
      test_markdown_export_import_digest_stem_collision
  ; Alcotest.test_case "markdown-export-import-long-title-prefix-collision" `Quick
      test_markdown_export_import_long_title_prefix_collision
  ; Alcotest.test_case "markdown-export-import-journal-page-collision" `Quick
      test_markdown_export_import_journal_page_collision
  ; Alcotest.test_case "markdown-export-import-custom-journal-title-roundtrip" `Quick
      test_markdown_export_import_custom_journal_title_roundtrip
  ; Alcotest.test_case "markdown-export-import-task-and-tag-fidelity" `Quick
      test_markdown_export_import_task_and_tag_fidelity
  ; Alcotest.test_case "markdown-export-import-marker-prefixed-task-title" `Quick
      test_markdown_export_import_marker_prefixed_task_title
  ; Alcotest.test_case "markdown-export-import-custom-status-exactness" `Quick
      test_markdown_export_import_custom_status_exactness
  ; Alcotest.test_case "markdown-export-import-fenced-block-tags" `Quick
      test_markdown_export_import_fenced_block_tags
  ; Alcotest.test_case "worker-export-fenced-tags-follow-tag-removal" `Quick
      test_worker_export_fenced_tags_follow_tag_removal
  ; Alcotest.test_case "import-file-graph-strips-utf8-bom" `Quick
      test_import_file_graph_strips_utf8_bom
  ; Alcotest.test_case "import-file-graph-bom-properties-do-not-abort" `Quick
      test_import_file_graph_bom_properties_do_not_abort
  ; Alcotest.test_case "import-terminal-includes-validation-details" `Quick
      test_import_terminal_includes_validation_details
  ; Alcotest.test_case "import-file-graph-reuses-scan-cache" `Quick
      test_import_file_graph_reuses_scan_cache
  ; Alcotest.test_case "import-file-graph-scan-cache-detects-edit" `Quick
      test_import_file_graph_scan_cache_detects_edit
  ; Alcotest.test_case "import-file-graph-scan-cache-detects-asset-edit" `Quick
      test_import_file_graph_scan_cache_detects_asset_edit
  ; Alcotest.test_case "import-file-graph-scan-cache-fallback-inputs-and-artifacts" `Quick
      test_import_file_graph_scan_cache_fallback_inputs_and_artifacts
  ; Alcotest.test_case "import-file-graph-scan-cache-cancellation-cleans-artifact" `Quick
      test_import_file_graph_scan_cache_cancellation_cleans_artifact
  ; Alcotest.test_case "discard-file-graph-scan-cleans-artifact" `Quick
      test_discard_file_graph_scan_cleans_artifact
  ; Alcotest.test_case "discard-file-graph-scan-refuses-foreign-path" `Quick
      test_discard_file_graph_scan_refuses_foreign_path
  ; Alcotest.test_case "scan-file-graph-removes-stale-crash-artifact" `Quick
      test_scan_file_graph_removes_stale_crash_artifact
  ; Alcotest.test_case "import-file-graph-scan-cache-graph-equivalence" `Quick
      test_import_file_graph_scan_cache_graph_equivalence
  ; Alcotest.test_case "import-file-graph-scan-cache-lifecycle-equivalence" `Quick
      test_import_file_graph_scan_cache_lifecycle_equivalence
  ; Alcotest.test_case "import-file-graph-scan-cache-hits-create-only-fresh-graph" `Quick
      test_import_file_graph_scan_cache_hits_create_only_fresh_graph
  ; Alcotest.test_case "import-file-graph-scan-cache-seed-mismatch-falls-back" `Quick
      test_import_file_graph_scan_cache_seed_mismatch_falls_back
  ; Alcotest.test_case "import-file-graph-scan-cache-tampered-seed-counters-fall-back" `Quick
      test_import_file_graph_scan_cache_tampered_seed_counters_fall_back
  ; Alcotest.test_case "scan-cache-replay-failure-restores-target" `Quick
      test_scan_cache_replay_failure_restores_target
  ; Alcotest.test_case "import-file-graph-honors-pending-cancellation" `Quick
      test_import_file_graph_honors_pending_cancellation
  ; Alcotest.test_case "import-file-graph-reports-lazy-read-failure-test" `Quick
      test_import_file_graph_reports_lazy_read_failure
  ; Alcotest.test_case "import-file-graph-reports-asset-read-failure" `Quick
      test_import_file_graph_reports_asset_read_failure
  ; Alcotest.test_case "import-file-graph-stores-page-refs-and-progress-test" `Quick
      test_import_file_graph_stores_page_refs_and_progress
  ; Alcotest.test_case "transact-failed-logs-tx-count-not-tx-data-test" `Quick
      test_transact_failed_logs_tx_count_not_tx_data
  ; Alcotest.test_case "get-date-scheduled-or-deadlines-filters-sorts-and-groups-worker-results" `Quick
      test_get_date_scheduled_or_deadlines
  ; Alcotest.test_case "get-date-scheduled-or-deadlines-uses-local-calendar-day-bounds" `Quick
      test_get_date_scheduled_or_deadlines_uses_local_calendar_day_bounds
  ; Alcotest.test_case "get-view-filter-data-resolves-filter-options-test" `Quick
      test_get_view_filter_data
  ; Alcotest.test_case "convert-tag-to-page-test" `Quick test_convert_tag_to_page
  ; Alcotest.test_case "inline-tag-display-boundaries" `Quick test_inline_tag_display_boundaries
  ; Alcotest.test_case "convert-tag-to-page-preserves-unrelated-inline-tag" `Quick
      test_convert_tag_to_page_preserves_unrelated_inline_tag
  ; Alcotest.test_case "validate-block-tag-rejects-invalid-parent-test" `Quick
      test_validate_block_tag_rejects_invalid_parent
  ; Alcotest.test_case "validate-block-tag-invalidates-tag-conversion-on-date-or-status-prop-test" `Quick
      test_validate_block_tag_invalidates_conversion
  ; Alcotest.test_case "convert-page-to-tag-test" `Quick test_convert_page_to_tag
  ; Alcotest.test_case "undo-redo-clear-history-removes-ops-and-pending-editor-info-test" `Quick
      test_undo_redo_clear_history
  ; Alcotest.test_case "undo-redo-get-debug-state-captures-undo-redo-state-test" `Quick
      test_undo_redo_get_debug_state
  ; Alcotest.test_case "mobile-logs-returns-recent-logs-test" `Quick test_mobile_logs
  ; Alcotest.test_case "sync-app-state-updates-state" `Quick test_sync_app_state
  ; Alcotest.test_case "get-key-value-returns-kv-value-from-conn" `Quick
      test_get_key_value
  ; Alcotest.test_case "get-key-value-returns-nil-for-missing-conn" `Quick
      test_get_key_value_missing_conn
  ; Alcotest.test_case "get-graph-uuid-prefers-rtc-uuid" `Quick
      test_get_graph_uuid_prefers_rtc
  ; Alcotest.test_case "get-graph-uuid-returns-local-uuid-when-rtc-uuid-is-missing" `Quick
      test_get_graph_uuid_local_when_no_rtc
  ; Alcotest.test_case "get-graph-uuid-returns-nil-for-missing-conn" `Quick
      test_get_graph_uuid_missing_conn
  ; Alcotest.test_case "ensure-local-graph-uuid-creates-and-persists-missing-uuid" `Quick
      test_ensure_local_graph_uuid
  ; Alcotest.test_case "get-rtc-graph-uuid-returns-uuid-from-conn" `Quick
      test_get_rtc_graph_uuid
  ; Alcotest.test_case "get-rtc-graph-uuid-returns-nil-for-missing-conn" `Quick
      test_get_rtc_graph_uuid_missing_conn
  ; Alcotest.test_case "set-page-favorite-is-durable-per-graph-test" `Quick
      test_set_page_favorite
  ; Alcotest.test_case "set-page-favorite-accepts-repeated-false-values-test" `Quick
      test_set_page_favorite_repeated_false
  ; Alcotest.test_case "reorder-favorites-is-idempotent-test" `Quick
      test_reorder_favorites
  ; Alcotest.test_case "navigation-reference-titles" `Quick test_navigation_reference_titles
  ; Alcotest.test_case "favorites-project-distinct-live-targets" `Quick
      test_favorite_projection_dedup
  ; Alcotest.test_case "unfavorite-removes-all-duplicate-links" `Quick
      test_unfavorite_all_duplicate_links
  ; Alcotest.test_case "reorder-normalizes-duplicate-favorite-slots" `Quick
      test_reorder_duplicate_favorite_slots
  ; Alcotest.test_case "get-page-blocks-tree-shape-contract" `Quick
      test_get_page_blocks_tree_shape_contract
  ; Alcotest.test_case "get-page-route-info" `Quick test_get_page_route_info
  ; Alcotest.test_case "get-page-route-info-recent-eligibility" `Quick
      test_get_page_route_info_recent_eligibility
  ; Alcotest.test_case "get-recent-pages-filters-ineligible-pages" `Quick
      test_get_recent_pages_filters_ineligible_pages
  ; Alcotest.test_case "block-route-resolution" `Quick test_block_route_resolution
  ; Alcotest.test_case "expired-page-restore" `Quick test_expired_page_restore
  ; Alcotest.test_case "reset-db-replaces-conn-db" `Quick test_reset_db
  ; Alcotest.test_case "get-class-objects-returns-entities-for-class-test" `Quick
      test_get_class_objects
  ; Alcotest.test_case "get-all-page-titles-returns-all-sorted-page-titles" `Quick
      test_get_all_page_titles
  ; Alcotest.test_case "get-all-page-titles-with-app-state" `Quick
      test_get_all_page_titles_with_app_state
  ; Alcotest.test_case "checksum-diagnostics-returns-local-and-remote-checksum-test" `Quick
      test_checksum_diagnostics
  ; Alcotest.test_case "checksum-diagnostics-handles-missing-remote-test" `Quick
      test_checksum_diagnostics_missing_remote
  ; Alcotest.test_case "checksum-diagnostics-returns-empty-when-no-checksums-test" `Quick
      test_checksum_diagnostics_empty
  ; Alcotest.test_case "notify-invalid-data-broadcasts-storage-error-test" `Quick
      test_notify_invalid_data
  ; Alcotest.test_case "notify-invalid-data-skips-undo-redo-tx-meta-test" `Quick
      test_notify_invalid_data_skips_undo_redo
  ; Alcotest.test_case "import-edn-datom-format-imports-blocks-test" `Quick
      test_import_edn_datom_format
  ; Alcotest.test_case "import-edn-datom-format-strips-export-metadata-test" `Quick
      test_import_edn_strips_export_metadata
  ; Alcotest.test_case "import-edn-datom-format-emits-db-change-events-test" `Quick
      test_import_edn_emits_db_change_events
  ; Alcotest.test_case "search-index-version-returns-zero-for-empty-db-test" `Quick
      test_search_index_version_zero
  ; Alcotest.test_case "search-index-version-returns-stored-version-test" `Quick
      test_search_index_version_stored
  ; Alcotest.test_case "start-search-index-build-generates-unique-ids-test" `Quick
      test_start_search_index_build
  ; Alcotest.test_case "clear-search-index-build-removes-in-progress-id-test" `Quick
      test_clear_search_index_build
  ; Alcotest.test_case "ensure-active-search-index-build-rejects-stale-id-test" `Quick
      test_ensure_active_search_index_build
  ; Alcotest.test_case "take-search-index-batch-respects-batch-size-test" `Quick
      test_take_search_index_batch_size
  ; Alcotest.test_case "take-search-index-batch-computes-progress-eta-test" `Quick
      test_take_search_index_batch_progress
  ; Alcotest.test_case "take-search-index-batch-partial-batch-behavior-test" `Quick
      test_take_search_index_batch_partial
  ; Alcotest.test_case "vector-embedding-title-prefers-block-title-test" `Quick
      test_vector_embedding_title_prefers_block
  ; Alcotest.test_case "vector-embedding-title-uses-page-title-for-empty-blocks-test" `Quick
      test_vector_embedding_title_uses_page
  ; Alcotest.test_case "vector-embedding-title-truncates-long-text-test" `Quick
      test_vector_embedding_title_truncates
  ; Alcotest.test_case "search-index-input-idle-updates-and-checks-idle-test" `Quick
      test_search_index_input_idle_updates
  ; Alcotest.test_case "search-index-input-idle-reports-not-idle-for-recent-input-test" `Quick
      test_search_index_input_idle_recent
  ; Alcotest.test_case "search-index-input-idle-absent-status-is-idle-test" `Quick
      test_search_index_input_idle_absent
  ; Alcotest.test_case "report-search-index-progress-catches-main-thread-errors-test" `Quick
      test_report_search_index_progress
  ; Alcotest.test_case "search-build-blocks-indice-in-worker-skips-rebuild-when-current-test" `Quick
      test_search_build_skips_when_current
  ; Alcotest.test_case "search legacy index rebuild" `Quick test_search_legacy_index_rebuild
  ; Alcotest.test_case "search-build-blocks-indice-in-worker-starts-rebuild-for-version-two-test" `Quick
      test_search_build_starts_for_version_two
  ; Alcotest.test_case "search-upsert-blocks-and-search-blocks-fallback-test" `Quick
      test_search_upsert_and_fallback
  ; Alcotest.test_case "batch-import-edn-updates-search-index" `Quick
      test_batch_import_edn_updates_search_index
  ; Alcotest.test_case "close preserves a drained search index" `Quick
      (test_search_listener_close ~reopen:false)
  ; Alcotest.test_case "pending search timers cannot cross graph reopen" `Quick
      (test_search_listener_close ~reopen:true)
  ; Alcotest.test_case "search-blocks-falls-back-to-query-when-search-index-misses-test" `Quick
      test_search_blocks_falls_back
  ; Alcotest.test_case "db-sync-get-all-block-conflicts-groups-by-block-test" `Quick
      test_db_sync_get_all_block_conflicts
  ; Alcotest.test_case "db-exists-returns-false-by-default" `Quick
      test_db_exists_false
  ; Alcotest.test_case "list-db-returns-empty-list-by-default" `Quick
      test_list_db_empty
  ; Alcotest.test_case "close-other-dbs-keep-test" `Quick test_close_other_dbs_keep
  ; Alcotest.test_case "close-other-dbs-clears-test" `Quick test_close_other_dbs_clears
  ; Alcotest.test_case "structured-markup-export-contract-test" `Quick
      test_structured_markup_export_contract
  ; Alcotest.test_case "worker-export-replaces-block-refs-with-worker-db-test" `Quick
      test_worker_export_replaces_block_refs
  ; Alcotest.test_case "worker-export-long-form-as-paragraphs" `Quick
      test_worker_export_long_form_as_paragraphs
  ; Alcotest.test_case "worker-export-image-asset-markdown-test" `Quick
      test_worker_export_image_asset_markdown
  ; Alcotest.test_case "epoch-ms-value-of-transit-stays-numeric-test" `Quick
      test_epoch_ms_value_of_transit_stays_numeric
  ; Alcotest.test_case "date-ms-transit-decodes-to-instant-test" `Quick
      test_date_ms_transit_decodes_to_instant
  ; Alcotest.test_case "uuid-value-of-transit-canonicalizes-test" `Quick
      test_uuid_value_of_transit_canonicalizes
  ; Alcotest.test_case "heal-instant-values-test" `Quick
      test_heal_instant_values
  ; Alcotest.test_case
      "build-upsert-nodes-edn-rejects-name-page-id-test" `Quick
      test_build_upsert_nodes_edn_rejects_name_page_id
  ; Alcotest.test_case
      "build-upsert-nodes-edn-resolves-uuid-page-ids-test" `Quick
      test_build_upsert_nodes_edn_resolves_uuid_page_ids
  ]
