val occupied : string -> bool

val remove_unoccupied : string -> unit
val backup_files : string -> (string * string) list
val backup : string -> (string * string) list
type entry = { name : string; ctime_ms : float }
val entries : string -> entry list
val read : string -> string -> string
val delete : string -> string -> unit
val restore : string -> string -> string -> unit
val validate_paths : string -> string list -> unit
