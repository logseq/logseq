module Http_server = Logseq_native_http.Http_server

type stream =
  { stream_id : int
  ; close : unit -> unit
  ; owner : string option
  }

type scoped = { endpoint : Native_mcp_backend.transport; live : bool Atomic.t }

type endpoint = {
  path : string;
  handle : port:int -> Logseq_native_http.Http_server.req -> Logseq_native_http.Http_server.res -> unit;
  announce : int -> unit;
}

type loopback = unit -> (endpoint option, string) result

type t =
  { loopback : loopback option
  ; invoke : Native_api_dispatcher.invoke
  ; lifecycle : Native_api_dispatcher.lifecycle -> unit
  ; lock : Mutex.t
  ; mutable server : Http_server.server option
  ; mutable transport : Native_mcp_backend.transport option
  ; mutable bound_port : int option
  ; mutable config : Native_server_config.config
  ; scoped : (string, scoped) Hashtbl.t
  ; mutable next_stream_id : int
  ; streams : (string, stream list) Hashtbl.t
  }

let create ?loopback ~lifecycle invoke =
  { loopback; invoke; lifecycle; lock = Mutex.create (); server = None; transport = None; bound_port = None
  ; scoped = Hashtbl.create 4
  ; config = Native_server_config.default; next_stream_id = 0; streams = Hashtbl.create 8
  }

let current_config t =
  Mutex.lock t.lock;
  let config = t.config in
  Mutex.unlock t.lock;
  config

let drop_grants t keep =
  let closed = Mutex.protect t.lock (fun () ->
    let closed = ref [] in
    Hashtbl.filter_map_inplace (fun hash grant ->
      if keep hash then Some grant
      else (Atomic.set grant.live false; None)) t.scoped;
    Hashtbl.filter_map_inplace (fun _ streams ->
      let remaining = List.filter (fun stream ->
        match stream.owner with
        | Some hash when not (keep hash) -> closed := stream :: !closed; false
        | _ -> true) streams in
      if remaining = [] then None else Some remaining) t.streams;
    !closed) in
  List.iter (fun stream -> stream.close ()) closed

let fingerprint token = Digestif.SHA256.(to_raw_string (digest_string token))
let scoped_prefix = "logseq_agent_"

(* The server keeps only the fingerprint. Each grant has a separate MCP
   registry, so even tools/list and session initialization are scoped. *)
let register_agent t ~live ~create_transport =
  Mutex.protect t.lock (fun () ->
    match t.bound_port with
    | Some port when t.config.mcp_enabled && Atomic.get live &&
                     List.mem t.config.host ["127.0.0.1"; "::1"; "localhost"] ->
        let token = scoped_prefix ^ Native_server_config.random_hex 32 in
        let hash = fingerprint token in
        let endpoint = create_transport ~host:t.config.host ~port in
        Hashtbl.add t.scoped hash { endpoint; live };
        Ok (token, (fun () -> drop_grants t ((<>) hash)))
    | _ -> Error "A running loopback MCP server is required")

let update_config t config =
  Mutex.lock t.lock;
  t.config <- config;
  Mutex.unlock t.lock;
  if not config.mcp_enabled then drop_grants t (fun _ -> false)

let index_html config =
  Printf.sprintf
    "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>Logseq API Server</title></head><body><h1>Logseq API Server</h1><p>POST JSON to <code>http://%s:%d/api</code> with <code>{\"method\":\"logseq.cli.listPages\",\"args\":[{}]}</code>.</p><p>The MCP Streamable HTTP endpoint is <code>http://%s:%d/mcp</code>.</p><p>Endpoints except this page require <code>Authorization: Bearer &lt;token&gt;</code>.</p></body></html>"
    config.Native_server_config.host config.port config.host config.port

let cors_headers =
  [ "Access-Control-Allow-Origin", "*"
  ; "Access-Control-Expose-Headers", "mcp-session-id"
  ]

let preflight_headers =
  cors_headers
  @ [ "Access-Control-Allow-Methods", "GET, POST, DELETE, OPTIONS"
    ; "Access-Control-Allow-Headers", "authorization, content-type, mcp-session-id, mcp-protocol-version"
    ]

let has_header headers name =
  List.exists (fun (key, _) -> String.equal (String.lowercase_ascii key) name) headers

let finish_headers headers = cors_headers @ headers

let write_final res ~status ~headers ~body =
  let headers =
    if has_header headers "content-length" then headers
    else headers @ [ "Content-Length", string_of_int (String.length body) ]
  in
  Http_server.write_head res ~status ~headers:(finish_headers headers);
  if String.length body > 0 then Http_server.write res body;
  Http_server.res_end res

let write_empty res ~status ~headers =
  write_final res ~status ~headers ~body:""

let write_json ?(status = 200) ?(headers = []) res body =
  write_final res ~status ~headers:(("Content-Type", "application/json") :: headers) ~body

