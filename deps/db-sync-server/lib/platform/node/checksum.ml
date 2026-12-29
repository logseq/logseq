open Datascript

let fnv_offset = Int32.of_string "0x811c9dc5"
let djb_offset = Int32.of_int 5381
let field_separator = 31

let fnv_step h code = Int32.mul (Int32.logxor h (Int32.of_int code)) (Int32.of_int 16777619)
let djb_step h code = Int32.add (Int32.mul h (Int32.of_int 33)) (Int32.of_int code)
let hash_code (fnv, djb) code = (fnv_step fnv code, djb_step djb code)

let utf16_code_units text =
  let length = String.length text in
  let decode index =
    if index >= length then invalid_arg "utf16 decode index out of range"
    else
      let byte = Char.code text.[index] in
      if byte < 0x80 then (byte, index + 1)
      else if byte land 0xe0 = 0xc0 && index + 1 < length then
        (((byte land 0x1f) lsl 6) lor (Char.code text.[index + 1] land 0x3f), index + 2)
      else if byte land 0xf0 = 0xe0 && index + 2 < length then
        (((byte land 0x0f) lsl 12)
         lor ((Char.code text.[index + 1] land 0x3f) lsl 6)
         lor (Char.code text.[index + 2] land 0x3f), index + 3)
      else if byte land 0xf8 = 0xf0 && index + 3 < length then
        (((byte land 0x07) lsl 18)
         lor ((Char.code text.[index + 1] land 0x3f) lsl 12)
         lor ((Char.code text.[index + 2] land 0x3f) lsl 6)
         lor (Char.code text.[index + 3] land 0x3f), index + 4)
      else (0xfffd, index + 1)
  in
  let rec loop index units =
    if index >= length then List.rev units
    else
      let code_point, next = decode index in
      if code_point <= 0xffff then loop next (code_point :: units)
      else
        let adjusted = code_point - 0x10000 in
        let high = 0xd800 + (adjusted lsr 10) in
        let low = 0xdc00 + (adjusted land 0x3ff) in
        loop next (low :: high :: units)
  in
  loop 0 []

let digest_string (fnv, djb) value =
  List.fold_left hash_code (fnv, djb) (utf16_code_units value)

let unsigned_hex n =
  Printf.sprintf "%08Lx" (Int64.logand (Int64.of_int32 n) 0xffffffffL)

let parse_hex32 text =
  if String.length text <> 8 then None
  else try Some (Int32.of_string ("0x" ^ text)) with _ -> None

let state_of_checksum checksum =
  match checksum with
  | Some value when String.length value = 16 ->
    (match parse_hex32 (String.sub value 0 8), parse_hex32 (String.sub value 8 8) with
     | Some fnv, Some djb -> (fnv, djb)
     | _ -> Int32.zero, Int32.zero)
  | _ -> Int32.zero, Int32.zero

