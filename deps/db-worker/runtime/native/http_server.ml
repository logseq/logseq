(* Platform-spec adapter over the shared threaded HTTP server. Keeping
   this module thin preserves the worker's Node-shaped effect surface
   while the socket, parser, keep-alive and chunked-response logic live
   in logseq-native-http. *)

module Shared = Logseq_native_http.Http_server
module E = Db_worker_effect

type server = Shared.server
type req = Shared.req
type res = Shared.res

let () =
  Shared.set_error_logger (fun error ->
      Worker_log.error "http-server-handler-failed" [ "error", error ])

let create handler = Shared.create handler
let disable_timeouts = Shared.disable_timeouts

let listen server ~port ~host =
  match Shared.listen server ~port ~host with
  | Ok port -> E.pure port
  | Error error -> E.error error

let address_port = Shared.address_port

let close server =
  Shared.close server;
  E.pure true

let req_method = Shared.req_method
let req_url = Shared.req_url
let on_close = Shared.on_close
let read_body req = E.pure (Shared.read_body req)
let read_body_buffer req = E.pure (Shared.read_body_buffer req)
let disconnected_client_error error =
  match error with
  | Unix.Unix_error ((Unix.EPIPE | Unix.ECONNRESET), "write", _) -> true
  | _ -> false

(* Node response writes do not synchronously fail request handling when
   the peer disconnects. Match that boundary here: once the client is
   gone there is no useful error response to send, and surfacing EPIPE
   would only cascade into write-after-end noise in the generic invoke
   error path. *)
let ignoring_disconnected_write f =
  try f () with error when disconnected_client_error error -> ()

let write_head res ~status ~headers =
  ignoring_disconnected_write (fun () -> Shared.write_head res ~status ~headers)

let write res data =
  ignoring_disconnected_write (fun () -> Shared.write res data)

let res_end res =
  ignoring_disconnected_write (fun () -> Shared.res_end res)
