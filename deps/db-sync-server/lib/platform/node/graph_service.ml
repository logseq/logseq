module Machine = Logseq_db_sync_server.Sync_order_machine

type graph_instance =
  { graph_id : string
  ; store : Graph_store.t
  ; mutable order_state : Machine.t
  }

type registry =
  { data_dir : string
  ; index_store : Index_store.t
  ; asset_store : Asset_store.t
  ; auth_config : Auth.config
  ; admin_token : string option
  ; snapshot_gzip : bool
  ; mutable graphs : (string * graph_instance) list
  ; mutable next_request_id : int
  ; mutable sockets : (string * Node_ws.socket) list
  ; mutable presence : (Node_ws.socket * (string * string option * string option * string option * string option)) list
  }

type request = Node_http.request
type response = Node_http.response

external process_env : string Js.Dict.t = "env" [@@mel.module "process"]

let make_registry ?(allow_unverified_auth=false) ?issuer ?(client_ids=[]) ?jwks_url ?admin_token ?(snapshot_gzip=true) data_dir =
  { data_dir
  ; index_store = Index_store.open_index data_dir
  ; asset_store = Asset_store.create data_dir
  ; auth_config = { Auth.allow_unverified = allow_unverified_auth; issuer; client_ids; jwks_url }
  ; admin_token
  ; snapshot_gzip
  ; graphs = []
  ; next_request_id = 1
  ; sockets = []
  ; presence = []
  }

let dirname path =
  match String.rindex_opt path '/' with
  | None -> "."
  | Some 0 -> "/"
  | Some index -> String.sub path 0 index

let graph_db_path data_dir graph_id =
  let encoded = Logseq_db_sync_server.Graph_dir.repo_to_encoded_graph_dir_name graph_id in
  data_dir ^ "/graphs/" ^ encoded ^ "/db.sqlite"

let get_or_create registry graph_id =
  match List.assoc_opt graph_id registry.graphs with
  | Some graph -> graph
  | None ->
    let path = graph_db_path registry.data_dir graph_id in
    Node_fs.mkdir_recursive (dirname path);
    let store = Graph_store.open_database path in
    let graph =
      { graph_id
      ; store
      ; order_state = Result.get_ok (Machine.initial_at (Graph_store.get_t store))
      }
    in
    registry.graphs <- (graph_id, graph) :: registry.graphs;
    graph

let delete registry graph_id =
  match List.assoc_opt graph_id registry.graphs with
  | Some graph ->
    Graph_store.close graph.store;
    registry.graphs <- List.remove_assoc graph_id registry.graphs
  | None -> ();
  Node_fs.remove_recursive (dirname (graph_db_path registry.data_dir graph_id))

let json_escape value =
  let output = Buffer.create (String.length value) in
  String.iter
    (function
      | '"' -> Buffer.add_string output "\\\""
      | '\\' -> Buffer.add_string output "\\\\"
      | '\b' -> Buffer.add_string output "\\b"
      | '\012' -> Buffer.add_string output "\\f"
      | '\n' -> Buffer.add_string output "\\n"
      | '\r' -> Buffer.add_string output "\\r"
      | '\t' -> Buffer.add_string output "\\t"
      | char when Char.code char < 0x20 -> Buffer.add_string output (Printf.sprintf "\\u%04x" (Char.code char))
      | char -> Buffer.add_char output char)
    value;
  Buffer.contents output

let json_string value = "\"" ^ json_escape value ^ "\""
let json_field name value = json_string name ^ ":" ^ value

let cors_headers =
  [ "access-control-allow-origin", "*"
  ; "access-control-allow-headers", "content-type,content-encoding,authorization,x-amz-meta-checksum,x-amz-meta-type"
  ; "access-control-allow-methods", "GET,POST,PUT,DELETE,OPTIONS,HEAD"
  ; "access-control-expose-headers", "content-type,content-encoding,content-length,cache-control,x-asset-type,x-asset-size,x-snapshot-row-count,x-snapshot-t"
  ]

let json_response status body =
  { Node_http.status; response_body = Node_http.Text body; content_type = "application/json"; extra_headers = cors_headers }

let error_response status message = json_response status ("{\"error\":" ^ json_string message ^ "}")
let not_found = error_response 404 "not found"
let bad_request message = error_response 400 message

let query_params target =
  match String.index_opt target '?' with
  | None -> []
  | Some index ->
    String.sub target (index + 1) (String.length target - index - 1)
    |> String.split_on_char '&'
    |> List.filter_map (fun part ->
         if String.length part = 0 then None
         else match String.index_opt part '=' with
              | None -> Some (part, "")
              | Some equal -> Some (String.sub part 0 equal, String.sub part (equal + 1) (String.length part - equal - 1)))

external decode_uri_component : string -> string = "decodeURIComponent"

let percent_decode value =
  try decode_uri_component value with _ -> value

let query_param target name =
  match List.assoc_opt name (query_params target) with
  | Some value -> Some (percent_decode value)
  | None -> None

let tx_entry_json (entry : Graph_store.tx_log_entry) =
  let fields =
    [ json_field "t" (string_of_int entry.t)
    ; json_field "tx" (json_string entry.tx)
    ]
  in
  let fields =
    match entry.outliner_op with
    | Some value -> fields @ [ json_field "outliner-op" (json_string value) ]
    | None -> fields
  in
  let fields =
    match entry.tx_id with
    | Some value -> fields @ [ json_field "tx-id" (json_string value) ]
    | None -> fields
  in
  "{" ^ String.concat "," fields ^ "}"

let pull_response graph since =
  let txs = Graph_store.fetch_tx_since graph.store since in
  let checksum = Graph_store.get_checksum graph.store in
  let fields =
    [ json_field "type" (json_string "pull/ok")
    ; json_field "t" (string_of_int (Graph_store.get_t graph.store))
    ; json_field "txs" ("[" ^ String.concat "," (List.map tx_entry_json txs) ^ "]")
    ]
  in
  let fields =
    match checksum with
    | Some value -> fields @ [ json_field "checksum" (json_string value) ]
    | None -> fields
  in
  json_response 200 ("{" ^ String.concat "," fields ^ "}")


let diagnostic_value_json db value =
  match value with
  | Datascript.Uuid uuid -> json_string uuid
  | Datascript.Ref target ->
    (match Checksum.get_block_uuid db target with
     | Some uuid -> json_string uuid
     | None -> "null")
  | Datascript.String value -> json_string value
  | Datascript.Int64 value -> Int64.to_string value
  | Datascript.Float value -> Printf.sprintf "%.0f" value
  | Datascript.Bool value -> if value then "true" else "false"
  | Datascript.Nil -> "null"
  | value -> json_string (Checksum.string_of_checksum_value value)

let diagnostic_first_value db eid attr =
  match List.of_seq (Datascript.datoms db Datascript.Eavt ~e:eid ~a:attr ()) with
  | datom :: _ -> Some datom.v
  | [] -> None

