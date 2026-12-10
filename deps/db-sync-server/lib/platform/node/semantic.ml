open Datascript

module Transit = Transit_melange.Transit.Json

let json_string value =
  let buffer = Buffer.create (String.length value + 8) in
  Buffer.add_char buffer '"';
  String.iter
    (fun char ->
       match char with
       | '"' -> Buffer.add_string buffer "\\\""
       | '\\' -> Buffer.add_string buffer "\\\\"
       | '\n' -> Buffer.add_string buffer "\\n"
       | '\r' -> Buffer.add_string buffer "\\r"
       | '\t' -> Buffer.add_string buffer "\\t"
       | char when Char.code char < 32 -> Buffer.add_string buffer (Printf.sprintf "\\u%04x" (Char.code char))
       | char -> Buffer.add_char buffer char)
    value;
  Buffer.add_char buffer '"';
  Buffer.contents buffer

let response status body =
  Some { Node_http.status; response_body = Node_http.Text body; content_type = "application/json"; extra_headers = [] }

let error_response status message = response status ("{\"error\":" ^ json_string message ^ "}")

let object_of_body request =
  try
    match Js.Json.classify (Js.Json.parseExn (Node_buffer.to_string request.Node_http.body)) with
    | Js.Json.JSONObject object_ -> Some object_
    | _ -> None
  with _ -> None

let object_string object_ key =
  match Js.Dict.get object_ key with
  | Some value -> Js.Json.decodeString value
  | None -> None

let object_bool object_ key =
  match Js.Dict.get object_ key with
  | Some value -> (try Js.Json.decodeBoolean value with _ -> None)
  | None -> None

let query_params target =
  match String.index_opt target '?' with
  | None -> []
  | Some index ->
    String.sub target (index + 1) (String.length target - index - 1)
    |> String.split_on_char '&'
    |> List.filter_map (fun part ->
         match String.index_opt part '=' with
         | Some equal ->
           let decode value =
             let buffer = Buffer.create (String.length value) in
             let rec loop index =
               if index < String.length value then begin
                 if value.[index] = '%' && index + 2 < String.length value then begin
                   (match int_of_string_opt ("0x" ^ String.sub value (index + 1) 2) with
                    | Some code -> Buffer.add_char buffer (Char.chr code); loop (index + 3)
                    | None -> Buffer.add_char buffer value.[index]; loop (index + 1))
                 end else begin
                   Buffer.add_char buffer (if value.[index] = '+' then ' ' else value.[index]);
                   loop (index + 1)
                 end
               end
             in
             loop 0; Buffer.contents buffer
           in
           Some (decode (String.sub part 0 equal), decode (String.sub part (equal + 1) (String.length part - equal - 1)))
         | None -> None)

let query_param target key = List.assoc_opt key (query_params target)

let datoms db index ?e ?a ?v () = List.of_seq (Datascript.datoms db index ?e ?a ?v ())

let unique values = List.fold_left (fun acc value -> if List.mem value acc then acc else value :: acc) [] values |> List.rev

let entity_ids db = datoms db Eavt () |> List.map (fun datom -> datom.e) |> unique

let values db eid attr = datoms db Eavt ~e:eid ~a:attr () |> List.map (fun datom -> datom.v)

let first_value db eid attr =
  match values db eid attr with
  | value :: _ -> Some value
  | [] -> None

let string_attr db eid attr = match first_value db eid attr with Some (String value) -> Some value | _ -> None
let uuid_attr db eid attr = match first_value db eid attr with Some (Uuid value) -> Some value | _ -> None
let number_attr db eid attr = match first_value db eid attr with Some (Int64 value) -> Some (Int64.to_float value) | Some (Float value) -> Some value | _ -> None
let ref_attr db eid attr = match first_value db eid attr with Some (Ref value) -> Some value | _ -> None

let lookup_uuid db uuid = Datascript.entid db "block/uuid" (Uuid uuid)

let reverse_refs db attr target =
  datoms db Eavt ~a:attr ~v:(Ref target) () |> List.map (fun datom -> datom.e) |> unique

let has_class db eid ident =
  match Datascript.entid db "db/ident" (Keyword ident) with
  | None -> false
  | Some class_id ->
    values db eid "block/tags" |> List.exists (function Ref value -> value = class_id | _ -> false)

let truthy_attr db eid attr =
  match first_value db eid attr with
  | Some (Bool true) -> true
  | Some (Int64 value) -> Int64.compare value Int64.zero <> 0
  | Some (Float value) -> value <> 0.
  | Some (String value) -> value <> ""
  | _ -> false

let has_deleted_marker db eid = Option.is_some (first_value db eid "logseq.property/deleted-at")

let rec hidden_entity ?(depth=0) db eid =
  depth <= 64
  && (truthy_attr db eid "logseq.property/hide?"
      || has_deleted_marker db eid
      || (match ref_attr db eid "block/parent" with
          | Some parent -> hidden_entity ~depth:(depth + 1) db parent
          | None -> false))

let asset_entity db eid = Option.is_some (string_attr db eid "logseq.property.asset/type")
let property_entity db eid = has_class db eid "logseq.class/Property"
let entity_exists db eid = Option.is_some (uuid_attr db eid "block/uuid")
let tag_entity db eid = has_class db eid "logseq.class/Tag"
let page_entity db eid = has_class db eid "logseq.class/Page" || has_class db eid "logseq.class/Journal"

let block_kind db eid =
  if asset_entity db eid then "asset"
  else if property_entity db eid then "property"
  else if tag_entity db eid then "tag"
  else if page_entity db eid then "page"
  else "block"

let json_number value = if Float.is_integer value then Printf.sprintf "%.0f" value else string_of_float value

let rec block_json ?(children=false) ?(null_parent=false) db depth eid =
  let uuid = Option.value ~default:"" (uuid_attr db eid "block/uuid") in
  let fields =
    [ "uuid", json_string uuid
    ; "kind", json_string (block_kind db eid)
    ; "title", (match string_attr db eid "block/title" with Some value -> json_string value | None -> "null")
    ; "order", (match string_attr db eid "block/order" with Some value -> json_string value | None -> "null")
    ]
  in
  let fields =
    match ref_attr db eid "block/parent" with
    | Some parent -> fields @ [ "parent-id", (if null_parent then "null" else match uuid_attr db parent "block/uuid" with Some value -> json_string value | None -> "null") ]
    | None -> fields
  in
  let fields =
    match ref_attr db eid "block/page" with
    | Some page -> fields @ [ "page-id", (match uuid_attr db page "block/uuid" with Some value -> json_string value | None -> "null") ]
    | None -> fields
  in
  let child_values =
    if children && depth < 32 then
      reverse_refs db "block/parent" eid
      |> List.filter (fun child -> uuid_attr db child "block/uuid" <> None && not (hidden_entity db child))
      |> sort_entities db
      |> List.map (block_json ~children:true ~null_parent db (depth + 1))
    else []
  in
  let fields = if child_values = [] then fields else fields @ [ "children", "[" ^ String.concat "," child_values ^ "]" ] in
  "{" ^ String.concat "," (List.map (fun (key, value) -> json_string key ^ ":" ^ value) fields) ^ "}"

and sort_entities db entities =
  let key eid = semantic_sort_key db eid in
  List.stable_sort (fun left right -> compare (key left) (key right)) entities

and semantic_sort_key db eid =
  let primary =
    match string_attr db eid "block/order" with
    | Some order -> order
    | None -> String.lowercase_ascii (Option.value ~default:"" (string_attr db eid "block/title"))
  in
  primary, Option.value ~default:"" (uuid_attr db eid "block/uuid")

let json_list values = "[" ^ String.concat "," values ^ "]"

let semantic_sort_key_json db eid =
  let primary, uuid = semantic_sort_key db eid in
  "[" ^ json_string primary ^ "," ^ json_string uuid ^ "]"

let decode_sort_cursor raw =
  try
    let decoded = Node_buffer.to_string (Node_buffer.from_base64_string raw) in
    match Js.Json.decodeArray (Js.Json.parseExn decoded) with
    | Some values when Array.length values = 2 ->
      (match Js.Json.decodeString values.(0), Js.Json.decodeString values.(1) with
       | Some primary, Some uuid -> Some (primary, uuid)
       | _ -> None)
    | _ -> None
  with _ -> None

let paginated_json db target key entities json_of =
  let limit =
    match query_param target "limit" with
    | None -> Some 50
    | Some raw -> (match int_of_string_opt raw with Some value when value > 0 -> Some (min value 200) | _ -> None)
  in
  let valid_time raw =
    match raw with
    | None -> true
    | Some value -> Option.is_some (Int64.of_string_opt value)
  in
  let time_value key =
    match query_param target key with
    | Some value -> (match Int64.of_string_opt value with Some v -> Some (Int64.to_float v) | None -> None)
    | None -> None
  in
  let after_time_filters eid =
    let created_after = time_value "created-after" in
    let updated_after = time_value "updated-after" in
    (match created_after with
     | Some cutoff -> (match number_attr db eid "block/created-at" with Some value -> value > cutoff | None -> false)
     | None -> true)
    && (match updated_after with
        | Some cutoff -> (match number_attr db eid "block/updated-at" with Some value -> value > cutoff | None -> false)
        | None -> true)
  in
  let raw_cursor = query_param target "cursor" in
  let cursor = match raw_cursor with Some raw -> decode_sort_cursor raw | None -> None in
  match limit with
  | None -> error_response 400 "invalid limit"
  | _ when raw_cursor <> None && cursor = None -> error_response 400 "invalid cursor"
  | _ when not (valid_time (query_param target "created-after") && valid_time (query_param target "updated-after")) ->
    error_response 400 "invalid time filter"
  | Some limit ->
    let items = entities |> List.filter after_time_filters |> sort_entities db in
    let remaining =
      match cursor with
      | None -> items
      | Some cursor -> List.filter (fun eid -> compare (semantic_sort_key db eid) cursor > 0) items
    in
    let selected = List.filteri (fun index _ -> index <= limit) remaining in
    let more = List.length selected > limit in
    let page = List.filteri (fun index _ -> index < limit) selected in
    let next_cursor =
      if more && page <> [] then
        let last = List.nth page (List.length page - 1) in
        ",\"next-cursor\":" ^ json_string (Node_buffer.to_base64 (Node_buffer.from_string (semantic_sort_key_json db last)))
      else ""
    in
    response 200 ("{" ^ json_string key ^ ":" ^ json_list (List.map json_of page) ^ next_cursor ^ "}")

