type t =
    Null
  | Bool of bool
  | Number of float
  | String of string
  | Array of t array
  | Object of (string * t) list
val get : string -> t -> t option
val as_string : t -> string option
val as_array : t -> t array option
val as_object : t -> (string * t) list option
val as_number : t -> float option
val stringify : t -> string
val stringify_pretty : t -> string
