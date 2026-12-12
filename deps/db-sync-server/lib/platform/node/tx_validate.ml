(* Port of upstream logseq.db.frontend.validate/validate-tx-report:
   entities semantically changed by a tx are validated against the DB entity
   schema; invalid txs are rejected. Closed-values validation is off and
   strict url validation is skipped in the tx path, matching upstream. *)

open Datascript

let datoms_of_entity db e = List.of_seq (Datascript.datoms db Eavt ~e ())

let first_value db e attr =
  match List.of_seq (Datascript.datoms db Eavt ~e ~a:attr ()) with
  | datom :: _ -> Some datom.v
  | [] -> None

let has_attr db e attr = Option.is_some (first_value db e attr)

let ident_entid db ident = Datascript.entid db "db/ident" (Keyword ident)
let uuid_entid db uuid = Datascript.entid db "block/uuid" (Uuid uuid)

let entity_tag_idents db e =
  List.filter_map
    (fun datom ->
       match datom.v with
       | Ref tag ->
         (match first_value db tag "db/ident" with
          | Some (Keyword ident) -> Some ident
          | _ -> None)
       | _ -> None)
    (List.of_seq (Datascript.datoms db Eavt ~e ~a:"block/tags" ()))

let has_tag db e ident = List.mem ident (entity_tag_idents db e)
let entity_exists db e = datoms_of_entity db e <> []

(* entity-util predicates *)
let is_internal_page db e = has_tag db e "logseq.class/Page"
let is_class db e = has_tag db e "logseq.class/Tag"
let is_property db e = has_tag db e "logseq.class/Property"
let is_journal db e = has_tag db e "logseq.class/Journal"
let is_page db e = is_internal_page db e || is_journal db e || is_class db e || is_property db e
let is_asset db e = has_attr db e "logseq.property.asset/type"
let is_whiteboard db e = has_tag db e "logseq.class/Whiteboard"

(* ---- static schema data ---- *)

let card_many_attributes =
  [ "block/refs"; "block/tags"; "block/alias"; "block/closed-value-property" ]

let db_attribute_properties =
  [ "block/alias"; "block/tags"; "block/parent"; "block/order"; "block/collapsed?"
  ; "block/page"; "block/refs"; "block/link"; "block/title"; "block/closed-value-property"
  ; "block/journal-day"; "block/created-at"; "block/updated-at" ]

let public_db_attribute_properties = [ "block/alias"; "block/tags" ]

let logseq_property_namespaces =
  [ "logseq.property"; "logseq.property.tldraw"; "logseq.property.pdf"; "logseq.property.fsrs"
  ; "logseq.property.linked-references"; "logseq.property.asset"; "logseq.property.table"
  ; "logseq.property.node"; "logseq.property.code"; "logseq.property.repeat"
  ; "logseq.property.journal"; "logseq.property.class"; "logseq.property.view"
  ; "logseq.property.user"; "logseq.property.history"; "logseq.property.reaction"
  ; "logseq.property.sync"; "logseq.property.publish"; "logseq.property.recycle"
  ; "logseq.property.comments"; "logseq.property.agent" ]

let logseq_ident_namespaces = logseq_property_namespaces @ [ "logseq.class"; "logseq.kv" ]

let page_classes =
  [ "logseq.class/Page"; "logseq.class/Tag"; "logseq.class/Property"; "logseq.class/Journal"
  ; "logseq.class/Whiteboard"; "logseq.class/Quote-block"; "logseq.class/Math-block"
  ; "logseq.class/Pdf-annotation"; "logseq.class/Template" ]

let internal_built_in_property_types =
  [ "keyword"; "map"; "coll"; "any"; "entity"; "class"; "page"; "property"; "string"; "json"; "raw-number" ]

let user_built_in_property_types =
  [ "default"; "number"; "date"; "datetime"; "checkbox"; "url"; "node"; "asset" ]

let user_allowed_internal_property_types = [ "map"; "json"; "string" ]

