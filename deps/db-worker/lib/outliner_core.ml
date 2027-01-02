(* logseq.outliner.core — outliner write operations: save-block,
   insert-blocks, delete-blocks, move-blocks, indent/outdent.
   Faithful port of deps/outliner/src/logseq/outliner/core.cljs.

   cljs threads a mutable *txs-state atom through the write fns; here it is
   a plain [tx_op list ref]. cljs block inputs may be entities or plain
   maps; they are normalized to [Block_map.t] (entities via
   [Block_map.of_entity]) or resolved to entities as needed. *)

open Datascript

(* ---------- small value helpers ---------- *)

let kw (s : string) : value = Keyword s

let str_contains (s : string) (sub : string) : bool = Ns_util.str_contains s sub

let str_blank (s : string option) : bool =
  match s with None -> false | Some s -> Unicode.trim s = ""

(* map value field accessors on Block_map.t *)
let mget (m : Block_map.t) (a : attr) : value option = Block_map.attr_value m a
let mget_str m a = Block_map.string_attr m a
let mget_uuid m a = Block_map.uuid_attr m a
let mget_int m a = Block_map.int_attr m a

(* cljs (:db/id x) on entity / map / vector lookup *)
let id_of_value (v : value) : entity_id option =
  match v with
  | Ref id -> Some id
  | Int64 id -> Datascript.Util.int64_to_int id
  | Ref_to (Entity_id id) -> Some id
  | Map kvs ->
      List.find_map
        (fun (k, x) ->
          match k with
          | Keyword "db/id" | String "db/id" -> (
              match x with
              | Ref id -> Some id
              | Int64 id -> Datascript.Util.int64_to_int id
              | _ -> None)
          | _ -> None)
        kvs
  | _ -> None

(* uuid of a value: uuid scalar, [:block/uuid u] lookup, {:block/uuid u} map *)
let uuid_of_value (v : value) : string option =
  match v with
  | Uuid u -> Some u
  | Vector [ Keyword "block/uuid"; Uuid u ] -> Some u
  | List [ Keyword "block/uuid"; Uuid u ] -> Some u
  | Map kvs ->
      List.find_map
        (fun (k, x) ->
          match k with
          | Keyword "block/uuid" | String "block/uuid" -> (
              match x with Uuid u -> Some u | _ -> None)
          | _ -> None)
        kvs
  | _ -> None

let string_of_value (v : value) : string option =
  match v with String s -> Some s | _ -> None

(* map-keys of a Map value as attr strings *)
let map_key_of (v : value) (a : attr) : value option =
  match v with
  | Map kvs ->
      List.find_map
        (fun (k, x) -> if k = Keyword a || k = String a then Some x else None)
        kvs
  | _ -> None

(* ---------- txs-state (cljs *txs-state atom) ---------- *)

type txs_state = { mutable txs : tx_op list }

let new_txs_state () : txs_state = { txs = [] }
(* txs stays reversed while pushes accumulate; readers List.rev once. *)
let txs_push (s : txs_state) (ops : tx_op list) : unit =
  s.txs <- List.rev_append ops s.txs

(* ---------- direct-op-entry ---------- *)

let direct_op_entry (outliner_op : string) (args : value list) : value option =
  let block_id_of (v : value) : value =
    match uuid_of_value v with
    | Some u -> Uuid u
    | None -> v
  in
  match outliner_op with
  | "save-block" -> (
      match args with
      | [ _conn; block; opts ] ->
          Some
            (Vector [ Keyword "save-block"; Vector [ block; opts ] ])
      | _ -> None)
  | "insert-blocks" -> (
      match args with
      | [ _conn; blocks; target_block; opts ] ->
          Some
            (Vector
               [ Keyword "insert-blocks"
               ; Vector [ blocks; block_id_of target_block; opts ] ])
      | _ -> None)
  | "delete-blocks" -> (
      match args with
      | [ _conn; blocks; opts ] -> (
          let ids =
            match blocks with
            | Vector vs | List vs -> List.map block_id_of vs
            | _ -> [ blocks ]
          in
          Some
            (Vector
               [ Keyword "delete-blocks"; Vector [ Vector ids; opts ] ]))
      | _ -> None)
  | "move-blocks" -> (
      match args with
      | [ _conn; blocks; target_block; opts ] -> (
          let ids =
            match blocks with
            | Vector vs | List vs -> List.map block_id_of vs
            | _ -> [ blocks ]
          in
          Some
            (Vector
               [ Keyword "move-blocks"
               ; Vector [ Vector ids; block_id_of target_block; opts ] ]))
      | _ -> None)
  | "move-blocks-up-down" -> (
      match args with
      | [ _conn; blocks; up ] -> (
          let ids =
            match blocks with
            | Vector vs | List vs -> List.map block_id_of vs
            | _ -> [ blocks ]
          in
          Some
            (Vector
               [ Keyword "move-blocks-up-down"; Vector [ Vector ids; up ] ]))
      | _ -> None)
  | "indent-outdent-blocks" -> (
      match args with
      | [ _conn; blocks; indent; opts ] -> (
          let ids =
            match blocks with
            | Vector vs | List vs -> List.map block_id_of vs
            | _ -> [ blocks ]
          in
          Some
            (Vector
               [ Keyword "indent-outdent-blocks"
               ; Vector [ Vector ids; indent; opts ] ]))
      | _ -> None)
  | _ -> None

(* ---------- block-with-timestamps / block-with-updated-at ---------- *)

(* common-util/block-with-timestamps — cljs writes (common-util/time-ms),
   a plain number *)
let block_with_timestamps (block : Block_map.t) : Block_map.t =
  let updated_at = Common_util.value_of_ms (Date_time_util.time_ms ()) in
  let block = Block_map.put block "block/updated-at" updated_at in
  if not (Block_map.mem block "block/created-at") then
    Block_map.put block "block/created-at" updated_at
  else block

let block_with_updated_at (block : Block_map.t) : Block_map.t =
  Block_map.put block "block/updated-at"
    (Common_util.value_of_ms (Date_time_util.time_ms ()))

(* ---------- filter-top-level-blocks ---------- *)

(* outliner-core/filter-top-level-blocks — resolve every input to its
   entity, then drop blocks covered by a selected ancestor (any
   ancestor on the :block/parent chain for which (cover block ancestor)
   holds; default cover drops any selected ancestor). *)
let filter_top_level_blocks
    ?(cover : entity -> entity -> bool = fun _ _ -> true) (db : db)
    (blocks : Block_map.t list) : entity list =
  let blocks =
    List.filter_map
      (fun m ->
         match mget m "db/id" with
         | Some (Ref id) -> Ldb.ent_of_id db id
         | Some (Int64 id) ->
             Option.bind (Datascript.Util.int64_to_int id) (Ldb.ent_of_id db)
         | _ -> None)
      blocks
  in
  let selected = Hashtbl.create (List.length blocks) in
  List.iter (fun (e : entity) -> Hashtbl.replace selected e.id ()) blocks;
  List.filter
    (fun block ->
       Option.is_none
         (Ldb.some_parent block (fun parent ->
              if Hashtbl.mem selected parent.id && cover block parent then
                Some ()
              else None)))
    blocks

(* outliner-core/delete-covers-selected-ancestor? — a selected ancestor
   covers a block for delete when it is the direct parent (a page parent
   only detaches, so its selected children must not also be deleted) or a
   non-page ancestor whose delete retracts the subtree. *)
let delete_covers_selected_ancestor (block : entity) (ancestor : entity) : bool =
  (match Ldb.ref_ent block "block/parent" with
   | Some p -> ancestor.id = p.id
   | None -> false)
  || not (Ldb.is_page ancestor)

(* ---------- remove-orphaned-page-refs! ---------- *)

type orphan_candidate =
  { orphan_id : entity_id
  ; orphan_uuid : string }

type orphan_cleanup =
  | Immediate
  | Deferred of (orphan_candidate -> unit)

(* get_orphaned_pages treats a lone empty, "-", or "*" block as page padding.
   When such a page is collected, that padding must go with it: retracting
   only the page strips the child's required parent/page edges and validation
   rejects the user's save. Keep the child predicate narrow so inconsistent
   non-placeholder content is never deleted as a side effect. *)
let orphan_placeholder_child_retractions (db : db) (page : entity) : tx_op list =
  datoms db Avet ~a:"block/parent" ~v:(Ref page.id) ()
  |> Seq.fold_left
       (fun acc (d : datom) ->
          match Ldb.ent_of_id db d.e with
          | Some child
            when (match Ldb.string_value child "block/title" with
                  | Some title -> List.mem (Unicode.trim title) [ ""; "-"; "*" ]
                  | None -> false)
                 && Ldb.unreferenced_placeholder db child ->
              RetractEntity (Entity_id child.id) :: acc
          | _ -> acc)
       []
  |> List.rev

let remove_orphaned_page_refs ?(orphan_cleanup = Immediate)
    (db : db) (db_id : entity_id) (txs_state : txs_state)
    (old_refs : entity list) (new_refs : value list) : unit =
  match orphan_cleanup with
  | Deferred defer ->
      let new_ids = Hashtbl.create 16 in
      List.iter
        (fun v ->
          match Outliner_pipeline.ref_to_id db v with
          | Some id -> Hashtbl.replace new_ids id ()
          | None -> ())
        new_refs;
      List.iter
        (fun (page : entity) ->
          if not (Hashtbl.mem new_ids page.id) then
            match Ldb.uuid_value page "block/uuid" with
            | Some uuid -> defer { orphan_id = page.id; orphan_uuid = uuid }
            | None -> ())
        old_refs
  | Immediate ->
      let new_names =
        List.filter_map
          (fun r ->
            match map_key_of r "block/name" with
            | Some (String s) -> Some s
            | _ -> (
                match id_of_value r with
                | Some id -> (
                    match Ldb.ent_of_id db id with
                    | Some e -> Ldb.string_value e "block/name"
                    | None -> None)
                | None -> None))
          new_refs
      in
      let old_names =
        List.filter_map
          (fun (e : entity) -> Ldb.string_value e "block/name")
          old_refs
        |> List.filter (fun n -> not (List.mem n new_names))
      in
      if old_names <> [] then begin
        let orphaned =
          Ldb.get_orphaned_pages db old_names
            ~empty_ref_f:(fun (page : entity) ->
              let refs = Ldb.ref_ids page "block/_refs" in
              (refs = [] || refs = [ db_id ])
              && not (Ldb.is_class page)
              && not (Ldb.is_property page))
            ~built_in_pages_names:Ldb.built_in_pages_names
        in
        txs_push txs_state
          (List.concat_map (orphan_placeholder_child_retractions db) orphaned
           @ List.map (fun (p : entity) -> RetractEntity (Entity_id p.id)) orphaned)
      end

let deferred_orphan_txs (db : db) (candidates : orphan_candidate list)
    : tx_op list =
  List.concat_map
    (fun candidate ->
      match Ldb.ent_of_id db candidate.orphan_id with
      | Some page
        when Ldb.uuid_value page "block/uuid" = Some candidate.orphan_uuid ->
          (match Ldb.string_value page "block/name" with
           | Some name ->
               let orphaned =
                 Ldb.get_orphaned_pages db [ name ]
                   ~empty_ref_f:(fun (page : entity) ->
                     page.id = candidate.orphan_id
                     && Ldb.ref_ids page "block/_refs" = []
                     && not (Ldb.is_class page)
                     && not (Ldb.is_property page))
                   ~built_in_pages_names:Ldb.built_in_pages_names
               in
               if orphaned = [] then []
               else
                 orphan_placeholder_child_retractions db page
                 @ [ RetractEntity (Entity_id candidate.orphan_id) ]
           | None -> [])
      | _ -> [])
    candidates

(* cljs page-updated-at-tx — stamp :block/updated-at on a page eid,
   backfilling :block/created-at when the page lacks one *)
let page_updated_at_tx (db : db) (page_eid : entity_id option) : tx_op option =
  match page_eid with
  | Some eid -> (
      match entity db (Entity_id eid) with
      | Some page ->
          let attrs =
            ( "block/updated-at"
            , One_value (Common_util.value_of_ms (Date_time_util.time_ms ())) )
            :: (if Option.is_none (Ldb.value page "block/created-at")
               then
                 [ ( "block/created-at"
                   , One_value (Common_util.value_of_ms (Date_time_util.time_ms ()))) ]
               else [])
          in
          (* an explicit :db/id reserves that eid for the whole tx up front,
             so a page allocated later in the same tx gets a different eid —
             ref by block/uuid instead (every page carries one) *)
          let db_id =
            match Ldb.value page "block/uuid" with
            | Some (Uuid _ as u) -> Some (Lookup_ref ("block/uuid", u))
            | _ -> Some (Entity_id eid)
          in
          Some (Entity { db_id; attrs })
      | None -> None)
  | None -> None

(* cljs container-page-eid — page-like entities (pages, tags, properties)
   are contained via :block/parent; ordinary blocks via :block/page. *)
let container_page_eid (block : entity) : entity_id option =
  if Ldb.is_page block then
    match Ldb.ref_ent block "block/parent" with
    | Some parent when Ldb.is_page parent -> Some parent.id
    | _ -> None
  else
    match Ldb.ref_ent block "block/page" with
    | Some p -> Some p.id
    | None -> None

(* cljs live-insert-source-page-eids — identity-preserving inserts can
   reparent a live block; stamp the pages that lose those blocks,
   excluding the destination page. *)
let live_insert_source_page_eids (db : db) (blocks : Block_map.t list)
    (dest_page_eid : entity_id option) : entity_id list =
  blocks
  |> List.filter_map (fun b ->
      match mget_uuid b "block/uuid" with
      | Some u -> (
          match entity db (Lookup_ref ("block/uuid", Uuid u)) with
          | Some live -> container_page_eid live
          | None -> None)
      | None -> None)
  |> List.filter (fun id -> Some id <> dest_page_eid)
  |> List.fold_left
       (fun acc id -> if List.mem id acc then acc else acc @ [ id ])
       []

(* ---------- update-page-when-save-block ---------- *)

let update_page_when_save_block (db : db) (txs_state : txs_state)
    (block_entity : entity) : unit =
  match Ldb.ref_ent block_entity "block/page" with
  | Some e -> (
      match page_updated_at_tx db (Some e.id) with
      | Some tx -> txs_push txs_state [ tx ]
      | None -> ())
  | None -> ()

(* ---------- remove-orphaned-refs-when-save ---------- *)

let remove_orphaned_refs_when_save ?(orphan_cleanup = Immediate)
    (db : db) (txs_state : txs_state)
    (block_entity : entity) (m : Block_map.t) : unit =
  let self_page_id =
    match Ldb.ref_ent block_entity "block/page" with
    | Some p -> Some p.id
    | None -> None
  in
  let content_refs =
    Outliner_pipeline.block_content_refs db block_entity
    |> List.fold_left (fun ids id -> Db_reference.IdSet.add id ids)
         Db_reference.IdSet.empty
  in
  let old_refs =
    Ldb.ref_ents block_entity "block/refs"
    |> List.filter (fun r -> Db_reference.IdSet.mem r.id content_refs)
  in
  let new_refs =
    match Block_map.attr_value m "block/refs" with
    | Some (Vector vs) | Some (List vs) | Some (Set vs) ->
        List.filter_map
          (fun v ->
            let ref_value =
              match v with
              | Vector [ Keyword "block/uuid"; Uuid u ]
              | List [ Keyword "block/uuid"; Uuid u ] ->
                  (match entity db (Lookup_ref ("block/uuid", Uuid u)) with
                   | Some page -> Ref page.id
                   | None -> v)
              | _ -> v
            in
            match id_of_value ref_value with
            | Some id when Some id = self_page_id -> None
            | _ -> Some ref_value)
          vs
    | _ -> []
  in
  remove_orphaned_page_refs ~orphan_cleanup db block_entity.id txs_state
    old_refs new_refs

(* ---------- get-last-child-or-self ---------- *)

let get_last_child_or_self (db : db) (block : entity) : entity * bool =
  match
    Ldb.get_block_last_direct_child_id db ~not_collapsed:true block.id
  with
  | Some id -> (
      match Ldb.ent_of_id db id with
      | Some e -> (e, true)
      | None -> (block, false))
  | None -> (block, false)

(* ---------- rebuild-block-refs ---------- *)

let rebuild_block_refs (db : db) (block : entity) : entity_id list =
  Outliner_pipeline.db_rebuild_block_refs db block ()

(* ---------- fix-tag-ids ---------- *)

(* tx wire value -> tx_op — used only for :db/other-tx entries which
   arrive as plain vector/map tx forms. *)
