(* Worker history tests use a real client_ops store and a Datascript
   listener that persists local transactions through Sync_apply.

   Fixture: cljs db-test/create-conn-with-blocks over db-test/create-conn →
   Sqlite_export.create_conn () (full built-in ontology — the tests use
   :logseq.property/status, logseq.class/Task, Template, Comment(s),
   created-by-ref, used-template, Journal title-format). The
   :build/children path of Sqlite_build.create_blocks can't be used for
   the fixture's nested blocks (lib/engine bug below), so the page +
   task/parent/child tree is emitted as a plain transact_conn_string
   with the same attrs the cljs fixture produces.
   cljs new-client-ops-db uses better-sqlite3 :memory: →
   Sqlite.open_db + Sync_client_op.ensure_schema on a unique temp file
   (:memory: would collide in Sync_client_op's filename-keyed schema_ready
   cache across fixtures).

   Known lib/engine bugs hit by these tests (no workarounds):
     - Sqlite_build.create_blocks :build/children emits :block/parent as
       a same-tx forward lookup-ref {:db/id [:block/uuid u]}; under
       Db_tx.transact the attr is silently dropped and Db_validate then
       fails the tx with ":block/parent missing required key". The same
       entity map via Datascript.transact_conn_string resolves fine, and
       the lookup-ref resolves fine in a later tx — the drop happens
       inside the Db_tx pipeline path (with_report/apply_report).
*)

open Datascript
open Test_shared

let test_repo = "test-worker-undo-redo"

(* ---------- small helpers ---------- *)

let edn_value (s : string) : value =
  Edn_util.value_of_edn (Edn_parser.of_edn_string s)

let edn_wire (s : string) : Wire.t = Ds_wire.transit_of_value (edn_value s)

let qstr s = Printf.sprintf "\"%s\"" s

let uuid_lit u = Printf.sprintf "#uuid %s" (qstr u)

let ent_uuid_of (e : entity) : string =
  match Ldb.value e "block/uuid" with Some (Uuid u) -> u | _ -> ""

let ent_at_uuid db u = entity_at_uuid db u

let ent_title_of (e : entity) : string option = Ldb.string_value e "block/title"

let ent_ident (e : entity) : string option =
  match Ldb.value e "db/ident" with Some (Keyword k) -> Some k | _ -> None

let entity_of_ident db ident = Datascript.entity db (Ident ident)

(* ---------- client-ops sqlite fixture (cljs new-client-ops-db) ---------- *)

let new_client_ops_db repo =
  let path = Filename.temp_file "client-ops-" ".sqlite" in
  let db = Sqlite.open_db ~path in
  Sync_client_op.ensure_schema db;
  Hashtbl.replace Sync_state.client_ops_conns repo db;
  db

let delete_client_op_tx_row (db : Sqlite.db) (tx_id : string) =
  Sqlite.exec db
    ~sql:"delete from client_ops where kind = 'tx' and tx_id = ?"
    ~bind:[| Sqlite.Text tx_id |]

let client_op_tx_row_exists (db : Sqlite.db) (tx_id : string) : bool =
  Sqlite.query db
    ~sql:"select 1 as ok from client_ops where kind = 'tx' and tx_id = ? limit 1"
    ~bind:[| Sqlite.Text tx_id |]
  <> []

(* ---------- sync wiring (cljs fixture resets) ---------- *)

(* cljs db-test/create-conn — full seeded graph. Seeding takes ~25s, so
   the seeded db snapshot is built once and every conn clones it via
   conn_from_db (structural sharing — transacts never mutate the
   snapshot). *)
let seeded_db : db option ref = ref None

let create_conn () : conn =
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

let with_worker_conns f =
  let conn = create_conn () in
  (* cljs fixture: db-test/create-conn-with-blocks page 1 with task +
     parent/child tree. Sqlite_build.create_blocks emits the child's
     :block/parent as a same-tx forward lookup-ref {:db/id [:block/uuid
     u]} which the Db_tx pipeline drops (engine bug), so the fixture is
     emitted here as plain transact_conn_string maps — same entities the
     cljs fixture produces. *)
  let page_u = Uuid_gen.uuid () and task_u = Uuid_gen.uuid () in
  let parent_u = Uuid_gen.uuid () and child_u = Uuid_gen.uuid () in
  let now = Time.epoch_ms_to_int64 (Time.now ()) in
  ignore
    (transact_conn_string conn
       (Printf.sprintf
          "[{:block/uuid %s :block/title \"page 1\" :block/name \"page 1\" :block/tags [:logseq.class/Page] :block/created-at %Ld :block/updated-at %Ld} \
           {:block/uuid %s :block/title \"task\" :block/page [:block/uuid %s] :block/parent [:block/uuid %s] :block/order \"a1\" :block/created-at %Ld :block/updated-at %Ld} \
           {:block/uuid %s :block/title \"parent\" :block/page [:block/uuid %s] :block/parent [:block/uuid %s] :block/order \"a2\" :block/created-at %Ld :block/updated-at %Ld} \
           {:block/uuid %s :block/title \"child\" :block/page [:block/uuid %s] :block/parent {:db/id [:block/uuid %s]} :block/order \"a3\" :block/created-at %Ld :block/updated-at %Ld}]"
          (uuid_lit page_u) now now (uuid_lit task_u) (uuid_lit page_u)
          (uuid_lit page_u) now now (uuid_lit parent_u) (uuid_lit page_u)
          (uuid_lit page_u) now now (uuid_lit child_u) (uuid_lit page_u)
          (uuid_lit parent_u) now now));
  let client_ops_db = new_client_ops_db test_repo in
  Worker_state.set_datascript_conn test_repo conn;
  let listen_key =
    Datascript.listen conn "::gen-undo-ops"
      (fun (r : tx_report) -> Sync_apply.enqueue_local_tx test_repo r)
  in
  Undo_redo.clear_history test_repo;
  Fun.protect
    ~finally:(fun () ->
      Datascript.unlisten conn listen_key;
      Undo_redo.clear_history test_repo;
      Worker_state.drop_datascript_conn test_repo;
      Hashtbl.remove Sync_state.client_ops_conns test_repo;
      Sqlite.close client_ops_db)
    f

let conn () =
  match Worker_state.datascript_conn test_repo with
  | Some c -> c
  | None -> failwith "no datascript conn for test repo"

let client_ops_conn () =
  match Hashtbl.find_opt Sync_state.client_ops_conns test_repo with
  | Some db -> db
  | None -> failwith "no client-ops conn for test repo"

(* ---------- tx/meta helpers ---------- *)

let local_tx_meta ?tx_id ?(extra = []) () : tx_meta =
  let tx_id = match tx_id with Some t -> t | None -> Uuid_gen.uuid () in
  ("gen-undo-ops?", Bool true) :: ("local-tx?", Bool true) :: ("db-sync/tx-id", Uuid tx_id) :: extra

let save_block_title ?tx_id conn block_uuid title =
  let tx_id = match tx_id with Some t -> t | None -> Uuid_gen.uuid () in
  ignore
    (transact_conn_string conn
       ~tx_meta:
         (local_tx_meta ~tx_id
            ~extra:
              [ ("outliner-op", Keyword "save-block")
              ; ( "outliner-ops"
                , edn_value
                    (Printf.sprintf
                       "[[:save-block [{:block/uuid %s :block/title %s} {}]]]"
                       (uuid_lit block_uuid) (qstr title)) )
              ]
            ())
       (Printf.sprintf "[[:db/add [:block/uuid %s] :block/title %s]]"
          (uuid_lit block_uuid) (qstr title)))

let seed_page_parent_child () =
  let db = db_of (conn ()) in
  let page_uuid =
    match Db_test_util.find_page_by_title db "page 1" with
    | Some e -> ent_uuid_of e
    | None -> failwith "page 1 not found"
  in
  let parent_uuid =
    match Db_test_util.find_block_by_content db "parent" with
    | Some e -> ent_uuid_of e
    | None -> failwith "parent not found"
  in
  let child_uuid =
    match
      Datascript.q_string db
        "[:find ?child-uuid . :in $ ?parent-uuid :where \
         [?parent :block/uuid ?parent-uuid] [?child :block/parent ?parent] \
         [?child :block/uuid ?child-uuid]]"
        ~inputs:[ Arg_scalar (Result_value (Uuid parent_uuid)) ]
    with
    | [ [ Result_value (Uuid u) ] ] -> u
    | [ [ Result_value (String u) ] ] -> u
    | [ [ Result_entity _ ] ] -> failwith "child uuid came back as entity"
    | _ -> failwith "child uuid not found"
  in
  (page_uuid, parent_uuid, child_uuid)

(* cljs normalize-op-block-ids: rewrite raw db/ids inside op args to block
   uuids / property idents before calling apply-ops!. *)
let block_id_to_uuid db (w : Wire.t) : Wire.t =
  match w with
  | Wire.Uuid _ -> w
  | Wire.Array [ Wire.Keyword "block/uuid"; (Wire.Uuid _ as u) ]
  | Wire.List [ Wire.Keyword "block/uuid"; (Wire.Uuid _ as u) ] ->
      u
  | Wire.Int id ->
      (match Datascript.entity db (Entity_id id) with
       | Some e ->
           (match Ldb.value e "block/uuid" with
            | Some (Uuid u) -> Wire.Uuid u
            | _ -> w)
       | None -> w)
  | _ -> w

let property_id_to_ident db (w : Wire.t) : Wire.t =
  match w with
  | Wire.Keyword _ -> w
  | Wire.Int id ->
      (match Datascript.entity db (Entity_id id) with
       | Some e ->
           (match Ldb.value e "db/ident" with
            | Some (Keyword k) -> Wire.Keyword k
            | _ -> w)
       | None -> w)
  | _ -> w

let coll_ids db (w : Wire.t) : Wire.t =
  match w with
  | Wire.Array xs | Wire.List xs ->
      Wire.Array (List.map (block_id_to_uuid db) xs)
  | _ -> w