let checksum_diagnostics_response graph =
  let conn = Graph_store.conn graph.store in
  let db = Datascript.conn_db conn in
  let e2ee = Checksum.graph_rtc_e2ee db in
  let attrs = Checksum.relevant_attrs e2ee in
  let eids =
    List.of_seq (Datascript.datoms db Datascript.Eavt ())
    |> List.filter (fun (datom : Datascript.datom) -> List.mem datom.a attrs)
    |> List.map (fun (datom : Datascript.datom) -> datom.e)
    |> List.fold_left (fun acc eid -> if List.mem eid acc then acc else eid :: acc) []
    |> List.rev
  in
  let field_name attr =
    match String.rindex_opt attr '/' with
    | Some index -> String.sub attr (index + 1) (String.length attr - index - 1)
    | None -> attr
  in
  let block_json eid =
    let field attr =
      json_field (field_name attr)
        (match diagnostic_first_value db eid attr with
         | Some value -> diagnostic_value_json db value
         | None -> "null")
    in
    "{"
    ^ String.concat ","
        ([ field "block/uuid"
         ; field "block/parent"
         ; field "block/page"
         ; field "block/order"
         ]
         @ (if e2ee then [] else [ field "block/title"; field "block/name" ]))
    ^ "}"
  in
  let blocks =
    eids
    |> List.filter (Checksum.checksum_eligible db)
    |> List.sort (fun left right ->
         compare
           (Option.value ~default:"" (Checksum.get_block_uuid db left))
           (Option.value ~default:"" (Checksum.get_block_uuid db right)))
    |> List.map block_json
  in
  json_response 200
    ("{"
     ^ String.concat ","
         [ json_field "checksum" (json_string (Checksum.recompute db))
         ; json_field "e2ee?" (if e2ee then "true" else "false")
         ; json_field "attrs" ("[" ^ String.concat "," (List.map json_string (List.sort compare (List.map field_name attrs))) ^ "]")
         ; json_field "blocks" ("[" ^ String.concat "," blocks ^ "]")
         ]
     ^ "}")

let parse_int value =
  try int_of_string value with _ -> -1

let json_string_list values = "[" ^ String.concat "," (List.map json_string values) ^ "]"

let response_json_string (response : response) =
  match response.response_body with
  | Node_http.Text body -> body
  | Node_http.Binary _ -> ""

(* upstream excludes the ws sender of the committing tx from the changed
   broadcast; http commits have no sender and broadcast to everyone *)
let broadcast_changed registry graph ?sender () =
  let t = Graph_store.get_t graph.store in
  let payload = "{\"type\":\"changed\",\"t\":" ^ string_of_int t ^ "}" in
  registry.sockets
  |> List.iter (fun (graph_id, socket) ->
       if graph_id = graph.graph_id
          && (match sender with Some sender -> socket != sender | None -> true)
       then Node_ws.send socket payload)

let tx_batch_response graph t_before committed_count =
  let new_t = Graph_store.get_t graph.store in
  let txs = Graph_store.fetch_tx_since graph.store t_before in
  let fields =
    [ json_field "type" (json_string "tx/batch/ok")
    ; json_field "t-before" (string_of_int t_before)
    ; json_field "t" (string_of_int new_t)
    ; json_field "txs" ("[" ^ String.concat "," (List.map tx_entry_json txs) ^ "]")
    ]
  in
  let fields =
    match Graph_store.get_checksum graph.store with
    | Some checksum -> fields @ [ json_field "checksum" (json_string checksum) ]
    | None -> fields
  in
  ignore committed_count;
  json_response 200 ("{" ^ String.concat "," fields ^ "}")

let tx_reject_response ?(status=200) ?t reason extra_fields =
  let fields = [ json_field "type" (json_string "tx/reject"); json_field "reason" (json_string reason) ] in
  let fields = match t with Some value -> fields @ [ json_field "t" (string_of_int value) ] | None -> fields in
  json_response status ("{" ^ String.concat "," (fields @ extra_fields) ^ "}")

let step_order graph event =
  let transition = Machine.step graph.order_state event in
  graph.order_state <- transition.next;
  transition

let handle_tx_batch graph registry ?sender ?account request =
  match Tx_payload.parse_batch (Node_buffer.to_utf8_string request.Node_http.body) with
  | None -> bad_request "invalid tx"
  | Some batch ->
    let request_id = registry.next_request_id in
    registry.next_request_id <- request_id + 1;
    let started =
      step_order graph
        (Machine.Batch_requested
           { Machine.request_id
           ; t_before = batch.t_before
           ; tx_count = List.length batch.txs
           })
    in
    (match List.find_map (function Machine.Start_batch request -> Some request | _ -> None) started.effects with
     | None ->
       (match List.find_map (function Machine.Reject_batch (_, reason) -> Some reason | _ -> None) started.effects with
        | Some reason ->
          let current_t = Graph_store.get_t graph.store in
          (* upstream includes :t only for the stale and snapshot-upload rejects *)
          (match reason with
           | Machine.Stale_t _ | Machine.Snapshot_upload_in_progress ->
             tx_reject_response ~t:current_t (Tx_pipeline.reject_reason_json reason) []
           | Machine.Invalid_t_before | Machine.Empty_tx_data ->
             tx_reject_response (Tx_pipeline.reject_reason_json reason) [])
        | None -> error_response 500 "server error")
     | Some _ ->
       (try
          let on_applied =
            match account with
            | Some account ->
              Some (fun db_before db_after tx_data ->
                let events = Discussion_push.event_routes db_before db_after tx_data account in
                Discussion_push.queue_events registry.index_store graph.graph_id account events)
            | None -> None
          in
          let committed_count, _successful = Tx_pipeline.apply_entries ?on_applied graph.store batch.txs in
          ignore
            (step_order graph
               (Machine.Batch_finished { request_id; committed_entries = committed_count }));
          broadcast_changed registry graph ?sender ();
          tx_batch_response graph batch.t_before committed_count
        with
        | Tx_pipeline.Tx_apply_failed error ->
          let current_t = Graph_store.get_t graph.store in
          let committed_count = current_t - batch.t_before in
          ignore
            (step_order graph
               (Machine.Batch_finished { request_id; committed_entries = max 0 committed_count }));
          let fields =
            [ json_field "retryable" (if error.retryable then "true" else "false")
            ; json_field "error-detail" (json_string error.message)
            ; json_field "t" (string_of_int current_t)
            ]
          in
          let fields =
            if error.successful_tx_ids = [] then fields
            else fields @ [ json_field "success-tx-ids" (json_string_list error.successful_tx_ids) ]
          in
          let fields =
            match error.failed_tx_id with
            | Some tx_id -> fields @ [ json_field "failed-tx-id" (json_string tx_id) ]
            | None -> fields
          in
          let fields =
            if error.missing_block_uuids = [] then fields
            else fields @ [ json_field "missing-block-uuids" (json_string_list error.missing_block_uuids) ]
          in
          (* upstream appends the current checksum to transact-failure
             rejects whenever one has been computed *)
          let fields =
            match Graph_store.get_checksum graph.store with
            | Some checksum -> fields @ [ json_field "checksum" (json_string checksum) ]
            | None -> fields
          in
          tx_reject_response "db transact failed" fields))

