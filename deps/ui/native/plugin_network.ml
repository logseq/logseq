(* Portable plugin network service.

   The plugin never receives a socket or an ambient fetch primitive. It sends
   a validated request specification through the broker; this host service
   performs it with the platform's existing Lui_plugin_fetch/libcurl client.
   Redirects are not followed: a redirect target could leave the manifest's
   domain allowlist, and following it inside libcurl would bypass broker
   policy. Redirect statuses are data for the plugin instead. *)

open Plugin_protocol

let emit_event = ref (fun (_ : string) (_ : Json.t) -> ())

let valid_response_headers headers =
  let wire_bytes =
    List.fold_left
      (fun total (name, value) -> total + String.length name + utf8_byte_length value + 4)
      0 headers
  in
  List.length headers <= max_network_header_count
  && wire_bytes <= max_network_response_headers_bytes
  && List.for_all
       (fun (name, value) ->
         name <> "" && valid_utf8 name && valid_utf8 value
         && String.length name <= max_network_header_name_bytes
         && utf8_byte_length value <= max_network_header_value_bytes)
       headers

let valid_response_status status = status >= 100 && status <= 599

let response_of_lui response body_cap =
  if not (valid_utf8 response.Lui_plugin_fetch.body) then Error Runtime_failure
  else if utf8_byte_length response.Lui_plugin_fetch.body > body_cap then Error Resource_limit
  else if not (valid_response_status response.Lui_plugin_fetch.status)
          || not (valid_response_headers response.Lui_plugin_fetch.headers)
  then Error Runtime_failure
  else
    Ok
      { network_status = response.Lui_plugin_fetch.status
      ; network_response_headers = response.Lui_plugin_fetch.headers
      ; network_response_body = response.Lui_plugin_fetch.body
      }

let perform_request request ~body_cap ~timeout_ms =
  match validate_network_request request with
  | Error error -> Error error
  | Ok () ->
      let lui_request =
        { (Lui_plugin_fetch.request request.network_url) with
          meth = request.network_method
        ; headers = request.network_headers
        ; body = Option.value ~default:"" request.network_body
        ; follow_redirects = false
        ; timeout_ms
        }
      in
      (match (try Lui_plugin_fetch.perform lui_request with _ -> Error "transport") with
       | Error _ -> Error Runtime_failure
       | Ok response -> response_of_lui response body_cap)

let active_lock = Mutex.create ()
let active_fetches = ref 0

let with_fetch_slot f =
  Mutex.lock active_lock;
  let accepted = !active_fetches < 8 in
  if accepted then incr active_fetches;
  Mutex.unlock active_lock;
  if not accepted then Error Resource_limit
  else
    Fun.protect
      ~finally:(fun () ->
        Mutex.lock active_lock;
        decr active_fetches;
        Mutex.unlock active_lock)
      f

let fetch request =
  if not (Lui_plugin_fetch.available ()) then Ui_task.resolve (Error Unsupported)
  else
    let task, finish, _ = Ui_task.pending () in
    ignore
      (Thread.create
         (fun () ->
           let result =
             match with_fetch_slot (fun () ->
               perform_request request ~body_cap:max_network_response_body_bytes
                 ~timeout_ms:network_fetch_timeout_ms)
             with
             | result -> result
             | exception _ -> Error Runtime_failure
           in
           Host.enqueue (fun () -> finish result))
         ());
    task

type stream = {
  stream_id : int;
  stream_plugin : string;
  mutable stream_started : bool;
  mutable stream_cancelled : bool;
}

let streams_lock = Mutex.create ()
let streams : (int, stream) Hashtbl.t = Hashtbl.create 8
let next_stream_id = ref 0

let stream_live stream =
  Mutex.lock streams_lock;
  let live =
    match Hashtbl.find_opt streams stream.stream_id with
    | Some current -> current == stream && not current.stream_cancelled
    | None -> false
  in
  Mutex.unlock streams_lock;
  live

let stream_not_cancelled stream =
  Mutex.lock streams_lock;
  let live = not stream.stream_cancelled in
  Mutex.unlock streams_lock;
  live

let emit stream kind fields =
  if stream_live stream then
    let payload =
      Json.Object
        ( [ "streamId", Json.Number (float_of_int stream.stream_id)
          ; "type", Json.String kind ]
        @ fields )
    in
    Host.enqueue (fun () ->
      if stream_not_cancelled stream then !emit_event stream.stream_plugin payload)

let remove_stream stream =
  Mutex.lock streams_lock;
  (match Hashtbl.find_opt streams stream.stream_id with
   | Some current when current == stream -> Hashtbl.remove streams stream.stream_id
   | _ -> ());
  Mutex.unlock streams_lock

