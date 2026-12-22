val occupied : string -> bool
val backup_files : string -> (string * string) list
val backup : string -> (string * string) list
val read : string -> string -> string
val restore : string -> string -> string -> unit
val validate_paths : string -> string list -> unit
