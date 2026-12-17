(** Native desktop API server configuration persisted as EDN. *)

type config =
  { host : string
  ; port : int
  ; tokens : string list
  ; autostart : bool
  ; mcp_enabled : bool
  }

val default : config
val path : unit -> string
val load : ?path:string -> unit -> config
val save : ?path:string -> config -> unit
val validate_auth_token : tokens:string list -> string option -> bool
