val name_key : string -> string
val page_name_key : string -> string
val trim_js_whitespace : String.t -> String.t
val utf16_units : String.t -> int array
val trim_left_js_whitespace : String.t -> String.t
val drop_js_whitespace : String.t -> String.t
val utf16_budget : int -> Moji.utf16 Moji.length
val truncate_utf16 : ?preserve_graphemes:bool -> String.t -> Moji.utf16 Moji.length -> String.t
val add_scalar : Buffer.t -> int -> unit
val add_json_escape : Buffer.t -> string -> int ref -> exn -> unit