let normalize_op_entry db (entry : Wire.t) : Wire.t =
  match Outliner_op.op_of_entry entry with
  | None -> entry
  | Some (op, args) ->
      let id = block_id_to_uuid db in
      let pid = property_id_to_ident db in
      let cids = coll_ids db in
      let args' =
        match op, args with
        | "save-block", [ block; opts ] ->
            let block' =
              match block with
              | Wire.Map kvs ->
                  let db_id = wire_get "db/id" kvs in
                  let uuid_v = wire_get "block/uuid" kvs in
                  (match db_id, uuid_v with
                   | Some (Wire.Uuid u), _ ->
                       let kvs' =
                         List.filter
                           (fun (k, _) -> k <> Wire.Keyword "db/id")
                           kvs
                       in
                       (match uuid_v with
                        | Some _ -> Wire.Map kvs'
                        | None ->
                            Wire.Map
                              (kvs'
                              @ [ (Wire.Keyword "block/uuid", Wire.Uuid u) ]))
                   | Some ((Wire.Int _ | Wire.Int64 _) as idv), None ->
                       Wire.Map
                         (kvs @ [ (Wire.Keyword "block/uuid", id idv) ])
                   | _ -> block)
              | _ -> block
            in
            [ block'; opts ]
        | "insert-blocks", [ a; b; c ] -> [ a; id b; c ]
        | "apply-template", [ a; b; c ] -> [ id a; id b; c ]
        | "delete-blocks", [ a; b ] -> [ cids a; b ]
        | "move-blocks", [ a; b; c ] -> [ cids a; id b; c ]
        | "move-blocks-up-down", [ a; b ] -> [ cids a; b ]
        | "indent-outdent-blocks", [ a; b; c ] -> [ cids a; b; c ]
        | "set-block-property", [ a; b; c ] -> [ id a; pid b; c ]
        | "remove-block-property", [ a; b ] -> [ id a; pid b ]
        | "delete-property-value", [ a; b; c ] -> [ id a; pid b; c ]
        | "create-property-text-block", [ a; b; c; d ] ->
            [ (match a with Wire.Nil -> a | _ -> id a); pid b; c; d ]
        | "batch-set-property", [ a; b; c; d ] -> [ cids a; pid b; c; d ]
        | "batch-remove-property", [ a; b ] -> [ cids a; pid b ]
        | "batch-delete-property-value", [ a; b; c ] -> [ cids a; pid b; c ]
        | "class-add-property", [ a; b ] -> [ id a; pid b ]
        | "class-remove-property", [ a; b ] -> [ id a; pid b ]
        | "upsert-property", [ a; b; c ] ->
            [ (match a with Wire.Nil -> a | _ -> pid a); b; c ]
        | "upsert-closed-value", [ a; b ] -> [ pid a; b ]
        | "delete-closed-value", [ a; b ] -> [ pid a; id b ]
        | "add-existing-values-to-closed-values", [ a; b ] -> [ pid a; b ]
        | _ -> args
      in
      Wire.Array [ Wire.Keyword op; Wire.Array args' ]

let normalize_ops db (ops : Wire.t) : Wire.t =
  match ops with
  | Wire.Array xs | Wire.List xs ->
      Wire.Array (List.map (normalize_op_entry db) xs)
  | _ -> ops

(* cljs apply-ops! *)
let apply_user_ops conn ops opts =
  Outliner_op.apply_ops conn ops (Cljs_map.assoc opts "gen-undo-ops?" (Wire.Bool true))

let apply_ops conn (ops : Wire.t) : Wire.t =
  let opts =
    edn_wire
      (Printf.sprintf
         "{:client-id \"test-client\" :local-tx? true :gen-undo-ops? true :db-sync/tx-id %s}"
         (uuid_lit (Uuid_gen.uuid ())))
  in
  apply_user_ops conn (normalize_ops (db_of conn) ops) opts

let apply_ops_edn conn ops_edn : Wire.t = apply_ops conn (edn_wire ops_edn)

(* cljs undo-all! / redo-all! *)
let undo_all () : Wire.t list =
  let rec loop acc =
    let r = Undo_redo.undo test_repo in
    if r = Undo_redo.empty_stack_result ~undo:true then acc else loop (r :: acc)
  in
  List.rev (loop [])

let redo_all () : Wire.t list =
  let rec loop acc =
    let r = Undo_redo.redo test_repo in
    if r = Undo_redo.empty_stack_result ~undo:false then acc else loop (r :: acc)
  in
  List.rev (loop [])

(* ---------- history data helpers ---------- *)

let db_transact_data (op : Undo_redo.undo_op) : (string * Wire.t) list option =
  (* Inspect the durable action referenced by the stack, as replay does. *)
  match op.action with
  | Undo_redo.Ui_state _ -> None
  | Undo_redo.Db_transact { tx_id; _ } ->
      Option.map (fun (entry : Sync_client_op.local_tx_entry) ->
          [ "db-sync/tx-id", Wire.Uuid tx_id
          ; "db-sync/forward-outliner-ops", Wire.Array entry.forward_outliner_ops
          ; "reverse", entry.reversed_tx ])
        (Sync_client_op.get_local_tx_entry test_repo tx_id)

let latest_history_data tbl repo : (string * Wire.t) list option =
  match Undo_redo.entries tbl repo with
  | op :: _ -> db_transact_data op
  | [] -> None

let latest_undo_history_data () =
  latest_history_data Undo_redo.undo_ops test_repo

let latest_redo_history_data () =
  latest_history_data Undo_redo.redo_ops test_repo

let data_get (k : string) (data : (string * Wire.t) list) : Wire.t option =
  List.assoc_opt k data

let data_uuid k data =
  match data_get k data with
  | Some (Wire.Uuid u) | Some (Wire.String u) -> Some u
  | _ -> None

(* cljs move-retract-entity-ops-to-front over a Wire array of tx ops *)
let move_retract_entity_ops_to_front (w : Wire.t) : Wire.t =
  let items = match w with Wire.Array xs | Wire.List xs -> xs | _ -> [] in
  let is_retract = function
    | Wire.Array [ Wire.Keyword "db/retractEntity"; _ ]
    | Wire.List [ Wire.Keyword "db/retractEntity"; _ ] ->
        true
    | _ -> false
  in
  Wire.Array
    (List.filter is_retract items
    @ List.filter (fun x -> not (is_retract x)) items)

let poison_history_tx_order tx_id =
  match Sync_client_op.get_local_tx_entry test_repo tx_id with
  | Some entry ->
      ignore
        (Sync_client_op.upsert_local_tx_entry test_repo ~tx_id ~pending:true
           ~failed:false ~outliner_op:entry.outliner_op
           ~undo_redo:entry.undo_redo
           ~forward_outliner_ops:entry.forward_outliner_ops
           ~inferred_outliner_ops:entry.inferred_outliner_ops
           ~normalized_tx_data:(move_retract_entity_ops_to_front entry.tx)
           ~reversed_tx_data:
             (move_retract_entity_ops_to_front entry.reversed_tx)
           ())
  | None -> ()

let wire_nth (w : Wire.t) (i : int) : Wire.t option =
  match w with
  | Wire.Array xs | Wire.List xs -> List.nth_opt xs i
  | _ -> None

let wire_get_in (w : Wire.t) (path : [ `K of string | `I of int ] list)
    : Wire.t option =
  List.fold_left
    (fun cur step ->
      match cur, step with
      | Some (Wire.Map kvs), `K k -> wire_get k kvs
      | Some w, `I i -> wire_nth w i
      | _ -> None)
    (Some w) path

(* cljs (get-in data [k i1 i2 attr]) where data is (string*Wire.t) list *)
let data_get_in (data : (string * Wire.t) list)
    (path : [ `K of string | `I of int ] list) : Wire.t option =
  match path with
  | `K k :: rest -> Option.bind (data_get k data) (fun v -> wire_get_in v rest)
  | _ -> None

let uuid_str_of_wire = function
  | Wire.Uuid u -> Some u
  | Wire.String u -> Some u
  | _ -> None

(* cljs property-value-titles — flatten entity attr value(s) to titles *)
let property_value_titles db (e : entity) (ident : string) : string list =
  let rec flatten (v : value) : string list =
    match v with
    | Ref id ->
        (match Datascript.entity db (Entity_id id) with
         | Some e' -> (
             match ent_title_of e' with Some t -> [ t ] | None -> [])
         | None -> [])
    | String s -> [ s ]
    | Set vs | Vector vs | List vs -> List.concat_map flatten vs
    | _ -> []
  in
  List.concat_map flatten (Ldb.values e ident)

(* cljs set? on an entity attr value — materializes as a collection when
   the attr is cardinality many *)
let attr_is_set (e : entity) (a : attr) : bool =
  match entity_attr e a with
  | Some (Many_values _) | Some (Many_entities _) -> true
  | _ -> false

(* shared template fixture: insert template root + children, then an empty
   target block on the page *)
let setup_template conn =
  let page_uuid, _p, _c = seed_page_parent_child () in
  let page_id =
    match ent_at_uuid (db_of conn) page_uuid with
    | Some e -> e.id
    | None -> failwith "page missing"
  in
  let template_root_uuid = Uuid_gen.uuid () in
  let template_a_uuid = Uuid_gen.uuid () in
  let template_b_uuid = Uuid_gen.uuid () in
  let empty_target_uuid = Uuid_gen.uuid () in
  ignore
    (apply_ops_edn conn
       (Printf.sprintf
          "[[:insert-blocks [[{:block/uuid %s :block/title \"template 1\" :block/tags #{:logseq.class/Template}} {:block/uuid %s :block/title \"a\" :block/parent [:block/uuid %s]} {:block/uuid %s :block/title \"b\" :block/parent [:block/uuid %s]}] %d {:sibling? false :keep-uuid? true}]]]"
          (uuid_lit template_root_uuid) (uuid_lit template_a_uuid)
          (uuid_lit template_root_uuid) (uuid_lit template_b_uuid)
          (uuid_lit template_a_uuid) page_id));
  ignore
    (apply_ops_edn conn
       (Printf.sprintf
          "[[:insert-blocks [[{:block/uuid %s :block/title \"\"}] %d {:sibling? false :keep-uuid? true}]]]"
          (uuid_lit empty_target_uuid) page_id));
  (template_root_uuid, template_a_uuid, template_b_uuid, empty_target_uuid)

(* cljs (rest (ldb/get-block-and-children @conn root-uuid {:include-property-block? true}))
   as wire maps — each entity's :block/uuid + :block/title + :block/parent +
   :block/order (the attrs insert-blocks needs). *)
let template_blocks_wire db root_uuid : Wire.t list =
  let ents =
    Ldb.get_block_and_children db ~include_property_block:true root_uuid
  in
  (match ents with [] -> [] | _ :: rest -> rest)
  |> List.map (fun (e : entity) ->
         let kvs =
           [ Some (Wire.Keyword "block/uuid", Wire.Uuid (ent_uuid_of e))
           ; (match ent_title_of e with
              | Some t -> Some (Wire.Keyword "block/title", Wire.String t)
              | None -> None)
           ; (match Ldb.ref_ent e "block/parent" with
              | Some p ->
                  Some
                    ( Wire.Keyword "block/parent"
                    , Wire.Array
                        [ Wire.Keyword "block/uuid"; Wire.Uuid (ent_uuid_of p) ] )
              | None -> None)
           ; (match Ldb.value e "block/order" with
              | Some (String o) ->
                  Some (Wire.Keyword "block/order", Wire.String o)
              | _ -> None)
           ]
         in
         Wire.Map (List.filter_map Fun.id kvs))

(* cljs (cons (assoc first :logseq.property/used-template (:db/id template-root)) rest) *)
let blocks_to_insert_wire db root_uuid : Wire.t =
  let template_root = Option.get (ent_at_uuid db root_uuid) in
  match template_blocks_wire db root_uuid with
  | [] -> Wire.Array []
  | Wire.Map kvs :: rest ->
      Wire.Array
        (Wire.Map
           (kvs
           @ [ ( Wire.Keyword "logseq.property/used-template"
               , Wire.Int template_root.id ) ])
        :: rest)
  | other :: rest -> Wire.Array (other :: rest)

let find_inserted_a_id db template_root_uuid : entity_id option =
  match
    Datascript.q_string db
      "[:find ?b . :in $ ?template-uuid :where \
       [?template :block/uuid ?template-uuid] \
       [?b :logseq.property/used-template ?template] [?b :block/title \"a\"]]"
      ~inputs:[ Arg_scalar (Result_value (Uuid template_root_uuid)) ]
  with
  | [ [ Result_entity id ] ] -> Some id
  | [ [ Result_value (Int64 id) ] ] -> Datascript.Util.int64_to_int id
  | _ -> None

(* cljs apply-ops! with explicit tx-meta via wire opts *)
let apply_ops_wire conn (ops : Wire.t) : Wire.t =
  apply_user_ops conn
    (normalize_ops (db_of conn) ops)
    (edn_wire
       (Printf.sprintf
          "{:client-id \"test-client\" :local-tx? true :gen-undo-ops? true :db-sync/tx-id %s}"
          (uuid_lit (Uuid_gen.uuid ()))))

(* insert-blocks op with blocks-to-insert wire list (template tests) *)
let insert_template_blocks conn blocks_wire target_id ~insert_template () =
  let opts =
    if insert_template then
      edn_wire "{:sibling? true :replace-empty-target? true :insert-template? true}"
    else edn_wire "{:sibling? true :replace-empty-target? true}"
  in
  apply_ops_wire conn
    (Wire.Array
       [ Wire.Array
           [ Wire.Keyword "insert-blocks"
           ; Wire.Array [ blocks_wire; Wire.Int target_id; opts ] ] ])

(* apply-template op with template-blocks wire list *)
let apply_template_op conn ~template_root_id ~empty_target_id ~blocks_wire () =
  let opts =
    match edn_wire "{:sibling? true :replace-empty-target? true}" with
    | Wire.Map kvs ->
        Wire.Map (kvs @ [ (Wire.Keyword "template-blocks", blocks_wire) ])
    | w -> w
  in
  apply_ops_wire conn
    (Wire.Array
       [ Wire.Array
           [ Wire.Keyword "apply-template"
           ; Wire.Array
               [ Wire.Int template_root_id; Wire.Int empty_target_id; opts ] ] ])

(* ---------- tests ---------- *)

let test_indent_undo_survives_pending_replay () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let page, parent, child = seed_page_parent_child () in
      let indent value = ignore (apply_ops_edn conn (Printf.sprintf
        "[[:indent-outdent-blocks [[%s] %b {}]]]" (uuid_lit child) value)) in
      let parent_uuid () =
        Option.bind (ent_at_uuid (db_of conn) child) (fun block ->
          Option.map ent_uuid_of (Ldb.ref_ent block "block/parent")) in
      indent false;
      check "outdented child starts at page level" (parent_uuid () = Some page);
      let base = db_of conn in
      Undo_redo.clear_history test_repo;
      indent true;
      check "indent moves the child under its previous sibling" (parent_uuid () = Some parent);
      ignore (Undo_redo.undo test_repo);
      check "undo restores the page parent" (parent_uuid () = Some page);
      let projection = conn_from_db base in
      Sync_replay.replay_pending_txs test_repo projection;
      let projected_parent = Option.bind (ent_at_uuid (db_of projection) child) (fun block ->
        Option.map ent_uuid_of (Ldb.ref_ent block "block/parent")) in
      check "a fresh replay projection preserves the undone parent" (projected_parent = Some page);
      ignore (Undo_redo.redo test_repo);
      check "redo indents exactly once" (parent_uuid () = Some parent))

let test_worker_ui_state_roundtrip () =
  with_worker_conns (fun () ->
      let ui_state_str =
        Transit_codec.to_string
          (Wire.Map
             [ Wire.Keyword "old-state", Wire.Map []
             ; Wire.Keyword "new-state"
             , Wire.Map [ Wire.Keyword "route-data", Wire.Map [ Wire.Keyword "to", Wire.Keyword "page" ] ] ])
      in
      Undo_redo.record_ui_state test_repo (Wire.String ui_state_str);
      let undo_result = Undo_redo.undo test_repo in
      (match undo_result with
       | Wire.Map kvs ->
           check "ui-state-str"
             (wire_get "ui-state-str" kvs = Some (Wire.String ui_state_str));
           check "undo?" (wire_get "undo?" kvs = Some (Wire.Bool true))
       | _ -> Alcotest.fail "undo result not a map");
      let redo_result = Undo_redo.redo test_repo in
      match redo_result with
      | Wire.Map kvs ->
          check "ui-state-str"
            (wire_get "ui-state-str" kvs = Some (Wire.String ui_state_str));
          check "redo undo?" (wire_get "undo?" kvs = Some (Wire.Bool false))
      | _ -> Alcotest.fail "redo result not a map")

let navigation_ui_state ?(workspace = 0) source target =
  let route_state name =
    Wire.Map
      [ Wire.Keyword "route-data"
      , Wire.Map
          [ Wire.Keyword "to", Wire.Keyword "page"
          ; Wire.Keyword "path-params"
          , Wire.Map [ Wire.Keyword "name", Wire.String name ]
          ; Wire.Keyword "query-params", Wire.Nil ]
      ; Wire.Keyword "ui/sidebar-open?", Wire.Bool false
      ; Wire.Keyword "sidebar/blocks", Wire.Array []
      ; Wire.Keyword "ui/sidebar-collapsed-blocks", Wire.Map [] ]
  in
  Wire.String
    (Transit_codec.to_string
       (Wire.Map
          [ Wire.Keyword "old-state", route_state source
          ; Wire.Keyword "new-state", route_state target
          ; Wire.Keyword "workspace-id", Wire.Int workspace ]))

let test_navigation_after_data_action_undoes_together () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _, _, child_uuid = seed_page_parent_child () in
      save_block_title conn child_uuid "moved value";
      let navigation = navigation_ui_state "source-journal" "MoveTarget" in
      Undo_redo.record_ui_state test_repo navigation;
      check "route navigation attaches to the preceding data action"
        (List.length (Undo_redo.entries Undo_redo.undo_ops test_repo) = 1);
      let undo_result = Undo_redo.undo test_repo in
      (match undo_result with
       | Wire.Map kvs ->
           check "one undo applies the data inverse"
             (ent_title_of (Option.get (ent_at_uuid (db_of conn) child_uuid)) = Some "child");
           check "the same undo carries the source route"
             (wire_get "ui-state-str" kvs = Some navigation)
       | _ -> Alcotest.fail "undo result not a map");
      let redo_result = Undo_redo.redo test_repo in
      match redo_result with
      | Wire.Map kvs ->
          check "one redo reapplies the data action"
            (ent_title_of (Option.get (ent_at_uuid (db_of conn) child_uuid)) = Some "moved value");
          check "the same redo carries the target route"
            (wire_get "ui-state-str" kvs = Some navigation)
      | _ -> Alcotest.fail "redo result not a map")

let test_cross_workspace_navigation_stays_separate () =
  Undo_redo.clear_history test_repo;
  Fun.protect
    ~finally:(fun () -> Undo_redo.clear_history test_repo)
    (fun () ->
      Undo_redo.record_transaction test_repo (Uuid_gen.uuid ()) (local_tx_meta ());
      let inbox_to_projects = navigation_ui_state ~workspace:1 "Inbox" "Projects" in
      let notes_to_archive = navigation_ui_state ~workspace:2 "Notes" "Archive" in
      Undo_redo.record_ui_state test_repo inbox_to_projects;
      Undo_redo.record_ui_state test_repo notes_to_archive;
      match Undo_redo.entries Undo_redo.undo_ops test_repo with
      | [ { Undo_redo.action = Undo_redo.Ui_state separate; _ }
        ; { Undo_redo.action = Undo_redo.Db_transact _
          ; Undo_redo.ui_state = Some attached
          ; _ } ] ->
          check "a later visit from another workspace remains a separate entry"
            (separate = notes_to_archive);
          check "the data action keeps only its own workspace's route"
            (attached = inbox_to_projects)
      | _ -> Alcotest.fail "cross-workspace navigation was merged into one history entry")

let test_undo_redo_selection_editor_info_roundtrip () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let _page_uuid, _parent_uuid, child_uuid = seed_page_parent_child () in
      let selection_info =
        edn_wire
          (Printf.sprintf
             "{:selected-block-uuids [%s] :selection-direction :down}"
             (uuid_lit child_uuid))
      in
      ignore
        (transact_conn_string conn
           ~tx_meta:
             (local_tx_meta
                ~extra:
                  [ ("outliner-op", Keyword "save-block")
                  ; ( "undo-redo/editor-info"
                    , Ds_wire.value_of_transit selection_info )
                  ; ( "outliner-ops"
                    , edn_value
                        (Printf.sprintf
                           "[[:save-block [{:block/uuid %s :block/title \"selection-history\"} {}]]]"
                           (uuid_lit child_uuid)) )
                  ]
                ())
           (Printf.sprintf
              "[[:db/add [:block/uuid %s] :block/title \"selection-history\"]]"
              (uuid_lit child_uuid)));
      let undo_result = Undo_redo.undo test_repo in
      (match undo_result with
       | Wire.Map kvs ->
           check "editor-cursors"
             (wire_get "editor-cursors" kvs
             = Some (Wire.List [ selection_info ]));
           check "block-content absent" (wire_get "block-content" kvs = None)
       | _ -> Alcotest.fail "undo result not a map");
      let redo_result = Undo_redo.redo test_repo in
      match redo_result with
      | Wire.Map kvs ->
          check "redo editor-cursors"
            (wire_get "editor-cursors" kvs
            = Some (Wire.List [ selection_info ]));
          check "redo block-content absent" (wire_get "block-content" kvs = None)
      | _ -> Alcotest.fail "redo result not a map")

let test_editor_cursor_pair_roundtrip () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let _, _, uuid = seed_page_parent_child () in
      let info pos = edn_wire
          (Printf.sprintf "{:block-uuid %s :caret %d}" (uuid_lit uuid) pos) in
      let before, after = info 2, info 3 in
      ignore (transact_conn_string conn
          ~tx_meta:(local_tx_meta ~extra:
            [ "outliner-op", Keyword "save-block"
            ; "undo-redo/editor-info", Ds_wire.value_of_transit before
            ; "undo-redo/editor-info-after", Ds_wire.value_of_transit after
            ; "outliner-ops", edn_value (Printf.sprintf
                "[[:save-block [{:block/uuid %s :block/title \"cursor-pair\"} {}]]]"
                (uuid_lit uuid)) ] ())
          (Printf.sprintf "[[:db/add [:block/uuid %s] :block/title \"cursor-pair\"]]" (uuid_lit uuid)));
      let undo_result = Undo_redo.undo test_repo in
      let redo_result = Undo_redo.redo test_repo in
      List.iter (fun result ->
          match result with
          | Wire.Map kvs -> check "atomic cursor pair survives replay"
              (wire_get "editor-cursors" kvs = Some (Wire.List [ before; after ]))
          | _ -> Alcotest.fail "history result not a map")
        [ undo_result; redo_result ])

let test_paste_cursor_resolves_inserted_uuid () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let _, _, uuid = seed_page_parent_child () in
      let before = edn_wire (Printf.sprintf
          "{:block-uuid %s :caret 2 :scope \"main\"}" (uuid_lit uuid)) in
      let after = edn_wire
          "{:block-uuid :last-inserted-block :caret :end :scope \"main\"}" in
      let ops = edn_wire (Printf.sprintf
          "[[:insert-blocks [[{:block/uuid %s :block/title \"pasted\"}] %s {:sibling? true :keep-uuid? true}]]]"
          (uuid_lit (Uuid_gen.uuid ())) (uuid_lit uuid)) in
      let opts = Cljs_map.assoc
          (Cljs_map.assoc (edn_wire "{:outliner-op :paste}")
             "undo-redo/editor-info" before)
          "undo-redo/editor-info-after" after in
      let result = apply_user_ops conn (normalize_ops (db_of conn) ops) opts in
      let inserted = match Cljs_map.get result "blocks" with
        | Some (Wire.Array [block]) | Some (Wire.List [block]) ->
            Option.get (Cljs_map.get block "block/uuid")
        | _ -> Alcotest.fail "inserted block missing" in
      let expected = Cljs_map.assoc after "block-uuid" inserted in
      let result = Undo_redo.undo test_repo in
      match result with
      | Wire.Map kvs -> check "paste history resolves the actual inserted UUID"
          (wire_get "editor-cursors" kvs = Some (Wire.List [before; expected]))
      | _ -> Alcotest.fail "history result not a map")

(* Intentional master non-ports:
   undo-missing-history-action-row-replays-from-inline-ops-test and
   undo-row-missing-and-poisoned-tx-data-does-not-clear-history-test.
   Master falls back to inline forward/inverse ops when the durable
   client-op row is missing. LUI deliberately treats that durable row as
   authoritative and returns :history-conflict instead, because LUI's
   design does not replay reverse client ops/inline history. The strict
   missing-row and invalid-stored-step tests below pin that design; do not
   "fix" them by copying master's fallback semantics. *)
let test_undo_missing_history_action_row_stops_before_older_action () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let client_ops_db = client_ops_conn () in
      let _p, _par, child_uuid = seed_page_parent_child () in
      let tx_id_1 = Uuid_gen.uuid () in
      let tx_id_2 = Uuid_gen.uuid () in
      save_block_title ~tx_id:tx_id_1 conn child_uuid "v1";
      save_block_title ~tx_id:tx_id_2 conn child_uuid "v2";
      check "title v2"
        (match ent_at_uuid (db_of conn) child_uuid with
         | Some e -> ent_title_of e = Some "v2"
         | None -> false);
      check "two undo ops"
        (List.length (Undo_redo.entries Undo_redo.undo_ops test_repo) = 2);
      (match latest_undo_history_data () with
       | Some data ->
           check "forward ops seq"
             (match data_get "db-sync/forward-outliner-ops" data with
              | Some (Wire.Array xs) | Some (Wire.List xs) -> xs <> []
              | _ -> false);
           check "reverse facts"
             (match data_get "reverse" data with
              | Some (Wire.Array xs) | Some (Wire.List xs) -> xs <> []
              | _ -> false)
       | None -> Alcotest.fail "no undo history data");
      delete_client_op_tx_row client_ops_db tx_id_2;
      let undo_result = Undo_redo.undo test_repo in
      check "missing durable record blocks inline replay"
        (Wire.get "reason" undo_result = Some (Wire.Keyword "history-conflict"));
      check "title stays at v2"
        (ent_title_of (Option.get (ent_at_uuid (db_of conn) child_uuid)) = Some "v2");
      check "one undo op left" (List.length (Undo_redo.entries Undo_redo.undo_ops test_repo) = 1);
      check "no phantom redo" (Undo_redo.entries Undo_redo.redo_ops test_repo = []))

let test_invalid_stored_step ~undo () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _, _, child = seed_page_parent_child () in
      save_block_title conn child "v1";
      save_block_title conn child "v2";
      if not undo then ignore (Undo_redo.undo test_repo);
      let pending = if undo then latest_undo_history_data () else latest_redo_history_data () in
      let id = Option.get (Option.bind pending (data_uuid "db-sync/tx-id")) in
      let row = Option.get (Sync_client_op.get_local_tx_entry test_repo id) in
      let bad_step = edn_wire (Printf.sprintf
          "[:db/add [:block/uuid %s] :block/title \"missing\"]" (uuid_lit (Uuid_gen.uuid ()))) in
      ignore (Sync_client_op.upsert_local_tx_entry test_repo ~tx_id:id
          ~outliner_op:row.outliner_op ~undo_redo:row.undo_redo
          ~forward_outliner_ops:row.forward_outliner_ops
          ~inferred_outliner_ops:false ~normalized_tx_data:row.tx
          ~reversed_tx_data:(Wire.Array (Wire.as_seq row.reversed_tx @ [bad_step])) ());
      let result = if undo then Undo_redo.undo test_repo else Undo_redo.redo test_repo in
      check "invalid step refused"
        (Wire.get "reason" result = Some (Wire.Keyword "history-conflict"));
      check "older undo survives" (List.length (Undo_redo.entries Undo_redo.undo_ops test_repo) = 1);
      check "no phantom redo" (Undo_redo.entries Undo_redo.redo_ops test_repo = []);
      check "no partial edit"
        (Option.bind (ent_at_uuid (db_of conn) child) ent_title_of = Some (if undo then "v2" else "v1")))

let test_missing_redo_row_cannot_fall_back_to_inline_data () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let _p, _par, child_uuid = seed_page_parent_child () in
      save_block_title conn child_uuid "new-title";
      ignore (Undo_redo.undo test_repo);
      let id = Option.get (Option.bind (latest_redo_history_data ()) (data_uuid "db-sync/tx-id")) in
      delete_client_op_tx_row (client_ops_conn ()) id;
      let before = db_of conn in
      check "missing redo refused"
        (Wire.get "reason" (Undo_redo.redo test_repo) = Some (Wire.Keyword "history-conflict"));
      check "graph untouched" (db_of conn == before);
      check "no phantom undo" (Undo_redo.entries Undo_redo.undo_ops test_repo = []))

let test_undo_redo_rebinds_stack_to_latest_history_tx_id () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let client_ops_db = client_ops_conn () in
      let _p, _par, child_uuid = seed_page_parent_child () in
      save_block_title conn child_uuid "v1";
      let source_tx_id =
        Option.bind (latest_undo_history_data ()) (data_uuid "db-sync/tx-id")
      in
      check "source tx-id is uuid" (source_tx_id <> None);
      check "undo applies"
        (Undo_redo.undo test_repo
        <> Undo_redo.empty_stack_result ~undo:true);
      let redo_tx_id =
        Option.bind (latest_redo_history_data ()) (data_uuid "db-sync/tx-id")
      in
      check "redo tx-id is uuid" (redo_tx_id <> None);
      check "redo uses the committed undo transaction" (redo_tx_id <> source_tx_id);
      check "redo applies"
        (Undo_redo.redo test_repo
        <> Undo_redo.empty_stack_result ~undo:false);
      let undo_tx_id =
        Option.bind (latest_undo_history_data ()) (data_uuid "db-sync/tx-id")
      in
      check "undo tx-id is uuid" (undo_tx_id <> None);
      check "undo tx-id <> source tx-id" (undo_tx_id <> source_tx_id);
      match undo_tx_id with
      | Some id ->
          check "client-op tx row exists" (client_op_tx_row_exists client_ops_db id)
      | None -> Alcotest.fail "no undo tx id")

let test_undo_records_only_local_txs () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let _p, _par, child_uuid = seed_page_parent_child () in
      save_block_title conn child_uuid "local-update";
      check "one undo op recorded"
        (List.length (Undo_redo.entries Undo_redo.undo_ops test_repo) = 1);
      Undo_redo.clear_history test_repo;
      let _p, _par, child_uuid = seed_page_parent_child () in
      ignore
        (transact_conn_string conn
           ~tx_meta:
             [ ("outliner-op", Keyword "save-block"); ("local-tx?", Bool false) ]
           (Printf.sprintf
              "[[:db/add [:block/uuid %s] :block/title \"remote-update\"]]"
              (uuid_lit child_uuid)));
      check "no undo op for remote tx"
        (Undo_redo.entries Undo_redo.undo_ops test_repo = []))

let latest_undo_op () =
  match Undo_redo.entries Undo_redo.undo_ops test_repo with
  | op :: _ -> Some op
  | [] -> None

let test_undo_history_records_semantic_action_metadata () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let _p, _par, child_uuid = seed_page_parent_child () in
      ignore
        (transact_conn_string conn
           ~tx_meta:
             (local_tx_meta
                ~extra:
                  [ ("client-id", String "test-client")
                  ; ("outliner-op", Keyword "save-block")
                  ; ( "outliner-ops"
                    , edn_value
                        (Printf.sprintf
                           "[[:save-block [{:block/uuid %s :block/title \"semantic-save\"} {}]]]"
                           (uuid_lit child_uuid)) )
                  ]
                ())
           (Printf.sprintf
              "[[:db/add [:block/uuid %s] :block/title \"semantic-save\"]]"
              (uuid_lit child_uuid)));
      match Option.bind (latest_undo_op ()) db_transact_data with
      | None -> Alcotest.fail "no undo op"
      | Some data ->
          check "tx-id is uuid" (data_uuid "db-sync/tx-id" data <> None);
          check "forward first op is save-block"
            (match
               data_get_in data
                 [ `K "db-sync/forward-outliner-ops"; `I 0; `I 0 ]
             with
             | Some (Wire.Keyword "save-block") -> true
             | _ -> false);
          check "forward block uuid"
            (Option.bind
                (data_get_in data
                   [ `K "db-sync/forward-outliner-ops"; `I 0; `I 1; `I 0
                   ; `K "block/uuid" ])
                uuid_str_of_wire = Some child_uuid);
          ignore (Undo_redo.undo test_repo);
          check "committed title restored"
            (Option.bind (ent_at_uuid (db_of conn) child_uuid) ent_title_of = Some "child"))

let test_undo_history_allows_non_semantic_outliner_op () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let _p, _par, child_uuid = seed_page_parent_child () in
      ignore
        (transact_conn_string conn
           ~tx_meta:
             (local_tx_meta
                ~extra:
                  [ ("client-id", String "test-client")
                  ; ("outliner-op", Keyword "restore-recycled") ]
                ())
           (Printf.sprintf
              "[[:db/add [:block/uuid %s] :block/title \"restored child\"]]"
              (uuid_lit child_uuid)));
      match Option.bind (latest_undo_op ()) db_transact_data with
      | None -> Alcotest.fail "no undo op"
      | Some data ->
          check "no upload command" (data_get "db-sync/forward-outliner-ops" data = Some (Wire.Array []));
          ignore (Undo_redo.undo test_repo);
          check "title restored without commands"
            (Option.bind (ent_at_uuid (db_of conn) child_uuid) ent_title_of = Some "child"))

let test_view_creation_preserves_user_history () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let page_uuid, _, child_uuid = seed_page_parent_child () in
      let title uuid = Option.bind (ent_at_uuid (db_of conn) uuid) ent_title_of in
      let original = title child_uuid in
      Undo_redo.clear_history test_repo;
      save_block_title conn child_uuid "edited child";
      ignore (Undo_redo.undo test_repo);
      check "user edit is undone" (title child_uuid = original);
      let undo_before = Undo_redo.entries Undo_redo.undo_ops test_repo
      and redo_before = Undo_redo.entries Undo_redo.redo_ops test_repo in
      check "undone edit is available for redo" (List.length redo_before = 1);
      let view_uuid = Uuid_gen.uuid () in
      let create_view () =
        ignore (apply_user_ops conn
          (edn_wire (Printf.sprintf
            "[[:insert-blocks [[{:block/uuid %s :block/title \"Linked references\" :logseq.property/view-for [:block/uuid %s] :logseq.property.view/feature-type :linked-references :logseq.property.view/type [:db/ident :logseq.property.view/type.list] :logseq.property.view/group-by-property [:db/ident :block/page]}] %s {:sibling? false :keep-uuid? true :outliner-op :create-view}]]]"
            (uuid_lit view_uuid) (uuid_lit page_uuid) (uuid_lit page_uuid)))
          (edn_wire "{:client-id \"test-client\" :source-outliner-op :create-view}"));
        check "reference view is persisted" (title view_uuid = Some "Linked references");
        check "view creation adds no undo entry"
          (Undo_redo.entries Undo_redo.undo_ops test_repo = undo_before);
        check "view creation preserves pending redo"
          (Undo_redo.entries Undo_redo.redo_ops test_repo = redo_before)
      in
      create_view ();
      ignore (transact_conn_string conn (Printf.sprintf
        "[[:db.fn/retractEntity [:block/uuid %s]]]" (uuid_lit view_uuid)));
      create_view ();
      ignore (Undo_redo.redo test_repo);
      check "user redo survives reference view recreation"
        (title child_uuid = Some "edited child");
      ignore (Undo_redo.undo test_repo);
      check "next undo reverts the user edit, not the reference view"
        (title child_uuid = original && title view_uuid = Some "Linked references"))

let test_undo_history_canonicalizes_insert_block_uuids () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let page_uuid, _p, _c = seed_page_parent_child () in
      let page_id =
        match ent_at_uuid (db_of conn) page_uuid with
        | Some e -> e.id
        | None -> failwith "page entity missing"
      in
      let requested_uuid = Uuid_gen.uuid () in
      ignore
        (transact_conn_string conn
           ~tx_meta:
             (local_tx_meta
                ~extra:
                  [ ("client-id", String "test-client")
                  ; ("outliner-op", Keyword "insert-blocks")
                  ; ( "outliner-ops"
                    , edn_value
                        (Printf.sprintf
                           "[[:insert-blocks [[{:block/title \"semantic insert\" :block/uuid %s}] %d {:sibling? false}]]]"
                           (uuid_lit requested_uuid) page_id) )
                  ]
                ())
           (Printf.sprintf
              "[{:block/uuid %s :block/title \"semantic insert\" \
                :block/page [:block/uuid %s] :block/parent [:block/uuid %s]}]"
              (uuid_lit requested_uuid) (uuid_lit page_uuid)
              (uuid_lit page_uuid)));
      let db = db_of conn in
      let inserted_id =
        match
          Datascript.q_string db
            "[:find ?e . :in $ ?title :where [?e :block/title ?title]]"
            ~inputs:[ Arg_scalar (Result_value (String "semantic insert")) ]
        with
        | [ [ Result_entity id ] ] -> id
        | [ [ Result_value (Int64 id) ] ] -> Datascript.Util.int64_to_int_exn "entity id" id
        | _ -> failwith "inserted not found"
      in
      let inserted_uuid =
        match Datascript.entity db (Entity_id inserted_id) with
        | Some e -> ent_uuid_of e
        | None -> ""
      in
      match Option.bind (latest_undo_op ()) db_transact_data with
      | None -> Alcotest.fail "no undo op"
      | Some data ->
          check "forward inserted uuid"
            (Option.bind
                (data_get_in data
                   [ `K "db-sync/forward-outliner-ops"; `I 0; `I 1; `I 0; `I 0
                   ; `K "block/uuid" ])
                uuid_str_of_wire = Some inserted_uuid);
          ignore (Undo_redo.undo test_repo);
          check "insert undone" (ent_at_uuid (db_of conn) inserted_uuid = None))

let test_undo_works_for_local_graph () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let _p, _par, child_uuid = seed_page_parent_child () in
      save_block_title conn child_uuid "local-1";
      let undo_result = Undo_redo.undo test_repo in
      check "undo result is map"
        (match undo_result with Wire.Map _ -> true | _ -> false);
      check "title back to child"
        (match ent_at_uuid (db_of conn) child_uuid with
         | Some e -> ent_title_of e = Some "child"
         | None -> false);
      let redo_result = Undo_redo.redo test_repo in
      check "redo result is map"
        (match redo_result with Wire.Map _ -> true | _ -> false);
      check "title local-1"
        (match ent_at_uuid (db_of conn) child_uuid with
         | Some e -> ent_title_of e = Some "local-1"
         | None -> false))

let test_undo_cycle_todo_removes_task_class () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let block_uuid =
        match Db_test_util.find_block_by_content (db_of conn) "task" with
        | Some e -> ent_uuid_of e
        | None -> failwith "task not found"
      in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf
              "[[:set-block-property [%s :logseq.property/status :logseq.property/status.todo]]]"
              (uuid_lit block_uuid)));
      let db = db_of conn in
      let block_after_set = Option.get (ent_at_uuid db block_uuid) in
      check "status ident todo"
        (match Ldb.ref_ent block_after_set "logseq.property/status" with
         | Some s -> ent_ident s = Some "logseq.property/status.todo"
         | None -> false);
      check "has Task tag"
        (List.exists
           (fun t -> ent_ident t = Some "logseq.class/Task")
           (Ldb.ref_ents block_after_set "block/tags"));
      check "undo map"
        (match Undo_redo.undo test_repo with Wire.Map _ -> true | _ -> false);
      let db = db_of conn in
      let block_after_undo = Option.get (ent_at_uuid db block_uuid) in
      check "status removed"
        (Ldb.value block_after_undo "logseq.property/status" = None);
      check "Task tag removed"
        (not
           (List.exists
              (fun t -> ent_ident t = Some "logseq.class/Task")
              (Ldb.ref_ents block_after_undo "block/tags"))))

let test_undo_delete_page_restores_page_out_of_recycle () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let page_uuid, _p, _c = seed_page_parent_child () in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:delete-page [%s {}]]]" (uuid_lit page_uuid)));
      let deleted_page = Option.get (ent_at_uuid (db_of conn) page_uuid) in
      check "page recycled" (Ldb.recycled deleted_page);
      let undo_result = Undo_redo.undo test_repo in
      let restored_page = Option.get (ent_at_uuid (db_of conn) page_uuid) in
      check "undo result map"
        (match undo_result with Wire.Map _ -> true | _ -> false);
      check "page not recycled" (not (Ldb.recycled restored_page));
      check "no parent" (Ldb.value restored_page "block/parent" = None);
      check "no deleted-at"
        (Ldb.value restored_page "logseq.property/deleted-at" = None);
      check "no original-parent"
        (Ldb.value restored_page "logseq.property.recycle/original-parent"
        = None);
      check "no original-page"
        (Ldb.value restored_page "logseq.property.recycle/original-page"
        = None);
      check "no original-order"
        (Ldb.value restored_page "logseq.property.recycle/original-order"
        = None))

let test_undo_redo_delete_comment () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let page_uuid, _, _ = seed_page_parent_child () in
      let user_uuid = Uuid_gen.uuid () in
      let comments_uuid = Uuid_gen.uuid () in
      let first = Uuid_gen.uuid () and second = Uuid_gen.uuid () in
      let now = Time.epoch_ms_to_int64 (Time.now ()) in
      let reply uuid title order =
        Printf.sprintf
          "{:block/uuid %s :block/title %S :block/order %S :block/page [:block/uuid %s] \
            :block/parent [:block/uuid %s] :block/tags :logseq.class/Comment \
            :logseq.property/created-by-ref [:block/uuid %s] :block/created-at %Ld :block/updated-at %Ld}"
          (uuid_lit uuid) title order (uuid_lit page_uuid)
          (uuid_lit comments_uuid) (uuid_lit user_uuid) now now
      in
      ignore
        (transact_conn_string conn
           (Printf.sprintf
              "[{:block/uuid %s :block/title \"Alice\" :block/name \"alice\" :block/tags :logseq.class/Page \
                 :block/created-at %Ld :block/updated-at %Ld} \
                {:block/uuid %s :block/title \"Comments\" :block/page [:block/uuid %s] \
                 :block/parent [:block/uuid %s] :block/tags :logseq.class/Comments \
                 :block/created-at %Ld :block/updated-at %Ld} %s %s]"
              (uuid_lit user_uuid) now now (uuid_lit comments_uuid)
              (uuid_lit page_uuid) (uuid_lit page_uuid) now now
              (reply first "hello" "a1") (reply second "world" "a2")));
      let find uuid = ent_at_uuid (db_of conn) uuid in
      let check_replies label expected =
        let page = Option.get (find page_uuid) in
        check label
          (match Endpoint_comment.comments_area_child page with
           | Some area ->
               ent_uuid_of area = comments_uuid
               && List.map ent_uuid_of (Ldb.get_children area) = expected
           | None -> false)
      in
      let undo_deletion uuid =
        check "undo returns a result"
          (match Undo_redo.undo test_repo with Wire.Map _ -> true | _ -> false);
        let restored = Option.get (find uuid) in
        check "undo preserves the original author"
          (match Ldb.ref_ent restored "logseq.property/created-by-ref" with
           | Some author -> ent_uuid_of author = user_uuid && ent_title_of author = Some "Alice"
           | None -> false)
      in
      Undo_redo.clear_history test_repo;
      Endpoint_comment.delete_comment conn (Wire.Uuid first);
      check "first reply deleted" (find first = None);
      check_replies "only the second reply remains" [ second ];
      undo_deletion first;
      check_replies "undo restores reply order" [ first; second ];
      ignore (Undo_redo.redo test_repo);
      check_replies "redo leaves the sibling in place" [ second ];
      Endpoint_comment.delete_comment conn (Wire.Uuid second);
      check "deleting the last reply removes the thread"
        (find second = None && find comments_uuid = None);
      undo_deletion second;
      check_replies "undo restores the original thread and its last reply" [ second ];
      ignore (Undo_redo.redo test_repo);
      check "redo removes the thread and its last reply"
        (find second = None && find comments_uuid = None))

let test_undo_delete_page_restores_class_property_and_today_page () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let class_title = "undo class page movie" in
      let class_uuid =
        match
          apply_ops_edn conn
            (Printf.sprintf
               "[[:create-page [%s {:class? true :redirect? false :split-namespace? true :tags ()}]]]"
               (qstr class_title))
        with
        | Wire.Array [ _; Wire.Uuid u ] -> u
        | Wire.Array [ _; Wire.String u ] -> u
        | _ -> (
            match Db_test_util.find_page_by_title (db_of conn) class_title with
            | Some e -> ent_uuid_of e
            | None -> Alcotest.fail "create-page returned no uuid")
      in
      ignore
        (apply_ops_edn conn
           "[[:upsert-property [:user.property/undo-rating {:logseq.property/type :number} {:property-name \"undo-rating\"}]]]");
      let property_uuid =
        match entity_of_ident (db_of conn) "user.property/undo-rating" with
        | Some e -> ent_uuid_of e
        | None -> failwith "property page missing"
      in
      let today_day =
        Date_time_util.ms_to_journal_day (Time.epoch_ms_to_int64 (Time.now ()))
      in
      let today_title =
        let journal =
          Option.get (entity_of_ident (db_of conn) "logseq.class/Journal")
        in
        let fmt =
          Option.value
            (Ldb.string_value journal "logseq.property.journal/title-format")
            ~default:"MMM do, yyyy"
        in
        Date_time_util.int_to_journal_title today_day fmt
      in
      let today_page_uuid =
        match
          apply_ops_edn conn
            (Printf.sprintf
               "[[:create-page [%s {:today-journal? true :redirect? false :split-namespace? true :tags ()}]]]"
               (qstr today_title))
        with
        | Wire.Array [ _; Wire.Uuid u ] -> u
        | Wire.Array [ _; Wire.String u ] -> u
        | _ -> (
            match Db_test_util.find_page_by_title (db_of conn) today_title with
            | Some e -> ent_uuid_of e
            | None -> Alcotest.fail "today page create returned no uuid")
      in
      let today_page_id =
        match ent_at_uuid (db_of conn) today_page_uuid with
        | Some e -> e.id
        | None -> failwith "today page missing"
      in
      let today_child_uuid = Uuid_gen.uuid () in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf
              "[[:insert-blocks [[{:block/uuid %s :block/title \"today undo child\"}] %d {:sibling? false :keep-uuid? true}]]]"
              (uuid_lit today_child_uuid) today_page_id));
      let class_ident_before =
        Option.bind (ent_at_uuid (db_of conn) class_uuid) ent_ident
      in
      let property_ident_before =
        Option.bind (ent_at_uuid (db_of conn) property_uuid) ent_ident
      in
      Undo_redo.clear_history test_repo;
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:delete-page [%s {}]]]" (uuid_lit class_uuid)));
      check "class page deleted" (ent_at_uuid (db_of conn) class_uuid = None);
      check "undo class map"
        (match Undo_redo.undo test_repo with Wire.Map _ -> true | _ -> false);
      check "class ident restored"
        (Option.bind (ent_at_uuid (db_of conn) class_uuid) ent_ident
        = class_ident_before);
      Undo_redo.clear_history test_repo;
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:delete-page [%s {}]]]" (uuid_lit property_uuid)));
      check "property deleted"
        (entity_of_ident (db_of conn) "user.property/undo-rating" = None);
      check "undo property map"
        (match Undo_redo.undo test_repo with Wire.Map _ -> true | _ -> false);
      check "property ident restored"
        (Option.bind (ent_at_uuid (db_of conn) property_uuid) ent_ident
        = property_ident_before);
      Undo_redo.clear_history test_repo;
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:delete-page [%s {}]]]"
              (uuid_lit today_page_uuid)));
      check "today page still exists"
        (ent_at_uuid (db_of conn) today_page_uuid <> None);
      check "today child deleted"
        (ent_at_uuid (db_of conn) today_child_uuid = None);
      check "undo today map"
        (match Undo_redo.undo test_repo with Wire.Map _ -> true | _ -> false);
      check "today child restored"
        (ent_at_uuid (db_of conn) today_child_uuid <> None))

let test_redo_create_page_restores_recycled_page () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let page_title = "redo create page alpha" in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf
              "[[:create-page [%s {:redirect? false :split-namespace? true :tags ()}]]]"
              (qstr page_title)));
      (match Db_test_util.find_page_by_title (db_of conn) page_title with
       | Some e -> check "page not recycled" (not (Ldb.recycled e))
       | None -> Alcotest.fail "created page missing");
      check "undo all non-empty" (undo_all () <> []);
      (match Db_test_util.find_page_by_title (db_of conn) page_title with
       | Some e -> check "page recycled after undo" (Ldb.recycled e)
       | None -> Alcotest.fail "deleted page missing");
      check "redo all non-empty" (redo_all () <> []);
      match Db_test_util.find_page_by_title (db_of conn) page_title with
      | Some e -> check "page restored" (not (Ldb.recycled e))
      | None -> Alcotest.fail "page missing after redo")

let test_redo_template_insert_restores_valid_blocks () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let template_root_uuid, _a, _b, empty_target_uuid = setup_template conn in
      let db = db_of conn in
      let empty_target = Option.get (ent_at_uuid db empty_target_uuid) in
      let blocks_wire = blocks_to_insert_wire db template_root_uuid in
      ignore
        (insert_template_blocks conn blocks_wire empty_target.id
           ~insert_template:true ());
      check "undo all non-empty" (undo_all () <> []);
      check "redo all non-empty" (redo_all () <> []);
      let inserted_a_id = find_inserted_a_id (db_of conn) template_root_uuid in
      check "inserted a exists" (inserted_a_id <> None);
      match inserted_a_id with
      | Some id ->
          let inserted_a = Option.get (entity (db_of conn) (Entity_id id)) in
          check "used-template uuid"
            (match Ldb.ref_ent inserted_a "logseq.property/used-template" with
             | Some t -> ent_uuid_of t = template_root_uuid
             | None -> false)
      | None -> ())

let test_undo_history_canonicalizes_template_replace_empty_target () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let template_root_uuid, _a, _b, empty_target_uuid = setup_template conn in
      let db = db_of conn in
      let empty_target = Option.get (ent_at_uuid db empty_target_uuid) in
      let blocks_wire = blocks_to_insert_wire db template_root_uuid in
      ignore
        (insert_template_blocks conn blocks_wire empty_target.id
           ~insert_template:true ());
      match latest_undo_history_data () with
      | None -> Alcotest.fail "no undo history data"
      | Some data ->
          check "forward op is apply-template or insert-blocks"
            (match
               data_get_in data
                 [ `K "db-sync/forward-outliner-ops"; `I 0; `I 0 ]
             with
             | Some (Wire.Keyword k) ->
                 List.mem k [ "apply-template"; "insert-blocks" ]
             | _ -> false);
          ignore (Undo_redo.undo test_repo);
          check "empty target restored by UUID"
            (Option.bind (ent_at_uuid (db_of conn) empty_target_uuid) ent_title_of = Some ""))

