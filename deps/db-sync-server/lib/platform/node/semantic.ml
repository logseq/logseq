open Datascript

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

let asset_entity db eid = Option.is_some (string_attr db eid "logseq.property.asset/type")
let property_entity db eid = has_class db eid "logseq.class/Property"
let tag_entity db eid = has_class db eid "logseq.class/Tag"
let page_entity db eid = Option.is_some (string_attr db eid "block/name") || Option.is_some (number_attr db eid "block/journal-day") || has_class db eid "logseq.class/Page" || has_class db eid "logseq.class/Journal"

let block_kind db eid =
  if asset_entity db eid then "asset"
  else if property_entity db eid then "property"
  else if tag_entity db eid then "tag"
  else if page_entity db eid then "page"
  else "block"

let json_number value = if Float.is_integer value then Printf.sprintf "%.0f" value else string_of_float value

let rec block_json ?(children=false) db depth eid =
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
    | Some parent -> fields @ [ "parent-id", (match uuid_attr db parent "block/uuid" with Some value -> json_string value | None -> "null") ]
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
      |> List.filter (fun child -> uuid_attr db child "block/uuid" <> None)
      |> sort_entities db
      |> List.map (block_json ~children:true db (depth + 1))
    else []
  in
  let fields = if child_values = [] then fields else fields @ [ "children", "[" ^ String.concat "," child_values ^ "]" ] in
  "{" ^ String.concat "," (List.map (fun (key, value) -> json_string key ^ ":" ^ value) fields) ^ "}"

and sort_entities db entities =
  let key eid =
    (Option.value ~default:"" (string_attr db eid "block/order"),
     String.lowercase_ascii (Option.value ~default:"" (string_attr db eid "block/title")),
     Option.value ~default:"" (uuid_attr db eid "block/uuid"))
  in
  List.stable_sort (fun left right -> compare (key left) (key right)) entities

let json_list values = "[" ^ String.concat "," values ^ "]"

let paginated_json db target key entities json_of =
  let limit =
    match query_param target "limit" with
    | None -> Some 50
    | Some raw -> (match int_of_string_opt raw with Some value when value > 0 -> Some (min value 200) | _ -> None)
  in
  let valid_time raw =
    match raw with
    | None -> true
    | Some value -> (match int_of_string_opt value with Some _ -> true | None -> false)
  in
  let time_value key =
    match query_param target key with
    | Some value -> int_of_string_opt value
    | None -> None
  in
  let after_time_filters eid =
    let created_after = time_value "created-after" in
    let updated_after = time_value "updated-after" in
    (match created_after with
     | Some cutoff -> (match number_attr db eid "block/created-at" with Some value -> value > float_of_int cutoff | None -> false)
     | None -> true)
    && (match updated_after with
        | Some cutoff -> (match number_attr db eid "block/updated-at" with Some value -> value > float_of_int cutoff | None -> false)
        | None -> true)
  in
  let cursor =
    match query_param target "cursor" with
    | None -> Some 0
    | Some raw ->
      (try
         let decoded = Node_buffer.to_string (Node_buffer.from_base64_string raw) in
         match int_of_string_opt decoded with
         | Some index when index >= 0 -> Some index
         | _ -> None
       with _ -> None)
  in
  match limit, cursor with
  | None, _ -> error_response 400 "invalid limit"
  | _, None -> error_response 400 "invalid cursor"
  | _ when not (valid_time (query_param target "created-after") && valid_time (query_param target "updated-after")) ->
    error_response 400 "invalid time filter"
  | Some limit, Some cursor ->
    let items = entities |> List.filter after_time_filters |> sort_entities db in
    let rec drop n values = if n <= 0 then values else match values with [] -> [] | _ :: rest -> drop (n - 1) rest in
    let remaining = drop cursor items in
    let selected = List.filteri (fun index _ -> index < limit) remaining in
    let more = List.length remaining > limit in
    let next_cursor = if more then ",\"next-cursor\":" ^ json_string (Node_buffer.to_base64 (Node_buffer.from_string (string_of_int (cursor + limit)))) else "" in
    response 200 ("{" ^ json_string key ^ ":" ^ json_list (List.map json_of selected) ^ next_cursor ^ "}")