(* properties validated directly in schemas instead of validate-property-value *)
let required_properties =
  [ "logseq.property.asset/type"; "logseq.property.asset/checksum"; "logseq.property.asset/size"
  ; "logseq.property/created-from-property"; "logseq.property/value"
  ; "logseq.property.history/scalar-value"; "logseq.property.history/block"
  ; "logseq.property.history/property"; "logseq.property.history/ref-value"
  ; "logseq.property.class/extends"
  ; "logseq.property.reaction/emoji-id"; "logseq.property.reaction/target" ]

let schema_properties =
  [ "db/cardinality"; "logseq.property/type"; "logseq.property/hide?"
  ; "logseq.property/public?"; "logseq.property/ui-position"
  ; "logseq.property/view-context"; "logseq.property/classes" ]

let property_exceptions = required_properties @ schema_properties @ [ "block/tags" ]

(* ---- keyword helpers ---- *)

let namespace_of k =
  match String.index_opt k '/' with
  | Some i -> String.sub k 0 i
  | None -> ""

let contains_sub s sub =
  let ls = String.length s and lsub = String.length sub in
  let rec loop i =
    if i + lsub > ls then false
    else if String.sub s i lsub = sub then true
    else loop (i + 1)
  in
  lsub = 0 || loop 0

let user_property_namespace s = contains_sub s ".property"

let is_property_kw k =
  let ns = namespace_of k in
  ns <> ""
  && (List.mem ns logseq_property_namespaces
      || user_property_namespace ns
      || List.mem k public_db_attribute_properties)

let is_logseq_property_kw k = List.mem (namespace_of k) logseq_property_namespaces
let is_plugin_property_kw k =
  let ns = namespace_of k in
  String.length ns >= 16 && String.sub ns 0 16 = "plugin.property."

(* ---- value classification ---- *)

let as_int = function
  | Ref e -> Some e
  | Int64 i -> Some (Int64.to_int i)
  | _ -> None

let is_int_value v = Option.is_some (as_int v)
let is_string_value = function String _ -> true | _ -> false
let is_bool_value = function Bool _ -> true | _ -> false
let is_keyword_value = function Keyword _ -> true | _ -> false
let is_uuid_value = function Uuid _ -> true | _ -> false
let is_number_value = function Int64 _ | Float _ -> true | _ -> false
let is_instant_value = function Instant _ -> true | _ -> false

(* order key validation: mirrors fractional-indexing validate-order-key,
   invalid keys are treated as validation failures *)
let valid_order_key key =
  if key = "" then false
  else
    try Logseq_db_sync_server.Order_key.validate key; true
    with _ -> false

(* ---- entity maps ---- *)

type entval =
  | Single of value
  | Multi of value list

let entval_values = function
  | Single v -> [ v ]
  | Multi vs -> vs

(* datoms->entity-maps: group entity datoms into attr->value(s) *)
let entity_map_of_datoms datoms =
  let tbl = Hashtbl.create 17 in
  List.iter
    (fun datom ->
       let a = datom.a in
       let existing = try Hashtbl.find tbl a with Not_found -> [] in
       Hashtbl.replace tbl a (existing @ [ datom.v ]))
    datoms;
  Hashtbl.fold
    (fun a values acc ->
       let dedup = List.fold_left (fun acc v -> if List.mem v acc then acc else v :: acc) [] values in
       let v =
         if List.mem a card_many_attributes then Multi (List.rev dedup)
         else match List.rev dedup with
           | [ single ] -> Single single
           | many -> Multi many
       in
       (a, v) :: acc)
    tbl
    []

(* fix :many property values that only had one value -> wrap in set *)
let fixup_many_property_values db emap =
  List.map
    (fun (k, v) ->
       if is_property_kw k then
         match ident_entid db k with
         | Some prop_eid ->
           let many =
             match first_value db prop_eid "db/cardinality" with
             | Some (Keyword "db.cardinality/many") -> true
             | _ -> false
           in
           if many then (match v with Single single -> (k, Multi [ single ]) | multi -> (k, multi))
           else (k, v)
         | None -> (k, v)
       else (k, v))
    emap

(* property entity minimal map for validation *)
type property_info =
  { p_ident : string
  ; p_value_type_ref : bool
  ; p_many : bool
  ; p_type : string
  }

