(* frontend.worker.handler.property — the display-properties machinery
   shared by :thread-api/get-blocks and the :block-display-properties /
   page-display render resources.

   Rows are Wire.t maps throughout: property values are produced by
   Plain_value.attribute_value_to_plain, so ref values are the
   `{:db/id :block/uuid ...}` summary maps the cljs
   worker-plain/attribute-value->plain produces. *)

open Datascript

let field k v = (Wire.keyword k, v)

(* entity-tagged-with? — match cljs by-ident lookup, not deep
   class-instance resolution *)
let entity_tagged_with ?cache (e : entity) (tag_ident : string) : bool =
  let tag =
    match cache with
    | Some cache -> Render_snapshot.ident_entity ~cache e.db tag_ident
    | None -> entity e.db (Ident tag_ident)
  in
  match tag with
  | Some tag ->
      (* Existence filtering cannot change this identity test: a matching
         target id is the already-existing [tag] entity itself. Scan the
         bounded owner/attribute slice directly and accept legacy numeric
         refs instead of resolving every referenced tag entity. *)
      datoms e.db Eavt ~e:e.id ~a:"block/tags" ()
      |> Seq.exists (fun (d : datom) -> Db_reference.entid d.v = Some tag.id)
  | None -> false

(* display-property-value — worker-plain/attribute-value->plain *)
let display_property_value = Plain_value.attribute_value_to_plain

let tag_ids_from_datoms (all_datoms : datom list) : entity_id list =
  List.filter_map (fun (d : datom) ->
    if d.a = "block/tags" then
      Db_reference.entid d.v
    else None) all_datoms

let plain_property_datoms ?cache ?all_datoms db id =
  match all_datoms with
  | Some ds -> List.filter (fun (d : datom) -> Plain_value.db_property_pred d.a) ds
  | None -> Render_snapshot.direct_plain_property_datoms ?cache db id

(* display-properties-for-block — {ident -> value}; cardinality many
   collects into a set. The enable-bidirectional? patch applies only to
   Tag-tagged non-built-in blocks. *)
let display_properties_for_block ?cache ?all_datoms db (block : entity) : (Wire.t * Wire.t) list =
  let display_property_value = match cache with
    | None -> display_property_value db
    | Some cache -> Render_snapshot.property_value_to_plain ~cache db in
  let many_attr = match cache with
    | None -> Ldb.many_attr db
    | Some cache -> Render_snapshot.many_attr ~cache db in
  let props =
    List.fold_left
         (fun acc (d : datom) ->
           let v = display_property_value d.a d.v in
           if many_attr d.a then
             match Plain_value.map_get d.a acc with
             | Some (Wire.Set vs) -> Plain_value.assoc d.a (Wire.Set (v :: vs)) acc
             | _ -> Plain_value.assoc d.a (Wire.Set [ v ]) acc
           else Plain_value.assoc d.a v acc)
         []
         (plain_property_datoms ?cache ?all_datoms db block.id)
  in
  let props =
    List.map
      (function
        | (Wire.Keyword _ as key, Wire.Set vs) -> (key, Wire.Set (List.rev vs))
        | pair -> pair)
      props
  in
  let is_tag =
    match all_datoms, cache with
    | Some ds, Some cache -> Render_snapshot.class_entity ~cache db (tag_ids_from_datoms ds)
    | _ -> entity_tagged_with ?cache block "logseq.class/Tag"
  in
  if is_tag && not (Ldb.built_in block) then
    match Plain_value.map_get "logseq.property.class/enable-bidirectional?" props with
    | None ->
        Plain_value.assoc "logseq.property.class/enable-bidirectional?"
          (Wire.Bool false) props
    | Some _ -> props
  else props

(* ---- recycled-entity-value helpers ---- *)

(* entity-ref-value? — a wire map carrying :db/id or :block/uuid *)
let entity_ref_value (v : Wire.t) : bool =
  match v with
  | Wire.Map kvs ->
      List.exists
        (fun (k, _) -> k = Wire.keyword "db/id" || k = Wire.keyword "block/uuid")
        kvs
  | _ -> false

let entity_of_ref_wire ~cache db (v : Wire.t) : entity option =
  match v with
  | Wire.Map kvs -> (
      let get k = List.assoc_opt (Wire.keyword k) kvs in
      match get "db/id" with
      | Some (Wire.Int id) -> Render_snapshot.ent_of_id ~cache db id
      | _ -> (
          match get "block/uuid" with
          | Some (Wire.Uuid u) -> entity db (Lookup_ref ("block/uuid", Uuid u))
          | _ -> None))
  | _ -> None

