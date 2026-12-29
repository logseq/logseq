(* frontend.worker.db-worker-node — Node.js daemon entrypoint for
   db-worker: http server, SSE clients, CORS, admission control via
   graph-lifecycle, server-list registry and graceful stop.

   The cljs proxy {remoteInvoke remoteInvokeBinary} resolves to the
   OCaml worker directly: remoteInvoke = Worker_core.invoke
   (transit in/out), remoteInvokeBinary = Dispatcher.invoke on wire
   args. `thread-api/*` endpoints run in this same process. *)

module E = Db_worker_effect

(* ---- state (cljs defonce atoms) ---- *)

type platform =
  { root_dir : string
  ; storage : Graph_lifecycle.storage
  ; (* cljs platform-node/track-platform-writes drains pending async
       storage writes; OCaml storage writes are synchronous so the
       drain resolves immediately. *)
    drain_writes : unit -> unit E.t
  ; owner_source : string
  ; embedding_config_fingerprint : string
  }

type daemon =
  { host : string
  ; port : int
  ; server : Http_server.server
  ; stop : unit -> bool E.t
  }

(* cljs proxy surface — remoteInvoke + remoteInvokeBinary. *)
type proxy =
  { remote_invoke : string -> string -> string E.t
  ; remote_invoke_binary : string -> string -> string -> Wire.t E.t
  }

let ready : bool ref = ref false

(* *sse-clients — a sink record rather than a bare Http_server.res so
   tests can inject a fake client (cljs rebinds #js {:write ...}; res
   is abstract in the spec). *)
(* Native socket writes apply backpressure to their caller. Browser and
   Node event delivery do not: a slow or paused client must not block a
   transaction commit that is only broadcasting a state update. Queue SSE
   frames per sink and drain them through the platform timer instead. *)
type sse_write_state =
  { sse_write : string -> unit
  ; sse_close : unit -> unit
  ; sse_queue : (string * string * int) Queue.t
  ; sse_mu : Mutex.t
  ; mutable sse_draining : bool
  ; mutable sse_closed : bool
  ; mutable sse_queued_bytes : int
  }

type sse_sink =
  { sink_id : int
  ; native_graph : bool
  ; write : string -> unit
  ; close : unit -> unit
  ; mutable write_state : sse_write_state option }

let sse_write_state_mu = Mutex.create ()

let sse_clients : sse_sink list ref = ref []
(* Native HTTP handlers and the parent watcher run on separate threads.
   The Node runtime already serializes these callbacks. *)
let with_clients : ((unit -> bool) -> bool) ref = ref (fun f -> f ())

let next_sse_sink_id = Atomic.make 0

let fresh_sse_sink_id () = Atomic.fetch_and_add next_sse_sink_id 1 + 1
let server_list_file : string option ref = ref None
let admission : Graph_lifecycle.runtime option ref = ref None
let platform_ref : platform option ref = ref None
let stopping : bool ref = ref false

(* Opt-in because the same daemon executable is also managed by the
   Electron lifecycle supervisor. The self-drawn native host passes
   --shutdown-on-graph-delete; managed Electron workers keep their
   existing lifecycle ownership. *)
let shutdown_on_graph_delete : bool ref = ref false
let requests : unit E.t list ref = ref []

let sse_keepalive_ms = 15000
let invoke_warn_ms = 10000

let server_list_file_path (root_dir : string) : string =
  Server_list.path root_dir

let cors_headers =
  [ "Access-Control-Allow-Origin", "lsp://logseq.com"
  ; "Access-Control-Allow-Methods", "GET,POST,OPTIONS"
  ; "Access-Control-Allow-Headers", "Content-Type,Authorization" ]

let response_headers (headers : (string * string) list) :
    (string * string) list =
  cors_headers @ headers

(* ---- send helpers ---- *)

let send_no_content (res : Http_server.res) : unit =
  Http_server.write_head res ~status:204 ~headers:cors_headers;
  Http_server.res_end res

let send_json (res : Http_server.res) (status : int) (payload : Wire.t) : unit =
  let body = Json.stringify payload in
  Http_server.write_head res ~status
    ~headers:(response_headers
      [ "Content-Type", "application/json"
      ; "Content-Length", string_of_int (Worker_text.utf8_length body) ]);
  Http_server.write res body;
  Http_server.res_end res

let send_text (res : Http_server.res) (status : int) (text : string) : unit =
  Http_server.write_head res ~status
    ~headers:(response_headers
      [ "Content-Type", "text/plain"
      ; "Content-Length", string_of_int (Worker_text.utf8_length text) ]);
  Http_server.write res text;
  Http_server.res_end res

(* /v1/invoke speaks bare transit both ways: the request body is exactly
   the argsTransit string the internal invoke layer consumes (the method
   travels as a percent-encoded query parameter), and a success response
   is exactly the resultTransit string the invoke produced. Nothing is
   re-encoded or embedded in a second envelope on either side. *)
let send_transit (res : Http_server.res) (status : int) (payload : string) :
    unit =
  Http_server.write_head res ~status
    ~headers:(response_headers
      [ "Content-Type", "application/transit+json"
      ; "Content-Length", string_of_int (Worker_text.utf8_length payload) ]);
  Http_server.write res payload;
  Http_server.res_end res

let smap (kvs : (string * Wire.t) list) : Wire.t =
  Wire.Map (List.map (fun (k, v) -> Wire.String k, v) kvs)

(* ---- parse-args ---- *)

type cli_opts =
  { root_dir : string option
  ; repo : string option
  ; graphs_dir : string option
  ; lifecycle_dir : string option
  ; owner_source : string option
  ; admission_ticket : string option
  ; graph_generation : string option
  ; log_level : string option
  ; embedding_endpoint : string option
  ; embedding_model_id : string option
  ; create_empty_db : bool
  ; shutdown_on_graph_delete : bool
  ; version : bool
  ; help : bool
  }

let empty_cli_opts =
  { root_dir = None
  ; repo = None
  ; graphs_dir = None
  ; lifecycle_dir = None
  ; owner_source = None
  ; admission_ticket = None
  ; graph_generation = None
  ; log_level = None
  ; embedding_endpoint = None
  ; embedding_model_id = None
  ; create_empty_db = false
  ; shutdown_on_graph_delete = false
  ; version = false
  ; help = false
  }

