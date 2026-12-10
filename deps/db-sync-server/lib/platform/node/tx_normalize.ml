open Datascript

type item =
  | Datom_item of
      { added : bool
      ; entity : entity_ref
      ; attr : attr
      ; value : value
      ; tx : tx
      }
  | Retract_entity_item of entity_ref

let datoms db index ?e ?a ?v () = List.of_seq (Datascript.datoms db index ?e ?a ?v ())

let entity_exists db eid =
  match datoms db Eavt ~e:eid () with
  | [] -> false
  | _ -> true

let first_value db eid attr =
  match datoms db Eavt ~e:eid ~a:attr () with
  | datom :: _ -> Some datom.v
  | [] -> None

let block_uuid db eid =
  match first_value db eid "block/uuid" with
  | Some (Uuid uuid) -> Some uuid
  | _ -> None

let ident db eid =
  match first_value db eid "db/ident" with
  | Some (Keyword ident) -> Some ident
  | _ -> None

let eid_lookup db eid =
  if not (entity_exists db eid) then None
  else match block_uuid db eid with
    | Some uuid -> Some (Lookup_ref ("block/uuid", Uuid uuid))
    | None -> Option.map (fun ident -> Ident ident) (ident db eid)

let eid_tempid db eid =
  if not (entity_exists db eid) then None
  else match block_uuid db eid with
    | Some uuid -> Some (Temp_id uuid)
    | None -> Option.map (fun ident -> Temp_id (":" ^ ident)) (ident db eid)

let resolve_eid db_before db_after retract eid =
  if retract then eid_lookup db_before eid
  else match eid_lookup db_before eid with
    | Some entity -> Some entity
    | None -> eid_tempid db_after eid

let schema_ref_attr db attr =
  match Datascript.Schema.schema_attr_by_name (Datascript.schema db) attr with
  | Some schema_attr -> schema_attr.value_type = Some RefType
  | None -> false

let ref_value_type db_after db_before attr = schema_ref_attr db_after attr || schema_ref_attr db_before attr

let same_key (datom : datom) (other : datom) =
  datom.e = other.e && datom.a = other.a && datom.v = other.v && datom.tx = other.tx

let remove_conflict_datoms tx_data =
  let rec loop acc = function
    | [] -> acc
    | datom :: rest ->
      let without_conflicts = List.filter (fun existing -> not (same_key existing datom)) acc in
      loop (without_conflicts @ [ datom ]) rest
  in
  loop [] tx_data
  |> List.stable_sort (fun (a : datom) (b : datom) -> compare a.tx b.tx)

let entity_id_of_uuid db uuid = Datascript.entid db "block/uuid" (Uuid uuid)

let replace_attr_retract_with_retract_entity db_after tx_data =
  let retract_replacement (datom : datom) =
    if (not datom.added) && datom.a = "block/uuid" then
      match datom.v with
      | Uuid uuid ->
        let existing = entity_id_of_uuid db_after uuid in
        if existing <> Some datom.e then
          let target =
            match existing with
            | Some _ -> Entity_id datom.e
            | None -> Lookup_ref ("block/uuid", Uuid uuid)
          in
          Some target
        else None
      | _ -> None
    else None
  in
  let rec loop seen acc = function
    | [] -> List.rev acc
    | datom :: rest ->
      (match retract_replacement datom with
       | Some target when not (List.mem datom.e seen) ->
         loop (datom.e :: seen) (Retract_entity_item target :: acc) rest
       | _ ->
         loop seen
           (Datom_item
              { added = datom.added
              ; entity = Entity_id datom.e
              ; attr = datom.a
              ; value = datom.v
              ; tx = datom.tx
              }
            :: acc)
           rest)
  in
  loop [] [] tx_data

let item_rank = function
  | Retract_entity_item _ -> 3
  | Datom_item { attr = "db/ident"; _ } -> 0
  | Datom_item { attr = "db/valueType"; _ } -> 1
  | Datom_item { attr = "db/cardinality"; _ } -> 2
  | Datom_item _ -> 3

let sort_items items = List.stable_sort (fun left right -> compare (item_rank left) (item_rank right)) items

let entity_ref_matches left right =
  match left, right with
  | Entity_id left, Entity_id right -> left = right
  | Temp_id left, Temp_id right -> left = right
  | Ident left, Ident right -> left = right
  | Lookup_ref (left_attr, left_value), Lookup_ref (right_attr, right_value) ->
    left_attr = right_attr && left_value = right_value
  | _ -> false

let normalize_value db_after db_before retract attr value =
  match value with
  | Ref target when target > 0 && ref_value_type db_after db_before attr ->
    (match resolve_eid db_before db_after retract target with
     | Some entity -> Some (Ref_to entity)
     | None -> None)
  | _ -> Some value

let normalize_datom db_after db_before = function
  | Datom_item { added; entity = Entity_id eid; attr; value; tx } ->
    (match resolve_eid db_before db_after (not added) eid with
     | None -> None
     | Some entity ->
       (match normalize_value db_after db_before (not added) attr value with
        | None -> None
        | Some value -> Some (Datom_item { added; entity; attr; value; tx })))
  | item -> Some item