let property_info_of db prop_eid =
  let keyword_attr attr =
    match first_value db prop_eid attr with
    | Some (Keyword k) -> Some k
    | _ -> None
  in
  match keyword_attr "db/ident" with
  | None -> None
  | Some ident ->
    Some
      { p_ident = ident
      ; p_value_type_ref = keyword_attr "db/valueType" = Some "db.type/ref"
      ; p_many = keyword_attr "db/cardinality" = Some "db.cardinality/many"
      ; p_type = (match keyword_attr "logseq.property/type" with Some t -> t | None -> "")
      }

let property_info_by_ident db ident =
  match ident_entid db ident with
  | Some eid -> property_info_of db eid
  | None -> None

(* update-properties-in-ents: move property attrs into :block/properties tuples.
   Result: plain attrs map + property tuples [(prop_info, entval)] + optional tags tuple *)
type prepared_entity =
  { attrs : (string * entval) list
  ; properties : (property_info * entval) list
  ; tags : entval option
  ; built_in : bool
  }

let prepare_entity db emap =
  let attrs = ref [] in
  let properties = ref [] in
  let tags = ref None in
  let built_in =
    match List.assoc_opt "logseq.property/built-in?" emap with
    | Some (Single (Bool true)) -> true
    | _ -> false
  in
  List.iter
    (fun (k, v) ->
       if k = "block/tags" then begin
         tags := Some v;
         attrs := (k, v) :: !attrs
       end else if is_property_kw k && not (List.mem k property_exceptions) && ident_entid db k <> None then begin
         match property_info_by_ident db k with
         | Some info -> properties := (info, v) :: !properties
         | None -> attrs := (k, v) :: !attrs
       end else
         attrs := (k, v) :: !attrs)
    emap;
  { attrs = List.rev !attrs; properties = List.rev !properties; tags = !tags; built_in }

(* ---- property value validation ---- *)

let empty_placeholder_value db prop v =
  if prop.p_value_type_ref then
    match as_int v with
    | Some eid ->
      (match first_value db eid "db/ident" with
       | Some (Keyword "logseq.property/empty-placeholder") -> true
       | _ -> false)
    | None -> false
  else
    v = Keyword "logseq.property/empty-placeholder"

(* validate one scalar value against the property type. db-aware fns per
   upstream property.type validation, with new-closed-value? false and
   skip-strict-url-validate? true *)
let validate_scalar db prop_type v =
  (* upstream validates with (d/entity db val), which resolves entity ids and
     lookup refs alike; values may also survive as unresolved lookup forms *)
  let entity_of v =
    match as_int v with
    | Some e when entity_exists db e -> Some e
    | _ ->
      let lookup attr lv =
        match Datascript.entid db attr lv with
        | Some e when entity_exists db e -> Some e
        | _ -> None
      in
      (match v with
       | Ref_to (Lookup_ref (attr, lv)) -> lookup attr lv
       | Ref_to (Entity_id e) when entity_exists db e -> Some e
       | Ref_to (Ident ident) -> (match ident_entid db ident with Some e when entity_exists db e -> Some e | _ -> None)
       | Vector [ Keyword attr; lv ] | List [ Keyword attr; lv ] -> lookup attr lv
       | _ -> None)
  in
  match prop_type with
  | "default" ->
    (* text-entity?: entity with string block/title and some block/page *)
    (match entity_of v with
     | Some e ->
       (match first_value db e "block/title" with
        | Some (String _) -> has_attr db e "block/page"
        | _ -> false)
     | None -> false)
  | "number" ->
    (match entity_of v with
     | Some e ->
       (match first_value db e "logseq.property/value" with
        | Some value -> is_number_value value
        | None -> false)
     | None -> false)
  | "date" ->
    (match entity_of v with
     | Some e -> has_attr db e "block/title" && is_journal db e
     | None -> false)
  | "datetime" -> is_number_value v
  | "checkbox" -> is_bool_value v
  | "url" ->
    (* skip-strict-url-validate? true: entity title just needs to be a string *)
    (match entity_of v with
     | Some e -> is_string_value (match first_value db e "block/title" with Some t -> t | None -> Nil)
     | None -> false)
  | "node" ->
    (match entity_of v with
     | Some e -> has_attr db e "block/title"
     | None -> false)
  | "asset" ->
    (match entity_of v with
     | Some e -> has_attr db e "block/title" && List.mem "logseq.class/Asset" (entity_tag_idents db e)
     | None -> false)
  | "string" | "json" -> is_string_value v
  | "raw-number" -> is_number_value v
  | "entity" -> entity_of v <> None
  | "class" -> (match entity_of v with Some e -> is_class db e | None -> false)
  | "property" -> (match entity_of v with Some e -> is_property db e | None -> false)
  | "page" -> (match entity_of v with Some e -> is_page db e | None -> false)
  | "keyword" -> is_keyword_value v
  | "map" -> (match v with Map _ -> true | _ -> false)
  | "coll" -> (match v with List _ | Vector _ | Set _ -> true | _ -> false)
  | "any" -> true
  | _ -> true