let parse_args (argv : string list) : cli_opts =
  let rec go opts = function
    | [] -> opts
    | "--root-dir" :: v :: rest -> go { opts with root_dir = Some v } rest
    | "--repo" :: v :: rest -> go { opts with repo = Some v } rest
    | "--graphs-dir" :: v :: rest -> go { opts with graphs_dir = Some v } rest
    | "--lifecycle-dir" :: v :: rest ->
        go { opts with lifecycle_dir = Some v } rest
    | "--owner-source" :: v :: rest ->
        go { opts with owner_source = Some v } rest
    | "--admission-ticket" :: v :: rest ->
        go { opts with admission_ticket = Some v } rest
    | "--graph-generation" :: v :: rest ->
        go { opts with graph_generation = Some v } rest
    | "--log-level" :: v :: rest -> go { opts with log_level = Some v } rest
    | "--embedding-endpoint" :: v :: rest ->
        go { opts with embedding_endpoint = Some v } rest
    | "--embedding-model-id" :: v :: rest ->
        go { opts with embedding_model_id = Some v } rest
    | "--create-empty-db" :: rest -> go { opts with create_empty_db = true } rest
    | "--shutdown-on-graph-delete" :: rest ->
        go { opts with shutdown_on_graph_delete = true } rest
    | "--version" :: rest -> go { opts with version = true } rest
    | "--help" :: rest -> go { opts with help = true } rest
    | _ :: rest -> go opts rest
  in
  go empty_cli_opts argv

(* with-redefs seams for the cljs run-main-with-overrides helper —
   tests substitute argv/exit/console and start-daemon!. *)
let argv_fn : (unit -> string list) ref = ref Node_process.argv
let log_fn : (string -> unit) ref = ref Node_console.log
let error_fn : (string -> unit) ref = ref Node_console.error

let parse_argv () : cli_opts =
  match !argv_fn () with
  | _ :: _ :: rest -> parse_args rest
  | _ -> parse_args []

(* ---- event encoding + SSE ---- *)

(* Native JSON escapes match Yojson. An empty entry copies the byte as-is. *)
let json_escapes =
  Array.init 256 (fun code ->
      match Char.chr code with
      | '"' -> "\\\""
      | '\\' -> "\\\\"
      | '\b' -> "\\b"
      | '\012' -> "\\f"
      | '\n' -> "\\n"
      | '\r' -> "\\r"
      | '\t' -> "\\t"
      | '\x00' .. '\x1F' | '\x7F' -> Printf.sprintf "\\u%04x" code
      | _ -> "")

let json_escaped_length s =
  let len = ref (String.length s) in
  for i = 0 to String.length s - 1 do
    let width = String.length json_escapes.(Char.code s.[i]) in
    if width > 0 then len := !len + width - 1
  done;
  !len

let blit_string_at src out pos =
  let len = String.length src in
  Bytes.blit_string src 0 out pos len;
  pos + len

let blit_json_escaped s out pos =
  let len = String.length s in
  let start = ref 0 in
  let pos = ref pos in
  let flush stop =
    let n = stop - !start in
    if n > 0 then Bytes.blit_string s !start out !pos n;
    pos := !pos + n
  in
  for i = 0 to len - 1 do
    let escape = json_escapes.(Char.code s.[i]) in
    if escape <> "" then begin
      flush i;
      pos := blit_string_at escape out !pos;
      start := i + 1
    end
  done;
  flush len;
  !pos

let native_sse_event_message type_ payload =
  let prefix = "data: {\"type\":\"" in
  let middle = "\",\"payload\":\"" in
  let suffix = "\"}\n\n" in
  let type_len = json_escaped_length type_ in
  let payload_len = json_escaped_length payload in
  let total =
    String.length prefix + type_len + String.length middle + payload_len
    + String.length suffix
  in
  let out = Bytes.create total in
  let blit_json s escaped_len out pos =
    if escaped_len = String.length s then blit_string_at s out pos
    else blit_json_escaped s out pos
  in
  let pos = blit_string_at prefix out 0 in
  let pos = blit_json type_ type_len out pos in
  let pos = blit_string_at middle out pos in
  let pos = blit_json payload payload_len out pos in
  let pos = blit_string_at suffix out pos in
  if pos <> total then invalid_arg "sse_event_message length mismatch";
  Bytes.unsafe_to_string out

let sse_event_message type_ payload =
  (* JS strings are UTF-16. JSON.stringify escapes lone surrogates before
     Node encodes the frame as UTF-8, and avoids a byte array per message. *)
  if Sys.backend_type = Other "Melange" then
    let event =
      Json.stringify (smap [ "type", Wire.String type_; "payload", Wire.String payload ])
    in
    "data: " ^ event ^ "\n\n"
  else native_sse_event_message type_ payload

let max_sse_queued_bytes = 8 * 1024 * 1024

let sse_frame_bytes type_ payload =
  String.length type_ + String.length payload + 64

let make_sse_write_state write close =
  { sse_write = write
  ; sse_close = close
  ; sse_queue = Queue.create ()
  ; sse_mu = Mutex.create ()
  ; sse_draining = false
  ; sse_closed = false
  ; sse_queued_bytes = 0
  }

let sse_write_state (sink : sse_sink) : sse_write_state =
  match sink.write_state with
  | Some state -> state
  | None ->
      Mutex.protect sse_write_state_mu (fun () ->
          match sink.write_state with
          | Some state -> state
          | None ->
              let state = make_sse_write_state sink.write sink.close in
              sink.write_state <- Some state;
              state)

let close_sse_write_state state =
  let close =
    Mutex.protect state.sse_mu (fun () ->
        if state.sse_closed then false
        else begin
          state.sse_closed <- true;
          Queue.clear state.sse_queue;
          state.sse_queued_bytes <- 0;
          true
        end)
  in
  if close then try state.sse_close () with _ -> ()

let rec drain_sse_write_state state =
  let item =
    Mutex.protect state.sse_mu (fun () ->
        if state.sse_closed || Queue.is_empty state.sse_queue then begin
          state.sse_draining <- false;
          None
        end
        else begin
          let (_, _, bytes) as item = Queue.pop state.sse_queue in
          state.sse_queued_bytes <- state.sse_queued_bytes - bytes;
          Some item
        end)
  in
  match item with
  | None -> ()
  | Some (type_, payload, _bytes) ->
      let message = sse_event_message type_ payload in
      (try state.sse_write message
       with _ ->
         Worker_log.error "sse-write-failed" [ ("source", "handle-event") ];
         close_sse_write_state state);
      drain_sse_write_state state

let enqueue_sse_write state type_ payload =
  let bytes = sse_frame_bytes type_ payload in
  let schedule, overflow =
    Mutex.protect state.sse_mu (fun () ->
        if state.sse_closed then false, false
        else if state.sse_queued_bytes > 0
                && state.sse_queued_bytes + bytes > max_sse_queued_bytes
        then begin
          state.sse_closed <- true;
          Queue.clear state.sse_queue;
          state.sse_queued_bytes <- 0;
          false, true
        end
        else begin
          Queue.add (type_, payload, bytes) state.sse_queue;
          state.sse_queued_bytes <- state.sse_queued_bytes + bytes;
          if state.sse_draining then false, false
          else begin
            state.sse_draining <- true;
            true, false
          end
        end)
  in
  if overflow then begin
    Worker_log.warn "sse-write-queue-overflow" [];
    ignore (Timers.set_timeout 0 (fun () -> close_sse_write_state state))
  end
  else if schedule then
    try ignore (Timers.set_timeout 0 (fun () -> drain_sse_write_state state))
    with exn ->
      Mutex.protect state.sse_mu (fun () -> state.sse_draining <- false);
      raise exn

