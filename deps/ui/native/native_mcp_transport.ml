type active = {
  session_id : string;
  caller : string option;
  request_id : Yojson.Safe.t;
  cancelled : bool Atomic.t;
}
type requests = active option Atomic.t

let requests () = Atomic.make None

let cancellation requests =
  match Atomic.get requests with
  | Some request -> (fun () -> Atomic.get request.cancelled)
  | None -> (fun () -> true)

type t =
  { server : Mcp_kit.Server.t
  ; allowed_host : string
  ; sessions : (string, string option * Mcp_kit.Server.session) Hashtbl.t
  ; scoped : requests option
  ; lock : Mutex.t
  }

type response_body =
  | Empty
  | Json of string
  | Text of string
  | Sse_messages of string list
  | Open_sse_stream

type response =
  { status : int
  ; headers : (string * string) list
  ; body : response_body
  }

let json_error ?(status = 400) ~code message =
  { status
  ; headers = [ "Content-Type", "application/json" ]
  ; body =
      Json
        (Yojson.Safe.to_string
           (`Assoc
              [ "jsonrpc", `String "2.0"
              ; "error", `Assoc [ "code", `Int code; "message", `String message ]
              ; "id", `Null
              ]))
  }

let text_error status message =
  { status; headers = [ "Content-Type", "text/plain; charset=utf-8" ]; body = Text message }

let empty_response status = { status; headers = []; body = Empty }

let json_response ?(headers = []) status body =
  { status; headers = ("Content-Type", "application/json") :: headers; body = Json body }

let sse_response ?(headers = []) messages =
  { status = 200
  ; headers =
      [ "Content-Type", "text/event-stream"
      ; "Cache-Control", "no-cache"
      ; "Connection", "keep-alive"
      ]
      @ headers
  ; body = Sse_messages messages
  }

let open_sse_response () =
  { status = 200
  ; headers =
      [ "Content-Type", "text/event-stream"
      ; "Cache-Control", "no-cache"
      ; "Connection", "keep-alive"
      ]
  ; body = Open_sse_stream
  }

let new_session_id () =
  Native_server_config.random_hex 16

let authority_host host =
  if String.contains host ':' && not (String.starts_with ~prefix:"[" host)
  then "[" ^ host ^ "]"
  else host

let create ~server ~host ~port =
  { server
  ; allowed_host = authority_host host ^ ":" ^ string_of_int port
  ; sessions = Hashtbl.create 8
  ; scoped = None
  ; lock = Mutex.create ()
  }

let scoped ~requests ~server ~host ~port =
  { (create ~server ~host ~port) with scoped=Some requests }

let header_value headers name =
  let wanted = String.lowercase_ascii name in
  let rec go = function
    | [] -> None
    | (key, value) :: rest ->
        if String.equal (String.lowercase_ascii key) wanted then Some value else go rest
  in
  go headers

let comma_tokens value =
  String.split_on_char ',' value
  |> List.map (fun value -> String.lowercase_ascii (String.trim value))
  |> List.filter (fun value -> value <> "")

let header_includes headers name token =
  match header_value headers name with
  | Some value -> List.exists (String.equal token) (comma_tokens value)
  | None -> false

let valid_host t headers =
  match header_value headers "host" with
  | None -> false
  | Some host -> String.equal host t.allowed_host

let json_method = function
  | `Assoc fields -> (
      match List.assoc_opt "method" fields with
      | Some (`String method_) -> Some method_
      | _ -> None)
  | _ -> None

let is_initialize_json = function
  | `Assoc _ as json -> json_method json = Some "initialize"
  | `List messages -> List.exists (fun json -> json_method json = Some "initialize") messages
  | _ -> false

let initialize_batch_is_invalid = function
  | `List messages -> List.length messages > 1
  | _ -> false

let dispatch_json session json =
  let frames =
    match json with
    | `List messages ->
        List.concat_map
          (fun message -> Mcp_kit.Server.dispatch_session_json_frames session message)
          messages
    | message -> Mcp_kit.Server.dispatch_session_json_frames session message
  in
  List.map Yojson.Safe.to_string frames

let credential headers =
  Native_server_config.bearer_token (header_value headers "authorization")
  |> Option.map Digestif.SHA256.(fun token -> digest_string token |> to_raw_string)

let find_session t headers =
  match header_value headers "mcp-session-id" with
  | None -> None
  | Some id ->
      match Hashtbl.find_opt t.sessions id with
      | Some (owner, session) when owner = credential headers -> Some session
      | _ -> None

let content_type_is_json headers =
  match header_value headers "content-type" with
  | None -> false
  | Some value ->
      let media_type =
        match String.index_opt value ';' with
        | Some index -> String.sub value 0 index
        | None -> value
      in
      String.equal (String.lowercase_ascii (String.trim media_type)) "application/json"

let supported_protocol_versions =
  [ "2025-11-25"; "2025-06-18"; "2025-03-26"; "2024-11-05"; "2024-10-07" ]

let valid_protocol_version headers =
  match header_value headers "mcp-protocol-version" with
  | None -> true
  | Some version -> List.exists (String.equal version) supported_protocol_versions

let unsupported_protocol_version_response headers =
  let version = Option.value (header_value headers "mcp-protocol-version") ~default:"" in
  json_error ~status:400 ~code:(-32000)
    (Printf.sprintf "Bad Request: Unsupported protocol version: %s (supported versions: %s)" version
       (String.concat ", " supported_protocol_versions))

let check_post_headers headers =
  if not (header_includes headers "accept" "application/json" && header_includes headers "accept" "text/event-stream") then
    Error (json_error ~status:406 ~code:(-32000) "Not Acceptable: Client must accept both application/json and text/event-stream")
  else if not (content_type_is_json headers) then
    Error (json_error ~status:415 ~code:(-32000) "Unsupported Media Type: Content-Type must be application/json")
  else Ok ()

