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

type patch =
  { patch_host : string option
  ; patch_port : int option
  ; patch_tokens : token list option
  ; patch_autostart : bool option
  ; patch_mcp_enabled : bool option
  }

val empty_patch : patch
val save_patch : ?path:string -> patch -> config
val validate_auth_token : tokens:token list -> string option -> bool

val bearer_token : string option -> string option
val random_hex : int -> string