let write_sse_sync sink type_ payload =
  let message = sse_event_message type_ payload in
  try sink.write message
  with _ ->
    Worker_log.error "sse-write-failed" [ ("source", "handle-event") ]

let handle_event (type_ : string) (payload : string) : unit =
  if Sys.backend_type = Other "Melange" then begin
    let message = sse_event_message type_ payload in
    List.iter
      (fun sink ->
         try sink.write message
         with _ ->
           Worker_log.error "sse-write-failed" [ ("source", "handle-event") ])
      !sse_clients
  end
  else
    List.iter
      (fun sink ->
         (* Graph deletion must reach sibling windows before this daemon
            exits; it is rare, small, and intentionally keeps the previous
            synchronous delivery semantics. *)
         if type_ = "local-graph-gone" then write_sse_sync sink type_ payload
         else enqueue_sse_write (sse_write_state sink) type_ payload)
      !sse_clients

let sse_handler ~native_graph (req : Http_server.req) (res : Http_server.res) : unit =
  Http_server.write_head res ~status:200
    ~headers:
      (response_headers
         [ "Content-Type", "text/event-stream"
         ; "Cache-Control", "no-cache"
         ; "Connection", "keep-alive" ]);
  let write = Http_server.write res in
  let close () = Http_server.res_end res in
  let sink =
    { sink_id = fresh_sse_sink_id (); native_graph; write
    ; close
    ; write_state = Some (make_sse_write_state write close) }
  in
  let admitted =
    !with_clients (fun () ->
        if !stopping then false
        else begin
          sse_clients := sink :: !sse_clients;
          true
        end)
  in
  if not admitted then Http_server.res_end res
  else begin
    let keepalive_id = ref None in
    keepalive_id :=
      Some
        (Timers.set_interval sse_keepalive_ms (fun () ->
             try Http_server.write res ": keepalive\n\n"
             with _ ->
               (* cljs: (catch :default _ (js/clearInterval @keepalive-id)) —
                  swallow like cljs, but keep a trace of the dropped sink *)
               Worker_log.error "sse-keepalive-write-failed"
                 [ ("source", "sse-handler") ];
               (match !keepalive_id with
                | Some t -> Timers.clear t
                | None -> ())));
    Http_server.on_close req (fun () ->
        (match !keepalive_id with
         | Some t -> Timers.clear t
         | None -> ());
        Option.iter close_sse_write_state sink.write_state;
        ignore (!with_clients (fun () ->
            sse_clients := List.filter (fun s -> s != sink) !sse_clients;
            true)));
    (* The initial chunk confirms that the event sink is registered. *)
    Http_server.write res "\n"
  end

(* ---- invoke plumbing ---- *)

(* <invoke! — remoteInvoke with a 10s warn timer, cleared when the
   invoke settles. [method_label] is the cljs method-kw for logs. *)
let invoke_transit ~(proxy : proxy) ~(method_str : string)
    ~(method_label : string) ~(args_transit : string) : string E.t =
  let started_at = Time.monotonic_now () in
  let timeout_id =
    Timers.set_timeout invoke_warn_ms (fun () ->
        Worker_log.warn "db-worker-node-invoke-timeout"
          [ "method", method_label
          ; "elapsed-ms",
            string_of_int
              (int_of_float
                 (Time.diff_monotonic_ms started_at (Time.monotonic_now ())))
          ])
  in
  (* remoteInvoke may raise synchronously (cljs remote-function rethrow
     semantics) — surface it as a rejected task so the finally cleanup
     still runs and E.catch sees the failure. *)
  let task =
    try proxy.remote_invoke method_str args_transit
    with exn -> E.error exn
  in
  E.finally task (fun () -> Timers.clear timeout_id; E.pure ())

let invoke_args ~(proxy : proxy) ~(method_str : string)
    ~(method_label : string) ~(args : Wire.t list) : string E.t =
  (* Lifecycle RPCs have no HTTP caller to decode rejected handlers.
     An encoded open failure must stop startup before publication. *)
  E.bind
    (invoke_transit ~proxy ~method_str ~method_label
       ~args_transit:(Transit_codec.to_string (Wire.Array args)))
    (fun result ->
       match Transit_codec.of_string result with
       | Wire.Tagged (("error" | "js/Error"), payload) ->
           (match Wire.get "message" payload, Wire.get "data" payload with
            | Some (Wire.String message), Some (Wire.Map data) ->
                E.error (Dispatcher.Exn_info (message, data))
            | Some (Wire.String message), _ -> E.error (Failure message)
            | _ -> E.error (Failure ("Invalid error from " ^ method_str)))
       | _ -> E.pure result)

let invoke_binary ~(proxy : proxy) ~(method_str : string)
    ~(method_label : string) ~(repo : string) ~(payload : string) :
    Wire.t E.t =
  let started_at = Time.monotonic_now () in
  let timeout_id =
    Timers.set_timeout invoke_warn_ms (fun () ->
        Worker_log.warn "db-worker-node-invoke-timeout"
          [ "method", method_label
          ; "elapsed-ms",
            string_of_int
              (int_of_float
                 (Time.diff_monotonic_ms started_at (Time.monotonic_now ())))
          ])
  in
  let task =
    try proxy.remote_invoke_binary method_str repo payload
    with exn -> E.error exn
  in
  E.finally task (fun () -> Timers.clear timeout_id; E.pure ())

(* with-redefs seams — cljs tests substitute db-core/init-core!'s
   remoteInvoke and lifecycle/assertOwnership. *)
let remote_invoke_fn : (string -> string -> string E.t) ref =
  ref Worker_core.invoke

let remote_invoke_binary_fn :
    (string -> string -> string -> Wire.t E.t) ref =
  ref
    (fun method_str repo payload ->
       Dispatcher.invoke method_str [ Wire.String repo; Wire.Binary payload ])

let assert_ownership_fn : (Graph_lifecycle.runtime -> unit) ref =
  ref Graph_lifecycle.assert_ownership