let snapshot_upload registry graph request =
  let reset = match query_param request.Node_http.target "reset" with
    | None -> true
    | Some "false" | Some "0" -> false
    | Some _ -> true
  in
  let finished = match query_param request.target "finished" with
    | Some "true" | Some "1" -> true
    | _ -> false
  in
  let checksum = query_param request.target "checksum" in
  let encoding = match Js.Dict.get request.headers "content-encoding" with Some value -> value | None -> "" in
  begin
    if reset then begin
      Graph_store.set_snapshot_uploading graph.store true;
      ignore (step_order graph Machine.Snapshot_upload_started);
      Index_store.set_graph_ready_for_use registry.index_store graph.graph_id false;
      Graph_store.reset graph.store
    end;
    try
      let body = if encoding = "gzip" then Node_zlib.gunzip_sync request.body else request.body in
      let rows = Snapshot_codec.parse_framed_body body in
      Graph_store.import_rows graph.store rows;
      if finished then begin
        Graph_store.set_snapshot_uploading graph.store false;
        ignore (step_order graph Machine.Snapshot_upload_finished);
        Index_store.set_graph_ready_for_use registry.index_store graph.graph_id true;
        match checksum with
        | None -> ()
        | Some value ->
          (match Graph_store.get_checksum graph.store, Graph_store.get_t graph.store with
           | Some existing, _ when existing <> value -> failwith "Cannot overwrite existing checksum with snapshot checksum"
           | None, t when t > 0 -> failwith "Cannot initialize checksum after tx history advanced"
           | None, _ -> Graph_store.set_checksum graph.store value
           | Some _, _ -> ())
      end;
      json_response 200 ("{\"ok\":true,\"count\":" ^ string_of_int (List.length rows) ^ "}")
    with
    | Snapshot_codec.Invalid_snapshot message -> bad_request message
    | Failure message -> error_response 500 message
  end

let snapshot_stream registry graph =
  let rows = Graph_store.all_rows graph.store in
  let payload = Snapshot_codec.encode_rows rows in
  let frame = Node_buffer.frame payload in
  let frame, encoding_headers =
    if registry.snapshot_gzip then Node_zlib.gzip_sync frame, [ "content-encoding", "gzip" ] else frame, []
  in
  { Node_http.status = 200
  ; response_body = Node_http.Binary frame
  ; content_type = "application/transit+json"
  ; extra_headers =
      cors_headers
      @ encoding_headers
      @ [ "x-snapshot-row-count", string_of_int (List.length rows)
        ; "x-snapshot-t", string_of_int (Graph_store.get_t graph.store)
        ]
  }

let snapshot_download registry graph request =
  let host = match Js.Dict.get request.Node_http.headers "host" with Some value -> value | None -> "localhost" in
  let url = "http://" ^ host ^ "/sync/" ^ graph.graph_id ^ "/snapshot/stream" in
  let key = "stream/" ^ graph.graph_id ^ ".snapshot" in
  json_response 200
    ("{\"ok\":true,\"t\":" ^ string_of_int (Graph_store.get_t graph.store)
     ^ ",\"key\":" ^ json_string key
     ^ ",\"url\":" ^ json_string url
     ^ (if registry.snapshot_gzip then ",\"content-encoding\":\"gzip\"" else "")
     ^ "}")

let handle_sync registry graph_id tail ?account request =
  let graph = get_or_create registry graph_id in
  match request.Node_http.http_method, tail with
  | "GET", "/health" -> json_response 200 {|{"ok":true}|}
  | "GET", "/pull" ->
    if Graph_store.snapshot_uploading graph.store
       || not (Index_store.graph_ready_for_use registry.index_store graph_id)
    then error_response 409 "graph not ready"
    else
      let since =
        match query_param request.target "since" with
        | None -> 0
        | Some raw -> parse_int raw
      in
      if since < 0 then bad_request "invalid since" else pull_response graph since
  | "GET", "/checksum/diagnostics" ->
    if Graph_store.snapshot_uploading graph.store
       || not (Index_store.graph_ready_for_use registry.index_store graph_id)
    then error_response 409 "graph not ready"
    else checksum_diagnostics_response graph
  | "DELETE", "/admin/reset" ->
    Graph_store.reset graph.store;
    graph.order_state <- Result.get_ok (Machine.initial ());
    json_response 200 {|{"ok":true}|}
  | "POST", "/snapshot/upload" -> snapshot_upload registry graph request
  | "POST", "/tx/batch" -> handle_tx_batch graph registry ?account request
  | "GET", "/snapshot/stream" ->
    if Graph_store.snapshot_uploading graph.store
       || not (Index_store.graph_ready_for_use registry.index_store graph_id)
    then error_response 409 "graph not ready"
    else snapshot_stream registry graph
  | "GET", "/snapshot/download" ->
    if Graph_store.snapshot_uploading graph.store
       || not (Index_store.graph_ready_for_use registry.index_store graph_id)
    then error_response 409 "graph not ready"
    else snapshot_download registry graph request
  | _ -> not_found

let split_sync_path target =
  let path =
    match String.index_opt target '?' with
    | None -> target
    | Some index -> String.sub target 0 index
  in
  let prefix = "/sync/" in
  if String.length path >= String.length prefix && String.sub path 0 (String.length prefix) = prefix then begin
    let rest = String.sub path (String.length prefix) (String.length path - String.length prefix) in
    match String.index_opt rest '/' with
    | None -> Some (rest, "/")
    | Some slash ->
      let graph_id = String.sub rest 0 slash in
      let tail = String.sub rest slash (String.length rest - slash) in
      Some (graph_id, tail)
  end else None


let graph_id_from_target target =
  if String.length target > 6 && String.sub target 0 6 = "/sync/" then
    let rest = String.sub target 6 (String.length target - 6) in
    let rest = match String.index_opt rest '/' with Some index -> String.sub rest 0 index | None -> rest in
    match String.index_opt rest '?' with
    | Some index -> String.sub rest 0 index
    | None -> rest
  else ""


type presence_user = string * string option * string option * string option * string option

let presence_user_of_claims (claims : Auth.claims) : presence_user option =
  match claims.sub with
  | Some user_id -> Some (user_id, claims.email, claims.username, claims.name, None)
  | None -> None

let presence_user_json ((user_id, email, username, name, editing) : presence_user) =
  let fields = [ json_field "user-id" (json_string user_id) ] in
  let fields = match email with Some value -> fields @ [ json_field "email" (json_string value) ] | None -> fields in
  let fields = match username with Some value -> fields @ [ json_field "username" (json_string value) ] | None -> fields in
  let fields = match name with Some value -> fields @ [ json_field "name" (json_string value) ] | None -> fields in
  let fields = match editing with Some value -> fields @ [ json_field "editing-block-uuid" (json_string value) ] | None -> fields in
  "{" ^ String.concat "," fields ^ "}"

let online_users registry graph_id =
  registry.presence
  |> List.filter (fun (socket, _) -> List.exists (fun (candidate_graph, candidate) -> candidate_graph = graph_id && candidate == socket) registry.sockets)
  |> List.map snd
  |> List.fold_left (fun acc user -> if List.mem user acc then acc else user :: acc) []
  |> List.rev

let broadcast_json registry graph_id ?sender payload =
  registry.sockets
  |> List.iter (fun (candidate_graph, socket) ->
       if candidate_graph = graph_id && (match sender with Some sender -> socket != sender | None -> true) then
         Node_ws.send socket payload)

let broadcast_online_users registry graph_id =
  let users = "[" ^ String.concat "," (List.map presence_user_json (online_users registry graph_id)) ^ "]" in
  broadcast_json registry graph_id ("{\"type\":\"online-users\",\"online-users\":" ^ users ^ "}")

let json_object_text text =
  try Js.Json.decodeObject (Js.Json.parseExn text) with _ -> None

let json_optional_string_field object_ key =
  match Js.Dict.get object_ key with
  | Some value -> Js.Json.decodeString value
  | None -> None

let json_error message = "{\"type\":\"error\",\"message\":" ^ json_string message ^ "}"

(* upstream validates every ws client message against a malli multi schema
   before dispatch: an unknown type or a schema-invalid message both fail
   coercion and answer "invalid request", so the handler's unknown-type
   fallthrough is unreachable. hello requires a client string, pull an
   integer since, tx/batch an integer t-before with valid tx entries. *)
