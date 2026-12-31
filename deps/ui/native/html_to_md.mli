type node =
    Text of string
  | Element of string * (Markup.name * string) list * node list
type context = { level : int; pre : bool; in_table : bool; emphasis : bool; }
val convert : ?emphasis:bool -> string -> string option