let session_id_response_header id = ("Mcp-Session-Id", id)

(* Dispatch is serialized per grant. Cancellation must get through while
   the handler is waiting for a decision on the UI thread. *)
let cancel_request t headers json =
  match t.scoped, json with
  | Some requests, `Assoc fields when
      List.assoc_opt "method" fields = Some (`String "notifications/cancelled") &&
      List.assoc_opt "jsonrpc" fields = Some (`String "2.0") &&
      not (List.mem_assoc "id" fields) && valid_protocol_version headers ->
      (match Atomic.get requests, List.assoc_opt "params" fields with
       | Some active, Some (`Assoc params)
         when Some active.session_id = header_value headers "mcp-session-id" &&
              active.caller = credential headers &&
              Some active.request_id = List.assoc_opt "requestId" params ->
           Atomic.set active.cancelled true;
           true
       | _ -> false)
  | _ -> false

let dispatch t headers session_id session json =
  match t.scoped, json with
  | None, _ -> dispatch_json session json
  | Some requests, `Assoc fields ->
      let active = { session_id; caller=credential headers;
        request_id=Yojson.Safe.Util.member "id" (`Assoc fields); cancelled=Atomic.make false } in
      Atomic.set requests (Some active);
      Fun.protect ~finally:(fun () -> Atomic.set requests None)
        (fun () -> dispatch_json session json)
  | Some _, _ -> dispatch_json session json

let handle_post t ~headers ~body =
  if not (valid_host t headers) then json_error ~status:403 ~code:(-32000) "Forbidden: invalid host"
  else
    match check_post_headers headers with
    | Error response -> response
    | Ok () ->
        let parsed =
          try Ok (Yojson.Safe.from_string body) with Yojson.Json_error message -> Error message
        in
        match parsed with
        | Error message ->
            json_error ~status:400 ~code:(-32700) ("Parse error: " ^ message)
        | Ok parsed when cancel_request t headers parsed -> empty_response 202
        | Ok (`List _) when Option.is_some t.scoped ->
            json_error ~status:400 ~code:(-32600) "Send one request per scoped MCP message"
        | Ok parsed ->
            let initialize = is_initialize_json parsed in
            Mutex.lock t.lock;
            Fun.protect
              ~finally:(fun () -> Mutex.unlock t.lock)
              (fun () ->
                if initialize then begin
                  match header_value headers "mcp-session-id" with
                  | Some id when Hashtbl.mem t.sessions id ->
                      json_error ~status:400 ~code:(-32600) "Invalid Request: Server already initialized"
                  | Some _ ->
                      json_error ~status:400 ~code:(-32000) "Bad Request: No valid session ID provided"
                  | None ->
                      if initialize_batch_is_invalid parsed then
                        json_error ~status:400 ~code:(-32600)
                          "Invalid Request: Only one initialization request is allowed"
                      else begin
                        let session = Mcp_kit.Server.create_session t.server in
                        let id = new_session_id () in
                        let frames = dispatch_json session parsed in
                        Hashtbl.replace t.sessions id (credential headers, session);
                        if frames = [] then empty_response 202
                        else sse_response ~headers:[ session_id_response_header id ] frames
                      end
                end
                else
                  match header_value headers "mcp-session-id", find_session t headers with
                  | None, _ ->
                      json_error ~status:400 ~code:(-32000)
                        "Bad Request: Mcp-Session-Id header is required"
                  | Some _, None ->
                      json_error ~status:404 ~code:(-32001) "Session not found"
                  | Some id, Some session ->
                      if not (valid_protocol_version headers) then unsupported_protocol_version_response headers
                      else
                        let frames = dispatch t headers id session parsed in
                        if frames = [] then empty_response 202
                        else sse_response frames)

let handle_get t ~headers =
  if not (valid_host t headers) then json_error ~status:403 ~code:(-32000) "Forbidden: invalid host"
  else if not (header_includes headers "accept" "text/event-stream") then
    json_error ~status:406 ~code:(-32000) "Not Acceptable: Client must accept text/event-stream"
  else begin
    Mutex.lock t.lock;
    Fun.protect
      ~finally:(fun () -> Mutex.unlock t.lock)
      (fun () ->
        match header_value headers "mcp-session-id", find_session t headers with
        | None, _ -> text_error 400 "Invalid or missing session ID"
        | Some _, None -> json_error ~status:404 ~code:(-32001) "Session not found"
        | Some _, Some _ ->
            if valid_protocol_version headers then open_sse_response ()
            else unsupported_protocol_version_response headers)
  end

let handle_delete t ~headers =
  if not (valid_host t headers) then json_error ~status:403 ~code:(-32000) "Forbidden: invalid host"
  else begin
    Mutex.lock t.lock;
    Fun.protect
      ~finally:(fun () -> Mutex.unlock t.lock)
      (fun () ->
        match header_value headers "mcp-session-id" with
        | None -> text_error 400 "Invalid or missing session ID"
        | Some id -> (
            match find_session t headers with
            | None -> json_error ~status:404 ~code:(-32001) "Session not found"
            | Some _ ->
                if not (valid_protocol_version headers) then unsupported_protocol_version_response headers
                else begin
                  Hashtbl.remove t.sessions id;
                  json_response 200 (Yojson.Safe.to_string (`Assoc [ "ok", `Bool true ]))
                end))
  end

let session_count t =
  Mutex.lock t.lock;
  let count = Hashtbl.length t.sessions in
  Mutex.unlock t.lock;
  count