let test_undo_history_replace_empty_target_insert_restores_empty_target () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let page_uuid, _p, _c = seed_page_parent_child () in
      let page_id =
        match ent_at_uuid (db_of conn) page_uuid with
        | Some e -> e.id
        | None -> failwith "page missing"
      in
      let empty_target_uuid = Uuid_gen.uuid () in
      let inserted_root_uuid = Uuid_gen.uuid () in
      let inserted_child_uuid = Uuid_gen.uuid () in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf
              "[[:insert-blocks [[{:block/uuid %s :block/title \"\"}] %d {:sibling? false :keep-uuid? true}]]]"
              (uuid_lit empty_target_uuid) page_id));
      let empty_target =
        Option.get (ent_at_uuid (db_of conn) empty_target_uuid)
      in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf
              "[[:insert-blocks [[{:block/uuid %s :block/title \"insert root\"} {:block/uuid %s :block/title \"insert child\" :block/parent [:block/uuid %s]}] %d {:sibling? true :replace-empty-target? true}]]]"
              (uuid_lit inserted_root_uuid) (uuid_lit inserted_child_uuid)
              (uuid_lit inserted_root_uuid) empty_target.id));
      match latest_undo_history_data () with
      | None -> Alcotest.fail "no undo history data"
      | Some data ->
          check "forward op is insert-blocks"
            (match
               data_get_in data
                 [ `K "db-sync/forward-outliner-ops"; `I 0; `I 0 ]
             with
             | Some (Wire.Keyword "insert-blocks") -> true
             | _ -> false);
          ignore (Undo_redo.undo test_repo);
          check "empty target restored by UUID"
            (Option.bind (ent_at_uuid (db_of conn) empty_target_uuid) ent_title_of = Some ""))

let test_apply_template_op_replays_via_undo_redo () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let template_root_uuid, _a, _b, empty_target_uuid = setup_template conn in
      let db = db_of conn in
      let template_root = Option.get (ent_at_uuid db template_root_uuid) in
      let empty_target = Option.get (ent_at_uuid db empty_target_uuid) in
      let blocks_wire = blocks_to_insert_wire db template_root_uuid in
      ignore
        (apply_template_op conn ~template_root_id:template_root.id
           ~empty_target_id:empty_target.id ~blocks_wire ());
      (match latest_undo_history_data () with
       | Some data ->
           check "forward op apply-template"
             (match
                data_get_in data
                  [ `K "db-sync/forward-outliner-ops"; `I 0; `I 0 ]
              with
              | Some (Wire.Keyword "apply-template") -> true
              | _ -> false)
       | None -> Alcotest.fail "no undo history data");
      check "undo all" (undo_all () <> []);
      check "redo all" (redo_all () <> []);
      let db = db_of conn in
      let inserted_a_id = find_inserted_a_id db template_root_uuid in
      check "inserted a" (inserted_a_id <> None);
      match inserted_a_id with
      | Some id ->
          let inserted_a = Option.get (entity db (Entity_id id)) in
          let inserted_b =
            Ldb.ref_ents inserted_a "block/_parent"
            |> List.find_opt (fun c -> ent_title_of c = Some "b")
          in
          check "inserted b" (inserted_b <> None)
      | None -> ())

let corrupt_upload_payloads () =
  Sqlite.exec (client_ops_conn ()) ~bind:[||]
    ~sql:"update client_ops set forward_outliner_ops = 'invalid transit', rebase_outliner_ops = 'invalid transit' where kind = 'tx'"

let test_apply_template_repeated_undo_redo_uses_latest_history_tx_id () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let template_root_uuid, _a, _b, empty_target_uuid = setup_template conn in
      Undo_redo.clear_history test_repo;
      let db = db_of conn in
      let template_root = Option.get (ent_at_uuid db template_root_uuid) in
      let empty_target = Option.get (ent_at_uuid db empty_target_uuid) in
      let blocks_wire = blocks_to_insert_wire db template_root_uuid in
      ignore
        (apply_template_op conn ~template_root_id:template_root.id
           ~empty_target_id:empty_target.id ~blocks_wire ());
      let inserted_uuid () =
        Option.bind (find_inserted_a_id (db_of conn) template_root_uuid)
          (fun id -> Option.map ent_uuid_of (entity (db_of conn) (Entity_id id))) in
      let original = Option.get (inserted_uuid ()) in
      corrupt_upload_payloads ();
      check "undo 1"
        (Undo_redo.undo test_repo
        <> Undo_redo.empty_stack_result ~undo:true);
      check "a gone"
        (find_inserted_a_id (db_of conn) template_root_uuid = None);
      corrupt_upload_payloads ();
      check "redo 1"
        (Undo_redo.redo test_repo
        <> Undo_redo.empty_stack_result ~undo:false);
      check "first redo preserves the copy UUID" (inserted_uuid () = Some original);
      corrupt_upload_payloads ();
      check "undo 2"
        (Undo_redo.undo test_repo
        <> Undo_redo.empty_stack_result ~undo:true);
      check "a gone again"
        (find_inserted_a_id (db_of conn) template_root_uuid = None);
      corrupt_upload_payloads ();
      check "redo 2"
        (Undo_redo.redo test_repo
        <> Undo_redo.empty_stack_result ~undo:false);
      check "second redo preserves the copy UUID" (inserted_uuid () = Some original);
      corrupt_upload_payloads ();
      check "undo 3"
        (Undo_redo.undo test_repo
        <> Undo_redo.empty_stack_result ~undo:true);
      check "a gone final"
        (find_inserted_a_id (db_of conn) template_root_uuid = None))

let test_undo_history_records_forward_ops_for_save_block () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let _p, _par, child_uuid = seed_page_parent_child () in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf
              "[[:save-block [{:block/uuid %s :block/title \"saved via apply-ops\"} {}]]]"
              (uuid_lit child_uuid)));
      match Option.bind (latest_undo_op ()) db_transact_data with
      | None -> Alcotest.fail "no undo op"
      | Some data ->
          check "forward op save-block"
            (match
               data_get_in data
                 [ `K "db-sync/forward-outliner-ops"; `I 0; `I 0 ]
             with
             | Some (Wire.Keyword "save-block") -> true
             | _ -> false);
          check "forward block uuid"
            (Option.bind
                (data_get_in data
                   [ `K "db-sync/forward-outliner-ops"; `I 0; `I 1; `I 0
                   ; `K "block/uuid" ])
                uuid_str_of_wire = Some child_uuid);
          check "forward block title"
            (data_get_in data
               [ `K "db-sync/forward-outliner-ops"; `I 0; `I 1; `I 0
               ; `K "block/title" ]
             = Some (Wire.String "saved via apply-ops"));
          check "block title applied"
            (match ent_at_uuid (db_of conn) child_uuid with
             | Some e -> ent_title_of e = Some "saved via apply-ops"
             | None -> false))

let test_plain_insert_input_commits_and_replays_one_batch () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let page_uuid, _, existing_uuid = seed_page_parent_child () in
      let inserted_uuid = Uuid_gen.uuid () in
      let title = "  exact plain title  " in
      let insert target =
        Printf.sprintf
          "[:logseq.outliner/insert-blocks-input [[{:block/uuid %s :block/title %s}] %s {:keep-uuid? true :bottom? true}]]"
          (uuid_lit inserted_uuid) (qstr title) (uuid_lit target)
      in
      let apply tx_id ops =
        apply_user_ops conn
          (edn_wire ("[" ^ String.concat " " ops ^ "]"))
          (edn_wire
             (Printf.sprintf "{:outliner-op :apply-outliner-ops :db-sync/tx-id %s}"
                (uuid_lit tx_id)))
      in
      let entity uuid = ent_at_uuid (db_of conn) uuid in
      let block_title uuid = Option.bind (entity uuid) ent_title_of in
      let original_title = block_title existing_uuid in
      check "fixture has an existing block title" (Option.is_some original_title);
      let reject_property =
        Printf.sprintf "[:batch-set-property [[%s] :user.property/missing-input-property 1 {}]]"
          (uuid_lit inserted_uuid)
      in
      List.iter
        (fun trailing_op ->
          let rejected_tx = Uuid_gen.uuid () in
          (try
             ignore (apply rejected_tx [ insert page_uuid; trailing_op ]);
             Alcotest.fail "invalid batch succeeded"
           with (Outliner_op.Invalid_outliner_op _ | Failure _ | Invalid_argument _) -> ());
          check "failed batch leaves no inserted block" (entity inserted_uuid = None);
          check "failed batch has no sync entry"
            (Sync_client_op.get_local_tx_entry test_repo rejected_tx = None);
          check "failed batch has no undo entry" (latest_undo_history_data () = None))
        [ insert (Uuid_gen.uuid ()); reject_property ];
      let committed_tx = Uuid_gen.uuid () in
      let save_neighbor =
        Printf.sprintf "[:save-block [{:block/uuid %s :block/title %s} {}]]"
          (uuid_lit existing_uuid) (qstr "neighbor edit")
      in
      ignore (apply committed_tx [ insert page_uuid; save_neighbor ]);
      check "insert keeps exact title and UUID" (block_title inserted_uuid = Some title);
      check "later op committed with the insert"
        (block_title existing_uuid = Some "neighbor edit");
      let history =
        match Sync_client_op.get_local_tx_entry test_repo committed_tx with
        | Some entry -> entry
        | None -> Alcotest.fail "missing persisted batch history"
      in
      let op_names ops = List.map (fun op -> wire_get_in op [ `I 0 ]) ops in
      check "persisted forward history uses canonical operations"
        (op_names history.forward_outliner_ops
        = [ Some (Wire.Keyword "insert-blocks"); Some (Wire.Keyword "save-block") ]);
      ignore (Undo_redo.undo test_repo);
      check "one undo removes the insert" (entity inserted_uuid = None);
      check "the same undo reverts the save" (block_title existing_uuid = original_title);
      check "there is no second undo for the batch" (latest_undo_history_data () = None);
      ignore (Undo_redo.redo test_repo);
      check "one redo restores the same block" (block_title inserted_uuid = Some title);
      check "the same redo restores the save" (block_title existing_uuid = Some "neighbor edit"))

let test_raw_input_preview_isolated () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let before = db_of conn in
      let uuid = Uuid_gen.uuid () in
      let ops =
        edn_wire (Printf.sprintf
          "[[:logseq.outliner/preview-ops [[[:logseq.outliner/insert-blocks-input [[{:block/uuid %s :block/title \"[[New/Child]] #PreviewTag\"}] [:block/name \"Missing target\"] {:keep-uuid? true}]]]]]]"
          (uuid_lit uuid))
      in
      let names result =
        Wire.get "would-create-pages" result
        |> Option.value ~default:Wire.Nil |> Wire.as_seq
        |> List.filter_map Wire.as_string |> List.sort String.compare
      in
      Alcotest.(check (list string)) "preview reports target and derived pages"
        [ "Missing target"; "New"; "New/Child"; "PreviewTag" ]
        (names (apply_user_ops conn ops (Wire.Map [])));
      Alcotest.(check (list string)) "empty capability probe"
        [] (names (apply_user_ops conn
          (edn_wire "[[:logseq.outliner/preview-ops [[]]]]") (Wire.Map [])));
      let temporary = uuid_lit (Uuid_gen.uuid ()) in
      let extra = uuid_lit (Uuid_gen.uuid ()) in
      let opts = edn_wire (Printf.sprintf
          "{:additional-tx [{:block/uuid %s :block/name \"temporary\" :block/title \"Temporary\"}
                            [:db/retractEntity [:block/uuid %s]]
                            {:block/uuid %s :block/name \"extra\" :block/title \"Extra\"}]}"
          temporary temporary extra) in
      Alcotest.(check (list string)) "preview lists only surviving new pages"
        [ "Extra"; "Missing target"; "New"; "New/Child"; "PreviewTag" ]
        (names (apply_user_ops conn ops opts));
      List.iter (fun request ->
          match apply_user_ops conn (edn_wire request) (Wire.Map []) with
          | exception Outliner_op.Invalid_outliner_op _ -> ()
          | _ -> Alcotest.fail ("accepted malformed raw input: " ^ request))
        [ "[[:logseq.outliner/preview-ops [nil]]]"
        ; "[[:logseq.outliner/preview-ops [[]] :ignored]]"
        ; "[[:logseq.outliner/save-block-input [{:block/title 1} {}]]]"
        ; "nil" ];
      check "preview does not replace the live graph" (db_of conn == before);
      check "preview adds no undo entry" (latest_undo_history_data () = None))

