open Logseq_db_sync_server_node

let candidates =
  [ "765585e1-512b-4833-a2c3-81d0c8428233"
  ; "66f657a9-7fe5-47ba-80d8-7cd1e6fd215e"
  ; "8c779e6e-fc8d-4063-9e8c-e4434d11c45b"
  ; "a5ad0d5f-1111-4111-8111-111111111111"
  ]

(* argv layout (after node + script): argv.(2) = mode, argv.(3) = fixed page uuid *)
let mode = if Array.length Sys.argv > 2 then Sys.argv.(2) else "storage"
let fixed_page = if Array.length Sys.argv > 3 then Some Sys.argv.(3) else None
let use_mem = mode = "mem"
let use_actor = mode <> "noactor"
let do_seed = mode <> "noseed" && mode <> "minseed"

let claims : Auth.claims =
  { sub = (if use_actor then Some "u1" else None)
  ; email = Some "u1@example.com"
  ; email_verified = true
  ; username = Some "u1"
  ; name = None
  ; pat_id = None
  ; pat_graph_id = None
  ; scope = Some "logseq/read logseq/write"
  }

let broadcast () = ()

let check conn label uuid =
  if String.length uuid < 8 then Printf.printf "%s bad-uuid-length %s\n%!" label uuid
  else
    let found =
      match Datascript.entid (Datascript.conn_db conn) "block/uuid" (Datascript.Uuid uuid) with
      | Some _ -> "FOUND"
      | None -> "MISSING"
    in
    Printf.printf "%s %s %s\n%!" label (String.sub uuid 0 8) found

let json_block uuid title =
  Printf.sprintf "{\"title\":\"%s\",\"uuid\":\"%s\"}" title uuid

let now = Int64.of_int 1700000000

let create_page_with_uuid claims store broadcast uuid =
  let op =
    Datascript.Entity
      { db_id = Some (Datascript.Temp_id uuid)
      ; attrs =
          [ "block/uuid", Datascript.One_value (Datascript.Uuid uuid)
          ; "block/title", Datascript.One_value (Datascript.String "P")
          ; "block/name", Datascript.One_value (Datascript.String "p")
          ; "block/created-at", Datascript.One_value (Datascript.Int64 now)
          ; "block/updated-at", Datascript.One_value (Datascript.Int64 now)
          ; "block/tags", Datascript.One_value (Datascript.Ref_to (Datascript.Lookup_ref ("db/ident", Datascript.Keyword "logseq.class/Page")))
          ]
      }
  in
  Semantic.apply_ops claims store broadcast [ op ] "semantic-create-page"