let paginated_indexed_json ?(entity_filter = fun _ -> true) db target key attr target_eid json_of =
  let limit =
    match query_param target "limit" with
    | None -> Some 50
    | Some raw -> (match int_of_string_opt raw with Some value when value > 0 -> Some (min value 200) | _ -> None)
  in
  let valid_time raw = match raw with None -> true | Some value -> Option.is_some (Int64.of_string_opt value) in
  let time_value key = match query_param target key with Some value -> (match Int64.of_string_opt value with Some v -> Some (Int64.to_float v) | None -> None) | None -> None in
  let after_time_filters eid =
    (match time_value "created-after" with
     | Some cutoff -> (match number_attr db eid "block/created-at" with Some value -> value > cutoff | None -> false)
     | None -> true)
    && (match time_value "updated-after" with
        | Some cutoff -> (match number_attr db eid "block/updated-at" with Some value -> value > cutoff | None -> false)
        | None -> true)
  in
  let raw_cursor = query_param target "cursor" in
  let cursor = match raw_cursor with Some raw -> decode_sort_cursor raw | None -> None in
  let cursor_eid =
    match cursor with
    | Some ("entity-id", value) -> int_of_string_opt value
    | _ -> None
  in
  match limit with
  | None -> error_response 400 "invalid limit"
  | _ when raw_cursor <> None && (cursor = None || cursor_eid = None) -> error_response 400 "invalid cursor"
  | _ when not (valid_time (query_param target "created-after") && valid_time (query_param target "updated-after")) ->
    error_response 400 "invalid time filter"
  | Some limit ->
    let items =
      datoms db Avet ~a:attr ~v:(Ref target_eid) ()
      |> List.map (fun datom -> datom.e)
      |> unique
      |> List.filter (fun eid ->
           (match cursor_eid with Some cursor -> eid > cursor | None -> true)
           && not (hidden_entity db eid)
           && after_time_filters eid
           && entity_filter eid)
    in
    let selected = List.filteri (fun index _ -> index <= limit) items in
    let more = List.length selected > limit in
    let page = List.filteri (fun index _ -> index < limit) selected in
    let next_cursor =
      if more && page <> [] then
        let last = List.nth page (List.length page - 1) in
        let payload = "[\"entity-id\",\"" ^ string_of_int last ^ "\"]" in
        ",\"next-cursor\":" ^ json_string (Node_buffer.to_base64 (Node_buffer.from_string payload))
      else ""
    in
    response 200 ("{" ^ json_string key ^ ":" ^ json_list (List.map json_of page) ^ next_cursor ^ "}")

let tag_json db eid =
  "{"
  ^ "\"uuid\":" ^ (match uuid_attr db eid "block/uuid" with Some value -> json_string value | None -> "null")
  ^ ",\"ident\":" ^ (match first_value db eid "db/ident" with Some (Keyword value) -> json_string value | _ -> "null")
  ^ ",\"title\":" ^ (match string_attr db eid "block/title" with Some value -> json_string value | None -> "null")
  ^ "}"

let keyword_name value =
  match String.rindex_opt value '/' with
  | Some index -> String.sub value (index + 1) (String.length value - index - 1)
  | None -> value

let scalar_value_json = function
  | String value -> json_string value
  | Int64 value -> Int64.to_string value
  | Float value -> json_number value
  | Bool value -> if value then "true" else "false"
  | Keyword value -> json_string value
  | Uuid value -> json_string value
  | _ -> "null"

let property_choice_json db eid =
  "{"
  ^ "\"uuid\":" ^ (match uuid_attr db eid "block/uuid" with Some value -> json_string value | None -> "null")
  ^ ",\"ident\":" ^ (match first_value db eid "db/ident" with Some (Keyword value) -> json_string value | _ -> "null")
  ^ ",\"title\":" ^ (match string_attr db eid "block/title" with Some value -> json_string value | None -> "null")
  ^ ",\"value\":" ^ (match first_value db eid "logseq.property/value" with Some value -> scalar_value_json value | None -> "null")
  ^ "}"

let property_json db eid =
  let base =
    "{"
    ^ "\"uuid\":" ^ (match uuid_attr db eid "block/uuid" with Some value -> json_string value | None -> "null")
    ^ ",\"ident\":" ^ (match first_value db eid "db/ident" with Some (Keyword value) -> json_string value | _ -> "null")
    ^ ",\"title\":" ^ (match string_attr db eid "block/title" with Some value -> json_string value | None -> "null")
    ^ ",\"type\":" ^ (match first_value db eid "logseq.property/type" with Some (Keyword value) -> json_string (keyword_name value) | Some (String value) -> json_string value | _ -> "null")
    ^ ",\"cardinality\":" ^ (match first_value db eid "db/cardinality" with Some (Keyword value) -> json_string (keyword_name value) | Some (String value) -> json_string (keyword_name value) | _ -> "null")
  in
  let choices = reverse_refs db "block/closed-value-property" eid |> sort_entities db in
  if choices = [] then base ^ "}"
  else base ^ ",\"choices\":[" ^ String.concat "," (List.map (property_choice_json db) choices) ^ "]}"

let asset_json db eid =
  "{"
  ^ "\"uuid\":" ^ (match uuid_attr db eid "block/uuid" with Some value -> json_string value | None -> "null")
  ^ ",\"title\":" ^ (match string_attr db eid "block/title" with Some value -> json_string value | None -> "null")
  ^ ",\"type\":" ^ (match string_attr db eid "logseq.property.asset/type" with Some value -> json_string value | None -> "null")
  ^ ",\"size\":" ^ (match number_attr db eid "logseq.property.asset/size" with Some value -> json_number value | None -> "null")
  ^ ",\"checksum\":" ^ (match string_attr db eid "logseq.property.asset/checksum" with Some value -> json_string value | None -> "null")
  ^ "}"

let json_insert_fields json fields =
  String.sub json 0 (String.length json - 1) ^ String.concat "" (List.map (fun (key, value) -> "," ^ json_string key ^ ":" ^ value) fields) ^ "}"

let task_json db eid =
  let fields = ref [] in
  (match ref_attr db eid "logseq.property/status" with
   | Some choice -> fields := !fields @ [ "status", property_choice_json db choice ]
   | None -> ());
  (match ref_attr db eid "logseq.property/priority" with
   | Some choice -> fields := !fields @ [ "priority", property_choice_json db choice ]
   | None -> ());
  (match first_value db eid "logseq.property/scheduled" with
   | Some value -> fields := !fields @ [ "scheduled", scalar_value_json value ]
   | None -> ());
  (match first_value db eid "logseq.property/deadline" with
   | Some value -> fields := !fields @ [ "deadline", scalar_value_json value ]
   | None -> ());
  json_insert_fields (block_json db 0 eid) !fields

let with_resource json resource =
  String.sub json 0 (String.length json - 1) ^ ",\"resource\":" ^ json_string resource ^ "}"

let search_result_json db eid =
  match block_kind db eid with
  | "tag" -> with_resource (tag_json db eid) "tags"
  | "property" -> with_resource (property_json db eid) "properties"
  | "asset" -> with_resource (asset_json db eid) "assets"
  | _ -> with_resource (block_json db 0 eid) "blocks"

type js_date
external make_js_date : unit -> js_date = "Date" [@@mel.new]
external js_date_full_year : js_date -> float = "getFullYear" [@@mel.send]
external js_date_month : js_date -> float = "getMonth" [@@mel.send]
external js_date_day : js_date -> float = "getDate" [@@mel.send]
external process_env : string Js.Dict.t = "env" [@@mel.module "process"]

let now_ms () = Int64.of_float (Js.Date.now ())

let ref_to_uuid uuid = Ref_to (Lookup_ref ("block/uuid", Uuid uuid))

let extract_page_link_titles title =
  let length = String.length title in
  let rec scan index acc =
    if index + 1 >= length then List.rev acc
    else if title.[index] = '[' && title.[index + 1] = '[' then
      let start = index + 2 in
      let rec close cursor =
        if cursor + 1 >= length then None
        else if title.[cursor] = ']' && title.[cursor + 1] = ']' then Some cursor
        else close (cursor + 1)
      in
      match close start with
      | Some finish when finish > start ->
        scan (finish + 2) (String.sub title start (finish - start) :: acc)
      | _ -> scan (index + 2) acc
    else scan (index + 1) acc
  in
  scan 0 []

let replace_page_ref_with_id content page_name id =
  let needle = "[[" ^ page_name ^ "]]" in
  let replacement = "[[" ^ id ^ "]]" in
  let lower_content = String.lowercase_ascii content in
  let lower_needle = String.lowercase_ascii needle in
  let needle_length = String.length needle in
  let content_length = String.length content in
  let rec collect index acc =
    if index + needle_length > content_length then List.rev acc
    else if String.sub lower_content index needle_length = lower_needle then
      if index > 0 && content.[index - 1] = '#' then collect (index + needle_length) acc
      else collect (index + needle_length) ((index, needle_length) :: acc)
    else collect (index + 1) acc
  in
  let ranges = collect 0 [] in
  let buffer = Buffer.create content_length in
  let rec emit cursor = function
    | [] -> Buffer.add_substring buffer content cursor (content_length - cursor)
    | (index, length) :: rest ->
      Buffer.add_substring buffer content cursor (index - cursor);
      Buffer.add_string buffer replacement;
      emit (index + length) rest
  in
  emit 0 ranges;
  Buffer.contents buffer

let prepare_block_title db title =
  let lower = String.lowercase_ascii in
  let references =
    extract_page_link_titles title
    |> List.map String.trim
    |> List.filter (fun value -> value <> "")
    |> unique
    |> List.filter_map (fun linked_title ->
         let wanted = lower linked_title in
         entity_ids db
         |> List.find_opt (fun eid ->
              page_entity db eid
              && (match string_attr db eid "block/title" with Some title -> lower title = wanted | None -> false))
         |> Option.map (fun eid -> linked_title, eid))
  in
  let rewritten =
    references
    |> List.sort (fun (left, _) (right, _) -> compare (String.length right) (String.length left))
    |> List.fold_left (fun content (linked_title, eid) ->
         match uuid_attr db eid "block/uuid" with
         | Some uuid -> replace_page_ref_with_id content linked_title uuid
         | None -> content) title
  in
  rewritten, List.filter_map (fun (_, eid) -> Option.map ref_to_uuid (uuid_attr db eid "block/uuid")) references

let block_entity_tx db uuid title page_uuid parent_uuid order =
  let now = now_ms () in
  let rewritten_title, reference_values = prepare_block_title db title in
  Entity
    { db_id = Some (Temp_id uuid)
    ; attrs =
        [ "block/uuid", One_value (Uuid uuid)
        ; "block/title", One_value (String rewritten_title)
        ; "block/order", One_value (String order)
        ; "block/created-at", One_value (Int64 now)
        ; "block/updated-at", One_value (Int64 now)
        ]
        @ (match reference_values with
           | [] -> []
           | [ value ] -> [ "block/refs", One_value value ]
           | values -> [ "block/refs", Many_values values ])
        @ (match page_uuid with Some value -> [ "block/page", One_value (ref_to_uuid value) ] | None -> [])
        @ (match parent_uuid with Some value -> [ "block/parent", One_value (ref_to_uuid value) ] | None -> [])
    }

let entity_ref_eid db = function
  | Entity_id eid -> Some eid
  | Lookup_ref (attr, value) -> Datascript.entid db attr value
  | Temp_id _ | CurrentTx | Ident _ -> None

let target_ref_for_entity db_id attrs =
  match db_id with
  | Some _ -> db_id
  | None ->
    List.find_map (fun (attr, value) ->
      if attr = "block/uuid" then
        match value with
        | One_value (Uuid uuid) -> Some (Lookup_ref ("block/uuid", Uuid uuid))
        | _ -> None
      else None) attrs