let write_json_error ?(status = 500) res message =
  write_json ~status res (Native_json.stringify_js (Native_json.error_json message))

let write_transport_response res (response : Native_mcp_backend.response) =
  match response.body with
  | Native_mcp_backend.Empty -> write_empty res ~status:response.status ~headers:response.headers
  | Native_mcp_backend.Json body ->
      write_final res ~status:response.status ~headers:response.headers ~body
  | Native_mcp_backend.Text body ->
      write_final res ~status:response.status ~headers:response.headers ~body
  | Native_mcp_backend.Sse_messages messages ->
      Http_server.write_head res ~status:response.status ~headers:(finish_headers response.headers);
      List.iter
        (fun message ->
          Http_server.write res ("event: message\ndata: " ^ message ^ "\n\n"))
        messages;
      Http_server.res_end res
  | Native_mcp_backend.Open_sse_stream ->
      Http_server.write_head res ~status:response.status ~headers:(finish_headers response.headers)

let remove_stream t session_id stream_id =
  Mutex.lock t.lock;
  let streams =
    match Hashtbl.find_opt t.streams session_id with
    | Some streams -> List.filter (fun stream -> stream.stream_id <> stream_id) streams
    | None -> []
  in
  if streams = [] then Hashtbl.remove t.streams session_id
  else Hashtbl.replace t.streams session_id streams;
  Mutex.unlock t.lock

let register_stream t req res session_id owner =
  Mutex.lock t.lock;
  t.next_stream_id <- t.next_stream_id + 1;
  let stream_id = t.next_stream_id in
  Mutex.unlock t.lock;
  let close () =
    try Http_server.res_end res with _ -> ()
  in
  let stream = { stream_id; close; owner } in
  let registered = Mutex.protect t.lock (fun () ->
    if Option.fold ~none:true ~some:(Hashtbl.mem t.scoped) owner then begin
      let existing = Option.value (Hashtbl.find_opt t.streams session_id) ~default:[] in
      Hashtbl.replace t.streams session_id (stream :: existing);
      true
    end else false) in
  if registered then Http_server.on_close req (fun () -> remove_stream t session_id stream_id)
  else close ()

let close_streams t session_id =
  Mutex.lock t.lock;
  let streams = Option.value (Hashtbl.find_opt t.streams session_id) ~default:[] in
  Hashtbl.remove t.streams session_id;
  Mutex.unlock t.lock;
  List.iter (fun stream -> stream.close ()) streams

let request_session_id req =
  Http_server.header_lookup (Http_server.req_headers req) "mcp-session-id"

let path_of_url url =
  match String.index_opt url '?' with
  | Some index -> String.sub url 0 index
  | None -> url

let error_message = function
  | Native_api_dispatcher.Missing_method -> 400, ":method of body is missing!"
  | Native_api_dispatcher.Unknown_method method_ -> 500, "Unknown desktop API method: " ^ method_
  | Native_api_dispatcher.Invalid_arguments -> 400, ":args of body must be an array!"
  | Native_api_dispatcher.Unexpected_arguments -> 400, "This method takes no arguments"
  | Native_api_dispatcher.Invocation_error message -> 500, message

let json_body_error body =
  match Native_json.field "error" body with
  | Some Js.Json.JNull | None -> false
  | Some _ -> true

let handle_api t req res =
  match
    (try Some (Native_json.js_of_yojson (Yojson.Safe.from_string (Http_server.req_body req)))
     with Yojson.Json_error _ -> None)
  with
  | None -> write_json_error ~status:400 res "Body{:method :args} is required!"
  | Some body -> (
      match Native_json.string_field "method" body with
      | None -> write_json_error ~status:400 res ":method of body is missing!"
      | Some method_ ->
          let args =
            match Native_json.field "args" body with
            | Some args -> args
            | None -> Js.Json.JArray [||]
          in
          (match Native_api_dispatcher.invoke t.invoke ~method_ ~args with
           | Ok (`Lifecycle action) ->
               (* Shutdown closes active connections, so finish this response first. *)
               write_json ~status:200 res "null";
               t.lifecycle action
           | Ok (`Json result) ->
               let status = if json_body_error result then 500 else 200 in
               write_json ~status res (Native_json.stringify_js result)
           | Error error ->
               let status, message = error_message error in
               write_json_error ~status res message))

let authorized config req =
  Native_server_config.validate_auth_token ~tokens:config.Native_server_config.tokens
    (Http_server.header_lookup (Http_server.req_headers req) "authorization")

