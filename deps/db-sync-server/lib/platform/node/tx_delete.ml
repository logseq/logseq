open Datascript

let datoms db index ?e ?a ?v () = List.of_seq (Datascript.datoms db index ?e ?a ?v ())

let first_value db eid attr =
  match datoms db Eavt ~e:eid ~a:attr () with
  | datom :: _ -> Some datom.v
  | [] -> None

let has_attr db eid attr = Option.is_some (first_value db eid attr)

let entity_exists db eid =
  match datoms db Eavt ~e:eid () with
  | [] -> false
  | _ -> true

let unique values = List.fold_left (fun acc value -> if List.mem value acc then acc else value :: acc) [] values |> List.rev

let entid db = function
  | Entity_id eid when entity_exists db eid -> Some eid
  | entity_ref -> Datascript.entid_ref db entity_ref

let retracted_entities db tx_ops =
  tx_ops
  |> List.filter_map (function
       | RetractEntity entity -> entid db entity
       | _ -> None)
  |> unique

let page_entity db eid =
  has_attr db eid "block/name"
  || match first_value db eid "db/ident" with Some (Keyword _) -> true | _ -> false

let block_entity db eid =
  has_attr db eid "block/uuid" && has_attr db eid "block/page" && not (page_entity db eid)

let reverse_ref_eids db attr target =
  try
    datoms db Avet ~a:attr ~v:(Ref target) ()
    |> List.map (fun datom -> datom.e)
    |> unique
  with _ ->
    datoms db Eavt ~a:attr ~v:(Ref target) ()
    |> List.map (fun datom -> datom.e)
    |> unique

let child_block_eids db parent =
  reverse_ref_eids db "block/parent" parent
  |> List.filter (block_entity db)

let block_subtree_eids db root =
  let rec loop pending seen result =
    match pending with
    | [] -> List.rev result
    | eid :: rest when List.mem eid seen -> loop rest seen result
    | eid :: rest -> loop (rest @ child_block_eids db eid) (eid :: seen) (eid :: result)
  in
  loop [ root ] [] []

let parent_op = function
  | Entity entity -> List.exists (fun (attr, _) -> attr = "block/parent") entity.attrs
  | Add (_, "block/parent", _)
  | Retract (_, "block/parent", _)
  | CompareAndSet (_, "block/parent", _, _) -> true
  | _ -> false

let page_anchor db eid =
  entity_exists db eid
  && (page_entity db eid || Option.is_some (first_value db eid "block/name"))

let rec attached_to_page db depth eid =
  if depth > 512 || not (entity_exists db eid) then false
  else if page_anchor db eid then true
  else
    match first_value db eid "block/parent" with
    | Some (Ref parent) when parent <> eid -> attached_to_page db (depth + 1) parent
    | _ -> false

let detached_ids db tx_ops candidate_ids =
  if candidate_ids <> [] && List.exists parent_op tx_ops then begin
    let report = Datascript.with_tx db tx_ops in
    List.filter (fun eid -> not (attached_to_page report.db_after 0 eid)) candidate_ids
  end else candidate_ids

let expand_delete_blocks db tx_ops outliner_op =
  if outliner_op <> Some "delete-blocks" then tx_ops
  else begin
    let subtree_ids =
      retracted_entities db tx_ops
      |> List.filter (block_entity db)
      |> List.concat_map (block_subtree_eids db)
      |> unique
    in
    let missing = detached_ids db tx_ops subtree_ids in
    tx_ops @ List.map (fun eid -> RetractEntity (Entity_id eid)) missing |> unique
  end

let property_history_ref_attrs =
  [ "logseq.property.history/block"
  ; "logseq.property.history/property"
  ; "logseq.property.history/ref-value"
  ]

let property_history_entity db eid =
  List.exists (has_attr db eid) property_history_ref_attrs
  || has_attr db eid "logseq.property.history/scalar-value"

let property_history_ref_retracted_entities db tx_ops =
  tx_ops
  |> List.filter_map (function
       | Retract (entity, attr, _) when List.mem attr property_history_ref_attrs ->
         (match entid db entity with
          | Some eid when property_history_entity db eid -> Some eid
          | _ -> None)
       | _ -> None)
  |> unique

