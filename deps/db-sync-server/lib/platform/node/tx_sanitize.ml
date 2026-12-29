open Datascript

let migration_deleted_attrs =
  [ "block/path-refs"
  ; "block/scheduled"
  ; "block/deadline"
  ; "block/marker"
  ; "block/priority"
  ; "block/properties-text-values"
  ; "block/invalid-properties"
  ; "block/pre-block?"
  ; "logseq.property.embedding/hnsw-label"
  ; "logseq.property.embedding/hnsw-label-updated-at"
  ]

let encrypted_attrs = [ "block/title"; "block/name" ]

let bookkeeping_attrs = [ "block/created-at"; "block/updated-at"; "block/order" ]

let ignored_kv_entities =
  [ "logseq.kv/graph-uuid"
  ; "logseq.kv/local-graph-uuid"
  ; "logseq.kv/graph-local-tx"
  ; "logseq.kv/remote-schema-version"
  ; "logseq.kv/latest-code-lang"
  ; "logseq.kv/graph-backup-folder"
  ; "logseq.kv/graph-last-gc-at"
  ]

let datoms db index ?e ?a ?v () = List.of_seq (Datascript.datoms db index ?e ?a ?v ())

let entity_exists db eid =
  match datoms db Eavt ~e:eid () with
  | [] -> false
  | _ -> true

let entity_ref_eid db = function
  | Entity_id eid when eid > 0 && entity_exists db eid -> Some eid
  | Entity_id _ -> None
  | Lookup_ref (attr, value) -> Datascript.entid db attr value
  | Ident ident -> Datascript.entid db "db/ident" (Keyword ident)
  | Temp_id _ | CurrentTx -> None

let entity_ident db eid =
  match datoms db Eavt ~e:eid ~a:"db/ident" () with
  | datom :: _ ->
    (match datom.v with Keyword ident -> Some ident | _ -> None)
  | [] -> None

let ignored_entity_ref db entity_ref =
  match entity_ref with
  | Ident ident when List.mem ident ignored_kv_entities -> true
  | _ ->
    (match entity_ref_eid db entity_ref with
     | Some eid ->
       (match entity_ident db eid with
        | Some ident -> List.mem ident ignored_kv_entities
        | None -> false)
     | None -> false)

let entity_op_attr = function
  | Add (_, attr, _) | Retract (_, attr, _) | RetractAttr (_, attr) -> Some attr
  | CompareAndSet (_, attr, _, _) -> Some attr
  | Raw_datom datom -> Some datom.a
  | _ -> None

let strip_migration_deleted_attrs tx_ops =
  List.filter (fun op -> match entity_op_attr op with Some attr -> not (List.mem attr migration_deleted_attrs) | None -> true) tx_ops

let positive_missing_entity db = function
  | Entity_id eid when eid > 0 -> not (entity_exists db eid)
  | _ -> false

let entity_only_bookkeeping (entity : tx_entity) =
  List.for_all (fun (attr, _) -> List.mem attr bookkeeping_attrs) entity.attrs

let strip_stamps_on_missing_entities db tx_ops =
  List.filter
    (function
      | Add (entity_ref, attr, _) when List.mem attr bookkeeping_attrs ->
        not (positive_missing_entity db entity_ref)
      | Entity entity when entity_only_bookkeeping entity ->
        (match entity.db_id with
         | Some entity_ref -> not (positive_missing_entity db entity_ref)
         | None -> true)
      | _ -> true)
    tx_ops

let entity_db_ident_attr (entity : tx_entity) =
  match List.assoc_opt "db/ident" entity.attrs with
  | Some (One_value (Keyword ident)) -> Some ident
  | _ -> None

let strip_ignored_kv_entity_ops db tx_ops =
  let explicitly_ignored_refs =
    tx_ops
    |> List.filter_map (function
         | Entity entity when Option.value ~default:false (Option.map (fun ident -> List.mem ident ignored_kv_entities) (entity_db_ident_attr entity)) ->
           entity.db_id
         | Add (entity_ref, "db/ident", Keyword ident) when List.mem ident ignored_kv_entities -> Some entity_ref
         | Retract (entity_ref, "db/ident", Some (Keyword ident)) when List.mem ident ignored_kv_entities -> Some entity_ref
         | _ -> None)
  in
  let ignored entity_ref =
    List.exists (Tx_normalize.entity_ref_matches entity_ref) explicitly_ignored_refs
    || ignored_entity_ref db entity_ref
  in
  List.filter
    (function
      | Entity entity ->
        (match entity.db_id with Some entity_ref -> not (ignored entity_ref) | None -> true)
      | RetractEntity entity_ref -> not (ignored entity_ref)
      | Add (entity_ref, _, _) | Retract (entity_ref, _, _) | RetractAttr (entity_ref, _) ->
        not (ignored entity_ref)
      | CompareAndSet (entity_ref, _, _, _) -> not (ignored entity_ref)
      | _ -> true)
    tx_ops