let tag_json db eid =
  "{"
  ^ "\"uuid\":" ^ (match uuid_attr db eid "block/uuid" with Some value -> json_string value | None -> "null")
  ^ ",\"ident\":" ^ (match first_value db eid "db/ident" with Some (Keyword value) -> json_string value | _ -> "null")
  ^ ",\"title\":" ^ (match string_attr db eid "block/title" with Some value -> json_string value | None -> "null")
  ^ "}"

let property_json db eid =
  "{"
  ^ "\"uuid\":" ^ (match uuid_attr db eid "block/uuid" with Some value -> json_string value | None -> "null")
  ^ ",\"ident\":" ^ (match first_value db eid "db/ident" with Some (Keyword value) -> json_string value | _ -> "null")
  ^ ",\"title\":" ^ (match string_attr db eid "block/title" with Some value -> json_string value | None -> "null")
  ^ ",\"type\":" ^ (match first_value db eid "logseq.property/type" with Some (Keyword value) -> json_string value | Some (String value) -> json_string value | _ -> "null")
  ^ ",\"cardinality\":" ^ (match first_value db eid "db/cardinality" with Some (Keyword value) -> json_string value | Some (String value) -> json_string value | _ -> "null")
  ^ "}"

let asset_json db eid =
  "{"
  ^ "\"uuid\":" ^ (match uuid_attr db eid "block/uuid" with Some value -> json_string value | None -> "null")
  ^ ",\"title\":" ^ (match string_attr db eid "block/title" with Some value -> json_string value | None -> "null")
  ^ ",\"type\":" ^ (match string_attr db eid "logseq.property.asset/type" with Some value -> json_string value | None -> "null")
  ^ ",\"size\":" ^ (match number_attr db eid "logseq.property.asset/size" with Some value -> json_number value | None -> "null")
  ^ ",\"checksum\":" ^ (match string_attr db eid "logseq.property.asset/checksum" with Some value -> json_string value | None -> "null")
  ^ "}"

let now_ms () = Int64.of_float (Js.Date.now ())

let ref_to_uuid uuid = Ref_to (Lookup_ref ("block/uuid", Uuid uuid))

let block_entity_tx uuid title page_uuid parent_uuid order =
  let now = now_ms () in
  Entity
    { db_id = Some (Temp_id uuid)
    ; attrs =
        [ "block/uuid", One_value (Uuid uuid)
        ; "block/title", One_value (String title)
        ; "block/order", One_value (String order)
        ; "block/created-at", One_value (Int64 now)
        ; "block/updated-at", One_value (Int64 now)
        ]
        @ (match page_uuid with Some value -> [ "block/page", One_value (ref_to_uuid value) ] | None -> [])
        @ (match parent_uuid with Some value -> [ "block/parent", One_value (ref_to_uuid value) ] | None -> [])
    }

let apply_ops store broadcast ops outliner_op =
  let conn = Graph_store.conn store in
  let db_before = Datascript.conn_db conn in
  let entry = { Tx_payload.tx = ""; tx_id = None; outliner_op = Some outliner_op } in
  try
    ignore (Tx_pipeline.apply_tx_ops store conn entry db_before ops);
    broadcast ();
    None
  with
  | Tx_pipeline.Entry_apply_failed (error, _) -> Some (Printexc.to_string error)
  | error -> Some (Printexc.to_string error)