let normalize_retract_entity_item db_before = function
  | Retract_entity_item (Entity_id eid) ->
    (match eid_lookup db_before eid with
     | Some entity -> Some (Retract_entity_item entity)
     | None -> None)
  | item -> Some item

let retract_entity_target_uuid = function
  | Lookup_ref ("block/uuid", Uuid uuid) -> Some uuid
  | _ -> None

let value_matches_entity target value =
  match value with
  | Ref_to entity -> entity_ref_matches target entity
  | _ -> false

let remove_retract_entity_ref db_after items =
  let retract_targets = List.filter_map (function Retract_entity_item entity -> Some entity | _ -> None) items in
  let target_exists target =
    match target with
    | Entity_id eid -> entity_exists db_after eid
    | Lookup_ref (attr, value) -> Option.is_some (Datascript.entid db_after attr value)
    | Temp_id _ | Ident _ | CurrentTx -> false
  in
  let missing_targets = List.filter (fun target -> not (target_exists target)) retract_targets in
  if missing_targets = [] then items
  else
    List.filter
      (function
        | Retract_entity_item _ -> true
        | Datom_item { entity; value; _ } ->
          not
            (List.exists
               (fun target -> entity_ref_matches target entity || value_matches_entity target value)
               missing_targets))
      items

let datom_uuid_addition item =
  match item with
  | Datom_item { added = true; attr = "block/uuid"; value = Uuid uuid; _ } -> Some uuid
  | _ -> None

let reorder_retract_entity items =
  let recreated_uuids = List.filter_map datom_uuid_addition items in
  let is_recreated_retract = function
    | Retract_entity_item entity ->
      (match retract_entity_target_uuid entity with
       | Some uuid -> List.mem uuid recreated_uuids
       | None -> false)
    | _ -> false
  in
  let is_retract = function Retract_entity_item _ -> true | _ -> false in
  let recreated, rest = List.partition is_recreated_retract items in
  let end_retracts, middle = List.partition is_retract rest in
  recreated @ middle @ end_retracts

let normalize db_after db_before tx_data =
  let without_conflicts = remove_conflict_datoms tx_data in
  let with_retract_entities = replace_attr_retract_with_retract_entity db_after without_conflicts in
  let sorted = sort_items with_retract_entities in
  let normalized_datoms = List.filter_map (normalize_datom db_after db_before) sorted in
  let normalized_retracts = List.filter_map (normalize_retract_entity_item db_before) normalized_datoms in
  let without_stale_refs = remove_retract_entity_ref db_after normalized_retracts in
  reorder_retract_entity without_stale_refs

module Transit = Transit_melange.Transit.Json

let small_int value =
  if Int64.compare value (Int64.of_int min_int) >= 0 && Int64.compare value (Int64.of_int max_int) <= 0
  then Transit.Int (Int64.to_int value)
  else Transit.Int64 value

let rec transit_of_entity_ref = function
  | Entity_id eid -> Transit.Int eid
  | Temp_id value -> Transit.String value
  | CurrentTx -> Transit.Keyword "db/current-tx"
  | Ident ident -> Transit.Keyword ident
  | Lookup_ref (attr, value) -> Transit.Array [ Transit.Keyword attr; transit_of_value value ]

and transit_of_value = function
  | Nil -> Transit.Null
  | Int64 value -> small_int value
  | Float value -> Transit.Float value
  | String value -> Transit.String value
  | Symbol value -> Transit.Symbol value
  | Bool value -> Transit.Bool value
  | Keyword value -> Transit.Keyword value
  | Uuid value -> Transit.Uuid value
  | Instant value -> Transit.Date value
  | Regex value -> Transit.Tagged ("regex", Transit.String value)
  | Ref value -> Transit.Int value
  | Ref_to entity -> transit_of_entity_ref entity
  | List values -> Transit.List (List.map transit_of_value values)
  | Vector values -> Transit.Array (List.map transit_of_value values)
  | Set values -> Transit.Set (List.map transit_of_value values)
  | Map entries ->
    Transit.Map (List.map (fun (key, value) -> transit_of_value key, transit_of_value value) entries)
  | Tuple values ->
    Transit.Array
      (List.map (function Some value -> transit_of_value value | None -> Transit.Null) values)
  | TxRef -> Transit.Keyword "db/current-tx"

let transit_of_item = function
  | Datom_item { added; entity; attr; value; tx } ->
    Transit.Array
      [ Transit.Keyword (if added then "db/add" else "db/retract")
      ; transit_of_entity_ref entity
      ; Transit.Keyword attr
      ; transit_of_value value
      ; Transit.Int tx
      ]
  | Retract_entity_item entity ->
    Transit.Array [ Transit.Keyword "db/retractEntity"; transit_of_entity_ref entity ]

let encode items =
  items
  |> List.map transit_of_item
  |> fun values -> Transit.to_string ~mode:Transit.Normal (Transit.Array values)