let ws_json_int object_ key =
  match Js.Dict.get object_ key with
  | Some value ->
    (match Js.Json.decodeNumber value with
     | Some number when Float.of_int (int_of_float number) = number -> Some (Some (int_of_float number))
     | Some _ -> Some None
     | None -> Some None)
  | None -> None

let ws_message_valid object_ type_ =
  match type_ with
  | "hello" ->
    (match Js.Dict.get object_ "client" with
     | Some value -> Js.Json.decodeString value <> None
     | None -> false)
  | "presence" ->
    (match Js.Dict.get object_ "editing-block-uuid" with
     | Some value ->
       Js.Json.decodeString value <> None
       || (match Js.Json.decodeNull value with Some _ -> true | None -> false)
     | None -> true)
  | "pull" ->
    (match ws_json_int object_ "since" with
     | None | Some (Some _) -> true
     | Some None -> false)
  | "tx/batch" ->
    (match ws_json_int object_ "t-before" with
     | Some (Some _) ->
       (match Js.Dict.get object_ "txs" with
        | Some value ->
          (match Js.Json.decodeArray value with
           | Some entries ->
             Array.for_all (fun entry -> Tx_payload.tx_entry_of_json entry <> None) entries
           | None -> false)
        | None -> false)
     | _ -> false)
  | _ -> true

let handle_ws_message registry graph socket raw =
  let text = Node_buffer.to_utf8_string raw in
  let object_ = json_object_text text in
  let type_field =
    match object_ with
    | Some object_ -> json_optional_string_field object_ "type"
    | None -> None
  in
  let valid =
    match object_, type_field with
    | Some object_, Some type_ ->
      List.mem type_ [ "hello"; "ping"; "presence"; "pull"; "tx/batch" ] && ws_message_valid object_ type_
    | _ -> false
  in
  if not valid then Node_ws.send socket (json_error "invalid request")
  else
  match type_field with
  | Some "hello" ->
    let fields =
      [ json_field "type" (json_string "hello")
      ; json_field "t" (string_of_int (Graph_store.get_t graph.store))
      ]
    in
    let fields =
      match Graph_store.get_checksum graph.store with
      | Some checksum -> fields @ [ json_field "checksum" (json_string checksum) ]
      | None -> fields
    in
    Node_ws.send socket ("{" ^ String.concat "," fields ^ "}")
  | Some "ping" -> Node_ws.send socket "{\"type\":\"pong\"}"
  | Some "presence" ->
    let editing =
      match object_ with
      | Some object_ -> json_optional_string_field object_ "editing-block-uuid"
      | None -> None
    in
    let user =
      match List.find_opt (fun (candidate, _) -> candidate == socket) registry.presence with
      | Some (_, (user_id, email, username, name, _)) -> Some (user_id, email, username, name, editing)
      | None -> None
    in
    (match user with
     | Some user ->
       registry.presence <- List.map (fun (candidate, old) -> if candidate == socket then candidate, user else candidate, old) registry.presence;
       let user_id, _, _, _, _ = user in
       let payload =
         "{\"type\":\"presence\",\"editing-block-uuid\":"
         ^ (match editing with Some value -> json_string value | None -> "null")
         ^ ",\"user-id\":" ^ json_string user_id ^ "}"
       in
       broadcast_json registry graph.graph_id ~sender:socket payload
     | None -> ())
  | Some "pull" ->
    let since =
      match Tx_payload.json_number_field text "since" with
      | Some value when value >= 0 -> value
      | Some _ -> -1
      | None -> 0
    in
    if since < 0 then Node_ws.send socket (json_error "invalid since")
    else Node_ws.send socket (response_json_string (pull_response graph since))
  | Some "tx/batch" ->
    let socket_account =
      match List.find_opt (fun (candidate, _) -> candidate == socket) registry.presence with
      | Some (_, (user_id, _, _, _, _)) -> Some user_id
      | None -> None
    in
    let response = handle_tx_batch graph registry ~sender:socket ?account:socket_account { http_method = "POST"; target = "/tx/batch"; headers = Js.Dict.empty (); body = Node_buffer.from_string text } in
    let body = response_json_string response in
    Node_ws.send socket body
  | _ -> Node_ws.send socket (json_error "invalid request")


let ws_claims registry upgrade_request =
  let headers = Node_ws.upgrade_request_headers upgrade_request in
  let authorization =
    match Js.Dict.get headers "authorization" with
    | Some value -> value
    | None -> (match Js.Dict.get headers "Authorization" with Some value -> value | None -> "")
  in
  if String.length authorization > 7 && String.sub authorization 0 7 = "Bearer " then
    Auth.claims_from_token registry.auth_config (String.sub authorization 7 (String.length authorization - 7))
  else
    match query_param (Node_ws.upgrade_request_url upgrade_request) "token" with
    | Some token -> Auth.claims_from_token registry.auth_config token
    | None -> None

let ws_access_claims registry upgrade_request graph_id =
  match ws_claims registry upgrade_request with
  | Some claims ->
    Index_store.upsert_user registry.index_store claims;
    (match claims.Auth.sub with
     | Some user_id when Index_store.has_access registry.index_store graph_id user_id -> Some claims
     | _ -> None)
  | None -> None

let reject_ws_upgrade net_socket status body =
  Node_ws.net_socket_write net_socket
    ("HTTP/1.1 " ^ string_of_int status ^ " Conflict\r\nConnection: close\r\nContent-Type: application/json\r\n\r\n" ^ body);
  Node_ws.net_socket_destroy net_socket

let setup_websockets registry server =
  let ws_server = Node_ws.new_server (Node_ws.websocket_server_options ~noServer:true) in
  Node_ws.on_connection ws_server (fun[@u] socket upgrade_request ->
      let graph_id = graph_id_from_target (Node_ws.upgrade_request_url upgrade_request) in
      if graph_id <> "" then
        let graph = get_or_create registry graph_id in
        begin
          registry.sockets <- (graph_id, socket) :: registry.sockets;
          (match ws_access_claims registry upgrade_request graph_id with
           | Some claims ->
             (match presence_user_of_claims claims with
              | Some user ->
                registry.presence <- (socket, user) :: registry.presence;
                broadcast_online_users registry graph_id
              | None -> ())
           | None -> ());
          Node_ws.on_message socket (fun[@u] raw -> handle_ws_message registry graph socket raw);
          Node_ws.on_close socket (fun[@u] () ->
              registry.sockets <- List.filter (fun (_, candidate) -> candidate != socket) registry.sockets;
              registry.presence <- List.filter (fun (candidate, _) -> candidate != socket) registry.presence;
              broadcast_online_users registry graph_id)
        end);
  Node_http.on_upgrade server (fun[@u] upgrade_request net_socket head ->
      let graph_id = graph_id_from_target (Node_ws.upgrade_request_url upgrade_request) in
      if graph_id = "" then Node_ws.net_socket_destroy net_socket
      else if ws_access_claims registry upgrade_request graph_id = None then Node_ws.net_socket_destroy net_socket
      else begin
        let graph = get_or_create registry graph_id in
        if Graph_store.snapshot_uploading graph.store || not (Index_store.graph_ready_for_use registry.index_store graph_id) then
          reject_ws_upgrade net_socket 409 "{\"error\":\"graph not ready\"}"
        else
          Node_ws.handle_upgrade ws_server upgrade_request net_socket head (fun[@u] socket ->
              ignore (Node_ws.emit_connection ws_server socket upgrade_request))
      end)