let test_raw_input_saves_canonical_content () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _, _, source = seed_page_parent_child () in
      let _, alpha = Outliner_page.create_bang conn "Alpha" () in
      let _, tag = Outliner_page.create_bang conn "sampletag"
          ~opts:(fun () -> Outliner_page.create (db_of conn) "sampletag" ~class_:true ()) () in
      let _, assigned = Outliner_page.create_bang conn "assignedtag"
          ~opts:(fun () -> Outliner_page.create (db_of conn) "assignedtag" ~class_:true ()) () in
      let assigned = Option.get assigned in
      let assigned_id = (Option.get (ent_at_uuid (db_of conn) assigned)).id in
      ignore (apply_user_ops conn
        (edn_wire (Printf.sprintf "[[:batch-set-property [[%s] :block/tags %d {}]]]"
          (uuid_lit source) assigned_id)) (Wire.Map []));
      Undo_redo.clear_history test_repo;
      let alpha = Option.get alpha and tag = Option.get tag in
      let tx_id = Uuid_gen.uuid () in
      let apply title options =
        apply_user_ops conn
          (edn_wire (Printf.sprintf
             "[[:logseq.outliner/save-block-input [{:block/uuid %s :block/title %s} {}]]]"
             (uuid_lit source) (qstr title)))
          options
      in
      let source_entity () = Option.get (ent_at_uuid (db_of conn) source) in
      let initial_title = ent_title_of (source_entity ()) in
      let tags block = Ldb.ref_ents block "block/tags" |> List.map ent_uuid_of |> List.sort String.compare in
      check "the block starts with its assigned tag" (tags (source_entity ()) = [ assigned ]);
      ignore (apply "## Heading [[Alpha]] #sampletag #assignedtag"
        (edn_wire (Printf.sprintf "{:db-sync/tx-id %s}" (uuid_lit tx_id))));
      let expected = Printf.sprintf "Heading [[%s]] #[[%s]] #[[%s]]" alpha tag assigned in
      let block = source_entity () in
      check "raw title is UUID-normalized" (ent_title_of block = Some expected);
      check "heading level is retained" (Ldb.int_value block "logseq.property/heading" = Some 2);
      let refs = Ldb.ref_ents block "block/refs" |> List.map ent_uuid_of in
      check "page and tag references use their existing IDs"
        (List.mem alpha refs && List.mem tag refs);
      check "inline and assigned tags are stored" (tags block = List.sort String.compare [ tag; assigned ]);
      let history = Option.get (Sync_client_op.get_local_tx_entry test_repo tx_id) in
      check "persisted save is canonical"
        (List.map (fun op -> wire_get_in op [ `I 0 ]) history.forward_outliner_ops
        = [ Some (Wire.Keyword "save-block") ]);
      ignore (Undo_redo.undo test_repo);
      check "undo restores the original block" (ent_title_of (source_entity ()) = initial_title);
      check "undo restores the original tag membership"
        (tags (source_entity ()) = [ assigned ]);
      check "undo restores the original heading state"
        (Ldb.int_value (source_entity ()) "logseq.property/heading" = None);
      check "undo keeps the previously existing reference target"
        (ent_at_uuid (db_of conn) alpha <> None);
      ignore (Undo_redo.redo test_repo);
      Alcotest.(check (option string)) "redo restores the same title"
        (Some expected) (ent_title_of (source_entity ())))

let test_undo_apply_outliner_ops_save_created_page_link () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _, parent, child = seed_page_parent_child () in
      let title uuid = Option.bind (ent_at_uuid (db_of conn) uuid) ent_title_of in
      let parent_before = Option.get (title parent) in
      let child_before = Option.get (title child) in
      let tx_id = Uuid_gen.uuid () in
      let save uuid title =
        Printf.sprintf
          "[:logseq.outliner/save-block-input [{:block/uuid %s :block/title %s} {}]]"
          (uuid_lit uuid) (qstr title)
      in
      ignore
        (apply_user_ops conn
           (edn_wire
              (Printf.sprintf "[%s %s]"
                 (save parent "parent links [[UndoDerivedPage]]")
                 (save child "child edit")))
           (edn_wire
              (Printf.sprintf
                 "{:outliner-op :apply-outliner-ops :db-sync/tx-id %s}"
                 (uuid_lit tx_id))));
      check "derived page was created"
        (Ldb.get_page (db_of conn) (String "UndoDerivedPage") <> None);
      ignore (Undo_redo.undo test_repo);
      check "undo restores the linked edit" (title parent = Some parent_before);
      check "undo restores the companion edit" (title child = Some child_before);
      check "undo removes the derived page"
        (Ldb.get_page (db_of conn) (String "UndoDerivedPage") = None))

let test_undo_inline_tag_removal_restores_tag () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _, _, source = seed_page_parent_child () in
      let save title relations =
        ignore (apply_user_ops conn
          (edn_wire (Printf.sprintf
             "[[:save-block [{:block/uuid %s :block/title %s %s} {}]]]"
             (uuid_lit source) (qstr title) relations)) (Wire.Map []))
      in
      let _, tag = Outliner_page.create_bang conn "AuditTag"
          ~opts:(fun () -> Outliner_page.create (db_of conn) "AuditTag" ~class_:true ()) () in
      let tag = Option.get tag in
      let block () = Option.get (ent_at_uuid (db_of conn) source) in
      let tags () = Ldb.ref_ents (block ()) "block/tags" |> List.map ent_uuid_of in
      let canonical = Printf.sprintf "Del #[[%s]] z" tag in
      let lookup = Printf.sprintf "[:block/uuid %s]" (uuid_lit tag) in
      save canonical (Printf.sprintf ":block/refs (%s) :block/tags (%s)" lookup lookup);
      Alcotest.(check (list string)) "seeded tag" [ tag ] (tags ());
      save "Del  z" "";
      Alcotest.(check (list string)) "deletion clears the tag" [] (tags ());
      ignore (Undo_redo.undo test_repo);
      Alcotest.(check (option string)) "undo restores canonical title"
        (Some canonical) (ent_title_of (block ()));
      Alcotest.(check (list string)) "undo restores the original tag UUID"
        [ tag ] (tags ()))

let test_undo_text_preserves_remote_tag_removal () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _, _, source = seed_page_parent_child () in
      let _, tag = Outliner_page.create_bang conn "Assigned"
          ~opts:(fun () -> Outliner_page.create (db_of conn) "Assigned" ~class_:true ()) () in
      let tag_id = (Option.get (ent_at_uuid (db_of conn) (Option.get tag))).id in
      let block () = Option.get (ent_at_uuid (db_of conn) source) in
      ignore (apply_user_ops conn
        (edn_wire (Printf.sprintf "[[:batch-set-property [[%s] :block/tags %d {}]]]"
          (uuid_lit source) tag_id)) (Wire.Map []));
      let original = ent_title_of (block ()) in
      save_block_title conn source "Local prose edit";
      ignore (transact_conn_string conn ~tx_meta:[ "local-tx?", Bool false ]
        (Printf.sprintf "[[:db/retract [:block/uuid %s] :block/tags %d]]"
          (uuid_lit source) tag_id));
      check "remote removal clears assigned tag" (Ldb.ref_ids (block ()) "block/tags" = []);
      ignore (Undo_redo.undo test_repo);
      Alcotest.(check (option string)) "undo restores only the local text"
        original (ent_title_of (block ()));
      Alcotest.(check (list int)) "remote removal survives text undo"
        [] (Ldb.ref_ids (block ()) "block/tags"))

let test_raw_input_code_preserves_leading_comment () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _, _, source = seed_page_parent_child () in
      let code = "# Comment\nprint(1)" in
      let input = "```python\n" ^ code ^ "\n```" in
      apply_user_ops conn
        (edn_wire (Printf.sprintf
           "[[:logseq.outliner/save-block-input [{:block/uuid %s :block/title %s} {}]]]"
           (uuid_lit source) (qstr input)))
        (edn_wire "{}")
      |> ignore;
      let block = Option.get (ent_at_uuid (db_of conn) source) in
      check "raw save creates a code block"
        (Ldb.value block "logseq.property.node/display-type" = Some (Keyword "code"));
      Alcotest.(check (option string)) "code keeps its first comment"
        (Some code) (ent_title_of block))

let test_raw_input_inventory_and_additional_tx () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _, _, source = seed_page_parent_child () in
      let _, page = Outliner_page.create_bang conn "Foo" () in
      let _, tag = Outliner_page.create_bang conn "foo"
          ~opts:(fun () -> Outliner_page.create (db_of conn) "foo" ~class_:true ()) () in
      let page = Option.get page and tag = Option.get tag in
      let save title =
        Printf.sprintf "[:logseq.outliner/save-block-input [{:block/uuid %s :block/title %s} {}]]"
          (uuid_lit source) (qstr title)
      in
      let query attr =
        Ldb.string_value (Option.get (ent_at_uuid (db_of conn) source)) attr
      in
      let apply entries opts =
        apply_user_ops conn
          (edn_wire ("[" ^ String.concat " " entries ^ "]")) (edn_wire opts)
        |> ignore
      in
      apply [ save "[[Foo]] #foo [[2026-11-11]]" ] "{}";
      let journal = "00000001-2026-1111-0000-000000000000" in
      Alcotest.(check (option string)) "page, tag and default journal references keep distinct identities"
        (Some (Printf.sprintf "[[%s]] #[[%s]] [[%s]]" page tag journal)) (query "block/title");
      check "journal uses the desktop default title"
        (Ldb.get_page (db_of conn) (String "Nov 11th, 2026") <> None);
      let _, upper_tag = Outliner_page.create_bang conn "Foo"
          ~opts:(fun () -> Outliner_page.create (db_of conn) "Foo" ~class_:true ()) () in
      let upper_tag = Option.get upper_tag in
      check "fixture contains distinct case-sensitive tags" (upper_tag <> tag);
      check "fixture contains a same-name page and tag" (page <> upper_tag);
      apply [ save "[[Foo]] #Foo #foo" ] "{}";
      Alcotest.(check (option string)) "page syntax and exact-case hashtags keep distinct identities"
        (Some (Printf.sprintf "[[%s]] #[[%s]] #[[%s]]" page upper_tag tag)) (query "block/title");
      let block = Option.get (ent_at_uuid (db_of conn) source) in
      let ref_uuids = Ldb.ref_ents block "block/refs" |> List.map ent_uuid_of in
      check "both tags and the page are indexed as references"
        (List.for_all (fun uuid -> List.mem uuid ref_uuids) [ page; upper_tag; tag ]);
      let tag_uuids = Ldb.ref_ents block "block/tags" |> List.map ent_uuid_of in
      Alcotest.(check (list string)) "only the two classes are stored as tags"
        (List.sort String.compare [ upper_tag; tag ]) (List.sort String.compare tag_uuids);
      apply [ save "first"; save "second" ] (Printf.sprintf
          "{:additional-tx [[:db.fn/cas [:block/uuid %s] :block/title \"second\" \"after cut/paste\"]]}"
          (uuid_lit source));
      check "additional CAS runs once after both saves"
        (query "block/title" = Some "after cut/paste"))

let test_raw_input_rolls_back_derived_pages_and_replays_metadata () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let page_uuid, _, _ = seed_page_parent_child () in
      let inserted = Uuid_gen.uuid () in
      let tag = Option.get (Datascript.entity (db_of conn) (Ident "logseq.class/Task")) in
      let insert = Printf.sprintf
          "[:logseq.outliner/insert-blocks-input [[{:block/uuid %s :block/title \"[[Batch/Leaf]] #BatchTag\"}] %s {:keep-uuid? true}]]"
          (uuid_lit inserted) (uuid_lit page_uuid) in
      let tx_id = Uuid_gen.uuid () in
      let apply property value =
        apply_user_ops conn
          (edn_wire (Printf.sprintf "[%s [:batch-set-property [[%s] %s %d {}]]]"
             insert (uuid_lit inserted) property value))
          (edn_wire (Printf.sprintf "{:db-sync/tx-id %s}" (uuid_lit tx_id))) in
      let before = db_of conn in
      let rejected = try
          ignore (apply ":user.property/missing-input-property" 1); false
        with _ -> true in
      check "failure aborts the batch" rejected;
      check "failure leaves the live database intact" (db_of conn == before);
      check "failure records no undo" (latest_undo_history_data () = None);
      check "failure records no sync transaction"
        (Sync_client_op.get_local_tx_entry test_repo tx_id = None);
      ignore (apply ":block/tags" tag.id);
      let snapshot db =
        let block = Option.get (ent_at_uuid db inserted) in
        let tag_ids = Ldb.ref_ents block "block/tags" |> List.map ent_uuid_of |> List.sort String.compare in
        let leaf = Option.get (Ldb.get_page db (String "Batch/Leaf")) in
        let inline = Option.get (Ldb.get_case_page db (String "BatchTag")) in
        ent_title_of block, tag_ids, ent_uuid_of leaf, ent_uuid_of inline
      in
      let original = snapshot (db_of conn) in
      let _, tags, _, inline = original in
      check "inline and CLI metadata tags both survive" (tags = List.sort String.compare [ inline; ent_uuid_of tag ]);
      let history = Option.get (Sync_client_op.get_local_tx_entry test_repo tx_id) in
      check "content and companion datoms are recorded in replay order"
        (List.map (fun op -> wire_get_in op [ `I 0 ]) history.forward_outliner_ops
        = List.map (fun op -> Some (Wire.Keyword op)) [ "transact"; "insert-blocks"; "transact" ]);
      let replay_conn = Datascript.conn_from_db { before with storage_ref = None } in
      let flags = Db_tx.flags_of replay_conn in
      flags.batch_tx <- true;
      flags.skip_store <- true;
      flags.skip_validate <- true;
      let key = Datascript.listen replay_conn "raw-input-replay" ignore in
      Db_tx.with_temp_conn_cleanup replay_conn key (fun () ->
        ignore (Outliner_page.create_bang replay_conn "Remote change" ());
        List.iter (fun op -> ignore (Sync_replay.replay_canonical_outliner_op replay_conn op ~repo:test_repo))
          history.forward_outliner_ops;
        check "canonical replay on a changed base restores the same UUIDs and metadata"
          (snapshot (db_of replay_conn) = original));
      ignore (Undo_redo.undo test_repo);
      check "undo removes block and derived pages"
        (ent_at_uuid (db_of conn) inserted = None
         && Ldb.get_page (db_of conn) (String "Batch") = None
         && Ldb.get_case_page (db_of conn) (String "BatchTag") = None);
      ignore (Undo_redo.redo test_repo);
      check "redo restores block, metadata and derived IDs" (snapshot (db_of conn) = original))

let test_plain_insert_input_keeps_uuids_after_blank_child () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _, parent_uuid, last_child_uuid = seed_page_parent_child () in
      save_block_title conn last_child_uuid "";
      let first_uuid = Uuid_gen.uuid () and second_uuid = Uuid_gen.uuid () in
      let tx_id = Uuid_gen.uuid () in
      let block uuid title =
        Printf.sprintf "{:block/uuid %s :block/title %s}" (uuid_lit uuid) (qstr title)
      in
      ignore
        (apply_user_ops conn
           (edn_wire
              (Printf.sprintf
                 "[[:logseq.outliner/insert-blocks-input [[%s %s] %s {:keep-uuid? true :bottom? true}]]]"
                 (block first_uuid "first title") (block second_uuid "second title")
                 (uuid_lit parent_uuid)))
           (edn_wire (Printf.sprintf "{:db-sync/tx-id %s}" (uuid_lit tx_id))));
      let title uuid = Option.bind (ent_at_uuid (db_of conn) uuid) ent_title_of in
      check "blank child was retained" (title last_child_uuid = Some "");
      check "both requested UUIDs were used"
        (title first_uuid = Some "first title" && title second_uuid = Some "second title");
      let parent =
        match ent_at_uuid (db_of conn) parent_uuid with
        | Some entity -> entity
        | None -> Alcotest.fail "missing parent after raw insert"
      in
      let child_uuids =
        Ldb.ref_ents parent "block/_parent" |> Ldb.sort_by_order |> List.map ent_uuid_of
      in
      Alcotest.(check (list string))
        "new blocks follow the blank child in input order"
        [ last_child_uuid; first_uuid; second_uuid ] child_uuids;
      match Sync_client_op.get_local_tx_entry test_repo tx_id with
      | Some entry ->
          check "single insert defaults to canonical history"
            (entry.outliner_op = Some "insert-blocks")
      | None -> Alcotest.fail "missing persisted insert history")

let test_undo_insert_retracts_added_entity_cleanly () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let page_uuid, _p, _c = seed_page_parent_child () in
      let page_id =
        match ent_at_uuid (db_of conn) page_uuid with
        | Some e -> e.id
        | None -> failwith "page missing"
      in
      let inserted_uuid = Uuid_gen.uuid () in
      ignore
        (transact_conn_string conn
           ~tx_meta:
             (local_tx_meta
                ~extra:
                  [ ("client-id", String "test-client")
                  ; ("outliner-op", Keyword "insert-blocks")
                  ; ( "outliner-ops"
                    , edn_value
                        (Printf.sprintf
                           "[[:insert-blocks [[{:block/title \"inserted\" :block/uuid %s}] %d {:sibling? false}]]]"
                           (uuid_lit inserted_uuid) page_id) )
                  ]
                ())
           (Printf.sprintf
              "[{:block/uuid %s :block/title \"inserted\" \
                :block/page [:block/uuid %s] :block/parent [:block/uuid %s]}]"
              (uuid_lit inserted_uuid) (uuid_lit page_uuid)
              (uuid_lit page_uuid)));
      check "inserted exists" (ent_at_uuid (db_of conn) inserted_uuid <> None);
      let undo_result = Undo_redo.undo test_repo in
      check "undo map"
        (match undo_result with Wire.Map _ -> true | _ -> false);
      check "inserted retracted"
        (ent_at_uuid (db_of conn) inserted_uuid = None))

let test_repeated_save_block_content_undo_redo () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let _p, _par, child_uuid = seed_page_parent_child () in
      List.iter
        (fun t -> save_block_title conn child_uuid t)
        [ "v1"; "v2"; "v3" ];
      let title_is want =
        match ent_at_uuid (db_of conn) child_uuid with
        | Some e -> ent_title_of e = Some want
        | None -> false
      in
      check "title v3" (title_is "v3");
      ignore (Undo_redo.undo test_repo);
      check "title v2" (title_is "v2");
      ignore (Undo_redo.undo test_repo);
      check "title v1" (title_is "v1");
      ignore (Undo_redo.undo test_repo);
      check "title child" (title_is "child");
      ignore (Undo_redo.redo test_repo);
      check "title v1 again" (title_is "v1");
      ignore (Undo_redo.redo test_repo);
      check "title v2 again" (title_is "v2");
      ignore (Undo_redo.redo test_repo);
      check "title v3 again" (title_is "v3"))

let test_save_block_undo_restores_orphaned_page_ref () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let page_uuid, _parent_uuid, block_uuid = seed_page_parent_child () in
      let project_uuid = Uuid_gen.uuid () in
      let date_uuid = "00000001-2026-1116-0000-000000000000" in
      let create_page title uuid =
        ignore
          (Outliner_page.create_bang conn title
             ~opts:(fun () ->
               Outliner_page.create (db_of conn) title ~uuid ())
             ())
      in
      create_page "Project Atlas" project_uuid;
      create_page "Nov 16th, 2026" date_uuid;
      let cursor caret =
        Wire.Map
          [ Wire.Keyword "block-uuid", Wire.Uuid block_uuid
          ; Wire.Keyword "container-id", Wire.Int 0
          ; Wire.Keyword "start-pos", Wire.Int caret
          ; Wire.Keyword "end-pos", Wire.Int caret ]
      in
      let save_reference title before after =
        Undo_redo.set_pending_editor_info test_repo (Some before);
        let ops =
          edn_wire
            (Printf.sprintf
               "[[:save-block [{:block/uuid %s :block/title %s} {}]]]"
               (uuid_lit block_uuid) (qstr title))
        in
        let opts =
          Wire.Map
            [ Wire.Keyword "client-id", Wire.String "test-client"
            ; Wire.Keyword "local-tx?", Wire.Bool true
            ; Wire.Keyword "db-sync/tx-id", Wire.Uuid (Uuid_gen.uuid ())
            ; Wire.Keyword "undo-redo/editor-info-after", after ]
        in
        ignore
          (apply_user_ops conn (normalize_ops (db_of conn) ops) opts)
      in
      let title () =
        match ent_at_uuid (db_of conn) block_uuid with
        | Some block -> Option.value (ent_title_of block) ~default:"<missing>"
        | None -> "<missing-block>"
      in
      let refs () =
        match ent_at_uuid (db_of conn) block_uuid with
        | Some block -> List.map ent_uuid_of (Ldb.ref_ents block "block/refs")
        | None -> []
      in
      let refs_resolve expected =
        refs () = [ expected ]
        && ent_at_uuid (db_of conn) expected <> None
      in
      save_reference "[[Project Atlas]]" (cursor 0) (cursor 1);
      check "initial Project Atlas source is canonical"
        (title () = "[[" ^ project_uuid ^ "]]");
      check "initial Project Atlas reference resolves"
        (refs_resolve project_uuid);
      Undo_redo.clear_history test_repo;
      save_reference "[[NovProject Atlas]]" (cursor 1) (cursor 2);
      let intermediate_uuid =
        match refs () with
        | [ uuid ] -> uuid
        | _ -> failwith "expected one intermediate page reference"
      in
      check "intermediate source is canonical"
        (title () = "[[" ^ intermediate_uuid ^ "]]");
      check "intermediate page was auto-created"
        (ent_at_uuid (db_of conn) intermediate_uuid <> None);
      check "intermediate page reference resolves"
        (refs_resolve intermediate_uuid);
      let intermediate = Option.get (ent_at_uuid (db_of conn) intermediate_uuid) in
      let author = Option.get (ent_at_uuid (db_of conn) page_uuid) in
      (* Seed the attribution the worker hook adds for a signed-in user. *)
      ignore (Datascript.transact_conn_string conn
        (Printf.sprintf "[[:db/add %d :logseq.property/created-by-ref %d]]"
           intermediate.id author.id));
      save_reference ("[[" ^ date_uuid ^ "]]") (cursor 2) (cursor 3);
      check "date source is canonical" (title () = "[[" ^ date_uuid ^ "]]");
      check "date page reference resolves" (refs_resolve date_uuid);
      check "saving date removed intermediate block reference"
        (not (List.mem intermediate_uuid (refs ())));
      check "saving date collected the now-orphaned intermediate page"
        (ent_at_uuid (db_of conn) intermediate_uuid = None);
      let undo_result = Undo_redo.undo test_repo in
      let undo_title = title () in
      let undo_refs = refs () in
      let undo_intermediate_exists =
        ent_at_uuid (db_of conn) intermediate_uuid <> None
      in
      let undo_refs_resolve =
        undo_title = "[[" ^ intermediate_uuid ^ "]]"
        && undo_refs = [ intermediate_uuid ]
        && undo_intermediate_exists
        && List.for_all
             (fun uuid -> ent_at_uuid (db_of conn) uuid <> None)
             undo_refs
      in
      let redo_result = Undo_redo.redo test_repo in
      let redo_title = title () in
      let redo_refs = refs () in
      let redo_refs_resolve =
        List.for_all
          (fun uuid -> ent_at_uuid (db_of conn) uuid <> None)
          redo_refs
      in
      let redo_date_exists = ent_at_uuid (db_of conn) date_uuid <> None in
      let assertions =
        [ "undo applied", (match undo_result with Wire.Map _ -> true | _ -> false)
        ; "undo restores intermediate source",
          undo_title = "[[" ^ intermediate_uuid ^ "]]"
        ; "undo restores intermediate block reference",
          undo_refs = [ intermediate_uuid ]
        ; "undo restores intermediate page entity",
          undo_intermediate_exists
        ; "all references resolve after undo", undo_refs_resolve
        ; "redo applied", (match redo_result with Wire.Map _ -> true | _ -> false)
        ; "redo restores Nov 16th, 2026 source", redo_title = "[[" ^ date_uuid ^ "]]"
        ; "redo restores Nov 16th, 2026 block reference", redo_refs = [ date_uuid ]
        ; "redo resolves Nov 16th, 2026 reference",
          redo_date_exists && redo_refs_resolve ]
      in
      let failures =
        List.filter_map (fun (name, passed) -> if passed then None else Some name)
          assertions
      in
      check
        ("worker save-block Undo/Redo invariants: "
         ^ String.concat "; " failures)
        (failures = []))

(* Orphan cleanup may delete a page whose only content is an empty
   placeholder block. The placeholder is part of that empty page and must be
   retracted with it; deleting only the page strips the placeholder's required
   parent/page edges and validation rejects the user's unrelated save. *)
let test_save_block_orphan_page_deletes_placeholder_child () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _page_uuid, _parent_uuid, source_uuid = seed_page_parent_child () in
      let target_uuid = Uuid_gen.uuid () in
      let placeholder_uuid = Uuid_gen.uuid () in
      let now = Time.epoch_ms_to_int64 (Time.now ()) in
      ignore
        (transact_conn_string conn
           (Printf.sprintf
              "[{:block/uuid %s :block/title %s :block/name %s :block/tags [:logseq.class/Page] :block/created-at %Ld :block/updated-at %Ld}                {:block/uuid %s :block/title %s :block/page [:block/uuid %s] :block/parent [:block/uuid %s] :block/order %s :block/created-at %Ld :block/updated-at %Ld}]"
              (uuid_lit target_uuid) (qstr "Orphan Target")
              (qstr "orphan target") now now (uuid_lit placeholder_uuid)
              (qstr "") (uuid_lit target_uuid) (uuid_lit target_uuid)
              (qstr "a0") now now));
      ignore
        (apply_ops_edn conn
           (Printf.sprintf
              "[[:save-block [{:block/uuid %s :block/title %s} {}]]]"
              (uuid_lit source_uuid) (qstr "[[Orphan Target]]")));
      check "target page exists while referenced"
        (ent_at_uuid (db_of conn) target_uuid <> None);
      ignore
        (apply_ops_edn conn
           (Printf.sprintf
              "[[:save-block [{:block/uuid %s :block/title %s} {}]]]"
              (uuid_lit source_uuid) (qstr "plain text")));
      check "orphaned page retracted"
        (ent_at_uuid (db_of conn) target_uuid = None);
      check "placeholder child retracted with page"
        (ent_at_uuid (db_of conn) placeholder_uuid = None))

(* A blank-looking block can still carry user data or be linked directly.
   Such content is not page padding: orphan cleanup must leave the page in
   place rather than erase the meaningful child with it. *)
let test_save_block_orphan_page_keeps_meaningful_placeholder_child () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _page_uuid, _parent_uuid, source_uuid = seed_page_parent_child () in
      let target_uuid = Uuid_gen.uuid () in
      let placeholder_uuid = Uuid_gen.uuid () in
      let holder_page_uuid = Uuid_gen.uuid () in
      let holder_block_uuid = Uuid_gen.uuid () in
      let now = Time.epoch_ms_to_int64 (Time.now ()) in
      ignore
        (transact_conn_string conn
           (Printf.sprintf
              "[{:block/uuid %s :block/title %s :block/name %s :block/tags [:logseq.class/Page] :block/created-at %Ld :block/updated-at %Ld}                {:block/uuid %s :block/title %s :block/page [:block/uuid %s] :block/parent [:block/uuid %s] :block/order %s :logseq.property/priority :logseq.property/priority.high :block/created-at %Ld :block/updated-at %Ld}                {:block/uuid %s :block/title %s :block/name %s :block/tags [:logseq.class/Page] :block/created-at %Ld :block/updated-at %Ld}                {:block/uuid %s :block/title %s :block/page [:block/uuid %s] :block/parent [:block/uuid %s] :block/order %s :block/refs [:block/uuid %s] :block/created-at %Ld :block/updated-at %Ld}]"
              (uuid_lit target_uuid) (qstr "Meaningful Orphan")
              (qstr "meaningful orphan") now now (uuid_lit placeholder_uuid)
              (qstr "") (uuid_lit target_uuid) (uuid_lit target_uuid)
              (qstr "a0") now now (uuid_lit holder_page_uuid)
              (qstr "Reference Holder") (qstr "reference holder") now now
              (uuid_lit holder_block_uuid) (qstr "holder")
              (uuid_lit holder_page_uuid) (uuid_lit holder_page_uuid)
              (qstr "a0") (uuid_lit placeholder_uuid) now now));
      ignore
        (apply_ops_edn conn
           (Printf.sprintf
              "[[:save-block [{:block/uuid %s :block/title %s} {}]]]"
              (uuid_lit source_uuid) (qstr "[[Meaningful Orphan]]")));
      check "meaningful target page exists while referenced"
        (ent_at_uuid (db_of conn) target_uuid <> None);
      ignore
        (apply_ops_edn conn
           (Printf.sprintf
              "[[:save-block [{:block/uuid %s :block/title %s} {}]]]"
              (uuid_lit source_uuid) (qstr "plain text")));
      check "page with meaningful placeholder kept"
        (ent_at_uuid (db_of conn) target_uuid <> None);
      check "meaningful placeholder child kept"
        (ent_at_uuid (db_of conn) placeholder_uuid <> None))

let test_save_block_orphan_page_keeps_linked_placeholder_child () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _page_uuid, _parent_uuid, source_uuid = seed_page_parent_child () in
      let target_uuid = Uuid_gen.uuid () in
      let placeholder_uuid = Uuid_gen.uuid () in
      let linked_page_uuid = Uuid_gen.uuid () in
      let now = Time.epoch_ms_to_int64 (Time.now ()) in
      ignore
        (transact_conn_string conn
           (Printf.sprintf
              "[{:block/uuid %s :block/title %s :block/name %s :block/tags [:logseq.class/Page] :block/created-at %Ld :block/updated-at %Ld} \
                {:block/uuid %s :block/title %s :block/name %s :block/tags [:logseq.class/Page] :block/created-at %Ld :block/updated-at %Ld} \
                {:block/uuid %s :block/title %s :block/page [:block/uuid %s] :block/parent [:block/uuid %s] :block/order %s :block/link [:block/uuid %s] :block/created-at %Ld :block/updated-at %Ld}]"
              (uuid_lit target_uuid) (qstr "Linked Orphan")
              (qstr "linked orphan") now now (uuid_lit linked_page_uuid)
              (qstr "Linked Target") (qstr "linked target") now now
              (uuid_lit placeholder_uuid) (qstr "") (uuid_lit target_uuid)
              (uuid_lit target_uuid) (qstr "a0") (uuid_lit linked_page_uuid)
              now now));
      ignore
        (apply_ops_edn conn
           (Printf.sprintf
              "[[:save-block [{:block/uuid %s :block/title %s} {}]]]"
              (uuid_lit source_uuid) (qstr "[[Linked Orphan]]")));
      check "linked target page exists while referenced"
        (ent_at_uuid (db_of conn) target_uuid <> None);
      ignore
        (apply_ops_edn conn
           (Printf.sprintf
              "[[:save-block [{:block/uuid %s :block/title %s} {}]]]"
              (uuid_lit source_uuid) (qstr "plain text")));
      check "page with linked placeholder child kept"
        (ent_at_uuid (db_of conn) target_uuid <> None);
      check "linked placeholder child kept"
        (ent_at_uuid (db_of conn) placeholder_uuid <> None))