(* contains-recycled-entity-value? *)
let rec contains_recycled_entity_value ~cache db (v : Wire.t) : bool =
  if entity_ref_value v then
    match entity_of_ref_wire ~cache db v with
    | Some e -> Render_snapshot.recycled ~cache e
    | None -> false
  else
    match v with
    | Wire.Set xs | Wire.Array xs | Wire.List xs ->
        List.exists
          (fun item ->
            entity_ref_value item && contains_recycled_entity_value ~cache db item)
          xs
    | _ -> false

(* filter-recycled-entity-values — nil when the value itself is recycled;
   coll members that resolve to recycled entities are dropped *)
let filter_recycled_entity_values ~cache db (v : Wire.t) : Wire.t option =
  let active item =
    (not (entity_ref_value item))
    ||
    match entity_of_ref_wire ~cache db item with
    | Some e -> not (Render_snapshot.recycled ~cache e)
    | _ -> true
  in
  match v with
  | _ when entity_ref_value v -> (
      match entity_of_ref_wire ~cache db v with
      | Some e when Render_snapshot.recycled ~cache e -> None
      | _ -> Some v)
  | Wire.Set xs -> (
      let kept = List.filter active xs in
      match kept with [] -> None | _ -> Some (Wire.Set kept))
  | Wire.Array xs -> (
      let kept = List.filter active xs in
      match kept with [] -> None | _ -> Some (Wire.Array kept))
  | Wire.List xs -> (
      let kept = List.filter active xs in
      match kept with [] -> None | _ -> Some (Wire.List kept))
  | _ -> Some v

(* sanitize-property-values-for-display — (filtered props, idents whose
   values were recycled-only) *)
let sanitize_property_values_for_display ~cache db
    (properties : (Wire.t * Wire.t) list) : (Wire.t * Wire.t) list * string list =
  let properties, recycled_only_rev =
    List.fold_left
      (fun (props, recycled_only) (k, property_value) ->
        let ident = match k with Wire.Keyword s -> s | _ -> "" in
        match filter_recycled_entity_values ~cache db property_value with
        | Some v -> (Plain_value.assoc ident v props, recycled_only)
        | None ->
            if contains_recycled_entity_value ~cache db property_value then
              (Plain_value.assoc ident Wire.Nil props, ident :: recycled_only)
            else (props, recycled_only))
      ([], []) properties
  in
  (properties, List.rev recycled_only_rev)

let display_property_map ~cache db (property_id : string) : Wire.t option =
  Option.map (Render_snapshot.display_property_map_of ~cache db)
    (Render_snapshot.ident_entity ~cache db property_id)

(* Only text blocks owned by this property form an editable outline.
   Following the children of a node reference could pull in an entire page. *)
let text_outline ~cache db (property : entity) value =
  let rec descend (block : entity) summary =
    let summary =
      match Ldb.ref_ids block "block/tags" with
      | [] -> summary
      | ids ->
          let tags = List.map (fun id ->
              Render_snapshot.property_value_to_plain ~cache db "block/tags" (Ref id)) ids in
          Wire.Map (Plain_value.assoc "block/tags" (Wire.Array tags) (Wire.as_map summary))
    in
    let children = Ldb.get_children block |> List.filter_map (fun child ->
      if Ldb.truthy (Ldb.value child "logseq.property/deleted-at") then None
      else Some (descend child (Plain_value.ref_value_summary db child.id))) in
    match children with
    | [] -> summary
    | _ ->
        let fields = field "block/children" (Wire.Array children) :: Wire.as_map summary in
        if Ldb.truthy (Ldb.value block "block/collapsed?") then
          Wire.Map (field "block/collapsed?" (Wire.Bool true) :: fields)
        else Wire.Map fields
  in
  let root summary =
    match Plain_value.ref_db_id summary with
    | Some (Wire.Int id) ->
        (match Ldb.ent_of_id db id with
         | Some block when List.mem property.id (Ldb.ref_ids block "logseq.property/created-from-property")
                           && not (Ldb.truthy (Ldb.value block "block/name")) ->
             let summary = match Ldb.value block "block/order" with
               | Some (String order) -> Wire.Map (field "block/order" (Wire.String order) :: Wire.as_map summary)
               | _ -> summary in
             descend block summary
         | _ -> summary)
    | _ -> summary
  in
  match value with
  | Wire.Set vs -> Wire.Set (List.map root vs)
  | Wire.Array vs -> Wire.Array (List.map root vs)
  | Wire.List vs -> Wire.List (List.map root vs)
  | single -> root single

