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
let property_entity db eid = has_class db eid "logseq.class/Property" || Option.is_some (first_value db eid "logseq.property/type")
let tag_entity db eid = has_class db eid "logseq.class/Tag" || (Option.is_some (first_value db eid "db/ident") && not (property_entity db eid))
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
  match limit with
  | None -> error_response 400 "invalid limit"
  | Some limit ->
    let items = sort_entities db entities in
    let selected = List.filteri (fun index _ -> index < limit) items in
    response 200 ("{" ^ json_string key ^ ":" ^ json_list (List.map json_of selected) ^ "}")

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
  | "GET", [ "tags" ] ->
    paginated_json db target "tags" (entity_ids db |> List.filter (tag_entity db)) (tag_json db)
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


let path_segments path = String.split_on_char '/' path |> List.filter (fun value -> value <> "")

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
