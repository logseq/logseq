(* Worker client: spawn js/db-worker.js, install MagicPortal fs globals,
   Comlink surface both directions, and the postMessage dispatch loop.
   Mirrors frontend/persist_db/browser.cljs + frontend/handler/worker.cljs.
   The LUI WebView desktop host uses Desktop_client instead of a JS worker. *)

open Promise_ext
let supports_markdown_mirror = Lui_web_desktop.available

(* The worker went away, so the call has no reply and no error text. *)
exception Worker_stopped

let rejection error =
  match Js.Exn.anyToExnInternal error with
  | Js.Exn.Error error ->
      Failure (Option.value (Js.Exn.message error) ~default:(Js.String.make error))
  | Desktop_client.Disconnected -> Worker_stopped
  | error -> error

type message_handler = string -> Wire.t -> unit

type t =
  { invoke_fn : string -> Wire.t list -> Wire.t Js.Promise.t
  ; mutable on_message : message_handler
  ; dead : string Js.Promise.t
  }

type global

external global_this : global = "globalThis"

external global_set : global -> string -> 'a -> unit = "" [@@mel.set_index]

let set_global name value = global_set global_this name value

(* renderer-side api registry the worker calls back through
   Comlink.expose ({remoteInvoke}). *)
let api_handlers : (string, Wire.t list -> Wire.t Js.Promise.t) Hashtbl.t =
  Hashtbl.create 32

let register_api name f = Hashtbl.replace api_handlers name f

let decode_args transit_args =
  match Transit.of_string transit_args with
  | Wire.Array xs | Wire.List xs -> xs
  | w -> [ w ]

