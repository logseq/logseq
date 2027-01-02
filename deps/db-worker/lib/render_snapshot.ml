(* handler/block.cljs canonical snapshot layer — canonical-blocks,
   canonical-block and the render-resource pieces they need. *)

open Datascript


let fail_render_read message data =
  raise (Dispatcher.Exn_info (message, data))

let eavt_scalar (db : db) (eid : entity_id) (a : attr) : value option =
  match Seq.uncons (datoms db Eavt ~e:eid ~a ()) with
  | Some (d, _) -> Some d.v
  | None -> None

(* cljs valid-revision? — non-negative integer *)
let valid_revision = function
  | Int64 n -> Int64.compare n 0L >= 0
  | _ -> false

let render_basis_rev (db : db) : int =
  if db.max_tx >= 0 then db.max_tx
  else
    fail_render_read "Invalid renderer basis revision"
      [ (Wire.keyword "basis-rev", Wire.Int db.max_tx) ]

(* per-batch memo tables — every lookup below depends only on
   (db, attr/eid), and one render-snapshots call re-reads the same
   property/schema/tag entities for every row *)
type display_property_policy =
  { private_builtin : bool
  ; in_panel : bool
  ; hidden : bool
  ; hide_empty : bool
  }

type direct_property_scan =
  { db_property_datoms : datom list
  ; plain_property_datoms : datom list
  }

type batch_cache =
  { ref_cache : Block_breadcrumb.cache
  ; attr_schema : (attr, value_type option * cardinality option) Hashtbl.t
  ; ident_entity : (attr, entity option) Hashtbl.t
  ; tag_ident_value : (entity_id, value option) Hashtbl.t
  ; positioned_meta :
      (attr, (entity * string * bool * bool * bool * bool) option) Hashtbl.t
  ; classes_props :
      (entity_id list, Outliner_property.block_classes_properties)
      Hashtbl.t
  ; display_property_maps : (entity_id, Wire.t) Hashtbl.t
  ; ref_summaries : (entity_id, Wire.t) Hashtbl.t
  ; title_refs_pages : (string, string option) Hashtbl.t
  ; ref_attr_cache : (attr, bool) Hashtbl.t
  ; node_attr_cache : (attr, bool) Hashtbl.t
  ; display_property_policies : (attr, display_property_policy option) Hashtbl.t
  ; tag_class_page : (entity_id list, bool) Hashtbl.t
  ; entity_ident : (entity_id, string option) Hashtbl.t
  ; entity_by_id : (entity_id, entity option) Hashtbl.t
  ; sort_keys : (entity_id, value option * string) Hashtbl.t
  ; ref_eavt : (entity_id, entity_id option * entity_id option * entity_id list) Hashtbl.t
  ; many_attrs : (attr, bool) Hashtbl.t
  ; recycled_status : (entity_id, bool) Hashtbl.t
  ; sibling_positions : (entity_id, string option * int) Hashtbl.t
  ; direct_property_scans : (entity_id, direct_property_scan) Hashtbl.t
  ; mutable hidden_eid_pred : (entity_id option -> bool) option
  ; mutable hidden_eid_walk_pred : (entity_id option -> bool) option
  }

let new_batch_cache () : batch_cache =
  { ref_cache = Hashtbl.create 64
  ; attr_schema = Hashtbl.create 63
  ; ident_entity = Hashtbl.create 63
  ; tag_ident_value = Hashtbl.create 63
  ; positioned_meta = Hashtbl.create 31
  ; classes_props = Hashtbl.create 31
  ; display_property_maps = Hashtbl.create 31
  ; ref_summaries = Hashtbl.create 63
  ; title_refs_pages = Hashtbl.create 63
  ; ref_attr_cache = Hashtbl.create 31
  ; node_attr_cache = Hashtbl.create 31
  ; display_property_policies = Hashtbl.create 31
  ; tag_class_page = Hashtbl.create 31
  ; entity_ident = Hashtbl.create 63
  ; entity_by_id = Hashtbl.create 127
  ; sort_keys = Hashtbl.create 63
  ; ref_eavt = Hashtbl.create 256
  ; many_attrs = Hashtbl.create 63
  ; recycled_status = Hashtbl.create 127
  ; sibling_positions = Hashtbl.create 16
  ; direct_property_scans = Hashtbl.create 127
  ; hidden_eid_pred = None
  ; hidden_eid_walk_pred = None }

let ent_of_id ~(cache : batch_cache) (db : db) (id : entity_id) : entity option =
  match Hashtbl.find_opt cache.entity_by_id id with
  | Some e -> e
  | None ->
      let e = Ldb.ent_of_id db id in
      Hashtbl.replace cache.entity_by_id id e;
      e

let ref_ents ~(cache : batch_cache) (e : entity) (a : attr) : entity list =
  List.filter_map (ent_of_id ~cache e.db) (Ldb.ref_ids e a)

let many_attr ~(cache : batch_cache) (db : db) (a : attr) : bool =
  match Hashtbl.find_opt cache.many_attrs a with
  | Some result -> result
  | None ->
      let result = Ldb.many_attr db a in
      Hashtbl.replace cache.many_attrs a result;
      result

