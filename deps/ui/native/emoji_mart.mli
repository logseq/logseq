val install : unit -> unit
val emoji_id_valid : string -> bool
val emoji_shortcode_id : string -> string option
val emoji_char : string -> string option
val all_emojis : unit -> (string * string) list
val emoji_id_of_name : string -> string option
val emoji_count : unit -> int
val search : string -> ((string * string) list -> unit) -> unit
