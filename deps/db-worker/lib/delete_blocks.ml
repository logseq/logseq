(* logseq.db.common.delete-blocks — per-ldb/transact! deletion expansion
   and cleanup (reactions, views, property history, ref title rewrites). *)

open Datascript

module Int_set = Db_reference.IdSet

let distinct_entities (ents : entity list) : entity list =
  let seen = Hashtbl.create 16 in
  List.filter
    (fun e ->
      if Hashtbl.mem seen e.id then false
      else begin Hashtbl.replace seen e.id (); true end)
    ents

(* cljs `distinct` over tx ops — hash-dedup preserving first-occurrence
   order; a `List.mem` seen-list is O(n^2) on large retract sets *)
let distinct_txs (txs : tx_op list) : tx_op list =
  let seen = Hashtbl.create 16 in
  List.filter
    (fun tx ->
      if Hashtbl.mem seen tx then false
      else begin Hashtbl.replace seen tx (); true end)
    txs

let replace_ref_with_deleted_block_title ~(block : entity) raw_title =
  let content =
    if Ldb.asset block then ""
    else match Ldb.raw_title block.db block with
      | Some (String title) -> title
      | _ -> ""
  in
  match Ldb.value block "block/uuid" with
  | Some (Uuid uuid | String uuid) ->
      Common_util.str_replace_all raw_title (Page_ref.to_page_ref uuid) content
  | _ -> raw_title

let block_entity (e : entity) : bool =
  Option.is_some (Ldb.value e "block/uuid")
  && Option.is_some (Ldb.value e "block/page")
  && not (Ldb.is_page e)

let retracted_entities (db : db) (txs : tx_op list) : entity list =
  List.filter_map
    (fun tx ->
      match tx with
      | RetractEntity r ->
        (match Datascript.entity db r with
         | Some e -> Some e
         | None -> None)
      | _ -> None)
    txs
  |> distinct_entities

let property_history_ref_attrs =
  [ "logseq.property.history/block"
  ; "logseq.property.history/property"
  ; "logseq.property.history/ref-value"
  ]

let property_history_entity (e : entity) : bool =
  Option.is_some (Ldb.value e "logseq.property.history/block")
  || Option.is_some (Ldb.value e "logseq.property.history/property")
  || Option.is_some (Ldb.value e "logseq.property.history/ref-value")
  || Option.is_some (entity_attr e "logseq.property.history/scalar-value")

let property_history_ref_retracted_entities (db : db) (txs : tx_op list)
    : entity list =
  List.filter_map
    (fun tx ->
      match tx with
      | Retract (r, a, _)
        when List.mem a property_history_ref_attrs ->
        (match Datascript.entity db r with
         | Some e when property_history_entity e -> Some e
         | _ -> None)
      | _ -> None)
    txs
  |> distinct_entities

let tx_entity_id (db : db) (v : value) : entity_id option =
  match v with
  | Ref n -> Some n
  | Ref_to r -> Datascript.entid_ref db r
  | _ -> None

(* map-shaped ops kept for the property-history checks below *)
let tx_entity_of_op (op : tx_op) : tx_entity option =
  match op with Entity te -> Some te | _ -> None

let property_history_entity_map (te : tx_entity) : bool =
  let has a = List.exists (fun (k, _) -> k = a) te.attrs in
  has "logseq.property.history/block"
  || has "logseq.property.history/property"
  || has "logseq.property.history/ref-value"
  || has "logseq.property.history/scalar-value"

let tx_entity_block_uuid (te : tx_entity) : string option =
  match List.assoc_opt "block/uuid" te.attrs with
  | Some (One_value (Uuid u)) -> Some u
  | _ -> None

(* history entity map referencing a retracted entity id *)
let tx_map_references_ids (db : db) (retracted_ids : Int_set.t) (te : tx_entity)
    : bool =
  let refs_attr a =
    match List.assoc_opt a te.attrs with
    | Some (One_value v) -> tx_entity_id db v
    | Some (One_entity { db_id = Some r; _ }) -> Datascript.entid_ref db r
    | _ -> None
  in
  List.exists
    (fun a ->
      match refs_attr a with
      | Some id -> Int_set.mem id retracted_ids
      | None -> false)
    property_history_ref_attrs

let property_history_ref_retracted_ids (txs : tx_op list) : Int_set.t =
  List.fold_left
    (fun acc tx ->
      match tx with
      | Retract (Entity_id eid, a, _)
        when List.mem a property_history_ref_attrs -> Int_set.add eid acc
      | _ -> acc)
    Int_set.empty txs

(* attrs a vector Add op asserts on eid: eid -> attr -> value *)
let vector_adds_by_eid (txs : tx_op list) : (entity_id, (attr * value) list) Hashtbl.t =
  let tbl = Hashtbl.create 16 in
  List.iter
    (fun tx ->
      match tx with
      | Add (Entity_id eid, a, v) ->
        Hashtbl.replace tbl eid ((a, v) :: Option.value (Hashtbl.find_opt tbl eid) ~default:[])
      | _ -> ())
    txs;
  tbl