(* Recycled status is pure for one immutable render batch. Memoizing the
   recursive parent-chain predicate prevents every repeated property ref
   from reseeking the same ancestors. *)
let rec recycled_loop ~(cache : batch_cache) (seen : Db_reference.IdSet.t)
    (e : entity) : bool =
  if Db_reference.IdSet.mem e.id seen then false
  else
    match Hashtbl.find_opt cache.recycled_status e.id with
    | Some result -> result
    | None ->
        let parent =
          match Ldb.ref_ids e "block/parent" with
          | id :: _ -> ent_of_id ~cache e.db id
          | [] -> None
        in
        let result =
          Ldb.truthy (Ldb.value e "logseq.property/deleted-at")
          ||
          (match parent with
           | Some parent ->
               recycled_loop ~cache (Db_reference.IdSet.add e.id seen) parent
           | None -> false)
        in
        Hashtbl.replace cache.recycled_status e.id result;
        result

let recycled ~(cache : batch_cache) (e : entity) : bool =
  recycled_loop ~cache Db_reference.IdSet.empty e

let entity_ident_of ~(cache : batch_cache) (e : entity) : string option =
  match Hashtbl.find_opt cache.entity_ident e.id with
  | Some i -> i
  | None ->
      let i = Ldb.ident_of e in
      Hashtbl.replace cache.entity_ident e.id i;
      i

(* Export_file.sort_properties with (block/order, block/uuid) memoized
   per entity — the comparator otherwise issues two eavt seeks per
   comparison for every positioned group of every block in the batch *)
let sort_properties_of ~(cache : batch_cache) (props : entity list)
    : entity list =
  let key_of e =
    match Hashtbl.find_opt cache.sort_keys e.id with
    | Some k -> k
    | None ->
        let k =
          ( Ldb.value e "block/order"
          , match Ldb.value e "block/uuid" with
            | Some (Uuid u) -> u
            | _ -> "" )
        in
        Hashtbl.replace cache.sort_keys e.id k;
        k
  in
  List.stable_sort
    (fun a b ->
      let a_order, a_uuid = key_of a in
      let b_order, b_uuid = key_of b in
      match a_order, b_order with
      | None, None -> compare a_uuid b_uuid
      | None, Some _ -> 1
      | Some _, None -> -1
      | Some x, Some y ->
          (match compare x y with 0 -> compare a_uuid b_uuid | c -> c))
    props

let hidden_eid_pred ~(cache : batch_cache) (db : db)
    : entity_id option -> bool =
  match cache.hidden_eid_pred with
  | Some p -> p
  | None ->
      let p = Db_view.hidden_eid_pred db in
      cache.hidden_eid_pred <- Some p;
      p

let hidden_eid_walk_pred ~(cache : batch_cache) (db : db)
    : entity_id option -> bool =
  match cache.hidden_eid_walk_pred with
  | Some p -> p
  | None ->
      let p = Db_view.hidden_eid_walk_pred db in
      cache.hidden_eid_walk_pred <- Some p;
      p

let display_property_map_of ~(cache : batch_cache) (db : db) (p : entity)
    : Wire.t =
  match Hashtbl.find_opt cache.display_property_maps p.id with
  | Some m -> m
  | None ->
      let m = Property_maps.display_property_map db p in
      Hashtbl.replace cache.display_property_maps p.id m;
      m

let ident_entity ~cache (db : db) (a : attr) : entity option =
  match Hashtbl.find_opt cache.ident_entity a with
  | Some e -> e
  | None ->
      let e = entity db (Ident a) in
      Hashtbl.replace cache.ident_entity a e;
      e

let eid_ident_of ~(cache : batch_cache) (db : db) (id : entity_id) : string option =
  match Hashtbl.find_opt cache.entity_ident id with
  | Some i -> i
  | None ->
      let i =
        match eavt_scalar db id "db/ident" with
        | Some (Keyword k) -> Some k
        | _ -> None
      in
      Hashtbl.replace cache.entity_ident id i;
      i

let is_ref_attr ~cache db attr =
  match Hashtbl.find_opt cache.ref_attr_cache attr with
  | Some b -> b
  | None ->
      let b = Ldb.ref_attr db attr in
      Hashtbl.replace cache.ref_attr_cache attr b;
      b

let is_node_attr ~cache db attr =
  match Hashtbl.find_opt cache.node_attr_cache attr with
  | Some b -> b
  | None ->
      let b =
        match ident_entity ~cache db attr with
        | Some p -> Ldb.value p "logseq.property/type" = Some (Keyword "node")
        | None -> false
      in
      Hashtbl.replace cache.node_attr_cache attr b;
      b

let ref_summary_of ~cache db ref_id =
  match Hashtbl.find_opt cache.ref_summaries ref_id with
  | Some plain -> plain
  | None ->
      let plain =
        Plain_value.ref_value_summary
          ~resolved:cache.title_refs_pages
          ~ident_of:(eid_ident_of ~cache db)
          db ref_id
      in
      Hashtbl.replace cache.ref_summaries ref_id plain;
      plain

