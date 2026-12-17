(* Worker client: spawn js/db-worker.js, install MagicPortal fs globals,
   Comlink surface both directions, and the postMessage dispatch loop.
   Mirrors frontend/persist_db/browser.cljs + frontend/handler/worker.cljs.
   Under Electron there is no JS worker — Daemon_client bridges to the
   native OCaml db-worker over IPC + HTTP/SSE. *)

open Promise_ext
let supports_markdown_mirror = Lui_web_desktop.available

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
  (* The SDL transport alone holds a staging reservation. *)
  | "ui/finish-file-graph-import", _ -> Js.Promise.resolve Wire.Nil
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


let db_worker_url : unit -> string =
  [%mel.raw
    "function () { var m = window.__LOGSEQ_CACHE_MANIFEST__ || {}; var params = []; if (m.worker) params.push('v=' + m.worker); if (m.sqliteWasm) params.push('wasm=' + m.sqliteWasm); return 'js/db-worker.js' + (params.length ? '?' + params.join('&') : '') }"]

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

(* registered by the graphs importer — the scan worker reads file contents
   lazily, and its ui-requests must be resolved on the scan worker itself;
   answering through the main transport would never reach it *)
let scan_read_import_file : (string -> Wire.t Js.Promise.t) option ref = ref None

(* Desktop graph workers are bound to a graph. The scan uses the in-memory
   endpoint from a short-lived worker even when the graph list is empty. *)
let invoke_desktop invoke name args =
  if name <> "thread-api/scan-file-graph" then invoke name args
  else
    let worker = Comlink.new_module_worker (db_worker_url ()) (Comlink.module_worker_opts ()) in
    let failure = Js.Promise.make (fun ~resolve:_ ~reject ->
        let fail _ = reject (Failure "Directory scan worker failed") [@u] in
        Comlink.set_onerror worker fail;
        Comlink.set_onmessageerror worker fail)
    in
    (* the scan worker reads file contents lazily through ui-requests —
       resolve them on the scan worker itself or every read times out *)
    let proxy = Comlink.wrap worker in
    let scan_invoke n a =
      Comlink.remote_invoke proxy n (Transit.to_string (Wire.Array a))
    in
    let reject_scan id =
      ignore
        (scan_invoke "thread-api/reject-ui-request"
           [ Wire.String id
           ; Wire.Map [ Wire.kw "code", Wire.kw "ui-request-rejected" ] ])
    in
    let scan_sink =
      { emit =
          (fun kind payload ->
            if kind = "db-worker/ui-request" then
              match
                ( Wire.map_get_string payload "request-id"
                , Option.bind (Wire.get payload "action") Wire.as_keyword )
              with
              | Some id, Some "read-import-file" -> (
                  let path =
                    match Wire.get payload "payload" with
                    | Some p -> (
                        match Wire.map_get_string p "path" with
                        | Some x -> x
                        | None -> "")
                    | None -> ""
                  in
                  match !scan_read_import_file with
                  | None -> reject_scan id
                  | Some handler ->
                    ignore
                      ((let* result = handler path in
                        let* _ =
                          scan_invoke "thread-api/resolve-ui-request"
                            [ Wire.String id; result ]
                        in
                        Js.Promise.resolve ())
                       |> Js.Promise.catch (fun _ ->
                            reject_scan id;
                            Js.Promise.resolve ())))
              | Some id, _ -> reject_scan id
              | _ -> ())
      }
    in
    Comlink.set_onmessage worker (fun event -> onmessage scan_sink worker event);
    let request =
      Comlink.remote_invoke proxy name (Transit.to_string (Wire.Array args))
    in
    let* result =
      finally (Js.Promise.race [| request; failure |])
        (fun () -> Comlink.worker_terminate worker)
    in
    Js.Promise.resolve (Transit.of_string result)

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
      invoke_fn = invoke_desktop (Desktop_client.invoke transport);
      on_message = (fun _ _ -> ()); dead = transport.Desktop_client.dead } in
    transport.sink <- (fun kind payload -> client.on_message kind payload);
    Desktop_client.start_events transport ~on_failure:(fun () -> !notify_worker_failure ());
    client)
  else if Daemon_client.is_electron () then (
    let tr = Daemon_client.create_transport () in
    let t =
      { invoke_fn = invoke_desktop (Daemon_client.invoke tr)
      ; on_message = (fun _ _ -> ())
      ; dead = tr.Daemon_client.dead
      }
    in
    tr.sink <- (fun kind payload -> t.on_message kind payload);
    t)
  else
    let worker =
      Comlink.new_module_worker
        (db_worker_url ())
        (Comlink.module_worker_opts ())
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
    let invoke_fn name args =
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
        let error = Failure "db-worker crashed" in
        Pending_calls.fail calls error;
        !kill error;
        Ui_services.log_error ("db-worker error", err);
        !notify_worker_failure ());
    Comlink.set_onmessageerror worker (fun err ->
        Ui_services.log_error ("db-worker messageerror", err);
        !notify_worker_failure ());
    install_remote_invoke worker;
    t