let path_of_target target =
  match String.index_opt target '?' with
  | None -> target
  | Some index -> String.sub target 0 index

let split_path path = String.split_on_char '/' path |> List.filter (fun part -> part <> "")

let body_json request =
  try
    match Js.Json.decodeObject (Js.Json.parseExn (Node_buffer.to_utf8_string request.Node_http.body)) with
    | Some object_ -> Some object_
    | None -> None
  with _ -> None

let object_string object_ key =
  match Js.Dict.get object_ key with
  | Some value -> Js.Json.decodeString value
  | None -> None

let object_bool object_ key =
  match Js.Dict.get object_ key with
  | Some value -> Js.Json.decodeBoolean value
  | None -> None

let object_number object_ key =
  match Js.Dict.get object_ key with
  | Some value -> Js.Json.decodeNumber value
  | None -> None

let object_array object_ key =
  match Js.Dict.get object_ key with
  | Some value -> Js.Json.decodeArray value
  | None -> None

let encrypted_aes_key_base64 value =
  try
    match Transit_melange.Transit.Json.of_string value with
    | Transit_melange.Transit.Json.Binary binary ->
      Some (Node_buffer.to_base64 (Node_buffer.from_binary_string binary))
    | _ -> None
  with _ -> None

let json_nullable_string = function
  | Some value -> json_string value
  | None -> "null"

let json_nullable_int = function
  | Some value -> string_of_int value
  | None -> "null"

let json_nullable_timestamp = function
  | Some value -> Printf.sprintf "%.0f" value
  | None -> "null"


let bearer_token request =
  let authorization =
    match Js.Dict.get request.Node_http.headers "authorization" with
    | Some value -> value
    | None -> (match Js.Dict.get request.headers "Authorization" with Some value -> value | None -> "")
  in
  if String.length authorization > 7 && String.sub authorization 0 7 = "Bearer " then
    Some (String.sub authorization 7 (String.length authorization - 7))
  else None

let personal_access_token_prefix = "logseq_pat_"

let personal_access_token token =
  String.length token >= String.length personal_access_token_prefix
  && String.sub token 0 (String.length personal_access_token_prefix) = personal_access_token_prefix

let permission_scope = function
  | "read" -> Some "logseq/read"
  | "write" -> Some "logseq/write"
  | "both" -> Some "logseq/read logseq/write"
  | _ -> None

let pat_claims registry token =
  if not (personal_access_token token) then None
  else
    match Index_store.personal_access_token_by_hash registry.index_store (Node_crypto.sha256_hex token) with
    | Some pat when pat.Index_store.expires_at > Js.Date.now () ->
      Some
        { Auth.sub = Some pat.pat_user_id
        ; email = None
        ; email_verified = false
        ; username = None
        ; pat_id = Some pat.pat_id
        ; pat_graph_id = Some pat.pat_graph_id
        ; scope = permission_scope pat.permission
        ; name = None
        }
    | _ -> None

let auth_claims ?(allow_pat=false) registry request =
  let claims =
    match bearer_token request with
    | Some token when allow_pat && personal_access_token token -> pat_claims registry token
    | _ -> Auth.claims_from_config registry.auth_config request
  in
  match claims with
  | Some claims ->
    if claims.Auth.pat_id = None then Index_store.upsert_user registry.index_store claims;
    Some claims
  | None -> None

let authenticated_user registry request =
  match auth_claims registry request with
  | Some { Auth.sub = Some user_id; _ } -> Some user_id
  | _ -> None

let admin_token_valid registry request =
  match registry.admin_token, Js.Dict.get request.Node_http.headers "x-db-sync-admin-token" with
  | Some expected, Some actual -> expected <> "" && expected = actual
  | _ -> false

let graph_json (graph : Index_store.graph) =
  "{"
  ^ String.concat ","
      [ json_field "role" (json_nullable_string graph.role)
      ; json_field "updated-at" (json_nullable_timestamp graph.updated_at)
      ; json_field "graph-name" (json_nullable_string graph.graph_name)
      ; json_field "schema-version" (json_nullable_string graph.schema_version)
      ; json_field "invited-by" (json_nullable_string graph.invited_by)
      ; json_field "graph-id" (json_string graph.graph_id)
      ; json_field "graph-ready-for-use?" (if graph.graph_ready_for_use then "true" else "false")
      ; json_field "created-at" (json_nullable_timestamp graph.created_at)
      ; json_field "graph-e2ee?" (if graph.graph_e2ee then "true" else "false")
      ]
  ^ "}"

let member_json (member : Index_store.member) =
  "{"
  ^ String.concat ","
      [ json_field "user-id" (json_string member.user_id)
      ; json_field "graph-id" (json_string member.member_graph_id)
      ; json_field "role" (json_string member.role)
      ; json_field "invited-by" (json_nullable_string member.invited_by)
      ; json_field "created-at" (json_nullable_timestamp member.member_created_at)
      ; json_field "email" (json_nullable_string member.email)
      ; json_field "username" (json_nullable_string member.username)
      ]
  ^ "}"

let key_pair_json public_key encrypted_private_key =
  "{"
  ^ String.concat ","
      [ json_field "public-key" (json_nullable_string public_key)
      ; json_field "encrypted-private-key" (json_nullable_string encrypted_private_key)
      ]
  ^ "}"

let delete_graph_everywhere registry graph_id =
  Index_store.delete_graph_metadata registry.index_store graph_id;
  delete registry graph_id