(* display-property-row — {:property-id :property :value}; nil when the
   property entity is missing *)
let display_property_row ~cache db (property_id : string) (value : Wire.t) :
    Wire.t option =
  match display_property_map ~cache db property_id with
  | Some property ->
      let value = match Render_snapshot.ident_entity ~cache db property_id with
        | Some definition when value <> Wire.Nil
            && Ldb.value definition "logseq.property/type" = Some (Keyword "default")
            && property_id <> "logseq.property/default-value" ->
            text_outline ~cache db definition value
        | _ -> value in
      Some
        (Wire.Map
           [ field "property-id" (Wire.keyword property_id)
           ; field "property" property
           ; field "value" value ])
  | None -> None

(* sort-display-property-pairs — [ident value] pairs sorted by
   db-property/sort-properties on their entities *)
let sort_display_property_pairs ~cache db (pairs : (string * Wire.t) list) :
    Wire.t list =
  List.filter_map (fun (id, _) -> Render_snapshot.ident_entity ~cache db id) pairs
  |> Render_snapshot.sort_properties_of ~cache
  |> List.filter_map (fun (p : entity) ->
         match Render_snapshot.entity_ident_of ~cache p with
         | Some ident -> (
             match List.assoc_opt ident pairs with
             | Some v -> display_property_row ~cache db ident v
             | None -> None)
         | None -> None)

(* block-class-properties — delegates to
   outliner-property/get-block-classes-properties like cljs *)
let block_class_properties ?cache db (block : entity) :
    Outliner_property.block_classes_properties =
  match cache with
  | None -> Outliner_property.get_block_classes_properties db block.id
  | Some cache ->
      Render_snapshot.classes_properties_of ~cache db
        (Render_snapshot.tag_ids_of db block.id) block.id

(* block-property-keys — own direct property idents ++ class property
   idents, in encounter order *)
let block_property_keys ?cache ?all_datoms db (block : entity) : attr list =
  let own_keys =
    plain_property_datoms ?cache ?all_datoms db block.id
    |> List.map (fun (d : datom) -> d.a)
    |> List.sort_uniq String.compare
  in
  let class_keys =
    let cp = match all_datoms, cache with
      | Some ds, Some cache ->
          Render_snapshot.classes_properties_of ~cache db (tag_ids_from_datoms ds) block.id
      | _ -> block_class_properties ?cache db block in
    cp.classes_properties
    |> List.filter_map Ldb.ident_of
  in
  let seen = Hashtbl.create 15 in
  List.filter
    (fun a ->
      if Hashtbl.mem seen a then false
      else begin
        Hashtbl.replace seen a ();
        true
      end)
    (own_keys @ class_keys)

let property_with_other_position ?cache (_block : entity) (property : entity) : bool =
  let cache =
    match cache with
    | Some cache -> cache
    | None -> Render_snapshot.new_batch_cache ()
  in
  Render_snapshot.render_property_position ~cache property <> "properties"

let property_policy ~(cache : Render_snapshot.batch_cache) db ident =
  match Hashtbl.find_opt cache.display_property_policies ident with
  | Some policy -> policy
  | None ->
      let policy =
        Render_snapshot.ident_entity ~cache db ident
        |> Option.map (fun property ->
          { Render_snapshot.private_builtin =
              not (Ldb.public_built_in_property property) && Ldb.built_in property
          ; in_panel = not (property_with_other_position ~cache property property)
          ; hidden = Ldb.truthy (Ldb.value property "logseq.property/hide?")
          ; hide_empty = Ldb.truthy (Ldb.value property "logseq.property/hide-empty-value") })
      in
      Hashtbl.add cache.display_property_policies ident policy;
      policy

(* display-properties — {:full-properties :hidden-properties
   :description-property :class-properties-property} *)