let operation_key entity_ref attr value = entity_ref, attr, value

let drop_conflicted_encrypted_retracts tx_ops =
  let conflicted =
    tx_ops
    |> List.concat_map (function
         | Add (entity_ref, attr, value) when List.mem attr encrypted_attrs ->
           [ operation_key entity_ref attr value ]
         | _ -> [])
    |> List.filter (fun key ->
         tx_ops
         |> List.exists (function
              | Retract (entity_ref, attr, Some value) when List.mem attr encrypted_attrs ->
                key = operation_key entity_ref attr value
              | _ -> false))
  in
  if conflicted = [] then tx_ops
  else
    List.filter
      (function
        | Retract (entity_ref, attr, Some value) when List.mem attr encrypted_attrs ->
          not (List.mem (operation_key entity_ref attr value) conflicted)
        | _ -> true)
      tx_ops

let retract_entity_op = function
  | RetractEntity entity_ref -> Some entity_ref
  | _ -> None

let drop_missing_retract_ops db tx_ops =
  List.filter
    (fun op ->
       match retract_entity_op op with
       | Some entity_ref -> Option.is_some (entity_ref_eid db entity_ref)
       | None -> true)
    tx_ops

let drop_ops_targeting_retracted_entities db tx_ops =
  let retract_eids = List.filter_map retract_entity_op tx_ops |> List.filter_map (entity_ref_eid db) in
  if retract_eids = [] then tx_ops
  else
    List.filter
      (function
        | Add (entity_ref, _, _) | Retract (entity_ref, _, _) | RetractAttr (entity_ref, _)
        | CompareAndSet (entity_ref, _, _, _) ->
          (match entity_ref_eid db entity_ref with
           | Some eid -> not (List.mem eid retract_eids)
           | None -> true)
        | _ -> true)
      tx_ops


let unique_ints values =
  List.fold_left (fun acc value -> if List.mem value acc then acc else value :: acc) [] values

let datom_value db eid attr =
  match datoms db Eavt ~e:eid ~a:attr () with
  | datom :: _ -> Some datom.v
  | [] -> None

let datom_ref db eid attr =
  match datom_value db eid attr with
  | Some (Ref target) -> Some target
  | _ -> None

let entity_uuid db eid =
  match datom_value db eid "block/uuid" with
  | Some (Uuid uuid) -> Some uuid
  | _ -> None

let ident_of_entity db eid = entity_ident db eid

let ident_eid db ident = Datascript.entid db "db/ident" (Keyword ident)

let entity_has_tag_ident db eid tag_ident =
  match ident_eid db tag_ident with
  | None -> false
  | Some tag_eid ->
    datoms db Eavt ~e:eid ~a:"block/tags" ()
    |> List.exists (fun datom -> datom.v = Ref tag_eid)

let page_entity db eid =
  entity_has_tag_ident db eid "logseq.class/Page"
  || entity_has_tag_ident db eid "logseq.class/Journal"
  || entity_has_tag_ident db eid "logseq.class/Tag"
  || entity_has_tag_ident db eid "logseq.class/Property"

let page_anchor db eid =
  entity_exists db eid
  && (page_entity db eid
      || Option.is_some (datom_value db eid "block/name")
      || Option.is_some (ident_of_entity db eid))

let child_eids db parent =
  datoms db Avet ~a:"block/parent" ~v:(Ref parent) ()
  |> List.map (fun datom -> datom.e)

let descendant_eids db root =
  let rec loop seen result = function
    | [] -> List.rev result
    | eid :: rest ->
      if List.mem eid seen then loop seen result rest
      else loop (eid :: seen) (eid :: result) (child_eids db eid @ rest)
  in
  loop [] [] (child_eids db root)

let retracted_eids db tx_ops =
  tx_ops
  |> List.filter_map (function
       | RetractEntity entity_ref -> entity_ref_eid db entity_ref
       | _ -> None)
  |> unique_ints

let touched_entity_eid db = function
  | Entity entity ->
    (match entity.db_id with
     | Some entity_ref -> entity_ref_eid db entity_ref
     | None ->
       (match List.assoc_opt "block/uuid" entity.attrs with
        | Some (One_value (Uuid uuid)) -> Datascript.entid db "block/uuid" (Uuid uuid)
        | _ -> None))
  | Add (entity_ref, _, _) | Retract (entity_ref, _, _) | RetractAttr (entity_ref, _)
  | CompareAndSet (entity_ref, _, _, _) -> entity_ref_eid db entity_ref
  | RetractEntity entity_ref -> entity_ref_eid db entity_ref
  | Raw_datom datom -> Some datom.e
  | InstallTxFn _ | CallIdent _ | Call _ -> None

let parent_op = function
  | Entity entity -> List.mem_assoc "block/parent" entity.attrs
  | Add (_, "block/parent", _) | Retract (_, "block/parent", _)
  | CompareAndSet (_, "block/parent", _, _) -> true
  | Raw_datom datom -> datom.a = "block/parent"
  | _ -> false

