type target = Process of { path : string; args : string list; stdout_tail : int option } | Websocket of string
val open_channel : ?once:bool -> string -> target -> (int * (unit -> unit), Plugin_protocol.error) result
val write : string -> int -> binary:bool -> string -> (unit, Plugin_protocol.error) result
val close : string -> int -> bool
val cancel_plugin : string -> unit
val emit_event : (string -> Json.t -> (unit -> unit) -> unit) ref
