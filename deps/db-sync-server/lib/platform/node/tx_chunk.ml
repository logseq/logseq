open Datascript

let max_items = 500

let ref_attr db attr = Datascript.Schema.schema_attr_is_ref (Datascript.schema db) attr

let cardinality_many db attr =
  match Datascript.Schema.schema_attr_by_name (Datascript.schema db) attr with
  | Some schema_attr -> schema_attr.cardinality = Many
  | None -> false

type group_key =
  | Temp_key of string
  | Replacement_key of entity_ref * attr

let temp_key = function
  | Temp_id value -> Some (Temp_key value)
  | _ -> None

let replacement_key replaced entity attr =
  if List.exists (fun pair -> pair = (entity, attr)) replaced then Some (Replacement_key (entity, attr)) else None

let value_temp_key value =
  match value with
  | Ref_to entity -> temp_key entity
  | _ -> None

let tx_item_group_keys db replaced = function
  | Entity { db_id = Some entity; _ } -> (match temp_key entity with Some key -> [ key ] | None -> [])
  | Add (entity, attr, value) ->
    List.filter_map
      (fun key -> key)
      [ temp_key entity
      ; (if ref_attr db attr then value_temp_key value else None)
      ; replacement_key replaced entity attr
      ]
  | Retract (entity, attr, value) ->
    List.filter_map
      (fun key -> key)
      [ temp_key entity
      ; (match value with
         | Some value when ref_attr db attr -> value_temp_key value
         | _ -> None)
      ; (match value with
         | Some _ -> replacement_key replaced entity attr
         | None -> None)
      ]
  | CompareAndSet (entity, attr, _expected, value) ->
    List.filter_map
      (fun key -> key)
      [ temp_key entity
      ; (if ref_attr db attr then value_temp_key value else None)
      ]
  | RetractEntity entity -> (match temp_key entity with Some key -> [ key ] | None -> [])
  | _ -> []

let replaced_value_attrs db tx_ops =
  tx_ops
  |> List.filter_map (function
       | Retract (entity, attr, Some _)
         when (match entity with Temp_id _ -> false | _ -> true) && not (cardinality_many db attr) ->
         Some (entity, attr)
       | _ -> None)

let update_range key index ranges =
  let current = try Some (List.assoc key ranges) with Not_found -> None in
  let start, finish =
    match current with
    | Some (start, finish) -> min start index, max finish index
    | None -> index, index
  in
  (key, (start, finish)) :: List.remove_assoc key ranges

let merge_ranges ranges =
  let sorted = List.sort (fun (left, _) (right, _) -> compare left right) ranges in
  let rec loop merged = function
    | [] -> List.rev merged
    | (start, finish) :: rest ->
      (match merged with
       | (prev_start, prev_finish) :: tail when start <= prev_finish ->
         loop ((prev_start, max prev_finish finish) :: tail) rest
       | _ -> loop ((start, finish) :: merged) rest)
  in
  loop [] sorted

let parent_op = function
  | Entity entity -> List.exists (fun (attr, _) -> attr = "block/parent") entity.attrs
  | Add (_, "block/parent", _)
  | Retract (_, "block/parent", _)
  | CompareAndSet (_, "block/parent", _, _) -> true
  | _ -> false

let delete_reparent_range tx_ops =
  let first_retract =
    let rec find index = function
      | [] -> None
      | RetractEntity _ :: _ -> Some index
      | _ :: rest -> find (index + 1) rest
    in
    find 0 tx_ops
  in
  let last_parent =
    let rec find index latest = function
      | [] -> latest
      | op :: rest -> find (index + 1) (if parent_op op then Some index else latest) rest
    in
    find 0 None tx_ops
  in
  match first_retract, last_parent with
  | Some retract_index, Some parent_index when retract_index < parent_index -> Some (retract_index, parent_index)
  | _ -> None

let group_range_by_start db tx_ops outliner_op =
  let replaced = replaced_value_attrs db tx_ops in
  let ranges =
    tx_ops
    |> List.mapi (fun index op -> index, op)
    |> List.fold_left
         (fun ranges (index, op) ->
            List.fold_left
              (fun ranges key -> update_range key index ranges)
              ranges
              (tx_item_group_keys db replaced op))
         []
    |> List.map snd
  in
  let delete_op = outliner_op = Some "delete-blocks" || outliner_op = Some "delete-page" in
  let ranges =
    match delete_op, delete_reparent_range tx_ops with
    | true, Some range -> range :: ranges
    | _ -> ranges
  in
  let merged = merge_ranges ranges in
  List.fold_left (fun acc (start, finish) -> (start, finish) :: acc) [] merged

let rec sublist start finish items =
  match items with
  | [] -> []
  | item :: rest ->
    if start > 0 then sublist (start - 1) (finish - 1) rest
    else if finish < 0 then []
    else item :: sublist 0 (finish - 1) rest

let chunks db outliner_op tx_ops =
  if List.length tx_ops < max_items then [ tx_ops ]
  else begin
    let items = Array.of_list tx_ops in
    let range_by_start = group_range_by_start db tx_ops outliner_op in
    let range_at index = try Some (List.assoc index range_by_start) with Not_found -> None in
    let flush chunks chunk =
      if chunk = [] then chunks else List.rev chunk :: chunks
    in
    let rec loop index chunk chunks =
      if index >= Array.length items then List.rev (flush chunks chunk)
      else
        let next_index, group =
          match range_at index with
          | Some finish ->
            let length = finish - index + 1 in
            finish + 1, List.init length (fun offset -> items.(index + offset))
          | None -> index + 1, [ items.(index) ]
        in
        let next_count = List.length chunk + List.length group in
        if chunk <> [] && next_count > max_items then loop index [] (flush chunks chunk)
        else loop next_index (List.rev_append group chunk) chunks
    in
    loop 0 [] []
  end