let handle_graphs_index registry request parts =
  let user_id = authenticated_user registry request in
  match request.Node_http.http_method, parts, user_id with
  | "GET", [ "graphs" ], Some user_id ->
    let graphs = Index_store.list_graphs registry.index_store user_id in
    let public_key, encrypted_private_key = Index_store.rsa_key_pair registry.index_store user_id in
    let keys_exist = match public_key, encrypted_private_key with Some _, Some _ -> true | _ -> false in
    json_response 200
      ("{\"graphs\":[" ^ String.concat "," (List.map graph_json graphs)
       ^ "],\"user-rsa-keys-exists?\":" ^ (if keys_exist then "true" else "false") ^ "}")
  | "POST", [ "graphs" ], Some user_id ->
    (match body_json request with
     | None -> bad_request "missing body"
     | Some object_ ->
       let graph_name = object_string object_ "graph-name" in
       let schema_version = object_string object_ "schema-version" in
       let graph_e2ee = match object_bool object_ "graph-e2ee?" with Some value -> value | None -> true in
       let graph_ready = match object_bool object_ "graph-ready-for-use?" with Some value -> value | None -> true in
       (match graph_name with
        | None -> bad_request "invalid body"
        | Some graph_name ->
          if Index_store.graph_name_exists registry.index_store graph_name user_id then bad_request "duplicate graph name"
          else if graph_e2ee && not (Index_store.rsa_key_pair_exists registry.index_store user_id) then bad_request "missing user rsa key pair"
          else begin
            let graph_id = Index_store.random_uuid () in
            Index_store.upsert_graph registry.index_store ~graph_id ~graph_name:(Some graph_name) ~user_id ~schema_version ~graph_e2ee ~graph_ready_for_use:graph_ready;
            Index_store.upsert_member registry.index_store ~graph_id ~user_id ~role:"manager" ~invited_by:user_id;
            json_response 200
              ("{\"graph-id\":" ^ json_string graph_id
               ^ ",\"graph-e2ee?\":" ^ (if graph_e2ee then "true" else "false")
               ^ ",\"graph-ready-for-use?\":" ^ (if graph_ready then "true" else "false") ^ "}")
          end))
  | "GET", [ "graphs"; graph_id; "access" ], Some user_id ->
    if Index_store.has_access registry.index_store graph_id user_id then json_response 200 "{\"ok\":true}" else error_response 403 "forbidden"
  | "GET", [ "graphs"; graph_id; "members" ], Some user_id ->
    if not (Index_store.has_access registry.index_store graph_id user_id) then error_response 403 "forbidden"
    else
      json_response 200
        ("{\"members\":[" ^ String.concat "," (List.map member_json (Index_store.list_members registry.index_store graph_id)) ^ "]}")
  | "POST", [ "graphs"; graph_id; "members" ], Some user_id ->
    if not (Index_store.is_manager registry.index_store graph_id user_id) then error_response 403 "forbidden"
    else
      (match body_json request with
       | None -> bad_request "missing body"
       | Some object_ ->
         let member_id = object_string object_ "user-id" in
         let email = object_string object_ "email" in
         let role = match object_string object_ "role" with Some role -> role | None -> "member" in
         if member_id = None && email = None then bad_request "invalid body"
         else
           let resolved_id = match member_id with Some id -> Some id | None -> Option.bind email (Index_store.user_id_by_email registry.index_store) in
           (match resolved_id with
            | None -> bad_request "user not found"
            | Some resolved_id ->
              Index_store.upsert_member registry.index_store ~graph_id ~user_id:resolved_id ~role ~invited_by:user_id;
              json_response 200 "{\"ok\":true}"))
  | "PUT", [ "graphs"; graph_id; "members"; member_id ], Some user_id ->
    if not (Index_store.is_manager registry.index_store graph_id user_id) then error_response 403 "forbidden"
    else
      (match body_json request with
       | None -> bad_request "missing body"
       | Some object_ ->
         (match object_string object_ "role" with
          | None -> bad_request "invalid body"
          | Some role ->
            Index_store.update_member_role registry.index_store graph_id member_id role;
            json_response 200 "{\"ok\":true}"))
  | "DELETE", [ "graphs"; graph_id; "members"; member_id ], Some user_id ->
    let target_role = Index_store.member_role registry.index_store graph_id member_id in
    let allowed =
      (Index_store.is_manager registry.index_store graph_id user_id && target_role <> Some "manager")
      || (user_id = member_id && target_role = Some "member")
    in
    if not allowed then error_response 403 "forbidden"
    else begin
      Index_store.delete_member registry.index_store graph_id member_id;
      json_response 200 "{\"ok\":true}"
    end
  | "DELETE", [ "graphs"; graph_id ], Some user_id ->
    if not (Index_store.is_manager registry.index_store graph_id user_id) then error_response 403 "forbidden"
    else begin
      delete_graph_everywhere registry graph_id;
      json_response 200 ("{\"graph-id\":" ^ json_string graph_id ^ ",\"deleted\":true}")
    end
  | "DELETE", [ "admin"; "graphs"; graph_id ], _ ->
    if not (admin_token_valid registry request) then error_response 401 "unauthorized"
    else begin
      delete_graph_everywhere registry graph_id;
      json_response 200 ("{\"graph-id\":" ^ json_string graph_id ^ ",\"deleted\":true}")
    end
  | "GET", [ "e2ee"; "user-keys" ], Some user_id ->
    let public_key, encrypted_private_key = Index_store.rsa_key_pair registry.index_store user_id in
    (* upstream answers an empty object when the user has no key pair yet *)
    (match public_key, encrypted_private_key with
     | None, None -> json_response 200 "{}"
     | _ -> json_response 200 (key_pair_json public_key encrypted_private_key))
  | "POST", [ "e2ee"; "user-keys" ], Some user_id ->
    (match body_json request with
     | None -> bad_request "missing body"
     | Some object_ ->
       (match object_string object_ "public-key", object_string object_ "encrypted-private-key" with
        | Some public_key, Some encrypted_private_key ->
          Index_store.upsert_user_rsa_keys registry.index_store user_id public_key encrypted_private_key;
          json_response 200 (key_pair_json (Some public_key) (Some encrypted_private_key))
        | _ -> bad_request "invalid body"))
  | "GET", [ "e2ee"; "user-public-key" ], Some _ ->
    (match query_param request.target "email" with
     | Some email ->
       (match Index_store.rsa_public_key_by_email registry.index_store email with
        | Some public_key -> json_response 200 ("{\"public-key\":" ^ json_string public_key ^ "}")
        | None -> json_response 200 "{}")
     | None -> json_response 200 "{}")
  | "POST", [ "e2ee"; "graphs"; graph_id; "grant-access" ], Some user_id ->
    if not (Index_store.is_manager registry.index_store graph_id user_id) then error_response 403 "forbidden"
    else
      (match body_json request with
       | None -> bad_request "missing body"
       | Some object_ ->
         (match object_array object_ "target-user-email+encrypted-aes-key-coll" with
          | None -> bad_request "invalid body"
          | Some entries ->
            let missing =
              entries
              |> Array.to_list
              |> List.filter_map (fun entry ->
                   match Js.Json.decodeObject entry with
                   | None -> Some ""
                   | Some entry_object ->
                     (match object_string entry_object "email", object_string entry_object "encrypted-aes-key" with
                      | Some email, Some encrypted ->
                        (match Index_store.user_id_by_email registry.index_store email with
                         | Some target_user_id when Index_store.has_access registry.index_store graph_id target_user_id ->
                           Index_store.upsert_graph_aes_key registry.index_store graph_id target_user_id encrypted;
                           None
                         | _ -> Some email)
                      | _ -> Some ""))
              |> List.filter (fun email -> email <> "")
            in
            let fields = [ json_field "ok" "true" ] in
            let fields = if missing = [] then fields else fields @ [ json_field "missing-users" (json_string_list missing) ] in
            json_response 200 ("{" ^ String.concat "," fields ^ "}")))
  | "GET", [ "e2ee"; "graphs"; graph_id; "aes-key" ], Some user_id ->
    if not (Index_store.has_access registry.index_store graph_id user_id) then error_response 403 "forbidden"
    else
      let encrypted = Index_store.graph_aes_key registry.index_store graph_id user_id in
      let encoded = match encrypted with Some value -> encrypted_aes_key_base64 value | None -> None in
      json_response 200
        ("{\"encrypted-aes-key\":" ^ json_nullable_string encrypted ^ ",\"encrypted-aes-key-base64\":" ^ json_nullable_string encoded ^ "}")
  | "POST", [ "e2ee"; "graphs"; graph_id; "aes-key" ], Some user_id ->
    if not (Index_store.has_access registry.index_store graph_id user_id) then error_response 403 "forbidden"
    else
      (match body_json request with
       | None -> bad_request "missing body"
       | Some object_ ->
         (match object_string object_ "encrypted-aes-key" with
          | None -> bad_request "invalid body"
          | Some encrypted ->
            Index_store.upsert_graph_aes_key registry.index_store graph_id user_id encrypted;
            json_response 200 ("{\"encrypted-aes-key\":" ^ json_string encrypted ^ "}")))
  | _, [ "graphs" ], None -> error_response 401 "unauthorized"
  | _, "graphs" :: _, None -> error_response 401 "unauthorized"
  | _, "e2ee" :: _, None -> error_response 401 "unauthorized"
  | _ -> not_found

