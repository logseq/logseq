(** Native desktop API server configuration persisted as EDN. *)

type token =
  { server_token_name : string
  ; server_token_value : string
  }

type config =
  { host : string
  ; port : int
  ; tokens : token list
  ; autostart : bool
  ; mcp_enabled : bool
  }

val default : config
val path : unit -> string
val load : ?path:string -> unit -> config
val save : ?path:string -> config -> unit
val validate_auth_token : tokens:token list -> string option -> bool