let validate_property_tuple db (prop, v) =
  if prop.p_type = "" then true
  else if prop.p_many then begin
    let values = entval_values v in
    List.for_all (fun value -> validate_scalar db prop.p_type value) values
    || (match values with
        | first :: _ -> empty_placeholder_value db prop first
        | [] -> false)
  end else begin
    match v with
    | Single value ->
      validate_scalar db prop.p_type value || empty_placeholder_value db prop value
    | Multi values ->
      (* non-many property with multiple values: validate the collapsed value as-is;
         upstream passes the set to validate-fn which fails entity lookups *)
      (match values with
       | [ single ] -> validate_scalar db prop.p_type single || empty_placeholder_value db prop single
       | _ -> false)
  end

(* ---- attr spec validation ---- *)

type attr_spec =
  | Required of string * (value -> bool)
  | Optional of string * (value -> bool)

let check_attrs attrs specs =
  List.for_all
    (fun spec ->
       match spec with
       | Required (name, pred) ->
         (match List.assoc_opt name attrs with
          | Some (Single v) -> pred v
          | Some (Multi vs) -> (match vs with [ single ] -> pred single | _ -> false)
          | None -> false)
       | Optional (name, pred) ->
         (match List.assoc_opt name attrs with
          | Some (Single v) -> pred v
          | Some (Multi vs) -> (match vs with [ single ] -> pred single | _ -> false)
          | None -> true))
    specs

let any_value _ = true
let int_value = is_int_value
let string_value = is_string_value
let bool_value = is_bool_value
let keyword_value = is_keyword_value
let uuid_value = is_uuid_value
let order_value v = is_string_value v && (match v with String s -> valid_order_key s | _ -> false)
let double_value = is_number_value

(* set-of-int check over entval *)
let is_int_set = function
  | Multi vs -> List.for_all is_int_value vs
  | Single v -> is_int_value v

let check_set_attr attrs name required =
  match List.assoc_opt name attrs with
  | Some v -> is_int_set v
  | None -> not required

(* page-or-block-attrs: uuid/created-at/updated-at required plus optional attrs *)
let valid_page_or_block_attrs attrs =
  check_attrs
    attrs
    [ Required ("block/uuid", uuid_value)
    ; Required ("block/created-at", int_value)
    ; Required ("block/updated-at", int_value)
    ; Optional ("logseq.property/deleted-at", int_value)
    ; Optional ("block/tx-id", int_value)
    ; Optional ("block/collapsed?", bool_value)
    ; Optional ("block/warning", keyword_value)
    ; Optional ("logseq.property/created-by-ref", int_value)
    ]
  && check_set_attr attrs "block/refs" false

(* block/properties validation *)
let valid_block_properties db prep =
  List.for_all (fun tuple -> validate_property_tuple db tuple) prep.properties

(* block/tags validation: built-in single tag + page-class exclusivity *)
let valid_block_tags db prep =
  match prep.tags with
  | None -> true
  | Some tags_value ->
    let tag_eids = List.filter_map as_int (entval_values tags_value) in
    let tag_idents =
      List.filter_map
        (fun eid -> match first_value db eid "db/ident" with Some (Keyword k) -> Some k | _ -> None)
        tag_eids
    in
    let built_in_ok = (not prep.built_in) || List.length tag_eids = 1 in
    let page_class_ids = List.filter_map (ident_entid db) page_classes in
    let page_class_id = ident_entid db "logseq.class/Page" in
    let page_mixing_ok =
      match page_class_id with
      | Some pcid when List.mem pcid tag_eids ->
        List.for_all (fun eid -> eid = pcid || not (List.mem eid page_class_ids)) tag_eids
      | _ -> true
    in
    let _ = tag_idents in
    built_in_ok && page_mixing_ok