let cancel_plugin plugin =
  Mutex.lock streams_lock;
  let matching =
    Hashtbl.fold
      (fun id stream acc -> if stream.stream_plugin = plugin then (id, stream) :: acc else acc)
      streams []
  in
  List.iter
    (fun (id, stream) ->
      stream.stream_cancelled <- true;
      Hashtbl.remove streams id)
    matching;
  Mutex.unlock streams_lock

let utf8_prefix text cap =
  let length = String.length text in
  let cap = min cap length in
  let rec scan index finish =
    if index >= cap then finish
    else
      let code = Char.code text.[index] in
      let width =
        if code < 0x80 then 1
        else if code < 0xe0 then 2
        else if code < 0xf0 then 3
        else 4
      in
      if index + width <= cap then scan (index + width) (index + width) else finish
  in
  String.sub text 0 (scan 0 0)

let utf8_chunks text size =
  let length = String.length text in
  let rec loop start acc =
    if start >= length then List.rev acc
    else
      let piece = utf8_prefix (String.sub text start (length - start)) size in
      let stop = start + String.length piece in
      if stop = start then List.rev acc else loop stop (piece :: acc)
  in
  loop 0 []

let transport_error_text error =
  let text = if error = "" then "network request failed" else error in
  if utf8_byte_length text > 512 then utf8_prefix text 512 else text

let run_stream stream request =
  let lui_request =
    { (Lui_plugin_fetch.request request.network_url) with
      meth = request.network_method
    ; headers = request.network_headers
    ; body = Option.value ~default:"" request.network_body
    ; follow_redirects = false
    ; timeout_ms = network_stream_timeout_ms
    }
  in
  let result = (try Lui_plugin_fetch.perform lui_request with error -> Error (Printexc.to_string error)) in
  match result with
  | Error error ->
      emit stream "error" [ "error", Json.String (transport_error_text error) ];
      remove_stream stream
  | Ok response ->
      if not (valid_utf8 response.Lui_plugin_fetch.body) then begin
        emit stream "error" [ "error", Json.String "response body is not valid UTF-8" ];
        remove_stream stream
      end
      else if not (valid_response_status response.Lui_plugin_fetch.status)
              || not (valid_response_headers response.Lui_plugin_fetch.headers)
      then begin
        emit stream "error" [ "error", Json.String "invalid response metadata" ];
        remove_stream stream
      end
      else begin
        let truncated = utf8_byte_length response.Lui_plugin_fetch.body > max_network_stream_bytes in
        let body =
          if truncated then utf8_prefix response.Lui_plugin_fetch.body max_network_stream_bytes
          else response.Lui_plugin_fetch.body
        in
        emit stream "response"
          [ "status", Json.Number (float_of_int response.Lui_plugin_fetch.status)
          ; "headers", network_headers_value response.Lui_plugin_fetch.headers
          ];
        List.iter
          (fun chunk -> emit stream "chunk" [ "chunk", Json.String chunk ])
          (utf8_chunks body max_network_stream_chunk_bytes);
        emit stream "done" [ "truncated", Json.Bool truncated ];
        remove_stream stream
      end

let fetch_stream plugin request =
  match validate_network_request request with
  | Error error -> Ui_task.resolve (Error error)
  | Ok () ->
      if not (Lui_plugin_fetch.available ()) then Ui_task.resolve (Error Unsupported)
      else begin
        Mutex.lock streams_lock;
        let plugin_id = plugin_id_value plugin in
        let plugin_count, total_count =
          Hashtbl.fold
            (fun _ stream (plugin_count, total) ->
              (plugin_count + (if stream.stream_plugin = plugin_id then 1 else 0), total + 1))
            streams (0, 0)
        in
        let accepted = plugin_count < 4 && total_count < 32 && !next_stream_id < max_int in
        if accepted then incr next_stream_id;
        let id = !next_stream_id in
        let stream = { stream_id = id; stream_plugin = plugin_id; stream_started = false; stream_cancelled = false } in
        if accepted then Hashtbl.replace streams id stream;
        Mutex.unlock streams_lock;
        if not accepted then Ui_task.resolve (Error Resource_limit)
        else
          let start () =
            Mutex.lock streams_lock;
            let should_start = not stream.stream_started && not stream.stream_cancelled && Hashtbl.mem streams id in
            if should_start then stream.stream_started <- true;
            Mutex.unlock streams_lock;
            if should_start then ignore (Thread.create (fun () -> run_stream stream request) ())
          in
          Ui_task.resolve (Ok (id, start))
      end

let install ~emit =
  emit_event := emit;
  Plugin_broker.network_services_hook :=
    (fun () ->
      if Lui_plugin_fetch.available () then
        Some { Plugin_broker.network_fetch = fetch; network_fetch_stream = fetch_stream }
      else None)
