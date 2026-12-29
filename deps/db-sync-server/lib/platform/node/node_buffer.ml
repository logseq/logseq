type t

external alloc : int -> t = "alloc" [@@mel.scope "Buffer"]
external concat : t array -> t = "concat" [@@mel.scope "Buffer"]
external from_string : string -> (_[@mel.as "utf8"]) -> t = "from" [@@mel.scope "Buffer"]
external from_binary_string : string -> (_[@mel.as "binary"]) -> t = "from" [@@mel.scope "Buffer"]
external from_base64_string : string -> (_[@mel.as "base64"]) -> t = "from" [@@mel.scope "Buffer"]
external length : t -> int = "length" [@@mel.get]
external subarray : t -> int -> int -> t = "subarray" [@@mel.send]
external read_uint32_be : t -> int -> int = "readUInt32BE" [@@mel.send]
external write_uint32_be : t -> int -> int -> unit = "writeUInt32BE" [@@mel.send]
external copy_to : t -> target:t -> target_start:int -> source_start:int -> source_end:int -> unit = "copy" [@@mel.send]
external to_utf8_string : t -> (_[@mel.as "utf8"]) -> string = "toString" [@@mel.send]

let empty = alloc 0
let concat_list chunks = concat (Array.of_list chunks)

let frame payload =
  let payload_length = length payload in
  let output = alloc (4 + payload_length) in
  write_uint32_be output payload_length 0;
  copy_to payload ~target:output ~target_start:4 ~source_start:0 ~source_end:payload_length;
  output

let of_utf8_string value = from_string value
let to_string value = to_utf8_string value

external to_base64 : t -> (_[@mel.as "base64"]) -> string = "toString" [@@mel.send]
external to_binary_string : t -> (_[@mel.as "binary"]) -> string = "toString" [@@mel.send]
external to_hex : t -> (_[@mel.as "hex"]) -> string = "toString" [@@mel.send]
