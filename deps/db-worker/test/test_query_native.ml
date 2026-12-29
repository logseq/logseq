(* Tests for the ported query stack:

   - shared-query-dsl/pre-transform + simplify-query, mirroring
     frontend.db.query-dsl-test/pre-transform-test and simplify-query
     (src/test/frontend/db/query_dsl_test.cljs)
   - db-inputs/resolve-input, mirroring
     logseq.db.frontend.inputs-test (deps/db/test/logseq/db/frontend/inputs_test.cljs)
   - the thread-api endpoints in endpoint_query.ml over a real conn. *)

open Datascript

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

exception Query_timeout

let with_query_timeout f =
  let previous =
    Sys.signal Sys.sigalrm (Sys.Signal_handle (fun _ -> raise Query_timeout))
  in
  ignore (Unix.alarm 2);
  Fun.protect
    ~finally:(fun () ->
      ignore (Unix.alarm 0);
      ignore (Sys.signal Sys.sigalrm previous))
    (fun () -> try Some (f ()) with Query_timeout -> None)

(* ---- schema + fixture data (subset of the logseq db schema needed by
   the query paths under test) ---- *)

let repo = "test/query-graph"

let schema_edn =
  "{:db/ident {:db/unique :db.unique/identity}
    :block/name {:db/unique :db.unique/identity}
    :block/uuid {:db/unique :db.unique/identity}
    :block/title {}
    :block/parent {:db/valueType :db.type/ref}
    :block/page {:db/valueType :db.type/ref}
    :block/tags {:db/valueType :db.type/ref :db/cardinality :db.cardinality/many}
    :block/refs {:db/valueType :db.type/ref :db/cardinality :db.cardinality/many}
    :block/alias {:db/valueType :db.type/ref :db/cardinality :db.cardinality/many}
    :block/created-at {}
    :block/journal-day {}
    :block/link {:db/valueType :db.type/ref}
    :db/valueType {}
    :logseq.property/status {:db/valueType :db.type/ref}
    :logseq.property/type {}
    :logseq.property/public? {}
    :logseq.property/built-in? {}
    :logseq.property/value {}
    :logseq.property/scalar-default-value {}
    :logseq.property/default-value {:db/valueType :db.type/ref}
    :logseq.property.class/properties {:db/valueType :db.type/ref :db/cardinality :db.cardinality/many}
    :logseq.property.class/extends {:db/valueType :db.type/ref :db/cardinality :db.cardinality/many}
    :logseq.property.history/block {:db/valueType :db.type/ref}
    :logseq.property.history/property {:db/valueType :db.type/ref}
    :logseq.property.history/ref-value {:db/valueType :db.type/ref}}"

let uuid_b1 = "11111111-1111-1111-1111-111111111111"

