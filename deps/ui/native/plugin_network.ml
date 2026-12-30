(* Portable plugin network service.

   The plugin never receives a socket or an ambient fetch primitive. It sends
   a validated request specification through the broker; this host service
   performs it with the platform's existing Lui_plugin_fetch/libcurl client.
   Redirects are not followed: a redirect target could leave the manifest's
   domain allowlist, and following it inside libcurl would bypass broker
   policy. Redirect statuses are data for the plugin instead. *)

open Plugin_protocol

let emit_event = ref (fun (_ : string) (_ : Json.t) -> ())
let stream_cancelled_hook = ref (fun (_ : string) (_ : int) -> ())

let response_header_wire_bytes (name, value) =
  String.length name + String.length value + 4

let valid_response_header (name, value) =
  name <> "" && valid_utf8 name && valid_utf8 value
  && String.length name <= max_network_header_name_bytes
  && String.length value <= max_network_header_value_bytes

let valid_response_headers headers =
  let wire_bytes =
    List.fold_left (fun total header -> total + response_header_wire_bytes header) 0 headers
  in
  List.length headers <= max_network_header_count
  && wire_bytes <= max_network_response_headers_bytes
  && List.for_all valid_response_header headers

(* Response metadata must fit the plugin wire budget, but real-world sites
   routinely carry multi-kilobyte policy headers (github.com's CSP is over
   4 KiB). Those headers are optional metadata, not evidence that the response
   itself is malformed: omit entries that cannot cross the wire and truncate
   the tail deterministically instead of failing the whole fetch. The status
   line remains strict; content-type ordinarily survives because it is one of
   the first response headers. *)
let response_headers_for_wire headers =
  let rec loop count wire_bytes kept = function
    | [] -> List.rev kept
    | header :: rest ->
        let item_bytes = response_header_wire_bytes header in
        if count < max_network_header_count
           && wire_bytes + item_bytes <= max_network_response_headers_bytes
           && valid_response_header header
        then loop (count + 1) (wire_bytes + item_bytes) (header :: kept) rest
        else loop count wire_bytes kept rest
  in
  loop 0 0 [] headers

let valid_response_status status = status >= 100 && status <= 599

let response_of_lui response body_cap =
  if not (valid_utf8 response.Lui_plugin_fetch.body) then Error Runtime_failure
  else if String.length response.Lui_plugin_fetch.body > body_cap then Error Resource_limit
  else
    let headers = response_headers_for_wire response.Lui_plugin_fetch.headers in
    if not (valid_response_status response.Lui_plugin_fetch.status)
       || not (valid_response_headers headers)
    then Error Runtime_failure
    else
      Ok
        { network_status = response.Lui_plugin_fetch.status
        ; network_response_headers = headers
        ; network_response_body = response.Lui_plugin_fetch.body
        }

let private_target_denied ~allow_private request =
  (not allow_private) && network_private_host request.network_host