(* per-type schemas *)

let valid_block_common_attrs attrs =
  check_attrs
    attrs
    [ Required ("block/title", string_value)
    ; Required ("block/parent", int_value)
    ; Required ("block/page", int_value)
    ; Optional ("block/link", int_value)
    ; Optional ("logseq.property/created-from-property", int_value)
    ]

let valid_normal_block attrs =
  check_attrs attrs [ Required ("block/order", order_value) ]
  && valid_block_common_attrs attrs

let valid_whiteboard_block attrs = valid_block_common_attrs attrs

let valid_normal_page attrs =
  check_attrs
    attrs
    [ Required ("block/name", string_value)
    ; Required ("block/title", string_value)
    ; Optional ("block/journal-day", int_value)
    ; Optional ("block/parent", int_value)
    ; Optional ("block/order", order_value)
    ]

let valid_class_page attrs =
  let class_ident value =
    match value with
    | Keyword k -> contains_sub (namespace_of k) ".class"
    | _ -> false
  in
  let root_variant =
    match List.assoc_opt "db/ident" attrs with
    | Some (Single (Keyword "logseq.class/Root")) -> true
    | _ -> false
  in
  let base =
    check_attrs
      attrs
      [ Required ("block/name", string_value)
      ; Required ("block/title", string_value) ]
  in
  if root_variant then base
  else
    base
    && check_attrs attrs [ Required ("db/ident", class_ident) ]
    && check_set_attr attrs "logseq.property.class/extends" true

let valid_hidden_page attrs =
  check_attrs
    attrs
    [ Required ("block/name", string_value)
    ; Required ("block/title", string_value)
    ; Optional ("block/order", order_value) ]
  &&
  match List.assoc_opt "logseq.property/hide?" attrs with
  | Some (Single (Bool true)) -> true
  | _ -> false

let valid_property_common attrs =
  check_attrs
    attrs
    [ Optional ("logseq.property/hide?", bool_value)
    ; Optional ("logseq.property/public?", bool_value)
    ; Optional ("db/index", bool_value)
    ; Optional ("block/order", order_value)
    ]
  &&
  (match List.assoc_opt "logseq.property/ui-position" attrs with
   | Some (Single (Keyword k)) -> List.mem k [ "properties"; "block-left"; "block-right"; "block-below" ]
   | Some _ -> false
   | None -> true)
  &&
  (match List.assoc_opt "db/valueType" attrs with
   | Some (Single (Keyword "db.type/ref")) -> true
   | Some _ -> false
   | None -> true)
  &&
  (match List.assoc_opt "db/cardinality" attrs with
   | Some (Single (Keyword k)) -> List.mem k [ "db.cardinality/many"; "db.cardinality/one" ]
   | Some _ -> false
   | None -> true)
  &&
  (match List.assoc_opt "logseq.property/view-context" attrs with
   | Some (Single (Keyword k)) -> List.mem k [ "page"; "block"; "class"; "property"; "never" ]
   | Some _ -> false
   | None -> true)
  && check_set_attr attrs "logseq.property/classes" false

let valid_property_page _db attrs =
  let type_enum allowed =
    match List.assoc_opt "logseq.property/type" attrs with
    | Some (Single (Keyword t)) -> List.mem t allowed
    | _ -> false
  in
  let page_base =
    check_attrs
      attrs
      [ Required ("block/name", string_value)
      ; Required ("block/title", string_value) ]
    && valid_property_common attrs
  in
  match List.assoc_opt "db/ident" attrs with
  | Some (Single (Keyword ident)) ->
    let internal =
      is_logseq_property_kw ident || List.mem ident db_attribute_properties
    in
    let plugin = is_plugin_property_kw ident in
    if internal then
      page_base
      && type_enum (internal_built_in_property_types @ user_built_in_property_types)
    else if plugin then
      page_base
      && type_enum (user_built_in_property_types @ [ "json"; "string"; "page" ])
    else
      page_base
      && user_property_namespace (namespace_of ident)
      && type_enum (user_allowed_internal_property_types @ user_built_in_property_types)
  | _ -> false