let handle_index_surface registry request =
  let parts = split_path (path_of_target request.Node_http.target) in
  match parts with
  | "graphs" :: _ | "e2ee" :: _ | "admin" :: "graphs" :: _ -> Some (handle_graphs_index registry request parts)
  | _ -> None


let parse_asset_path target =
  let path = path_of_target target in
  let prefix = "/assets/" in
  if String.length path >= String.length prefix && String.sub path 0 (String.length prefix) = prefix then
    let rest = String.sub path (String.length prefix) (String.length path - String.length prefix) in
    match String.index_opt rest '/' with
    | None -> None
    | Some slash ->
      let graph_id = String.sub rest 0 slash in
      let file = String.sub rest (slash + 1) (String.length rest - slash - 1) in
      (match String.rindex_opt file '.' with
       | None -> None
       | Some dot when dot > 0 ->
         let asset_uuid = String.sub file 0 dot in
         let asset_type = String.sub file (dot + 1) (String.length file - dot - 1) in
         if graph_id = "" || asset_uuid = "" || asset_type = "" then None
         else Some (graph_id, asset_type, graph_id ^ "/" ^ asset_uuid ^ "." ^ asset_type)
       | _ -> None)
  else None

let hex_checksum value =
  String.length value = 64
  && String.for_all (fun c -> (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) value

let max_asset_size = 200 * 1024 * 1024

let asset_content_type stored asset_type =
  let lower = String.lowercase_ascii asset_type in
  match lower with
  | "png" -> "image/png"
  | "jpg" | "jpeg" -> "image/jpeg"
  | "gif" -> "image/gif"
  | "webp" -> "image/webp"
  | "bmp" -> "image/bmp"
  | "svg" -> "image/svg+xml"
  | "ico" -> "image/x-icon"
  | "jxl" -> "image/jxl"
  | "pdf" -> "application/pdf"
  | _ -> (match stored with Some value when value <> "" -> value | _ -> "application/octet-stream")

let signed_asset_request_valid request graph_id key =
  match query_param request.Node_http.target "expires", query_param request.target "signature" with
  | Some expires_raw, Some signature ->
    (match int_of_string_opt expires_raw, Js.Dict.get process_env "ASSET_LINK_SECRET" with
     | Some expires, Some secret when secret <> "" ->
       let now = int_of_float (Js.Date.now () /. 1000.) in
       let file = match String.rindex_opt key '/' with
         | Some index -> String.sub key (index + 1) (String.length key - index - 1)
         | None -> key
       in
       expires > now
       && expires <= now + 300
       && Node_crypto.hmac_sha256_hex secret (graph_id ^ "/" ^ file ^ ":" ^ string_of_int expires) = signature
     | _ -> false)
  | _ -> false

let asset_access_allowed registry request graph_id key =
  (request.Node_http.http_method = "GET" && signed_asset_request_valid request graph_id key)
  || admin_token_valid registry request
  || match authenticated_user registry request with
     | Some user_id -> Index_store.has_access registry.index_store graph_id user_id
     | None -> false


let pat_json (pat : Index_store.personal_access_token) =
  "{"
  ^ String.concat ","
      [ json_field "id" (json_string pat.pat_id)
      ; json_field "graph-id" (json_string pat.pat_graph_id)
      ; json_field "graph-name" (json_nullable_string pat.pat_graph_name)
      ; json_field "token-prefix" (json_string pat.token_prefix)
      ; json_field "permission" (json_string pat.permission)
      ; json_field "created-at" (Printf.sprintf "%.0f" pat.pat_created_at)
      ; json_field "expires-at" (Printf.sprintf "%.0f" pat.expires_at)
      ]
  ^ "}"

let one_year_ms = 365. *. 24. *. 60. *. 60. *. 1000.
let one_day_ms = 24. *. 60. *. 60. *. 1000.

let handle_personal_access_tokens registry request path =
  if path <> "/api/v1/personal-access-tokens"
     && not (String.length path > String.length "/api/v1/personal-access-tokens/"
             && String.sub path 0 (String.length "/api/v1/personal-access-tokens/") = "/api/v1/personal-access-tokens/")
  then None
  else
    match auth_claims registry request with
    | Some { Auth.sub = Some user_id; pat_id = None; _ } ->
      let collection = path = "/api/v1/personal-access-tokens" in
      (match request.Node_http.http_method, collection with
       | "GET", true ->
         let tokens = Index_store.personal_access_tokens_list registry.index_store user_id in
         Some (json_response 200 ("{\"tokens\":[" ^ String.concat "," (List.map pat_json tokens) ^ "]}"))
       | "POST", true ->
         (match body_json request with
          | None -> Some (bad_request "invalid body")
          | Some object_ ->
            let graph_id = object_string object_ "graph-id" in
            let permission = object_string object_ "permission" in
            let now = Js.Date.now () in
            let expires_at = match object_number object_ "expires-at" with Some value -> value | None -> now +. one_year_ms in
            (match graph_id, permission with
             | Some graph_id, Some permission
               when List.mem permission [ "read"; "write"; "both" ]
                    && expires_at > now
                    && expires_at <= now +. one_year_ms +. one_day_ms
                    && Index_store.is_manager registry.index_store graph_id user_id ->
               let id = Index_store.random_uuid () in
               let token = personal_access_token_prefix ^ Node_crypto.random_hex 32 in
               let token_prefix = String.sub token 0 (min (String.length token) 23) in
               Index_store.personal_access_token_create registry.index_store
                 ~id ~user_id ~graph_id
                 ~token_hash:(Node_crypto.sha256_hex token)
                 ~token_prefix ~permission ~created_at:now ~expires_at;
               Some
                 (json_response 201
                    ("{\"id\":" ^ json_string id
                     ^ ",\"token\":" ^ json_string token
                     ^ ",\"token-prefix\":" ^ json_string token_prefix
                     ^ ",\"graph-id\":" ^ json_string graph_id
                     ^ ",\"permission\":" ^ json_string permission
                     ^ ",\"created-at\":" ^ Printf.sprintf "%.0f" now
                     ^ ",\"expires-at\":" ^ Printf.sprintf "%.0f" expires_at ^ "}"))
             | Some _, Some _ -> Some (error_response 403 "forbidden")
             | _ -> Some (bad_request "invalid body")))
       | "DELETE", false ->
         let prefix = "/api/v1/personal-access-tokens/" in
         let id = String.sub path (String.length prefix) (String.length path - String.length prefix) in
         Index_store.personal_access_token_delete registry.index_store id user_id;
         Some { Node_http.status = 204; response_body = Node_http.Text ""; content_type = "application/json"; extra_headers = cors_headers }
       | _ -> Some not_found)
    | Some { Auth.pat_id = Some _; _ } -> Some (error_response 401 "unauthorized")
    | Some _ -> Some (error_response 403 "forbidden")
    | None -> Some (error_response 401 "unauthorized")

let handle_assets registry request =
  match parse_asset_path request.Node_http.target with
  | None -> bad_request "invalid asset path"
  | Some (graph_id, asset_type, key) ->
    if not (asset_access_allowed registry request graph_id key) then error_response 401 "unauthorized"
    else
      (match request.http_method with
       | "GET" ->
         (match Asset_store.get registry.asset_store key with
          | None -> not_found
          | Some (body, stored_type) ->
            let filename = match String.rindex_opt key '/' with
              | Some index -> String.sub key (index + 1) (String.length key - index - 1)
              | None -> key
            in
            { Node_http.status = 200
            ; response_body = Node_http.Binary body
            ; content_type = asset_content_type stored_type asset_type
            ; extra_headers =
                cors_headers
                @ [ "content-disposition", "inline; filename=\"" ^ filename ^ "\""
                  ; "x-asset-type", asset_type
                  ; "x-asset-size", string_of_int (Node_buffer.length body)
                  ]
            })
       | "PUT" ->
         let size = Node_buffer.length request.body in
         let encrypted_limit = if Index_store.graph_e2ee registry.index_store graph_id then max_asset_size * 2 else max_asset_size in
         if size > encrypted_limit then error_response 413 "asset too large"
         else begin
           let content_type = match Js.Dict.get request.headers "content-type" with Some value -> value | None -> "application/octet-stream" in
           let checksum = match Js.Dict.get request.headers "x-amz-meta-checksum" with Some value -> value | None -> "" in
           Asset_store.put registry.asset_store ~key ~body:request.body ~content_type ~checksum ~asset_type;
           json_response 200 "{\"ok\":true}"
         end
       | "POST" ->
         (match body_json request with
          | None -> bad_request "missing body"
          | Some object_ ->
            (match object_string object_ "action", object_string object_ "checksum" with
             | Some "prepare", Some checksum ->
               let size_valid =
                 match object_number object_ "size" with
                 | Some size -> size >= 0. && size <= float_of_int max_asset_size && Float.is_integer size
                 | None -> false
               in
               if not (hex_checksum checksum) then bad_request "invalid asset checksum"
               else if not size_valid then bad_request "invalid asset size"
               else json_response 200 "{\"mode\":\"proxy\"}"
             | Some "complete", _ -> bad_request "direct asset upload is unavailable"
             | Some _, _ -> bad_request "invalid asset checksum"
             | None, _ -> bad_request "invalid asset upload action"))
       | "DELETE" ->
         Asset_store.delete registry.asset_store key;
         json_response 200 "{\"ok\":true}"
       | _ -> error_response 405 "method not allowed")


let scope_allowed claims required =
  match claims.Auth.scope with
  | None -> false
  | Some scope -> List.mem required (String.split_on_char ' ' scope |> List.filter (fun value -> value <> ""))

let semantic_required_scope http_method =
  match http_method with
  | "GET" -> "logseq/read"
  | _ -> "logseq/write"

let handle_semantic_surface registry request =
  let path = path_of_target request.Node_http.target in
  if not (String.length path >= 14 && String.sub path 0 14 = "/api/v1/graphs") then None
  else
    match auth_claims ~allow_pat:true registry request with
    | None -> Some (error_response 401 "unauthorized")
    | Some ({ Auth.sub = Some user_id; _ } as claims) ->
      let parts = String.split_on_char '/' path |> List.filter (fun value -> value <> "") in
      (match parts with
       | [ "api"; "v1"; "graphs" ] when request.http_method = "GET" ->
         if not (scope_allowed claims "logseq/read") then Some (error_response 403 "insufficient scope")
         else
         let graphs =
           Index_store.list_graphs registry.index_store user_id
           |> List.filter (fun graph ->
                match claims.Auth.pat_graph_id with
                | Some graph_id -> graph_id = graph.Index_store.graph_id
                | None -> true)
         in
         let graph_json (graph : Index_store.graph) =
           let number_or_null = function Some value -> Printf.sprintf "%.0f" value | None -> "null" in
           "{" ^ String.concat ","
             [ json_field "role" (json_nullable_string graph.role)
             ; json_field "updated-at" (number_or_null graph.updated_at)
             ; json_field "graph-name" (json_nullable_string graph.graph_name)
             ; json_field "schema-version" (json_nullable_string graph.schema_version)
             ; json_field "invited-by" (json_nullable_string graph.invited_by)
             ; json_field "graph-id" (json_string graph.graph_id)
             ; json_field "graph-ready-for-use?" (if graph.graph_ready_for_use then "true" else "false")
             ; json_field "created-at" (number_or_null graph.created_at)
             ; json_field "graph-e2ee?" (if graph.graph_e2ee then "true" else "false")
             ] ^ "}"
         in
         Some (json_response 200 ("{\"graphs\":[" ^ String.concat "," (List.map graph_json graphs) ^ "]}"))
       | "api" :: "v1" :: "graphs" :: graph_id :: _ ->
         if not (scope_allowed claims (semantic_required_scope request.http_method)) then
           Some (error_response 403 "insufficient scope")
         else if (match claims.pat_graph_id with Some allowed -> allowed <> graph_id | None -> false) then
           Some (error_response 403 "forbidden")
         else if not (Index_store.has_access registry.index_store graph_id user_id) then
           Some (error_response 403 "forbidden")
         else begin
           match parts, request.http_method with
           | [ "api"; "v1"; "graphs"; graph_id'; "e2ee"; "public-keys" ], "GET" when graph_id' = graph_id ->
             if not (Index_store.graph_e2ee registry.index_store graph_id) then Some (error_response 400 "operation requires an E2EE graph")
             else
               let key_json (user_id, public_key) =
                 "{\"user-id\":" ^ json_string user_id ^ ",\"public-key\":" ^ json_string public_key ^ "}"
               in
               Some (json_response 200 ("{\"keys\":[" ^ String.concat "," (List.map key_json (Index_store.graph_member_public_keys registry.index_store graph_id)) ^ "]}"))
           | _ ->
           let graph = get_or_create registry graph_id in
           let conn = Graph_store.conn graph.store in
           let broadcast () = broadcast_changed registry graph () in
           Semantic.handle registry.asset_store graph.store conn broadcast claims graph_id (Index_store.graph_e2ee registry.index_store graph_id) request.Node_http.target request
         end
       | _ -> Some not_found)
    | Some _ -> Some (error_response 401 "unauthorized")

let handle registry request =
  if request.Node_http.target = "/health" && request.http_method = "GET" then
    json_response 200 {|{"ok":true}|}
  else if path_of_target request.target = "/openapi.json" && request.http_method = "GET" then
    json_response 200 (Openapi_spec.document (match Js.Dict.get process_env "COGNITO_ISSUER" with Some issuer -> issuer | None -> ""))
  else if request.http_method = "OPTIONS" then
    { Node_http.status = 204; response_body = Node_http.Text ""; content_type = "application/json"; extra_headers = cors_headers }
  else
    match handle_index_surface registry request with
    | Some response -> response
    | None ->
      (match handle_semantic_surface registry request with
       | Some response -> response
       | None ->
      (match handle_personal_access_tokens registry request (path_of_target request.target) with
       | Some response -> response
       | None ->
      if path_of_target request.target = Discussion_push.device_path
      then
        (match auth_claims registry request with
         | Some claims ->
           (match Discussion_push.handle_register registry.index_store claims request with
            | Some response -> response
            | None -> not_found)
         | None -> error_response 401 "unauthorized")
      else if String.length (path_of_target request.target) >= 8
         && String.sub (path_of_target request.target) 0 8 = "/assets/"
      then handle_assets registry request
      else
      (match split_sync_path request.target with
       | Some ("", _) -> bad_request "missing graph id"
       | Some (graph_id, tail) ->
         if admin_token_valid registry request then handle_sync registry graph_id tail request
         else
           (match authenticated_user registry request with
            | Some user_id when Index_store.has_access registry.index_store graph_id user_id ->
              handle_sync registry graph_id tail ~account:user_id request
            | Some _ -> error_response 403 "forbidden"
            | None -> error_response 401 "unauthorized")
       | None -> not_found)))