let property_value_to_plain ~cache db attr value =
  Plain_value.property_value ~cache ~is_ref:is_ref_attr ~is_node:is_node_attr
    ~summary:ref_summary_of db attr value

(* cljs block-revision — missing tx-id reads as 0; non-integer values
   pass through so valid-revision? rejects them downstream *)
let block_revision (db : db) (eid : entity_id) : value =
  match eavt_scalar db eid "block/tx-id" with
  | Some v -> v
  | None -> Int64 0L

(* tag ref ids of an entity — callers that already walked the eavt
   slice pass the collected ids instead of re-seeking *)
let tag_ids_of (db : db) (eid : entity_id) : entity_id list =
  datoms db Eavt ~e:eid ~a:"block/tags" ()
  |> Seq.filter_map (fun (d : datom) ->
       match d.v with Ref id -> Some id | _ -> None)
  |> List.of_seq

let tag_ident_value ~(cache : batch_cache) (db : db) (id : entity_id)
    : value option =
  match Hashtbl.find_opt cache.tag_ident_value id with
  | Some v -> v
  | None ->
      let v = eavt_scalar db id "db/ident" in
      Hashtbl.replace cache.tag_ident_value id v;
      v

let tagged_with_ident ~(cache : batch_cache) (db : db)
    (tag_ids : entity_id list) (tag_ident : string) : bool =
  List.exists
    (fun id -> tag_ident_value ~cache db id = Some (Keyword tag_ident))
    tag_ids

let property_entity ~(cache : batch_cache) (db : db)
    (tag_ids : entity_id list) : bool =
  tagged_with_ident ~cache db tag_ids "logseq.class/Property"

let class_entity ~(cache : batch_cache) (db : db)
    (tag_ids : entity_id list) : bool =
  tagged_with_ident ~cache db tag_ids "logseq.class/Tag"

(* memoized get-block-classes-properties keyed by the tag set — the
   result depends only on the tags (eid just locates them), and a whole
   window of pages typically shares one class hierarchy. No tags means
   no classes, so the entity walks can be skipped entirely *)
let classes_properties_of ~(cache : batch_cache) (db : db)
    (tag_ids : entity_id list) (eid : entity_id)
    : Outliner_property.block_classes_properties =
  match Hashtbl.find_opt cache.classes_props tag_ids with
  | Some cp -> cp
  | None ->
      let cp =
        if tag_ids = [] then
          { Outliner_property.classes = []
          ; all_classes = []
          ; classes_properties = [] }
        else Outliner_property.get_block_classes_properties db eid
      in
      Hashtbl.replace cache.classes_props tag_ids cp;
      cp

let block_has_children (db : db) (block_id : entity_id) : bool =
  match Seq.uncons (datoms db Avet ~a:"block/parent" ~v:(Ref block_id) ()) with
  | Some _ -> true
  | None -> false

let order_list_type_of_value (db : db) (v : value) : string option =
  let label =
    match v with
    | Ref n -> (
        match eavt_scalar db n "block/title" with
        | Some (String s) -> s
        | _ -> "")
    | Int64 n -> (
        match Option.bind (Datascript.Util.int64_to_int n)
                (fun n -> eavt_scalar db n "block/title") with
        | Some (String s) -> s
        | _ -> "")
    | String s -> s
    | Keyword s -> s
    | _ -> ""
  in
  if label = "" then None
  else Some (Unicode.lowercase label)

let canonical_block_excluded_attrs =
  [ "block/children"; "block/properties"; "block/properties-text-values"
  ; "block/path-refs" ]

let canonical_attr (a : attr) : bool =
  (not (List.mem a canonical_block_excluded_attrs))
  &&
  (match String.index_opt a '/' with
   | Some i -> String.sub a 0 i <> "block.temp"
   | None -> true)

(* render-attr-schema — (d/schema db) entry or the attr entity's
   :db/valueType / :db/cardinality *)
let render_attr_schema ~(cache : batch_cache) (db : db) (a : attr)
    : value_type option * cardinality option =
  match Hashtbl.find_opt cache.attr_schema a with
  | Some entry -> entry
  | None ->
      let entry =
        match List.assoc_opt a (Datascript.schema db) with
        | Some sa -> (sa.value_type, Some sa.cardinality)
        | None -> (
            match ident_entity ~cache db a with
            | Some e ->
                let vt =
                  match Ldb.value e "db/valueType" with
                  | Some (Keyword "db.type/ref") -> Some RefType
                  | Some (Keyword _) -> None
                  | _ -> None
                and card =
                  match Ldb.value e "db/cardinality" with
                  | Some (Keyword "db.cardinality/many") -> Some Many
                  | Some _ -> Some One
                  | _ -> None
                in
                (vt, card)
            | None -> (None, None))
      in
      Hashtbl.replace cache.attr_schema a entry;
      entry

(* renderer titles — only resolve through the entity when the stored
   title contains the "[[" id-ref marker *)