let test_repeated_save_block_op_content_undo_redo () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let _p, _par, child_uuid = seed_page_parent_child () in
      List.iter
        (fun title ->
          ignore
            (apply_ops_edn conn
               (Printf.sprintf
                  "[[:save-block [{:block/uuid %s :block/title %s} {}]]]"
                  (uuid_lit child_uuid) (qstr title))))
        [ "foo"; "foo bar" ];
      let title_is want =
        match ent_at_uuid (db_of conn) child_uuid with
        | Some e -> ent_title_of e = Some want
        | None -> false
      in
      check "title foo bar" (title_is "foo bar");
      ignore (Undo_redo.undo test_repo);
      check "title foo" (title_is "foo");
      ignore (Undo_redo.redo test_repo);
      check "title foo bar again" (title_is "foo bar"))

let test_repeated_set_block_property_text_value_undo_redo () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let _p, _par, child_uuid = seed_page_parent_child () in
      List.iter
        (fun (suffix, cardinality) ->
          let property_id =
            Printf.sprintf "user.property/p1-undo-redo-%s" suffix
          in
          ignore
            (apply_ops_edn conn
               (Printf.sprintf
                  "[[:upsert-property [:%s {:logseq.property/type :default :db/cardinality :db.cardinality/%s} {}]]]"
                  property_id cardinality));
          Undo_redo.clear_history test_repo;
          ignore
            (apply_ops_edn conn
               (Printf.sprintf "[[:set-block-property [%s :%s \"value-1\"]]]"
                  (uuid_lit child_uuid) property_id));
          (match latest_undo_history_data () with
           | Some data ->
               check "forward ops empty"
                 (match data_get "db-sync/forward-outliner-ops" data with
                  | Some (Wire.Array []) | Some (Wire.List []) -> true
                  | None -> true
                  | _ -> false)
           | None -> Alcotest.fail "no undo history data");
          for _ = 1 to 3 do
            (match
               Option.bind (latest_undo_history_data ())
                 (data_uuid "db-sync/tx-id")
             with
             | Some id -> poison_history_tx_order id
             | None -> ());
            check "undo map"
              (match Undo_redo.undo test_repo with
               | Wire.Map _ -> true
               | _ -> false);
            let db = db_of conn in
            let e = Option.get (ent_at_uuid db child_uuid) in
            check "value empty after undo"
              (property_value_titles db e property_id = []);
            (match
               Option.bind (latest_redo_history_data ())
                 (data_uuid "db-sync/tx-id")
             with
             | Some id -> poison_history_tx_order id
             | None -> ());
            check "redo map"
              (match Undo_redo.redo test_repo with
               | Wire.Map _ -> true
               | _ -> false);
            let db = db_of conn in
            let e = Option.get (ent_at_uuid db child_uuid) in
            check "value-1 restored"
              (List.mem "value-1" (property_value_titles db e property_id))
          done)
        [ ("one", "one"); ("many", "many") ])

let test_save_two_blocks_undo_targets_latest_block () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let _p, parent_uuid, child_uuid = seed_page_parent_child () in
      save_block_title conn parent_uuid "parent updated";
      save_block_title conn child_uuid "child updated";
      ignore (Undo_redo.undo test_repo);
      let db = db_of conn in
      check "parent still updated"
        (match ent_at_uuid db parent_uuid with
         | Some e -> ent_title_of e = Some "parent updated"
         | None -> false);
      check "child reverted"
        (match ent_at_uuid db child_uuid with
         | Some e -> ent_title_of e = Some "child"
         | None -> false);
      ignore (Undo_redo.undo test_repo);
      check "parent reverted"
        (match ent_at_uuid (db_of conn) parent_uuid with
         | Some e -> ent_title_of e = Some "parent"
         | None -> false))

let test_new_local_save_clears_redo_stack () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let _p, _par, child_uuid = seed_page_parent_child () in
      save_block_title conn child_uuid "v1";
      save_block_title conn child_uuid "v2";
      ignore (Undo_redo.undo test_repo);
      check "title v1"
        (match ent_at_uuid (db_of conn) child_uuid with
         | Some e -> ent_title_of e = Some "v1"
         | None -> false);
      save_block_title conn child_uuid "v3";
      check "redo empty"
        (Undo_redo.redo test_repo
        = Undo_redo.empty_stack_result ~undo:false);
      check "title v3"
        (match ent_at_uuid (db_of conn) child_uuid with
         | Some e -> ent_title_of e = Some "v3"
         | None -> false))

(* ---------- cljs outline fixture (seed-outline! / outline / embed-block!) ----------

   sqlite-build/create-blocks :build/children can't be used here (the
   same-tx :block/parent drop documented above), so the outline is emitted
   as plain transact_conn_string maps. The cljs expectations are rendered
   here as s-expressions: "outline 1" ["a" ["b" ["b1" "b2"]] "c"] becomes
   ("outline 1" "a" ("b" "b1" "b2") "c"). *)

let outline_1_start = "(\"outline 1\" \"a\" (\"b\" \"b1\" \"b2\") \"c\")"

(* cljs seed-outline! *)
let seed_outline () : string -> string =
  let conn = conn () in
  let p1, a, b, b1, b2, c, p2, d =
    ( Uuid_gen.uuid ()
    , Uuid_gen.uuid ()
    , Uuid_gen.uuid ()
    , Uuid_gen.uuid ()
    , Uuid_gen.uuid ()
    , Uuid_gen.uuid ()
    , Uuid_gen.uuid ()
    , Uuid_gen.uuid () )
  in
  let now = Time.epoch_ms_to_int64 (Time.now ()) in
  let page u t =
    Printf.sprintf
      "{:block/uuid %s :block/title %s :block/name %s :block/tags [:logseq.class/Page] :block/created-at %Ld :block/updated-at %Ld}"
      (uuid_lit u) (qstr t) (qstr t) now now
  in
  let blk u t page_u parent order =
    Printf.sprintf
      "{:block/uuid %s :block/title %s :block/page [:block/uuid %s] :block/parent %s :block/order %s :block/created-at %Ld :block/updated-at %Ld}"
      (uuid_lit u) (qstr t) (uuid_lit page_u) parent (qstr order) now now
  in
  let child_of u = Printf.sprintf "{:db/id [:block/uuid %s]}" (uuid_lit u) in
  let top_of u = Printf.sprintf "[:block/uuid %s]" (uuid_lit u) in
  ignore
    (transact_conn_string conn
       (Printf.sprintf "[%s %s %s %s %s %s %s %s]"
          (page p1 "outline 1")
          (blk a "a" p1 (top_of p1) "a1")
          (blk b "b" p1 (top_of p1) "a2")
          (blk b1 "b1" p1 (child_of b) "a1")
          (blk b2 "b2" p1 (child_of b) "a2")
          (blk c "c" p1 (top_of p1) "a3")
          (page p2 "outline 2")
          (blk d "d" p2 (top_of p2) "a1")));
  Undo_redo.clear_history test_repo;
  fun title ->
    match Db_test_util.find_block_by_content (db_of conn) title with
    | Some e -> ent_uuid_of e
    | None -> failwith ("no block titled " ^ title)

(* cljs outline — the page titled [title] and its live blocks as nested
   titles *)
let outline (title : string) : string =
  let db = db_of (conn ()) in
  let rec node (e : entity) : string =
    let children =
      Ldb.ref_ents e "block/_parent"
      |> List.filter (fun c -> not (Ldb.recycled c))
      |> Ldb.sort_by_order
    in
    let t = Option.value (Ldb.string_value e "block/title") ~default:"" in
    match children with
    | [] -> Printf.sprintf "%S" t
    | cs ->
        Printf.sprintf "(%S %s)" t
          (String.concat " " (List.map node cs))
  in
  match Db_test_util.find_page_by_title db title with
  | Some e -> node e
  | None -> Alcotest.fail ("no page titled " ^ title)

let page_uuid_by_title (title : string) : string =
  match Db_test_util.find_page_by_title (db_of (conn ())) title with
  | Some e -> ent_uuid_of e
  | None -> failwith ("no page titled " ^ title)

(* cljs embed-block! — make the block titled [title] an embed of the block
   titled [linked_title], as pasting a block copied as an embed does, and
   clear history. *)
let embed_block (uuid_of : string -> string) (title : string)
    (linked_title : string) =
  let conn = conn () in
  ignore
    (transact_conn_string conn
       (Printf.sprintf
          "[[:db/add [:block/uuid %s] :block/link [:block/uuid %s]]]"
          (uuid_lit (uuid_of title)) (uuid_lit (uuid_of linked_title))));
  Undo_redo.clear_history test_repo

let undo_is_map () =
  match Undo_redo.undo test_repo with Wire.Map _ -> true | _ -> false

let redo_is_map () =
  match Undo_redo.redo test_repo with Wire.Map _ -> true | _ -> false

(* cljs undo-move-down-of-blocks-at-different-levels-test *)
let test_undo_move_down_of_blocks_at_different_levels () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let uuid_of = seed_outline () in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:move-blocks-up-down [[%s %s] false]]]"
              (uuid_lit (uuid_of "a")) (uuid_lit (uuid_of "b1"))));
      check "moved into b"
        (outline "outline 1"
        = "(\"outline 1\" (\"b\" \"b2\" \"a\" \"b1\") \"c\")");
      check "undo map" (undo_is_map ());
      check "restored" (outline "outline 1" = outline_1_start))

(* cljs undo-move-up-of-blocks-at-different-levels-test *)
let test_undo_move_up_of_blocks_at_different_levels () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let uuid_of = seed_outline () in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:move-blocks-up-down [[%s %s] true]]]"
              (uuid_lit (uuid_of "a")) (uuid_lit (uuid_of "b1"))));
      check "moved up"
        (outline "outline 1"
        = "(\"outline 1\" \"a\" \"b1\" (\"b\" \"b2\") \"c\")");
      check "undo map" (undo_is_map ());
      check "restored" (outline "outline 1" = outline_1_start))

(* cljs undo-move-up-of-siblings-that-are-not-adjacent-test *)
let test_undo_move_up_of_siblings_that_are_not_adjacent () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let uuid_of = seed_outline () in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:move-blocks-up-down [[%s %s] true]]]"
              (uuid_lit (uuid_of "a")) (uuid_lit (uuid_of "c"))));
      check "moved up"
        (outline "outline 1"
        = "(\"outline 1\" \"a\" \"c\" (\"b\" \"b1\" \"b2\"))");
      check "undo map" (undo_is_map ());
      check "restored" (outline "outline 1" = outline_1_start))

(* cljs undo-move-of-block-and-its-grandchild-restores-both-test *)
let test_undo_move_of_block_and_its_grandchild_restores_both () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let uuid_of = seed_outline () in
      let page_2_uuid = page_uuid_by_title "outline 2" in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:move-blocks [[%s] %s {:sibling? false}]]]"
              (uuid_lit (uuid_of "b")) (uuid_lit (uuid_of "a"))));
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:move-blocks [[%s %s] %s {:sibling? false}]]]"
              (uuid_lit (uuid_of "a")) (uuid_lit (uuid_of "b2"))
              (uuid_lit page_2_uuid)));
      check "moved to page 2"
        (outline "outline 2"
        = "(\"outline 2\" (\"a\" (\"b\" \"b1\" \"b2\")) \"d\")");
      check "2 undos" (List.length (undo_all ()) = 2);
      check "outline 1 restored"
        (outline "outline 1" = outline_1_start);
      check "outline 2 d only" (outline "outline 2" = "(\"outline 2\" \"d\")"))

(* cljs undo-move-of-blocks-selected-bottom-up-restores-both-test *)
let test_undo_move_of_blocks_selected_bottom_up_restores_both () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let uuid_of = seed_outline () in
      let page_2_uuid = page_uuid_by_title "outline 2" in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:move-blocks [[%s %s] %s {:sibling? false}]]]"
              (uuid_lit (uuid_of "b2")) (uuid_lit (uuid_of "b1"))
              (uuid_lit page_2_uuid)));
      check "moved"
        (outline "outline 2" = "(\"outline 2\" \"b1\" \"b2\" \"d\")");
      check "undo map" (undo_is_map ());
      check "outline 1 restored"
        (outline "outline 1" = outline_1_start);
      check "outline 2 d only" (outline "outline 2" = "(\"outline 2\" \"d\")"))

(* cljs undo-delete-after-undoing-move-of-block-left-behind-test *)
let test_undo_delete_after_undoing_move_of_block_left_behind () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let uuid_of = seed_outline () in
      let page_2_uuid = page_uuid_by_title "outline 2" in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:delete-blocks [[%s %s] {}]]]"
              (uuid_lit (uuid_of "a")) (uuid_lit (uuid_of "b"))));
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:move-blocks [[%s] %s {:sibling? false}]]]"
              (uuid_lit (uuid_of "c")) (uuid_lit page_2_uuid)));
      check "c moved"
        (outline "outline 2" = "(\"outline 2\" \"c\" \"d\")");
      check "2 undos" (List.length (undo_all ()) = 2);
      check "outline 1 restored"
        (outline "outline 1" = outline_1_start);
      check "outline 2 d only" (outline "outline 2" = "(\"outline 2\" \"d\")"))

(* cljs undo-move-down-of-last-children-into-next-block-test *)
let test_undo_move_down_of_last_children_into_next_block () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let uuid_of = seed_outline () in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:move-blocks-up-down [[%s %s] false]]]"
              (uuid_lit (uuid_of "b1")) (uuid_lit (uuid_of "b2"))));
      check "moved into c"
        (outline "outline 1"
        = "(\"outline 1\" \"a\" \"b\" (\"c\" \"b1\" \"b2\"))");
      check "undo map" (undo_is_map ());
      check "restored" (outline "outline 1" = outline_1_start))

(* cljs undo-move-up-of-first-children-into-previous-block-test *)
let test_undo_move_up_of_first_children_into_previous_block () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let uuid_of = seed_outline () in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:move-blocks-up-down [[%s %s] true]]]"
              (uuid_lit (uuid_of "b1")) (uuid_lit (uuid_of "b2"))));
      check "moved into a"
        (outline "outline 1"
        = "(\"outline 1\" (\"a\" \"b1\" \"b2\") \"b\" \"c\")");
      check "undo map" (undo_is_map ());
      check "restored" (outline "outline 1" = outline_1_start))

(* cljs undo-move-down-of-last-children-into-next-embed-test *)
let test_undo_move_down_of_last_children_into_next_embed () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let uuid_of = seed_outline () in
      embed_block uuid_of "c" "d";
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:move-blocks-up-down [[%s %s] false]]]"
              (uuid_lit (uuid_of "b1")) (uuid_lit (uuid_of "b2"))));
      check "moved under embed"
        (outline "outline 2" = "(\"outline 2\" (\"d\" \"b1\" \"b2\"))");
      check "undo map" (undo_is_map ());
      check "outline 1 restored"
        (outline "outline 1" = outline_1_start);
      check "outline 2 d only" (outline "outline 2" = "(\"outline 2\" \"d\")"))

(* cljs undo-move-up-of-first-children-into-previous-embed-test *)
let test_undo_move_up_of_first_children_into_previous_embed () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let uuid_of = seed_outline () in
      embed_block uuid_of "a" "d";
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:move-blocks-up-down [[%s %s] true]]]"
              (uuid_lit (uuid_of "b1")) (uuid_lit (uuid_of "b2"))));
      check "moved under embed"
        (outline "outline 2" = "(\"outline 2\" (\"d\" \"b1\" \"b2\"))");
      check "undo map" (undo_is_map ());
      check "outline 1 restored"
        (outline "outline 1" = outline_1_start);
      check "outline 2 d only" (outline "outline 2" = "(\"outline 2\" \"d\")"))

(* cljs undo-delete-of-property-valued-on-itself-restores-property-test *)
let test_undo_delete_of_property_valued_on_itself_restores_property () =
  with_worker_conns (fun () ->
      let conn = conn () in
      ignore
        (apply_ops_edn conn
           "[[:upsert-property [:user.property/undo-self-rating {:logseq.property/type :number} {:property-name \"undo-self-rating\"}]]]");
      let property_uuid =
        match
          entity_of_ident (db_of conn) "user.property/undo-self-rating"
        with
        | Some e -> ent_uuid_of e
        | None -> failwith "property missing"
      in
      Undo_redo.clear_history test_repo;
      ignore
        (apply_ops_edn conn
           (Printf.sprintf
              "[[:set-block-property [%s :user.property/undo-self-rating 1]]]"
              (uuid_lit property_uuid)));
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:delete-page [%s {}]]]"
              (uuid_lit property_uuid)));
      check "property gone"
        (entity_of_ident (db_of conn) "user.property/undo-self-rating"
        = None);
      check "undo map" (undo_is_map ());
      (match
         entity_of_ident (db_of conn) "user.property/undo-self-rating"
       with
       | Some property ->
           check "uuid kept" (ent_uuid_of property = property_uuid);
           check "value 1"
             (match
                Ldb.ref_ent property "user.property/undo-self-rating"
              with
              | Some vb ->
                  Ldb.value vb "logseq.property/value" = Some (Int64 1L)
              | None -> false)
       | None -> check "property restored" false);
      check "undo 2 map" (undo_is_map ());
      match
        entity_of_ident (db_of conn) "user.property/undo-self-rating"
      with
      | Some property ->
          check "uuid kept 2" (ent_uuid_of property = property_uuid);
          check "value cleared"
            (Ldb.ref_ent property "user.property/undo-self-rating" = None)
      | None -> check "property restored 2" false)

(* cljs undo-upsert-property-one-to-many-with-values-does-not-revert-cardinality-test *)
let test_undo_upsert_property_one_to_many_with_values () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let _p, _par, child_uuid = seed_page_parent_child () in
      let property_id = "user.property/undo-note" in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf
              "[[:upsert-property [:%s {:logseq.property/type :default :db/cardinality :one} {:property-name \"note\"}]]]"
              property_id));
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:set-block-property [%s :%s \"text 1\"]]]"
              (uuid_lit child_uuid) property_id));
      Undo_redo.clear_history test_repo;
      ignore
        (apply_ops_edn conn
           (Printf.sprintf
              "[[:upsert-property [:%s {:logseq.property/type :default :db/cardinality :many} {}]]]"
              property_id));
      let db = db_of conn in
      check "cardinality many"
        (match entity_of_ident db property_id with
         | Some e ->
             Ldb.value e "db/cardinality"
             = Some (Keyword "db.cardinality/many")
         | None -> false);
      check "child value is a set"
        (match ent_at_uuid db child_uuid with
         | Some e -> attr_is_set e property_id
         | None -> false);
      (match latest_undo_history_data () with
       | Some data ->
           (match data_uuid "db-sync/tx-id" data with
            | Some tx_id -> poison_history_tx_order tx_id
            | None -> ())
       | None -> Alcotest.fail "no undo history data");
      check "a no-op schema inverse cannot create a redo"
        (Wire.get "applied?" (Undo_redo.undo test_repo) = Some (Wire.Bool false));
      let db = db_of conn in
      check "cardinality still many after undo"
        (match entity_of_ident db property_id with
         | Some e ->
             Ldb.value e "db/cardinality"
             = Some (Keyword "db.cardinality/many")
         | None -> false);
      (match ent_at_uuid db child_uuid with
       | Some e ->
           check "value still a set" (attr_is_set e property_id);
           check "value titles"
             (property_value_titles db e property_id = [ "text 1" ])
       | None -> check "child found" false);
      check "no phantom redo"
        (Undo_redo.redo test_repo = Undo_redo.empty_stack_result ~undo:false);
      check "cardinality many after redo"
        (match entity_of_ident (db_of conn) property_id with
         | Some e ->
             Ldb.value e "db/cardinality"
             = Some (Keyword "db.cardinality/many")
         | None -> false))

(* cljs undo-upsert-property-one-to-many-with-choices-does-not-revert-cardinality-test *)
let test_undo_upsert_property_one_to_many_with_choices () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let _p, _par, child_uuid = seed_page_parent_child () in
      let property_id = "user.property/undo-status" in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf
              "[[:upsert-property [:%s {:logseq.property/type :default :db/cardinality :one} {:property-name \"status\"}]]]"
              property_id));
      ignore
        (apply_ops_edn conn
           (Printf.sprintf
              "[[:upsert-closed-value [:%s {:value \"active\"}]]]"
              property_id));
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:set-block-property [%s :%s \"active\"]]]"
              (uuid_lit child_uuid) property_id));
      Undo_redo.clear_history test_repo;
      ignore
        (apply_ops_edn conn
           (Printf.sprintf
              "[[:upsert-property [:%s {:logseq.property/type :default :db/cardinality :many} {}]]]"
              property_id));
      check "cardinality many"
        (match entity_of_ident (db_of conn) property_id with
         | Some e ->
             Ldb.value e "db/cardinality"
             = Some (Keyword "db.cardinality/many")
         | None -> false);
      (match latest_undo_history_data () with
       | Some data ->
           (match data_uuid "db-sync/tx-id" data with
            | Some tx_id -> poison_history_tx_order tx_id
            | None -> ())
       | None -> Alcotest.fail "no undo history data");
      check "refuse schema narrowing"
        (Wire.get "reason" (Undo_redo.undo test_repo) = Some (Wire.Keyword "history-conflict"));
      check "cardinality still many after undo"
        (match entity_of_ident (db_of conn) property_id with
         | Some e ->
             Ldb.value e "db/cardinality"
             = Some (Keyword "db.cardinality/many")
         | None -> false);
      check "child value still a set"
        (match ent_at_uuid (db_of conn) child_uuid with
         | Some e -> attr_is_set e property_id
         | None -> false))

(* cljs undo-delete-of-tag-renamed-to-page-title-restores-tag-test *)
let test_undo_delete_of_tag_renamed_to_page_title_restores_tag () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let tag_uuid =
        match
          apply_ops_edn conn
            "[[:create-page [\"undo tag topic\" {:class? true :redirect? false :split-namespace? true :tags ()}]]]"
        with
        | Wire.Array [ _; Wire.Uuid u ] -> u
        | Wire.Array [ _; Wire.String u ] -> u
        | _ -> (
            match
              Db_test_util.find_page_by_title (db_of conn) "undo tag topic"
            with
            | Some e -> ent_uuid_of e
            | None -> Alcotest.fail "create-page returned no uuid")
      in
      let tag_ident =
        Option.bind (ent_at_uuid (db_of conn) tag_uuid) ent_ident
      in
      Undo_redo.clear_history test_repo;
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:rename-page [%s \"page 1\"]]]"
              (uuid_lit tag_uuid)));
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:delete-page [%s {}]]]" (uuid_lit tag_uuid)));
      check "tag gone" (ent_at_uuid (db_of conn) tag_uuid = None);
      check "2 undos" (List.length (undo_all ()) = 2);
      match ent_at_uuid (db_of conn) tag_uuid with
      | Some tag ->
          check "is class" (Ldb.is_class tag);
          check "title" (ent_title_of tag = Some "undo tag topic");
          check "ident" (ent_ident tag = tag_ident)
      | None -> check "tag restored" false)

(* cljs replay-create-page-titled-like-property-creates-page-test *)
let test_replay_create_page_titled_like_property_creates_page () =
  with_worker_conns (fun () ->
      let conn = conn () in
      ignore
        (apply_ops_edn conn
           "[[:upsert-property [:user.property/undo-replay-rating {:logseq.property/type :number} {:property-name \"undo replay rating\"}]]]");
      let page_uuid = Uuid_gen.uuid () in
      let result =
        Sync_replay.replay_canonical_outliner_op conn
          (Wire.Array
             [ Wire.Keyword "create-page"
             ; Wire.Array
                 [ Wire.String "undo replay rating"
                 ; Wire.Map
                     [ (Wire.Keyword "uuid", Wire.Uuid page_uuid)
                     ; (Wire.Keyword "redirect?", Wire.Bool false)
                     ; (Wire.Keyword "split-namespace?", Wire.Bool true)
                     ; (Wire.Keyword "tags", Wire.List []) ] ] ])
          ~repo:test_repo
      in
      (match result with
       | Some (Wire.Array [ _; Wire.Uuid u ]) ->
           check "replay returned uuid" (u = page_uuid)
       | Some (Wire.Array [ _; Wire.String u ]) ->
           check "replay returned uuid" (u = page_uuid)
       | _ -> check "replay returned uuid" false);
      (match ent_at_uuid (db_of conn) page_uuid with
       | Some page ->
           check "title"
             (Ldb.string_value page "block/title"
             = Some "undo replay rating");
           check "not property" (not (Ldb.is_property page))
       | None -> check "page created" false);
      check "property intact"
        (match
           entity_of_ident (db_of conn) "user.property/undo-replay-rating"
         with
         | Some e -> Ldb.is_property e
         | None -> false))