let string_contains text needle =
  let text_length = String.length text and needle_length = String.length needle in
  let rec loop index =
    if needle_length = 0 then true
    else if index + needle_length > text_length then false
    else if String.sub text index needle_length = needle then true
    else loop (index + 1)
  in
  loop 0

let rec replace_all text needle replacement =
  if needle = "" then text
  else
    let text_length = String.length text and needle_length = String.length needle in
    let rec find index =
      if index + needle_length > text_length then None
      else if String.sub text index needle_length = needle then Some index
      else find (index + 1)
    in
    match find 0 with
    | None -> text
    | Some index ->
      replace_all
        (String.sub text 0 index ^ replacement ^ String.sub text (index + needle_length) (text_length - index - needle_length))
        needle replacement

let lowercase_ascii = String.lowercase_ascii

let replace_case_insensitive text needle replacement =
  let lower_text = lowercase_ascii text and lower_needle = lowercase_ascii needle in
  let needle_length = String.length needle in
  let rec loop start acc =
    let text_length = String.length text in
    let rec find index =
      if index + needle_length > text_length then None
      else if String.sub lower_text index needle_length = lower_needle then Some index
      else find (index + 1)
    in
    match find start with
    | None -> acc ^ String.sub text start (text_length - start)
    | Some index ->
      loop (index + needle_length)
        (acc ^ String.sub text start (index - start) ^ replacement)
  in
  loop 0 ""

let replace_ref_with_deleted_block_title db block_eid raw_title =
  let block_title =
    match first_value db block_eid "block/title" with
    | Some (String title) -> title
    | _ -> ""
  in
  let uuid =
    match first_value db block_eid "block/uuid" with
    | Some (Uuid uuid) -> uuid
    | _ -> ""
  in
  if uuid = "" then raw_title
  else
    raw_title
    |> fun text -> replace_case_insensitive text ("{{embed ((" ^ uuid ^ "))}}" ) block_title
    |> fun text -> replace_case_insensitive text ("{{embed ((" ^ uuid ^ ")) }}" ) block_title
    |> fun text -> replace_all text ("((" ^ uuid ^ "))") block_title
    |> fun text -> replace_all text ("[[" ^ uuid ^ "]]") block_title

let build_retracted_tx db retracted_blocks extra_retract_ids skip_ref_title_rewrite =
  let refs =
    retracted_blocks
    |> List.concat_map (reverse_ref_eids db "block/refs")
    |> unique
  in
  let retract_ids = unique (retracted_blocks @ extra_retract_ids) in
  refs
  |> List.concat_map (fun ref_eid ->
       let retracts = List.map (fun block -> Retract (Entity_id ref_eid, "block/refs", Some (Ref block))) retracted_blocks in
       let title_update =
         if skip_ref_title_rewrite || List.mem ref_eid retract_ids then []
         else
           match first_value db ref_eid "block/title" with
           | Some (String raw_title) ->
             let replaced =
               List.fold_left
                 (fun title block -> replace_ref_with_deleted_block_title db block title)
                 raw_title retracted_blocks
             in
             if replaced = raw_title then [] else [ Add (Entity_id ref_eid, "block/title", String replaced) ]
           | _ -> []
       in
       retracts @ title_update)

let entity_ref_value_eids db value =
  let rec value_eids acc = function
    | Ref eid -> eid :: acc
    | Ref_to entity -> (match entid db entity with Some eid -> eid :: acc | None -> acc)
    | List values | Vector values | Set values -> List.fold_left value_eids acc values
    | Map entries -> List.fold_left (fun acc (_, value) -> value_eids acc value) acc entries
    | Tuple values -> List.fold_left (fun acc -> function Some value -> value_eids acc value | None -> acc) acc values
    | _ -> acc
  in
  value_eids [] value

let rec tx_value_ref_eids db (tx_value : tx_value) =
  match tx_value with
  | One_value value -> entity_ref_value_eids db value
  | Many_values values -> List.concat_map (entity_ref_value_eids db) values
  | One_entity tx_entity ->
    List.concat_map (fun (_, value) -> tx_value_ref_eids db value) tx_entity.attrs
  | Many_entities tx_entities ->
    List.concat_map
      (fun (tx_entity : tx_entity) -> List.concat_map (fun (_, value) -> tx_value_ref_eids db value) tx_entity.attrs)
      tx_entities