let renderer_display_title ?cache (db : db) (title_v : value option)
    (eid : entity_id) : string option =
  match title_v with
  | Some (String s) ->
      if Common_util.str_index_of s "[[" <> None
      then
        (match Ldb.ent_of_id db eid with
         | Some e ->
             (* cljs entity-plus :block/title → get-block-title:
                journals get the formatted title, others get the stored
                title with id refs replaced by title refs *)
             if Ldb.is_journal e then
               (match Ldb.raw_title db e with
                | Some (String t) -> Some t
                | _ -> None)
             else
               Some
                 (Db_content.renderer_title_refs s
                    (match cache with
                     | Some cache -> ref_ents ~cache e "block/refs"
                     | None -> Ldb.ref_ents e "block/refs"))
         | None -> None)
      else Some s
  | _ -> None

(* cljs renderer-raw-title — entity-plus :block/raw-title only when the
   stored title contains "[["; otherwise the stored title as-is *)
let renderer_raw_title (db : db) (title_v : value option)
    (eid : entity_id) : string option =
  match title_v with
  | Some (String s) ->
      if Common_util.str_index_of s "[[" <> None
      then
        (match Ldb.ent_of_id db eid with
         | Some e -> (
             match Ldb.raw_title db e with
             | Some (String t) -> Some t
             | _ -> None)
         | None -> None)
      else Some s
  | _ -> None

(* ---- positioned-property machinery (handler/property.cljs) ---- *)

let render_property_positions = [ "block-left"; "block-right"; "block-below" ]

let render_schema_or_tag_related_property (property_id : string) : bool =
  property_id = "block/tags"
  ||
  (match String.index_opt property_id '/' with
   | Some i ->
       String.sub property_id 0 i = "logseq.property.class"
       || List.mem property_id Db_schema.schema_properties
   | None -> List.mem property_id Db_schema.schema_properties)

(* render-tag-class-page? — entity tagged :logseq.class/Tag or instance.
   A block with no tags can only be the Tag class page itself (idents
   are unique) — skips the class-instance walk entirely *)
(* memoized per tag set — Entity_view.class_instance reads only
   block/tags plus the classes' parent chains, so a whole window of
   same-class pages shares one result. The logseq.class/Tag self-check
   stays per-block. *)
let has_ref_datom (db : db) (id : entity_id) (a : attr) (target : entity_id) :
    bool =
  Option.is_some (find_datom db Eavt ~e:id ~a ~v:(Ref target) ())

let ref_ids_rev (db : db) (id : entity_id) (a : attr) acc =
  Seq.fold_left
    (fun acc (d : datom) ->
      match d.v with Ref target -> target :: acc | _ -> acc)
    acc (datoms db Eavt ~e:id ~a ())

(* Class membership only needs the direct tag ids, the identifying tag-class
   datom, and bounded class-extends walks. Materializing every block and tag
   entity here forced a storage-backed entity probe plus slice decode for each
   rendered block. *)
let class_tag_membership (db : db) ~(class_id : entity_id)
    ~(tag_ids : entity_id list) : bool =
  if List.mem class_id tag_ids then true
  else
    let class_tags =
      List.filter
        (fun id -> has_ref_datom db id "block/tags" class_id)
        tag_ids
    in
    let seen = Hashtbl.create 17 in
    let rec loop stack =
      match stack with
      | [] -> false
      | id :: rest ->
          if Hashtbl.mem seen id then loop rest
          else begin
            Hashtbl.replace seen id ();
            if id = class_id then true
            else
              loop
                (ref_ids_rev db id "logseq.property.class/extends" rest)
          end
    in
    loop class_tags

let render_tag_class_page ~(cache : batch_cache) (db : db)
    ~(tag_ids : entity_id list) ~(block_id : entity_id) : bool =
  match ident_entity ~cache db "logseq.class/Tag" with
  | Some tag when tag.id = block_id -> true
  | Some tag ->
      if tag_ids = [] then false
      else
        let key = List.sort_uniq compare tag_ids in
        (match Hashtbl.find_opt cache.tag_class_page key with
         | Some b -> b
         | None ->
             let r = class_tag_membership db ~class_id:tag.id ~tag_ids in
             Hashtbl.replace cache.tag_class_page key r;
             r)
  | None -> false

(* cljs direct-block-property-ids — db-property/property?; callers in
   an eavt walk pass their own collected ids, standalone callers use
   this bounded walk *)
let direct_block_property_ids (db : db) (block_id : entity_id) : string list =
  datoms db Eavt ~e:block_id ()
  |> Seq.filter_map (fun (d : datom) ->
       if Db_property.property d.a then Some d.a else None)
  |> List.of_seq
  |> List.sort_uniq String.compare

(* Property rendering has two historically different property predicates:
   positioned properties use db-property/property?, while display rows use
   worker-plain's db-property-pred. Keep both filtered views but produce them
   in one bounded entity scan; render batches repeatedly read the same block
   through all three property paths. *)
let scan_direct_block_properties (db : db) (block_id : entity_id)
    : direct_property_scan =
  let db_rev, plain_rev =
    fold_datoms
      (fun (db_rev, plain_rev) (d : datom) ->
        let db_rev =
          if Db_property.property d.a then d :: db_rev else db_rev
        in
        let plain_rev =
          if Plain_value.db_property_pred d.a then d :: plain_rev else plain_rev
        in
        db_rev, plain_rev)
      ([], []) db Eavt ~e:block_id ()
  in
  { db_property_datoms = List.rev db_rev
  ; plain_property_datoms = List.rev plain_rev
  }