(* with-redefs seam for platform storage :db-exists? — tests substitute
   a stub so they don't need a real db.sqlite on disk. *)
let db_exists_fn : (repo:string -> bool E.t) ref = ref Sqlite.db_exists

let init_worker (proxy : proxy) : string E.t =
  invoke_args ~proxy ~method_str:"thread-api/init"
    ~method_label:"thread-api/init" ~args:[]

(* <close-after! — resolve [task], then run [close]; the task's
   result/error wins unless [close] itself fails. *)
let close_after (task : 'a E.t) (close : unit -> 'b E.t) : 'a E.t =
  let settled =
    E.catch task (fun e -> E.bind (close ()) (fun _ -> E.error e))
  in
  E.bind settled (fun r -> E.bind (close ()) (fun _ -> E.pure r))

let close_bound_repo (proxy : proxy) (repo : string) : string E.t =
  close_after
    (close_after
       (invoke_args ~proxy ~method_str:"thread-api/db-sync-stop"
          ~method_label:"thread-api/db-sync-stop" ~args:[])
       (fun () ->
          match !platform_ref with
          | Some p -> p.drain_writes ()
          | None -> E.pure ()))
    (fun () ->
       invoke_args ~proxy ~method_str:"thread-api/close-db"
         ~method_label:"thread-api/close-db" ~args:[ Wire.String repo ])

let non_repo_methods =
  [ "thread-api/init"
  ; "thread-api/validate-export"
  ; "thread-api/set-db-sync-config"
  ; "thread-api/get-db-sync-config"
  ; "thread-api/db-sync-stop"
  ; "thread-api/db-sync-logout"
  ; "thread-api/db-sync-list-remote-graphs"
  ; "thread-api/db-sync-update-presence"
  ; "thread-api/db-sync-ensure-user-rsa-keys"
  ; "thread-api/list-db"
  ; "thread-api/get-version"
  ; "thread-api/set-context"
  ; "thread-api/sync-app-state"
  ; "thread-api/update-thread-atom"
  ; "thread-api/mobile-logs"
  ; "thread-api/get-user-rsa-key-pair"
  ; "thread-api/reveal-user-rsa-private-key"
  ; "thread-api/init-user-rsa-key-pair"
  ; "thread-api/reset-user-rsa-key-pair"
  ; "thread-api/change-e2ee-password"
  ; "thread-api/get-e2ee-password"
  ; "thread-api/save-e2ee-password"
  ; "thread-api/verify-and-save-e2ee-password"
  ; "thread-api/resolve-ui-request"
  ; "thread-api/reject-ui-request"
  ; "thread-api/cancel-ui-requests" ]

let repo_arg (args : Wire.t) : Wire.t =
  match args with
  | Wire.Array (a :: _) -> a
  | Wire.List (a :: _) -> a
  | _ -> Wire.Nil

let missing_repo_error () : int * Wire.t =
  ( 400
  , smap
      [ "code", Wire.Keyword "missing-repo"
      ; "message", Wire.String "repo is required" ] )

(* repo-error — {:status :error} or nil (unit). *)
let repo_error ~(method_str : string) (args : Wire.t)
    (bound_repo : string) : (int * Wire.t) option =
  if List.mem method_str non_repo_methods then None
  else
    match repo_arg args with
    | Wire.String repo when repo <> "" && Unicode.trim repo <> "" ->
        if Graph_dir.same_repo repo bound_repo then None
        else
          Some
            ( 409
            , smap
                [ "code", Wire.Keyword "repo-mismatch"
                ; "message",
                  Wire.String "repo does not match bound repo"
                ; "repo", Wire.String repo
                ; "bound-repo", Wire.String bound_repo ] )
    | _ -> Some (missing_repo_error ())

(* ---- error -> response mapping ---- *)

let kv_get (kvs : (Wire.t * Wire.t) list) (k : string) : Wire.t option =
  List.find_map
    (fun (k', v) -> if k' = Wire.Keyword k then Some v else None)
    kvs

let query_validation_error (kvs : (Wire.t * Wire.t) list) : bool =
  kv_get kvs "error" = Some (Wire.Keyword "parser/query")

let notification_validation_error (kvs : (Wire.t * Wire.t) list) : bool =
  kv_get kvs "type" = Some (Wire.Keyword "notification")

let invoke_error_status (kvs : (Wire.t * Wire.t) list) : int =
  if query_validation_error kvs then 400
  else if notification_validation_error kvs then 400
  else
    match kv_get kvs "code" with
    | Some (Wire.Keyword c)
      when List.mem c [ "missing-repo"; "repo-mismatch"; "repo-locked" ] ->
        409
    | _ ->
        (match kv_get kvs "status" with
         | Some (Wire.Int s) -> s
         | Some (Wire.Int64 s) -> Int64.to_int s
         | Some (Wire.Float s) -> int_of_float s
         | _ -> 500)

let invoke_error_code (kvs : (Wire.t * Wire.t) list) : Wire.t =
  if query_validation_error kvs then Wire.Keyword "invalid-query"
  else
    match kv_get kvs "code" with
    | Some c -> c
    | None ->
        if notification_validation_error kvs then
          Wire.Keyword "validation-error"
        else Wire.Keyword "exception"

let invoke_error_message (error : exn) (kvs : (Wire.t * Wire.t) list) : string =
  let payload_message =
    match kv_get kvs "payload" with
    | Some (Wire.Map p) ->
        (match Wire.get "message" (Wire.Map p) with
         | Some (Wire.String m) -> Some m
         | Some (Wire.Keyword m) -> Some m
         | _ -> None)
    | _ -> None
  in
  match payload_message with
  | Some m -> m
  | None ->
      (match error with
       | Dispatcher.Exn_info (msg, _) | Datascript.Query_timeout msg -> msg
       | _ -> Printexc.to_string error)

let exn_data (e : exn) : (Wire.t * Wire.t) list =
  match e with
  | Datascript.Query_timeout _ -> [ Wire.Keyword "code", Wire.Keyword "query/timeout" ]
  | Dispatcher.Exn_info (_, kvs) -> kvs
  | Outliner_validate.Notification (Wire.Map kvs) -> kvs
  | _ -> []

let disconnected_client_error error =
  match error with
  | Unix.Unix_error ((Unix.EPIPE | Unix.ECONNRESET), "write", _) -> true
  | _ -> false

let log_invoke_error (res : Http_server.res) (error : exn)
    (method_label : string option) : unit =
  let data = exn_data error in
  let status = invoke_error_status data in
  let code = invoke_error_code data in
  let message = invoke_error_message error data in
  Worker_log.error "db-worker-node-invoke-failed"
    [ "status", string_of_int status
    ; "code",
      (match code with
       | Wire.Keyword c -> c
       | Wire.String c -> c
       | _ -> "exception")
    ; "error", Printexc.to_string error
    ; "message", message
    ; "method", Option.value method_label ~default:"" ];
  if not (disconnected_client_error error) then
    (* A client that already disconnected cannot receive an error response.
       Attempting one after the partial response can only turn the original
       transport failure into a secondary write_head protocol error. *)
    send_transit res status
      (Transit_codec.to_string
         (Wire.Map
            [ Wire.Keyword "code", code
            ; Wire.Keyword "message", Wire.String message ]))

(* assert-lock-owner! — lifecycle/assertOwnership on the admission,
   JS errors rethrown as {:code :repo-locked}. *)
let assert_lock_owner () : unit =
  match !admission with
  | Some rt ->
      (try !assert_ownership_fn rt
       with e ->
         raise
           (Dispatcher.Exn_info
              ( Printexc.to_string e
              , [ Wire.Keyword "code", Wire.Keyword "repo-locked"
                ; Wire.Keyword "error",
                  Wire.String (Printexc.to_string e) ] )))
  | None ->
      raise
        (Dispatcher.Exn_info
           ( "assertOwnership on nil admission"
           , [ Wire.Keyword "code", Wire.Keyword "repo-locked" ] ))

(* ---- http handlers ---- *)

let handle_import_db_binary (proxy : proxy) (bound_repo : string)
    (parsed_url : Node_url.t) (req : Http_server.req)
    (res : Http_server.res) : unit E.t =
  let repo =
    match Node_url.search_param parsed_url "repo" with
    | Some r -> r
    | None -> ""
  in
  let method_str = "thread-api/import-db-binary" in
  E.catch
    (E.bind (Http_server.read_body_buffer req) (fun binary ->
         let args_for_validation =
           Wire.Array [ Wire.String repo; Wire.Binary binary ]
         in
         match repo_error ~method_str args_for_validation bound_repo with
         | Some (status, error) ->
             send_transit res status (Transit_codec.to_string error);
             E.pure ()
         | None ->
             assert_lock_owner ();
             E.bind
               (invoke_binary ~proxy ~method_str
                  ~method_label:method_str ~repo ~payload:binary)
               (fun result ->
                  send_transit res 200 (Transit_codec.to_string result);
                  E.pure ())))
    (fun error -> log_invoke_error res error (Some method_str); E.pure ())

let handle_invoke (proxy : proxy) (bound_repo : string)
    (parsed_url : Node_url.t) (req : Http_server.req)
    (res : Http_server.res) : unit E.t =
  let method_str =
    match Node_url.search_param parsed_url "method" with
    | Some m -> m
    | None -> ""
  in
  E.catch
    (E.bind (Http_server.read_body req) (fun body ->
         (* the body is exactly the argsTransit string consumed by the
            internal invoke layer — no envelope, no re-encoding *)
         let args_transit = body in
         let args_for_validation = Transit_codec.of_string body in
         E.catch
           (match repo_error ~method_str args_for_validation bound_repo with
            | Some (status, error) ->
                send_transit res status (Transit_codec.to_string error);
                E.pure ()
            | None ->
                if not (List.mem method_str non_repo_methods) then
                  assert_lock_owner ();
                E.bind
                  (invoke_transit ~proxy ~method_str ~method_label:method_str
                     ~args_transit)
                  (fun result ->
                     send_transit res 200 result;
                     E.pure ()))
           (fun error ->
              log_invoke_error res error (Some method_str);
              E.pure ())))
    (fun error -> log_invoke_error res error None; E.pure ())

let runtime_closed () =
  !stopping ||
  match !admission with
  | Some rt ->
      (try Graph_lifecycle.check_admission rt; false
       with e ->
         Worker_log.warn "db-worker-node-admission-check-failed"
           [ ("error", Printexc.to_string e) ];
         true)
  | None -> true

let native_graph_open () = List.exists (fun sink -> sink.native_graph) !sse_clients

let begin_parent_shutdown () =
  !with_clients (fun () ->
      if native_graph_open () then false
      else begin
        stopping := true;
        true
      end)

let handle_shutdown ~bound_repo (stop_fn : unit -> unit) (res : Http_server.res) : unit =
  (* Electron retires workers with a different revision at startup. Only
     protect a usable graph: deletion closes admission before shutdown. *)
  if native_graph_open () && not (runtime_closed ()) then begin
    send_json res 409
      (smap [ "ok", Wire.Bool false; "error", Wire.String "Graph open in Logseq Native" ]);
    handle_event "daemon-shutdown-blocked"
      (Transit_codec.to_string
         (Wire.Array [ Wire.Keyword "daemon-shutdown-blocked"; Wire.String bound_repo ]))
  end else begin
    stopping := true;
    ignore (Timers.set_timeout 10 stop_fn);
    send_json res 200 (smap [ "ok", Wire.Bool true ])
  end

let non_blank_env name =
  match Runtime_env.env name with
  | Some value when String.trim value <> "" -> Some value
  | _ -> None

(* The health fingerprint is derived inside the daemon from the effective
   embedding environment after command-line endpoint/model arguments have
   been applied. It intentionally contains no endpoint or model text. *)
let embedding_config_fingerprint () : string E.t =
  let endpoint, model =
    match non_blank_env "LOGSEQ_EMBEDDINGS_URL", Embedding.model_id () with
    | Some endpoint, Some model -> (endpoint, model)
    | _ -> ("", "")
  in
  Crypto.sha256_hex
    (Printf.sprintf "%d:%s%d:%s" (String.length endpoint) endpoint
       (String.length model) model)

(* health-payload — cljs port is an atom (IDeref) or a number. *)
let health_payload ~(bound_repo : string) ~(host : string)
    ~(port : int option) ~(owner_source : string) ~(root_dir : string) :
    Wire.t =
  let storage_w =
    match !admission with
    | Some rt ->
        let s = Graph_lifecycle.runtime_storage rt in
        smap
          [ "root", Wire.String s.root
          ; "graphsDir", Wire.String s.graphs_dir
          ; "lifecycleDir", Wire.String s.lifecycle_dir ]
    | None -> Wire.Nil
  in
  smap
    [ "repo", Wire.String bound_repo
    ; "status", Wire.String (if !ready then "ready" else "starting")
    ; "host", Wire.String host
    ; "port",
      (match port with
       | Some p -> Wire.Int p
       | None -> Wire.Nil)
    ; "pid", Wire.Int (Node_process.pid ())
    ; "owner-source",
      Wire.String
        (Db_worker_daemon.normalize_owner_source (Wire.String owner_source))
    ; "ownership-protocol", Wire.String "sqlite-v1"
    ; "invoke-protocol", Wire.String "bare-transit-v1"
    ; "native-shutdown-guard", Wire.Bool true
    ; "ticket",
      (match !admission with
       | Some rt ->
           (match Graph_lifecycle.runtime_ticket rt with
            | Some t -> Wire.String t
            | None -> Wire.Nil)
       | None -> Wire.Nil)
    ; "generation",
      (match !admission with
       | Some rt ->
           (match Graph_lifecycle.runtime_generation rt with
            | Some g -> Wire.String g
            | None -> Wire.Nil)
       | None -> Wire.Nil)
    ; "root-dir", Wire.String root_dir
    ; "storage", storage_w
    ; "embedding-config-fingerprint",
      (match !platform_ref with
       | Some { embedding_config_fingerprint; _ } ->
           Wire.String embedding_config_fingerprint
       | _ -> Wire.Nil)
    ; "revision", Wire.String (Common_version.revision ()) ]

(* handle-request! — the cljs router; [url] is the raw req.url (the
   /v1/shutdown comparison is intentionally against the raw url). *)
let handle_request (proxy : proxy) ~(bound_repo : string)
    ~(stop_fn : unit -> unit) ~(host : string) ~(port : int option)
    ~(owner_source : string) ~(root_dir : string)
    (req : Http_server.req) (res : Http_server.res) : unit E.t =
  let url = Http_server.req_url req in
  let parsed_url = Node_url.parse ~base:"http://127.0.0.1" url in
  let request_path = Node_url.pathname parsed_url in
  let http_method = Http_server.req_method req in
  if http_method = "OPTIONS" then (send_no_content res; E.pure ())
  else if request_path = "/healthz" then begin
    send_json res
      (if !ready && not !stopping then 200 else 503)
      (health_payload ~bound_repo ~host ~port ~owner_source ~root_dir);
    E.pure ()
  end
  else if request_path <> "/v1/shutdown" && runtime_closed ()
  then begin
    send_json res 410
      (smap
         [ "ok", Wire.Bool false
         ; "error",
           smap
             [ "code", Wire.Keyword "graph-not-exists"
             ; "message", Wire.String "Graph runtime is closed" ] ]);
    E.pure ()
  end
  else if request_path = "/v1/events" then begin
    sse_handler ~native_graph:(Node_url.search_param parsed_url "client" = Some "native") req res;
    E.pure ()
  end
  else if request_path = "/v1/import-db-binary" then
    if http_method = "POST" then
      handle_import_db_binary proxy bound_repo parsed_url req res
    else (send_text res 405 "method-not-allowed"; E.pure ())
  else if request_path = "/v1/invoke" then
    if http_method = "POST" then
      handle_invoke proxy bound_repo parsed_url req res
    else (send_text res 405 "method-not-allowed"; E.pure ())
  else if url = "/v1/shutdown" then
    if http_method = "POST" then (handle_shutdown ~bound_repo stop_fn res; E.pure ())
    else (send_text res 405 "method-not-allowed"; E.pure ())
  else (send_text res 404 "not-found"; E.pure ())

(* track_request — cljs *requests set: pending effects drained on
   shutdown via p/all. *)
let track_request (task : unit E.t) : unit =
  let done_t, resolver = E.wait () in
  let w = E.catch done_t (fun _ -> E.pure ()) in
  requests := w :: !requests;
  E.async (fun () ->
      E.finally
        (E.catch task (fun e ->
             Worker_log.error "db-worker-node-request-failed"
               [ ("error", Printexc.to_string e) ];
             E.pure ()))
        (fun () ->
           requests :=
             List.filter (fun x -> not (x == w)) !requests;
           E.wakeup resolver ();
           E.pure ()))

(* make-server — createServer + timeout disables; each request's
   effect joins the in-flight set. *)
type server_ctx =
  { bound_repo : string
  ; host : string
  ; owner_source : string
  ; ctx_root_dir : string
  ; port_cell : int option ref
  ; stop_fn : unit -> unit
  }

let make_server (proxy : proxy) (ctx : server_ctx) : Http_server.server =
  let server =
    Http_server.create (fun req res ->
        track_request
          (handle_request proxy ~bound_repo:ctx.bound_repo
             ~stop_fn:ctx.stop_fn ~host:ctx.host
             ~port:!(ctx.port_cell) ~owner_source:ctx.owner_source
             ~root_dir:ctx.ctx_root_dir req res))
  in
  Http_server.disable_timeouts server;
  server

let show_help () : unit =
  !log_fn
    (Cli_style.bold "db-worker-node" ^ " " ^ Cli_style.bold "options" ^ ":");
  !log_fn ("  " ^ Cli_style.bold "--root-dir" ^ " <path>    (required)");
  !log_fn ("  " ^ Cli_style.bold "--repo" ^ " <name>        (required)");
  !log_fn
    ("  " ^ Cli_style.bold "--create-empty-db"
    ^ "  (start with empty initial datoms)");
  !log_fn
    ("  " ^ Cli_style.bold "--shutdown-on-graph-delete"
    ^ "  (exit after explicit graph deletion)");
  !log_fn ("  " ^ Cli_style.bold "--embedding-endpoint" ^ " <url>");
  !log_fn ("  " ^ Cli_style.bold "--embedding-model-id" ^ " <id>");
  !log_fn
    ("  " ^ Cli_style.bold "--log-level" ^ " <level>  (default info)");
  !log_fn
    ("  " ^ Cli_style.bold "--version" ^ "            (print build metadata and exit)");
  !log_fn
    "  logs: <root-dir>/graphs/<graph-dir>/log/{db-worker-node,slow-queries}-YYYYMMDD.log (retains 7 each)"

let startup_db_opts ~(create_empty_db : bool) : Wire.t =
  if create_empty_db then
    Wire.Map
      [ Wire.Keyword "datoms", Wire.Array []
      ; Wire.Keyword "sync-download-graph?", Wire.Bool true ]
  else Wire.Map []

let close_server (server : Http_server.server) : bool E.t =
  Http_server.close server

let quiesce_runtime () : unit =
  ready := false;
  stopping := true;
  List.iter
    (fun s ->
       Option.iter close_sse_write_state s.write_state;
       try s.close () with _ -> ())
    !sse_clients;
  sse_clients := []

(* make-stop! — memoized stop: drains in-flight requests, closes the
   bound repo, then the server; records the stop on the admission. *)
let make_stop ~(proxy : proxy) ~(repo : string) ~(server : Http_server.server)
    ~(stopped : bool E.t option ref) ~(on_stopped : exn option -> unit) :
    unit -> bool E.t =
  fun () ->
    match !stopped with
    | Some p -> p
    | None ->
        quiesce_runtime ();
        let result =
          E.finally
            (E.catch
               (E.bind
                  (E.all !requests)
                  (fun _ ->
                     E.bind
                       (close_after
                          (close_bound_repo proxy repo)
                          (fun () -> E.map (fun _ -> ()) (close_server server)))
                       (fun _ ->
                          Db_worker_log.uninstall ();
                          (match !admission with
                           | Some rt -> Graph_lifecycle.release_ownership rt
                           | None -> ());
                          (match !admission with
                           | Some rt -> Graph_lifecycle.record_stop rt None
                           | None -> ());
                          on_stopped None;
                          E.pure true)))
               (fun error ->
                  (match !admission with
                   | Some rt ->
                       Graph_lifecycle.record_stop rt
                         (Some (Printexc.to_string error))
                   | None -> ());
                  Worker_log.error "db-worker-node-close-failed"
                    [ ("error", Printexc.to_string error) ];
                  on_stopped (Some error);
                  E.error error))
            (fun () -> Db_worker_log.uninstall (); E.pure ())
        in
        stopped := Some result;
        result

(* resolve-listening-daemon! — publish the bound port through
   graph-lifecycle (which appends to server-list inside the lease),
   then resolve the daemon record. *)
let resolve_listening_daemon ~(server : Http_server.server) ~(proxy : proxy)
    ~(repo : string) ~(host : string) ~(port_cell : int option ref)
    ~(stop_cell : (unit -> bool E.t) option ref) ~(stopped : bool E.t option ref)
    ~(on_stopped : exn option -> unit) : daemon E.t =
  let actual_port =
    match Http_server.address_port server with
    | Some p -> p
    | None -> invalid_arg "server has no bound port"
  in
  port_cell := Some actual_port;
  let stop =
    make_stop ~proxy ~repo ~server ~stopped ~on_stopped
  in
  if !shutdown_on_graph_delete then
    Lifecycle_hooks.on_local_graph_deleted repo (fun () ->
        ignore
          (Timers.set_timeout 10 (fun () ->
               ignore (stop ()))));
  (match !admission with
   | Some rt ->
       E.bind
         (Graph_lifecycle.publish rt actual_port (fun () ->
              (match !server_list_file with
               | Some file_path ->
                   E.async (fun () ->
                       Server_list.append_entry file_path
                         ~pid:(Node_process.pid ()) ~port:actual_port)
               | None -> ());
              stop_cell := Some stop;
              ready := true))
         (fun () ->
            E.pure { host; port = actual_port; server; stop })
   | None -> E.error (Failure "resolve-listening-daemon: no admission"))

(* start-http-server! — listen(port 0, host) then publish; failures
   close the server before rejecting. *)
let start_http_server ~(proxy : proxy) ~(repo : string) ~(host : string)
    ~(port : int) ~(owner_source : string) ~(root_dir : string)
    ~(on_stopped : exn option -> unit) : daemon E.t =
  let stop_cell : (unit -> bool E.t) option ref = ref None in
  let stopped : bool E.t option ref = ref None in
  let port_cell : int option ref = ref None in
  let server =
    make_server proxy
      { bound_repo = repo
      ; host
      ; owner_source
      ; ctx_root_dir = root_dir
      ; port_cell
      ; stop_fn =
          (fun () ->
             match !stop_cell with
             | Some stop -> E.async (fun () -> E.map (fun _ -> ()) (stop ()))
             | None -> ()) }
  in
  E.catch
    (E.bind
       (Http_server.listen server ~port ~host)
       (fun _actual_port ->
          E.catch
            (resolve_listening_daemon ~server ~proxy ~repo ~host ~port_cell
               ~stop_cell ~stopped ~on_stopped)
            (fun error ->
               E.async (fun () ->
                   E.catch (E.map (fun _ -> ()) (close_server server))
                     (fun _ -> E.pure ()));
               E.error error)))
    (fun error -> E.error error)

(* set-main-thread-stub! — cljs worker-state/*main-thread rejects
   "main-thread is not available in db-worker-node". In OCaml the
   equivalent channel is Comlink.invoke_remote, which already errors
   with "not implemented yet" on the melange node runtime. *)
let set_main_thread_stub () : unit = ()

(* start-daemon! — root-dir check → resolveStorage → admit → log
   install → platform → init-core → init/create-or-open-db → http. *)
type daemon_opts =
  { opt_root_dir : string
  ; opt_graphs_dir : string option
  ; opt_lifecycle_dir : string option
  ; opt_repo : string
  ; opt_admission_ticket : string option
  ; opt_graph_generation : string option
  ; opt_create_empty_db : bool
  ; opt_owner_source : string
  ; opt_embedding_endpoint : string option
  ; opt_embedding_model_id : string option
  ; opt_log_level : string option
  ; opt_on_stopped : exn option -> unit
  }

let start_daemon (opts : daemon_opts) : daemon E.t =
  let boot_t0 = Time.monotonic_now () in
  let trace =
    match Sys.getenv_opt "LOGSEQ_BOOT_TRACE" with
    | Some ("" | "0") | None -> false
    | Some _ -> true
  in
  let mark name =
    if trace then
    Printf.eprintf "[dbw +%.3fs] %s\n%!"
      (Time.diff_monotonic_ms boot_t0 (Time.monotonic_now ()) /. 1000.)
      name
  in
  let host = "127.0.0.1" in
  let port = 0 in
  let owner_source =
    Db_worker_daemon.normalize_owner_source
      (Wire.String opts.opt_owner_source)
  in
  if opts.opt_root_dir = "" then
    E.error
      (Dispatcher.Exn_info
         ( "root-dir is required"
         , [ Wire.Keyword "code", Wire.Keyword "missing-root-dir" ] ))
  else if opts.opt_repo = "" then
    E.error
      (Dispatcher.Exn_info
         ( "repo is required"
         , [ Wire.Keyword "code", Wire.Keyword "missing-repo" ] ))
  else
    let repo = opts.opt_repo in
    E.bind (Root_dir.ensure_root_dir opts.opt_root_dir) (fun root_dir ->
        mark "root-dir";
        let storage =
          Graph_lifecycle.resolve_storage ~root:root_dir
            ~graphs_dir:
              (Option.value opts.opt_graphs_dir
                 ~default:(Root_dir.graphs_dir root_dir))
        in
        (match opts.opt_lifecycle_dir with
         | Some ld when ld <> storage.lifecycle_dir ->
             raise
               (Dispatcher.Exn_info
                  ("Lifecycle directory identity mismatch", []))
         | _ -> ());
        E.bind
          (let open Db_worker_effect.Infix in
           Graph_storage_key.check ~graphs_dir:storage.graphs_dir ~repo ~create:false >>= fun () ->
           Graph_lifecycle.admit ~storage ~repo ~owner:owner_source
             ?ticket:opts.opt_admission_ticket
             ?generation:opts.opt_graph_generation ())
          (fun admission_rt ->
             mark "admit";
             admission := Some admission_rt;
             let root_dir = Graph_lifecycle.runtime_root admission_rt in
             let server_list_file_v = server_list_file_path root_dir in
             Node_process.set_env "LOGSEQ_OWNER_SOURCE" owner_source;
             Node_process.set_env "LOGSEQ_WORKER_DB_DIR" storage.graphs_dir;
             Node_process.set_env "LOGSEQ_WORKER_KV_DIR" root_dir;
             let proxy_cell : proxy option ref = ref None in
             let setup_and_serve ~(fingerprint : string) () : daemon E.t =
               E.bind
                 (E.catch
                    (E.map ignore (Db_worker_log.install ~root_dir ~storage:(Some storage)
                                     ~repo ~log_level:opts.opt_log_level))
                    (fun _ ->
                       Worker_log.warn "db-worker-log-unavailable" [];
                       E.pure ()))
                 (fun () ->
                    mark "log install";
                    Worker_log.info "db-worker-node-version"
                      [ "build-time", Common_version.build_time ()
                      ; "revision", Common_version.revision () ];
                    ready := false;
                    stopping := false;
                    requests := [];
                    platform_ref := None;
                    server_list_file := Some server_list_file_v;
                    set_main_thread_stub ();
                    let platform =
                      { root_dir
                      ; storage
                      ; drain_writes = (fun () -> E.pure ())
                      ; owner_source
                      ; embedding_config_fingerprint = fingerprint }
                    in
                    platform_ref := Some platform;
                    Broadcast.set_post_fn (fun ~kind ~payload ->
                        handle_event kind payload);
                    Worker_core.init ();
                    mark "worker-core";
                    let proxy =
                      { remote_invoke =
                          (fun method_str args_transit ->
                             !remote_invoke_fn method_str args_transit)
                      ; remote_invoke_binary =
                          (fun method_str repo payload ->
                             !remote_invoke_binary_fn method_str repo payload) }
                    in
                    proxy_cell := Some proxy;
                    E.bind (init_worker proxy) (fun _ ->
                        mark "init-worker";
                        E.bind
                          (if owner_source = "cli" then
                             (* The CLI never sends create-or-open-db, so a
                                cli-owned worker must open the graph itself. *)
                             E.pure true
                           else !db_exists_fn ~repo)
                          (fun db_exists ->
                             mark ("db-exists " ^ string_of_bool db_exists);
                             (* A not-yet-created graph is initialized by
                                the first create-or-open-db call's opts
                                (e.g. import datoms), so only eagerly open
                                a graph that already exists on disk. *)
                             E.bind
                               (if db_exists || opts.opt_create_empty_db then
                                  invoke_args ~proxy
                                    ~method_str:"thread-api/create-or-open-db"
                                    ~method_label:"thread-api/create-or-open-db"
                                    ~args:
                                      [ Wire.String repo
                                      ; startup_db_opts
                                          ~create_empty_db:
                                            opts.opt_create_empty_db ]
                                else E.pure "")
                               (fun _ ->
                                  mark "db open";
                                  E.map
                                    (fun d -> mark "http up"; d)
                                    (start_http_server ~proxy ~repo ~host
                                       ~port ~owner_source ~root_dir
                                       ~on_stopped:opts.opt_on_stopped)))))
             in
             let abort_startup (error : exn) : daemon E.t =
               E.bind
                 (match !proxy_cell with
                  | Some p ->
                      E.catch
                        (E.map (fun _ -> None) (close_bound_repo p repo))
                        (fun exn -> E.pure (Some (Printexc.to_string exn)))
                  | None -> E.pure None)
                 (fun close_error ->
                    Db_worker_log.uninstall ();
                    let close_error =
                      try Graph_lifecycle.release_ownership admission_rt; close_error
                      with exn -> Some (Printexc.to_string exn)
                    in
                    (* A recorded error fences the next open as a failed
                       close. Return the startup error to this caller only. *)
                    (try Graph_lifecycle.abort_admission admission_rt close_error
                     with _ -> ());
                    E.error error)
             in
             (match opts.opt_embedding_endpoint with
              | Some endpoint -> Node_process.set_env "LOGSEQ_EMBEDDINGS_URL" endpoint
              | None -> ());
             (match opts.opt_embedding_model_id with
              | Some model -> Node_process.set_env "LOGSEQ_EMBEDDING_MODEL" model
              | None -> ());
             E.catch
               (E.bind (embedding_config_fingerprint ()) (fun fingerprint ->
                    setup_and_serve ~fingerprint ()))
               abort_startup))

(* ---- entrypoint ---- *)

(* run-main-with-overrides seams continued (start_daemon_fn must live
   after [start_daemon]'s definition). *)
let exit_fn : (int -> unit) ref = ref Node_process.exit
let start_daemon_fn : (daemon_opts -> daemon E.t) ref = ref start_daemon

(* main — cljs load-ocaml-db-worker! is unnecessary here: this process
   IS the OCaml worker. *)
let main ?(on_ready = ignore) () : unit =
  let opts = parse_argv () in
  (if opts.help then begin
     show_help ();
     !exit_fn 0
   end);
  if opts.version then begin
    !log_fn (Common_version.format_version ());
    !exit_fn 0
  end;
  let root_dir = Option.value opts.root_dir ~default:"" in
  let repo = Option.value opts.repo ~default:"" in
  if root_dir = "" then begin
    !error_fn "root-dir is required";
    !exit_fn 1
  end;
  if repo = "" then begin
    !error_fn "repo is required";
    !exit_fn 1
  end;
  shutdown_on_graph_delete := opts.shutdown_on_graph_delete;
  let on_stopped (error : exn option) : unit =
    Worker_log.info "db-worker-node-stopped" [];
    !exit_fn (match error with Some _ -> 1 | None -> 0)
  in
  E.async (fun () ->
      E.catch
        (E.map
           (fun (daemon : daemon) ->
              Worker_log.info "db-worker-node-ready"
                [ "host", daemon.host
                ; "port", string_of_int daemon.port ];
              let stop () = E.async (fun () -> E.map (fun _ -> ()) (daemon.stop ())) in
              Node_process.on_signal "SIGINT" stop;
              Node_process.on_signal "SIGTERM" stop;
              on_ready stop)
           (!start_daemon_fn
              { opt_root_dir = root_dir
              ; opt_graphs_dir = opts.graphs_dir
              ; opt_lifecycle_dir = opts.lifecycle_dir
              ; opt_repo = repo
              ; opt_admission_ticket = opts.admission_ticket
              ; opt_graph_generation = opts.graph_generation
              ; opt_create_empty_db = opts.create_empty_db
              ; opt_owner_source = Option.value opts.owner_source ~default:""
              ; opt_embedding_endpoint = opts.embedding_endpoint
              ; opt_embedding_model_id = opts.embedding_model_id
              ; opt_log_level = opts.log_level
              ; opt_on_stopped = on_stopped }))
        (fun error ->
           let code =
             match error with
             | Dispatcher.Exn_info (_, kvs) ->
                 (match kv_get kvs "code" with
                  | Some (Wire.Keyword c) -> c
                  | _ -> "")
             | _ -> ""
           in
           let message =
             match error with
             | Dispatcher.Exn_info (msg, _) -> msg
             | _ -> Printexc.to_string error
           in
           if code = "missing-root-dir" || code = "root-dir-permission" then
             !error_fn message
           else if
             Common_util.str_includes message ".node"
             || Common_util.str_includes message "Cannot find module"
             || Common_util.str_includes message "MODULE_NOT_FOUND"
             || Common_util.str_includes message "bindings file"
           then
             !error_fn
               ("db-worker-node failed to start: bundled runtime files are \
                 missing or incomplete. Rebuild with `pnpm \
                 db-worker-node:release:bundle` and ensure \
                 `dist/db-worker-node.js` exists and assets listed in \
                 `dist/db-worker-node-assets.json` are next to it. Root \
                 error: " ^ message)
           else
             !error_fn
               ("db-worker-node failed to start: " ^ message);
           (match error with
            | Dispatcher.Exn_info _ -> ()
            | _ -> !error_fn (Printexc.get_backtrace ()));
           !exit_fn 1;
           E.pure ()))
