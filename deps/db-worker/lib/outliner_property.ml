(* Faithful ports of the fns in logseq.outliner.property that the
   property endpoints reach (get-classes-parents, get-class-properties,
   get-block-classes-properties, validate-property-value), plus the
   db-property-type/db-malli-schema helpers behind validate-property-value. *)

open Datascript

(* ---------- property/type.cljs ---------- *)

(* db-property-type/url? — (new js/URL s) parseability *)
let url (s : string) : bool = Ns_util.url_parses s

(* common-util/macro? (db-property-type/macro-url?) *)
let macro_url (s : string) : bool =
  let t = Unicode.trim s in
  String.length t >= 4 && String.sub t 0 2 = "{{"
  && String.sub t (String.length t - 2) 2 = "}}"

(* db-property-type/entity? *)
let entity_exists db (v : value) : bool =
  let ref_of = function
    | Ref id -> Some (Entity_id id)
    | Int64 id -> Option.map (fun id -> Entity_id id) (Datascript.Util.int64_to_int id)
    | Keyword k -> Some (Ident k)
    | Uuid u -> Some (Lookup_ref ("block/uuid", Uuid u))
    | List [ Keyword a; v ] | Vector [ Keyword a; v ] ->
        Some (Lookup_ref (a, v))
    | _ -> None
  in
  match ref_of v with
  | Some r -> Option.is_some (entity db r)
  | None -> false

let entity_of_value db (v : value) : entity option =
  match v with
  | Ref id -> Ldb.ent_of_id db id
  | Int64 id -> Option.bind (Datascript.Util.int64_to_int id) (Ldb.ent_of_id db)
  | Keyword k -> entity db (Ident k)
  | Uuid u -> entity db (Lookup_ref ("block/uuid", Uuid u))
  | List [ Keyword a; x ] | Vector [ Keyword a; x ] ->
      entity db (Lookup_ref (a, x))
  | _ -> None

(* db-property-type/class-entity? *)
let class_entity db v =
  match entity_of_value db v with
  | Some e -> Ldb.is_class e
  | None -> false

(* db-property-type/property-entity? *)
let property_entity db v =
  match entity_of_value db v with
  | Some e -> Ldb.is_property e
  | None -> false

(* db-property-type/page-entity? *)
let page_entity db v =
  match entity_of_value db v with
  | Some e -> Ldb.is_page e
  | None -> false

(* db-property-type/url-entity? (new-closed-value? false,
   skip-strict-url-validate? unset) *)
let url_entity db v =
  match entity_of_value db v with
  | Some ent ->
      (match Ldb.string_value ent "block/title" with
       | Some title ->
           Unicode.trim title = "" || url title || macro_url title
       | None -> false)
  | None -> false

(* db-property-type/number-entity? (new-closed-value? false) *)
let number_entity db v =
  match entity_of_value db v with
  | Some e ->
      (match Ldb.value e "logseq.property/value" with
       | Some (Int64 _ | Float _) -> true
       | _ -> false)
  | None -> false

(* db-property-type/text-entity? *)
let text_entity db v =
  match entity_of_value db v with
  | Some e ->
      Option.is_some (Ldb.string_value e "block/title")
      && Option.is_some (Ldb.value e "block/page")
  | None -> false

(* db-property-type/node-entity? *)
let node_entity db v =
  match entity_of_value db v with
  | Some e -> Option.is_some (Ldb.value e "block/title")
  | None -> false

(* db-property-type/asset-entity? *)
let asset_entity db v =
  match entity_of_value db v with
  | Some e ->
      Option.is_some (Ldb.value e "block/title")
      && List.exists
           (fun (t : entity) -> Ldb.ident_of t = Some "logseq.class/Asset")
           (Ldb.ref_ents e "block/tags")
  | None -> false

(* db-property-type/date? *)
let date_pred db v =
  match entity_of_value db v with
  | Some e -> Option.is_some (Ldb.value e "block/title") && Ldb.is_journal e
  | None -> false

let value_is_string = function String _ -> true | _ -> false
let value_is_number = function
  | Int64 _ | Float _ -> true
  | _ -> false
let value_is_bool = function Bool _ -> true | _ -> false
let value_is_keyword = function Keyword _ -> true | _ -> false
let value_is_map = function Map _ -> true | _ -> false
let value_is_coll = function List _ | Vector _ | Set _ -> true | _ -> false
let value_some = function Nil -> false | _ -> true

(* db-property-type/property-types-with-db *)
let property_type_uses_db (t : string) : bool =
  List.mem t
    [ "default"; "url"; "number"; "date"; "node"; "asset"; "entity";
      "class"; "property"; "page" ]

