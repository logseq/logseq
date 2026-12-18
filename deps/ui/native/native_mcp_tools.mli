(** MCP tool registrations backed by the native desktop API dispatcher. *)

val create_server : Native_api_dispatcher.invoke -> Mcp_kit.Server.t
val tool_names : unit -> string list