let route t req res =
  let config = current_config t in
  let method_ = String.uppercase_ascii (Http_server.req_method req) in
  let path = path_of_url (Http_server.req_url req) in
  let owner = match Native_server_config.bearer_token
    (Http_server.header_lookup (Http_server.req_headers req) "authorization") with
    | Some value when String.starts_with ~prefix:scoped_prefix value -> Some (fingerprint value)
    | _ -> None in
  let endpoint = Mutex.protect t.lock (fun () ->
    match owner with
    | None -> t.transport
    | Some hash ->
        match Hashtbl.find_opt t.scoped hash with
        | Some grant when Atomic.get grant.live -> Some grant.endpoint
        | _ -> None) in
  if method_ = "OPTIONS" then
    write_empty res ~status:204 ~headers:preflight_headers
  else if path = "/" && method_ = "GET" then
    write_final res ~status:200
      ~headers:[ "Content-Type", "text/html; charset=utf-8" ]
      ~body:(index_html config)
  else if (match owner with
    | Some _ -> path <> "/mcp" || not config.mcp_enabled || Option.is_none endpoint
    | None -> not (authorized config req)) then
    write_json_error ~status:401 res "Access Denied!"
  else if path = "/api" && method_ = "POST" then handle_api t req res
  else if path = "/mcp" && config.Native_server_config.mcp_enabled then
    match method_ with
    | "POST" -> (
        match endpoint with
        | Some transport ->
            write_transport_response res
              (transport.Native_mcp_backend.handle_post
                 ~headers:(Http_server.req_headers req)
                 ~body:(Http_server.req_body req))
        | None -> write_json_error ~status:503 res "MCP server is not running")
    | "GET" -> (
        match endpoint with
        | Some transport ->
            let response =
              transport.Native_mcp_backend.handle_get
                ~headers:(Http_server.req_headers req)
            in
            (match response.body, request_session_id req with
             | Native_mcp_backend.Open_sse_stream, Some session_id when response.status = 200 ->
                 register_stream t req res session_id owner
             | _ -> ());
            write_transport_response res response
        | None -> write_json_error ~status:503 res "MCP server is not running")
    | "DELETE" -> (
        match endpoint with
        | Some transport ->
            let session_id = request_session_id req in
            let response =
              transport.Native_mcp_backend.handle_delete
                ~headers:(Http_server.req_headers req)
            in
            (match session_id with
             | Some session_id when response.status = 200 -> close_streams t session_id
             | _ -> ());
            write_transport_response res response
        | None -> write_json_error ~status:503 res "MCP server is not running")
    | _ -> write_json_error ~status:405 res "Method not allowed"
  else write_json_error ~status:404 res "Not found"

let rec start t config =
  stop t;
  let max_body_bytes = 1024 * 1024 in
  update_config t config;
  let ( let* ) = Result.bind in
  let* endpoint = match t.loopback with
    | Some create when config.host = "127.0.0.1" -> create ()
    | _ -> Ok None in
  let server =
    Http_server.create ~max_body_bytes ~error_headers:cors_headers
      (fun req res ->
        match endpoint, Mutex.protect t.lock (fun () -> t.bound_port) with
        | Some extension, Some port when Http_server.req_url req = extension.path ->
            extension.handle ~port req res
        | _ -> route t req res)
  in
  match Http_server.listen server ~port:config.Native_server_config.port ~host:config.host with
  | Error (Unix.Unix_error (error, _, _)) ->
      Http_server.close server;
      Error
        (Printf.sprintf "%s:%d: %s" config.host config.port (Unix.error_message error))
  | Error exn ->
      Http_server.close server;
      Error (Printexc.to_string exn)
  | Ok port ->
      let transport_result =
        if config.mcp_enabled then
          try
            Ok (Some (Native_mcp_backend.create_desktop_transport ~invoke:t.invoke ~host:config.host ~port))
          with exn -> Error (Printexc.to_string exn)
        else Ok None
      in
      match transport_result with
      | Error message ->
          Http_server.close server;
          Error message
      | Ok transport ->
          Mutex.lock t.lock;
          t.server <- Some server;
          t.transport <- transport;
          t.bound_port <- Some port;
          Mutex.unlock t.lock;
          Option.iter (fun extension -> extension.announce port) endpoint;
          Ok port

and stop t =
  Mutex.lock t.lock;
  let server = t.server in
  t.server <- None;
  t.transport <- None;
  t.bound_port <- None;
  Mutex.unlock t.lock;
  drop_grants t (fun _ -> false);
  match server with
  | Some server -> Http_server.close server
  | None -> ()

let restart t config = start t config

let is_running t =
  Mutex.lock t.lock;
  let running = t.server <> None in
  Mutex.unlock t.lock;
  running

let port t =
  Mutex.lock t.lock;
  let port = t.bound_port in
  Mutex.unlock t.lock;
  port

let session_count t =
  Mutex.lock t.lock;
  let transport = t.transport in
  Mutex.unlock t.lock;
  match transport with
  | Some transport -> transport.Native_mcp_backend.session_count ()
  | None -> 0
