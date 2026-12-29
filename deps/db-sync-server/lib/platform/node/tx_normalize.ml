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

let property_ref_attr db attr =
  match Datascript.entid db "db/ident" (Keyword attr) with
  | None -> false
  | Some property ->
    (match first_value db property "db/valueType" with
     | Some (Keyword "db.type/ref") -> true
     | _ -> false)

let ref_value_type db_after db_before attr = property_ref_attr db_after attr || property_ref_attr db_before attr


let i32 value = Int32.of_int value
let i32_to_int value = Int32.to_int value
let i32_add = Int32.add
let i32_mul = Int32.mul
let i32_xor = Int32.logxor
let i32_shift_left = Int32.shift_left
let i32_shift_right = Int32.shift_right
let i32_shift_right_logical = Int32.shift_right_logical

let i32_rotate_left value bits =
  Int32.logor (Int32.shift_left value bits) (Int32.shift_right_logical value (32 - bits))

let murmur3_mix_k1 value =
  value
  |> fun value -> i32_mul value (i32 (-862048943))
  |> fun value -> i32_rotate_left value 15
  |> fun value -> i32_mul value (i32 461845907)

let murmur3_mix_h1 hash value =
  i32_xor hash value
  |> fun hash -> i32_rotate_left hash 13
  |> fun hash -> i32_add (i32_mul hash (i32 5)) (i32 (-430675100))

let murmur3_fmix hash length =
  i32_xor hash (i32 length)
  |> fun hash -> i32_xor hash (i32_shift_right_logical hash 16)
  |> fun hash -> i32_mul hash (i32 (-2048144789))
  |> fun hash -> i32_xor hash (i32_shift_right_logical hash 13)
  |> fun hash -> i32_mul hash (i32 (-1028477387))
  |> fun hash -> i32_xor hash (i32_shift_right_logical hash 16)

let murmur3_hash_int value =
  if value = 0 then 0
  else
    value
    |> i32
    |> murmur3_mix_k1
    |> murmur3_mix_h1 Int32.zero
    |> fun hash -> murmur3_fmix hash 4
    |> i32_to_int

let murmur3_hash_unencoded_chars text =
  let hash = ref Int32.zero in
  let index = ref 1 in
  let length = String.length text in
  while !index < length do
    let code = Char.code text.[!index - 1] lor (Char.code text.[!index] lsl 16) in
    hash := murmur3_mix_h1 !hash (murmur3_mix_k1 (i32 code));
    index := !index + 2
  done;
  if length land 1 = 1 then
    hash := i32_xor !hash (murmur3_mix_k1 (i32 (Char.code text.[length - 1])));
  murmur3_fmix !hash (2 * length) |> i32_to_int

let java_string_hash text =
  let hash = ref Int32.zero in
  String.iter (fun ch -> hash := i32_add (i32_mul !hash (i32 31)) (i32 (Char.code ch))) text;
  i32_to_int !hash

let clojure_hash_combine seed hash =
  i32_xor
    (i32 seed)
    (i32_add
       (i32_add (i32 hash) (i32 (-1640531527)))
       (i32_add (i32_shift_left (i32 seed) 6) (i32_shift_right (i32 seed) 2)))
  |> i32_to_int

let split_namespace value =
  match String.rindex_opt value '/' with
  | Some index -> String.sub value 0 index, String.sub value (index + 1) (String.length value - index - 1)
  | None -> "", value

let clojure_symbol_hash symbol =
  let namespace, name = split_namespace symbol in
  clojure_hash_combine (murmur3_hash_unencoded_chars name) (java_string_hash namespace)

let clojure_keyword_hash name =
  i32_add (i32 (clojure_symbol_hash name)) (i32 (-1640531527)) |> i32_to_int

let cljs_hash_number value =
  let modulus = 2147483647 in
  let result = value mod modulus in
  if result < 0 then result + modulus else result

let cljs_hash_number64 value =
  let modulus = Int64.of_int 2147483647 in
  let result = Int64.rem value modulus in
  let result = if Int64.compare result Int64.zero < 0 then Int64.add result modulus else result in
  Int64.to_int result

let mix_collection_hash hash_basis count =
  hash_basis
  |> i32
  |> murmur3_mix_k1
  |> murmur3_mix_h1 Int32.zero
  |> fun hash -> murmur3_fmix hash count
  |> i32_to_int

let cljs_hash_string value = murmur3_hash_int (java_string_hash value)

let rec cljs_hash_value = function
  | Nil -> 0
  | Bool true -> 1231
  | Bool false -> 1237
  | Int64 value -> cljs_hash_number64 value
  | Float value -> cljs_hash_number (int_of_float value)
  | Ref value -> cljs_hash_number value
  | String value -> cljs_hash_string value
  | Symbol value -> clojure_symbol_hash value
  | Keyword value -> clojure_keyword_hash value
  | Uuid value -> cljs_hash_string value
  | Instant value -> cljs_hash_number (Int64.to_int value)
  | List values | Vector values -> cljs_hash_ordered values
  | Set values ->
    let count, hash = List.fold_left (fun (count, hash) value -> count + 1, i32_add hash (i32 (cljs_hash_value value))) (0, Int32.zero) values in
    mix_collection_hash (i32_to_int hash) count
  | Tuple values ->
    let count, hash =
      List.fold_left
        (fun (count, hash) value ->
          let value_hash = match value with Some value -> cljs_hash_value value | None -> 0 in
          count + 1, i32_add (i32_mul (i32 31) hash) (i32 value_hash))
        (0, i32 1)
        values
    in
    mix_collection_hash (i32_to_int hash) count
  | Map entries ->
    let hashes = List.map (fun (key, value) -> cljs_hash_ordered [ key; value ]) entries in
    let count, hash = List.fold_left (fun (count, hash) value -> count + 1, i32_add hash (i32 value)) (0, Int32.zero) hashes in
    mix_collection_hash (i32_to_int hash) count
  | Regex value -> cljs_hash_string value
  | TxRef -> cljs_hash_string "db/current-tx"
  | Ref_to _ -> 0