let new_property_history_retract_tx (db : db) (txs : tx_op list)
    (retracted_ids : Int_set.t) : tx_op list =
  let referencing_retracted_entity (te : tx_entity) =
    tx_map_references_ids db retracted_ids te
  in
  let map_retract_tx =
    List.filter_map
      (fun tx ->
        match tx with
        | Entity te
          when Option.is_some (tx_entity_block_uuid te)
               && property_history_entity_map te
               && referencing_retracted_entity te ->
          Some (RetractEntity
                  (Lookup_ref ("block/uuid", Uuid (Option.get (tx_entity_block_uuid te)))))
        | _ -> None)
      txs
  in
  let retracted_history_ref_ids = property_history_ref_retracted_ids txs in
  let vector_retract_tx =
    Hashtbl.fold
      (fun eid attrs acc ->
        let as_te = { db_id = Some (Entity_id eid); attrs = List.map (fun (a, v) -> (a, One_value v)) attrs } in
        if Option.is_some
             (match List.assoc_opt "block/uuid" attrs with
              | Some (Uuid u) -> Some u | _ -> None)
           && property_history_entity_map as_te
           && (Int_set.mem eid retracted_history_ref_ids
               || tx_map_references_ids db retracted_ids as_te)
        then RetractEntity (Entity_id eid) :: acc
        else acc)
      (vector_adds_by_eid txs) []
  in
  let all = map_retract_tx @ vector_retract_tx in
  distinct_txs all

(* referrer title at datom level: only a journal-day-bearing referrer
   pays an entity materialization for the is_journal tag check (the
   cljs raw-title journal branch). *)
let referrer_title db (eid : entity_id) : value option =
  match
    Seq.uncons (datoms db Eavt ~e:eid ~a:"block/journal-day" ())
  with
  | Some _ -> (
      match Ldb.ent_of_id db eid with
      | Some e -> Ldb.raw_title db e
      | None -> None)
  | None -> (
      match Seq.uncons (datoms db Eavt ~e:eid ~a:"block/title" ()) with
      | Some ({ v; _ }, _) -> Some v
      | None -> None)

(* Preserve deletion order: inlining a title can introduce a reference
   to a later deletion, even if the old referrer never linked to it. *)
let title_rewriter blocks =
  let by_uuid = Hashtbl.create 16 in
  List.iteri (fun i block ->
    match Ldb.value block "block/uuid" with
    | Some (Uuid uuid | String uuid) -> Hashtbl.replace by_uuid uuid (i, block)
    | _ -> ()) blocks;
  let rec rewrite last title =
    let next = Regexp.matches Db_content.page_ref_without_nested_re title
      |> Seq.filter_map (fun m -> m.Regexp.groups.(1))
      |> Seq.fold_left (fun best uuid ->
           match Hashtbl.find_opt by_uuid uuid with
           | Some (i, _) as found when i > last &&
               (match best with None -> true | Some (j, _) -> i < j) -> found
           | _ -> best) None in
    match next with
    | None -> title
    | Some (i, block) -> rewrite i (replace_ref_with_deleted_block_title ~block title)
  in
  rewrite (-1)

let retracted_tx ~title_db ~extra_retract_ids ~retract ~set_title blocks =
  let deleted = List.fold_left (fun ids b -> Int_set.add b.id ids) extra_retract_ids blocks in
  let targets = Hashtbl.create 16 and order = ref [] in
  List.iter (fun block ->
    Ldb.reverse_attr_values block.db block.id "block/_refs"
    |> List.iter (function
      | Ref id when not (Int_set.mem id deleted) ->
          let previous = match Hashtbl.find_opt targets id with
            | Some ids -> ids
            | None -> order := id :: !order; [] in
          Hashtbl.replace targets id (block.id :: previous)
      | _ -> ())) blocks;
  let rewrite = lazy (title_rewriter blocks) in
  List.concat_map (fun id ->
    let ops = List.rev_map (retract id) (Hashtbl.find targets id) in
    match referrer_title (Lazy.force title_db) id with
    | Some (String raw) ->
        let title = Lazy.force rewrite raw in
        if title = raw then ops else ops @ [set_title id title]
    | _ -> ops)
    (List.rev !order)

let build_retracted_tx ~title_db ?(extra_retract_ids = Int_set.empty) blocks =
  retracted_tx ~title_db ~extra_retract_ids
    ~retract:(fun id target -> Retract (Entity_id id, "block/refs", Some (Ref target)))
    ~set_title:(fun id title -> Add (Entity_id id, "block/title", String title))
    blocks

let block_subtree_entities (root : entity) : entity list =
  let pending = Queue.create () and seen = Hashtbl.create 16 and result = ref [] in
  Queue.add root pending;
  while not (Queue.is_empty pending) do
    let e = Queue.pop pending in
    if not (Hashtbl.mem seen e.id) then begin
      Hashtbl.add seen e.id ();
      result := e :: !result;
      Ldb.ref_ents e "block/_parent"
      |> List.iter (fun c -> if block_entity c then Queue.add c pending)
    end
  done;
  List.rev !result

