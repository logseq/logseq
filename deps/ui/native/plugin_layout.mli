(** The runtime owns callbacks. Each window owns its projection budget. *)
type budget
val create : now:(unit -> float) -> budget
val begin_frame : ?invalidate:(unit -> unit) -> budget -> unit
val install : Plugin_protocol.callback_id -> project:(seconds:float -> Json.t -> Json.t option) -> unit -> unit
val algorithm : budget -> string -> Lui.Custom_layout.algorithm