let rec attached_to_page db depth eid =
  if depth > 512 || not (entity_exists db eid) then false
  else if page_anchor db eid then true
  else
    match datom_ref db eid "block/parent" with
    | Some parent when parent <> eid -> attached_to_page db (depth + 1) parent
    | _ -> false

let detached_ids db tx_ops candidate_ids =
  if candidate_ids = [] then []
  else if not (List.exists parent_op tx_ops) then candidate_ids
  else begin
    let report = Datascript.with_tx db tx_ops in
    List.filter (fun eid -> not (attached_to_page report.db_after 0 eid)) candidate_ids
  end

let append_missing_descendant_retracts db retract_touched_descendants tx_ops =
  let roots = retracted_eids db tx_ops in
  if roots = [] then tx_ops
  else begin
    let descendants =
      roots
      |> List.concat_map (fun eid ->
           match datom_value db eid "block/uuid" with
           | Some (Uuid _) -> descendant_eids db eid
           | _ -> [])
      |> unique_ints
    in
    let preserved =
      if retract_touched_descendants then roots
      else unique_ints (roots @ List.filter_map (touched_entity_eid db) tx_ops)
    in
    let missing =
      descendants
      |> List.filter (fun eid -> not (List.mem eid preserved))
      |> detached_ids db tx_ops
      |> List.sort compare
    in
    tx_ops @ List.map (fun eid -> RetractEntity (Entity_id eid)) missing
  end

let hierarchy_op = function
  | RetractEntity _ -> true
  | Entity entity -> List.mem_assoc "block/parent" entity.attrs || List.mem_assoc "block/page" entity.attrs
  | Add (_, attr, _) | Retract (_, attr, _) | RetractAttr (_, attr)
  | CompareAndSet (_, attr, _, _) -> attr = "block/parent" || attr = "block/page"
  | Raw_datom datom -> datom.a = "block/parent" || datom.a = "block/page"
  | _ -> false

let entity_ref_for db eid =
  match entity_uuid db eid with
  | Some uuid -> Lookup_ref ("block/uuid", Uuid uuid)
  | None -> Entity_id eid

let descendants_including_roots db roots =
  let rec loop seen result = function
    | [] -> List.rev result
    | eid :: rest ->
      if List.mem eid seen || not (entity_exists db eid) || page_anchor db eid then loop seen result rest
      else loop (eid :: seen) (eid :: result) (child_eids db eid @ rest)
  in
  loop [] [] roots |> unique_ints

let derive_page db affected visiting eid =
  let memo = Hashtbl.create 64 in
  let rec derive visiting eid =
    match Hashtbl.find_opt memo eid with
    | Some page -> page
    | None ->
      if List.mem eid visiting then None
      else begin
        let result =
          match datom_ref db eid "block/parent" with
          | None -> None
          | Some parent ->
            if page_anchor db parent then Some parent
            else if List.mem parent affected then derive (eid :: visiting) parent
            else
              (match datom_ref db parent "block/page" with
               | Some page -> Some page
               | None -> Some parent)
        in
        Hashtbl.replace memo eid result;
        result
      end
  in
  ignore visiting;
  derive [] eid

let derive_block_page_fixups db_after datoms =
  let roots =
    datoms
    |> List.filter_map (fun datom ->
         if datom.a = "block/parent" || datom.a = "block/page" then Some datom.e else None)
    |> unique_ints
  in
  if roots = [] then []
  else begin
    let affected = descendants_including_roots db_after roots in
    affected
    |> List.sort compare
    |> List.filter_map (fun eid ->
         match derive_page db_after affected [] eid with
         | None -> None
         | Some page ->
           if datom_ref db_after eid "block/page" = Some page then None
           else Some (Add (entity_ref_for db_after eid, "block/page", Ref_to (entity_ref_for db_after page))))
  end

let append_page_fixups db tx_ops =
  if not (List.exists hierarchy_op tx_ops) then tx_ops
  else begin
    let report = Datascript.with_tx db tx_ops in
    tx_ops @ derive_block_page_fixups report.db_after report.tx_data
  end

let delete_outliner_op = function
  | Some "delete-blocks" | Some "delete-page" -> true
  | _ -> false

let sanitize db tx_ops ~outliner_op =
  let tx_ops = strip_migration_deleted_attrs tx_ops in
  let tx_ops = strip_stamps_on_missing_entities db tx_ops in
  let tx_ops = strip_ignored_kv_entity_ops db tx_ops in
  let tx_ops =
    if outliner_op = Some "fix" || delete_outliner_op outliner_op
    then drop_missing_retract_ops db tx_ops
    else tx_ops
  in
  let tx_ops =
    if delete_outliner_op outliner_op then drop_ops_targeting_retracted_entities db tx_ops else tx_ops
  in
  let tx_ops = drop_conflicted_encrypted_retracts tx_ops in
  let tx_ops = append_missing_descendant_retracts db (delete_outliner_op outliner_op) tx_ops in
  append_page_fixups db tx_ops
