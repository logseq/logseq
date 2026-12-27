(* Native tests for :thread-api/get-blocks and
   :thread-api/get-render-snapshots — builds a small graph over
   create_conn + transact_conn_string and invokes the registered
   handlers through Dispatcher.invoke_transit, mirroring the cljs
   worker endpoint behavior. *)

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
  Db_worker_effect.on_any task
    (fun v -> result := Some (Ok v))
    (fun e -> result := Some (Error e));
  match !result with
  | Some (Ok v) -> v
  | Some (Error e) -> raise e
  | None -> failwith "task still pending"

let repo = "test/render-graph"
let kw s = Wire.Keyword s

let schema_edn =
  "{:db/ident {:db/unique :db.unique/identity}
    :block/name {:db/unique :db.unique/identity}
    :block/uuid {:db/unique :db.unique/identity}
    :block/title {}
    :block/order {}
    :block/parent {:db/valueType :db.type/ref}
    :block/page {:db/valueType :db.type/ref}
    :block/tags {:db/valueType :db.type/ref :db/cardinality :db.cardinality/many}
    :block/refs {:db/valueType :db.type/ref :db/cardinality :db.cardinality/many}
    :block/alias {:db/valueType :db.type/ref :db/cardinality :db.cardinality/many}
    :block/created-at {}
    :block/collapsed? {}
    :block/journal-day {:db/index true}
    :block/link {:db/valueType :db.type/ref}
    :logseq.property/hide? {:db/index true}
    :logseq.property/deleted-at {:db/index true}
    :logseq.property/view-for {:db/valueType :db.type/ref :db/index true}
    :logseq.property/status {:db/valueType :db.type/ref}}"

let uuid_b1 = "11111111-1111-1111-1111-111111111111"
let uuid_b2 = "22222222-2222-2222-2222-222222222222"
let uuid_missing = "99999999-9999-9999-9999-999999999999"

