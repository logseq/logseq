type mode = Transit_core.Json.mode = Normal | Verbose
type value =
  Transit_core.Json.value =
    Null
  | Bool of bool
  | String of string
  | Int of int
  | Int64 of int64
  | Float of float
  | Binary of string
  | Keyword of string
  | Symbol of string
  | Big_decimal of string
  | Big_int of string
  | Date of int64
  | Uuid of string
  | Uri of string
  | Array of value list
  | Map of (value * value) list
  | Set of value list
  | List of value list
  | Tagged of string * value
exception Decode_error of string
module Internal = Transit_core.Json.Internal
type cache = { values : (string, int) Hashtbl.t; mutable next_index : int; }
type write_context = { mode : mode; cache : cache; }
type cached = Cached_value of Wire.t | Cached_tag of string
type read_context = {
  cache : (int, cached) Hashtbl.t;
  mutable next_cache_index : int;
}
val base64_decode : string -> string
val of_string : string -> Wire.t
val of_lexbuf : Lexing.lexbuf -> Wire.t
val to_string : Wire.t -> string