(* cljs seed-inner-ref-graph! — adds the node property "related"
   (cardinality many), page "refs 1" with blocks a, b (children b1, b2),
   c, page "refs 2" with blocks d and tmpl (tagged Template, child "tmpl
   child"), and a journal with block e. Clears history and returns a fn
   from a block title to its uuid. *)
let seed_inner_ref_graph () : string -> string =
  let conn = conn () in
  let open Db_test_util in
  let options =
    { default_options with
      properties =
        [ ( "related"
          , { default_property with
              p_type = "node"; p_cardinality_many = true } ) ]
    ; pages_and_blocks =
        [ { page = { default_page with pg_title = Some "refs 1" }
          ; blocks =
              [ { default_block with b_title = Some "a" }
              ; { default_block with
                  b_title = Some "b"
                ; b_children =
                    [ { default_block with b_title = Some "b1" }
                    ; { default_block with b_title = Some "b2" } ] }
              ; { default_block with b_title = Some "c" } ] }
        ; { page = { default_page with pg_title = Some "refs 2" }
          ; blocks =
              [ { default_block with b_title = Some "d" }
              ; { default_block with
                  b_title = Some "tmpl"
                ; b_tags = [ "logseq.class/Template" ]
                ; b_children =
                    [ { default_block with b_title = Some "tmpl child" } ] }
              ] }
        ; { page = { default_page with pg_journal = Some 20260925 }
          ; blocks = [ { default_block with b_title = Some "e" } ] } ] }
  in
  let init_tx, block_props_tx = Db_test_util.build_blocks_tx options in
  Db_test_util.transact_maps conn init_tx;
  if block_props_tx <> [] then
    Db_test_util.transact_maps conn block_props_tx;
  Undo_redo.clear_history test_repo;
  fun title ->
    match Db_test_util.find_block_by_content (db_of conn) title with
    | Some e -> ent_uuid_of e
    | None -> failwith ("seeded block missing: " ^ title)

(* cljs related-ident *)
let related_ident conn : string =
  match Db_test_util.find_page_by_title (db_of conn) "related" with
  | Some e -> (
      match ent_ident e with
      | Some i -> i
      | None -> failwith "related has no ident")
  | None -> failwith "related property missing"

(* cljs add-x-pointing-at-y! — adds top-level blocks x, y to the page
   page-id, x's "related" pointing at y. Returns (x-uuid, y-uuid) *)
let add_x_pointing_at_y conn page_id related : string * string =
  let x_uuid = Uuid_gen.uuid () and y_uuid = Uuid_gen.uuid () in
  ignore
    (apply_ops_edn conn
       (Printf.sprintf
          "[[:insert-blocks [[{:block/uuid %s :block/title \"x\"} {:block/uuid %s :block/title \"y\"}] %d {:sibling? false :keep-uuid? true}]]]"
          (uuid_lit x_uuid) (uuid_lit y_uuid) page_id));
  let y_id =
    match ent_at_uuid (db_of conn) y_uuid with
    | Some e -> e.id
    | None -> failwith "y block missing"
  in
  ignore
    (apply_ops_edn conn
       (Printf.sprintf "[[:set-block-property [%s :%s %d]]]"
          (uuid_lit x_uuid) related y_id));
  (x_uuid, y_uuid)

(* uuids of the blocks a ref-typed attr points at *)
let ref_value_uuids db (e : entity) (a : attr) : string list =
  List.filter_map
    (fun (v : value) ->
       match v with
       | Ref id ->
           Option.map ent_uuid_of (Datascript.entity db (Entity_id id))
       | _ -> None)
    (Ldb.values e a)

(* cljs page-tree — the page titled page-title and its blocks, as nested
   titles: a leaf is its title, a node is (title, children) *)
type title_tree = T of string * title_tree list

let page_tree db page_title : title_tree option =
  let rec node (e : entity) : title_tree =
    let children = Ldb.sort_by_order (Ldb.ref_ents e "block/_parent") in
    T
      ( Option.value (ent_title_of e) ~default:""
      , List.map node children )
  in
  Option.map node (Db_test_util.find_page_by_title db page_title)

(* cljs undo-delete-of-blocks-referring-to-each-other-test *)
let test_undo_delete_of_blocks_referring_to_each_other () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let uuid_of = seed_inner_ref_graph () in
      let related = related_ident conn in
      let b1_id =
        match ent_at_uuid (db_of conn) (uuid_of "b1") with
        | Some e -> e.id
        | None -> failwith "b1 missing"
      in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:set-block-property [%s :%s %d]]]"
              (uuid_lit (uuid_of "a")) related b1_id));
      let a_uuid = uuid_of "a"
      and b_uuid = uuid_of "b"
      and b1_uuid = uuid_of "b1" in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:delete-blocks [[%s %s] {}]]]"
              (uuid_lit a_uuid) (uuid_lit b_uuid)));
      let trimmed = Some (T ("refs 1", [ T ("c", []) ]))
      and restored =
        Some
          (T
             ( "refs 1"
             , [ T ("a", [])
               ; T ("b", [ T ("b1", []); T ("b2", []) ])
               ; T ("c", []) ] ))
      in
      let a_related () =
        match ent_at_uuid (db_of conn) a_uuid with
        | Some a -> ref_value_uuids (db_of conn) a related = [ b1_uuid ]
        | None -> false
      in
      check "refs 1 trimmed" (page_tree (db_of conn) "refs 1" = trimmed);
      let undo_result = Undo_redo.undo test_repo in
      check "undo map"
        (match undo_result with Wire.Map _ -> true | _ -> false);
      check "applied" (Wire.get "editor-cursors" undo_result <> None);
      check "refs 1 restored" (page_tree (db_of conn) "refs 1" = restored);
      check "a related -> b1" (a_related ());
      check "redo map"
        (match Undo_redo.redo test_repo with
         | Wire.Map _ -> true
         | _ -> false);
      check "refs 1 trimmed again"
        (page_tree (db_of conn) "refs 1" = trimmed);
      check "undo map 2"
        (match Undo_redo.undo test_repo with
         | Wire.Map _ -> true
         | _ -> false);
      check "refs 1 restored again"
        (page_tree (db_of conn) "refs 1" = restored);
      check "a related -> b1 again" (a_related ()))

(* cljs undo-delete-of-template-and-its-applied-copy-test *)
let test_undo_delete_of_template_and_its_applied_copy () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let uuid_of = seed_inner_ref_graph () in
      let tmpl_uuid = uuid_of "tmpl" and e_uuid = uuid_of "e" in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:apply-template [%s %s {:sibling? false}]]]"
              (uuid_lit tmpl_uuid) (uuid_lit e_uuid)));
      let tmpl_id =
        match ent_at_uuid (db_of conn) tmpl_uuid with
        | Some e -> e.id
        | None -> failwith "tmpl missing"
      in
      let copy_uuid =
        match
          Seq.uncons
            (datoms (db_of conn) Avet ~a:"logseq.property/used-template"
               ~v:(Ref tmpl_id) ())
        with
        | Some (d, _) -> (
            match Datascript.entity (db_of conn) (Entity_id d.e) with
            | Some copy -> ent_uuid_of copy
            | None -> failwith "copy missing")
        | None -> failwith "no used-template datom"
      in
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:delete-blocks [[%s %s] {}]]]"
              (uuid_lit copy_uuid) (uuid_lit tmpl_uuid)));
      check "refs 2 trimmed"
        (page_tree (db_of conn) "refs 2"
         = Some (T ("refs 2", [ T ("d", []) ])));
      let undo_result = Undo_redo.undo test_repo in
      check "undo map"
        (match undo_result with Wire.Map _ -> true | _ -> false);
      check "applied" (Wire.get "editor-cursors" undo_result <> None);
      check "refs 2 restored"
        (page_tree (db_of conn) "refs 2"
         = Some
             (T
                ( "refs 2"
                , [ T ("d", [])
                  ; T ("tmpl", [ T ("tmpl child", []) ]) ] )));
      match ent_at_uuid (db_of conn) copy_uuid with
      | Some copy ->
          check "copy parent is e"
            (match Ldb.ref_ent copy "block/parent" with
             | Some p -> ent_uuid_of p = e_uuid
             | None -> false);
          check "copy used-template is tmpl"
            (match Ldb.ref_ent copy "logseq.property/used-template" with
             | Some t -> ent_uuid_of t = tmpl_uuid
             | None -> false)
      | None -> check "copy restored" false)

(* cljs full-undo-stack-keeps-newest-entries-test *)
let test_full_undo_stack_keeps_newest_entries () =
  with_worker_conns (fun () ->
      Undo_redo.clear_history test_repo;
      let conn = conn () in
      let _, _, child_uuid = seed_page_parent_child () in
      let title () =
        match ent_at_uuid (db_of conn) child_uuid with
        | Some e -> Option.value (ent_title_of e) ~default:""
        | None -> ""
      in
      let prev_max = !Undo_redo.max_stack_length in
      Undo_redo.max_stack_length := 10;
      Fun.protect
        ~finally:(fun () -> Undo_redo.max_stack_length := prev_max)
        (fun () ->
           for i = 1 to 12 do
             save_block_title conn child_uuid (Printf.sprintf "v%d" i)
           done;
           check "7 undo ops"
             (List.length (Undo_redo.entries Undo_redo.undo_ops test_repo) = 7);
           let titles =
             List.init 7 (fun _ ->
                 ignore (Undo_redo.undo test_repo);
                 title ())
           in
           check "undos step back"
             (titles = [ "v11"; "v10"; "v9"; "v8"; "v7"; "v6"; "v5" ]);
           check "empty stack"
             (Undo_redo.undo test_repo
              = Undo_redo.empty_stack_result ~undo:true)))

(* cljs undo-delete-of-today-page-with-blocks-referring-to-each-other-test *)
let test_undo_delete_of_today_page_with_blocks_referring_to_each_other () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _uuid_of = seed_inner_ref_graph () in
      let related = related_ident conn in
      let today_day =
        Date_time_util.ms_to_journal_day (Time.epoch_ms_to_int64 (Time.now ()))
      in
      let today_title =
        let journal =
          Option.get (entity_of_ident (db_of conn) "logseq.class/Journal")
        in
        let fmt =
          Option.value
            (Ldb.string_value journal "logseq.property.journal/title-format")
            ~default:"MMM do, yyyy"
        in
        Date_time_util.int_to_journal_title today_day fmt
      in
      let today_page_uuid =
        match
          apply_ops_edn conn
            (Printf.sprintf
               "[[:create-page [%s {:today-journal? true :redirect? false :split-namespace? true :tags ()}]]]"
               (qstr today_title))
        with
        | Wire.Array [ _; Wire.Uuid u ] -> u
        | Wire.Array [ _; Wire.String u ] -> u
        | _ -> (
            match Db_test_util.find_page_by_title (db_of conn) today_title with
            | Some e -> ent_uuid_of e
            | None -> Alcotest.fail "today page create returned no uuid")
      in
      let today_page_id =
        match ent_at_uuid (db_of conn) today_page_uuid with
        | Some e -> e.id
        | None -> failwith "today page missing"
      in
      let x_uuid, y_uuid =
        add_x_pointing_at_y conn today_page_id related
      in
      Undo_redo.clear_history test_repo;
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:delete-page [%s {}]]]"
              (uuid_lit today_page_uuid)));
      check "x deleted" (ent_at_uuid (db_of conn) x_uuid = None);
      let undo_result = Undo_redo.undo test_repo in
      check "undo map"
        (match undo_result with Wire.Map _ -> true | _ -> false);
      check "applied" (Wire.get "editor-cursors" undo_result <> None);
      check "x related -> y"
        (match ent_at_uuid (db_of conn) x_uuid with
         | Some x -> ref_value_uuids (db_of conn) x related = [ y_uuid ]
         | None -> false))

(* cljs undo-delete-of-tag-page-with-blocks-referring-to-each-other-test *)
let test_undo_delete_of_tag_page_with_blocks_referring_to_each_other () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _uuid_of = seed_inner_ref_graph () in
      let related = related_ident conn in
      let class_uuid =
        match
          apply_ops_edn conn
            "[[:create-page [\"undo inner refs tag\" {:class? true :redirect? false :split-namespace? true :tags ()}]]]"
        with
        | Wire.Array [ _; Wire.Uuid u ] -> u
        | Wire.Array [ _; Wire.String u ] -> u
        | _ -> (
            match
              Db_test_util.find_page_by_title (db_of conn)
                "undo inner refs tag"
            with
            | Some e -> ent_uuid_of e
            | None -> Alcotest.fail "class create returned no uuid")
      in
      let class_id =
        match ent_at_uuid (db_of conn) class_uuid with
        | Some e -> e.id
        | None -> failwith "class page missing"
      in
      let x_uuid, y_uuid = add_x_pointing_at_y conn class_id related in
      Undo_redo.clear_history test_repo;
      ignore
        (apply_ops_edn conn
           (Printf.sprintf "[[:delete-page [%s {}]]]" (uuid_lit class_uuid)));
      check "class deleted" (ent_at_uuid (db_of conn) class_uuid = None);
      let undo_result = Undo_redo.undo test_repo in
      check "undo map"
        (match undo_result with Wire.Map _ -> true | _ -> false);
      check "applied" (Wire.get "editor-cursors" undo_result <> None);
      check "class restored"
        (ent_at_uuid (db_of conn) class_uuid <> None);
      check "x related -> y"
        (match ent_at_uuid (db_of conn) x_uuid with
         | Some x -> ref_value_uuids (db_of conn) x related = [ y_uuid ]
         | None -> false))

(* The SDK sends one apply-outliner-ops request with empty options. Its
   first write declares the property and assigns the value together. *)
let test_background_title_change () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _, _, child = seed_page_parent_child () in
      save_block_title conn child "edited";
      let history = Undo_redo.referenced_history_tx_ids test_repo in
      let write title =
        let id = Uuid_gen.uuid () in
        let ops = edn_wire (Printf.sprintf
            "[[:save-block [{:block/uuid %s :block/title %S} {}]]]" (uuid_lit child) title) in
        ignore (Outliner_op.apply_ops conn ops (Wire.Map [Wire.keyword "db-sync/tx-id", Wire.Uuid id]));
        let row = Option.get (Sync_client_op.get_local_tx_entry test_repo id) in
        check "background change can sync and recover"
          (row.forward_outliner_ops <> [] && Wire.as_seq row.reversed_tx <> []);
        check "only the user edit is on the stack"
          (List.length history = 1 && Undo_redo.referenced_history_tx_ids test_repo = history)
      in
      write "automated";
      write "edited";
      check "returning to the same value still invalidates the user edit"
        (Wire.get "reason" (Undo_redo.undo test_repo) = Some (Wire.Keyword "history-conflict"));
      check "latest value survives"
        (Option.bind (ent_at_uuid (db_of conn) child) ent_title_of = Some "edited");
      check "no phantom redo" (Undo_redo.redo test_repo = Undo_redo.empty_stack_result ~undo:false))

let test_plugin_property () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _, _, child = seed_page_parent_child () in
      let ident = "plugin.property.calendar/priority" in
      let value () = Ldb.value (Option.get (ent_at_uuid (db_of conn) child)) ident in
      let write ops = ignore (Outliner_op.apply_ops conn (edn_wire ops) (Wire.Map [])) in
      let assign value = Printf.sprintf "[[:set-block-property [%s :%s %S]]]" (uuid_lit child) ident value in
      Undo_redo.clear_history test_repo;
      write (Printf.sprintf
        "[[:upsert-property [:%s {:logseq.property/type :string :db/cardinality :db.cardinality/one} {:property-name \"Priority\"}]] [:set-block-property [%s :%s \"first\"]]]"
        ident (uuid_lit child) ident);
      check "plugin value assigned" (value () = Some (String "first"));
      let empty () = check "SDK actions stay out of user history"
          (Undo_redo.referenced_history_tx_ids test_repo = []) in
      empty ();
      write (assign "second");
      empty ();
      write (Printf.sprintf "[[:remove-block-property [%s :%s]]]" (uuid_lit child) ident);
      check "background removal applied" (value () = None);
      empty ();
      write (assign "background");
      ignore (apply_ops_edn conn (assign "manual"));
      ignore (Undo_redo.undo test_repo);
      check "only the manual change is undone" (value () = Some (String "background"));
      ignore (Undo_redo.redo test_repo);
      check "manual change can be redone" (value () = Some (String "manual"));
      ignore (Undo_redo.undo test_repo);
      write (assign "plugin update");
      check "the plugin invalidates a stale user redo"
        (Wire.get "reason" (Undo_redo.redo test_repo) = Some (Wire.Keyword "history-conflict"));
      check "latest plugin value survives" (value () = Some (String "plugin update"));
      check "the definition is still present" (entity_of_ident (db_of conn) ident <> None))

let test_unknown_history_step () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _, _, child = seed_page_parent_child () in
      let id = Uuid_gen.uuid () in
      Undo_redo.clear_history test_repo;
      save_block_title ~tx_id:id conn child "keep";
      let entry = Option.get (Sync_client_op.get_local_tx_entry test_repo id) in
      ignore (Sync_client_op.upsert_local_tx_entry test_repo ~tx_id:id
        ~outliner_op:entry.outliner_op ~undo_redo:entry.undo_redo
        ~forward_outliner_ops:entry.forward_outliner_ops
        ~inferred_outliner_ops:false ~normalized_tx_data:entry.tx
        ~reversed_tx_data:(Wire.Array (Wire.as_seq entry.reversed_tx @ [edn_wire "[:future-operation [{} {}]]"])) ());
      check "stop before applying any step"
        (Wire.get "applied?" (Undo_redo.undo test_repo) = Some (Wire.Bool false));
      check "known part was not applied" (Option.bind (ent_at_uuid (db_of conn) child) ent_title_of = Some "keep");
      check "no redo for an unapplied action" (Undo_redo.redo test_repo = Undo_redo.empty_stack_result ~undo:false);
      check "original payload retained" (Sync_client_op.get_local_tx_entry test_repo id <> None))

let test_page_recycling_refuses_partial_batch () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _, _, child = seed_page_parent_child () in
      let opts = edn_wire (Printf.sprintf
        "{:additional-tx [[:db/add [:block/uuid %s] :block/title \"changed\"]]}"
        (uuid_lit child)) in
      ignore (apply_user_ops conn
        (edn_wire "[[:create-page [\"combined\" {:redirect? false}]]]") opts);
      let before = db_of conn in
      check "batch created the page" (Db_test_util.find_page_by_title before "combined" <> None);
      check "batch edited the child" (Option.bind (ent_at_uuid before child) ent_title_of = Some "changed");
      let result = Undo_redo.undo test_repo in
      check "refuse instead of recycling only the page"
        (Wire.get "reason" result = Some (Wire.Keyword "history-conflict"));
      check "both effects remain" (db_of conn == before);
      check "no redo" (Undo_redo.entries Undo_redo.redo_ops test_repo = []))

let test_redo_refuses_original_transaction () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _, _, child = seed_page_parent_child () in
      save_block_title conn child "changed";
      let id = Option.get (Option.bind (latest_undo_history_data ()) (data_uuid "db-sync/tx-id")) in
      let before = db_of conn in
      check "redo must invert an actual undo"
        (Sync_replay.apply_history_action test_repo id false [] = Error "history-conflict");
      check "no compensation published" (db_of conn == before))

let test_history_ignores_upload_payloads () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let _, _, child = seed_page_parent_child () in
      let title () = Option.bind (ent_at_uuid (db_of conn) child) ent_title_of in
      let initial = title () in
      save_block_title conn child "changed";
      Sqlite.exec (client_ops_conn ()) ~bind:[||]
        ~sql:"update client_ops set inverse_outliner_ops = 'invalid transit' where kind = 'tx'";
      for _ = 1 to 3 do
        corrupt_upload_payloads ();
        ignore (Undo_redo.undo test_repo);
        check "undo without decoding upload payloads" (title () = initial);
        corrupt_upload_payloads ();
        ignore (Undo_redo.redo test_repo);
        check "redo from committed compensation" (title () = Some "changed")
      done)

let with_history_pipeline f =
  with_worker_conns (fun () ->
      let previous = !Db_tx.transact_pipeline_fn in
      Db_tx.transact_pipeline_fn := Some Worker_pipeline.transact_pipeline;
      Fun.protect ~finally:(fun () -> Db_tx.transact_pipeline_fn := previous)
        (fun () -> f (conn ())))

let test_redo_paste_preserves_class_template () =
  with_history_pipeline (fun conn ->
      let template, _, _, target = setup_template conn in
      ignore (transact_conn conn
        [Add (Lookup_ref ("block/uuid", Uuid template), "logseq.property/template-applied-to",
              Ref_to (Ident "logseq.class/Task"))]);
      Undo_redo.clear_history test_repo;
      let pasted = Uuid_gen.uuid () in
      let ops = edn_wire (Printf.sprintf
          "[[:insert-blocks [[{:block/uuid %s :block/title \"pasted\" :block/tags #{:logseq.class/Task}}] %s {:sibling? true :keep-uuid? true}]]]"
          (uuid_lit pasted) (uuid_lit target)) in
      ignore (apply_user_ops conn (normalize_ops (db_of conn) ops) (edn_wire "{:outliner-op :paste}"));
      let subtree () =
        let block = Option.get (ent_at_uuid (db_of conn) pasted) in
        match Ldb.get_children block with
        | [a] ->
            (match Ldb.get_children a with
             | [b] when ent_title_of a = Some "a" && ent_title_of b = Some "b"
                        && Ldb.get_children b = [] -> [ent_uuid_of a; ent_uuid_of b]
             | _ -> Alcotest.fail "expected one nested template child b")
        | children -> Alcotest.failf "expected one template child a, found %d" (List.length children)
      in
      let generated = subtree () in
      for _ = 1 to 2 do
        ignore (Undo_redo.undo test_repo);
        List.iter (fun id -> check "undo removes the entire paste"
            (ent_at_uuid (db_of conn) id = None)) (pasted :: generated);
        ignore (Undo_redo.redo test_repo);
        Alcotest.(check (list string)) "redo preserves generated UUIDs" generated (subtree ())
      done)

let test_redo_preserves_property_history () =
  with_history_pipeline (fun conn ->
      let _, _, child = seed_page_parent_child () in
      let history () =
        let block = Option.get (ent_at_uuid (db_of conn) child) in
        Ldb.ref_ents block "logseq.property.history/_block" |> List.map ent_uuid_of
      in
      ignore (apply_ops_edn conn (Printf.sprintf
        "[[:set-block-property [%s :logseq.property/status :logseq.property/status.todo]]]"
        (uuid_lit child)));
      let original = history () in
      check "one original status event" (List.length original = 1);
      for _ = 1 to 2 do
        ignore (Undo_redo.undo test_repo);
        check "undo removes status history" (history () = []);
        ignore (Undo_redo.redo test_repo);
        Alcotest.(check (list string)) "redo restores only the original event" original (history ())
      done)


(* ---------- current-master undo/redo regression tests ---------- *)

let rr_check_map label result =
  match result with
  | Wire.Map kvs when wire_get "applied?" kvs <> Some (Wire.Bool false) ->
      check label true
  | other ->
      Alcotest.failf "%s: %s" label
        (try Ds_wire.edn_of_transit other with _ -> "<unprintable result>")

let rr_apply conn ops = ignore (apply_ops_edn conn ops)

let rr_page conn title = Db_test_util.find_page_by_title (db_of conn) title

let rr_recycled_page conn title =
  match rr_page conn title with
  | Some e -> Ldb.recycled e
  | None -> false

let rr_title conn uuid = Option.bind (ent_at_uuid (db_of conn) uuid) ent_title_of

let rr_ms_value = function
  | Int64 n -> Some n
  | Float f -> Some (Int64.of_float f)
  | Instant n -> Some n
  | _ -> None

let rr_attr_ms conn uuid attr =
  Option.bind (ent_at_uuid (db_of conn) uuid) (fun e ->
      Option.bind (Ldb.value e attr) rr_ms_value)

let rr_status_ident conn uuid =
  match ent_at_uuid (db_of conn) uuid with
  | Some e -> (
      match Ldb.ref_ent e "logseq.property/status" with
      | Some status -> ent_ident status
      | None -> None)
  | None -> None

let rr_create_class conn title =
  rr_apply conn
    (Printf.sprintf
       "[[:create-page [%s {:class? true :redirect? false :split-namespace? true :tags ()}]]]"
       (qstr title));
  match rr_page conn title with
  | Some e -> (e, Option.get (ent_ident e))
  | None -> Alcotest.fail ("class missing: " ^ title)

let rr_insert_auto_template conn ~page_uuid ~template_uuid ~child_uuid =
  let page_id =
    match ent_at_uuid (db_of conn) page_uuid with
    | Some e -> e.id
    | None -> failwith "template page missing"
  in
  rr_apply conn
    (Printf.sprintf
       "[[:insert-blocks [[{:block/uuid %s :block/title \"auto template\" :block/tags #{:logseq.class/Template}} {:block/uuid %s :block/title \"auto-child\" :block/parent [:block/uuid %s]}] %d {:sibling? false :keep-uuid? true}]]]"
       (uuid_lit template_uuid) (uuid_lit child_uuid)
       (uuid_lit template_uuid) page_id)

let rr_auto_child_count conn parent_uuid =
  match ent_at_uuid (db_of conn) parent_uuid with
  | None -> 0
  | Some parent ->
      Ldb.get_children parent
      |> List.filter (fun child -> ent_title_of child = Some "auto-child")
      |> List.length

let rr_setup_tag_template conn prefix =
  let class_title = "AutoTag " ^ prefix in
  let class_entity, class_ident = rr_create_class conn class_title in
  let page_uuid, _, _ = seed_page_parent_child () in
  let template_uuid = Uuid_gen.uuid () in
  let template_child_uuid = Uuid_gen.uuid () in
  rr_insert_auto_template conn ~page_uuid ~template_uuid ~child_uuid:template_child_uuid;
  ignore
    (transact_conn conn
       [ Add
           ( Lookup_ref ("block/uuid", Uuid template_uuid)
           , "logseq.property/template-applied-to"
           , Ref_to (Entity_id class_entity.id) ) ]);
  (class_entity.id, class_ident, template_uuid, template_child_uuid)

(* master: redo-tag-template-auto-insert-does-not-duplicate-test *)
let test_redo_tag_template_auto_insert_does_not_duplicate () =
  with_history_pipeline (fun conn ->
      let class_id, _, _, _ = rr_setup_tag_template conn "redo" in
      let _, _, target_uuid = seed_page_parent_child () in
      Undo_redo.clear_history test_repo;
      rr_apply conn
        (Printf.sprintf
           "[[:set-block-property [%s :block/tags %d]]]"
           (uuid_lit target_uuid) class_id);
      check "tagging auto-inserts one child" (rr_auto_child_count conn target_uuid = 1);
      rr_check_map "undo tag insertion" (Undo_redo.undo test_repo);
      check "undo removes the auto-inserted child" (rr_auto_child_count conn target_uuid = 0);
      rr_check_map "redo tag insertion" (Undo_redo.redo test_repo);
      check "redo does not duplicate the auto-inserted child"
        (rr_auto_child_count conn target_uuid = 1))