let remote_invoke_js =
  fun [@u] name transit_args ->
    match Hashtbl.find_opt api_handlers name with
    | Some f -> (
        try
          let args = decode_args transit_args in
          (* handler rejections propagate to the returned promise — the
             worker's remoteInvoke must settle instead of hanging *)
          let* result = f args in
          Js.Promise.resolve (Transit.to_string result)
        with exn -> Js.Promise.reject exn)
    | None -> Js.Promise.reject (Failure ("not found thread-api: " ^ name))

let install_remote_invoke worker =
  (* cljs main-thread thread-api callbacks the worker invoke_remote's;
     progress + ui-state pushes we don't surface yet *)
  register_api "thread-api/search-index-build-progress"
    (fun _ -> Js.Promise.resolve Wire.Nil);
  register_api "thread-api/set-ui-state"
    (fun _ -> Js.Promise.resolve Wire.Nil);
  let exposed = Js.Dict.empty () in
  Js.Dict.set exposed "remoteInvoke" remote_invoke_js;
  Comlink.expose exposed worker

let json_string data =
  match Js.Json.classify data with
  | Js.Json.JSONString s -> Some s
  | _ -> None

let json_field name data =
  match Js.Json.classify data with
  | Js.Json.JSONObject obj -> Js.Dict.get obj name
  | _ -> None

(* [emit] indirection lets the app's post-create assignment
   ([t.on_message <- Worker_events.dispatch]) reach frames that arrive
   after [create] returns. *)
type sink = { mutable emit : message_handler }

(* ignore Comlink-internal frames; transit events arrive as strings. *)
let handle_frame (sink : sink) data =
  let frame_type =
    match json_field "type" data with
    | Some v -> Option.value (json_string v) ~default:""
    | None -> ""
  in
  if frame_type = "RAW" || frame_type = "APPLY" || frame_type = "RELEASE"
     || frame_type = "HANDLER"
  then ()
  else
    match json_string data with
    | Some transit_text -> (
        let frame =
          try Some (Transit.of_string transit_text)
          with _ ->
            Ui_services.log_error
              ("db-worker frame decode failed", transit_text);
            None
        in
        match frame with
        | Some (Wire.Array (Wire.Keyword e :: rest))
        | Some (Wire.List (Wire.Keyword e :: rest)) ->
            let payload =
              match rest with [ p ] -> p | _ -> Wire.Array rest
            in
            sink.emit e payload
        | _ -> ())
    | None -> ()

let onmessage (sink : sink) worker event =
  let data = Comlink.json_data event in
  match json_string data with
  | Some "keepAliveResponse" ->
      Comlink.worker_post_message worker "keepAliveRequest"
  | Some _ -> handle_frame sink data
  | None -> handle_frame sink data

(* invoke qkw (e.g. "thread-api/init") with decoded wire args *)
let invoke t name args =
  match name, args with
  | "ui/finish-file-graph-import", _ when not (Lui_web_desktop.available ()) ->
      Js.Promise.resolve Wire.Nil
  | "ui/download-remote-graph", [ repo; uuid; e2ee; app_state; config; schema ] ->
      let* _ = t.invoke_fn "thread-api/sync-app-state" [ app_state ] in
      let* _ = t.invoke_fn "thread-api/set-db-sync-config" [ config ] in
      t.invoke_fn "thread-api/db-sync-download-graph-by-id"
        [ repo; uuid; e2ee; Wire.Bool true; schema ]
  | _ -> t.invoke_fn name args

let invoke1 t name a = invoke t name [ a ]
let invoke2 t name a b = invoke t name [ a; b ]

(* Browser editors already commit on blur and leave navigation to the browser. *)
let recover_validation_error _ promise = promise

(* Comlink serializes a worker validation exception as a JavaScript Error
   whose only surviving discriminator is the OCaml constructor text. The
   worker has already broadcast the notification payload before rejecting,
   so a fire-and-forget UI write must consume that expected rejection.
   Unexpected failures are re-raised into the returned promise unchanged in
   control-flow terms: callers that ignore the write still see them as
   unhandled instead of silently losing programmer or transaction errors. *)
external promise_error_name : Js.Promise.error -> string = "name" [@@mel.get]
external promise_error_message : Js.Promise.error -> string = "message" [@@mel.get]

let validation_notification_rejection error =
  promise_error_name error = "MelangeError"
  && promise_error_message error = "Outliner_validate.Notification/1"

(* [Js.Promise.reject] only accepts OCaml exceptions, but a promise rejection
   crossing Comlink is the opaque original JavaScript value. Rejecting with
   that value preserves unrelated failures exactly instead of wrapping them. *)
external reject_error : Js.Promise.error -> 'a Js.Promise.t = "reject"
[@@mel.scope "Promise"]

let recover_notification_rejection promise =
  Js.Promise.catch
    (fun error ->
      if validation_notification_rejection error then Js.Promise.resolve ()
      else reject_error error)
    promise

let set_worker_fs worker =
  let portal = Comlink.new_portal worker in
  let install name =
    ignore
      (let* v = (Comlink.portal_get portal name) in
      set_global name v;
      Js.Promise.resolve ())
  in
  install "fs";
  install "pfs";
  install "workerThread"

(* wired by the app layer at boot — this module can't reach Toast
   without a cycle through Runtime *)
let notify_worker_failure = ref (fun () -> ())

type publishing_api


let take_boot_worker : unit -> Comlink.worker Js.Undefined.t =
  [%mel.raw "function () { const worker = window.__LOGSEQ_BOOT_WORKER__; delete window.__LOGSEQ_BOOT_WORKER__; return worker }"]

let db_worker_url : unit -> string =
  [%mel.raw
    "function () { var m = window.__LOGSEQ_CACHE_MANIFEST__ || {}; var params = []; if (m.worker) params.push('v=' + m.worker); if (m.sqliteWasm) params.push('wasm=' + m.sqliteWasm); params.push('opfs-disable'); return 'js/db-worker.js' + '?' + params.join('&') }"]

external load_publishing_api : string -> publishing_api = "require"

external publishing_open : publishing_api -> string -> string -> unit Js.Promise.t = "open"
  [@@mel.send]

external publishing_invoke : publishing_api -> string -> string -> string Js.Promise.t = "invoke"
  [@@mel.send]

let memory_open repo transit =
  publishing_open (load_publishing_api "lui-shims/publishing-db") repo transit

let memory_invoke name args =
  publishing_invoke (load_publishing_api "lui-shims/publishing-db") name args

external finally : 'a Js.Promise.t -> ((unit -> unit)[@mel.uncurry]) -> 'a Js.Promise.t
  = "finally" [@@mel.send]

external u8_buffer : Js.Typed_array.Uint8Array.t -> Js.Typed_array.ArrayBuffer.t
  = "buffer" [@@mel.get]

(* A race against a shared worker-lifetime promise would retain one
   reaction per completed call until the worker crashes. *)
module Pending_calls = struct
  type t =
    { mutable failure : exn option
    ; mutable next_id : int
    ; pending : (int, exn -> unit) Hashtbl.t
    }

  let create () = {failure = None; next_id = 0; pending = Hashtbl.create 16}

  let invoke calls send =
    match calls.failure with
    | Some error -> Js.Promise.reject error
    | None ->
        let request = send () in
        let id = calls.next_id in
        calls.next_id <- id + 1;
        let failure = Js.Promise.make (fun ~resolve:_ ~reject ->
          Hashtbl.add calls.pending id (fun error -> reject error [@u])) in
        finally (Js.Promise.race [|request; failure|])
          (fun () -> Hashtbl.remove calls.pending id)

  let fail calls error =
    calls.failure <- Some error;
    Hashtbl.iter (fun _ reject -> reject error) calls.pending;
    Hashtbl.clear calls.pending
end

let create () =
  if Ui_services.env_publishing () then
    { invoke_fn = (fun name args ->
        let* result = memory_invoke name (Transit.to_string (Wire.Array args)) in
        Js.Promise.resolve (Transit.of_string result))
    ; on_message = (fun _ _ -> ())
    ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())
    }
  else
  if Lui_web_desktop.available () then (
    let transport = Desktop_client.create_transport () in
    let client = {
      invoke_fn = Desktop_client.invoke transport;
      on_message = (fun _ _ -> ()); dead = transport.Desktop_client.dead } in
    transport.sink <- (fun kind payload -> client.on_message kind payload);
    Desktop_client.start_events transport ~on_failure:(fun () -> !notify_worker_failure ());
    client)
  else
    let worker =
      match Js.Undefined.toOption (take_boot_worker ()) with
      | Some worker -> worker
      | None -> Comlink.new_module_worker (db_worker_url ()) (Comlink.module_worker_opts ())
    in
    set_worker_fs worker;
    let proxy = Comlink.wrap worker in
    let calls = Pending_calls.create () in
    let kill = ref (fun (_ : exn) -> ()) in
    let dead : string Js.Promise.t =
      Js.Promise.make (fun ~resolve:_ ~reject ->
          kill := fun e -> reject e [@u])
    in
    let sink = { emit = (fun _ _ -> ()) } in
    let wire_of_binary_result result =
      match Js.Nullable.toOption result with
      | Some result_payload ->
          Wire.Binary
            (Bytes.unsafe_to_string (Web_dom.u8_to_bytes result_payload))
      | None -> Wire.Nil
    in
    let invoke_fn name args =
      match name, args with
      | "thread-api/export-zip-snapshot", [ Wire.String repo ] ->
          let* data, metadata =
            Pending_calls.invoke calls (fun () -> Comlink.export_zip_snapshot proxy repo)
          in
          (match Transit.of_string metadata with
           | Wire.Map fields ->
               let database = wire_of_binary_result (Js.Nullable.return data) in
               Js.Promise.resolve (Wire.Map ((Wire.kw "database", database) :: fields))
           | _ -> failwith "Invalid ZIP snapshot metadata")
      | endpoint, [ Wire.String repo ]
        when endpoint = "thread-api/export-db-binary"
             || endpoint = "thread-api/export-client-ops-db-binary" ->
          (* Binary payloads can cross Comlink as a transferred Uint8Array.
             The generic transit path would base64-encode and materialize the
             whole SQLite export several times in both worker and UI. *)
          let* result =
            Pending_calls.invoke calls (fun () ->
              Comlink.remote_invoke_binary proxy name
                (Js.Undefined.return repo) Js.Undefined.empty)
          in
          Js.Promise.resolve (wire_of_binary_result result)
      | "thread-api/import-db-binary",
        [ Wire.String repo; Wire.Binary payload; Wire.Map _ ] ->
          let payload_u8 = Web_dom.binary_to_u8 payload in
          let payload_u8 =
            Comlink.transfer payload_u8 [| u8_buffer payload_u8 |]
          in
          let* result =
            Pending_calls.invoke calls (fun () ->
              Comlink.remote_invoke_binary proxy name
                (Js.Undefined.return repo) (Js.Undefined.return payload_u8))
          in
          Js.Promise.resolve (wire_of_binary_result result)
      | _ ->
          let transit_args = Transit.to_string (Wire.Array args) in
          let* result =
            Pending_calls.invoke calls (fun () ->
              Comlink.remote_invoke proxy name transit_args)
          in
          Js.Promise.resolve (Transit.of_string result)
    in
    let t =
      { invoke_fn; on_message = (fun _ _ -> ()); dead }
    in
    ignore (dead |> Js.Promise.catch (fun _ -> Js.Promise.resolve ""));
    sink.emit <- (fun kind payload -> t.on_message kind payload);
    Comlink.set_onmessage worker (fun event -> onmessage sink worker event);
    Comlink.set_onerror worker (fun err ->
        Pending_calls.fail calls Worker_stopped;
        !kill Worker_stopped;
        Ui_services.log_error ("db-worker error", err);
        !notify_worker_failure ());
    Comlink.set_onmessageerror worker (fun err ->
        Ui_services.log_error ("db-worker messageerror", err);
        !notify_worker_failure ());
    install_remote_invoke worker;
    t