let valid_property_value_block attrs =
  check_attrs
    attrs
    [ Required ("block/parent", int_value)
    ; Required ("block/order", order_value)
    ; Required ("block/page", int_value)
    ; Required ("logseq.property/created-from-property", int_value)
    ; Optional ("block/link", int_value) ]
  &&
  match List.assoc_opt "logseq.property/value" attrs with
  | Some (Single v) -> is_string_value v || is_number_value v || is_bool_value v
  | _ -> false

let valid_closed_value_block attrs =
  let base =
    check_attrs
      attrs
      [ Required ("block/parent", int_value)
      ; Required ("block/order", order_value)
      ; Required ("block/page", int_value)
      ; Required ("logseq.property/created-from-property", int_value)
      ; Optional ("block/link", int_value)
      ; Optional ("block/title", string_value) ]
    && (match List.assoc_opt "db/ident" attrs with
        | Some (Single (Keyword k)) -> is_logseq_property_kw k
        | Some _ -> false
        | None -> true)
    && (match List.assoc_opt "logseq.property/value" attrs with
        | Some (Single v) -> is_string_value v || is_number_value v
        | Some _ -> false
        | None -> true)
    && check_set_attr attrs "block/closed-value-property" false
  in
  base
  && (List.assoc_opt "block/title" attrs <> None || List.assoc_opt "logseq.property/value" attrs <> None)

let valid_reaction_entity attrs =
  check_attrs
    attrs
    [ Required ("block/uuid", uuid_value)
    ; Required ("logseq.property.reaction/emoji-id", string_value)
    ; Required ("logseq.property.reaction/target", int_value)
    ; Required ("block/created-at", int_value)
    ; Optional ("block/tx-id", int_value) ]
  && check_set_attr attrs "block/refs" false

let valid_property_history_block attrs =
  check_attrs
    attrs
    [ Required ("block/uuid", uuid_value)
    ; Required ("block/created-at", int_value)
    ; Optional ("block/updated-at", int_value)
    ; Required ("logseq.property.history/block", int_value)
    ; Required ("logseq.property.history/property", int_value)
    ; Optional ("logseq.property.history/ref-value", int_value)
    ; Optional ("logseq.property.history/scalar-value", any_value)
    ; Optional ("block/tx-id", int_value) ]
  && (List.assoc_opt "logseq.property.history/ref-value" attrs <> None
      || List.assoc_opt "logseq.property.history/scalar-value" attrs <> None)

let valid_asset_block attrs =
  check_attrs
    attrs
    [ Required ("logseq.property.asset/type", string_value)
    ; Required ("logseq.property.asset/checksum", string_value)
    ; Required ("logseq.property.asset/size", int_value)
    ; Optional ("logseq.property.asset/width", int_value)
    ; Optional ("logseq.property.asset/height", int_value)
    ; Optional ("logseq.property.asset/align", keyword_value)
    ; Required ("block/title", string_value)
    ; Required ("block/parent", int_value)
    ; Required ("block/order", order_value)
    ; Required ("block/page", int_value)
    ; Optional ("block/link", int_value)
    ; Optional ("logseq.property/created-from-property", int_value) ]

let valid_file_block attrs =
  check_attrs
    attrs
    [ Required ("block/uuid", uuid_value)
    ; Optional ("block/tx-id", int_value)
    ; Optional ("block/created-at", int_value)
    ; Optional ("block/updated-at", int_value)
    ; Required ("file/content", string_value)
    ; Required ("file/path", string_value)
    ; Optional ("file/size", int_value)
    ; Required ("file/created-at", is_instant_value)
    ; Required ("file/last-modified-at", is_instant_value) ]

let valid_db_ident_key_val attrs =
  (match List.assoc_opt "db/ident" attrs with
   | Some (Single (Keyword k)) -> List.mem (namespace_of k) logseq_ident_namespaces
   | _ -> false)
  && List.assoc_opt "kv/value" attrs <> None
  && check_attrs attrs [ Optional ("block/tx-id", int_value) ]