(* master: redo-semantic-op-tag-template-auto-insert-test *)
let test_redo_semantic_op_tag_template_auto_insert () =
  with_history_pipeline (fun conn ->
      let _, class_ident, _, _ = rr_setup_tag_template conn "semantic" in
      let page_uuid, _, _ = seed_page_parent_child () in
      let inserted_uuid = Uuid_gen.uuid () in
      Undo_redo.clear_history test_repo;
      rr_apply conn
        (Printf.sprintf
           "[[:insert-blocks [[{:block/uuid %s :block/title \"inserted\" :block/tags #{:%s}}] %s {:sibling? false :keep-uuid? true}]]]"
           (uuid_lit inserted_uuid) class_ident (uuid_lit page_uuid));
      check "insert with tag auto-inserts one child" (rr_auto_child_count conn inserted_uuid = 1);
      rr_check_map "undo semantic insert" (Undo_redo.undo test_repo);
      check "undo removes the inserted block" (ent_at_uuid (db_of conn) inserted_uuid = None);
      rr_check_map "redo semantic insert" (Undo_redo.redo test_repo);
      check "redo regenerates exactly one template child"
        (rr_auto_child_count conn inserted_uuid = 1))

(* master: undo-rename-after-recycled-create-uses-old-title-test *)
let test_undo_rename_after_recycled_create_uses_old_title () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let page_uuid, _, _ = seed_page_parent_child () in
      Undo_redo.clear_history test_repo;
      rr_apply conn
        (Printf.sprintf
           "[[:save-block [{:block/uuid %s :block/title \"alpha\"} {}]]]"
           (uuid_lit page_uuid));
      rr_apply conn
        "[[:create-page [\"page 1\" {:redirect? false :split-namespace? true :tags ()}]]]";
      check "rename visible before undo" (rr_title conn page_uuid = Some "alpha");
      rr_check_map "undo create page" (Undo_redo.undo test_repo);
      check "created page is recycled" (rr_recycled_page conn "page 1");
      rr_check_map "undo rename" (Undo_redo.undo test_repo);
      check "rename undo reuses the old title"
        (rr_title conn page_uuid = Some "page 1"))

let rr_property_idents_titled conn title =
  Datascript.q_string (db_of conn)
    (Printf.sprintf
       "[:find ?ident :where [?p :block/title %s] [?p :db/ident ?ident]]"
       (qstr title))
  |> List.filter_map (function
       | [ Result_value (Keyword ident) ] -> Some ident
       | [ Result_value (String ident) ] -> Some ident
       | _ -> None)

(* master: undo-create-property-with-existing-name-removes-new-property-test *)
let test_undo_create_property_with_existing_name_removes_new_property () =
  with_worker_conns (fun () ->
      let conn = conn () in
      rr_apply conn
        "[[:upsert-property [nil {:logseq.property/type :number} {:property-name \"rating\"}]]]";
      check "original rating exists"
        (entity_of_ident (db_of conn) "user.property/rating" <> None);
      Undo_redo.clear_history test_repo;
      rr_apply conn
        "[[:upsert-property [nil {:logseq.property/type :number} {:property-name \"rating\"}]]]";
      let new_ident =
        match
          List.filter
            (fun ident -> ident <> "user.property/rating")
            (rr_property_idents_titled conn "rating")
        with
        | [ ident ] -> ident
        | [] -> Alcotest.fail "duplicate-name property did not get a new ident"
        | _ -> Alcotest.fail "multiple duplicate-name properties"
      in
      rr_check_map "undo duplicate property create" (Undo_redo.undo test_repo);
      check "undo removes only the new duplicate property"
        (entity_of_ident (db_of conn) new_ident = None);
      check "original rating survives"
        (entity_of_ident (db_of conn) "user.property/rating" <> None);
      Undo_redo.clear_history test_repo;
      rr_apply conn
        "[[:upsert-property [nil {:logseq.property/type :number} {:property-name \"alpha-property\"}]] [:upsert-property [nil {:logseq.property/type :number} {:property-name \"beta-property\"}]]]";
      rr_check_map "undo batched property create" (Undo_redo.undo test_repo);
      check "alpha property removed"
        (entity_of_ident (db_of conn) "user.property/alpha-property" = None);
      check "beta property removed"
        (entity_of_ident (db_of conn) "user.property/beta-property" = None);
      rr_check_map "redo batched property create" (Undo_redo.redo test_repo);
      check "alpha property restored"
        (Option.bind (entity_of_ident (db_of conn) "user.property/alpha-property") ent_title_of
        = Some "alpha-property");
      check "beta property restored"
        (Option.bind (entity_of_ident (db_of conn) "user.property/beta-property") ent_title_of
        = Some "beta-property"))

(* master: redo-created-class-restores-property-created-in-same-batch-test *)
let test_redo_created_class_restores_property_created_in_same_batch () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let class_uuid = Uuid_gen.uuid () in
      Undo_redo.clear_history test_repo;
      rr_apply conn
        (Printf.sprintf
           "[[:create-page [\"gamma class\" {:uuid %s :class? true :redirect? false}]] [:upsert-property [:user.property/delta {:logseq.property/type :number} {:property-name \"delta\"}]] [:class-add-property [%s :user.property/delta]]]"
           (uuid_lit class_uuid) (uuid_lit class_uuid));
      for _ = 1 to 2 do
        rr_check_map "undo class batch" (Undo_redo.undo test_repo);
        rr_check_map "redo class batch" (Undo_redo.redo test_repo);
        match ent_at_uuid (db_of conn) class_uuid with
        | Some tag ->
            check "class property restored exactly"
              (List.filter_map ent_ident
                 (Ldb.ref_ents tag "logseq.property.class/properties")
              = [ "user.property/delta" ])
        | None -> Alcotest.fail "created class missing after redo"
      done)

(* master: journal-format-changes-are-not-undoable-test *)
let test_journal_format_changes_are_not_undoable () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let create_options =
        { Db_test_util.default_options with
          pages_and_blocks =
            [ Db_test_util.
                { page = { Db_test_util.default_page with pg_journal = Some 20240102 }
                ; blocks = [] } ] }
      in
      let init_tx, block_props_tx = Db_test_util.build_blocks_tx create_options in
      Db_test_util.transact_maps conn init_tx;
      if block_props_tx <> [] then Db_test_util.transact_maps conn block_props_tx;
      let _, _, child_uuid = seed_page_parent_child () in
      Undo_redo.clear_history test_repo;
      save_block_title conn child_uuid "before format change";
      let journal_class_uuid =
        match entity_of_ident (db_of conn) "logseq.class/Journal" with
        | Some e -> ent_uuid_of e
        | None -> Alcotest.fail "missing Journal class"
      in
      List.iter
        (fun formatter ->
          rr_apply conn
            (Printf.sprintf
               "[[:set-block-property [%s :logseq.property.journal/title-format \"%s\"]]]"
               (uuid_lit journal_class_uuid) formatter))
        [ "yyyy-MM-dd"; "yyyy/MM/dd" ];
      let undo_count =
        match Undo_redo.get_debug_state test_repo with
        | Wire.Map fields -> (
            match wire_get "undo-ops" fields with
            | Some (Wire.List xs) -> List.length xs
            | _ -> -1)
        | _ -> -1
      in
      check "only the content edit is undoable" (undo_count = 1);
      rr_check_map "undo content edit" (Undo_redo.undo test_repo);
      check "content edit reverted"
        (rr_title conn child_uuid = Some "child");
      check "there is no journal-format undo entry"
        (Undo_redo.undo test_repo = Undo_redo.empty_stack_result ~undo:true);
      let journal_class =
        Option.get (entity_of_ident (db_of conn) "logseq.class/Journal")
      in
      check "journal format remains changed"
        (Ldb.string_value journal_class "logseq.property.journal/title-format"
         = Some "yyyy/MM/dd");
      match Ldb.get_journal_page_by_day (db_of conn) 20240102 with
      | Some journal ->
          check "journal title follows the live format"
            (Ldb.string_value journal "block/title" = Some "2024/01/02");
          check "journal name follows the live format"
            (Ldb.string_value journal "block/name" = Some "2024/01/02")
      | None -> Alcotest.fail "journal missing")

(* master: redo-create-namespaced-page-restores-uuid-test *)
let test_redo_create_namespaced_page_restores_uuid () =
  List.iter
    (fun classp ->
      with_worker_conns (fun () ->
          let conn = conn () in
          let prefix = if classp then "class-root" else "page-root" in
          let branch_title = "branch-" ^ prefix in
          let leaf_title = "leaf-" ^ prefix in
          let title = prefix ^ "/" ^ branch_title ^ "/" ^ leaf_title in
          rr_apply conn
            (Printf.sprintf
               "[[:create-page [%s {:redirect? false :split-namespace? true :class? %s :tags ()}]]]"
               (qstr title) (if classp then "true" else "false"));
          let page title =
            match Db_test_util.find_page_by_title (db_of conn) title with
            | Some e -> e
            | None -> Alcotest.failf "missing page %s" title
          in
          let parent = page prefix and branch = page branch_title and leaf = page leaf_title in
          let uuids = List.map ent_uuid_of [ parent; branch; leaf ] in
          let idents = List.map ent_ident [ parent; branch; leaf ] in
          for _ = 1 to 2 do
            rr_check_map "undo namespaced create" (Undo_redo.undo test_repo);
            rr_check_map "redo namespaced create" (Undo_redo.redo test_repo);
            let restored =
              List.map
                (fun uuid ->
                  match ent_at_uuid (db_of conn) uuid with
                  | Some e -> e
                  | None -> Alcotest.fail "namespaced page missing after redo")
                uuids
            in
            check "namespace uuids stable"
              (List.map ent_uuid_of restored = uuids);
            check "namespace idents stable"
              (List.map ent_ident restored = idents);
            check "namespace pages live"
              (List.for_all (fun e -> not (Ldb.recycled e)) restored);
            let parent', branch', leaf' =
              match restored with
              | [ p; b; l ] -> p, b, l
              | _ -> assert false
            in
            let child_parent_ids child =
              if classp then Ldb.ref_ids child "logseq.property.class/extends"
              else Ldb.ref_ids child "block/parent"
            in
            check "branch keeps parent relation"
              (List.mem parent'.id (child_parent_ids branch'));
            check "leaf keeps branch relation"
              (List.mem branch'.id (child_parent_ids leaf'))
          done))
    [ false; true ]

(* master: undo-create-page-with-new-tag-removes-tag-test *)
let test_undo_create_page_with_new_tag_removes_tag () =
  with_worker_conns (fun () ->
      let conn = conn () in
      let tag_uuid = Uuid_gen.uuid () in
      rr_apply conn
        (Printf.sprintf
           "[[:create-page [\"alpha\" {:redirect? false :split-namespace? true :tags [{:block/title \"Movie\" :block/name \"movie\" :block/uuid %s}]}]]]"
           (uuid_lit tag_uuid));
      let page =
        match Db_test_util.find_page_by_title (db_of conn) "alpha" with
        | Some e -> e
        | None -> Alcotest.fail "alpha page missing"
      in
      let tag =
        match ent_at_uuid (db_of conn) tag_uuid with
        | Some e -> e
        | None -> Alcotest.fail "new tag missing"
      in
      let tag_ident = ent_ident tag in
      rr_check_map "undo page create with new tag" (Undo_redo.undo test_repo);
      check "page recycled after undo" (rr_recycled_page conn "alpha");
      check "new tag removed after undo"
        (ent_at_uuid (db_of conn) tag_uuid = None);
      rr_check_map "redo page create with new tag" (Undo_redo.redo test_repo);
      let restored =
        match ent_at_uuid (db_of conn) (ent_uuid_of page) with
        | Some e -> e
        | None -> Alcotest.fail "alpha missing after redo"
      in
      let restored_tag =
        match ent_at_uuid (db_of conn) tag_uuid with
        | Some e -> e
        | None -> Alcotest.fail "tag missing after redo"
      in
      check "page restored" (not (Ldb.recycled restored));
      check "tag ident restored" (ent_ident restored_tag = tag_ident);
      check "page tag link restored"
        (List.mem tag_uuid
           (List.filter_map
              (fun e -> match Ldb.value e "block/uuid" with Some (Uuid u) -> Some u | _ -> None)
              (Ldb.ref_ents restored "block/tags"))))

(* master: redo-create-slash-title-page-restores-uuid-test *)
let test_redo_create_slash_title_page_restores_uuid () =
  with_worker_conns (fun () ->
      let conn = conn () in
      rr_apply conn
        "[[:create-page [\"2026/09/26\" {:redirect? false :split-namespace? false :tags ()}]]]";
      let created =
        match Db_test_util.find_page_by_title (db_of conn) "2026/09/26" with
        | Some e -> e
        | None -> Alcotest.fail "slash-title page missing"
      in
      let page_uuid = ent_uuid_of created in
      rr_check_map "undo slash-title page create" (Undo_redo.undo test_repo);
      check "slash-title page recycled" (rr_recycled_page conn "2026/09/26");
      rr_check_map "redo slash-title page create" (Undo_redo.redo test_repo);
      match Db_test_util.find_page_by_title (db_of conn) "2026/09/26" with
      | Some restored ->
          check "slash-title uuid restored" (ent_uuid_of restored = page_uuid);
          check "slash-title page restored" (not (Ldb.recycled restored))
      | None -> Alcotest.fail "slash-title page missing after redo")

(* master: undo-create-pages-sharing-namespace-restores-parent-test *)
let test_undo_create_pages_sharing_namespace_restores_parent () =
  with_worker_conns (fun () ->
      let conn = conn () in
      rr_apply conn
        "[[:create-page [\"a/b\" {:redirect? false :split-namespace? true :tags ()}]] \
          [:create-page [\"a/c\" {:redirect? false :split-namespace? true :tags ()}]]]";
      let page title =
        match Db_test_util.find_page_by_title (db_of conn) title with
        | Some e -> e
        | None -> Alcotest.failf "missing page %s" title
      in
      let a = page "a" in
      let a_parent_id =
        match Ldb.ref_ent a "block/parent" with
        | Some p -> p.id
        | None -> Alcotest.fail "namespace root parent missing"
      in
      rr_check_map "undo shared namespace creates" (Undo_redo.undo test_repo);
      check "namespace root recycled" (rr_recycled_page conn "a");
      check "first leaf recycled" (rr_recycled_page conn "b");
      check "second leaf recycled" (rr_recycled_page conn "c");
      rr_check_map "redo shared namespace creates" (Undo_redo.redo test_repo);
      let a = page "a" and b = page "b" and c = page "c" in
      check "shared namespace pages restored"
        (List.for_all (fun e -> not (Ldb.recycled e)) [ a; b; c ]);
      check "namespace root parent identity restored"
        (match Ldb.ref_ent a "block/parent" with
         | Some p -> p.id = a_parent_id
         | None -> false);
      check "first leaf keeps shared parent"
        (match Ldb.ref_ent b "block/parent" with
         | Some p -> p.id = a.id
         | None -> false);
      check "second leaf keeps shared parent"
        (match Ldb.ref_ent c "block/parent" with
         | Some p -> p.id = a.id
         | None -> false))

(* Master uses fixed October 2026 dates. Those dates are now in the past,
   and the plus repeater intentionally catches overdue occurrences up, so
   the OCaml adaptation keeps the same one-day spacing relative to today. *)
let rr_repeat_deadlines () =
  let today = Date_time_util.ms_to_journal_day (Date_time_util.time_ms ()) in
  let first = today + 2 in
  ( Date_time_util.journal_day_to_local_ms first
  , Date_time_util.journal_day_to_local_ms (first + 1) )

let rr_add_repeating_task conn ~page_uuid ~task_uuid ~title ~deadline =
  Db_test_util.transact_maps conn
    [ [ "block/uuid", Db_test_util.Uuid task_uuid
      ; "block/title", Db_test_util.Str title
      ; "block/page", Db_test_util.Vec [ Db_test_util.Kw "block/uuid"; Db_test_util.Uuid page_uuid ]
      ; "block/parent", Db_test_util.Vec [ Db_test_util.Kw "block/uuid"; Db_test_util.Uuid page_uuid ]
      ; "block/order", Db_test_util.Str "a9"
      ; "block/tags", Db_test_util.Vec [ Db_test_util.Kw "logseq.class/Task" ]
      ; "block/created-at", Db_test_util.Int64 1
      ; "block/updated-at", Db_test_util.Int64 1
      ; "logseq.property/status", Db_test_util.Kw "logseq.property/status.todo"
      ; "logseq.property/deadline", Db_test_util.Int64 (Int64.to_int deadline)
      ; "logseq.property.repeat/repeated?", Db_test_util.Bool true
      ; "logseq.property.repeat/recur-unit", Db_test_util.Kw "logseq.property.repeat/recur-unit.day" ] ];
  ignore
    (transact_conn_string conn
       (Printf.sprintf
          "[[:db/add [:block/uuid %s] :logseq.property.repeat/repeat-type :logseq.property.repeat/repeat-type.plus]]"
          (uuid_lit task_uuid)));
  (* recur-frequency is a number-valued property entity in the DB schema;
     the operation layer builds that value entity correctly. *)
  rr_apply conn
    (Printf.sprintf
       "[[:set-block-property [%s :logseq.property.repeat/recur-frequency 1]]]"
       (uuid_lit task_uuid))

(* master: redo-repeating-deadline-does-not-advance-extra-interval-test *)
let test_redo_repeating_deadline_does_not_advance_extra_interval () =
  with_history_pipeline (fun conn ->
      let page_uuid, _, _ = seed_page_parent_child () in
      let task_uuid = Uuid_gen.uuid () in
      let deadline0, deadline1 = rr_repeat_deadlines () in
      rr_add_repeating_task conn ~page_uuid ~task_uuid ~title:"QA redo day" ~deadline:deadline0;
      Undo_redo.clear_history test_repo;
      rr_apply conn
        (Printf.sprintf
           "[[:set-block-property [%s :logseq.property/status :logseq.property/status.done]]]"
           (uuid_lit task_uuid));
      check "completion advances the deadline once"
        (rr_attr_ms conn task_uuid "logseq.property/deadline" = Some deadline1);
      check "repeating task reopens"
        (rr_status_ident conn task_uuid = Some "logseq.property/status.todo");
      for _ = 1 to 2 do
        rr_check_map "undo repeating completion" (Undo_redo.undo test_repo);
        check "undo restores the original deadline"
          (rr_attr_ms conn task_uuid "logseq.property/deadline" = Some deadline0);
        check "undo keeps the task open"
          (rr_status_ident conn task_uuid = Some "logseq.property/status.todo");
        rr_check_map "redo repeating completion" (Undo_redo.redo test_repo);
        check "redo does not advance a second interval"
          (rr_attr_ms conn task_uuid "logseq.property/deadline" = Some deadline1);
        check "redo keeps the repeated task open"
          (rr_status_ident conn task_uuid = Some "logseq.property/status.todo")
      done)

let rr_used_template_entity conn template_uuid =
  match
    Datascript.q_string (db_of conn)
      "[:find ?b . :in $ ?template-uuid :where \
       [?template :block/uuid ?template-uuid] \
       [?b :logseq.property/used-template ?template]]"
      ~inputs:[ Arg_scalar (Result_value (Uuid template_uuid)) ]
  with
  | [ [ Result_entity id ] ] -> Ldb.ent_of_id (db_of conn) id
  | [ [ Result_value (Int64 id) ] ] -> (
      match Datascript.Util.int64_to_int id with
      | Some id -> Ldb.ent_of_id (db_of conn) id
      | None -> None)
  | _ -> None

(* master: redo-ops-replay-reruns-repeating-task-commands-test *)
let test_redo_ops_replay_reruns_repeating_task_commands () =
  with_history_pipeline (fun conn ->
      let page_uuid, _, _ = seed_page_parent_child () in
      let page_id = (Option.get (ent_at_uuid (db_of conn) page_uuid)).id in
      let deadline0, deadline1 = rr_repeat_deadlines () in
      let template_uuid = Uuid_gen.uuid () in
      let done_task_uuid = Uuid_gen.uuid () in
      let target_uuid = Uuid_gen.uuid () in
      rr_apply conn
        (Printf.sprintf
           "[[:insert-blocks [[{:block/uuid %s :block/title \"repeat template\" :block/tags #{:logseq.class/Template}} {:block/uuid %s :block/title \"QA redo ops day\" :block/parent [:block/uuid %s] :block/tags #{:logseq.class/Task} :logseq.property/status :logseq.property/status.done :logseq.property/deadline %Ld :logseq.property.repeat/repeated? true :logseq.property.repeat/recur-unit :logseq.property.repeat/recur-unit.day}] %d {:sibling? false :keep-uuid? true}]]]"
           (uuid_lit template_uuid) (uuid_lit done_task_uuid)
           (uuid_lit template_uuid) deadline0 page_id);
      rr_apply conn
        (Printf.sprintf
           "[[:insert-blocks [[{:block/uuid %s :block/title \"repeat target\"}] %d {:sibling? false :keep-uuid? true}]]]"
           (uuid_lit target_uuid) page_id);
      ignore
        (transact_conn_string conn
           (Printf.sprintf
              "[[:db/add [:block/uuid %s] :logseq.property.repeat/repeat-type :logseq.property.repeat/repeat-type.plus]]"
              (uuid_lit done_task_uuid)));
      rr_apply conn
        (Printf.sprintf
           "[[:set-block-property [%s :logseq.property.repeat/recur-frequency 1]]]"
           (uuid_lit done_task_uuid));
      Undo_redo.clear_history test_repo;
      rr_apply conn
        (Printf.sprintf
           "[[:apply-template [%s %s {:sibling? false}]]]"
           (uuid_lit template_uuid) (uuid_lit target_uuid));
      let copy () = rr_used_template_entity conn template_uuid in
      let copy_deadline () =
        Option.bind (copy ()) (fun e ->
            Option.bind (Ldb.value e "logseq.property/deadline") rr_ms_value)
      in
      let copy_status () =
        Option.bind (copy ()) (fun e ->
            Option.bind (Ldb.ref_ent e "logseq.property/status") ent_ident)
      in
      Alcotest.(check (option int64)) "template completion advances once"
        (Some deadline1) (copy_deadline ());
      Alcotest.(check (option string)) "template copy reopens"
        (Some "logseq.property/status.todo") (copy_status ());
      for _ = 1 to 2 do
        rr_check_map "undo repeating template" (Undo_redo.undo test_repo);
        check "undo removes the template copy" (copy () = None);
        rr_check_map "redo repeating template" (Undo_redo.redo test_repo);
        check "redo reruns the repeat exactly once"
          (copy_deadline () = Some deadline1);
        check "redo copy remains open"
          (copy_status () = Some "logseq.property/status.todo")
      done)



(* master: indent-outdent-direct-outdent-undo-restores-right-sibling-parent-test
   Adapted to LUI: history rows store normalized/reversed datoms rather than
   master inverse outliner ops, so this regression checks the observable tree
   restoration rather than the inverse-op payload. *)
let test_direct_outdent_undo_restores_right_sibling_parent () =
  with_history_pipeline (fun conn ->
      let page_uuid, parent_uuid, child_uuid = seed_page_parent_child () in
      ignore page_uuid;
      let parent = Option.get (ent_at_uuid (db_of conn) parent_uuid) in
      let child2_uuid = Uuid_gen.uuid () in
      let child3_uuid = Uuid_gen.uuid () in
      rr_apply conn
        (Printf.sprintf
           "[[:insert-blocks [[{:block/uuid %s :block/title \"child 2\"} {:block/uuid %s :block/title \"child 3\"}] %d {:sibling? false :keep-uuid? true}]]]"
           (uuid_lit child2_uuid) (uuid_lit child3_uuid) parent.id);
      Undo_redo.clear_history test_repo;
      rr_apply conn
        (Printf.sprintf
           "[[:indent-outdent-blocks [[%s] false {:parent-original nil :logical-outdenting? nil}]]]"
           (uuid_lit child2_uuid));
      let parent_of uuid =
        match ent_at_uuid (db_of conn) uuid with
        | Some e ->
            (match Ldb.ref_ent e "block/parent" with
             | Some parent -> Some (ent_uuid_of parent)
             | None -> None)
        | None -> None
      in
      Alcotest.(check (option string)) "direct outdent adopts right sibling"
        (Some child2_uuid) (parent_of child3_uuid);
      rr_check_map "undo direct outdent" (Undo_redo.undo test_repo);
      Alcotest.(check (option string)) "undo restores outdented child parent"
        (Some parent_uuid) (parent_of child2_uuid);
      Alcotest.(check (option string)) "undo restores right sibling parent"
        (Some parent_uuid) (parent_of child3_uuid);
      rr_check_map "redo direct outdent" (Undo_redo.redo test_repo);
      Alcotest.(check (option string)) "redo restores direct outdent adoption"
        (Some child2_uuid) (parent_of child3_uuid);
      ignore child_uuid)

(* master: indent-outdent-direct-move-to-end-builds-forward-and-inverse-move-history-test
   Adapted to LUI as a structural undo/redo regression because inverse semantic
   move ops are not persisted by the OCaml client design. *)