let perform_request ~allow_private request ~body_cap ~timeout_ms =
  match validate_network_request request with
  | Error error -> Error error
  | Ok () when private_target_denied ~allow_private request -> Error Permission_denied
  | Ok () ->
      let lui_request =
        { (Lui_plugin_fetch.request request.network_url) with
          meth = request.network_method
        ; headers = request.network_headers
        ; body = Option.value ~default:"" request.network_body
        ; follow_redirects = false
        ; timeout_ms
        ; allow_private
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

let fetch ~allow_private request =
  if private_target_denied ~allow_private request then Ui_task.resolve (Error Permission_denied)
  else if not (Lui_plugin_fetch.available ()) then Ui_task.resolve (Error Unsupported)
  else
    let task, finish, _ = Ui_task.pending () in
    ignore
      (Thread.create
         (fun () ->
           let result =
             match with_fetch_slot (fun () ->
               perform_request ~allow_private request ~body_cap:max_network_response_body_bytes
                 ~timeout_ms:network_fetch_timeout_ms)
             with
             | result -> result
             | exception _ -> Error Runtime_failure
           in
           Host.enqueue (fun () -> finish result))
         ());
    task

exception Stream_cancelled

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
  let max_bytes = Result.get_ok (Moji.length_of_int Bytes cap) in
  Moji.truncate ~max_bytes text

let emit_chunks text emit_chunk =
  let data = Moji.Utf8.to_string text in
  let start = ref 0 and stop = ref 0 in
  let flush () =
    if !stop > !start then emit_chunk (String.sub data !start (!stop - !start));
    start := !stop
  in
  if String.length data <= max_network_stream_chunk_bytes then begin
    if data <> "" then emit_chunk data
  end else begin
    Moji.iter (fun scalar ->
      let width = Uchar.utf_8_byte_length scalar in
      if !stop - !start + width > max_network_stream_chunk_bytes then flush ();
      stop := !stop + width) text;
    flush ()
  end

let transport_error_text error =
  let text = if error = "" then "network request failed" else error in
  utf8_prefix (Moji.Utf8.of_string_lossy text) 512

let emit_transport_error stream text =
  emit stream "error" [ "error", Json.String (Moji.Utf8.to_string text) ]

let status_of_header_block raw =
  match String.split_on_char '\n' raw with
  | status_line :: _ ->
      let parts = List.filter (( <> ) "") (String.split_on_char ' ' (String.trim status_line)) in
      (match parts with
       | version :: status :: _ when String.length version >= 5 && String.sub version 0 5 = "HTTP/" ->
           int_of_string_opt status
       | _ -> None)
  | [] -> None

let debug_enabled () =
  match Sys.getenv_opt "LOGSEQ_PLUGIN_DEBUG" with
  | Some ("1" | "true" | "yes") -> true
  | _ -> false

let run_stream_progressive stream request =
  let failed = ref false in
  let response_emitted = ref false in
  let truncated = ref false in
  let body_bytes = ref 0 in
  let chunk_events = ref 0 in
  let wire_chunks = ref 0 in
  let wire_bytes = ref 0 in
  let decoder = Moji.Utf8.Decoder.create () in
  let pending = Buffer.create 4096 in
  let first_body_flush = ref false in
  let debug = debug_enabled () in
  let state_lock = Mutex.create () in
  let flush_timer = ref None in
  let fail_locked text =
    if not !failed then begin
      failed := true;
      emit stream "error" [ "error", Json.String text ]
    end
  in
  let fail text = Mutex.protect state_lock (fun () -> fail_locked text) in
  let emit_body_text_locked text =
    let allowed = utf8_prefix text (max_network_stream_bytes - !body_bytes) in
    let size = String.length (Moji.Utf8.to_string allowed) in
    body_bytes := !body_bytes + size;
    emit_chunks allowed (fun chunk ->
      incr chunk_events;
      emit stream "chunk" [ "chunk", Json.String chunk ]);
    if size < String.length (Moji.Utf8.to_string text) then truncated := true
  in
  (* Socket reads are a transport segmentation, not the plugin wire
     segmentation. Deliver the first bytes immediately (progressive
     consumers can start parsing), then coalesce pending wire bytes up to
     the documented event-chunk size. Small long-lived streams still get a
     time-based flush: SSE events are often far below 8 KiB and must not
     starve while the response remains open. *)
  let flush_pending_locked () =
    if not !failed && Buffer.length pending > 0 then begin
      let data = Buffer.to_bytes pending in
      Buffer.clear pending;
      match Moji.Utf8.Decoder.feed decoder data with
      | Error _ -> fail_locked "response body is not valid UTF-8"
      | Ok text -> if not !truncated then emit_body_text_locked text
    end
  in
  let flush_timer_fire () =
    Mutex.protect state_lock (fun () ->
      flush_timer := None;
      flush_pending_locked ())
  in
  let cancel_flush_timer () =
    let timer = Mutex.protect state_lock (fun () ->
      let timer = !flush_timer in
      flush_timer := None;
      timer)
    in
    Option.iter Host.clear_timeout timer
  in
  let flush_terminal ~clean_eof =
    Mutex.protect state_lock (fun () ->
      flush_pending_locked ();
      if clean_eof && not !failed then
        match Moji.Utf8.Decoder.finish decoder with
        | Ok () -> ()
        | Error _ -> fail_locked "response body is not valid UTF-8")
  in
  let ensure_not_cancelled () =
    if not (stream_not_cancelled stream) then raise Stream_cancelled
  in
  let on_headers raw =
    ensure_not_cancelled ();
    if not !failed then
      match status_of_header_block raw with
      | Some status when status >= 100 && status < 200 -> ()
      | Some status ->
          let headers = response_headers_for_wire (Lui_plugin_fetch.Private.parse_headers raw) in
          if not (valid_response_status status) || not (valid_response_headers headers) then
            fail "invalid response metadata"
          else begin
            response_emitted := true;
            emit stream "response"
              [ "status", Json.Number (float_of_int status)
              ; "headers", network_headers_value headers
              ]
          end
      | None -> fail "invalid response metadata"
  in
  let on_chunk wire_chunk =
    ensure_not_cancelled ();
    Mutex.protect state_lock (fun () ->
      if not !failed then begin
        incr wire_chunks;
        wire_bytes := !wire_bytes + String.length wire_chunk;
        Buffer.add_string pending wire_chunk;
        if (not !first_body_flush) || Buffer.length pending >= max_network_stream_chunk_bytes then begin
          first_body_flush := true;
          flush_pending_locked ()
        end else if !flush_timer = None then
          flush_timer := Some (Host.set_timeout flush_timer_fire 50)
      end)
  in
  let result =
    Plugin_stream_transport.perform
      ~url:request.network_url
      ~meth:request.network_method
      ~headers:(List.map (fun (name, value) -> name ^ ": " ^ value) request.network_headers)
      ~body:(Option.value ~default:"" request.network_body)
      ~timeout_ms:(Int64.of_int network_stream_timeout_ms)
      ~on_headers ~on_chunk
  in
  cancel_flush_timer ();
  if stream_not_cancelled stream then
    flush_terminal ~clean_eof:(match result with Ok _ -> true | Error _ -> false);
  (match result with
   | Error error ->
       if not !failed && stream_not_cancelled stream then
         emit_transport_error stream (transport_error_text error)
   | Ok _ ->
       if not !failed then begin
         if not !response_emitted then
           emit stream "error" [ "error", Json.String "missing response headers" ]
         else
           emit stream "done" [ "truncated", Json.Bool !truncated ]
       end);
  if debug then
    Printf.eprintf
      "[plugin:%s] stream %d finished: wire_chunks=%d wire_bytes=%d chunk_events=%d body_bytes=%d truncated=%b result=%s\n%!"
      stream.stream_plugin stream.stream_id !wire_chunks !wire_bytes !chunk_events !body_bytes !truncated
      (match result with
       | _ when not (stream_not_cancelled stream) -> "cancelled"
       | Ok _ -> "ok"
       | Error error -> "error:" ^ Moji.Utf8.to_string (transport_error_text error));
  remove_stream stream

let run_stream_buffered ~allow_private stream request =
  let lui_request =
    { (Lui_plugin_fetch.request request.network_url) with
      meth = request.network_method
    ; headers = request.network_headers
    ; body = Option.value ~default:"" request.network_body
    ; follow_redirects = false
    ; timeout_ms = network_stream_timeout_ms
    ; allow_private
    }
  in
  let result = (try Lui_plugin_fetch.perform lui_request with error -> Error (Printexc.to_string error)) in
  match result with
  | Error error ->
      emit_transport_error stream (transport_error_text error);
      remove_stream stream
  | Ok response ->
      match Moji.Utf8.of_string response.Lui_plugin_fetch.body with
      | Error _ ->
        emit stream "error" [ "error", Json.String "response body is not valid UTF-8" ];
        remove_stream stream
      | Ok text ->
        let headers = response_headers_for_wire response.Lui_plugin_fetch.headers in
        if not (valid_response_status response.Lui_plugin_fetch.status)
           || not (valid_response_headers headers)
        then begin
          emit stream "error" [ "error", Json.String "invalid response metadata" ];
          remove_stream stream
        end
        else begin
          let truncated = String.length response.Lui_plugin_fetch.body > max_network_stream_bytes in
          let body = utf8_prefix text max_network_stream_bytes in
          emit stream "response"
            [ "status", Json.Number (float_of_int response.Lui_plugin_fetch.status)
            ; "headers", network_headers_value headers
            ];
          emit_chunks body (fun chunk -> emit stream "chunk" [ "chunk", Json.String chunk ]);
          emit stream "done" [ "truncated", Json.Bool truncated ];
          remove_stream stream
        end

let run_stream ~allow_private stream request =
  if Plugin_stream_transport.available () then run_stream_progressive stream request
  else run_stream_buffered ~allow_private stream request

let fetch_stream plugin ~allow_private request =
  match validate_network_request request with
  | Error error -> Ui_task.resolve (Error error)
  | Ok () when private_target_denied ~allow_private request -> Ui_task.resolve (Error Permission_denied)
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
            if should_start then ignore (Thread.create (fun () -> run_stream ~allow_private stream request) ())
          in
          Ui_task.resolve (Ok (id, start))
      end

let cancel_stream plugin stream_id =
  Mutex.lock streams_lock;
  let owner = plugin_id_value plugin in
  let accepted =
    match Hashtbl.find_opt streams stream_id with
    | Some stream when stream.stream_plugin = owner ->
        stream.stream_cancelled <- true;
        Hashtbl.remove streams stream_id;
        true
    | _ -> false
  in
  Mutex.unlock streams_lock;
  if accepted then !stream_cancelled_hook owner stream_id;
  accepted

let install ~emit =
  emit_event := emit;
  Plugin_broker.network_services_hook :=
    (fun () ->
      if Lui_plugin_fetch.available () then
        Some { Plugin_broker.network_fetch = fetch; network_fetch_stream = fetch_stream; network_cancel_stream = cancel_stream }
      else None)