let create_page store broadcast title =
  let uuid = Index_store.random_uuid () in
  let now = now_ms () in
  let lower = String.lowercase_ascii title in
  apply_ops store broadcast
    [ Entity
        { db_id = Some (Temp_id uuid)
        ; attrs =
            [ "block/uuid", One_value (Uuid uuid)
            ; "block/title", One_value (String title)
            ; "block/name", One_value (String lower)
            ; "block/created-at", One_value (Int64 now)
            ; "block/updated-at", One_value (Int64 now)
            ]
        } ]
    "semantic-create-page"
  |> Option.map (fun message -> error_response 400 message)
  |> Option.value ~default:(response 201 ("{" ^ "\"uuid\":" ^ json_string uuid ^ ",\"kind\":\"page\",\"title\":" ^ json_string title ^ "}"))


let random_ident_suffix () =
  let alphabet = "_-0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ" in
  let hex = Node_crypto.random_hex 8 in
  String.init 8 (fun index ->
    let byte = int_of_string ("0x" ^ String.sub hex (index * 2) 2) in
    alphabet.[byte land 63])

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

let create_tag_tx db title =
  let uuid = Index_store.random_uuid () in
  let ident = create_ident db "user.class" title in
  let now = now_ms () in
  uuid, ident,
  Entity
    { db_id = Some (Temp_id uuid)
    ; attrs =
        [ "db/ident", One_value (Keyword ident)
        ; "block/uuid", One_value (Uuid uuid)
        ; "block/title", One_value (String title)
        ; "block/name", One_value (String (String.lowercase_ascii title))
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

let create_property_tx db title property_type cardinality =
  let uuid = Index_store.random_uuid () in
  let ident = create_ident db "user.property" title in
  let now = now_ms () in
  let cardinality = normalized_cardinality cardinality in
  uuid, ident,
  Entity
    { db_id = Some (Temp_id uuid)
    ; attrs =
        [ "db/ident", One_value (Keyword ident)
        ; "block/uuid", One_value (Uuid uuid)
        ; "block/title", One_value (String title)
        ; "block/name", One_value (String (String.lowercase_ascii title))
        ; "block/tags", class_tag_values "logseq.class/Property"
        ; "logseq.property/type", One_value (Keyword property_type)
        ; "db/index", One_value (Bool true)
        ; "db/cardinality", One_value (Keyword cardinality)
        ; "block/order", One_value (String "a0")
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

let datascript_value_of_json db property_ident is_ref value =
  let scalar value =
    if is_ref then
      match Js.Json.decodeString value with
      | Some text -> resolve_ref_value db property_ident text
      | None -> None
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

let set_property_ops db block property_eid property_ident values =
  let retract_existing = [ RetractAttr (Entity_id block, property_ident) ] in
  let adds = List.map (fun value -> Add (Entity_id block, property_ident, value)) values in
  if property_many db property_eid then retract_existing @ adds
  else match values with
    | [ value ] -> retract_existing @ [ Add (Entity_id block, property_ident, value) ]
    | _ -> []

let object_of_json value =
  match Js.Json.classify value with
  | Js.Json.JSONObject object_ -> Some object_
  | _ -> None

let child_order existing =
  string_of_int (List.length existing + 1) ^ "-semantic"


let rec subtree db root =
  let children = reverse_refs db "block/parent" root in
  root :: List.concat_map (subtree db) children

let delete_ops_for db eid =
  if page_entity db eid then
    let page_blocks = reverse_refs db "block/page" eid in
    let all = unique (eid :: List.concat_map (subtree db) page_blocks) in
    List.map (fun target -> RetractEntity (Entity_id target)) all
  else [ RetractEntity (Entity_id eid) ]

let handle_graph_requests registry store conn broadcast claims graph_id segments target request =
  let db = Datascript.conn_db conn in
  let require_uuid value =
    match lookup_uuid db value with
    | Some eid -> Some eid
    | None -> None
  in
  match request.Node_http.http_method, segments with
  | "GET", [ "pages" ] ->
    paginated_json db target "blocks" (entity_ids db |> List.filter (page_entity db)) (block_json db 0)
  | "POST", [ "pages" ] ->
    (match object_of_body request with
     | Some object_ ->
       (match object_string object_ "title" with
        | Some title when title <> "" -> create_page store broadcast title
        | _ -> error_response 400 "invalid title")
     | None -> error_response 400 "invalid body")
  | "GET", [ "pages"; page_id ] ->
    (match require_uuid page_id with
     | Some eid when page_entity db eid -> response 200 (block_json db 0 eid)
     | _ -> error_response 404 "not found")
  | "PATCH", [ "pages"; page_id ] | "PATCH", [ "blocks"; page_id ] ->
    (match require_uuid page_id, object_of_body request with
     | Some eid, Some object_ ->
       (match object_string object_ "title" with
        | Some title when title <> "" ->
          (match apply_ops store broadcast ([ Add (Entity_id eid, "block/title", String title); Add (Entity_id eid, "block/updated-at", Int64 (now_ms ())) ]
           @ if page_entity db eid then [ Add (Entity_id eid, "block/name", String (String.lowercase_ascii title)) ] else []) "semantic-update-block" with
           | None -> response 200 (block_json db 0 eid)
           | Some message -> error_response 400 message)
        | _ -> error_response 400 "invalid title")
     | None, _ -> error_response 404 "not found"
     | _ -> error_response 400 "invalid body")
  | "DELETE", [ "pages"; page_id ] | "DELETE", [ "blocks"; page_id ] ->
    (match require_uuid page_id with
     | Some eid ->
       (match apply_ops store broadcast (delete_ops_for db eid) "delete-blocks" with
        | None -> Some { Node_http.status = 204; response_body = Node_http.Text ""; content_type = "application/json"; extra_headers = [] }
        | Some message -> error_response 400 message)
     | None -> error_response 404 "not found")
  | "GET", [ "blocks"; block_id ] ->
    (match require_uuid block_id with
     | Some eid -> response 200 (block_json db 0 eid)
     | None -> error_response 404 "not found")
  | "GET", [ "pages"; page_id; "blocks" ] ->
    (match require_uuid page_id with
     | Some page when page_entity db page ->
       let roots =
         reverse_refs db "block/page" page
         |> List.filter (fun eid -> ref_attr db eid "block/parent" = Some page)
       in
       paginated_json db target "blocks" roots (fun eid -> block_json ~children:true db 0 eid)
     | _ -> error_response 404 "not found")
  | "POST", [ "blocks"; block_id; "children" ] ->
    (match require_uuid block_id, object_of_body request with
     | Some parent, Some object_ ->
       let nodes =
         match Js.Dict.get object_ "blocks" with
         | Some value -> Js.Json.decodeArray value
         | None -> None
       in
       (match nodes with
        | Some values when Array.length values > 0 ->
          let ops = ref [] in
          let outputs = ref [] in
          let failed = ref false in
          Array.iter
            (fun value ->
               if not !failed then
                 match object_of_json value with
                 | Some object_ ->
                   (match object_string object_ "title" with
                    | Some title when title <> "" ->
                      let uuid = Index_store.random_uuid () in
                      let page_uuid =
                        match ref_attr db parent "block/page" with
                        | Some page -> uuid_attr db page "block/uuid"
                        | None -> if page_entity db parent then uuid_attr db parent "block/uuid" else None
                      in
                      let parent_uuid = uuid_attr db parent "block/uuid" in
                      let existing = reverse_refs db "block/parent" parent in
                      ops := !ops @ [ block_entity_tx uuid title page_uuid parent_uuid (child_order existing) ];
                      outputs := !outputs @ [ "{\"uuid\":" ^ json_string uuid ^ ",\"title\":" ^ json_string title ^ "}" ]
                    | _ -> failed := true)
                 | None -> failed := true)
            values;
          if !failed then error_response 400 "invalid blocks"
          else
            (match apply_ops store broadcast !ops "semantic-insert-children" with
             | None -> response 201 ("{\"blocks\":" ^ json_list !outputs ^ "}")
             | Some message -> error_response 400 message)
        | _ -> error_response 400 "invalid blocks")
     | None, _ -> error_response 404 "not found"
     | _ -> error_response 400 "invalid body")
  | "PUT", [ "blocks"; block_id; "properties"; property_id ] ->
    (match require_uuid block_id, resolve_property db property_id, object_of_body request with
     | Some block, Some property_ident, Some object_ ->
       (match Js.Dict.get object_ "value", resolve_entity_selector db property_id with
        | Some value, Some property_eid ->
          let values = datascript_value_of_json db property_ident (property_is_ref db property_eid) value in
          (match values with
           | Some values when values <> [] ->
             let ops = set_property_ops db block property_eid property_ident values in
             if ops = [] then error_response 400 "invalid property value"
             else
               (match apply_ops store broadcast ops "save-block" with
                | None -> response 200 "{\"updated\":true}"
                | Some message -> error_response 400 message)
           | _ -> error_response 400 "property value must resolve to an existing entity by UUID, ident, or title")
        | None, _ -> error_response 400 "missing property value"
        | _, None -> error_response 400 "property not found")
     | None, _, _ -> error_response 400 "block not found"
     | _, None, _ -> error_response 400 "property not found"
     | _ -> error_response 400 "invalid body")
  | "DELETE", [ "blocks"; block_id; "properties"; property_id ] ->
    (match require_uuid block_id, resolve_property db property_id with
     | Some block, Some property_ident ->
       (match apply_ops store broadcast [ RetractAttr (Entity_id block, property_ident) ] "save-block" with
        | None -> Some { Node_http.status = 204; response_body = Node_http.Text ""; content_type = "application/json"; extra_headers = [] }
        | Some message -> error_response 400 message)
     | None, _ -> error_response 400 "block not found"
     | _, None -> error_response 400 "property not found")
  | "POST", [ "tags" ] ->
    (match object_of_body request with
     | Some object_ ->
       (match object_string object_ "title" with
        | Some title when title <> "" ->
          let uuid, _, tx = create_tag_tx db title in
          (match apply_ops store broadcast [ tx ] "semantic-create-tag" with
           | None -> response 201 ("{\"uuid\":" ^ json_string uuid ^ ",\"title\":" ^ json_string title ^ "}")
           | Some message -> error_response 400 message)
        | _ -> error_response 400 "missing title")
     | None -> error_response 400 "invalid body")
  | "GET", [ "tags"; tag_id ] ->
    (match require_uuid tag_id with
     | Some eid when tag_entity db eid -> response 200 (tag_json db eid)
     | _ -> error_response 404 "not found")
  | "PATCH", [ "tags"; tag_id ] ->
    (match require_uuid tag_id, object_of_body request with
     | Some eid, Some object_ when tag_entity db eid ->
       (match object_string object_ "title" with
        | Some title when title <> "" ->
          (match apply_ops store broadcast [ Add (Entity_id eid, "block/title", String title); Add (Entity_id eid, "block/name", String (String.lowercase_ascii title)); Add (Entity_id eid, "block/updated-at", Int64 (now_ms ())) ] "semantic-update-tag" with
           | None -> response 200 (tag_json db eid)
           | Some message -> error_response 400 message)
        | _ -> error_response 400 "invalid tag-id or title")
     | None, _ -> error_response 404 "not found"
     | _ -> error_response 400 "invalid body")
  | "DELETE", [ "tags"; tag_id ] ->
    (match require_uuid tag_id with
     | Some eid when tag_entity db eid ->
       (match apply_ops store broadcast (delete_ops_for db eid) "delete-page" with
        | None -> Some { Node_http.status = 204; response_body = Node_http.Text ""; content_type = "application/json"; extra_headers = [] }
        | Some message -> error_response 400 message)
     | _ -> error_response 404 "not found")
  | "GET", [ "tags"; tag_id; "objects" ] ->
    (match require_uuid tag_id with
     | Some tag when tag_entity db tag -> paginated_json db target "objects" (reverse_refs db "block/tags" tag) (block_json db 0)
     | _ -> error_response 404 "not found")
  | "GET", [ "tags" ] ->
    paginated_json db target "tags" (entity_ids db |> List.filter (tag_entity db)) (tag_json db)
  | "POST", [ "properties" ] ->
    (match object_of_body request with
     | Some object_ ->
       (match object_string object_ "title" with
        | Some title when title <> "" ->
          let property_type = match object_string object_ "type" with Some value -> value | None -> "default" in
          let cardinality = match object_string object_ "cardinality" with Some value -> value | None -> "db.cardinality/one" in
          if not (valid_property_type property_type && valid_cardinality cardinality) then error_response 400 "invalid property schema"
          else
            let uuid, ident, tx = create_property_tx db title property_type cardinality in
            (match apply_ops store broadcast [ tx ] "upsert-property" with
             | None -> response 201 ("{\"uuid\":" ^ json_string uuid ^ ",\"ident\":" ^ json_string ident ^ ",\"title\":" ^ json_string title ^ ",\"type\":" ^ json_string property_type ^ ",\"cardinality\":" ^ json_string (normalized_cardinality cardinality) ^ "}")
             | Some message -> error_response 400 message)
        | _ -> error_response 400 "invalid property schema")
     | None -> error_response 400 "invalid body")
  | "GET", [ "properties"; property_id ] ->
    (match resolve_entity_selector db property_id with
     | Some eid when property_entity db eid -> response 200 (property_json db eid)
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
         (match apply_ops store broadcast (!updates @ [ Add (Entity_id eid, "block/updated-at", Int64 (now_ms ())) ]) "upsert-property" with
          | None -> response 200 (property_json db eid)
          | Some message -> error_response 400 message)
     | None, _ -> error_response 404 "not found"
     | _ -> error_response 400 "invalid body")
  | "DELETE", [ "properties"; property_id ] ->
    (match resolve_entity_selector db property_id with
     | Some eid when property_entity db eid ->
       (match apply_ops store broadcast (delete_ops_for db eid) "delete-page" with
        | None -> Some { Node_http.status = 204; response_body = Node_http.Text ""; content_type = "application/json"; extra_headers = [] }
        | Some message -> error_response 400 message)
     | _ -> error_response 404 "not found")
  | "GET", [ "properties" ] ->
    paginated_json db target "properties" (entity_ids db |> List.filter (property_entity db)) (property_json db)
  | "GET", [ "assets" ] ->
    paginated_json db target "assets" (entity_ids db |> List.filter (asset_entity db)) (asset_json db)
  | "GET", [ "tasks" ] ->
    paginated_json db target "tasks" (entity_ids db |> List.filter (fun eid -> has_class db eid "logseq.class/Task")) (block_json db 0)
  | "GET", [ "search" ] ->
    (match query_param target "q" with
     | Some query when query <> "" ->
       let needle = String.lowercase_ascii query in
       let matches =
         entity_ids db
         |> List.filter (fun eid ->
              match string_attr db eid "block/title" with
              | Some title -> Graph_store.string_contains (String.lowercase_ascii title) needle
              | None -> false)
       in
       paginated_json db target "results" matches (fun eid ->
         let base = block_json db 0 eid in
         String.sub base 0 (String.length base - 1) ^ ",\"resource\":\"blocks\"}")
     | _ -> error_response 400 "invalid query")
  | _ ->
    ignore registry; ignore claims; ignore graph_id;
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

let handle registry store conn broadcast claims graph_id target request =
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
         handle_graph_requests registry store conn broadcast claims graph_id segments target request
       | _ -> None)
  | _ -> None
