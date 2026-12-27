val of_string_lossy : string -> Moji.t
val to_string : Moji.t -> string
val of_utf8 : string -> Moji.t
val leading_space_width : string -> int
val utf16_length : string -> int
val utf16_units : string -> int array
val truncate_utf16 : string -> int -> string
