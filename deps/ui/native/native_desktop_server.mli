(** Native desktop HTTP API and MCP server lifecycle. *)

type t

val create : lifecycle:(Native_api_dispatcher.lifecycle -> unit) -> Native_api_dispatcher.invoke -> t
val start : t -> Native_server_config.config -> (int, string) result
val stop : t -> unit
val restart : t -> Native_server_config.config -> (int, string) result
val update_config : t -> Native_server_config.config -> unit
val is_running : t -> bool
val port : t -> int option
val session_count : t -> int

(** Register an in-memory loopback MCP grant. Revoke on disable or server stop. *)
val register_agent : t -> live:bool Atomic.t -> requests:Native_mcp_transport.requests -> Mcp_kit.Server.t ->
  (string * (unit -> unit), string) result
