type t =
    Null
  | Bool of bool
  | Num of float
  | Str of string
  | Arr of t list
  | Obj of (string * t) list
val encode : t -> string
exception Parse_error
val decode : string -> t
val get_arr : t -> t list option
val get_str : t -> string option
val get_num : t -> float option
val member : string -> t -> t option
