val var_ref : string -> (string * string option) option
val substitute : (string -> string option) -> string -> string option
type resolution = Visiting | Resolved of string option
val resolve_layers :
  root:(string * string) list ->
  body:(string * string) list ->
  application:(string * string) list ->
  overrides:(string * string) list -> (string, string) Hashtbl.t
val compute : parent:(string, string) Hashtbl.t -> (string * string) list -> (string, string) Hashtbl.t