let cached_direct_block_properties ~(cache : batch_cache) (db : db)
    (block_id : entity_id) : direct_property_scan =
  match Hashtbl.find_opt cache.direct_property_scans block_id with
  | Some scan -> scan
  | None ->
      let scan = scan_direct_block_properties db block_id in
      Hashtbl.replace cache.direct_property_scans block_id scan;
      scan

let direct_plain_property_datoms ?cache (db : db) (block_id : entity_id)
    : datom list =
  match cache with
  | Some cache ->
      (cached_direct_block_properties ~cache db block_id).plain_property_datoms
  | None ->
      (scan_direct_block_properties db block_id).plain_property_datoms

(* Positioned-property rendering needs both the direct property id set and
   the first direct value for each of those properties.  Collect both from
   the shared bounded entity scan instead of re-seeking the entity once per
   property. *)
let direct_block_property_lookup ?cache (db : db) (block_id : entity_id)
    : string list * (attr -> value option) =
  let scan =
    match cache with
    | Some cache -> cached_direct_block_properties ~cache db block_id
    | None -> scan_direct_block_properties db block_id
  in
  let values = Hashtbl.create 8 in
  List.iter
    (fun (d : datom) ->
      if not (Hashtbl.mem values d.a) then Hashtbl.add values d.a d.v)
    scan.db_property_datoms;
  let ids =
    Hashtbl.fold (fun a _ acc -> a :: acc) values []
    |> List.sort_uniq String.compare
  in
  ids, (fun a -> Hashtbl.find_opt values a)

let property_has_closed_values ~(cache : batch_cache) (property : entity) : bool =
  ref_ents ~cache property "block/_closed-value-property"
  |> List.exists (fun e -> not (Ldb.recycled e))

let render_bottom_position_property ~(cache : batch_cache) (property : entity) : bool =
  let property_type =
    match Ldb.value property "logseq.property/type" with
    | Some (Keyword k) | Some (String k) -> k
    | _ -> ""
  in
  let node_many =
    property_type = "node"
    && (match Ldb.value property "db/cardinality" with
        | Some (Keyword "db.cardinality/many") -> true
        | _ -> false)
  in
  let ident =
    match Ldb.ident_of property with Some i -> i | None -> ""
  in
  property_type <> "url" && property_type <> "asset"
  && (node_many || property_type <> "default"
      || property_has_closed_values ~cache property)
  && not (render_schema_or_tag_related_property ident)

let render_property_position ~(cache : batch_cache) (property : entity) : string =
  match
    Ldb.value property "logseq.property/ui-position"
  with
  | Some (Keyword k | String k)
    when List.mem k ("properties" :: render_property_positions) -> k
  | _ ->
      if render_bottom_position_property ~cache property then "block-below"
      else "properties"

let positioned_property_meta ~(cache : batch_cache) (db : db)
    (property_id : string)
    : (entity * string * bool * bool * bool * bool) option =
  match Hashtbl.find_opt cache.positioned_meta property_id with
  | Some meta -> meta
  | None ->
      let meta =
        match ident_entity ~cache db property_id with
        | None -> None
        | Some property ->
            Some
              ( property
              , render_property_position ~cache property
              , Ldb.value property "logseq.property/public?" <> Some (Bool false)
              , Ldb.value property "logseq.property/hide?" = Some (Bool true)
              , Ldb.value property "logseq.property/hide-empty-value"
                = Some (Bool true)
              , Option.is_some (Ldb.value property "logseq.property/default-value")
                || Option.is_some
                     (Ldb.value property "logseq.property/scalar-default-value") )
      in
      Hashtbl.replace cache.positioned_meta property_id meta;
      meta

(* the property's ui-position comes straight from its meta, so a
   property positions at exactly one slot — one direct-value lookup
   instead of a seek per candidate position *)
let render_positioned_property ~(cache : batch_cache) db ~(class_page : bool)
    ~(direct_value : attr -> value option) (property_id : string)
    (allow_empty_block_below : bool) : string option =
  match positioned_property_meta ~cache db property_id with
  | None -> None
  | Some (_, property_position, public_, hide, hide_empty, default_) ->
      if not (List.mem property_position render_property_positions)
      then None
      else
        let property_value = direct_value property_id in
        let empty_value = property_value = None && not default_ in
        if
          public_
          && not (hide_empty && empty_value)
          && not hide
          && not
               (property_position = "block-below"
                && property_value = None
                && (not allow_empty_block_below)
                && not class_page)
        then Some property_position
        else None

