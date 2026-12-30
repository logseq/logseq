(* Endpoint registry + transit-string dispatch. Mirrors
   frontend.common.thread-api/remote-function: args arrive as a
   transit-encoded vector, result leaves transit-encoded; errors are
   encoded as tagged "error" values like ExceptionInfo. *)


type handler = Wire.t list -> Wire.t Db_worker_effect.t

let handlers : (string, handler) Hashtbl.t = Hashtbl.create 127

exception Exn_info = Ex_info.Exn_info

let register name f = Hashtbl.replace handlers name f
let registered name = Hashtbl.mem handlers name
let registered_names () = Hashtbl.fold (fun k _ acc -> k :: acc) handlers []

(* invoke_raw lets a synchronous raise escape the handler call — cljs
   (apply f args) throwing inside remote-function's try rejects
   remoteInvoke instead of resolving error transit. *)
let invoke_raw name args =
  match Hashtbl.find_opt handlers name with
  | Some f -> f args
  | None ->
      (* cljs (throw (ex-info (str "not found thread-api: " qkw) {})) —
         a synchronous throw: remoteInvoke rejects, the failure never
         enters the handler's promise channel. *)
      raise (Exn_info ("not found thread-api: " ^ name, []))

let invoke name args =
  try invoke_raw name args with exn -> Db_worker_effect.error exn

(* cljs (ex-message e) — the raw message, not Printexc.to_string's
   Constructor(...) rendering. *)
let exn_message = function
  | Datascript.Query_timeout m -> m
  | Invalid_argument m -> m
  | Failure m -> m
  | Assert_failure (file, line, col) ->
      Printf.sprintf "Assert failed: %s %d:%d" file line col
  | exn -> Printexc.to_string exn


let error_payload message data =
  Wire.Map [ (Wire.keyword "message", Wire.String message); (Wire.keyword "data", data) ]

let encode_error _name exn =
  match exn with
  (* cljs ExceptionInfo -> ~#error {:message m :data m} *)
  | Exn_info (msg, kvs) -> Wire.Tagged ("error", error_payload msg (Wire.Map kvs))
  | Outliner_validate.Notification w ->
      let message =
        match w with
        | Wire.Map _ ->
            (match Wire.get "payload" w with
             | Some p ->
                 (match Wire.get "message" p with
                  | Some (Wire.String m) -> m
                  | _ -> exn_message exn)
             | None -> exn_message exn)
        | _ -> exn_message exn
      in
      Wire.Tagged ("error", error_payload message w)
  (* cljs js/Error -> ~#js/Error {:message m} *)
  | _ ->
      Wire.Tagged
        ( "js/Error",
          Wire.Map [ (Wire.keyword "message", Wire.String (exn_message exn)) ] )

let invoke_transit name transit_args =
  let open Db_worker_effect.Infix in
  let args =
    match Transit_codec.of_string transit_args with
    | Wire.Array xs -> xs
    | Wire.List xs -> xs
    | Wire.Nil -> []
    | other -> [ other ]
  in
  (* cljs remote-function: `invoke` raising synchronously — unknown
     endpoint or an eager raise inside the handler call — makes
     remoteInvoke throw/reject: the error escapes untouched rather
     than error transit. In an effect context the E.bind/E.catch
     machinery captures it as a rejection. A handler's failure
     arriving as a rejected effect (settled or pending) is cljs's
     p/catch path: it resolves to error transit. *)
  let log_exn exn =
    (* the transit error's :message is the only thing callers log — keep
       the full payload worker-side so console dumps carry the failing
       endpoint and its ex-data *)
    match exn with
    | Exn_info (msg, kvs) ->
        Worker_log.error "api/error"
          [ "endpoint", name
          ; "message", msg
          ; "data", Transit_codec.to_string (Wire.Map kvs) ]
    | Outliner_validate.Notification w ->
        let message =
          match w with
          | Wire.Map _ -> (
              match Wire.get "payload" w with
              | Some p -> (
                  match Wire.get "message" p with
                  | Some (Wire.String m) -> m
                  | _ -> exn_message exn)
              | None -> exn_message exn)
          | _ -> exn_message exn
        in
        (* Validation notifications are expected user-input outcomes and
           have already been broadcast to clients. Keep the endpoint payload
           available as diagnostic info without presenting the handled edit
           as a worker error. *)
        Worker_log.info "api/validation"
          [ "endpoint", name
          ; "message", message
          ; "data", Transit_codec.to_string w ]
    | exn ->
        Worker_log.error "api/error"
          [ "endpoint", name; "message", exn_message exn ]
  in
  match (try `Task (invoke_raw name args) with exn -> `Raise exn) with
  | `Raise exn -> log_exn exn; raise exn
  | `Task task ->
      Db_worker_effect.catch task (fun exn ->
          log_exn exn;
          Db_worker_effect.pure (encode_error name exn))
      >>= fun result -> Db_worker_effect.pure (Transit_codec.to_string result)
