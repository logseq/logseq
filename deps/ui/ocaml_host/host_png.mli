val encode : w:int -> h:int -> bytes -> string
val unpremultiply : bytes -> bytes
val encode_compressed : w:int -> h:int -> bytes -> string
val chunk : Buffer.t -> string -> bytes -> unit
val deflate_stored : bytes -> string