let block_positioned_property_idents_by_position ~(cache : batch_cache)
    (db : db) ~(tag_ids : entity_id list) ~(own_property_ids : string list)
    ~(direct_value : attr -> value option)
    (block_id : entity_id) : (string * string list) list =
  let class_page = render_tag_class_page ~cache ~tag_ids ~block_id db in
  let classes_properties =
    if class_page then []
    else
      (classes_properties_of ~cache db tag_ids block_id)
        .classes_properties
  in
  let classes_property_ids_set =
    List.filter_map (entity_ident_of ~cache) classes_properties
  in
  let property_ids =
    if class_page then own_property_ids
    else
      List.sort_uniq String.compare
        (own_property_ids @ classes_property_ids_set)
  in
  let grouped =
    List.filter_map
      (fun property_id ->
        render_positioned_property ~cache ~class_page ~direct_value db property_id
          (List.mem property_id classes_property_ids_set)
        |> Option.map (fun pos -> (pos, property_id)))
      property_ids
  in
  (* group-by position, sort entities by db-property/sort-properties *)
  List.filter_map
      (fun position ->
        let idents =
          List.filter_map (fun (p, id) -> if p = position then Some id else None)
            grouped
        in
        match idents with
        | [] -> None
        | _ ->
            let ents =
              List.filter_map
                (fun id -> ident_entity ~cache db id)
                idents
              |> sort_properties_of ~cache
            in
            Some
              ( position
              , List.filter_map (entity_ident_of ~cache) ents ))
      render_property_positions

(* common-initial-data/get-block-refs-count with the cljs limit —
   None once the count would exceed the bound *)
let reverse_ids db attr id =
  Seq.map (fun (d : datom) -> d.e)
    (datoms db Avet ~a:attr ~v:(Ref id) ())

let block_refs_count_small_sample_limit = 16

let block_refs_count_bounded ~(cache : batch_cache) (db : db) ~lookup_reverse
    ~(is_class : bool) ~(entity_ident : attr option)
    ~(forward_aliases : entity_id list)
    (id : entity_id) (limit : int) : int option =
  let backward_aliases = List.of_seq (lookup_reverse "block/alias" id) in
  let alias_ids = List.sort_uniq compare (forward_aliases @ backward_aliases) in
  let with_alias = id :: List.filter (( <> ) id) alias_ids in
  let make_hidden_ref ?(use_avet_fast = true) hidden_eid =
    Db_view.hidden_ref_id_pred_with db id
      ~hidden_eid ~is_class ~entity_ident
      ~alias_ids
      ~ref_eavt:cache.ref_eavt ~use_avet_fast ()
  in
  let exception Over_limit in
  let count_visible hidden_ref rows =
    List.fold_left
      (fun n source_id ->
        if n > limit then raise Over_limit
        else if hidden_ref (Some source_id) then n
        else n + 1)
      0 rows
  in
  (* Preparing the AVET exclusion/hidden tables costs several storage seeks
     even when only one or two reverse references exist. Sample the bounded
     reverse rows first; small batches use the lazy ancestor walk, while
     larger batches keep the batch-optimized tables. *)
  let exception Sample_overflow in
  let sample =
    let rows = ref [] and count = ref 0 in
    try
      List.iter
        (fun alias_id ->
          Seq.iter
            (fun source_id ->
              incr count;
              if !count > block_refs_count_small_sample_limit then
                raise_notrace Sample_overflow
              else rows := source_id :: !rows)
            (lookup_reverse "block/refs" alias_id))
        with_alias;
      Ok (List.rev !rows)
    with Sample_overflow -> Error ()
  in
  try
    match sample with
    | Ok rows ->
        let hidden_ref =
          make_hidden_ref ~use_avet_fast:false (hidden_eid_walk_pred ~cache db)
        in
        let total = count_visible hidden_ref rows in
        if total > limit then None else Some total
    | Error () ->
        let hidden_ref = make_hidden_ref (hidden_eid_pred ~cache db) in
        let total =
          List.fold_left
            (fun total alias_id ->
              Seq.fold_left
                (fun n source_id ->
                  if n > limit then raise Over_limit
                  else if hidden_ref (Some source_id) then n
                  else n + 1)
                total
                (lookup_reverse "block/refs" alias_id))
            0 with_alias
        in
        if total > limit then None else Some total
  with Over_limit -> None

let block_refs_count_scan_limit = 500

let block_refs_count ~(cache : batch_cache) (db : db)
    ?(lookup_reverse = reverse_ids db)
    ~(tag_ids : entity_id list) ~(ident_v : value option)
    ~(alias_ids : entity_id list)
    (block_id : entity_id) : int option =
  let entity_ident =
    match ident_v with Some (Keyword a) -> Some a | _ -> None
  in
  if property_entity ~cache db tag_ids then Some 0
  else if class_entity ~cache db tag_ids then Some 0
  else
    (* Sampling below already handles empty reverse-reference slices. The
       adaptive small-batch path made the old is_empty preflight redundant:
       it repeated the same storage seeks before counting. *)
    block_refs_count_bounded ~cache db ~lookup_reverse ~is_class:false ~entity_ident
      ~forward_aliases:alias_ids block_id
      block_refs_count_scan_limit

(* inline-ref-attr? — :block/refs only when titles need id-ref
   replacement *)
let inline_ref_attr (a : attr) (replace_id_refs : bool) : bool =
  a <> "block/refs" || replace_id_refs

