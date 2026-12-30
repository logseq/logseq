(** Native desktop HTTP API and MCP server lifecycle. *)

type endpoint = {
  path : string;
  handle : port:int -> Logseq_native_http.Http_server.req -> Logseq_native_http.Http_server.res -> unit;
  announce : int -> unit;
}

type loopback = unit -> (endpoint option, string) result

type t

val create : ?loopback:loopback -> lifecycle:(Native_api_dispatcher.lifecycle -> unit) -> Native_api_dispatcher.invoke -> t
val start : t -> Native_server_config.config -> (int, string) result
val stop : t -> unit
val restart : t -> Native_server_config.config -> (int, string) result
val update_config : t -> Native_server_config.config -> unit
val is_running : t -> bool
val port : t -> int option
val session_count : t -> int

(** Register an in-memory loopback MCP grant. Revoke on disable or server stop. *)
val register_agent : t -> live:bool Atomic.t -> create_transport:(host:string -> port:int -> Native_mcp_backend.transport) ->
  (string * (unit -> unit), string) result
