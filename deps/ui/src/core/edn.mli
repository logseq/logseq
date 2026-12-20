type token =
    TOpen of char
  | TClose of char
  | TStr of string
  | TAtom of string
  | TDiscard
  | TSetOpen
val is_delim : char -> bool
val skip_ws : string -> int -> int
exception Parse_error of string
val parse_value : string -> int -> Wire.t * int
val parse : string -> Wire.t
val parse_exact : string -> Wire.t
val to_string : Wire.t -> string
val pretty : Wire.t -> string
