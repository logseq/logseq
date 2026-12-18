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
let write_head = Shared.write_head
let write = Shared.write
let res_end = Shared.res_end