let authored_ops db_before (claims : Auth.claims) ops =
  match claims.sub with
  | None -> [], []
  | Some subject ->
    let actor_uuid = Uuid subject in
    let existing_actor = Datascript.entid db_before "block/uuid" actor_uuid in
    let actor_exists = existing_actor <> None in
    let actor_ref = match existing_actor with Some eid -> Entity_id eid | None -> Temp_id ("actor-" ^ subject) in
    let target_refs =
      ops
      |> List.filter_map (fun op ->
           let target =
             match op with
             | Add (target, attr, _) when attr = "block/uuid" || attr = "block/title" -> Some target
             | Entity entity when List.exists (fun (attr, _) -> attr = "block/uuid" || attr = "block/title") entity.attrs ->
               target_ref_for_entity entity.db_id entity.attrs
             | _ -> None
           in
           match target with
           | None -> None
           | Some target ->
             (match entity_ref_eid db_before target with
              | Some eid when first_value db_before eid "logseq.property/created-by-ref" <> None -> None
              | _ -> Some target))
      |> List.sort_uniq compare
    in
    let created_ops = List.map (fun target -> Add (target, "logseq.property/created-by-ref", Ref_to actor_ref)) target_refs in
    let actor_ops =
      if actor_exists then []
      else
        let now = now_ms () in
        [ Entity
            { db_id = Some actor_ref
            ; attrs =
                [ "block/uuid", One_value actor_uuid
                ; "block/tags", One_value (Ref_to (Lookup_ref ("db/ident", Keyword "logseq.class/Page")))
                ; "block/created-at", One_value (Int64 now)
                ; "block/updated-at", One_value (Int64 now)
                ]
                @ (let username = Option.value ~default:"" claims.username in
                     [ "block/title", One_value (String username)
                     ; "block/name", One_value (String username)
                     ; "logseq.property.user/name", One_value (String username) ])
                @ [ "logseq.property.user/email", One_value (String (Option.value ~default:"" claims.email)) ]
            } ]
    in
    created_ops, actor_ops

let apply_ops claims store broadcast ops outliner_op =
  let conn = Graph_store.conn store in
  let db_before = Datascript.conn_db conn in
  let created_ops, actor_ops = authored_ops db_before claims ops in
  let entry = { Tx_payload.tx = ""; tx_id = None; outliner_op = Some outliner_op } in
  try
    ignore (Tx_pipeline.apply_tx_ops store conn entry db_before (ops @ created_ops @ actor_ops));
    broadcast ();
    None
  with
  | Tx_pipeline.Entry_apply_failed (error, _) -> Some (Printexc.to_string error)
  | error -> Some (Printexc.to_string error)

let create_page ?encrypted_name claims store broadcast title =
  let uuid = Index_store.random_uuid () in
  let now = now_ms () in
  let name = match encrypted_name with Some value -> value | None -> String.lowercase_ascii title in
  apply_ops claims store broadcast
    [ Entity
        { db_id = Some (Temp_id uuid)
        ; attrs =
            [ "block/uuid", One_value (Uuid uuid)
            ; "block/title", One_value (String title)
            ; "block/name", One_value (String name)
            ; "block/created-at", One_value (Int64 now)
            ; "block/updated-at", One_value (Int64 now)
            ; "block/tags", One_value (Ref_to (Lookup_ref ("db/ident", Keyword "logseq.class/Page")))
            ]
        } ]
    "semantic-create-page"
  |> Option.map (fun message -> error_response 400 message)
  |> Option.value ~default:(response 201 ("{" ^ "\"uuid\":" ^ json_string uuid ^ ",\"kind\":\"page\",\"title\":" ^ json_string title ^ "}"))


let random_ident_suffix () =
  (* upstream shape: one letter from non-int-char-range followed by seven
     nano-id characters *)
  let alphabet = "_-0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ" in
  let letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ" in
  let hex = Node_crypto.random_hex 8 in
  let byte index = int_of_string ("0x" ^ String.sub hex (index * 2) 2) land 63 in
  String.init 8 (fun index ->
    if index = 0 then letters.[(byte index) mod 52] else alphabet.[(byte index) land 63])

