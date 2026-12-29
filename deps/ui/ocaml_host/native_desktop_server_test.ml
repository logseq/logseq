let check condition fmt =
  Printf.ksprintf (fun message -> if not condition then failwith message) fmt

let pass name = Printf.printf "ok - %s\n%!" name

let assoc name = function
  | `Assoc fields -> List.assoc_opt name fields
  | _ -> None

let string_value = function
  | Some (`String value) -> Some value
  | _ -> None

let option_bind value fn =
  match value with
  | Some value -> fn value
  | None -> None

let last_insert_dry_run = ref None

let unexpected_lifecycle _ = failwith "Unexpected lifecycle request"

let fake_invoke method_name args =
  match method_name with
  | "list_pages" ->
      check (Array.length args >= 1) "list_pages received no options argument";
      Ok (Js.Json.JArray [| Js.Json.JObject [ "name", Js.Json.JString "fake-page" ] |])
  | "get_page_data" ->
      Ok
        (Js.Json.JObject
           [ "name"
           , (if Array.length args > 0 then args.(0) else Js.Json.JNull)
           ; "blocks", Js.Json.JArray [||]
           ])
  | "show_msg" | "close_msg" | "get_state_from_store"
  | "get_current_graph" | "get_user_configs" | "get_app_info" | "get_info"
  | "check_current_is_db_graph" | "insert_block" | "datascript_query" | "q" ->
      Ok (Js.Json.JArray [| Js.Json.JString method_name; Js.Json.JArray args |])
  | "search" -> Ok (Js.Json.JArray [||])
  | "upsert_nodes" | "move_blocks" ->
      Ok (Js.Json.JObject [ "moved", Js.Json.JBoolean false ])
  | "insert_block_tree" ->
      last_insert_dry_run :=
        (if Array.length args > 1 then
           match Native_json.field "dry-run" args.(1) with
           | Some (Js.Json.JBoolean value) -> Some value
           | _ -> Some false
         else Some false);
      Ok (Js.Json.JObject [ "blocks", Js.Json.JArray [||] ])
  | other -> Error ("unexpected fake method: " ^ other)

let test_method_mapping () =
  check
    (Native_api_dispatcher.resolve_real_api_method "logseq.cli.getPageData"
     = Some "cli@get_page_data")
    "external camelCase method did not resolve to wire method";
  check
    (Native_api_dispatcher.internal_method "cli@get_page_data" = Some "get_page_data")
    "wire method did not resolve to SDK method";
  check
    (Native_api_dispatcher.internal_method "cli@unknown" = None)
    "unknown cli method was exposed";
  check
    (Native_api_dispatcher.resolve_real_api_method "logseq.cli.XMLHttp"
     = Some "cli@xml_http")
    "acronym method did not use the desktop snake_case boundary rule";
  (match Native_api_dispatcher.invoke fake_invoke ~method_:"logseq.cli.listPages" ~args:Js.Json.JNull with
   | Error Native_api_dispatcher.Invalid_arguments -> ()
   | _ -> failwith "dispatcher accepted missing positional args");
  let control_text = Printf.sprintf "control%ctext" (Char.chr 1) in
  let encoded = Native_json.stringify_js (Js.Json.JString control_text) in
  (match (try Some (Yojson.Safe.from_string encoded) with Yojson.Json_error _ -> None) with
   | Some (`String value) when value = control_text -> ()
   | _ -> failwith "JSON string encoding did not escape control characters");
  (match
     Native_api_dispatcher.invoke fake_invoke ~method_:"logseq.cli.getPageData"
       ~args:(Js.Json.JArray [| Js.Json.JString "Page" |])
   with
   | Ok (`Json (Js.Json.JObject fields)) ->
       check
         (Native_json.field "name" (Js.Json.JObject fields) = Some (Js.Json.JString "Page"))
         "dispatcher did not pass positional args"
   | _ -> failwith "dispatcher invocation failed");
  pass "method mapping and dispatch"

