val occupied : string -> bool

val remove_unoccupied : string -> unit
val backup_files : string -> (string * string) list
val backup : string -> (string * string) list
val read : string -> string -> string
val publish_staged_repair : string -> string -> (unit -> bool) -> bool
val repair : string -> string -> string -> bool
val restore : string -> string -> string -> unit
val validate_paths : string -> string list -> unit