let replay_rows : (int * string * Datascript.value) array = [|
  (1, "db/ident", Datascript.Keyword "logseq.class/Page");
  (1, "block/uuid", Datascript.Uuid "00000002-0000-4000-8000-000000000002");
  (1, "block/title", Datascript.String "Page");
  (1, "logseq.property/created-by-ref", Datascript.Ref 2);
  (2, "block/uuid", Datascript.Uuid "u1");
  (2, "block/tags", Datascript.Ref 1);
  (2, "block/created-at", Datascript.Int64 1796906210148L);
  (2, "block/updated-at", Datascript.Int64 1796906210148L);
  (2, "block/title", Datascript.String "u1");
  (2, "block/name", Datascript.String "u1");
  (2, "logseq.property.user/name", Datascript.String "u1");
  (2, "logseq.property.user/email", Datascript.String "u1@example.com");
  (3, "block/uuid", Datascript.Uuid "b8db08fc-4ee4-493f-aa42-ba81e0cb7f66");
  (3, "block/title", Datascript.String "P");
  (3, "block/name", Datascript.String "p");
  (3, "block/created-at", Datascript.Int64 1700000000L);
  (3, "block/updated-at", Datascript.Int64 1700000000L);
  (3, "block/tags", Datascript.Ref 1);
  (3, "logseq.property/created-by-ref", Datascript.Ref 2);
  (4, "block/uuid", Datascript.Uuid "765585e1-512b-4833-a2c3-81d0c8428233");
  (4, "block/title", Datascript.String "b");
  (4, "block/order", Datascript.String "a0");
  (4, "block/created-at", Datascript.Int64 1796906210165L);
  (4, "block/updated-at", Datascript.Int64 1796906210165L);
  (4, "block/page", Datascript.Ref 3);
  (4, "block/parent", Datascript.Ref 3);
  (4, "logseq.property/created-by-ref", Datascript.Ref 2);
  (5, "block/uuid", Datascript.Uuid "66f657a9-7fe5-47ba-80d8-7cd1e6fd215e");
  (5, "block/title", Datascript.String "b");
  (5, "block/order", Datascript.String "a1");
  (5, "block/created-at", Datascript.Int64 1796906210171L);
  (5, "block/updated-at", Datascript.Int64 1796906210171L);
  (5, "block/page", Datascript.Ref 3);
  (5, "block/parent", Datascript.Ref 3);
  (5, "logseq.property/created-by-ref", Datascript.Ref 2);
  (6, "block/uuid", Datascript.Uuid "8c779e6e-fc8d-4063-9e8c-e4434d11c45b");
  (6, "block/title", Datascript.String "b");
  (6, "block/order", Datascript.String "a2");
  (6, "block/created-at", Datascript.Int64 1796906210178L);
  (6, "block/updated-at", Datascript.Int64 1796906210178L);
  (6, "block/page", Datascript.Ref 3);
  (6, "block/parent", Datascript.Ref 3);
  (6, "logseq.property/created-by-ref", Datascript.Ref 7);
  (7, "block/uuid", Datascript.Uuid "u1");
  (7, "block/tags", Datascript.Ref 1);
  (7, "block/created-at", Datascript.Int64 1796906210178L);
  (7, "block/updated-at", Datascript.Int64 1796906210178L);
  (7, "block/title", Datascript.String "u1");
  (7, "block/name", Datascript.String "u1");
  (7, "logseq.property.user/name", Datascript.String "u1");
  (7, "logseq.property.user/email", Datascript.String "u1@example.com");
  (8, "block/uuid", Datascript.Uuid "a5ad0d5f-1111-4111-8111-111111111111");
  (8, "block/title", Datascript.String "b");
  (8, "block/order", Datascript.String "a3");
  (8, "block/created-at", Datascript.Int64 1796906210183L);
  (8, "block/updated-at", Datascript.Int64 1796906210183L);
  (8, "block/page", Datascript.Ref 3);
  (8, "block/parent", Datascript.Ref 3);
  (8, "logseq.property/created-by-ref", Datascript.Ref 7);
|]

let is_replay = mode = "replay" || mode = "replaymem"