let display_properties ?(cache = Render_snapshot.new_batch_cache ()) db
    (block : entity) ~(gallery_view : bool)
    ~(page_title : bool) ~(tag_dialog : bool)
    ~(publishing : bool) ~(state_hide_empty_properties : bool)
    ~(show_empty_and_hidden_properties : bool) : Wire.t =
  let page_properties_area =
    (page_title || tag_dialog)
    && (entity_tagged_with block "logseq.class/Page"
        || entity_tagged_with block "logseq.class/Tag"
        || entity_tagged_with block "logseq.class/Property"
        || entity_tagged_with block "logseq.class/Journal")
  in
  let properties_kvs = display_properties_for_block ~cache db block in
  let properties, recycled_only_property_ids =
    sanitize_property_values_for_display ~cache db properties_kvs
  in
  let get_prop ident =
    match Plain_value.map_get ident properties with
    | Some v -> v
    | None -> Wire.Nil
  in
  let remove_built_in_or_other_position_properties
      (property_pairs : (string * Wire.t) list) show_in_hidden_properties =
    List.filter
      (fun (id, _v) ->
        not
          (id = "block/tags"
           ||
           match property_policy ~cache db id with
           | Some policy ->
               policy.private_builtin
               || ((not page_properties_area)
                   && (not show_empty_and_hidden_properties)
                   && (not show_in_hidden_properties)
                   && not policy.in_panel)
               || (gallery_view && id = "logseq.property.class/properties")
           | None -> false))
      property_pairs
  in
  let { Outliner_property.all_classes; classes_properties; _ } =
    block_class_properties ~cache db block
  in
  let classes_properties_set =
    List.filter_map Ldb.ident_of classes_properties
  in
  let prop_ident_of_key = function Wire.Keyword s -> s | _ -> "" in
  let block_own_properties =
    List.filter
      (fun (k, _) ->
        let id = prop_ident_of_key k in
        (not (List.mem id recycled_only_property_ids))
        && not (List.mem id classes_properties_set))
      properties
  in
  (* Upstream hide-empty checks use nil? on the value in the properties
     map. Existing blank values and empty placeholders are non-nil there,
     so only a missing value counts as empty. *)
  let property_hide_f ((property_id, value) : string * Wire.t) =
    (publishing && value = Wire.Nil)
    || (not show_empty_and_hidden_properties
        && match property_policy ~cache db property_id with
           | Some policy ->
               policy.hidden || ((state_hide_empty_properties || policy.hide_empty) && value = Wire.Nil)
           | None -> state_hide_empty_properties && value = Wire.Nil)
  in
  let block_hidden_properties, block_own_properties' =
    List.partition property_hide_f
      (List.map (fun (k, v) -> (prop_ident_of_key k, v)) block_own_properties)
  in
  let existing0 = List.map fst block_own_properties' in
  let class_properties, _ =
    List.fold_left
      (fun (result, existing) (class_ : entity) ->
        let cur =
          Render_snapshot.ref_ents ~cache class_ "logseq.property.class/properties"
          |> Render_snapshot.sort_properties_of ~cache
          |> List.filter_map (Render_snapshot.entity_ident_of ~cache)
          |> List.filter (fun id -> not (List.mem id existing))
        in
        ((if cur = [] then result else result @ cur), existing @ cur))
      ([], existing0) all_classes
  in
  let class_property_pairs =
    List.map (fun id -> (id, get_prop id)) class_properties
    |> List.filter (fun (id, _) ->
           not (List.mem id recycled_only_property_ids))
  in
  let full_properties =
    remove_built_in_or_other_position_properties
      (block_own_properties'
       @ List.filter
           (fun pair -> not (property_hide_f pair))
           class_property_pairs)
      false
  in
  let hidden_properties =
    remove_built_in_or_other_position_properties
      (block_hidden_properties
       @ List.filter property_hide_f class_property_pairs)
      true
    |> List.filter (fun (id, _) -> id <> "logseq.property/query")
  in
  let entity_state_properties =
    List.filter_map
      (fun ident ->
        match Plain_value.map_get ident properties with
        | Some value when value <> Wire.Nil -> Some (field ident value)
        | _ -> None)
      [ "logseq.property/background-color"; "logseq.property/heading" ]
  in
  Wire.Map
    ((if page_title then
        [ field "entity-state-properties" (Wire.Map entity_state_properties) ]
      else [])
     @ [ field "full-properties"
           (Wire.Array (sort_display_property_pairs ~cache db full_properties))
       ; field "hidden-properties"
           (Wire.Array (sort_display_property_pairs ~cache db hidden_properties))
       ; field "description-property"
           (match display_property_map ~cache db "logseq.property/description" with
            | Some m -> m
            | None -> Wire.Nil)
       ; field "class-properties-property"
           (match display_property_map ~cache db "logseq.property.class/properties" with
            | Some m -> m
            | None -> Wire.Nil) ])
