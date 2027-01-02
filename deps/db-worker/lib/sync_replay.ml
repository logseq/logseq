(* frontend.worker.sync.replay — pending tx re-application on the display
   conn (reverse/rebase), remote tx application on the server conn, sync
   conflict detection, and undo/redo history actions. Shared tx-item and
   pending-tx helpers live in Sync_apply; this module also fills its
   rebuild_display_fn forward-ref so upload paths can re-project the
   display conn without depending back on this module. *)

open Datascript
open Db_worker_effect.Infix
open Sync_apply

let invalid_rebase_op op data : 'a =
  let data' =
    match data with
    | Wire.Map kvs -> Wire.Map (kvs @ [ Wire.keyword "op", op ])
    | _ -> data
  in
  raise (Sync_util.ex_info "invalid rebase op" (Wire.as_map data'))

let expected_stale_rebase_error (error : exn) : bool =
  let err, attr =
    match error with
    | Dispatcher.Exn_info (_, kvs) ->
        ( List.assoc_opt (Wire.Keyword "error") kvs
        , List.assoc_opt (Wire.Keyword "attribute") kvs )
    | _ -> (None, None)
  in
  (* datascript raises bare invalid_arg where cljs datascript attaches
     ex-data: "Nothing found for entity id" = :entity-id/missing;
     "unique constraint" = :transact/unique. The cljs check narrows the
     latter to :block/uuid, but in a rebase-reverse context block/uuid is
     the only db.unique attribute that can conflict. *)
  match error with
  | Dispatcher.Exn_info (msg, _) when msg = "invalid rebase op" -> true
  | Invalid_argument msg
    when msg = "unique constraint"
         || Common_util.str_starts_with msg "Nothing found for entity id" -> true
  | _ ->
      err = Some (Wire.keyword "entity-id/missing")
      || (err = Some (Wire.keyword "transact/unique") && attr = Some (Wire.keyword "block/uuid"))

(* batch-transact-with-temp-conn! with cljs {:listen-db :before-commit} *)
let batch_transact_with_temp_conn_impl (conn : conn) (tx_meta : tx_meta)
    ?(listen_db : (tx_report -> unit) option)
    ?(before_commit : (unit -> unit) option) (f : conn -> unit) () :
    tx_report option =
  let temp_conn =
    Datascript.conn_from_db
      { (Datascript.db conn) with storage_ref = None }
  in
  let fl = Db_tx.flags_of temp_conn in
  fl.Db_tx.batch_tx <- true;
  fl.Db_tx.skip_store <- true;
  fl.Db_tx.skip_validate <- true;
  let collected = ref [] in
  let listener_id =
    Datascript.listen temp_conn "temp-conn-batch-tx" (fun report ->
         collected := List.rev_append report.tx_data !collected;
         match listen_db with
         | Some listen -> listen report
         | None -> ())
  in
  Db_tx.with_temp_conn_cleanup temp_conn listener_id (fun () ->
      f temp_conn;
      match before_commit with
      | Some bc -> bc ()
      | None -> ());
  match List.rev !collected with
  | [] -> None
  | datoms ->
      (* Ref_to datom values re-serialize as lookup-refs ([:block/uuid
         u]); replaying them verbatim re-resolves lazily against the
         evolving conn, so a mid-commit uuid retract breaks a later
         lookup and crashes the whole commit — while a datom is an
         eid-level fact: (e, a, Ref eid) applies identically no matter
         what happens to the uuid datom around it. Resolve every
         Ref_to against the live conn up front. Unresolvable targets:
         a retracted datom can't exist when its value can't be named —
         a true no-op, drop it; an add keeps the lookup form and a
         trailing uuid-shell add lets the deferred lookup resolve —
         the link the journaled add carried still lands. *)
      let live_db = Conn.db conn in
      let shell_keys = ref SSet.empty in
      let shells = ref [] in
      let lookup_of (d : datom) =
        (* r.tx_data records lookup refs in several shapes: Ref_to for
           adds resolved during apply, raw [:attr v] vectors/lists for
           items whose declared form stayed unresolved, and bare uuids
           under ref attrs. Replaying any of them verbatim re-resolves
           lazily mid-commit — a uuid retracted earlier in the same
           commit then crashes the whole batch. A datom is an eid-level
           fact: resolve every lookup-shaped v to its live eid up front
           so (e, a, Ref eid) applies no matter what happens to the uuid
           datom around it. *)
        let is_ref = Db_normalize.entity_value_type_ref live_db d.a in
        match d.v with
        | Ref_to (Lookup_ref (la, lv)) -> Some (la, lv)
        | Vector [ Keyword la; lv ] | List [ Keyword la; lv ] when is_ref ->
            Some (la, lv)
        | Uuid u when is_ref -> Some ("block/uuid", Uuid u)
        | _ -> None
      in
      let v_wire (d : datom) =
        match lookup_of d with
        | Some (la, lv) -> (
            match Datascript.entid live_db la lv with
            | Some eid -> `Resolved (Wire.Int eid)
            | None ->
                let key =
                  la ^ "|" ^ Ds_wire.edn_of_transit
                              (Ds_wire.transit_of_value lv)
                in
                if d.added && not (SSet.mem key !shell_keys) then begin
                  shell_keys := SSet.add key !shell_keys;
                  shells := (la, lv) :: !shells
                end;
                `Missing (Ds_wire.transit_of_value d.v))
        | None -> (
            match d.v with
            | Ref_to (Entity_id n) -> `Resolved (Wire.Int n)
            | _ -> `Resolved (Ds_wire.transit_of_value d.v))
      in
      let items =
        List.filter_map
          (fun (d : datom) ->
             match v_wire d with
             | `Resolved v ->
                 Some
                   (Wire.Array
                      [ Wire.keyword
                          (if d.added then "db/add" else "db/retract")
                      ; Wire.Int d.e; Wire.keyword d.a; v ])
             | `Missing _ when d.added ->
                 Some
                   (Wire.Array
                      [ Wire.keyword "db/add"; Wire.Int d.e
                      ; Wire.keyword d.a; Ds_wire.transit_of_value d.v ])
             | `Missing _ -> None)
          datoms
      in
      let items =
        items
        @ List.map
            (fun (la, lv) ->
               Wire.Array
                 [ Wire.keyword "db/add"; Wire.String ("ref-shell-" ^ la)
                 ; Wire.keyword la; Ds_wire.transit_of_value lv ])
            (List.rev !shells)
      in
      Db_transact.transact conn items tx_meta

(* cljs with-redefs seam — tests intercept the temp-conn batch to inject a
   local change mid-apply *)
let batch_transact_with_temp_conn_fn = ref batch_transact_with_temp_conn_impl

let batch_transact_with_temp_conn (conn : conn) (tx_meta : tx_meta)
    ?(listen_db : (tx_report -> unit) option)
    ?(before_commit : (unit -> unit) option) (f : conn -> unit) () :
    tx_report option =
  !batch_transact_with_temp_conn_fn conn tx_meta ?listen_db ?before_commit f ()

(* ---- entity resolution helpers for replay ---- *)

let replay_entity_id_value (db : db) (v : Wire.t) : Wire.t =
  match v with
  | Wire.Int _ -> v
  | Wire.Uuid _ -> (
      match
        Datascript.entity db (Lookup_ref ("block/uuid", Ds_wire.value_of_transit v))
      with
      | Some e -> Wire.Int e.id
      | None -> Wire.Nil)
  | Wire.Array _ | Wire.List _ | Wire.Keyword _ -> (
      match
        (try Datascript.entity db (Ds_wire.entity_ref_of_transit v)
         with _ -> None)
      with
      | Some e -> Wire.Int e.id
      | None -> Wire.Nil)
  | _ -> v

let replay_entity_id_coll (db : db) (ids : Wire.t) : Wire.t list =
  ids
  |> tx_items_of
  |> List.map (fun v ->
         match replay_entity_id_value db v with
         | Wire.Nil -> v
         | w -> w)

let rebase_find_existing_left_sibling (current_db : db) (target : entity)
    : entity option =
  let rec loop (sibling : entity option) =
    match sibling with
    | None -> None
    | Some s -> (
        match Option.bind (Ldb.uuid_value s "block/uuid") (Outliner_op.entity_of_uuid current_db) with
        | Some _ as found -> found
        | None -> loop (Ldb.get_left_sibling s))
  in
  loop (Ldb.get_left_sibling target)

let rebase_target_ref (target_id : Wire.t) : Wire.t =
  match target_id with
  | Wire.Array [ a; _ ] | Wire.List [ a; _ ] when a = Wire.keyword "block/uuid" ->
      target_id
  | Wire.Uuid _ -> Wire.Array [ Wire.keyword "block/uuid"; target_id ]
  | Wire.Map _ -> (
      match Wire.get "block/uuid" target_id with
      | Some (Wire.Uuid _ as u) -> Wire.Array [ Wire.keyword "block/uuid"; u ]
      | _ -> target_id)
  | _ -> target_id

(* Walks a deleted target's ancestor chain on db_before: the closest
   ancestor still present on current_db becomes the insert parent, and
   falling off the top lands on the target's own block/page entity. *)
let resolve_ancestor_or_page current_db (target : entity) =
  let entity_on_current (e : entity) : entity option =
    Option.bind (Ldb.uuid_value e "block/uuid") (Outliner_op.entity_of_uuid current_db)
  in
  let visited = Hashtbl.create 7 in
  let rec up (e : entity) : entity option =
    if Hashtbl.mem visited e.id then None
    else begin
      Hashtbl.replace visited e.id ();
      match Ldb.ref_ent e "block/parent" with
      | Some p -> (
          match entity_on_current p with
          | Some cur -> Some cur
          | None -> up p)
      | None -> Option.bind (Ldb.ref_ent e "block/page") entity_on_current
    end
  in
  up target

let recorded_placement db ~eligible order ancestors =
  let rec resolve order = function
    | [] -> None
    | Wire.Uuid uuid :: rest -> (
        match Outliner_op.entity_of_uuid db uuid with
        | Some parent when eligible parent.id && not (Ldb.recycled parent) ->
            let left = Option.bind order (fun order ->
                Ldb.ordinary_sibling_at db ~parent_id:parent.id ~eligible (Some order) `Left) in
            (match left with
             | Some neighbor -> Some (neighbor, true)
             | None -> Some (parent, false))
        | _ -> resolve None rest)
    | _ :: rest -> resolve None rest
  in
  resolve order ancestors

let replaced_target_deleted ~repo db target_id opts =
  Outliner_op.opt_bool opts "replace-empty-target?"
  && Option.exists (fun uuid ->
      (* The confirmed graph distinguishes a remote delete from an
         outbox operation that only hides the target in the editor. *)
      let missing db = Outliner_op.entity_of_uuid db uuid = None in
      missing db && Option.exists (fun base -> missing (Conn.db base)) (Sync_state.server_conn repo))
    (tx_item_block_uuid db target_id)

let previous_placement ~page_root_fallback ~repo current_db rebase_db_before target_ref sibling =
  let target_before = Option.bind rebase_db_before (fun db -> entity_of_wire_ref db target_ref) in
  let parent_uuid = Option.bind target_before (fun target ->
      Option.bind (Ldb.ref_ent target "block/parent") (fun parent -> Ldb.uuid_value parent "block/uuid"))
  in
  let page_root () =
    if not page_root_fallback then None
    else
      let via_base_db = Option.bind target_before (resolve_ancestor_or_page current_db) in
      match via_base_db with
      | Some e -> Some (e, false)
      | None -> (
          (* Later pulls may replace the saved db after this target
             disappeared. Its UUID still starts the recorded parent chain. *)
          let rec climb u visited =
            if SSet.mem u visited then None
            else
              match
                Datascript.entity current_db
                  (Lookup_ref ("block/uuid", Uuid u))
              with
              | Some e -> Some e
              | None -> (
                  match Sync_state.remote_deleted_parent repo u with
                  | Some pu -> climb pu (SSet.add u visited)
                  | None -> None)
          in
          (match block_uuid_lookup_ref_value target_ref with
           | Some u ->
               Option.map
                 (fun e -> (e, false))
                 (climb u SSet.empty)
           | _ -> None))
  in
  match target_before, parent_uuid, sibling with
  | Some tb, Some puuid, true -> (
      match rebase_find_existing_left_sibling current_db tb with
      | Some s -> Some (s, true)
      | None -> (
          match Datascript.entity current_db (Lookup_ref ("block/uuid", Uuid puuid)) with
          | Some parent -> Some (parent, false)
          | None -> page_root ()))
  | _ -> page_root ()

exception History_conflict

let resolve_target_and_sibling ~repo ~page_root_fallback ~opts
    ?(excluded = lazy Int_set.empty) current_db target_id sibling =
  let target_ref = rebase_target_ref target_id in
  match entity_of_wire_ref current_db target_ref with
  | Some target -> Some (target, sibling)
  | None ->
      let ancestors = Option.fold ~none:[] ~some:Wire.as_seq (Wire.get placement_ancestors_key opts) in
      match ancestors with
      | _ :: _ when page_root_fallback ->
          (* A vanished target no longer overrides the placement queued by
             the user. A before-image can disagree after a move or reopen. *)
          let order = match Wire.get placement_sibling_order_key opts with
            | Some (Wire.String order) when sibling -> Some order
            | _ -> None in
          let eligible id = not (Int_set.mem id (Lazy.force excluded)) in
          recorded_placement current_db ~eligible order ancestors
      | _ -> previous_placement ~page_root_fallback ~repo current_db
               (Sync_state.rebase_base_db repo) target_ref sibling

let template_parent_ref (parent : Wire.t) : Wire.t =
  match parent with
  | Wire.Array [ a; _ ] | Wire.List [ a; _ ] when a = Wire.keyword "block/uuid" ->
      parent
  | Wire.Uuid _ -> Wire.Array [ Wire.keyword "block/uuid"; parent ]
  | Wire.Map _ -> (
      match Wire.get "block/uuid" parent with
      | Some (Wire.Uuid _ as u) -> Wire.Array [ Wire.keyword "block/uuid"; u ]
      | _ -> parent)
  | _ -> parent

(* cljs truthy — anything but nil/false *)
let wire_truthy (v : Wire.t option) : bool =
  match v with
  | Some Wire.Nil | Some (Wire.Bool false) | None -> false
  | Some _ -> true

let sanitize_template_block (current_db : db) (rebase_db_before : db option)
    (block : Wire.t) : Wire.t =
  let m = Wire.as_map block in
  let block_id =
    List.assoc_opt (Wire.keyword "db/id") m |> Option.value ~default:Wire.Nil
  in
  (* cljs (or (:block/uuid m) ...) — a truthy :block/uuid wins raw, whatever
     its shape; the db/id and lookup-vector fallbacks only run when it's
     absent/nil/false. uuid? is checked at assoc time, so a non-uuid
     :block/uuid is kept verbatim rather than replaced by a db lookup. *)
  let block_uuid =
    match List.assoc_opt (Wire.keyword "block/uuid") m with
    | Some v when v <> Wire.Nil && v <> Wire.Bool false -> Some v
    | _ -> (
        match block_id with
        | Wire.Int n -> (
            let from db = entity_block_uuid db n in
            match rebase_db_before with
            | Some db -> (
                match from db with
                | Some u -> Some (Wire.Uuid u)
                | None -> (
                    match from current_db with
                    | Some u -> Some (Wire.Uuid u)
                    | None -> None))
            | None -> (
                match from current_db with
                | Some u -> Some (Wire.Uuid u)
                | None -> None))
        | Wire.Array [ a; u ] | Wire.List [ a; u ]
          when a = Wire.keyword "block/uuid" -> (
            match u with Wire.Uuid _ -> Some u | _ -> None)
        | _ -> None)
  in
  let dropped =
    List.filter
      (fun (k, _) ->
         k <> Wire.keyword "db/id" && k <> Wire.keyword "block/order" && k <> Wire.keyword "block/page"
         && k <> Wire.keyword "block/tx-id")
      m
  in
  (* cljs (update :block/parent template-parent-ref) — :block/parent is
     always present in the result (nil when absent in the input) *)
  let with_parent =
    let has_parent = List.exists (fun (k, _) -> k = Wire.keyword "block/parent") dropped in
    let mapped =
      List.map
        (fun (k, v) ->
           if k = Wire.keyword "block/parent" then (k, template_parent_ref v)
           else (k, v))
        dropped
    in
    if has_parent then mapped
    else mapped @ [ (Wire.keyword "block/parent", template_parent_ref Wire.Nil) ]
  in
  match block_uuid with
  | Some (Wire.Uuid _ as u) ->
      Cljs_map.assoc (Wire.Map with_parent) "block/uuid" u
  | _ -> Wire.Map with_parent

(* ---- replay-canonical-outliner-op! ---- *)

let kw_str (w : Wire.t) : string option =
  match w with Wire.Keyword s | Wire.String s -> Some s | _ -> None

let opts_wire_map (w : Wire.t) : Wire.t =
  match w with Wire.Map _ -> w | _ -> Wire.Map []

let block_map_wire (w : Wire.t) : Block_map.t =
  Outliner_op.block_map_of_wire w

let resolve_temp_id
    ?(replay_created : (string, Wire.t) Hashtbl.t option) (db : db)
    (datom_v : Wire.t) : Wire.t =
  let replace v =
    match v with
    | Wire.String s when Sync_state.uuid_string s -> (
        let u = Datascript.Util.uuid_canonicalize s in
        match
          Datascript.entity db (Lookup_ref ("block/uuid", Uuid u))
        with
        | Some e -> Wire.Int e.id
        | None -> v)
    | _ -> v
  in
  (* replay path only: a db/add e-position lookup-ref the tx itself
     creates is unresolvable on a fresh base and strict resolution
     kills the whole tx — map it to one deterministic string tempid
     shared by every item materializing that entity. Off by default:
     remote txs and dangling refs keep strict resolution *)
  let e_created_uuid e =
    match replay_created with
    | None -> None
    | Some created -> (
        match e with
        | Wire.Uuid u when Hashtbl.mem created u -> Some u
        | Wire.Array [ a ; Wire.Uuid u ] | Wire.List [ a ; Wire.Uuid u ]
          when a = Wire.keyword "block/uuid" && Hashtbl.mem created u -> Some u
        | _ -> None)
  in
  let replace_e op e =
    match replace e with
    | e' when e' <> e -> e'
    | _ -> (
        match e_created_uuid e with
        | Some u
          when op = Wire.keyword "db/add" && entity_of_wire_ref db e = None -> (
            (* join the creator's own e form when it is a usable
               tempid — mixing forms (db/add "t-1" :block/uuid u plus
               [:block/uuid u] refs) would otherwise split the entity *)
            match
              (match replay_created with
               | Some created -> Hashtbl.find_opt created u
               | None -> None)
            with
            | Some ce
              when (match ce with
                    | Wire.Uuid _ -> false
                    | Wire.Array [ a ; Wire.Uuid _ ]
                    | Wire.List [ a ; Wire.Uuid _ ] ->
                        a <> Wire.keyword "block/uuid"
                    | _ -> true) -> ce
            | _ -> Wire.String ("replay-created-" ^ u))
        | _ -> e)
  in
  match datom_v with
  | Wire.Array (op :: e :: a :: v :: rest)
  | Wire.List (op :: e :: a :: v :: rest)
    when op = Wire.keyword "db/add" || op = Wire.keyword "db/retract" ->
      let e' = replace_e op e in
      let v' =
        match a with
        | Wire.Keyword attr when ref_attr db attr -> replace v
        | _ -> v
      in
      Wire.Array (op :: e' :: a :: v' :: rest)
  | _ -> datom_v

let rec replay_canonical_outliner_op (conn : conn) (op_entry : Wire.t)
    ~repo : Wire.t option =
  let op, args =
    match Outliner_op.op_of_entry op_entry with
    | Some x -> x
    | None -> invalid_rebase_op op_entry (Wire.Map [])
  in
  let db = Conn.db conn in
  let resolve_blocks ids =
    List.filter_map (entity_of_wire_ref db) (replay_entity_id_coll db ids) in
  match (op, args) with
  | "save-block", [ block; opts ] ->
      let block_uuid = Wire.get "block/uuid" block in
      let block_ent =
        match block_uuid with
        | Some (Wire.Uuid u) ->
            Datascript.entity db (Lookup_ref ("block/uuid", Uuid u))
        | _ -> None
      in
      let block_base =
        block
        |> Wire.as_map
        |> List.filter (fun (k, _) -> k <> Wire.keyword "db/id" && k <> Wire.keyword "block/order")
        |> fun kvs -> Wire.Map kvs
      in
      let block' =
        Outliner_op_construct.rewrite_block_title_with_retracted_refs db block_base
      in
      let block' =
        Outliner_op.attach_title_page_refs conn (block_map_wire block')
      in
      (match block_ent with
       | None ->
           invalid_rebase_op (Wire.keyword op)
             (Wire.Map [ Wire.keyword "args", Wire.Array args
                       ; Wire.keyword "reason", Wire.keyword "missing-block" ])
       | Some _ -> ());
      ignore
        (let orphan_cleanup =
           match Wire.get "db-sync/preserve-orphan-pages?" opts with
           | Some (Wire.Bool true) -> Outliner_core.Deferred ignore
           | _ -> Outliner_core.Immediate
         in
         Outliner_core.save_block_conn ~orphan_cleanup conn block'
           (Outliner_op.save_opts_of (opts_wire_map opts))
           (block_map_wire opts));
      None
  | "insert-blocks", [ blocks; target_id; opts ] ->
      let opts = opts_wire_map opts in
      let sibling = Wire.get "sibling?" opts = Some (Wire.Bool true) in
      let replacement_deleted = replaced_target_deleted ~repo db target_id opts in
      let blocks = tx_items_of blocks in
      let blocks = match blocks with
        | first :: copies when replacement_deleted
            && Option.bind (Wire.get "block/uuid" first) (tx_item_block_uuid db)
               = tx_item_block_uuid db target_id -> copies
        | _ -> blocks
      in
      let excluded = lazy (List.fold_left (fun ids block ->
          let eid = Option.bind (Wire.get "block/uuid" block) (fun value ->
              Option.bind (entity_pos_uuid value) (fun uuid ->
                  Datascript.entid db "block/uuid" (Uuid uuid))) in
          Option.fold ~none:ids ~some:(fun id -> Int_set.add id ids) eid)
          Int_set.empty blocks) in
      let resolved =
        resolve_target_and_sibling ~repo ~opts ~excluded db target_id ~page_root_fallback:true sibling
      in
      (match resolved with
       | Some (target, sibling') -> (
           let blocks' =
             List.map (Outliner_op_construct.rewrite_block_title_with_retracted_refs db) blocks
           in
           match blocks' with
           | [] when replacement_deleted -> None
           | [] ->
               invalid_rebase_op (Wire.keyword op)
                 (Wire.Map [ Wire.keyword "args", Wire.Array args ])
           | _ ->
               let opts' =
                 Cljs_map.assoc (Cljs_map.dissoc_list opts placement_metadata_keys)
                   "sibling?" (Wire.Bool sibling')
               in
               let opts' =
                 if replacement_deleted then Cljs_map.assoc opts' "replace-empty-target?" (Wire.Bool false)
                 else opts'
               in
               ignore
                 (Outliner_core.insert_blocks_conn conn
                    (List.map block_map_wire blocks')
                    (Block_map.of_entity target)
                    (Outliner_op.insert_opts_of opts')
                    (block_map_wire opts'));
               None)
       | None ->
           invalid_rebase_op (Wire.keyword op)
             (Wire.Map [ Wire.keyword "args", Wire.Array args ]))
  | "apply-template", [ template_id; target_id; opts ] ->
      let opts = opts_wire_map opts in
      let sibling = Outliner_op.opt_bool opts "sibling?" in
      let replace_empty = Outliner_op.opt_bool opts "replace-empty-target?" in
      let replacement_deleted = replaced_target_deleted ~repo db target_id opts in
      let placement_opts =
        if replace_empty && not replacement_deleted then Cljs_map.dissoc_list opts placement_metadata_keys
        else opts
      in
      let resolved =
        resolve_target_and_sibling ~repo ~opts:placement_opts db target_id ~page_root_fallback:sibling sibling
      in
      let invalid reason =
        invalid_rebase_op (Wire.keyword op)
          (Wire.kw_map [ "args", Wire.Array args; "reason", Wire.keyword reason ])
      in
      let rebase_db_before = Sync_state.rebase_base_db repo in
      let template = entity_of_wire_ref db (replay_entity_id_value db template_id) in
      let template_uuid =
        match template with
        | Some template -> Ldb.uuid_value template "block/uuid"
        | None -> tx_item_block_uuid db template_id
      in
      (match template_uuid, resolved with
       | Some template_uuid, Some (target, sibling) ->
           let target_uuid =
             match Ldb.uuid_value target "block/uuid" with
             | Some uuid -> uuid
             | None -> invalid "missing-template-or-target-uuid"
           in
           let keep_replacement = replace_empty && not replacement_deleted in
           let template_blocks =
             Option.fold ~none:[] ~some:Wire.as_seq (Wire.get "template-blocks" opts)
             |> List.mapi (fun idx block ->
                 (* The first item edited the old target. The remaining
                    items are copies with their own identities. *)
                 if idx = 0 && replacement_deleted then None
                 else
                   let block = sanitize_template_block db rebase_db_before block in
                   let provenance = "logseq.property/used-template" in
                   let from_source =
                     match Option.bind (Wire.get provenance block) entity_pos_uuid with
                     | Some uuid -> uuid = template_uuid
                     | None -> idx = 0
                   in
                   let block =
                     if template = None && from_source then Cljs_map.dissoc block provenance else block
                   in
                   if wire_truthy (Wire.get "block/uuid" block) then Some block
                   else if idx = 0 && keep_replacement then
                     Some (Cljs_map.assoc block "block/uuid" (Wire.Uuid target_uuid))
                   else None)
             |> List.filter_map Fun.id
           in
           (* The outbox contains the applied copy. A live template is needed
              only when replay must retrieve the source blocks. *)
           if replacement_deleted && template_blocks = [] then ()
           else begin
             if template = None && template_blocks = [] then invalid "missing-template-blocks";
             let opts = Cljs_map.dissoc_list opts ("template-blocks" :: placement_metadata_keys) in
             let opts = Cljs_map.assoc opts "sibling?" (Wire.Bool sibling) in
             let opts =
               if replacement_deleted then Cljs_map.assoc opts "replace-empty-target?" (Wire.Bool false)
               else opts
             in
             let opts = match template_blocks with
               | [] -> opts
               | _ -> Cljs_map.assoc opts "template-blocks" (Wire.Array template_blocks)
             in
             ignore (Outliner_op.apply_ops conn
               (Wire.Array [ Outliner_op_construct.op_entry "apply-template"
                  [ Wire.Uuid template_uuid; Wire.Uuid target_uuid; opts ] ])
               (Wire.kw_map [ "gen-undo-ops?", Wire.Bool false ]));
           end;
           None
       | _ -> invalid "missing-template-or-target-block")
  | "move-blocks", [ ids; target_id; opts ] -> (
      let blocks = resolve_blocks ids in
      let opts = opts_wire_map opts in
      let sibling = Wire.get "sibling?" opts = Some (Wire.Bool true) in
      let excluded = lazy (List.fold_left (fun ids (block : entity) ->
          Int_set.add block.id ids) Int_set.empty blocks) in
      let resolved =
        (* A move onto a deleted parent cannot fall back to the page root. *)
        resolve_target_and_sibling ~repo ~opts ~excluded db
          ~page_root_fallback:sibling target_id sibling
      in
      match (blocks, resolved) with
      | _ :: _, Some (target, sibling') ->
          let opts =
            Cljs_map.assoc (Cljs_map.dissoc_list opts placement_metadata_keys) "sibling?" (Wire.Bool sibling')
          in
          Outliner_core.move_blocks_conn conn blocks target
            (Outliner_op.insert_opts_of opts) (block_map_wire opts);
          None
      | _ ->
          invalid_rebase_op (Wire.keyword op) (Wire.Map [ Wire.keyword "args", Wire.Array args ]))
  | "move-blocks-up-down", [ ids; up ] ->
      let blocks = resolve_blocks ids in
      let up = match up with Wire.Bool b -> b | _ -> false in
      (match blocks with
       | [] -> ()
       | _ -> Outliner_core.move_blocks_up_down_conn conn blocks up);
      None
  | "indent-outdent-blocks", [ ids; indent; opts ] ->
      let blocks = resolve_blocks ids in
      let indent = match indent with Wire.Bool b -> b | _ -> false in
      (match blocks with
       | [] ->
           invalid_rebase_op (Wire.keyword op)
             (Wire.Map [ Wire.keyword "args", Wire.Array args ])
       | _ ->
           Outliner_core.indent_outdent_blocks_conn conn blocks indent
             (block_map_wire (opts_wire_map opts)));
      None
  | "delete-blocks", [ ids; _opts ] ->
      let blocks = resolve_blocks ids in
      (match blocks with
       | [] -> ()
       | _ ->
           ignore
             (Outliner_core.delete_blocks_conn conn
                (List.map Block_map.of_entity blocks)
                (block_map_wire (opts_wire_map _opts))));
      None
  | "create-page", [ title; opts ] -> (
      let title_str =
        match title with Wire.String s -> s | _ -> ""
      in
      let opts = opts_wire_map opts in
      let opt_bool k =
        match Wire.get k opts with
        | Some (Wire.Bool b) -> b
        | _ -> false
      in
      let page_uuid =
        match Wire.get "uuid" opts with
        | Some (Wire.Uuid u) -> Some u
        | Some (Wire.String u) when Sync_state.uuid_string u -> Some u
        | _ -> None
      in
      let existing_page =
        (* A page, a tag or a property can share a title; only an entity
           of the kind being created is this page. *)
        let by_title =
          match Ldb.get_page db (String title_str) with
          | Some page
            when (not (Ldb.is_property page))
                 && opt_bool "class?" = Ldb.is_class page ->
              Some page
          | _ -> None
        in
        match page_uuid with
        | Some u -> (
            match
              Datascript.entity db (Lookup_ref ("block/uuid", Uuid u))
            with
            | Some e -> Some e
            | None -> by_title)
        | None -> by_title
      in
      match existing_page with
      | Some page when not (Ldb.recycled page) -> (
          let title_v =
            match Datascript.entity_attr page "block/title" with
            | Some (One_value (String s)) -> Wire.String s
            | _ -> Wire.Nil
          in
          let uuid_v =
            match Datascript.entity_attr page "block/uuid" with
            | Some (One_value (Uuid u)) -> Wire.Uuid u
            | _ -> Wire.Nil
          in
          Some (Wire.Array [ title_v; uuid_v ]))
      | _ ->
          (* cljs (outliner-page/create! conn title opts) — opts carries
             :uuid/:tags/:properties/flags; keep them on replay so the
             recreated page keeps the wire uuid *)
          let created_title, created_uuid =
            Outliner_page.create_bang conn title_str
              ~opts:(fun () ->
                Outliner_page.create db title_str
                    ?uuid:page_uuid
                    ?tags:
                      (match Wire.get "tags" opts with
                       | Some w -> Some (tx_items_of w)
                       | None -> None)
                    ?properties:
                      (match Wire.get "properties" opts with
                       | Some (Wire.Map kvs) ->
                           Some
                             (List.filter_map
                                (fun (k, v) ->
                                   match kw_str k with
                                   | Some s -> Some (s, v)
                                   | None -> None)
                                kvs)
                       | _ -> None)
                    ~persist_op:
                      (match Wire.get "persist-op?" opts with
                       | Some (Wire.Bool b) -> b
                       | _ -> true)
                    ~class_:(opt_bool "class?")
                    ~journal:(opt_bool "journal?")
                    ~today_journal:(opt_bool "today-journal?")
                    ~split_namespace:
                      (match Wire.get "split-namespace?" opts with
                       | Some (Wire.Bool b) -> b
                       | _ -> false)
                    ?class_ident_namespace:
                      (match Wire.get "class-ident-namespace" opts with
                       | Some (Wire.String s) -> Some s
                       | _ -> None)
                    ())
              ()
          in
          (* cljs create! returns [title page-uuid] *)
          Some
            (Wire.Array
               [ Wire.String created_title
               ; (match created_uuid with
                  | Some u -> Wire.Uuid u
                  | None -> Wire.Nil) ]))
  | "delete-page", [ page_uuid; opts ] ->
      (match page_uuid with
       | Wire.Uuid u | Wire.String u ->
           ignore (Outliner_page.delete_conn conn u (opts_wire_map opts))
       | _ -> ());
      None
  | "upsert-property", property_id :: schema :: rest -> (
      let opts = match rest with o :: _ -> opts_wire_map o | [] -> Wire.Map [] in
      let property_name =
        Option.bind (Wire.get "property-name" opts) kw_str
      in
      let properties =
        match Wire.get "properties" opts with
        | Some (Wire.Map kvs) ->
            List.filter_map
              (fun (k, v) -> Option.map (fun k' -> (k', v)) (kw_str k))
              kvs
        | _ -> []
      in
      ignore
        (Outliner_property.upsert_property conn (kw_str property_id) schema
           ~property_name ~properties);
      None)
  | "restore-recycled", [ root_id ] -> (
      let root_ref =
        match root_id with
        | Wire.Array [ a; _ ] | Wire.List [ a; _ ] when a = Wire.keyword "block/uuid" ->
            root_id
        | Wire.Uuid _ -> Wire.Array [ Wire.keyword "block/uuid"; root_id ]
        | _ -> root_id
      in
      let root = entity_of_wire_ref db root_ref in
      let tx_ops =
        match root with
        | Some r -> Outliner_recycle.restore_tx_data db r
        | None -> []
      in
      match tx_ops with
      | [] ->
          invalid_rebase_op (Wire.keyword op)
            (Wire.Map
               [ Wire.keyword "args", Wire.Array args
               ; Wire.keyword "reason", Wire.keyword "invalid-restore-target" ])
      | _ ->
          ignore
            (Db_tx.transact
               ~tx_meta:[ "outliner-op", Keyword "restore-recycled" ] conn
               tx_ops);
          None)
  | "recycle-delete-permanently", [ root_id ] -> (
      let root_ref =
        match root_id with
        | Wire.Array [ a; _ ] | Wire.List [ a; _ ] when a = Wire.keyword "block/uuid" ->
            root_id
        | Wire.Uuid _ -> Wire.Array [ Wire.keyword "block/uuid"; root_id ]
        | _ -> root_id
      in
      let root = entity_of_wire_ref db root_ref in
      match root with
      | Some r -> (
          match Outliner_recycle.permanently_delete_tx_data db r with
          | [] -> None
          | tx_ops ->
              (* cljs returns the transact report — callers/tests only need
                 truthy-vs-nil, so Bool true carries the same signal *)
              ignore
                (Db_tx.transact
                   ~tx_meta:
                     [ "outliner-op", Keyword "recycle-delete-permanently" ]
                   conn tx_ops);
              Some (Wire.Bool true))
      | None -> None)
  | "rename-page", [ _; _ ] -> Outliner_op.apply_op conn (Wire.Map []) op args
  | "transact", [ tx_data; tx_meta ] ->
      let tx_data =
        (* verbatim replay datoms carry bare uuid strings in entity
           position — an unresolvable one registers a tempid and
           materializes a uuid-less shell entity. Resolve each ref and
           drop ops whose targets are missing on this conn, same as the
           remote-apply and confirm pipelines do *)
        tx_items_of tx_data
        |> List.map (resolve_temp_id db)
        |> drop_missing_block_ref_ops db
        |> expand_block_retracts_to_descendants db
      in
      (match tx_data with
       | [] -> None
       | _ ->
           let tx_meta = Ds_wire.tx_meta_of_transit tx_meta in
           (match Db_transact.transact conn tx_data tx_meta with
            | Some report ->
                let fixups = replayed_block_page_fixups report in
                if fixups <> [] then
                  ignore (Db_tx.transact_sync conn fixups tx_meta)
            | None -> ());
           None)
  | _ -> None

and replayed_block_page_fixups ({ db_after; tx_data; _ } : tx_report) =
  let roots =
    List.filter_map
      (fun (d : datom) ->
         if d.a = "block/parent" || d.a = "block/page" then Some d.e else None)
      tx_data
  in
  let rec collect pending affected =
    match pending with
    | [] -> affected
    | id :: rest when Int_set.mem id affected -> collect rest affected
    | id :: rest ->
        (match Ldb.ent_of_id db_after id with
         | Some ent when not (Delete_blocks.page_anchor ent) ->
             let pending =
               Datascript.datoms db_after Avet ~a:"block/parent" ~v:(Ref id) ()
               |> Seq.fold_left (fun pending (d : datom) -> d.e :: pending) rest
             in
             collect pending (Int_set.add id affected)
         | _ -> collect rest affected)
  in
  let affected = collect roots Int_set.empty in
  let ref_id attr ent =
    match Ldb.value ent attr with Some (Ref id) -> Some id | _ -> None
  in
  let pages = Hashtbl.create 16 in
  let rec derive visiting id =
    match Hashtbl.find_opt pages id with
    | Some page -> page
    | None when Int_set.mem id visiting -> None
    | None ->
        let page =
          Option.bind (Ldb.ent_of_id db_after id) (fun ent ->
              Option.bind (Ldb.ref_ent ent "block/parent") (fun parent ->
                  if Delete_blocks.page_anchor parent then Some parent.id
                  else
                    match
                      if Int_set.mem parent.id affected
                      then derive (Int_set.add id visiting) parent.id
                      else None
                    with
                    | Some _ as page -> page
                    | None ->
                        Some (Option.value (ref_id "block/page" parent) ~default:parent.id)))
        in
        Hashtbl.add pages id page;
        page
  in
  Int_set.elements affected
  |> List.filter_map (fun id ->
         match derive Int_set.empty id, Ldb.ent_of_id db_after id with
         | Some page, Some ent when ref_id "block/page" ent <> Some page ->
             Some (Add (Entity_id id, "block/page", Ref page))
         | _ -> None)

and expand_block_retracts_to_descendants (db : db) (tx_data : Wire.t list)
    : Wire.t list =
  let roots =
    List.filter_map
      (fun item ->
         match item with
         | Wire.Array [ op; e ] | Wire.List [ op; e ]
           when op = Wire.keyword "db/retractEntity" || op = Wire.keyword "db.fn/retractEntity" -> (
             match entity_of_wire_ref db e with
             | Some ent -> Some ent.id
             | None -> None)
         | _ -> None)
      tx_data
  in
  let seen = Hashtbl.create 16 in
  List.iter (fun id -> Hashtbl.replace seen id ()) roots;
  let rec visit pending candidates =
    match pending with
    | [] -> List.rev candidates
    | id :: rest ->
        let children =
          Datascript.datoms db Avet ~a:"block/parent" ~v:(Ref id) ()
          |> Seq.filter_map (fun (datom : datom) ->
                 if Hashtbl.mem seen datom.e then None
                 else begin
                   Hashtbl.add seen datom.e ();
                   Some datom.e
                 end)
          |> List.of_seq
        in
        visit (List.rev_append children rest)
          (List.rev_append children candidates)
  in
  let candidates = visit roots [] |> Db_transact.detached_ids db tx_data in
  tx_data
  @ List.map (fun id -> Wire.Array [ Wire.keyword "db/retractEntity"; Wire.Int id ])
      candidates

(* ---- reverse / rebase ---- *)

(* uuids a tx actually creates: asserted via a block/uuid identity
   item. pending_tx_uuid_delta's e-position over-count deliberately
   (server upsert semantics), which would resurrect dangling
   e-refs — replay needs the strict set. Maps uuid → the creator
   item's e-position so refs can join a non-uuid creator form *)
let tx_self_created (items : Wire.t list) : (string, Wire.t) Hashtbl.t =
  let t = Hashtbl.create 16 in
  List.iter
    (fun item ->
      match item with
      | Wire.Array (op :: e :: a :: Wire.Uuid u :: _)
      | Wire.List (op :: e :: a :: Wire.Uuid u :: _)
        when op = Wire.keyword "db/add" && a = Wire.keyword "block/uuid" ->
          if not (Hashtbl.mem t u) then Hashtbl.replace t u e
      | _ -> ())
    items;
  t

(* A plain title edit needs only the committed before/after facts. Ignore
   historical timestamps, which may belong to a newer edit on the page.
   Validate the entire batch against one immutable db before writing. *)
let title_patch tx =
  let items = normalize_tx_data_for_rebase tx in
  let plain item =
    (tx_item_add item || tx_item_retract item) &&
    match tx_item_attr item with
    | Wire.Keyword ("block/updated-at" | "block/tx-id") -> true
    | Wire.Keyword "block/title" ->
        Option.is_some (entity_pos_uuid (tx_item_entity item))
        && (match item_nth item 3 with Wire.String _ -> true | _ -> false)
    | _ -> false in
  if not (List.for_all plain items) then None
  else
    let subjects = List.filter_map (fun item ->
        if tx_item_attr item = Wire.keyword "block/title" then
          entity_pos_uuid (tx_item_entity item)
        else None) items |> List.sort_uniq String.compare in
    let titles = List.filter_map (fun item ->
        if tx_item_add item && tx_item_attr item = Wire.keyword "block/title" then
          Option.map (fun u -> u, item_nth item 3) (entity_pos_uuid (tx_item_entity item))
        else None) items |> List.sort compare in
    if subjects <> [] && List.map fst titles = subjects then Some titles else None

let title_compensation db tx reversed =
  match title_patch tx, title_patch reversed with
  | Some expected, Some restore when
      List.map fst expected = List.map fst restore ->
      let live (uuid, title) =
        match Datascript.entid db "block/uuid" (Uuid uuid) with
        | None -> false
        | Some e ->
            find_datom db Eavt ~e ~a:"logseq.property/deleted-at" () = None &&
            (match find_datom db Eavt ~e ~a:"block/title" () with
             | Some d -> Ds_wire.transit_of_value d.v = title
             | None -> false)
      in
      if not (List.for_all live expected) then raise History_conflict
      else Some (List.map (fun (uuid, title) ->
          Wire.Array [Wire.keyword "db/add"; Wire.Array [Wire.keyword "block/uuid"; Wire.Uuid uuid];
                      Wire.keyword "block/title"; title]) restore)
  | Some _, Some _ -> raise History_conflict
  | _ -> None

type history_commit = { history_tx_id : string; delta : Wire.t option }

let history_items db reverse =
  let items = normalize_tx_data_for_rebase reverse in
  List.iter (fun item ->
      match tx_item_entity item, tx_item_attr item, item_nth item 3 with
      | Wire.Int id, _, _ when id >= 0 -> raise History_conflict
      | _, Wire.Keyword a, Wire.Int id when id >= 0 && ref_attr db a -> raise History_conflict
      | _ -> ()) items;
  let replay_created = tx_self_created items in
  let items = List.map (resolve_temp_id ~replay_created db) items in
  let live = drop_missing_block_ref_ops db items in
  if live = [] || List.compare_lengths live items <> 0 then raise History_conflict;
  List.iter (fun item ->
      match item with
      | Wire.Array [Wire.Keyword "db/add"; subject; Wire.Keyword "db/cardinality";
                    Wire.Keyword ("db.cardinality/one" | "one")] ->
          (match entity_of_wire_ref db subject with
           | Some e when Ldb.value e "db/cardinality" = Some (Keyword "db.cardinality/many") ->
               (match Ldb.ident_of e with
                | Some a when Seq.uncons (datoms db Aevt ~a ()) = None -> ()
                | _ -> raise History_conflict)
           | _ -> ())
      | Wire.Array [Wire.Keyword ("db/add" | "db/retract"); _; Wire.Keyword _; _] -> ()
      | Wire.Array [Wire.Keyword ("db/retractEntity" | "db.fn/retractEntity"); _] -> ()
      | _ -> raise History_conflict) live;
  live

let apply_history_data conn ~undo ~kind tx reverse meta =
  let db = Conn.db conn in
  if tx_items_of tx = [] || tx_items_of reverse = [] then raise History_conflict;
  match title_compensation db tx reverse with
  | Some titles -> Db_transact.transact conn titles meta
  | None ->
      let items = history_items db reverse in
      let retracted =
        if undo && (kind = "create-page" || kind = "apply-outliner-ops") then
          Db_transact.retracted_entities db items
        else [] in
      let pages, created_nonpages =
        List.partition
          (fun e -> Ldb.is_page e && not (Ldb.is_class e || Ldb.is_property e))
          retracted
      in
      (* Pure create-page batches may create classes/properties through page
         tags, but they never create ordinary blocks. An ordinary retracted
         block means the batch is input insertion/template work whose derived
         pages must follow the exact reverse rather than page-create recycling. *)
      let create_page_batch =
        pages <> []
        && not
             (List.exists
                (fun e ->
                  (not (Ldb.is_page e))
                  && not (Ldb.is_class e || Ldb.is_property e))
                created_nonpages)
      in
      let exact_reverse () =
        batch_transact_with_temp_conn conn meta (fun c ->
            match Db_transact.transact c items [] with
            | None -> raise History_conflict
            | Some report ->
                let fixups = replayed_block_page_fixups report in
                if fixups <> [] then ignore (Db_tx.transact_sync c fixups [])) ()
      in
      match pages, create_page_batch with
      | _ :: _, true ->
          (* Recycle user pages instead of hard-retracting their creation.
             Namespaced creates and creates that also allocate a new tag have
             several subjects in one history step. Apply the exact reverse only
             to the non-page entities created by that same step, plus page refs
             that would otherwise dangle after those entities are retracted. *)
          let page_ids = List.fold_left (fun s (e : entity) -> Int_set.add e.id s) Int_set.empty pages in
          let nonpage_ids = List.fold_left (fun s (e : entity) -> Int_set.add e.id s) Int_set.empty created_nonpages in
          let subject_id item =
            match entity_of_wire_ref db (tx_item_entity item) with
            | Some e -> Some e.id
            | None -> None
          in
          let covered item =
            match subject_id item with
            | Some id -> Int_set.mem id page_ids || Int_set.mem id nonpage_ids
            | None -> false
          in
          if not (List.for_all covered items) then begin
            (* apply-outliner-ops can mix ordinary edits to pre-existing
               blocks with a derived page created by a new link. That is not
               a pure page creation: exact reversal is the established LUI
               behavior. Keep strict refusal only for genuine create-page
               batches. *)
            if kind = "create-page" then raise History_conflict;
            exact_reverse ()
          end
          else
          let targets_created_nonpage item =
            match tx_item_attr item, item_nth item 3 with
            | Wire.Keyword a, v when ref_attr db a -> (
                match entity_of_wire_ref db v with
                | Some target -> Int_set.mem target.id nonpage_ids
                | None -> false)
            | _ -> false
          in
          let is_page_item item =
            match subject_id item with
            | Some id -> Int_set.mem id page_ids
            | None -> false
          in
          let reverse_nonpage_or_dangling =
            List.filter
              (fun item -> (not (is_page_item item)) || targets_created_nonpage item)
              items
          in
          let recycle_ops =
            List.concat_map
              (fun page -> Outliner_recycle.recycle_page_tx_data db page ())
              pages
          in
          let reverse_ops =
            Db_transact.tx_ops_of_tx_data db reverse_nonpage_or_dangling
          in
          batch_transact_with_temp_conn conn meta (fun c ->
              let report =
                Db_tx.transact_sync c (recycle_ops @ reverse_ops) []
              in
              let fixups = replayed_block_page_fixups report in
              if fixups <> [] then ignore (Db_tx.transact_sync c fixups [])) ()
      | _, _ -> exact_reverse ()

let commit_history repo conn tx_id ~undo policy (kind, tx, reverse) =
  let kind = match kind with
    | None when List.assoc_opt "db-sync/history-op" policy = Some (Keyword "apply-outliner-ops") ->
        "apply-outliner-ops"
    | Some name -> name
    | None -> raise History_conflict in
  if not (Outliner_op.supports_history kind) then raise History_conflict;
  if List.assoc_opt "db-sync/unsupported-history?" policy = Some (Bool true)
     || (Option.is_some (Sync_state.server_conn repo)
         && List.exists (fun data -> List.compare_length_with (tx_items_of data) !max_upload_request_datoms > 0)
              [tx; reverse]) then raise History_conflict;
  let history_tx_id = Uuid_gen.uuid () in
  let meta =
    [ "outliner-op", Keyword kind
    ; "local-tx?", Bool true
    ; "gen-undo-ops?", Bool false
    ; "persist-op?", Bool true
    ; "undo?", Bool undo
    ; "redo?", Bool (not undo)
    ; "db-sync/tx-id", Uuid history_tx_id
    ; "ui/perf-id", String history_tx_id
    ; "db-sync/source-tx-id", Uuid tx_id ] in
  let take_delta () =
    ignore (Db_listener.take_outliner_op_perf (Some history_tx_id));
    Db_listener.take_outliner_op_delta (Some history_tx_id) in
  let report =
    try apply_history_data conn ~undo ~kind tx reverse meta
    with e -> ignore (take_delta ()); raise e in
  let delta = take_delta () in
  if not (Option.exists (fun (r : tx_report) -> r.tx_data <> []) report) then
    raise History_conflict;
  Ok { history_tx_id; delta }

let apply_history_action repo tx_id undo (policy : tx_meta) =
  let refuse reason =
    Sync_client_op.retain_history repo tx_id;
    Error reason in
  let conn = match Worker_state.datascript_conn repo with
    | Some conn -> conn
    | None -> Sync_util.fail_fast "db-sync/missing-db"
        (Wire.Map [ Wire.keyword "repo", Wire.String repo
                  ; Wire.keyword "op", Wire.keyword "apply-history-action" ]) in
  try
    match Sync_client_op.history_transaction repo tx_id ~undo with
    | None -> refuse "history-conflict"
    | Some (Some "fix", _, _) -> Error "unsupported-history-action"
    | Some entry -> commit_history repo conn tx_id ~undo policy entry
  with
  | History_conflict -> refuse "history-conflict"
  | Db_listener.Pending_tx_rolled_back _ as error -> raise error
  | e ->
      Worker_log.error "undo-redo-failed" [ "repo", repo; "error", Printexc.to_string e ];
      refuse "error"

(* The fix must be computed on the shared confirmed state — the server
   conn — not the display conn: pending ops differ per client, so sibling
   sets computed on display state would produce different fixes and the
   clients' orders would diverge permanently. Lookup-ref keys resolve to
   display eids on transact. *)
let fix_tx repo (display_conn : conn) ~(jump_tx_data : datom list)
    (tx_meta : tx_meta) : unit =
  (* jump datoms carry server-conn eids (remote apply ran on server_conn),
     replayed datoms carry display eids — only the jump portion is valid
     input for a server-db evaluation *)
  let fixes =
    match Sync_state.server_conn repo with
    | Some server_conn ->
        Db_sync_order.dup_order_fix_ops (Conn.db server_conn) jump_tx_data
    | None -> []
  in
  (* fixes carry server-conn [:block/uuid u] lookup-refs that resolve
     against the display db at transact time. A pending replay can have
     deleted the target on display while it stays alive on the server
     conn — resolve each ref now and drop ops whose target is gone
     (the pending delete uploads anyway, so an order fix on a
     being-deleted entity is moot). cljs emits live-conn eids for the
     same conn it transacts on and never hits this. *)
  let display_db = Conn.db display_conn in
  let fixes =
    List.filter_map
      (fun (op : tx_op) ->
         match op with
         | Add (Lookup_ref _ as r, a, v) -> (
             match Datascript.entid_ref display_db r with
             | Some eid -> Some (Add (Entity_id eid, a, v))
             | None -> None)
         | _ -> Some op)
      fixes
  in
  if fixes <> [] then
    let _report =
      Datascript.transact_conn display_conn fixes
        ~tx_meta:
          (List.filter (fun (k, _) -> k <> "op") tx_meta
           @ [ ("op", Keyword "fix-duplicate-order") ])
    in
    ()

let sync_fix_tx_meta () : tx_meta =
  [ "outliner-op", Keyword "fix"
  ; "gen-undo-ops?", Bool false
  ; "db-sync/tx-id", Uuid (Uuid_gen.uuid ()) ]

(* ---- transact-remote-txs! ---- *)


exception Journal_missing_block of string

(* A server retracts the empty placeholder even when a replica has
   hydrated it. Use the actual pre-row value so the rollback ledger also
   records that value. The object removal can arrive in a later chunk. *)
let resolve_title_retraction db item =
  match item with
  | Wire.Array (Wire.Keyword "db/retract" :: e :: Wire.Keyword "block/title" :: Wire.String "" :: _)
  | Wire.List (Wire.Keyword "db/retract" :: e :: Wire.Keyword "block/title" :: Wire.String "" :: _) ->
      (match entity_of_wire_ref db e with
       | Some block when Ldb.value block Sync_large_title.large_title_object_attr <> None ->
           (match Ldb.string_value block "block/title" with
            | Some title -> Sync_large_title.assoc_datom_value item (Wire.String title)
            | None -> item)
       | _ -> item)
  | _ -> item

let transact_remote_txs
    ?(repo : string = "") (conn : conn)
    (remote_txs : Wire.t list) () : (Wire.t list * tx_report option) list =
  let rec loop remaining results =
    match remaining with
    | [] -> List.rev results
    | remote_tx :: rest ->
        let db = Conn.db conn in
        let raw_tx_data =
          match Wire.get "tx-data" remote_tx with
          | Some xs -> tx_items_of xs
          | None -> []
        in
        let remote_op =
          match Wire.get "outliner-op" remote_tx with
          | Some (Wire.Keyword s) -> s
          | _ -> ""
        in
        (* journal truth: journaled tx-data is the server's post-ingest,
           post-transact normalized output — every sanitize drop, cascade
           expansion, fixup and eid resolution is already baked in. Re-
           deriving any of it against this conn's transient state (pull-
           side sanitize, missing-ref rewrites, stale-entity drops)
           produces a different answer than the journal's, and every such
           divergence is permanent because the row is consumed once. A
           genuinely missing ref cannot appear in a correct journal —
           ingest would have dropped the item or its target journaled
           earlier — so strict transact resolution surfaces a broken
           prefix instead of silently patching it *)
        (* Match master's post-decryption collision handling: different
           ciphertext facts can become the same plaintext fact. Keep its
           assertion even if the journal lists the retract after the add.
           Translate any hydrated placeholder before comparing values. *)
        let tx_data =
          raw_tx_data
          |> List.map (fun item ->
              resolve_temp_id db item |> resolve_title_retraction db |> Ds_wire.value_of_transit)
          |> Db_sync_tx_sanitize.drop_conflicted_encrypted_retracts
          |> List.map Ds_wire.transit_of_value
        in
        (if tx_data = [] && raw_tx_data <> [] then
           Worker_log.warn "sync/remote-tx-emptied"
             [ "outliner-op", remote_op
             ; "raw-items"
             , String.concat "|"
                 (List.map
                    (fun (item : Wire.t) -> Transit_codec.to_string item)
                    (List.filteri (fun i _ -> i < 30) raw_tx_data)) ]);
        let report =
          match tx_data with
          | [] -> None
          | _ -> (
              try
                let r =
                  Db_transact.transact conn tx_data
                    (apply_tx_meta remote_tx)
                in
                Sync_apply.record_remote_asserted (Conn.db conn) repo
                  tx_data;
                r
              with e ->
                let items_dump =
                  String.concat ","
                    (List.map
                       (fun (item : Wire.t) -> Transit_codec.to_string item)
                       (List.filteri (fun i _ -> i < 40) tx_data))
                in
                Worker_log.error "db-sync/remote-tx-apply-failed"
                  [ "outliner-op", remote_op
                  ; "error", Printexc.to_string e
                  ; "tx-items", items_dump ];
                match e with
                | Db_transact.Missing_block_ref uuid -> raise (Journal_missing_block uuid)
                | _ -> raise e)
        in
        let results' =
          match tx_data with
          | [] -> results
          | _ -> (tx_data, report) :: results
        in
        loop rest results'
  in
  loop remote_txs []

(* ---- pending replay / display rebuild ---- *)

(* A stored pending .tx is verbatim truth: it either lands whole on the
   current base or waits for the upload-time rebase. A uuid ref that
   resolves nowhere — and isn't created inside this tx — means an
   earlier pending dep hasn't landed yet (or died), so the entry defers
   instead of dropping half its items into the projection. *)
let unresolvable_uuid_ref db ~created (w : Wire.t) : bool =
  match w with
  | Wire.String s when Sync_state.uuid_string s -> (
      let u = Datascript.Util.uuid_canonicalize s in
      (match Datascript.entity db (Lookup_ref ("block/uuid", Uuid u)) with
       | Some _ -> false
       | None -> not (Hashtbl.mem created u)))
  | Wire.Uuid u -> (
      match Outliner_op.entity_of_uuid db u with
      | Some _ -> false
      | None -> not (Hashtbl.mem created u))
  | Wire.Array [ a ; Wire.Uuid u ] | Wire.List [ a ; Wire.Uuid u ]
    when a = Wire.keyword "block/uuid" -> (
      match Outliner_op.entity_of_uuid db u with
      | Some _ -> false
      | None -> not (Hashtbl.mem created u))
  | _ -> false

let pending_tx_unresolvable db ~created (items : Wire.t list) : bool =
  List.exists
    (fun item ->
       match item with
       | Wire.Array (_ :: e :: a :: v :: _)
       | Wire.List (_ :: e :: a :: v :: _) ->
           unresolvable_uuid_ref db ~created e
           || (match a with
               | Wire.Keyword attr when ref_attr db attr -> (
                   unresolvable_uuid_ref db ~created v
                   ||
                   match v with
                   | Wire.Array xs | Wire.List xs | Wire.Set xs ->
                       List.exists (unresolvable_uuid_ref db ~created) xs
                   | _ -> false)
               | _ -> false)
       | _ -> false)
    items

let replay_pending_entry receipts repo (conn : conn)
    (local_tx : Sync_client_op.pending_tx_row) =
  let db = Conn.db conn in
  let unacknowledged = Sync_apply.unacknowledged_items receipts local_tx.tx_id in
  let items = unacknowledged ~required:[] (tx_items_of local_tx.tx)
              |> Sync_apply.skip_existing_journal_template_defaults db in
  match normalize_tx_data_for_rebase (Wire.Array items) with
  | _ :: _ as tx_data ->
      let replay_created = tx_self_created tx_data in
      if pending_tx_unresolvable db ~created:replay_created tx_data then begin
        Worker_log.info "db-sync/replay-deferred"
          [ "repo", repo
          ; "tx-id", local_tx.tx_id
          ; "outliner-op", Option.value local_tx.outliner_op ~default:"" ];
        `Deferred
      end else
        let tx_data =
          List.map (resolve_temp_id ~replay_created db) tx_data
          |> drop_cycle_parent_edges db
        in
        let migration_flags =
          match local_tx.outliner_op with
          | Some "db-migrate" -> Sync_apply.migration_tx_flags
          | _ -> []
        in
        let tx_meta =
          [ ( "outliner-op"
            , match local_tx.outliner_op with
              | Some op -> Keyword op
              | None -> Nil )
          ; "db-sync/replayed-tx-data?", Bool true ]
          @ migration_flags
        in
        ignore (Db_transact.transact conn tx_data tx_meta);
        `Applied
  | [] -> `Applied

(* Replays the pending queue verbatim, in order. An entry that can't
   land whole on the current base defers — it stays pending and the
   upload-time rebase pass decides whether its ops still produce a tx.
   Nothing here marks entries failed, so a single pass suffices. *)
let replay_pending_txs ?receipts ?tx_ids ?(require_complete = false) repo (conn : conn) : unit =
  let pending =
    match tx_ids with
    | Some ids -> Sync_client_op.get_pending_tx_rows_in repo ids
    | None -> pending_tx_rows repo () in
  Sync_state.replayed_pending_count :=
    !Sync_state.replayed_pending_count + List.length pending;
  if pending <> [] then begin
    (* replayed txs must not re-enter the client-ops queue — the flag
       suppresses enqueue for this pass *)
    let receipts = match receipts with
      | Some receipts -> receipts
      | None -> lazy (Sync_client_op.acknowledged_upload_fragments repo) in
    let prev_replay = !Sync_state.pending_replay in
    Sync_state.pending_replay := true;
    (try
       List.iter
         (fun (local_tx : Sync_client_op.pending_tx_row) ->
            let outcome =
              try replay_pending_entry receipts repo conn local_tx
              with e ->
                Worker_log.warn "db-sync/pending-replay-deferred"
                  [ "repo", repo
                  ; "tx-id", local_tx.tx_id
                  ; "outliner-op", Option.value local_tx.outliner_op ~default:""
                  ; "error", Printexc.to_string e ];
                `Deferred
            in
            if require_complete && outcome = `Deferred then
              failwith (Printf.sprintf
                "Cannot migrate graph: pending transaction %s could not be replayed"
                local_tx.tx_id))
         pending
     with e ->
       Sync_state.pending_replay := prev_replay;
       raise e);
    Sync_state.pending_replay := prev_replay
  end


(* Older outbox rows carry the inserted block's page in the normalized
   transaction. Match the block UUID because a compound transaction can
   edit more than one page. Only legacy entries need the index. *)
let insert_pages_by_uuid items =
  let pages = Hashtbl.create 8 in
  List.iter
    (function
      | Wire.Array (op :: subject :: attr :: value :: _)
      | Wire.List (op :: subject :: attr :: value :: _)
        when op = Wire.keyword "db/add" && attr = Wire.keyword "block/page" ->
          (match entity_pos_uuid subject, block_uuid_lookup_ref_value value with
           | Some uuid, Some page -> Hashtbl.replace pages uuid page
           | _ -> ())
      | _ -> ())
    items;
  pages

let recover_legacy_insert_page pages entry =
  match Outliner_op.op_of_entry entry with
  | Some ("insert-blocks", [ blocks; target; opts ])
    when Wire.get placement_ancestors_key opts = None ->
      let pages = Lazy.force pages in
      let page =
        Wire.as_seq blocks
        |> List.find_map (fun block ->
            Option.bind (Option.bind (Wire.get "block/uuid" block) uuid_str_of_wire)
              (Hashtbl.find_opt pages))
      in
      (match page with
       | Some uuid ->
           Outliner_op_construct.op_entry "insert-blocks"
             [ blocks; target
             ; Cljs_map.assoc opts placement_ancestors_key (Wire.Array [ Wire.Uuid uuid ]) ]
       | None -> entry)
  | _ -> entry

let deleted_template_buffer_save ~repo db save apply =
  match Outliner_op.op_of_entry save, Outliner_op.op_of_entry apply with
  | Some ("save-block", [ block; _ ]), Some ("apply-template", [ _; target; opts ]) ->
      replaced_target_deleted ~repo db target opts
      && Option.bind (Wire.get "block/uuid" block) (tx_item_block_uuid db)
         = tx_item_block_uuid db target
  | _ -> false

let exclude_settled_rebase_items db acknowledged remaining resolved =
  let mutation_key item =
    let entity = tx_item_entity item in
    let entity = Option.fold ~none:entity ~some:(fun uuid -> Wire.Uuid uuid)
        (entity_pos_uuid entity) in
    let attr = tx_item_attr item in
    let value =
      match attr with
      | Wire.Keyword name when Ldb.many_attr db name -> item_nth item 3
      | _ -> Wire.Nil in
    entity, attr, value in
  (* A previous resolution may already have removed the confirmed
     datoms. Use the journal receipts to protect those fields again. *)
  let settled = Hashtbl.create 16 in
  List.iter (List.iter (fun item -> Hashtbl.replace settled (mutation_key item) ())) acknowledged;
  List.iter (fun item -> Hashtbl.remove settled (mutation_key item)) remaining;
  List.filter (fun item -> not (Hashtbl.mem settled (mutation_key item))) resolved

(* A combined save + template has no single upload kind. Its fresh copies
   can still rebase away from a deleted target. This only affects whether
   the original upload can proceed after history has been invalidated. *)
let original_upload_kind (row : Sync_client_op.pending_tx_row) =
  match row.outliner_op with
  | None when List.exists (fun op ->
        match Outliner_op.op_of_entry op with
        | Some ("apply-template", _) -> true
        | _ -> false) (Lazy.force row.forward_outliner_ops) -> Some "apply-template"
  | kind -> kind

(* upload-time rebase: an entry whose stored .tx can't produce a legal
   wire tx gets a semantic re-derive — re-execute its recorded
   outliner ops on a throwaway conn seeded from the freshest local base
   and write the resolved tx back. The display keeps showing the stored
   resolution until the echo lands; this only decides whether the entry
   still produces a tx at all. *)
let rebase_pending_entry receipts (repo : string) (conn : conn)
    (local_tx : Sync_client_op.pending_tx_row) : bool =
  match Lazy.force local_tx.forward_outliner_ops with
  | [] -> false
  | forward_ops -> (
      let db = Conn.db conn in
      let original = tx_items_of local_tx.tx in
      let settled =
        lazy (Option.map
            (fun chunks ->
               chunks, unacknowledged_items receipts local_tx.tx_id ~required:[] original)
            (Hashtbl.find_opt (Lazy.force receipts).Sync_client_op.by_parent local_tx.tx_id)) in
      let subject item = entity_pos_uuid (tx_item_entity item) in
      let confirmed = Option.map Conn.db (Sync_state.server_conn repo) in
      (* Confirmed state rules out a live target. Earlier operations in
         this rebase can still create one on the temporary connection. *)
      let missing_save_target db op =
        match Outliner_op.op_of_entry op with
        | Some ("save-block", [ block; _ ]) ->
            (match Option.bind (Wire.get "block/uuid" block) entity_pos_uuid with
             | Some uuid when Outliner_op.entity_of_uuid db uuid = None
                 && Option.exists (fun confirmed ->
                     Outliner_op.entity_of_uuid confirmed uuid = None) confirmed -> Some uuid
             | _ -> None)
        | _ -> None in
      let temp_conn =
        Datascript.conn_from_db { db with storage_ref = None }
      in
      let reports = ref [] in
      let skipped_saves = ref [] in
      let replayed_ops = ref [] in
      let lid =
        Datascript.listen temp_conn "upload-rebase-collect"
          (fun r -> reports := r :: !reports)
      in
      let replay_succeeded =
        try
         Db_tx.with_temp_conn_cleanup temp_conn lid (fun () ->
             let ops =
               Outliner_op_construct.canonicalize_insert_ops
                 (Conn.db temp_conn) original forward_ops
               |> List.map (recover_legacy_insert_page (lazy (insert_pages_by_uuid original)))
             in
             let rec replay = function
               | [] -> ()
               | op :: rest ->
                   (match missing_save_target (Conn.db temp_conn) op, rest with
                    | Some uuid, _ -> skipped_saves := (uuid, op) :: !skipped_saves
                    | None, apply :: _ when deleted_template_buffer_save ~repo (Conn.db temp_conn) op apply ->
                        (* The buffer save belongs to the deleted target.
                           The template can still place independent copies. *)
                        ()
                    | None, _ ->
                        let before = !reports in
                        ignore (replay_canonical_outliner_op temp_conn op ~repo);
                        if !reports != before then replayed_ops := op :: !replayed_ops);
                   replay rest
             in
             replay ops);
         true
        with e when expected_stale_rebase_error e ->
          (* Keep the original payload for the strict upload pass
             to mark failed; independent entries can still upload. *)
          false
      in
      if not replay_succeeded then false
      else
        let datoms =
          List.concat_map (fun (r : tx_report) -> r.tx_data) (List.rev !reports) in
        let resolved = normalize_tx_data (Conn.db temp_conn) db datoms in
        let resolved =
          match resolved with
          | [] -> []
          | _ ->
              (match Lazy.force settled with
               | Some (chunks, remaining) ->
                   exclude_settled_rebase_items db chunks remaining resolved
               | None -> resolved) in
        let failed_items, failed_ops =
          match !skipped_saves with
          | [] -> [], []
          | saves ->
              let skipped = List.fold_left (fun ids (id, _) -> SSet.add id ids) SSet.empty saves in
              let pending = Option.fold ~none:original ~some:snd (Lazy.force settled) in
              let failed, content = List.fold_left (fun (ids, items) item ->
                  match subject item with
                  | Some id when SSet.mem id skipped
                      && tx_item_attr item <> Wire.keyword "block/updated-at" ->
                      SSet.add id ids, item :: items
                  | _ -> ids, items) (SSet.empty, []) pending in
              List.rev content, List.filter_map (fun (id, op) ->
                  if SSet.mem id failed then Some op else None) (List.rev saves) in
        match resolved, failed_items with
        | [], _ :: _ -> false
        | _ ->
            try
              Sync_client_op.update_local_tx_resolved ~failed_saves:(failed_items, failed_ops)
                ~rebase_ops:(List.rev !replayed_ops)
                repo local_tx.tx_id (Wire.Array resolved);
              true
            with e ->
              Worker_log.warn "db-sync/upload-rebase-failed"
                [ "repo", repo; "tx-id", local_tx.tx_id; "error", Printexc.to_string e ];
              false)


(* Display conns read shared index pages through each PSet's own
   set_storage (a read path independent of db.storage_ref), so the db's
   storage_ref must be None: any conn-level store path — transact/apply_report
   tail compaction, batch_transact's reset_schema epilogue, conn_from_db —
   would run context.store, which writes pending-mixed index nodes into the
   real durable pages via the set's own storage (a no-op storage wrapper
   cannot intercept that write) and re-adopts the indexes as deferred roots
   over phantom addresses. *)
let display_db_from_server (server_db : db) : db =
  { server_db with storage_ref = None }

(* The display conn's max_tx must stay strictly ahead of every rev already
   emitted on a server-state rebind: the frontend drops any render delta
   whose rev is not strictly greater than the last applied one, and
   db_before.max_tx is exactly that last applied rev — its delta already
   shipped. A rebound counter equal to it makes the synthesized jump delta
   collide and get silently ignored — the UI then shows stale state (e.g.
   an indent the db no longer has, or children that never mount). *)
let display_db_rebind_floor (rebound : db) ~(floor : int) : db =
  if rebound.max_tx <= floor then { rebound with max_tx = floor + 1 }
  else rebound

let display_conn_from_server (server_db : db) : conn =
  Datascript.conn_from_db (display_db_from_server server_db)

(* Compare only entities touched by the journal or pending overlay. Stable
   identities let an unchanged projection retain its display eids and revision.
   The delta also covers overlays discarded by an empty/sanitized journal. *)
let projection_changes (display : db) (projection : db)
    (items : Wire.t list) : bool * datom list =
  let refs = Hashtbl.create 64 in
  let known = ref true in
  List.iter
    (fun item ->
       let e = tx_item_entity item in
       let identity =
         match e with
         | Wire.Keyword _ -> Some e
         | _ ->
             Option.map
               (fun u -> Wire.Array [ Wire.keyword "block/uuid"; Wire.Uuid u ])
               (tx_item_block_uuid display e)
       in
       match identity with
       | Some r -> Hashtbl.replace refs (Db_normalize.item_key r) r
       | None -> known := false)
    items;
  let facts db r =
    match Datascript.entid_ref db (Ds_wire.entity_ref_of_transit r) with
    | None -> []
    | Some e -> Datascript.datoms db Eavt ~e () |> List.of_seq
  in
  let display_memo = Db_normalize.create_memo () in
  let projection_memo = Db_normalize.create_memo () in
  let keyed memo db ds =
    let keys = Hashtbl.create (List.length ds) in
    List.iter
      (fun (d : datom) ->
         if d.a <> "block/tx-id" then begin
           let wire = Db_normalize.wire_of_datom d in
           let item = match Db_normalize.normalize_datom ~memo db db wire with
             | Some item -> item
             | None -> known := false; wire
           in
           Hashtbl.replace keys
             (Db_normalize.item_key (Db_normalize.take_wire item 4)) d
         end)
      ds;
    keys
  in
  let changes = Hashtbl.fold
      (fun _ r acc ->
         let before = keyed display_memo display (facts display r) in
         let after_facts = facts projection r in
         let after = keyed projection_memo projection after_facts in
         let removed = Hashtbl.fold
             (fun key d ds ->
                if Hashtbl.mem after key then ds
                else { d with added = false } :: ds) before [] in
         let added = Hashtbl.fold
             (fun key d ds ->
                if Hashtbl.mem before key then ds else d :: ds) after [] in
         if removed = [] && added = [] then acc
         else
           List.rev_append removed
             (List.rev_append added
                (List.rev_append
                   (List.filter (fun (d : datom) -> d.a = "block/tx-id") after_facts)
                   acc)))
      refs [] in
  (!known && changes = [], changes)

(* Build the confirmed base plus pending overlay off-screen. Journal echoes
   that already match the display must not rebind eids or publish stale titles. *)
let rebuild_display ?changed_items ?receipts repo ~(jump_tx_data : datom list) : unit =
  match Sync_state.server_conn repo, Worker_state.datascript_conn repo with
  | Some server_conn, Some display_conn ->
      let db_before = Conn.db display_conn in
      let projection = display_conn_from_server (Conn.db server_conn) in
      let replay_reports = ref [] in
      let lid = Datascript.listen projection "pending-replay-collect"
          (fun r -> replay_reports := r :: !replay_reports) in
      Db_tx.with_temp_conn_cleanup projection lid
        (fun () -> replay_pending_txs ?receipts repo projection);
      let db_after = Conn.db projection in
      let unchanged, projection_delta = match changed_items with
        | Some items -> projection_changes db_before db_after items
        | None -> false, []
      in
      if not unchanged then begin
        Conn.update_db display_conn (fun _ ->
            display_db_rebind_floor db_after ~floor:db_before.max_tx);
        let replayed = List.concat_map
            (fun (r : tx_report) -> r.tx_data) (List.rev !replay_reports) in
        let tx_data = jump_tx_data @ replayed @ projection_delta in
        if tx_data <> [] then
          Db_listener.commit_synthesized_report repo display_conn
            { db_before; db_after = Conn.db display_conn; tx_data
            ; tempids = []; tx_meta = [ "rtc-tx?", Bool true ] }
      end;
      fix_tx repo display_conn ~jump_tx_data (sync_fix_tx_meta ())
  | _ -> ()

let init () =
  Sync_apply.rebase_pending_entry_fn := rebase_pending_entry;
  Sync_apply.rebuild_display_fn :=
    (fun repo -> rebuild_display repo ~jump_tx_data:[])


type unapply_result = { changed : bool; complete : bool }

(* Pending entries may have their forward datoms persisted on the conn
   being split: pre-upgrade graphs wrote them under the old model, and a
   mid-session split still applies local ops directly to the only conn
   that exists. Un-applying each entry's stored reversed tx newest-first
   restores the server conn to confirmed-only before the display
   projection is built — replay then re-derives every pending effect
   forward. Entries whose forward never touched the conn are no-ops:
   reversed retracts miss absent datoms and re-adds of still-present
   originals dedup away. Per-row errors (e.g. a lookup-ref left dangling
   after a later row's un-apply) warn and move on to the next entry. *)
let unapply_persisted_pending_txs repo (conn : conn) : unapply_result =
  let changed = ref false in
  let key = Datascript.listen conn "unapply-pending"
      (fun report -> if report.tx_data <> [] then changed := true) in
  Db_tx.with_temp_conn_cleanup conn key (fun () ->
    (* logseq.kv/* ident entities are graph bookkeeping (graph-uuid,
       graph-remote?, gc markers), not pending user data — pending rows
       can contain them (e.g. upload's identity write), and un-applying
       those would strip the remote flag off the server conn. The eid
       set is computed once (bounded ident walk) — keyword and
       lookup-ref subjects carry the ident string inline and never
       need a resolve *)
    let kv_eids =
      let acc = ref Int_set.empty in
      Datascript.datoms (Conn.db conn) Aevt ~a:"db/ident" ()
      |> Seq.iter (fun (d : datom) ->
             match d.v with
             | Keyword s | String s
               when String.length s >= 10
                    && String.sub s 0 10 = "logseq.kv/" ->
                 acc := Int_set.add d.e !acc
             | _ -> ());
      !acc
    in
    let touches_kv_item (item : Wire.t) : bool =
      let kv_ident (s : string) : bool =
        String.length s >= 10 && String.sub s 0 10 = "logseq.kv/"
      in
      let target =
        match item with
        | Wire.Array (_ :: e :: _) | Wire.List (_ :: e :: _) -> e
        | _ -> Wire.Nil
      in
      match target with
      | Wire.Keyword s -> kv_ident s
      | Wire.String s ->
          (* db_absent eid_tempid encodes idents as ":ident" — strip the
             prefix so a pending-created logseq.kv/* entity is still
             recognized as bookkeeping *)
          kv_ident
            (if String.length s > 0 && s.[0] = ':'
             then String.sub s 1 (String.length s - 1)
             else s)
      | Wire.Array [ a ; Wire.Keyword s ] | Wire.List [ a ; Wire.Keyword s ]
      | Wire.Array [ a ; Wire.String s ] | Wire.List [ a ; Wire.String s ]
        when a = Wire.keyword "db/ident" ->
          kv_ident s
      | Wire.Int n -> Int_set.mem n kv_eids
      | Wire.Int64 n -> (
          match Int64.to_int n with
          | n' when Int64.of_int n' = n -> Int_set.mem n' kv_eids
          | _ -> false)
      | _ -> false
    in
    (* attr entities whose ident is built-in (anything outside the
       user.* namespaces) are graph bookkeeping like logseq.kv/*
       entities — every peer derives them from its own seed with the
       same deterministic content, so un-applying their retractions only
       churns the schema: the fork drops the schema attr when an
       entity's db/ident retracts and re-asserts it bare on re-create,
       losing declared-only flags like :db/index (every subsequent
       :avet access on block/parent then throws — the checksum listener
       crashes on each commit and sync counters never converge).
       Retraction items that target a bookkeeping attr entity are
       skipped; adds still apply so a pending delete still resurrects
       the entity. *)
    let builtin_attr_eids =
      let acc = ref Int_set.empty in
      Datascript.datoms (Conn.db conn) Aevt ~a:"db/ident" ()
      |> Seq.iter (fun (d : datom) ->
             match d.v with
             | Keyword s | String s
               when not
                      (String.length s >= 5
                       && String.sub s 0 5 = "user.") ->
                 acc := Int_set.add d.e !acc
             | _ -> ());
      !acc
    in
    let touches_builtin_attr (db : db) (item : Wire.t) : bool =
      let target =
        match item with
        | Wire.Array (op :: e :: _) | Wire.List (op :: e :: _)
          when op = Wire.keyword "db/retract"
               || op = Wire.keyword "db/retractEntity"
               || op = Wire.keyword "db.fn/retractEntity" -> e
        | _ -> Wire.Nil
      in
      match Sync_apply.entity_of_wire_ref db target with
      | Some ent -> Int_set.mem ent.id builtin_attr_eids
      | None -> false
    in
    (* attr classification (ref?/card-many?) is schema-level — stable
       for the whole pass; cache per attr to avoid a counted_entity
       seek per item *)
    let attr_class =
      let cache = Hashtbl.create 32 in
      fun (db : db) (a : string) ->
        match Hashtbl.find_opt cache a with
        | Some r -> r
        | None ->
            let r = (Ldb.ref_attr db a, Ldb.many_attr db a) in
            Hashtbl.replace cache a r;
            r
    in
    let is_retract_entity_item (item : Wire.t) : bool =
      match item with
      | Wire.Array (op :: _) | Wire.List (op :: _) ->
          op = Wire.keyword "db/retractEntity" || op = Wire.keyword "db.fn/retractEntity"
      | _ -> false
    in
    (* a reversed db/add restores the value a pending write evicted —
       but it must never stomp a LATER confirmed value: apply the
       restore only while the phantom is intact, i.e. the conn still
       shows the state this row's forward tx left. For a retractEntity
       forward that means the entity is still absent — a confirmed
       re-create wins wholesale. For an attr-level retract it means the
       attr is still empty. For an add it means the forward value is
       still present. card-many adds can't stomp a value (they merge),
       so they only need the retractEntity check *)
    let stale_restores (db : db) ~(forward_items : Wire.t list)
        (items : Wire.t list) : Wire.t list =
      (* index the row's forward items once — per-item rescans are
         O(reversed × forward) on bulk pending ops *)
      let attr_key (e_w : Wire.t) (a : string) : string =
        Transit_codec.to_string (Wire.Array [ e_w; Wire.Keyword a ])
      in
      (* A normalized delete uses [:block/uuid u]. Its inverse restores
         the same entity using the string form of u as a tempid. *)
      let deletion_target e =
        match entity_pos_uuid e with
        | Some uuid -> Wire.Uuid uuid
        | None -> e
      in
      let fw_retracts_ent_tbl = Hashtbl.create 8 in
      let fw_retracts_attr_tbl = Hashtbl.create 16 in
      let fw_vals_tbl = Hashtbl.create 16 in
      let push_val e_w a_w v' =
        match a_w with
        | Wire.Keyword s | Wire.Symbol s ->
            let k = attr_key e_w s in
            let rest =
              match Hashtbl.find_opt fw_vals_tbl k with
              | Some l -> l
              | None -> []
            in
            Hashtbl.replace fw_vals_tbl k (v' :: rest)
        | _ -> ()
      in
      List.iter
        (fun item ->
          match item with
          | Wire.Array (op :: e' :: _) | Wire.List (op :: e' :: _)
            when op = Wire.keyword "db/retractEntity"
                 || op = Wire.keyword "db.fn/retractEntity" ->
              Hashtbl.replace fw_retracts_ent_tbl (deletion_target e') ()
          | Wire.Array (op :: e' :: a' :: _) | Wire.List (op :: e' :: a' :: _)
            when op = Wire.keyword "db/retract" -> (
              match a' with
              | Wire.Keyword s | Wire.Symbol s ->
                  Hashtbl.replace fw_retracts_attr_tbl (attr_key e' s) ()
              | _ -> ())
          (* values the forward tx wrote to (e,a): db/add carries the
             new value at position 3, db/cas at position 4 (after the
             old value). A db/retract writes nothing — it must not
             count as a forward value or the intact check below would
             demand the conn still hold a value the forward removed,
             dropping the legit restore *)
          | Wire.Array (op :: e' :: a' :: v' :: _)
          | Wire.List (op :: e' :: a' :: v' :: _)
            when op = Wire.keyword "db/add" -> push_val e' a' v'
          | Wire.Array (op :: e' :: a' :: _ :: v' :: _)
          | Wire.List (op :: e' :: a' :: _ :: v' :: _)
            when op = Wire.keyword "db/cas" -> push_val e' a' v'
          | _ -> ())
        forward_items;
      let forward_retracts_entity (e_w : Wire.t) : bool =
        Hashtbl.mem fw_retracts_ent_tbl (deletion_target e_w)
      in
      let forward_retracts_attr (e_w : Wire.t) (a : string) : bool =
        Hashtbl.mem fw_retracts_attr_tbl (attr_key e_w a)
      in
      let forward_vals (e_w : Wire.t) (a : string) : Wire.t list =
        match Hashtbl.find_opt fw_vals_tbl (attr_key e_w a) with
        | Some l -> l
        | None -> []
      in
      let phantom_intact (e_w : Wire.t) (a : string) (v_w : Wire.t) : bool =
        match forward_vals e_w a with
        | [] ->
            (* Restore only an empty slot. A normalized retractEntity
               omits the individual retracts of incoming refs, so also
               check for a deleted target that is still absent. *)
            (forward_retracts_attr e_w a
             || (fst (attr_class db a) && forward_retracts_entity v_w
                 && entity_of_wire_ref db (deletion_target v_w) = None))
            && (match entity_of_wire_ref db e_w with
                | None -> false
                | Some ent -> Datascript.entity_attr ent a = None)
        | fvs -> (
            match entity_of_wire_ref db e_w with
            | None -> false
            | Some ent -> (
                let match_val (wv : Wire.t) (dv : value) : bool =
                  match dv with
                  | Ref eid -> (
                      match entity_of_wire_ref db wv with
                      | Some re -> re.id = eid
                      | None -> false)
                  | _ -> Ds_wire.value_of_transit wv = dv
                in
                let match_ent (wv : Wire.t) (te : tx_entity) : bool =
                  match entity_of_wire_ref db wv, te.db_id with
                  | Some re, Some (Entity_id eid) -> re.id = eid
                  | _ -> false
                in
                match Datascript.entity_attr ent a with
                | Some (One_value dv) ->
                    List.exists (fun wv -> match_val wv dv) fvs
                | Some (One_entity te) ->
                    List.exists (fun wv -> match_ent wv te) fvs
                | Some (Many_values dvs) ->
                    List.exists
                      (fun wv -> List.exists (match_val wv) dvs)
                      fvs
                | Some (Many_entities tes) ->
                    List.exists
                      (fun wv -> List.exists (match_ent wv) tes)
                      fvs
                | None -> false))
      in
      (* reversed items carry bare local eids — resolving the subject
         back to a uuid fails once the entity is gone, so a remote-deleted
         entity must be recognized by VALUE: a reversed add whose
         (e, block/uuid, u) re-asserts a uuid the remote side deleted
         poisons every item for that subject. remote-deleted is not a
         ledger — remote_touched ∩ conn-absent reconstructs it *)
      let remote_deleted = Sync_state.remote_deleted repo in

      let deleted_readded_subject (i : Wire.t) : string option =
        match i with
        | Wire.Array (op :: e_w :: a_w :: v_w :: _)
        | Wire.List (op :: e_w :: a_w :: v_w :: _)
          when op = Wire.keyword "db/add" -> (
            let uuid_of_value = Sync_apply.uuid_str_of_wire in
            match a_w with
            | Wire.Keyword "block/uuid" | Wire.Symbol "block/uuid" -> (
                match uuid_of_value v_w with
                | Some u when SSet.mem u remote_deleted ->
                    Some (Transit_codec.to_string e_w)
                | _ -> None)
            | _ -> None)
        | _ -> None
      in
      let poisoned =
        List.fold_left
          (fun acc i ->
             match deleted_readded_subject i with
             | Some k -> SSet.add k acc
             | None -> acc)
          SSet.empty items
      in
      List.filter
        (fun item ->
          match item with
          | Wire.Array (op :: e_w :: a_w :: v_w :: _)
          | Wire.List (op :: e_w :: a_w :: v_w :: _)
            when op = Wire.keyword "db/add" ->
              if
                SSet.mem (Transit_codec.to_string e_w) poisoned
              then false
              else if forward_retracts_entity e_w then
                (* the forward deleted the whole entity: resurrect it
                   only while it is still absent — a confirmed
                   re-create wins wholesale. Absent because the remote
                   side deleted it is NOT a green light: re-adding its
                   datoms resurrects an entity the server dropped, and
                   the pending delete then fails replay as vacuous so
                   the resurrection never unwinds *)
                entity_of_wire_ref db (deletion_target e_w) = None
                && (match Sync_apply.tx_item_block_uuid db e_w with
                    | Some u ->
                        not (SSet.mem u remote_deleted)
                    | None -> true)
              else (
                match a_w with
                | Wire.Keyword a | Wire.Symbol a
                  when not (snd (attr_class db a)) ->
                    phantom_intact e_w a v_w
                | _ -> true)
          | _ -> true)
        items
    in
    let any_failed = ref false in
    let stored_items (s : string option) : Wire.t list =
      match s with
      | Some s -> tx_items_of (Transit_codec.of_string s)
      | None -> []
    in
    let unconfirmed = Sync_client_op.get_unconfirmed_tx_data repo in
    let pending_created_uuids, unconfirmed_tx_stamps =
      List.fold_left
        (fun (uuids, stamps) (e : Sync_client_op.unconfirmed_tx_row) ->
          List.fold_left
            (fun (uuids, stamps) item ->
               match item with
               | Wire.Array (_ :: _ :: a :: v :: t)
               | Wire.List (_ :: _ :: a :: v :: t) -> (
                   let stamps' =
                     match t with
                     | [ Wire.Int n ] -> Int_set.add n stamps
                     | [ Wire.Int64 n ] -> Int_set.add (Int64.to_int n) stamps
                     | _ -> stamps
                   in
                   match a with
                   | Wire.Keyword "block/uuid" | Wire.Symbol "block/uuid"
                     -> (
                       match v with
                       | Wire.Uuid s | Wire.String s -> s :: uuids, stamps'
                       | _ -> uuids, stamps')
                   | _ -> uuids, stamps')
               | _ -> uuids, stamps)
            (uuids, stamps) (stored_items e.un_normalized_tx_data))
        ([], Int_set.empty) unconfirmed
    in
    (* Undoing a later row can restore a pending value with a fresh
       tx stamp. Only the original graph's stamps can tell us whether a
       matching datom already belonged to a confirmed edit. *)
    let original = Conn.db conn in
    let confirmed_owned_retract (db : db) (item : Wire.t) : bool =
      match item with
      | Wire.Array (op :: e_w :: a_w :: v_w :: _)
      | Wire.List (op :: e_w :: a_w :: v_w :: _)
        when op = Wire.keyword "db/retract" -> (
          match a_w with
          | Wire.Keyword a | Wire.Symbol a -> (
              let asserted =
                SSet.mem
                  (Sync_apply.asserted_key_of_item db e_w a v_w)
                  (Sync_state.remote_asserted repo)
              in
              if asserted then true
              else
                match Sync_apply.entity_of_wire_ref db e_w with
                | None -> false
                | Some ent ->
                    (* the other confirmed-ownership signal: a live
                       datom whose stamp predates this row's pending
                       state (snapshot-restored or otherwise
                       unrecorded). Remote re-asserts keep the
                       unconfirmed stamp — those are caught by
                       remote_asserted above *)
                    let value_eq (wv : Wire.t) (dv : value) : bool =
                      match dv with
                      | Ref eid -> (
                          match Sync_apply.entity_of_wire_ref db wv with
                          | Some re -> re.id = eid
                          | None -> false)
                      | _ -> Ds_wire.value_of_transit wv = dv
                    in
                    Seq.exists
                      (fun (d : datom) ->
                         d.a = a && value_eq v_w d.v
                         && not (Int_set.mem d.tx unconfirmed_tx_stamps))
                      (fun () ->
                         Datascript.datoms original Datascript.Eavt ~e:ent.id
                           () ()))
          | _ -> false)
      | _ -> false
    in
    (* mirror image on the restore side: a reversed db/add puts back
       the value this row's forward retract evicted. Confirmed state
       wins when it explicitly dropped the same (e,a,v) — a remote
       retract recorded in remote_retracted — or, for cardinality-one
       attrs, when remote_asserted shows a different live value: the
       restore would resurrect a value the journal superseded *)
    let remote_superseded_add (db : db) (item : Wire.t) : bool =
      match item with
      | Wire.Array (op :: e_w :: a_w :: v_w :: _)
      | Wire.List (op :: e_w :: a_w :: v_w :: _)
        when op = Wire.keyword "db/add" -> (
          match a_w with
          | Wire.Keyword a | Wire.Symbol a -> (
              let key = Sync_apply.asserted_key_of_item db e_w a v_w in
              if SSet.mem key (Sync_state.remote_retracted repo) then
                true
              else if not (snd (attr_class db a)) then begin
                (* card-one: any other asserted value on (e,a) means
                   confirmed state holds a different live value *)
                let prefix =
                  Sync_apply.asserted_e_key_of_wire db e_w ^ "" ^ a
                  ^ ""
                in
                SSet.exists
                  (fun k ->
                     String.length k > String.length prefix
                     && String.sub k 0 (String.length prefix) = prefix
                     && k <> key)
                  (Sync_state.remote_asserted repo)
              end
              else false)
          | _ -> false)
      | _ -> false
    in
    unconfirmed
    |> List.rev
    |> List.iter (fun (e : Sync_client_op.unconfirmed_tx_row) ->
           try
             let db = Conn.db conn in
             match
               stored_items e.un_reversed_tx_data
               |> List.filter (fun i -> not (touches_kv_item i))
               |> List.filter (fun i -> not (touches_builtin_attr db i))
               (* a failed row's reject usually already rolled its
                  reversed tx back on the durable conn — a second
                  retractEntity would delete an entity re-created in
                  between. Every other reversed shape is idempotent
                  under the stale-restore guards, so strip only these *)
               |> List.filter (fun i ->
                      not e.un_failed || not (is_retract_entity_item i))
               |> stale_restores db
                    ~forward_items:(stored_items e.un_normalized_tx_data)
               |> List.filter
                    (fun i -> not (confirmed_owned_retract db i))
               |> List.filter
                    (fun i -> not (remote_superseded_add db i))
             with
             | [] -> ()
             | items ->
                 (* stored reversed datoms carry bare uuid strings in
                    entity position — resolve each ref; an unresolvable
                    one means the target is gone and there is nothing to
                    undo, so the item is a no-op *)
                 let replay_created = tx_self_created items in
                 let items =
                   items
                   |> List.map (resolve_temp_id ~replay_created db)
                   |> drop_missing_block_ref_ops db
                 in
                 ignore
                   (Db_transact.transact conn items
                      [ "persist-op?", Bool false
                      ; "skip-validate-db?", Bool true ])
           with exn ->
             any_failed := true;
             Worker_log.warn "db-sync/unapply-pending-failed"
               [ "repo", repo; "tx-id", e.un_tx_id
               ; "error", Printexc.to_string exn ]);
    (* pending-created sweep: a uuid introduced only by an unconfirmed
       row must not survive on the durable conn — confirmed state never
       had it. Failed rows skip their reversed retractEntity (the reject
       usually already rolled it back), and when a later unapplied row
       resurrected or stubbed the entity first, nothing else removes
       it — the phantom uuid shell diverges every conn permanently *)
    (* an entity is a phantom only when every datom it carries was
       committed by an unconfirmed row: a verbatim tx that merely
       re-asserts [:block/uuid u] on an already-confirmed entity looks
       identical to a create at the wire level, so the uuid alone can't
       mark ownership. Any confirmed-stamp datom means confirmed state
       reached this entity — retracting it would drop a server-known
       entity every replica shares *)
    (* confirmed-knowledge check beyond stamps: a verbatim confirmed tx
       that merely re-asserts an existing (e,a,v) leaves the local
       unconfirmed stamp in place, so stamp inspection alone marks a
       shared entity phantom. remote_asserted records exactly which
       subjects confirmed txs touched — any uuid asserted there is
       server-known regardless of which stamp its datoms carry *)
    let asserted_uuids =
      SSet.fold
        (fun (k : string) acc ->
           match String.index_opt k ':' with
           | Some i when i > 0 && k.[0] = 'u' ->
               SSet.add (String.sub k 1 (i - 1)) acc
           | _ -> acc)
        (Sync_state.remote_asserted repo) SSet.empty
    in
    let phantom_entity db (ent : entity) : bool =
      let confirmed =
        Seq.exists
          (fun (d : datom) -> not (Int_set.mem d.tx unconfirmed_tx_stamps))
          (fun () -> Datascript.datoms db Datascript.Eavt ~e:ent.id () ())
      in
      not confirmed
    in
    (let db = Conn.db conn in
     let sweep_items =
       pending_created_uuids
       |> List.filter_map (fun u ->
              match Outliner_op.entity_of_uuid db u with
              | Some ent when phantom_entity db ent
                              && not (SSet.mem u asserted_uuids)
                              && not
                                   (SSet.mem u
                                      (Sync_state.remote_touched repo)) ->
                  Some
                    (Wire.Array
                       [ Wire.keyword "db/retractEntity"
                       ; Wire.Array [ Wire.keyword "block/uuid"; Wire.Uuid u ] ])
              | _ -> None)
     in
     match sweep_items with
     | [] -> ()
     | items ->
         (try
            ignore
              (Db_transact.transact conn items
                 [ "persist-op?", Bool false
                 ; "skip-validate-db?", Bool true ])
          with exn ->
            any_failed := true;
            Worker_log.warn "db-sync/unapply-pending-sweep-failed"
              [ "repo", repo; "error", Printexc.to_string exn ]));
    (* a skipped row keeps its phantom datoms on the conn — don't mark
       the pass done so the next open retries it (completed rows are
       idempotent: their phantom is already stripped) *)
    { changed = !changed; complete = not !any_failed })

(* A legacy graph can hold its only complete view on disk. Prove the
   pending queue can rebuild that view before publishing a new root.
   Ordinary projection rebuilds may still defer rows to upload rebase. *)
let prepare_pending_split repo conn =
  let original = Conn.db conn in
  let staged = display_conn_from_server original in
  let { changed; complete } = unapply_persisted_pending_txs repo staged in
  let durable = Option.is_some original.storage_ref in
  if durable && not complete then
    failwith "Cannot migrate graph: pending transactions could not be reversed";
  let base = Conn.db staged in
  let display = display_conn_from_server base in
  try
    replay_pending_txs ~require_complete:(durable && changed) repo display;
    let server =
      if not changed then conn
      else begin
        let checksum = Db_sync_checksum.recompute_checksum base in
        (* Binding storage publishes the staged indexes and an empty tail
           in one graph transaction. Only then advance client metadata. *)
        let publish () =
          Datascript.conn_from_db { base with storage_ref = original.storage_ref }
        in
        let server =
          match Worker_state.sqlite_conn repo with
          | Some db when durable -> Sync_journal_store.with_durable_write db publish
          | _ -> publish ()
        in
        Sync_client_op.update_local_checksum repo checksum base.max_tx;
        server
      end
    in
    if complete then Sync_client_op.mark_pending_unapply_done repo;
    server, display
  with exn ->
    Db_tx.release_flags display;
    raise exn

(* Remote graphs keep two conns: the storage-backed server conn
   holds only confirmed state (restored
   snapshot + remote txs + acked local txs); datascript_conn becomes a
   storage-less display projection replaying the pending queue forward.
   The commit listener moves to the display conn — server-conn transacts
   drive checksum and the synthesized jump report explicitly.
   ~unapply_pending:false is for the initial-upload split: the snapshot
   includes the current pending content, so those forward datoms stay. *)
let split_off_server_if_remote ?(unapply_pending = true) ?(listen = true) repo : unit =
  match Worker_state.datascript_conn repo with
  | None -> ()
  | Some conn ->
      let db = Conn.db conn in
      (* server_conn absent means this conn was never split — the display
         projection only exists once a server conn is registered *)
      if Sync_state.server_conn repo = None
         && Ldb.get_key_value db "logseq.kv/graph-remote?"
            = Some (Bool true)
         && not
              (Option.exists
                 (fun pending ->
                    match pending.Sync_client_op.phase with
                    | Creating { mode = Snapshot; _ } -> true
                    | _ -> false)
                 (Sync_client_op.snapshot_publication repo))
      then begin
        (* the pipeline-updates listener maintains new-db-graph-refs on
           the UI-visible conn (CLI path attaches it at init) — move it
           onto the display conn so local ops keep feeding it; the
           server conn must not take its writes *)
        let had_pipeline = Outliner_db_pipeline.has_listener conn in
        let migrate =
          unapply_pending && Sync_state.has_client_ops_conn repo
          && not (Sync_client_op.pending_unapply_done repo)
        in
        let server, display =
          if migrate then prepare_pending_split repo conn
          else conn, display_conn_from_server db
        in
        Datascript.unlisten conn "listen-db-changes!";
        Datascript.unlisten conn "pipeline-updates";
        (try
           Sync_state.set_server_conn repo server;
           Db_listener.listen_db_checksum repo server;
           (* the pre-split local view still carries ancestors a pending
              op's deleted target pointed at — the upload-time rebase
              climbs this chain *)
           Sync_state.set_rebase_base_db repo db;
           Worker_state.set_datascript_conn repo display;
           if listen then Db_listener.listen_db_changes repo display;
           if had_pipeline then Outliner_db_pipeline.add_listener display;
           if not migrate then replay_pending_txs repo display;
           if server != conn then Db_tx.release_flags conn
         with exn ->
           (* a throw mid-split must not leave server_conn registered
              with no display conn — a retry would early-return into
              the half-state with the commit listener detached *)
           Sync_state.drop_server_conn repo;
           Db_tx.release_flags display;
           Datascript.unlisten server "listen-db-sync-checksum";
           Worker_state.set_datascript_conn repo server;
           Db_listener.listen_db_changes repo server;
           if had_pipeline then Outliner_db_pipeline.add_listener server;
           raise exn)
      end

let sync_identity_retractions db : tx_op list =
  List.filter_map
    (fun ident ->
      match Datascript.entid db "db/ident" (Keyword ident) with
      | Some eid -> Some (RetractEntity (Entity_id eid))
      | None -> None)
    Graph_import_identity.remote_idents

(* Inverse of split_off_server_if_remote for a graph whose remote copy is
   gone. The display projection is the only db containing both confirmed
   state and pending local edits. Publish that projection back to the
   graph storage as one local conn before retiring the two sync conns.
   The pure transaction only rewrites sync metadata; it is intentionally
   adopted as the new local base. *)
let collapse_remote_projection_to_local repo : bool =
  match Worker_state.datascript_conn repo, Sync_state.server_conn repo with
  | Some display, Some server ->
      let display_db = Conn.db display in
      let storage_ref = (Conn.db server).storage_ref in
      let tx_ops = sync_identity_retractions display_db in
      let local_db =
        if tx_ops = [] then display_db
        else (Datascript.with_tx display_db tx_ops).db_after
      in
      let publish () =
        Datascript.conn_from_db { local_db with storage_ref }
      in
      let local_conn =
        match Worker_state.sqlite_conn repo, storage_ref with
        | Some sqlite, Some _ -> Sync_journal_store.with_durable_write sqlite publish
        | _ -> publish ()
      in
      let had_pipeline = Outliner_db_pipeline.has_listener display in
      Datascript.unlisten display "listen-db-changes!";
      Datascript.unlisten display "pipeline-updates";
      Datascript.unlisten server "listen-db-sync-checksum";
      Worker_state.set_datascript_conn repo local_conn;
      Sync_state.drop_server_conn repo;
      (* Positions, digests, and confirmed-write ledgers describe the
         deleted remote journal. Keeping them would leak that journal into
         a later explicit upload of the local copy. *)
      Hashtbl.remove Sync_apply.repo_latest_remote_tx repo;
      Hashtbl.remove Sync_apply.repo_latest_remote_checksum repo;
      Hashtbl.remove Sync_apply.repo_upload_stopped repo;
      Hashtbl.remove Sync_state.remote_asserted_keys repo;
      Hashtbl.remove Sync_state.remote_retracted_keys repo;
      Hashtbl.remove Sync_state.remote_touched_entities repo;
      Db_listener.listen_db_changes repo local_conn;
      if had_pipeline then Outliner_db_pipeline.add_listener local_conn;
      Db_tx.release_flags display;
      true
  | _ -> false

(* Finish an interrupted detach after reopening a graph. The deletion
   marker is written before either local store changes; both steps are
   idempotent, so repeating them converges without relying on the original
   websocket close still being available. *)
let recover_deleted_remote_graph repo : unit =
  if Sync_client_op.remote_deleted_graph_id repo <> None then begin
    let collapsed = collapse_remote_projection_to_local repo in
    let already_local =
      match Worker_state.datascript_conn repo with
      | Some conn ->
          Ldb.get_key_value (Conn.db conn) "logseq.kv/graph-remote?"
          <> Some (Bool true)
      | None -> false
    in
    (* A crash can occur after the graph publish but before metadata
       cleanup; in that state the collapse is already complete. If the
       graph is still remote and no collapse happened, keep the marker
       instead of discarding the only recovery evidence. *)
    if collapsed || already_local then
      Sync_client_op.detach_remote_sync_state repo
  end


(* ---- conflicts ---- *)

let sync_conflict_attrs = [ "block/title" ]

let tx_item_components (item : Wire.t) :
    (string * Wire.t * string * Wire.t) option =
  match item with
  | Wire.Array l | Wire.List l when List.length l >= 4 -> (
      match (List.nth l 0, List.nth l 2) with
      | Wire.Keyword op, Wire.Keyword a
        when (op = "db/add" || op = "db/retract")
             && List.mem a sync_conflict_attrs ->
          Some (op, List.nth l 1, a, List.nth l 3)
      | _ -> None)
  | _ -> None

let tx_entity_uuid (db : db) (temp_id_uuid : (Wire.t, string) Hashtbl.t)
    (e : Wire.t) : string option =
  match e with
  | Wire.Uuid s -> Some s
  | Wire.String s when Sync_state.uuid_string s -> Some s
  | Wire.Array [ a; u ] | Wire.List [ a; u ] when a = Wire.keyword "block/uuid" ->
      uuid_str_of_wire u
  | Wire.Int _ -> (
      match Hashtbl.find_opt temp_id_uuid e with
      | Some u -> Some u
      | None -> tx_item_block_uuid db e)
  | _ -> tx_item_block_uuid db e

let local_conflict_block_uuids receipts (db : db)
    (local_txs : Sync_client_op.pending_tx_row list) : SSet.t =
  let temp_ids = Hashtbl.create 0 in
  List.fold_left
    (fun acc (t : Sync_client_op.pending_tx_row) ->
       tx_items_of t.tx
       |> Sync_apply.unacknowledged_items receipts t.tx_id ~required:[]
       |> List.fold_left
            (fun acc2 item ->
               match tx_item_components item with
               | Some (_, e, _, _) -> (
                   match tx_entity_uuid db temp_ids e with
                   | Some u -> SSet.add u acc2
                   | None -> acc2)
               | None -> acc2)
            acc)
    SSet.empty local_txs

let remote_sync_conflicts receipts ~confirmed_ids (db : db)
    (local_txs : Sync_client_op.pending_tx_row list) (remote_txs : Wire.t list)
    : (string * string * string * int) list =
  let unconfirmed = List.filter
      (fun (row : Sync_client_op.pending_tx_row) -> not (SSet.mem row.tx_id confirmed_ids))
      local_txs in
  let local_uuids = local_conflict_block_uuids receipts db unconfirmed in
  if SSet.is_empty local_uuids then []
  else
    let fragment_ids = (Lazy.force receipts).Sync_client_op.fragment_ids in
    remote_txs
    |> List.filter (fun row ->
           match Wire.get "tx-id" row with
           | Some (Wire.Uuid id | Wire.String id) ->
               not (SSet.mem id confirmed_ids || SSet.mem id fragment_ids)
           | _ -> true)
    |> List.concat_map (fun remote_tx ->
           let t =
             match Wire.get "t" remote_tx with
             | Some (Wire.Int n) -> n
             | Some (Wire.Int64 n) -> Int64.to_int n
             | _ -> 0
           in
           let tx_data =
             match Wire.get "tx-data" remote_tx with
             | Some xs -> tx_items_of xs
             | None -> []
           in
           let temp_id_uuid = tx_temp_id_uuid tx_data in
           List.filter_map
             (fun item ->
                match tx_item_components item with
                | Some ("db/add", e, attr, Wire.String value) ->
                    (match tx_entity_uuid db temp_id_uuid e with
                     | Some block_uuid when SSet.mem block_uuid local_uuids ->
                         Some (block_uuid, attr, value, t)
                     | _ -> None)
                | _ -> None)
             tx_data)
    (* A newer foreign value replaces the earlier candidate. If it
       matches the visible title, clear any conflict from a prior page. *)
    |> List.rev
    |> Sync_state.distinct_by (fun (uuid, attr, _, _) -> uuid, attr)
    |> List.rev_map (fun (uuid, attr, value, t) ->
           let current = Option.bind
               (Datascript.entity db (Lookup_ref ("block/uuid", Uuid uuid)))
               (fun entity -> Ldb.string_value entity attr) in
           uuid, attr, (if current = Some value then "" else value), t)

let broadcast_sync_conflicts repo conflicts : unit =
  (* cljs (distinct (map :block-uuid conflicts)) — first-occurrence order *)
  let uuids =
    List.map (fun (u, _, _, _) -> u) conflicts
    |> Sync_state.distinct_by Fun.id
  in
  List.iter
    (fun block_uuid ->
       let cs = Sync_client_op.get_sync_conflicts repo block_uuid in
       Broadcast.to_clients ~kind:"sync-conflicts-updated"
         ~transit_payload:
           (Transit_codec.to_string
              (Wire.Array
                 [ Wire.keyword "sync-conflicts-updated"
                 ; Wire.Map
                     [ Wire.keyword "repo", Wire.String repo
                     ; Wire.keyword "block-uuid", Wire.String block_uuid
                     ; ( Wire.keyword "conflicts"
                   , Wire.Array
                       (List.map
                          (fun (c : Sync_client_op.sync_conflict) ->
                             Wire.Map
                               [ Wire.keyword "id", Wire.Int c.id
                               ; Wire.keyword "block-uuid", Wire.String c.block_uuid
                               ; Wire.keyword "attr", Wire.String c.attr
                               ; Wire.keyword "value", Wire.String c.value
                               ; ( Wire.keyword "remote-t"
                                 , match c.remote_t with
                                   | Some t -> Wire.Int t
                                   | None -> Wire.Nil )
                               ; Wire.keyword "created-at", Ds_wire.wire_int64 (Time.epoch_ms_to_int64 c.created_at) ])
                          cs)) ]] )))
    uuids

(* ---- apply-remote-txs! ---- *)


let report_apply_remote_txs_error (_error : exn) has_local_changes remote_count
    local_count : unit =
  try
    match !Sync_deps.capture_error with
    | Some fn ->
        fn "Sync apply remote txs failed"
          (Wire.Map
             [ Wire.keyword "source", Wire.String "db-sync"
             ; Wire.keyword "operation", Wire.String "apply-remote-txs"
             ; Wire.keyword "has-local-changes", Wire.Bool has_local_changes
             ; Wire.keyword "remote-tx-count", Wire.Int remote_count
             ; Wire.keyword "local-tx-count", Wire.Int local_count ])
          Wire.Nil
    | None -> ()
  with e ->
    Worker_log.error "db-sync/report-apply-remote-txs-error-failed"
      [ "error", Printexc.to_string e ]

(* resolve a tx-item subject to a display eid: bare uuid strings and
   [:block/uuid u] lookup-refs seek :block/uuid; int eids pass through *)
let subject_eid_of_item (db : db) (e : Wire.t) : int option =
  match e with
  | Wire.Int i when i > 0 -> Some i
  | Wire.Int64 i -> Some (Datascript.Util.int64_to_int_exn "eid" i)
  | _ -> Option.bind (entity_pos_uuid e) (Db_view.uuid_to_eid db)

let remote_asset_downloads_for_owner repo (client : Sync_state.client)
    (results : (Wire.t list * tx_report option) list) (recovered : Wire.t list) =
  match client.graph_id with
  | Some graph_id when Sync_assets.eager_remote_asset_download_owner () -> (
      match Worker_state.datascript_conn repo with
      | Some conn ->
          let db = Conn.db conn in
          let recovered_eids =
            List.concat_map
              (fun row ->
                 tx_items_of (Option.get (Wire.get "tx-data" row))
                 |> List.filter_map (fun item ->
                     if tx_item_add item
                        && tx_item_attr item = Wire.keyword "logseq.property.asset/remote-metadata"
                     then subject_eid_of_item db (tx_item_entity item)
                     else None))
              recovered
          in
          let candidates =
            List.concat_map (function
              | _, Some report -> Sync_assets.remote_asset_download_candidates_in_tx db report.tx_data
              | _, None -> []) results
            @ Sync_assets.remote_asset_download_candidates_for_eids db recovered_eids
            |> Sync_assets.distinct
          in
          if candidates = [] then None else Some (graph_id, candidates)
      | None -> None)
  | _ -> None

let finish_apply_remote_txs ~is_current repo (client : Sync_state.client)
    title_items asset_downloads : unit Db_worker_effect.t =
  Db_worker_effect.catch
    (if title_items = [] then Db_worker_effect.pure ()
     else rehydrate_large_titles ~is_current repo ~tx_data:(Some title_items)
            ~graph_id:client.graph_id)
    (fun error ->
       Worker_log.error "db-sync/large-title-rehydrate-failed"
         [ "repo", repo; "error", Printexc.to_string error ];
       Db_worker_effect.pure ())
  >>= fun () ->
  if title_items <> [] && Sync_state.with_graph_access is_current then
    enqueue_flush_pending repo client;
  match asset_downloads with
  | Some (graph_id, candidates) when Sync_state.with_graph_access is_current ->
      Db_worker_effect.map (fun _ -> ())
        (Sync_assets.download_remote_assets_if_missing repo graph_id candidates)
  | _ -> Db_worker_effect.pure ()

let enqueue_journal_enrichment repo (client : Sync_state.client) run =
  Sync_state.enqueue_catching client.asset_queue run ~on_error:(fun error ->
      Worker_log.error "db-sync/journal-asset-download-failed"
        [ "repo", repo; "error", Printexc.to_string error ];
      Db_worker_effect.pure ())

let resume_journal_titles repo (client : Sync_state.client) =
  match client.graph_id, Sync_state.confirmed_conn repo with
  | Some _, Some confirmed ->
      let generation = !(client.conn_gen) in
      let is_current () =
        !(client.conn_gen) = generation
        && Option.exists (( == ) confirmed) (Sync_state.confirmed_conn repo)
      in
      (* A prior connection can cover a row before its title arrives. Its
         confirmed object remains enough to resume the download on hello. *)
      enqueue_journal_enrichment repo client (fun () ->
          Sync_state.with_graph_access (fun () ->
              if is_current () then begin
                let flush_if_current () =
                  if Sync_state.with_graph_access is_current then
                    enqueue_flush_pending repo client
                in
                Db_worker_effect.catch
                  (rehydrate_large_titles ~is_current repo ~tx_data:None ~graph_id:client.graph_id
                   >>= fun () ->
                   flush_if_current ();
                   Db_worker_effect.pure ())
                  (fun error ->
                     flush_if_current ();
                     Db_worker_effect.error error)
              end
              else Db_worker_effect.pure ()))
  | _ -> ()

(* A journal batch whose rows are all own echoes carrying exactly the
   stored pending facts leaves the display projection already equal to
   server-state ⊕ pending-overlay — the replay would emit an empty delta
   anyway. Detecting that upfront turns an O(pending) replay+rebind per
   echo into an item-key comparison, which is what made rapid typing
   bursts stall the worker: each keystroke's echo replayed every pending
   entry. *)

(* fact key for one normalized tx item: sign + asserted (subject, attr,
   value) key. Items outside add/retract/cas fact shape (retractEntity,
   map forms, …) can't be proven identical to their stored counterpart —
   None fails the gate and keeps the full rebuild. *)
let echo_item_fact_key (db : db) (item : Wire.t) : string option =
  match item with
  | Wire.Array (op :: e :: Wire.Keyword a :: v :: _)
  | Wire.List (op :: e :: Wire.Keyword a :: v :: _)
    when op = Wire.keyword "db/add" || op = Wire.keyword "db/retract" ->
      Some
        ((if tx_item_add item then "A" else "R")
         ^ asserted_key_of_item db e a v)
  | Wire.Array (op :: e :: Wire.Keyword a :: _ :: nv :: _)
  | Wire.List (op :: e :: Wire.Keyword a :: _ :: nv :: _)
    when op = Wire.keyword "db/cas" ->
      Some ("A" ^ asserted_key_of_item db e a nv)
  | _ -> (
      match item with
      | Wire.Tagged ("datascript/Datom", rep)
      | Wire.Array [ Wire.Symbol "datascript/Datom"; rep ]
      | Wire.List [ Wire.Symbol "datascript/Datom"; rep ] -> (
          match rep with
          | Wire.Array [ e; Wire.Keyword a; v; Wire.Int tx ]
          | Wire.List [ e; Wire.Keyword a; v; Wire.Int tx ] ->
              Some
                ((if tx > 0 then "A" else "R")
                 ^ asserted_key_of_item db e a v)
          | _ -> None)
      | _ -> None)

let fact_key_set (db : db) (items : Wire.t list) : Sync_state.SSet.t option =
  List.fold_left
    (fun acc item ->
      match acc, echo_item_fact_key db item with
      | Some s, Some k -> Some (Sync_state.SSet.add k s)
      | _ -> None)
    (Some Sync_state.SSet.empty) items

(* the journaled facts must already sit on the display: a pending entry
   deferred during an earlier replay stays queued while its facts are
   absent, so row-shape equality alone can't prove the overlay is up.
   adds must be present, retracts absent — key-equality on the subject's
   bounded eavt slice keeps this cheap *)
let fact_reflected_on_display ?(exact_only = false) (display_db : db) (item : Wire.t) : bool =
  match item with
  | ( Wire.Array (op :: e :: Wire.Keyword a :: v :: _)
    | Wire.List (op :: e :: Wire.Keyword a :: v :: _) )
    when op = Wire.keyword "db/add" || op = Wire.keyword "db/retract" -> (
      match subject_eid_of_item display_db e with
      | Some eid ->
          let datoms =
            Seq.filter
              (fun (d : datom) -> d.a = a)
              (Datascript.datoms display_db Eavt ~e:eid ())
            |> List.of_seq
          in
          let key = asserted_key_of_item display_db e a v in
          let exact =
            List.exists
              (fun (d : datom) ->
                 asserted_key_of_datom display_db d = Some key)
              datoms
          in
          if tx_item_add item then
            (* card-one slots a later pending tx overwrote still count —
               the pending overlay re-asserts its value on every replay *)
            exact || (not exact_only && not (Ldb.many_attr display_db a) && datoms <> [])
          else not exact
      | None -> not (tx_item_add item))
  | _ -> false

(* Every row must echo the same facts as a pending entry. Stored items use
   the display db's entity IDs and journaled items use the server db's IDs. *)
let verbatim_confirm_batch ~(server_db : db) ~(display_db : db)
    ~(local_txs : Sync_client_op.pending_tx_row list)
    ~(pending_ids : Sync_state.SSet.t)
    (remote_txs : Wire.t list) : bool =
  let journaled : (string, Wire.t list) Hashtbl.t = Hashtbl.create 8 in
  let foreign =
    List.exists
      (fun tx ->
        match Wire.get "tx-id" tx with
        | Some (Wire.Uuid id | Wire.String id) when Sync_state.SSet.mem id pending_ids ->
            let items =
              tx_items_of
                (Option.value (Wire.get "tx-data" tx)
                   ~default:(Wire.Array []))
            in
            Hashtbl.replace journaled id
              (items
               @ Option.value (Hashtbl.find_opt journaled id) ~default:[]);
            false
        | _ -> true)
      remote_txs
  in
  if foreign then false
  else
    let stored_items tx_id =
      Option.map (fun (r : Sync_client_op.pending_tx_row) -> tx_items_of r.tx)
        (List.find_opt
          (fun (r : Sync_client_op.pending_tx_row) -> r.tx_id = tx_id)
          local_txs)
    in
    Hashtbl.fold
         (fun id items acc ->
           acc
           && List.for_all (fact_reflected_on_display display_db) items
           &&
           match stored_items id with
           | Some stored -> (
               match
                 ( fact_key_set display_db
                     (normalize_tx_data_for_rebase (Wire.Array stored))
                 , fact_key_set server_db items )
               with
               | Some a, Some b -> Sync_state.SSet.equal a b
               | _ -> false)
           | None -> false)
         journaled true

type journal_window =
  { store : Sqlite.db
  ; graph_id : string
  ; generation : string
  ; applied : int
  ; last : int
  }

type journal_target =
  { conn : conn option
  ; window : journal_window option
  ; through : int
  ; connection_generation : int
  }

let graph_journal repo (client : Sync_state.client) =
  match Worker_state.sqlite_conn repo, client.graph_id, Sync_state.confirmed_conn repo with
  | Some store, Some graph_id, Some conn when Option.is_some (Conn.db conn).storage_ref ->
      Some (store, graph_id, Sync_client_op.journal_generation repo)
  | _ -> None

let recover_journal_cursor repo client =
  match graph_journal repo client with
  | None -> ()
  | Some (store, graph_id, generation) ->
      (match Sync_client_op.get_local_tx repo with
       | None -> ()
       | Some processed ->
           let applied =
             Sync_journal_store.ensure_durable_checkpoint
               store ~graph_id ~generation ~baseline:processed
           in
           if applied < processed then begin
             Sync_client_op.rewind_local_tx repo ~applied;
             Worker_log.warn "db-sync/journal-graph-rollback"
               [ "repo", repo; "processed", string_of_int processed; "applied", string_of_int applied ]
           end)

let journal_target repo (client : Sync_state.client) ~first ~last =
  let window =
    match graph_journal repo client with
    | Some (store, graph_id, generation) ->
        let applied =
          Sync_journal_store.ensure_durable_checkpoint store ~graph_id ~generation ~baseline:first
        in
        Some { store; graph_id; generation; applied; last }
    | None -> None
  in
  { conn = Sync_state.confirmed_conn repo
  ; window
  ; through = last
  ; connection_generation = !(client.conn_gen)
  }

let journal_target_is_current repo (client : Sync_state.client) target =
  !(client.conn_gen) = target.connection_generation
  && (match target.conn, Sync_state.confirmed_conn repo with
      | Some initial, Some current when initial == current ->
          Option.for_all (fun window -> Sync_client_op.journal_generation repo = window.generation)
            target.window
      | None, None -> true
      | _ -> false)

let split_applied_journal journal remote_txs =
  match journal with
  | Some window ->
      let rec split recovered = function
        | row :: rest as rows -> (
            match Wire.get "t" row with
            | Some (Wire.Int t) when t <= window.applied -> split (row :: recovered) rest
            | _ -> List.rev recovered, rows)
        | [] -> List.rev recovered, []
      in
      split [] remote_txs
  | None -> [], remote_txs

(* Include recovered rows even if the graph committed before a crash.
   Temporary IDs are scoped to a single journal transaction. *)
let invalidate_foreign_history repo conn display_before ~confirmed_ids ~receipts local_txs remote_txs =
  let touched, overwrite_touched = List.fold_left (fun ((touched, overwrite_touched) as acc) row ->
      match Wire.get "tx-id" row with
      | Some (Wire.String id | Wire.Uuid id)
        when SSet.mem id confirmed_ids || SSet.mem id (Lazy.force receipts).Sync_client_op.fragment_ids
             || Sync_client_op.owns_tx repo id -> acc
      | _ ->
          match Wire.get "tx-data" row with
          | Some data ->
              let items = tx_items_of data in
              let add_all keys new_keys =
                List.fold_left (fun keys key -> SSet.add key keys) keys new_keys
              in
              ( add_all touched
                  (history_keys ~confirmed:(Conn.db conn) display_before Incoming items)
              , add_all overwrite_touched
                  (history_keys ~confirmed:(Conn.db conn) ~for_overwrite:true
                     display_before Incoming items) )
          | None -> acc) (SSet.empty, SSet.empty) remote_txs in
  if not (SSet.is_empty touched) then begin
    let pending = Hashtbl.create 16 in
    List.iter (fun (row : Sync_client_op.pending_tx_row) ->
        if not (SSet.mem row.tx_id confirmed_ids) then Hashtbl.add pending row.tx_id row)
      local_txs;
    let overwrites root =
      match Hashtbl.find_opt pending root with
      | None -> false
      | Some row ->
          tx_items_of row.tx
          |> unacknowledged_items receipts row.tx_id ~required:[]
          |> history_keys ~for_overwrite:true display_before
               (Upload (original_upload_kind row))
          |> List.exists (fun key -> SSet.mem key overwrite_touched)
    in
    (* Identical concurrent page creation needs no second upload.
       Still invalidate its inverse: neither creator exclusively
       owns the resulting page. *)
    let settled = List.fold_left (fun ids (row : Sync_client_op.pending_tx_row) ->
        if Option.is_some (Sync_state.server_conn repo) && row.outliner_op = Some "create-page" &&
           List.for_all (fun item ->
               tx_item_add item &&
               (List.mem (tx_item_attr item) [Wire.keyword "block/created-at"; Wire.keyword "block/updated-at"]
                || fact_reflected_on_display ~exact_only:true (Conn.db conn) item))
             (tx_items_of row.tx)
        then SSet.add row.tx_id ids else ids)
        confirmed_ids local_txs in
    Sync_client_op.invalidate_history repo ~confirmed:settled ~overwrites (SSet.elements touched)
  end

(* Remote txs land on the server conn only; the display projection is
   then rebuilt from confirmed state with the pending queue replayed
   forward. No reverse step — nothing local ever enters the base. *)
let apply_remote_txs_once ?journal ~prune_receipts repo
    (remote_txs : Wire.t list) =
  match Worker_state.datascript_conn repo with
  | None ->
      Sync_util.fail_fast "db-sync/missing-db"
        (Wire.Map
           [ Wire.keyword "repo", Wire.String repo
           ; Wire.keyword "op", Wire.keyword "apply-remote-txs" ])
  | Some display_conn -> (
      let conn =
        Option.value (Sync_state.server_conn repo) ~default:display_conn
      in
      let local_txs = pending_tx_rows repo () in
      let pending_ids = Sync_state.SSet.of_list
          (List.map (fun (row : Sync_client_op.pending_tx_row) -> row.tx_id) local_txs) in
      let journal_ids =
        List.fold_left (fun ids tx ->
            match Wire.get "tx-id" tx with
            | Some (Wire.Uuid id | Wire.String id) -> Sync_state.SSet.add id ids
            | _ -> ids) Sync_state.SSet.empty remote_txs
      in
      let confirmed_ids = Sync_state.SSet.inter pending_ids journal_ids in
      let recovered, graph_rows = split_applied_journal journal remote_txs in
      let db_migrate = remote_txs_db_migrate graph_rows in
      let tx_meta =
        [ "rtc-tx?", Bool true ]
        @ (if local_txs <> []
           then [ "with-local-changes?", Bool true ]
           else [ "without-local-changes?", Bool true ])
        @ (if db_migrate then
             [ "db-migrate?", Bool true
             ; "outliner-op", Keyword "db-migrate"
             ; "transact-remote?", Bool true ]
           else [])
      in
      let remote_tx_results = ref [] in
      try
        let display_before = Conn.db display_conn in
        let confirmed_before = Conn.db conn in
        Sync_state.set_rebase_base_db repo display_before;
        let parent_uuid db uuid =
          Option.bind (Outliner_op.entity_of_uuid db uuid) (fun block ->
              Option.bind (Ldb.ref_ent block "block/parent") (fun parent ->
                  match Ldb.value parent "block/uuid" with
                  | Some (Uuid parent_uuid) -> Some parent_uuid
                  | _ -> None))
        in
        let deleted_uuid = function
          | Wire.Array [ op; eid ] | Wire.List [ op; eid ]
            when op = Wire.keyword "db/retractEntity"
                 || op = Wire.keyword "db.fn/retractEntity" ->
              tx_item_block_uuid confirmed_before eid
          | item -> tx_item_retract_entity_block_uuid item
        in
        (* The pending overlay can already hide a block that the server
           only deletes in this echo. Keep its confirmed parent in that
           case so a later pending insert can still climb the chain. *)
        List.iter
          (fun remote_tx ->
             match Wire.get "tx-data" remote_tx with
             | None -> ()
             | Some items ->
                 List.iter
                   (fun item ->
                      match deleted_uuid item with
                      | None -> ()
                      | Some uuid ->
                          let parent =
                            match parent_uuid display_before uuid with
                            | Some _ as parent -> parent
                            | None -> parent_uuid confirmed_before uuid
                          in
                          Option.iter
                            (fun parent_uuid ->
                               Sync_state.add_remote_deleted_parent repo
                                 ~uuid ~parent_uuid)
                            parent)
                   (tx_items_of items))
          remote_txs;

        let apply_graph_rows () =
          batch_transact_with_temp_conn conn tx_meta
            (fun c ->
               remote_tx_results :=
                 transact_remote_txs ~repo c graph_rows ())
            ()
        in
        let tx_report =
          match journal with
          | None -> apply_graph_rows ()
          | Some _ when graph_rows = [] -> None
          | Some { store; graph_id; generation; last; _ } ->
              Sync_journal_store.commit_window store ~graph_id ~generation ~t:last apply_graph_rows
        in
        let through, journal_receipts =
          List.fold_left
            (fun (through, receipts) row ->
               match Wire.get "t" row with
               | Some (Wire.Int t) ->
                   let receipts =
                     match Wire.get "tx-id" row with
                     | Some (Wire.Uuid id | Wire.String id) -> (id, t) :: receipts
                     | _ -> receipts
                   in
                   (max through t, receipts)
               | _ -> through, receipts)
            (0, []) remote_txs
        in
        if local_txs <> [] && through > 0 then
          Sync_client_op.confirm_upload_fragments ~prune:prune_receipts repo ~through journal_receipts;
        let receipts = lazy (
            let through = if through > 0 then Some through else None in
            Sync_client_op.acknowledged_upload_fragments ?through repo) in
        (* Conflict detection and replay use the same covered fragments.
           Detect before settlement removes the IDs of our fragment echoes. *)
        let conflicts = remote_sync_conflicts receipts ~confirmed_ids display_before local_txs remote_txs in
        if conflicts <> [] then begin
          Sync_client_op.add_sync_conflicts repo conflicts;
          broadcast_sync_conflicts repo conflicts
        end;
        if Sync_state.has_client_ops_conn repo then
          invalidate_foreign_history repo conn display_before ~confirmed_ids ~receipts local_txs remote_txs;
        (* A journal echo is durable confirmation even when the upload
           response was lost. Remove its overlay before replaying the tail. *)
        ignore (Sync_apply.mark_pending_txs_false ~rebuild:false repo (Sync_state.SSet.elements confirmed_ids));
        let jump_tx_data =
          match tx_report with
          | Some r -> r.tx_data
          | None -> []
        in
        (match Sync_state.server_conn repo with
         | Some server_conn
           when verbatim_confirm_batch ~server_db:(Conn.db server_conn)
                  ~display_db:(Conn.db display_conn) ~local_txs ~pending_ids
                  remote_txs ->
             (* every journaled row is a verbatim own echo: the display
                already holds server-state ⊕ pending-overlay — rebuilding
                would emit an empty delta after an O(pending) replay per
                echo (quadratic under typing bursts). Skip the replay;
                the dup-order fix pass still runs on the display conn. *)
             fix_tx repo display_conn ~jump_tx_data (sync_fix_tx_meta ())
         | _ ->
             let removed_items = Sync_state.SSet.fold
                 (fun id acc ->
                    match Sync_client_op.get_local_tx_entry repo id with
                    | Some row -> List.rev_append (tx_items_of row.tx) acc
                    | None -> acc)
                 journal_ids [] in
             let changed_items =
               List.fold_left
                 (fun acc tx -> List.rev_append
                     (tx_items_of (Option.value (Wire.get "tx-data" tx) ~default:(Wire.Array []))) acc)
                 removed_items remote_txs
             |> fun items -> List.fold_left
                 (fun acc (row : Sync_client_op.pending_tx_row) ->
                    List.rev_append (tx_items_of row.tx) acc) items local_txs
             in
             rebuild_display ~changed_items ~receipts repo ~jump_tx_data);
        !remote_tx_results, recovered
      with e ->
        Worker_log.error "db-sync/apply-remote-txs-inner-error"
          [ "repo", repo; "error", Printexc.to_string e ];
        History_stack.clear_history repo;
        raise e)


let apply_remote_txs ?journal ?(prune_receipts = true) repo (client : Sync_state.client)
    (remote_txs : Wire.t list) : unit Db_worker_effect.t =
  let is_current () = Option.for_all (journal_target_is_current repo client) journal in
  (* bind (pure ()) defers the synchronous apply body into the task so a
     raise becomes a Rejected task the catch can report — a plain
     argument would be evaluated eagerly and escape before catch is
     installed *)
  Db_worker_effect.catch
    (Db_worker_effect.bind (Db_worker_effect.pure ()) (fun () ->
         Db_worker_effect.pure
           (Sync_state.with_graph_access (fun () ->
                if not (is_current ()) then None
                else begin
                  let window = Option.bind journal (fun target -> target.window) in
                  let result = apply_remote_txs_once ?journal:window ~prune_receipts repo remote_txs in
                  (* Asset hydration can await network IO while a snapshot
                     installs a new graph. Persist coverage before yielding. *)
                  Option.iter (fun target -> Sync_client_op.update_local_tx repo target.through) journal;
                  Some result
                end))))
    (fun error ->
       let local_txs = pending_tx_rows repo () in
       Worker_log.error "db-sync/apply-remote-txs-failed"
         [ "repo", repo
         ; "has-local-changes?", string_of_bool (local_txs <> [])
         ; "remote-tx-count", string_of_int (List.length remote_txs)
         ; "local-tx-count", string_of_int (List.length local_txs)
         ; "error", Printexc.to_string error ];
       report_apply_remote_txs_error error (local_txs <> [])
         (List.length remote_txs) (List.length local_txs);
       Db_worker_effect.error error)
  >>= function
  | Some (remote_tx_results, recovered) ->
      let enrichment =
        Sync_state.with_graph_access (fun () ->
            if not (is_current ()) then None
            else
              let title_items =
                List.concat_map (fun tx ->
                    tx_items_of (Option.value (Wire.get "tx-data" tx) ~default:(Wire.Array []))
                    |> List.filter (fun item ->
                        tx_item_add item
                        && tx_item_attr item = Wire.keyword Sync_large_title.large_title_object_attr))
                  remote_txs
              in
              let asset_downloads =
                remote_asset_downloads_for_owner repo client remote_tx_results recovered in
              if title_items = [] && asset_downloads = None then None
              else
                Some (fun () ->
                    Sync_state.with_graph_access (fun () ->
                        if is_current () then
                          finish_apply_remote_txs ~is_current repo client title_items asset_downloads
                        else Db_worker_effect.pure ())))
      in
      (match enrichment, journal with
       | Some run, Some _ ->
           (* Rows and cursor are already committed. File downloads use the
              asset queue so the socket can request and apply the next page. *)
           enqueue_journal_enrichment repo client run;
           Db_worker_effect.pure ()
       | Some run, None -> run ()
       | None, _ -> Db_worker_effect.pure ())
  | _ -> Db_worker_effect.pure ()

let apply_remote_tx repo client (tx_data : Wire.t list) =
  apply_remote_txs repo client
    [ Wire.Map [ (Wire.keyword "tx-data", Wire.Array tx_data) ] ]