let entity_refs_retracted db (attrs : (attr * tx_value) list) retracted_ids =
  attrs
  |> List.exists (fun (attr, value) ->
       List.mem attr property_history_ref_attrs
       && List.exists (fun eid -> List.mem eid retracted_ids) (tx_value_ref_eids db value))

let tx_entity_property_history (entity : tx_entity) =
  List.exists
    (fun (attr, _) -> List.mem attr property_history_ref_attrs || attr = "logseq.property.history/scalar-value")
    entity.attrs

let entity_uuid_attr (entity : tx_entity) =
  let rec loop = function
    | [] -> None
    | ("block/uuid", One_value (Uuid uuid)) :: _ -> Some uuid
    | _ :: rest -> loop rest
  in
  loop entity.attrs

let new_property_history_retract_tx db tx_ops retracted_ids =
  let map_retracts =
    tx_ops
    |> List.filter_map (function
         | Entity entity ->
           (match entity_uuid_attr entity with
            | Some uuid when tx_entity_property_history entity && entity_refs_retracted db entity.attrs retracted_ids ->
              Some (RetractEntity (Lookup_ref ("block/uuid", Uuid uuid)))
            | _ -> None)
         | _ -> None)
  in
  let retracted_history_ref_ids =
    tx_ops
    |> List.filter_map (function
         | Retract (Entity_id eid, attr, _) when List.mem attr property_history_ref_attrs -> Some eid
         | _ -> None)
  in
  let vector_retracts =
    tx_ops
    |> List.filter_map (function
         | Add (Entity_id eid, "block/uuid", Uuid _) ->
           let attrs =
             tx_ops
             |> List.filter_map (function
                  | Add (Entity_id other, attr, value) when other = eid -> Some (attr, One_value value)
                  | _ -> None)
           in
           let pseudo_entity : tx_entity = { db_id = Some (Entity_id eid); attrs } in
           if tx_entity_property_history pseudo_entity
              && (List.mem eid retracted_history_ref_ids || entity_refs_retracted db attrs retracted_ids)
           then Some (RetractEntity (Entity_id eid))
           else None
         | _ -> None)
  in
  unique (map_retracts @ vector_retracts)

let direct_cleanup_tx db entities skip_ref_title_rewrite =
  let retracted_blocks = List.filter (block_entity db) entities in
  let history_self = List.filter (property_history_entity db) entities in
  let reaction_entities = entities |> List.concat_map (reverse_ref_eids db "logseq.property.reaction/target") |> unique in
  let view_entities = entities |> List.concat_map (reverse_ref_eids db "logseq.property/view-for") |> unique in
  let history_entities =
    entities
    |> List.concat_map (fun eid ->
         reverse_ref_eids db "logseq.property.history/block" eid
         @ reverse_ref_eids db "logseq.property.history/property" eid
         @ reverse_ref_eids db "logseq.property.history/ref-value" eid)
    |> unique
  in
  let cleanup_retract_ids = unique (history_self @ reaction_entities @ view_entities @ history_entities) in
  let retracted_tx = build_retracted_tx db retracted_blocks cleanup_retract_ids skip_ref_title_rewrite in
  retracted_tx
  @ List.map (fun eid -> RetractEntity (Entity_id eid)) view_entities
  @ List.map (fun eid -> RetractEntity (Entity_id eid)) history_self
  @ List.map (fun eid -> RetractEntity (Entity_id eid)) history_entities
  @ List.map (fun eid -> RetractEntity (Entity_id eid)) reaction_entities

let update_refs_history db tx_ops skip_ref_title_rewrite =
  let initial_entities = unique (retracted_entities db tx_ops @ property_history_ref_retracted_entities db tx_ops) in
  let initial_cleanup = new_property_history_retract_tx db tx_ops initial_entities in
  let rec loop pending seen cleanup =
    let entities = List.filter (fun eid -> not (List.mem eid seen)) pending in
    match entities with
    | [] -> unique cleanup
    | _ ->
      let next_tx = direct_cleanup_tx db entities skip_ref_title_rewrite in
      loop (retracted_entities db next_tx) (seen @ entities) (cleanup @ next_tx)
  in
  loop initial_entities [] initial_cleanup
