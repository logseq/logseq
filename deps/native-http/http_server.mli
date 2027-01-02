(** Shared threaded HTTP/1.1 server for Logseq native processes.

    One accept thread plus one connection thread per client. The handler
    owns the response: call {!write_head}, zero or more {!write}, then
    {!res_end}. Streaming responses such as SSE may keep the response open;
    register {!on_close} to detect disconnects while the connection thread
    buffers pipelined input. A full read buffer applies backpressure until
    the response ends or the server closes. *)

type req
type res
type server

val create : ?max_body_bytes:int -> ?error_headers:(string * string) list -> (req -> res -> unit) -> server
val set_error_logger : (string -> unit) -> unit
val listen : server -> port:int -> host:string -> (int, exn) result
val close : server -> unit
val address_port : server -> int option
val disable_timeouts : server -> unit

val req_method : req -> string
val req_url : req -> string
val req_headers : req -> (string * string) list
val req_body : req -> string
val read_body : req -> string
val read_body_buffer : req -> string
val on_close : req -> (unit -> unit) -> unit

val header_lookup : (string * string) list -> string -> string option
val write_head : res -> status:int -> headers:(string * string) list -> unit
val write : res -> string -> unit
val res_end : res -> unit

(** Run a synchronous upgraded protocol on the connection thread. The server
    owns and closes the descriptor when the callback returns. Clients must
    wait for the 101 response before sending protocol data. *)
val upgrade : res -> headers:(string * string) list -> (Unix.file_descr -> unit) -> unit
