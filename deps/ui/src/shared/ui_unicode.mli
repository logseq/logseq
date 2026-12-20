val utf16_units : String.t -> int array
val add_scalar : Buffer.t -> int -> unit
val add_json_escape : Buffer.t -> string -> int ref -> exn -> unit