(* db-property-type/built-in-validation-schemas → (pred, error/message).
   When the type isn't in the map cljs throws. *)
let validate_pred (property_type : string) :
    (db -> value -> bool) option * string =
  match property_type with
  | "default" -> (Some text_entity, "should be a text block")
  | "number" -> (Some number_entity, "should be a number")
  | "date" -> (Some date_pred, "should be a journal date")
  | "datetime" -> (Some (fun _ v -> value_is_number v), "should be a datetime")
  | "checkbox" -> (Some (fun _ v -> value_is_bool v), "should be a boolean")
  | "url" -> (Some url_entity, "should be a URL")
  | "node" -> (Some node_entity, "should be a node with a title")
  | "asset" -> (Some asset_entity, "should be an asset node")
  | "string" -> (Some (fun _ v -> value_is_string v), "should be a string")
  | "json" -> (Some (fun _ v -> value_is_string v), "should be JSON string")
  | "raw-number" ->
      (Some (fun _ v -> value_is_number v), "should be a raw number")
  | "entity" -> (Some entity_exists, "should be an Entity")
  | "class" -> (Some class_entity, "should be a Class")
  | "property" -> (Some property_entity, "should be a Property")
  | "page" -> (Some page_entity, "should be a Page")
  | "keyword" -> (Some (fun _ v -> value_is_keyword v), "should be a Clojure keyword")
  | "map" -> (Some (fun _ v -> value_is_map v), "should be a Clojure map")
  | "coll" -> (Some (fun _ v -> value_is_coll v), "should be a collection")
  | "any" -> (Some (fun _ v -> value_some v), "")
  | _ -> (None, "No validation for property type " ^ property_type)

(* db-property/many? — property is a plain map here *)
let property_many (property : Wire.t) : bool =
  match Wire.get "db/cardinality" property with
  | Some (Wire.Keyword "db.cardinality/many") -> true
  | _ -> false

let property_type_of (property : Wire.t) : string option =
  match Wire.get "logseq.property/type" property with
  | Some (Wire.Keyword t) -> Some t
  | _ -> None

let property_value_type_is_ref (property : Wire.t) : bool =
  match Wire.get "db/valueType" property with
  | Some (Wire.Keyword "db.type/ref") -> true
  | _ -> false

(* db-malli-schema/empty-placeholder-value? *)
let empty_placeholder_value db (property : Wire.t) (v : value) : bool =
  if property_value_type_is_ref property then
    match v with
    | Ref id ->
        (match Ldb.ent_of_id db id with
         | Some e ->
             Ldb.ident_of e = Some "logseq.property/empty-placeholder"
         | None -> false)
    | Int64 id ->
        (match Option.bind (Datascript.Util.int64_to_int id) (Ldb.ent_of_id db) with
         | Some e ->
             Ldb.ident_of e = Some "logseq.property/empty-placeholder"
         | None -> false)
    | _ -> false
  else
    v = Keyword "logseq.property/empty-placeholder"

(* db-malli-schema/validate-property-value (closed-values-validate? not
   set by this caller) — `many?`/`every?` + empty-placeholder fallback. *)
let validate_property_value_in_tuple db ~(validate_fn : value -> bool)
    (property : Wire.t) (property_val : value) ~(is_many : bool) : bool =
  if is_many then
    let elems =
      match property_val with
      | Set vs | List vs | Vector vs -> vs
      | v -> [ v ]
    in
    List.for_all validate_fn elems
    || (match elems with
        | first :: _ -> empty_placeholder_value db property first
        | [] -> false)
  else
    validate_fn property_val
    || empty_placeholder_value db property property_val

(* outliner-property/validate-property-value.
   malli's (me/humanize (mu/explain-data [:fn {:error/message m} f] v))
   produces [m] on failure and nil on success, so this returns
   Wire.Array [Wire.String message] or Wire.Nil. *)
let validate_property_value db (property : Wire.t) (value : Wire.t) : Wire.t =
  let property_type =
    match property_type_of property with
    | Some t -> t
    | None -> invalid_arg "No validation for property type"
  in
  let many = property_many property in
  let pred, message = validate_pred property_type in
  let v : value = Ds_wire.value_of_transit value in
  let valid =
    match pred with
    | Some pred ->
        let uses_db = property_type_uses_db property_type in
        let validate_fn v =
          if uses_db then pred db v else pred db v
        in
        (* outliner-property/validate-property-value-aux: for many? a
           non-sequential value is wrapped in a set first *)
        let value' =
          if many then
            match v with
            | List _ | Vector _ | Set _ -> v
            | _ -> Set [ v ]
          else v
        in
        validate_property_value_in_tuple db ~validate_fn:validate_fn property
          value' ~is_many:many
    | None ->
        (* cljs (throw (ex-info (str "No validation for property type " t) {})) *)
        invalid_arg message
  in
  if valid then Wire.Nil else Wire.Array [ Wire.String message ]

(* ---------- outliner/property.cljs ---------- *)

(* outliner-property/get-classes-parents *)
let get_classes_parents (tags : entity list) : entity list =
  Db_class.get_classes_parents tags

(* outliner-property/get-class-properties *)
let get_class_properties (class_ : entity) : entity list =
  let class_parents = get_classes_parents [ class_ ] in
  List.concat_map
    (fun (c : entity) -> Ldb.ref_ents c "logseq.property.class/properties")
    (class_ :: class_parents)
  |> (fun props ->
        let seen = Hashtbl.create 7 in
        List.filter
          (fun (p : entity) ->
             if Hashtbl.mem seen p.id then false
             else begin
               Hashtbl.replace seen p.id ();
               true
             end)
          props)
  |> Ldb.sort_by_order

type block_classes_properties =
  { classes : entity list
  ; all_classes : entity list
  ; classes_properties : entity list }

(* outliner-property/get-block-classes-properties — cljs sorts tags by
   :block/name (NOT filtered to class?) *)
let get_block_classes_properties db (eid : entity_id) : block_classes_properties =
  let block = Ldb.ent_of_id db eid in
  let tags =
    match block with
    | Some b -> Ldb.ref_ents b "block/tags"
    | None -> []
  in
  let classes =
    List.stable_sort
      (fun (a : entity) (b : entity) ->
         let name e =
           match Ldb.string_value e "block/name" with
           | Some s -> s
           | None -> ""
         in
         String.compare (name a) (name b))
      tags
  in
  let class_parents = get_classes_parents classes in
  let all_classes =
    List.filter
      (fun (c : entity) ->
         Ldb.ref_ents c "logseq.property.class/properties" <> [])
      (classes @ class_parents)
  in
  let classes_properties =
    List.concat_map
      (fun (c : entity) -> Ldb.ref_ents c "logseq.property.class/properties")
      all_classes
    |> (fun props ->
          let seen = Hashtbl.create 7 in
          List.filter
            (fun (p : entity) ->
               if Hashtbl.mem seen p.id then false
               else begin
                 Hashtbl.replace seen p.id ();
                 true
               end)
            props)
  in
  { classes; all_classes; classes_properties }

(* entity-plus/entity-class-ids — the entity's tag ids plus all ancestor
   class ids via :logseq.property.class/extends *)
let entity_class_ids (block : entity) : entity_id list =
  let tags = Ldb.ref_ents block "block/tags" in
  List.map (fun (t : entity) -> t.id) (tags @ get_classes_parents tags)

(* entity-plus/property-default-applies? — a default on a class-declared
   property applies only to members of those classes; a property declared
   by no class keeps its global default *)
let property_default_applies (block : entity) (property : entity) : bool =
  let declaring_class_ids =
    List.of_seq
      (datoms property.db Avet ~a:"logseq.property.class/properties"
         ~v:(Ref property.id) ())
    |> List.map (fun (d : datom) -> d.e)
  in
  match declaring_class_ids with
  | [] -> true
  | _ ->
      let member_ids = entity_class_ids block in
      List.exists (fun id -> List.mem id member_ids) declaring_class_ids

(* entity-plus/lookup-kv-with-default-value — entity attr, else the
   property's class-scoped default (checkbox reads scalar-default-value) *)
let lookup_kv_with_default_value (e : entity) (a : attr) : value option =
  match Ldb.value e a with
  | Some _ as v -> v
  | None ->
      let qualified =
        match String.index_opt a '/' with Some i -> i > 0 | None -> false
      in
      if qualified then
        match entity e.db (Ident a) with
        | Some property -> (
            let property_default =
              match Ldb.value property "logseq.property/type" with
              | Some (Keyword "checkbox" | String "checkbox") ->
                  Ldb.value property "logseq.property/scalar-default-value"
              | _ -> Ldb.value property "logseq.property/default-value"
            in
            match property_default with
            | Some _ as d when property_default_applies e property -> d
            | _ -> None)
        | None -> None
      else None

(* worker-property/block-class-property-idents — idents of properties
   provided by the block's classes (including ancestors) *)
let block_class_property_idents db (eid : entity_id) : string list =
  (get_block_classes_properties db eid).classes_properties
  |> List.filter_map Ldb.ident_of
  |> List.sort_uniq String.compare

(* ---------- write path (outliner/property.cljs) ---------- *)


(* Entity-based helpers mirroring the map versions above *)
let ent_property_type (e : entity) : string option =
  match Ldb.value e "logseq.property/type" with
  | Some (Keyword s) | Some (String s) -> Some s
  | _ -> None

let ent_many (e : entity) : bool =
  match Ldb.value e "db/cardinality" with
  | Some (Keyword "db.cardinality/many") -> true
  | _ -> false

let ent_ref_type (e : entity) : bool =
  match Ldb.value e "db/valueType" with
  | Some (Keyword "db.type/ref") -> true
  | _ -> false

(* :property/closed-values — reverse refs of
   :block/closed-value-property, minus recycled, sorted by :block/order *)
let closed_values_of (property : entity) : entity list =
  List.of_seq
    (datoms property.db Avet ~a:"block/closed-value-property"
       ~v:(Ref property.id) ())
  |> List.filter_map (fun d -> Ldb.ent_of_id property.db d.e)
  |> List.filter (fun e -> not (Ldb.recycled e))
  |> Ldb.sort_by_order

(* entity->db resolution of a wire value *)
let entity_of_wire db (v : Wire.t) : entity option =
  match v with
  | Wire.Int id -> Ldb.ent_of_id db id
  | Wire.Int64 id -> Ldb.ent_of_id db (Int64.to_int id)
  | Wire.Keyword k -> entity db (Ident k)
  | Wire.Uuid u ->
      entity db
        (Lookup_ref ("block/uuid", Uuid (Datascript.Util.uuid_canonicalize u)))
  | Wire.Array [ Wire.Keyword a; x ] ->
      (match Ds_wire.value_of_transit x with
       | exception _ -> None
       | v -> entity db (Lookup_ref (a, v)))
  | Wire.Tagged ("datascript/Entity", Wire.Map kvs) ->
      (match Wire.get "db/id" (Wire.Map kvs) with
       | Some (Wire.Int id) -> Ldb.ent_of_id db id
       | _ -> None)
  | _ -> None

(* throw-error-if-read-only-property *)
let throw_error_if_read_only_property (property_ident : string) : unit =
  if List.mem property_ident Db_schema.read_only_properties then
    failwith "Read-only property value shouldn't be edited"

(* db-ident->eid *)
let db_ident_to_eid db (db_ident : string) : entity_id =
  if not (String.contains db_ident '/') then
    invalid_arg "db-ident->eid: not a qualified keyword";
  match entity db (Ident db_ident) with
  | Some e -> e.id
  | None -> failwith ("Wrong property db/ident " ^ db_ident)

(* throw-error-if-deleting-protected-property *)
let throw_error_if_deleting_protected_property (entity_idents : string list)
    (property_ident : string) : unit =
  if
    List.exists
      (fun ei -> Db_property.is_protected_property_pair ei property_ident)
      entity_idents
  then
    raise
      (Outliner_validate.Notification
         (Wire.Map
            [ (Wire.keyword "type", Wire.keyword "notification")
            ; (Wire.keyword "payload",
               Wire.Map
                 [ (Wire.keyword "type", Wire.keyword "error")
                 ; (Wire.keyword "message",
                    Wire.String "Property is protected and can't be deleted.")
                 ; (Wire.keyword "i18n-key", Wire.keyword "property.validation/protected")
                 ; (Wire.keyword "entity-idents",
                    Wire.Array
                      (List.map (fun i -> Wire.Keyword i) entity_idents))
                 ; (Wire.keyword "property", Wire.Keyword property_ident) ]) ]))

(* throw-error-if-removing-private-tag *)
let throw_error_if_removing_private_tag (entities : entity list) : unit =
  let private_tags =
    List.concat_map
      (fun e ->
         List.filter_map
           (fun (t : entity) ->
              match Ldb.ident_of t with
              | Some i when List.mem i Db_class.private_tags -> Some i
              | _ -> None)
           (Ldb.ref_ents e "block/tags"))
      entities
    |> List.sort_uniq String.compare
  in
  match private_tags with
  | [] -> ()
  | tags ->
      let joined = String.concat ", " tags in
      raise
        (Outliner_validate.Notification
           (Wire.Map
              [ (Wire.keyword "type", Wire.keyword "notification")
              ; (Wire.keyword "payload",
                 Wire.Map
                   [ (Wire.keyword "message",
                      Wire.String ("Can't remove private tags: " ^ joined ^ "."))
                   ; (Wire.keyword "i18n-key",
                      Wire.keyword "class.validation/cant-remove-private-tags")
                   ; (Wire.keyword "i18n-args", Wire.Array [ Wire.String joined ])
                   ; (Wire.keyword "type", Wire.keyword "error") ])
              ; (Wire.keyword "property-id", Wire.keyword "block/tags") ]))

(* throw-error-if-deleting-required-property *)
let throw_error_if_deleting_required_property (property_ident : string) : unit =
  if List.mem property_ident Db_schema.required_properties then
    raise
      (Outliner_validate.Notification
         (Wire.Map
            [ (Wire.keyword "type", Wire.keyword "notification")
            ; (Wire.keyword "payload",
               Wire.Map
                 [ (Wire.keyword "message",
                    Wire.String "Can't remove required property.")
                 ; (Wire.keyword "i18n-key",
                    Wire.keyword "property.validation/cant-remove-required")
                 ; (Wire.keyword "type", Wire.keyword "error") ])
            ; (Wire.keyword "property-id", Wire.Keyword property_ident) ]))

(* validate-batch-deletion-of-property *)
let validate_batch_deletion_of_property db (entities : entity list)
    (property_ident : string) : unit =
  throw_error_if_deleting_protected_property
    (List.filter_map Ldb.ident_of entities) property_ident;
  if property_ident = "block/tags" then
    throw_error_if_removing_private_tag entities;
  Outliner_validate.disallow_editing_private_built_in_nodes entities;
  throw_error_if_deleting_required_property property_ident;
  ignore db

(* block-classes-provide-property? *)
let block_classes_provide_property db (block : entity) (property_id : string)
    : bool =
  let r = get_block_classes_properties db block.id in
  List.exists
    (fun p -> Ldb.ident_of p = Some property_id)
    r.classes_properties

(* should-add-task-tag-for-property? *)
let should_add_task_tag_for_property (block : entity) (property_id : string)
    : bool =
  List.mem property_id
    [ "logseq.property/status"; "logseq.property/scheduled";
      "logseq.property/deadline" ]
  && (Ldb.ref_ents block "block/tags" = []
      || not (block_classes_provide_property block.db block property_id))

(* class-lookup-ref? *)
let class_lookup_ref (v : Wire.t) : bool =
  match v with
  | Wire.Array [ Wire.Keyword ("db/ident" | "block/uuid"); _ ] -> true
  | _ -> false

(* single-entity-ref? *)
let single_entity_ref (v : Wire.t) : bool =
  match v with
  | Wire.Tagged ("datascript/Entity", _) | Wire.Int _ | Wire.Keyword _ -> true
  | _ -> class_lookup_ref v

(* ->entity-ids *)
let to_entity_ids db (v : Wire.t) : entity_id list =
  let entity_id (item : Wire.t) : entity_id =
    match item with
    | Wire.Tagged ("datascript/Entity", Wire.Map kvs) ->
        (match Wire.get "db/id" (Wire.Map kvs) with
         | Some (Wire.Int id) -> id
         | _ -> failwith "Unsupported class extends entity reference")
    | Wire.Int id -> id
    | Wire.Keyword k ->
        (match entity db (Ident k) with
         | Some e -> e.id
         | None -> failwith "Unsupported class extends entity reference")
    | Wire.Array [ Wire.Keyword a; x ] ->
        (match Ds_wire.value_of_transit x with
         | exception _ -> failwith "Unsupported class extends entity reference"
         | rv ->
             (match entity db (Lookup_ref (a, rv)) with
              | Some e -> e.id
              | None -> failwith "Unsupported class extends entity reference"))
    | _ -> failwith "Unsupported class extends entity reference"
  in
  let items =
    match v with
    | Wire.Nil -> []
    | _ when single_entity_ref v -> [ v ]
    | Wire.Array vs | Wire.List vs | Wire.Set vs -> vs
    | _ -> [ v ]
  in
  List.map entity_id items

(* class-ancestor-ids *)
let class_ancestor_ids db (class_ids : entity_id list) : entity_id list =
  List.concat_map
    (fun id ->
       match Ldb.ent_of_id db id with
       | Some e -> Db_class.get_class_extends e |> List.map (fun (x : entity) -> x.id)
       | None -> [])
    class_ids
  |> List.sort_uniq compare

(* direct-extends-retraction-tx-data *)
let direct_extends_retraction_tx_data (class_ : entity)
    (redundant_parent_ids : entity_id list) : Wire.t list =
  if Ldb.is_class class_ && redundant_parent_ids <> [] then
    List.filter_map
      (fun (parent : entity) ->
         if List.mem parent.id redundant_parent_ids then
           Some
             (Wire.Array
                [ Wire.keyword "db/retract"; Wire.Int class_.id
                ; Wire.keyword "logseq.property.class/extends"; Wire.Int parent.id ])
         else None)
      (Ldb.ref_ents class_ "logseq.property.class/extends")
  else []

(* canonical-extends-ids *)
let canonical_extends_ids db (v : Wire.t) : entity_id list =
  let parent_ids = to_entity_ids db v in
  let ancestors = class_ancestor_ids db parent_ids in
  List.filter (fun id -> not (List.mem id ancestors)) parent_ids

(* normalize-extends-value *)
let normalize_extends_value db (v : Wire.t) : Wire.t =
  let ids = canonical_extends_ids db v in
  if single_entity_ref v then
    match ids with [ id ] -> Wire.Int id | _ -> Wire.Nil
  (* cljs (vec ids) — a vector, not a set; build-property-value-tx-data
     re-wraps coll? -> set for the tx value and validation needs a
     sequential form *)
  else Wire.Array (List.map (fun id -> Wire.Int id) ids)

(* redundant-extends-retraction-tx-data *)
let redundant_extends_retraction_tx_data db (class_ : entity) (v : Wire.t)
    : Wire.t list =
  let parent_ids = to_entity_ids db v in
  let ancestor_ids = class_ancestor_ids db parent_ids in
  let inherited_parent_ids = parent_ids @ ancestor_ids |> List.sort_uniq compare in
  direct_extends_retraction_tx_data class_ ancestor_ids
  @ List.concat_map
      (fun child_id ->
         match Ldb.ent_of_id db child_id with
         | Some child -> direct_extends_retraction_tx_data child inherited_parent_ids
         | None -> [])
      (Db_class.get_structured_children db class_.id)

(* build-property-value-tx-data *)
let build_property_value_tx_data conn (block : entity) (property_id : string)
    (value : Wire.t) : Wire.t list =
  match value with
  | Wire.Nil -> []
  | _ ->
      let db = Datascript.db conn in
      let property = entity db (Ident property_id) in
      let multiple_values =
        match property with Some p -> ent_many p | None -> false
      in
      (* cljs (and multiple-values? (sequential? value)) — sequential? is
         false on sets, so only lists/vectors trigger the bulk retract. *)
      let retract_multiple_values =
        multiple_values
        && (match value with
            | Wire.Array _ | Wire.List _ -> true
            | _ -> false)
      in
      let extends_ = property_id = "logseq.property.class/extends" in
      let tx_value =
        if extends_ then
          (match normalize_extends_value db value with
           | Wire.Array vs | Wire.List vs | Wire.Set vs -> Wire.Set vs
           | other -> other)
        else value
      in
      let update_block_tx =
        let m =
          Wire.Map
            [ (Wire.keyword "db/id", Wire.Int block.id)
            ; (Wire.keyword "block/updated-at",
               Ds_wire.wire_int64 (Time.epoch_ms_to_int64 (Time.now ()))) ]
        in
        let m = Cljs_map.assoc m property_id tx_value in
        let m =
          if should_add_task_tag_for_property block property_id then
            Cljs_map.assoc m "block/tags" (Wire.keyword "logseq.class/Task")
          else m
        in
        if property_id = "logseq.property/template-applied-to" then
          Cljs_map.assoc m "block/tags" (Wire.keyword "logseq.class/Template")
        else m
      in
      (* cljs multiple-values-empty? is dead: (sequential? old-value) is
         false on the set/scalar an entity attr read yields — the
         empty-placeholder retract is never emitted there either. *)
      (if retract_multiple_values then
           [ Wire.Array [ Wire.keyword "db/retract"; Wire.Int block.id; Wire.keyword property_id ] ]
         else [])
      @ (if extends_ then
           redundant_extends_retraction_tx_data db block value
         else [])
      @ [ update_block_tx ]

(* get-property-value-schema — our port validates via validate_pred;
   new-closed-value? switches the three text-ish types to raw-value
   predicates, mirroring type.cljs validate options. *)
let validate_pred_with_options ~new_closed_value (property_type : string) :
    (db -> value -> bool) option * string =
  if new_closed_value then
    match property_type with
    | "default" -> (Some (fun _ v -> value_is_string v), "should be a text block")
    | "number" -> (Some (fun _ v -> value_is_number v), "should be a number")
    | "url" ->
        (Some
           (fun _ v ->
              match v with
              | String s -> url s || macro_url s
              | _ -> false),
           "should be a URL")
    | _ -> validate_pred property_type
  else validate_pred property_type

(* validate-property-value-aux against an entity property; returns the
   humanized error message option (string) *)
let validate_property_value_aux db ~(new_closed_value : bool)
    (property : entity) (value : value) ~(many : bool) : string option =
  let property_type =
    match ent_property_type property with
    | Some t -> t
    | None -> invalid_arg "No validation for property type"
  in
  let pred, message = validate_pred_with_options ~new_closed_value property_type in
  match pred with
  | None -> invalid_arg message
  | Some pred ->
      let v =
        if many then
          match value with
          | List _ | Vector _ | Set _ -> value
          | _ -> Set [ value ]
        else value
      in
      let pwire =
        Wire.Map
          [ (Wire.keyword "db/valueType",
             (if ent_ref_type property then Wire.keyword "db.type/ref" else Wire.Nil)) ]
      in
      let valid =
        validate_property_value_in_tuple db ~validate_fn:(pred db) pwire v
          ~is_many:many
      in
      if valid then None else Some message

(* validate-property-value-aux Wire-value variant used by
   upsert-closed-value (value is a datascript value). *)
let validate_property_value_aux_value db ~new_closed_value (property : entity)
    (value : value) ~(many : bool) : string option =
  validate_property_value_aux db ~new_closed_value property value ~many

(* fail-parse-double — cljs parse-double = js/parseFloat *)
let fail_parse_double (v_str : string) : float =
  match Common_util.parse_float v_str with
  | Some f -> f
  | None ->
      raise
        (Outliner_validate.Notification
           (Wire.Map
              [ (Wire.keyword "type", Wire.keyword "notification")
              ; (Wire.keyword "payload",
                 Wire.Map
                   [ (Wire.keyword "message",
                      Wire.String
                        ("Can't convert \"" ^ v_str ^ "\" to a number."))
                   ; (Wire.keyword "i18n-key",
                      Wire.keyword "property.validation/cant-convert-to-number")
                   ; (Wire.keyword "i18n-args", Wire.Array [ Wire.String v_str ])
                   ; (Wire.keyword "type", Wire.keyword "error") ]) ]))

(* convert-property-input-string — block-type is the block's
   :logseq.property/type (string option) *)
let convert_property_input_string (block_type : string option)
    (property : entity) (v : Wire.t) : Wire.t =
  let schema_type = ent_property_type property in
  let prop_ident = Ldb.ident_of property in
  match v with
  | Wire.String s
    when schema_type = Some "number"
         || (prop_ident = Some "logseq.property/default-value"
             && block_type = Some "number") ->
      Wire.Float (fail_parse_double s)
  | _ -> v

(* resolve-update-cardinality *)
let resolve_update_cardinality (property : entity) (schema : Wire.t) : string =
  let new_type =
    match Cljs_map.get schema "logseq.property/type" with
    | Some (Wire.Keyword _ as t) -> t
    | Some Wire.Nil | None ->
        (match ent_property_type property with
         | Some t -> Wire.Keyword t
         | None -> Wire.Nil)
    | Some w -> w
  in
  let force_one =
    match new_type with
    | Wire.Keyword t ->
        not (List.mem t Db_property_type.cardinality_property_types)
    | Wire.Nil -> false
    | _ -> true
  in
  if force_one then "db.cardinality/one"
  else
    match Cljs_map.get schema "db/cardinality" with
    | Some (Wire.Keyword ("many" | "db.cardinality/many")) ->
        "db.cardinality/many"
    | Some _ -> "db.cardinality/one"
    | None ->
        (match Ldb.value property "db/cardinality" with
         | Some (Keyword c) -> c
         | _ -> "db.cardinality/one")

(* update-datascript-schema *)
let update_datascript_schema (property : entity) (schema : Wire.t) : Wire.t list =
  let new_type =
    match Cljs_map.get schema "logseq.property/type" with
    | Some (Wire.Keyword t) -> Some t
    | _ -> None
  in
  let ident = Ldb.ident_of property in
  let cardinality = resolve_update_cardinality property schema in
  let old_type = ent_property_type property in
  let old_ref_type =
    match old_type with
    | Some t -> List.mem t Db_schema.user_ref_property_types
    | None -> false
  in
  let ref_type =
    match new_type with
    | Some t -> List.mem t Db_schema.user_ref_property_types
    | None -> false
  in
  let base =
    let m =
      Wire.Map
        [ (Wire.keyword "db/ident",
           (match ident with Some i -> Wire.Keyword i | None -> Wire.Nil))
        ; (Wire.keyword "db/cardinality", Wire.keyword cardinality)
        ; (Wire.keyword "block/updated-at",
           Ds_wire.wire_int64 (Time.epoch_ms_to_int64 (Time.now ()))) ]
    in
    if ref_type then Cljs_map.assoc m "db/valueType" (Wire.keyword "db.type/ref") else m
  in
  [ base ]
  @ (match new_type with
     | Some _ when old_ref_type && not ref_type ->
         [ Wire.Array
             [ Wire.keyword "db/retract"; Wire.Int property.id; Wire.keyword "db/valueType" ] ]
     | _ -> [])

(* validate-property-name-update *)
let validate_property_name_update conn (property : entity)
    (property_name : string option) : unit =
  let current = Ldb.string_value property "block/title" in
  match property_name with
  | Some name when Some name <> current ->
      Outliner_validate.validate_page_title name;
      Outliner_validate.validate_page_title_characters name;
      Outliner_validate.validate_block_title (Datascript.db conn) name
        (Some property);
      Outliner_validate.validate_property_title name
  | _ -> ()

(* throw-disallowed-many-to-one! *)
let throw_disallowed_many_to_one () : 'a =
  raise
    (Outliner_validate.Notification
       (Wire.Map
          [ (Wire.keyword "type", Wire.keyword "notification")
          ; (Wire.keyword "payload",
             Wire.Map
               [ (Wire.keyword "message",
                  Wire.String
                    "This property can't change from multiple values to one \
                     value because it has existing data.")
               ; (Wire.keyword "i18n-key", Wire.keyword "property.validation/many-to-one")
               ; (Wire.keyword "type", Wire.keyword "warning") ]) ]))

(* schema-for-update — drop an unsafe many→one cardinality restore when other
   schema fields are being replayed; a cardinality-only many→one with data
   still throws *)
let schema_for_update db (db_ident : string) (property : entity)
    (schema : Wire.t) : Wire.t =
  let many_to_one =
    ent_many property
    && (match Cljs_map.get schema "db/cardinality" with
        | Some (Wire.Keyword ("one" | "db.cardinality/one")) -> true
        | _ -> false)
  in
  let has_values =
    Seq.uncons (datoms db Avet ~a:db_ident ()) |> Option.is_some
  in
  if many_to_one && has_values then begin
    let schema' = Cljs_map.dissoc schema "db/cardinality" in
    match schema' with
    | Wire.Map (_ :: _) -> schema'
    | _ -> throw_disallowed_many_to_one ()
  end
  else schema

(* update-property *)
let update_property conn (db_ident : string) (property : entity)
    (schema : Wire.t) ~(property_name : string option)
    ~(properties : (string * Wire.t) list) : entity =
  let db = Datascript.db conn in
  validate_property_name_update conn property property_name;
  Outliner_validate.validate_editing_built_in_property property schema;
  let schema = schema_for_update db db_ident property schema in
  let ent_get (e : entity) (k : string) : Wire.t =
    match Ldb.value e k with
    | Some v -> Ds_wire.transit_of_value v
    | None -> Wire.Nil
  in
  let changed_property_attrs =
    let attrs =
      List.filter_map
        (fun (k, v) ->
           if k = "db/cardinality" || k = "logseq.property/classes" then None
           else if ent_get property k <> v then Some (k, v)
           else None)
        (match schema with
         | Wire.Map kvs ->
             List.filter_map
               (fun (k, v) ->
                  match k with Wire.Keyword s -> Some (s, v) | _ -> None)
               kvs
         | _ -> [])
    in
    let attrs =
      match property_name with
      | Some name when Some name <> Ldb.string_value property "block/title" ->
          attrs
          @ [ ("block/title", Wire.String name)
            ; ("block/name",
               Wire.String (Outliner_page.page_name_sanity_lc name)) ]
      | _ -> attrs
    in
    attrs
  in
  let classes_tx_data =
    match Cljs_map.get schema "logseq.property/classes" with
    | None -> []
    | Some raw_classes ->
        let class_ref_id (v : Wire.t) : int option =
          match v with
          | Wire.Int id -> Some id
          | Wire.Int64 n ->
              Some (Datascript.Util.int64_to_int_exn "property class ref" n)
          | _ -> Option.map (fun (e : entity) -> e.id) (entity_of_wire db v)
        in
        let new_class_ids =
          match raw_classes with
          | Wire.Set vs | Wire.Array vs | Wire.List vs ->
              List.filter_map class_ref_id vs |> List.sort_uniq Int.compare
          | Wire.Nil -> []
          | other -> Option.to_list (class_ref_id other)
        in
        let old_class_ids =
          List.filter_map (function Ref id -> Some id | _ -> None)
            (Ldb.values property "logseq.property/classes")
        in
        let retracts =
          List.filter_map
            (fun id ->
               if List.mem id new_class_ids then None
               else
                 Some
                   (Wire.Array
                      [ Wire.keyword "db/retract"
                      ; Wire.Int property.id
                      ; Wire.keyword "logseq.property/classes"
                      ; Wire.Int id ]))
            old_class_ids
        in
        let adds =
          List.filter_map
            (fun id ->
               if List.mem id old_class_ids then None
               else
                 Some
                   (Wire.Array
                      [ Wire.keyword "db/add"
                      ; Wire.Int property.id
                      ; Wire.keyword "logseq.property/classes"
                      ; Wire.Int id ]))
            new_class_ids
        in
        retracts @ adds
  in
  let property_tx_data =
    (match changed_property_attrs, classes_tx_data with
     | [], [] -> []
     | attrs, classes_ops ->
         [ Cljs_map.merge
             (Wire.Map
                [ (Wire.keyword "db/ident", Wire.keyword db_ident)
                ; (Wire.keyword "block/updated-at",
                   Ds_wire.wire_int64 (Time.epoch_ms_to_int64 (Time.now ()))) ])
             (Wire.Map
                (List.map (fun (k, v) -> (Wire.Keyword k, v)) attrs)) ]
         @ classes_ops)
    @
    (* A metadata-only patch must leave the stored DataScript schema
       intact, including the cardinality of existing multi-value fields. *)
    (let type_changed =
       match Cljs_map.get schema "logseq.property/type" with
       | Some (Wire.Keyword t) -> ent_property_type property <> Some t
       | _ -> false
     in
     let cardinality_changed =
       match Cljs_map.get schema "db/cardinality" with
       | Some (Wire.Keyword c) ->
           Some c
           <>
           (match Ldb.value property "db/cardinality" with
            | Some (Keyword k) ->
                Some
                  (match String.split_on_char '/' k with
                   | [ _; n ] -> n
                   | _ -> k)
            | _ -> None)
       | _ -> false
     in
     let default_ref_missing =
       Cljs_map.get schema "logseq.property/type" = Some (Wire.keyword "default")
       && not (ent_ref_type property)
     in
     let schema_supplied =
       Cljs_map.get schema "logseq.property/type" <> None
       || Cljs_map.get schema "db/cardinality" <> None in
     if type_changed || cardinality_changed || default_ref_missing
        || (schema_supplied && closed_values_of property <> [])
     then update_datascript_schema property schema
     else [])
  in
  let tx_data =
    property_tx_data
    @ List.concat_map
        (fun (property_id, v) ->
           build_property_value_tx_data conn property property_id v)
        properties
  in
  if
    List.exists (fun (k, _) -> k = "logseq.property/type") changed_property_attrs
    && Seq.uncons (datoms db Avet ~a:db_ident ()) |> Option.is_some
  then
    raise
      (Outliner_validate.Notification
         (Wire.Map
            [ (Wire.keyword "type", Wire.keyword "notification")
            ; (Wire.keyword "payload",
               Wire.Map
                 [ (Wire.keyword "message",
                    Wire.String
                      "This property's type can't be changed because it has \
                       existing data.")
                 ; (Wire.keyword "i18n-key", Wire.keyword "property.validation/type-change-with-data")
                 ; (Wire.keyword "type", Wire.keyword "error") ]) ]));
  if tx_data <> [] then
    Db_transact.transact conn tx_data
      [ ("outliner-op", Keyword "update-property")
      ; ("property-id", Int64 (Int64.of_int property.id)) ]
    |> ignore;
  property

(* validate! — same contract as cljs validate!: throws when invalid *)
let validate_bang (db : db) (property : entity) (value : value)
    ~(new_closed_value : bool) : unit =
  let skip =
    ent_ref_type property && value = Keyword "logseq.property/empty-placeholder"
  in
  if not skip then
    match
      validate_property_value_aux_value db ~new_closed_value property
        value ~many:(ent_many property)
    with
    | None -> ()
    | Some msg ->
        let title =
          Option.value (Ldb.string_value property "block/title") ~default:""
        in
        let error_msg =
          "Property validation failed: \"" ^ title ^ "\" " ^ msg
        in
        raise
          (Outliner_validate.Notification
             (Wire.Map
                [ (Wire.keyword "type", Wire.keyword "notification")
                ; (Wire.keyword "payload",
                   Wire.Map
                     [ (Wire.keyword "message", Wire.String error_msg)
                     ; (Wire.keyword "i18n-key", Wire.keyword "property.validation/invalid-value")
                     ; (Wire.keyword "i18n-args",
                        Wire.Array [ Wire.String title; Wire.String msg ])
                     ; (Wire.keyword "type", Wire.keyword "warning") ])
                ; (Wire.keyword "property",
                   (match Ldb.ident_of property with
                    | Some i -> Wire.Keyword i
                    | None -> Wire.Nil))
                ; (Wire.keyword "value", Ds_wire.transit_of_value value)
                ; (Wire.keyword "errors", Wire.Array [ Wire.String msg ]) ]))

(* throw-error-if-invalid-property-value *)
let throw_error_if_invalid_property_value db (property : entity) (value : value)
    : unit =
  let many = ent_many property in
  (* cljs (if (and many? (not (sequential? value))) #{value} value) — a set
     is not sequential, so it is wrapped again like a scalar. *)
  let value' =
    if many then
      match value with List _ | Vector _ -> value | _ -> Set [ value ]
    else value
  in
  validate_bang db property value' ~new_closed_value:false

(* throw-error-if-invalid-new-property-value *)
let throw_error_if_invalid_new_property_value db (property : entity)
    (value : value) : unit =
  let many = ent_many property in
  let value' =
    if many then
      match value with List _ | Vector _ | Set _ -> value | _ -> Set [ value ]
    else value
  in
  validate_bang db property value' ~new_closed_value:true

(* ->eid — uuid → lookup ref, other → as-is *)
let to_eid (v : Wire.t) : Wire.t =
  match v with
  | Wire.Uuid _ -> Wire.Array [ Wire.keyword "block/uuid"; v ]
  | _ -> v

let entity_of_eid db (eid : Wire.t) : entity option =
  match eid with
  | Wire.Array [ Wire.Keyword a; x ] ->
      (match Ds_wire.value_of_transit x with
       | exception _ -> None
       | rv -> entity db (Lookup_ref (a, rv)))
  | _ -> entity_of_wire db eid

let entity_ref_ids (e : entity) (property_id : string) : entity_id list =
  List.filter_map (function Ref id -> Some id | _ -> None)
    (Ldb.values e property_id)

(* All ref attrs that can own an incoming reference. Dynamic property
   schemas store :db/valueType on their ident entities; static db attrs
   come from Db_schema. *)
let ref_attrs_for_cleanup db : attr list =
  let dynamic =
    List.of_seq (datoms db Aevt ~a:"db/valueType" ~v:(Keyword "db.type/ref") ())
    |> List.filter_map (fun (d : datom) ->
         match Ldb.ent_of_id db d.e with
         | Some e -> Ldb.ident_of e
         | None -> None)
  in
  List.sort_uniq String.compare (Db_schema.ref_type_attributes @ dynamic)

(* retract-value-blocks-tx — only retract leaf value blocks with no
   incoming references outside the nodes releasing them. Child blocks,
   node-property wrappers, history records and cross-property links all
   keep the value alive. *)
let retract_value_blocks_tx db (values : entity list) ~(releasing_attr : attr)
    ~(releasing_ids : entity_id list) : Wire.t list =
  let attrs = ref_attrs_for_cleanup db in
  let referenced id =
    List.exists
      (fun attr ->
         let refs = List.of_seq (datoms db Avet ~a:attr ~v:(Ref id) ()) in
         if attr = releasing_attr then
           List.exists (fun (d : datom) -> not (List.mem d.e releasing_ids)) refs
         else refs <> [])
      attrs
  in
  List.filter_map
    (fun (value : entity) ->
       let id = value.id in
       let node_wrapper_target =
         match Ldb.value value "block/uuid" with
         | Some (Uuid uuid) ->
             List.exists
               (fun (d : datom) ->
                  match Ldb.ent_of_id db d.e with
                  | Some wrapper -> (
                      match Ldb.ref_ent wrapper "logseq.property/created-from-property" with
                      | Some property -> ent_property_type property = Some "node"
                      | None -> false)
                  | None -> false)
               (List.of_seq (datoms db Avet ~a:"block/title" ~v:(String uuid) ()))
         | _ -> false
       in
       if referenced id || node_wrapper_target then None
       else Some (Wire.Array [ Wire.keyword "db/retractEntity"; Wire.Int id ]))
    values

(* released-value-blocks-tx — open values created by this property that
   are no longer held after this write. Choices, pages and the configured
   default are owned by the property and stay. *)
let released_value_blocks_tx db (property : entity) (value_ids : entity_id list)
    (releasing_ids : entity_id list) : Wire.t list =
  let default_id =
    match Ldb.ref_ent property "logseq.property/default-value" with
    | Some e -> Some e.id
    | None -> None
  in
  let values =
    value_ids
    |> List.sort_uniq compare
    |> List.filter_map (Ldb.ent_of_id db)
    |> List.filter (fun value ->
         match Ldb.ref_ent value "logseq.property/created-from-property" with
         | Some source ->
             source.id = property.id
             && not (Ldb.is_page value)
             && not (Ldb.closed_value value)
             && Some value.id <> default_id
         | None -> false)
  in
  match Ldb.ident_of property with
  | Some ident -> retract_value_blocks_tx db values ~releasing_attr:ident ~releasing_ids
  | None -> []

let throw_error_no_matching_choice (value : Wire.t) : 'a =
  let shown = Ds_wire.edn_of_transit value in
  raise
    (Outliner_validate.Notification
       (Wire.Map
          [ (Wire.keyword "error", Wire.keyword "value-invalid")
          ; (Wire.keyword "value", value)
          ; (Wire.keyword "type", Wire.keyword "notification")
          ; (Wire.keyword "payload",
             Wire.Map
               [ (Wire.keyword "message",
                  Wire.String ("\"" ^ shown ^ "\" is not a choice for this property."))
               ; (Wire.keyword "i18n-key", Wire.keyword "property.choice/not-allowed")
               ; (Wire.keyword "i18n-args", Wire.Array [ Wire.String shown ])
               ; (Wire.keyword "type", Wire.keyword "warning") ]) ]))

let validate_choice_ids db (property : entity) (value : Wire.t) : unit =
  let property_type = Option.value (ent_property_type property) ~default:"" in
  let all_choices =
    List.of_seq
      (datoms db Avet ~a:"block/closed-value-property" ~v:(Ref property.id) ())
    |> List.filter_map (fun (d : datom) -> Ldb.ent_of_id db d.e)
  in
  if List.mem property_type Db_schema.closed_value_property_types && all_choices <> [] then
    let active_ids =
      List.filter_map
        (fun choice -> if Ldb.recycled choice then None else Some choice.id)
        all_choices
    in
    let ids =
      match value with
      | Wire.Array vs | Wire.List vs | Wire.Set vs -> vs
      | v -> [ v ]
    in
    List.iter
      (fun item ->
         match item with
         | Wire.Int id when not (List.mem id active_ids) ->
             let value_block = Ldb.ent_of_id db id in
             let empty_placeholder =
               match value_block with
               | Some e -> Ldb.ident_of e = Some "logseq.property/empty-placeholder"
               | None -> false
             in
             let recycled =
               match value_block with
               | Some e -> Ldb.recycled e
               | None -> false
             in
             if (not empty_placeholder) && (active_ids <> [] || recycled) then
               ignore (throw_error_no_matching_choice item)
         | _ -> ())
      ids

(* raw-set-block-property! *)
let raw_set_block_property conn (block : entity) (property : entity)
    (new_value : Wire.t) : unit =
  (match Ldb.ident_of property with
   | Some ident -> throw_error_if_read_only_property ident
   | None -> ());
  throw_error_if_invalid_property_value (Datascript.db conn) property
    (Ds_wire.value_of_transit new_value);
  let property_id =
    match Ldb.ident_of property with
    | Some i -> i
    | None -> failwith "property has no db/ident"
  in
  let tx_data = build_property_value_tx_data conn block property_id new_value in
  let replaces =
    (not (ent_many property))
    || (match new_value with Wire.Array _ | Wire.List _ -> true | _ -> false)
  in
  let tx_data =
    if not replaces then tx_data
    else
      let old_ids = entity_ref_ids block property_id in
      let new_ids =
        match new_value with
        | Wire.Array vs | Wire.List vs | Wire.Set vs ->
            List.filter_map (function Wire.Int id -> Some id | _ -> None) vs
        | Wire.Int id -> [ id ]
        | _ -> []
      in
      let stale = List.filter (fun id -> not (List.mem id new_ids)) old_ids in
      tx_data @ released_value_blocks_tx (Datascript.db conn) property stale [ block.id ]
  in
  Db_transact.transact conn tx_data
    [ ("outliner-op", Keyword "save-block") ]
  |> ignore

(* create-property-text-block! *)
let create_property_text_block conn ~(block_id : Wire.t option)
    (property_id : string) (value : Wire.t)
    ?(new_block_id : string option) ?(set_block_property = true) () : string =
  let db = Datascript.db conn in
  let property =
    match entity db (Ident property_id) with
    | Some p -> p
    | None -> failwith ("Property " ^ property_id ^ " doesn't exist yet")
  in
  let block =
    match block_id with
    | Some id -> entity_of_eid db id
    | None -> None
  in
  let value' =
    convert_property_input_string
      (match block with Some b -> ent_property_type b | None -> None)
      property value
  in
  if ent_property_type property <> Some "number" then
    (match value with
     | Wire.String _ -> ()
     | _ ->
         failwith "value should be a string");
  (* db-property-build/build-property-value-block *)
  let block_ref, page_ref =
    match block with
    | Some b -> (Wire.Int b.id,
                 (match Ldb.value b "block/page" with
                  | Some (Ref pid) -> Wire.Int pid
                  | _ -> Wire.Int b.id))
    | None -> ((match Ldb.ident_of property with
                | Some i -> Wire.Keyword i
                | None -> Wire.Nil),
               (match Ldb.ident_of property with
                | Some i -> Wire.Keyword i
                | None -> Wire.Nil))
  in
  let value_key =
    (* property-value-content? — for :default type the property's own
       type decides; here block-type version only matters for
       default-value properties *)
    match ent_property_type property with
    | Some t when List.mem t Db_schema.original_value_ref_property_types ->
        "logseq.property/value"
    | Some _ ->
        if Ldb.ident_of property = Some "logseq.property/default-value"
           &&
           (match block with
            | Some b ->
                (match ent_property_type b with
                 | Some t ->
                     List.mem t Db_schema.original_value_ref_property_types
                 | None -> false)
            | None -> false)
        then "logseq.property/value"
        else "block/title"
    | None -> "block/title"
  in
  let new_value_block =
    let m =
      Wire.Map
        [ (Wire.keyword "block/uuid",
           (match new_block_id with
            | Some u -> Wire.Uuid u
            | None -> Wire.Uuid (Uuid_gen.uuid ())))
        ; (Wire.keyword "block/page", page_ref)
        ; (Wire.keyword "block/parent", block_ref)
        ; (Wire.keyword "logseq.property/created-from-property",
           (if Ldb.ident_of property = Some "logseq.property/default-value"
            then block_ref
            else
              match Ldb.ident_of property with
              | Some i -> Wire.Keyword i
              | None -> Wire.Int property.id))
        ; (Wire.keyword "block/order", Wire.String (Db_order.gen_key_from_max ())) ]
    in
    let m = Cljs_map.assoc m value_key value' in
    Sqlite_util.block_with_timestamps m
  in
  Db_transact.batch_transact_with_temp_conn conn
    [ ("outliner-op", Keyword "create-property-text-block") ]
    (fun temp ->
       Db_transact.transact temp [ new_value_block ]
         [ ("outliner-op", Keyword "insert-blocks") ]
       |> ignore;
       if set_block_property then
         match block with
         | Some b ->
             (match Cljs_map.get new_value_block "block/uuid" with
              | Some (Wire.Uuid u) ->
                  (match
                     entity (Datascript.db temp) (Lookup_ref ("block/uuid", Uuid u))
                   with
                   | Some vb ->
                       raw_set_block_property temp b property (Wire.Int vb.id)
                   | None -> ())
              | _ -> ())
         | None -> ())
  |> ignore;
  match Cljs_map.get new_value_block "block/uuid" with
  | Some (Wire.Uuid u) -> u
  | _ -> failwith "no uuid"

(* get-property-value-eid *)
let get_property_value_eid db (property_id : string) (raw_value : value)
    : entity_id option =
  let q =
    if property_id = "block/tags" then
      Ds_timed.q_string ~caller:__FUNCTION__ db
        ~inputs:[ Arg_scalar (Result_value raw_value) ]
        "[:find [?v ...] :in $ ?title :where \
         [?v :block/title ?title] [?v :block/tags :logseq.class/Tag]]"
    else
      Ds_timed.q_string ~caller:__FUNCTION__ db
        ~inputs:
          [ Arg_scalar (Result_value (Keyword property_id))
          ; Arg_scalar (Result_value raw_value) ]
        "[:find [?v ...] :in $ ?property-id ?raw-value :where \
         [?b ?property-id ?v] \
         (or [?v :block/title ?raw-value] \
             [?v :logseq.property/value ?raw-value])]"
  in
  List.find_map
    (function
      | [ Result_entity id ] -> Some id
      | _ -> None)
    q

(* find-or-create-property-value *)
let find_or_create_property_value conn (property_id : string) (v : Wire.t)
    (block_id : Wire.t option) : entity_id =
  let db = Datascript.db conn in
  let property =
    match entity db (Ident property_id) with
    | Some p -> p
    | None -> failwith ("Property " ^ property_id ^ " doesn't exist")
  in
  let closed_values = closed_values_of property in
  let default_or_url =
    List.mem (Option.value (ent_property_type property) ~default:"")
      [ "default"; "url" ]
  in
  if closed_values <> [] then
    let vstr =
      match v with Wire.String s -> s | _ -> ""
    in
    let found =
      List.find_opt
        (fun item ->
           Ldb.string_value item "block/title" = Some vstr
           ||
           (match Ldb.value item "logseq.property/value" with
            | Some pv -> pv = Ds_wire.value_of_transit v
            | None -> false))
        closed_values
    in
    (match found with
     | Some item -> item.id
     | None -> throw_error_no_matching_choice v)
  else if
    default_or_url
    && property_id <> "logseq.property/order-list-type"
  then begin
    throw_error_if_invalid_new_property_value db property
      (Ds_wire.value_of_transit v);
    let v_uuid =
      create_property_text_block conn ~block_id property_id v
        ~set_block_property:false ()
    in
    match
      entity (Datascript.db conn) (Lookup_ref ("block/uuid", Uuid v_uuid))
    with
    | Some e -> e.id
    | None -> failwith "value block not created"
  end else
    let rv = Ds_wire.value_of_transit v in
    match get_property_value_eid db property_id rv with
    | Some id -> id
    | None ->
        let v_uuid =
          create_property_text_block conn ~block_id:None property_id v ()
        in
        (match
           entity (Datascript.db conn) (Lookup_ref ("block/uuid", Uuid v_uuid))
         with
         | Some e -> e.id
         | None -> failwith "value block not created")

(* open-text-value — a text/URL value block that can represent one
   picker label. Value blocks are owned by their parent node; choices and
   orphaned blocks are not open picker values. *)
let open_text_value db (property_id : string) (id : entity_id) : entity option =
  if id <= 0 then None
  else
    match Ldb.ent_of_id db id with
    | Some value -> (
        match Ldb.ref_ent value "logseq.property/created-from-property" with
        | Some property
          when Ldb.ident_of property = Some property_id
               && List.mem
                    (Option.value (ent_property_type property) ~default:"")
                    [ "default"; "url" ]
               && not (Ldb.closed_value value)
               && Ldb.ref_ent value "block/parent" <> None ->
            Some value
        | _ -> None)
    | None -> None

let distinct_text_values db (property_id : string) (values : Wire.t list) : Wire.t list =
  let key_of = function
    | Wire.Int id -> (
        match open_text_value db property_id id with
        | Some value -> (
            match Ldb.string_value value "block/title" with
            | Some title -> (true, title)
            | None -> (false, string_of_int id))
        | None -> (false, string_of_int id))
    | v -> (false, Ds_wire.edn_of_transit v)
  in
  let rec go seen acc = function
    | [] -> List.rev acc
    | v :: rest ->
        let key = key_of v in
        if List.mem key seen then go seen acc rest
        else go (key :: seen) (v :: acc) rest
  in
  go [] [] values

(* matching-text-id — the picker lists one id per label while every
   cardinality-many node owns its copy. *)
let matching_text_id (block : entity) (property_id : string) (picked : entity)
    : entity_id option =
  match Ldb.ref_ent picked "logseq.property/created-from-property" with
  | Some property when ent_many property ->
      let picked_title = Ldb.string_value picked "block/title" in
      List.find_map
        (fun value ->
           match Ldb.ref_ent value "block/parent" with
           | Some parent
             when parent.id = block.id
                  && Ldb.string_value value "block/title" = picked_title ->
               Some value.id
           | _ -> None)
        (Ldb.ref_ents block property_id)
  | _ -> None

(* convert-ref-property-value *)
let rec convert_ref_property_value conn (property_id : string) (v : Wire.t)
    (property_type : string) ~(entity_id : bool option)
    (block_id : Wire.t option) : Wire.t =
  let db = Datascript.db conn in
  let number_property = property_type = "number" in
  let picked =
    match block_id, v with
    | Some _, Wire.Int id when List.mem property_type [ "default"; "url" ] ->
        open_text_value db property_id id
    | _ -> None
  in
  match picked with
  | Some picked -> (
      match Option.bind block_id (entity_of_wire db) with
      | Some block -> (
          match Ldb.ref_ent picked "block/parent" with
          | Some parent when parent.id = block.id -> v
          | Some parent -> (
              match matching_text_id block property_id picked with
              | Some id -> Wire.Int id
              | None -> (
                  match Ldb.ref_ent picked "logseq.property/created-from-property" with
                  | Some property when parent.id = property.id -> v
                  | _ -> (
                      match Ldb.string_value picked "block/title" with
                      | Some title ->
                          Wire.Int
                            (find_or_create_property_value conn property_id
                               (Wire.String title) block_id)
                      | None -> v)))
          | None -> v)
      | None -> v)
  | None ->
  match v with
  | Wire.Keyword k when property_type <> "keyword" ->
      Wire.Int (db_ident_to_eid db k)
  | Wire.Array vs | Wire.List vs | Wire.Set vs
    when List.for_all (function Wire.Int _ -> true | _ -> false) vs
         && not number_property ->
      if block_id <> None && List.mem property_type [ "default"; "url" ] then
        Wire.Array
          (List.map
             (fun id ->
                convert_ref_property_value conn property_id id property_type
                  ~entity_id:None block_id)
             (distinct_text_values db property_id vs))
      else v
  | Wire.Int id when
      (not number_property)
      ||
      (entity_id <> Some false
       && (match Ldb.ent_of_id db id with
           | Some e ->
               (match Ldb.ref_ent e "logseq.property/created-from-property" with
                | Some p -> Ldb.ident_of p = Some property_id
                | None -> false)
           | None -> false)) ->
      v
  | _ when property_type = "page" ->
      (match v with
       | Wire.String s when Unicode.trim s <> "" ->
           (match Ldb.get_page db (String s) with
            | Some page when Ldb.is_page page -> Wire.Int page.id
            | _ ->
                let _title, page_uuid =
                  Outliner_page.create_bang conn s ()
                in
                (match page_uuid with
                 | None -> failwith "Failed to create page"
                 | Some u ->
                     (match
                        entity (Datascript.db conn)
                          (Lookup_ref ("block/uuid", Uuid u))
                      with
                      | Some e -> Wire.Int e.id
                      | None -> failwith "Failed to create page")))
       | _ -> failwith "Value should be non-empty string")
  | _ ->
      let v' =
        match v with
        | Wire.String s when number_property ->
            (* cljs (parse-double v) = js/parseFloat — NaN -> nil *)
            (match Common_util.parse_float s with
             | Some f -> Wire.Float f
             | None -> Wire.Nil)
        | _ -> v
      in
      (match v' with
       | Wire.Nil -> Wire.Nil
       | _ ->
           Wire.Int
             (find_or_create_property_value conn property_id v' block_id))

(* convert-ref-property-values *)
let convert_ref_property_values conn (property_id : string) (value : Wire.t)
    (property_type : string) ~(many : bool) ~(entity_id : bool option)
    ~(block_id : Wire.t option) : Wire.t =
  match value with
  | (Wire.Array vs | Wire.List vs | Wire.Set vs) when many ->
      (try
         Wire.Array
           (List.map
              (fun v ->
                 convert_ref_property_value conn property_id v property_type
                   ~entity_id block_id)
              vs)
       with e ->
         raise
           (Outliner_validate.Notification
              (Wire.Map
                 [ (Wire.keyword "type", Wire.keyword "notification")
                 ; (Wire.keyword "property-id", Wire.Keyword property_id)
                 ; (Wire.keyword "property-type", Wire.Keyword property_type)
                 ; (Wire.keyword "value", value)
                 ; (Wire.keyword "many?", Wire.Bool many)
                 ; (Wire.keyword "payload", Wire.Map
                     [ Wire.keyword "type", Wire.keyword "error"
                     ; Wire.keyword "i18n-key", Wire.keyword "property.validation/convert-many"
                     ; Wire.keyword "message", Wire.String "Failed to convert multiple property values." ])
                 ; (Wire.keyword "message",
                    Wire.String
                      ("Failed to convert many property values: "
                       ^ Printexc.to_string e)) ])))
  | _ ->
      convert_ref_property_value conn property_id value property_type
        ~entity_id block_id

(* throw-error-if-self-value *)
let throw_error_if_self_value (block : entity) (value : Wire.t) (ref_ : bool)
    : unit =
  let values =
    match value with
    | Wire.Array vs | Wire.List vs | Wire.Set vs -> vs
    | _ -> [ value ]
  in
  let has_self =
    ref_
    && List.exists
         (fun v ->
            match v with
            | Wire.Int id -> id = block.id
            | _ -> false)
         values
  in
  if has_self then
    raise
      (Outliner_validate.Notification
         (Wire.Map
            [ (Wire.keyword "type", Wire.keyword "notification")
            ; (Wire.keyword "payload",
               Wire.Map
                 [ (Wire.keyword "message",
                    Wire.String
                      "Can't set this block itself as own property value.")
                 ; (Wire.keyword "i18n-key",
                    Wire.keyword "property.validation/cant-set-self-value")
                 ; (Wire.keyword "type", Wire.keyword "error") ]) ]))

(* remove-status! *)
let remove_status conn (block_ids : Wire.t list)
    ~(preserve_task_tag : bool) (tx_meta : tx_meta) : unit =
  let db = Datascript.db conn in
  let blocks = List.filter_map (fun id -> entity_of_eid db id) block_ids in
  let task_property_idents =
    match entity db (Ident "logseq.class/Task") with
    | Some t ->
        List.filter_map Ldb.ident_of
          (Ldb.ref_ents t "logseq.property.class/properties")
    | None -> []
  in
  let other_task_properties =
    List.filter (fun i -> i <> "logseq.property/status") task_property_idents
  in
  validate_batch_deletion_of_property db blocks "logseq.property/status";
  match blocks with
  | [] -> ()
  | _ ->
      let txs =
        List.concat_map
          (fun block ->
             let status =
               Ldb.ref_ent block "logseq.property/status"
             in
             let direct_status =
               Ldb.value block "logseq.property/status" |> Option.is_some
             in
             let empty_placeholder =
               direct_status
               &&
               (match status with
                | Some s ->
                    Ldb.ident_of s = Some "logseq.property/empty-placeholder"
                | None -> false)
             in
             let task_tag =
               List.exists
                 (fun (t : entity) -> Ldb.ident_of t = Some "logseq.class/Task")
                 (Ldb.ref_ents block "block/tags")
             in
             let status_provided =
               task_tag
               || block_classes_provide_property db block
                    "logseq.property/status"
             in
             let has_other_task_prop =
               List.exists
                 (fun attr -> Option.is_some (Ldb.value block attr))
                 other_task_properties
             in
             let remove_task =
               task_tag && (not empty_placeholder)
               && (not preserve_task_tag) && (not has_other_task_prop)
             in
             if empty_placeholder then []
             else if remove_task then
               [ Wire.Array
                   [ Wire.keyword "db/retract"; Wire.Int block.id
                   ; Wire.keyword "logseq.property/status" ]
               ; Wire.Array
                   [ Wire.keyword "db/retract"; Wire.Int block.id; Wire.keyword "block/tags"
                   ; Wire.keyword "logseq.class/Task" ] ]
             else if status_provided then
               [ Cljs_map.assoc
                   (Wire.Map [ (Wire.keyword "db/id", Wire.Int block.id) ])
                   "logseq.property/status"
                   (Wire.keyword "logseq.property/empty-placeholder") ]
             else if direct_status then
               [ Wire.Array
                   [ Wire.keyword "db/retract"; Wire.Int block.id
                   ; Wire.keyword "logseq.property/status" ] ]
             else [])
          blocks
      in
      Db_transact.transact conn txs tx_meta |> ignore

(* batch-remove-property! *)
let batch_remove_property conn (block_ids : Wire.t list) (property_id : string)
    ?(preserve_task_tag = false) () : unit =
  let db = Datascript.db conn in
  throw_error_if_read_only_property property_id;
  if property_id = "logseq.property/status" then
    remove_status conn block_ids ~preserve_task_tag
      [ ("outliner-op", Keyword "batch-remove-property") ]
  else begin
    let block_eids = List.map to_eid block_ids in
    let blocks = List.filter_map (entity_of_eid db) block_eids in
    validate_batch_deletion_of_property db blocks property_id;
    if blocks <> [] then
      match entity db (Ident property_id) with
      | Some property ->
          let ids = List.map (fun (b : entity) -> b.id) blocks in
          let values =
            List.concat_map (fun block -> entity_ref_ids block property_id) blocks
          in
          (* A missing value would display the default again; retain an
             explicit empty placeholder when the property has one. *)
          let cleared =
            match Ldb.ref_ent property "logseq.property/default-value" with
            | Some _ ->
                List.concat_map
                  (fun block ->
                     if entity_ref_ids block property_id <> [] then
                       [ Wire.Array
                           [ Wire.keyword "db/add"; Wire.Int block.id
                           ; Wire.keyword property_id
                           ; Wire.keyword "logseq.property/empty-placeholder" ] ]
                     else [])
                  blocks
            | None -> []
          in
          let txs =
            List.map
              (fun id ->
                 Wire.Array [ Wire.keyword "db/retract"; Wire.Int id; Wire.keyword property_id ])
              ids
            @ cleared
            @ released_value_blocks_tx db property values ids
          in
          if txs <> [] then
            Db_transact.transact conn txs
              [ ("outliner-op", Keyword "batch-remove-property") ]
            |> ignore
      | None -> ()
  end

(* validate-batch-set-property *)
let validate_batch_set_property conn (block_eids : entity_id list)
    (property_id : string) (v : Wire.t) : unit =
  let db = Datascript.db conn in
  let blocks = List.filter_map (Ldb.ent_of_id db) block_eids in
  Outliner_validate.disallow_editing_private_built_in_nodes blocks;
  if property_id = "block/tags" then begin
    let tags = match v with
      | (Wire.Array tags | Wire.List tags | Wire.Set tags) when not (single_entity_ref v) ->
          validate_batch_deletion_of_property db blocks property_id;
          tags
      | _ -> [v]
    in
    List.iter (fun value ->
      match entity_of_wire db value with
      | Some tag -> Outliner_validate.validate_tags_property db block_eids tag.id
      | None -> Outliner_validate.disallow_tagging_a_built_in_entity db block_eids) tags
  end;
  if property_id = "logseq.property.class/extends" then
    List.iter
      (fun parent_id ->
         match Ldb.ent_of_id db parent_id with
         | Some parent ->
             Outliner_validate.validate_extends_property db parent
               (List.filter_map (Ldb.ent_of_id db) block_eids)
         | None -> ())
      (to_entity_ids db v)

(* normalize-default-url-property-value *)
let normalize_default_url_property_value db (property : entity) (value : Wire.t)
    : Wire.t =
  match value with
  | Wire.Int _ ->
      throw_error_if_invalid_property_value db property
        (Ds_wire.value_of_transit value);
      (match entity_of_wire db value with
       | Some e ->
           (match Ldb.string_value e "block/title" with
            | Some t -> Wire.String t
            | None -> value)
       | None -> value)
  | _ -> value

let normalize_and_validate_default_url_property_value db (property : entity)
    (value : Wire.t) : Wire.t =
  let value' = normalize_default_url_property_value db property value in
  (match value' with
   | Wire.Keyword _ -> ()
   | _ ->
       throw_error_if_invalid_new_property_value db property
         (Ds_wire.value_of_transit value'));
  value'

let normalize_and_validate_default_url_property_values db (property : entity)
    (value : Wire.t) ~(many : bool) : Wire.t =
  match value with
  | (Wire.Array vs | Wire.List vs | Wire.Set vs) when many ->
      Wire.Array
        (List.map
           (normalize_and_validate_default_url_property_value db property)
           vs)
  | _ -> normalize_and_validate_default_url_property_value db property value

(* throw-error-if-invalid-alias *)
let throw_error_if_invalid_alias db (source_block : entity) (alias_id : entity_id)
    : unit =
  if alias_id = source_block.id then
    raise
      (Outliner_validate.Notification
         (Wire.Map
            [ (Wire.keyword "type", Wire.keyword "notification")
            ; (Wire.keyword "payload",
               Wire.Map
                 [ (Wire.keyword "type", Wire.keyword "error")
                 ; (Wire.keyword "i18n-key", Wire.keyword "page.validation/alias-self")
                 ; (Wire.keyword "message",
                    Wire.String "Alias can't be the page itself.") ]) ]));
  (match Ldb.ent_of_id db alias_id with
   | Some alias_entity ->
       let existing_owner =
         List.of_seq
           (datoms db Avet ~a:"block/alias" ~v:(Ref alias_id) ())
         |> List.find_map (fun d -> Ldb.ent_of_id db d.e)
       in
       (match existing_owner with
        | Some owner when owner.id <> source_block.id ->
            raise
              (Outliner_validate.Notification
                 (Wire.Map
                    [ (Wire.keyword "type", Wire.keyword "notification")
                    ; (Wire.keyword "payload",
                       Wire.Map
                         [ (Wire.keyword "type", Wire.keyword "error")
                         ; (Wire.keyword "i18n-key",
                            Wire.keyword "page.validation/alias-duplicate-owner")
                         ; (Wire.keyword "message",
                            Wire.String
                              "This page is already an alias of another page.") ]) ]))
        | _ -> ());
       if Ldb.ref_ents alias_entity "block/alias" <> [] then
         raise
           (Outliner_validate.Notification
              (Wire.Map
                 [ (Wire.keyword "type", Wire.keyword "notification")
                 ; (Wire.keyword "payload",
                    Wire.Map
                      [ (Wire.keyword "type", Wire.keyword "error")
                      ; (Wire.keyword "i18n-key",
                         Wire.keyword "page.validation/alias-owns-aliases")
                      ; (Wire.keyword "message",
                         Wire.String
                           "A page that has aliases can't be used as an alias.") ]) ]))
   | None -> ());
  let source_aliases =
    List.of_seq
      (datoms db Avet ~a:"block/alias" ~v:(Ref source_block.id) ())
  in
  if source_aliases <> [] then
    raise
      (Outliner_validate.Notification
         (Wire.Map
            [ (Wire.keyword "type", Wire.keyword "notification")
            ; (Wire.keyword "payload",
               Wire.Map
                 [ (Wire.keyword "type", Wire.keyword "error")
                 ; (Wire.keyword "i18n-key",
                    Wire.keyword "page.validation/alias-source-is-alias")
                 ; (Wire.keyword "message",
                    Wire.String
                      "A page that is an alias of another page can't have its \
                       own aliases.") ]) ]))

(* throw-error-if-batch-alias-targets *)
let throw_error_if_batch_alias_targets (block_eids : Wire.t list)
    (property_id : string) : unit =
  if property_id = "block/alias" && List.length block_eids > 1 then
    raise
      (Outliner_validate.Notification
         (Wire.Map
            [ (Wire.keyword "type", Wire.keyword "notification")
            ; (Wire.keyword "payload",
               Wire.Map
                 [ (Wire.keyword "type", Wire.keyword "error")
                 ; (Wire.keyword "i18n-key",
                    Wire.keyword "page.validation/alias-batch-multiple-owners")
                 ; (Wire.keyword "message",
                    Wire.String
                      "Aliases can't be batch-set on multiple pages.") ]) ]))

(* batch-set-property! *)
let batch_set_property conn (block_ids : Wire.t list) (property_id : string)
    (v : Wire.t) ?(entity_id_opt : bool option = None)
    ?(preserve_task_tag = false) () : unit =
  throw_error_if_read_only_property property_id;
  let db = Datascript.db conn in
  if v = Wire.Nil then
    batch_remove_property conn block_ids property_id ~preserve_task_tag ()
  else begin
    let block_eids = List.map to_eid block_ids in
    throw_error_if_batch_alias_targets block_eids property_id;
    let eid_ints =
      List.filter_map
        (fun e ->
           match entity_of_eid db e with
           | Some x -> Some x.id
           | None ->
               Worker_log.error "batch-set-property/unresolved-block-eid"
                 [ ("property-id", property_id)
                 ; ("eid", Transit_codec.to_string e)
                 ; ("db-tx", string_of_int db.max_tx) ];
               None)
        block_eids
    in
    validate_batch_set_property conn eid_ints property_id v;
    let property =
      match entity db (Ident property_id) with
      | Some p -> p
      | None -> failwith ("Property " ^ property_id ^ " doesn't exist yet")
    in
    let property_type =
      Option.value (ent_property_type property) ~default:"default"
    in
    let many = ent_many property in
    let entity_id_v = entity_id_opt = Some true && (match v with Wire.Int _ -> true | _ -> false) in
    let ref_ = List.mem property_type Db_schema.all_ref_property_types in
    let extends_ = property_id = "logseq.property.class/extends" in
    let default_url_not_closed =
      List.mem property_type [ "default"; "url" ] && (not extends_)
      && closed_values_of property = []
    in
    let v' =
      if extends_ then normalize_extends_value db v
      else if ref_ && not entity_id_v then
        if default_url_not_closed then
          normalize_and_validate_default_url_property_values db property v ~many
        else
          convert_ref_property_values conn property_id v property_type ~many
            ~entity_id:entity_id_opt ~block_id:None
      else v
    in
    if v' = Wire.Nil then failwith "Property value must be not nil";
    validate_choice_ids db property (if default_url_not_closed then v else v');
    let released_candidates = ref [] in
    let replacing_block_ids = ref [] in
    let set_ids = ref [] in
    let wire_ref_ids value =
      match value with
      | Wire.Array vs | Wire.List vs | Wire.Set vs ->
          List.filter_map (function Wire.Int id -> Some id | _ -> None) vs
      | Wire.Int id -> [ id ]
      | _ -> []
    in
    let txs =
      List.concat_map
        (fun eid ->
           match entity_of_eid db eid with
           | Some block ->
               let v' =
                 if
                   default_url_not_closed
                   && not
                        (match v with
                         | Wire.Keyword _ -> entity_id_v
                         | _ -> false)
                 then
                   convert_ref_property_values conn property_id v' property_type
                     ~many ~entity_id:None ~block_id:(Some (Wire.Int block.id))
                 else v'
               in
               if ref_ then begin
                 set_ids := wire_ref_ids v' @ !set_ids;
                 let replaces =
                   (not many)
                   || (match v' with Wire.Array _ | Wire.List _ -> true | _ -> false)
                 in
                 if replaces then begin
                   released_candidates := entity_ref_ids block property_id @ !released_candidates;
                   replacing_block_ids := block.id :: !replacing_block_ids
                 end
               end;
               throw_error_if_self_value block v' ref_;
               throw_error_if_invalid_property_value (Datascript.db conn)
                 property (Ds_wire.value_of_transit v');
               if property_id = "block/alias" then
                 (let alias_ids =
                    match v' with
                    | Wire.Array vs | Wire.List vs | Wire.Set vs -> vs
                    | _ -> [ v' ]
                  in
                  List.iter
                    (fun aid ->
                       match aid with
                       | Wire.Int id ->
                           throw_error_if_invalid_alias db block id
                       | _ -> ())
                    alias_ids);
               build_property_value_tx_data conn block property_id v'
           | None -> [])
        block_eids
    in
    let released_tx =
      if ref_ then
        let stale =
          List.filter
            (fun id -> not (List.mem id !set_ids))
            !released_candidates
        in
        released_value_blocks_tx db property stale !replacing_block_ids
      else []
    in
    let txs = txs @ released_tx in
    if txs <> [] then
      Db_transact.transact conn txs
        [ ("outliner-op", Keyword "batch-set-property") ]
      |> ignore
  end

(* remove-block-property! *)
let remove_block_property conn (eid : Wire.t) (property_id : string) : unit =
  let db = Datascript.db conn in
  throw_error_if_read_only_property property_id;
  let eid' = to_eid eid in
  let block = entity_of_eid db eid' in
  let property = entity db (Ident property_id) in
  let tx_meta = [ ("outliner-op", Keyword "remove-block-property") ] in
  (match block with
   | Some b ->
       if
         not
           (List.mem property_id
              [ "logseq.property.class/extends"; "logseq.property/status" ])
       then validate_batch_deletion_of_property db [ b ] property_id
   | None -> ());
  match block with
  | None -> ()
  | Some b ->
      let cur_ident =
        match Ldb.ref_ent b property_id with
        | Some e -> Ldb.ident_of e
        | None ->
            (match Ldb.value b property_id with
             | Some (Keyword k) -> Some k
             | _ -> None)
      in
      if cur_ident = Some "logseq.property/empty-placeholder" then ()
      else if property_id = "logseq.property/status" then
        remove_status conn [ eid' ] ~preserve_task_tag:false tx_meta
      else
        let default_value_matches =
          match property with
          | Some p ->
              (match Ldb.ref_ent p "logseq.property/default-value" with
               | Some dv ->
                   (match Ldb.ref_ent b property_id with
                    | Some bv -> dv.id = bv.id
                    | None -> false)
               | None -> false)
          | None -> false
        in
        if default_value_matches then
          Db_transact.transact conn
            [ Cljs_map.assoc
                (Wire.Map [ (Wire.keyword "db/id", Wire.Int b.id) ])
                property_id (Wire.keyword "logseq.property/empty-placeholder") ]
            tx_meta
          |> ignore
        else if Ldb.is_class b && property_id = "logseq.property.class/extends" then
          Db_transact.transact conn
            [ Wire.Array
                [ Wire.keyword "db/retract"; Wire.Int b.id
                ; Wire.keyword "logseq.property.class/extends" ]
            ; Wire.Array
                [ Wire.keyword "db/add"; Wire.Int b.id
                ; Wire.keyword "logseq.property.class/extends"; Wire.keyword "logseq.class/Root" ] ]
            tx_meta
          |> ignore
        else if List.mem property_id Db_schema.db_attribute_properties then
          Db_transact.transact conn
            [ Wire.Array [ Wire.keyword "db/retract"; Wire.Int b.id; Wire.keyword property_id ] ]
            tx_meta
          |> ignore
        else batch_remove_property conn [ eid' ] property_id ()

(* set-block-db-attribute! *)
let set_block_db_attribute conn (block : entity) (property : entity option)
    (property_id : string) (raw_v : Wire.t) (tx_v : Wire.t) : unit =
  let db = Datascript.db conn in
  let validation_v =
    match property with
    | Some p when ent_ref_type p && tx_v <> Wire.Nil -> tx_v
    | _ -> raw_v
  in
  (match property with
   | Some p ->
       throw_error_if_invalid_property_value db p
         (Ds_wire.value_of_transit validation_v)
   | None -> ());
  if property_id = "block/alias" then
    (let alias_ids =
       match tx_v with
       | Wire.Array vs | Wire.List vs | Wire.Set vs -> vs
       | _ -> [ tx_v ]
     in
     List.iter
       (fun aid ->
          match aid with
          | Wire.Int id -> throw_error_if_invalid_alias db block id
          | _ -> ())
       alias_ids);
  let tx_data =
    [ Cljs_map.assoc
        (Wire.Map [ (Wire.keyword "db/id", Wire.Int block.id) ])
        property_id tx_v ]
    @ (if property_id = "logseq.property.class/extends" then
         [ Wire.Array
             [ Wire.keyword "db/retract"; Wire.Int block.id
             ; Wire.keyword "logseq.property.class/extends"; Wire.keyword "logseq.class/Root" ] ]
       else [])
  in
  Db_transact.transact conn tx_data
    [ ("outliner-op", Keyword "save-block") ]
  |> ignore

(* set-block-property! *)
let set_block_property conn (block_eid : Wire.t) (property_id : string)
    (v : Wire.t) : unit =
  Db_transact.batch_transact_with_temp_conn conn
    [ ("outliner-op", Keyword "set-block-property") ]
    (fun conn ->
       let db = Datascript.db conn in
       throw_error_if_read_only_property property_id;
       let block_eid' = to_eid block_eid in
       if not (String.contains property_id '/') then
         invalid_arg "property-id should be a keyword";
       let block = entity_of_eid db block_eid' in
       let db_attribute = Db_schema.db_schema_attr property_id in
       let property = entity db (Ident property_id) in
       (match block, property with
        | Some _, Some _ -> ()
        | _ -> failwith "Set block property failed: block or property doesn't exist");
       let property_type =
         match property with
         | Some p -> Option.value (ent_property_type p) ~default:"default"
         | None -> "default"
       in
       let ref_ = List.mem property_type Db_schema.all_ref_property_types in
       let extends_ = property_id = "logseq.property.class/extends" in
       let v' =
         if extends_ then normalize_extends_value db v
         else if ref_ then
           convert_ref_property_value conn property_id v property_type
             ~entity_id:None (Some block_eid')
         else v
       in
       (match property with
        | Some property when v' <> Wire.Nil -> validate_choice_ids db property v'
        | _ -> ());
       if v' = Wire.Nil then remove_block_property conn block_eid' property_id
       else begin
         let block = Option.get block in
         if property_id = "block/tags" then
           (Outliner_validate.disallow_tagging_a_built_in_entity db [ block.id ];
            match entity_of_wire db v' with
            | Some tag ->
                Outliner_validate.disallow_node_cant_tag_with_private_tags db
                  [ block.id ] tag.id;
                Outliner_validate.validate_block_can_tag_with_page_tag db
                  [ block.id ] tag.id;
                Outliner_validate.disallow_node_cant_tag_with_built_in_non_tags
                  db tag.id
            | None -> ());
         if extends_ then
           List.iter
             (fun parent_id ->
                match Ldb.ent_of_id db parent_id with
                | Some parent ->
                    Outliner_validate.validate_extends_property db parent [ block ]
                | None -> ())
             (to_entity_ids db v');
         if db_attribute then
           set_block_db_attribute conn block property property_id v v'
         else begin
           let property = Option.get property in
           let ref_ =
             match ent_property_type property with
             | Some t -> List.mem t Db_schema.all_ref_property_types
             | None -> false
           in
           let many = ent_many property in
           let existing_ids =
             let vals = Ldb.values block property_id in
             List.filter_map
               (fun vv -> match vv with Ref id -> Some id | _ -> None)
               vals
             |> List.sort_uniq compare
           in
           let new_ids =
             match v' with
             | Wire.Array vs | Wire.List vs | Wire.Set vs ->
                 List.filter_map
                   (fun x -> match x with Wire.Int id -> Some id | _ -> None)
                   vs
                 |> List.sort_uniq compare
             | Wire.Int id -> [ id ]
             | _ -> []
           in
           let value_matches =
             if ref_ then
               if many && (match v' with Wire.Array _ | Wire.List _ | Wire.Set _ -> true | _ -> false)
               then existing_ids = new_ids
               else
                 (* cljs compares (= existing-value v') where existing-value
                    is the entity object (or set of entities) — an int/Wire.keyword/vector
                    v' is never equal; only a de/entity with the same eid is *)
                 (match v', Ldb.value block property_id with
                  | Wire.Tagged ("datascript/Entity", Wire.Map kvs), Some (Ref id) ->
                      (match Wire.get "db/id" (Wire.Map kvs) with
                       | Some (Wire.Int nid) -> nid = id
                       | _ -> false)
                  | _ -> false)
             else
               Ldb.value block property_id
               =
               (match v' with
                | Wire.Nil -> None
                | w -> Some (Ds_wire.value_of_transit w))
           in
           throw_error_if_self_value block v' ref_;
           if not value_matches then
             raw_set_block_property conn block property v'
         end
       end)
  |> ignore

(* upsert-property! *)
let upsert_property conn (property_id : string option) (schema : Wire.t)
    ~(property_name : string option) ~(properties : (string * Wire.t) list)
    : entity =
  let db = Datascript.db conn in
  let db_ident =
    match property_id with
    | Some p -> p
    | None ->
        (match property_name with
         | Some n ->
             (try Db_ident.create_user_property_ident_from_name n
              with _ ->
                raise
                  (Outliner_validate.Notification
                     (Wire.Map
                        [ (Wire.keyword "type", Wire.keyword "notification")
                        ; (Wire.keyword "payload",
                           Wire.Map
                             [ (Wire.keyword "message",
                                Wire.String
                                  "Property failed to create. Please try a \
                                   different property name.")
                             ; (Wire.keyword "i18n-key", Wire.keyword "property/create-error")
                             ; (Wire.keyword "type", Wire.keyword "error") ]) ])))
         | None -> failwith "property-id or property-name required")
  in
  if not (String.contains db_ident '/') then
    invalid_arg "db-ident must be qualified";
  (match Cljs_map.get schema "logseq.property/type",
         Cljs_map.get schema "db/cardinality" with
   | Some (Wire.Keyword "checkbox"), Some (Wire.Keyword "db.cardinality/many") ->
       failwith ":checkbox property doesn't allow multiple values"
   | _ -> ());
  match property_id, entity db (Ident db_ident) with
  | Some _, Some property ->
      update_property conn db_ident property schema ~property_name ~properties
  | _ ->
      let k_name =
        match property_name with
        | Some n -> n
        | None ->
            (match String.rindex_opt db_ident '/' with
             | Some i -> String.sub db_ident (i + 1) (String.length db_ident - i - 1)
             | None -> db_ident)
      in
      let db_ident' = Db_ident.ensure_unique_db_ident db db_ident in
      Outliner_validate.validate_page_title k_name;
      Outliner_validate.validate_page_title_characters k_name;
      Outliner_validate.validate_property_title k_name;
      let db_id =
        match Cljs_map.get (Wire.Map (List.map (fun (k, v) -> (Wire.Keyword k, v)) properties)) "db/id" with
        | Some (Wire.Int id) -> Some id
        | _ -> None
      in
      let page =
        match db_id with
        | Some id -> Ldb.ent_of_id db id
        | None -> None
      in
      Outliner_validate.validate_page_to_property_conversion page;
      let block_uuid =
        match page with
        | Some e ->
            (match Ldb.value e "block/uuid" with
             | Some (Uuid u) -> Some u
             | _ -> None)
        | None -> None
      in
      let new_property =
        Sqlite_util.build_new_property ~title:k_name ?block_uuid
          ~properties:
            (Wire.Map (List.map (fun (k, v) -> (Wire.Keyword k, v)) properties))
          db_ident'
          (match schema with Wire.Map _ -> schema | _ -> Wire.Map [])
      in
      let tx_data =
        [ new_property ]
        @ (match db_id with
           | Some id ->
               [ Wire.Array
                   [ Wire.keyword "db/retract"; Wire.Int id; Wire.keyword "block/tags"
                   ; Wire.keyword "logseq.class/Page" ] ]
           | None -> [])
      in
      Db_transact.transact conn tx_data
        [ ("outliner-op", Keyword "upsert-property") ]
      |> ignore;
      (match entity (Datascript.db conn) (Ident db_ident') with
       | Some e -> e
       | None -> failwith "upsert-property failed to create entity")

(* node-value-target-id — resolves a :node property value to the id of
   the node it targets. Such values can be hidden property value blocks
   whose :block/title is the target's uuid. Only resolves value blocks
   created by property-ident itself — a value block created for another
   property carries its own content even when stored under this
   property. *)
let node_value_target_id db (v : value) (property_ident : attr)
    : entity_id option =
  let ent =
    match v with
    | Ref id -> Ldb.ent_of_id db id
    | Int64 i -> (
        match Datascript.Util.int64_to_int i with
        | Some id -> Ldb.ent_of_id db id
        | None -> None)
    | _ -> None
  in
  match ent with
  | Some e -> (
      let matches =
        match Ldb.ref_ent e "logseq.property/created-from-property" with
        | Some p -> Ldb.ident_of p = Some property_ident
        | None -> false
      in
      match matches, Ldb.string_value e "block/title" with
      | true, Some title when Ldb.is_uuid_string title -> (
          match entity db (Lookup_ref ("block/uuid", Uuid title)) with
          | Some target -> Some target.id
          | None -> Some e.id)
      | _ -> Some e.id)
  | None -> None

(* cljs (if (de/entity? v) (:db/id v) v) — ref values carry the target
   eid; scalars carry themselves *)
let match_value_of (v : value) : value =
  match v with
  | Ref id -> Int64 (Int64.of_int id)
  | _ -> v

(* batch-delete-property-value! *)
let batch_delete_property_value conn (block_eids : Wire.t list)
    (property_id : string) (property_value : Wire.t) : unit =
  let block_eids = List.map to_eid block_eids in
  let picked = entity_of_wire (Datascript.db conn) property_value in
  Db_transact.batch_transact_with_temp_conn conn
    [ ("outliner-op", Keyword "batch-delete-property-value") ]
    (fun conn ->
       let db = Datascript.db conn in
       match entity db (Ident property_id) with
       | Some property when ent_many property ->
           let property_is_block =
             List.exists
               (fun e ->
                  match entity_of_eid db e with
                  | Some ent -> Ldb.ident_of ent = Some property_id
                  | None -> false)
               block_eids
           in
           if not property_is_block then begin
             (match property_value with
              | Wire.Int vid when property_id = "block/tags" ->
                  let ids =
                    List.filter_map
                      (fun e ->
                         match entity_of_eid db e with
                         | Some x -> Some x.id
                         | None -> None)
                      block_eids
                  in
                  Outliner_validate.validate_tags_property_deletion db ids vid
              | _ -> ());
             if property_id = "block/tags" then begin
               let tx_data =
                 List.map
                   (fun e ->
                      Wire.Array
                        [ Wire.keyword "db/retract"; e; Wire.keyword property_id; property_value ])
                   (List.filter_map
                      (fun e ->
                         match entity_of_eid db e with
                         | Some x -> Some (Wire.Int x.id)
                         | None -> None)
                      block_eids)
               in
               Db_transact.transact conn tx_data
                 [ ("outliner-op", Keyword "save-block") ]
               |> ignore
             end else
               let node_type =
                 Ldb.value property "logseq.property/type"
                 = Some (Keyword "node")
               in
               List.iter
                 (fun e ->
                    match entity_of_eid db e with
                    | Some block ->
                        let current_val = Ldb.values block property_id in
                        (* cljs match-id — the first value equal to
                           property-value, or (for :node properties) whose
                           hidden value block resolves to it *)
                        let direct_match =
                          List.find_opt
                            (fun v ->
                               let v_id = match_value_of v in
                               Ds_wire.value_of_transit property_value
                               = v_id
                               || (node_type
                                   &&
                                   (match property_value,
                                          node_value_target_id db v
                                            property_id
                                    with
                                    | Wire.Int vid, Some tid -> vid = tid
                                    | _ -> false)))
                            current_val
                        in
                        let matched =
                          match direct_match with
                          | Some _ -> direct_match
                          | None -> (
                              match picked with
                              | Some picked -> (
                                  match matching_text_id block property_id picked with
                                  | Some id ->
                                      List.find_opt (fun v -> v = Ref id) current_val
                                  | None -> None)
                              | None -> None)
                        in
                        (match matched with
                         | Some _ when List.length current_val = 1 ->
                             remove_block_property conn (Wire.Int block.id)
                               property_id
                         | Some v ->
                             let retracted_id =
                               match v with Ref id -> Some id | _ -> None
                             in
                             let cleanup =
                               match retracted_id with
                               | Some id ->
                                   released_value_blocks_tx db property [ id ] [ block.id ]
                               | None -> []
                             in
                             Db_transact.transact conn
                               (Wire.Array
                                  [ Wire.keyword "db/retract"; Wire.Int block.id
                                  ; Wire.keyword property_id
                                  ; Ds_wire.transit_of_value
                                      (match_value_of v) ]
                                :: cleanup)
                               [ ("outliner-op", Keyword "save-block") ]
                             |> ignore
                         | None -> ())
                    | None -> ())
                 block_eids
           end
       | _ -> ())
  |> ignore

(* delete-property-value! *)
let delete_property_value conn (block_eid : Wire.t) (property_id : string)
    (property_value : Wire.t) : unit =
  batch_delete_property_value conn [ block_eid ] property_id property_value

(* build-closed-value-tx *)
let build_closed_value_tx db ~icon (property : entity) (resolved_value : Wire.t)
    ~(id : string option) ~(scoped_class_id : Wire.t) :
    Wire.t list =
  let block =
    match id with
    | Some u -> entity db (Lookup_ref ("block/uuid", Uuid u))
    | None -> None
  in
  let block_id =
    match id with Some u -> u | None -> Uuid_gen.uuid ()
  in
  let prop_type =
    match block with
    | Some b -> Ldb.string_value b "logseq.property/type"
    | None -> None
  in
  let value_key =
    match ent_property_type property with
    | Some t when List.mem t Db_schema.original_value_ref_property_types ->
        "logseq.property/value"
    | _ ->
        if Ldb.ident_of property = Some "logseq.property/default-value"
           && (match prop_type with
               | Some t -> List.mem t Db_schema.original_value_ref_property_types
               | None -> false)
        then "logseq.property/value"
        else "block/title"
  in
  let tx_data =
    match block with
    | Some _ ->
        let m =
          Wire.Map
            [ (Wire.keyword "block/uuid", Wire.Uuid block_id)
            ; (Wire.keyword "block/closed-value-property", Wire.Int property.id)
            ; (Wire.keyword "block/updated-at",
               Ds_wire.wire_int64 (Time.epoch_ms_to_int64 (Time.now ()))) ]
        in
        let m = Cljs_map.assoc m value_key resolved_value in
        [ m ]
    | None ->
        let max_order =
          match List.rev (closed_values_of property) with
          | last :: _ ->
              (match Ldb.value last "block/order" with
               | Some (String s) -> Some s
               | _ -> None)
          | [] -> None
        in
        let new_block =
          let m =
            Wire.Map
              [ (Wire.keyword "block/uuid", Wire.Uuid block_id)
              ; (Wire.keyword "block/page",
                 (match Ldb.ident_of property with
                  | Some i -> Wire.Keyword i
                  | None -> Wire.Int property.id))
              ; (Wire.keyword "block/closed-value-property",
                 (match Ldb.ident_of property with
                  | Some i -> Wire.Keyword i
                  | None -> Wire.Int property.id))
              ; (Wire.keyword "logseq.property/created-from-property",
                 (if
                    Ldb.ident_of property
                    = Some "logseq.property/default-value"
                  then Wire.Array [ Wire.keyword "block/uuid"; Wire.Uuid block_id ]
                  else
                    match Ldb.ident_of property with
                    | Some i -> Wire.Keyword i
                    | None -> Wire.Int property.id))
              ; (Wire.keyword "block/parent",
                 (match Ldb.ident_of property with
                  | Some i -> Wire.Keyword i
                  | None -> Wire.Int property.id)) ]
          in
          let m = Cljs_map.assoc m value_key resolved_value in
          let m = Sqlite_util.block_with_timestamps m in
          Cljs_map.assoc m "block/order"
            (Wire.String (Db_order.gen_key max_order None))
        in
        [ new_block
        ; Wire.Map
            [ (Wire.keyword "db/id", Wire.Int property.id)
            ; (Wire.keyword "block/updated-at",
               Ds_wire.wire_int64 (Time.epoch_ms_to_int64 (Time.now ()))) ] ]
  in
  let target = Wire.Array [ Wire.keyword "block/uuid"; Wire.Uuid block_id ] in
  let icon_tx =
    match icon with
    | None -> []
    | Some Wire.Nil ->
        [Wire.Array [Wire.keyword "db/retract"; target; Wire.keyword "logseq.property/icon"]]
    | Some image ->
        [Wire.Array [Wire.keyword "db/add"; target; Wire.keyword "logseq.property/icon"; image]]
  in
  tx_data @ icon_tx
  @ (if scoped_class_id <> Wire.Nil then
       [ Wire.Array
           [ Wire.keyword "db/add"; target
           ; Wire.keyword "logseq.property/choice-classes"; scoped_class_id ] ]
     else [])

let notification_warning ~message ~i18n_key : 'a =
  raise
    (Outliner_validate.Notification
       (Wire.Map
          [ (Wire.keyword "type", Wire.keyword "notification")
          ; (Wire.keyword "payload",
             Wire.Map
               [ (Wire.keyword "message", Wire.String message)
               ; (Wire.keyword "i18n-key", Wire.keyword i18n_key)
               ; (Wire.keyword "type", Wire.keyword "warning") ]) ]))

(* held-open-values — only values still held through the property need
   conversion; history alone is not a holder. *)
let held_open_values db (property : entity) : entity list =
  match Ldb.ident_of property with
  | None -> []
  | Some ident ->
      List.of_seq
        (datoms db Avet ~a:"logseq.property/created-from-property" ~v:(Ref property.id) ())
      |> List.filter_map (fun (d : datom) -> Ldb.ent_of_id db d.e)
      |> List.filter (fun value ->
           (not (Ldb.closed_value value))
           && (not (Ldb.is_page value))
           && Seq.uncons (datoms db Avet ~a:ident ~v:(Ref value.id) ()) <> None)

let content_key (e : entity) : value option = Db_property.property_value_content e
module Choice_content = Map.Make (struct
  type t = value
  let compare = Datascript.Util.compare_value
end)

(* promote-values-to-choices! — every distinct current value becomes a
   choice; duplicate open copies are repointed to the matching choice and
   then retracted once holders and history no longer reference them. *)
let promote_values_to_choices conn (property : entity) ~(held : entity list)
    ~(candidates : entity list) : unit =
  let db = Datascript.db conn in
  let existing_choices = closed_values_of property in
  let by_content = ref Choice_content.empty in
  let choice_ids = Hashtbl.create 31 in
  let index value =
    Hashtbl.replace choice_ids value.id ();
    Option.iter (fun content ->
      if not (Choice_content.mem content !by_content) then
        by_content := Choice_content.add content value !by_content) (content_key value)
  in
  let choice_of value =
    Option.bind (content_key value) (fun content -> Choice_content.find_opt content !by_content)
  in
  List.iter index existing_choices;
  let values = List.filter (fun value ->
    if Ldb.recycled value || Option.is_some (choice_of value) then false
    else (index value; true)) candidates in
  if List.exists Ldb.recycled held then
    notification_warning
      ~message:"Restore or permanently delete blocks with this property in the recycle bin before adding choices."
      ~i18n_key:"property.choice/recycled-values";
  if List.exists (fun value -> choice_of value = None) held then
    notification_warning
      ~message:"Include all current property values when converting them to choices."
      ~i18n_key:"property.choice/incomplete-values";
  let copies =
    List.filter_map
      (fun value ->
         if Hashtbl.mem choice_ids value.id then None
         else Option.map (fun choice -> (value, choice)) (choice_of value))
      held
  in
  let default = Ldb.value property "logseq.property/default-value" in
  let obsolete =
    List.filter_map (fun (value, _) ->
      if default = Some (Ref value.id) then None else Some value) copies
  in
  if
    List.exists
      (fun value ->
         Seq.uncons (datoms db Avet ~a:"block/parent" ~v:(Ref value.id) ()) <> None)
      (values @ obsolete)
  then
    notification_warning
      ~message:"Move child blocks out of property values before converting them to choices."
      ~i18n_key:"property.choice/has-children";
  if values <> [] || copies <> [] then begin
    let property_tx =
      Wire.Map
        [ (Wire.keyword "db/id", Wire.Int property.id)
        ; (Wire.keyword "block/updated-at",
           Ds_wire.wire_int64 (Time.epoch_ms_to_int64 (Time.now ()))) ]
    in
    let value_tx =
      List.map
        (fun (value : entity) ->
           Wire.Map
             [ (Wire.keyword "db/id", Wire.Int value.id)
             ; (Wire.keyword "block/closed-value-property", Wire.Int property.id)
             ; (Wire.keyword "block/parent", Wire.Int property.id)
             ; (Wire.keyword "block/page", Wire.Int property.id) ])
        values
    in
    let repoint_tx =
      match Ldb.ident_of property with
      | None -> []
      | Some ident ->
          List.concat_map
            (fun ((value : entity), (choice : entity)) ->
               let holder_tx =
                 List.of_seq (datoms db Avet ~a:ident ~v:(Ref value.id) ())
                 |> List.concat_map (fun (d : datom) ->
                      [ Wire.Array
                          [ Wire.keyword "db/retract"; Wire.Int d.e; Wire.keyword ident
                          ; Wire.Int value.id ]
                      ; Wire.Array
                          [ Wire.keyword "db/add"; Wire.Int d.e; Wire.keyword ident
                          ; Wire.Int choice.id ] ])
               in
               let history_tx =
                 List.of_seq
                   (datoms db Avet ~a:"logseq.property.history/ref-value" ~v:(Ref value.id) ())
                 |> List.map (fun (d : datom) ->
                      Wire.Array
                        [ Wire.keyword "db/add"; Wire.Int d.e
                        ; Wire.keyword "logseq.property.history/ref-value"; Wire.Int choice.id ])
               in
               holder_tx @ history_tx)
            copies
    in
    Db_transact.transact conn ((property_tx :: value_tx) @ repoint_tx)
      [ ("outliner-op", Keyword "add-existing-values-to-closed-values") ]
    |> ignore;
    if obsolete <> [] then
      let db_after = Datascript.db conn in
      Db_transact.transact conn
        (retract_value_blocks_tx db_after obsolete
           ~releasing_attr:(Option.value (Ldb.ident_of property) ~default:"")
           ~releasing_ids:[])
        [ ("outliner-op", Keyword "add-existing-values-to-closed-values") ]
      |> ignore
  end

let non_choice_values_to_choices conn (property_id : string) : unit =
  let db = Datascript.db conn in
  match entity db (Ident property_id) with
  | Some property ->
      let held = held_open_values db property in
      if held <> [] then
        promote_values_to_choices conn property ~held ~candidates:held
  | None -> ()

(* upsert-closed-value! *)
let upsert_closed_value ?icon conn (property_id : string)
    ~(id : string option) ~(value : Wire.t) ~(description : string option)
    ~(scoped_class_id : Wire.t) : unit =
  let db = Datascript.db conn in
  let property =
    match entity db (Ident property_id) with
    | Some p -> p
    | None -> failwith ("Property " ^ property_id ^ " doesn't exist")
  in
  (match ent_property_type property with
   | Some t when List.mem t Db_schema.closed_value_property_types ->
       let value' =
         match value with Wire.String s -> Wire.String (Unicode.trim s) | _ -> value
       in
       let resolved_value = convert_property_input_string None property value' in
       let validate_message =
         match Ds_wire.value_of_transit resolved_value with
         | exception _ -> Some "invalid"
         | rv ->
             validate_property_value_aux_value db ~new_closed_value:true
               property rv ~many:(ent_many property)
       in
       let exists =
         List.exists
           (fun (b : entity) ->
              let content =
                match Ldb.value b "logseq.property/value" with
                | Some v -> v
                | None ->
                    (match Ldb.string_value b "block/title" with
                     | Some t -> String t
                     | None -> Nil)
              in
              let content_str =
                match content with
                | String s -> s
                | v -> Ds_wire.edn_of_transit (Ds_wire.transit_of_value v)
              in
              let resolved_str =
                match resolved_value with
                | Wire.String s -> s
                | w -> Ds_wire.edn_of_transit w
              in
              content_str = resolved_str
              &&
              (match id, Ldb.value b "block/uuid" with
               | Some i, Some (Uuid u) -> i <> u
               | _ -> true))
           (closed_values_of property)
       in
       if exists then
         raise
           (Outliner_validate.Notification
              (Wire.Map
                 [ (Wire.keyword "error", Wire.keyword "value-exists")
                 ; (Wire.keyword "type", Wire.keyword "notification")
                 ; (Wire.keyword "payload",
                    Wire.Map
                      [ (Wire.keyword "message", Wire.String "Choice already exists.")
                      ; (Wire.keyword "i18n-key", Wire.keyword "property.choice/already-exists")
                      ; (Wire.keyword "type", Wire.keyword "warning") ]) ]));
       (match validate_message with
        | Some msg ->
            let vstr =
              match value' with Wire.String s -> s | _ -> ""
            in
            raise
              (Outliner_validate.Notification
                 (Wire.Map
                    [ (Wire.keyword "error", Wire.keyword "value-invalid")
                    ; (Wire.keyword "type", Wire.keyword "notification")
                    ; (Wire.keyword "payload",
                       Wire.Map
                         [ (Wire.keyword "message",
                            Wire.String
                              ("Invalid choice \"" ^ vstr
                               ^ "\" for this property: " ^ msg ^ "."))
                         ; (Wire.keyword "i18n-key", Wire.keyword "property.choice/invalid")
                         ; (Wire.keyword "i18n-args",
                            Wire.Array
                              [ Wire.String vstr; Wire.String msg ])
                         ; (Wire.keyword "type", Wire.keyword "warning") ]) ]))
        | None -> ());
       (match resolved_value with
        | Wire.Nil -> ()
        | _ ->
            let tx_data =
              build_closed_value_tx db ~icon property resolved_value ~id ~scoped_class_id
            in
            ignore
              (Db_transact.batch_transact_with_temp_conn conn
              [ ("outliner-op", Keyword "upsert-closed-value") ]
              (fun conn ->
                 Db_transact.transact conn tx_data [] |> ignore;
                 non_choice_values_to_choices conn property_id;
                 match description with
                 | Some desc when Unicode.trim desc <> "" ->
                     let existing_desc =
                       match id with
                       | Some u ->
                           (match
                              entity db (Lookup_ref ("block/uuid", Uuid u))
                            with
                            | Some e ->
                                Ldb.ref_ent e "logseq.property/description"
                            | None -> None)
                       | None -> None
                     in
                     (match existing_desc with
                      | Some de ->
                          Db_transact.transact conn
                            [ Cljs_map.assoc_list
                                (Wire.Map [ (Wire.keyword "db/id", Wire.Int de.id) ])
                                [ "block/title", Wire.String desc
                                ; "block/updated-at",
                                  Ds_wire.wire_int64
                                    (Time.epoch_ms_to_int64 (Time.now ())) ] ]
                            []
                          |> ignore
                      | None ->
                          let target =
                            match id with
                            | Some u -> u
                            | None ->
                                (match tx_data with
                                 | Wire.Map _ :: _ ->
                                     (match Cljs_map.get (List.hd tx_data) "block/uuid" with
                                      | Some (Wire.Uuid u) -> u
                                      | _ -> "")
                                 | _ -> "")
                          in
                          set_block_property conn
                            (Wire.Array [ Wire.keyword "block/uuid"; Wire.Uuid target ])
                            "logseq.property/description"
                            (Wire.String desc))
                 | _ -> ())))
   | _ -> ())

(* add-existing-values-to-closed-values! *)
let add_existing_values_to_closed_values conn (property_id : string)
    (values : string list) : unit =
  let db = Datascript.db conn in
  match entity db (Ident property_id) with
  | Some property ->
      let values' = List.filter (fun s -> Unicode.trim s <> "") values in
      if values' <> [] then
        let candidates =
          List.filter_map
            (fun u -> entity db (Lookup_ref ("block/uuid", Uuid u)))
            values'
        in
        promote_values_to_choices conn property
          ~held:(held_open_values db property) ~candidates
  | None -> ()

(* delete-closed-value! *)
let delete_closed_value conn (property_id : string) (value_block_id : string)
    : unit =
  let db = Datascript.db conn in
  let property =
    match entity db (Ident property_id) with
    | Some p -> p
    | None -> failwith "Invalid property"
  in
  if not (Ldb.is_property property) then failwith "Invalid property";
  match entity db (Lookup_ref ("block/uuid", Uuid value_block_id)) with
  | Some value_block ->
      if Ldb.built_in value_block then
        raise
          (Outliner_validate.Notification
             (Wire.Map
                [ (Wire.keyword "type", Wire.keyword "notification")
                ; (Wire.keyword "payload",
                   Wire.Map
                     [ (Wire.keyword "message",
                        Wire.String
                          "The choice can't be deleted because it's built-in.")
                     ; (Wire.keyword "i18n-key",
                        Wire.keyword "property.choice/cant-delete-built-in")
                     ; (Wire.keyword "type", Wire.keyword "warning") ]) ]))
      else begin
        let tx_data =
          Outliner_blocks.delete_blocks db [ value_block ]
          @ [ Wire.Map
                [ (Wire.keyword "db/id", Wire.Int property.id)
                ; (Wire.keyword "block/updated-at",
                   Ds_wire.wire_int64 (Time.epoch_ms_to_int64 (Time.now ()))) ] ]
        in
        Db_transact.transact conn tx_data
          [ ("outliner-op", Keyword "delete-closed-value") ]
        |> ignore
      end
  | None -> ()

(* class-add-property! / class-remove-property! resolve class-id via
   (d/entity @conn class-id), which accepts a db/ident keyword or a
   [:block/uuid] lookup-ref — op args arrive as uuid strings while direct
   calls pass ident strings. *)
let entity_of_class_id db (class_id : string) =
  match entity db (Ident class_id) with
  | Some _ as r -> r
  | None -> entity db (Lookup_ref ("block/uuid", Uuid class_id))

(* class-add-property! *)
let class_add_property conn (class_id : string) (property_id : string) : unit =
  let db = Datascript.db conn in
  if property_id <> "logseq.property/empty-placeholder" then
    match entity_of_class_id db class_id with
    | Some class_ ->
        if Ldb.is_class class_ then
          match entity db (Ident property_id) with
          | Some property when Ldb.is_property property ->
              Db_transact.transact conn
                [ Wire.Array
                    [ Wire.keyword "db/add"; Wire.Int class_.id
                    ; Wire.keyword "logseq.property.class/properties"; Wire.keyword property_id ] ]
                [ ("outliner-op", Keyword "class-add-property") ]
              |> ignore
          | _ -> ()
        else failwith "Can't add a property to a block that isn't a class"
    | None -> ()

(* class-remove-property! *)
let class_remove_property conn (class_id : string) (property_id : string) : unit =
  let db = Datascript.db conn in
  match entity_of_class_id db class_id with
  | Some class_ when Ldb.is_class class_ ->
      (match entity db (Ident property_id) with
       | Some property when Ldb.is_property property ->
           if not (Db_class.built_in_class_property class_ property) then
             Db_transact.transact conn
               [ Wire.Array
                   [ Wire.keyword "db/retract"; Wire.Int class_.id
                   ; Wire.keyword "logseq.property.class/properties"; Wire.keyword property_id ] ]
               [ ("outliner-op", Keyword "class-remove-property") ]
             |> ignore
       | _ -> ())
  | _ -> ()