let normalize_ident_name value =
  let value =
    if String.length value > 0 && value.[0] >= '0' && value.[0] <= '9' then "NUM-" ^ value else value
  in
  value
  |> String.to_seq
  |> Seq.filter (fun c ->
       (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
       || List.mem c [ '*'; '+'; '!'; '_'; Char.chr 39; '?'; '<'; '>'; '='; '-' ])
  |> String.of_seq

let create_ident db namespace title =
  let base = namespace ^ "/" ^ normalize_ident_name title ^ "-" ^ random_ident_suffix () in
  if Datascript.entid db "db/ident" (Keyword base) = None then base
  else
    let rec loop index =
      let candidate = base ^ "-" ^ string_of_int index in
      if Datascript.entid db "db/ident" (Keyword candidate) = None then candidate else loop (index + 1)
    in
    loop 1

let ident_ref ident = Ref_to (Ident ident)

let class_tag_values ident = Many_values [ ident_ref ident ]

let create_tag_tx ?encrypted_name db title =
  let uuid = Index_store.random_uuid () in
  let ident = create_ident db "user.class" title in
  let now = now_ms () in
  let name = match encrypted_name with Some value -> value | None -> String.lowercase_ascii title in
  uuid, ident,
  Entity
    { db_id = Some (Temp_id uuid)
    ; attrs =
        [ "db/ident", One_value (Keyword ident)
        ; "block/uuid", One_value (Uuid uuid)
        ; "block/title", One_value (String title)
        ; "block/name", One_value (String name)
        ; "block/tags", class_tag_values "logseq.class/Tag"
        ; "logseq.property.class/extends", One_value (ident_ref "logseq.class/Root")
        ; "block/created-at", One_value (Int64 now)
        ; "block/updated-at", One_value (Int64 now)
        ]
    }

let property_ref_types = [ "default"; "number"; "date"; "datetime"; "url"; "node"; "asset"; "entity"; "class"; "page"; "property" ]
let valid_property_type value = List.mem value [ "default"; "number"; "date"; "datetime"; "checkbox"; "url"; "node"; "asset"; "map"; "json"; "string" ]
let valid_cardinality value = List.mem value [ "db.cardinality/one"; "db.cardinality/many"; "one"; "many" ]

let normalized_cardinality = function
  | "many" | "db.cardinality/many" -> "db.cardinality/many"
  | _ -> "db.cardinality/one"

(* upstream db-order/*max-key: process-global atom tracking generated order
   keys only; existing graph contents are never scanned. *)
let max_key_atom = ref None

let reset_max_key key =
  match key with
  | None -> ()
  | Some k ->
    (match !max_key_atom with
     | None -> max_key_atom := Some k
     | Some current when compare k current > 0 -> max_key_atom := Some k
     | Some _ -> ())

let gen_order_key () =
  let key = Logseq_db_sync_server.Order_key.generate_key_between !max_key_atom None in
  reset_max_key (Some key);
  key

let gen_order_keys n start finish =
  let keys = Logseq_db_sync_server.Order_key.generate_n_keys_between start finish n in
  (match keys with
   | [] -> ()
   | _ -> reset_max_key (Some (List.nth keys (List.length keys - 1))));
  keys

let graph_max_order db =
  entity_ids db
  |> List.filter_map (fun eid -> string_attr db eid "block/order")
  |> List.fold_left (fun best value -> match best with Some current when compare current value >= 0 -> best | _ -> Some value) None

let create_property_tx ?encrypted_name db title property_type cardinality =
  let uuid = Index_store.random_uuid () in
  let ident = create_ident db "user.property" title in
  let now = now_ms () in
  let cardinality = normalized_cardinality cardinality in
  let order = gen_order_key () in
  let name = match encrypted_name with Some value -> value | None -> String.lowercase_ascii title in
  uuid, ident,
  Entity
    { db_id = Some (Temp_id uuid)
    ; attrs =
        [ "db/ident", One_value (Keyword ident)
        ; "block/uuid", One_value (Uuid uuid)
        ; "block/title", One_value (String title)
        ; "block/name", One_value (String name)
        ; "block/tags", class_tag_values "logseq.class/Property"
        ; "logseq.property/type", One_value (Keyword property_type)
        ; "db/index", One_value (Bool true)
        ; "db/cardinality", One_value (Keyword cardinality)
        ; "block/order", One_value (String order)
        ; "block/created-at", One_value (Int64 now)
        ; "block/updated-at", One_value (Int64 now)
        ]
        @ (if List.mem property_type property_ref_types then [ "db/valueType", One_value (Keyword "db.type/ref") ] else [])
    }

let resolve_entity_selector db selector =
  match lookup_uuid db selector with
  | Some eid -> Some eid
  | None ->
    (match Datascript.entid db "db/ident" (Keyword selector) with
     | Some eid -> Some eid
     | None ->
       entity_ids db
       |> List.find_opt (fun eid -> string_attr db eid "block/title" = Some selector))

let resolve_property db selector =
  match resolve_entity_selector db selector with
  | Some eid ->
    (match first_value db eid "db/ident" with Some (Keyword ident) -> Some ident | _ -> None)
  | None -> None

let resolve_mutable_property db graph_e2ee selector =
  match resolve_property db selector with
  | Some ident when graph_e2ee && (ident = "block/title" || ident = "block/name") -> None
  | result -> result

let rec json_value_of_js db property_ident value =
  match Js.Json.classify value with
  | Js.Json.JSONString text -> Some (String text)
  | Js.Json.JSONNumber number -> Some (Float number)
  | Js.Json.JSONTrue -> Some (Bool true)
  | Js.Json.JSONFalse -> Some (Bool false)
  | Js.Json.JSONArray values ->
    let converted = Array.to_list values |> List.filter_map (json_value_of_js db property_ident) in
    if List.length converted = Array.length values then Some (List converted) else None
  | _ -> None

let aliased_choice property_ident text =
  let lower = String.lowercase_ascii text in
  match property_ident with
  | "logseq.property/status" ->
    (match lower with
     | "todo" -> "logseq.property/status.todo"
     | "doing" -> "logseq.property/status.doing"
     | "in-review" -> "logseq.property/status.in-review"
     | "done" -> "logseq.property/status.done"
     | "canceled" -> "logseq.property/status.canceled"
     | "backlog" -> "logseq.property/status.backlog"
     | _ -> text)
  | "logseq.property/priority" ->
    (match lower with
     | "low" -> "logseq.property/priority.low"
     | "medium" -> "logseq.property/priority.medium"
     | "high" -> "logseq.property/priority.high"
     | "urgent" -> "logseq.property/priority.urgent"
     | _ -> text)
  | _ -> text

let resolve_ref_value db property_ident text =
  let selector = aliased_choice property_ident text in
  match resolve_entity_selector db selector with
  | Some eid -> Some (Ref eid)
  | None -> None

let resolve_property_choice db property_ident selector =
  let selector = aliased_choice property_ident selector in
  match resolve_entity_selector db selector, Datascript.entid db "db/ident" (Keyword property_ident) with
  | Some choice, Some property_eid when ref_attr db choice "block/closed-value-property" = Some property_eid ->
    Some (Some choice)
  | _ -> None

let datascript_value_of_json db property_ident is_ref value =
  let scalar value =
    if is_ref then
      match Js.Json.decodeString value with
      | Some text -> resolve_ref_value db property_ident text
      | None ->
        (match Js.Json.decodeNumber value with
         | Some number ->
           let eid = int_of_float number in
           if float_of_int eid = number && datoms db Eavt ~e:eid () <> [] then Some (Ref eid) else None
         | None -> None)
    else json_value_of_js db property_ident value
  in
  match Js.Json.decodeArray value with
  | Some values ->
    let converted = Array.to_list values |> List.filter_map scalar in
    if List.length converted = Array.length values then Some converted else None
  | None -> Option.map (fun value -> [ value ]) (scalar value)

let property_is_ref db eid =
  match first_value db eid "db/valueType" with
  | Some (Keyword "db.type/ref") -> true
  | _ -> false

let property_many db eid =
  match first_value db eid "db/cardinality" with
  | Some (Keyword "db.cardinality/many") -> true
  | _ -> false

let valid_url_string value =
  match String.index_opt value ':' with
  | Some colon when colon > 0 && colon + 2 < String.length value && value.[colon + 1] = '/' && value.[colon + 2] = '/' -> true
  | _ -> false

let property_has_closed_values db property_eid =
  reverse_refs db "block/closed-value-property" property_eid <> []

let property_value_block_tx db block property_eid url =
  let uuid = Index_store.random_uuid () in
  let now = now_ms () in
  let order = gen_order_key () in
  let page = match ref_attr db block "block/page" with Some page -> Some page | None -> None in
  uuid,
  Entity
    { db_id = Some (Temp_id uuid)
    ; attrs =
        [ "block/uuid", One_value (Uuid uuid)
        ; "block/title", One_value (String url)
        ; "block/parent", One_value (Ref block)
        ; "logseq.property/created-from-property", One_value (Ref property_eid)
        ; "block/order", One_value (String order)
        ; "block/created-at", One_value (Int64 now)
        ; "block/updated-at", One_value (Int64 now)
        ]
        @ (match page with Some page -> [ "block/page", One_value (Ref page) ] | None -> [])
    }

let prepare_property_values db block property_eid property_ident value =
  let is_ref = property_is_ref db property_eid in
  match datascript_value_of_json db property_ident is_ref value with
  | Some values when values <> [] -> Some ([], values)
  | _ ->
    let url_values =
      match Js.Json.decodeArray value with
      | Some values -> Array.to_list values |> List.filter_map Js.Json.decodeString
      | None -> (match Js.Json.decodeString value with Some text -> [ text ] | None -> [])
    in
    let expected_count =
      match Js.Json.decodeArray value with Some values -> Array.length values | None -> 1
    in
    if is_ref
    && first_value db property_eid "logseq.property/type" = Some (Keyword "url")
    && not (property_has_closed_values db property_eid)
    && url_values <> []
    && List.length url_values = expected_count
    && List.for_all valid_url_string url_values then
      let created = List.map (property_value_block_tx db block property_eid) url_values in
      Some (List.map snd created, List.map (fun (uuid, _) -> Ref_to (Temp_id uuid)) created)
    else None

let set_property_ops ?(reset_existing=true) db block property_eid property_ident values =
  let retract_existing = [ RetractAttr (Entity_id block, property_ident) ] in
  let adds = List.map (fun value -> Add (Entity_id block, property_ident, value)) values in
  if property_many db property_eid then (if reset_existing then retract_existing else []) @ adds
  else match values with
    | [ value ] -> retract_existing @ [ Add (Entity_id block, property_ident, value) ]
    | _ -> []

let object_of_json value =
  match Js.Json.classify value with
  | Js.Json.JSONObject object_ -> Some object_
  | _ -> None

let child_order_bounds db parent prepend =
  let children = reverse_refs db "block/parent" parent |> sort_entities db in
  if prepend then
    None, (match children with child :: _ -> string_attr db child "block/order" | [] -> None)
  else
    (match List.rev children with child :: _ -> string_attr db child "block/order" | [] -> None), None

let insertion_orders count start finish =
  gen_order_keys count start finish

let valid_uuid_string value =
  let hex char = (char >= '0' && char <= '9') || (char >= 'a' && char <= 'f') || (char >= 'A' && char <= 'F') in
  let length = String.length value in
  length = 36
  && List.for_all (fun index -> value.[index] = '-') [ 8; 13; 18; 23 ]
  && String.to_seq value
     |> Seq.mapi (fun index char -> index, char)
     |> Seq.for_all (fun (index, char) -> List.mem index [ 8; 13; 18; 23 ] || hex char)

let tree_node_uuid value =
  match object_string value "uuid" with
  | Some uuid when valid_uuid_string uuid -> Some (String.lowercase_ascii uuid)
  | _ -> None

let block_page_uuid db target =
  match ref_attr db target "block/page" with
  | Some page -> uuid_attr db page "block/uuid"
  | None -> if page_entity db target then uuid_attr db target "block/uuid" else None

let rec build_tree_ops db parent_uuid parent_eid page_uuid nodes prepend =
  let count = List.length nodes in
  let start, finish = (match parent_eid with Some eid -> child_order_bounds db eid prepend | None -> None, None) in
  let orders = insertion_orders count start finish in
  let rec loop nodes orders ops outputs =
    match nodes, orders with
    | [], [] -> Some (List.rev ops, List.rev outputs)
    | node :: rest_nodes, order :: rest_orders ->
      (match object_of_json node with
       | Some object_ ->
         (match object_string object_ "title" with
          | Some title when title <> "" ->
            let uuid = Option.value ~default:(Index_store.random_uuid ()) (tree_node_uuid object_) in
            let existing = lookup_uuid db uuid in
            let existing_valid =
              match existing with
              | None -> true
              | Some eid ->
                (match ref_attr db eid "block/parent" with
                 | Some existing_parent -> uuid_attr db existing_parent "block/uuid" = Some parent_uuid
                 | None -> false)
            in
            if not existing_valid then None
            else begin
              let ops =
                match existing with
                | Some _ -> ops
                | None -> block_entity_tx db uuid title page_uuid (Some parent_uuid) order :: ops
              in
              let child_nodes =
                match Js.Dict.get object_ "children" with
                | Some value -> (match Js.Json.decodeArray value with Some values -> Array.to_list values | None -> [])
                | None -> []
              in
              let child_result =
                if child_nodes = [] then Some ([], [])
                else
                  let child_eid = existing in
                  build_tree_ops db uuid child_eid page_uuid child_nodes false
              in
              match child_result with
              | None -> None
              | Some (child_ops, child_outputs) ->
                let children_json = if child_outputs = [] then "" else ",\"children\":[" ^ String.concat "," child_outputs ^ "]" in
                let stored_title =
                  match existing with
                  | Some eid -> Option.value ~default:title (string_attr db eid "block/title")
                  | None -> title
                in
                let output = "{\"uuid\":" ^ json_string uuid ^ ",\"title\":" ^ json_string stored_title ^ children_json ^ "}" in
                loop rest_nodes rest_orders (List.rev child_ops @ ops) (output :: outputs)
            end
          | _ -> None)
       | None -> None)
    | _ -> None
  in
  loop nodes orders [] []

let rec subtree db root =
  let children = reverse_refs db "block/parent" root in
  root :: List.concat_map (subtree db) children

let deletion_ids db eid =
  if page_entity db eid then
    let page_blocks = reverse_refs db "block/page" eid in
    unique (eid :: List.concat_map (subtree db) page_blocks)
  else [ eid ]

let delete_ops_for db eid =
  List.map (fun target -> RetractEntity (Entity_id target)) (deletion_ids db eid)

(* a deletion is externally referenced when a block/refs datom pointing at
   any deleted entity lives on an entity outside the deletion set *)
let externally_referenced_deletion db eid =
  let ids = deletion_ids db eid in
  List.exists
    (fun id ->
      reverse_refs db "block/refs" id
      |> List.exists (fun referrer -> not (List.mem referrer ids)))
    ids


let sorted_children db parent = reverse_refs db "block/parent" parent |> sort_entities db

let sibling_boundary db target before =
  match ref_attr db target "block/parent" with
  | None -> None
  | Some parent ->
    let children = sorted_children db parent in
    let rec find left = function
      | [] -> None
      | child :: rest ->
        if child = target then
          let right = match rest with next :: _ -> Some next | [] -> None in
          Some (parent, left, right)
        else find (Some child) rest
    in
    (match find None children with
     | None -> None
     | Some (parent, left, right) ->
       if before then
         Some (parent, (match left with Some left -> string_attr db left "block/order" | None -> None), string_attr db target "block/order")
       else
         Some (parent, string_attr db target "block/order", (match right with Some right -> string_attr db right "block/order" | None -> None)))

let child_boundary db target last =
  let children = sorted_children db target in
  if last then
    (match List.rev children with
     | child :: _ -> Some (target, string_attr db child "block/order", None)
     | [] -> Some (target, None, None))
  else
    (match children with
     | child :: _ -> Some (target, None, string_attr db child "block/order")
     | [] -> Some (target, None, None))

let descendant_or_self db root target =
  let rec loop current depth =
    depth <= 64
    && (current = root
        || (match ref_attr db current "block/parent" with
            | Some parent -> loop parent (depth + 1)
            | None -> false))
  in
  loop target 0

let rec descendant_page_ops db root page =
  reverse_refs db "block/parent" root
  |> List.concat_map (fun child ->
       (if page_entity db child then [] else [ Add (Entity_id child, "block/page", Ref page) ])
       @ descendant_page_ops db child page)

let move_ops db blocks target position =
  if blocks = [] || List.exists (fun block -> block = target) blocks then None
  else if List.exists (fun block -> descendant_or_self db block target) blocks then None
  else
    let boundary =
      match position with
      | "before" -> child_boundary db target false
      | "after" -> child_boundary db target true
      | "first-child" -> child_boundary db target false
      | "last-child" -> child_boundary db target true
      | _ -> None
    in
    match boundary with
    | None -> None
    | Some (parent, start, finish) ->
      let target_page =
        match ref_attr db parent "block/page" with
        | Some page -> Some page
        | None -> if page_entity db parent then Some parent else None
      in
      let orders = insertion_orders (List.length blocks) start finish in
      let ops =
        List.concat_map
          (fun (block, order) ->
             let base =
               [ Add (Entity_id block, "block/parent", Ref parent)
               ; Add (Entity_id block, "block/order", String order)
               ; Add (Entity_id block, "block/updated-at", Int64 (now_ms ()))
               ]
             in
             let base =
               match target_page, page_entity db block with
               | Some page, false -> base @ [ Add (Entity_id block, "block/page", Ref page) ]
               | _ -> base
             in
             let descendants =
               match target_page with
               | Some page -> descendant_page_ops db block page
               | None -> []
             in
             base @ descendants)
          (List.combine blocks orders)
      in
      Some ops

let today_day () =
  let date = make_js_date () in
  int_of_float (js_date_full_year date) * 10000
  + (int_of_float (js_date_month date) + 1) * 100
  + int_of_float (js_date_day date)

let ordinal_suffix day =
  if day mod 100 >= 11 && day mod 100 <= 13 then "th"
  else match day mod 10 with 1 -> "st" | 2 -> "nd" | 3 -> "rd" | _ -> "th"

let journal_title day =
  let year = day / 10000 in
  let month = (day / 100) mod 100 in
  let date = day mod 100 in
  let month_name =
    match month with
    | 1 -> "Jan" | 2 -> "Feb" | 3 -> "Mar" | 4 -> "Apr" | 5 -> "May" | 6 -> "Jun"
    | 7 -> "Jul" | 8 -> "Aug" | 9 -> "Sep" | 10 -> "Oct" | 11 -> "Nov" | _ -> "Dec"
  in
  month_name ^ " " ^ string_of_int date ^ ordinal_suffix date ^ ", " ^ string_of_int year

let journal_entity_tx uuid title day =
  let now = now_ms () in
  Entity
    { db_id = Some (Temp_id uuid)
    ; attrs =
        [ "block/uuid", One_value (Uuid uuid)
        ; "block/title", One_value (String title)
        ; "block/name", One_value (String (String.lowercase_ascii title))
        ; "block/journal-day", One_value (Int64 (Int64.of_int day))
        ; "block/tags", One_value (ident_ref "logseq.class/Journal")
        ; "block/created-at", One_value (Int64 now)
        ; "block/updated-at", One_value (Int64 now)
        ]
    }

let ensure_today_journal db =
  let day = today_day () in
  let existing =
    datoms db Avet ~a:"block/journal-day" ~v:(Int64 (Int64.of_int day)) ()
    |> List.map (fun datom -> datom.e)
    |> List.find_opt (fun eid -> not (hidden_entity db eid))
  in
  match existing with
  | Some eid ->
    (match uuid_attr db eid "block/uuid" with
     | Some uuid -> Some (uuid, Some eid, [])
     | None -> None)
  | None ->
    let uuid = Index_store.random_uuid () in
    let title = journal_title day in
    Some (uuid, None, [ journal_entity_tx uuid title day ])

let object_number_value object_ key =
  match Js.Dict.get object_ key with
  | Some value ->
    (match Js.Json.decodeNumber value with
     | Some number ->
       let rounded = Float.round number in
       if number = rounded then Some (Int64 (Int64.of_float number)) else Some (Float number)
     | None -> None)
  | None -> None

let asset_type_of_filename filename =
  match String.rindex_opt filename '.' with
  | Some dot when dot > 0 && dot + 1 < String.length filename ->
    String.lowercase_ascii (String.sub filename (dot + 1) (String.length filename - dot - 1))
  | _ -> ""

let asset_title_of_filename filename =
  let basename =
    match String.rindex_opt filename '/' with
    | Some index -> String.sub filename (index + 1) (String.length filename - index - 1)
    | None -> filename
  in
  match String.rindex_opt basename '.' with
  | Some dot when dot > 0 -> String.sub basename 0 dot
  | _ -> basename

let valid_hex_checksum value =
  String.length value = 64
  && String.for_all (fun c -> (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) value

let asset_entity_tx db uuid title page_uuid parent_uuid asset_type size checksum =
  let now = now_ms () in
  let parent = match parent_uuid with Some value -> lookup_uuid db value | None -> None in
  let start, finish = match parent with Some parent -> child_order_bounds db parent false | None -> None, None in
  let order = Logseq_db_sync_server.Order_key.generate_key_between start finish in
  Entity
    { db_id = Some (Temp_id uuid)
    ; attrs =
        [ "block/uuid", One_value (Uuid uuid)
        ; "block/title", One_value (String title)
        ; "block/order", One_value (String order)
        ; "block/tags", One_value (ident_ref "logseq.class/Asset")
        ; "logseq.property.asset/type", One_value (String asset_type)
        ; "logseq.property.asset/size", One_value (Int64 (Int64.of_int size))
        ; "logseq.property.asset/checksum", One_value (String checksum)
        ; "logseq.property.asset/remote-metadata"
          , One_value (Map [ Keyword "checksum", String checksum; Keyword "type", String asset_type ])
        ; "block/created-at", One_value (Int64 now)
        ; "block/updated-at", One_value (Int64 now)
        ]
        @ [ "block/page", One_value (ref_to_uuid page_uuid) ]
        @ (match parent_uuid with Some value -> [ "block/parent", One_value (ref_to_uuid value) ] | None -> [])
    }

let asset_link_json db graph_id asset origin =
  match string_attr db asset "logseq.property.asset/type", uuid_attr db asset "block/uuid" with
  | Some asset_type, Some asset_uuid ->
    (match Js.Dict.get process_env "ASSET_LINK_SECRET" with
     | Some secret when secret <> "" ->
       let expires = int_of_float (Js.Date.now () /. 1000.) + 300 in
       let file = asset_uuid ^ "." ^ asset_type in
       let signature = Node_crypto.hmac_sha256_hex secret (graph_id ^ "/" ^ file ^ ":" ^ string_of_int expires) in
       let url = origin ^ "/assets/" ^ graph_id ^ "/" ^ file ^ "?expires=" ^ string_of_int expires ^ "&signature=" ^ signature in
       Some [ "url", json_string url; "expires-at", string_of_int expires ]
     | _ -> None)
  | _ -> None

let valid_text_array object_ =
  match Js.Dict.get object_ "texts" with
  | Some value ->
    (match Js.Json.decodeArray value with
     | Some values when Array.length values > 0 && Array.length values <= 100 ->
       let texts = Array.to_list values |> List.filter_map Js.Json.decodeString in
       if List.length texts = Array.length values then Some texts else None
     | _ -> None)
  | None -> None


let encrypted_asset_size size = 27 + 4 * ((size + 16 + 2) / 3)

let valid_encrypted_asset_body text size =
  let length = String.length text in
  if length <> encrypted_asset_size size then false
  else if length < 29 then false
  else
    let prefix = String.sub text 0 25 in
    let valid_prefix =
      String.sub prefix 0 5 = "[\"~b,"
      || String.length prefix = 25
         && String.sub prefix 0 4 = "[\"~b"
         && (let iv = String.sub prefix 4 16 in
             String.for_all (fun c ->
               (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')
               || (c >= '0' && c <= '9') || c = '+' || c = '/') iv)
         && String.sub prefix 20 5 = "\",\"~b"
    in
    if not valid_prefix then false
    else
      let suffix = String.sub text (length - 2) 2 in
      if suffix <> "\"]" then false
      else
        let cipher = String.sub text 25 (length - 27) in
        let first_pad = try String.index cipher '=' with Not_found -> String.length cipher in
        let data_valid =
          String.for_all (fun c ->
            (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')
            || (c >= '0' && c <= '9') || c = '+' || c = '/' || c = '=') cipher
        in
        let padding = String.length cipher - first_pad in
        data_valid
        && padding <= 2
        && String.length cipher mod 4 = 0
        && 3 * (String.length cipher / 4) - padding = size + 16

let encrypted_package_string value =
  try
    match Transit.of_string value with
    | Transit.Array [ Transit.Binary iv; Transit.Binary encrypted ] ->
      String.length iv = 12 && String.length encrypted >= 16
    | _ -> false
  with _ -> false

let valid_tree_titles json =
  let rec valid_node value =
    match Js.Json.decodeObject value with
    | Some object_ ->
      let title_valid =
        match Js.Dict.get object_ "title" with
        | Some title -> (match Js.Json.decodeString title with Some text -> encrypted_package_string text | None -> false)
        | None -> false
      in
      let children_valid =
        match Js.Dict.get object_ "children" with
        | Some children ->
          (match Js.Json.decodeArray children with
           | Some nodes -> Array.for_all valid_node nodes
           | None -> true)
        | None -> true
      in
      title_valid && children_valid
    | None -> false
  in
  valid_node json

let body_has_encrypted_title object_ key =
  match Js.Dict.get object_ key with
  | Some value -> (match Js.Json.decodeString value with Some text -> encrypted_package_string text | None -> false)
  | None -> false

let e2ee_write_valid segments target request =
  match request.Node_http.http_method, segments with
  | "POST", [ "assets" ] ->
    (match query_param target "title" with Some title -> encrypted_package_string title | None -> false)
  | "POST", [ "block-trees" ]
  | "POST", [ "capture" ]
  | "POST", [ "blocks"; _; "children" ] ->
    (match object_of_body request with
     | Some object_ ->
       (match Js.Dict.get object_ "blocks" with
        | Some blocks ->
          (match Js.Json.decodeArray blocks with
           | Some values -> Array.length values > 0 && Array.for_all valid_tree_titles values
           | None -> false)
        | None -> false)
     | None -> false)
  | method_, [ resource ] when
      method_ = "POST" && List.mem resource [ "pages"; "tags"; "properties"; "tasks" ] ->
    (match object_of_body request with
     | Some object_ ->
       body_has_encrypted_title object_ "title"
       && (resource = "tasks" || body_has_encrypted_title object_ "name")
     | None -> false)
  | "PATCH", [ resource; _id ] when List.mem resource [ "pages"; "blocks"; "tags"; "properties" ] ->
    (match object_of_body request with
     | Some object_ ->
       (match Js.Dict.get object_ "title" with
        | None -> true
        | Some _ ->
          body_has_encrypted_title object_ "title"
          && (resource = "blocks" || body_has_encrypted_title object_ "name"))
     | None -> false)
  | _ -> true

type aes_key_decode =
  | Aes_key of Node_buffer.t
  | Aes_key_wrong_length
  | Aes_key_invalid_base64

let aes_key_of_base64 value =
  let valid_base64 =
    String.length value mod 4 = 0
    && String.for_all
         (fun c ->
           (c >= 'A' && c <= 'Z')
           || (c >= 'a' && c <= 'z')
           || (c >= '0' && c <= '9')
           || c = '+' || c = '/' || c = '=')
         value
  in
  if not valid_base64 then Aes_key_invalid_base64
  else
    let key = Node_buffer.from_base64_string value in
    if Node_buffer.length key = 32 then Aes_key key else Aes_key_wrong_length

let encrypt_text key text =
  let iv = Node_crypto.random_bytes (Node_crypto.require_crypto "crypto") 12 in
  let plaintext = Node_buffer.from_string (Transit.to_string ~mode:Transit.Normal (Transit.String text)) in
  let encrypted = Node_crypto.aes_gcm_encrypt key iv plaintext in
  Transit.to_string ~mode:Transit.Normal
    (Transit.Array
       [ Transit.Binary (Node_buffer.to_binary_string iv)
       ; Transit.Binary (Node_buffer.to_binary_string encrypted)
       ])

let decrypt_text key value =
  match (try Some (Transit.of_string value) with _ -> None) with
  | None -> None
  | Some decrypted_value ->
  match decrypted_value with
  | Transit.Array [ Transit.Binary iv_binary; Transit.Binary encrypted_binary ] ->
    let iv = Node_buffer.from_binary_string iv_binary in
    let encrypted = Node_buffer.from_binary_string encrypted_binary in
    if Node_buffer.length iv <> 12 || Node_buffer.length encrypted < 16 then None
    else
      (try
         let plaintext = Node_crypto.aes_gcm_decrypt key iv encrypted in
         match Transit.of_string (Node_buffer.to_string plaintext) with
         | Transit.String text -> Some text
         | _ -> None
       with _ -> None)
  | _ -> None

let texts_json texts = "{\"texts\":" ^ json_list (List.map json_string texts) ^ "}"

let object_string_array object_ key =
  match Js.Dict.get object_ key with
  | Some value ->
    (match Js.Json.decodeArray value with
     | Some values ->
       let converted = Array.to_list values |> List.filter_map Js.Json.decodeString in
       if List.length converted = Array.length values then Some converted else None
     | None -> None)
  | None -> None

let handle_graph_requests asset_store store conn broadcast claims graph_id graph_e2ee segments target request =
  let db = Datascript.conn_db conn in
  let require_uuid value =
    match lookup_uuid db value with
    | Some eid -> Some eid
    | None -> None
  in
  match request.Node_http.http_method, segments with
  | "GET", [ "pages" ] ->
    paginated_json db target "blocks" (entity_ids db |> List.filter (fun eid -> page_entity db eid && not (hidden_entity db eid))) (block_json db 0)
  | "POST", [ "pages" ] ->
    (match object_of_body request with
     | Some object_ ->
       (match object_string object_ "title" with
        | Some title when title <> "" ->
          let encrypted_name = if graph_e2ee then object_string object_ "name" else None in
          create_page ?encrypted_name claims store broadcast title
        | _ -> error_response 400 "missing title")
     | None -> error_response 400 "missing title")
  | "GET", [ "pages"; page_id ] ->
    (match require_uuid page_id with
     | Some eid when page_entity db eid && not (hidden_entity db eid) -> response 200 (block_json db 0 eid)
     | _ -> error_response 404 "not found")
  | "PATCH", [ ("pages" | "blocks") as kind_plural; page_id ] ->
    let kind = if kind_plural = "pages" then "page" else "block" in
    (match require_uuid page_id, object_of_body request with
     | Some eid, Some object_ ->
       (match object_string object_ "title" with
        | Some title when title <> "" && entity_exists db eid ->
          let name_ops =
            if not (page_entity db eid) then []
            else if graph_e2ee then
              (match object_string object_ "name" with
               | Some name -> [ Add (Entity_id eid, "block/name", String name) ]
               | None -> [])
            else [ Add (Entity_id eid, "block/name", String (String.lowercase_ascii title)) ]
          in
          (match apply_ops claims store broadcast ([ Add (Entity_id eid, "block/title", String title); Add (Entity_id eid, "block/updated-at", Int64 (now_ms ())) ]
           @ name_ops) "semantic-update-block" with
           | None ->
             let order_field = if kind = "page" then ",\"order\":null" else "" in
             response 200 ("{\"uuid\":" ^ json_string page_id ^ ",\"kind\":" ^ json_string kind ^ ",\"title\":" ^ json_string title ^ order_field ^ "}")
           | Some message -> error_response 400 message)
        | _ -> error_response 400 ("invalid " ^ kind ^ "-id or title"))
     | _ -> error_response 400 ("invalid " ^ kind ^ "-id or title"))
  | "DELETE", [ "pages"; page_id ] | "DELETE", [ "blocks"; page_id ] ->
    (match require_uuid page_id with
     | Some eid ->
       if graph_e2ee && externally_referenced_deletion db eid then
         error_response 409 "cannot delete a referenced entity from an E2EE graph"
       else
       (match apply_ops claims store broadcast (delete_ops_for db eid) "delete-blocks" with
        | None -> Some { Node_http.status = 204; response_body = Node_http.Text ""; content_type = "application/json"; extra_headers = [] }
        | Some message -> error_response 400 message)
     | None -> error_response 404 "not found")
  | "GET", [ "blocks"; block_id ] ->
    (match require_uuid block_id with
     | Some eid when not (hidden_entity db eid) -> response 200 (block_json db 0 eid)
     | _ -> error_response 404 "not found")
  | "GET", [ "pages"; page_id; "blocks" ] ->
    (match require_uuid page_id with
     | Some page ->
       if not (page_entity db page) then error_response 400 "block is not a page"
       else
         let roots =
           reverse_refs db "block/page" page
           |> List.filter (fun eid -> ref_attr db eid "block/parent" = Some page && not (hidden_entity db eid))
         in
         paginated_json db target "blocks" roots (fun eid -> block_json ~children:true ~null_parent:true db 0 eid)
     | _ -> error_response 404 "not found")
  | "GET", [ "pages"; page_id; "references" ] ->
    (match require_uuid page_id with
     | Some page when page_entity db page && not (hidden_entity db page) ->
       paginated_indexed_json db target "references" "block/refs" page (block_json db 0)
     | _ -> error_response 404 "not found")
  | "POST", [ "block-moves" ] ->
    (match object_of_body request with
     | Some object_ ->
       (match object_string_array object_ "block-ids", object_string object_ "target-id", object_string object_ "position" with
        | Some block_ids, Some target_id, Some position when block_ids <> [] ->
          let blocks = List.filter_map require_uuid block_ids in
          let unique_count = List.length (unique blocks) in
          (match require_uuid target_id with
           | Some target when List.length blocks = List.length block_ids && unique_count = List.length blocks ->
             (match move_ops db blocks target position with
              | Some ops ->
                (match apply_ops claims store broadcast ops "move-blocks" with
                 | None ->
                   let uuids = List.filter_map (fun block -> uuid_attr db block "block/uuid") blocks in
                   response 200 ("{\"uuids\":" ^ json_list (List.map json_string uuids) ^ ",\"moved\":true}")
                 | Some message -> error_response 400 message)
              | None -> error_response 400 "invalid blocks, target, or position")
           | _ -> error_response 400 "invalid blocks, target, or position")
        | _ -> error_response 400 "invalid blocks, target, or position")
     | None -> error_response 400 "invalid body")
  | "POST", [ "block-trees" ] ->
    (match object_of_body request with
     | Some object_ ->
       (match object_string object_ "target-id" with
        | Some target_id ->
          (match require_uuid target_id with
           | Some target ->
             let nodes = match Js.Dict.get object_ "blocks" with Some value -> Js.Json.decodeArray value | None -> None in
             let position = match object_string object_ "position" with Some value -> value | None -> "append" in
             (match nodes with
              | Some values when Array.length values > 0 && (position = "append" || position = "prepend") ->
                let target_uuid = Option.value ~default:"" (uuid_attr db target "block/uuid") in
                let page_uuid = block_page_uuid db target in
                (match build_tree_ops db target_uuid (Some target) page_uuid (Array.to_list values) (position = "prepend") with
                 | Some (ops, outputs) ->
                   (match apply_ops claims store broadcast ops "insert-block-tree" with
                    | None -> response 201 ("{\"blocks\":" ^ json_list outputs ^ "}")
                    | Some message -> error_response 400 message)
                 | None -> error_response 400 "invalid target or blocks")
              | _ -> error_response 400 "invalid target or blocks")
           | None -> error_response 400 "invalid target or blocks")
        | None -> error_response 400 "invalid target or blocks")
     | None -> error_response 400 "invalid body")
  | "POST", [ "blocks"; block_id; "children" ] ->
    (match require_uuid block_id, object_of_body request with
     | Some parent, Some object_ ->
       let nodes =
         match Js.Dict.get object_ "blocks" with
         | Some value -> Js.Json.decodeArray value
         | None -> None
       in
       let position = object_string object_ "position" in
       (match nodes, position with
        | Some values, Some position when Array.length values > 0 && (position = "append" || position = "prepend") ->
          let parent_uuid = Option.value ~default:"" (uuid_attr db parent "block/uuid") in
          let page_uuid = block_page_uuid db parent in
          (match build_tree_ops db parent_uuid (Some parent) page_uuid (Array.to_list values) (position = "prepend") with
           | Some (ops, outputs) ->
             (match apply_ops claims store broadcast ops "semantic-insert-children" with
              | None -> response 201 ("{\"blocks\":" ^ json_list outputs ^ "}")
              | Some message -> error_response 400 message)
           | None -> error_response 400 "invalid target, position, or blocks")
        | _ -> error_response 400 "invalid target, position, or blocks")
     | None, _ -> error_response 404 "not found"
     | _ -> error_response 400 "invalid body")

  | "PUT", [ "blocks"; block_id; "properties"; property_id ] ->
    (match require_uuid block_id, resolve_mutable_property db graph_e2ee property_id, object_of_body request with
     | Some block, Some property_ident, Some object_ ->
       (match Js.Dict.get object_ "value", resolve_entity_selector db property_id with
        | Some value, Some property_eid ->
          (match prepare_property_values db block property_eid property_ident value with
           | Some (value_ops, values) when values <> [] ->
             let ops = value_ops @ set_property_ops db block property_eid property_ident values in
             if ops = [] then error_response 400 "invalid property value"
             else
               (match apply_ops claims store broadcast ops "save-block" with
                | None -> response 200 "{\"updated\":true}"
                | Some message -> error_response 400 message)
           | _ -> error_response 400 "property value must resolve to an existing entity by UUID, ident, or title")
        | None, _ -> error_response 400 "missing property value"
        | _, None -> error_response 400 "property not found")
     | None, _, _ -> error_response 400 "block not found"
     | _, None, _ -> error_response 400 "property not found"
     | _ -> error_response 400 "invalid body")
  | "DELETE", [ "blocks"; block_id; "properties"; property_id ] ->
    (match require_uuid block_id, resolve_mutable_property db graph_e2ee property_id with
     | Some block, Some property_ident ->
       (match apply_ops claims store broadcast [ RetractAttr (Entity_id block, property_ident) ] "save-block" with
        | None -> Some { Node_http.status = 204; response_body = Node_http.Text ""; content_type = "application/json"; extra_headers = [] }
        | Some message -> error_response 400 message)
     | None, _ -> error_response 400 "block not found"
     | _, None -> error_response 400 "property not found")
  | "POST", [ "block-properties"; "batch-set" ] ->
    (match object_of_body request with
     | Some object_ ->
       let reset_existing =
         match Js.Dict.get object_ "isResetExistingValues" with
         | Some value -> (match Js.Json.decodeBoolean value with Some flag -> flag | None -> false)
         | None -> false
       in
       (match Js.Dict.get object_ "entries" with
        | Some entries_json ->
          (match Js.Json.decodeArray entries_json with
           | Some entries when Array.length entries > 0 ->
             let resolved =
               Array.to_list entries
               |> List.map (fun entry ->
                    match object_of_json entry with
                    | Some entry_object ->
                      let block_id = object_string entry_object "block-id" in
                      let property_id = object_string entry_object "property-id" in
                      (match block_id, property_id, Js.Dict.get entry_object "value" with
                       | Some block_id, Some property_id, Some value ->
                         (match require_uuid block_id, resolve_mutable_property db graph_e2ee property_id, resolve_entity_selector db property_id with
                          | Some block, Some property_ident, Some property_eid ->
                            (match prepare_property_values db block property_eid property_ident value with
                             | Some (value_ops, values) when values <> [] ->
                               let ops = value_ops @ set_property_ops ~reset_existing:reset_existing db block property_eid property_ident values in
                               if ops = [] then None else Some ops
                             | _ -> None)
                          | _ -> None)
                       | _ -> None)
                    | None -> None)
             in
             if List.exists Option.is_none resolved then error_response 400 "invalid batch property entry"
             else
               let groups = List.filter_map (fun value -> value) resolved in
               let ops = List.concat groups in
               (match apply_ops claims store broadcast ops "batch-set-property" with
                | None -> response 200 ("{\"updated\":" ^ string_of_int (List.length groups) ^ "}")
                | Some message -> error_response 400 message)
           | _ -> error_response 400 "invalid batch property entry")
        | None -> error_response 400 "invalid batch property entry")
     | None -> error_response 400 "invalid body")
  | "POST", [ "block-properties"; "batch-delete" ] ->
    (match object_of_body request with
     | Some object_ ->
       (match Js.Dict.get object_ "entries" with
        | Some entries_json ->
          (match Js.Json.decodeArray entries_json with
           | Some entries when Array.length entries > 0 ->
             let resolved =
               Array.to_list entries
               |> List.map (fun entry ->
                    match object_of_json entry with
                    | Some entry_object ->
                      (match object_string entry_object "block-id", object_string entry_object "property-id" with
                       | Some block_id, Some property_id ->
                         (match require_uuid block_id, resolve_mutable_property db graph_e2ee property_id with
                          | Some block, Some property_ident -> Some (block, property_ident)
                          | _ -> None)
                       | _ -> None)
                    | None -> None)
             in
             if List.exists Option.is_none resolved then error_response 400 "invalid batch property entry"
             else
               let entries = List.filter_map (fun value -> value) resolved in
               let ops = List.map (fun (block, property_ident) -> RetractAttr (Entity_id block, property_ident)) entries in
               (match apply_ops claims store broadcast ops "batch-remove-property" with
                | None -> response 200 ("{\"deleted\":" ^ string_of_int (List.length entries) ^ "}")
                | Some message -> error_response 400 message)
           | _ -> error_response 400 "invalid batch property entry")
        | None -> error_response 400 "invalid batch property entry")
     | None -> error_response 400 "invalid body")
  | "POST", [ "e2ee"; "encrypt" ] ->
    if not graph_e2ee then error_response 400 "operation requires an E2EE graph" else
    (match object_of_body request with
     | Some object_ ->
       (match valid_text_array object_, object_string object_ "key" with
        | None, _ -> error_response 400 "invalid texts"
        | _, None -> error_response 400 "invalid key"
        | Some texts, Some key_value ->
          (match aes_key_of_base64 key_value with
           | Aes_key_invalid_base64 -> error_response 400 "The string to be decoded is not correctly encoded."
           | Aes_key_wrong_length -> error_response 400 "key must be a 256-bit graph AES key"
           | Aes_key key ->
             (try response 200 (texts_json (List.map (encrypt_text key) texts))
              with error -> error_response 400 (Printexc.to_string error))))
     | None -> error_response 400 "invalid texts")
  | "POST", [ "e2ee"; "decrypt" ] ->
    if not graph_e2ee then error_response 400 "operation requires an E2EE graph" else
    (match object_of_body request with
     | Some object_ ->
       (match valid_text_array object_, object_string object_ "key" with
        | None, _ | _, None -> error_response 400 "invalid key or texts"
        | Some texts, Some key_value ->
          (match aes_key_of_base64 key_value with
           | Aes_key_invalid_base64 | Aes_key_wrong_length -> error_response 400 "decrypt failed"
           | Aes_key key ->
             let decrypted = List.map (decrypt_text key) texts in
             if List.exists Option.is_none decrypted then error_response 400 "decrypt failed"
             else response 200 (texts_json (List.filter_map (fun value -> value) decrypted))))
     | None -> error_response 400 "invalid key or texts")
  | "POST", [ "capture" ] ->
    (match object_of_body request with
     | Some object_ ->
       (match Js.Dict.get object_ "blocks" with
        | Some blocks_json ->
          (match Js.Json.decodeArray blocks_json with
           | Some nodes when Array.length nodes > 0 ->
             (match ensure_today_journal db with
              | Some (page_uuid, page_eid, page_ops) ->
                (match build_tree_ops db page_uuid page_eid (Some page_uuid) (Array.to_list nodes) false with
                 | Some (tree_ops, outputs) ->
                   (match apply_ops claims store broadcast (page_ops @ tree_ops) "capture" with
                    | None -> response 201 ("{\"page-id\":" ^ json_string page_uuid ^ ",\"blocks\":" ^ json_list outputs ^ "}")
                    | Some message -> error_response 400 message)
                 | None -> error_response 400 "invalid capture block identities")
              | None -> error_response 400 "invalid capture block identities")
           | _ -> error_response 400 "missing blocks")
        | None -> error_response 400 "missing blocks")
     | None -> error_response 400 "invalid body")
  | "POST", [ "tasks" ] ->
    (match object_of_body request with
     | Some object_ ->
       let title = object_string object_ "title" in
       let status = match object_string object_ "status" with Some value -> value | None -> "todo" in
       let status_choice = resolve_property_choice db "logseq.property/status" status in
       let priority_choice =
         match object_string object_ "priority" with
         | Some priority -> resolve_property_choice db "logseq.property/priority" priority
         | None -> Some None
       in
       let target_info =
         match object_string object_ "page-id" with
         | Some page_id ->
           (match require_uuid page_id with
            | Some eid when page_entity db eid -> Some (page_id, Some eid, [])
            | _ -> None)
         | None -> ensure_today_journal db
       in
       (match title, status_choice, priority_choice, target_info with
        | None, _, _, _ -> error_response 400 "missing task title"
        | Some "", _, _, _ -> error_response 400 "missing task title"
        | _, None, _, _ -> error_response 400 "invalid task status"
        | _, Some None, _, _ -> error_response 400 "invalid task status"
        | _, _, None, _ -> error_response 400 "invalid task priority"
        | _, _, _, None -> error_response 400 "invalid task page-id"
        | Some _, Some (Some status_choice), Some priority_choice, Some (page_uuid, page_eid, page_ops) ->
          let task_uuid =
            match object_string object_ "uuid" with
            | Some uuid when valid_uuid_string uuid -> uuid
            | _ -> Index_store.random_uuid ()
          in
          Js.Dict.set object_ "uuid" (Js.Json.string task_uuid);
          let node = Js.Json.object_ object_ in
          (match build_tree_ops db page_uuid page_eid (Some page_uuid) [ node ] false with
           | Some (tree_ops, _outputs) ->
             let task_ref = Lookup_ref ("block/uuid", Uuid task_uuid) in
             (match Datascript.entid db "db/ident" (Keyword "logseq.class/Task") with
              | Some task_class ->
                let property_ops =
                  [ Add (task_ref, "block/tags", Ref task_class)
                  ; Add (task_ref, "logseq.property/status", Ref status_choice)
                  ]
                  @ (match priority_choice with Some choice -> [ Add (task_ref, "logseq.property/priority", Ref choice) ] | None -> [])
                  @ (match object_number_value object_ "scheduled" with Some value -> [ Add (task_ref, "logseq.property/scheduled", value) ] | None -> [])
                  @ (match object_number_value object_ "deadline" with Some value -> [ Add (task_ref, "logseq.property/deadline", value) ] | None -> [])
                in
                (match apply_ops claims store broadcast (page_ops @ tree_ops @ property_ops) "create-task" with
                 | None ->
                   let fresh = Datascript.conn_db conn in
                   (match lookup_uuid fresh task_uuid with
                    | Some task -> response 201 (task_json fresh task)
                    | None -> error_response 400 "invalid task page-id")
                 | Some message -> error_response 400 message)
              | None -> error_response 400 "invalid task status")
           | None -> error_response 400 "invalid task page-id"))
     | None -> error_response 400 "invalid body")
  | "POST", [ "tags" ] ->
    (match object_of_body request with
     | Some object_ ->
       (match object_string object_ "title" with
        | Some title when title <> "" ->
          let encrypted_name = if graph_e2ee then object_string object_ "name" else None in
          let uuid, _, tx = create_tag_tx ?encrypted_name db title in
          (match apply_ops claims store broadcast [ tx ] "semantic-create-tag" with
           | None -> response 201 ("{\"uuid\":" ^ json_string uuid ^ ",\"title\":" ^ json_string title ^ "}")
           | Some message -> error_response 400 message)
        | _ -> error_response 400 "missing title")
     | None -> error_response 400 "invalid body")
  | "GET", [ "tags"; tag_id ] ->
    (match require_uuid tag_id with
     | Some eid when tag_entity db eid && not (hidden_entity db eid) -> response 200 (tag_json db eid)
     | _ -> error_response 404 "not found")
  | "PATCH", [ "tags"; tag_id ] ->
    (match require_uuid tag_id, object_of_body request with
     | Some eid, Some object_ when tag_entity db eid ->
       (match object_string object_ "title" with
        | Some title when title <> "" ->
          (match apply_ops claims store broadcast [ Add (Entity_id eid, "block/title", String title); Add (Entity_id eid, "block/name", String (String.lowercase_ascii title)); Add (Entity_id eid, "block/updated-at", Int64 (now_ms ())) ] "semantic-update-tag" with
           | None ->
             let ident = match first_value db eid "db/ident" with Some (Keyword value) -> json_string value | _ -> "null" in
             response 200 ("{\"uuid\":" ^ json_string tag_id ^ ",\"ident\":" ^ ident ^ ",\"title\":" ^ json_string title ^ "}")
           | Some message -> error_response 400 message)
        | _ -> error_response 400 "invalid tag-id or title")
     | None, _ -> error_response 404 "not found"
     | _ -> error_response 400 "invalid body")
  | "DELETE", [ "tags"; tag_id ] ->
    (match require_uuid tag_id with
     | Some eid when tag_entity db eid ->
       (match apply_ops claims store broadcast (delete_ops_for db eid) "delete-page" with
        | None -> Some { Node_http.status = 204; response_body = Node_http.Text ""; content_type = "application/json"; extra_headers = [] }
        | Some message -> error_response 400 message)
     | _ -> error_response 404 "not found")
  | "GET", [ "tags"; tag_id; "objects" ] ->
    (match require_uuid tag_id with
     | Some tag when tag_entity db tag -> paginated_json db target "objects" (reverse_refs db "block/tags" tag |> List.filter (fun eid -> not (hidden_entity db eid))) (block_json db 0)
     | _ -> error_response 404 "not found")
  | "GET", [ "tags" ] ->
    paginated_json db target "tags" (entity_ids db |> List.filter (fun eid -> tag_entity db eid && not (hidden_entity db eid))) (tag_json db)
  | "POST", [ "properties" ] ->
    (match object_of_body request with
     | Some object_ ->
       (match object_string object_ "title" with
        | Some title when title <> "" ->
          let property_type = match object_string object_ "type" with Some value -> value | None -> "default" in
          let cardinality = match object_string object_ "cardinality" with Some value -> value | None -> "db.cardinality/one" in
          if not (valid_property_type property_type && valid_cardinality cardinality) then error_response 400 "invalid property schema"
          else
            let encrypted_name = if graph_e2ee then object_string object_ "name" else None in
            let uuid, ident, tx = create_property_tx ?encrypted_name db title property_type cardinality in
            (match apply_ops claims store broadcast [ tx ] "upsert-property" with
             | None -> response 201 ("{\"uuid\":" ^ json_string uuid ^ ",\"ident\":" ^ json_string ident ^ ",\"title\":" ^ json_string title ^ ",\"type\":" ^ json_string property_type ^ ",\"cardinality\":" ^ json_string (keyword_name (normalized_cardinality cardinality)) ^ "}")
             | Some message -> error_response 400 message)
        | _ -> error_response 400 "invalid property schema")
     | None -> error_response 400 "invalid body")
  | "GET", [ "properties"; property_id ] ->
    (match resolve_entity_selector db property_id with
     | Some eid when property_entity db eid && not (hidden_entity db eid) -> response 200 (property_json db eid)
     | _ -> error_response 404 "not found")
  | "PATCH", [ "properties"; property_id ] ->
    (match resolve_entity_selector db property_id, object_of_body request with
     | Some eid, Some object_ when property_entity db eid ->
       let updates = ref [] in
       let invalid = ref false in
       (match object_string object_ "title" with
        | Some title when title <> "" ->
          updates := !updates @ [ Add (Entity_id eid, "block/title", String title); Add (Entity_id eid, "block/name", String (String.lowercase_ascii title)) ]
        | Some _ -> invalid := true
        | None -> ());
       (match object_string object_ "type" with
        | Some value when valid_property_type value -> updates := !updates @ [ Add (Entity_id eid, "logseq.property/type", Keyword value) ]
        | Some _ -> invalid := true
        | None -> ());
       (match object_string object_ "cardinality" with
        | Some value when valid_cardinality value -> updates := !updates @ [ Add (Entity_id eid, "db/cardinality", Keyword (normalized_cardinality value)) ]
        | Some _ -> invalid := true
        | None -> ());
       if !invalid || !updates = [] then error_response 400 "invalid property-id or update"
       else
         (match apply_ops claims store broadcast (!updates @ [ Add (Entity_id eid, "block/updated-at", Int64 (now_ms ())) ]) "upsert-property" with
          | None -> response 200 (property_json db eid)
          | Some message -> error_response 400 message)
     | None, _ -> error_response 404 "not found"
     | _ -> error_response 400 "invalid body")
  | "DELETE", [ "properties"; property_id ] ->
    (match resolve_entity_selector db property_id with
     | Some eid when property_entity db eid ->
       (match apply_ops claims store broadcast (delete_ops_for db eid) "delete-page" with
        | None -> Some { Node_http.status = 204; response_body = Node_http.Text ""; content_type = "application/json"; extra_headers = [] }
        | Some message -> error_response 400 message)
     | _ -> error_response 404 "not found")
  | "GET", [ "properties" ] ->
    paginated_json db target "properties" (entity_ids db |> List.filter (fun eid -> property_entity db eid && not (hidden_entity db eid))) (property_json db)
  | "POST", [ "assets" ] ->
    let file_name = query_param target "file-name" in
    let asset_type = match file_name with Some value -> asset_type_of_filename value | None -> "" in
    let size =
      match query_param target "size" with
      | Some raw -> (match int_of_string_opt raw with Some value when value >= 0 -> Some value | _ -> None)
      | None -> None
    in
    let checksum = match query_param target "checksum" with Some value -> Some (String.lowercase_ascii value) | None -> None in
    let encoding = query_param target "encoding" in
    let page_id = query_param target "page-id" in
    let target_info =
      match page_id with
      | Some page_id ->
        (match require_uuid page_id with
         | Some page when page_entity db page -> Some (page_id, Some page, [])
         | _ -> None)
      | None -> ensure_today_journal db
    in
    (match file_name, size, checksum, encoding, target_info with
     | Some file_name, _, _, _, _ when file_name = "" || asset_type = "" -> error_response 400 "invalid asset file-name"
     | None, _, _, _, _ -> error_response 400 "invalid asset file-name"
     | _, None, _, _, _ -> error_response 400 "invalid asset size"
     | _, Some size, _, _, _ when size > 200 * 1024 * 1024 -> error_response 413 "asset too large"
     | _, _, Some checksum, _, _ when not (valid_hex_checksum checksum) -> error_response 400 "invalid asset checksum"
     | _, _, None, _, _ -> error_response 400 "invalid asset checksum"
     | _, _, _, Some encoding, _ when encoding <> "base64" -> error_response 400 "invalid asset encoding"
     | _, _, _, _, None -> error_response 400 "invalid asset page-id"
     | Some file_name, Some size, Some checksum, encoding, Some (page_uuid, _page_eid, page_ops) ->
       if datoms db Avet ~a:"logseq.property.asset/checksum" ~v:(String checksum) () <> [] then
         error_response 409 "asset checksum already exists"
       else
         let asset_uuid = Index_store.random_uuid () in
         let title = match query_param target "title" with Some value -> value | None -> asset_title_of_filename file_name in
         let body =
           match encoding with
           | Some "base64" ->
             let text = Node_buffer.to_string request.Node_http.body in
             let compact = Buffer.create (String.length text) in
             String.iter (fun c -> if c <> ' ' && c <> '\n' && c <> '\r' && c <> '\t' then Buffer.add_char compact c) text;
             Node_buffer.from_base64_string (Buffer.contents compact)
           | _ -> request.body
         in
        let finish_upload () =
          let tx = asset_entity_tx db asset_uuid title page_uuid (Some page_uuid) asset_type size checksum in
          (match apply_ops claims store broadcast (page_ops @ [ tx ]) "create-asset" with
           | None ->
             let content_type = match Js.Dict.get request.headers "content-type" with Some value -> value | None -> "application/octet-stream" in
             Asset_store.put asset_store ~key:(graph_id ^ "/" ^ asset_uuid ^ "." ^ asset_type) ~body ~content_type ~checksum ~asset_type;
             let fresh = Datascript.conn_db conn in
             (match lookup_uuid fresh asset_uuid with
              | Some asset -> response 201 (asset_json fresh asset)
              | None -> error_response 500 "asset upload failed")
           | Some message -> error_response 400 message)
        in
        if graph_e2ee then
          (if valid_encrypted_asset_body (Node_buffer.to_string body) size then
            finish_upload ()
          else error_response 400 "invalid encrypted asset body")
        else if Node_buffer.length body <> size then error_response 500 "asset upload failed"
        else finish_upload ())
  | "GET", [ "assets"; asset_block_id ] ->
    (match require_uuid asset_block_id with
     | Some asset when asset_entity db asset && not (hidden_entity db asset) ->
       let host = match Js.Dict.get request.headers "host" with Some value -> value | None -> "127.0.0.1" in
       (match asset_link_json db graph_id asset ("http://" ^ host) with
        | Some fields -> response 200 (json_insert_fields (asset_json db asset) fields)
        | None -> error_response 500 "missing ASSET_LINK_SECRET")
     | Some _ -> error_response 400 "block is not an asset"
     | None -> error_response 404 "not found")
  | "GET", [ "assets" ] ->
    paginated_json db target "assets" (entity_ids db |> List.filter (fun eid -> asset_entity db eid && not (hidden_entity db eid))) (asset_json db)
  | "GET", [ "tasks" ] ->
    let status_choice =
      match query_param target "status" with
      | Some status -> resolve_property_choice db "logseq.property/status" status
      | None -> Some None
    in
    let priority_choice =
      match query_param target "priority" with
      | Some priority -> resolve_property_choice db "logseq.property/priority" priority
      | None -> Some None
    in
    (match status_choice, priority_choice with
     | None, _ -> error_response 400 "invalid task status"
     | _, None -> error_response 400 "invalid task priority"
     | Some status_choice, Some priority_choice ->
       let content = match query_param target "content" with Some value -> Some (String.lowercase_ascii value) | None -> None in
       let entity_filter eid =
         (match status_choice with
          | Some choice -> ref_attr db eid "logseq.property/status" = Some choice
          | None -> true)
         && (match priority_choice with
             | Some choice -> ref_attr db eid "logseq.property/priority" = Some choice
             | None -> true)
         && (match content with
             | Some needle -> (match string_attr db eid "block/title" with Some title -> Graph_store.string_contains (String.lowercase_ascii title) needle | None -> false)
             | None -> true)
       in
       (match Datascript.entid db "db/ident" (Keyword "logseq.class/Task") with
        | Some task_class -> paginated_indexed_json ~entity_filter db target "tasks" "block/tags" task_class (task_json db)
        | None -> paginated_indexed_json ~entity_filter db target "tasks" "block/tags" (-1) (task_json db)))
  | "GET", [ "search" ] ->
    (match query_param target "q" with
     | Some query when query <> "" ->
       let needle = String.lowercase_ascii query in
       let enabled =
         match query_param target "types" with
         | Some types -> String.split_on_char ',' types
         | None -> [ "blocks"; "tags"; "properties"; "assets" ]
       in
       let resource_enabled eid =
         match block_kind db eid with
         | "tag" -> List.mem "tags" enabled
         | "property" -> List.mem "properties" enabled
         | "asset" -> List.mem "assets" enabled
         | _ -> List.mem "blocks" enabled
       in
       let matches =
         entity_ids db
         |> List.filter (fun eid ->
              (not (hidden_entity db eid))
              && resource_enabled eid
              && (match string_attr db eid "block/title" with
                  | Some title -> Graph_store.string_contains (String.lowercase_ascii title) needle
                  | None -> false))
       in
       paginated_json db target "results" matches (search_result_json db)
     | _ -> error_response 400 "missing q")

  | _ ->
    ignore asset_store; ignore claims; ignore graph_id;
    None


let percent_decode value =
  let buffer = Buffer.create (String.length value) in
  let rec loop index =
    if index < String.length value then begin
      if value.[index] = '%' && index + 2 < String.length value then
        (match int_of_string_opt ("0x" ^ String.sub value (index + 1) 2) with
         | Some code -> Buffer.add_char buffer (Char.chr code); loop (index + 3)
         | None -> Buffer.add_char buffer value.[index]; loop (index + 1))
      else begin
        Buffer.add_char buffer (if value.[index] = '+' then ' ' else value.[index]);
        loop (index + 1)
      end
    end
  in
  loop 0;
  Buffer.contents buffer

let path_segments path = String.split_on_char '/' path |> List.filter (fun value -> value <> "") |> List.map percent_decode

let handle asset_store store conn broadcast claims graph_id graph_e2ee target request =
  let path = match String.index_opt target '?' with Some index -> String.sub target 0 index | None -> target in
  match path_segments path with
  | "api" :: "v1" :: "graphs" :: rest ->
    let scope_ok =
      match claims.Auth.scope, request.Node_http.http_method with
      | Some scope, "GET" -> scope = "logseq/read" || Graph_store.string_contains scope "logseq/read"
      | Some scope, _ -> scope = "logseq/write" || Graph_store.string_contains scope "logseq/write"
      | None, _ -> true
    in
    if not scope_ok then error_response 403 "forbidden"
    else
      (match rest with
       | request_graph_id :: segments when request_graph_id = graph_id ->
         if graph_e2ee && not (e2ee_write_valid segments target request) then
           error_response 400 "content must be an encrypted package on e2ee graphs"
         else
           handle_graph_requests asset_store store conn broadcast claims graph_id graph_e2ee segments target request
       | _ -> None)
  | _ -> None