let fixture_edn =
  Printf.sprintf
    "[{:db/id -101 :block/name \"page1\" :block/title \"page1\"
       :block/uuid #uuid \"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa\"}
      {:db/id -1 :block/title \"b1 content\" :block/page -101
       :block/uuid #uuid \"%s\" :block/order \"a1\" :block/created-at 1000}
      {:db/id -2 :block/title \"child of b1\" :block/page -101
       :block/parent -1 :block/uuid #uuid \"%s\" :block/order \"a1\"
       :block/created-at 2000}
      {:db/id -3 :block/title \"ref to b1\" :block/page -101
       :block/refs [-1] :block/order \"a2\" :block/created-at 3000}]"
    uuid_b1 uuid_b2

let conn =
  let schema = Datascript.schema_of_edn_string schema_edn in
  let conn = Datascript.create_conn ~schema () in
  ignore (Datascript.transact_conn_string conn fixture_edn);
  conn

let () =
  Endpoint_block.init ();
  Render_resource.init ();
  Worker_state.set_datascript_conn repo conn

let invoke name args =
  Transit_codec.of_string
    (await
       (Dispatcher.invoke_transit name
          (Transit_codec.to_string (Wire.Array args))))

let wire_get k w =
  match w with
  | Wire.Map kvs -> Plain_value.map_get k kvs
  | _ -> None

(* ---------- thread-api/get-blocks ---------- *)

let () =
  let res =
    invoke "thread-api/get-blocks"
      [ Wire.String repo
      ; Wire.Array
          [ Wire.Map
              [ (kw "id", Wire.Uuid uuid_b1)
              ; ( kw "opts"
                , Wire.Map [ (kw "children?", Wire.Bool true) ] ) ] ] ]
  in
  let ok =
    match res with
    | Wire.Array [ Wire.Map kvs ] ->
        (match Plain_value.map_get "block" kvs with
         | Some b -> (
             match wire_get "block/uuid" b with
             | Some (Wire.Uuid u) -> u = uuid_b1
             | _ -> false)
         | _ -> false)
        && Plain_value.map_get "id" kvs <> None
        && (match Plain_value.map_get "children" kvs with
            | Some (Wire.Array _ | Wire.List _) -> true
            | _ -> false)
    | _ -> false
  in
  check "get-blocks returns block with children" ok

let () =
  let res =
    invoke "thread-api/get-blocks"
      [ Wire.String repo
      ; Wire.Array
          [ Wire.Map [ (kw "id", Wire.Uuid uuid_missing); (kw "opts", Wire.Map []) ] ] ]
  in
  (* missing block -> {:id id} (no :block key) *)
  let ok =
    match res with
    | Wire.Array [ Wire.Map kvs ] ->
        Plain_value.map_get "id" kvs <> None
        && Plain_value.map_get "block/uuid" kvs = None
    | _ -> false
  in
  check "get-blocks missing block returns id-only map" ok

let () =
  let res =
    invoke "thread-api/get-blocks"
      [ Wire.String "test/no-such-graph"; Wire.Array [] ]
  in
  check "get-blocks missing conn returns nil" (res = Wire.Nil)

(* ---------- thread-api/get-render-snapshots ---------- *)

let () =
  let tx = Printf.sprintf {|[{:block/uuid #uuid "%s" :logseq.property/deleted-at 1000}]|} uuid_b1 in
  let db = db_with_string tx (db conn) in
  let delayed = ref false in
  let slow_db =
    filter db (fun _ (d : datom) ->
        if d.a = "logseq.property/deleted-at" && not !delayed then (
          delayed := true;
          Unix.sleepf 5.1);
        true)
  in
  let key name = Wire.Array [ kw name ] in
  let request =
    Wire.kw_map [ "blocks", Wire.Array []; "children", Wire.Array []
                ; "resources", Wire.Array [ key "recycle-roots"; key "journals" ] ]
  in
  let snapshot = Render_resource.render_snapshots slow_db request { repo = Some repo } in
  let slot name =
    match wire_get "slots" snapshot with
    | Some (Wire.Map entries) ->
        List.assoc (Wire.Array [ kw "resource"; key name ]) entries
    | _ -> failwith "missing snapshot slots"
  in
  check "recycle query times out independently of sibling resources"
    (!delayed && string_contains (Transit_codec.to_string (slot "recycle-roots")) "query/timeout"
     && not (string_contains (Transit_codec.to_string (slot "journals")) "query/timeout"))

let () =
  let res =
    invoke "thread-api/get-render-snapshots"
      [ Wire.String repo
      ; Wire.Map
          [ (kw "blocks", Wire.Array [ Wire.Uuid uuid_b1 ])
          ; (kw "children", Wire.Array [ Wire.Uuid uuid_b1 ])
          ; ( kw "resources"
            , Wire.Array
                [ Wire.Array [ kw "block-ref-count"; Wire.Uuid uuid_b1 ]
                ; Wire.Array [ kw "block-breadcrumb"; Wire.Uuid uuid_b1; Wire.Int 3 ]
                ; Wire.Array [ kw "journals" ] ] ) ] ]
  in
  let basis_ok =
    match wire_get "basis-rev" res with
    | Some (Wire.Int n) -> n > 0
    | _ -> false
  in
  check "render-snapshots basis-rev" basis_ok;
  let slots_ok =
    match wire_get "slots" res with
    | Some (Wire.Map kvs) ->
        List.exists
          (fun (k, _) -> k = Wire.Array [ kw "block"; Wire.Uuid uuid_b1 ])
          kvs
        && List.exists
             (fun (k, _) -> k = Wire.Array [ kw "children"; Wire.Uuid uuid_b1 ])
             kvs
        && List.exists
             (fun (k, _) ->
               k = Wire.Array
                     [ kw "resource"; Wire.Array [ kw "journals" ] ])
             kvs
    | _ -> false
  in
  check "render-snapshots slots keys" slots_ok;
  let groups_ok =
    match wire_get "groups" res with
    | Some (Wire.Map kvs) ->
        List.exists
          (fun (k, _) -> k = Wire.Array [ kw "children"; Wire.Uuid uuid_b1 ])
          kvs
    | _ -> false
  in
  check "render-snapshots groups keys" groups_ok;
  (* resource value: block-ref-count resolves to an int >= 1 *)
  let ref_count_ok =
    match wire_get "slots" res with
    | Some (Wire.Map kvs) -> (
        match
          List.assoc_opt
            (Wire.Array
               [ kw "resource"
               ; Wire.Array [ kw "block-ref-count"; Wire.Uuid uuid_b1 ] ])
            kvs
        with
        | Some (Wire.Map entry) -> (
            match Plain_value.map_get "value" entry with
            | Some (Wire.Int n) -> n >= 1
            | _ -> false)
        | _ -> false)
    | _ -> false
  in
  check "render-snapshots block-ref-count value" ref_count_ok

let () =
  (* invalid request (non-map): fail!'s synchronous throw escapes
     remoteInvoke as a rejection — matching cljs remote-function, which
     re-throws a handler's synchronous throw instead of resolving to
     error transit *)
  let msg =
    try
      ignore
        (invoke "thread-api/get-render-snapshots"
           [ Wire.String repo; Wire.Array [] ]);
      "no-error"
    with
    | Dispatcher.Exn_info (msg, _) -> msg
    | _ -> "other-error"
  in
  check "render-snapshots invalid request errors"
    (string_contains msg "snapshot request")

let () =
  let tag_uuid = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa" in
  let token = "[[" ^ tag_uuid ^ "]]" in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:db/id -1 :db/ident :logseq.class/Tag}
            {:block/uuid #uuid %S :block/title \"[QA]\" :block/tags [-1]}
            {:block/uuid #uuid %S :block/title %S
             :block/refs [[:block/uuid #uuid %S]]}]"
          tag_uuid uuid_b2 ("#" ^ token ^ " and " ^ token) tag_uuid));
  let snapshot =
    Render_snapshot.canonical_blocks (Datascript.db conn) [ Wire.Uuid uuid_b2 ]
  in
  let title =
    match wire_get "blocks" snapshot with
    | Some (Wire.Map blocks) ->
        Option.bind (List.assoc_opt (Wire.Uuid uuid_b2) blocks)
          (wire_get "block/title")
    | _ -> None
  in
  check "render snapshot preserves bracketed tag identity and page ref display"
    (title = Some (Wire.String ("#" ^ token ^ " and [[[QA]]]")))

let () =
  let schema = Datascript.schema_of_edn_string schema_edn in
  let conn = Datascript.create_conn ~schema () in
  let target_uuid = "33333333-3333-3333-3333-333333333333" in
  ignore
    (Datascript.transact_conn_string conn
       (Printf.sprintf
          "[{:db/id -101 :block/name \"target\" :block/title \"target\"
             :block/uuid #uuid \"%s\"}
            {:db/id -102 :block/name \"alias\" :block/title \"alias\"
             :block/uuid #uuid \"44444444-4444-4444-4444-444444444444\"
             :block/alias [-101]}
            {:db/id -103 :block/title \"internal mention\" :block/page -102
             :block/refs [-101]
             :block/uuid #uuid \"55555555-5555-5555-5555-555555555555\"}]"
          target_uuid));
  let snapshot =
    Render_snapshot.canonical_blocks (Datascript.db conn) [ Wire.Uuid target_uuid ]
  in
  let refs_count =
    match wire_get "blocks" snapshot with
    | Some (Wire.Map blocks) ->
        Option.bind (List.assoc_opt (Wire.Uuid target_uuid) blocks)
          (wire_get "block.temp/refs-count")
    | _ -> None
  in
  check "render snapshot excludes references inside a backward alias page"
    (refs_count = Some (Wire.Int 0))

let () =
  let db = Datascript.db conn in
  let page = Option.get (Ldb.get_page db (String "page1")) in
  let blocks = Ldb.get_page_blocks db page.id in
  ignore (Outliner_tree.cached_page_tree db page.id (fun () ->
      Wire.Array (Outliner_tree.page_blocks_vec_tree db blocks page)));
  Outliner_tree.with_property_cache db (fun cache ->
      List.iter (fun (block : Datascript.pulled_entity) ->
          ignore (Render_snapshot.direct_plain_property_datoms ~cache db block.pulled_id)) blocks;
      check "plain rows share scans within a batch"
        (blocks <> [] && Hashtbl.length cache.direct_property_scans = List.length blocks));
  Outliner_tree.with_property_cache db (fun cache ->
      check "page cache drops row scans between batches"
        (Hashtbl.length cache.direct_property_scans = 0))

let () =
  if !failures > 0 then begin
    Printf.printf "%d failures\n%!" !failures;
    exit 1
  end
  else Printf.printf "all tests passed\n"