(* canonical-block — the whole eavt slice as a row map *)
let canonical_block ~(cache : batch_cache) (db : db)
    (block : entity) : Wire.t =
  let entity_id = block.id in
  (* single eavt walk: collects the scalar datoms, tag ref ids and own
     property ids alongside the attr map — the cljs original issues ~10
     separate bounded seeks per block here (uuid/tx-id/title ×3 reads,
     order-list-type, tags ×3, a second full eavt pass for property
     ids); on storage-backed indexes each is a real read *)
  let tbl : (Wire.t, Wire.t) Hashtbl.t = Hashtbl.create 17 in
  let many_tbl : (Wire.t, Wire.t list ref) Hashtbl.t = Hashtbl.create 7 in
  let key_order = ref [ Wire.keyword "db/id" ] in
  Hashtbl.replace tbl (Wire.keyword "db/id") (Wire.Int entity_id);
  let uuid_v = ref None
  and tx_v = ref None
  and title_v = ref None
  and order_list_v = ref None
  and tag_ids = ref []
  and own_property_ids = ref []
  and pending_refs = ref []
  and ident_v = ref None
  and alias_ids = ref []
  and attr_first : (attr, value) Hashtbl.t = Hashtbl.create 17 in
  let emit_attr (d : datom) =
    let vt, card = render_attr_schema ~cache db d.a in
    let value =
      match vt with
      | Some RefType -> (
          (* shallow-ref-identity -> wire map *)
          let node =
            match d.v with
            | Ref id -> Some id
            | Int64 id -> Datascript.Util.int64_to_int id
            | _ -> None
          in
          match node with
          | Some ref_id ->
              let pairs =
                Block_breadcrumb.shallow_ref_identity
                  ~cache:cache.ref_cache
                  ~attr:d.a
                  db (Entity_view.of_pulled (Entity_view.pulled_stub ref_id))
              in
              Wire.Map
                (List.map
                   (fun (a, v) -> (Wire.keyword a, Ds_wire.transit_of_value v))
                   pairs)
          | None -> Ds_wire.transit_of_value d.v)
      | _ -> Ds_wire.transit_of_value d.v
    in
    let key = Wire.keyword d.a in
    match card with
    | Some Many -> (
        match Hashtbl.find_opt many_tbl key with
        | Some vals -> vals := value :: !vals
        | None ->
            key_order := key :: !key_order;
            Hashtbl.replace many_tbl key (ref [ value ]))
    | _ ->
        if not (Hashtbl.mem tbl key || Hashtbl.mem many_tbl key)
        then key_order := key :: !key_order;
        (match Hashtbl.find_opt many_tbl key with
         | Some vals -> vals := value :: !vals
         | None -> Hashtbl.replace tbl key value)
  in
  datoms db Eavt ~e:entity_id ()
  |> Seq.iter (fun (d : datom) ->
       (match d.a with
        | "block/uuid" -> uuid_v := Some d.v
        | "block/tx-id" -> tx_v := Some d.v
        | "block/title" -> title_v := Some d.v
        | "logseq.property/order-list-type" -> order_list_v := Some d.v
        | "db/ident" -> ident_v := Some d.v
        | "block/alias" -> (
            match d.v with
            | Ref id -> alias_ids := id :: !alias_ids
            | _ -> ())
        | "block/tags" -> (
            match d.v with
            | Ref id -> tag_ids := id :: !tag_ids
            | _ -> ())
        | _ -> ());
       if Db_property.property d.a then
         own_property_ids := d.a :: !own_property_ids;
       if not (Hashtbl.mem attr_first d.a) then
         Hashtbl.replace attr_first d.a d.v;
       if canonical_attr d.a then
         if d.a = "block/refs" then
           pending_refs := d :: !pending_refs
         else emit_attr d);
  let tag_ids = !tag_ids in
  let own_property_ids =
    List.sort_uniq String.compare !own_property_ids
  in
  let block_uuid =
    match !uuid_v with
    | Some (Uuid u) -> Some u
    | _ -> None
  in
  let block_tx_id =
    match !tx_v with Some v -> v | None -> Int64 0L
  in
  let stored_title = !title_v in
  let replace_id_refs =
    match stored_title with
    | Some (String s) -> Common_util.str_index_of s "[[" <> None
    | _ -> false
  in
  (* :block/refs is inlined only for titles containing id refs; the
     datoms were withheld during the fold because refs sort before
     title in eavt order *)
  if replace_id_refs then
    List.iter emit_attr (List.rev !pending_refs);
  let raw_title = renderer_raw_title db stored_title entity_id in
  let display_title = renderer_display_title ~cache db stored_title entity_id in
  let order_list_type =
    match !order_list_v with
    | Some v -> order_list_type_of_value db v
    | None -> None
  in
  (match block_uuid with
   | Some _ -> ()
   | None ->
       fail_render_read "Invalid canonical block UUID"
         [ (Wire.keyword "db-id", Wire.Int entity_id) ]);
  if not (valid_revision block_tx_id) then
    fail_render_read "Invalid canonical block transaction ID"
      [ (Wire.keyword "db-id", Wire.Int entity_id)
      ; (Wire.keyword "block-uuid", Wire.Uuid (Option.value block_uuid ~default:""))
      ; (Wire.keyword "block-tx-id", Ds_wire.transit_of_value block_tx_id) ];
  let block_tx_id =
    match block_tx_id with Int64 n -> n | _ -> assert false
  in
  let attrs =
    List.rev_map
      (fun key ->
        match Hashtbl.find_opt many_tbl key with
        | Some vals -> (key, Wire.Array (List.rev !vals))
        | None -> (key, Hashtbl.find tbl key))
      !key_order
  in
  (* cljs assoc semantics: later keys replace earlier ones *)
  let assoc key value map = (key, value) :: List.remove_assoc key map in
  let refs_count =
    match block_refs_count ~cache ~tag_ids ~ident_v:!ident_v
            ~alias_ids:!alias_ids db entity_id with
    | Some n -> Wire.Int n
    | None -> Wire.Nil
  in
  let has_children = Wire.Bool (block_has_children db entity_id) in
  let class_idents =
    Wire.Set
      (List.map Wire.keyword
         ((classes_properties_of ~cache db tag_ids entity_id)
            .classes_properties
          |> List.filter_map (entity_ident_of ~cache)
          |> List.sort_uniq String.compare))
  in
  let positioned =
    Wire.Map
      (List.map
         (fun (position, idents) ->
           ( Wire.keyword position
           , Wire.Array
               (List.filter_map
                  (fun ident ->
                    match ident_entity ~cache db ident with
                    | Some p ->
                        Some (display_property_map_of ~cache db p)
                    | None -> None)
                  idents) ))
         (block_positioned_property_idents_by_position ~cache
            ~tag_ids ~own_property_ids
            ~direct_value:(Hashtbl.find_opt attr_first) db entity_id))
  in
  let block' =
    assoc (Wire.keyword "block/tx-id") (Ds_wire.wire_int64 block_tx_id)
      (assoc
         (Wire.keyword "block.temp/refs-count") refs_count
         (assoc
            (Wire.keyword "block.temp/has-children?") has_children
            (assoc
               (Wire.keyword "block.temp/class-property-idents") class_idents
               (assoc
                  (Wire.keyword "block.temp/positioned-properties") positioned
                  attrs))))
  in
  (* view-for + no sort-groups-desc? -> default true *)
  let block' =
    if
      List.mem_assoc (Wire.keyword "logseq.property/view-for") block'
      && not (List.mem_assoc (Wire.keyword "logseq.property.view/sort-groups-desc?") block')
    then assoc (Wire.keyword "logseq.property.view/sort-groups-desc?") (Wire.Bool true) block'
    else block'
  in
  let block' =
    if property_entity ~cache db tag_ids then
      let closed_values =
        match
          List.find_opt
            (fun (k, _) -> k = Wire.keyword "property/closed-values")
            (match Property_maps.display_property_map db block with
             | Wire.Map kvs -> kvs
             | _ -> [])
        with
        | Some (_, v) -> v
        | None -> Wire.Array []
      in
      assoc (Wire.keyword "property/closed-values") closed_values block'
    else block'
  in
  let block' =
    match raw_title with
    | Some t -> assoc (Wire.keyword "block/raw-title") (Wire.String t) block'
    | None -> block'
  in
  let block' =
    match display_title with
    | Some t -> assoc (Wire.keyword "block/title") (Wire.String t) block'
    | None -> block'
  in
  let block' =
    match order_list_type with
    | Some lt ->
        assoc
          (Wire.keyword "block.temp/order-list-index")
          (match Plain_value.order_list_index ~positions:cache.sibling_positions block lt with
           | Some w -> w
           | None -> Wire.Nil)
          block'
    | None -> block'
  in
  Wire.Map block'

(* canonical-blocks — {:basis-rev :groups :blocks} *)
let canonical_blocks (db : db) ?cache (block_uuids : Wire.t list) : Wire.t =
  let requested =
    List.filter_map
      (fun w ->
        match w with
        | Wire.Uuid u -> (
            match entity db (Lookup_ref ("block/uuid", Uuid u)) with
            | Some e -> Some (u, e)
            | None -> None)
        | _ ->
            fail_render_read "Invalid canonical block UUID" [])
      block_uuids
  in
  let cache = match cache with Some c -> c | None -> new_batch_cache () in
  let groups =
    List.map
      (fun (u, _) ->
        (Wire.Uuid u, Wire.Set [ Wire.Uuid u ]))
      requested
  in
  let blocks =
    List.map
      (fun (u, e) -> (Wire.Uuid u, canonical_block ~cache db e))
      requested
  in
  Wire.Map
    [ (Wire.keyword "basis-rev", Wire.Int (render_basis_rev db))
    ; (Wire.keyword "groups", Wire.Map groups)
    ; (Wire.keyword "blocks", Wire.Map blocks) ]

let wire_canonical_blocks () =
  Sync_deps.canonical_blocks_fn :=
    Some (fun db block_uuids -> canonical_blocks db block_uuids)

let init () =
  wire_canonical_blocks ()