and cljs_hash_ordered values =
  let count, hash =
    List.fold_left
      (fun (count, hash) value -> count + 1, i32_add (i32_mul (i32 31) hash) (i32 (cljs_hash_value value)))
      (0, i32 1)
      values
  in
  mix_collection_hash (i32_to_int hash) count

let cljs_hamt_key_compare left_hash right_hash =
  let rec loop level =
    if level >= 7 then 0
    else
      let shift = level * 5 in
      let mask = Int32.of_int 31 in
      let left = Int32.logand (Int32.shift_right_logical (Int32.of_int left_hash) shift) mask |> Int32.to_int in
      let right = Int32.logand (Int32.shift_right_logical (Int32.of_int right_hash) shift) mask |> Int32.to_int in
      if left <> right then compare left right else loop (level + 1)
  in
  loop 0

let same_key (datom : datom) (other : datom) =
  datom.e = other.e && datom.a = other.a && datom.v = other.v && datom.tx = other.tx

let remove_conflict_datoms tx_data =
  let groups =
    List.fold_left
      (fun acc (datom : datom) ->
        let key = datom.e, datom.a, datom.v, datom.tx in
        let rec update = function
          | [] -> [ key, [ datom ] ]
          | ((other_key, values) as entry) :: rest ->
            if other_key = key then (other_key, values @ [ datom ]) :: rest
            else entry :: update rest
        in
        update acc)
      []
      tx_data
  in
  let hash_key (e, attr, value, tx) =
    cljs_hash_ordered [ Int64 (Int64.of_int e); Keyword attr; value; Int64 (Int64.of_int tx) ]
  in
  let groups =
    if List.length groups <= 8 then groups
    else List.stable_sort (fun (left, _) (right, _) -> cljs_hamt_key_compare (hash_key left) (hash_key right)) groups
  in
  groups
  |> List.filter_map (fun (_, values) -> match List.rev values with datom :: _ -> Some datom | [] -> None)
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

type map_order = string list * string list

let value_key_name = function
  | String value | Keyword value | Symbol value -> Some value
  | _ -> None

let ordered_map_entries map_orders entries =
  let named = List.map (fun (key, value) -> value_key_name key, (key, value)) entries in
  if List.exists (fun (name, _) -> name = None) named then entries
  else
    let names = List.filter_map fst named in
    let sorted_names = List.sort_uniq compare names in
    if List.length sorted_names <> List.length names then entries
    else
      match List.find_opt (fun (signature, _) -> signature = sorted_names) map_orders with
      | None -> entries
      | Some (_, original_order) ->
        let position name =
          let rec loop index = function
            | [] -> List.length original_order
            | value :: rest -> if value = name then index else loop (index + 1) rest
          in
          loop 0 original_order
        in
        named
        |> List.stable_sort (fun (left, _) (right, _) -> compare (position (Option.get left)) (position (Option.get right)))
        |> List.map snd

let rec transit_of_entity_ref map_orders = function
  | Entity_id eid -> Transit.Int eid
  | Temp_id value -> Transit.String value
  | CurrentTx -> Transit.Keyword "db/current-tx"
  | Ident ident -> Transit.Keyword ident
  | Lookup_ref (attr, value) -> Transit.Array [ Transit.Keyword attr; transit_of_value map_orders value ]

and transit_of_value map_orders = function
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
  | Ref_to entity -> transit_of_entity_ref map_orders entity
  | List values -> Transit.List (List.map (transit_of_value map_orders) values)
  | Vector values -> Transit.Array (List.map (transit_of_value map_orders) values)
  | Set values -> Transit.Set (List.map (transit_of_value map_orders) values)
  | Map entries ->
    Transit.Map (List.map (fun (key, value) -> transit_of_value map_orders key, transit_of_value map_orders value) (ordered_map_entries map_orders entries))
  | Tuple values ->
    Transit.Array
      (List.map (function Some value -> transit_of_value map_orders value | None -> Transit.Null) values)
  | TxRef -> Transit.Keyword "db/current-tx"

let transit_of_item map_orders = function
  | Datom_item { added; entity; attr; value; tx } ->
    Transit.Array
      [ Transit.Keyword (if added then "db/add" else "db/retract")
      ; transit_of_entity_ref map_orders entity
      ; Transit.Keyword attr
      ; transit_of_value map_orders value
      ; Transit.Int tx
      ]
  | Retract_entity_item entity ->
    Transit.Array [ Transit.Keyword "db/retractEntity"; transit_of_entity_ref map_orders entity ]

let encode ?(map_orders=[]) items =
  items
  |> List.map (transit_of_item map_orders)
  |> fun values -> Transit.to_string ~mode:Transit.Normal (Transit.Array values)