let test_config () =
  let path =
    Filename.concat (Filename.get_temp_dir_name ())
      (Printf.sprintf "logseq-native-server-config-%d.edn" (Unix.getpid ()))
  in
  let config =
    { Native_server_config.host = "127.0.0.1"; port = 0; tokens = [ { Native_server_config.server_token_name = "first"; server_token_value = "alpha" }; { server_token_name = "second"; server_token_value = "beta" } ]
    ; autostart = true; mcp_enabled = true
    }
  in
  let oc = open_out path in
  output_string oc "{:ui/theme :dark}";
  close_out oc;
  Native_server_config.save ~path config;
  let loaded = Native_server_config.load ~path () in
  check
    (loaded.host = config.host && loaded.port = config.port
     && loaded.tokens = config.tokens && loaded.autostart && loaded.mcp_enabled)
    "server config did not round-trip";
  let ic = open_in path in
  let saved = really_input_string ic (in_channel_length ic) in
  close_in ic;
  check
    (try ignore (Str.search_forward (Str.regexp_string "ui/theme") saved 0); true
     with Not_found -> false)
    "saving server config dropped unrelated config entries";
  check
    (try ignore (Str.search_forward (Str.regexp_string ":name \"first\"") saved 0); true
     with Not_found -> false)
    "saving server config did not preserve token names";
  check
    (Native_server_config.validate_auth_token ~tokens:config.tokens (Some "Bearer alpha"))
    "valid bearer token rejected";
  check
    (not (Native_server_config.validate_auth_token ~tokens:config.tokens (Some "Bearer gamma")))
    "invalid bearer token accepted";
  check
    (not (Native_server_config.validate_auth_token ~tokens:config.tokens None))
    "missing bearer token accepted";
  let permissions = (Unix.stat path).Unix.st_perm land 0o777 in
  check (permissions = 0o600) "server config permissions were %#o" permissions;
  let oc = open_out path in
  output_string oc "{:server/tokens [{:name \"other-window\" :value \"gamma\"}]}";
  close_out oc;
  let patched =
    Native_server_config.save_patch ~path
      { Native_server_config.patch_host = Some "localhost"
      ; patch_port = None
      ; patch_tokens = None
      ; patch_autostart = None
      ; patch_mcp_enabled = None
      }
  in
  check
    (patched.host = "localhost"
     && patched.tokens
        = [ { Native_server_config.server_token_name = "other-window"
            ; server_token_value = "gamma"
            } ])
    "patch save resurrected stale in-memory tokens";
  let repair_path = path ^ ".repair" in
  let oc = open_out repair_path in
  output_string oc "{:server/port 65536}";
  close_out oc;
  let repaired =
    Native_server_config.save_patch ~path:repair_path
      { Native_server_config.patch_host = None
      ; patch_port = Some 12315
      ; patch_tokens = None
      ; patch_autostart = None
      ; patch_mcp_enabled = None
      }
  in
  check (repaired.port = 12315) "valid replacement port did not repair invalid on-disk port";
  let malformed = path ^ ".malformed" in
  let oc = open_out malformed in
  output_string oc "{:server/port";
  close_out oc;
  (match (try ignore (Native_server_config.load ~path:malformed ()); `Loaded with _ -> `Failed) with
   | `Failed -> ()
   | `Loaded -> failwith "malformed server config loaded successfully");
  let legacy_port = path ^ ".legacy-port" in
  let oc = open_out legacy_port in
  output_string oc
    "{:server/host \"127.0.0.1\" :server/port \"12315\" :server/autostart true :server/mcp-enabled? true}";
  close_out oc;
  let loaded_legacy = Native_server_config.load ~path:legacy_port () in
  check
    (loaded_legacy.port = 12315 && loaded_legacy.autostart && loaded_legacy.mcp_enabled)
    "legacy string server/port did not load";
  let normalized =
    Native_server_config.save_patch ~path:legacy_port
      { Native_server_config.empty_patch with patch_mcp_enabled = Some false }
  in
  check
    (normalized.port = 12315 && not normalized.mcp_enabled)
    "save_patch failed on legacy string server/port";
  let invalid_string_port = path ^ ".invalid-string-port" in
  let oc = open_out invalid_string_port in
  output_string oc "{:server/port \"not-a-port\"}";
  close_out oc;
  (match
     (try ignore (Native_server_config.load ~path:invalid_string_port ()); `Loaded
      with _ -> `Failed)
   with
   | `Failed -> ()
   | `Loaded -> failwith "non-numeric string server/port loaded successfully");
  let mistyped = path ^ ".mistyped" in
  let oc = open_out mistyped in
  output_string oc "{:server/port \"not-a-port\" :server/autostart \"true\"}";
  close_out oc;
  (match (try ignore (Native_server_config.load ~path:mistyped ()); `Loaded with _ -> `Failed) with
   | `Failed -> ()
   | `Loaded -> failwith "mistyped server config silently loaded defaults");
  pass "server config and auth"

let test_server_control () =
  let path =
    Filename.concat (Filename.get_temp_dir_name ())
      (Printf.sprintf "logseq-native-server-control-%d.edn" (Unix.getpid ()))
  in
  Unix.putenv "LOGSEQ_SERVER_CONFIG" path;
  Native_server_config.save ~path
    { Native_server_config.default with port = 0; autostart = false };
  let control = Native_server_control.init ~lifecycle:unexpected_lifecycle fake_invoke in
  check
    ((Native_server_control.get_state control).server_status = "stopped")
    "server control did not begin stopped";
  (match Native_server_control.start control with
   | Ok () -> ()
   | Error error -> failwith ("server control failed to start: " ^ error));
  check
    ((Native_server_control.get_state control).server_status = "running")
    "server control did not publish running state";
  let token =
    { Ui_services.server_token_name = "control"; server_token_value = "control-token" }
  in
  (match
     Native_server_control.set_config control
       { Native_server_control.empty_patch with patch_tokens = Some [ token ] }
   with
   | Ok () -> ()
   | Error error -> failwith ("server control failed to save tokens: " ^ error));
  check
    ((Native_server_control.get_state control).server_tokens = [ token ])
    "server control did not publish saved tokens";
  check
    ((Native_server_config.load ~path ()).tokens
     = [ { Native_server_config.server_token_name = "control"
         ; server_token_value = "control-token"
         } ])
    "server control did not persist token metadata";
  Native_server_control.receive_switches control ~http:true ~mcp:false ~status:"running";
  let service = Option.get (Ui_services.desktop_server ()) in
  check (service.server_set_mcp_enabled true = Ok ()) "could not enable MCP";
  let state = Native_server_control.get_state control in
  check (state.server_mcp_enabled && state.server_status = "running"
         && (Native_server_config.load ~path ()).mcp_enabled
         && state.server_tokens = [token])
    "MCP should reconfigure the running server without losing tokens";
  (match Native_server_control.restart control with
   | Ok () -> ()
   | Error error -> failwith ("server control failed to restart: " ^ error));
  check
    ((Native_server_control.get_state control).server_status = "running")
    "server control was not running after restart";
  let restarted_state = Native_server_control.get_state control in
  check (restarted_state.server_port > 0) "server control did not publish the bound restart port";
  let probe = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  (match Unix.connect probe (Unix.ADDR_INET (Unix.inet_addr_loopback, restarted_state.server_port)) with
   | () -> Unix.close probe
   | exception exn ->
       (try Unix.close probe with _ -> ());
       raise exn);
  (match Native_server_control.stop control with
   | Ok () -> ()
   | Error error -> failwith ("server control failed to stop: " ^ error));
  check
    ((Native_server_control.get_state control).server_status = "closed")
    "server control did not publish closed state";
  service.server_set_feature_enabled true;
  let enabled = service.server_get_state () in
  check (enabled.server_feature_enabled && enabled.server_status = "running"
         && not enabled.server_autostart && enabled.server_tokens = [token])
    "Enabling HTTP should start the listener without changing launch preferences or tokens";
  service.server_set_feature_enabled false;
  let disabled = service.server_get_state () in
  check (not disabled.server_feature_enabled && disabled.server_status = "closed")
    "Disabling HTTP should stop the listener";
  check (service.server_set_mcp_enabled false = Ok ()
         && (service.server_get_state ()).server_status = "closed")
    "Disabling MCP should leave a stopped listener closed";
  check (service.server_set_mcp_enabled true = Ok ()) "could not enable MCP with HTTP off";
  let mcp = service.server_get_state () in
  check (mcp.server_feature_enabled && mcp.server_mcp_enabled && mcp.server_status = "running"
         && not mcp.server_autostart && mcp.server_tokens = [token])
    "Enabling MCP should start HTTP without changing launch preferences or tokens";
  Native_server_control.shutdown ();
  pass "server control lifecycle and config"