let () =
  Printf.printf "mode %s fixed_page %s\n%!" mode (Option.value ~default:"-" fixed_page);
  let tx_text =
    match Node_fs.read_binary "/Users/devin/db-sync-harness/initial-tx.transit" with
    | Some buffer -> Node_buffer.to_string buffer
    | None -> failwith "missing initial-tx.transit"
  in
  let dir = "/tmp/avet-probe-store" in
  Node_fs.remove_recursive dir;
  Node_fs.mkdir_recursive dir;
  let store = Graph_store.open_database (dir ^ "/db.sqlite") in
  let conn = if use_mem then Datascript.create_conn ~schema:Logseq_schema.schema () else Graph_store.conn store in
  if is_replay then begin
    let conn = if mode = "replaymem" then Datascript.create_conn ~schema:Logseq_schema.schema () else Graph_store.conn store in
    Array.iter
      (fun (e, a, v) ->
        let ops = [ Datascript.Entity { db_id = Some (Datascript.Temp_id (string_of_int e)); attrs = [ a, Datascript.One_value v ] } ] in
        (try ignore (Datascript.transact_conn conn ops)
         with exn -> Printf.printf "replay step error %s\n%!" (Printexc.to_string exn));
        check conn "replay-check" (match v with Datascript.Uuid u -> u | _ -> "zzzzzzzzzzzzzzzzzz"))
      replay_rows;
    List.iter (check conn "final") candidates;
    check conn "final" "u1";
    check conn "final" "b8db08fc-4ee4-493f-aa42-ba81e0cb7f66";
    (* verify in-order traversal sortedness + type tags *)
    let db = Datascript.conn_db conn in
    let type_tag = function
      | Datascript.Uuid _ -> "Uuid" | Datascript.String _ -> "String"
      | Datascript.Ref _ -> "Ref" | Datascript.Int64 _ -> "Int64"
      | Datascript.Float _ -> "Float" | Datascript.Keyword _ -> "Keyword"
      | _ -> "other"
    in
    let vs =
      Datascript.datoms db Avet ~a:"block/uuid" ()
      |> Seq.map (fun (d : Datascript.datom) -> d.v)
      |> List.of_seq
    in
    let rec pairs = function a :: (b :: _ as rest) -> (a, b) :: pairs rest | _ -> [] in
    List.iter
      (fun v ->
        let s = match v with Datascript.Uuid u -> u | Datascript.String u -> u | _ -> "?" in
        Printf.printf "avet-order %s %s\n%!" (type_tag v) s)
      vs;
    List.iteri
      (fun i (a, b) ->
        let c = Datascript.Util.compare_value a b in
        if c > 0 then Printf.printf "UNSORTED at %d\n%!" i)
      (pairs vs);
    Printf.printf "sorted-check done %d values\n%!" (List.length vs);
    exit 0
  end;
  let ops = Tx_payload.tx_ops_of_transit tx_text in
  let db_before = Datascript.conn_db conn in
  let entry = { Tx_payload.tx = ""; tx_id = None; outliner_op = Some "save-block" } in
  if do_seed then
    (try ignore (Tx_pipeline.apply_tx_ops store conn entry db_before ops)
     with e -> Printf.printf "seed error: %s\n%!" (Printexc.to_string e));
  if mode = "minseed" then begin
    let class_op =
      Datascript.Entity
        { db_id = Some (Datascript.Temp_id "class-page")
        ; attrs =
            [ "db/ident", Datascript.One_value (Datascript.Keyword "logseq.class/Page")
            ; "block/uuid", Datascript.One_value (Datascript.Uuid "00000002-0000-4000-8000-000000000002")
            ; "block/title", Datascript.One_value (Datascript.String "Page")
            ]
        }
    in
    (match Semantic.apply_ops claims store broadcast [ class_op ] "save-block" with
     | None -> ()
     | Some m -> Printf.printf "class error %s\n%!" m)
  end;
  (match fixed_page with
   | Some uuid ->
     (match create_page_with_uuid claims store broadcast uuid with
      | None -> ()
      | Some message -> Printf.printf "fixed page create error %s\n%!" message)
   | None ->
     (match Semantic.create_page claims store broadcast "P" with
      | Some _ -> Printf.printf "page create error\n%!"
      | None -> ()));
  let db = Datascript.conn_db conn in
  let entities = Semantic.entity_ids db in
  let page_uuid =
    match List.find_opt (fun eid -> Semantic.string_attr db eid "block/title" = Some "P") entities with
    | Some eid -> Option.value ~default:"" (Semantic.uuid_attr db eid "block/uuid")
    | None -> ""
  in
  Printf.printf "page uuid: %s\n%!" page_uuid;
  check conn "page" page_uuid;
  List.iter
    (fun uuid ->
      let db = Datascript.conn_db conn in
      (match Semantic.lookup_uuid db page_uuid with
       | Some target ->
         let nodes = [ Js.Json.parseExn (json_block uuid "b") ] in
         (match Semantic.build_tree_ops db page_uuid (Some target) (Some page_uuid) nodes false with
          | Some (ops, _outputs) ->
            (match Semantic.apply_ops claims store broadcast ops "insert-block-tree" with
             | None -> ()
             | Some message -> Printf.printf "insert %s error: %s\n%!" uuid message)
          | None -> Printf.printf "insert %s build failed\n%!" uuid)
       | None -> Printf.printf "page lookup failed\n%!");
      check conn "ins" uuid)
    candidates;
  List.iter (check conn "final") candidates;
  let db = Datascript.conn_db conn in
  let victim = "a5ad0d5f-1111-4111-8111-111111111111" in
  let in_avet =
    Datascript.datoms db Avet ~a:"block/uuid" ()
    |> Seq.filter (fun (d : Datascript.datom) -> d.v = Datascript.Uuid victim)
    |> List.of_seq
  in
  let avet_count = Seq.length (Datascript.datoms db Avet ~a:"block/uuid" ()) in
  let eavt_count = Seq.length (Datascript.datoms db Eavt ~a:"block/uuid" ()) in
  Printf.printf "victim in avet: %d; block/uuid totals avet %d eavt %d\n%!" (List.length in_avet) avet_count eavt_count
