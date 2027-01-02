(* 1:1 translation of
   src/test/frontend/worker/handler/render_resource_test.cljs — the
   render-resource engine tests (render_snapshots, watch keys, resource
   values, dispatcher registration).

   cljs deftest names are kept as OCaml test names verbatim.

   Fixture: cljs `db-test/create-conn` maps to `Sqlite_export.create_conn ()`
   (full seeded graph incl. built-in ontology); the page/journal/view/block/
   comment fixture is transacted verbatim as EDN via
   `Datascript.transact_conn_string`.

   cljs `with-redefs` seams: Db_view.get_view_data_override and
   Db_query_dsl.execute_query_override are test instrumentation refs,
   matching the existing OCaml instrumentation precedent. They are used only
   where master injects wire shapes/row order/failures rather than exercising
   view querying or DSL parsing itself:
   - unlinked-references-resource-normalizes-list-partitions-test
   - view-data-resource-watches-effective-persisted-configuration-test
   - query-resource-executes-dsl-with-only-serialized-context-test
   - query-resource-applies-serialized-transform-and-top-level-filter-test
   - query-resource-can-keep-nested-block-results-test
   - render-snapshots-isolates-view-data-resource-failures-test

   Partial ports (cljs-only dependency dropped, rest kept):
   - block-snapshot-dependencies-do-not-depend-on-batch-order-test: the
     `subs-loader/entry-response` patch assertions are frontend-side; the
     batch-order group assertions are ported.

   Current-master cases ported with LUI adaptations:
   - missing-renderer-resource-errors-include-the-uuid-test: cljs
     call-resource-raw maps to the direct Render_resource.resource_entry
     seam (render_snapshots degrades missing entities to watched empty
     values by documented design). cljs embeds the uuid/label in
     ex-message; the OCaml message is the fixed string and carries both
     in ex-data — asserted there instead.
   - block-reactions-resource-handles-missing-targets-in-a-batch-test
     and block-reactions-resource-handles-delete-and-recreate-test:
     master keeps a graceful empty reaction list with entity+reactions
     watches for a missing target; the OCaml resource fails fast and the
     engine degrades the slot to a watched empty value. Assertions follow
     the documented LUI degradation; the recreate-invalidation regression
     is preserved.
   - nil-renderer-resource-identities-fail-before-entity-lookup-test,
     block-reactions-resource-rejects-invalid-identities-test,
     block-bidirectional-properties-resource-uses-custom-title-test,
     block-ref-count-resource-excludes-class-tagged-instances-test,
     block-unlinked-ref-exists-resource-ignores-own-page-mentions-test,
     all-pages-snapshot-skips-named-entities-without-uuid-test: direct ports.
   - route-block-resource-reuses-reference-aware-page-route-matching-test
     and missing-route-block-is-invalidated-when-a-heading-starts-matching-test:
     the previously dropped render-affected-keys assertions are now
     ported (Render_affected_keys.affected_keys exists natively).

   cljs-vs-OCaml divergences surfaced (asserted where observable):
   - cljs function values (identity, query-fn) cannot exist on the wire in
     OCaml; the "non-data contract" rejections are exercised with a
     datascript/Entity tagged value instead (same fail path).
   - cljs `re-pattern` compiles eagerly; the engine validates pattern
     syntax when binding so an invalid pattern like "(" raises the same
     "Invalid regular expression" error the JS RegExp constructor throws.
   - Regex values serialize as Wire.String, not a regexp object —
     query-resource-keeps-escaped-paren-regex-inputs asserts the string.
   - block-task-time cljs test redefs time-ms to 10000; with doing@1000 ->
     done@4000 the :seconds total is clock-independent (done is terminal),
     so the resource is exercised with the real clock.
   - `doseq`/`testing` blocks map to List.iter with suffixed check names.
   - assert-resource-envelope's first cljs assertion (the record's key set)
     is checked against the raw snapshot response keys (basis-rev/slots/
     groups), and `ldb/write-transit-str` maps to Transit_codec to_string/
     of_string round-trip on the raw response.

   Resolved lib/engine bugs (documented while red; all now green after
   lib fixes — kept here as a record of the divergences the tests
   exercised):

   lib (deps/db-worker/lib):
   - favorite_targets did not dedupe multiple favorite blocks linking the
     same target (master #8596; favorites-resource-dedupes-pages-linked-
     twice-test).
   - DSL renderer block attrs pulled all of :block/parent instead of only
     its :db/id; master passes {:block/parent [:db/id]}.
   - numeric :today-day context accepted Wire.Int but not the Int64 form
     produced by EDN/wire decoding, even though query-spec validation
     already accepts both numeric representations.
   - render_snapshot emits a canonical block wire Map with DUPLICATE keys
     (:block/title and :block/tx-id each appear twice). cljs maps cannot
     hold duplicate keys, so the value is not transit-representable:
     write->read round-trip dedups and the `= response (read (write
     response))` assertions fail (worker-exposes-one-normalized-render-
     snapshots-api, all-pages-view-data-returns-the-first-window-ids).
   - sidebar-page-resources block value lacks :block/raw-title.
   - views resource ignores its feature-type argument — returns every
     view for the owner instead of filtering (views-resource-returns-...,
     view-data-resource-returns-...-sibling-views).
   - view-data for a :query-result view does not emit :properties maps
     (query-view-data-resource-...-property-maps-test).
   - result_arg wraps scalar Int64 query inputs as Result_entity — a
     [:in $ ?x] Int64 input renders as {db/id n} instead of the scalar
     (query-resource-preserves-scalar-inputs).
   - pull result maps include :db/id that cljs pull omits
     (query-resource-keeps-pull-map-...).
   - query_result_cell_uuid returns None for Result_entity cells, so the
     current-block-uuid filter cannot drop them
     (quoted-full-text-query-uses-worker-search-and-filters-results).
   - positioned-property chips snapshot is empty for a property whose
     value is positioned (canonical-visible-blocks-...-positioned-chips).

   engine (datascript-ocaml):
   - :in scalar bindings are rebound by later clauses instead of acting
     as a filter. Minimal repro on a block with no status history:
     [:find ?h :in $ ?bid :where [?h :logseq.property.history/block ?bid]]
       -> 0 rows (correct)
     [...same + [?h :logseq.property.history/property :logseq.property/status]]
       -> every status-history row (incorrect)
     Endpoint_query.block_status_history/task_spent_time_impl therefore
     returns another block's history
     (block-task-time-resource-has-an-authoritative-empty-value).
   - {:db/id [:block/uuid u] :block/title "x"} lookup-ref entity-map
     updates are not applied (block-breadcrumb-...-updated-title).
   - AVET index strictness: unindexed :user.property/page-mode raises
     Invalid_argument on plain datoms access
     (view-data-resource-supports-view-config). *)

open Datascript
open Test_shared

let () = Worker_core.init ()

let kw s = Wire.Keyword s
let wu s = Wire.Uuid s
let wkey parts = Wire.Array parts

(* ------------------------- wire helpers ------------------------- *)

let rec wire_of_form (f : query_form) : Wire.t =
  match f with
  | QueryFormNil -> Wire.Nil
  | QueryFormBool b -> Wire.Bool b
  | QueryFormInt n -> Wire.Int64 n
  | QueryFormFloat x -> Wire.Float x
  | QueryFormString s -> Wire.String s
  | QueryFormKeyword s -> Wire.Keyword s
  | QueryFormSymbol s -> Wire.Symbol s
  | QueryFormVector xs -> Wire.Array (List.map wire_of_form xs)
  | QueryFormList xs -> Wire.List (List.map wire_of_form xs)
  | QueryFormSet xs -> Wire.Set (List.map wire_of_form xs)
  | QueryFormTagged ("uuid", QueryFormString s) -> Wire.Uuid s
  | QueryFormTagged (tag, rep) -> Wire.Tagged (tag, wire_of_form rep)
  | QueryFormMap kvs ->
      Wire.Map (List.map (fun (k, v) -> (wire_of_form k, wire_of_form v)) kvs)

let wire_of_edn (s : string) : Wire.t = wire_of_form (Parser.read_edn s)

(* cljs `=` is order-insensitive on maps/sets and treats vectors and lists
   alike; cljs has a single Number type so Int64 is folded into Int.
   norm_wire canonicalizes before structural compare. *)
let rec norm_wire (w : Wire.t) : Wire.t =
  match w with
  | Wire.Int64 n -> Wire.Int (Int64.to_int n)
  | Wire.List xs -> Wire.Array (List.map norm_wire xs)
  | Wire.Array xs -> Wire.Array (List.map norm_wire xs)
  | Wire.Set xs -> Wire.Set (List.sort_uniq Stdlib.compare (List.map norm_wire xs))
  | Wire.Map kvs ->
      Wire.Map
        (List.sort Stdlib.compare
           (List.map (fun (k, v) -> (norm_wire k, norm_wire v)) kvs))
  | Wire.Tagged (t, rep) -> Wire.Tagged (t, norm_wire rep)
  | w -> w

(* `compare` rather than `=`: cljs `=` on data is a total ordering; OCaml
   polymorphic `=` returns false on Float NaN leaves while compare treats
   them as equal — matching cljs NaN semantics closely enough. *)
let wire_eq a b = Stdlib.compare (norm_wire a) (norm_wire b) = 0

(* cljs compares watch keys / slot groups as sets — duplicates collapse *)
let wire_list_eq xs ys =
  List.sort_uniq Stdlib.compare (List.map norm_wire xs)
  = List.sort_uniq Stdlib.compare (List.map norm_wire ys)

let slot_get (key : Wire.t) (w : Wire.t) : Wire.t option =
  match w with
  | Wire.Map kvs -> (
      match List.find_opt (fun (k, _) -> wire_eq k key) kvs with
      | Some (_, v) -> Some v
      | None -> None)
  | _ -> None

let wire_mem key w = slot_get key w <> None

let wire_eq_opt a b =
  match a, b with
  | Some x, Some y -> wire_eq x y
  | None, None -> true
  | _ -> false

let list_take n xs =
  let rec go acc n = function
    | x :: tl when n > 0 -> go (x :: acc) (n - 1) tl
    | _ -> List.rev acc
  in
  go [] n xs

let string_contains s sub =
  let n = String.length s and m = String.length sub in
  let rec find i =
    if i + m > n then false else String.sub s i m = sub || find (i + 1)
  in
  m = 0 || find 0

let get_in (w : Wire.t) (path : Wire.t list) : Wire.t option =
  List.fold_left
    (fun acc k -> match acc with Some m -> slot_get k m | None -> None)
    (Some w) path

(* fns/entities cannot cross the wire; cljs uses `identity` and raw entity
   refs — the OCaml equivalent non-data value is a datascript/Entity tag. *)
let wire_entity_tag = Wire.Tagged ("datascript/Entity", Wire.Int 1)

(* ------------------------- fixture ------------------------- *)

let tx conn edn = ignore (Datascript.transact_conn_string conn edn)

let quid s = Printf.sprintf "#uuid \"%s\"" s
let uref s = Printf.sprintf "[:block/uuid #uuid \"%s\"]" s

let next_uuid_i = ref 0
let next_uuid () =
  incr next_uuid_i;
  Printf.sprintf "00000000-0000-4000-8000-%012x" !next_uuid_i

let fixture_uuid_keys =
  [ "page"; "journal-a"; "journal-b"; "journal-child-a"; "journal-child-b"
  ; "journal-grandchild"; "reaction-target"; "creator-a"; "creator-b"
  ; "reaction-a"; "reaction-b"; "view-owner"; "view-a"; "view-b"; "other-view"
  ; "view-row"; "resource-block"; "display-property"; "positioned-property"
  ; "hidden-property"; "property-value"; "closed-value"; "bidirectional-class"
  ; "bidirectional-property"; "bidirectional-entity"; "reference-block"
  ; "comment-thread"; "comment-block"; "comment-block-b"; "comment-author-a"
  ; "comment-author-b"; "empty-comment-thread"; "task-block"
  ; "task-history-doing"; "task-history-done"; "route-heading"; "class-page"
  ; "class-visible-child"; "class-filtered-child"; "property-page"
  ; "property-visible-child"; "property-filtered-child"; "quick-add-page"
  ; "current-user"; "other-user"; "quick-add-unowned"; "quick-add-current-user"
  ; "quick-add-other-user" ]

let fixture_uuids () : (string * string) list =
  List.mapi
    (fun i k ->
      (k, Printf.sprintf "00000000-0000-4000-9000-%012x" (i + 1)))
    fixture_uuid_keys