let mcp_headers ?session_id port =
  [ "host", "127.0.0.1:" ^ string_of_int port
  ; "accept", "application/json, text/event-stream"
  ; "content-type", "application/json"
  ]
  @ match session_id with Some id -> [ "mcp-session-id", id ] | None -> []

let session_header response =
  match
    List.find_opt
      (fun (name, _) -> String.equal (String.lowercase_ascii name) "mcp-session-id")
      response.Native_mcp_transport.headers
  with
  | Some (_, value) -> value
  | None -> failwith "initialize response did not include Mcp-Session-Id"

let sse_json response =
  match response.Native_mcp_transport.body with
  | Native_mcp_transport.Sse_messages frames -> List.map Yojson.Safe.from_string frames
  | _ -> failwith "response was not an SSE message response"

let post_json transport ?session_id port body =
  Native_mcp_transport.handle_post transport
    ~headers:(mcp_headers ?session_id port)
    ~body

let test_mcp_transport () =
  let port = 12315 in
  let server = Native_mcp_tools.create_server fake_invoke in
  let transport = Native_mcp_transport.create ~server ~host:"127.0.0.1" ~port in
  let initialize =
    {|{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"0"}}}|}
  in
  let response = post_json transport port initialize in
  check (response.status = 200) "initialize status was %d" response.status;
  let session_id = session_header response in
  let init_json = match sse_json response with [ json ] -> json | _ -> failwith "initialize produced no single SSE frame" in
  (match assoc "result" init_json with
   | Some result ->
       check (string_value (assoc "protocolVersion" result) = Some "2025-11-25")
         "unexpected negotiated MCP protocol version"
   | None -> failwith "initialize response had no result");
  let initialized =
    {|{"jsonrpc":"2.0","method":"notifications/initialized"}|}
  in
  let response = post_json transport ~session_id port initialized in
  check (response.status = 202) "initialized notification status was %d" response.status;
  let list_request =
    {|{"jsonrpc":"2.0","id":2,"method":"tools/list"}|}
  in
  let response = post_json transport ~session_id port list_request in
  let tools_json = match sse_json response with [ json ] -> json | _ -> failwith "tools/list produced no single SSE frame" in
  let tools =
    match option_bind (assoc "result" tools_json) (assoc "tools") with
    | Some (`List tools) -> tools
    | _ -> failwith "tools/list response had no tools array"
  in
  let names = List.filter_map (fun tool -> string_value (assoc "name" tool)) tools in
  List.iter
    (fun name -> check (List.mem name names) "tools/list missing %s" name)
    (Native_mcp_tools.tool_names ());
  let insert_tool =
    match List.find_opt (fun tool -> string_value (assoc "name" tool) = Some "insertBlockTree") tools with
    | Some tool -> tool
    | None -> failwith "insertBlockTree missing from tools/list"
  in
  let insert_schema = assoc "inputSchema" insert_tool in
  check
    (option_bind insert_schema (assoc "$defs") <> None
     && option_bind insert_schema (assoc "required") <> None)
    "insertBlockTree recursive input schema was not advertised";
  let call_request =
    {|{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"listPages","arguments":{}}}|}
  in
  let response = post_json transport ~session_id port call_request in
  let call_json = match sse_json response with [ json ] -> json | _ -> failwith "tools/call produced no single SSE frame" in
  let text =
    match option_bind (assoc "result" call_json) (assoc "content") with
    | Some (`List (first :: _)) -> string_value (assoc "text" first)
    | _ -> None
  in
  check
    (match text with
     | Some text ->
         (try ignore (Str.search_forward (Str.regexp_string "fake-page") text 0); true
          with Not_found -> false)
     | None -> false)
    "listPages result did not include fake page";
  let notification_batch = "[" ^ initialized ^ "]" in
  let response = post_json transport ~session_id port notification_batch in
  check (response.status = 202) "notification-only batch status was %d" response.status;
  let batch_list_request =
    "[" ^ {|{"jsonrpc":"2.0","id":6,"method":"tools/list"}|} ^ "," ^ initialized ^ "]"
  in
  let response = post_json transport ~session_id port batch_list_request in
  let batch_frames = sse_json response in
  check
    (match batch_frames with
     | [ json ] -> (
         match assoc "id" json with
         | Some (`Int 6) -> true
         | _ -> false)
     | _ -> false)
    "mixed MCP batch did not return exactly one response frame";
  let dry_run_call =
    {|{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"insertBlockTree","arguments":{"targetId":"00000000-0000-0000-0000-000000000000","position":"append","blocks":[{"title":"hello"}],"dry-run":true}}}|}
  in
  let response = post_json transport ~session_id port dry_run_call in
  check (response.status = 200) "dry-run tools/call status was %d" response.status;
  check (!last_insert_dry_run = Some true) "dry-run argument was not forwarded as true";
  let invalid_call =
    {|{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"insertBlockTree","arguments":{"blocks":[{"title":"hello"}]}}}|}
  in
  let response = post_json transport ~session_id port invalid_call in
  let invalid_json = match sse_json response with [ json ] -> json | _ -> failwith "invalid tools/call produced no single SSE frame" in
  let invalid_is_error =
    match option_bind (assoc "result" invalid_json) (assoc "isError") with
    | Some (`Bool value) -> value
    | _ -> false
  in
  check invalid_is_error "schema-invalid tools/call did not return an MCP tool error";
  let get_response =
    Native_mcp_transport.handle_get transport
      ~headers:
        [ "host", "127.0.0.1:" ^ string_of_int port
        ; "accept", "text/event-stream"
        ; "mcp-session-id", session_id
        ]
  in
  check
    (get_response.status = 200
     && get_response.body = Native_mcp_transport.Open_sse_stream)
    "GET /mcp did not open an SSE stream";
  let unsupported_version =
    Native_mcp_transport.handle_post transport
      ~headers:(mcp_headers ~session_id port @ [ "mcp-protocol-version", "1999-01-01" ])
      ~body:list_request
  in
  check (unsupported_version.status = 400) "unsupported MCP protocol version status was %d" unsupported_version.status;
  let reinitialize = post_json transport ~session_id port initialize in
  check (reinitialize.status = 400) "initialize on an active session status was %d" reinitialize.status;
  let batch_initialize = "[" ^ initialize ^ "," ^ initialized ^ "]" in
  let batch_response = post_json transport port batch_initialize in
  check (batch_response.status = 400) "batched initialize status was %d" batch_response.status;
  check (Native_mcp_transport.session_count transport = 1) "invalid initialize requests changed session count";
  let parse_failure = post_json transport port "{" in
  check (parse_failure.status = 400) "malformed MCP JSON status was %d" parse_failure.status;
  (match parse_failure.body with
   | Native_mcp_transport.Json body ->
       check
         (try ignore (Str.search_forward (Str.regexp_string "Parse error") body 0); true
          with Not_found -> false)
         "malformed MCP JSON did not return a parse error: %s" body
   | _ -> failwith "malformed MCP JSON did not return a JSON error");
  let delete_response =
    Native_mcp_transport.handle_delete transport
      ~headers:
        [ "host", "127.0.0.1:" ^ string_of_int port
        ; "mcp-session-id", session_id
        ]
  in
  check (delete_response.status = 200) "DELETE /mcp status was %d" delete_response.status;
  check (Native_mcp_transport.session_count transport = 0) "DELETE /mcp did not remove the session";
  let response = post_json transport ~session_id port list_request in
  check (response.status = 404) "deleted session status was %d" response.status;
  let missing_response = post_json transport port list_request in
  check (missing_response.status = 400) "missing session status was %d" missing_response.status;
  let unknown_get =
    Native_mcp_transport.handle_get transport
      ~headers:
        [ "host", "127.0.0.1:" ^ string_of_int port
        ; "accept", "text/event-stream"
        ; "mcp-session-id", session_id
        ]
  in
  check (unknown_get.status = 404) "unknown GET session status was %d" unknown_get.status;
  let unknown_delete =
    Native_mcp_transport.handle_delete transport
      ~headers:
        [ "host", "127.0.0.1:" ^ string_of_int port
        ; "mcp-session-id", session_id
        ]
  in
  check (unknown_delete.status = 404) "unknown DELETE session status was %d" unknown_delete.status;
  let bad_accept = Native_mcp_transport.handle_post transport ~headers:(List.filter (fun (name, _) -> name <> "accept") (mcp_headers port)) ~body:list_request in
  check (bad_accept.status = 406) "POST /mcp without both accept types status was %d" bad_accept.status;
  let ipv6_transport = Native_mcp_transport.create ~server ~host:"::1" ~port in
  let ipv6_response =
    Native_mcp_transport.handle_post ipv6_transport
      ~headers:
        [ "host", "[::1]:" ^ string_of_int port
        ; "accept", "application/json, text/event-stream"
        ; "content-type", "application/json"
        ]
      ~body:initialize
  in
  check (ipv6_response.status = 200) "IPv6 loopback initialize status was %d" ipv6_response.status;
  pass "MCP initialize, tools, call, and session delete"

type http_response =
  { status : int
  ; headers : (string * string) list
  ; body : string
  }

let response_header response name = List.assoc_opt name response.headers

let write_all fd text =
  let bytes = Bytes.unsafe_of_string text in
  let rec loop offset =
    if offset < String.length text then
      let written = Unix.write fd bytes offset (String.length text - offset) in
      loop (offset + written)
  in
  loop 0

let read_all fd =
  let buffer = Bytes.create 8192 in
  let out = Buffer.create 8192 in
  let rec loop () =
    match Unix.read fd buffer 0 (Bytes.length buffer) with
    | 0 -> Buffer.contents out
    | n ->
        Buffer.add_subbytes out buffer 0 n;
        loop ()
  in
  loop ()

let read_with_timeout fd timeout =
  match Unix.select [ fd ] [] [] timeout with
  | [], _, _ -> None
  | _ -> (
      let buffer = Bytes.create 8192 in
      match Unix.read fd buffer 0 (Bytes.length buffer) with
      | 0 -> Some ""
      | n -> Some (Bytes.sub_string buffer 0 n)
      | exception Unix.Unix_error _ -> Some "")

let read_all_with_timeout fd timeout =
  let out = Buffer.create 1024 in
  let deadline = Unix.gettimeofday () +. timeout in
  let rec loop () =
    let remaining = deadline -. Unix.gettimeofday () in
    if remaining <= 0. then failwith "timed out waiting for stream close"
    else
      match read_with_timeout fd remaining with
      | None -> failwith "timed out waiting for stream close"
      | Some "" -> Buffer.contents out
      | Some data ->
          Buffer.add_string out data;
          loop ()
  in
  loop ()

let substring_index text pattern start =
  let text_len = String.length text and pattern_len = String.length pattern in
  let rec loop index =
    if index + pattern_len > text_len then None
    else if String.sub text index pattern_len = pattern then Some index
    else loop (index + 1)
  in
  loop start

let decode_chunked body =
  let out = Buffer.create (String.length body) in
  let rec loop offset =
    match substring_index body "\r\n" offset with
    | None -> ()
    | Some line_end ->
        let size_text = String.sub body offset (line_end - offset) in
        let size_text =
          match String.index_opt size_text ';' with
          | Some index -> String.sub size_text 0 index
          | None -> size_text
        in
        (match int_of_string_opt ("0x" ^ String.trim size_text) with
         | None -> ()
         | Some 0 -> ()
         | Some size ->
             let data_start = line_end + 2 in
             if data_start + size <= String.length body then begin
               Buffer.add_substring out body data_start size;
               loop (data_start + size + 2)
             end)
  in
  loop 0;
  Buffer.contents out

let http_request ~port ~meth ~path ?(headers = []) ?(body = "") ?content_length () =
  let fd = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.connect fd (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
  let request =
    Printf.sprintf
      "%s %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\nContent-Length: %d\r\n%s\r\n%s"
      meth path port (Option.value content_length ~default:(String.length body))
      (String.concat "" (List.map (fun (name, value) -> name ^ ": " ^ value ^ "\r\n") headers))
      body
  in
  write_all fd request;
  Unix.shutdown fd Unix.SHUTDOWN_SEND;
  let raw = read_all fd in
  Unix.close fd;
  let header_end =
    match substring_index raw "\r\n\r\n" 0 with
    | Some index -> index
    | None -> failwith "HTTP response missing header terminator"
  in
  let head = String.sub raw 0 header_end in
  let body = String.sub raw (header_end + 4) (String.length raw - header_end - 4) in
  let lines = String.split_on_char '\n' head in
  let status =
    match lines with
    | status_line :: _ -> (
        match String.split_on_char ' ' (String.trim status_line) with
        | _http :: status :: _ -> int_of_string status
        | _ -> failwith "malformed HTTP status line")
    | [] -> failwith "empty HTTP response"
  in
  let headers =
    List.filter_map
      (fun line ->
        let line = String.trim line in
        match String.index_opt line ':' with
        | Some index when index > 0 ->
            Some
              ( String.lowercase_ascii (String.sub line 0 index)
              , String.trim (String.sub line (index + 1) (String.length line - index - 1)) )
        | _ -> None)
      (match lines with _ :: rest -> rest | [] -> [])
  in
  let body =
    match List.assoc_opt "transfer-encoding" headers with
    | Some encoding when String.lowercase_ascii encoding = "chunked" -> decode_chunked body
    | _ -> body
  in
  { status; headers; body }

let test_http_integration () =
  let actions = Atomic.make [] in
  let lifecycle action = Atomic.set actions (action :: Atomic.get actions) in
  let server = Native_desktop_server.create ~lifecycle fake_invoke in
  let config =
    { Native_server_config.default with
      port = 0; tokens = [ { Native_server_config.server_token_name = "test"; server_token_value = "token" } ]; mcp_enabled = true
    }
  in
  match Native_desktop_server.start server config with
  | Error error -> failwith ("server failed to start: " ^ error)
  | Ok _initial_port -> (
      match Native_desktop_server.restart server config with
      | Error error -> failwith ("server failed to restart: " ^ error)
      | Ok port ->
          check (Native_desktop_server.is_running server) "server was not running after restart";
          check (Native_desktop_server.port server = Some port) "server did not report its restart port";
          Fun.protect
            ~finally:(fun () -> Native_desktop_server.stop server)
            (fun () ->
          let root =
            http_request ~port ~meth:"GET" ~path:"/" ()
          in
          check (root.status = 200) "unauthenticated / status was %d" root.status;
          let preflight =
            http_request ~port ~meth:"OPTIONS" ~path:"/api" ()
          in
          check (preflight.status = 204) "CORS preflight status was %d" preflight.status;
          let unauthorized =
            http_request ~port ~meth:"POST" ~path:"/api"
              ~headers:[ "Content-Type", "application/json" ]
              ~body:{|{"method":"logseq.cli.listPages","args":[{}]}|} ()
          in
          check (unauthorized.status = 401) "unauthenticated /api status was %d" unauthorized.status;
          let oversized =
            http_request ~port ~meth:"POST" ~path:"/api"
              ~headers:[ "Content-Type", "application/json" ]
              ~content_length:(1024 * 1024 + 1) ()
          in
          check (oversized.status = 413) "oversized /api status was %d" oversized.status;
          check
            (response_header oversized "access-control-allow-origin" = Some "*")
            "oversized /api response omitted CORS allow-origin";
          let request_api body =
            http_request ~port ~meth:"POST" ~path:"/api"
              ~headers:[ "Content-Type", "application/json"; "Authorization", "Bearer token" ]
              ~body:(Yojson.Safe.to_string (`Assoc body)) () in
          let method_field = "method", `String "logseq.App.getCurrentGraph" in
          check ((request_api [method_field]).status = 200) "omitted args should mean zero arguments";
          check ((request_api [method_field; "args", `Null]).status = 400) "null args should be invalid";
          let api method_ args =
            request_api ["method", `String method_; "args", `List args] in
          let result method_ args =
            let response = api method_ args in
            check (response.status = 200) "%s returned %d: %s" method_ response.status response.body;
            Yojson.Safe.from_string response.body in
          let denied = http_request ~port ~meth:"POST" ~path:"/api"
            ~body:{|{"method":"logseq.App.quit"}|} () in
          check (denied.status = 401) "quit must require authentication";
          check ((api "logseq.App.relaunch" [`Bool true]).status = 400)
            "relaunch must reject extra arguments";
          check ((api "logseq.UI.quit" []).status = 500) "UI.quit is not an app command";
          check ((api "logseq.App.plugin.quit" []).status = 500) "nested names must not quit";
          check (Atomic.get actions = []) "invalid requests changed app lifecycle";
          let verify_action response expected =
            check (response.status = 200 && response.body = "null")
              "lifecycle request returned %d: %s" response.status response.body;
            (* The connection may close before the callback runs. *)
            let deadline = Unix.gettimeofday () +. 2. in
            while Atomic.get actions <> expected && Unix.gettimeofday () < deadline do
              Thread.delay 0.005
            done;
            check (Atomic.get actions = expected) "wrong lifecycle action"
          in
          verify_action (request_api ["method", `String "logseq.App.relaunch"]) [`Relaunch];
          verify_action (api "logseq.App.quit" []) [`Quit; `Relaunch];
          check (result "logseq.cli.listPages" [`Assoc []] = `List [`Assoc ["name", `String "fake-page"]])
            "listPages did not return the expected page";
          List.iter (fun (method_, leaf, args) ->
            check (result method_ args = `List [`String leaf; `List args])
              "%s did not forward the expected SDK name and arguments" method_)
            [ "logseq.App.getCurrentGraph", "get_current_graph", []
            ; "logseq.App.getStateFromStore", "get_state_from_store", [`String "ui/theme"]
            ; "logseq.App.getAppInfo", "get_app_info", []
            ; "logseq.App.getInfo", "get_info", [`String "version"]
            ; "logseq.App.checkCurrentIsDBGraph", "check_current_is_db_graph", []
            ; "logseq.App.getUserConfigs", "get_user_configs", []
            ; "logseq.Editor.insertBlock", "insert_block",
              [`String "00000000-0000-0000-0000-000000000000"; `String "Hello λ"; `Assoc ["sibling", `Bool true]]
            ; "logseq.DB.datascriptQuery", "datascript_query", [`String "[:find ?e :where [?e :block/title]]"]
            ; "logseq.UI.showMsg", "show_msg", [`String "Hello"]
            ; "logseq.UI.closeMsg", "close_msg", [`String "key"]
            ; "logseq.DB.q", "q", [`String "(page \"Task\")"]
            ];
          check (result "logseq.Editor.search" [`String "Task"] = `List [])
            "Editor and App should share search";
          last_insert_dry_run := None;
          ignore (result "logseq.cli.insertBlockTree" [`Assoc []; `Assoc ["dry-run", `Bool true]]);
          check (!last_insert_dry_run = Some true) "HTTP insertBlockTree dropped dry-run";
          Native_desktop_server.update_config server { config with tokens = [] };
          let revoked = api "logseq.cli.listPages" [`Assoc []] in
          check (revoked.status = 401) "deleted bearer token retained /api access";
          Native_desktop_server.update_config server config;
          List.iter (fun method_ ->
            let response = api method_ [] in
            check (response.status = 500 &&
              string_value (assoc "error" (Yojson.Safe.from_string response.body))
                = Some ("Unknown desktop API method: " ^ method_))
              "Expected unknown method for %s, got %s" method_ response.body)
            [ "logseq.App.queryElementRect"; "logseq.Editor.queryElementById"
            ; "logseq.App.registerPluginUiItem"; "logseq.UI.checkSlotValid"; "logseq.Unknown.showMsg"; "logseq.cli.unknownMethod" ];
          let initialize =
            http_request ~port ~meth:"POST" ~path:"/mcp"
              ~headers:
                [ "Content-Type", "application/json"
                ; "Accept", "application/json, text/event-stream"
                ; "Authorization", "Bearer token"
                ]
              ~body:{|{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"0"}}}|} ()
          in
          check (initialize.status = 200) "HTTP initialize status was %d body=%s" initialize.status initialize.body;
          check
            (List.mem_assoc "mcp-session-id" initialize.headers)
            "HTTP initialize did not expose mcp-session-id";
          check
            (try ignore (Str.search_forward (Str.regexp_string "event: message") initialize.body 0); true
             with Not_found -> false)
            "HTTP initialize was not SSE framed: %s" initialize.body;
          let session_id = List.assoc "mcp-session-id" initialize.headers in
          let stream_fd = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
          Unix.connect stream_fd (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
          write_all stream_fd
            (Printf.sprintf
               "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nAccept: text/event-stream\r\nAuthorization: Bearer token\r\nMcp-Session-Id: %s\r\nConnection: close\r\n\r\n"
               port session_id);
          let stream_head =
            match read_with_timeout stream_fd 3.0 with
            | Some data when data <> "" -> data
            | _ -> failwith "GET /mcp stream did not send response headers"
          in
          check
            (try ignore (Str.search_forward (Str.regexp_string "200") stream_head 0); true
             with Not_found -> false)
            "GET /mcp stream did not return 200: %s" stream_head;
          let delete =
            http_request ~port ~meth:"DELETE" ~path:"/mcp"
              ~headers:
                [ "Authorization", "Bearer token"
                ; "Mcp-Session-Id", session_id
                ]
              ()
          in
          check (delete.status = 200) "HTTP DELETE /mcp status was %d" delete.status;
          let stream_rest = read_all_with_timeout stream_fd 2.0 in
          Unix.close stream_fd;
          check (String.length stream_rest > 0) "GET /mcp stream did not close after session delete";
          pass "loopback HTTP API and MCP initialize"))


let test_mcp_disabled () =
  let server = Native_desktop_server.create ~lifecycle:unexpected_lifecycle fake_invoke in
  let config =
    { Native_server_config.default with
      port = 0; tokens = [ { Native_server_config.server_token_name = "test"; server_token_value = "token" } ]; mcp_enabled = false
    }
  in
  match Native_desktop_server.start server config with
  | Error error -> failwith ("API-only server failed to start: " ^ error)
  | Ok port ->
      Fun.protect
        ~finally:(fun () -> Native_desktop_server.stop server)
        (fun () ->
          let api =
            http_request ~port ~meth:"POST" ~path:"/api"
              ~headers:[ "Content-Type", "application/json"; "Authorization", "Bearer token" ]
              ~body:{|{"method":"logseq.cli.listPages","args":[{}]}|} ()
          in
          check (api.status = 200) "API-only /api status was %d" api.status;
          let mcp =
            http_request ~port ~meth:"POST" ~path:"/mcp"
              ~headers:
                [ "Content-Type", "application/json"
                ; "Accept", "application/json, text/event-stream"
                ; "Authorization", "Bearer token"
                ]
              ~body:{|{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"0"}}}|} ()
          in
          check (mcp.status = 404) "disabled /mcp status was %d" mcp.status);
  pass "API-only mode disables MCP route"

let test_scoped_server () =
  let module D = Native_desktop_server in
  let server = D.create ~lifecycle:ignore fake_invoke in
  let config = { Native_server_config.default with port = 0; mcp_enabled = true;
    tokens = List.map (fun key -> Native_server_config.{server_token_name=key; server_token_value=key})
      ["first"; "second"] } in
  let port = D.start server config |> Result.get_ok in
  Fun.protect ~finally:(fun () -> D.stop server) (fun () ->
    let grant () =
      let live = Atomic.make true in
      let token, revoke = D.register_agent server ~live ~requests:(Native_mcp_transport.requests ())
        (Mcp_kit.Server.create ~name:"Test" ~version:"1" ()) |> Result.get_ok in
      token, live, revoke in
    let post ?session ?(path="/mcp") token body =
      let headers = ["Authorization", "Bearer " ^ token; "Content-Type","application/json";
        "Accept","application/json, text/event-stream"] @
        Option.to_list (Option.map (fun v -> "Mcp-Session-Id", v) session) in
      http_request ~port ~meth:"POST" ~headers ~path ~body () in
    let init = {|{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"0"}}}|} in
    let session_for key = List.assoc "mcp-session-id" (post key init).headers in
    let first, live, revoke = grant () in
    let second, other, _ = grant () in
    let session = session_for first in
    let list = {|{"jsonrpc":"2.0","id":2,"method":"tools/list"}|} in
    check ((post ~path:"/api" first "{}").status = 401) "scoped credential accepted on /api";
    check ((post ~session first list).status = 200) "scoped MCP session was rejected";
    List.iter (fun key -> check ((post ~session key list).status = 404)
      "MCP session crossed caller boundary") [second; "first"];
    let admin = session_for "first" in
    check ((post ~session:admin "second" list).status = 404) "admin sessions crossed callers";
    revoke ();
    check (not (Atomic.get live) && (post ~session first list).status = 401) "revoked token was accepted";
    check (Atomic.get other && (post second init).status = 200) "revocation affected another client";
    D.update_config server {config with mcp_enabled = false};
    D.update_config server config;
    check (not (Atomic.get other) && (post second init).status = 401) "toggling MCP restored a grant";
    let _, final, _ = grant () in
    D.stop server;
    check (not (Atomic.get final)) "server shutdown kept a live grant");
  pass "isolated scoped MCP access, revocation and server shutdown"

let test_chat_sign_in_across_windows () =
  let module C = Chats_client in
  let retry_after_write key value =
    let exe = Sys.executable_name in
    let pid = Unix.create_process exe [|exe; "--save-chat-preference"; key; value|]
      Unix.stdin Unix.stdout Unix.stderr in
    check (snd (Unix.waitpid [] pid) = Unix.WEXITED 0) "other window failed to save %s" key;
    let request = ref None in
    let worker : C.worker = {provider=ChatGPT; write=(fun cmd -> request := cmd); pending=None} in
    Hashtbl.add C.workers ChatGPT worker;
    let cancel = C.sign_in ChatGPT "" ignore in
    let cmd = Option.get !request in
    cancel ();
    check (C.str "host" cmd = "test-host") "retry changed the shared host";
    cmd in
  Platform.local_storage_set "chats.host" "test-host";
  let pending = retry_after_write C.pending_client "pending" in
  check (Native_json.field "client" pending = Some (Js.Json.JString "pending")
         && Native_json.field "subject" pending = None)
    "retry missed the client issued in another window";
  let verified = retry_after_write C.registration
    {|{"client":"verified","subject":"user","reconsent":true}|} in
  check (C.str "client" verified = "verified" && C.str "subject" verified = "user"
         && C.field "reconsent" verified = Js.Json.JBoolean true)
    "retry missed the verified account in another window";
  pass "ChatGPT retries use the latest registration across windows"

let test_chats_route () =
  let module C = Native_server_control in
  let control = C.init ~lifecycle:unexpected_lifecycle fake_invoke in
  ignore (C.stop control);
  Unix.putenv "LOGSEQ_CHATS_ORIGIN" "http://localhost:3001/";
  check (Result.is_error (C.start control) && (C.get_state control).server_status = "error")
    "invalid Chats origin did not publish a startup error";
  Unix.putenv "LOGSEQ_CHATS_ORIGIN" "https://logseq.example";
  check (C.start control = Ok () && (C.get_state control).server_status = "running")
    "could not retry after correcting the Chats origin";
  ignore (C.stop control);
  let server = Native_desktop_server.create ~lifecycle:ignore fake_invoke in
  let config = {Native_server_config.default with host="127.0.0.1"; port=0} in
  let port = Result.get_ok (Native_desktop_server.start server config) in
  Fun.protect ~finally:(fun () -> Native_desktop_server.stop server) (fun () ->
    let get path = http_request ~port ~meth:"GET" ~path () in
    check ((get "/").status = 200) "Chats replaced the desktop route";
    check ((get "/chats").status = 403) "Chats accepted a request without an origin";
    let fd = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
    let input = Unix.in_channel_of_descr fd in
    Fun.protect ~finally:(fun () -> close_in_noerr input) (fun () ->
      Unix.setsockopt_float fd Unix.SO_RCVTIMEO 3.;
      Unix.connect fd (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
      write_all fd (Printf.sprintf
        "GET /chats HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nOrigin: https://logseq.example\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n" port);
      check (String.starts_with ~prefix:"HTTP/1.1 101" (input_line input)) "Chats upgrade failed"));
  pass "Chats shares the desktop port and checks its origin"

let test_port_in_use () =
  let holder = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Fun.protect
    ~finally:(fun () -> Unix.close holder)
    (fun () ->
      Unix.bind holder (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
      Unix.listen holder 1;
      let port =
        match Unix.getsockname holder with
        | Unix.ADDR_INET (_, port) -> port
        | _ -> failwith "holder socket has no port"
      in
      let server = Native_desktop_server.create ~lifecycle:unexpected_lifecycle fake_invoke in
      let config = { Native_server_config.default with host = "127.0.0.1"; port } in
      match Native_desktop_server.start server config with
      | Ok _ ->
          Native_desktop_server.stop server;
          failwith "server started on a port that is already in use"
      | Error error ->
          let expected =
            Printf.sprintf "127.0.0.1:%d: %s" port (Unix.error_message Unix.EADDRINUSE)
          in
          check (error = expected) "port-in-use error was %S, expected %S" error expected);
  pass "port-in-use error names the address"

let () =
  if Sys.getenv_opt "LOGSEQ_UI_STATE_DIR" = None then
    failwith "Run the desktop server tests with an isolated LOGSEQ_UI_STATE_DIR";
  (match Array.to_list Sys.argv with
   | [_; "--save-chat-preference"; key; value] ->
       Platform.local_storage_set key value; exit 0
   | _ -> ());
  test_method_mapping ();
  test_config ();
  test_server_control ();
  test_mcp_transport ();
  test_http_integration ();
  test_mcp_disabled ();
  test_scoped_server ();
  test_port_in_use ();
  test_chats_route ();
  test_chat_sign_in_across_windows ();
  print_endline "native_desktop_server_test: all tests passed"