let page_anchor ent =
  Ldb.is_page ent || Ldb.value ent "block/name" <> None || Ldb.ident_of ent <> None

let detached_ids db txs candidate_ids =
  let parent_op = function
    | Add (_, "block/parent", _) | Retract (_, "block/parent", _)
    | RetractAttr (_, "block/parent")
    | CompareAndSet (_, "block/parent", _, _)
    | Raw_datom { a = "block/parent"; _ } -> true
    | Entity entity -> List.mem_assoc "block/parent" entity.attrs
    | _ -> false
  in
  if candidate_ids = [] || not (List.exists parent_op txs) then candidate_ids
  else
    let db_after = Datascript.db_with txs db in
    let attached_by_id = Hashtbl.create 16 in
    let attached eid =
      let rec walk seen id =
        match Hashtbl.find_opt attached_by_id id with
        | Some result -> (result, seen)
        | None when Int_set.mem id seen -> (false, seen)
        | None ->
            let seen = Int_set.add id seen in
            match Ldb.ent_of_id db_after id with
            | None -> (false, seen)
            | Some ent ->
                if page_anchor ent then (true, seen)
                else
                  match Ldb.value ent "block/parent" with
                  | Some (Ref parent_id) -> walk seen parent_id
                  | _ -> (false, seen)
      in
      let result, seen = walk Int_set.empty eid in
      Int_set.iter (fun id -> Hashtbl.replace attached_by_id id result) seen;
      result
    in
    List.filter (fun id -> not (attached id)) candidate_ids

let expand_delete_blocks_tx (db : db) (txs : tx_op list) ~(outliner_op : string)
    : tx_op list =
  if outliner_op = "delete-blocks" then
    let subtree_tx =
      retracted_entities db txs
      |> List.filter block_entity
      |> List.concat_map block_subtree_entities
      |> List.map (fun e -> e.id)
      |> detached_ids db txs
      |> List.map (fun id -> RetractEntity (Entity_id id))
    in
    let all = txs @ subtree_tx in
    distinct_txs all
  else txs

let direct_cleanup_tx ~title_db (entities : entity list) : tx_op list =
  let retracted_blocks = List.filter block_entity entities in
  let history_self = List.filter property_history_entity entities in
  let history_self_tx =
    List.map (fun h -> RetractEntity (Entity_id h.id)) history_self
  in
  let reaction_entities =
    List.concat_map (fun e -> Ldb.ref_ents e "logseq.property.reaction/_target") entities
    |> distinct_entities
  in
  let retract_reactions_tx =
    List.map (fun r -> RetractEntity (Entity_id r.id)) reaction_entities
  in
  let view_entities =
    List.concat_map (fun e -> Ldb.ref_ents e "logseq.property/_view-for") entities
    |> distinct_entities
  in
  let history_entities =
    List.concat_map
      (fun e ->
        Ldb.ref_ents e "logseq.property.history/_block"
        @ Ldb.ref_ents e "logseq.property.history/_property"
        @ Ldb.ref_ents e "logseq.property.history/_ref-value")
      entities
    |> distinct_entities
  in
  let retract_history_tx =
    List.map (fun h -> RetractEntity (Entity_id h.id)) history_entities
  in
  let cleanup_retract_ids =
    List.fold_left (fun s e -> Int_set.add e.id s) Int_set.empty
      (history_self @ reaction_entities @ view_entities @ history_entities)
  in
  build_retracted_tx ~title_db ~extra_retract_ids:cleanup_retract_ids retracted_blocks
  @ List.map (fun v -> RetractEntity (Entity_id v.id)) view_entities
  @ history_self_tx @ retract_history_tx @ retract_reactions_tx

let build_cleanup_tx (db : db) (txs : tx_op list) : tx_op list =
  let title_db = lazy (Datascript.db_with txs db) in
  let initial =
    retracted_entities db txs @ property_history_ref_retracted_entities db txs
  in
  let rec loop pending seen cleanup_tx =
    let entities = List.filter (fun e -> not (Int_set.mem e.id seen)) pending in
    match entities with
    | [] -> cleanup_tx
    | _ ->
      let seen' = List.fold_left (fun s e -> Int_set.add e.id s) seen entities in
      let next_tx = direct_cleanup_tx ~title_db entities in
      loop (retracted_entities db next_tx) seen' (cleanup_tx @ next_tx)
  in
  let cleanup = loop initial Int_set.empty
      (new_property_history_retract_tx db txs
         (List.fold_left (fun s e -> Int_set.add e.id s) Int_set.empty initial))
  in
  distinct_txs cleanup

let update_refs_history (db : db) (txs : tx_op list) : tx_op list =
  build_cleanup_tx db txs
