type children = (string * (string * string) list) list
type source = {
  get : string -> children option;
  keys : unit -> string array;
}
val install : source -> unit
val decode_children : Json.t -> children
val flip_h_suffix : string
val tabler_children : string -> children
val tabler_names : unit -> string list
