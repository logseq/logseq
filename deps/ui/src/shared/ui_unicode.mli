val name_key : string -> string
val trim : string -> string
val page_name_key : string -> string
val utf16_units : String.t -> int array
val trim_left_js_whitespace : String.t -> String.t
val drop_js_whitespace : String.t -> String.t
val truncate_utf16 : ?preserve_graphemes:bool -> String.t -> int -> String.t
val add_scalar : Buffer.t -> int -> unit
val add_json_escape : Buffer.t -> string -> int ref -> exn -> unit
