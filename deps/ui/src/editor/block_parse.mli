module S = String
val uuid_shaped : string -> bool
val scan_tok :
  string -> int -> ([> `Page | `Tag | `Tagref ] * string * int) option
val parse_title :
  string -> string * Wire.t list * Wire.t list * (string * string) list
val title_fields : string -> (string * Wire.t) list * (string * string) list