let page_and_journal_tx (u : string -> string) : string =
  Printf.sprintf
    "{:db/id -1 :block/uuid %s :block/tx-id 20 :block/title \"Page Identity\" :block/name \"page identity\" :block/tags :logseq.class/Page}
     {:db/id -2 :block/uuid %s :block/tx-id 20 :block/title \"Jan 1st, 2020\" :block/name \"jan 1st, 2020\" :block/journal-day 20200101 :block/tags :logseq.class/Journal}
     {:db/id -3 :block/uuid %s :block/tx-id 20 :block/title \"Jan 2nd, 2020\" :block/name \"jan 2nd, 2020\" :block/journal-day 20200102 :block/tags :logseq.class/Journal}
     {:db/id -4 :block/uuid %s :block/tx-id 20 :block/title \"First child\" :block/page -2 :block/parent -2 :block/order \"a0\"}
     {:db/id -5 :block/uuid %s :block/tx-id 20 :block/title \"Second child\" :block/page -2 :block/parent -2 :block/order \"b0\"}
     {:db/id -6 :block/uuid %s :block/tx-id 20 :block/title \"Nested child\" :block/page -2 :block/parent -4 :block/order \"a1\"}"
    (quid (u "page")) (quid (u "journal-a")) (quid (u "journal-b"))
    (quid (u "journal-child-a")) (quid (u "journal-child-b"))
    (quid (u "journal-grandchild"))

let reaction_tx (u : string -> string) : string =
  Printf.sprintf
    "{:db/id -7 :block/uuid %s :block/tx-id 20 :block/title \"Reaction target\" :block/page -1 :block/parent -1 :block/order \"a0\"}
     {:db/id -8 :block/uuid %s :block/tx-id 20 :block/title \"Alpha\"}
     {:db/id -9 :block/uuid %s :block/tx-id 20 :block/title \"Zed\"}
     {:db/id -10 :block/uuid %s :block/tx-id 20 :logseq.property.reaction/emoji-id \"thumbsup\" :logseq.property.reaction/target -7 :logseq.property/created-by-ref -8}
     {:db/id -11 :block/uuid %s :block/tx-id 20 :logseq.property.reaction/emoji-id \"thumbsup\" :logseq.property.reaction/target -7 :logseq.property/created-by-ref -9}"
    (quid (u "reaction-target")) (quid (u "creator-a")) (quid (u "creator-b"))
    (quid (u "reaction-a")) (quid (u "reaction-b"))

let view_tx (u : string -> string) : string =
  Printf.sprintf
    "{:db/id -12 :block/uuid %s :block/tx-id 20 :block/title \"Projects\" :block/name \"projects\" :block/tags :logseq.class/Tag}
     {:db/id -13 :block/uuid %s :block/tx-id 20 :block/title \"First view\" :block/order \"a0\" :logseq.property/view-for -12 :logseq.property.view/feature-type :class-objects}
     {:db/id -14 :block/uuid %s :block/tx-id 20 :block/title \"Second view\" :block/order \"b0\" :logseq.property/view-for -12 :logseq.property.view/feature-type :class-objects}
     {:db/id -15 :block/uuid %s :block/tx-id 20 :block/title \"Other view\" :block/order \"c0\" :logseq.property/view-for -12 :logseq.property.view/feature-type :linked-references :logseq.property.view/type :logseq.property.view/type.table}
     {:db/id -16 :block/uuid %s :block/tx-id 20 :block/title \"Object row\" :block/tags -12}"
    (quid (u "view-owner")) (quid (u "view-a")) (quid (u "view-b"))
    (quid (u "other-view")) (quid (u "view-row"))

let block_resource_tx (u : string -> string) : string =
  Printf.sprintf
    "{:db/id -18 :db/ident :user.property/display :block/uuid %s :block/tx-id 20 :block/title \"Display\" :block/tags :logseq.class/Property :db/valueType :db.type/ref :db/cardinality :db.cardinality/one :logseq.property/type :node :logseq.property/ui-position :properties :logseq.property/public? true}
     {:db/id -19 :db/ident :user.property/positioned :block/uuid %s :block/tx-id 20 :block/title \"Positioned\" :block/tags :logseq.class/Property :db/valueType :db.type/string :db/cardinality :db.cardinality/one :logseq.property/type :default :logseq.property/ui-position :block-right :logseq.property/public? true}
     {:db/id -20 :db/ident :user.property/hidden :block/uuid %s :block/tx-id 20 :block/title \"Hidden\" :block/tags :logseq.class/Property :db/valueType :db.type/string :db/cardinality :db.cardinality/one :logseq.property/type :default :logseq.property/ui-position :properties :logseq.property/public? true :logseq.property/hide? true}
     {:db/id -21 :block/uuid %s :block/tx-id 20 :block/title \"Property value\"}
     {:db/id -22 :block/uuid %s :block/tx-id 20 :block/title \"Closed value\" :block/order \"a0\" :block/closed-value-property -18}
     {:db/id -17 :block/uuid %s :block/tx-id 20 :block/title \"Resource block\" :block/page -1 :block/parent -1 :block/order \"r0\" :user.property/display -21 :user.property/positioned \"right\" :user.property/hidden \"secret\"}"
    (quid (u "display-property")) (quid (u "positioned-property"))
    (quid (u "hidden-property")) (quid (u "property-value"))
    (quid (u "closed-value")) (quid (u "resource-block"))

let related_resource_tx (u : string -> string) : string =
  Printf.sprintf
    "{:db/id -23 :block/uuid %s :block/tx-id 20 :block/title \"Project\" :block/created-at 1000 :block/tags :logseq.class/Tag :logseq.property.class/enable-bidirectional? true}
     {:db/id -24 :db/ident :user.property/target :block/uuid %s :block/tx-id 20 :block/title \"Target\" :block/tags :logseq.class/Property :db/valueType :db.type/ref :db/cardinality :db.cardinality/one :logseq.property/type :node :logseq.property/classes -23}
     {:db/id -25 :block/uuid %s :block/tx-id 20 :block/title \"Related project\" :block/created-at 2000 :block/tags -23 :user.property/target -17}
     {:db/id -26 :block/uuid %s :block/tx-id 20 :block/title \"Reference\" :block/page -1 :block/parent -1 :block/order \"s0\" :block/refs -17}
     {:db/id -27 :block/uuid %s :block/tx-id 20 :block/title \"Comments\" :block/page -1 :block/parent -1 :block/order \"t0\" :block/tags :logseq.class/Comments :logseq.property.comments/blocks -17}
     {:db/id -28 :block/uuid %s :block/tx-id 20 :block/title \"A comment\" :block/created-at 1000 :block/page -1 :block/parent -27 :block/order \"a0\" :block/tags :logseq.class/Comment :logseq.property/created-by-ref -45}
     {:db/id -45 :block/uuid %s :block/tx-id 20 :block/title \"Alpha\"}
     {:db/id -46 :block/uuid %s :block/tx-id 20 :block/title \"  Beta  \"}
     {:db/id -47 :block/uuid %s :block/tx-id 20 :block/title \"A later comment\" :block/created-at 3000 :block/page -1 :block/parent -27 :block/order \"b0\" :block/tags :logseq.class/Comment :logseq.property/created-by-ref -46}
     {:db/id -48 :block/uuid %s :block/tx-id 20 :block/title \"Empty comments\" :block/tags :logseq.class/Comments}"
    (quid (u "bidirectional-class")) (quid (u "bidirectional-property"))
    (quid (u "bidirectional-entity")) (quid (u "reference-block"))
    (quid (u "comment-thread")) (quid (u "comment-block"))
    (quid (u "comment-author-a")) (quid (u "comment-author-b"))
    (quid (u "comment-block-b")) (quid (u "empty-comment-thread"))

let task_and_route_resource_tx (u : string -> string) : string =
  Printf.sprintf
    "{:db/id -29 :block/uuid %s :block/tx-id 20 :block/title \"Task\" :block/page -1 :block/parent -1 :block/order \"u0\" :logseq.property/status :logseq.property/status.done}
     {:db/id -30 :block/uuid %s :block/tx-id 20 :block/created-at 1000 :logseq.property.history/block -29 :logseq.property.history/property :logseq.property/status :logseq.property.history/ref-value :logseq.property/status.doing}
     {:db/id -31 :block/uuid %s :block/tx-id 20 :block/created-at 4000 :logseq.property.history/block -29 :logseq.property.history/property :logseq.property/status :logseq.property.history/ref-value :logseq.property/status.done}
     {:db/id -32 :block/uuid %s :block/tx-id 20 :block/title \"## Route Heading\" :block/page -1 :block/parent -1 :block/order \"v0\" :logseq.property/heading true}"
    (quid (u "task-block")) (quid (u "task-history-doing"))
    (quid (u "task-history-done")) (quid (u "route-heading"))

let special_page_membership_tx (u : string -> string) : string =
  Printf.sprintf
    "{:db/id -33 :block/uuid %s :block/tx-id 20 :block/title \"Class page\" :block/name \"class page\" :block/tags :logseq.class/Tag}
     {:db/id -34 :block/uuid %s :block/tx-id 20 :block/title \"Visible class child\" :block/page -33 :block/parent -33 :block/order \"a0\"}
     {:db/id -35 :block/uuid %s :block/tx-id 20 :block/title \"Filtered class child\" :block/page -33 :block/parent -33 :block/order \"b0\" :block/tags -33}
     {:db/id -36 :db/ident :user.property/page-mode :block/uuid %s :block/tx-id 20 :block/title \"Property page\" :block/name \"property page\" :block/tags :logseq.class/Property :db/valueType :db.type/string :db/cardinality :db.cardinality/one :logseq.property/type :default}
     {:db/id -37 :block/uuid %s :block/tx-id 20 :block/title \"Visible property child\" :block/page -36 :block/parent -36 :block/order \"a0\"}
     {:db/id -38 :block/uuid %s :block/tx-id 20 :block/title \"Filtered property child\" :block/page -36 :block/parent -36 :block/order \"b0\" :user.property/page-mode \"set\"}
     {:db/id -39 :block/uuid %s :block/tx-id 20 :block/title \"Quick add\" :block/name \"quick add\" :block/tags :logseq.class/Page}
     {:db/id -40 :block/uuid %s :block/tx-id 20 :block/title \"Current user\"}
     {:db/id -41 :block/uuid %s :block/tx-id 20 :block/title \"Other user\"}
     {:db/id -42 :block/uuid %s :block/tx-id 20 :block/title \"Unowned\" :block/page -39 :block/parent -39 :block/order \"a0\"}
     {:db/id -43 :block/uuid %s :block/tx-id 20 :block/title \"Mine\" :block/page -39 :block/parent -39 :block/order \"b0\" :logseq.property/created-by-ref -40}
     {:db/id -44 :block/uuid %s :block/tx-id 20 :block/title \"Theirs\" :block/page -39 :block/parent -39 :block/order \"c0\" :logseq.property/created-by-ref -41}"
    (quid (u "class-page")) (quid (u "class-visible-child"))
    (quid (u "class-filtered-child")) (quid (u "property-page"))
    (quid (u "property-visible-child")) (quid (u "property-filtered-child"))
    (quid (u "quick-add-page")) (quid (u "current-user")) (quid (u "other-user"))
    (quid (u "quick-add-unowned")) (quid (u "quick-add-current-user"))
    (quid (u "quick-add-other-user"))

(* seeded db cached once — Sqlite_export.create_conn seeds the full
   built-in ontology (~25s); conn_from_db clones share it. Same pattern
   as test_db_listener_native.seeded_conn. *)
let seeded_db : db option ref = ref None

let seeded_conn () : conn =
  let db =
    match !seeded_db with
    | Some d -> d
    | None ->
        let c = Sqlite_export.create_conn () in
        let d = db_of c in
        seeded_db := Some d;
        d
  in
  conn_from_db db

(* cljs (db-test/create-conn) + concat fixture txs as one transact. *)
let fixture_db : db option ref = ref None

let render_resource_fixture () : conn * (string -> string) =
  let uuids = fixture_uuids () in
  let u k = List.assoc k uuids in
  let db =
    match !fixture_db with
    | Some d -> d
    | None ->
        let conn = seeded_conn () in
        tx conn
          ("["
           ^ String.concat "\n"
               [ page_and_journal_tx u; reaction_tx u; view_tx u
               ; block_resource_tx u; related_resource_tx u
               ; task_and_route_resource_tx u; special_page_membership_tx u ]
           ^ "]");
        let d = db_of conn in
        fixture_db := Some d;
        d
  in
  (Datascript.conn_from_db db, u)

(* ------------------------- engine helpers ------------------------- *)

type one_resource =
  { basis_rev : int
  ; res_key : Wire.t
  ; watch_keys : Wire.t list
  ; watch_all : bool
  ; value : Wire.t
  ; slots : (Wire.t * Wire.t) list (* group's slots minus self *)
  ; slots_all : (Wire.t * Wire.t) list (* all response slots *)
  ; raw : Wire.t
  }

let empty_one_resource =
  { basis_rev = 0; res_key = Wire.Nil; watch_keys = []; watch_all = false
  ; value = Wire.Nil; slots = []; slots_all = []; raw = Wire.Nil }

let default_runtime : Render_resource.runtime = { repo = None }

let render_one_resource ?(runtime = default_runtime) db (resource_key : Wire.t)
    : one_resource =
  let request =
    Wire.Map
      [ kw "blocks", Wire.Array []
      ; kw "children", Wire.Array []
      ; kw "resources", Wire.Array [ resource_key ] ]
  in
  let response = Render_resource.render_snapshots db request runtime in
  let slot_key = wkey [ kw "resource"; resource_key ] in
  let slots_w =
    match Wire.get "slots" response with
    | Some (Wire.Map kvs) -> kvs
    | _ -> []
  in
  (match slot_get slot_key (Wire.Map slots_w) with
   | None -> Alcotest.fail "expected [:resource k] slot for resource key"
   | Some slot ->
       let watch =
         match Wire.get "watch" slot with Some w -> w | None -> Wire.Nil
       in
       let watch_keys =
         match Wire.get "keys" watch with
         | Some w -> Wire.as_seq w
         | None -> []
       in
       let watch_all = Wire.get "all?" watch = Some (Wire.Bool true) in
       let value =
         match Wire.get "value" slot with Some v -> v | None -> Wire.Nil
       in
       let group_keys =
         match get_in response [ kw "groups"; slot_key ] with
         | Some g -> Wire.as_seq g
         | None -> []
       in
       let slots =
         List.filter_map
           (fun gk ->
             if wire_eq gk slot_key then None
             else
               match slot_get gk (Wire.Map slots_w) with
               | Some v -> Some (gk, v)
               | None -> None)
           group_keys
       in
       let basis_rev =
         match Wire.get "basis-rev" response with
         | Some (Wire.Int n) -> n
         | _ -> -1
       in
       { basis_rev; res_key = resource_key; watch_keys; watch_all; value
       ; slots; slots_all = slots_w; raw = response })

let call_resource ?runtime db resource_key : one_resource =
  try render_one_resource ?runtime db resource_key
  with _ ->
    check "call-resource supported" false;
    empty_one_resource

let call_resource_raw ?runtime db resource_key : one_resource =
  render_one_resource ?runtime db resource_key

(* cljs thrown? — any raised error counts *)
let expect_thrown (name : string) (f : unit -> 'a) : unit =
  check name
    (try
       ignore (f ());
       false
     with _ -> true)

(* cljs thrown-with-msg? — the OCaml failure surface is Dispatcher.Exn_info *)
let expect_exn_msg (name : string) (substr : string) (f : unit -> 'a) : unit =
  check name
    (try
       ignore (f ());
       false
     with
     | Dispatcher.Exn_info (msg, _) -> string_contains msg substr
     | _ -> false)

let is_query_key = function
  | Wire.Array (Wire.Keyword "query" :: _) -> true
  | _ -> false

let assert_resource_envelope db resource_key expected_watch expected_value
    (r : one_resource) : unit =
  let graph_key = wkey [ kw "graph" ] in
  let watch_all = List.exists (wire_eq graph_key) expected_watch in
  let expected =
    List.filter (fun k -> not (wire_eq graph_key k)) expected_watch
  in
  let expected =
    if is_query_key resource_key && not watch_all then
      expected
      @ [ wkey [ kw "attr"; kw "logseq.property/hide?" ]
        ; wkey [ kw "attr"; kw "logseq.property/deleted-at" ]
        ; wkey [ kw "attr"; kw "block/parent" ] ]
    else expected
  in
  (match r.raw with
   | Wire.Map kvs ->
       check "envelope response keys"
         (wire_list_eq (List.map fst kvs)
            [ kw "basis-rev"; kw "slots"; kw "groups" ])
   | _ -> check "envelope response keys" false);
  check "envelope basis-rev" (r.basis_rev = db.max_tx);
  check "envelope key" (wire_eq r.res_key resource_key);
  check "envelope watch-keys" (wire_list_eq r.watch_keys expected);
  check "envelope watch-all" (r.watch_all = watch_all);
  check "envelope value" (wire_eq expected_value r.value);
  check "envelope slots map"
    (List.for_all (fun (k, _) -> wire_mem k (Wire.Map r.slots_all)) r.slots);
  check "envelope transit"
    (try
       wire_eq
         (Transit_codec.of_string (Transit_codec.to_string r.raw))
         r.raw
     with _ -> false)

let canonical_ref_keys =
  [ "db/id"; "db/ident"; "block/uuid"; "block/title"; "block/name"
  ; "block/tags"; "logseq.property/value"; "logseq.property/icon" ]

let canonical_tag_keys = [ "db/id"; "db/ident"; "block/uuid" ]

let canonical_block_temp_keys =
  [ "block.temp/positioned-properties"; "block.temp/refs-count"
  ; "block.temp/order-list-index"; "block.temp/has-children?"
  ; "block.temp/class-property-idents" ]

let assert_canonical_block (block : Wire.t) : unit =
  match block with
  | Wire.Map kvs ->
      check "canonical block uuid"
        (match slot_get (kw "block/uuid") block with
         | Some (Wire.Uuid _) -> true
         | _ -> false);
      check "canonical block tx-id"
        (match slot_get (kw "block/tx-id") block with
         | Some (Wire.Int _) | Some (Wire.Int64 _) -> true
         | _ -> false);
      check "canonical no children"
        (slot_get (kw "block/children") block = None);
      check "canonical no properties"
        (slot_get (kw "block/properties") block = None);
      check "canonical no properties-text-values"
        (slot_get (kw "block/properties-text-values") block = None);
      check "canonical block.temp keys"
        (List.for_all
           (fun (k, _) ->
             match k with
             | Wire.Keyword s
               when String.length s >= 10
                    && String.sub s 0 10 = "block.temp" ->
                 List.mem s canonical_block_temp_keys
             | _ -> true)
           kvs);
      let refs =
        List.filter_map Fun.id
          [ slot_get (kw "block/page") block; slot_get (kw "block/parent") block ]
        @ (match slot_get (kw "block/refs") block with
           | Some w -> Wire.as_seq w
           | None -> [])
        @ (match slot_get (kw "block/tags") block with
           | Some w -> Wire.as_seq w
           | None -> [])
      in
      List.iter
        (fun reference ->
          match reference with
          | Wire.Map rkvs ->
              check "canonical ref keys"
                (List.for_all
                   (fun (k, _) ->
                     match k with
                     | Wire.Keyword s -> List.mem s canonical_ref_keys
                     | _ -> false)
                   rkvs);
              (match slot_get (kw "block/tags") reference with
               | Some tags ->
                   List.iter
                     (fun t ->
                       match t with
                       | Wire.Map tkvs ->
                           check "canonical tag keys"
                             (List.for_all
                                (fun (k, _) ->
                                  match k with
                                  | Wire.Keyword s ->
                                      List.mem s canonical_tag_keys
                                  | _ -> false)
                                tkvs)
                       | _ -> ())
                     (Wire.as_seq tags)
               | None -> ())
          | _ -> ())
        refs
  | _ -> check "canonical block is map" false

let default_display_context : Wire.t =
  Wire.Map
    [ kw "gallery-view?", Wire.Bool false
    ; kw "page-title?", Wire.Bool false
    ; kw "tag-dialog?", Wire.Bool false
    ; kw "publishing?", Wire.Bool false
    ; kw "state-hide-empty-properties?", Wire.Bool false
    ; kw "show-empty-and-hidden-properties?", Wire.Bool false ]

let add_view ?owner ?(attrs = "") (conn : conn) (feature_type : string) :
    string =
  let view_uuid = next_uuid () in
  let view_for =
    match owner with
    | Some o -> Printf.sprintf ":logseq.property/view-for %s" (uref o)
    | None -> ""
  in
  tx conn
    (Printf.sprintf
       "[{:block/uuid %s :block/tx-id 20 :block/title \"%s view\" \
        :logseq.property.view/feature-type :%s \
        :logseq.property.view/type :logseq.property.view/type.table %s %s}]"
       (quid view_uuid) feature_type feature_type view_for attrs);
  view_uuid

let entity_id db (block_uuid : string) : int =
  match Datascript.entity db (Lookup_ref ("block/uuid", Uuid block_uuid)) with
  | Some e -> e.id
  | None -> Alcotest.fail ("missing entity for uuid " ^ block_uuid)

let select_keys_wire (e : entity) (attrs : string list) : Wire.t =
  Wire.Map
    (List.filter_map
       (fun a ->
         if a = "db/id" then Some (kw a, Wire.Int e.id)
         else
           match Ldb.value e a with
           | Some v -> Some (kw a, Ds_wire.transit_of_value v)
           | None -> None)
       attrs)

(* cljs query-block-row: the map shape returned by DSL block pulls when
   render_resource requests only identity, uuid, and the parent id. *)
let query_block_row db (block_uuid : string) : query_result =
  let e =
    match Datascript.entity db (Lookup_ref ("block/uuid", Uuid block_uuid)) with
    | Some e -> e
    | None -> Alcotest.fail ("missing query row entity " ^ block_uuid)
  in
  let parent =
    match Ldb.ref_ent e "block/parent" with
    | Some (p : entity) ->
        [ ( Keyword "block/parent"
          , Map [ (Keyword "db/id", Int64 (Int64.of_int p.id)) ] ) ]
    | None -> []
  in
  let title =
    match Ldb.value e "block/title" with
    | Some v -> v
    | None -> Nil
  in
  Result_value
    (Map
       ([ (Keyword "db/id", Int64 (Int64.of_int e.id))
        ; (Keyword "block/uuid", Uuid block_uuid)
        ; (Keyword "block/title", title) ]
        @ parent))

let with_override slot value f =
  let saved = !slot in
  slot := Some value;
  Fun.protect ~finally:(fun () -> slot := saved) f

(* cljs (query-handler/custom-query-watch-dependencies (second resource-key)) *)
let datalog_query_watch_keys (resource_key : Wire.t) : Wire.t list =
  match resource_key with
  | Wire.Array [ _; Wire.Map kvs ] -> (
      let forms k =
        match List.assoc_opt (kw k) kvs with
        | Some (Wire.Array xs) -> List.map Render_resource.form_of_wire xs
        | _ -> []
      in
      let attrs, task_attrs, tasks, opaque =
        Render_resource.custom_query_watch_dependencies
          (forms "query") (forms "rules")
      in
      let keys =
        List.map (fun a -> wkey [ kw "attr"; kw a ]) attrs
        @ List.map (fun a -> wkey [ kw "task-attr"; kw a ]) task_attrs
        @ if tasks then [ wkey [ kw "tasks" ] ] else []
      in
      if opaque || keys = [] then [ wkey [ kw "graph" ] ] else keys)
  | _ -> [ wkey [ kw "graph" ] ]

let wkey_has (keys : Wire.t list) (k : Wire.t) = List.exists (wire_eq k) keys

(* ==================== tests ==================== *)

(* task-query-uses-semantic-watch-key-test *)
let test_task_query_uses_semantic_watch_key () =
  let query_spec =
    wire_of_edn
      "{:kind :datalog
        :query [:find (pull ?b [*])
                :in $ ?start ?today
                :where
                (task ?b #{\"Doing\"})
                [?b :block/page ?page]
                [?page :block/journal-day ?day]
                [(>= ?day ?start)]
                [(<= ?day ?today)]]
        :inputs [20260718 :today]}"
  in
  let resource_key = wkey [ kw "query"; query_spec ] in
  let watch_keys = datalog_query_watch_keys resource_key in
  check "watch [:tasks]" (wkey_has watch_keys (wkey [ kw "tasks" ]));
  check "watch [:task-attr :block/page]"
    (wkey_has watch_keys (wkey [ kw "task-attr"; kw "block/page" ]));
  check "watch no [:attr :block/page]"
    (not (wkey_has watch_keys (wkey [ kw "attr"; kw "block/page" ])));
  check "watch [:attr :block/journal-day]"
    (wkey_has watch_keys (wkey [ kw "attr"; kw "block/journal-day" ]));
  check "watch no [:graph]" (not (wkey_has watch_keys (wkey [ kw "graph" ])));
  check "watch no [:attr :block/title]"
    (not (wkey_has watch_keys (wkey [ kw "attr"; kw "block/title" ])))

(* simple-dsl-query-resource-uses-attribute-watch-keys-test — the cljs test
   redefs execute-query but only asserts watch keys; the real DSL runs. *)
let test_simple_dsl_query_resource_uses_attribute_watch_keys () =
  let conn, u = render_resource_fixture () in
  ignore u;
  let db = db_of conn in
  let resource_key =
    wire_of_edn "[:query {:kind :dsl :query \"(page Page)\"}]"
  in
  let r = call_resource db resource_key in
  check "dsl watch no graph" (not (wkey_has r.watch_keys (wkey [ kw "graph" ])));
  check "dsl watch block/name"
    (wkey_has r.watch_keys (wkey [ kw "attr"; kw "block/name" ]));
  check "dsl watch block/title"
    (wkey_has r.watch_keys (wkey [ kw "attr"; kw "block/title" ]))

let test_query_macro_property_aggregates () =
  let conn, u = render_resource_fixture () in
  tx conn
    (Printf.sprintf
       "[{:db/ident :user.property/Number :db/valueType :db.type/ref
          :db/cardinality :db.cardinality/one :logseq.property/type :number}
         {:db/ident :user.property/Decimal :db/valueType :db.type/ref
          :db/cardinality :db.cardinality/one :logseq.property/type :number}
         {:db/id -1 :logseq.property/value 12}
         {:db/id -2 :logseq.property/value 8}
         {:db/id -3 :logseq.property/value 12.5}
         {:block/uuid %s :user.property/Number -1 :user.property/Decimal -3}
         {:block/uuid %s :user.property/Number -2}]"
       (quid (u "resource-block")) (quid (u "reference-block")));
  let resource_key =
    wkey [ kw "query"
         ; Wire.Map
             [ kw "kind", kw "dsl"
             ; kw "query", Wire.String "(page \"Page Identity\")"
             ; kw "function-macros",
               Wire.Array
                 (List.map (fun x -> Wire.String x)
                   [ "(sum :Number)"; "{:total (sum :Number)}"; "#{(sum :Number)}"
                   ; "(sum :Decimal)"; "(average :Decimal)"
                   ; "(vector (min :Decimal) (max :Decimal))" ]) ] ]
  in
  let r = call_resource (db_of conn) resource_key in
  let check_result r expr expected =
    check expr
      (match get_in r.value [ kw "function-macros"; Wire.String expr ] with
       | Some actual -> wire_eq actual expected
       | None -> false)
  in
  check_result r "(sum :Number)" (Wire.Int 20);
  check_result r "{:total (sum :Number)}" (Wire.Map [ kw "total", Wire.Int 20 ]);
  check_result r "#{(sum :Number)}" (Wire.Set [ Wire.Int 20 ]);
  let row_count = Option.fold ~none:0 ~some:(fun rows -> List.length (Wire.as_seq rows))
      (get_in r.value [ kw "rows" ]) in
  check "query includes rows without Decimal" (row_count > 1);
  check_result r "(sum :Decimal)" (Wire.Float 12.5);
  check_result r "(average :Decimal)" (Wire.Float (12.5 /. float_of_int row_count));
  check_result r "(vector (min :Decimal) (max :Decimal))"
    (Wire.Array [ Wire.Nil; Wire.Float 12.5 ]);
  let advanced = call_resource (db_of conn)
      (wire_of_edn
         "[:query {:kind :datalog
                   :query [:find (pull ?b [*]) :where [?b :block/title \"Resource block\"]]
                   :function-macros [\"(sum :Number)\"]}]")
  in
  check_result advanced "(sum :Number)" (Wire.Int 12)

let test_query_macro_isolates_unserializable_result () =
  let conn, _ = render_resource_fixture () in
  let r = call_resource (db_of conn)
      (wire_of_edn
         "[:query {:kind :dsl :query \"\" :function-macros [\"(map inc)\" \"(count result)\"]}]")
  in
  check "invalid expression is isolated"
    (get_in r.value [ kw "function-macros"; Wire.String "(map inc)" ] = None);
  check "the next expression still completes"
    (match get_in r.value [ kw "function-macros"; Wire.String "(count result)" ] with
     | Some n -> wire_eq n (Wire.Int 0)
     | None -> false)

(* property-choices-resource-tracks-choice-entity-updates-test *)
let test_property_choices_resource_tracks_choice_entity_updates () =
  let conn = seeded_conn () in
  let property_uuid = next_uuid () in
  let choice_uuid = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:db/id -1 :block/uuid %s :block/tx-id 1 :block/title \"Priority\" :db/ident :user.property/priority :block/tags :logseq.class/Property}
         {:block/uuid %s :block/tx-id 1 :block/title \"High\" :block/closed-value-property -1 :block/order \"a0\"}]"
       (quid property_uuid) (quid choice_uuid));
  let db = db_of conn in
  let resource_key = wkey [ kw "property-choices"; wu property_uuid ] in
  let r = call_resource db resource_key in
  check "property-choices watch-keys"
    (wire_list_eq r.watch_keys
       [ wkey [ kw "entity"; wu property_uuid ]
       ; wkey [ kw "entity"; wu choice_uuid ]
       ; wkey [ kw "property-membership"; kw "block/closed-value-property" ] ]);
  check "property-choices value"
    (match r.value with
     | Wire.Array [ Wire.Map _ as choice ] ->
         slot_get (kw "block/title") choice = Some (Wire.String "High")
     | _ -> false)

let test_recycle_roots_same_timestamp () =
  let conn = seeded_conn () in
  let uuids = List.init 3 (fun _ -> next_uuid ()) in
  tx conn
    ("[" ^ String.concat " " (List.map (fun u ->
         Printf.sprintf "{:block/uuid %s :block/title \"Deleted together\" :logseq.property/deleted-at 2000}" (quid u)) uuids) ^ "]");
  let db = db_of conn in
  let r = call_resource db (wkey [ kw "recycle-roots" ]) in
  check "blocks deleted together keep their order"
    (List.map (slot_get (kw "block/uuid")) (match r.value with Wire.Array xs -> xs | _ -> [])
     = List.map (fun u -> Some (wu u)) uuids)

(* recycle-roots-resource-returns-newest-first-canonical-blocks-test *)
let test_recycle_roots_resource_returns_newest_first_canonical_blocks () =
  let conn = seeded_conn () in
  let older_uuid = next_uuid () in
  let newer_uuid = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:block/uuid %s :block/tx-id 1 :block/title \"Older recycled page\" :block/name \"older recycled page\" :block/tags :logseq.class/Page :logseq.property/deleted-at 1000}
         {:block/uuid %s :block/tx-id 1 :block/title \"Newer recycled block\" :logseq.property/deleted-at 2000}]"
       (quid older_uuid) (quid newer_uuid));
  let db = db_of conn in
  let r = call_resource db (wkey [ kw "recycle-roots" ]) in
  check "recycle-roots watch"
    (wire_list_eq r.watch_keys [ wkey [ kw "recycle-roots" ] ]);
  check "expired page keeps its delete action but cannot be restored"
    (match r.value with
     | Wire.Array [ block; page ] ->
         slot_get (kw "can-restore?") block = Some (Wire.Bool true)
         && slot_get (kw "can-restore?") page = Some (Wire.Bool false)
     | _ -> false);
  check "recycle-roots order"
    (match r.value with
     | Wire.Array [ Wire.Map _ as a; Wire.Map _ as b ] ->
         slot_get (kw "block/uuid") a = Some (wu newer_uuid)
         && slot_get (kw "block/uuid") b = Some (wu older_uuid)
     | _ -> false);
  (match r.value with
   | Wire.Array items | Wire.List items ->
       List.iter assert_canonical_block items
   | _ -> check "recycle-roots canonical blocks" false)

(* render-snapshots-validates-bounded-unique-requests-test *)
let test_render_snapshots_validates_bounded_unique_requests () =
  let conn, _ = render_resource_fixture () in
  let db = db_of conn in
  let mk_request resources =
    Wire.Map
      [ kw "blocks", Wire.Array []
      ; kw "children", Wire.Array []
      ; kw "resources", resources ]
  in
  let resources =
    List.init 25 (fun i ->
        wkey [ kw "page-identity"; Wire.String (Printf.sprintf "missing page %d" i) ])
  in
  let ok = Render_resource.render_snapshots db (mk_request (Wire.Array resources)) default_runtime in
  check "25 groups"
    (match Wire.get "groups" ok with
     | Some (Wire.Map gkvs) -> List.length gkvs = 25
     | _ -> false);
  let resource_key = wkey [ kw "page-identity"; Wire.String "page identity" ] in
  List.iter
    (fun (label, invalid_request) ->
      expect_thrown
        ("invalid request " ^ label)
        (fun () ->
          ignore
            (Render_resource.render_snapshots db invalid_request default_runtime)))
    [ "nil", mk_request Wire.Nil
    ; "empty", mk_request (Wire.Array [])
    ; "dup", mk_request (Wire.Array [ resource_key; resource_key ])
    ; ( "over-limit"
      , mk_request (Wire.Array (resources @ [ resource_key ])) ) ]

(* legacy-render-read-thread-apis-are-removed-test *)
let test_legacy_render_read_thread_apis_are_removed () =
  List.iter
    (fun api_key ->
      check
        ("legacy api absent " ^ api_key)
        (not (Dispatcher.registered api_key)))
    [ "thread-api/get-render-resource"; "thread-api/get-render-resources"
    ; "thread-api/get-canonical-blocks"; "thread-api/get-direct-children" ]

(* worker-exposes-one-normalized-render-snapshots-api-test *)
let test_worker_exposes_one_normalized_render_snapshots_api () =
  if not (Dispatcher.registered "thread-api/get-render-snapshots") then
    check "get-render-snapshots registered" false
  else (
    let conn, u = render_resource_fixture () in
    let db = db_of conn in
    let page_key = wkey [ kw "page-identity"; Wire.String "page identity" ] in
    let journals_key = wkey [ kw "journals" ] in
    let request =
      Wire.Map
        [ kw "blocks", Wire.Array [ wu (u "reference-block") ]
        ; kw "children", Wire.Array [ wu (u "journal-a") ]
        ; kw "resources", Wire.Array [ page_key; journals_key ] ]
    in
    register_conn conn;
    let response =
      await
        (Dispatcher.invoke "thread-api/get-render-snapshots"
           [ Wire.String test_repo; request ])
    in
    (match Wire.get "basis-rev" response with
     | Some (Wire.Int n) -> check "basis-rev" (n = db.max_tx)
     | _ -> check "basis-rev" false);
    let slots =
      match Wire.get "slots" response with
      | Some (Wire.Map kvs) -> Wire.Map kvs
      | _ -> Wire.Nil
    in
    let groups =
      match Wire.get "groups" response with
      | Some (Wire.Map kvs) -> kvs
      | _ -> []
    in
    check "group keys"
      (wire_list_eq (List.map fst groups)
         [ wkey [ kw "block"; wu (u "reference-block") ]
         ; wkey [ kw "children"; wu (u "journal-a") ]
         ; wkey [ kw "resource"; page_key ]
         ; wkey [ kw "resource"; journals_key ] ]);
    let block_slot = wkey [ kw "block"; wu (u "reference-block") ] in
    (match get_in slots [ block_slot; kw "value"; kw "block/uuid" ] with
     | Some (Wire.Uuid x) -> check "block slot uuid" (x = u "reference-block")
     | _ -> check "block slot uuid" false);
    (match slot_get block_slot slots with
     | Some (Wire.Map kvs) ->
         check "block slot only :value"
           (wire_list_eq (List.map fst kvs) [ kw "value" ])
     | _ -> check "block slot only :value" false);
    check "unrequested refs target absent"
      (not (wire_mem (wkey [ kw "block"; wu (u "resource-block") ]) slots));
    (match slot_get block_slot (Wire.Map groups) with
     | Some g ->
         check "block group self"
           (wire_list_eq (Wire.as_seq g)
              [ block_slot ])
     | None -> check "block group self" false);
    (match
       get_in slots [ wkey [ kw "children"; wu (u "journal-a") ]; kw "items" ]
     with
     | Some (Wire.Array _) | Some (Wire.List _) ->
         check "children items vector" true
     | _ -> check "children items vector" false);
    (match
       get_in slots [ wkey [ kw "resource"; page_key ]; kw "watch" ]
     with
     | Some watch ->
         let keys =
           match Wire.get "keys" watch with
           | Some w -> Wire.as_seq w
           | None -> []
         in
         check "page-identity watch keys"
           (wire_list_eq keys
              [ wkey [ kw "page-lookup"; Wire.String "page identity" ] ]);
         check "page-identity watch all? false"
           (Wire.get "all?" watch = Some (Wire.Bool false))
     | None -> check "page-identity watch" false);
    (match
       slot_get (wkey [ kw "resource"; journals_key ]) (Wire.Map groups)
     with
     | Some g ->
         check "journals group"
           (wire_list_eq (Wire.as_seq g)
              [ wkey [ kw "resource"; journals_key ] ])
     | None -> check "journals group" false);
    check "response transit"
      (try
         wire_eq
           (Transit_codec.of_string (Transit_codec.to_string response))
           response
       with _ -> false))

(* block-snapshot-dependencies-do-not-depend-on-batch-order-test
   — subs-loader patch assertions dropped (frontend-side, not ported). *)
let test_block_snapshot_dependencies_do_not_depend_on_batch_order () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let request blocks =
    Render_resource.render_snapshots db
      (Wire.Map
         [ kw "blocks", Wire.Array (List.map wu blocks)
         ; kw "children", Wire.Array []
         ; kw "resources", Wire.Array [] ])
      default_runtime
  in
  let reference_dependencies blocks =
    get_in (request blocks)
      [ kw "groups"; wkey [ kw "block"; wu (u "reference-block") ] ]
  in
  check "batch-order stable"
    (wire_eq_opt
       (reference_dependencies [ u "reference-block"; u "resource-block" ])
       (reference_dependencies [ u "resource-block"; u "reference-block" ]));
  (match
     reference_dependencies [ u "resource-block"; u "reference-block" ]
   with
   | Some g ->
       check "root group owns only itself"
         (wire_list_eq (Wire.as_seq g)
            [ wkey [ kw "block"; wu (u "reference-block") ] ])
   | None -> check "root group owns only itself" false)

(* render-snapshots-thread-api-fails-fast-without-a-database-test *)
let test_render_snapshots_thread_api_fails_fast_without_a_database () =
  if not (Dispatcher.registered "thread-api/get-render-snapshots") then
    check "get-render-snapshots registered" false
  else
    let request =
      Wire.Map
        [ kw "blocks", Wire.Array []
        ; kw "children", Wire.Array []
        ; kw "resources", Wire.Array [ wkey [ kw "journals" ] ] ]
    in
    check "missing db error"
      (try
         ignore
           (await
              (Dispatcher.invoke "thread-api/get-render-snapshots"
                 [ Wire.String "render-resource-missing-repo"; request ]));
         false
       with
       | Dispatcher.Exn_info (msg, _) -> msg = "Missing renderer snapshot database"
       | _ -> false)

(* page-identity-resource-resolves-only-the-page-uuid-test *)
let test_page_identity_resource_resolves_only_the_page_uuid () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key = wkey [ kw "page-identity"; Wire.String "page identity" ] in
  assert_resource_envelope db resource_key
    [ wkey [ kw "page-lookup"; Wire.String "page identity" ] ]
    (wu (u "page"))
    (call_resource db resource_key)

(* sidebar-page-resources-track-favorites-status-and-recent-page-content-test *)
let test_sidebar_page_resources () =
  let conn = seeded_conn () in
  let favorite_page =
    match Ldb.get_page (db_of conn) (String "$$$favorites") with
    | Some p -> p
    | None ->
        let fav_uuid = next_uuid () in
        tx conn
          (Printf.sprintf
             "[{:block/uuid %s :block/tx-id 1 :block/title \"$$$favorites\" :block/name \"$$$favorites\"}]"
             (quid fav_uuid));
        (match Ldb.get_page (db_of conn) (String "$$$favorites") with
         | Some p -> p
         | None -> Alcotest.fail "missing favorites page")
  in
  let favorite_page_id = favorite_page.id in
  let favorite_page_uuid =
    match Ldb.value favorite_page "block/uuid" with
    | Some (Uuid u) -> u
    | _ -> Alcotest.fail "favorites page uuid"
  in
  let first_page_uuid = next_uuid () in
  let second_page_uuid = next_uuid () in
  let favorite_block_uuid = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:db/id -1 :block/uuid %s :block/tx-id 2 :block/title \"First\" :block/name \"first\" :block/tags :logseq.class/Page}
         {:db/id -2 :block/uuid %s :block/tx-id 2 :block/title \"Second\" :block/name \"second\" :block/tags :logseq.class/Page}
         {:block/uuid %s :block/tx-id 2 :block/title \"\" :block/link -1 :block/page %d :block/parent %d :block/order \"a0\"}]"
       (quid first_page_uuid) (quid second_page_uuid)
       (quid favorite_block_uuid) favorite_page_id favorite_page_id);
  let db = db_of conn in
  let first_page_id = entity_id db first_page_uuid in
  let second_page_id = entity_id db second_page_uuid in
  let page_tag =
    match Datascript.entity db (Ident "logseq.class/Page") with
    | Some e -> select_keys_wire e [ "db/id"; "db/ident"; "logseq.property/icon" ]
    | None -> Wire.Nil
  in
  let page_summary id uuid_s title name =
    Wire.Map
      [ kw "db/id", Wire.Int id
      ; kw "block/uuid", wu uuid_s
      ; kw "block/title", Wire.String title
      ; kw "block/raw-title", Wire.String title
      ; kw "block/name", Wire.String name
      ; kw "block/tags", Wire.Array [ page_tag ] ]
  in
  let favorites_response =
    call_resource db (wkey [ kw "favorites" ])
  in
  assert_resource_envelope db
    (wkey [ kw "favorites" ])
    [ wkey [ kw "children"; wu favorite_page_uuid ]
    ; wkey [ kw "attr"; kw "block/link" ]
    ; wkey [ kw "entity"; wu first_page_uuid ] ]
    (Wire.Array [ page_summary first_page_id first_page_uuid "First" "first" ])
    favorites_response;
  let status_response =
    call_resource db (wkey [ kw "favorite-status"; wu first_page_uuid ])
  in
  assert_resource_envelope db
    (wkey [ kw "favorite-status"; wu first_page_uuid ])
    [ wkey [ kw "children"; wu favorite_page_uuid ]
    ; wkey [ kw "attr"; kw "block/link" ] ]
    (Wire.Bool true) status_response;
  let recent_response =
    call_resource db
      (wkey
         [ kw "recent-pages"
         ; Wire.Array [ Wire.Int second_page_id; Wire.Int first_page_id ] ])
  in
  assert_resource_envelope db
    (wkey
       [ kw "recent-pages"
       ; Wire.Array [ Wire.Int second_page_id; Wire.Int first_page_id ] ])
    [ wkey [ kw "entity"; wu first_page_uuid ]
    ; wkey [ kw "entity"; wu second_page_uuid ] ]
    (Wire.Array
       [ page_summary second_page_id second_page_uuid "Second" "second"
       ; page_summary first_page_id first_page_uuid "First" "first" ])
    recent_response

(* favorites-resource-dedupes-pages-linked-twice-test — master #8596. *)
let test_favorites_resource_dedupes_pages_linked_twice () =
  let conn = seeded_conn () in
  let favorite_page =
    match Ldb.get_page (db_of conn) (String "$$$favorites") with
    | Some p -> p
    | None ->
        let fav_uuid = next_uuid () in
        tx conn
          (Printf.sprintf
             "[{:block/uuid %s :block/tx-id 1 :block/title \"$$$favorites\" :block/name \"$$$favorites\"}]"
             (quid fav_uuid));
        (match Ldb.get_page (db_of conn) (String "$$$favorites") with
         | Some p -> p
         | None -> Alcotest.fail "missing favorites page")
  in
  let page_uuid = next_uuid () in
  let favorite_block_a = next_uuid () in
  let favorite_block_b = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:db/id -1 :block/uuid %s :block/tx-id 2 :block/title \"Foo\" :block/name \"foo\" :block/tags :logseq.class/Page}
         {:block/uuid %s :block/tx-id 2 :block/title \"\" :block/link -1 :block/page %d :block/parent %d :block/order \"a0\"}
         {:block/uuid %s :block/tx-id 2 :block/title \"\" :block/link -1 :block/page %d :block/parent %d :block/order \"a1\"}]"
       (quid page_uuid) (quid favorite_block_a) favorite_page.id favorite_page.id
       (quid favorite_block_b) favorite_page.id favorite_page.id);
  let r = call_resource (db_of conn) (wkey [ kw "favorites" ]) in
  match r.value with
  | Wire.Array rows ->
      check "duplicate favorite target emitted once"
        (List.length rows = 1
         && (match rows with
             | [ row ] -> slot_get (kw "block/uuid") row = Some (wu page_uuid)
             | _ -> false))
  | _ -> check "favorites rows" false

(* missing-page-identity-keeps-a-creation-watch-key-test *)
let test_missing_page_identity_keeps_a_creation_watch_key () =
  let conn, _ = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "page-identity"; Wire.String "missing page" ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "page-lookup"; Wire.String "missing page" ] ]
    Wire.Nil (call_resource db resource_key)

(* page-preview-source-resource-resolves-aliases-to-one-uuid-test *)
let test_page_preview_source_resolves_aliases () =
  let conn, u = render_resource_fixture () in
  let source_uuid = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:db/id -100 :block/uuid %s :block/tx-id 21 :block/title \"Alias source\" :block/name \"alias source\" :block/tags :logseq.class/Page :block/alias [:block/uuid %s]}]"
       (quid source_uuid) (quid (u "page")));
  let db = db_of conn in
  let resource_key = wkey [ kw "page-preview-source"; wu (u "page") ] in
  assert_resource_envelope db resource_key
    [ wkey [ kw "entity"; wu (u "page") ]
    ; wkey [ kw "attr"; kw "block/alias" ] ]
    (wu source_uuid) (call_resource db resource_key)

(* page-preview-source-resource-keeps-the-page-without-an-alias-test *)
let test_page_preview_source_keeps_page_without_alias () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key = wkey [ kw "page-preview-source"; wu (u "journal-a") ] in
  assert_resource_envelope db resource_key
    [ wkey [ kw "entity"; wu (u "journal-a") ]
    ; wkey [ kw "attr"; kw "block/alias" ] ]
    (wu (u "journal-a")) (call_resource db resource_key)

(* breadcrumbs: (attr * value) list list -> wire *)
let crumbs_wire crumbs : Wire.t =
  Wire.Array
    (List.map
       (fun crumb ->
         Wire.Map
           (List.map (fun (a, v) -> (kw a, Ds_wire.transit_of_value v)) crumb))
       crumbs)

let crumb_title (crumb : (attr * value) list) : string option =
  match List.assoc_opt "block/title" crumb with
  | Some (String t) -> Some t
  | _ -> None

(* block-breadcrumb-resource-returns-only-ordered-uuids-test *)
let test_block_breadcrumb_resource_returns_only_ordered_uuids () =
  let conn, u = render_resource_fixture () in
  let parent_a = next_uuid () in
  let parent_b = next_uuid () in
  let target = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:db/id -101 :block/uuid %s :block/tx-id 21 :block/title \"Parent A\" :block/page %s :block/parent %s :block/order \"x0\"}
         {:db/id -102 :block/uuid %s :block/tx-id 21 :block/title \"Parent B\" :block/page %s :block/parent -101 :block/order \"x1\"}
         {:db/id -103 :block/uuid %s :block/tx-id 21 :block/title \"Target\" :block/page %s :block/parent -102 :block/order \"x2\" :logseq.property/created-from-property %s}]"
       (quid parent_a) (uref (u "page")) (uref (u "page"))
       (quid parent_b) (uref (u "page"))
       (quid target) (uref (u "page")) (uref (u "positioned-property")));
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-breadcrumb"; wu target; Wire.Int 16 ]
  in
  let target_block =
    Option.get
      (Datascript.entity db (Lookup_ref ("block/uuid", Uuid target)))
  in
  let ancestors =
    Block_breadcrumb.block_breadcrumb ~depth:16 db
      (Entity_view.of_entity target_block)
  in
  check "breadcrumb titles"
    (List.filter_map crumb_title (list_take 3 ancestors)
     = [ "Page Identity"; "Parent A"; "Parent B" ]);
  let expected =
    Wire.Map
      [ kw "target-uuid", wu target
      ; ( kw "ancestor-uuids"
        , Wire.Array
            [ wu (u "page"); wu parent_a; wu parent_b
            ; wu (u "positioned-property") ] )
      ; kw "ancestors", crumbs_wire ancestors
      ; kw "ref-titles", Wire.Map [] ]
  in
  let r = call_resource db resource_key in
  assert_resource_envelope db resource_key
    [ wkey [ kw "entity"; wu target ]
    ; wkey [ kw "entity"; wu (u "page") ]
    ; wkey [ kw "entity"; wu parent_a ]
    ; wkey [ kw "entity"; wu parent_b ]
    ; wkey [ kw "entity"; wu (u "positioned-property") ] ]
    expected r;
  (match slot_get (kw "ancestor-uuids") r.value with
   | Some w ->
       check "ancestor-uuids all uuid"
         (let xs = Wire.as_seq w in
          xs <> []
          && List.for_all (function Wire.Uuid _ -> true | _ -> false) xs)
   | None -> check "ancestor-uuids all uuid" false);
  (match slot_get (kw "ancestors") r.value with
   | Some (Wire.Array xs) ->
       check "ancestor titles"
         (List.filter_map
            (fun m -> slot_get (kw "block/title") m)
            xs
          |> List.map (function Wire.String s -> s | _ -> "")
          = [ "Page Identity"; "Parent A"; "Parent B"; "Positioned" ])
   | _ -> check "ancestor titles" false)

(* block-breadcrumb-resource-honors-the-requested-depth-test *)
let test_block_breadcrumb_resource_honors_requested_depth () =
  let conn, u = render_resource_fixture () in
  let parent_a = next_uuid () in
  let parent_b = next_uuid () in
  let target = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:db/id -104 :block/uuid %s :block/tx-id 21 :block/title \"Parent A\" :block/page %s :block/parent %s :block/order \"y0\"}
         {:db/id -105 :block/uuid %s :block/tx-id 21 :block/title \"Parent B\" :block/page %s :block/parent -104 :block/order \"y1\"}
         {:db/id -106 :block/uuid %s :block/tx-id 21 :block/title \"Target\" :block/page %s :block/parent -105 :block/order \"y2\"}]"
       (quid parent_a) (uref (u "page")) (uref (u "page"))
       (quid parent_b) (uref (u "page"))
       (quid target) (uref (u "page")));
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-breadcrumb"; wu target; Wire.Int 1 ]
  in
  let target_block =
    Option.get (Datascript.entity db (Lookup_ref ("block/uuid", Uuid target)))
  in
  let ancestors =
    Block_breadcrumb.block_breadcrumb ~depth:1 db
      (Entity_view.of_entity target_block)
  in
  let expected =
    Wire.Map
      [ kw "target-uuid", wu target
      ; kw "ancestor-uuids", Wire.Array [ wu (u "page"); wu parent_b ]
      ; kw "ancestors", crumbs_wire ancestors
      ; kw "ref-titles", Wire.Map [] ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "entity"; wu target ]
    ; wkey [ kw "entity"; wu (u "page") ]
    ; wkey [ kw "entity"; wu parent_b ] ]
    expected (call_resource db resource_key)

(* block-breadcrumb-resource-includes-ref-titles-and-exact-watch-keys-test *)
let test_block_breadcrumb_resource_includes_ref_titles () =
  let conn, u = render_resource_fixture () in
  let ref_uuid = next_uuid () in
  let parent_uuid = next_uuid () in
  let target_uuid = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:db/id -107 :block/uuid %s :block/tx-id 21 :block/title \"Referenced title\"}
         {:db/id -108 :block/uuid %s :block/tx-id 21 :block/title \"See [[%s]]\" :block/page %s :block/parent %s :block/order \"z0\" :block/refs -107}
         {:db/id -109 :block/uuid %s :block/tx-id 21 :block/title \"Target\" :block/page %s :block/parent -108 :block/order \"z1\"}]"
       (quid ref_uuid) (quid parent_uuid) ref_uuid (uref (u "page"))
       (uref (u "page")) (quid target_uuid) (uref (u "page")));
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-breadcrumb"; wu target_uuid; Wire.Int 1 ]
  in
  let target_block =
    Option.get
      (Datascript.entity db (Lookup_ref ("block/uuid", Uuid target_uuid)))
  in
  let ancestors =
    Block_breadcrumb.block_breadcrumb ~depth:1 db
      (Entity_view.of_entity target_block)
  in
  let expected =
    Wire.Map
      [ kw "target-uuid", wu target_uuid
      ; kw "ancestor-uuids", Wire.Array [ wu (u "page"); wu parent_uuid ]
      ; kw "ancestors", crumbs_wire ancestors
      ; kw "ref-titles", Wire.Map [ wu ref_uuid, Wire.String "Referenced title" ] ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "entity"; wu target_uuid ]
    ; wkey [ kw "entity"; wu (u "page") ]
    ; wkey [ kw "entity"; wu parent_uuid ]
    ; wkey [ kw "entity"; wu ref_uuid ] ]
    expected (call_resource db resource_key);
  tx conn
    (Printf.sprintf
       "[{:db/id [:block/uuid %s] :block/tx-id 22 :block/title \"Updated title\"}]"
       (quid ref_uuid));
  (match
     get_in
       (call_resource (db_of conn) resource_key).value
       [ kw "ref-titles"; wu ref_uuid ]
   with
   | Some (Wire.String "Updated title") -> check "updated ref title" true
   | _ -> check "updated ref title" false)

(* block-breadcrumb-resource-resolves-title-only-uuid-refs-test *)
let test_block_breadcrumb_resource_resolves_title_only_uuid_refs () =
  let conn, u = render_resource_fixture () in
  let leaf_uuid = next_uuid () in
  let inner_uuid = next_uuid () in
  let parent_uuid = next_uuid () in
  let nested_parent_uuid = next_uuid () in
  let target_uuid = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:db/id -110 :block/uuid %s :block/tx-id 21 :block/title \"foo\"}
         {:db/id -111 :block/uuid %s :block/tx-id 21 :block/title \"[[%s]] bar\" :block/refs -110}
         {:db/id -112 :block/uuid %s :block/tx-id 21 :block/title \"[[[[%s]] bar]] nested\" :block/page %s :block/parent %s :block/order \"n0\" :block/refs -111}
         {:db/id -113 :block/uuid %s :block/tx-id 21 :block/title \"[[%s]] deeper\" :block/page %s :block/parent -112 :block/order \"n1\" :block/refs -111}
         {:db/id -114 :block/uuid %s :block/tx-id 21 :block/title \"Target\" :block/page %s :block/parent -113 :block/order \"n2\"}]"
       (quid leaf_uuid) (quid inner_uuid) leaf_uuid (quid parent_uuid)
       leaf_uuid (uref (u "page")) (uref (u "page"))
       (quid nested_parent_uuid) inner_uuid (uref (u "page"))
       (quid target_uuid) (uref (u "page")));
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-breadcrumb"; wu target_uuid; Wire.Int 16 ]
  in
  let target_block =
    Option.get
      (Datascript.entity db (Lookup_ref ("block/uuid", Uuid target_uuid)))
  in
  let ancestors =
    Block_breadcrumb.block_breadcrumb ~depth:16 db
      (Entity_view.of_entity target_block)
  in
  let expected =
    Wire.Map
      [ kw "target-uuid", wu target_uuid
      ; ( kw "ancestor-uuids"
        , Wire.Array
            [ wu (u "page"); wu parent_uuid; wu nested_parent_uuid ] )
      ; kw "ancestors", crumbs_wire ancestors
      ; ( kw "ref-titles"
        , Wire.Map
            [ wu leaf_uuid, Wire.String "foo"
            ; wu inner_uuid, Wire.String (Printf.sprintf "[[%s]] bar" leaf_uuid) ] ) ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "entity"; wu target_uuid ]
    ; wkey [ kw "entity"; wu (u "page") ]
    ; wkey [ kw "entity"; wu parent_uuid ]
    ; wkey [ kw "entity"; wu nested_parent_uuid ]
    ; wkey [ kw "entity"; wu leaf_uuid ]
    ; wkey [ kw "entity"; wu inner_uuid ] ]
    expected (call_resource db resource_key)

(* block-breadcrumb-resource-resolves-uuids-inside-ref-titles-test *)
let test_block_breadcrumb_resource_resolves_uuids_inside_ref_titles () =
  let conn, u = render_resource_fixture () in
  let leaf_uuid = next_uuid () in
  let ref_uuid = next_uuid () in
  let ancestor_uuid = next_uuid () in
  let target_uuid = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:db/id -110 :block/uuid %s :block/tx-id 21 :block/title \"foo\"}
         {:db/id -111 :block/uuid %s :block/tx-id 21 :block/title \"[[%s]] bar\" :block/refs -110}
         {:db/id -112 :block/uuid %s :block/tx-id 21 :block/title \"[[%s]] nested\" :block/page %s :block/parent %s :block/order \"n0\" :block/refs -111}
         {:db/id -113 :block/uuid %s :block/tx-id 21 :block/title \"Target\" :block/page %s :block/parent -112 :block/order \"n1\"}]"
       (quid leaf_uuid) (quid ref_uuid) leaf_uuid (quid ancestor_uuid)
       ref_uuid (uref (u "page")) (uref (u "page")) (quid target_uuid)
       (uref (u "page")));
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-breadcrumb"; wu target_uuid; Wire.Int 16 ]
  in
  let target_block =
    Option.get
      (Datascript.entity db (Lookup_ref ("block/uuid", Uuid target_uuid)))
  in
  let ancestors =
    Block_breadcrumb.block_breadcrumb ~depth:16 db
      (Entity_view.of_entity target_block)
  in
  let expected =
    Wire.Map
      [ kw "target-uuid", wu target_uuid
      ; ( kw "ancestor-uuids"
        , Wire.Array [ wu (u "page"); wu ancestor_uuid ] )
      ; kw "ancestors", crumbs_wire ancestors
      ; ( kw "ref-titles"
        , Wire.Map
            [ wu leaf_uuid, Wire.String "foo"
            ; wu ref_uuid, Wire.String (Printf.sprintf "[[%s]] bar" leaf_uuid) ] ) ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "entity"; wu target_uuid ]
    ; wkey [ kw "entity"; wu (u "page") ]
    ; wkey [ kw "entity"; wu ancestor_uuid ]
    ; wkey [ kw "entity"; wu leaf_uuid ]
    ; wkey [ kw "entity"; wu ref_uuid ] ]
    expected (call_resource db resource_key)

(* page-identity-resource-resolves-names-containing-uuid-refs-test *)
let test_page_identity_resource_resolves_names_containing_uuid_refs () =
  let conn = seeded_conn () in
  let leaf_uuid = next_uuid () in
  let inner_uuid = next_uuid () in
  (* nested page-ref names keep their inner ref uuid-substituted:
     "[[foo]] bar" is stored as "[[<leaf-uuid>]] bar". *)
  tx conn
    (Printf.sprintf
       "[{:db/id -1 :block/uuid %s :block/tx-id 1 :block/title \"foo\" :block/name \"foo\"}
         {:db/id -2 :block/uuid %s :block/tx-id 1 :block/title \"[[%s]] bar\" :block/name \"[[%s]] bar\" :block/refs -1}]"
       (quid leaf_uuid) (quid inner_uuid) leaf_uuid leaf_uuid);
  let db = db_of conn in
  let name = Printf.sprintf "[[%s]] bar" leaf_uuid in
  let resource_key = wkey [ kw "page-identity"; Wire.String name ] in
  assert_resource_envelope db resource_key
    [ wkey [ kw "page-lookup"; Wire.String name ] ]
    (wu inner_uuid)
    (call_resource db resource_key)

(* block-breadcrumb-resource-returns-empty-payload-for-missing-blocks-test *)
let test_block_breadcrumb_resource_returns_empty_payload_for_missing () =
  let conn, _ = render_resource_fixture () in
  let db = db_of conn in
  let missing = next_uuid () in
  let resource_key =
    wkey [ kw "block-breadcrumb"; wu missing; Wire.Int 16 ]
  in
  let expected =
    Wire.Map
      [ kw "target-uuid", wu missing
      ; kw "ancestor-uuids", Wire.Array []
      ; kw "ancestors", Wire.Array []
      ; kw "ref-titles", Wire.Map [] ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "entity"; wu missing ] ]
    expected (call_resource db resource_key)

(* block-breadcrumb-keeps-root-first-order-when-zoomed-into-nested-page-block-test *)
let test_block_breadcrumb_keeps_root_first_order () =
  let conn = seeded_conn () in
  let library =
    match Ldb.get_built_in_page (db_of conn) "Library" with
    | Some e -> e
    | None -> Alcotest.fail "Built-in Library page is required"
  in
  let library_uuid =
    match Ldb.value library "block/uuid" with
    | Some (Uuid u) -> u
    | _ -> Alcotest.fail "library uuid"
  in
  let some_page = next_uuid () in
  let test_a = next_uuid () in
  let test_b = next_uuid () in
  let test_c = next_uuid () in
  let inner = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:db/id -1 :block/uuid %s :block/tx-id 21 :block/title \"some page\" :block/name \"some page\" :block/tags :logseq.class/Page :block/parent %d}
         {:db/id -2 :block/uuid %s :block/tx-id 21 :block/title \"test a\" :block/name \"test a\" :block/tags :logseq.class/Page :block/parent -1}
         {:db/id -3 :block/uuid %s :block/tx-id 21 :block/title \"test b\" :block/name \"test b\" :block/tags :logseq.class/Page :block/parent -2}
         {:db/id -4 :block/uuid %s :block/tx-id 21 :block/title \"test c\" :block/page -3 :block/parent -3 :block/order \"a0\"}
         {:db/id -5 :block/uuid %s :block/tx-id 21 :block/title \"inner\" :block/page -3 :block/parent -4 :block/order \"a1\"}]"
       (quid some_page) library.id (quid test_a) (quid test_b)
       (quid test_c) (quid inner));
  let db = db_of conn in
  let ent u = Option.get (Datascript.entity db (Lookup_ref ("block/uuid", Uuid u))) in
  let page_ancestors =
    Block_breadcrumb.block_breadcrumb db (Entity_view.of_entity (ent test_b))
  in
  let zoomed_ancestors =
    Block_breadcrumb.block_breadcrumb db (Entity_view.of_entity (ent test_c))
  in
  let depth_limited =
    Block_breadcrumb.block_breadcrumb ~depth:1 db
      (Entity_view.of_entity (ent inner))
  in
  check "page ancestors root-first"
    (List.filter_map crumb_title page_ancestors
     = [ "Library"; "some page"; "test a" ]);
  check "zoomed ancestors root-first"
    (List.filter_map crumb_title zoomed_ancestors
     = [ "Library"; "some page"; "test a"; "test b" ]);
  check "truncated prepends page"
    (List.filter_map crumb_title depth_limited = [ "test b"; "test c" ]);
  let resource_key =
    wkey [ kw "block-breadcrumb"; wu test_c; Wire.Int 16 ]
  in
  let expected =
    Wire.Map
      [ kw "target-uuid", wu test_c
      ; ( kw "ancestor-uuids"
        , Wire.Array [ wu library_uuid; wu some_page; wu test_a; wu test_b ] )
      ; kw "ancestors", crumbs_wire zoomed_ancestors
      ; kw "ref-titles", Wire.Map [] ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "entity"; wu test_c ]
    ; wkey [ kw "entity"; wu library_uuid ]
    ; wkey [ kw "entity"; wu some_page ]
    ; wkey [ kw "entity"; wu test_a ]
    ; wkey [ kw "entity"; wu test_b ] ]
    expected (call_resource db resource_key)

(* journals-resource-returns-only-ordered-uuids-test *)
let test_journals_resource_returns_only_ordered_uuids () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let r = call_resource db (wkey [ kw "journals" ]) in
  check "journals value"
    (wire_eq r.value (Wire.Array [ wu (u "journal-b"); wu (u "journal-a") ]));
  let no_slot k = not (wire_mem k (Wire.Map r.slots_all)) in
  check "no block slot journal-b"
    (no_slot (wkey [ kw "block"; wu (u "journal-b") ]));
  check "no block slot journal-a"
    (no_slot (wkey [ kw "block"; wu (u "journal-a") ]));
  check "no children slot journal-b"
    (no_slot (wkey [ kw "children"; wu (u "journal-b") ]));
  check "no children slot journal-a"
    (no_slot (wkey [ kw "children"; wu (u "journal-a") ]));
  check "no block slot journal-child-a"
    (no_slot (wkey [ kw "block"; wu (u "journal-child-a") ]));
  check "no block slot journal-grandchild"
    (no_slot (wkey [ kw "block"; wu (u "journal-grandchild") ]));
  check "journals watch"
    (wire_list_eq r.watch_keys [ wkey [ kw "journals" ] ]);
  check "journals transit"
    (try
       wire_eq (Transit_codec.of_string (Transit_codec.to_string r.raw)) r.raw
     with _ -> false)

(* journals-resource-does-not-prewarm-roots-test *)
let test_journals_resource_does_not_prewarm_roots () =
  let conn = seeded_conn () in
  let journals =
    List.init 60 (fun index ->
        Printf.sprintf
          "{:block/uuid %s :block/tx-id 1 :block/title \"Journal %d\" :block/name \"journal %d\" :block/journal-day %d :block/tags :logseq.class/Journal}"
          (quid (next_uuid ())) index index
          (20200101 + (100 * (index / 28)) + (index mod 28)))
  in
  tx conn ("[" ^ String.concat "\n" journals ^ "]");
  let db = db_of conn in
  let r = call_resource db (wkey [ kw "journals" ]) in
  check "60 journals"
    (match r.value with
     | Wire.Array xs -> List.length xs = 60
     | _ -> false);
  check "no block slots"
    (List.for_all
       (fun (k, _) ->
         match k with Wire.Array (Wire.Keyword "block" :: _) -> false | _ -> true)
       r.slots_all)

(* journal-bundle-resource-is-removed-test *)
let test_journal_bundle_resource_is_removed () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "journal-bundle"; wu (u "journal-a") ]
  in
  expect_exn_msg "journal-bundle removed" "Unknown renderer resource key"
    (fun () -> ignore (call_resource_raw db resource_key))

(* canonical-visible-blocks-keep-properties-without-preloading-breadcrumbs-test *)
let test_canonical_visible_blocks_keep_properties () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let positioned_property_id =
    entity_id db (u "positioned-property")
  in
  tx conn
    (Printf.sprintf "[[:db/add %d :block/tx-id 20]]" positioned_property_id);
  let db = db_of conn in
  let response =
    Render_snapshot.canonical_blocks db [ wu (u "resource-block") ]
  in
  let target =
    get_in response [ kw "blocks"; wu (u "resource-block") ]
  in
  check "no sibling positioned snapshot"
    (get_in response [ kw "blocks"; wu (u "positioned-property") ] = None);
  (match target with
   | Some t -> (
       match get_in t [ kw "block.temp/positioned-properties"; kw "block-right" ] with
       | Some w ->
           let ok =
             match Wire.as_seq w with
             | [ Wire.Map _ as prop ] ->
                 slot_get (kw "block/uuid") prop
                 = Some (wu (u "positioned-property"))
             | _ -> false
           in
           check "positioned chips" ok
       | None -> check "positioned chips" false);
       check "property value on row"
         (slot_get (kw "user.property/positioned") t
          = Some (Wire.String "right"));
       check "no breadcrumb preload"
         (slot_get (kw "block.temp/breadcrumb") t = None)
   | None ->
       check "positioned chips" false;
       check "property value on row" false;
       check "no breadcrumb preload" false);
  check "canonical transit"
    (try
       wire_eq
         (Transit_codec.of_string (Transit_codec.to_string response))
         response
     with _ -> false)

(* block-reactions-resource-returns-final-render-summary-test *)
let test_block_reactions_resource_returns_final_render_summary () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-reactions"; wu (u "reaction-target"); wu (u "creator-a") ]
  in
  let expected =
    Wire.Array
      [ Wire.Map
          [ kw "emoji-id", Wire.String "thumbsup"
          ; kw "count", Wire.Int 2
          ; kw "reacted-by-me?", Wire.Bool true
          ; kw "usernames"
          , Wire.Array [ Wire.String "Alpha"; Wire.String "Zed" ] ] ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "reactions"; wu (u "reaction-target") ]
    ; wkey [ kw "entity"; wu (u "creator-a") ]
    ; wkey [ kw "entity"; wu (u "creator-b") ] ]
    expected (call_resource db resource_key)

(* block-display-properties-resource-returns-only-normalized-entity-identities-test *)
let test_display_text_outline () =
  let conn, u = render_resource_fixture () in
  let value = next_uuid () and first = next_uuid () and last = next_uuid () in
  let tag = next_uuid () in
  tx conn (Printf.sprintf
    "[{:db/id -100 :db/ident :user.property/details :block/uuid %s :block/title \"Details\" :block/tags :logseq.class/Property :db/valueType :db.type/ref :db/cardinality :db.cardinality/many :logseq.property/type :default}
      {:db/id -106 :db/ident :user.class/issue :block/uuid %s :block/title \"Bug report\" :block/tags :logseq.class/Tag}
      {:db/id -101 :block/uuid %s :block/title \"Root\" :block/order \"b0\" :logseq.property/created-from-property -100}
      {:db/id -102 :block/uuid %s :block/title \"Last\" :block/parent -101 :block/order \"z0\"}
      {:db/id -103 :block/uuid %s :block/title \"First\" :block/parent -101 :block/order \"a0\" :block/tags -106}
      {:db/id -104 :block/uuid %s :block/title \"Private\" :block/parent -101 :logseq.property/created-from-property -100}
      {:db/id -105 :block/uuid %s :block/title \"Deleted\" :block/parent -101 :logseq.property/deleted-at 2000}]"
    (quid (next_uuid ())) (quid tag) (quid value) (quid last) (quid first)
    (quid (next_uuid ())) (quid (next_uuid ())));
  let db = db_of conn in
  let cache = Render_snapshot.new_batch_cache () in
  let render ident uuid =
    let block = Option.get (Datascript.entity db (Lookup_ref ("block/uuid", Uuid uuid))) in
    let summary = Plain_value.ref_value_summary db block.id in
    let row = Option.get (Display_properties.display_property_row ~cache db ident (Wire.Set [summary])) in
    match slot_get (kw "value") row with
    | Some (Wire.Set [root]) -> root
    | _ -> Alcotest.fail "Expected one property value" in
  let details = render "user.property/details" value in
  Alcotest.(check bool) "preserves the value's own order" true
    (slot_get (kw "block/order") details = Some (Wire.String "b0"));
  Alcotest.(check bool) "children follow outline order without hidden or deleted blocks" true
    (match slot_get (kw "block/children") details with
     | Some (Wire.Array rows) -> List.map Plain_value.ref_uuid rows = [Some (wu first); Some (wu last)]
     | _ -> false);
  Alcotest.(check bool) "child tags carry their display title and link target" true
    (match slot_get (kw "block/children") details with
     | Some (Wire.Array (child :: _)) ->
         (match slot_get (kw "block/tags") child with
          | Some (Wire.Array [chip]) ->
              slot_get (kw "block/title") chip = Some (Wire.String "Bug report")
              && Plain_value.ref_uuid chip = Some (wu tag)
          | _ -> false)
     | _ -> false);
  List.iter (fun (ident, uuid) ->
    Alcotest.(check bool) "references do not expand other outlines" true
      (slot_get (kw "block/children") (render ident uuid) = None))
    ["user.property/display", value; "user.property/details", u "page"]

let test_block_display_properties_returns_normalized_identities () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let description_property_uuid =
    match Datascript.entity db (Ident "logseq.property/description") with
    | Some e -> (
        match Ldb.value e "block/uuid" with
        | Some (Uuid x) -> x
        | _ -> Alcotest.fail "description uuid")
    | None -> Alcotest.fail "missing logseq.property/description"
  in
  let class_properties_property_uuid =
    match Datascript.entity db (Ident "logseq.property.class/properties") with
    | Some e -> (
        match Ldb.value e "block/uuid" with
        | Some (Uuid x) -> x
        | _ -> Alcotest.fail "class/properties uuid")
    | None -> Alcotest.fail "missing logseq.property.class/properties"
  in
  let resource_key =
    wkey
      [ kw "block-display-properties"; wu (u "resource-block")
      ; default_display_context ]
  in
  let expected =
    Wire.Map
      [ ( kw "full-properties"
        , Wire.Array
            [ Wire.Map
                [ kw "property-uuid", wu (u "display-property")
                ; kw "property-ident", kw "user.property/display"
                ; kw "value", wu (u "property-value")
                ; ( kw "closed-value-uuids"
                  , Wire.Array [ wu (u "closed-value") ] ) ] ] )
      ; ( kw "hidden-properties"
        , Wire.Array
            [ Wire.Map
                [ kw "property-uuid", wu (u "hidden-property")
                ; kw "property-ident", kw "user.property/hidden"
                ; kw "value", Wire.String "secret" ] ] )
      ; kw "description-property-uuid", wu description_property_uuid
      ; kw "class-properties-property-uuid", wu class_properties_property_uuid ]
  in
  let r = call_resource db resource_key in
  assert_resource_envelope db resource_key
    [ wkey [ kw "display-properties"; wu (u "resource-block") ]
    ; wkey [ kw "class-tree" ]
    ; wkey [ kw "property-config" ]
    ; wkey [ kw "entity"; wu (u "display-property") ]
    ; wkey [ kw "entity"; wu (u "hidden-property") ]
    ; wkey [ kw "entity"; wu (u "property-value") ]
    ; wkey [ kw "entity"; wu (u "closed-value") ]
    ; wkey [ kw "property-membership"; kw "block/closed-value-property" ] ]
    expected r;
  let prop_values k =
    match get_in r.value [ kw k ] with
    | Some w -> List.filter_map (fun m -> slot_get (kw "value") m) (Wire.as_seq w)
    | None -> []
  in
  check "values are uuids"
    (List.for_all (fun v -> match v with Wire.Map _ -> false | _ -> true)
       (prop_values "full-properties" @ prop_values "hidden-properties"))

(* block-display-properties-resource-includes-configured-class-properties-test *)
let test_block_display_properties_includes_configured_class_properties () =
  let conn, u = render_resource_fixture () in
  let class_uuid = next_uuid () in
  let property_uuid = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:db/id -100 :db/ident :user.property/configured :block/uuid %s :block/tx-id 21 :block/title \"Configured property\" :block/tags :logseq.class/Property :db/valueType :db.type/string :db/cardinality :db.cardinality/one :logseq.property/type :default :logseq.property/ui-position :properties :logseq.property/public? true}
         {:db/id -101 :db/ident :user.class/configured :block/uuid %s :block/tx-id 21 :block/title \"Configured class\" :block/tags :logseq.class/Tag :logseq.property.class/properties -100}
         [:db/add [:block/uuid %s] :block/tags -101]]"
       (quid property_uuid) (quid class_uuid) (quid (u "resource-block")));
  let db = db_of conn in
  let resource_key =
    wkey
      [ kw "block-display-properties"; wu (u "resource-block")
      ; default_display_context ]
  in
  let r = call_resource db resource_key in
  let found =
    match get_in r.value [ kw "full-properties" ] with
    | Some w ->
        List.exists
          (fun m -> slot_get (kw "property-uuid") m = Some (wu property_uuid))
          (Wire.as_seq w)
    | None -> false
  in
  check "class-configured property rendered" found

(* block-bidirectional-properties-resource-returns-uuid-groups-test *)
let test_block_bidirectional_properties_returns_uuid_groups () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-bidirectional-properties"; wu (u "resource-block") ]
  in
  let expected =
    Wire.Array
      [ Wire.Map
          [ kw "class-uuid", wu (u "bidirectional-class")
          ; kw "title", Wire.String "Projects"
          ; kw "entity-uuids", Wire.Array [ wu (u "bidirectional-entity") ] ] ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "bidirectional"; wu (u "resource-block") ] ]
    expected (call_resource db resource_key)

(* block-bidirectional-properties-resource-has-an-authoritative-empty-value-test *)
let test_block_bidirectional_properties_empty_value () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-bidirectional-properties"; wu (u "journal-child-b") ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "bidirectional"; wu (u "journal-child-b") ] ]
    (Wire.Array []) (call_resource db resource_key)

(* block-ref-count-resource-uses-the-target-reference-key-test *)
let test_block_ref_count_uses_target_reference_key () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-ref-count"; wu (u "resource-block") ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "refs"; wu (u "resource-block") ] ]
    (Wire.Int 1) (call_resource db resource_key)

(* block-ref-count-resource-has-an-authoritative-zero-test *)
let test_block_ref_count_authoritative_zero () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-ref-count"; wu (u "journal-child-b") ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "refs"; wu (u "journal-child-b") ] ]
    (Wire.Int 0) (call_resource db resource_key)

(* block-ref-counts-resource-batches-counts-by-uuid-test *)
let test_block_ref_counts_batches_counts_by_uuid () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let referenced_uuid = u "resource-block" in
  let zero_uuid = u "journal-child-b" in
  let resource_key =
    wkey
      [ kw "block-ref-counts"
      ; Wire.Array [ wu referenced_uuid; wu zero_uuid ] ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "refs"; wu referenced_uuid ]
    ; wkey [ kw "refs"; wu zero_uuid ] ]
    (Wire.Map [ wu referenced_uuid, Wire.Int 1; wu zero_uuid, Wire.Int 0 ])
    (call_resource db resource_key)

let test_block_ref_counts_tolerates_missing_entities () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let referenced_uuid = u "resource-block" in
  let missing_uuid = "00000000-0000-0000-0000-000000000999" in
  let resource_key =
    wkey
      [ kw "block-ref-counts"
      ; Wire.Array [ wu referenced_uuid; wu missing_uuid ] ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "refs"; wu referenced_uuid ]
    ; wkey [ kw "entity"; wu missing_uuid ] ]
    (Wire.Map [ wu referenced_uuid, Wire.Int 1; wu missing_uuid, Wire.Int 0 ])
    (call_resource db resource_key)

(* block-ref-count-resource-counts-class-page-link-refs-test: a tag page
   with [[tag]] page-link refs reports a positive :block-ref-count so
   Linked References can mount; tagged #tag instances do not count. *)
let test_block_ref_count_counts_class_page_link_refs () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let class_id = entity_id db (u "class-page") in
  let page_link_id = entity_id db (u "resource-block") in
  let page_id = entity_id db (u "page") in
  let tagged_uuid = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:block/uuid \"%s\" :block/tx-id 20 :block/title \"Rumba #dance\" :block/page %d :block/parent %d :block/order \"z0\" :block/tags %d :block/refs %d}
         [:db/add %d :block/refs %d]]"
       tagged_uuid page_id page_id class_id class_id page_link_id
       class_id);
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-ref-count"; wu (u "class-page") ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "refs"; wu (u "class-page") ] ]
    (Wire.Int 1) (call_resource db resource_key)

(* block-ref-count-resource-skips-class-incoming-refs-test *)
let test_block_ref_count_skips_class_incoming_refs () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let class_id = entity_id db (u "class-page") in
  let child_id = entity_id db (u "class-visible-child") in
  tx conn
    (Printf.sprintf "[[:db/add %d :block/refs %d]]" child_id class_id);
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-ref-count"; wu (u "class-page") ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "refs"; wu (u "class-page") ] ]
    (Wire.Int 0) (call_resource db resource_key)

(* block-ref-count-resource-skips-property-incoming-refs-test *)
let test_block_ref_count_skips_property_incoming_refs () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let property_id = entity_id db (u "property-page") in
  let child_id = entity_id db (u "property-visible-child") in
  tx conn
    (Printf.sprintf "[[:db/add %d :block/refs %d]]" child_id property_id);
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-ref-count"; wu (u "property-page") ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "refs"; wu (u "property-page") ] ]
    (Wire.Int 0) (call_resource db resource_key)

(* block-unlinked-ref-exists-resource-gates-empty-reference-views-test *)
let test_block_unlinked_ref_exists_gates_empty_reference_views () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let page_id = entity_id db (u "page") in
  let row_id = entity_id db (u "view-row") in
  tx conn
    (Printf.sprintf
       "[[:db/add %d :block/title \"Reference target\"]
         [:db/add %d :block/title \"Mentions reference target\"]]"
       page_id row_id);
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-unlinked-ref-exists"; wu (u "page") ]
  in
  let runtime = { Render_resource.repo = Some test_repo } in
  let row_ent =
    match Datascript.entity db (Lookup_ref ("block/uuid", Uuid (u "view-row"))) with
    | Some e -> e
    | None -> Alcotest.fail "missing view-row"
  in
  let check_gate db index generic expected =
    let saved = !Render_deps.search_blocks_fn
    and saved_substring = !Render_deps.search_substring_blocks_fn in
    Fun.protect ~finally:(fun () ->
      Render_deps.search_blocks_fn := saved;
      Render_deps.search_substring_blocks_fn := saved_substring)
      (fun () ->
        Render_deps.search_blocks_fn := Some (fun ~repo:_ ~db:_ _ _ ->
          match generic with
          | Some rows -> rows
          | None -> Alcotest.fail "A complete index answer must not trigger ranked search");
        Render_deps.search_substring_blocks_fn := Some (fun ~repo:_ ~db:_ _ _ ~matches ->
          Option.map
            (List.exists (fun cand ->
               match Ldb.value cand "block/uuid" with
               | Some (Uuid uuid) -> matches ~uuid
               | _ -> false))
            index);
        let r = call_resource ~runtime db resource_key in
        assert_resource_envelope db resource_key [] (Wire.Bool expected) r)
  in
  check_gate db None (Some [row_ent]) true;
  check_gate db None (Some []) false;
  check_gate db (Some []) None false;
  check_gate db (Some [row_ent]) None true;
  let alias_id = entity_id db (u "creator-a") in
  let alias_row_id = entity_id db (u "property-value") in
  tx conn
    (Printf.sprintf
       "[[:db/add %d :block/alias %d]
         [:db/add %d :block/title \"Alias-only mention reference target\"]
         [:db/add %d :block/refs %d]]"
       page_id alias_id alias_row_id alias_row_id alias_id);
  let db = db_of conn in
  let alias_row_ent =
    match
      Datascript.entity db (Lookup_ref ("block/uuid", Uuid (u "property-value")))
    with
    | Some e -> e
    | None -> Alcotest.fail "missing alias-linked row"
  in
  check_gate db (Some [alias_row_ent]) None false;
  let link_row_id = entity_id db (u "closed-value") in
  tx conn
    (Printf.sprintf
       "[[:db/add %d :block/title \"Link-only mention reference target\"]
         [:db/add %d :block/link %d]]"
       link_row_id link_row_id page_id);
  let db = db_of conn in
  let link_row_ent =
    match
      Datascript.entity db (Lookup_ref ("block/uuid", Uuid (u "closed-value")))
    with
    | Some e -> e
    | None -> Alcotest.fail "missing link row"
  in
  check_gate db (Some [link_row_ent]) None false;
  tx conn
    (Printf.sprintf "[[:db/add %d :logseq.property/built-in? true]]" row_id);
  let db = db_of conn in
  let builtin_ent =
    match Datascript.entity db (Lookup_ref ("block/uuid", Uuid (u "view-row"))) with
    | Some e -> e
    | None -> Alcotest.fail "missing built-in row"
  in
  check_gate db (Some [builtin_ent]) None false

(* replication: unlinked-exists through the REAL trigram FTS search path —
   production wires Search_index.search_blocks against the per-graph search
   sqlite; the stub above cannot catch divergences in that path *)
let test_block_unlinked_ref_exists_real_search_path () =
  let conn, u = render_resource_fixture () in
  tx conn
    (Printf.sprintf
       "[[:db/add %d :block/title \"Page 15\"]
         [:db/add %d :block/title \"zz mention of Page 15\"]]"
       (entity_id (db_of conn) (u "page")) (entity_id (db_of conn) (u "view-row")));
  let db = db_of conn in
  let sdb = Sqlite.open_db ~path:":memory:" in
  Search_index.create_tables_and_triggers sdb;
  Search_index.upsert_blocks sdb (Search_index.build_blocks_indice db);
  let saved = !Render_deps.search_substring_blocks_fn in
  Render_deps.search_substring_blocks_fn :=
    Some (fun ~repo:_ ~db:_ q limit ~matches ->
            Some (Endpoint_search.substring_block_exists sdb q limit ~matches));
  Fun.protect ~finally:(fun () ->
      Render_deps.search_substring_blocks_fn := saved;
      Sqlite.close sdb)
    (fun () ->
      let resource_key =
        wkey [ kw "block-unlinked-ref-exists"; wu (u "page") ]
      in
      let runtime = { Render_resource.repo = Some test_repo } in
      let r = call_resource ~runtime db resource_key in
      assert_resource_envelope db resource_key [] (Wire.Bool true) r)

let test_late_unlinked_mention () =
  let conn, u = render_resource_fixture () in
  let target = entity_id (db_of conn) (u "page") in
  let own = List.init 105 (fun _ -> next_uuid ()) in
  let other = next_uuid () in
  let title = "Crystal Tidal" in
  let row uuid page = Printf.sprintf
    "{:block/uuid %s :block/title %S :block/page %d}" (quid uuid) title page in
  tx conn (Printf.sprintf "[[:db/add %d :block/title %S] %s %s]"
    target title (String.concat " " (List.map (fun uuid -> row uuid target) own))
    (row other (entity_id (db_of conn) (u "journal-a"))));
  let db = db_of conn in
  let sdb = Sqlite.open_db ~path:":memory:" in
  let saved = !Render_deps.search_substring_blocks_fn
  and generic = !Render_deps.search_blocks_fn in
  Fun.protect ~finally:(fun () ->
      Render_deps.search_substring_blocks_fn := saved;
      Render_deps.search_blocks_fn := generic;
      Sqlite.close sdb)
    (fun () ->
      Search_index.create_tables_and_triggers sdb;
      let add page ids =
        Search_index.upsert_blocks sdb
          (List.map (fun id -> Search_index.mk_index_item ~id ~page ~title ()) ids) in
      Render_deps.search_blocks_fn := Some (fun ~repo:_ ~db:_ _ _ -> []);
      Render_deps.search_substring_blocks_fn :=
        Some (fun ~repo:_ ~db:_ q limit ~matches ->
            Some (Endpoint_search.substring_block_exists sdb q limit ~matches));
      let exists () = Render_resource.unlinked_reference_exists db test_repo target in
      add (u "page") (next_uuid () :: own);
      check "No off-page mentions" (not (exists ()));
      add (u "journal-a") [other];
      check "Mention after the first 100 self matches" (exists ()))

let test_unlinked_alias_mention () =
  let conn, u = render_resource_fixture () in
  let eid name = entity_id (db_of conn) (u name) in
  let page = eid "page" and alias = eid "creator-a" in
  let linked = eid "property-value" and mention = eid "view-row" in
  tx conn (Printf.sprintf
    "[[:db/add %d :block/title \"Mercury\"]
      [:db/add %d :block/title \"Venus\"]
      [:db/add %d :block/alias %d]
      [:db/add %d :block/title \"Mercury [[%s]]\"]
      [:db/add %d :block/refs %d]
      [:db/add %d :block/title \"plain Venus\"]]"
    page alias page alias linked (u "creator-a") linked alias mention);
  let db = db_of conn in
  let saved = !Render_deps.search_blocks_fn
  and saved_substring = !Render_deps.search_substring_blocks_fn in
  Fun.protect ~finally:(fun () ->
    Render_deps.search_blocks_fn := saved;
    Render_deps.search_substring_blocks_fn := saved_substring)
    (fun () ->
      Render_deps.search_substring_blocks_fn := None;
      Render_deps.search_blocks_fn := Some (fun ~repo:_ ~db query _limit ->
        let id = match query with
          | "mercury" -> linked
          | "venus" -> mention
          | _ -> Alcotest.fail "unexpected title" in
        Option.to_list (Ldb.ent_of_id db id));
      let rows = Db_view.get_unlinked_references db page in
      check "Only the plain alias mention belongs in the list"
        (List.map (fun (e : entity) -> e.id) rows = [mention]);
      check "A plain alias mention opens the unlinked references section"
        (Render_resource.unlinked_reference_exists db test_repo page);
      tx conn (Printf.sprintf
        "[[:db/add %d :block/title \"ИИ\"] [:db/add %d :block/title \"Тест ИИ\"]]" alias mention);
      let db = db_of conn in
      let sdb = Sqlite.open_db ~path:":memory:" in
      Fun.protect ~finally:(fun () -> Sqlite.close sdb) (fun () ->
        Search_index.create_tables_and_triggers sdb;
        Search_index.upsert_blocks sdb (Search_index.build_blocks_indice db);
        Render_deps.search_substring_blocks_fn :=
          Some (fun ~repo:_ ~db:_ q limit ~matches ->
            Some (Endpoint_search.substring_block_exists sdb q limit ~matches));
        Render_deps.search_blocks_fn := Some (fun ~repo:_ ~db:_ _ _ -> []);
        check "A short uppercase Cyrillic alias matches without ASCII-only LIKE"
          (Render_resource.unlinked_reference_exists db test_repo page)))

(* block-comment-threads-resource-returns-only-ordered-thread-uuids-test *)
let test_block_comment_threads_returns_only_ordered_thread_uuids () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-comment-threads"; wu (u "resource-block") ]
  in
  let r = call_resource db resource_key in
  assert_resource_envelope db resource_key
    [ wkey [ kw "comments"; wu (u "resource-block") ] ]
    (Wire.Array [ wu (u "comment-thread") ]) r;
  match r.value with
  | Wire.Array xs ->
      check "comment threads not maps"
        (List.for_all (function Wire.Map _ -> false | _ -> true) xs)
  | _ -> check "comment threads not maps" false

(* block-comment-threads-resource-has-an-authoritative-empty-value-test *)
let test_block_comment_threads_empty_value () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-comment-threads"; wu (u "journal-child-b") ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "comments"; wu (u "journal-child-b") ] ]
    (Wire.Array []) (call_resource db resource_key)

(* block-comment-summary-resource-returns-plain-summary-and-exact-watches-test *)
let test_block_comment_summary_plain_summary_and_watches () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-comment-summary"; wu (u "comment-thread") ]
  in
  let watch_keys =
    [ wkey [ kw "entity"; wu (u "comment-thread") ]
    ; wkey [ kw "children"; wu (u "comment-thread") ]
    ; wkey [ kw "entity"; wu (u "comment-block") ]
    ; wkey [ kw "entity"; wu (u "comment-block-b") ]
    ; wkey [ kw "entity"; wu (u "comment-author-a") ]
    ; wkey [ kw "entity"; wu (u "comment-author-b") ] ]
  in
  let expected =
    Wire.Map
      [ kw "count", Wire.Int 2
      ; kw "latest-author", Wire.String "Beta"
      ; kw "latest-created-at", Wire.Int 3000 ]
  in
  assert_resource_envelope db resource_key watch_keys expected
    (call_resource db resource_key);
  tx conn
    (Printf.sprintf
       "[[:db/add [:block/uuid %s] :block/title \"Edited comment\"]
         [:db/add [:block/uuid %s] :logseq.property/created-by-ref [:block/uuid %s]]
         [:db/add [:block/uuid %s] :block/created-at 500]]"
       (quid (u "comment-block-b")) (quid (u "comment-block-b"))
       (quid (u "comment-author-a")) (quid (u "comment-block-b")));
  let db = db_of conn in
  let expected' =
    Wire.Map
      [ kw "count", Wire.Int 2
      ; kw "latest-author", Wire.String "Alpha"
      ; kw "latest-created-at", Wire.Int 1000 ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "entity"; wu (u "comment-thread") ]
    ; wkey [ kw "children"; wu (u "comment-thread") ]
    ; wkey [ kw "entity"; wu (u "comment-block") ]
    ; wkey [ kw "entity"; wu (u "comment-block-b") ]
    ; wkey [ kw "entity"; wu (u "comment-author-a") ] ]
    expected' (call_resource db resource_key)

(* block-comment-summary-follows-comment-lifecycle-and-author-renames-test *)
let test_block_comment_summary_lifecycle_and_author_renames () =
  let conn, u = render_resource_fixture () in
  let resource_key =
    wkey [ kw "block-comment-summary"; wu (u "comment-thread") ]
  in
  let comment_uuid = next_uuid () and author_uuid = next_uuid () in
  let add_report =
    Datascript.transact_conn_string conn
      (Printf.sprintf
         "[{:block/uuid %s :block/tx-id 21 :block/title \"Gamma\"}
           {:block/uuid %s :block/tx-id 21 :block/title \"Newest comment\"
            :block/created-at 5000 :block/page [:block/uuid %s]
            :block/parent [:block/uuid %s] :block/order \"c0\"
            :block/tags :logseq.class/Comment
            :logseq.property/created-by-ref [:block/uuid %s]}]"
         (quid author_uuid) (quid comment_uuid) (quid (u "page"))
         (quid (u "comment-thread")) (quid author_uuid))
  in
  let add_keys = Render_affected_keys.affected_keys add_report in
  check "add-keys contains [:children comment-thread]"
    (wkey_has add_keys (wkey [ kw "children"; wu (u "comment-thread") ]));
  let r = call_resource (db_of conn) resource_key in
  check "watch-keys contains [:entity author-uuid]"
    (wkey_has r.watch_keys (wkey [ kw "entity"; wu author_uuid ]));
  check "value after add"
    (wire_eq r.value
       (Wire.Map
          [ kw "count", Wire.Int 3
          ; kw "latest-author", Wire.String "Gamma"
          ; kw "latest-created-at", Wire.Int 5000 ]));
  let rename_report =
    Datascript.transact_conn_string conn
      (Printf.sprintf
         "[[:db/add [:block/uuid %s] :block/title \"Gamma renamed\"]]"
         (quid author_uuid))
  in
  let rename_keys = Render_affected_keys.affected_keys rename_report in
  check "rename-keys contains [:entity author-uuid]"
    (wkey_has rename_keys (wkey [ kw "entity"; wu author_uuid ]));
  let r2 = call_resource (db_of conn) resource_key in
  check "latest-author after rename"
    (get_in r2.value [ kw "latest-author" ]
     = Some (Wire.String "Gamma renamed"));
  let remove_report =
    Datascript.transact_conn_string conn
      (Printf.sprintf "[[:db/retractEntity %d]]"
         (entity_id (db_of conn) comment_uuid))
  in
  let remove_keys = Render_affected_keys.affected_keys remove_report in
  check "remove-keys contains [:children comment-thread]"
    (wkey_has remove_keys
       (wkey [ kw "children"; wu (u "comment-thread") ]));
  let r3 = call_resource (db_of conn) resource_key in
  check "value after remove"
    (wire_eq r3.value
       (Wire.Map
          [ kw "count", Wire.Int 2
          ; kw "latest-author", Wire.String "Beta"
          ; kw "latest-created-at", Wire.Int 3000 ]));
  check "watch-keys contains [:entity comment-block-b]"
    (wkey_has r3.watch_keys (wkey [ kw "entity"; wu (u "comment-block-b") ]))

(* block-comment-summary-resource-has-an-authoritative-empty-value-test *)
let test_block_comment_summary_empty_value () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-comment-summary"; wu (u "empty-comment-thread") ]
  in
  let expected =
    Wire.Map
      [ kw "count", Wire.Int 0
      ; kw "latest-author", Wire.Nil
      ; kw "latest-created-at", Wire.Nil ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "entity"; wu (u "empty-comment-thread") ]
    ; wkey [ kw "children"; wu (u "empty-comment-thread") ] ]
    expected (call_resource db resource_key)

(* block-comment-summary-resource-rejects-invalid-uuid-and-thread-test *)
let test_block_comment_summary_rejects_invalid_uuid_and_thread () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  List.iter
    (fun resource_key ->
      expect_thrown "invalid comment summary resource"
        (fun () -> ignore (call_resource_raw db resource_key)))
    [ wkey [ kw "block-comment-summary"; Wire.String "not-a-uuid" ]
    ; wkey [ kw "block-comment-summary"; wu (u "resource-block") ]
    ; wkey [ kw "block-comment-summary"; wu (u "resource-block"); kw "extra" ] ];
  (* a valid-format uuid with no entity on the conn degrades to a
     watched empty slot instead of throwing — the display-conn
     projection has transient gaps the single-conn model never sees *)
  let missing_uuid = next_uuid () in
  let missing_key =
    wkey [ kw "block-comment-summary"; wu missing_uuid ]
  in
  let r = call_resource_raw db missing_key in
  check "missing uuid degrades to empty value"
    (wire_eq r.value (Wire.Map []));
  check "missing uuid watches the entity"
    (wkey_has r.watch_keys (wkey [ kw "entity"; wu missing_uuid ]))

(* block-task-time-resource-normalizes-statuses-and-uses-an-explicit-clock-test
   — cljs redefs time-ms to 10000; doing@1000 -> done@4000 makes :seconds
   clock-independent (3), so the real clock is used. *)
let test_block_task_time_normalizes_statuses () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let ident_uuid ident =
    match Datascript.entity db (Ident ident) with
    | Some e -> (
        match Ldb.value e "block/uuid" with
        | Some (Uuid x) -> x
        | _ -> Alcotest.fail ("missing uuid " ^ ident))
    | None -> Alcotest.fail ("missing ident " ^ ident)
  in
  let doing_status_uuid = ident_uuid "logseq.property/status.doing" in
  let done_status_uuid = ident_uuid "logseq.property/status.done" in
  let resource_key = wkey [ kw "block-task-time"; wu (u "task-block") ] in
  let expected =
    Wire.Map
      [ ( kw "history"
        , Wire.Array
            [ Wire.Map
                [ kw "created-at", Wire.Int 1000
                ; kw "status-uuid", wu doing_status_uuid ]
            ; Wire.Map
                [ kw "created-at", Wire.Int 4000
                ; kw "status-uuid", wu done_status_uuid ] ] )
      ; kw "seconds", Wire.Int 3 ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "task-time"; wu (u "task-block") ] ]
    expected (call_resource db resource_key)

(* block-task-time-resource-preserves-custom-status-uuid-test *)
let test_block_task_time_preserves_custom_status_uuid () =
  let conn, u = render_resource_fixture () in
  let custom_status_uuid = next_uuid () in
  let custom_history_uuid = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:db/id -1001 :block/uuid %s :block/tx-id 21 :block/title \"Paused\" :logseq.property/created-from-property :logseq.property/status}
         {:block/uuid %s :block/tx-id 21 :block/created-at 7000 :logseq.property.history/block [:block/uuid %s] :logseq.property.history/property :logseq.property/status :logseq.property.history/ref-value -1001}]"
       (quid custom_status_uuid) (quid custom_history_uuid)
       (quid (u "task-block")));
  let db = db_of conn in
  let r = call_resource db (wkey [ kw "block-task-time"; wu (u "task-block") ]) in
  (match slot_get (kw "history") r.value with
   | Some w -> (
       match List.nth_opt (Wire.as_seq w) 2 with
       | Some hist ->
           check "custom status uuid"
             (slot_get (kw "status-uuid") hist = Some (wu custom_status_uuid))
       | None -> check "custom status uuid" false)
   | None -> check "custom status uuid" false)

(* block-task-time-resource-has-an-authoritative-empty-value-test *)
let test_block_task_time_empty_value () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key = wkey [ kw "block-task-time"; wu (u "journal-child-b") ] in
  assert_resource_envelope db resource_key
    [ wkey [ kw "task-time"; wu (u "journal-child-b") ] ]
    (Wire.Map [ kw "history", Wire.Array []; kw "seconds", Wire.Int 0 ])
    (call_resource db resource_key)

(* route-block-resource-watches-the-page-lookup-and-resolved-entities-test *)
let test_route_block_resource_watches_lookup_and_entities () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "route-block"; Wire.String "Page Identity"
         ; Wire.String "ROUTE HEADING" ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "page-lookup"; Wire.String "page identity" ]
    ; wkey [ kw "entity"; wu (u "page") ]
    ; wkey [ kw "route-page"; wu (u "page") ] ]
    (wu (u "route-heading")) (call_resource db resource_key)

(* missing-route-block-keeps-the-page-lookup-and-page-entity-watch-test *)
let test_missing_route_block_keeps_watch () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "route-block"; Wire.String "page identity"
         ; Wire.String "missing heading" ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "page-lookup"; Wire.String "page identity" ]
    ; wkey [ kw "entity"; wu (u "page") ]
    ; wkey [ kw "route-page"; wu (u "page") ] ]
    Wire.Nil (call_resource db resource_key)

(* route-block-resource-reuses-reference-aware-page-route-matching-test
   — affected-keys assertions dropped (not ported). *)
let test_route_block_resource_reuses_reference_aware_matching () =
  let conn, u = render_resource_fixture () in
  let reference_uuid = next_uuid () in
  let heading_uuid = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:block/uuid %s :block/tx-id 21 :block/title \"Project Atlas\" :block/name \"project atlas\" :block/tags :logseq.class/Page}
         {:block/uuid %s :block/tx-id 21 :block/title \"## Plans [[%s]]\" :block/page %s :block/parent %s :block/order \"v1\" :block/refs [:block/uuid %s] :logseq.property/heading 2}]"
       (quid reference_uuid) (quid heading_uuid) reference_uuid
       (uref (u "page")) (uref (u "page")) (quid reference_uuid));
  let db = db_of conn in
  let resource_key =
    wkey [ kw "route-block"; Wire.String "Page Identity"
         ; Wire.String "PLANS [[PROJECT ATLAS]]" ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "page-lookup"; Wire.String "page identity" ]
    ; wkey [ kw "entity"; wu (u "page") ]
    ; wkey [ kw "route-page"; wu (u "page") ]
    ; wkey [ kw "entity"; wu reference_uuid ] ]
    (wu heading_uuid) (call_resource db resource_key);
  let rename_report =
    Datascript.transact_conn_string conn
      (Printf.sprintf
         "[[:db/add [:block/uuid %s] :block/title \"Project Nova\"]]"
         (quid reference_uuid))
  in
  let affected = Render_affected_keys.affected_keys rename_report in
  check "rename invalidates the reference entity"
    (List.exists
       (wire_eq (wkey [ kw "entity"; wu reference_uuid ]))
       affected);
  check "rename does not invalidate the route page"
    (not
       (List.exists
          (wire_eq (wkey [ kw "route-page"; wu (u "page") ]))
          affected));
  let db = db_of conn in
  let r = call_resource db resource_key in
  check "renamed reference no longer matches" (r.value = Wire.Nil)

(* missing-route-block-is-invalidated-when-a-heading-starts-matching-test *)
let test_missing_route_block_is_invalidated_when_heading_matches () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "route-block"; Wire.String "page identity"
         ; Wire.String "new route" ]
  in
  let before = call_resource db resource_key in
  check "missing route value nil" (before.value = Wire.Nil);
  check "watch route-page"
    (wkey_has before.watch_keys (wkey [ kw "route-page"; wu (u "page") ]));
  let tx_report =
    Datascript.transact_conn_string conn
      (Printf.sprintf
         "[[:db/add [:block/uuid %s] :block/title \"## New Route\"]]"
         (quid (u "route-heading")))
  in
  let affected = Render_affected_keys.affected_keys tx_report in
  check "heading edit invalidates the route page"
    (List.exists
       (wire_eq (wkey [ kw "route-page"; wu (u "page") ]))
       affected);
  let db = db_of conn in
  let r = call_resource db resource_key in
  check "route matches after rename" (wire_eq r.value (wu (u "route-heading")))

(* class-page-membership-returns-only-visible-direct-child-uuids-test *)
let test_class_page_membership_returns_visible_children () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "page-membership"; wu (u "class-page"); kw "class" ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "entity"; wu (u "class-page") ]
    ; wkey [ kw "children"; wu (u "class-page") ]
    ; wkey [ kw "class-membership"; wu (u "class-page") ] ]
    (Wire.Array [ wu (u "class-visible-child") ])
    (call_resource db resource_key)

(* stale-class-page-membership-returns-direct-children-after-tag-conversion-test *)
let test_stale_class_page_membership_after_tag_conversion () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let class_id = entity_id db (u "class-page") in
  tx conn
    (Printf.sprintf
       "[[:db/retract %d :db/ident]
         [:db/retract %d :block/tags :logseq.class/Tag]
         [:db/add %d :block/tags :logseq.class/Page]]"
       class_id class_id class_id);
  let db = db_of conn in
  let resource_key =
    wkey [ kw "page-membership"; wu (u "class-page"); kw "class" ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "entity"; wu (u "class-page") ]
    ; wkey [ kw "children"; wu (u "class-page") ]
    ; wkey [ kw "class-membership"; wu (u "class-page") ] ]
    (Wire.Array [ wu (u "class-visible-child"); wu (u "class-filtered-child") ])
    (call_resource db resource_key)

(* property-page-membership-watches-its-property-ident-test *)
let test_property_page_membership_watches_ident () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "page-membership"; wu (u "property-page"); kw "property" ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "entity"; wu (u "property-page") ]
    ; wkey [ kw "children"; wu (u "property-page") ]
    ; wkey [ kw "property-membership"; kw "user.property/page-mode" ] ]
    (Wire.Array [ wu (u "property-visible-child") ])
    (call_resource db resource_key)

(* quick-add-page-membership-keeps-unowned-and-current-user-blocks-test *)
let test_quick_add_page_membership_keeps_unowned_and_current_user () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "page-membership"; wu (u "quick-add-page"); kw "quick-add"
         ; wu (u "current-user") ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "entity"; wu (u "quick-add-page") ]
    ; wkey [ kw "children"; wu (u "quick-add-page") ]
    ; wkey [ kw "attr"; kw "logseq.property/created-by-ref" ] ]
    (Wire.Array
       [ wu (u "quick-add-unowned"); wu (u "quick-add-current-user") ])
    (call_resource db resource_key)

(* views-resource-returns-only-ordered-definition-uuids-test *)
let test_views_resource_returns_only_ordered_definition_uuids () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "views"; wu (u "view-owner"); kw "class-objects" ]
  in
  let r = call_resource db resource_key in
  assert_resource_envelope db resource_key [ resource_key ]
    (Wire.Array [ wu (u "view-a"); wu (u "view-b") ]) r;
  let by_name_key =
    wkey [ kw "views"; Wire.String "projects"; kw "class-objects" ]
  in
  let by_name = call_resource db by_name_key in
  check "views by-name watch"
    (wire_list_eq by_name.watch_keys [ resource_key ]);
  check "views by-name value"
    (wire_eq by_name.value (Wire.Array [ wu (u "view-a"); wu (u "view-b") ]))

let sorting_title_asc =
  Wire.Array
    [ Wire.Map [ kw "id", kw "block/title"; kw "asc?", Wire.Bool true ] ]

let sorting_refs_count_asc =
  Wire.Array
    [ Wire.Map [ kw "id", kw "block.temp/refs-count"; kw "asc?", Wire.Bool true ] ]

(* view-data-resource-supports-every-feature-with-flat-uuid-rows-test *)
let test_view_data_resource_supports_every_feature_flat_rows () =
  let conn, u = render_resource_fixture () in
  let all_pages_view = add_view conn "all-pages" in
  let property_view = add_view ~owner:(u "property-page") conn "property-objects" in
  let unlinked_view = add_view ~owner:(u "page") conn "unlinked-references" in
  let query_view = add_view conn "query-result" in
  let db = db_of conn in
  let reference_id = entity_id db (u "reference-block") in
  let row_id = entity_id db (u "view-row") in
  tx conn
    (Printf.sprintf
       "[[:db/add %d :block/refs %d]
         [:db/add %d :block/title \"Mentions Page Identity without a link\"]]"
       reference_id (entity_id db (u "view-owner")) row_id);
  let db = db_of conn in
  let cases =
    [ ( wkey [ kw "view-data"; wu all_pages_view
             ; Wire.Map
                 [ kw "feature-type", kw "all-pages"
                 ; kw "sorting", sorting_title_asc ] ]
      , [ wkey [ kw "entity"; wu all_pages_view ]
        ; wkey [ kw "page-membership" ]
        ; wkey [ kw "attr"; kw "block/title" ] ]
      , u "page" )
    ; ( wkey [ kw "view-data"; wu (u "view-a")
             ; Wire.Map
                 [ kw "feature-type", kw "class-objects"
                 ; kw "sorting", sorting_title_asc ] ]
      , [ wkey [ kw "entity"; wu (u "view-a") ]
        ; wkey [ kw "entity"; wu (u "view-owner") ]
        ; wkey [ kw "class-membership"; wu (u "view-owner") ]
        ; wkey [ kw "class-tree" ]
        ; wkey [ kw "attr"; kw "block/title" ] ]
      , u "view-row" )
    ; ( wkey [ kw "view-data"; wu property_view
             ; Wire.Map
                 [ kw "feature-type", kw "property-objects"
                 ; kw "sorting", sorting_title_asc ] ]
      , [ wkey [ kw "entity"; wu property_view ]
        ; wkey [ kw "entity"; wu (u "property-page") ]
        ; wkey [ kw "property-membership"; kw "user.property/page-mode" ]
        ; wkey [ kw "class-tree" ]
        ; wkey [ kw "attr"; kw "block/title" ] ]
      , u "property-filtered-child" )
    ; ( wkey [ kw "view-data"; wu (u "other-view")
             ; Wire.Map
                 [ kw "feature-type", kw "linked-references"
                 ; kw "sorting", sorting_title_asc ] ]
      , [ wkey [ kw "entity"; wu (u "other-view") ]
        ; wkey [ kw "entity"; wu (u "view-owner") ]
        ; wkey [ kw "refs"; wu (u "view-owner") ]
        ; wkey [ kw "ref-scope" ]
        ; wkey [ kw "attr"; kw "block/title" ]
        ; wkey [ kw "attr"; kw "block/refs" ]
        ; wkey [ kw "attr"; kw "block/page" ]
        ; wkey [ kw "attr"; kw "block/parent" ]
        ; wkey [ kw "attr"; kw "block/tags" ]
        ; wkey [ kw "attr"; kw "db/ident" ]
        ; wkey [ kw "attr"; kw "logseq.property/view-for" ]
        ; wkey [ kw "attr"; kw "logseq.property/hide?" ]
        ; wkey [ kw "attr"; kw "logseq.property/deleted-at" ] ]
      , u "reference-block" )
    ; ( wkey [ kw "view-data"; wu unlinked_view
             ; Wire.Map
                 [ kw "feature-type", kw "unlinked-references"
                 ; kw "sorting", sorting_title_asc ] ]
      , []
      , u "view-row" )
    ; ( wkey [ kw "view-data"; wu query_view
             ; Wire.Map
                 [ kw "feature-type", kw "query-result"
                 ; kw "sorting", sorting_title_asc
                 ; kw "query-row-uuids", Wire.Array [ wu (u "view-row") ] ] ]
      , [ wkey [ kw "entity"; wu query_view ]
        ; wkey [ kw "attr"; kw "block/title" ] ]
      , u "view-row" ) ]
  in
  List.iteri
    (fun i (key, watch, row) ->
      let r = call_resource db key in
      assert_resource_envelope db key watch r.value r;
      check ("case flat " ^ string_of_int i)
        (slot_get (kw "partition") r.value = Some (kw "flat"));
      (match get_in r.value [ kw "rows" ] with
       | Some rows ->
           let xs = Wire.as_seq rows in
           check ("case rows uuid " ^ string_of_int i)
             (xs <> []
              && List.for_all (function Wire.Uuid _ -> true | _ -> false) xs
              && List.exists (wire_eq (wu row)) xs)
       | None -> check ("case rows uuid " ^ string_of_int i) false))
    cases

let test_property_objects_watch_class_declared_membership () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let class_id = entity_id db (u "class-page") in
  let property_id = entity_id db (u "property-page") in
  tx conn
    (Printf.sprintf "[[:db/add %d :logseq.property.class/properties %d]]"
       class_id property_id);
  let view_uuid = add_view ~owner:(u "property-page") conn "property-objects" in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "view-data"; wu view_uuid
         ; Wire.Map [ kw "feature-type", kw "property-objects" ] ]
  in
  let r = call_resource db resource_key in
  check "property watch class membership"
    (wkey_has r.watch_keys (wkey [ kw "class-membership"; wu (u "class-page") ]));
  check "property watch class tree"
    (wkey_has r.watch_keys (wkey [ kw "class-tree" ]))

let test_refs_count_sort_watches_reference_edits () =
  let conn, _ = render_resource_fixture () in
  let view_uuid = add_view conn "all-pages" in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "view-data"; wu view_uuid
         ; Wire.Map
             [ kw "feature-type", kw "all-pages"
             ; kw "sorting", sorting_refs_count_asc ] ]
  in
  let r = call_resource db resource_key in
  check "refs-count sort watches reference edits"
    (wkey_has r.watch_keys (wkey [ kw "attr"; kw "block/refs" ]))

(* Bug 25 — a save-block title edit emits :block/refs datoms. Linked
   references declare the shared conservative dependency keys for descendant
   and hidden-branch membership; unlinked references keep no keys
   (cljs parity). Both view values flip on refetch. *)
let test_view_ref_watch_keys_cover_block_ref_edits () =
  let conn, u = render_resource_fixture () in
  let linked_view = add_view ~owner:(u "page") conn "linked-references" in
  let unlinked_view = add_view ~owner:(u "page") conn "unlinked-references" in
  let block_uuid = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:block/uuid %s :block/tx-id 20 :block/title \"mentions page \
        identity\" :block/page %s :block/parent %s :block/order \"m0\" \
        :block/created-at 1000 :block/updated-at 1000}]"
       (quid block_uuid) (uref (u "journal-a")) (uref (u "journal-a")));
  let db = db_of conn in
  let block_id = entity_id db block_uuid in
  let page_id = entity_id db (u "page") in
  let linked_key =
    wkey [ kw "view-data"; wu linked_view
         ; Wire.Map [ kw "feature-type", kw "linked-references" ] ]
  in
  let unlinked_key =
    wkey [ kw "view-data"; wu unlinked_view
         ; Wire.Map [ kw "feature-type", kw "unlinked-references" ] ]
  in
  let row_has rows w_uuid =
    match get_in rows [ kw "rows" ] with
    | Some rows -> List.exists (wire_eq (wu w_uuid)) (Wire.as_seq rows)
    | _ -> false
  in
  let lr = call_resource db linked_key in
  check "linked watch is scoped" (not lr.watch_all);
  check "linked watch refs owner"
    (wkey_has lr.watch_keys (wkey [ kw "refs"; wu (u "page") ]));
  check "linked watch reference edits"
    (wkey_has lr.watch_keys (wkey [ kw "attr"; kw "block/refs" ]));
  let ur = call_resource db unlinked_key in
  check "unlinked watch empty (cljs parity)" (ur.watch_keys = []);
  check "baseline unlinked rows contain block" (row_has ur.value block_uuid);
  (* save-block through the real apply-ops endpoint: title gains
     [[<page-uuid>]] while keeping the name text *)
  let report =
    match
      Test_shared.last_report_during conn (fun () ->
          ignore
            (Outliner_op.apply_ops conn
               (Wire.Array
                  [ Wire.Array
                      [ Wire.Keyword "save-block"
                      ; Wire.Array
                          [ Wire.Map
                              [ Wire.Keyword "block/uuid", Wire.Uuid block_uuid
                              ; ( Wire.Keyword "block/title"
                                , Wire.String
                                    ("mentions page identity [[" ^ u "page"
                                     ^ "]]") ) ]
                          ; Wire.Map [] ] ] ])
               (Wire.Map [])))
    with
    | Some r -> r
    | None -> Alcotest.fail "apply_ops committed nothing"
  in
  check "tx-data emits :block/refs datom"
    (List.exists (fun (d : datom) -> d.a = "block/refs" && d.added)
       report.tx_data);
  check "block refs page after link"
    (match Datascript.entity (db_of conn) (Entity_id block_id) with
     | Some e ->
         List.exists (fun v -> v = Ref page_id) (Ldb.values e "block/refs")
     | None -> false);
  let keys = Render_affected_keys.affected_keys report in
  check "affected-keys emits [:refs page]"
    (wkey_has keys (wkey [ kw "refs"; wu (u "page") ]));
  let db = db_of conn in
  let lr2 = call_resource db linked_key in
  check "linked rows contain block after link" (row_has lr2.value block_uuid);
  let ur2 = call_resource db unlinked_key in
  check "unlinked rows exclude block after link"
    (not (row_has ur2.value block_uuid));
  (* save-block back: title drops the link but keeps the name text *)
  let report2 =
    Db_tx.transact ~tx_meta:[ "outliner-op", Keyword "save-block" ] conn
      [ Add (Entity_id block_id, "block/title",
             String "mentions page identity") ]
  in
  check "tx-data emits :block/refs retract"
    (List.exists (fun (d : datom) -> d.a = "block/refs" && not d.added)
       report2.tx_data);
  let keys2 = Render_affected_keys.affected_keys report2 in
  check "affected-keys emits [:refs page] on unlink"
    (wkey_has keys2 (wkey [ kw "refs"; wu (u "page") ]));
  let db = db_of conn in
  let lr3 = call_resource db linked_key in
  check "linked rows drop block after unlink"
    (not (row_has lr3.value block_uuid));
  let ur3 = call_resource db unlinked_key in
  check "unlinked rows regain block after unlink" (row_has ur3.value block_uuid)

(* query-view-data-resource-returns-property-maps-for-columns-test *)
let test_query_view_data_returns_property_maps_for_columns () =
  let conn, u = render_resource_fixture () in
  let query_view = add_view conn "query-result" in
  let db = db_of conn in
  tx conn
    (Printf.sprintf
       "[[:db/add %d :logseq.property/status :logseq.property/status.doing]]"
       (entity_id db (u "view-row")));
  let db = db_of conn in
  let resource_key =
    wkey [ kw "view-data"; wu query_view
         ; Wire.Map
             [ kw "feature-type", kw "query-result"
             ; kw "sorting", Wire.Array []
             ; kw "query-row-uuids", Wire.Array [ wu (u "view-row") ] ] ]
  in
  let r = call_resource db resource_key in
  match get_in r.value [ kw "properties" ] with
  | Some props_w -> (
      match Wire.as_seq props_w with
      | (_ :: _) as properties ->
          check "properties non-empty" true;
          check "properties have db/ident"
            (List.for_all
               (fun m ->
                 match slot_get (kw "db/ident") m with
                 | Some (Wire.Keyword _) -> true
                 | _ -> false)
               properties);
          let status =
            List.find_opt
              (fun m ->
                slot_get (kw "db/ident") m
                = Some (kw "logseq.property/status"))
              properties
          in
          (match status with
           | Some st ->
               check "status title"
                 (slot_get (kw "block/title") st = Some (Wire.String "Status"));
               check "status type"
                 (slot_get (kw "logseq.property/type") st = Some (kw "default"));
               (match slot_get (kw "property/closed-values") st with
                | Some cvs ->
                    let vs = Wire.as_seq cvs in
                    let titles =
                      List.sort_uniq String.compare
                        (List.filter_map
                           (fun m ->
                             match slot_get (kw "block/title") m with
                             | Some (Wire.String s) -> Some s
                             | _ -> None)
                           vs)
                    in
                    check "status closed values"
                      (titles
                       = [ "Backlog"; "Canceled"; "Doing"; "Done"
                         ; "In Review"; "Todo" ])
                | None -> check "status closed values" false)
           | None -> check "status title" false)
      | [] -> check "properties non-empty" false)
  | None -> check "properties non-empty" false

(* query-view-data-keeps-projected-columns-even-without-values-test *)
let test_query_view_data_keeps_projected_columns () =
  let conn, u = render_resource_fixture () in
  let query_uuid = next_uuid () in
  let query_view = add_view conn "query-result" in
  let resource_key =
    wkey [ kw "view-data"; wu query_view
         ; Wire.Map
             [ kw "feature-type", kw "query-result"
             ; kw "query-row-uuids", Wire.Array [ wu (u "view-row") ] ] ]
  in
  tx conn
    (Printf.sprintf
       "[{:block/uuid %s :block/title \"{:query [:find (pull ?b [:logseq.property/priority]) :where [?b :block/title]]}\" :logseq.property.node/display-type :code}
         {:block/uuid %s :logseq.property/query [:block/uuid %s]}]"
       (quid query_uuid) (quid query_view) (quid query_uuid));
  let db = db_of conn in
  let r = call_resource db resource_key in
  (match get_in r.value [ kw "properties" ] with
   | Some props_w -> (
       match Wire.as_seq props_w with
       | props ->
           check "projected columns"
             (List.filter_map (fun m -> slot_get (kw "db/ident") m) props
              = [ kw "logseq.property/priority" ]))
   | None -> check "projected columns" false);
  check "watch query entity"
    (wkey_has r.watch_keys (wkey [ kw "entity"; wu query_uuid ]))

(* view-data-resource-returns-empty-rows-after-the-view-is-deleted-test *)
let test_view_data_returns_empty_rows_after_view_deleted () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "view-data"; wu (u "view-a")
         ; Wire.Map
             [ kw "feature-type", kw "class-objects"
             ; kw "sorting", sorting_title_asc ] ]
  in
  let views_key =
    wkey [ kw "views"; wu (u "view-owner"); kw "class-objects" ]
  in
  let live = call_resource db resource_key in
  (match get_in live.value [ kw "rows" ] with
   | Some w ->
       check "live rows non-empty" (Wire.as_seq w <> [])
   | None -> check "live rows non-empty" false);
  tx conn
    (Printf.sprintf "[[:db/retractEntity [:block/uuid %s]]]"
       (quid (u "view-a")));
  let db = db_of conn in
  let empty_value =
    Wire.Map
      [ kw "partition", kw "flat"; kw "count", Wire.Int 0
      ; kw "rows", Wire.Array [] ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "entity"; wu (u "view-a") ] ]
    empty_value (call_resource db resource_key);
  let batch =
    Render_resource.render_snapshots db
      (Wire.Map
         [ kw "blocks", Wire.Array []
         ; kw "children", Wire.Array []
         ; kw "resources", Wire.Array [ resource_key; views_key ] ])
      default_runtime
  in
  check "sibling views ok"
    (match get_in batch [ kw "slots"; wkey [ kw "resource"; views_key ]; kw "value" ] with
     | Some (Wire.Array [ Wire.Uuid x ]) -> x = u "view-b"
     | _ -> false);
  check "deleted view empty value"
    (match get_in batch [ kw "slots"; wkey [ kw "resource"; resource_key ]; kw "value" ] with
     | Some v -> wire_eq v empty_value
     | None -> false)

(* query-view-data-skips-stale-query-row-uuids-test *)
let test_query_view_data_skips_stale_query_row_uuids () =
  let conn, u = render_resource_fixture () in
  let query_view = add_view conn "query-result" in
  let resource_key =
    wkey [ kw "view-data"; wu query_view
         ; Wire.Map
             [ kw "feature-type", kw "query-result"
             ; kw "sorting", sorting_title_asc
             ; kw "query-row-uuids"
             , Wire.Array [ wu (u "view-row"); wu (u "resource-block") ] ] ]
  in
  let linked_key =
    wkey [ kw "view-data"; wu (u "other-view")
         ; Wire.Map
             [ kw "feature-type", kw "linked-references"
             ; kw "sorting", sorting_title_asc ] ]
  in
  let live = call_resource (db_of conn) resource_key in
  let live_rows =
    match get_in live.value [ kw "rows" ] with
    | Some w -> Wire.as_seq w
    | None -> []
  in
  check "live query view returns both rows"
    (List.length live_rows = 2
     && List.exists (wire_eq (wu (u "view-row"))) live_rows
     && List.exists (wire_eq (wu (u "resource-block"))) live_rows);
  tx conn
    (Printf.sprintf "[[:db/retractEntity [:block/uuid %s]]]"
       (quid (u "view-row")));
  let db = db_of conn in
  let stale = call_resource_raw db resource_key in
  check "stale query row dropped"
    (match get_in stale.value [ kw "rows" ] with
     | Some (Wire.Array [ Wire.Uuid x ]) -> x = u "resource-block"
     | _ -> false);
  check "stale query row count"
    (get_in stale.value [ kw "count" ] = Some (Wire.Int 1));
  check "stale query row partition"
    (get_in stale.value [ kw "partition" ] = Some (kw "flat"));
  let batch =
    Render_resource.render_snapshots db
      (Wire.Map
         [ kw "blocks", Wire.Array []
         ; kw "children", Wire.Array []
         ; kw "resources", Wire.Array [ resource_key; linked_key ] ])
      default_runtime
  in
  check "sibling view-data ok in batch"
    (match get_in batch [ kw "slots"; wkey [ kw "resource"; linked_key ]; kw "value" ] with
     | Some (Wire.Map _) -> true
     | _ -> false);
  check "stale query-result ok in batch"
    (match get_in batch [ kw "slots"; wkey [ kw "resource"; resource_key ]; kw "value"; kw "rows" ] with
     | Some (Wire.Array [ Wire.Uuid x ]) -> x = u "resource-block"
     | _ -> false)

let test_view_data_skips_rows_without_uuid () =
  let conn, u = render_resource_fixture () in
  let owner_id = entity_id (db_of conn) (u "view-owner") in
  let row_a = next_uuid () in
  let row_c = next_uuid () in
  let row_d = next_uuid () in
  tx conn
    (Printf.sprintf
       "[[:db/retractEntity [:block/uuid %s]]
         {:db/id -901 :block/uuid %s :block/tx-id 20 :block/title \"A valid\" :block/tags %d}
         {:db/id -902 :block/title \"B missing uuid\" :block/tags %d}
         {:db/id -903 :block/uuid %s :block/tx-id 20 :block/title \"C valid\" :block/tags %d}
         {:db/id -904 :block/uuid %s :block/tx-id 20 :block/title \"D valid\" :block/tags %d}]"
       (quid (u "view-row")) (quid row_a) owner_id owner_id (quid row_c) owner_id
       (quid row_d) owner_id);
  let db = db_of conn in
  let class_key extra =
    wkey [ kw "view-data"; wu (u "view-a")
         ; Wire.Map
             ([ kw "feature-type", kw "class-objects"
              ; kw "sorting", sorting_title_asc ] @ extra) ]
  in
  let first = call_resource_raw db (class_key [ kw "initial-row-count", Wire.Int 2 ]) in
  check "class first window count excludes uuid-less row"
    (get_in first.value [ kw "count" ] = Some (Wire.Int 3));
  check "class first window fills 2 valid rows"
    (match get_in first.value [ kw "rows" ] with
     | Some (Wire.Array [ Wire.Uuid a; Wire.Uuid c ]) -> a = row_a && c = row_c
     | _ -> false);
  let next =
    call_resource_raw db
      (class_key [ kw "initial-row-count", Wire.Int 2; kw "row-offset", Wire.Int 2 ])
  in
  check "class next page count matches"
    (get_in next.value [ kw "count" ] = Some (Wire.Int 3));
  check "class next page reaches remaining row without duplicate"
    (match get_in next.value [ kw "rows" ] with
     | Some (Wire.Array [ Wire.Uuid d ]) -> d = row_d
     | _ -> false);
  let full = call_resource_raw db (class_key []) in
  check "class unwindowed count matches valid rows"
    (get_in full.value [ kw "count" ] = Some (Wire.Int 3));
  check "class unwindowed rows match valid rows"
    (match get_in full.value [ kw "rows" ] with
     | Some (Wire.Array [ Wire.Uuid a; Wire.Uuid c; Wire.Uuid d ]) ->
         a = row_a && c = row_c && d = row_d
     | _ -> false);
  let all_pages_view = add_view conn "all-pages" in
  let page_a = next_uuid () in
  let page_c = next_uuid () in
  let page_d = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:db/id -911 :block/uuid %s :block/tx-id 20 :block/title \"00 A page\" :block/name \"00 a page\"}
         {:db/id -912 :block/title \"00 B missing uuid\" :block/name \"00 b missing uuid\"}
         {:db/id -913 :block/uuid %s :block/tx-id 20 :block/title \"00 C page\" :block/name \"00 c page\"}
         {:db/id -914 :block/uuid %s :block/tx-id 20 :block/title \"00 D page\" :block/name \"00 d page\"}]"
       (quid page_a) (quid page_c) (quid page_d));
  let db = db_of conn in
  let all_pages_key extra =
    wkey [ kw "view-data"; wu all_pages_view
         ; Wire.Map
             ([ kw "feature-type", kw "all-pages"
              ; kw "sorting", sorting_title_asc ] @ extra) ]
  in
  let ap_full = call_resource_raw db (all_pages_key []) in
  let ap_full_rows =
    match get_in ap_full.value [ kw "rows" ] with
    | Some w -> Wire.as_seq w
    | None -> []
  in
  let ap_total = List.length ap_full_rows in
  check "all-pages unwindowed count equals returned valid rows"
    (get_in ap_full.value [ kw "count" ] = Some (Wire.Int ap_total));
  let ap_first = call_resource_raw db (all_pages_key [ kw "initial-row-count", Wire.Int 2 ]) in
  check "all-pages first window count matches unwindowed total"
    (get_in ap_first.value [ kw "count" ] = Some (Wire.Int ap_total));
  check "all-pages first window skips uuid-less page before last valid row"
    (match get_in ap_first.value [ kw "rows" ] with
     | Some (Wire.Array [ Wire.Uuid a; Wire.Uuid c ]) -> a = page_a && c = page_c
     | _ -> false);
  let ap_next =
    call_resource_raw db
      (all_pages_key [ kw "initial-row-count", Wire.Int 2; kw "row-offset", Wire.Int 2 ])
  in
  check "all-pages next page count matches unwindowed total"
    (get_in ap_next.value [ kw "count" ] = Some (Wire.Int ap_total));
  check "all-pages next page starts at 00 D page without duplicate"
    (match get_in ap_next.value [ kw "rows" ] with
     | Some (Wire.Array (Wire.Uuid d :: _)) -> d = page_d
     | _ -> false)

(* bug 39: switching a created-at filter to :before while it holds a
   date drops the match, so the frontend persists and re-sends
   [:block/created-at :before]. The clause is a no-op — the view
   resource renders instead of raising "Invalid view resource context"
   (the crash persisted because the condition lives in view state). *)
let test_view_data_tolerates_matchless_filter_clause () =
  let conn, _ = render_resource_fixture () in
  let view_uuid = add_view conn "all-pages" in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "view-data"; wu view_uuid
         ; Wire.Map
             [ kw "feature-type", kw "all-pages"
             ; kw "filters"
             , Wire.Map
                 [ kw "or?", Wire.Bool false
                 ; kw "filters"
                 , Wire.Array
                     [ Wire.Array [ kw "block/created-at"; kw "before" ] ] ] ] ]
  in
  let r = call_resource_raw db resource_key in
  check "rows slot rendered"
    (match slot_get (kw "rows") r.value with
     | Some (Wire.Array _) -> true
     | _ -> false);
  check "clause watch key kept"
    (wkey_has r.watch_keys (wkey [ kw "attr"; kw "block/created-at" ]))

(* all-pages-view-data-returns-the-first-window-ids-without-row-snapshots-test *)
let test_all_pages_view_data_returns_first_window_ids () =
  let conn, _ = render_resource_fixture () in
  let view_uuid = add_view conn "all-pages" in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "view-data"; wu view_uuid
         ; Wire.Map
             [ kw "feature-type", kw "all-pages"
             ; kw "sorting", sorting_title_asc
             ; kw "initial-row-count", Wire.Int 2 ] ]
  in
  let r = call_resource db resource_key in
  check "no initial-blocks" (slot_get (kw "initial-blocks") r.value = None);
  let rows =
    match slot_get (kw "rows") r.value with
    | Some w -> Wire.as_seq w
    | None -> []
  in
  let initial_rows = list_take 2 rows in
  check "two initial rows" (List.length initial_rows = 2);
  check "initial rows uuids"
    (List.for_all (function Wire.Uuid _ -> true | _ -> false) initial_rows);
  check "no row snapshots"
    (List.for_all
       (fun u -> not (wire_mem (wkey [ kw "block"; u ]) (Wire.Map r.slots_all)))
       initial_rows);
  check "title watch key"
    (wkey_has r.watch_keys (wkey [ kw "attr"; kw "block/title" ]));
  let previews =
    match slot_get (kw "row-previews") r.value with
    | Some (Wire.Map kvs) -> kvs
    | _ -> []
  in
  check "preview count" (List.length previews = List.length initial_rows);
  check "preview shape"
    (List.for_all
       (fun row ->
         match slot_get row (Wire.Map previews) with
         | Some preview ->
             slot_get (kw "block/uuid") preview = Some row
             && (match slot_get (kw "block/title") preview with
                 | Some (Wire.String _) -> true
                 | _ -> false)
             && (match slot_get (kw "db/id") preview with
                 | Some (Wire.Int _) | Some (Wire.Int64 _) -> true
                 | _ -> false)
             && slot_get (kw "block.temp/first-window-preview?") preview
                = Some (Wire.Bool true)
         | None -> false)
       initial_rows);
  check "first-window transit"
    (try
       wire_eq (Transit_codec.of_string (Transit_codec.to_string r.raw)) r.raw
     with _ -> false)

let test_all_pages_table_has_cells_at_every_scroll_position () =
  let conn, _ = render_resource_fixture () in
  let view_uuid = add_view conn "all-pages" in
  let db = db_of conn in
  let key extra =
    wkey [ kw "view-data"; wu view_uuid
         ; Wire.Map ((kw "feature-type", kw "all-pages")
           :: (kw "sorting", sorting_title_asc) :: extra) ]
  in
  let baseline = call_resource db (key []) in
  let projected =
    call_resource db (key [ kw "all-pages-table?", Wire.Bool true
                          ; kw "initial-row-count", Wire.Int 1
                          ; kw "row-offset", Wire.Int 1 ]) in
  let cells =
    match slot_get (kw "table-rows") projected.value with
    | Some (Wire.Array ([_] as rows)) -> rows
    | _ -> Alcotest.fail "Expected one table row at the offset"
  in
  let row_uuid = function
    | Wire.Array (Wire.String uuid :: _) -> Some (Wire.Uuid uuid)
    | _ -> None
  in
  check "bounded projection preserves total and order"
    (slot_get (kw "count") projected.value = slot_get (kw "count") baseline.value
     && (match slot_get (kw "rows") baseline.value with
         | Some (Wire.Array (_ :: row :: _)) -> List.filter_map row_uuid cells = [row]
         | _ -> false)
     && List.for_all (function
       | Wire.Array [ _; Wire.Int _; _; Wire.String _;
                      (Wire.Int _ | Wire.Nil); Wire.Array _; _; _ ] -> true
       | _ -> false) cells)

let test_all_pages_pinned_window () =
  let conn, u = render_resource_fixture () in
  let view = add_view conn "all-pages" in
  let pages = List.init 60 (fun _ -> next_uuid ()) in
  let page i uuid =
    Printf.sprintf
      "{:block/uuid %s :block/title \"Window %d\" :block/name \"window %d\" \
        :block/tags :logseq.class/Page :block/updated-at %d}"
      (quid uuid) i i (2000000000000 - i)
  in
  tx conn ("[" ^ String.concat " " (List.mapi page pages) ^ "]");
  let edited = List.nth pages 45 in
  let window ?position ?(input = "") ?(exclude_tag = false) offset =
    let filters =
      if not exclude_tag then [] else
        [kw "filters", Wire.Map [kw "filters", Wire.Array [
          Wire.Array [kw "block/tags"; kw "is-not"; Wire.Set [wu (u "view-owner")]]]]]
    in
    let fields =
      [ kw "feature-type", kw "all-pages"; kw "all-pages-table?", Wire.Bool true
      ; kw "sorting", Wire.Array [Wire.Map [kw "id", kw "block/updated-at"; kw "asc?", Wire.Bool false]]
      ; kw "initial-row-count", Wire.Int 10; kw "row-offset", Wire.Int offset
      ; kw "input", Wire.String input ]
      @ filters @ (match position with
        | None -> []
        | Some index -> [kw "pinned-row", Wire.Array [wu edited; Wire.Int index]])
    in
    let result = call_resource_raw (db_of conn) (wkey [kw "view-data"; wu view; Wire.Map fields]) in
    let cells = match slot_get (kw "table-rows") result.value with
      | Some (Wire.Array cells) -> cells
      | _ -> Alcotest.fail "Expected a bounded All Pages projection" in
    let ids = List.map (function
      | Wire.Array (Wire.String uuid :: _) -> uuid
      | _ -> Alcotest.fail "Missing projected page") cells in
    ids, cells, slot_get (kw "count") result.value
  in
  let before, _, count = window 40 in
  let matching, _, _ = window ~exclude_tag:true 40 in
  check "the edited page starts in the scrolled window"
    (List.nth before 5 = edited && List.nth matching 5 = edited);
  let earlier, _, _ = window ~position:5 0 in
  check "a pin can bring a later page forward without losing its neighbor"
    (List.nth earlier 5 = edited && List.filter ((<>) edited) earlier = list_take 9 pages);
  tx conn (Printf.sprintf
    "[[:db/add %s :block/tags %s] [:db/add %s :block/updated-at 2100000000000]]"
    (uref edited) (uref (u "view-owner")) (uref edited));
  let moved, _, _ = window 40 in
  check "the unpinned edit sorts above this window" (not (List.mem edited moved));
  Db_view.index_scans_reset ();
  let pinned, cells, after_count = window ~position:45 40 in
  check "changing the pin reuses the sorted prefix"
    (not (Hashtbl.mem Db_view.index_scans "block/updated-at"));
  check "the new tag is visible at the original absolute position"
    (before = pinned && count = after_count &&
     match List.nth cells 5 with
     | Wire.Array [_; _; _; _; _; Wire.Array [_; _]; _; _] -> true
     | _ -> false);
  let joined input = List.concat_map (fun offset ->
    let ids, _, _ = window ~position:45 ~input offset in ids) [0; 10; 20; 30; 40; 50] in
  check "pinned windows have neither duplicates nor gaps"
    (joined "" = pages && joined "window" = pages);
  let filtered, _, _ = window ~position:45 ~exclude_tag:true 40 in
  let expected, _, _ = window ~exclude_tag:true 40 in
  check "adding the excluded tag removes the page even when pinned"
    (filtered = expected && not (List.mem edited filtered));
  let first, _, _ = window 0 in
  check "release restores the normal order on the same snapshot" (List.hd first = edited)

let test_class_view_updated_at_scope () =
  let conn, u = render_resource_fixture () in
  let watch () =
    let key = wkey [ kw "view-data"; wu (u "view-a")
                   ; Wire.Map [ kw "feature-type", kw "class-objects"
                              ; kw "initial-row-count", Wire.Int 1 ] ] in
    (call_resource (db_of conn) key).watch_keys in
  let hit keys name stamp =
    let id = entity_id (db_of conn) (u name) in
    Datascript.transact_conn_string conn
      (Printf.sprintf "[[:db/add %d :block/updated-at %d]]" id stamp)
    |> Render_affected_keys.affected_keys
    |> List.exists (wkey_has keys) in
  let keys = watch () in
  check "an unrelated page update leaves the class view alone" (not (hit keys "page" 10));
  check "a member timestamp changes the default sort" (hit keys "view-row" 20);
  let owner = entity_id (db_of conn) (u "view-owner") in
  let page = entity_id (db_of conn) (u "page") in
  tx conn (Printf.sprintf
    "[{:db/id -1 :block/uuid %s :block/title \"Child\" :block/tags :logseq.class/Tag :logseq.property.class/extends %d}
      [:db/add %d :block/tags -1]]" (quid (next_uuid ())) owner page);
  check "a subclass member timestamp changes the sort" (hit (watch ()) "page" 30);
  let property_id = entity_id (db_of conn) (u "property-page") in
  tx conn (Printf.sprintf "[[:db/add %d :logseq.property.class/properties %d]]" owner property_id);
  let scope feature view =
    let key = wkey [ kw "view-data"; wu view; Wire.Map [kw "feature-type", kw feature] ] in
    (call_resource (db_of conn) key).watch_keys in
  let properties = scope "property-objects" (add_view ~owner:(u "property-page") conn "property-objects") in
  check "an unrelated timestamp leaves the property view alone" (not (hit properties "property-visible-child" 40));
  check "a direct property value changes the timestamp sort" (hit properties "property-filtered-child" 50);
  check "the declaring class changes the property sort" (hit properties "view-row" 60);
  check "an inherited property changes the sort" (hit properties "page" 70);
  let pages = scope "all-pages" (add_view conn "all-pages") in
  check "a block timestamp leaves the page view alone" (not (hit pages "property-visible-child" 80));
  check "a page timestamp changes the page sort" (hit pages "page" 90);
  let refs = scope "linked-references" (add_view ~owner:(u "page") conn "linked-references") in
  check "a non-reference timestamp leaves linked references alone" (not (hit refs "property-visible-child" 100));
  let reference = entity_id (db_of conn) (u "reference-block") in
  tx conn (Printf.sprintf "[[:db/add %d :block/refs %d]]" reference page);
  check "a referring row timestamp changes the sort" (hit refs "reference-block" 110);
  let alias = entity_id (db_of conn) (u "class-page") in
  tx conn (Printf.sprintf
    "[[:db/add %d :block/alias %d] [:db/retract %d :block/refs %d] [:db/add %d :block/refs %d]]"
    page alias reference page reference alias);
  let aliases = scope "linked-references" (add_view ~owner:(u "page") conn "linked-references") in
  check "a row referencing an alias changes the sort" (hit aliases "reference-block" 120);
  let view = entity_id (db_of conn) (u "view-a") in
  tx conn (Printf.sprintf
    "[[:db/add %d :logseq.property.view/group-by-property :block/tags]
      [:db/add %d :logseq.property.view/sort-groups-by-property :block/updated-at]]" view view);
  check "timestamp-sorted group labels keep the global watch"
    (hit (watch ()) "property-visible-child" 130)

(* class-objects-view-data-returns-the-first-window-ids-without-row-snapshots-test *)
let test_class_objects_view_data_returns_first_window_ids () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "view-data"; wu (u "view-a")
         ; Wire.Map
             [ kw "feature-type", kw "class-objects"
             ; kw "sorting", sorting_title_asc
             ; kw "initial-row-count", Wire.Int 1 ] ]
  in
  let r = call_resource db resource_key in
  let rows =
    match slot_get (kw "rows") r.value with
    | Some w -> Wire.as_seq w
    | None -> []
  in
  check "one row" (List.length rows = 1);
  check "row is view-row" (List.exists (wire_eq (wu (u "view-row"))) rows);
  check "no block slot"
    (not (wire_mem (wkey [ kw "block"; wu (u "view-row") ]) (Wire.Map r.slots_all)));
  match get_in r.value [ kw "row-previews"; wu (u "view-row") ] with
  | Some preview ->
      check "preview uuid"
        (slot_get (kw "block/uuid") preview = Some (wu (u "view-row")));
      check "preview title"
        (slot_get (kw "block/title") preview = Some (Wire.String "Object row"));
      check "preview flag"
        (slot_get (kw "block.temp/first-window-preview?") preview
         = Some (Wire.Bool true));
      check "preview id"
        (match slot_get (kw "db/id") preview with
         | Some (Wire.Int _) | Some (Wire.Int64 _) -> true
         | _ -> false)
  | None -> check "preview" false

(* property-objects-view-data-returns-the-first-window-ids-without-row-snapshots-test *)
let test_property_objects_view_data_returns_first_window_ids () =
  let conn, u = render_resource_fixture () in
  let property_view = add_view ~owner:(u "property-page") conn "property-objects" in
  let atlas_uuid = "00000000-0000-4000-9000-00000000a71a" in
  let second_uuid = "00000000-0000-4000-9000-00000000a71b" in
  tx conn
    (Printf.sprintf
       "[{:db/id -101 :block/uuid %s :block/tx-id 25 :block/title \"Atlas\" :block/name \"atlas\" :block/tags :logseq.class/Page}
         {:db/id -102 :block/uuid %s :block/tx-id 25 :block/title \"Zebra discuss [[%s]]\" :block/page [:block/uuid %s] :block/parent [:block/uuid %s] :block/order \"c0\" :block/refs -101 :user.property/page-mode \"set\"}]"
       (quid atlas_uuid) (quid second_uuid) atlas_uuid
       (quid (u "property-page")) (quid (u "property-page")));
  let db = db_of conn in
  let first_key =
    wkey [ kw "view-data"; wu property_view
         ; Wire.Map
             [ kw "feature-type", kw "property-objects"
             ; kw "sorting", sorting_title_asc
             ; kw "initial-row-count", Wire.Int 1 ] ]
  in
  let r = call_resource db first_key in
  let rows =
    match slot_get (kw "rows") r.value with
    | Some w -> Wire.as_seq w
    | None -> []
  in
  check "first window has one row" (List.length rows = 1);
  check "first window total count is 2"
    (slot_get (kw "count") r.value = Some (Wire.Int 2));
  check "first row is property-filtered-child"
    (List.exists (wire_eq (wu (u "property-filtered-child"))) rows);
  check "no block slot"
    (not (wire_mem (wkey [ kw "block"; wu (u "property-filtered-child") ]) (Wire.Map r.slots_all)));
  check "row preview present"
    (Option.is_some (get_in r.value [ kw "row-previews"; wu (u "property-filtered-child") ]));
  let second_key =
    wkey [ kw "view-data"; wu property_view
         ; Wire.Map
             [ kw "feature-type", kw "property-objects"
             ; kw "sorting", sorting_title_asc
             ; kw "initial-row-count", Wire.Int 1
             ; kw "row-offset", Wire.Int 1 ] ]
  in
  let r2 = call_resource db second_key in
  let rows2 =
    match slot_get (kw "rows") r2.value with
    | Some w -> Wire.as_seq w
    | None -> []
  in
  check "second window has one row" (List.length rows2 = 1);
  check "second row is second_uuid"
    (List.exists (wire_eq (wu second_uuid)) rows2);
  let search_key =
    wkey [ kw "view-data"; wu property_view
         ; Wire.Map
             [ kw "feature-type", kw "property-objects"
             ; kw "sorting", sorting_title_asc
             ; kw "input", Wire.String "Atlas" ] ]
  in
  let r_search = call_resource db search_key in
  let search_rows =
    match slot_get (kw "rows") r_search.value with
    | Some w -> Wire.as_seq w
    | None -> []
  in
  check "search by linked page name finds UUID-referenced row"
    (List.length search_rows = 1 && List.exists (wire_eq (wu second_uuid)) search_rows);
  let uuid_search_key =
    wkey [ kw "view-data"; wu property_view
         ; Wire.Map
             [ kw "feature-type", kw "property-objects"
             ; kw "sorting", sorting_title_asc
             ; kw "input", Wire.String "00000000a71a" ] ]
  in
  let r_uuid_search = call_resource db uuid_search_key in
  let uuid_search_rows =
    match slot_get (kw "rows") r_uuid_search.value with
    | Some w -> Wire.as_seq w
    | None -> []
  in
  check "search by raw referenced UUID does not match resolved title"
    (uuid_search_rows = [])

(* all-pages-view-data-row-offset-returns-the-scrolled-window-without-remaining-ids-test *)
let test_all_pages_view_data_row_offset () =
  let conn, _ = render_resource_fixture () in
  let view_uuid = add_view conn "all-pages" in
  let db = db_of conn in
  let mk_key offset =
    let kvs =
      [ kw "feature-type", kw "all-pages"
      ; kw "sorting", sorting_title_asc
      ; kw "initial-row-count", Wire.Int 2 ]
      @ (match offset with
         | Some n -> [ kw "row-offset", Wire.Int n ]
         | None -> [])
    in
    wkey [ kw "view-data"; wu view_uuid; Wire.Map kvs ]
  in
  let first_key = mk_key None in
  let offset_key = mk_key (Some 1) in
  let first_value = (call_resource db first_key).value in
  let offset_value = (call_resource db offset_key).value in
  let first_rows =
    match slot_get (kw "rows") first_value with
    | Some w -> Wire.as_seq w
    | None -> []
  in
  let offset_rows =
    match slot_get (kw "rows") offset_value with
    | Some w -> Wire.as_seq w
    | None -> []
  in
  check "first rows 2" (List.length first_rows = 2);
  check "offset rows 2" (List.length offset_rows = 2);
  check "offset starts after first"
    (match List.nth_opt first_rows 1, List.nth_opt offset_rows 0 with
     | Some a, Some b -> wire_eq a b
     | _ -> false);
  check "windows differ" (not (wire_list_eq first_rows offset_rows));
  let previews =
    match slot_get (kw "row-previews") offset_value with
    | Some (Wire.Map kvs) -> kvs
    | _ -> []
  in
  check "offset preview count" (List.length previews = List.length offset_rows);
  (match List.nth_opt offset_rows 0 with
   | Some row -> (
       match slot_get row (Wire.Map previews) with
       | Some preview ->
           check "offset preview flag"
             (slot_get (kw "block.temp/first-window-preview?") preview
              = Some (Wire.Bool true));
           check "offset preview title"
             (match slot_get (kw "block/title") preview with
              | Some (Wire.String _) -> true
              | _ -> false)
       | None -> check "offset preview" false)
   | None -> check "offset preview" false);
  let r = call_resource db offset_key in
  check "offset rows no block slots"
    (List.for_all
       (fun u -> not (wire_mem (wkey [ kw "block"; u ]) (Wire.Map r.slots_all)))
       offset_rows)

(* opaque-query-resource-declares-watch-all-test — cljs redef'd
   execute-query but only asserted watch keys; real DSL runs. *)
let test_opaque_query_resource_declares_watch_all () =
  let conn, _ = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wire_of_edn "[:query {:kind :dsl :query \"(task TODO)\"}]"
  in
  let r = call_resource db resource_key in
  check "opaque watch-keys empty" (r.watch_keys = []);
  check "opaque watch-all" r.watch_all;
  check "opaque no graph key"
    (not (wkey_has r.watch_keys (wkey [ kw "graph" ])))

(* query-view-resource-supports-transient-missing-feature-type-test *)
let test_query_view_resource_supports_transient_missing_feature_type () =
  let conn, u = render_resource_fixture () in
  let query_view = add_view conn "query-result" in
  let db = db_of conn in
  let query_view_id = entity_id db query_view in
  tx conn
    (Printf.sprintf
       "[[:db/retract %d :logseq.property.view/feature-type :query-result]]"
       query_view_id);
  let db = db_of conn in
  let resource_key =
    wkey [ kw "view-data"; wu query_view
         ; Wire.Map
             [ kw "feature-type", kw "query-result"
             ; kw "sorting", Wire.Array []
             ; kw "query-row-uuids", Wire.Array [ wu (u "view-row") ] ] ]
  in
  let r = call_resource db resource_key in
  check "transient missing feature-type rows"
    (match get_in r.value [ kw "rows" ] with
     | Some w ->
         wire_eq w (Wire.Array [ wu (u "view-row") ])
     | None -> false);
  check "watch view entity"
    (wkey_has r.watch_keys (wkey [ kw "entity"; wu query_view ]))

(* view-data-resource-normalizes-grouped-and-grouped-list-partitions-test *)
let test_view_data_resource_normalizes_partitions () =
  (* testing "grouped scalar rows" *)
  (let conn, u = render_resource_fixture () in
   let db = db_of conn in
   let view_id = entity_id db (u "view-a") in
   tx conn
     (Printf.sprintf
        "[[:db/add %d :logseq.property.view/group-by-property :block/title]]"
        view_id);
   let db = db_of conn in
   let resource_key =
     wkey [ kw "view-data"; wu (u "view-a")
          ; Wire.Map
              [ kw "feature-type", kw "class-objects"
              ; kw "sorting", sorting_title_asc ] ]
   in
   let expected =
     Wire.Map
       [ kw "partition", kw "grouped"
       ; kw "count", Wire.Int 1
       ; ( kw "groups"
         , Wire.Array
             [ Wire.Map
                 [ ( kw "value"
                   , Wire.Map
                       [ kw "kind", kw "scalar"
                       ; kw "value", Wire.String "Object row" ] )
                 ; kw "rows", Wire.Array [ wu (u "view-row") ] ] ] ) ]
   in
   assert_resource_envelope db resource_key
     [ wkey [ kw "entity"; wu (u "view-a") ]
     ; wkey [ kw "entity"; wu (u "view-owner") ]
     ; wkey [ kw "class-membership"; wu (u "view-owner") ]
     ; wkey [ kw "class-tree" ]
     ; wkey [ kw "attr"; kw "block/title" ]
     ; wkey [ kw "attr"; kw "block/journal-day" ] ]
     expected (call_resource db resource_key));
  (* testing "grouped list rows" *)
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let view_id = entity_id db (u "view-a") in
  let owner_id = entity_id db (u "view-owner") in
  let row_id = entity_id db (u "view-row") in
  let child_id = entity_id db (u "journal-child-a") in
  let grandchild_id = entity_id db (u "journal-grandchild") in
  tx conn
    (Printf.sprintf
       "[[:db/retract %d :block/tags %d]
         [:db/add %d :block/tags %d]
         [:db/add %d :block/tags %d]
         [:db/add %d :logseq.property.view/group-by-property :block/page]
         [:db/add %d :logseq.property.view/type :logseq.property.view/type.list]]"
       row_id owner_id child_id owner_id grandchild_id owner_id view_id
       view_id);
  let db = db_of conn in
  let resource_key =
    wkey [ kw "view-data"; wu (u "view-a")
         ; Wire.Map
             [ kw "feature-type", kw "class-objects"
             ; kw "sorting", sorting_title_asc ] ]
  in
  let r = call_resource db resource_key in
  assert_resource_envelope db resource_key
    [ wkey [ kw "entity"; wu (u "view-a") ]
    ; wkey [ kw "entity"; wu (u "view-owner") ]
    ; wkey [ kw "class-membership"; wu (u "view-owner") ]
    ; wkey [ kw "class-tree" ]
    ; wkey [ kw "attr"; kw "block/title" ]
    ; wkey [ kw "attr"; kw "block/page" ]
    ; wkey [ kw "attr"; kw "block/journal-day" ]
    ; wkey [ kw "attr"; kw "block/parent" ]
    ; wkey [ kw "attr"; kw "block/order" ] ]
    r.value r;
  check "grouped-list partition"
    (slot_get (kw "partition") r.value = Some (kw "grouped-list"));
  check "grouped-list count"
    (slot_get (kw "count") r.value = Some (Wire.Int 2));
  let group =
    match slot_get (kw "groups") r.value with
    | Some (Wire.Array (g :: _)) -> Some g
    | _ -> None
  in
  (match group with
   | Some g ->
       check "group value"
         (wire_eq
            (Option.value (slot_get (kw "value") g) ~default:Wire.Nil)
            (Wire.Map [ kw "kind", kw "entity"; kw "uuid", wu (u "journal-a") ]));
       let partitions =
         match slot_get (kw "partitions") g with
         | Some w -> Wire.as_seq w
         | None -> []
       in
       let pairs =
         List.sort_uniq Stdlib.compare
           (List.filter_map
              (fun p ->
                match slot_get (kw "breadcrumb-uuid") p, slot_get (kw "rows") p with
                | Some b, Some rs -> Some (norm_wire b, norm_wire rs)
                | _ -> None)
              partitions)
       in
       check "grouped-list partitions"
         (pairs
          = List.sort_uniq Stdlib.compare
              [ ( wu (u "journal-child-a")
                , Wire.Array [ wu (u "journal-child-a") ] )
              ; ( wu (u "journal-grandchild")
                , Wire.Array [ wu (u "journal-grandchild") ] ) ]);
       check "nested rows are uuids"
         (List.for_all
            (fun p ->
              match slot_get (kw "rows") p with
              | Some w ->
                  List.for_all
                    (function Wire.Map _ -> false | _ -> true)
                    (Wire.as_seq w)
              | None -> false)
            partitions)
   | None -> check "grouped-list group" false)

(* unlinked-references-resource-normalizes-list-partitions-test — cljs
   with-redefs maps to Db_view.get_view_data_override because the purpose is
   wire-shape normalization of a list partition, not view querying. *)
let test_unlinked_references_resource_normalizes_list_partitions () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let view_id = entity_id db (u "view-a") in
  tx conn
    (Printf.sprintf
       "[[:db/add %d :logseq.property.view/feature-type :unlinked-references]]"
       view_id);
  let db = db_of conn in
  let owner_id = entity_id db (u "view-owner") in
  let row_id = entity_id db (u "view-row") in
  let resource_key =
    wkey [ kw "view-data"; wu (u "view-a")
         ; Wire.Map
             [ kw "feature-type", kw "unlinked-references"
             ; kw "sorting"
             , Wire.Array
                 [ Wire.Map
                     [ kw "id", kw "block/updated-at"; kw "asc?", Wire.Bool false ] ]
             ; kw "input", Wire.String ""
             ; kw "group-by-property-ident", kw "block/page" ] ]
  in
  let injected =
    Wire.Map
      [ kw "count", Wire.Int 1
      ; ( kw "data"
        , Wire.Array
            [ Wire.Array
                [ Wire.Map
                    [ kw "db/id", Wire.Int owner_id
                    ; kw "block/uuid", wu (u "view-owner") ]
                ; Wire.Array
                    [ Wire.Array
                        [ wu (u "view-row")
                        ; Wire.List
                            [ Wire.Map
                                [ kw "db/id", Wire.Int row_id
                                ; kw "block/parent", wu (u "view-owner") ] ] ] ] ] ] ) ]
  in
  with_override Db_view.get_view_data_override
    (fun (_ : db) (_ : int option) (_ : Wire.t) -> injected)
    (fun () ->
      let r = call_resource db resource_key in
      let expected =
        Wire.Map
          [ kw "partition", kw "grouped-list"
          ; kw "count", Wire.Int 1
          ; ( kw "groups"
            , Wire.Array
                [ Wire.Map
                    [ ( kw "value"
                      , Wire.Map
                          [ kw "kind", kw "entity"; kw "uuid", wu (u "view-owner") ] )
                    ; ( kw "partitions"
                      , Wire.Array
                          [ Wire.Map
                              [ kw "breadcrumb-uuid", wu (u "view-row")
                              ; kw "rows", Wire.Array [ wu (u "view-row") ] ] ] ) ] ] ) ]
      in
      check "list partitions normalized" (wire_eq r.value expected))

(* view-data-resource-watches-effective-persisted-configuration-test — the
   injected empty result keeps this assertion focused on watch-key selection;
   the persisted configuration itself is transacted and read by the real
   render path. *)
let test_view_data_resource_watches_effective_persisted_configuration () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let view_id = entity_id db (u "view-a") in
  tx conn
    (Printf.sprintf
       "[[:db/add %d :logseq.property.table/sorting [{:id :block/created-at :asc? true}]]
         [:db/add %d :logseq.property.table/filters {:or? false :filters [[:block/title :text-contains \"Object\"]]}]
         [:db/add %d :logseq.property.view/group-by-property :block/tags]
         [:db/add %d :logseq.property.view/sort-groups-by-property :user.property/page-mode]]"
       view_id view_id view_id view_id);
  let db = db_of conn in
  let resource_key =
    wkey [ kw "view-data"; wu (u "view-a")
         ; Wire.Map
             [ kw "feature-type", kw "class-objects"
             ; kw "sorting"
             , Wire.Array
                 [ Wire.Map
                     [ kw "id", kw "block/updated-at"; kw "asc?", Wire.Bool false ] ]
             ; kw "filters"
             , wire_of_edn "{:or? false :filters [[:block/page :is #{}]]}"
             ; kw "group-by-property-ident", kw "block/page"
             ; kw "input", Wire.String "Object" ] ]
  in
  with_override Db_view.get_view_data_override
    (fun (_ : db) (_ : int option) (_ : Wire.t) ->
      Wire.Map [ kw "count", Wire.Int 0; kw "data", Wire.Array [] ])
    (fun () ->
      let expected =
        Wire.Map
          [ kw "partition", kw "grouped"; kw "count", Wire.Int 0
          ; kw "groups", Wire.Array [] ]
      in
      let r = call_resource db resource_key in
      assert_resource_envelope db resource_key
        [ wkey [ kw "entity"; wu (u "view-a") ]
        ; wkey [ kw "entity"; wu (u "view-owner") ]
        ; wkey [ kw "class-membership"; wu (u "view-owner") ]
        ; wkey [ kw "class-tree" ]
        ; wkey [ kw "attr"; kw "block/created-at" ]
        ; wkey [ kw "attr"; kw "block/title" ]
        ; wkey [ kw "attr"; kw "block/tags" ]
        ; wkey [ kw "attr"; kw "user.property/page-mode" ] ]
        expected r;
      check "transient sorting not watched"
        (not (wkey_has r.watch_keys (wkey [ kw "attr"; kw "block/updated-at" ])));
      check "transient filter/grouping not watched"
        (not (wkey_has r.watch_keys (wkey [ kw "attr"; kw "block/page" ]))))

(* query-resource-executes-dsl-with-only-serialized-context-test — the row is
   injected so the assertion can capture the exact execution context without
   depending on DSL task matching. *)
let test_query_resource_executes_dsl_with_only_serialized_context () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let query_string = "(task TODO)" in
  let resource_key =
    wire_of_edn
      "[:query {:kind :dsl :query \"(task TODO)\" :cards? false
        :current-page-title \"Page Identity\" :today-day 20200101}]"
  in
  let calls = ref [] in
  with_override Db_query_dsl.execute_query_override
    (fun (_ : db) requested (opts : Db_query_dsl.exec_opts) ->
      calls := (requested, opts) :: !calls;
      Some [ [ query_block_row db (u "view-row") ] ])
    (fun () ->
      let r = call_resource db resource_key in
      (match !calls with
       | [ (requested, opts) ] ->
           check "dsl query string" (requested = query_string);
           check "dsl cards" (not opts.opt_cards);
           check "dsl current page"
             (opts.opt_current_page_title = Some "Page Identity");
           check "dsl today day"
             (match opts.opt_today_day with
              | Some day -> Time.journal_day_of_local_date day = 20200101
              | None -> false);
           check "dsl block attrs"
             (opts.opt_block_attrs
              = Some "[:db/id :block/uuid {:block/parent [:db/id]}]")
       | _ -> check "one dsl execution" false);
      assert_resource_envelope db resource_key
        [ wkey [ kw "graph" ] ]
        (Wire.Map [ kw "rows", Wire.Array [ wu (u "view-row") ] ])
        r)

(* blank-dsl-query-resource-renders-an-empty-result-test *)
let test_blank_dsl_query_resource_renders_empty_result () =
  let conn, _ = render_resource_fixture () in
  let db = db_of conn in
  let resource_key = wire_of_edn "[:query {:kind :dsl :query \"\"}]" in
  let expected =
    Wire.Map [ kw "rows", Wire.Array [] ]
  in
  assert_resource_envelope db resource_key
    [ wkey [ kw "graph" ] ] expected (call_resource db resource_key)

let test_query_resource_input_attribute () =
  let conn, u = render_resource_fixture () in
  let key = wire_of_edn
    {|[:query {:kind :datalog :query [:find (pull ?b [:block/uuid])
        :in $ ?a :where [?b :block/uuid ?u] [?b ?a "First child"]] :inputs [:block/title]}]|} in
  let r = call_resource (db_of conn) key in
  check "title input matches the selected child"
    (get_in r.value [kw "rows"] = Some (Wire.Array [wu (u "journal-child-a")]));
  check "a title edit invalidates the query"
    (r.watch_all || wkey_has r.watch_keys (wkey [kw "attr"; kw "block/title"]));
  let dynamic = wire_of_edn
    {|[:query {:kind :datalog :query [:find (pull ?b [:block/uuid])
        :where [?p :db/ident ?a] [?b ?a "right"]]}]|} in
  let dynamic_result = call_resource (db_of conn) dynamic in
  check "attribute resolved from another clause returns the matching block"
    (get_in dynamic_result.value [kw "rows"] = Some (Wire.Array [wu (u "resource-block")]));
  check "a property edit invalidates the dynamic query"
    (dynamic_result.watch_all || wkey_has dynamic_result.watch_keys
       (wkey [kw "attr"; kw "user.property/positioned"]));
  let fixed = wire_of_edn
    {|[:query {:kind :datalog :query [:find ?b :where [?b :block/title "First child"]]}]|} in
  let fixed_result = call_resource (db_of conn) fixed in
  check "a scalar projection keeps its fixed attribute watch"
    (not fixed_result.watch_all &&
     wkey_has fixed_result.watch_keys (wkey [kw "attr"; kw "block/title"]))

(* query-resource-resolves-advanced-page-block-and-today-inputs-test *)
let test_query_resource_resolves_advanced_inputs () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let query =
    wire_of_edn
      "[:find (pull ?child [:block/uuid])
        :in $ ?current-page ?query-page ?current-block ?parent-block ?today
        :where
        [?child :block/parent ?current-block]
        [?current-block :block/parent ?parent-block]
        [?current-block :block/page ?page]
        [?page :block/name ?query-page]
        [(= ?current-page ?query-page)]
        [(= ?today 20200101)]]"
  in
  let resource_key =
    wkey [ kw "query"
         ; Wire.Map
             [ kw "kind", kw "datalog"
             ; kw "query", query
             ; ( kw "inputs"
               , Wire.Array
                   [ kw "current-page"; kw "query-page"
                   ; kw "current-block"; kw "parent-block"
                   ; kw "today" ] )
             ; kw "current-block-uuid", wu (u "journal-child-a")
             ; kw "today-day", Wire.Int 20200101 ] ]
  in
  let expected =
    Wire.Map [ kw "rows", Wire.Array [ wu (u "journal-grandchild") ] ]
  in
  assert_resource_envelope db resource_key
    (datalog_query_watch_keys resource_key)
    expected (call_resource db resource_key)

(* query-resource-keeps-escaped-paren-regex-inputs-test — OCaml re-pattern is
   lazy and Regex serializes to Wire.String (see header). *)
let test_query_resource_keeps_escaped_paren_regex_inputs () =
  let conn, _ = render_resource_fixture () in
  let db = db_of conn in
  let matcher =
    "\\([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\)"
  in
  let query =
    wire_of_edn
      "[:find ?regex :in $ ?matcher :where [(re-pattern ?matcher) ?regex]]"
  in
  let resource_key =
    wkey [ kw "query"
         ; Wire.Map
             [ kw "kind", kw "datalog"
             ; kw "query", query
             ; kw "inputs", Wire.Array [ Wire.String matcher ] ] ]
  in
  let r = call_resource db resource_key in
  match get_in r.value [ kw "rows" ] with
  | Some (Wire.Array (first :: _)) ->
      check "regex row value" (wire_eq first (Wire.String matcher))
  | _ -> check "regex row value" false

(* render-snapshots-isolates-failing-query-resources-test *)
let test_render_snapshots_isolates_failing_query_resources () =
  let conn, _ = render_resource_fixture () in
  let db = db_of conn in
  let journals_key = wkey [ kw "journals" ] in
  let failing_query =
    wkey [ kw "query"
         ; Wire.Map
             [ kw "kind", kw "datalog"
             ; kw "query"
             , wire_of_edn
                 "[:find ?regex :in $ ?matcher :where [(re-pattern ?matcher) ?regex]]"
             ; kw "inputs", Wire.Array [ Wire.String "(" ] ] ]
  in
  let response =
    Render_resource.render_snapshots db
      (Wire.Map
         [ kw "blocks", Wire.Array []
         ; kw "children", Wire.Array []
         ; kw "resources", Wire.Array [ failing_query; journals_key ] ])
      default_runtime
  in
  check "sibling no error"
    (get_in response [ kw "slots"; wkey [ kw "resource"; journals_key ]; kw "error" ]
     = None);
  check "sibling value vector"
    (match get_in response [ kw "slots"; wkey [ kw "resource"; journals_key ]; kw "value" ] with
     | Some (Wire.Array _) -> true
     | _ -> false);
  check "failing query error message"
    (match
       get_in response
         [ kw "slots"; wkey [ kw "resource"; failing_query ]; kw "value"
         ; kw "error"; kw "message" ]
     with
     | Some (Wire.String m) -> string_contains m "Invalid regular expression"
     | _ -> false);
  check "failing query rows empty"
    (match
       get_in response
         [ kw "slots"; wkey [ kw "resource"; failing_query ]; kw "value"; kw "rows" ]
     with
     | Some (Wire.Array []) -> true
     | _ -> false);
  check "isolation transit"
    (try
       wire_eq
         (Transit_codec.of_string (Transit_codec.to_string response))
         response
     with _ -> false)

(* render-snapshots-isolates-view-data-resource-failures-test — the override
   is the cljs with-redefs failure seam; sibling snapshot assembly and error
   degradation run through the real engine. *)
let test_render_snapshots_isolates_view_data_resource_failures () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let journals_key = wkey [ kw "journals" ] in
  let failing_view =
    wkey [ kw "view-data"; wu (u "view-a")
         ; Wire.Map
             [ kw "feature-type", kw "class-objects"
             ; kw "sorting", sorting_title_asc ] ]
  in
  with_override Db_view.get_view_data_override
    (fun (_ : db) (_ : int option) (_ : Wire.t) ->
      raise
        (Dispatcher.Exn_info
           ( "Cannot compare 1 to :logseq.property/empty-placeholder"
           , [ (kw "sort", kw "logseq.property/scheduled") ] )))
    (fun () ->
      let response =
        Render_resource.render_snapshots db
          (Wire.Map
             [ kw "blocks", Wire.Array []
             ; kw "children", Wire.Array []
             ; kw "resources", Wire.Array [ failing_view; journals_key ] ])
          default_runtime
      in
      check "sibling no error"
        (get_in response [ kw "slots"; wkey [ kw "resource"; journals_key ]; kw "error" ]
         = None);
      check "sibling value vector"
        (match get_in response [ kw "slots"; wkey [ kw "resource"; journals_key ]; kw "value" ] with
         | Some (Wire.Array _) -> true
         | _ -> false);
      check "view error message"
        (match
           get_in response
             [ kw "slots"; wkey [ kw "resource"; failing_view ]; kw "value"
             ; kw "error"; kw "message" ]
         with
         | Some (Wire.String m) -> string_contains m "Cannot compare 1"
         | _ -> false);
      check "view rows empty"
        (match
           get_in response
             [ kw "slots"; wkey [ kw "resource"; failing_view ]; kw "value"; kw "rows" ]
         with
         | Some (Wire.Array []) -> true
         | _ -> false);
      check "view partition flat"
        (get_in response
           [ kw "slots"; wkey [ kw "resource"; failing_view ]; kw "value"; kw "partition" ]
         = Some (kw "flat"));
      check "view failure watches all"
        (get_in response
           [ kw "slots"; wkey [ kw "resource"; failing_view ]; kw "watch"; kw "all?" ]
         = Some (Wire.Bool true));
      check "view isolation transit"
        (try
           wire_eq
             (Transit_codec.of_string (Transit_codec.to_string response))
             response
         with _ -> false))

(* render-snapshots-isolates-incomplete-dsl-query-resources-test *)
let test_render_snapshots_isolates_incomplete_dsl_query_resources () =
  let conn, _ = render_resource_fixture () in
  let db = db_of conn in
  let journals_key = wkey [ kw "journals" ] in
  (* Incomplete syntax while editing a /query block. *)
  let failing_query =
    wkey [ kw "query"
         ; Wire.Map
             [ kw "kind", kw "dsl"; kw "query", Wire.String "((and)" ] ]
  in
  let response =
    Render_resource.render_snapshots db
      (Wire.Map
         [ kw "blocks", Wire.Array []
         ; kw "children", Wire.Array []
         ; kw "resources", Wire.Array [ failing_query; journals_key ] ])
      default_runtime
  in
  check "sibling no error"
    (get_in response [ kw "slots"; wkey [ kw "resource"; journals_key ]; kw "error" ]
     = None);
  check "sibling value vector"
    (match get_in response [ kw "slots"; wkey [ kw "resource"; journals_key ]; kw "value" ] with
     | Some (Wire.Array _) -> true
     | _ -> false);
  check "failing query error message"
    (match
       get_in response
         [ kw "slots"; wkey [ kw "resource"; failing_query ]; kw "value"
         ; kw "error"; kw "message" ]
     with
     | Some (Wire.String _) -> true
     | _ -> false);
  check "failing query rows empty"
    (match
       get_in response
         [ kw "slots"; wkey [ kw "resource"; failing_query ]; kw "value"; kw "rows" ]
     with
     | Some (Wire.Array []) -> true
     | _ -> false);
  check "isolation transit"
    (try
       wire_eq
         (Transit_codec.of_string (Transit_codec.to_string response))
         response
     with _ -> false)

(* render-snapshots-keeps-query-error-data-transit-safe-test *)
let test_render_snapshots_keeps_query_error_data_transit_safe () =
  let conn, _ = render_resource_fixture () in
  let db = db_of conn in
  let journals_key = wkey [ kw "journals" ] in
  (* A readable but invalid DSL query: the datascript parser reports
     unknown vars. cljs ex-data carries deftyped AST nodes transit cannot
     encode; the OCaml engine reports a message-only error. *)
  let failing_query =
    wkey [ kw "query"
         ; Wire.Map
             [ kw "kind", kw "dsl"; kw "query", Wire.String "((and))" ] ]
  in
  let response =
    Render_resource.render_snapshots db
      (Wire.Map
         [ kw "blocks", Wire.Array []
         ; kw "children", Wire.Array []
         ; kw "resources", Wire.Array [ failing_query; journals_key ] ])
      default_runtime
  in
  check "sibling no error"
    (get_in response [ kw "slots"; wkey [ kw "resource"; journals_key ]; kw "error" ]
     = None);
  check "sibling value vector"
    (match get_in response [ kw "slots"; wkey [ kw "resource"; journals_key ]; kw "value" ] with
     | Some (Wire.Array _) -> true
     | _ -> false);
  check "failing query error message"
    (match
       get_in response
         [ kw "slots"; wkey [ kw "resource"; failing_query ]; kw "value"
         ; kw "error"; kw "message" ]
     with
     | Some (Wire.String _) -> true
     | _ -> false);
  check "failing query rows empty"
    (match
       get_in response
         [ kw "slots"; wkey [ kw "resource"; failing_query ]; kw "value"; kw "rows" ]
     with
     | Some (Wire.Array []) -> true
     | _ -> false);
  check "query error payloads transit"
    (try
       wire_eq
         (Transit_codec.of_string (Transit_codec.to_string response))
         response
     with _ -> false)

(* :entity-title resource (cljs 8e11118390 has no dedicated worker test;
   covered here so the resource does not regress). *)
let test_entity_title_resource_resolves_property_title () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key = wkey [ kw "entity-title"; kw "user.property/display" ] in
  assert_resource_envelope db resource_key
    [ wkey [ kw "attr"; kw "db/ident" ]
    ; wkey [ kw "entity"; wu (u "display-property") ] ]
    (Wire.String "Display")
    (call_resource db resource_key)

let test_entity_title_resource_watches_ident_for_missing_lookup () =
  let conn, _ = render_resource_fixture () in
  let db = db_of conn in
  let resource_key = wkey [ kw "entity-title"; kw "user.property/missing" ] in
  assert_resource_envelope db resource_key
    [ wkey [ kw "attr"; kw "db/ident" ] ]
    Wire.Nil
    (call_resource db resource_key)

(* query-resource-injects-built-in-rules-and-merges-user-rules-test *)
let test_query_resource_injects_builtin_rules () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let query_without_rules =
    wire_of_edn
      "[:find (pull ?b [:block/uuid])
        :in $ ?target-uuid
        :where
        (has-ref ?b ?target)
        [?target :block/uuid ?target-uuid]]"
  in
  let query_with_user_rules =
    wire_of_edn
      "[:find (pull ?b [:block/uuid])
        :in $ ?target-uuid %
        :where
        (custom-ref ?b ?target)
        (has-ref ?b ?target)
        [?target :block/uuid ?target-uuid]]"
  in
  let user_rules =
    wire_of_edn "[[(custom-ref ?b ?target) [?b :block/refs ?target]]]"
  in
  List.iter
    (fun spec ->
      let resource_key = wkey [ kw "query"; spec ] in
      let expected =
        Wire.Map [ kw "rows", Wire.Array [ wu (u "reference-block") ] ]
      in
      assert_resource_envelope db resource_key
        (datalog_query_watch_keys resource_key)
        expected (call_resource db resource_key))
    [ Wire.Map
        [ kw "kind", kw "datalog"
        ; kw "query", query_without_rules
        ; kw "inputs", Wire.Array [ wu (u "resource-block") ] ]
    ; Wire.Map
        [ kw "kind", kw "datalog"
        ; kw "query", query_with_user_rules
        ; kw "inputs", Wire.Array [ wu (u "resource-block") ]
        ; kw "rules", user_rules ] ]

(* query-resource-preserves-scalar-tuples-test *)
let test_query_resource_preserves_scalar_tuples () =
  let conn, _ = render_resource_fixture () in
  let db = db_of conn in
  let query =
    wire_of_edn
      "[:find ?title ?day
        :in $ ?day
        :where
        [?page :block/journal-day ?day]
        [?page :block/title ?title]]"
  in
  let resource_key =
    wkey [ kw "query"
         ; Wire.Map
             [ kw "kind", kw "datalog"
             ; kw "query", query
             ; kw "inputs", Wire.Array [ Wire.Int 20200101 ] ] ]
  in
  let expected =
    Wire.Map
      [ ( kw "rows"
        , Wire.Array
            [ Wire.Array
                [ Wire.String "Jan 1st, 2020"; Wire.Int 20200101 ] ] ) ]
  in
  assert_resource_envelope db resource_key
    (datalog_query_watch_keys resource_key)
    expected (call_resource db resource_key)

let test_query_view_for_named_rows () =
  let conn, _ = render_resource_fixture () in
  let spec =
    wire_of_edn
      {|{:kind :datalog
         :query [:find ?title ?day :keys title day
                 :where [?page :block/journal-day ?day]
                        [?page :block/title ?title]]
         :view-edn "(fn [rows]
                      [:ol (for [{:keys [title day]} (sort-by :day rows)
                                 :let [label (str title)]
                                 :when (> day 20200101)]
                             [:li label day])])"}|}
  in
  let result = call_resource (db_of conn) (wkey [ kw "query"; spec ]) in
  check "for binds named columns without changing the loaded tuples"
    (match Wire.get "rows" result.value, Wire.get "view" result.value with
     | Some (Wire.Array rows), Some view ->
         List.exists (wire_eq (wire_of_edn {|["Jan 2nd, 2020" 20200102]|})) rows
         && wire_eq view (wire_of_edn {|[:ol [[:li "Jan 2nd, 2020" 20200102]]]|})
     | _ -> false)

let test_query_view_uses_normalized_rows () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let title = Wire.String "Resource block" in
  let uuid = wu (u "resource-block") in
  let check_projection ?transform projection expected =
    let query =
      wire_of_edn
        (Printf.sprintf
           "[:find %s :where [?b :block/title ?title] [(= ?title \"Resource block\")] [?b :block/uuid ?uuid]]"
           projection)
    in
    let resource_key =
      wkey [ kw "query"
           ; Wire.Map
               ([ kw "kind", kw "datalog"
                ; kw "query", query
                ; kw "view-edn", Wire.String "(fn [rows] [:div (first rows)])" ]
                @ Option.to_list transform) ]
    in
    let result = call_resource db resource_key in
    check ("custom view receives normalized row for " ^ projection)
      (match Wire.get "rows" result.value, Wire.get "view" result.value with
       | Some rows, Some view ->
           wire_eq rows (Wire.Array [ expected ])
           && wire_eq view (Wire.Array [ kw "div"; expected ])
       | _ -> false)
  in
  check_projection "(pull ?b [*])" uuid;
  check_projection "?title" title;
  check_projection "(pull ?b [*]) ?title" (Wire.Array [ uuid; title ]);
  check_projection "?title"
    ~transform:(kw "result-transform-edn",
      Wire.String "(fn [rows] (map #(map string/upper-case %) rows))")
    (Wire.String "RESOURCE BLOCK");
  check_projection "?title"
    ~transform:(kw "result-transform-edn",
      Wire.String "(fn [rows] [(list (first (first rows)))])")
    (Wire.Array [ title ])

let test_query_view_skips_empty_results () =
  let conn, _ = render_resource_fixture () in
  let db = db_of conn in
  let check_empty label title transform =
    let query =
      wire_of_edn
        (Printf.sprintf
           "[:find ?title :where [?b :block/title ?title] [(= ?title %S)]]"
           title)
    in
    let resource_key =
      wkey [ kw "query"
           ; Wire.Map
               ([ kw "kind", kw "datalog"
                ; kw "query", query
                ; kw "view-edn",
                  Wire.String "(fn [rows] (if (empty? rows) (throw (ex-info \"Empty view\" {})) [:div \"Result\"]))" ]
                @ Option.to_list transform) ]
    in
    let result = call_resource db resource_key in
    check label (wire_eq result.value (Wire.Map [ kw "rows", Wire.Array [] ]))
  in
  check_empty "query returns no rows" "No matching title" None;
  check_empty "transform removes all rows" "Resource block"
    (Some (kw "result-transform-edn", Wire.String "(fn [rows] [])"))

let test_query_view_error_preserves_rows () =
  let conn, _ = render_resource_fixture () in
  let db = db_of conn in
  let query =
    wire_of_edn
      "[:find ?title :where [?b :block/title ?title] [(= ?title \"Resource block\")]]"
  in
  let resource_key =
    wkey [ kw "query"
         ; Wire.Map
             [ kw "kind", kw "datalog"
             ; kw "query", query
             ; kw "view-edn", Wire.String "(fn [_] (throw (ex-info \"View failure\" {})))" ] ]
  in
  let result = call_resource db resource_key in
  check "a custom view error retains the matched row"
    (match Wire.get "rows" result.value, Wire.get "view-error" result.value with
     | Some rows, Some (Wire.String message) ->
         wire_eq rows (Wire.Array [ Wire.String "Resource block" ])
         && message <> ""
         && Wire.get "error" result.value = None
         && Wire.get "view" result.value = None
     | _ -> false)

(* Requests run on system threads, which have a 512 KiB stack on macOS.
   The native frames of a nested comprehension need more than that. *)
let test_query_view_on_request_thread () =
  let conn, _ = render_resource_fixture () in
  let db = db_of conn in
  let evaluate view =
    let result = ref None in
    let resource_key =
      wkey [ kw "query"
           ; Wire.Map
               [ kw "kind", kw "datalog"
               ; kw "query", wire_of_edn
                   "[:find ?title ?day :where [?b :block/title ?title] [(= ?title \"Jan 2nd, 2020\")] [?b :block/journal-day ?day]]"
               ; kw "view-edn", Wire.String view ] ]
    in
    Thread.join (Thread.create (fun () ->
      result := Some (call_resource db resource_key)) ());
    (Option.get !result).value
  in
  check "nested for renders on a request thread"
    (Option.fold ~none:false
       ~some:(wire_eq (wire_of_edn {|[:table [[:tr [[:td "Jan 2nd, 2020"] [:td "20200102"]]]]]|}))
       (Wire.get "view"
          (evaluate "(fn [rows] [:table (for [r rows] [:tr (for [c r] [:td (str c)])])])")));
  check "unbounded recursion is a view error"
    (match Wire.get "view-error"
             (evaluate "(fn [_] (letfn [(f [n] (inc (f n)))] (f 0)))") with
     | Some (Wire.String message) -> message <> ""
     | _ -> false)

let test_query_resource_renders_partial_block_pulls_as_blocks () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let queries =
    [ "[:find (pull ?p [:block/journal-day])
        :in $ ?start ?end
        :where [?p :block/journal-day ?day]
        [(>= ?day ?start)] [(<= ?day ?end)]]"
    ; "[:find (pull $ ?p [:block/journal-day])
        :in $ ?start ?end
        :where [?p :block/journal-day ?day]
        [(>= ?day ?start)] [(<= ?day ?end)]]" ]
  in
  List.iteri
    (fun i q ->
      let query = wire_of_edn q in
      let resource_key =
        wkey [ kw "query"
             ; Wire.Map
                 [ kw "kind", kw "datalog"
                 ; kw "query", query
                 ; kw "inputs"
                 , Wire.Array [ Wire.Int 20200101; Wire.Int 20200102 ] ] ]
      in
      let r = call_resource db resource_key in
      (match get_in r.value [ kw "rows" ] with
       | Some (Wire.Array xs) | Some (Wire.List xs) ->
           check ("partial pulls rows " ^ string_of_int i)
             (wire_list_eq xs [ wu (u "journal-a"); wu (u "journal-b") ])
       | _ -> check ("partial pulls rows " ^ string_of_int i) false);
      let transformed_key =
        match resource_key with
        | Wire.Array [ tag; Wire.Map kvs ] ->
            Wire.Array
              [ tag
              ; Wire.Map
                  ( kvs
                  @ [ ( kw "result-transform-edn"
                      , Wire.String
                          "(fn [rows] (filter #(= 20200101 (:block/journal-day %)) rows))" )
                    ] ) ]
        | _ -> resource_key
      in
      let r2 = call_resource db transformed_key in
      match get_in r2.value [ kw "rows" ] with
      | Some (Wire.Array xs) | Some (Wire.List xs) ->
          check ("transformed rows " ^ string_of_int i)
            (wire_list_eq xs [ wu (u "journal-a") ])
      | _ -> check ("transformed rows " ^ string_of_int i) false)
    queries

(* partial-block-pull-filters-hidden-and-deleted-results-test *)
let test_partial_block_pull_filters_hidden_and_deleted () =
  let conn, u = render_resource_fixture () in
  let resource_key =
    wkey [ kw "query"
         ; Wire.Map
             [ kw "kind", kw "datalog"
             ; kw "query"
             , wire_of_edn
                 "[:find (pull ?p [:block/journal-day])
                   :where [?p :block/journal-day]]" ] ]
  in
  tx conn
    (Printf.sprintf
       "[{:block/uuid %s :logseq.property/hide? true}
         {:block/uuid %s :logseq.property/deleted-at 1000}]"
       (quid (u "journal-a")) (quid (u "journal-b")));
  let db = db_of conn in
  let r = call_resource db resource_key in
  check "hidden rows empty"
    (match get_in r.value [ kw "rows" ] with
     | Some (Wire.Array []) | Some (Wire.List []) -> true
     | _ -> false);
  check "watch hide?"
    (wkey_has r.watch_keys (wkey [ kw "attr"; kw "logseq.property/hide?" ]));
  check "watch deleted-at"
    (wkey_has r.watch_keys (wkey [ kw "attr"; kw "logseq.property/deleted-at" ]))

(* query-resource-keeps-pull-maps-without-uuid-test *)
let test_query_resource_keeps_pull_maps_without_uuid () =
  let conn, u = render_resource_fixture () in
  let doing_uuid = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:block/uuid %s :block/tx-id 20 :block/title \"Doing task\" :block/page %s :block/parent %s :block/order \"z0\" :block/tags [:logseq.class/Task] :logseq.property/status :logseq.property/status.doing}]"
       (quid doing_uuid) (uref (u "journal-a")) (uref (u "journal-a")));
  let db = db_of conn in
  let query =
    wire_of_edn
      "[:find (pull ?h [*]) (pull ?p [:block/title :block/journal-day])
        :where
        (task ?h #{\"Doing\"})
        [?h :block/page ?p]]"
  in
  let resource_key =
    wkey [ kw "query"; Wire.Map [ kw "kind", kw "datalog"; kw "query", query ] ]
  in
  let expected =
    Wire.Map
      [ ( kw "rows"
        , Wire.Array
            [ Wire.Array
                [ wu doing_uuid
                ; Wire.Map
                    [ kw "block/title", Wire.String "Jan 1st, 2020"
                    ; kw "block/journal-day", Wire.Int 20200101 ] ] ] ) ]
  in
  assert_resource_envelope db resource_key
    (datalog_query_watch_keys resource_key)
    expected (call_resource db resource_key)

(* query-resource-applies-serialized-transform-and-top-level-filter-test —
   rows are injected because the regression is renderer ordering/filtering,
   not whether the DSL task matcher happens to order database rows the same
   way. The transform itself is evaluated by the real EDN hook. *)
let test_query_resource_applies_serialized_transform_and_top_level_filter () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let query_result =
    List.map
      (fun uuid_s -> [ query_block_row db uuid_s ])
      [ u "journal-child-a"; u "journal-grandchild"; u "journal-child-b"; u "view-row" ]
  in
  let resource_key =
    wkey [ kw "query"
         ; Wire.Map
             [ kw "kind", kw "dsl"
             ; kw "query", Wire.String "(task TODO)"
             ; kw "current-block-uuid", wu (u "view-row")
             ; kw "remove-block-children?", Wire.Bool true
             ; kw "result-transform-edn", Wire.String "(fn [rows] (reverse rows))" ] ]
  in
  with_override Db_query_dsl.execute_query_override
    (fun (_ : db) (_ : string) (_ : Db_query_dsl.exec_opts) -> Some query_result)
    (fun () ->
      assert_resource_envelope db resource_key
        [ wkey [ kw "graph" ] ]
        (Wire.Map
           [ ( kw "rows"
             , Wire.Array [ wu (u "journal-child-b"); wu (u "journal-child-a") ] ) ])
        (call_resource db resource_key))

let test_query_resource_partition_by_transform_preserves_entities () =
  let conn, _ = render_resource_fixture () in
  let a, b, c = next_uuid (), next_uuid (), next_uuid () in
  let title = "中文😀" in
  let block uuid order title =
    Printf.sprintf
      "{:block/uuid %s :block/tx-id 43001 :block/title \"%s\" :block/order \"%s\"}"
      (quid uuid) title order
  in
  tx conn ("[" ^ String.concat " " [block a "a0" title; block b "a1" title; block c "a2" "é"] ^ "]");
  let key = wire_of_edn
      {|[:query {:kind :datalog
                 :query [:find ?b ?title :where [?b :block/tx-id 43001] [?b :block/title ?title]]
                 :result-transform-edn "(fn [rows]
                   (->> rows
                        (sort-by (comp :block/order first))
                        (partition-by (comp :block/title first))
                        (map first)))"}]|}
  in
  let row uuid text = Wire.Array [wu uuid; Wire.String text] in
  let check_rows label expected =
    let result = call_resource (db_of conn) key in
    check label (wire_eq result.value (Wire.kw_map ["rows", Wire.Array expected]))
  in
  check_rows "partition-by preserves entity identity" [row a title; row c "é"];
  let decomposed = (Db_test_util.unicode_sample "e_nfd") in
  tx conn (Printf.sprintf "[[:db/add %s :block/title \"%s\"]]" (uref b) decomposed);
  check_rows "the next query sees fresh attributes and distinct Unicode spellings"
    [row a title; row b decomposed; row c "é"]

(* query-resource-can-keep-nested-block-results-test *)
let test_query_resource_can_keep_nested_block_results () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let query_result =
    List.map
      (fun uuid_s -> [ query_block_row db uuid_s ])
      [ u "journal-child-a"; u "journal-grandchild" ]
  in
  let resource_key =
    wkey [ kw "query"
         ; Wire.Map
             [ kw "kind", kw "dsl"
             ; kw "query", Wire.String "(task TODO)"
             ; kw "remove-block-children?", Wire.Bool false ] ]
  in
  with_override Db_query_dsl.execute_query_override
    (fun (_ : db) (_ : string) (_ : Db_query_dsl.exec_opts) -> Some query_result)
    (fun () ->
      assert_resource_envelope db resource_key
        [ wkey [ kw "graph" ] ]
        (Wire.Map
           [ ( kw "rows"
             , Wire.Array [ wu (u "journal-child-a"); wu (u "journal-grandchild") ] ) ])
        (call_resource db resource_key))

(* quoted-full-text-query-uses-worker-search-and-filters-results-test *)
let test_quoted_full_text_query_uses_worker_search () =
  let conn, u = render_resource_fixture () in
  let hidden_uuid = next_uuid () in
  let child_uuid = next_uuid () in
  let calls = ref [] in
  let resource_key =
    wkey [ kw "query"
         ; Wire.Map
             [ kw "kind", kw "dsl"
             ; kw "query", Wire.String "\"needle\""
             ; kw "current-block-uuid", wu (u "view-row") ] ]
  in
  tx conn
    (Printf.sprintf
       "[{:block/uuid %s :block/title \"needle hidden\" :logseq.property/hide? true}]"
       (quid hidden_uuid));
  tx conn (Printf.sprintf
      "[{:block/uuid %s :block/title \"needle child\" :block/parent [:block/uuid %s]}]"
      (quid child_uuid) (quid (u "resource-block")));
  let db = db_of conn in
  let ent uuid_s =
    match Datascript.entity db (Lookup_ref ("block/uuid", Uuid uuid_s)) with
    | Some e -> e
    | None -> Alcotest.fail "fixture entity missing"
  in
  let saved = !Render_deps.search_blocks_fn in
  Render_deps.search_blocks_fn :=
    Some
      (fun ~repo ~db:_ query_text limit ->
        calls := (repo, query_text, limit) :: !calls;
        [ ent (u "view-row"); ent hidden_uuid; ent (u "resource-block"); ent child_uuid ]);
  Fun.protect ~finally:(fun () -> Render_deps.search_blocks_fn := saved)
    (fun () ->
      let r =
        call_resource ~runtime:{ repo = Some test_repo } db resource_key
      in
      check "search call args"
        (!calls = [ (test_repo, "needle", 30) ]);
      assert_resource_envelope db resource_key
        [ wkey [ kw "graph" ] ]
        (Wire.Map [ kw "rows", Wire.Array [ wu (u "resource-block"); wu child_uuid ] ])
        r)

(* query-resource-samples-only-visible-block-results-test — query-source
   value blocks match full-text clauses but are not displayable query rows;
   they must not consume sample slots before the renderer filters them. *)
let test_query_resource_samples_only_visible_block_results () =
  let conn, _u = render_resource_fixture () in
  let host_uuid = next_uuid () in
  let internal_a = next_uuid () and internal_b = next_uuid () in
  let visible_a = next_uuid () and visible_b = next_uuid () and visible_c = next_uuid () in
  tx conn
    (Printf.sprintf
       "[{:db/id -1 :block/uuid %s :block/title \"\"}
        {:db/id -2 :block/uuid %s :block/title \"(and \\\"sample-visible-token\\\" (sample 3))\" :block/parent -1 :logseq.property/created-from-property :logseq.property/query}
        {:db/id -3 :block/uuid %s :block/title \"\\\"sample-visible-token\\\"\" :block/parent -1 :logseq.property/created-from-property :logseq.property/query}
        {:block/uuid %s :block/title \"sample-visible-token visible a\"}
        {:block/uuid %s :block/title \"sample-visible-token visible b\"}
        {:block/uuid %s :block/title \"sample-visible-token visible c\"}]"
       (quid host_uuid) (quid internal_a) (quid internal_b)
       (quid visible_a) (quid visible_b) (quid visible_c));
  let random_state = Random.get_state () in
  Random.init 0;
  Fun.protect ~finally:(fun () -> Random.set_state random_state)
    (fun () ->
      let db = db_of conn in
      let resource_key =
        wkey [ kw "query"
             ; Wire.Map
                 [ kw "kind", kw "dsl"
                 ; kw "query", Wire.String "(and \"sample-visible-token\" (sample 3))" ] ]
      in
      let result = call_resource db resource_key in
      let rows =
        match get_in result.value [ kw "rows" ] with
        | Some (Wire.Array rows) -> rows
        | _ -> Alcotest.fail "query rows missing"
      in
      let expected = List.sort_uniq compare [ wu visible_a; wu visible_b; wu visible_c ] in
      check "sample consumes only displayable rows"
        (List.sort_uniq compare rows = expected))

(* view-and-query-resources-reject-non-data-contracts-test *)
let test_view_and_query_resources_reject_non_data_contracts () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let invalid =
    [ wkey [ kw "query" ]
    ; wkey [ kw "query"; Wire.Map [ kw "kind", kw "dsl" ] ]
    ; wkey [ kw "query"; Wire.Map [ kw "kind", kw "dsl"; kw "query", Wire.String "(task TODO)"; kw "cards?", Wire.String "false" ] ]
    ; wkey [ kw "query"; Wire.Map [ kw "kind", kw "dsl"; kw "query", Wire.String "\"needle\"" ] ]
    ; wkey [ kw "view-data"; wu (u "view-a"); Wire.Map [ kw "feature-type", kw "linked-references" ] ]
    ; wkey [ kw "view-data"; wu (u "view-a"); Wire.Map [ kw "feature-type", kw "class-objects"; kw "owner-uuid", wu (next_uuid ()) ] ] ]
  in
  List.iter (fun key ->
    let result = call_resource db key in
    check "invalid resource stays isolated" (result.watch_all && get_in result.value [kw "error"; kw "message"] <> None)) invalid;
  List.iter (fun key ->
    expect_thrown "graph entities stay fail-fast"
      (fun () -> ignore (call_resource_raw db key)))
    [ wkey [ kw "query"; Wire.Map [kw "kind", kw "dsl"; kw "query-fn", wire_entity_tag] ]
    ; wkey [ kw "view-data"; wu (u "view-a"); Wire.Map [kw "filters", wire_entity_tag] ] ]

let test_sci_entity_lookup_failure_recovers_in_same_runtime () =
  let source = "(fn [rows] (mapv :block/title rows))" in
  let run entity_attr = Edn_eval.apply_edn ~entity_attr source [wire_entity_tag] in
  let failed_attr = ref None in
  expect_thrown "raising entity lookup fails" (fun () ->
    run (fun _ attr ->
      failed_attr := Some attr;
      failwith "lookup failed"));
  check "raising lookup ran" (!failed_attr = Some "block/title");
  let recovered =
    run (fun _ attr -> Datascript.String ("recovered " ^ attr))
  in
  check "entity evaluation recovers in the same runtime"
    (wire_eq recovered (Wire.Array [Wire.String "recovered block/title"]))

let test_block_sync_conflicts_resource_owned_by_sync_state_provider () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-sync-conflicts"; wu (u "resource-block") ]
  in
  match
    (try
       ignore (call_resource_raw db resource_key);
       None
     with e -> Some e)
  with
  | None -> check "sync-state resource rejected" false
  | Some (Dispatcher.Exn_info (msg, data)) ->
      check "sync-state message"
        (msg = "Renderer resource belongs to a non-DB provider");
      check "sync-state provider"
        (List.assoc_opt (kw "provider") data = Some (kw "sync-state"));
      check "sync-state resource-key"
        (List.assoc_opt (kw "resource-key") data
         = Some resource_key)
  | Some _ -> check "sync-state resource rejected" false

(* render-resource-dispatch-rejects-unknown-and-malformed-keys-test *)
let test_render_resource_dispatch_rejects_unknown_and_malformed_keys () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let bad_context_missing =
    match default_display_context with
    | Wire.Map kvs ->
        Wire.Map
          (List.filter
             (fun (k, _) -> not (wire_eq k (kw "publishing?"))) kvs)
    | _ -> default_display_context
  in
  let bad_context_duplicate =
    match bad_context_missing with
    | Wire.Map kvs -> Wire.Map ((kw "gallery-view?", Wire.Bool true) :: kvs)
    | _ -> assert false
  in
  let bad_context_extra =
    match default_display_context with
    | Wire.Map kvs -> Wire.Map (kvs @ [ kw "unknown?", Wire.Bool false ])
    | _ -> default_display_context
  in
  List.iteri
    (fun i resource_key ->
      expect_thrown
        ("dispatch rejects " ^ string_of_int i)
        (fun () -> ignore (call_resource_raw db resource_key)))
    [ Wire.Nil
    ; Wire.Array []
    ; wkey [ kw "unknown" ]
    ; wkey [ kw "journals"; kw "extra" ]
    ; wkey [ kw "journal-window"; Wire.Array [ wu (next_uuid ()) ] ]
    ; wkey [ kw "journal-bundle"; Wire.String "not-a-uuid" ]
    ; wkey [ kw "block-display-properties"; wu (u "resource-block")
           ; bad_context_missing ]
    ; wkey [ kw "block-display-properties"; wu (u "resource-block")
           ; bad_context_extra ]
    ; wkey [ kw "block-display-properties"; wu (u "resource-block")
           ; bad_context_duplicate ]
    ; wkey [ kw "block-positioned-properties"; wu (u "resource-block")
           ; kw "properties" ]
    ; wkey [ kw "block-bidirectional-properties"; Wire.String "not-a-uuid" ]
    ; wkey [ kw "block-ref-count"; wu (u "resource-block"); kw "extra" ]
    ; wkey [ kw "block-comment-threads"; Wire.Nil ]
    ; wkey [ kw "block-task-time"; wu (u "resource-block"); kw "extra" ]
    ; wkey [ kw "route-block"; Wire.String ""; Wire.String "route" ]
    ; wkey [ kw "route-block"; Wire.String "page identity"; Wire.String "" ]
    ; wkey [ kw "page-membership"; wu (u "page"); kw "property" ]
    ; wkey [ kw "page-membership"; wu (u "quick-add-page"); kw "quick-add"
           ; Wire.Nil ]
    ; wkey [ kw "page-membership"; wu (u "quick-add-page"); kw "unknown" ]
    ]

(* ---------- current-master missing cases ----------

   cljs ex-info data surfaces as Dispatcher.Exn_info (msg, kvs). *)

(* missing-renderer-resource-errors-include-the-uuid-test
   cljs call-resource-raw invokes the resource without the engine's
   error isolation; the OCaml equivalent is the direct
   Render_resource.resource_entry seam (render_snapshots degrades
   missing entities to watched empty values by design). *)
let test_missing_renderer_resource_errors_include_the_uuid () =
  let conn, _ = render_resource_fixture () in
  let db = db_of conn in
  let missing = next_uuid () in
  List.iter
    (fun (kind, label) ->
      (try
         ignore
           (Render_resource.resource_entry db [ kw kind; wu missing ]
              default_runtime);
         check (kind ^ " must fail fast") false
       with
       | Dispatcher.Exn_info (msg, kvs) ->
           check (kind ^ " message names missing entity")
             (string_contains msg "Missing renderer resource entity");
           (* cljs embeds the uuid and label in ex-message; the OCaml
              message is the fixed string and carries both in ex-data —
              asserted here instead. *)
           check (kind ^ " ex-data carries the uuid")
             (List.assoc_opt (kw label) kvs = Some (wu missing))
       | _ -> check (kind ^ " must fail with ex-info") false))
    [ "page-preview-source", "page-uuid"
    ; "property-choices", "property-uuid"
    ; "block-ref-count", "block-uuid"
    ; "block-unlinked-ref-exists", "block-uuid"
    ; "block-comment-threads", "block-uuid"
    ; "block-task-time", "block-uuid" ]

(* nil-renderer-resource-identities-fail-before-entity-lookup-test *)
let test_nil_renderer_resource_identities_fail_before_entity_lookup () =
  let conn, _ = render_resource_fixture () in
  let db = db_of conn in
  List.iter
    (fun (resource_key, label) ->
      (try
         ignore (call_resource_raw db resource_key);
         check (label ^ " nil must fail fast") false
       with
       | Dispatcher.Exn_info (msg, kvs) ->
           check (label ^ " exact invalid-uuid message")
             (msg = "Invalid renderer resource UUID");
           check (label ^ " ex-data carries nil")
             (List.assoc_opt (kw label) kvs = Some Wire.Nil)
       | _ -> check (label ^ " must fail with ex-info") false))
    [ wkey [ kw "page-preview-source"; Wire.Nil ], "page-uuid"
    ; wkey [ kw "property-choices"; Wire.Nil ], "property-uuid"
    ; wkey [ kw "block-ref-count"; Wire.Nil ], "block-uuid"
    ; ( wkey [ kw "block-reactions"; Wire.Nil; Wire.Nil ]
      , "target-uuid" ) ]

(* block-reactions-resource-handles-missing-targets-in-a-batch-test
   LUI adaptation: master returns a graceful empty reaction list with
   [:entity u] + [:reactions u] watches for a missing target. The OCaml
   resource instead fails fast on the missing entity and render_snapshots
   degrades the entry to a watched empty value that reloads when the
   entity materializes (documented engine design in
   render_resource.ml). The assertions follow the LUI behavior: degraded
   empty value + entity watch, batch isolation for the live entries. *)
let test_block_reactions_resource_handles_missing_targets_in_a_batch () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let missing = next_uuid () in
  let missing_key = wkey [ kw "block-reactions"; wu missing; Wire.Nil ] in
  let live_key =
    wkey [ kw "block-reactions"; wu (u "reaction-target"); wu (u "creator-a") ]
  in
  let request =
    Wire.Map
      [ kw "blocks", Wire.Array [ wu (u "journal-a") ]
      ; kw "children", Wire.Array []
      ; kw "resources", Wire.Array [ missing_key; live_key ] ]
  in
  let response = Render_resource.render_snapshots db request default_runtime in
  let missing_slot =
    get_in response [ kw "slots"; wkey [ kw "resource"; missing_key ] ]
  in
  (match missing_slot with
   | Some slot ->
       check "missing target degrades to an empty value"
         (wire_eq (Option.value (Wire.get "value" slot) ~default:Wire.Nil)
            (Wire.Map []));
       (match Wire.get "watch" slot with
        | Some watch ->
            let keys =
              match Wire.get "keys" watch with
              | Some w -> Wire.as_seq w
              | None -> []
            in
            check "missing target keeps the entity watch"
              (wire_list_eq keys [ wkey [ kw "entity"; wu missing ] ])
        | None -> check "missing target watch" false)
   | None -> check "missing target slot" false);
  let live_slot =
    get_in response [ kw "slots"; wkey [ kw "resource"; live_key ] ]
  in
  check "live reaction count survives the batch"
    (match live_slot with
     | Some slot ->
         (match Wire.get "value" slot with
          | Some (Wire.Array (row :: _)) ->
              (match slot_get (kw "count") row with
               | Some w -> wire_eq w (Wire.Int 2)
               | None -> false)
          | _ -> false)
     | None -> false);
  check "journal block slot"
    (match get_in response
             [ kw "slots"; wkey [ kw "block"; wu (u "journal-a") ] ] with
     | Some slot ->
         wire_eq
           (Option.value (get_in slot [ kw "value"; kw "block/uuid" ])
              ~default:Wire.Nil)
           (wu (u "journal-a"))
     | None -> false)

(* block-reactions-resource-handles-delete-and-recreate-test
   LUI adaptation: master keeps a graceful empty reaction list with
   [:entity u] + [:reactions u] watches while the target is missing. The
   OCaml resource fails fast on the missing entity and render_snapshots
   degrades the slot to a watched empty value (documented engine
   design). The recreate invalidation and the restored summary — the
   core regression — are preserved. *)
let test_block_reactions_resource_handles_delete_and_recreate () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-reactions"; wu (u "reaction-target"); wu (u "creator-a") ]
  in
  (match (call_resource_raw db resource_key).value with
   | Wire.Array (_ :: _) -> check "initial reactions present" true
   | _ -> check "initial reactions present" false);
  tx conn
    (Printf.sprintf "[[:db/retractEntity %s]]" (uref (u "reaction-target")));
  let db = db_of conn in
  let r = call_resource_raw db resource_key in
  check "deleted target degrades to an empty value"
    (wire_eq r.value (Wire.Map []));
  check "deleted target keeps the entity watch"
    (wire_list_eq r.watch_keys
       [ wkey [ kw "entity"; wu (u "reaction-target") ] ]);
  let report =
    Datascript.transact_conn_string conn
      (Printf.sprintf
         "[{:block/uuid %s :block/title \"Restored target\"} [:db/add %s :logseq.property.reaction/target %s]]"
         (quid (u "reaction-target")) (uref (u "reaction-a"))
         (uref (u "reaction-target")))
  in
  let keys = Render_affected_keys.affected_keys report in
  check "recreating the target invalidates the missing summary"
    (List.exists (fun wk -> List.exists (wire_eq wk) keys) r.watch_keys);
  let db = db_of conn in
  let expected =
    Wire.Array
      [ Wire.Map
          [ kw "emoji-id", Wire.String "thumbsup"
          ; kw "count", Wire.Int 1
          ; kw "reacted-by-me?", Wire.Bool true
          ; kw "usernames", Wire.Array [ Wire.String "Alpha" ] ] ]
  in
  check "recreated target summary"
    (wire_eq (call_resource_raw db resource_key).value expected)

(* block-reactions-resource-rejects-invalid-identities-test *)
let test_block_reactions_resource_rejects_invalid_identities () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  List.iteri
    (fun i resource_key ->
      expect_thrown
        (Printf.sprintf "invalid reaction identity %d" i)
        (fun () -> call_resource_raw db resource_key))
    [ wkey [ kw "block-reactions"; Wire.Nil; Wire.Nil ]
    ; wkey [ kw "block-reactions"; Wire.String "not-a-uuid"; Wire.Nil ]
    ; wkey [ kw "block-reactions"; wu (u "reaction-target")
           ; Wire.String "not-a-uuid" ]
    ; wkey [ kw "block-reactions"; wu (next_uuid ())
           ; Wire.String "not-a-uuid" ] ]

(* block-bidirectional-properties-resource-uses-custom-title-test *)
let test_block_bidirectional_properties_resource_uses_custom_title () =
  let conn, u = render_resource_fixture () in
  tx conn
    (Printf.sprintf
       "[[:db/add %s :logseq.property.class/bidirectional-property-title \"Initiatives\"]]"
       (uref (u "bidirectional-class")));
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-bidirectional-properties"; wu (u "resource-block") ]
  in
  let r = call_resource db resource_key in
  (match r.value with
   | Wire.Array rows ->
       check "custom bidirectional title"
         (List.filter_map
            (fun row ->
              match slot_get (kw "title") row with
              | Some (Wire.String s) -> Some s
              | _ -> None)
            rows
          = [ "Initiatives" ])
   | _ -> check "custom bidirectional title" false)

(* block-ref-count-resource-excludes-class-tagged-instances-test *)
let test_block_ref_count_resource_excludes_class_tagged_instances () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let class_id = entity_id db (u "class-page") in
  let page_id = entity_id db (u "page") in
  tx conn
    (Printf.sprintf
       "[{:block/uuid %s :block/tx-id 20 :block/title \"Rumba #dance\" :block/page %d :block/parent %d :block/order \"z0\" :block/tags %d :block/refs %d}]"
       (quid (next_uuid ())) page_id page_id class_id class_id);
  let db = db_of conn in
  let resource_key = wkey [ kw "block-ref-count"; wu (u "class-page") ] in
  assert_resource_envelope db resource_key
    [ wkey [ kw "refs"; wu (u "class-page") ] ]
    (Wire.Int 0) (call_resource db resource_key)

(* block-unlinked-ref-exists-resource-ignores-own-page-mentions-test *)
let test_block_unlinked_ref_exists_resource_ignores_own_page_mentions () =
  let conn, u = render_resource_fixture () in
  let db = db_of conn in
  let page_id = entity_id db (u "page") in
  let row_id = entity_id db (u "view-row") in
  tx conn
    (Printf.sprintf
       "[[:db/add %d :block/title \"Reference target\"]
         [:db/add %d :block/title \"Mentions reference target\"]
         [:db/add %d :block/page %d]]"
       page_id row_id row_id page_id);
  let db = db_of conn in
  let resource_key =
    wkey [ kw "block-unlinked-ref-exists"; wu (u "page") ]
  in
  let runtime = { Render_resource.repo = Some test_repo } in
  let row_ent =
    match Datascript.entity db (Lookup_ref ("block/uuid", Uuid (u "view-row"))) with
    | Some e -> e
    | None -> Alcotest.fail "missing view-row"
  in
  let saved = !Render_deps.search_blocks_fn in
  Render_deps.search_blocks_fn :=
    Some (fun ~repo:_ ~db:_ _query _limit -> [ row_ent ]);
  Fun.protect ~finally:(fun () -> Render_deps.search_blocks_fn := saved)
    (fun () ->
      let r = call_resource ~runtime db resource_key in
      assert_resource_envelope db resource_key [] (Wire.Bool false) r)

(* all-pages-snapshot-skips-named-entities-without-uuid-test *)
let test_all_pages_snapshot_skips_named_entities_without_uuid () =
  let conn, u = render_resource_fixture () in
  let view_uuid = add_view conn "all-pages" in
  let resource_key =
    wkey [ kw "view-data"; wu view_uuid
         ; Wire.Map
             [ kw "feature-type", kw "all-pages"
             ; ( kw "sorting"
               , Wire.Array
                   [ Wire.Map
                       [ kw "id", kw "block/updated-at"
                       ; kw "asc?", Wire.Bool false ] ] ) ] ]
  in
  let rows_of (r : one_resource) =
    match slot_get (kw "rows") r.value with
    | Some w -> Wire.as_seq w
    | None -> []
  in
  let before = rows_of (call_resource (db_of conn) resource_key) in
  check "all-pages rows before" (before <> []);
  check "all-pages contains the fixture page"
    (List.exists (wire_eq (wu (u "page"))) before);
  check "all-pages rows are uuids"
    (List.for_all (function Wire.Uuid _ -> true | _ -> false) before);
  tx conn "[{:block/name \"external url\" :block/title \"External URL\"}]";
  let after = rows_of (call_resource (db_of conn) resource_key) in
  check "named entity without uuid does not fail or enter all-pages"
    (wire_list_eq before after)

let cases : unit Alcotest.test_case list =
  [ Alcotest.test_case "task-query-uses-semantic-watch-key-test" `Quick
      test_task_query_uses_semantic_watch_key
  ; Alcotest.test_case "simple-dsl-query-resource-uses-attribute-watch-keys-test" `Quick
      test_simple_dsl_query_resource_uses_attribute_watch_keys
  ; Alcotest.test_case "simple query macro property aggregates" `Quick
      test_query_macro_property_aggregates
  ; Alcotest.test_case "query macro isolates unserializable result" `Quick
      test_query_macro_isolates_unserializable_result
  ; Alcotest.test_case "property-choices-resource-tracks-choice-entity-updates-test" `Quick
      test_property_choices_resource_tracks_choice_entity_updates
  ; Alcotest.test_case "recycle-roots-same-timestamp" `Quick test_recycle_roots_same_timestamp
  ; Alcotest.test_case "recycle-roots-resource-returns-newest-first-canonical-blocks-test" `Quick
      test_recycle_roots_resource_returns_newest_first_canonical_blocks
  ; Alcotest.test_case "render-snapshots-validates-bounded-unique-requests-test" `Quick
      test_render_snapshots_validates_bounded_unique_requests
  ; Alcotest.test_case "legacy-render-read-thread-apis-are-removed-test" `Quick
      test_legacy_render_read_thread_apis_are_removed
  ; Alcotest.test_case "worker-exposes-one-normalized-render-snapshots-api-test" `Quick
      test_worker_exposes_one_normalized_render_snapshots_api
  ; Alcotest.test_case "block-snapshot-dependencies-do-not-depend-on-batch-order-test" `Quick
      test_block_snapshot_dependencies_do_not_depend_on_batch_order
  ; Alcotest.test_case "render-snapshots-thread-api-fails-fast-without-a-database-test" `Quick
      test_render_snapshots_thread_api_fails_fast_without_a_database
  ; Alcotest.test_case "page-identity-resource-resolves-only-the-page-uuid-test" `Quick
      test_page_identity_resource_resolves_only_the_page_uuid
  ; Alcotest.test_case "sidebar-page-resources-track-favorites-status-and-recent-page-content-test" `Quick
      test_sidebar_page_resources
  ; Alcotest.test_case "favorites-resource-dedupes-pages-linked-twice-test" `Quick
      test_favorites_resource_dedupes_pages_linked_twice
  ; Alcotest.test_case "missing-page-identity-keeps-a-creation-watch-key-test" `Quick
      test_missing_page_identity_keeps_a_creation_watch_key
  ; Alcotest.test_case "page-preview-source-resource-resolves-aliases-to-one-uuid-test" `Quick
      test_page_preview_source_resolves_aliases
  ; Alcotest.test_case "page-preview-source-resource-keeps-the-page-without-an-alias-test" `Quick
      test_page_preview_source_keeps_page_without_alias
  ; Alcotest.test_case "block-breadcrumb-resource-returns-only-ordered-uuids-test" `Quick
      test_block_breadcrumb_resource_returns_only_ordered_uuids
  ; Alcotest.test_case "block-breadcrumb-resource-honors-the-requested-depth-test" `Quick
      test_block_breadcrumb_resource_honors_requested_depth
  ; Alcotest.test_case "block-breadcrumb-resource-includes-ref-titles-and-exact-watch-keys-test" `Quick
      test_block_breadcrumb_resource_includes_ref_titles
  ; Alcotest.test_case "block-breadcrumb-resource-resolves-title-only-uuid-refs-test" `Quick
      test_block_breadcrumb_resource_resolves_title_only_uuid_refs
  ; Alcotest.test_case "block-breadcrumb-resource-resolves-uuids-inside-ref-titles-test" `Quick
      test_block_breadcrumb_resource_resolves_uuids_inside_ref_titles
  ; Alcotest.test_case "page-identity-resource-resolves-names-containing-uuid-refs-test" `Quick
      test_page_identity_resource_resolves_names_containing_uuid_refs
  ; Alcotest.test_case "block-breadcrumb-resource-returns-empty-payload-for-missing-blocks-test" `Quick
      test_block_breadcrumb_resource_returns_empty_payload_for_missing
  ; Alcotest.test_case "block-breadcrumb-keeps-root-first-order-when-zoomed-into-nested-page-block-test" `Quick
      test_block_breadcrumb_keeps_root_first_order
  ; Alcotest.test_case "journals-resource-returns-only-ordered-uuids-test" `Quick
      test_journals_resource_returns_only_ordered_uuids
  ; Alcotest.test_case "journals-resource-does-not-prewarm-roots-test" `Quick
      test_journals_resource_does_not_prewarm_roots
  ; Alcotest.test_case "journal-bundle-resource-is-removed-test" `Quick
      test_journal_bundle_resource_is_removed
  ; Alcotest.test_case "canonical-visible-blocks-keep-properties-without-preloading-breadcrumbs-test" `Quick
      test_canonical_visible_blocks_keep_properties
  ; Alcotest.test_case "block-reactions-resource-returns-final-render-summary-test" `Quick
      test_block_reactions_resource_returns_final_render_summary
  ; Alcotest.test_case "display-text-property-outlines" `Quick test_display_text_outline
  ; Alcotest.test_case "block-display-properties-resource-returns-only-normalized-entity-identities-test" `Quick
      test_block_display_properties_returns_normalized_identities
  ; Alcotest.test_case "block-display-properties-resource-includes-configured-class-properties-test" `Quick
      test_block_display_properties_includes_configured_class_properties
  ; Alcotest.test_case "block-bidirectional-properties-resource-returns-uuid-groups-test" `Quick
      test_block_bidirectional_properties_returns_uuid_groups
  ; Alcotest.test_case "block-bidirectional-properties-resource-has-an-authoritative-empty-value-test" `Quick
      test_block_bidirectional_properties_empty_value
  ; Alcotest.test_case "block-ref-count-resource-uses-the-target-reference-key-test" `Quick
      test_block_ref_count_uses_target_reference_key
  ; Alcotest.test_case "block-ref-count-resource-has-an-authoritative-zero-test" `Quick
      test_block_ref_count_authoritative_zero
  ; Alcotest.test_case "block-ref-counts-resource-batches-counts-by-uuid-test" `Quick
      test_block_ref_counts_batches_counts_by_uuid
  ; Alcotest.test_case "block-ref-counts-resource-tolerates-missing-entities-test" `Quick
      test_block_ref_counts_tolerates_missing_entities
  ; Alcotest.test_case "block-ref-count-resource-counts-class-page-link-refs-test" `Quick
      test_block_ref_count_counts_class_page_link_refs
  ; Alcotest.test_case "block-ref-count-resource-skips-class-incoming-refs-test" `Quick
      test_block_ref_count_skips_class_incoming_refs
  ; Alcotest.test_case "block-ref-count-resource-skips-property-incoming-refs-test" `Quick
      test_block_ref_count_skips_property_incoming_refs
  ; Alcotest.test_case "block-unlinked-ref-exists-resource-gates-empty-reference-views-test" `Quick
      test_block_unlinked_ref_exists_gates_empty_reference_views
  ; Alcotest.test_case "block-unlinked-ref-exists-real-search-path-test" `Quick
      test_block_unlinked_ref_exists_real_search_path
  ; Alcotest.test_case "unlinked-alias-mention" `Quick test_unlinked_alias_mention
  ; Alcotest.test_case "late-unlinked-mention" `Quick test_late_unlinked_mention
  ; Alcotest.test_case "block-comment-threads-resource-returns-only-ordered-thread-uuids-test" `Quick
      test_block_comment_threads_returns_only_ordered_thread_uuids
  ; Alcotest.test_case "block-comment-threads-resource-has-an-authoritative-empty-value-test" `Quick
      test_block_comment_threads_empty_value
  ; Alcotest.test_case "block-comment-summary-resource-returns-plain-summary-and-exact-watches-test" `Quick
      test_block_comment_summary_plain_summary_and_watches
  ; Alcotest.test_case "block-comment-summary-follows-comment-lifecycle-and-author-renames-test" `Quick
      test_block_comment_summary_lifecycle_and_author_renames
  ; Alcotest.test_case "block-comment-summary-resource-has-an-authoritative-empty-value-test" `Quick
      test_block_comment_summary_empty_value
  ; Alcotest.test_case "block-comment-summary-resource-rejects-invalid-uuid-and-thread-test" `Quick
      test_block_comment_summary_rejects_invalid_uuid_and_thread
  ; Alcotest.test_case "block-task-time-resource-normalizes-statuses-and-uses-an-explicit-clock-test" `Quick
      test_block_task_time_normalizes_statuses
  ; Alcotest.test_case "block-task-time-resource-preserves-custom-status-uuid-test" `Quick
      test_block_task_time_preserves_custom_status_uuid
  ; Alcotest.test_case "block-task-time-resource-has-an-authoritative-empty-value-test" `Quick
      test_block_task_time_empty_value
  ; Alcotest.test_case "route-block-resource-watches-the-page-lookup-and-resolved-entities-test" `Quick
      test_route_block_resource_watches_lookup_and_entities
  ; Alcotest.test_case "missing-route-block-keeps-the-page-lookup-and-page-entity-watch-test" `Quick
      test_missing_route_block_keeps_watch
  ; Alcotest.test_case "route-block-resource-reuses-reference-aware-page-route-matching-test" `Quick
      test_route_block_resource_reuses_reference_aware_matching
  ; Alcotest.test_case "missing-route-block-is-invalidated-when-a-heading-starts-matching-test" `Quick
      test_missing_route_block_is_invalidated_when_heading_matches
  ; Alcotest.test_case "class-page-membership-returns-only-visible-direct-child-uuids-test" `Quick
      test_class_page_membership_returns_visible_children
  ; Alcotest.test_case "stale-class-page-membership-returns-direct-children-after-tag-conversion-test" `Quick
      test_stale_class_page_membership_after_tag_conversion
  ; Alcotest.test_case "property-page-membership-watches-its-property-ident-test" `Quick
      test_property_page_membership_watches_ident
  ; Alcotest.test_case "quick-add-page-membership-keeps-unowned-and-current-user-blocks-test" `Quick
      test_quick_add_page_membership_keeps_unowned_and_current_user
  ; Alcotest.test_case "views-resource-returns-only-ordered-definition-uuids-test" `Quick
      test_views_resource_returns_only_ordered_definition_uuids
  ; Alcotest.test_case "view-data-resource-supports-every-feature-with-flat-uuid-rows-test" `Quick
      test_view_data_resource_supports_every_feature_flat_rows
  ; Alcotest.test_case "property-objects-watch-class-declared-membership-test" `Quick
      test_property_objects_watch_class_declared_membership
  ; Alcotest.test_case "refs-count-sort-watches-reference-edits-test" `Quick
      test_refs_count_sort_watches_reference_edits
  ; Alcotest.test_case "view-ref-watch-keys-cover-block-ref-edits-test" `Quick
      test_view_ref_watch_keys_cover_block_ref_edits
  ; Alcotest.test_case "query-view-data-resource-returns-property-maps-for-columns-test" `Quick
      test_query_view_data_returns_property_maps_for_columns
  ; Alcotest.test_case "query-view-data-keeps-projected-columns-even-without-values-test" `Quick
      test_query_view_data_keeps_projected_columns
  ; Alcotest.test_case "view-data-resource-returns-empty-rows-after-the-view-is-deleted-test" `Quick
      test_view_data_returns_empty_rows_after_view_deleted
  ; Alcotest.test_case "query-view-data-skips-stale-query-row-uuids-test" `Quick
      test_query_view_data_skips_stale_query_row_uuids
  ; Alcotest.test_case "view-data-resource-skips-rows-without-uuid-test" `Quick
      test_view_data_skips_rows_without_uuid
  ; Alcotest.test_case "view-data-resource-tolerates-a-matchless-filter-clause-test" `Quick
      test_view_data_tolerates_matchless_filter_clause
  ; Alcotest.test_case "all-pages-view-data-returns-the-first-window-ids-without-row-snapshots-test" `Quick
      test_all_pages_view_data_returns_first_window_ids
  ; Alcotest.test_case "all-pages-table-has-cells-at-every-scroll-position-test" `Quick
      test_all_pages_table_has_cells_at_every_scroll_position
  ; Alcotest.test_case "all-pages-pinned-window" `Quick test_all_pages_pinned_window
  ; Alcotest.test_case "class-view-updated-at-scope" `Quick test_class_view_updated_at_scope
  ; Alcotest.test_case "class-objects-view-data-returns-the-first-window-ids-without-row-snapshots-test" `Quick
      test_class_objects_view_data_returns_first_window_ids
  ; Alcotest.test_case "property-objects-view-data-returns-the-first-window-ids-without-row-snapshots-test" `Quick
      test_property_objects_view_data_returns_first_window_ids
  ; Alcotest.test_case "all-pages-view-data-row-offset-returns-the-scrolled-window-without-remaining-ids-test" `Quick
      test_all_pages_view_data_row_offset
  ; Alcotest.test_case "opaque-query-resource-declares-watch-all-test" `Quick
      test_opaque_query_resource_declares_watch_all
  ; Alcotest.test_case "query-view-resource-supports-transient-missing-feature-type-test" `Quick
      test_query_view_resource_supports_transient_missing_feature_type
  ; Alcotest.test_case "view-data-resource-normalizes-grouped-and-grouped-list-partitions-test" `Quick
      test_view_data_resource_normalizes_partitions
  ; Alcotest.test_case "unlinked-references-resource-normalizes-list-partitions-test" `Quick
      test_unlinked_references_resource_normalizes_list_partitions
  ; Alcotest.test_case "view-data-resource-watches-effective-persisted-configuration-test" `Quick
      test_view_data_resource_watches_effective_persisted_configuration
  ; Alcotest.test_case "query-resource-executes-dsl-with-only-serialized-context-test" `Quick
      test_query_resource_executes_dsl_with_only_serialized_context
  ; Alcotest.test_case "blank-dsl-query-resource-renders-an-empty-result-test" `Quick
      test_blank_dsl_query_resource_renders_empty_result
  ; Alcotest.test_case "query-resource-attribute-input" `Quick test_query_resource_input_attribute
  ; Alcotest.test_case "query-resource-resolves-advanced-page-block-and-today-inputs-test" `Quick
      test_query_resource_resolves_advanced_inputs
  ; Alcotest.test_case "query-resource-keeps-escaped-paren-regex-inputs-test" `Quick
      test_query_resource_keeps_escaped_paren_regex_inputs
  ; Alcotest.test_case "render-snapshots-isolates-failing-query-resources-test" `Quick
      test_render_snapshots_isolates_failing_query_resources
  ; Alcotest.test_case "render-snapshots-isolates-view-data-resource-failures-test" `Quick
      test_render_snapshots_isolates_view_data_resource_failures
  ; Alcotest.test_case "render-snapshots-isolates-incomplete-dsl-query-resources-test" `Quick
      test_render_snapshots_isolates_incomplete_dsl_query_resources
  ; Alcotest.test_case "render-snapshots-keeps-query-error-data-transit-safe-test" `Quick
      test_render_snapshots_keeps_query_error_data_transit_safe
  ; Alcotest.test_case "entity-title-resource-resolves-property-title-test" `Quick
      test_entity_title_resource_resolves_property_title
  ; Alcotest.test_case "entity-title-resource-watches-ident-for-missing-lookup-test" `Quick
      test_entity_title_resource_watches_ident_for_missing_lookup
  ; Alcotest.test_case "query-resource-injects-built-in-rules-and-merges-user-rules-test" `Quick
      test_query_resource_injects_builtin_rules
  ; Alcotest.test_case "query-resource-preserves-scalar-tuples-test" `Quick
      test_query_resource_preserves_scalar_tuples
  ; Alcotest.test_case "query-view-for-named-rows" `Quick
      test_query_view_for_named_rows
  ; Alcotest.test_case "query-view-uses-normalized-rows" `Quick
      test_query_view_uses_normalized_rows
  ; Alcotest.test_case "query-view-skips-empty-results" `Quick
      test_query_view_skips_empty_results
  ; Alcotest.test_case "query-view-on-request-thread" `Quick
      test_query_view_on_request_thread
  ; Alcotest.test_case "query-view-error-preserves-rows" `Quick
      test_query_view_error_preserves_rows
  ; Alcotest.test_case "query-resource-renders-partial-block-pulls-as-blocks-test" `Quick
      test_query_resource_renders_partial_block_pulls_as_blocks
  ; Alcotest.test_case "partial-block-pull-filters-hidden-and-deleted-results-test" `Quick
      test_partial_block_pull_filters_hidden_and_deleted
  ; Alcotest.test_case "query-resource-keeps-pull-maps-without-uuid-test" `Quick
      test_query_resource_keeps_pull_maps_without_uuid
  ; Alcotest.test_case "query-resource-applies-serialized-transform-and-top-level-filter-test" `Quick
      test_query_resource_applies_serialized_transform_and_top_level_filter
  ; Alcotest.test_case "query-resource-partition-by-transform-preserves-entity-rows-test" `Quick
      test_query_resource_partition_by_transform_preserves_entities
  ; Alcotest.test_case "query-resource-can-keep-nested-block-results-test" `Quick
      test_query_resource_can_keep_nested_block_results
  ; Alcotest.test_case "quoted-full-text-query-uses-worker-search-and-filters-results-test" `Quick
      test_quoted_full_text_query_uses_worker_search
  ; Alcotest.test_case "query-resource-samples-only-visible-block-results-test" `Quick
      test_query_resource_samples_only_visible_block_results
  ; Alcotest.test_case "view-and-query-resources-reject-non-data-contracts-test" `Quick
      test_view_and_query_resources_reject_non_data_contracts
  ; Alcotest.test_case "sci-entity-lookup-failure-recovers-in-same-runtime-test" `Quick
      test_sci_entity_lookup_failure_recovers_in_same_runtime
  ; Alcotest.test_case "block-sync-conflicts-resource-is-owned-by-the-sync-state-provider-test" `Quick
      test_block_sync_conflicts_resource_owned_by_sync_state_provider
  ; Alcotest.test_case "render-resource-dispatch-rejects-unknown-and-malformed-keys-test" `Quick
      test_render_resource_dispatch_rejects_unknown_and_malformed_keys   ; Alcotest.test_case
      "missing-renderer-resource-errors-include-the-uuid-test" `Quick
      test_missing_renderer_resource_errors_include_the_uuid
  ; Alcotest.test_case
      "nil-renderer-resource-identities-fail-before-entity-lookup-test" `Quick
      test_nil_renderer_resource_identities_fail_before_entity_lookup
  ; Alcotest.test_case
      "block-reactions-resource-handles-missing-targets-in-a-batch-test" `Quick
      test_block_reactions_resource_handles_missing_targets_in_a_batch
  ; Alcotest.test_case
      "block-reactions-resource-handles-delete-and-recreate-test" `Quick
      test_block_reactions_resource_handles_delete_and_recreate
  ; Alcotest.test_case
      "block-reactions-resource-rejects-invalid-identities-test" `Quick
      test_block_reactions_resource_rejects_invalid_identities
  ; Alcotest.test_case
      "block-bidirectional-properties-resource-uses-custom-title-test" `Quick
      test_block_bidirectional_properties_resource_uses_custom_title
  ; Alcotest.test_case
      "block-ref-count-resource-excludes-class-tagged-instances-test" `Quick
      test_block_ref_count_resource_excludes_class_tagged_instances
  ; Alcotest.test_case
      "block-unlinked-ref-exists-resource-ignores-own-page-mentions-test" `Quick
      test_block_unlinked_ref_exists_resource_ignores_own_page_mentions
  ; Alcotest.test_case
      "all-pages-snapshot-skips-named-entities-without-uuid-test" `Quick
      test_all_pages_snapshot_skips_named_entities_without_uuid
 ]