let test_direct_move_to_end_undo_redo_restores_sibling_order () =
  with_history_pipeline (fun conn ->
      let page_uuid, _, _ = seed_page_parent_child () in
      let page = Option.get (ent_at_uuid (db_of conn) page_uuid) in
      let a_uuid = Uuid_gen.uuid () in
      let b_uuid = Uuid_gen.uuid () in
      let c_uuid = Uuid_gen.uuid () in
      rr_apply conn
        (Printf.sprintf
           "[[:insert-blocks [[{:block/uuid %s :block/title \"move a\"} {:block/uuid %s :block/title \"move b\"} {:block/uuid %s :block/title \"move c\"}] %d {:sibling? false :keep-uuid? true}]]]"
           (uuid_lit a_uuid) (uuid_lit b_uuid) (uuid_lit c_uuid) page.id);
      Undo_redo.clear_history test_repo;
      let sibling_titles () =
        let page = Option.get (ent_at_uuid (db_of conn) page_uuid) in
        Ldb.sort_by_order (Ldb.ref_ents page "block/_parent")
        |> List.filter_map ent_title_of
        |> List.filter (fun title -> String.length title >= 4 && String.sub title 0 4 = "move")
      in
      rr_apply conn
        (Printf.sprintf "[[:move-blocks [[%s] %s {:sibling? true}]]]"
           (uuid_lit a_uuid) (uuid_lit c_uuid));
      Alcotest.(check (list string)) "direct move sends block to end"
        [ "move b"; "move c"; "move a" ] (sibling_titles ());
      rr_check_map "undo direct move to end" (Undo_redo.undo test_repo);
      Alcotest.(check (list string)) "undo restores original sibling order"
        [ "move a"; "move b"; "move c" ] (sibling_titles ());
      rr_check_map "redo direct move to end" (Undo_redo.redo test_repo);
      Alcotest.(check (list string)) "redo restores end sibling order"
        [ "move b"; "move c"; "move a" ] (sibling_titles ()))

(* master: outliner-ops-undo-redo-property-test

   The cljs property uses test-check generators and a full visible-graph oracle.
   This bounded native port keeps the same essential invariant: every effective
   outliner operation is snapshotted, undo must restore each prior visible graph
   step by step, and redo must replay the forward states step by step.  It uses
   a fixed seed and small sequences so the test is deterministic and CI-sized. *)
type prop_node_snapshot =
  { pns_exists : bool
  ; pns_recycled : bool
  ; pns_page : bool
  ; pns_title : string option
  ; pns_parent : string option
  ; pns_order : string option }

let prop_uuid_of_entity (e : entity) =
  match Ldb.value e "block/uuid" with
  | Some (Uuid u) -> Some u
  | _ -> None

let prop_ref_uuid e attr =
  match Ldb.ref_ent e attr with
  | Some parent -> prop_uuid_of_entity parent
  | None -> None

let prop_snapshot db uuids =
  uuids
  |> List.sort_uniq String.compare
  |> List.map (fun uuid ->
      match ent_at_uuid db uuid with
      | None ->
          ( uuid
          , { pns_exists = false; pns_recycled = false; pns_page = false
            ; pns_title = None; pns_parent = None; pns_order = None } )
      | Some e ->
          let recycled = Ldb.recycled e in
          (* The master oracle observes the visible graph.  A recycled row is
             therefore equivalent to absence; this matters because deleting a
             newly inserted block is represented as recycling in the DB model. *)
          ( uuid
          , { pns_exists = not recycled
            ; pns_recycled = recycled
            ; pns_page = Ldb.is_page e
            ; pns_title = (if recycled then None else Ldb.string_value e "block/title")
            ; pns_parent = (if recycled then None else prop_ref_uuid e "block/parent")
            ; pns_order =
                (if recycled then None
                 else match Ldb.value e "block/order" with
                 | Some (String order) -> Some order
                 | _ -> None) } ))

let prop_live_blocks db uuids =
  List.filter_map
    (fun uuid ->
       match ent_at_uuid db uuid with
       | Some e when (not (Ldb.recycled e)) && not (Ldb.is_page e) -> Some (uuid, e)
       | _ -> None)
    uuids

let prop_live_targets db uuids =
  List.filter_map
    (fun uuid ->
       match ent_at_uuid db uuid with
       | Some e when not (Ldb.recycled e) -> Some (uuid, e)
       | _ -> None)
    uuids

let prop_is_descendant db ~ancestor uuid =
  let rec loop seen current =
    if current = ancestor then true
    else if List.mem current seen then false
    else
      match ent_at_uuid db current with
      | None -> false
      | Some e ->
          (match prop_ref_uuid e "block/parent" with
           | None -> false
           | Some parent -> loop (current :: seen) parent)
  in
  loop [] uuid

let prop_validate_visible_graph db uuids =
  let live = prop_live_blocks db uuids in
  List.iter
    (fun (uuid, e) ->
       match prop_ref_uuid e "block/parent", prop_ref_uuid e "block/page" with
       | Some parent_uuid, Some page_uuid ->
           let parent = Option.get (ent_at_uuid db parent_uuid) in
           let page = Option.get (ent_at_uuid db page_uuid) in
           if Ldb.recycled parent || Ldb.recycled page then
             Alcotest.failf "property graph has recycled parent/page for %s" uuid;
           let parent_page_ok =
             if Ldb.is_page parent then parent_uuid = page_uuid
             else prop_ref_uuid parent "block/page" = Some page_uuid
           in
           if not parent_page_ok then
             Alcotest.failf "property graph parent/page mismatch for %s" uuid;
           if prop_is_descendant db ~ancestor:uuid parent_uuid then
             Alcotest.failf "property graph contains a cycle at %s" uuid
       | _ -> Alcotest.failf "property graph live block lacks parent/page: %s" uuid)
    live;
  let orders =
    List.filter_map
      (fun (_, e) ->
         match prop_ref_uuid e "block/parent", Ldb.value e "block/order" with
         | Some parent, Some (String order) -> Some (parent, order)
         | _ -> None)
      live
  in
  if List.length orders <> List.length (List.sort_uniq compare orders) then
    Alcotest.fail "property graph contains duplicate sibling orders"

let prop_snapshot_first_diff expected actual =
  List.find_map
    (fun (uuid, now) ->
       match List.assoc_opt uuid expected with
       | None -> Some (uuid ^ ": unexpected entry")
       | Some before ->
           let field name a b =
             if a <> b then
               Some
                 (Printf.sprintf "%s %s: before=%s after=%s" uuid name
                    (string_of_bool a) (string_of_bool b))
             else None
           in
           (match field "exists" before.pns_exists now.pns_exists with
            | Some _ as d -> d
            | None ->
                if before.pns_title <> now.pns_title then
                  Some (uuid ^ " title changed")
                else if before.pns_parent <> now.pns_parent then
                  Some (uuid ^ " parent changed")
                else if before.pns_order <> now.pns_order then
                  Some (uuid ^ " order changed")
                else None))
    actual

let prop_check_snapshot label expected actual =
  if expected <> actual then
    Alcotest.failf "%s: %s" label
      (Option.value (prop_snapshot_first_diff expected actual) ~default:"snapshot length mismatch")

let prop_undo_once conn uuids label =
  let result = Undo_redo.undo test_repo in
  rr_check_map label result;
  prop_validate_visible_graph (db_of conn) uuids

let prop_redo_once conn uuids label =
  let result = Undo_redo.redo test_repo in
  rr_check_map label result;
  prop_validate_visible_graph (db_of conn) uuids

let test_outliner_ops_undo_redo_property () =
  with_history_pipeline (fun conn ->
      let rng = Random.State.make [| 20260926 |] in
      let page_uuid, parent_uuid, child_uuid = seed_page_parent_child () in
      (* Preallocate insert uuids and track them from the beginning.  The
         missing rows make snapshots rectangular, so comparing a state captured
         before an insert with a later unwound state is not an artifact of the
         oracle growing over time. *)
      let insert_pool = ref (List.init 32 (fun _ -> Uuid_gen.uuid ())) in
      let tracked = ref (page_uuid :: parent_uuid :: child_uuid :: !insert_pool) in
      for sequence = 1 to 4 do
        let states_before = ref [] in
        let states_after = ref [] in
        for step = 1 to 8 do
          let db = db_of conn in
          prop_validate_visible_graph db !tracked;
          let before = prop_snapshot db !tracked in
          let live_blocks = prop_live_blocks db !tracked in
          let live_targets = prop_live_targets db !tracked in
          let choice = Random.State.int rng 10 in
          if choice < 4 || live_blocks = [] then begin
            let target_uuid, target = List.nth live_targets (Random.State.int rng (List.length live_targets)) in
            ignore target_uuid;
            let new_uuid =
              match !insert_pool with
              | uuid :: rest -> insert_pool := rest; uuid
              | [] -> Alcotest.fail "property insert uuid pool exhausted"
            in
            rr_apply conn
              (Printf.sprintf
                 "[[:insert-blocks [[{:block/uuid %s :block/title \"prop %d-%d\"}] %d {:sibling? false :keep-uuid? true}]]]"
                 (uuid_lit new_uuid) sequence step target.id)
          end else if choice < 7 then begin
            let uuid, _ = List.nth live_blocks (Random.State.int rng (List.length live_blocks)) in
            rr_apply conn
              (Printf.sprintf
                 "[[:save-block [{:block/uuid %s :block/title \"edited %d-%d\"} {}]]]"
                 (uuid_lit uuid) sequence step)
          end else if choice < 9 then begin
            let movable =
              List.filter
                (fun (uuid, _) ->
                   List.exists
                     (fun (target_uuid, _) ->
                        target_uuid <> uuid
                        && not (prop_is_descendant db ~ancestor:uuid target_uuid))
                     live_targets)
                live_blocks
            in
            if movable <> [] then begin
              let uuid, _ = List.nth movable (Random.State.int rng (List.length movable)) in
              let targets =
                List.filter
                  (fun (target_uuid, _) ->
                     target_uuid <> uuid
                     && not (prop_is_descendant db ~ancestor:uuid target_uuid))
                  live_targets
              in
              let target_uuid, _ = List.nth targets (Random.State.int rng (List.length targets)) in
              if prop_ref_uuid (snd (List.find (fun (u, _) -> u = uuid) live_blocks)) "block/parent"
                 <> Some target_uuid
              then
                rr_apply conn
                  (Printf.sprintf "[[:move-blocks [[%s] %s {:sibling? false}]]]"
                     (uuid_lit uuid) (uuid_lit target_uuid))
              else
                rr_apply conn
                  (Printf.sprintf
                     "[[:save-block [{:block/uuid %s :block/title \"edited fallback %d-%d\"} {}]]]"
                     (uuid_lit uuid) sequence step)
            end else
              rr_apply conn
                (Printf.sprintf
                   "[[:save-block [{:block/uuid %s :block/title \"edited fallback %d-%d\"} {}]]]"
                   (uuid_lit (fst (List.hd live_blocks))) sequence step)
          end else if List.length live_blocks > 1 then begin
            let uuid, _ = List.nth live_blocks (Random.State.int rng (List.length live_blocks)) in
            rr_apply conn
              (Printf.sprintf "[[:delete-blocks [[%s] {}]]]" (uuid_lit uuid))
          end else begin
            let uuid, _ = List.hd live_blocks in
            rr_apply conn
              (Printf.sprintf
                 "[[:save-block [{:block/uuid %s :block/title \"edited fallback %d-%d\"} {}]]]"
                 (uuid_lit uuid) sequence step)
          end;
          let db_after = db_of conn in
          prop_validate_visible_graph db_after !tracked;
          let after = prop_snapshot db_after !tracked in
          if after <> before then begin
            states_before := before :: !states_before;
            states_after := after :: !states_after
          end else
            Alcotest.failf "property operation %d/%d produced no visible change" sequence step
        done;
        (* Unwind the sequence one transaction at a time.  states_before is in
           reverse application order, matching the undo stack. *)
        List.iteri
          (fun idx expected ->
             prop_undo_once conn !tracked (Printf.sprintf "property undo %d/%d" sequence idx);
             prop_check_snapshot "property undo restores exact prior visible graph"
               expected (prop_snapshot (db_of conn) !tracked))
          !states_before;
        (* Redo in forward application order: states_after is reverse order. *)
        List.iteri
          (fun idx expected ->
             prop_redo_once conn !tracked (Printf.sprintf "property redo %d/%d" sequence idx);
             prop_check_snapshot "property redo restores exact forward visible graph"
               expected (prop_snapshot (db_of conn) !tracked))
          (List.rev !states_after)
      done)

let cases =
  [ Alcotest.test_case "redo-paste-preserves-class-template" `Quick test_redo_paste_preserves_class_template
  ; Alcotest.test_case "redo-preserves-property-history" `Quick test_redo_preserves_property_history
  ; Alcotest.test_case "redo-tag-template-auto-insert-does-not-duplicate-test" `Quick
      test_redo_tag_template_auto_insert_does_not_duplicate
  ; Alcotest.test_case "redo-semantic-op-tag-template-auto-insert-test" `Quick
      test_redo_semantic_op_tag_template_auto_insert
  ; Alcotest.test_case "undo-rename-after-recycled-create-uses-old-title-test" `Quick
      test_undo_rename_after_recycled_create_uses_old_title
  ; Alcotest.test_case "undo-create-property-with-existing-name-removes-new-property-test" `Quick
      test_undo_create_property_with_existing_name_removes_new_property
  ; Alcotest.test_case "redo-created-class-restores-property-created-in-same-batch-test" `Quick
      test_redo_created_class_restores_property_created_in_same_batch
  ; Alcotest.test_case "journal-format-changes-are-not-undoable-test" `Quick
      test_journal_format_changes_are_not_undoable
  ; Alcotest.test_case "redo-create-namespaced-page-restores-uuid-test" `Quick
      test_redo_create_namespaced_page_restores_uuid
  ; Alcotest.test_case "undo-create-page-with-new-tag-removes-tag-test" `Quick
      test_undo_create_page_with_new_tag_removes_tag
  ; Alcotest.test_case "redo-create-slash-title-page-restores-uuid-test" `Quick
      test_redo_create_slash_title_page_restores_uuid
  ; Alcotest.test_case "undo-create-pages-sharing-namespace-restores-parent-test" `Quick
      test_undo_create_pages_sharing_namespace_restores_parent
  ; Alcotest.test_case "redo-repeating-deadline-does-not-advance-extra-interval-test" `Quick
      test_redo_repeating_deadline_does_not_advance_extra_interval
  ; Alcotest.test_case "redo-ops-replay-reruns-repeating-task-commands-test" `Quick
      test_redo_ops_replay_reruns_repeating_task_commands
  ; Alcotest.test_case "direct-outdent-undo-restores-right-sibling-parent-test" `Quick
      test_direct_outdent_undo_restores_right_sibling_parent
  ; Alcotest.test_case "direct-move-to-end-undo-redo-restores-sibling-order-test" `Quick
      test_direct_move_to_end_undo_redo_restores_sibling_order
  ; Alcotest.test_case "outliner-ops-undo-redo-property-test" `Quick
      test_outliner_ops_undo_redo_property
  ; Alcotest.test_case "registered-operations-have-history-policy" `Quick (fun () ->
      List.iter (fun (op, _) -> check op (Outliner_op.operation_policy op <> None))
        Outliner_op.op_args_spec;
      check "unregistered operations cannot opt in implicitly"
        (Outliner_op.operation_policy "future-operation" = None))
  ; Alcotest.test_case "background-write-restoring-the-same-title-invalidates-undo" `Quick test_background_title_change
  ; Alcotest.test_case "plugin-property-create-set-and-replay" `Quick test_plugin_property
  ; Alcotest.test_case "page-recycling-refuses-partial-batch" `Quick test_page_recycling_refuses_partial_batch
  ; Alcotest.test_case "redo-refuses-original-transaction" `Quick test_redo_refuses_original_transaction
  ; Alcotest.test_case "history-ignores-upload-payloads" `Quick test_history_ignores_upload_payloads
  ; Alcotest.test_case "unknown-history-step-blocks-whole-action" `Quick test_unknown_history_step
  ; Alcotest.test_case "indent-undo-survives-pending-replay" `Quick
      test_indent_undo_survives_pending_replay
  ; Alcotest.test_case "worker-ui-state-roundtrip-test" `Quick
      test_worker_ui_state_roundtrip
  ; Alcotest.test_case "navigation-after-data-action-undoes-together-test" `Quick
      test_navigation_after_data_action_undoes_together
  ; Alcotest.test_case "cross-workspace-navigation-stays-separate-test" `Quick
      test_cross_workspace_navigation_stays_separate
  ; Alcotest.test_case "undo-redo-selection-editor-info-roundtrip-test" `Quick
      test_undo_redo_selection_editor_info_roundtrip
  ; Alcotest.test_case "editor-cursor-pair-roundtrip" `Quick test_editor_cursor_pair_roundtrip
  ; Alcotest.test_case "paste-cursor-resolves-inserted-uuid" `Quick test_paste_cursor_resolves_inserted_uuid
  ; Alcotest.test_case
      "undo-missing-history-action-row-stops-before-older-action-test" `Quick
      test_undo_missing_history_action_row_stops_before_older_action
  ; Alcotest.test_case
      "redo-invalid-stored-step-preserves-older-action" `Quick
      (test_invalid_stored_step ~undo:false)
  ; Alcotest.test_case
      "undo-invalid-stored-step-stops-at-one-entry" `Quick
      (test_invalid_stored_step ~undo:true)
  ; Alcotest.test_case
      "missing-redo-row-cannot-fall-back-to-inline-data"
      `Quick test_missing_redo_row_cannot_fall_back_to_inline_data
  ; Alcotest.test_case "undo-redo-rebinds-stack-to-latest-history-tx-id-test"
      `Quick test_undo_redo_rebinds_stack_to_latest_history_tx_id
  ; Alcotest.test_case "undo-records-only-local-txs-test" `Quick
      test_undo_records_only_local_txs
  ; Alcotest.test_case "undo-history-records-semantic-action-metadata-test"
      `Quick test_undo_history_records_semantic_action_metadata
  ; Alcotest.test_case "undo-history-allows-non-semantic-outliner-op-test"
      `Quick test_undo_history_allows_non_semantic_outliner_op
  ; Alcotest.test_case "view-creation-preserves-user-history"
      `Quick test_view_creation_preserves_user_history
  ; Alcotest.test_case "undo-history-canonicalizes-insert-block-uuids-test"
      `Quick test_undo_history_canonicalizes_insert_block_uuids
  ; Alcotest.test_case "undo-works-for-local-graph-test" `Quick
      test_undo_works_for_local_graph
  ; Alcotest.test_case "undo-cycle-todo-removes-task-class-test" `Quick
      test_undo_cycle_todo_removes_task_class
  ; Alcotest.test_case "undo-delete-page-restores-page-out-of-recycle-test"
      `Quick test_undo_delete_page_restores_page_out_of_recycle
  ; Alcotest.test_case "undo-redo-delete-comment-test"
      `Quick test_undo_redo_delete_comment
  ; Alcotest.test_case
      "undo-delete-page-restores-class-property-and-today-page-test" `Quick
      test_undo_delete_page_restores_class_property_and_today_page
  ; Alcotest.test_case "redo-create-page-restores-recycled-page-test" `Quick
      test_redo_create_page_restores_recycled_page
  ; Alcotest.test_case "redo-template-insert-restores-valid-blocks-test"
      `Quick test_redo_template_insert_restores_valid_blocks
  ; Alcotest.test_case
      "undo-history-canonicalizes-template-replace-empty-target-to-apply-template-test"
      `Quick test_undo_history_canonicalizes_template_replace_empty_target
  ; Alcotest.test_case
      "undo-history-replace-empty-target-insert-restores-empty-target-with-insert-op-test"
      `Quick test_undo_history_replace_empty_target_insert_restores_empty_target
  ; Alcotest.test_case "apply-template-op-replays-via-undo-redo-test" `Quick
      test_apply_template_op_replays_via_undo_redo
  ; Alcotest.test_case
      "apply-template-repeated-undo-redo-uses-latest-history-tx-id-test" `Quick
      test_apply_template_repeated_undo_redo_uses_latest_history_tx_id
  ; Alcotest.test_case "undo-history-records-forward-ops-for-save-block-test"
      `Quick test_undo_history_records_forward_ops_for_save_block
  ; Alcotest.test_case "plain-insert-input-commits-and-replays-one-batch" `Quick
      test_plain_insert_input_commits_and_replays_one_batch
  ; Alcotest.test_case "plain-insert-input-keeps-uuids-after-blank-child" `Quick
      test_plain_insert_input_keeps_uuids_after_blank_child
  ; Alcotest.test_case "raw-input-preview-isolated" `Quick
      test_raw_input_preview_isolated
  ; Alcotest.test_case "raw-input-saves-canonical-content" `Quick
      test_raw_input_saves_canonical_content
  ; Alcotest.test_case "undo-apply-outliner-ops-save-created-page-link" `Quick
      test_undo_apply_outliner_ops_save_created_page_link
  ; Alcotest.test_case "undo-inline-tag-removal-restores-tag" `Quick
      test_undo_inline_tag_removal_restores_tag
  ; Alcotest.test_case "undo-text-preserves-remote-tag-removal" `Quick
      test_undo_text_preserves_remote_tag_removal
  ; Alcotest.test_case "raw-input-code-preserves-leading-comment" `Quick
      test_raw_input_code_preserves_leading_comment
  ; Alcotest.test_case "raw-input-inventory-and-additional-tx" `Quick
      test_raw_input_inventory_and_additional_tx
  ; Alcotest.test_case "raw-input-rolls-back-derived-pages-and-replays-metadata" `Quick
      test_raw_input_rolls_back_derived_pages_and_replays_metadata
  ; Alcotest.test_case "undo-insert-retracts-added-entity-cleanly-test" `Quick
      test_undo_insert_retracts_added_entity_cleanly
  ; Alcotest.test_case "repeated-save-block-content-undo-redo-test" `Quick
      test_repeated_save_block_content_undo_redo
  ; Alcotest.test_case
      "save-block-undo-restores-orphaned-page-ref-test" `Quick
      test_save_block_undo_restores_orphaned_page_ref
  ; Alcotest.test_case
      "save-block-orphan-page-deletes-placeholder-child-test" `Quick
      test_save_block_orphan_page_deletes_placeholder_child
  ; Alcotest.test_case
      "save-block-orphan-page-keeps-meaningful-placeholder-child-test" `Quick
      test_save_block_orphan_page_keeps_meaningful_placeholder_child
  ; Alcotest.test_case
      "save-block-orphan-page-keeps-linked-placeholder-child-test" `Quick
      test_save_block_orphan_page_keeps_linked_placeholder_child
  ; Alcotest.test_case "repeated-save-block-op-content-undo-redo-test" `Quick
      test_repeated_save_block_op_content_undo_redo
  ; Alcotest.test_case
      "repeated-set-block-property-text-value-undo-redo-test" `Quick
      test_repeated_set_block_property_text_value_undo_redo
  ; Alcotest.test_case "save-two-blocks-undo-targets-latest-block-test" `Quick
      test_save_two_blocks_undo_targets_latest_block
  ; Alcotest.test_case "new-local-save-clears-redo-stack-test" `Quick
      test_new_local_save_clears_redo_stack
  ; Alcotest.test_case
      "undo-move-down-of-blocks-at-different-levels-test" `Quick
      test_undo_move_down_of_blocks_at_different_levels
  ; Alcotest.test_case "undo-move-up-of-blocks-at-different-levels-test"
      `Quick test_undo_move_up_of_blocks_at_different_levels
  ; Alcotest.test_case
      "undo-move-up-of-siblings-that-are-not-adjacent-test" `Quick
      test_undo_move_up_of_siblings_that_are_not_adjacent
  ; Alcotest.test_case
      "undo-move-of-block-and-its-grandchild-restores-both-test" `Quick
      test_undo_move_of_block_and_its_grandchild_restores_both
  ; Alcotest.test_case
      "undo-move-of-blocks-selected-bottom-up-restores-both-test" `Quick
      test_undo_move_of_blocks_selected_bottom_up_restores_both
  ; Alcotest.test_case
      "undo-delete-after-undoing-move-of-block-left-behind-test" `Quick
      test_undo_delete_after_undoing_move_of_block_left_behind
  ; Alcotest.test_case
      "undo-move-down-of-last-children-into-next-block-test" `Quick
      test_undo_move_down_of_last_children_into_next_block
  ; Alcotest.test_case
      "undo-move-up-of-first-children-into-previous-block-test" `Quick
      test_undo_move_up_of_first_children_into_previous_block
  ; Alcotest.test_case
      "undo-move-down-of-last-children-into-next-embed-test" `Quick
      test_undo_move_down_of_last_children_into_next_embed
  ; Alcotest.test_case
      "undo-move-up-of-first-children-into-previous-embed-test" `Quick
      test_undo_move_up_of_first_children_into_previous_embed
  ; Alcotest.test_case
      "undo-delete-of-property-valued-on-itself-restores-property-test"
      `Quick test_undo_delete_of_property_valued_on_itself_restores_property
  ; Alcotest.test_case
      "undo-upsert-property-one-to-many-with-values-does-not-revert-cardinality-test"
      `Quick test_undo_upsert_property_one_to_many_with_values
  ; Alcotest.test_case
      "undo-upsert-property-one-to-many-with-choices-does-not-revert-cardinality-test"
      `Quick test_undo_upsert_property_one_to_many_with_choices
  ; Alcotest.test_case
      "undo-delete-of-tag-renamed-to-page-title-restores-tag-test" `Quick
      test_undo_delete_of_tag_renamed_to_page_title_restores_tag
  ; Alcotest.test_case
      "replay-create-page-titled-like-property-creates-page-test" `Quick
      test_replay_create_page_titled_like_property_creates_page
  ; Alcotest.test_case
      "undo-delete-of-today-page-with-blocks-referring-to-each-other-test"
      `Quick
      test_undo_delete_of_today_page_with_blocks_referring_to_each_other
  ; Alcotest.test_case
      "undo-delete-of-tag-page-with-blocks-referring-to-each-other-test"
      `Quick
      test_undo_delete_of_tag_page_with_blocks_referring_to_each_other
  ; Alcotest.test_case
      "undo-delete-of-blocks-referring-to-each-other-test" `Quick
      test_undo_delete_of_blocks_referring_to_each_other
  ; Alcotest.test_case
      "undo-delete-of-template-and-its-applied-copy-test" `Quick
      test_undo_delete_of_template_and_its_applied_copy
  ; Alcotest.test_case
      "full-undo-stack-keeps-newest-entries-test" `Quick
      test_full_undo_stack_keeps_newest_entries
  ]