let valid_property_value_placeholder attrs =
  (match List.assoc_opt "db/ident" attrs with
   | Some (Single (Keyword "logseq.property/empty-placeholder")) -> true
   | _ -> false)
  && check_attrs
       attrs
       [ Required ("block/uuid", uuid_value)
       ; Optional ("block/tx-id", int_value)
       ; Optional ("block/created-at", int_value)
       ; Optional ("block/updated-at", int_value) ]

(* entity-dispatch-key *)
let dispatch_key db eid =
  let has attr = has_attr db eid attr in
  if has "logseq.property.reaction/target" then `Reaction
  else if is_property db eid then `Property
  else if is_class db eid then `Class
  else if is_page db eid
          && (match first_value db eid "logseq.property/hide?" with Some (Bool true) -> true | _ -> false)
  then `Hidden
  else if is_whiteboard db eid then `Normal_page
  else if is_page db eid then `Normal_page
  else if is_asset db eid then `Asset_block
  else if has "file/path" then `File_block
  else if has "logseq.property.history/block" then `Property_history_block
  else if has "block/closed-value-property" then `Closed_value_block
  else if has "logseq.property/created-from-property" && has "logseq.property/value" then `Property_value_block
  else if (match first_value db eid "db/ident" with Some (Keyword "logseq.property/empty-placeholder") -> true | _ -> false)
  then `Property_value_placeholder
  else if has "block/uuid" then `Block
  else `Db_ident_key_value

let validate_by_dispatch db prep dispatch =
  let attrs = prep.attrs in
  let base_ok =
    match dispatch with
    | `Block ->
      (valid_normal_block attrs || valid_whiteboard_block attrs)
      && valid_page_or_block_attrs attrs
    | `Normal_page -> valid_normal_page attrs && valid_page_or_block_attrs attrs
    | `Class -> valid_class_page attrs && valid_page_or_block_attrs attrs
    | `Hidden -> valid_hidden_page attrs && valid_page_or_block_attrs attrs
    | `Property -> valid_property_page db attrs && valid_page_or_block_attrs attrs
    | `Asset_block -> valid_asset_block attrs && valid_page_or_block_attrs attrs
    | `File_block -> valid_file_block attrs
    | `Reaction -> valid_reaction_entity attrs
    | `Property_history_block -> valid_property_history_block attrs
    | `Property_value_block -> valid_property_value_block attrs && valid_page_or_block_attrs attrs
    | `Closed_value_block -> valid_closed_value_block attrs && valid_page_or_block_attrs attrs
    | `Db_ident_key_value -> valid_db_ident_key_val attrs
    | `Property_value_placeholder -> valid_property_value_placeholder attrs
  in
  base_ok && valid_block_properties db prep && valid_block_tags db prep

(* changed-entity-ids *)
let bookkeeping_attrs = [ "block/created-at"; "block/updated-at" ]

let changed_entity_ids db_after tx_data =
  let tbl = Hashtbl.create 17 in
  List.iter
    (fun datom ->
       let existing = try Hashtbl.find tbl datom.e with Not_found -> [] in
       Hashtbl.replace tbl datom.e (datom :: existing))
    tx_data;
  Hashtbl.fold
    (fun e datoms acc ->
       let non_bookkeeping =
         List.exists (fun datom -> not (List.mem datom.a bookkeeping_attrs)) datoms
       in
       let bad_attr_value =
         List.exists
           (fun datom ->
              match first_value db_after e datom.a with
              | Some v -> not (is_int_value v)
              | None -> true)
           datoms
       in
       if non_bookkeeping || bad_attr_value then e :: acc else acc)
    tbl
    []

exception Invalid_tx_entities

(* validate-tx-report: returns true if valid *)
let validate_tx_report db_after tx_data =
  let changed = changed_entity_ids db_after tx_data in
  List.for_all
    (fun e ->
       let datoms = datoms_of_entity db_after e in
       if datoms = [] then true
       else begin
         let emap = entity_map_of_datoms datoms |> fixup_many_property_values db_after in
         let prep = prepare_entity db_after emap in
         validate_by_dispatch db_after prep (dispatch_key db_after e)
       end)
    changed
