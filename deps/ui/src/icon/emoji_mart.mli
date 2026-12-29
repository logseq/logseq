external emoji_data : Js.Json.t Js.Undefined.t = "__emojiData"
  [@@mel.scope "window"]
val mart_categories : Js.Json.t lazy_t
val mart_aliases : Js.Json.t lazy_t
val install : unit -> unit
val emoji_char : string -> string option
val search : string -> ((string * string) list -> unit) -> unit
val all_emojis : unit -> (string * string) list
val emoji_count : unit -> int
val emoji_id_valid : string -> bool
val emoji_shortcode_id : string -> string option
val emoji_id_of_name : string -> string option
