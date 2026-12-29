(** The runtime owns callbacks. Each window owns its projection budget. *)
type budget
val create : now:(unit -> float) -> budget
val begin_frame : budget -> unit
val install : Quickjs_runtime.t -> Plugin_protocol.callback_id -> unit -> unit
val algorithm : budget -> string -> Lui.Custom_layout.algorithm