let tx_op_of_value (db : db) (v : value) : tx_op option =
  match v with
  | Map pairs ->
      let m =
        List.filter_map
          (fun (k, v') ->
            match k with
            | Keyword a -> Some (a, v')
            | String a -> Some (a, v')
            | _ -> None)
          pairs
      in
      Some (Block_map.to_tx_op db m)
  | Vector [ Keyword ":db/add"; e; (String a | Keyword a); v' ]
  | List [ Keyword ":db/add"; e; (String a | Keyword a); v' ]
  | Vector [ Keyword "db/add"; e; (String a | Keyword a); v' ]
  | List [ Keyword "db/add"; e; (String a | Keyword a); v' ] ->
      Option.map
        (fun r -> Add (r, a, v'))
        (Block_map.entity_ref_of_value e)
  | Vector [ Keyword ":db/retract"; e; (String a | Keyword a) ]
  | List [ Keyword ":db/retract"; e; (String a | Keyword a) ]
  | Vector [ Keyword "db/retract"; e; (String a | Keyword a) ]
  | List [ Keyword "db/retract"; e; (String a | Keyword a) ] ->
      Option.map (fun r -> RetractAttr (r, a)) (Block_map.entity_ref_of_value e)
  | Vector [ Keyword ":db/retract"; e; (String a | Keyword a); v' ]
  | List [ Keyword ":db/retract"; e; (String a | Keyword a); v' ]
  | Vector [ Keyword "db/retract"; e; (String a | Keyword a); v' ]
  | List [ Keyword "db/retract"; e; (String a | Keyword a); v' ] ->
      Option.map
        (fun r -> Retract (r, a, Some v'))
        (Block_map.entity_ref_of_value e)
  | Vector [ Keyword ":db/retractEntity"; e ]
  | List [ Keyword ":db/retractEntity"; e ]
  | Vector [ Keyword "db/retractEntity"; e ]
  | List [ Keyword "db/retractEntity"; e ] ->
      Option.map (fun r -> RetractEntity r) (Block_map.entity_ref_of_value e)
  | _ -> None

(* tag/ref accessors — tags and refs are Map values (or bare Keyword) *)
let tag_db_id (v : value) : entity_id option = id_of_value v

let tag_name db (v : value) : string option =
  match map_key_of v "block/name" with
  | Some (String s) -> Some s
  | _ -> (
      match map_key_of v "block/title" with
      | Some (String s) -> Some s
      | _ -> (
          match id_of_value v with
          | Some id -> (
              match Ldb.ent_of_id db id with
              | Some e ->
                  (match Ldb.string_value e "block/name" with
                   | Some s -> Some s
                   | None -> Ldb.string_value e "block/title")
              | None -> None)
          | None -> None))

let tag_title db (v : value) : string option =
  match map_key_of v "block/title" with
  | Some (String s) -> Some s
  | _ -> (
      match id_of_value v with
      | Some id -> (
          match Ldb.ent_of_id db id with Some e -> Ldb.string_value e "block/title"
          | None -> None)
      | None -> None)

let tag_uuid db (v : value) : string option =
  match uuid_of_value v with
  | Some u -> Some u
  | None -> (
      match id_of_value v with
      | Some id -> (
          match Ldb.ent_of_id db id with
          | Some e -> Ldb.uuid_value e "block/uuid"
          | None -> None)
      | None -> None)

let tag_ident db (v : value) : string option =
  match map_key_of v "db/ident" with
  | Some (Keyword k) -> Some k
  | _ -> (
      match id_of_value v with
      | Some id -> (
          match Ldb.ent_of_id db id with
          | Some e -> Ldb.ident_of e
          | None -> None)
      | None -> None)

(* put a key into a tag Map value (no-op for non-maps) *)
let tag_put (v : value) (k : attr) (x : value) : value =
  match v with
  | Map kvs ->
      Map
        (List.filter (fun (k', _) -> k' <> Keyword k && k' <> String k) kvs
         @ [ (Keyword k, x) ])
  | _ -> v

let tag_dissoc (v : value) (a : attr) : value =
  match v with
  | Map kvs ->
      Map (List.filter (fun (k, _) -> k <> Keyword a && k <> String a) kvs)
  | _ -> v

(* narrow a tag map to [:db/id :block/uuid :block/title :block/name] resolved
   via its entity *)
let tag_select (db : db) (v : value) : value =
  match tag_db_id v with
  | Some id -> (
      match Ldb.ent_of_id db id with
      | Some e ->
          Map
            (List.filter_map
               (fun x -> x)
               [ Some (Keyword "db/id", Ref e.id)
               ; (match Ldb.uuid_value e "block/uuid" with
                  | Some u -> Some (Keyword "block/uuid", Uuid u)
                  | None -> None)
               ; (match Ldb.string_value e "block/title" with
                  | Some t -> Some (Keyword "block/title", String t)
                  | None -> None)
               ; (match Ldb.string_value e "block/name" with
                  | Some n -> Some (Keyword "block/name", String n)
                  | None -> None) ])
      | None -> v)
  | None -> v

(* matching-ref-for-tag — class titles are case-sensitive while
   :block/name is not, so among same-name refs prefer the one whose
   :block/title equals the tag's. *)
let matching_ref_for_tag ~source (tag : value) candidates =
  let by_title =
    match map_key_of tag "block/title" with
    | Some (Nil | Bool false) | None -> None
    | Some t ->
        List.find_opt
          (fun r -> map_key_of (source r) "block/title" = Some t)
          candidates
  in
  match by_title with
  | Some _ -> by_title
  | None -> List.nth_opt candidates 0

(* fix-tag-ids — repair block/tags from block/refs when title-based refs
   were re-resolved (Escape path). *)
let fix_tag_ids (m : Block_map.t) (db : db) : Block_map.t =
  let refs_v =
    match mget m "block/refs" with
    | Some (Vector vs) | Some (List vs) | Some (Set vs) -> vs
    | _ -> []
  in
  (* cljs reads :block/name directly from the resolved ref maps here.
     Identity-only journal refs intentionally have no title/name; resolving
     their db/id back to the entity would make a same-name class tag steal
     the journal uuid. *)
  let direct_name v =
    match map_key_of v "block/name" with
    | Some (String s) -> Some s
    | _ -> None
  in
  let direct_title v =
    match map_key_of v "block/title" with
    | Some (String s) -> Some s
    | _ -> None
  in
  let ref_names = List.filter_map direct_name refs_v in
  let tags_v =
    match mget m "block/tags" with
    | Some (Vector vs) | Some (List vs) | Some (Set vs) -> vs
    | _ -> []
  in
  if ref_names = [] || tags_v = [] then m
  else
    let tags =
      List.map (fun t -> match tag_db_id t with Some _ -> tag_select db t | None -> t)
        tags_v
    in
    let tags =
      List.map
        (fun tag ->
          match tag_name db tag with
          | Some n when List.mem n ref_names ->
              let matched =
                matching_ref_for_tag ~source:Fun.id tag
                  (List.filter (fun r -> direct_name r = Some n) refs_v)
              in
              let tag =
                match matched with
                | Some r -> (
                    match uuid_of_value r with
                    | Some u -> tag_put tag "block/uuid" (Uuid u)
                    | None -> tag)
                | None -> tag
              in
              (match matched with
               | Some r -> (
                   match map_key_of r "db/ident" with
                   | Some (Keyword i) -> tag_put tag "db/ident" (Keyword i)
                   | _ -> tag)
               | None -> tag)
          | _ -> tag)
        tags
    in
    let ref_titles = List.filter_map direct_title refs_v in
    let lc_ref_titles = List.map Unicode.lowercase ref_titles in
    let tags =
      List.filter
        (fun tag ->
          match tag_title db tag with
          | Some t ->
              not
                ((not (List.mem t ref_titles))
                 && List.mem (Unicode.lowercase t) lc_ref_titles)
          | None -> true)
        tags
    in
    Block_map.put m "block/tags" (Vector tags)

(* ---------- ref-tags / ref-tag-idents / new-page-ref? ---------- *)

(* (:block/tags ref) as a value list *)
let ref_tags (v : value) : value list =
  match map_key_of v "block/tags" with
  | Some (Keyword k) -> [ Keyword k ]
  | Some (Vector vs) | Some (List vs) | Some (Set vs) -> vs
  | _ -> []

let ref_tag_idents (v : value) : string list =
  List.filter_map
    (fun tag ->
      match tag with
      | Keyword k -> Some k
      | Map _ -> (
          match map_key_of tag "db/ident" with
          | Some (Keyword k) -> Some k
          | _ -> None)
      | _ -> None)
    (ref_tags v)

let new_page_ref (v : value) : bool =
  match v with
  | Map _ ->
      map_key_of v "db/id" = None
      && map_key_of v "db/ident" = None
      &&
      (let block_type =
         match map_key_of v "block/type" with
         | Some (String s) -> Some s
         | Some (Keyword s) -> Some s
         | _ -> None
       in
       match block_type with
       | Some ("page" | "journal") -> true
       | _ ->
           List.exists
             (fun i ->
               i = "logseq.class/Page" || i = "logseq.class/Journal")
             (ref_tag_idents v))
  | _ -> false

(* ---------- resolve-page-ref ---------- *)

(* entity -> full Map value (cljs (d/entity db x) embedded in a value) *)
let entity_map_value (e : entity) : value =
  Map (List.map (fun (a, v) -> (Keyword a, v)) (Block_map.of_entity e))

(* select [:db/id :block/uuid :block/title :block/name :db/ident] of an
   entity into a Map value *)
let entity_select_map (e : entity) : value =
  Map
    (List.filter_map
       (fun x -> x)
       [ Some (Keyword "db/id", Ref e.id)
       ; (match Ldb.uuid_value e "block/uuid" with
          | Some u -> Some (Keyword "block/uuid", Uuid u)
          | None -> None)
       ; (match Ldb.string_value e "block/title" with
          | Some t -> Some (Keyword "block/title", String t)
          | None -> None)
       ; (match Ldb.string_value e "block/name" with
          | Some n -> Some (Keyword "block/name", String n)
          | None -> None)
       ; (match Ldb.ident_of e with
          | Some i -> Some (Keyword "db/ident", Keyword i)
          | None -> None) ])

let existing_ref_entity (db : db) (v : value) : entity option =
  match map_key_of v "db/id" with
  | Some x -> Option.bind (id_of_value x) (Ldb.ent_of_id db)
  | None ->
      (match uuid_of_value v with
       | Some u -> entity db (Lookup_ref ("block/uuid", Uuid u))
       | None ->
           (match map_key_of v "db/ident" with
            | Some (Keyword ident) | Some (String ident) -> entity db (Ident ident)
            | _ -> None))

let live_journal (e : entity) : bool =
  Ldb.is_journal e && not (Ldb.recycled e)

let journal_day_of_ref (v : value) : int option =
  match map_key_of v "block/journal-day" with
  | Some (Int64 day) -> Datascript.Util.int64_to_int day
  | _ -> None

let existing_journal_page (db : db) (v : value) (existing : entity option)
    : entity option =
  match existing with
  | Some e -> if live_journal e then Some e else None
  | None ->
      let by_day =
        match journal_day_of_ref v with
        | Some day -> (
            match Ldb.get_journal_page_by_day db day with
            | Some page when live_journal page -> Some page
            | _ -> None)
        | None -> None
      in
      (match by_day with
       | Some _ as page -> page
       | None ->
           (match map_key_of v "block/name" with
            | Some (String name) -> (
                match Ldb.get_page db (String name) with
                | Some page when live_journal page -> Some page
                | _ -> None)
            | _ -> None))

let journal_identity_map (page : entity option) (fallback_uuid : string option)
    (ref : value) : (value * value) list =
  let identity =
    match page with
    | Some e ->
        List.filter_map
          (fun x -> x)
          [ Some (Keyword "db/id", Ref e.id)
          ; (match Ldb.uuid_value e "block/uuid" with
             | Some u -> Some (Keyword "block/uuid", Uuid u)
             | None -> None)
          ; (match Ldb.ident_of e with
             | Some ident -> Some (Keyword "db/ident", Keyword ident)
             | None -> None) ]
    | None ->
        (match fallback_uuid with
         | Some u -> [ Keyword "block/uuid", Uuid u ]
         | None -> [])
  in
  match map_key_of ref "block.temp/original-page-name" with
  | Some x -> identity @ [ Keyword "block.temp/original-page-name", x ]
  | None -> identity

(* -> (resolved ref map, page creation tx) *)
let resolve_page_ref (db : db) ~creation_db ?(base_db : db option) (v : value)
    (tag_names : string list) : value * tx_op list =
  if not (new_page_ref v) then
    let tag_identity = function
      | Map _ as tag -> Option.value ~default:tag (map_key_of tag "db/id")
      | tag -> tag
    in
    let tags = function
      | Vector vs -> Vector (List.map tag_identity vs)
      | List vs -> List (List.map tag_identity vs)
      | Set vs -> Set (List.map tag_identity vs)
      | tag -> tag_identity tag
    in
    (* Resolve cached references before dangling_ref filters deleted targets.
       A rebase can assign the cached id to another entity. *)
    let v = match id_of_value v, map_key_of v "block/uuid" with
      | Some id, Some (Uuid uuid | String uuid) when id > 0 ->
          Vector [ Keyword "block/uuid"; Uuid uuid ]
      | _ ->
          (match v with
           | Map kvs -> Map (List.map (fun (k, value) ->
               if k = Keyword "block/tags" || k = String "block/tags"
               then k, tags value else k, value) kvs)
           | _ -> v)
    in
    (v, [])
  else
    let name =
      match map_key_of v "block/name" with
      | Some (String s) -> s
      | _ -> ""
    in
    let existing_page = existing_ref_entity db v in
    let existing_is_journal =
      match existing_page with
      | Some e -> Ldb.is_journal e
      | None -> false
    in
    let class_ =
      (not existing_is_journal)
      && ((match existing_page with
           | Some e -> Ldb.is_class e
           | None -> false)
          || List.mem name tag_names)
    in
    (* Qualified links can reuse a pending parent. Bare names still
       resolve in the original graph so A/B cannot capture B. *)
    let lookup_db =
      if String.contains name '/' then Lazy.force creation_db else db
    in
    (match
       if class_ then None else existing_journal_page db v existing_page
     with
     | Some journal ->
         (Map
            (journal_identity_map (Some journal) (uuid_of_value v) v), [])
     | None ->
         (match
            if class_ then None
            else
              (match Ldb.get_page lookup_db (String name) with
               | Some page when not (Ldb.is_journal page) -> Some page
               | _ -> None)
          with
          | Some page ->
              let m =
                match entity_select_map page with
                | Map kvs -> kvs
                | _ -> []
              in
              (* cljs datascript allocates eids in op order, so a page minted by an
                 earlier page-tx in this insert resolves to the same :db/id the
                 d/with snapshot reported; datascript-ocaml pre-allocates tempid
                 eids, so that :db/id would pin a different entity. block/uuid
                 upsert resolves the same page — drop the stale pin. *)
              let m =
                let base = Option.value base_db ~default:db in
                if lookup_db != base && Ldb.ent_of_id base page.id = None then
                  List.filter (fun (k, _) -> k <> Keyword "db/id") m
                else m
              in
              let m =
                match map_key_of v "block.temp/original-page-name" with
                | Some x -> m @ [ (Keyword "block.temp/original-page-name", x) ]
                | None -> m
              in
              (Map m, [])
          | None ->
              let title =
                match map_key_of v "block/title" with
                | Some (String s) -> s
                | _ -> name
              in
              let uuid_ =
                match uuid_of_value v with Some u -> Some u | None -> None
              in
              let journal_ =
                (match map_key_of v "block/type" with
                 | Some (String "journal") | Some (Keyword "journal") -> true
                 | _ -> false)
                || List.mem "logseq.class/Journal" (ref_tag_idents v)
              in
              let snapshot = Lazy.force creation_db in
              let res =
                Outliner_page.create snapshot title ?uuid:uuid_ ~class_
                  ~journal:journal_ ~split_namespace:true ()
              in
              (match res.page_uuid with
               | Some page_uuid ->
                   let created_entity =
                     entity snapshot (Lookup_ref ("block/uuid", Uuid page_uuid))
                   in
                   let creates_journal =
                     List.exists
                       (fun w ->
                         Cljs_map.get w "block/uuid" = Some (Wire.Uuid page_uuid)
                         && Cljs_map.get w "block/journal-day" <> None)
                       res.tx_data
                   in
                   let resolved_is_journal =
                     creates_journal
                     || (match created_entity with
                         | Some e -> Ldb.is_journal e
                         | None -> false)
                   in
                   let m =
                     if resolved_is_journal then
                       journal_identity_map created_entity (Some page_uuid) v
                     else
                       let page =
                         match
                           List.find_opt
                             (fun w ->
                               Cljs_map.get w "block/uuid" = Some (Wire.Uuid page_uuid)
                               && Cljs_map.get w "block/title" <> None)
                             res.tx_data
                         with
                         | Some w -> Ds_wire.value_of_transit w
                         | None ->
                             (match created_entity with
                              | Some e -> entity_select_map e
                              | None -> invalid_arg "resolve-page-ref: resolved page is missing")
                       in
                       let page_fields =
                         List.filter_map
                           (fun k -> Option.map (fun v -> Keyword k, v) (map_key_of page k))
                           (if class_ then [ "block/title"; "block/name"; "db/ident" ]
                            else [ "block/title"; "block/name" ])
                       in
                       let fields =
                         match map_key_of v "block.temp/original-page-name" with
                         | Some x ->
                             page_fields @ [ (Keyword "block.temp/original-page-name", x) ]
                         | None -> page_fields
                       in
                       fields @ [ (Keyword "block/uuid", Uuid page_uuid) ]
                   in
                   let tx_data =
                     List.filter_map
                       (fun w -> tx_op_of_value snapshot (Ds_wire.value_of_transit w))
                       res.tx_data
                   in
                   (Map m, tx_data)
               | None -> (v, []))))

(* cljs (select-keys m ks) over a Map value *)
let select_map_keys (v : value) (ks : string list) : (value * value) list =
  match v with
  | Map kvs ->
      List.filter
        (fun (k, _) -> List.exists (fun a -> k = Keyword a || k = String a) ks)
        kvs
  | _ -> []

(* cljs merge over two Map kv lists — b's keys override a's *)
let merge_map_kvs (a : (value * value) list) (b : (value * value) list)
    : (value * value) list =
  List.filter (fun (k, _) -> not (List.exists (fun (k', _) -> k' = k) b)) a @ b

(* resolve-refs-dedup dedup key — cljs [:class title] / [:page name] *)
type ref_dedup_key =
  | Class_ref of value option
  | Page_ref of value option

(* Apply pending page transactions lazily when a later reference needs them. *)
let resolve_refs_dedup (db : db) ?(base_db : db option) ?pasted_pages (refs : value list)
    (tag_names : string list) : (value * tx_op list) list =
  let resolved, _seen, _db =
    List.fold_left
      (fun (resolved, seen, resolution_db) (r : value) ->
        let new_page = new_page_ref r in
        let dedup_key =
          let name = map_key_of r "block/name" in
          match name with
          | Some (String n) when List.mem n tag_names ->
              Class_ref (map_key_of r "block/title")
          | _ -> Page_ref name
        in
        match if new_page then List.assoc_opt dedup_key seen else None with
        | Some seen_ref -> (
            let merged =
              match seen_ref with
              | Map kvs ->
                  Map
                    (merge_map_kvs kvs
                       (select_map_keys r [ "block.temp/original-page-name" ]))
              | _ -> seen_ref
            in
            ((merged, []) :: resolved, seen, resolution_db))
        | None ->
            let pasted_uuid =
              match pasted_pages, dedup_key with
              | Some pages, Page_ref (Some (String name)) when new_page ->
                  Hashtbl.find_opt pages (Ldb.page_name_sanity_lc name)
              | _ -> None
            in
            let r', tx_data =
              match pasted_uuid with
              | Some uuid -> Vector [Keyword "block/uuid"; Uuid uuid], []
              | None ->
                  resolve_page_ref db ~creation_db:resolution_db ?base_db r tag_names
            in
            let resolution_db =
              if tx_data = [] then resolution_db
              else lazy (Datascript.db_with tx_data (Lazy.force resolution_db))
            in
            ( ((r', tx_data) :: resolved)
            , (if new_page && tx_data <> [] then (dedup_key, r') :: seen
               else seen)
            , resolution_db ))
      ([], [], Lazy.from_val db) refs
  in
  List.rev resolved

(* A refs/tags item that cannot resolve at transact: a [:block/uuid u]
   lookup or bare positive eid whose entity is missing from db. datascript
   throws "Nothing found for entity id" on it — cljs hits the same crash on
   e.g. Enter-splitting a block whose pasted [[uuid]] ref points at a
   deleted entity; drop the dangling edge instead (the title keeps the
   literal [[uuid]] text). [pending_uuids] are uuids minted by this op —
   they are not in db yet but resolve at commit. *)
let dangling_ref (db : db) (pending_uuids : (string, unit) Hashtbl.t)
    (r : value) : bool =
  match r with
  | Vector [ Keyword "block/uuid"; Uuid u ]
  | List [ Keyword "block/uuid"; Uuid u ] ->
      Option.is_none (entity db (Lookup_ref ("block/uuid", Uuid u)))
      && not (Hashtbl.mem pending_uuids u)
  | Ref id when id > 0 -> Option.is_none (Ldb.ent_of_id db id)
  | Int64 id -> (
      match Datascript.Util.int64_to_int id with
      | Some id when id > 0 -> Option.is_none (Ldb.ent_of_id db id)
      | _ -> false)
  | _ -> false

(* resolve-page-refs — rewrite block/refs + block/tags and title uuids *)
let resolve_page_refs (db : db) ?(base_db : db option) ?pasted_pages
    ?(pending_uuids : string list = [])
    (block : Block_map.t) : Block_map.t * tx_op list =
  let refs =
    match mget block "block/refs" with
    | Some (Vector vs) | Some (List vs) | Some (Set vs) -> vs
    | _ -> []
  in
  if refs = [] then (block, [])
  else
    let tag_names =
      match mget block "block/tags" with
      | Some (Vector vs) | Some (List vs) | Some (Set vs) ->
          List.filter_map
            (fun t ->
              match map_key_of t "block/name" with
              | Some (String s) -> Some s
              | _ -> None)
            vs
      | _ -> []
    in
    let resolved =
      List.combine refs (resolve_refs_dedup db ?base_db ?pasted_pages refs tag_names)
    in
    (* pending uuids can number in the blocks; each ref checks membership *)
    let pending_tbl = Hashtbl.create (List.length pending_uuids) in
    List.iter (fun u -> Hashtbl.replace pending_tbl u ()) pending_uuids;
    let dropped_uuids =
      List.filter_map
        (fun (_src, (r', _tx)) ->
          match r' with
          | (Vector [ Keyword "block/uuid"; Uuid u ]
            | List [ Keyword "block/uuid"; Uuid u ])
            when dangling_ref db pending_tbl r' ->
              Some u
          | _ -> None)
        resolved
    in
    (* Each [[uuid]] ref ships a synthetic page stub (name/title = the uuid
       string, fresh :block/uuid) next to the lookup. Once the lookup is
       dropped as dangling the stub would still mint a ghost page titled by
       the raw uuid — drop the stub with its create-tx too. A stub whose
       name resolves to an existing page (empty tx) is kept. *)
    let dropped_tbl = Hashtbl.create (List.length dropped_uuids) in
    List.iter (fun u -> Hashtbl.replace dropped_tbl u ()) dropped_uuids;
    let dead_stub ((src, (_, tx)) : value * (value * tx_op list)) : bool =
      new_page_ref src && tx <> []
      &&
      (match map_key_of src "block/name" with
       | Some (String n) -> Hashtbl.mem dropped_tbl n
       | _ -> false)
    in
    (* resolve + drop dangling refs, keeping src->resolved pairing for the
       title rewrite below *)
    let kept =
      List.filter
        (fun p ->
          (not (dangling_ref db pending_tbl (fst (snd p))))
          && not (dead_stub p))
        resolved
    in
    let refs' = List.map (fun (_, (r', _)) -> r') kept in
    let page_txs = List.concat_map (fun (_, (_, tx)) -> tx) kept in
    let tag_refs = Hashtbl.create 16 in
    List.iter
      (fun (src, (r, _)) ->
        match map_key_of r "db/ident" with
        | Some (Keyword _) ->
            let n = map_key_of src "block/name" in
            Hashtbl.replace tag_refs n
              ((src, r) :: Option.value (Hashtbl.find_opt tag_refs n) ~default:[])
        | _ -> ())
      kept;
    let tags =
      match mget block "block/tags" with
      | Some (Vector vs) | Some (List vs) | Some (Set vs) -> vs
      | _ -> []
    in
    let tags' =
      List.map
        (fun tag ->
          match
            matching_ref_for_tag ~source:fst tag
              (Option.value
                 (Hashtbl.find_opt tag_refs (map_key_of tag "block/name"))
                 ~default:[]
                 |> List.rev)
          with
          | Some (_, r) ->
              List.fold_left
                (fun acc key ->
                  match map_key_of r key with
                  | Some v -> tag_put acc key v
                  | None -> acc)
                (tag_dissoc tag "block/type")
                [ "block/uuid"; "db/ident"; "block/title"; "block/name" ]
          | None -> tag)
        tags
      |> List.filter (fun t -> not (dangling_ref db pending_tbl t))
    in
    let replacements =
      List.filter_map
        (fun (r, (r', _)) ->
          match uuid_of_value r, uuid_of_value r' with
          | Some old_u, Some new_u when old_u <> new_u -> Some (old_u, new_u)
          | _ -> None)
        kept
    in
    let replace_refs title =
      List.fold_left
        (fun (t : string) (old_u, new_u) ->
          Db_content.replace_all t
            ~pattern:(Page_ref.to_page_ref old_u)
            ~replacement:(Page_ref.to_page_ref new_u))
        title replacements
    in
    let block = Block_map.put block "block/refs" (Vector refs') in
    let block = Block_map.put block "block/tags" (Vector tags') in
    let block =
      if replacements <> [] then
        let block =
          match mget_str block "block/title" with
          | Some t -> Block_map.put block "block/title" (String (replace_refs t))
          | None -> block
        in
        match mget_str block "block/raw-title" with
        | Some t -> Block_map.put block "block/raw-title" (String (replace_refs t))
        | None -> block
      else block
    in
    (block, page_txs)

(* ---------- remove-tags-when-title-changed ---------- *)

let remove_tags_when_title_changed (block : entity) (new_content : string option)
    : tx_op list =
  match Ldb.raw_title block.db block, new_content with
  | Some (String raw_title), Some new_content ->
      Ldb.ref_ents block "block/tags"
      |> List.filter (fun tag ->
          let in_old =
            match Ldb.uuid_value tag "block/uuid" with
            | Some u -> Ldb.inline_tag raw_title u
            | None -> false
          in
          let in_new =
            match Ldb.uuid_value tag "block/uuid" with
            | Some u -> Ldb.inline_tag new_content u
            | None -> false
          in
          in_old && not in_new)
      |> List.map (fun tag -> Retract (Entity_id block.id, "block/tags", Some (Ref tag.id)))
  | _ -> []

(* ---------- add-missing-tag-idents ---------- *)

let add_missing_tag_idents (db : db) (tags : value list) : tx_op list =
  List.concat_map
    (fun t ->
      let db_id = id_of_value t in
      let has_ident =
        match map_key_of t "db/ident" with Some _ -> true | None -> false
      in
      let uuid =
        (* cljs reads (:block/uuid t) — map keys only; lookup-ref vectors,
           idents and bare eids are not tag maps *)
        match t with
        | Map _ -> uuid_of_value t
        | _ -> None
      in
      match db_id, has_ident, uuid with
      | None, false, Some u ->
          let eid = Lookup_ref ("block/uuid", Uuid u) in
          let title =
            match map_key_of t "block/title" with
            | Some (String s) -> s
            | _ -> ""
          in
          [ Add (eid, "db/ident",
                 Keyword (Db_ident.create_user_class_ident_from_name ~db title))
          ; Add (eid, "logseq.property.class/extends",
                 Ref_to (Ident "logseq.class/Root"))
          ; Retract (eid, "block/tags", Some (Ref_to (Ident "logseq.class/Page"))) ]
      | _ -> [])
    tags

(* ---------- inline-tag-disallowed? / remove-disallowed-inline-classes ---------- *)

let inline_tag_disallowed (db : db) (t : value) : bool =
  let disallowed_idents = Db_class.disallowed_inline_tags @
    [ "logseq.property/query"; "logseq.property/asset" ] in
  match t with
  | Map _ ->
      let ident =
        match tag_ident db t with
        | Some i -> Some i
        | None -> None
      in
      let ident =
        match ident with
        | Some i -> Some i
        | None -> (
            match tag_uuid db t with
            | Some u -> (
                match entity db (Lookup_ref ("block/uuid", Uuid u)) with
                | Some e -> Ldb.ident_of e
                | None -> None)
            | None -> None)
      in
      (match ident with
       | Some i when List.mem i disallowed_idents -> true
       | _ -> false)
      ||
      (let title =
         match map_key_of t "block/title" with
         | Some (String s) -> Some s
         | _ -> (
             match tag_uuid db t with
             | Some u -> (
                 match entity db (Lookup_ref ("block/uuid", Uuid u)) with
                 | Some e -> Ldb.string_value e "block/title"
                 | None -> None)
             | None -> None)
       in
       match title with
       | Some t -> List.mem t Ldb.built_in_pages_names
       | None -> false)
  | _ -> false

(* remove-disallowed-inline-classes *)
let remove_disallowed_inline_classes (db : db) (block : Block_map.t) : Block_map.t =
  let as_entity =
    match mget block "db/id" with
    | Some v -> (
        match id_of_value v with
        | Some id -> Ldb.ent_of_id db id
        | None -> None)
    | None -> None
  in
  let is_page =
    match as_entity with
    | Some e -> Ldb.is_page e
    | None -> Option.is_some (mget block "block/name")
  in
  if is_page then block
  else
    let tags_v =
      match mget block "block/tags" with
      | Some v -> (
          match v with
          | Int64 _ | Ref _ | Keyword _ -> (
              (* scalar tag -> resolve to entity *)
              match v with
              | Int64 id -> (
                  match Option.bind (Datascript.Util.int64_to_int id) (Ldb.ent_of_id db) with
                  | Some e -> [ entity_map_value e ]
                  | None -> [])
              | Ref id -> (
                  match Ldb.ent_of_id db id with
                  | Some e -> [ entity_map_value e ]
                  | None -> [])
              | Keyword k -> (
                  match entity db (Ident k) with
                  | Some e -> [ entity_map_value e ]
                  | None -> [])
              | _ -> [])
          | Vector [ Keyword "block/uuid"; Uuid u ]
          | List [ Keyword "block/uuid"; Uuid u ] -> (
              match entity db (Lookup_ref ("block/uuid", Uuid u)) with
              | Some e -> [ entity_map_value e ]
              | None -> [])
          | Vector vs | List vs | Set vs ->
              List.filter_map
                (fun t ->
                  match t with
                  | Keyword k -> (
                      match entity db (Ident k) with
                      | Some e -> Some (entity_map_value e)
                      | None -> None)
                  | _ -> Some t)
                vs
          | _ -> [])
      | None -> []
    in
    if tags_v = [] then block
    else
      let block = Block_map.put block "block/tags" (Vector tags_v) in
      let disallowed =
        List.filter (fun t -> inline_tag_disallowed db t) tags_v
      in
      let title = Option.value (mget_str block "block/title") ~default:"" in
      let is_disallowed_inline t =
        match tag_uuid db t with
        | Some u -> str_contains title ("#" ^ Page_ref.to_page_ref u)
        | None -> false
      in
      if disallowed <> [] && List.exists is_disallowed_inline disallowed then begin
        let block =
          Block_map.put block "block/tags"
            (Vector
               (List.filter (fun t -> not (inline_tag_disallowed db t)) tags_v))
        in
        let block =
          match mget block "block/refs" with
          | Some (Vector vs) | Some (List vs) | Some (Set vs) ->
              Block_map.put block "block/refs"
                (Vector
                   (List.filter
                      (fun r -> not (inline_tag_disallowed db r))
                      vs))
          | _ -> block
        in
        let title' =
          List.fold_left
            (fun (t : string) tag ->
              match tag_uuid db tag, map_key_of tag "block/title" with
              | Some u, Some (String ttitle) ->
                  Db_content.replace_all t
                    ~pattern:("#" ^ Page_ref.to_page_ref u)
                    ~replacement:("#" ^ ttitle)
                  |> Unicode.trim
              | _ -> t)
            title disallowed
        in
        Block_map.put block "block/title" (String title')
      end
      else block

(* DataScript transacts nested maps. A resolved ref can carry a display
   title or stale attributes that must never be written back to its
   target. Positive ids are enough to reference those entities; lookup
   refs and not-yet-allocated refs stay unchanged. *)
let block_with_ref_ids (block : Block_map.t) : Block_map.t =
  let collapse_ref (v : value) : value =
    match v with
    | Map _ -> (
        match Block_map.entity_ref_of_value v with
        | Some (Entity_id id) when id > 0 -> Ref id
        | _ -> v)
    | Ref_to (Entity_id id) when id > 0 -> Ref id
    | Int64 id -> (
        match Datascript.Util.int64_to_int id with
        | Some id when id > 0 -> Ref id
        | _ -> v)
    | _ -> v
  in
  match mget block "block/refs" with
  | Some (Vector vs) -> Block_map.put block "block/refs" (Vector (List.map collapse_ref vs))
  | Some (List vs) -> Block_map.put block "block/refs" (Vector (List.map collapse_ref vs))
  | Some (Set vs) -> Block_map.put block "block/refs" (Vector (List.map collapse_ref vs))
  | _ -> block

(* ---------- db-schema/retract-attributes ---------- *)

let retract_attributes = [ "block/warning" ]

(* ---------- -save (INode save on a block) ---------- *)

type save_opts =
  { retract_attributes : bool
  ; retract_attr_list : attr list
  ; outliner_op : string option }

let default_save_opts =
  { retract_attributes = true; retract_attr_list = []; outliner_op = None }

(* -save — [data] is the incoming block map (entity flattened into a map
   by callers). Returns tx ops accumulated into [txs_state]. *)
let save_in_txs ?(orphan_cleanup = Immediate)
    (db : db) (txs_state : txs_state) (data : Block_map.t)
    (opts : save_opts) : unit =
  let data' = remove_disallowed_inline_classes db data in
  let data'' =
    Block_map.dissoc data'
      [ "block/children"; "block/meta"; "block/unordered"
      ; "block.temp/ast-title"; "block.temp/ast-body"; "block/level"
      ; "block.temp/load-status"; "block.temp/has-children?" ]
  in
  let block, page_txs = resolve_page_refs db data'' in
  let collapse_or_expand =
    opts.outliner_op = Some "collapse-expand-blocks"
  in
  let m0 = fix_tag_ids block db in
  let m0 = if collapse_or_expand then m0 else block_with_updated_at m0 in
  let db_id = mget_int m0 "db/id" in
  let block_uuid = mget_uuid m0 "block/uuid" in
  let eid : entity_ref option =
    match db_id with
    | Some id -> Some (Entity_id id)
    | None -> (
        match block_uuid with
        | Some u -> Some (Lookup_ref ("block/uuid", Uuid u))
        | None -> None)
  in
  let block_entity = Option.bind eid (entity db) in
  let page_ =
    match block_entity with
    | Some e -> Ldb.is_page e
    | None -> false
  in
  let m0 =
    match block_entity, mget_str m0 "block/title" with
    | Some e, Some t ->
        let display_type = "logseq.property.node/display-type" in
        if Ldb.value e display_type = None
           && not (Clj_value.truthy
                     (Option.value (Block_map.attr_value m0 display_type) ~default:Nil))
        then
          Block_map.put m0 "block/title" (String (Db_content.clear_markdown_heading t))
        else m0
    | _ -> m0
  in
  let block_title = mget_str m0 "block/title" in
  let page_title_changed =
    match block_entity, block_title with
    | Some e, Some t ->
        page_ && Ldb.string_value e "block/title" <> Some t
    | _ -> false
  in
  (match block_entity, block_title with
   | Some _, Some t when page_ ->
       Outliner_validate.validate_page_title_characters t
   | _ -> ());
  let m =
    if page_title_changed then begin
      (match block_title with Some t -> Outliner_validate.validate_page_title t | None -> ());
      let e = Option.get block_entity in
      let page_name =
        match Ldb.value e "block/journal-day" with
        | Some (Int64 day) ->
            Ldb.page_name_sanity_lc
              (Ldb.journal_title_of_day
                 (Datascript.Util.int64_to_int_exn "journal-day" day)
                 Date_time_util.default_journal_title_formatter)
        | _ -> (
            match block_title with
            | Some t -> Ldb.page_name_sanity_lc t
            | None -> "")
      in
      Block_map.put m0 "block/name" (String page_name)
    end
    else m0
  in
  (match block_entity, mget_str m "block/title" with
   | Some e, Some t
     when (Ldb.is_page e || Ldb.is_object e)
          && Ldb.string_value e "block/title" <> Some t ->
       Outliner_validate.validate_block_title db t (Some e)
   | _ -> ());
  (* uuid never changes *)
  (match db_id, block_uuid with
   | Some id, Some u -> (
       match Ldb.ent_of_id db id with
       | Some e ->
           if Ldb.uuid_value e "block/uuid" <> Some u then
             failwith "Block UUID changed"
       | None -> ())
   | _ -> ());
  txs_push txs_state page_txs;
  (match eid with
   | Some eid ->
       let do_retract =
         (opts.retract_attributes && mget_str m "block/title" <> None)
         || opts.retract_attr_list <> []
       in
       if do_retract then begin
         let attrs = retract_attributes @ opts.retract_attr_list in
         txs_push txs_state
           (List.map (fun a -> RetractAttr (eid, a)) attrs)
       end;
       (match block_entity with
        | Some e ->
            if not collapse_or_expand then
              update_page_when_save_block db txs_state e;
            (match mget_str m "block/title" with
             | Some t when Ldb.string_value e "block/title" <> Some t ->
                 remove_orphaned_refs_when_save ~orphan_cleanup db txs_state e m
             | _ -> ())
        | None -> ())
   | None -> ());
  (* :db/other-tx — raw tx entries encoded as vectors *)
  let m =
    match mget m "db/other-tx" with
    | Some (Vector vs) | Some (List vs) ->
        txs_push txs_state (List.filter_map (tx_op_of_value db) vs);
        Block_map.dissoc m [ "db/other-tx" ]
    | _ -> m
  in
  (match block_entity with
   | Some e ->
       if Ldb.values e "block/tags" <> [] then
         txs_push txs_state
           (remove_tags_when_title_changed e (mget_str m "block/title"))
   | None -> ());
  (* An inverse save can explicitly restore a tag removed from the title. *)
  txs_push txs_state [ Block_map.to_tx_op db (block_with_ref_ids m) ];
  (match mget m "block/tags" with
   | Some (Vector vs) | Some (List vs) | Some (Set vs) ->
       txs_push txs_state (add_missing_tag_idents db vs)
   | _ -> ())


(* ---------- save-block ---------- *)

exception Block_eid_missing

type tx_result = { tx_data : tx_op list; tx_meta : tx_meta }

let save_block ?(orphan_cleanup = Immediate)
    (db : db) (block : Block_map.t) (opts : save_opts)
    : tx_result option =
  let eid =
    match mget_int block "db/id" with
    | Some _ -> true
    | None -> mget_uuid block "block/uuid" <> None
  in
  if not eid then raise Block_eid_missing;
  (* cljs when-let: nothing is saved (and op-transact! sees nil) when the
     entity is missing. *)
  match
    (match mget_int block "db/id" with
     | Some id -> Ldb.ent_of_id db id
     | None -> (
         match mget_uuid block "block/uuid" with
         | Some u -> entity db (Lookup_ref ("block/uuid", Uuid u))
         | None -> None))
  with
  | None -> None
  | Some e ->
      if Outliner_validate.built_in_entity e then
        raise
          (Outliner_validate.Notification
             (Outliner_validate.notification_payload
                ~message:"Built-in nodes can't be modified" ~i18n_key:"node/built-in-cant-modify-error"
                ~i18n_args:[]));
      let txs_state = new_txs_state () in
      let block' = Block_map.merge (Block_map.of_entity e) block in
      save_in_txs ~orphan_cleanup db txs_state block' opts;
      Some { tx_data = List.rev txs_state.txs; tx_meta = [] }

(* ---------- insert-blocks ---------- *)

let get_right_siblings (node : entity) : entity list =
  match Ldb.ref_ent node "block/parent" with
  | Some parent -> (
      let db = node.db in
      match Ldb.live_order db node.id with
      | Some node_order ->
          (* siblings ordered after node, same exclusions/sort as
             get_children, but left siblings never materialize *)
          datoms db Avet ~a:"block/parent" ~v:(Ref parent.id) ()
          |> Seq.fold_left
               (fun acc (d : datom) ->
                  match Ldb.live_order db d.e with
                  | Some o
                    when String.compare o node_order > 0
                         || (o = node_order && d.e > node.id) ->
                      if Ldb.non_ordinary_child db d.e then acc
                      else (d.e, o) :: acc
                  | _ -> acc)
               []
          |> List.sort (fun (e1, o1) (e2, o2) ->
                 let c = String.compare o1 o2 in
                 if c <> 0 then c else compare e1 e2)
          |> List.filter_map (fun (id, _) -> Ldb.ent_of_id db id)
      | None -> [])
  | None -> []

let blocks_with_ordered_list_props (blocks : Block_map.t list)
    (target_block : entity) (sibling : bool) : Block_map.t list =
  let target_block =
    if sibling then Some target_block else Ldb.get_down target_block
  in
  let list_type =
    match target_block with
    | Some tb -> Ldb.ref_ent tb "logseq.property/order-list-type"
    | None -> None
  in
  match list_type with
  | Some lt ->
      List.map
        (fun b ->
          match mget_uuid b "block/uuid" with
          | Some _ when mget_int b "block/level" = Some 1 -> (
              let has_list =
                match mget b "logseq.property/order-list-type" with
                | Some _ -> true
                | None -> false
              in
              if has_list then b
              else
                Block_map.put b "logseq.property/order-list-type" (Ref lt.id))
          | _ -> b)
        blocks
  | None -> blocks

(* A paragraph inserted beside (or as the first child of) a long-form block
   continues long-form, as a numbered item continues its list. *)
let blocks_with_long_form_props (blocks : Block_map.t list)
    (target_block : entity) (sibling : bool) : Block_map.t list =
  let target_block =
    if sibling then Some target_block else Ldb.get_down target_block
  in
  let long_form =
    match target_block with
    | Some tb -> Ldb.value tb "logseq.property/long-form?" = Some (Bool true)
    | None -> false
  in
  if not long_form then blocks
  else
    List.map
      (fun b ->
        match mget_uuid b "block/uuid" with
        | Some _ when mget_int b "block/level" = Some 1
                      && mget b "logseq.property/long-form?" = None ->
            Block_map.put b "logseq.property/long-form?" (Bool true)
        | _ -> b)
      blocks

let resolve_insert_list_types db blocks =
  let attr = "logseq.property/order-list-type" in
  let labels = List.filter_map (fun b -> match mget b attr with
    | Some (String label) -> Some label | _ -> None) blocks |> List.sort_uniq String.compare in
  if labels = [] then [], blocks
  else
    let property = Option.get (entity db (Ident attr)) in
    let property_map = Block_map.of_entity property in
    let existing = Hashtbl.create (List.length labels) in
    Seq.iter (fun (d : datom) ->
      match Ldb.ent_of_id db d.e with
      | Some value ->
          (match Db_property.property_value_content value with
           | Some (String label) when List.mem label labels ->
               Hashtbl.replace existing label (Ref value.id)
           | _ -> ())
      | None -> ())
      (datoms db Avet ~a:"logseq.property/created-from-property" ~v:(Ref property.id) ());
    let tx = List.filter_map (fun label ->
      if Hashtbl.mem existing label then None
      else
        let uuid = Common_uuid.new_block_id () in
        let value = Db_property_build.build_property_value_block ~block_uuid:uuid property_map property_map (String label) in
        Hashtbl.add existing label (Ref_to (Lookup_ref ("block/uuid", Uuid uuid)));
        Some (Entity (Block_map.to_tx_entity db value))) labels in
    tx, List.map (fun b -> match mget b attr with
      | Some (String label) -> Block_map.put b attr (Hashtbl.find existing label)
      | _ -> b) blocks

let get_block_orders (blocks : Block_map.t list) (target_block : entity)
    (sibling : bool) (keep_block_order : bool) : string list =
  let target_order = Ldb.string_value target_block "block/order" in
  let start_order = if sibling then target_order else None in
  let end_order =
    if sibling then
      match Ldb.get_right_sibling target_block with
      | Some r -> Ldb.string_value r "block/order"
      | None -> None
    else
      match Ldb.get_down target_block with
      | Some c -> Ldb.string_value c "block/order"
      | None -> None
  in
  let top_level b =
    match mget b "block/level" with
    | Some (Int64 n) -> n = 1L
    | _ -> false
  in
  let at_target order =
    (match start_order with
     | None -> true
     | Some s -> String.compare order s > 0)
    &&
    match end_order with
    | None -> true
    | Some e -> String.compare order e < 0
  in
  if keep_block_order
     && List.for_all (fun b -> mget_str b "block/order" <> None) blocks
  then begin
    let top_level_blocks = List.filter top_level blocks in
    if
      List.for_all
        (fun b ->
           match mget_str b "block/order" with
           | Some o -> at_target o
           | None -> false)
        top_level_blocks
    then List.filter_map (fun b -> mget_str b "block/order") blocks
    else
      (* The kept orders of the top-level blocks no longer fall next to the
         target, e.g. undo restoring deleted blocks after a sibling moved
         away and back got a new order: order them at the target and keep
         the orders of their children. *)
      let top_level_orders =
        Db_order.gen_n_keys (List.length top_level_blocks) start_order
          end_order
      in
      fst
        (List.fold_left
           (fun (orders, top_level_orders) b ->
              if top_level b then
                match top_level_orders with
                | o :: rest -> (o :: orders, rest)
                | [] -> (orders, top_level_orders)
              else
                ( (match mget_str b "block/order" with
                   | Some o -> o :: orders
                   | None -> orders)
                , top_level_orders ))
           ([], top_level_orders) blocks
        |> fun (orders, rest) -> (List.rev orders, rest))
  end
  else Db_order.gen_n_keys (List.length blocks) start_order end_order

(* update-property-ref-when-paste — [:block/uuid u] values get reminted *)
let update_property_ref_when_paste (block : Block_map.t)
    (uuids : (string * string) list) : Block_map.t =
  let is_id_lookup v =
    match v with
    | Vector [ Keyword "block/uuid"; _ ] -> true
    | List [ Keyword "block/uuid"; _ ] -> true
    | _ -> false
  in
  let resolve_id v =
    match v with
    | Vector [ Keyword "block/uuid"; Uuid u ] ->
        Vector
          [ Keyword "block/uuid"
          ; Uuid (match List.assoc_opt u uuids with Some u' -> u' | None -> u) ]
    | List [ Keyword "block/uuid"; Uuid u ] ->
        List
          [ Keyword "block/uuid"
          ; Uuid (match List.assoc_opt u uuids with Some u' -> u' | None -> u) ]
    | _ -> v
  in
  List.map
    (fun (k, v) ->
      let v' =
        if is_id_lookup v then resolve_id v
        else
          match v with
          | Vector vs | List vs | Set vs ->
              if List.for_all is_id_lookup vs && vs <> [] then
                Vector (List.map resolve_id vs)
              else v
          | _ -> v
      in
      (k, v'))
    block

let get_target_block_page (target_block : entity) (sibling : bool) : entity_id option =
  match Ldb.ref_ent target_block "block/page" with
  | Some p -> Some p.id
  | None -> (
      match
        if sibling then
          match Ldb.ref_ent target_block "block/parent" with
          | Some p when Ldb.is_page p -> Some p.id
          | _ -> None
        else None
      with
      | Some _ as p -> p
      (* cljs: (:db/id target-block) unconditional fallback *)
      | None -> Some target_block.id)

type insert_opts =
  { sibling : bool
  ; bottom : bool
  ; top : bool
  ; indent : bool
  ; up : bool
  ; keep_uuid : bool
  ; keep_block_order : bool
  ; inherit_list_type : bool
  ; outliner_op : string option
  ; outliner_real_op : string option
  ; replace_empty_target : bool
  ; replace_empty_target_specified : bool
  ; update_timestamps : bool
  ; insert_template : bool
  ; created_from_property : value option }

let default_insert_opts =
  { sibling = false
  ; bottom = false
  ; top = false
  ; indent = false
  ; up = false
  ; keep_uuid = false
  ; keep_block_order = false
  ; inherit_list_type = true
  ; outliner_op = None
  ; outliner_real_op = None
  ; replace_empty_target = false
  ; replace_empty_target_specified = false
  ; update_timestamps = true
  ; insert_template = false
  ; created_from_property = None }

(* get-id — map -> :db/id; vector -> second; scalar -> itself *)
let get_id (v : value) : value =
  match v with
  | Map _ -> (
      match map_key_of v "db/id" with Some x -> x | None -> v)
  | Vector [ _; x ] -> x
  | List [ _; x ] -> x
  | _ -> v

let compute_block_parent (_block : Block_map.t) (parent : value option)
    (target_block : entity) (top_level : bool) (sibling : bool)
    (get_new_id : value -> value option) (outliner_op : string option)
    (replace_empty_target : bool) (idx : int) : value option =
  (* Insertion anchors are live targets, not copied nodes. A copied tree can
     contain the target itself; raw entity ids would be rewritten to the
     clone later in the transaction and make the clone its own parent. *)
  let live_parent_ref (e : entity) =
    match Ldb.uuid_value e "block/uuid" with
    | Some uuid -> Ref_to (Lookup_ref ("block/uuid", Uuid uuid))
    | None -> invalid_arg "insert-blocks target parent has no UUID"
  in
  if
    (outliner_op = Some "paste" || outliner_op = Some "insert-blocks")
    && replace_empty_target
    && str_blank (Ldb.string_value target_block "block/title")
    && idx = 0
  then
    (match Ldb.ref_ent target_block "block/parent" with
     | Some p -> Some (live_parent_ref p)
     | None -> None)
  else if top_level then
    if sibling then
      match Ldb.ref_ent target_block "block/parent" with
      | Some p -> Some (live_parent_ref p)
      | None -> None
    else Some (live_parent_ref target_block)
  else
    match parent with
    | Some p -> get_new_id p
    | None -> None

(* Map value <-> Block_map.t (Keyword/String keys only) *)
let block_map_of_map_value (v : value) : Block_map.t option =
  match v with
  | Map kvs ->
      Some
        (List.filter_map
           (fun (k, v') ->
             match k with
             | Keyword a -> Some (a, v')
             | String a -> Some (a, v')
             | _ -> None)
           kvs)
  | _ -> None

let map_value_of_block_map (m : Block_map.t) : value =
  Map (List.map (fun (a, v) -> (Keyword a, v)) m)

(* Map value -> Block_map.t list for :block/children-ish vectors *)
let block_maps_of_children_value (v : value option) : Block_map.t list =
  match v with
  | Some (List vs) | Some (Vector vs) ->
      List.filter_map block_map_of_map_value vs
  | _ -> []

let tree_vec_flatten ?(children_key = "children") (tree_vec : Block_map.t list)
    : Block_map.t list =
  let rec assoc_level_aux (level : int) (nodes : Block_map.t list) : Block_map.t list =
    List.map
      (fun b ->
        let children =
          block_maps_of_children_value (Block_map.attr_value b children_key)
        in
        let children' = assoc_level_aux (level + 1) children in
        let b = Block_map.put b "block/level" (Int64 (Int64.of_int level)) in
        match children' with
        | [] -> b
        | _ ->
            Block_map.put b children_key
              (List (List.map map_value_of_block_map children')))
      nodes
  in
  let rec flatten (b : Block_map.t) : Block_map.t list =
    let children =
      block_maps_of_children_value (Block_map.attr_value b children_key)
    in
    Block_map.dissoc b [ "block/children"; children_key ]
    :: List.concat_map flatten children
  in
  tree_vec
  |> assoc_level_aux 1
  |> List.concat_map flatten

(* uuid-for-insert *)
let uuid_for_insert (db : db) (keep_uuid : bool) (outliner_op : string option)
    (block_uuid : string option) : string =
  match keep_uuid, block_uuid with
  | true, Some u -> (
      let existing = entity db (Lookup_ref ("block/uuid", Uuid u)) in
      match existing, outliner_op with
      | Some e, Some "paste" when not (Ldb.recycled e) ->
          Common_uuid.new_block_id ()
      | _ -> u)
  | _ -> Common_uuid.new_block_id ()

(* get-target-block *)
let get_target_block (db : db) (blocks : Block_map.t list)
    (target_block : entity) (opts : insert_opts) : (entity * bool) option =
  (* cljs (d/entity db (:db/id target-block)) / [:block/uuid ...] —
     re-resolve the target on the current db; the caller's entity may
     be bound to an older db snapshot (stale attr reads). *)
  let target_block =
    match Ldb.ent_of_id db target_block.id with
    | Some e -> e
    | None -> target_block
  in
  let linked = Ldb.ref_ent target_block "block/link" in
  let library_ = Ldb.is_library target_block in
  let root_page_target =
    Ldb.is_page target_block && Ldb.ref_ent target_block "block/parent" = None
  in
  let sibling = opts.sibling && not root_page_target in
  let up_down = opts.outliner_op = Some "move-blocks-up-down" in
  if up_down then
    if sibling then Some (target_block, true)
    else
      let target = match linked with Some l -> l | None -> target_block in
      let first_parent =
        match blocks with
        | b :: _ -> (
            match mget b "block/parent" with
            | Some v -> Option.bind (id_of_value v) (Ldb.ent_of_id db)
            | None -> None)
        | [] -> None
      in
      let parent_parent =
        match first_parent with
        | Some p -> Ldb.ref_ent p "block/parent"
        | None -> None
      in
      if
        opts.up
        && (match first_parent with
            | Some p -> p.id <> target.id
            | None -> true)
        && (match parent_parent with
            | Some pp -> pp.id <> target.id
            | None -> true)
      then Some (get_last_child_or_self db target)
      else Some (target, false)
  else if
    opts.outliner_op = Some "indent-outdent-blocks"
    && ((not opts.indent) || (opts.indent && opts.sibling))
  then Some (target_block, opts.sibling)
  else if
    opts.outliner_op = Some "insert-blocks"
    || opts.outliner_op = Some "move-blocks"
  then begin
    if opts.top then Some (target_block, false)
    else if opts.bottom && not opts.replace_empty_target then
      (* cljs (:block/_parent block) — entity-plus filters property-created
         and closed-value children, so the last child is a content block,
         never a blank property-value block. *)
      match List.rev (Ldb.get_children target_block) with
      | last_child :: _ -> Some (last_child, true)
      | [] -> Some (target_block, false)
    else Some (target_block, (if library_ then false else sibling))
  end
  else
    match linked with
    | Some _ when opts.outliner_op = Some "paste" && sibling
                  && opts.outliner_real_op <> Some "insert-block-tree"
                  && opts.replace_empty_target_specified && not opts.replace_empty_target ->
        Some (target_block, true)
    | Some l -> Some (get_last_child_or_self db l)
    | None -> Some (target_block, sibling)

(* blocks-with-level — annotate :block/level from parent chains in the
   input order *)
let blocks_with_level (blocks : Block_map.t list) : Block_map.t list =
  match blocks with
  | [] -> []
  | first :: rest ->
      let root = Block_map.put first "block/level" (Int64 1L) in
      let id_to_level = Hashtbl.create 16 in
      let uuid_to_level = Hashtbl.create 16 in
      (match Option.bind (mget root "db/id") id_of_value with
       | Some id -> Hashtbl.replace id_to_level id 1
       | None -> ());
      (match mget_uuid root "block/uuid" with
       | Some u -> Hashtbl.replace uuid_to_level u 1
       | None -> ());
      let rec aux acc bs =
        match bs with
        | [] -> List.rev acc
        | b :: tl ->
            (* cljs (cond (map? parent) (get id->level (:db/id parent))
               (vector? parent) (get uuid->level (second parent))) — a map
               parent only ever uses :db/id; no uuid fallback. of_entity
               serializes ref parents as Ref_to/Ref values, which must resolve
               through the same tables. *)
            let parent_level =
              match mget b "block/parent" with
              | Some (Map _ as v) -> (
                  match id_of_value v with
                  | Some id -> Hashtbl.find_opt id_to_level id
                  | None -> None)
              | Some (Vector [ _; Uuid u ])
              | Some (List [ _; Uuid u ]) ->
                  Hashtbl.find_opt uuid_to_level u
              | Some (Ref id)
              | Some (Ref_to (Entity_id id)) ->
                  Hashtbl.find_opt id_to_level id
              | Some (Int64 id) -> (
                  match Datascript.Util.int64_to_int id with
                  | Some id -> Hashtbl.find_opt id_to_level id
                  | None -> None)
              | Some (Ref_to (Lookup_ref ("block/uuid", Uuid u))) ->
                  Hashtbl.find_opt uuid_to_level u
              | _ -> None
            in
            let level = match parent_level with Some l -> l + 1 | None -> 1 in
            let b' = Block_map.put b "block/level" (Int64 (Int64.of_int level)) in
            (match Option.bind (mget b' "db/id") id_of_value with
             | Some id -> Hashtbl.replace id_to_level id level
             | None -> ());
            (match mget_uuid b' "block/uuid" with
             | Some u -> Hashtbl.replace uuid_to_level u level
             | None -> ());
            aux (b' :: acc) tl
      in
      aux [ root ] rest

(* url-property-value? — created-from-property of :url type *)
let url_property_value (block : entity) : bool =
  match Ldb.ref_ent block "logseq.property/created-from-property" with
  | Some p -> Ldb.value p "logseq.property/type" = Some (Keyword "url")
  | None -> false

let default_value_block (block : entity) : bool =
  match Ldb.ref_ent block "block/parent" with
  | Some parent -> (
      match Ldb.ref_ent parent "logseq.property/default-value" with
      | Some d -> d.id = block.id
      | None -> false)
  | None -> false

let url_property_value_forbidden_target (target : entity) (sibling : bool) : bool =
  (url_property_value target
   &&
   ((not sibling)
    ||
    (match Ldb.ref_ent target "logseq.property/created-from-property" with
     | Some p -> Ldb.value p "db/cardinality" <> Some (Keyword "db.cardinality/many")
     | None -> true)))
  ||
  (sibling
   &&
   (match Ldb.ref_ent target "block/parent" with
    | Some p -> url_property_value p
    | None -> false))

let leaf_property_value_forbidden_target (target : entity) (sibling : bool)
    : bool =
  url_property_value_forbidden_target target sibling
  || default_value_block target
  || (sibling
      &&
      (match Ldb.ref_ent target "block/parent" with
       | Some p -> default_value_block p
       | None -> false))

let resolve_created_from_property (db : db) (v : value option) : entity option =
  match v with
  | Some v -> (
      match id_of_value v with
      | Some id -> Ldb.ent_of_id db id
      | None -> (
          match v with
          | Keyword k -> entity db (Ident k)
          | _ -> None))
  | None -> None

(* assign-temp-id *)
let assign_temp_id ~temp_id (blocks : Block_map.t list) (target_block : entity)
    ~replace_empty_target ~replace_with_asset : Block_map.t list =
  List.mapi
    (fun idx block ->
      let replacing = replace_empty_target && idx = 0 in
      let block =
        if replacing && not replace_with_asset then
          let block = Block_map.put block "db/id" (Ref target_block.id) in
          match Ldb.uuid_value target_block "block/uuid" with
          | Some u -> Block_map.put block "block/uuid" (Uuid u)
          | None -> block
        else
          let old_id =
            match mget block "block.temp/use-old-db-id?" with
            | Some (Bool true) -> mget_int block "db/id"
            | _ -> None
          in
          let db_id =
            match old_id with
            | Some id -> Int64 (Int64.of_int id)
            | None -> temp_id idx block
          in
          Block_map.put block "db/id" db_id
      in
      if replacing then
        match Ldb.string_value target_block "block/order" with
        | Some o -> Block_map.put block "block/order" (String o)
        | None -> block
      else block)
    blocks

(* entity-util/has-tag? on a block map's :block/tags values, then page?.
   cljs checks the map itself, so tags resolve for blocks not yet in db. *)
let value_is_tag_ident (db : db) (v : value) (ident : string) : bool =
  match v with
  | Keyword s | String s -> s = ident
  | Map _ -> (
      match map_key_of v "db/ident" with
      | Some (Keyword s) | Some (String s) -> s = ident
      | _ -> false)
  | Ref id -> (
      match Ldb.ent_of_id db id with
      | Some e -> Ldb.ident_of e = Some ident
      | None -> false)
  | Ref_to (Ident s) -> s = ident
  | Ref_to (Lookup_ref ("db/ident", Keyword s))
  | Ref_to (Lookup_ref ("db/ident", String s)) -> s = ident
  | Ref_to (Lookup_ref ("block/uuid", Uuid u)) -> (
      match entity db (Lookup_ref ("block/uuid", Uuid u)) with
      | Some e -> Ldb.ident_of e = Some ident
      | None -> false)
  | _ -> false

let block_map_is_page (db : db) (m : Block_map.t) : bool =
  let tags =
    match mget m "block/tags" with
    | Some (Vector vs) | Some (List vs) | Some (Set vs) -> vs
    | Some v -> [ v ]
    | None -> []
  in
  List.exists
    (fun ident ->
      List.exists (fun t -> value_is_tag_ident db t ident) tags)
    [ "logseq.class/Page"; "logseq.class/Journal"; "logseq.class/Tag"
    ; "logseq.class/Property" ]

type library_paste =
  { pages_by_name : (string, string) Hashtbl.t
  ; next_suffix : (string, int) Hashtbl.t }

let reserve_pasted_page db paste uuid title block =
  let base = Ldb.page_name_sanity_lc title in
  let rec choose n =
    let candidate = if n = 1 then title else Printf.sprintf "%s (%d)" title n in
    let name = Ldb.page_name_sanity_lc candidate in
    if Hashtbl.mem paste.pages_by_name name || Option.is_some (Ldb.get_page db (String name))
    then choose (n + 1)
    else begin
      Hashtbl.replace paste.next_suffix base (n + 1);
      Hashtbl.add paste.pages_by_name name uuid;
      let block = Block_map.put block "block/name" (String name) in
      Block_map.put block "block/title" (String candidate)
    end
  in
  choose (Option.value (Hashtbl.find_opt paste.next_suffix base) ~default:1)

(* The Markdown extractor emits page roots and their notes in preorder.
   Reserve names before resolving references so forward links and notes
   under a reused blank page use the destination UUID. *)
let prepare_library_paste db uuid_tbl blocks =
  let paste = { pages_by_name = Hashtbl.create 8; next_suffix = Hashtbl.create 8 } in
  let _, blocks = List.fold_left_map (fun owner block ->
    match mget_int block "block/level" with
    | Some 1 ->
        let uuid, title =
          match mget_uuid block "block/uuid", mget_str block "block/title" with
          | Some id, Some title -> Hashtbl.find uuid_tbl id, title
          | _ -> invalid_arg "Missing Library page UUID or title"
        in
        let block = Block_map.dissoc block ["block/page"] in
        Some uuid, reserve_pasted_page db paste uuid title block
    | _ ->
        match owner with
        | Some uuid ->
            let page = Ref_to (Lookup_ref ("block/uuid", Uuid uuid)) in
            owner, Block_map.put block "block/page" page
        | None -> invalid_arg "Missing Library page for pasted note") None blocks
  in
  blocks, Some paste

(* cljs build-insert-block-tx — :block/name is not unique, so pasting a
   copied page entity would create a duplicate page; link to the
   existing page instead. *)
let build_insert_block_tx (db : db) (block : Block_map.t)
    (result : Block_map.t) (uuid' : string) (parent : value)
    (order : string) (target_page : entity_id option)
    (outliner_op : string option) : Block_map.t =
  let page_ =
    block_map_is_page db block || Option.is_some (mget block "block/name")
  in
  let existing_page =
    match outliner_op, mget block "block/name" with
    | Some "paste", Some (String name) -> Ldb.get_page db (String name)
    | _ -> None
  in
  match existing_page with
  | Some ep ->
      List.filter_map
        (fun x -> x)
        [ Some ("block/uuid", Uuid uuid')
        ; Some ("block/parent", parent)
        ; Some ("block/order", String order)
        ; (match target_page with
           | Some tp -> Some ("block/page", Ref_to (Entity_id tp))
           | None -> Some ("block/page", Nil))
        ; Some ("block/title", String "")
        ; Some ("block/created-at", (match mget block "block/created-at" with
           | Some v -> v | None -> Nil))
        ; Some ("block/updated-at", (match mget block "block/updated-at" with
           | Some v -> v | None -> Nil))
        (* cljs (:db/id existing-page) is a raw eid that the prewalk
           remap skips; an Entity_id would land in id_to_new_uuid and
           remap to the pasted node, so link via the live uuid instead *)
        ; (match Ldb.value ep "block/uuid" with
           | Some (Uuid u) ->
               Some ("block/link", Ref_to (Lookup_ref ("block/uuid", Uuid u)))
           | _ -> Some ("block/link", Ref_to (Entity_id ep.id))) ]
  | None ->
      if page_ then Block_map.dissoc result [ "block/page" ]
      else
        (match target_page with
         | Some tp -> Block_map.put result "block/page" (Ref tp)
         | None -> result)

(* insert-blocks-aux — uuids/id maps + per-block tx entries *)
let insert_blocks_aux (db : db) (blocks : Block_map.t list)
    (target_block : entity) (opts : insert_opts) ~replace_with_asset :
    Block_map.t list * tx_op list list * (entity_id * string) list
    * (string * string) list =
  let block_uuids =
    List.map (fun b -> mget_uuid b "block/uuid") blocks
  in
  let uuids =
    List.map
      (fun u ->
        match u with
        | Some u -> uuid_for_insert db opts.keep_uuid opts.outliner_op (Some u)
        | None -> Common_uuid.new_block_id ())
      block_uuids
  in
  let uuid_map = List.combine (List.map (Option.value ~default:"") block_uuids) uuids in
  let uuid_map =
    if opts.replace_empty_target && not replace_with_asset then
      match block_uuids, Ldb.uuid_value target_block "block/uuid" with
      | Some u :: _, Some tu ->
          List.filter (fun (k, _) -> k <> u) uuid_map @ [ (u, tu) ]
      | _ -> uuid_map
    else uuid_map
  in
  (* lookup tables over uuid_map / id_to_new_uuid — assoc scans inside the
     per-block loop would be O(blocks^2) on large pastes *)
  let uuid_tbl = Hashtbl.create (List.length uuid_map) in
  List.iter
    (fun (k, v) ->
       if not (Hashtbl.mem uuid_tbl k) then Hashtbl.replace uuid_tbl k v)
    uuid_map;
  (* cljs id->new-uuid maps db/id -> (get uuids block-uuid), i.e. the
     post-replace-empty-target uuid map *)
  let id_to_new_uuid =
    List.filter_map
      (fun (b, bu) ->
        match mget b "db/id" |> Option.map id_of_value |> Option.join with
        | Some id -> (
            match Hashtbl.find_opt uuid_tbl (Option.value ~default:"" bu) with
            | Some uu -> Some (id, uu)
            | None -> None)
        | None -> None)
      (List.combine blocks block_uuids)
  in
  let id_tbl = Hashtbl.create (List.length id_to_new_uuid) in
  List.iter
    (fun (k, v) ->
       if not (Hashtbl.mem id_tbl k) then Hashtbl.replace id_tbl k v)
    id_to_new_uuid;
  let get_new_id (lookup : value) : value option =
    match lookup with
    | Map _ -> (
        match id_of_value lookup with
        | Some id -> (
            match Hashtbl.find_opt id_tbl id with
            | Some u -> Some (Ref_to (Lookup_ref ("block/uuid", Uuid u)))
            | None -> None)
        | None -> (
            match uuid_of_value lookup with
            | Some u -> (
                match Hashtbl.find_opt uuid_tbl u with
                | Some uu -> Some (Ref_to (Lookup_ref ("block/uuid", Uuid uu)))
                | None -> None)
            | None -> None))
    | Vector [ Keyword "block/uuid"; Uuid u ]
    | List [ Keyword "block/uuid"; Uuid u ] -> (
        match Hashtbl.find_opt uuid_tbl u with
        | Some uu -> Some (Ref_to (Lookup_ref ("block/uuid", Uuid uu)))
        | None -> None)
    (* cljs: entity -> id->new-uuid remap (nil when outside the inserted set);
       integer -> passthrough *)
    | Ref id | Ref_to (Entity_id id) -> (
        match Hashtbl.find_opt id_tbl id with
        | Some u -> Some (Ref_to (Lookup_ref ("block/uuid", Uuid u)))
        | None -> None)
    | Int64 id -> Some (Int64 id)
    | _ ->
        failwith
          (Printf.sprintf "[insert-blocks] illegal lookup")
  in
  let orders = get_block_orders blocks target_block opts.sibling opts.keep_block_order in
  let target_page = get_target_block_page target_block opts.sibling in
  let block_ids =
    List.filter_map (fun b -> mget_uuid b "block/uuid") blocks
  in
  let block_ids_tbl = Hashtbl.create (List.length block_ids) in
  List.iter (fun u -> Hashtbl.replace block_ids_tbl u ()) block_ids;
  let uuids_arr = Array.of_list uuids in
  let orders_arr = Array.of_list orders in
  (* the db before any of this insert's page_txs — refs resolving to pages
     minted earlier in the loop must not pin their ephemeral :db/id *)
  let base_db = Some db in
  let blocks, library_paste =
    match opts.outliner_op, opts.outliner_real_op, blocks with
    | Some "paste", Some "paste-text", first :: _ when Block_map.mem first "block/name" ->
        prepare_library_paste db uuid_tbl blocks
    | _ -> blocks, None
  in
  let pasted_pages = Option.map (fun paste -> paste.pages_by_name) library_paste in
  let rec loop (db : db) (idx : int) (bs : Block_map.t list) acc =
    match bs with
    | [] -> List.rev acc
    | block :: rest ->
        (* cljs (get uuids (:block/uuid block)) — the uuids zipmap has an
           entry for every block, so a block with a missing/nil :block/uuid
           still gets the uuid minted for the nil key, not a passthrough *)
        let uuid' =
          match mget_uuid block "block/uuid" with
          | Some u -> Hashtbl.find_opt uuid_tbl u
          | None -> (if idx < Array.length uuids_arr then Some uuids_arr.(idx) else None)
        in
        (match uuid' with
         | Some uuid' ->
             let block, page_txs =
               resolve_page_refs db ?base_db ?pasted_pages ~pending_uuids:uuids
                 (remove_disallowed_inline_classes db block)
             in
             let top_level =
               mget_int block "block/level" = Some 1
             in
             let parent =
               compute_block_parent block (mget block "block/parent")
                 target_block top_level opts.sibling get_new_id
                 opts.outliner_op opts.replace_empty_target idx
             in
             let order =
               if idx < Array.length orders_arr then Some orders_arr.(idx)
               else None
             in
             (match parent, order with
              | Some _, Some _ -> ()
              | _ -> failwith "Parent or order is nil");
             let template_ref_uuids =
               if opts.insert_template then
                 match mget_int block "db/id" with
                 | Some id -> (
                     match Ldb.ent_of_id db id with
                     | Some e ->
                         let ref_uuids =
                           Ldb.ref_ents e "block/refs"
                           |> List.filter_map (fun r -> Ldb.uuid_value r "block/uuid")
                         in
                         List.filter
                           (fun u ->
                             Hashtbl.mem block_ids_tbl u
                             && Some u <> mget_uuid block "block/uuid")
                           ref_uuids
                     | None -> [])
                 | None -> []
               else []
             in
             let m =
               List.filter_map
                 (fun x -> x)
                 [ Some ("db/id", (match mget block "db/id" with Some v -> v | None -> Nil))
                 ; Some ("block/uuid", Uuid uuid')
                 ; (match parent with
                    | Some p -> Some ("block/parent", p)
                    | None -> None)
                 ; (match order with
                    | Some o -> Some ("block/order", String o)
                    | None -> None) ]
             in
             let result =
               let merged =
                 (* cljs: de/entity? -> assoc level only; plain map (incl. maps
                    carrying a :db/id key, e.g. clipboard blocks) -> merge.
                    of_entity marks entity blocks with (db/id, Ref _). *)
                 match mget block "db/id" with
                 | Some (Ref id) when Ldb.ent_of_id db id <> None ->
                     m @ [ ("block/level", (match mget block "block/level" with Some v -> v | None -> Nil)) ]
                 | _ -> Block_map.merge block m
               in
               match template_ref_uuids with
               | [] -> merged
               | _ ->
                   List.map
                     (fun (k, v) ->
                       if k = "block/title" then
                         match v with
                         | String t ->
                             let t' =
                               List.fold_left
                                 (fun (t : string) id ->
                                   match
                                     List.assoc_opt id uuid_map
                                   with
                                   | Some nu ->
                                       Db_content.replace_all t
                                         ~pattern:(Page_ref.to_page_ref id)
                                         ~replacement:(Page_ref.to_page_ref nu)
                                   | None -> t)
                                 t template_ref_uuids
                             in
                             (k, String t')
                         | _ -> (k, v)
                       else (k, v))
                     merged
             in
             let result =
               match mget result "block.temp/use-old-db-id?" with
               | Some (Bool true) -> result
               | _ -> Block_map.dissoc result [ "db/id" ]
             in
             let result =
               match library_paste with
               | Some paste when top_level ->
                   (* Distinct temporary references in two titles can resolve
                      to the same page. Recheck uniqueness after the rewrite. *)
                   (match mget_str block "block/title", mget_str block "block/name" with
                    | Some title, Some name when Ldb.page_name_sanity_lc title <> name ->
                        Hashtbl.remove paste.pages_by_name name;
                        reserve_pasted_page db paste uuid' title result
                    | _ -> result)
               | Some _ -> result
               | None ->
                   build_insert_block_tx db block result uuid'
                     (match parent with Some p -> p | None -> Nil)
                     (match order with Some o -> o | None -> "")
                     target_page opts.outliner_op
             in
             let db' =
               if page_txs <> [] then
                 match Datascript.db_with page_txs db with
                 | d -> d
               else db
             in
             loop db' (idx + 1) rest
               ((update_property_ref_when_paste result uuid_map, page_txs) :: acc)
         | None -> loop db (idx + 1) rest ((block, []) :: acc))
  in
  let entries = loop db 0 blocks [] in
  ( List.map fst entries
  , List.map snd entries
  , id_to_new_uuid
  , uuid_map )

(* Rewrite entity references in the full transaction. Block_map has already
   converted numeric IDs on ref attributes into typed references. *)
let rec rewrite_value (id_to_new_uuid : (entity_id * string) list) (v : value)
    : value =
  match v with
  | Ref id -> (
      match List.assoc_opt id id_to_new_uuid with
      | Some u -> Ref_to (Lookup_ref ("block/uuid", Uuid u))
      | None -> v)
  | Ref_to _ -> v
  | Map kvs ->
      Map
        (List.filter_map
           (fun (k, x) ->
             match k with
             | Keyword "block/level" | String "block/level" -> None
             | _ -> Some (k, rewrite_value id_to_new_uuid x))
           kvs)
  | Vector vs -> Vector (List.map (rewrite_value id_to_new_uuid) vs)
  | List vs -> List (List.map (rewrite_value id_to_new_uuid) vs)
  | Set vs -> Set (List.map (rewrite_value id_to_new_uuid) vs)
  | _ -> v

let rec rewrite_tx_value (id_to_new_uuid : (entity_id * string) list)
    (tv : tx_value) : tx_value =
  match tv with
  | One_value v -> One_value (rewrite_value id_to_new_uuid v)
  | Many_values vs ->
      Many_values (List.map (rewrite_value id_to_new_uuid) vs)
  (* cljs walk/prewalk: (de/entity? f) -> id->new-uuid remap; entity
     values inside tx are remapped too (e.g. user.property/* refs to
     inserted value blocks). Misses keep the raw eid like cljs
     (:db/id f). *)
  | One_entity t -> (
      match t.db_id with
      | Some (Entity_id id) -> (
          match List.assoc_opt id id_to_new_uuid with
          | Some u ->
              One_value (Ref_to (Lookup_ref ("block/uuid", Uuid u)))
          | None -> One_entity t)
      | _ -> One_entity t)
  (* (map? f) keeps the nested entity map — only :block/level is dropped,
     so refs written as {:block/uuid u, ...attrs} still upsert at apply
     time instead of collapsing to a stale eid *)
  | Many_entities ts ->
      Many_entities (List.map (rewrite_tx_entity id_to_new_uuid) ts)

and rewrite_tx_entity (id_to_new_uuid : (entity_id * string) list)
    (t : tx_entity) : tx_entity =
  let db_id =
    match t.db_id with
    | Some (Entity_id id) -> (
        match List.assoc_opt id id_to_new_uuid with
        | Some u -> Some (Lookup_ref ("block/uuid", Uuid u))
        | None -> t.db_id)
    | _ -> t.db_id
  in
  { db_id
  ; attrs =
      List.filter_map
        (fun (a, tv) ->
          if a = "block/level" then None
          else Some (a, rewrite_tx_value id_to_new_uuid tv))
        t.attrs }

let rewrite_tx_op (id_to_new_uuid : (entity_id * string) list) (op : tx_op)
    : tx_op =
  match op with
  | Entity te ->
      Entity
        { te with
          attrs =
            List.filter_map
              (fun (a, tv) ->
                if a = "block/level" then None
                else Some (a, rewrite_tx_value id_to_new_uuid tv))
              te.attrs }
  | Add (r, a, v) -> Add (r, a, rewrite_value id_to_new_uuid v)
  | _ -> op

exception Invalid_outliner_data
exception Not_allowed_move_block_page

(* cljs insert-history-blocks — rebuild the insert-blocks history
   entry: entity values inside each block are replaced by their new
   :block/uuid (or raw eid like cljs (:db/id v)), then refs written as
   {:block/uuid ...} maps gain the page attrs the same tx created.
   page-txs enter as tx_ops — only Entity ops are the cljs "tx maps"
   the (map? tx) guard keeps; dissoc :db/id drops the entity id. *)
let insert_history_blocks (db : db) (blocks : Block_map.t list)
    (page_txs : tx_op list list)
    (id_to_new_uuid : (entity_id * string) list)
    (uuid_map : (string * string) list) : Block_map.t list =
  let value_of_tx_value (tv : tx_value) : value =
    match tv with
    | One_value v -> v
    | Many_values vs -> Set vs
    | One_entity { db_id = Some r; _ } -> Ref_to r
    | One_entity { db_id = None; _ } -> Nil
    | Many_entities tes ->
        Set
          (List.filter_map
             (fun (t : tx_entity) -> Option.map (fun r -> Ref_to r) t.db_id)
             tes)
  in
  let pages =
    List.fold_left
      (fun pages group ->
        List.fold_left
          (fun pages op ->
            match op with
            | Entity te -> (
                match
                  List.find_map
                    (fun (a, tv) ->
                      match a, tv with
                      | "block/uuid", One_value (Uuid u) -> Some u
                      | _ -> None)
                    te.attrs
                with
                | Some u ->
                    let m =
                      List.map
                        (fun (a, tv) -> (a, value_of_tx_value tv))
                        (List.filter (fun (a, _) -> a <> "db/id") te.attrs)
                    in
                    let merged =
                      match List.assoc_opt u pages with
                      | Some existing -> Block_map.merge existing m
                      | None -> m
                    in
                    (u, merged) :: List.remove_assoc u pages
                | None -> pages)
            | _ -> pages)
          pages group)
      [] page_txs
  in
  (* cljs walk/prewalk (de/entity? ...) — entity values become
     [:block/uuid (id->new-uuid (:db/id v))]; the input's wire-decoded
     maps carry raw eids for the same ref-attr values, so Ints under a
     ref attr are remapped the same way *)
  let rec prewalk ~(a : attr) (v : value) : value =
    match v with
    | Ref id | Ref_to (Entity_id id) -> (
        match List.assoc_opt id id_to_new_uuid with
        | Some u -> Ref_to (Lookup_ref ("block/uuid", Uuid u))
        | None -> Int64 (Int64.of_int id))
    | Int64 id when Ldb.ref_attr db a -> (
        match Option.bind (Datascript.Util.int64_to_int id)
                (fun id -> List.assoc_opt id id_to_new_uuid) with
        | Some u -> Ref_to (Lookup_ref ("block/uuid", Uuid u))
        | None -> v)
    | Int64 _ -> v
    (* Block links are explicit references to the source, including links
       generated when an asset is copied. Replay must keep that source. *)
    | Ref_to (Lookup_ref ("block/uuid", _))
    | Vector [ Keyword "block/uuid"; _ ]
    | List [ Keyword "block/uuid"; _ ] when a = "block/link" -> v
    (* serialized refs arrive as [:block/uuid u] lookup values pointing at
       the source entity — map to the inserted copy's uuid like cljs
       (de/entity? -> id->new-uuid) does for entity values *)
    | Ref_to (Lookup_ref ("block/uuid", Uuid u))
    | Vector [ Keyword "block/uuid"; Uuid u ]
    | List [ Keyword "block/uuid"; Uuid u ] -> (
        match List.assoc_opt u uuid_map with
        | Some uu -> Ref_to (Lookup_ref ("block/uuid", Uuid uu))
        | None -> v)
    | Map kvs ->
        Map
          (List.map
             (fun (k, x) ->
               ( prewalk ~a:"" k
               , prewalk
                   ~a:
                     (match k with
                      | Keyword a' | String a' -> a'
                      | _ -> "")
                   x ))
             kvs)
    | Vector vs -> Vector (List.map (prewalk ~a) vs)
    | List vs -> List (List.map (prewalk ~a) vs)
    | Set vs -> Set (List.map (prewalk ~a) vs)
    | Tuple vs -> Tuple (List.map (Option.map (prewalk ~a)) vs)
    | v -> v
  in
  (* cljs (:block/uuid ref) only reads maps — lookup-ref vectors and
     eids answer nil, so only Map values merge the page attrs *)
  let update_ref (r : value) : value =
    match r with
    | Map kvs -> (
        match
          List.find_map
            (fun (k, v) ->
              match k, v with
              | Keyword "block/uuid", Uuid u | String "block/uuid", Uuid u
              | Keyword "block/uuid", String u | String "block/uuid", String u ->
                  Some u
              | _ -> None)
            kvs
        with
        | Some u -> (
            match List.assoc_opt u pages with
            | Some page ->
                let ref_bm =
                  List.filter_map
                    (fun (k, v) ->
                      match k with
                      | Keyword a | String a -> Some (a, v)
                      | _ -> None)
                    kvs
                in
                Map
                  (List.map
                     (fun (a, v) -> (Keyword a, v))
                     (Block_map.merge page ref_bm))
            | None -> r)
        | None -> r)
    | _ -> r
  in
  let blocks =
    List.map
      (fun b -> List.map (fun (a, v) -> (a, prewalk ~a v)) b)
      blocks
  in
  List.map
    (fun b ->
      match mget b "block/refs" with
      | Some (List vs) | Some (Vector vs) | Some (Set vs) when vs <> [] ->
          Block_map.put b "block/refs" (Vector (List.map update_ref vs))
      | _ -> b)
    blocks

(* cljs the insert-opts map recorded in the history op entry *)
let insert_opts_value (opts : insert_opts) : value =
  Map
    [ Keyword "sibling?", Bool opts.sibling
    ; Keyword "replace-empty-target?", Bool opts.replace_empty_target
    ; Keyword "keep-uuid?", Bool true
    ; Keyword "keep-block-order?", Bool opts.keep_block_order
    ; Keyword "ordered-list?", Bool false
    ; ( Keyword "outliner-op"
      , match opts.outliner_op with Some o -> Keyword o | None -> Nil )
    ; Keyword "insert-template?", Bool opts.insert_template ]

let asset_block_map block =
  match mget block "logseq.property.asset/type" with
  | None | Some Nil -> false
  | Some _ -> true

let asset_replaceable_placeholder db (target : entity) =
  Ldb.unreferenced_placeholder db target

let empty_library_page db (page : entity) =
  Ldb.string_value page "block/name" = Some ""
  && (match Ldb.string_value page "block/title" with
      | None -> true
      | Some title -> Unicode.trim title = "")
  && Ldb.internal_page page
  && List.length (Ldb.values page "block/tags") = 1
  && Entity_view.page_in_library db (Entity_view.of_entity page)
  && Ldb.unreferenced_placeholder db page
       ~extra_attrs:[ "block/name"; "block/tags"; "block/refs" ]

let lookup_block_uuid = function
  | Ref_to (Lookup_ref ("block/uuid", Uuid uuid)) -> Some uuid
  | value -> uuid_of_value value

let block_link_uuid block = Option.bind (mget block "block/link") lookup_block_uuid

let filter_copied_asset_rows blocks should_skip =
  let removed_parents = Hashtbl.create 8 in
  let parent_key value =
    match id_of_value value with
    | Some id -> Some (Ref id)
    | None -> Option.map (fun uuid -> Uuid uuid) (lookup_block_uuid value)
  in
  (* The packet is in preorder, so a skipped row's surviving parent is
     already known when we reach its children. *)
  List.filter_map (fun block ->
      let parent = mget block "block/parent" in
      let replacement = Option.bind (Option.bind parent parent_key)
          (Hashtbl.find_opt removed_parents) in
      (* A property value belongs to its owner, so it cannot be moved to
         the surviving ancestor as part of the owner's outline. *)
      let orphaned_value =
        Option.is_some replacement
        && Block_map.mem block "logseq.property/created-from-property"
      in
      if orphaned_value || should_skip block then begin
        let parent = Option.value replacement ~default:parent in
        Option.iter (fun id -> Hashtbl.replace removed_parents (Ref id) parent)
          (Option.bind (mget block "db/id") id_of_value);
        Option.iter (fun uuid -> Hashtbl.replace removed_parents (Uuid uuid) parent)
          (mget_uuid block "block/uuid");
        None
      end else
        Some (match replacement with
            | None -> block
            | Some None -> Block_map.remove_attr block "block/parent"
            | Some (Some parent) -> Block_map.put block "block/parent" parent))
    blocks

let prepare_pasted_assets db ~keep_uuid blocks =
  let assets = Hashtbl.create 8 in
  let unavailable = Hashtbl.create 8 in
  List.iter (fun block ->
      if asset_block_map block then
        Option.iter (fun uuid ->
            match entity db (Lookup_ref ("block/uuid", Uuid uuid)) with
            | Some asset when Ldb.asset asset && not (Ldb.recycled asset) ->
                Hashtbl.replace assets uuid asset.id
            | None when keep_uuid -> ()
            | _ -> Hashtbl.replace unavailable uuid ())
          (mget_uuid block "block/uuid"))
    blocks;
  let blocks =
    filter_copied_asset_rows blocks (fun block ->
        if asset_block_map block then
          Option.fold ~none:true ~some:(Hashtbl.mem unavailable)
            (mget_uuid block "block/uuid")
        else
          (* An existing embed may still refer to a filtered asset in the packet. *)
          Option.exists (Hashtbl.mem unavailable) (block_link_uuid block))
  in
  blocks, (if Hashtbl.length assets = 0 then None else Some assets)

let link_copied_assets db blocks (target : entity) ~sibling assets =
  let ancestors = Hashtbl.create 8 in
  if not sibling then Hashtbl.add ancestors target.id ();
  Option.iter (fun uuid ->
      Ldb.get_block_parents db uuid
      |> List.iter (fun (parent : entity) -> Hashtbl.add ancestors parent.id ()))
    (Ldb.uuid_value target "block/uuid");
  let rec loop acc embedded_level = function
    | [] -> List.rev acc
    | block :: rest ->
        let level = Option.get (mget_int block "block/level") in
        if Option.fold ~none:false ~some:(fun parent -> level > parent) embedded_level
        then loop acc embedded_level rest
        else
          let live_asset =
            if asset_block_map block then
              Option.bind (mget_uuid block "block/uuid") (fun uuid ->
                  Option.map (fun id -> uuid, id) (Hashtbl.find_opt assets uuid))
            else None
          in
          match live_asset with
        | Some (uuid, id) ->
          if Hashtbl.mem ancestors id then raise Invalid_outliner_data;
          (* Keep the source IDs for parent remapping. A UUID lookup
             keeps the link pointed at the file-owning entity. *)
          let link = List.filter (fun (attr, _) ->
              List.mem attr [ "db/id"; "block/uuid"; "block/title";
                              "block/parent"; "block/order"; "logseq.property/order-list-type" ]) block in
          let link = Block_map.put link "block/link"
              (Ref_to (Lookup_ref ("block/uuid", Uuid uuid))) in
          loop (link :: acc) (Some level) rest
        | None ->
          let block =
            match block_link_uuid block with
            | Some uuid when Hashtbl.mem assets uuid ->
                (* Resolve directly to the asset instead of its new wrapper. *)
                Block_map.put block "block/link"
                  (Ref_to (Lookup_ref ("block/uuid", Uuid uuid)))
            | _ -> block
          in
          loop (block :: acc) None rest
  in
  loop [] None (blocks_with_level blocks)

(* insert-blocks — full port *)
let insert_blocks ?(temp_id = fun idx _ -> Int64 (Int64.of_int (-(idx + 1))))
    (db : db) (blocks : Block_map.t list) (target_block : Block_map.t)
    (opts : insert_opts) : tx_result * Block_map.t list =
  let insert_block_tree = opts.outliner_real_op = Some "insert-block-tree" in
  if insert_block_tree then begin
    let seen = Hashtbl.create (List.length blocks) in
    List.iter (fun block ->
        match mget_uuid block "block/uuid" with
        | Some uuid when Ldb.is_uuid_string uuid ->
            if Hashtbl.mem seen uuid || entid_ref db (Lookup_ref ("block/uuid", Uuid uuid)) <> None
            then invalid_arg ("Block UUID already exists: " ^ uuid);
            Hashtbl.add seen uuid ()
        | _ -> invalid_arg "Invalid UUID in batch block") blocks
  end;
  let list_attr = "logseq.property/order-list-type" in
  let clipboard_snapshot = opts.outliner_op = Some "paste" && not opts.inherit_list_type in
  (* Strip assignments after merging the source entity. Otherwise a nested
     template copy becomes another source for every subsequent tag addition. *)
  let dissoc_keys =
    let keys =
      match opts.outliner_op with
      | Some "insert-template-blocks" -> [ "logseq.property/template-applied-to"; "block/tx-id" ]
      | _ -> [ "block/tx-id" ]
    in
    match opts.outliner_op with
    | Some ("insert-template-blocks" | "paste")
      when opts.outliner_real_op <> Some "paste-text" && not insert_block_tree ->
        "block/refs" :: keys
    | _ -> keys
  in
  let blocks =
    List.filter_map
      (fun b ->
        let eid =
          match mget_int b "db/id" with
          | Some _ -> true
          | None -> mget_uuid b "block/uuid" <> None
        in
        if eid then
          let e_opt =
            match mget_int b "db/id" with
            | Some id -> Ldb.ent_of_id db id
            | None -> (
                match mget_uuid b "block/uuid" with
                | Some u -> entity db (Lookup_ref ("block/uuid", Uuid u))
                | None -> None)
          in
          let b' =
            match e_opt with
            | Some e ->
                let base =
                  (* cljs (merge (into {} e) {:db/id (:db/id e) :block/title
                     (or raw-title title)} b) — the merged map's :db/id is a
                     plain int, not an entity marker, so later de/entity?
                     checks must not treat merged blocks as entities *)
                  Block_map.of_entity e
                  |> fun m ->
                  Block_map.put m "db/id" (Int64 (Int64.of_int e.id))
                  |> fun m ->
                  (match Ldb.string_value e "block/raw-title" with
                   | Some rt -> Block_map.put m "block/title" (String rt)
                   | None -> m)
                in
                let base = if clipboard_snapshot then Block_map.dissoc base [list_attr] else base in
                Block_map.merge base b
            | None -> b
          in
          Some (Block_map.dissoc b' dissoc_keys)
        else Some b)
      blocks
  in
  let blocks, copied_assets =
    if opts.insert_template then
      List.filter (fun block -> not (asset_block_map block)) blocks, None
    else if opts.outliner_op = Some "paste" && List.exists asset_block_map blocks then
      prepare_pasted_assets db ~keep_uuid:opts.keep_uuid blocks
    else blocks, None
  in
  let copy_assets = Option.is_some copied_assets in
  let target_entity =
    match mget_int target_block "db/id" with
    | Some id -> Ldb.ent_of_id db id
    | None -> (
        match mget_uuid target_block "block/uuid" with
        | Some u -> entity db (Lookup_ref ("block/uuid", Uuid u))
        | None -> None)
  in
  match target_entity with
  | None -> ({ tx_data = []; tx_meta = [] }, [])
  | Some tb -> (
      match get_target_block db blocks tb opts with
      | None -> ({ tx_data = []; tx_meta = [] }, [])
      | Some (target_block, sibling) ->
          let starts_with_asset =
            (copy_assets || opts.keep_uuid)
            && Option.exists asset_block_map (List.nth_opt blocks 0)
          in
          let blocks =
            match copied_assets with
            | Some assets -> link_copied_assets db blocks target_block ~sibling assets
            | None -> blocks
          in
          let target_title = Ldb.string_value target_block "block/title" in
          let title_blank =
            target_title <> None && str_blank target_title
          in
          let restores_asset =
            opts.keep_uuid
            && Option.exists (fun block ->
                asset_block_map block
                && mget_uuid block "block/uuid" <> Ldb.uuid_value target_block "block/uuid")
              (List.nth_opt blocks 0)
          in
          (* Replacing a parent with a link would hide its existing children
             behind the target's projected subtree. *)
          let starts_with_link =
            Option.exists (fun block -> Option.is_some (mget block "block/link"))
              (List.nth_opt blocks 0)
          in
          let replace_empty_target =
            (not (copy_assets || starts_with_asset) || not (Ldb.asset target_block))
            && (not (starts_with_asset || starts_with_link)
                || Ldb.ref_ids target_block "block/_parent" = [])
            && (if opts.replace_empty_target_specified && title_blank
                then opts.replace_empty_target
                else sibling && title_blank && List.length blocks > 1)
            && (not restores_asset || (sibling && asset_replaceable_placeholder db target_block))
          in
          if
            blocks <> []
            && not (leaf_property_value_forbidden_target target_block sibling)
          then begin
            (* The cut asset's UUID names its existing file on disk. *)
            let replace_with_asset = replace_empty_target && restores_asset in
            let from_property =
              Ldb.ref_ent target_block "logseq.property/created-from-property"
            in
            let paste_as_property_values =
              sibling
              && (match from_property with
                  | Some p ->
                      Ldb.value p "db/cardinality"
                      = Some (Keyword "db.cardinality/many")
                  | None -> false)
            in
            let blocks' =
              let bl = blocks_with_level blocks in
              let bl = if opts.inherit_list_type then blocks_with_ordered_list_props bl target_block sibling else bl in
              let bl = if opts.inherit_list_type then blocks_with_long_form_props bl target_block sibling else bl in
              let bl =
                if opts.update_timestamps then
                  List.map
                    (fun b -> Block_map.dissoc b [ "block/created-at"; "block/updated-at" ])
                    bl
                else bl
              in
              let bl = List.map block_with_timestamps bl in
              if opts.outliner_op = Some "paste" && not paste_as_property_values then
                List.map
                  (fun b ->
                    if mget_int b "block/level" = Some 1 then
                      Block_map.dissoc b [ "logseq.property/created-from-property" ]
                    else b)
                  bl
              else bl
            in
            let list_tx, blocks' = resolve_insert_list_types db blocks' in
            let insert_opts' =
              { opts with sibling; replace_empty_target }
            in
            let blocks_tx, page_txs, id_to_new_uuid, uuid_map =
              insert_blocks_aux db blocks' target_block insert_opts' ~replace_with_asset
            in
            let invalid =
              List.exists
                (fun b ->
                  mget b "block/parent" = None || mget b "block/order" = None)
                blocks_tx
            in
            if invalid then raise Invalid_outliner_data
            else
              let tx = assign_temp_id ~temp_id blocks_tx target_block
                  ~replace_empty_target ~replace_with_asset in
              let old_db_id_blocks =
                List.filter_map
                  (fun b ->
                    match mget b "block.temp/use-old-db-id?" with
                    | Some (Bool true) -> mget_uuid b "block/uuid"
                    | _ -> None)
                  tx
              in
              let uuids_tx =
                List.filter_map
                  (fun b -> mget_uuid b "block/uuid")
                  blocks_tx
                |> List.filter (fun u -> not (List.mem u old_db_id_blocks))
                |> List.map (fun u -> Entity { db_id = None; attrs = [ "block/uuid", One_value (Uuid u) ] })
              in
              let uuids_tx =
                if opts.keep_uuid && replace_empty_target && not replace_with_asset
                then List.tl uuids_tx
                else uuids_tx
              in
              let restore_from_property =
                match if paste_as_property_values then from_property else None with
                | Some p -> Some p
                | None -> resolve_created_from_property db opts.created_from_property
              in
              let property_values_tx =
                match restore_from_property with
                | Some rfp ->
                    let owner_id =
                      if sibling then
                        match Ldb.ref_ent target_block "block/parent" with
                        | Some p -> Some p.id
                        | None -> None
                      else Some target_block.id
                    in
                    let prop_ident =
                      Ldb.ident_of rfp
                    in
                    (match owner_id, prop_ident with
                     | Some owner_id, Some prop_ident ->
                         List.concat_map
                           (fun b ->
                             if mget_int b "block/level" = Some 1 then
                               let new_id =
                                 (* cljs: (or (id->new-uuid dbid)
                                            (uuid->new-uuid uuid)
                                            (:block/uuid block)) *)
                                 match
                                   mget b "db/id"
                                   |> Option.map id_of_value
                                   |> Option.join
                                   |> Option.map
                                        (fun id ->
                                          List.assoc_opt id id_to_new_uuid)
                                   |> Option.join
                                 with
                                 | Some u -> Some u
                                 | None -> (
                                     match mget_uuid b "block/uuid" with
                                     | Some u ->
                                         Some
                                           (Option.value
                                              ~default:u
                                              (List.assoc_opt u uuid_map))
                                     | None -> None)
                               in
                               (match new_id with
                                | Some uuid ->
                                    [ Entity
                                        { db_id = Some (Lookup_ref ("block/uuid", Uuid uuid))
                                        ; attrs =
                                            [ "logseq.property/created-from-property"
                                            , One_entity
                                                { db_id = Some (Entity_id rfp.id)
                                                ; attrs = [] } ] }
                                    ; Add (Entity_id owner_id, prop_ident,
                                           Ref_to (Lookup_ref ("block/uuid", Uuid uuid))) ]
                                | None -> [])
                             else [])
                           blocks'
                     | _ -> [])
                | None -> []
              in
              let dest_page_eid = get_target_block_page target_block sibling in
              let page_updated_txs =
                List.filter_map
                  (page_updated_at_tx db)
                  (dest_page_eid
                   :: List.map Option.some
                        (live_insert_source_page_eids db blocks' dest_page_eid))
              in
              let full_tx =
                List.concat page_txs
                @ (if replace_with_asset then [ RetractEntity (Entity_id target_block.id) ] else [])
                @ list_tx
                @ (if replace_empty_target && not replace_with_asset && not opts.inherit_list_type
                    && not (Block_map.mem (List.hd blocks') list_attr)
                   then [ RetractAttr (Entity_id target_block.id, list_attr) ] else [])
                @ uuids_tx
                @ List.map (fun m -> Entity (Block_map.to_tx_entity db (block_with_ref_ids m))) tx
                @ property_values_tx
                @ page_updated_txs
              in
              let full_tx' =
                List.map (rewrite_tx_op id_to_new_uuid) full_tx
              in
              (* cljs {:tx-meta {:outliner-ops [[:insert-blocks [blocks'
                  target-uuid insert-opts+keep-uuid?]]]}} *)
              let history_blocks =
                insert_history_blocks db tx page_txs id_to_new_uuid
                  uuid_map
              in
              let tx_meta =
                [ ( "outliner-ops"
                  , Vector
                      [ Vector
                          [ Keyword "insert-blocks"
                          ; Vector
                              [ Vector
                                  (List.map
                                     (fun b ->
                                       Map
                                         (List.map
                                            (fun (a, v) -> (Keyword a, v))
                                            b))
                                     history_blocks)
                              ; (match Ldb.value target_block "block/uuid" with
                                 | Some (Uuid _ as u) -> u
                                 | _ -> Nil)
                              ; insert_opts_value insert_opts' ] ] ] ) ]
              in
              ({ tx_data = full_tx'; tx_meta }, tx)
          end
          else ({ tx_data = []; tx_meta = [] }, []))

(* ---------- delete-blocks ---------- *)

let get_top_level_blocks (top_level : entity list) (non_consecutive : bool)
    : entity list =
  let reversed =
    (not non_consecutive)
    &&
    match top_level with
    | a :: b :: _ ->
        let oa = Ldb.string_value a "block/order"
        and ob = Ldb.string_value b "block/order" in
        (match oa, ob with
         | Some oa, Some ob -> String.compare oa ob > 0
         | _ -> false)
    | _ -> false
  in
  if reversed then List.rev top_level else top_level

let comments_tag_ident = "logseq.class/Comments"
let comment_tag_ident = "logseq.class/Comment"
let comments_blocks_property = "logseq.property.comments/blocks"

let tagged_with (block : entity) (tag_ident : string) : bool =
  Ldb.has_tag block tag_ident
  ||
  (Ldb.ref_ents block "block/tags"
   |> List.exists (fun t -> Ldb.ident_of t = Some tag_ident))

let comments_area (block : entity) : bool = tagged_with block comments_tag_ident

let comment_block (block : entity) : bool =
  tagged_with block comment_tag_ident
  ||
  (match Ldb.ref_ent block "block/parent" with
   | Some p -> comments_area p
   | None -> false)

let protected_comment_block (block : entity) : bool =
  comments_area block || comment_block block

let move_source_allowed_for_comments (block : entity) (sibling : bool) : bool =
  (not (comment_block block))
  && (sibling || not (comments_area block))

let move_target_allowed_for_comments (target : entity) (sibling : bool) : bool =
  (not (comment_block target))
  && (sibling || not (comments_area target))

(* ids actually retracted when deleting [block]: the block itself plus its
   content descendants. Nested pages are detached (never retracted) and the
   walk does not descend into them — their content belongs to the page. *)
let block_subtree_ids (db : db) (block : entity) : entity_id list =
  let content_ids, _nested_page_ids =
    Ldb.get_block_content_children_ids db block.id
  in
  block.id :: content_ids

let datom_value_ids (v : value) : entity_id list =
  match v with
  | Set vs -> List.filter_map (function Ref id -> Some id | _ -> None) vs
  | Ref id -> [ id ]
  | _ -> []

(* orphaned-range-comments-areas *)
let orphaned_range_comments_areas (db : db) (deleted_ids : entity_id list)
    : entity list =
  let schema_has =
    match entity db (Ident comments_blocks_property) with
    | Some e -> Ldb.value e "db/valueType" = Some (Keyword "db.type/ref")
    | None -> false
  in
  if not schema_has then []
  else
    let candidates =
      deleted_ids
      |> List.concat_map (fun id ->
          List.of_seq
            (datoms db Avet ~a:comments_blocks_property ~v:(Ref id) ()))
      |> List.map (fun (d : datom) -> d.e)
      |> List.sort_uniq compare
      |> List.filter_map (Ldb.ent_of_id db)
      |> List.filter comments_area
      |> List.filter (fun e -> not (List.mem e.id deleted_ids))
    in
    List.filter
      (fun (comments_area : entity) ->
        let targets =
          List.concat_map datom_value_ids
            (Ldb.values comments_area comments_blocks_property)
        in
        targets <> [] && List.for_all (fun id -> List.mem id deleted_ids) targets)
      candidates

(* otree -del *)
let del_in_txs (db : db) (txs_state : txs_state) (block_uuid : string) : unit =
  match entity db (Lookup_ref ("block/uuid", Uuid block_uuid)) with
  | Some block when Ldb.is_page block ->
      txs_push txs_state
        [ RetractAttr (Entity_id block.id, "block/parent")
        ; RetractAttr (Entity_id block.id, "block/order")
        ; RetractAttr (Entity_id block.id, "block/page") ]
  | Some block ->
      let content_ids, nested_page_ids =
        Ldb.get_block_content_children_ids db block.id
      in
      (* true content descendants are retracted with the block; nested
         pages are DETACHED like a direct page deletion (parent/order/page
         retracted, the page entity survives) and their own content is
         never touched *)
      let retract_txs =
        List.map
          (fun id -> RetractEntity (Entity_id id))
          (block.id :: content_ids)
      in
      let detach_page_txs =
        List.concat_map
          (fun pid ->
            [ RetractAttr (Entity_id pid, "block/parent")
            ; RetractAttr (Entity_id pid, "block/order")
            ; RetractAttr (Entity_id pid, "block/page") ])
          nested_page_ids
      in
      txs_push txs_state (retract_txs @ detach_page_txs)
  | None -> ()

let validate_page_detachments db txs =
  let pages =
    List.filter_map
      (function
        | RetractAttr (Entity_id id, "block/parent") -> Ldb.ent_of_id db id
        | _ -> None)
      txs
    |> List.filter
      (fun (page : entity) ->
        Ldb.internal_page page
        && Ldb.value page "block/parent" <> None
        && (match Ldb.string_value page "block/title" with
            | Some title -> Unicode.trim title <> ""
            | None -> false))
  in
  if pages <> [] then (
    let retract_parents =
      List.map
        (fun (page : entity) -> RetractAttr (Entity_id page.id, "block/parent"))
        pages
    in
    let detached_db = Datascript.db_with retract_parents db in
    List.iter
      (fun (page : entity) ->
        let detached_entity = Ldb.ent_of_id detached_db page.id in
        Outliner_validate.validate_unique_by_name_and_tags detached_db
          (Ldb.string_value page "block/title") detached_entity None)
      pages)

(* delete-blocks *)
let delete_blocks (db : db) (blocks : Block_map.t list) : tx_result =
  let top_level =
    filter_top_level_blocks ~cover:delete_covers_selected_ancestor db blocks
  in
  let non_consecutive =
    List.length top_level > 1
    && Ldb.get_non_consecutive_blocks db top_level <> []
  in
  let top_level' = get_top_level_blocks top_level non_consecutive in
  let built_in_check =
    List.exists Outliner_validate.built_in_entity top_level'
  in
  let top_level =
    List.filter (fun b -> not (Outliner_validate.built_in_entity b)) top_level'
  in
  let deleted_ids =
    List.concat_map (block_subtree_ids db) top_level
    |> List.sort_uniq compare
  in
  let orphaned_comments = orphaned_range_comments_areas db deleted_ids in
  let top_level = top_level @ orphaned_comments in
  let txs_state = new_txs_state () in
  if built_in_check then
    raise
      (Outliner_validate.Notification
         (Outliner_validate.notification_payload
            ~message:"Built-in nodes can't be deleted."
            ~i18n_key:"node/built-in-cant-delete-error" ~i18n_args:[]));
  (match top_level with
   | [] -> ()
   | _ ->
       let start_block = List.hd top_level in
       let end_block = List.hd (List.rev top_level) in
       let delete_one =
         List.length top_level = 1 || start_block.id = end_block.id
       in
       let from_property =
         Ldb.ref_ent start_block "logseq.property/created-from-property"
       in
       let default_value_property =
         match from_property with
         | Some fp ->
             Option.is_some (Ldb.value fp "logseq.property/default-value")
             &&
             (match Ldb.ref_ent fp "logseq.property/default-value" with
              | Some dv -> dv.id <> start_block.id
              | None -> true)
             && not (Option.is_some (Ldb.value start_block "block/closed-value-property"))
         | None -> false
       in
       if delete_one && default_value_property then
         match from_property with
         | Some fp -> (
             match Ldb.ident_of fp with
             | Some ident ->
                 let tx_data =
                   List.of_seq
                     (datoms db Avet ~a:ident ~v:(Ref start_block.id) ())
                   |> List.map (fun (d : datom) ->
                       Entity
                         { db_id = Some (Entity_id d.e)
                         ; attrs =
                             [ ( ident
                               , One_entity
                                   { db_id =
                                       Some
                                         (Ident
                                            "logseq.property/empty-placeholder")
                                   ; attrs = [] } ) ] })
                 in
                 txs_push txs_state tx_data;
                 (* Unlinking is not enough: the old value still has
                    :logseq.property/created-from-property, so it would stay
                    invisible in the outline. *)
                 (match Ldb.uuid_value start_block "block/uuid" with
                  | Some uuid -> del_in_txs db txs_state uuid
                  | None -> ())
             | None -> ())
         | None -> ()
       else
         List.iter
           (fun b ->
             match Ldb.uuid_value b "block/uuid" with
             | Some u -> del_in_txs db txs_state u
             | None -> ())
           top_level;
       (* cljs: stamp each deleted entity's container page, excluding ids
          that are being retracted (stamping a retracted entity would
          resurrect it). *)
       let deleted_ids =
         deleted_ids
         @ List.map (fun (e : entity) -> e.id) orphaned_comments
       in
       let container_eids =
         List.filter_map container_page_eid top_level
         |> List.filter (fun id -> not (List.mem id deleted_ids))
         |> List.fold_left
              (fun acc id -> if List.mem id acc then acc else acc @ [ id ])
              []
       in
       txs_push txs_state
         (List.filter_map
            (fun id -> page_updated_at_tx db (Some id))
            container_eids));
  validate_page_detachments db txs_state.txs;
  { tx_data = List.rev txs_state.txs; tx_meta = [] }

(* ---------- move-blocks ---------- *)

(* Property values and ordinary children have separate orderings. Only
   read the order of values referenced by this owner and property. *)
let first_property_value db owner ident =
  Ldb.ref_ids owner ident
  |> List.fold_left (fun first id ->
       match Ldb.live_order db id, first with
       | None, _ -> first
       | Some order, Some (key, _) when key <= order -> first
       | Some order, _ -> Some (order, id)) None

let move_to_original_position db ~created_from_property (blocks : entity list) (target_block : entity)
    (sibling : bool) (non_consecutive : bool) : bool =
  match blocks with
  | block :: _ ->
      (not non_consecutive)
      &&
      (if sibling then
         match Ldb.get_left_sibling block with
         | Some ls -> ls.id = target_block.id
         | None -> false
       else
         match Option.bind (resolve_created_from_property db created_from_property) Ldb.ident_of with
         | Some ident ->
             Option.exists (fun (_, id) -> id = block.id)
               (first_property_value db target_block ident)
         | None ->
             Option.exists (fun (fc : entity) -> fc.id = block.id)
               (Ldb.get_first_child db target_block.id))
      &&
      let rec consecutive = function
        | prev :: (block :: _ as rest) ->
            (match Ldb.get_left_sibling block with
             | Some left -> left.id = prev.id && consecutive rest
             | None -> false)
        | _ -> true
      in
      consecutive blocks
  | [] -> false

(* cljs move-block-property-tx — split out of move-block for
   lint:large-vars. *)
let move_block_property_tx (block : entity) (target_block : entity)
    (sibling : bool) (block_from_property : entity option)
    (restore_from_property : entity option) : tx_op list =
  let retract_property_tx =
    match block_from_property, Ldb.ref_ent block "block/parent" with
    | Some bp, Some parent -> (
        match Ldb.ident_of bp with
        | Some ident ->
            [ Retract (Entity_id parent.id, ident, Some (Ref block.id))
            ; RetractAttr (Entity_id block.id, "logseq.property/created-from-property") ]
        | None -> [])
    | _ -> []
  in
  let add_property_tx =
    match restore_from_property with
    | Some rfp -> (
        let owner_id =
          if sibling then
            match Ldb.ref_ent target_block "block/parent" with
            | Some p -> Some p.id
            | None -> None
          else Some target_block.id
        in
        match owner_id, Ldb.ident_of rfp with
        | Some owner_id, Some ident ->
            [ Add (Entity_id block.id, "logseq.property/created-from-property",
                   Ref rfp.id)
            ; Add (Entity_id owner_id, ident, Ref block.id) ]
        | _ -> [])
    | None -> []
  in
  retract_property_tx @ add_property_tx

let move_block (db : db) (block : entity) (target_block : entity) (sibling : bool)
    (created_from_property : value option) : tx_op list =
  let target_without_parent =
    sibling && Ldb.ref_ent target_block "block/parent" = None
  in
  let target_from_property =
    if sibling then
      Ldb.ref_ent target_block "logseq.property/created-from-property"
    else None
  in
  let explicit_restore_from_property =
    resolve_created_from_property db created_from_property
  in
  let restore_from_property =
    match target_from_property with
    | Some p
      when Ldb.value p "db/cardinality" = Some (Keyword "db.cardinality/many") ->
        Some p
    | _ -> explicit_restore_from_property
  in
  let new_parent =
    if sibling then Ldb.ref_ent target_block "block/parent"
    else Some target_block
  in
  (* The Library page only holds normal pages; blocks, classes,
     properties and other page types can't be moved into it. *)
  let move_disallowed =
    match new_parent with
    | Some np when Ldb.is_library np -> not (Ldb.internal_page block)
    | Some np -> Ldb.is_page block && not (Ldb.is_page np)
    | None -> Ldb.is_page block
  in
  if target_without_parent || move_disallowed then
    raise Not_allowed_move_block_page
  else
    let first_block_page = Ldb.ref_ent block "block/page" in
    let target_page = get_target_block_page target_block sibling in
    let not_same_page =
      match first_block_page, target_page with
      | Some p, Some t -> p.id <> t
      | _ -> false
    in
    let block_order =
      if sibling then
        let right =
          match Ldb.get_right_sibling target_block with
          | Some r -> Ldb.string_value r "block/order"
          | None -> None
        in
        Db_order.gen_key (Ldb.string_value target_block "block/order") right
      else
        let down =
          match Option.bind restore_from_property Ldb.ident_of with
          | None -> Option.bind (Ldb.get_down target_block)
                      (fun d -> Ldb.string_value d "block/order")
          | Some ident -> Option.map fst (first_property_value db target_block ident)
        in
        Db_order.gen_key None down
    in
    let page_after_move = Ldb.is_page block in
    let parent_ref =
      if sibling then
        match Ldb.ref_ent target_block "block/parent" with
        | Some p -> p.id
        | None -> -1
      else target_block.id
    in
    let attrs =
      List.filter_map
        (fun x -> x)
        [ Some ("block/parent", One_entity { db_id = Some (Entity_id parent_ref); attrs = [] })
        ; Some ("block/order", One_value (String block_order))
        ; (if not page_after_move then
             match target_page with
             | Some tp ->
                 Some
                   ("block/page",
                    One_entity { db_id = Some (Entity_id tp); attrs = [] })
             | None -> None
           else None) ]
    in
    let tx_data =
      [ Entity { db_id = Some (Entity_id block.id); attrs } ]
    in
    let children_page_tx =
      if not_same_page && not page_after_move then
        (* content-only walk: nested pages keep their own identity and their
           content stays on them — only true content descendants of the
           moved block are reassigned to the target page *)
        fst (Ldb.get_block_content_children_ids db block.id)
        |> List.filter_map (fun id ->
            match Ldb.ent_of_id db id with
            | Some child when not (Ldb.is_page child) ->
                (match Ldb.uuid_value child "block/uuid" with
                 | Some u -> (
                     match target_page with
                     | Some tp ->
                         Some
                           (Entity
                              { db_id = Some (Lookup_ref ("block/uuid", Uuid u))
                              ; attrs =
                                  [ ( "block/page"
                                    , One_entity
                                        { db_id = Some (Entity_id tp)
                                        ; attrs = [] } ) ] })
                     | None -> None)
                 | None -> None)
            | _ -> None)
      else []
    in
    let block_from_property =
      Ldb.ref_ent block "logseq.property/created-from-property"
    in
    let property_tx =
      move_block_property_tx block target_block sibling
        block_from_property restore_from_property
    in
    let page_updated_txs =
      [ container_page_eid block; target_page ]
      |> List.fold_left
           (fun acc eid -> if List.mem eid acc then acc else acc @ [ eid ])
           []
      |> List.filter_map (page_updated_at_tx db)
    in
    tx_data @ children_page_tx @ property_tx @ page_updated_txs

(* move-destination — a drop below a single value belongs at the start
   of the owner's ordinary outline rather than becoming another value. *)
let move_destination (target_block : entity) (sibling : bool)
    (created_from_property : value option) : entity * bool =
  let property =
    if sibling then Ldb.ref_ent target_block "logseq.property/created-from-property"
    else None
  in
  match property with
  | Some p
    when Ldb.value p "db/cardinality" <> Some (Keyword "db.cardinality/many")
         && created_from_property = None -> (
      match Ldb.ref_ent target_block "block/parent" with
      | Some parent -> (parent, false)
      | None -> (target_block, sibling))
  | _ -> (target_block, sibling)

(* ldb/transact! alias for worker path *)
let ldb_transact (conn : conn) (tx_ops : tx_op list) (tx_meta : tx_meta) : unit =
  ignore (Db_tx.transact ~tx_meta conn tx_ops)

let transact_move_blocks (conn : conn) (blocks : entity list)
    (target_block : entity) (sibling : bool) (created_from_property : value option)
    (opts_map : value) (outliner_op : string option) (top_level : entity list)
    : unit =
  let uuids_of =
    List.filter_map (fun (b : entity) -> Ldb.uuid_value b "block/uuid") top_level
  in
  let opts_entry = opts_map in
  let tx_meta =
    [ ( "outliner-ops"
      , Vector
          [ Vector
              [ Keyword "move-blocks"
              ; Vector
                  [ Vector (List.map (fun u -> Uuid u) uuids_of)
                  ; (match Ldb.uuid_value target_block "block/uuid" with
                     | Some u -> Uuid u
                     | None -> Nil)
                  ; opts_entry ] ] ] )
    ; "outliner-op", Keyword "move-blocks" ]
  in
  Db_tx.batch_transact_with_temp_conn conn ~tx_meta (fun temp ->
      List.iteri
        (fun idx block ->
          let first_block = idx = 0 in
          let target, sibling' =
            if first_block then move_destination target_block sibling created_from_property
            else
              ( (match List.nth_opt blocks (idx - 1) with
                 | Some prev -> (
                     match Ldb.ent_of_id (Conn.db temp) prev.id with
                     | Some e -> e
                     | None -> target_block)
                 | None -> target_block)
              , true )
          in
          match Ldb.ent_of_id (Conn.db temp) block.id with
          | Some b ->
              if
                not
                  (move_to_original_position (Conn.db temp) ~created_from_property [ b ] target sibling'
                     false)
              then
                let tx =
                  move_block (Conn.db temp) b target sibling' created_from_property
                in
                ldb_transact temp tx
                  [ "sibling?", Bool sibling'
                  ; ( "outliner-op"
                    , Keyword (Option.value outliner_op ~default:"move-blocks") ) ]
          | None -> ())
        blocks)
  |> ignore

(* outliner-core/outline-order-path — the :block/order keys from a root
   ancestor down to [block], root-first. Anchored at the root rather than
   a :block/page, so entities without :block/page (e.g. nested pages)
   sort alongside ordinary blocks in outline position. None for
   property-created blocks. *)
let outline_order_path (block : entity) : string option list option =
  let rec aux (b : entity option) (path : string option list) =
    match b with
    | None -> Some (List.rev path)
    | Some b ->
        if
          Option.is_some (Ldb.value b "logseq.property/created-from-property")
          || Option.is_some (Ldb.value b "block/closed-value-property")
        then None
        else
          aux
            (Ldb.ref_ent b "block/parent")
            (Ldb.string_value b "block/order" :: path)
  in
  aux (Some block) []

let sort_non_consecutive_blocks (_db : db) (blocks : entity list) : entity list =
  blocks
  |> List.filter_map (fun (b : entity) ->
      Option.map (fun path -> (path, b)) (outline_order_path b))
  |> List.stable_sort (fun (p1, _) (p2, _) -> Ldb.compare_order_paths p1 p2)
  |> List.map snd
  |> fun sorted ->
  (* cljs (distinct) *)
  let seen = Hashtbl.create 16 in
  List.filter
    (fun (b : entity) ->
       if Hashtbl.mem seen b.id then false
       else begin
         Hashtbl.replace seen b.id ();
         true
       end)
    sorted

(* outliner-core/page-order-top-level-blocks — the selection's top-level
   blocks in page order, whatever order they were clicked in (Ctrl+click
   c, then b: the selection reads c, b): a move up or down takes its
   target from the first block (up) or the last (down). *)
let page_order_top_level_blocks (db : db) (blocks : Block_map.t list)
    : entity list =
  let top_level = filter_top_level_blocks db blocks in
  match top_level with
  | [] | [ _ ] -> top_level
  | _ ->
      let page_id (b : entity) =
        Option.map (fun (p : entity) -> p.id) (Ldb.ref_ent b "block/page")
      in
      let parent_id (b : entity) =
        Option.map (fun (p : entity) -> p.id) (Ldb.ref_ent b "block/parent")
      in
      let all_same ids =
        match ids with
        | [] -> true
        | x :: rest -> List.for_all (fun i -> i = x) rest
      in
      if
        (* blocks of 1 page, none a property value: page order (the sort
           leaves out blocks it cannot place, so only blocks it can place
           go in) *)
        List.for_all
          (fun b -> Option.is_some (Ldb.ref_ent b "block/page"))
          top_level
        && all_same (List.map page_id top_level)
        && not
             (List.exists
                (fun b ->
                   Option.is_some
                     (Ldb.value b "logseq.property/created-from-property")
                   || Option.is_some
                        (Ldb.value b "block/closed-value-property"))
                top_level)
      then Ldb.sort_page_random_blocks db top_level
      else if
        (* siblings, e.g. nested pages (no :block/page) or a nested page
           and a block beside it *)
        all_same (List.map parent_id top_level)
      then Ldb.sort_by_order top_level
      else top_level

(* cljs move-blocks callers pass a literal opts map like
   {:outliner-op o :sibling? s :up? u :indent? i} which is recorded in
   :outliner-ops tx-meta; rebuild that map from insert_opts. *)
let move_opts_map (opts : insert_opts) : value =
  Map
    (List.filter_map
       (fun x -> x)
       [ (match opts.outliner_op with
          | Some o -> Some (Keyword "outliner-op", Keyword o)
          | None -> None)
       ; Some (Keyword "sibling?", Bool opts.sibling)
       ; Option.map (fun value -> Keyword "created-from-property", value) opts.created_from_property
       ; Some (Keyword "up?", Bool opts.up)
       ; Some (Keyword "indent?", Bool opts.indent) ])

let move_allowed_at (blocks : entity list) (target_block : entity)
    (sibling : bool) : bool =
  List.for_all (fun b -> move_source_allowed_for_comments b sibling) blocks
  && move_target_allowed_for_comments target_block sibling
  && not (leaf_property_value_forbidden_target target_block sibling)

(* cljs outliner-core/move-allowed? — preflight the same target
   normalization and structural skips move-blocks applies silently. *)
let move_allowed (db : db) (blocks : entity list) (target_block : entity)
    (opts : insert_opts) : bool =
  let blocks' =
    List.filter_map (fun (b : entity) -> Ldb.ent_of_id db b.id) blocks
  in
  let opts = { opts with outliner_op = Some "move-blocks" } in
  match get_target_block db (List.map Block_map.of_entity blocks') target_block opts with
  | None -> false
  | Some (target', sibling) ->
      move_allowed_at blocks' target' sibling
      &&
      let roots =
        filter_top_level_blocks db (List.map Block_map.of_entity blocks')
      in
      List.length roots <= 1
      || Ldb.get_non_consecutive_blocks db roots = []
      || List.for_all (fun b -> outline_order_path b <> None) roots

(* cljs outliner-core/insert-allowed? *)
let insert_allowed (db : db) (target_block : entity) (opts : insert_opts)
    : bool =
  let opts = { opts with outliner_op = Some "insert-blocks" } in
  match get_target_block db [] target_block opts with
  | None -> false
  | Some (target', sibling) ->
      not (leaf_property_value_forbidden_target target' sibling)

(* cljs outliner-core/resolve-position. "before" and "last-child" skip
   moving ids because those blocks leave their place in the transaction. *)
let resolve_position (db : db) (target_block : entity) (position : string)
    ?(moving_ids : entity_id list = []) () : (entity * insert_opts) option =
  let target =
    match Ldb.ent_of_id db target_block.id with
    | Some e -> e
    | None -> target_block
  in
  let parent = Ldb.ref_ent target "block/parent" in
  let sibling_target =
    parent <> None
    && not (Ldb.is_page target)
    && not (Option.is_some (Ldb.value target "logseq.property/created-from-property"))
    && not (Option.is_some (Ldb.value target "block/closed-value-property"))
  in
  let moving id = List.mem id moving_ids in
  let after_last_staying destination children =
    match List.rev (List.filter (fun (c : entity) -> not (moving c.id)) children) with
    | anchor :: _ -> Some (anchor, { default_insert_opts with sibling = true })
    | [] -> Some (destination, { default_insert_opts with sibling = false; top = true })
  in
  match position with
  | "before" ->
      if not sibling_target then None
      else
        (match parent with
         | Some parent ->
             let rec take_before acc = function
               | child :: rest when child.id <> target.id -> take_before (child :: acc) rest
               | _ -> List.rev acc
             in
             after_last_staying parent
               (take_before [] (Ldb.get_children parent))
         | None -> None)
  | "after" ->
      if sibling_target then
        Some (target, { default_insert_opts with sibling = true })
      else None
  | "first-child" ->
      Some (target, { default_insert_opts with sibling = false; top = true })
  | "last-child" ->
      (match Ldb.get_children target with
       | [] -> Some (target, { default_insert_opts with sibling = false; bottom = true })
       | children -> after_last_staying target children)
  | _ -> None

let move_blocks (conn : conn) (blocks : entity list) (target_block : entity)
    (opts : insert_opts) (opts_map : value) : tx_result option =
  List.iter
    (fun (b : entity) ->
      if Outliner_validate.built_in_entity b then
        raise
          (Outliner_validate.Notification
             (Outliner_validate.notification_payload
                ~message:"Built-in nodes can't be modified" ~i18n_key:"node/built-in-cant-modify-error" ~i18n_args:[])))
    blocks;
  let db = Conn.db conn in
  let current_blocks =
    List.filter_map (fun (b : entity) -> Ldb.ent_of_id db b.id) blocks
  in
  let top_level =
    filter_top_level_blocks db
      (List.map Block_map.of_entity current_blocks)
    |> List.filter (fun b -> not (comment_block b))
  in
  if top_level = [] then None
  else
    match get_target_block db (List.map Block_map.of_entity top_level) target_block opts with
    | None -> None
    | Some (target_block, sibling) ->
        let non_consecutive =
          List.length top_level > 1
          && Ldb.get_non_consecutive_blocks db top_level <> []
        in
        let top_level = get_top_level_blocks top_level non_consecutive in
        let blocks =
          (if non_consecutive then sort_non_consecutive_blocks db top_level
           else top_level)
          |> List.filter_map (fun (b : entity) -> Ldb.ent_of_id db b.id)
        in
        let original_position =
          move_to_original_position db ~created_from_property:opts.created_from_property
            blocks target_block sibling non_consecutive
        in
        if
          List.for_all (fun b -> move_source_allowed_for_comments b sibling) blocks
          && move_target_allowed_for_comments target_block sibling
          && not (leaf_property_value_forbidden_target target_block sibling)
          && not (List.mem target_block.id (List.map (fun (b : entity) -> b.id) blocks))
          && not original_position
        then begin
          let parents' =
            match Ldb.uuid_value target_block "block/uuid" with
            | Some u ->
                Ldb.get_block_parents db u |> List.map (fun (p : entity) -> p.id)
            | None -> []
          in
          let move_parents_to_child =
            List.exists
              (fun pid -> List.mem pid parents')
              (List.map (fun (b : entity) -> b.id) blocks)
          in
          if not move_parents_to_child then begin
            transact_move_blocks conn blocks target_block sibling
              opts.created_from_property opts_map opts.outliner_op top_level;
            None
          end
          else None
        end
        else None

let move_blocks_up_down (conn : conn) (blocks : entity list) (up : bool)
    : tx_result option =
  let db = Conn.db conn in
  let top_level =
    page_order_top_level_blocks db (List.map Block_map.of_entity blocks)
  in
  let opts = { default_insert_opts with outliner_op = Some "move-blocks-up-down" } in
  if up then
    match top_level with
    | first :: _ -> (
        let first_block = first in
        let first_parent = Ldb.ref_ent first_block "block/parent" in
        let left_sibling = Ldb.get_left_sibling first_block in
        let left_or_parent =
          match left_sibling with Some l -> Some l | None -> first_parent
        in
        let left_left =
          match left_or_parent with
          | Some l -> (
              match Ldb.get_left_sibling l with
              | Some ll -> Some ll
              | None -> first_parent)
          | None -> first_parent
        in
        let sibling_ =
          match left_left, first_parent with
          | Some ll, Some fp -> (
              match Ldb.ref_ent ll "block/parent" with
              | Some llp -> llp.id = fp.id
              | None -> false)
          | _ -> false
        in
        match left_left with
        | Some ll ->
            let guard_ok =
              (match first_parent, ll with
               | Some fp, _ ->
                   (match Ldb.ref_ent fp "block/page" with
                    | Some fpp -> fpp.id <> ll.id
                    | None -> true)
               | None, _ -> true)
              && not
                   (Option.is_some
                      (Ldb.value first_block "logseq.property/created-from-property")
                    && left_sibling = None)
            in
            if guard_ok then
              let created_from_property =
                if sibling_ then None
                else Ldb.value first_block "logseq.property/created-from-property"
              in
              let opts' = { opts with sibling = sibling_; up = true; created_from_property } in
              move_blocks conn top_level ll opts' (move_opts_map opts')
            else None
        | None -> None)
    | [] -> None
  else
    match List.rev top_level with
    | last_top :: _ -> (
        let right =
          match Ldb.get_right_sibling last_top with
          | Some r -> Some r
          | None -> (
              match Ldb.ref_ent last_top "block/parent" with
              | Some p -> Ldb.get_right_sibling p
              | None -> None)
        in
        let sibling_ =
          match right with
          | Some r -> (
              match Ldb.ref_ent last_top "block/parent", Ldb.ref_ent r "block/parent" with
              | Some lp, Some rp -> lp.id = rp.id
              | _ -> false)
          | None -> false
        in
        match right with
        | Some r ->
            if
              not
                (Option.is_some
                   (Ldb.value last_top "logseq.property/created-from-property")
                 && Ldb.get_right_sibling last_top = None)
            then
              let opts' = { opts with sibling = sibling_; up = false } in
              move_blocks conn top_level r opts' (move_opts_map opts')
            else None
        | None -> None)
    | [] -> None

(* ---------- indent-outdent-blocks ---------- *)

let indent_outdent_blocks (conn : conn) (blocks : entity list) (indent : bool)
    ?(parent_original : entity option) ?(logical_outdenting = false) () :
    tx_result option =
  let db = Conn.db conn in
  let top_level =
    filter_top_level_blocks db (List.map Block_map.of_entity blocks)
  in
  let non_consecutive =
    List.length top_level > 1
    && Ldb.get_non_consecutive_blocks db top_level <> []
  in
  let top_level = get_top_level_blocks top_level non_consecutive in
  let created_from_prop (b : entity) =
    Option.is_some (Ldb.value b "logseq.property/created-from-property")
  in
  if
    non_consecutive
    || ((not indent) && List.exists created_from_prop top_level)
  then None
  else
    match top_level with
    | [] -> None
    | first :: _ -> (
        let first_block = first in
        let left = Ldb.get_left_sibling first_block in
        let parent = Ldb.ref_ent first_block "block/parent" in
        let opts =
          { default_insert_opts with outliner_op = Some "indent-outdent-blocks" }
        in
        if indent then
          match left with
          | None -> None
          | Some left -> (
              let last_direct_child_id =
                Ldb.get_block_last_direct_child_id db left.id
              in
              (* cljs drop-while: skips the leading run of blocks parented
                 to `left`, keeps everything from the first other-parent
                 block onward. *)
              let rec drop_while l =
                match l with
                | b :: rest ->
                    (match Ldb.ref_ent b "block/parent" with
                     | Some p when p.id = left.id -> drop_while rest
                     | _ -> l)
                | [] -> []
              in
              let blocks' = drop_while top_level in
              match blocks' with
              | [] -> None
              | _ ->
                  (match last_direct_child_id with
                   | Some id -> (
                       match Ldb.ent_of_id db id with
                       | Some last_child ->
                           let opts' =
                             { opts with sibling = true; indent = true }
                           in
                           let r =
                             move_blocks conn blocks' last_child opts'
                               (move_opts_map opts')
                           in
                           let collapsed_tx =
                             if
                               Ldb.truthy (Ldb.value left "block/collapsed?")
                             then
                               Some
                                 [ Entity
                                     { db_id = Some (Entity_id left.id)
                                     ; attrs =
                                         [ "block/collapsed?", One_value (Bool false) ] } ]
                             else None
                           in
                           (match r, collapsed_tx with
                            | Some r, Some c ->
                                Some { r with tx_data = r.tx_data @ c }
                            | Some r, None -> Some r
                            | None, Some c -> Some { tx_data = c; tx_meta = [] }
                            | None, None -> None)
                       | None -> None)
                   | None ->
                       let opts' =
                         { opts with sibling = false; indent = true }
                       in
                       move_blocks conn blocks' left opts'
                         (move_opts_map opts')))
        else
          let parent_id = Option.map (fun p -> p.id) parent in
          let blocks' =
            List.take_while
              (fun b ->
                Option.map (fun p -> p.id) (Ldb.ref_ent b "block/parent")
                = parent_id)
              top_level
          in
          match parent_original with
          | Some parent_original ->
              let opts' = { opts with sibling = true; indent = false } in
              move_blocks conn blocks' parent_original opts'
                (move_opts_map opts')
          | None -> (
              match parent with
              | None -> None
              | Some parent ->
                  let opts' = { opts with sibling = true } in
                  let result =
                    move_blocks conn blocks' parent opts'
                      (move_opts_map opts')
                  in
                  if logical_outdenting then result
                  else
                    match List.rev blocks' with
                    | [] -> result
                    | last_top :: _ -> (
                        let right_siblings =
                          get_right_siblings last_top
                          |> List.filter (fun b -> not (protected_comment_block b))
                        in
                        match right_siblings with
                        | [] -> result
                        | _ ->
                            (match
                               Ldb.get_block_last_direct_child_id db last_top.id
                             with
                             | Some id -> (
                                 match Ldb.ent_of_id db id with
                                 | Some ldc ->
                                     let opts' =
                                       { opts with sibling = true }
                                     in
                                     move_blocks conn right_siblings ldc
                                       opts' (move_opts_map opts')
                                 | None -> result)
                             | None ->
                                 let opts' = { opts with sibling = false } in
                                 move_blocks conn right_siblings last_top
                                   opts' (move_opts_map opts')))))

(* ---------- op-transact! + public ! fns ---------- *)

(* op args as values for direct-op-entry *)
let op_transact (outliner_op : string) (f : unit -> tx_result option)
    (args : value list) (conn : conn) : tx_result option =
  match
    (try f () with Not_allowed_move_block_page -> None)
  with
  | Some result when result.tx_data <> [] || result.tx_meta <> [] ->
      let entry = direct_op_entry outliner_op args in
      let tx_meta =
        Outliner_tx_meta.ensure_outliner_ops result.tx_meta entry
      in
      let tx_meta =
        Outliner_tx_meta.tx_meta_put tx_meta "outliner-op" (Keyword outliner_op)
      in
      ldb_transact conn result.tx_data tx_meta;
      Some result
  | r -> r

(* conn/block value conversions for direct-op-entry args *)
(* cljs ->block-id is (:block/uuid block) — entities serialize as their uuid *)
let entity_arg (e : entity) : value =
  match Ldb.value e "block/uuid" with
  | Some (Uuid u) -> Uuid u
  | _ -> Nil
let bmap_arg (m : Block_map.t) : value =
  Map (List.map (fun (a, v) -> (Keyword a, v)) m)
let bmaps_arg (ms : Block_map.t list) : value = Vector (List.map bmap_arg ms)
let opts_arg (opts : Block_map.t) : value =
  Map (List.map (fun (a, v) -> (Keyword a, v)) opts)

(* save-block! *)
let save_block_conn ?(orphan_cleanup = Immediate)
    (conn : conn) (block : Block_map.t) (opts : save_opts)
    (opts_entry : Block_map.t) : tx_result option =
  let outliner_op = Option.value opts.outliner_op ~default:"save-block" in
  let opts = { opts with outliner_op = Some outliner_op } in
  op_transact "save-block"
    (fun () -> save_block ~orphan_cleanup (Conn.db conn) block opts)
    [ Ref 0 (* conn placeholder — cljs args[0] is conn, unused *)
    ; bmap_arg block; opts_arg opts_entry ]
    conn

let insert_blocks_conn (conn : conn) (blocks : Block_map.t list)
    (target_block : Block_map.t) (opts : insert_opts) (opts_entry : Block_map.t)
    : (tx_result * Block_map.t list) option =
  let outliner_op = Option.value opts.outliner_op ~default:"insert-blocks" in
  let opts = { opts with outliner_op = Some outliner_op } in
  let bms = ref [] in
  (match
     op_transact "insert-blocks"
       (fun () ->
         let r, bs = insert_blocks (Conn.db conn) blocks target_block opts in
         bms := bs;
         Some r)
       [ Ref 0; bmaps_arg blocks; bmap_arg target_block; opts_arg opts_entry ]
       conn
   with
   | Some r -> Some (r, !bms)
   | None -> None)

(* cljs outliner-core/insert-blocks! result {:tx-data, :blocks} — the main
   thread's edit-last-block-after-inserted! reads (:blocks result) to
   focus the last inserted block. *)
let insert_blocks_result_map (r : tx_result) (bms : Block_map.t list)
    : Wire.t =
  Wire.Map
    [ ( Wire.Keyword "tx-data"
      , Wire.Array (List.map Ds_wire.transit_of_tx_op r.tx_data) )
    ; ( Wire.Keyword "blocks"
      , Wire.Array
          (List.map (fun m -> Ds_wire.transit_of_value (bmap_arg m)) bms) )
    ; ( Wire.Keyword "tx-meta"
      , Wire.Map
          (List.map
             (fun (a, v) -> (Wire.Keyword a, Ds_wire.transit_of_value v))
             r.tx_meta) ) ]

let delete_blocks_conn (conn : conn) (blocks : Block_map.t list)
    (opts_entry : Block_map.t) : tx_result option =
  op_transact "delete-blocks"
    (fun () ->
      if Block_map.bool_attr opts_entry "discard-empty-library-page?" = Some true
      then (
        let db = Conn.db conn in
        let drafts =
          filter_top_level_blocks db blocks
          |> List.filter (empty_library_page db)
        in
        Some
          { tx_data =
              List.map
                (fun (page : entity) -> RetractEntity (Entity_id page.id))
                drafts
          ; tx_meta = [] })
      else Some (delete_blocks (Conn.db conn) blocks))
    [ Ref 0; bmaps_arg blocks; opts_arg opts_entry ]
    conn

let move_blocks_conn (conn : conn) (blocks : entity list) (target_block : entity)
    (opts : insert_opts) (opts_entry : Block_map.t) : unit =
  let outliner_op = Option.value opts.outliner_op ~default:"move-blocks" in
  let opts = { opts with outliner_op = Some outliner_op } in
  ignore
    (op_transact "move-blocks"
       (fun () ->
         move_blocks conn blocks target_block opts
           (map_value_of_block_map opts_entry))
       [ Ref 0
       ; Vector (List.map entity_arg blocks)
       ; entity_arg target_block
       ; opts_arg opts_entry ]
       conn)

let move_blocks_up_down_conn (conn : conn) (blocks : entity list) (up : bool)
    : unit =
  ignore
    (op_transact "move-blocks-up-down"
       (fun () -> move_blocks_up_down conn blocks up)
       [ Ref 0; Vector (List.map entity_arg blocks); Bool up ]
       conn)

let indent_outdent_blocks_conn (conn : conn) (blocks : entity list) (indent : bool)
    ?(parent_original : entity option) ?(logical_outdenting = false)
    (opts_entry : Block_map.t) : unit =
  ignore
    (op_transact "indent-outdent-blocks"
       (fun () ->
         indent_outdent_blocks conn blocks indent ?parent_original
           ~logical_outdenting ())
       [ Ref 0; Vector (List.map entity_arg blocks); Bool indent
       ; opts_arg opts_entry ]
       conn)