let valid_checksum = function
  | None -> false
  | Some value ->
    String.length value = 16
    && String.for_all (fun c -> (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) value

let checksum_of_state (fnv, djb) = unsigned_hex fnv ^ unsigned_hex djb

let relevant_attrs e2ee =
  let base = [ "block/uuid"; "block/parent"; "block/page"; "block/order" ] in
  if e2ee then base else base @ [ "block/title"; "block/name" ]

let list_of_seq sequence = List.of_seq sequence
let datoms db index ?e ?a ?v () = list_of_seq (Datascript.datoms db index ?e ?a ?v ())

let first_datom db index ?e ?a ?v () =
  match datoms db index ?e ?a ?v () with
  | datom :: _ -> Some datom
  | [] -> None

let truthy = function
  | Nil | Bool false -> false
  | _ -> true

let value_uuid = function
  | Uuid value -> Some value
  | _ -> None

let get_block_uuid db eid =
  match first_datom db Eavt ~e:eid ~a:"block/uuid" () with
  | Some datom -> value_uuid datom.v
  | None -> None

let normalize_checksum_value db attr value =
  match attr, value with
  | ("block/parent" | "block/page"), Ref target ->
    (match get_block_uuid db target with
     | Some uuid -> Uuid uuid
     | None -> Nil)
  | _ -> value

let ident_eid db ident = Datascript.entid db "db/ident" (Keyword ident)

let page_tag_eids db =
  List.filter_map
    (ident_eid db)
    [ "logseq.class/Page"; "logseq.class/Journal"; "logseq.class/Tag"; "logseq.class/Property" ]

let has_datom db eid attr =
  match first_datom db Eavt ~e:eid ~a:attr () with
  | Some _ -> true
  | None -> false

let checksum_eligible_entity ?tag_eids db eid =
  let tag_eids = match tag_eids with Some ids -> ids | None -> page_tag_eids db in
  let has_uuid =
    match first_datom db Eavt ~e:eid ~a:"block/uuid" () with
    | Some datom -> Option.is_some (value_uuid datom.v)
    | None -> false
  in
  let built_in =
    match first_datom db Eavt ~e:eid ~a:"logseq.property/built-in?" () with
    | Some datom -> truthy datom.v
    | None -> false
  in
  let tag_member =
    datoms db Eavt ~e:eid ~a:"block/tags" ()
    |> List.exists (fun datom -> match datom.v with Ref tag -> List.mem tag tag_eids | _ -> false)
  in
  has_uuid && not built_in && (tag_member || has_datom db eid "block/page" || has_datom db eid "block/name")

type tuple = string * string * value

let tuple_equal (uuid1, attr1, value1) (uuid2, attr2, value2) =
  uuid1 = uuid2 && attr1 = attr2 && value1 = value2

let mem_tuple tuple tuples = List.exists (tuple_equal tuple) tuples

let add_tuple tuple tuples = if mem_tuple tuple tuples then tuples else tuple :: tuples

let entity_checksum_tuples db eid e2ee =
  match get_block_uuid db eid with
  | None -> []
  | Some entity_uuid ->
    let attrs = relevant_attrs e2ee in
    datoms db Eavt ~e:eid ()
    |> List.filter_map (fun datom ->
         if List.mem datom.a attrs then
           Some (entity_uuid, datom.a, normalize_checksum_value db datom.a datom.v)
         else None)
    |> List.fold_left (fun acc tuple -> add_tuple tuple acc) []

let rec string_of_checksum_value = function
  | Nil -> ""
  | Int64 value -> Int64.to_string value
  | Float value ->
    if Float.is_integer value then Printf.sprintf "%.0f" value else string_of_float value
  | String value -> value
  | Symbol value -> value
  | Bool true -> "true"
  | Bool false -> "false"
  | Keyword value -> ":" ^ value
  | Uuid value -> value
  | Instant value -> Int64.to_string value
  | Regex value -> value
  | Ref value -> string_of_int value
  | List values | Vector values | Set values ->
    "[" ^ String.concat " " (List.map string_of_checksum_value values) ^ "]"
  | Map entries ->
    "{" ^ String.concat " " (List.map (fun (key, value) -> string_of_checksum_value key ^ " " ^ string_of_checksum_value value) entries) ^ "}"
  | Tuple values ->
    "[" ^ String.concat " " (List.map (function Some value -> string_of_checksum_value value | None -> "") values) ^ "]"
  | TxRef -> "db/current-tx"
  | Ref_to _ -> ""

let tuple_digest (entity_uuid, attr, value) =
  (fnv_offset, djb_offset)
  |> fun state -> digest_string state entity_uuid
  |> fun state -> hash_code state field_separator
  |> fun state -> digest_string state (":" ^ attr)
  |> fun state -> hash_code state field_separator
  |> fun state -> digest_string state (string_of_checksum_value value)

let subtract_digest (sum_fnv, sum_djb) (fnv, djb) = Int32.sub sum_fnv fnv, Int32.sub sum_djb djb
let add_digest (sum_fnv, sum_djb) (fnv, djb) = Int32.add sum_fnv fnv, Int32.add sum_djb djb

let checksum_eligible db ?tag_eids eid = checksum_eligible_entity ?tag_eids db eid

let db_checksum_tuples db e2ee =
  let tag_eids = page_tag_eids db in
  datoms db Avet ~a:"block/uuid" ()
  |> List.concat_map (fun datom ->
       if checksum_eligible db ~tag_eids datom.e then entity_checksum_tuples db datom.e e2ee else [])

let graph_rtc_e2ee db =
  match ident_eid db "logseq.kv/graph-rtc-e2ee?" with
  | None -> false
  | Some eid ->
    (match first_datom db Eavt ~e:eid ~a:"kv/value" () with
     | Some datom -> truthy datom.v
     | None -> false)

let unique_ints values =
  List.fold_left (fun acc value -> if List.mem value acc then acc else value :: acc) [] values

let valid_uuid_string value =
  String.length value = 36
  && String.for_all
       (fun c ->
          (c >= '0' && c <= '9')
          || (c >= 'a' && c <= 'f')
          || (c >= 'A' && c <= 'F')
          || c = '-')
       value

let add_unique values value = if List.mem value values then values else value :: values

let entid_opt db attr value = try Datascript.entid db attr value with _ -> None

let entids_of_entity_ref db_before db_after entity =
  let direct = match entity with Entity_id eid -> [ eid ] | _ -> [] in
  let lookup =
    match entity with
    | Lookup_ref (attr, value) ->
      List.filter_map (fun db -> entid_opt db attr value) [ db_before; db_after ]
    | Ident ident ->
      List.filter_map (fun db -> entid_opt db "db/ident" (Keyword ident)) [ db_before; db_after ]
    | Temp_id value when valid_uuid_string value ->
      List.filter_map (fun db -> entid_opt db "block/uuid" (Uuid value)) [ db_before; db_after ]
    | Temp_id value when String.length value > 1 && value.[0] = ':' ->
      let ident = String.sub value 1 (String.length value - 1) in
      List.filter_map (fun db -> entid_opt db "db/ident" (Keyword ident)) [ db_before; db_after ]
    | _ -> []
  in
  List.fold_left add_unique direct lookup

let entids_of_uuid_value db_before db_after = function
  | Uuid uuid -> List.filter_map (fun db -> entid_opt db "block/uuid" (Uuid uuid)) [ db_before; db_after ]
  | String uuid when valid_uuid_string uuid ->
    List.filter_map (fun db -> entid_opt db "block/uuid" (Uuid uuid)) [ db_before; db_after ]
  | _ -> []

let tx_item_attr = function
  | Tx_normalize.Datom_item { attr; _ } -> Some attr
  | Tx_normalize.Retract_entity_item _ -> None

let tx_item_eids db_before db_after = function
  | Tx_normalize.Retract_entity_item entity -> entids_of_entity_ref db_before db_after entity
  | Tx_normalize.Datom_item { entity; attr; value; _ } ->
    let entity_eids = entids_of_entity_ref db_before db_after entity in
    if attr = "block/uuid" then
      List.fold_left add_unique entity_eids (entids_of_uuid_value db_before db_after value)
    else entity_eids

let item_of_datom (datom : datom) =
  Tx_normalize.Datom_item
    { added = datom.added
    ; entity = Entity_id datom.e
    ; attr = datom.a
    ; value = datom.v
    ; tx = datom.tx
    }

let items_of_datoms tx_data = List.map item_of_datom tx_data

let touched_base_eids db_before db_after tx_data =
  tx_data
  |> List.concat_map (fun item ->
       let block_uuid_change = tx_item_attr item = Some "block/uuid" in
       tx_item_eids db_before db_after item
       |> List.filter (fun eid ->
            block_uuid_change
            || get_block_uuid db_before eid <> get_block_uuid db_after eid
            || checksum_eligible db_before eid
            || checksum_eligible db_after eid))
  |> unique_ints

let touched_checksum_uuids db_before db_after eids =
  eids
  |> List.concat_map (fun eid -> [ get_block_uuid db_before eid; get_block_uuid db_after eid ])
  |> List.filter_map (fun value -> value)
  |> List.fold_left (fun acc value -> if List.mem value acc then acc else value :: acc) []

let eids_with_changed_block_uuid db_before db_after eids =
  List.filter (fun eid -> get_block_uuid db_before eid <> get_block_uuid db_after eid) eids

let referrer_eids_by_target db target_eid =
  datoms db Avet ~a:"block/parent" ~v:(Ref target_eid) ()
  @ datoms db Avet ~a:"block/page" ~v:(Ref target_eid) ()
  |> List.map (fun datom -> datom.e)

let impacted_referrer_eids db_before db_after target_eids =
  target_eids
  |> List.concat_map (fun target -> referrer_eids_by_target db_before target @ referrer_eids_by_target db_after target)
  |> unique_ints

let eids_by_block_uuid db uuid =
  datoms db Avet ~a:"block/uuid" ~v:(Uuid uuid) () |> List.map (fun datom -> datom.e)

let block_uuid_datom_count db eid = List.length (datoms db Eavt ~e:eid ~a:"block/uuid" ())

let duplicate_block_uuid db_before db_after uuids =
  List.exists
    (fun uuid ->
       List.length (datoms db_before Avet ~a:"block/uuid" ~v:(Uuid uuid) ()) > 1
       || List.length (datoms db_after Avet ~a:"block/uuid" ~v:(Uuid uuid) ()) > 1)
    uuids

let tuple_set_for_eids db eids e2ee =
  List.fold_left
    (fun tuples eid ->
       if checksum_eligible db eid then
         List.fold_left (fun acc tuple -> add_tuple tuple acc) tuples (entity_checksum_tuples db eid e2ee)
       else tuples)
    [] eids

let rec assoc_tuple tuple counts =
  match counts with
  | [] -> None
  | (key, count) :: _ when tuple_equal key tuple -> Some count
  | _ :: rest -> assoc_tuple tuple rest

let update_tuple_count tuple delta counts =
  let current = match assoc_tuple tuple counts with Some count -> count | None -> 0 in
  let rec loop acc = function
    | [] -> if current + delta = 0 then acc else (tuple, current + delta) :: acc
    | (key, count) :: rest when tuple_equal key tuple ->
      let updated = count + delta in
      List.rev_append acc ((if updated = 0 then rest else (key, updated) :: rest))
    | entry :: rest -> loop (entry :: acc) rest
  in
  if assoc_tuple tuple counts = None then (tuple, delta) :: counts else loop [] counts

let tuple_counts_for_eids db eids e2ee =
  List.fold_left
    (fun counts eid ->
       let datom_count = block_uuid_datom_count db eid in
       if datom_count > 0 && checksum_eligible db eid then
         List.fold_left
           (fun acc tuple -> update_tuple_count tuple datom_count acc)
           counts (entity_checksum_tuples db eid e2ee)
       else counts)
    [] eids

let union_tuples left right = List.fold_left (fun acc tuple -> add_tuple tuple acc) left right

let net_tuple_delta db_before db_after e2ee tx_data =
  let tx_data =
    List.filter
      (fun item ->
         match tx_item_attr item with
         | Some ("block/tx-id" | "block/refs") -> false
         | _ -> true)
      tx_data
  in
  let base_eids = touched_base_eids db_before db_after tx_data in
  if base_eids = [] then [], []
  else begin
    let uuid_changed_eids = eids_with_changed_block_uuid db_before db_after base_eids in
    let dependent_eids =
      impacted_referrer_eids db_before db_after uuid_changed_eids
      |> List.filter (fun eid -> checksum_eligible db_before eid || checksum_eligible db_after eid)
    in
    let effective_eids = unique_ints (base_eids @ dependent_eids) in
    let touched_uuids = touched_checksum_uuids db_before db_after effective_eids in
    if duplicate_block_uuid db_before db_after touched_uuids
       || List.exists
            (fun eid -> block_uuid_datom_count db_before eid > 1 || block_uuid_datom_count db_after eid > 1)
            effective_eids
    then begin
      let peer_eids =
        touched_uuids
        |> List.concat_map (fun uuid -> eids_by_block_uuid db_before uuid @ eids_by_block_uuid db_after uuid)
        |> List.filter (fun eid -> checksum_eligible db_before eid || checksum_eligible db_after eid)
        |> unique_ints
      in
      let touched_eids = unique_ints (effective_eids @ peer_eids) in
      let before_counts = tuple_counts_for_eids db_before touched_eids e2ee in
      let after_counts = tuple_counts_for_eids db_after touched_eids e2ee in
      let all_tuples = union_tuples (List.map fst before_counts) (List.map fst after_counts) in
      List.fold_left
        (fun (removed, added) tuple ->
           let before_count = match assoc_tuple tuple before_counts with Some count -> count | None -> 0 in
           let after_count = match assoc_tuple tuple after_counts with Some count -> count | None -> 0 in
           if before_count > after_count then update_tuple_count tuple (before_count - after_count) removed, added
           else if after_count > before_count then removed, update_tuple_count tuple (after_count - before_count) added
           else removed, added)
        ([], []) all_tuples
    end
    else begin
      let before_tuples = tuple_set_for_eids db_before effective_eids e2ee in
      let after_tuples = tuple_set_for_eids db_after effective_eids e2ee in
      let removed = List.filter (fun tuple -> not (mem_tuple tuple after_tuples)) before_tuples in
      let added = List.filter (fun tuple -> not (mem_tuple tuple before_tuples)) after_tuples in
      List.map (fun tuple -> tuple, 1) removed, List.map (fun tuple -> tuple, 1) added
    end
  end

let apply_digest_n checksum_state tuple count operation =
  let digest = tuple_digest tuple in
  let rec loop n state = if n > 0 then loop (n - 1) (operation state digest) else state in
  loop count checksum_state

let recompute db =
  let e2ee = graph_rtc_e2ee db in
  db_checksum_tuples db e2ee
  |> List.fold_left (fun state tuple -> add_digest state (tuple_digest tuple)) (Int32.zero, Int32.zero)
  |> checksum_of_state

let update checksum db_before db_after tx_data =
  let before_e2ee = graph_rtc_e2ee db_before in
  let after_e2ee = graph_rtc_e2ee db_after in
  if before_e2ee <> after_e2ee then recompute db_after
  else if tx_data = [] then (match checksum with Some value -> value | None -> recompute db_after)
  else begin
    let initial_state =
      if valid_checksum checksum then state_of_checksum checksum
      else state_of_checksum (Some (recompute db_before))
    in
    let removed, added = net_tuple_delta db_before db_after after_e2ee tx_data in
    let after_removals =
      List.fold_left
        (fun state (tuple, count) -> apply_digest_n state tuple count subtract_digest)
        initial_state removed
    in
    let after_additions =
      List.fold_left
        (fun state (tuple, count) -> apply_digest_n state tuple count add_digest)
        after_removals added
    in
    checksum_of_state after_additions
  end