let fixture_edn today_day =
  Printf.sprintf
    "[{:db/ident :logseq.class/Journal}
      {:db/ident :logseq.class/Tag}
      {:db/ident :logseq.class/Property}
      {:db/ident :logseq.class/Task}
      {:db/ident :logseq.class/Card}
      {:db/ident :logseq.property/status
       :block/title \"status\"
       :block/tags [:logseq.class/Property]
       :db/valueType :db.type/ref
       :db/cardinality :db.cardinality/one}
      {:db/ident :logseq.property/status.todo :block/title \"Todo\"}
      {:db/ident :logseq.property/status.doing :block/title \"Doing\"}
      {:db/ident :logseq.property/status.done :block/title \"Done\"}
      {:db/id -101 :block/name \"page1\" :block/title \"page1\"}
      {:db/id -102 :block/name \"page two\" :block/title \"Page Two\"}
      {:db/id -104 :block/name \"project\" :block/title \"Project\"}
      {:db/id -1 :block/title \"b1 content\" :block/page -101
       :block/uuid #uuid \"%s\"}
      {:db/id -2 :block/title \"b2 content\" :block/page -101}
      {:db/id -3 :block/title \"b3 links\" :block/page -101 :block/refs [-102 -104]}
      {:db/id -4 :block/title \"task one\" :block/page -101
       :block/tags [:logseq.class/Task]
       :logseq.property/status :logseq.property/status.todo}
      {:db/id -103 :block/name \"today journal\" :block/title \"today journal\"
       :block/journal-day %d :block/tags [:logseq.class/Journal]}
      {:db/id -5 :block/title \"journal block\" :block/page -103}
      {:db/id -9 :block/title \"child\" :block/page -101 :block/parent -1
       :block/uuid #uuid \"22222222-2222-2222-2222-222222222222\"}
      {:db/id -201 :logseq.property.history/block -1
       :logseq.property.history/property :logseq.property/status
       :logseq.property.history/ref-value :logseq.property/status.doing
       :block/created-at 1000}
      {:db/id -202 :logseq.property.history/block -1
       :logseq.property.history/property :logseq.property/status
       :logseq.property.history/ref-value :logseq.property/status.done
       :block/created-at 2000}]"
    uuid_b1 today_day

(* ---- pre-transform (mirroring pre-transform-test) ---- *)

let () =
  let cases =
    [
      ("#foo", "#tag foo");
      ("(and #foo)", "(and #tag foo)");
      ("[[test #foo]]", "\"[[test #foo]]\"");
      ("(and [[test #foo]] (or #foo))", "(and \"[[test #foo]]\" (or #tag foo))");
      ("\"for #clojure\"", "\"for #clojure\"");
      ("(and \"for #clojure\")", "(and \"for #clojure\")");
      ( {|(or "search \" #clojure")|},
        {|(or "search \" #clojure")|} );
      ("(and \"for #clojure\" #foo)", "(and \"for #clojure\" #tag foo)");
      ( "(and [[outside]] (property prop \"2 [[6a8ead3b-a450-4916-a7e2-d16d0d2b59fd]]\"))",
        "(and \"[[outside]]\" (property prop \"2 [[6a8ead3b-a450-4916-a7e2-d16d0d2b59fd]]\"))" );
    ]
  in
  List.iter
    (fun (input, expected) ->
      check
        (Printf.sprintf "pre-transform %s" input)
        (Db_query_dsl.pre_transform input = expected))
    cases

(* ---- simplify-query (mirroring simplify-query deftest) ---- *)

let () =
  let cases =
    [
      ("(and [[foo]])", "[[foo]]");
      ("(and (and [[foo]]))", "[[foo]]");
      ("(and (or [[foo]]))", "[[foo]]");
      ("(and (not [[foo]]))", "(not [[foo]])");
      ("(and (or (and [[foo]])))", "[[foo]]");
      ("(not (or [[foo]]))", "(not [[foo]])");
    ]
  in
  List.iter
    (fun (input, expected) ->
      let simplified =
        Db_query_dsl.simplify_query (Parser.read_edn input)
      in
      check
        (Printf.sprintf "simplify %s" input)
        (Ds_wire.edn_of_query_form simplified = expected))
    cases

(* ---- query-input-value ---- *)

let () =
  let of_wire v = Endpoint_query.query_input_value (Wire.String v) in
  check "query-input-value :today" (of_wire ":today" = Keyword "today");
  check "query-input-value 123" (of_wire "123" = Int64 123L);
  check "query-input-value +5d symbol stays string"
    (of_wire "+5d" = String "+5d");
  check "query-input-value page-ref stays string"
    (of_wire "[[foo]]" = String "[[foo]]");
  check "query-input-value char literal stays string"
    (of_wire "\\a" = String "\\a");
  check "query-input-value list parses"
    (of_wire "(1 2)" = List [ Int64 1L; Int64 2L ])

(* ---- resolve-page-ref-equality ---- *)

let () =
  let rewritten =
    Endpoint_query.resolve_page_ref_equality
      (QueryFormList
         [ QueryFormSymbol "="; QueryFormSymbol "?t";
           QueryFormString "[[Foo Bar]]" ])
  in
  check "resolve-page-ref-equality rewrites ="
    (Ds_wire.edn_of_query_form rewritten = "(contains? ?t \"foo bar\")")

(* ---- find-rules-in-where / extract-rules / add-to-end-of-query-section ---- *)

let () =
  let where =
    match Parser.read_edn "[(between ?b ?start ?end) [?b :block/title ?t]]" with
    | QueryFormVector xs -> xs
    | _ -> assert false
  in
  let found =
    Db_query_dsl.find_rules_in_where where
      (List.map fst Db_query_dsl.db_query_dsl_rules)
  in
  check "find-rules-in-where finds between" (found = [ "between" ]);
  let extracted = Db_query_dsl.extract_rules [ "task" ] in
  let edn = String.concat " " (List.map Ds_wire.edn_of_query_form extracted) in
  check "extract-rules task pulls deps"
    (string_contains edn "(task ?b ?statuses)"
    && string_contains edn "ref-property-with-default"
    && string_contains edn "ref-property-value"
    && string_contains edn "ref->val");
  let q =
    match Parser.read_edn "[:find ?b :in $ ?x :where [?b :a ?x]]" with
    | QueryFormVector xs -> xs
    | _ -> assert false
  in
  let q' =
    Db_query_dsl.add_to_end_of_query_section q "in" [ QueryFormSymbol "%" ]
  in
  check "add-to-end-of-query-section"
    (Ds_wire.edn_of_query_form (QueryFormVector q')
     = "[:find ?b :in $ ?x % :where [?b :a ?x]]")

(* ---- direct query helper boundaries ---- *)

let () =
  check "name-of-form strips keyword namespace"
    (Db_query_dsl.name_of_form (QueryFormKeyword "block/created-at")
     = "created-at");
  check "name-of-form strips symbol namespace"
    (Db_query_dsl.name_of_form (QueryFormSymbol "user.property/status")
     = "status");
  check "name-of-form keeps unqualified name"
    (Db_query_dsl.name_of_form (QueryFormString "title") = "title");
  check "between rewrite prefixes date offsets"
    (Db_query_dsl.between_rewrite "(between ?b -7d today)"
     = "(between ?b :-7d today)");
  check "between rewrite preserves quoted text"
    (Db_query_dsl.between_rewrite
       "(and \"(between -7d today)\" (between ?b -7d today))"
     = "(and \"(between -7d today)\" (between ?b :-7d today))")

(* ---- dispatcher/wire serialization boundaries ---- *)

let () =
  check "dispatcher preserves query timeout message"
    (Dispatcher.exn_message (Datascript.Query_timeout "too slow") = "too slow");
  check "dispatcher preserves invalid argument message"
    (Dispatcher.exn_message (Invalid_argument "bad input") = "bad input");
  check "dispatcher preserves failure message"
    (Dispatcher.exn_message (Failure "failed input") = "failed input");
  check "iso-of-ms epoch"
    (Ds_wire.iso_of_ms 0L = "1970-01-01T00:00:00.000Z");
  check "iso-of-ms modern timestamp"
    (Ds_wire.iso_of_ms 1704164645123L = "2024-01-02T03:04:05.123Z");
  check "iso-of-ms far-future timestamp"
    (Ds_wire.iso_of_ms 13569563045123L = "2400-01-02T03:04:05.123Z");
  let schema =
    Datascript.schema_of_edn_string
      "{:block/parent {:db/valueType :db.type/ref :db/isComponent true} :block/uuid {:db/unique :db.unique/identity}}"
  in
  let roundtrip = Ds_wire.schema_of_transit (Ds_wire.transit_of_schema schema) in
  let parent_attr = List.assoc "block/parent" roundtrip in
  let uuid_attr = List.assoc "block/uuid" roundtrip in
  check "schema transit preserves component flag" parent_attr.is_component;
  check "schema transit does not invent component flags"
    (not uuid_attr.is_component);
  check "schema transit preserves unique identity"
    (uuid_attr.unique = Some Datascript.Identity);
  Worker_state.set_state_at_path
    (Wire.Keyword "mutation-test/state-key") (Wire.String "state-value");
  check "worker state keeps qualified keyword keys"
    (Worker_state.state_get "mutation-test/state-key"
     = Some (Wire.String "state-value"));
  let _task, resolver = Db_worker_effect.wait () in
  Worker_state.ui_request_put "mutation-test-ui-request" resolver
    (Wire.String "test-action");
  check "ui request take returns registered request"
    (match Worker_state.ui_request_take "mutation-test-ui-request" with
     | Some (_, action) -> action = Wire.String "test-action"
     | None -> false);
  check "ui request take consumes registered request"
    (Worker_state.ui_request_take "mutation-test-ui-request" = None);
  Dispatcher.register "mutation-test/echo-arg-count"
    (fun args -> Db_worker_effect.pure (Wire.Int (List.length args)));
  let echo_result =
    await
      (Dispatcher.invoke_transit "mutation-test/echo-arg-count"
         (Transit_codec.to_string (Wire.Array [ Wire.Int 1; Wire.Int 2 ])))
  in
  check "dispatcher decodes transit array arguments"
    (Transit_codec.of_string echo_result = Wire.Int 2);
  let has_endpoint_error since endpoint entries =
    List.exists
      (fun (e : Worker_log.entry) ->
        e.message = "api/error"
        && List.assoc_opt "endpoint" e.fields = Some endpoint)
      (List.filteri (fun i _ -> i >= since) entries)
  in
  let before_sync = List.length (Worker_log.entries ()) in
  Dispatcher.register "mutation-test/sync-error"
    (fun _ -> raise (Failure "sync boom"));
  (try
     ignore
       (await
          (Dispatcher.invoke_transit "mutation-test/sync-error"
             (Transit_codec.to_string (Wire.Array []))))
   with Failure _ -> ());
  check "dispatcher logs synchronous endpoint errors"
    (has_endpoint_error before_sync "mutation-test/sync-error"
       (Worker_log.entries ()));
  let before_async = List.length (Worker_log.entries ()) in
  Dispatcher.register "mutation-test/async-error"
    (fun _ -> Db_worker_effect.error (Failure "async boom"));
  ignore
    (await
       (Dispatcher.invoke_transit "mutation-test/async-error"
          (Transit_codec.to_string (Wire.Array []))));
  check "dispatcher logs asynchronous endpoint errors"
    (has_endpoint_error before_async "mutation-test/async-error"
       (Worker_log.entries ()));
  let wal_repo = "mutation-test/wal-checkpoint" in
  let sqlite = Sqlite.open_db ~path:":memory:" in
  Worker_state.set_sqlite_conn wal_repo sqlite;
  Wal_checkpoint.enable sqlite ~with_graph_access:(fun f -> f ());
  check "wal checkpoint test registration active"
    (Wal_checkpoint.find sqlite <> None);
  Worker_state.drop_sqlite_conn wal_repo;
  check "dropping db conn disables wal checkpoint"
    (Wal_checkpoint.find sqlite = None);
  Sqlite.close sqlite

(* ---- db fixture for db-inputs + endpoint tests ---- *)

let conn =
  let schema = Datascript.schema_of_edn_string schema_edn in
  let conn = Datascript.create_conn ~schema () in
  let today = Date_time_util.date_to_int (Date_time_util.today_ms ()) in
  ignore (Datascript.transact_conn_string conn (fixture_edn today));
  conn

let db = Datascript.db conn

let () =
  let built =
    Db_query_dsl.build_property_two_arg db
      (Parser.read_edn "(property :logseq.property/status \"Todo\")")
      true
  in
  check "private ref property uses ref-property rule"
    (built.brules = [ "private-ref-property" ]);
  let b1_id =
    match entity db (Lookup_ref ("block/uuid", Uuid uuid_b1)) with
    | Some e -> e.id
    | None -> -1
  in
  check "entity-of-arg accepts integer ids"
    (Endpoint_property.entity_of_arg db (Wire.Int b1_id) <> None);
  check "entity-of-arg accepts int64 ids"
    (Endpoint_property.entity_of_arg db (Wire.Int64 (Int64.of_int b1_id)) <> None);
  check "entity-of-arg accepts int64 db/id map values"
    (Endpoint_property.entity_of_arg db
       (Wire.Map
          [ (Wire.keyword "db/id", Wire.Int64 (Int64.of_int b1_id)) ])
     <> None)

(* ---- db-inputs/resolve-input (mirroring inputs_test.cljs) ---- *)

let () =
  let resolve input ctx = Db_inputs.resolve_input db input ctx in
  let empty_ctx =
    { Db_inputs.current_block_uuid = None; current_page_fn = (fun () -> None) }
  in
  (* :current-page resolves via current-page-fn, lower-cased *)
  check "resolve-input :current-page"
    (resolve (Keyword "current-page")
       { empty_ctx with current_page_fn = (fun () -> Some "Page1") }
     = String "page1");
  (* :query-page resolves to the current block's page :block/name *)
  let qp =
    resolve (Keyword "query-page")
      { empty_ctx with current_block_uuid = Some uuid_b1 }
  in
  check "resolve-input :query-page" (qp = String "page1");
  (* :current-block resolves to the block's :db/id *)
  let b1_id =
    match entity db (Lookup_ref ("block/uuid", Uuid uuid_b1)) with
    | Some e -> e.id
    | None -> -1
  in
  check "resolve-input :current-block"
    (resolve (Keyword "current-block")
       { empty_ctx with current_block_uuid = Some uuid_b1 }
     = Int64 (Int64.of_int b1_id));
  (* :parent-block resolves to the parent block's :db/id *)
  check "resolve-input :parent-block"
    (resolve (Keyword "parent-block")
       { empty_ctx with
         current_block_uuid = Some "22222222-2222-2222-2222-222222222222" }
     = Int64 (Int64.of_int b1_id));
  (* :today resolves to a journal-day int *)
  check "resolve-input :today"
    (match Db_inputs.resolve_input db (Keyword "today") empty_ctx with
     | Int64 d -> Int64.equal d (Int64.of_int (Date_time_util.date_to_int (Date_time_util.today_ms ())))
     | _ -> false);
  (* :-7d relative date *)
  check "resolve-input :-7d"
    (match Db_inputs.resolve_input db (Keyword "-7d") empty_ctx with
     | Int64 d ->
         Int64.equal d
           (Int64.of_int
              (Date_time_util.date_to_int
                 (Date_time_util.minus Date_time_util.Days 7
                    (Date_time_util.today_ms ()))))
     | _ -> false);
  (* [[page-ref]] string resolves to lower-cased page name *)
  check "resolve-input [[My Page]]"
    (Db_inputs.resolve_input db (String "[[My Page]]") empty_ctx
     = String "my page");
  (* unknown keyword passes through *)
  check "resolve-input passthrough"
    (Db_inputs.resolve_input db (Keyword "nonsense") empty_ctx
     = Keyword "nonsense")

(* ---- thread-api endpoints ---- *)

let () =
  Endpoint_query.init ();
  Endpoint_property.init ();
  Worker_state.set_datascript_conn repo conn;
  let invoke name args =
    await (Dispatcher.invoke_transit name (Transit_codec.to_string (Wire.Array args)))
  in
  let kw s = Wire.Keyword s in

  (* validate-block-tag returns an explicit success boolean for a valid tag. *)
  (match entity db (Lookup_ref ("block/uuid", Uuid uuid_b1)),
         entity db (Ident "logseq.class/Tag") with
   | Some block, Some tag ->
       let res =
         invoke "thread-api/validate-block-tag"
           [ Wire.String repo; Wire.Int block.id; Wire.Int tag.id ]
       in
       (match Transit_codec.of_string res with
        | Wire.Map fields ->
            check "validate-block-tag valid contract"
              (Wire.get "valid?" (Wire.Map fields) = Some (Wire.Bool true))
        | _ -> check "validate-block-tag valid contract" false)
   | _ -> check "validate-block-tag fixture entities exist" false);

  (* query-dsl-query: block-content *)
  let res =
    invoke "thread-api/query-dsl-query"
      [ Wire.String repo; Wire.String "\"b1\""; Wire.nil ]
  in
  check "query-dsl-query block-content"
    (string_contains res "b1 content" && not (string_contains res "b2 content"));

  (* query-dsl-query: page-ref -> self-ref finds the referencing block *)
  let res =
    invoke "thread-api/query-dsl-query"
      [ Wire.String repo; Wire.String "[[Page Two]]"; Wire.nil ]
  in
  check "query-dsl-query page-ref"
    (string_contains res "b3 links" && not (string_contains res "b1 content"));

  let res =
    invoke "thread-api/query-dsl-query"
      [ Wire.String repo; Wire.String "(and [[Page Two]])"; Wire.nil ]
  in
  check "query-dsl-query and-page-ref"
    (string_contains res "b3 links" && not (string_contains res "b1 content"));

  List.iter
    (fun query ->
      let res =
        invoke "thread-api/query-dsl-query"
          [ Wire.String repo; Wire.String query; Wire.nil ]
      in
      check ("query-dsl-query nested tag: " ^ query)
        (string_contains res "b3 links" && not (string_contains res "b1 content")))
    [ "(and #project (not \"absent\"))";
      "(and (or #project #absent) (not \"absent\"))" ];

  (* query-dsl-query: task *)
  let res =
    invoke "thread-api/query-dsl-query"
      [ Wire.String repo; Wire.String "(task todo)"; Wire.nil ]
  in
  check "query-dsl-query task"
    (string_contains res "task one" && not (string_contains res "b1 content"));

  (* query-dsl-query: and/or/not *)
  let res =
    invoke "thread-api/query-dsl-query"
      [ Wire.String repo; Wire.String "(and \"b1\" (not \"b2\"))"; Wire.nil ]
  in
  check "query-dsl-query and-not"
    (string_contains res "b1 content" && not (string_contains res "b2 content"));

  (* query-dsl-custom-query *)
  let res =
    invoke "thread-api/query-dsl-custom-query"
      [ Wire.String repo;
        Wire.Map
          [ (kw "query", Wire.Array [ Wire.Symbol "and"; Wire.String "b1" ]) ];
        Wire.nil ]
  in
  check "query-dsl-custom-query"
    (string_contains res "b1 content" && not (string_contains res "b2 content"));

  (* resolve-query-inputs *)
  let res =
    invoke "thread-api/resolve-query-inputs"
      [ Wire.String repo;
        Wire.Array
          [ kw "current-page"; Wire.String "[[My Page]]"; Wire.Int 123;
            Wire.String "plain" ];
        Wire.Map [ (kw "current-page-title", Wire.String "Page1") ] ]
  in
  check "resolve-query-inputs"
    (string_contains res "page1" && string_contains res "my page"
    && string_contains res "123" && string_contains res "plain");

  (* query-custom: plain find *)
  let res =
    invoke "thread-api/query-custom"
      [ Wire.String repo;
        Wire.Map
          [ ( kw "query",
              Wire.Array
                [ kw "find"; Wire.Symbol "?t"; kw "where";
                  Wire.Array
                    [ Wire.Symbol "?b"; kw "block/title"; Wire.Symbol "?t" ] ] ) ];
        Wire.Map [] ]
  in
  check "query-custom plain"
    (string_contains res "b1 content" && string_contains res "task one");

  (* DataScript find clauses determine the public result shape. *)
  let find query_find title =
    invoke "thread-api/query-custom"
      [ Wire.String repo;
        Wire.Map
          [ (kw "query",
              Wire.Array
                (kw "find" :: query_find
                 @ [ kw "where";
                     Wire.Array [ Wire.Symbol "?b"; kw "block/title"; Wire.Symbol "?t" ];
                     Wire.Array [ Wire.List [ Wire.Symbol "="; Wire.Symbol "?t"; Wire.String title ] ] ])) ];
        Wire.Map [] ]
    |> Transit_codec.of_string
  in
  let title = Wire.String "b1 content" in
  let t = Wire.Symbol "?t" in
  let b = Wire.Symbol "?b" in
  let scalar = [ t; Wire.Symbol "." ] in
  check "query-custom scalar result" (find scalar "b1 content" = title);
  check "query-custom absent scalar is nil" (find scalar "No matching result" = Wire.Nil);
  check "query-custom collection is flat"
    (find [ Wire.Array [ t; Wire.Symbol "..." ] ] "b1 content" = Wire.Array [ title ]);
  check "query-custom tuple is a single row"
    (match find [ Wire.Array [ b; t ] ] "b1 content" with
     | Wire.Array [_; actual] -> actual = title
     | _ -> false);
  check "query-custom return map uses the requested keys"
    (find [ t; kw "keys"; Wire.Symbol "title" ] "b1 content"
     = Wire.Set [ Wire.Map [ kw "title", title ] ]);

  List.iter
    (fun (name, clause, expected) ->
      let res =
        with_query_timeout (fun () ->
          invoke "thread-api/query-custom"
            [ Wire.String repo;
              Wire.Map
                [ (kw "query",
                    Wire.Array
                      [ kw "find"; Wire.Symbol "?t"; kw "where";
                        clause;
                        Wire.Array
                          [ Wire.Symbol "?b"; kw "block/title"; Wire.Symbol "?t" ] ]) ];
              Wire.Map [] ])
      in
      check ("query-custom tagged constant: " ^ name)
        (match res with Some res -> string_contains res expected | None -> false))
    [ ("uuid",
        Wire.Array [ Wire.Symbol "?b"; kw "block/uuid"; Wire.Uuid uuid_b1 ],
        "b1 content");
      ("inst",
        Wire.Array
          [ Wire.List [ Wire.Symbol "="; Wire.Date_ms 1000L; Wire.Date_ms 1000L ] ],
        "b1 content") ];

  (* query-custom: invalid context -> fail!'s synchronous throw escapes
     remoteInvoke as a rejection (cljs remote-function re-throws handler
     sync throws instead of resolving to error transit) *)
  let msg =
    try
      ignore
        (invoke "thread-api/query-custom"
           [ Wire.String repo;
             Wire.Map
               [ ( kw "query",
                   Wire.Array [ kw "find"; Wire.Symbol "?b"; kw "where" ] ) ];
             Wire.Map [ (kw "bogus", Wire.String "x") ] ]);
      "no-error"
    with
    | Dispatcher.Exn_info (msg, _) -> msg
    | _ -> "other-error"
  in
  check "query-custom invalid context errors"
    (string_contains msg "Invalid custom query context");

  (* query-custom: built-in :between rule + :today input *)
  let jblock_id =
    match
      Datascript.q_string (Datascript.db conn)
        "[:find ?e :where [?e :block/title \"journal block\"]]"
    with
    | [ [ Result_entity id ] ] -> id
    | [ [ Result_value (Int64 id) ] ] -> Datascript.Util.int64_to_int_exn "entity id" id
    | _ -> -999
  in
  List.iter
    (fun bindings ->
      let query =
        [ kw "find"; b; kw "in"; Wire.Symbol "$" ]
        @ List.map (fun name -> Wire.Symbol name) bindings
        @ [ kw "where";
            Wire.Array [ Wire.Symbol "between"; b; Wire.Symbol "?start"; Wire.Symbol "?end" ] ]
      in
      let inputs = Wire.Array [ kw "yesterday"; kw "today" ] in
      let label = String.concat " " bindings in
      let res =
        invoke "thread-api/query-custom"
          [ Wire.String repo;
            Wire.Map [ kw "query", Wire.Array query; kw "inputs", inputs ];
            Wire.Map [] ]
      in
      check ("query-custom between " ^ label)
        (Transit_codec.of_string res = Wire.Set [ Wire.Array [ Wire.Int jblock_id ] ]))
    [ [ "?start"; "?end" ]; [ "?start"; "?end"; "%" ];
      [ "%"; "?start"; "?end" ]; [ "?start"; "%"; "?end" ] ];

  (* task-spent-time *)
  let b1_id =
    match entity db (Lookup_ref ("block/uuid", Uuid uuid_b1)) with
    | Some e -> e.id
    | None -> -1
  in
  let res =
    invoke "thread-api/task-spent-time" [ Wire.String repo; Wire.Int b1_id ]
  in
  check "task-spent-time"
    (string_contains res "logseq.property/status.doing"
    && string_contains res "logseq.property/status.done"
    && string_contains res "Doing");

  (* get-date-scheduled-or-deadlines: scheduled-in-range todo is grouped under
     its page; done and canceled blocks are filtered out *)
  ignore
    (Datascript.transact_conn_string conn
       "[{:db/ident :logseq.property/status.canceled :block/title \"Canceled\"}
         {:db/id -301 :block/title \"sched ok\" :block/page [:block/name \"page1\"]
          :logseq.property/scheduled #inst \"2026-09-20T00:00:00.000Z\"
          :logseq.property/status :logseq.property/status.todo}
         {:db/id -302 :block/title \"sched done\" :block/page [:block/name \"page1\"]
          :logseq.property/scheduled #inst \"2026-09-20T00:00:00.000Z\"
          :logseq.property/status :logseq.property/status.done}
         {:db/id -303 :block/title \"dl canceled\" :block/page [:block/name \"page1\"]
          :logseq.property/deadline #inst \"2026-09-20T00:00:00.000Z\"
          :logseq.property/status :logseq.property/status.canceled}]");
  let res =
    invoke "thread-api/get-date-scheduled-or-deadlines"
      [ Wire.String repo; Wire.Int 0; Wire.Int 1800000000000 ]
  in
  check "get-date-scheduled-or-deadlines returns grouped result"
    (string_contains res "sched ok"
    && not (string_contains res "sched done")
    && not (string_contains res "dl canceled"));

  if !failures > 0 then begin
    Printf.printf "%d failures\n%!" !failures;
    exit 1
  end else Printf.printf "all query tests passed\n"
