type t =
    Nil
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
  | Date_ms of int64
  | Uuid of string
  | Uri of string
  | Array of t list
  | List of t list
  | Map of (t * t) list
  | Set of t list
  | Tagged of string * t
val kw : string -> t
val str : string -> t
val as_string : t -> string option
val as_int : t -> int option
val as_bool : t -> bool option
val as_keyword : t -> string option
val as_uuid : t -> string option
val get : t -> string -> t option
val map_get : t -> string -> t option
val map_get_string : t -> string -> string option
val map_get_int : t -> string -> int option
val map_get_uuid : t -> string -> string option
val args_list : t -> t list
val elems : t -> t list
val block_of_pair : t -> t option
val is_uuid_string : string -> bool
val is_canonical_uuid_string : string -> bool
val page_ref : string -> t
