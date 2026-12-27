(** Stateful Streamable HTTP transport for the native MCP server. *)

type t
type requests
val requests : unit -> requests
val cancellation : requests -> unit -> bool
val scoped : requests:requests -> server:Mcp_kit.Server.t -> host:string -> port:int -> t

type response_body =
  | Empty
  | Json of string
  | Text of string
  | Sse_messages of string list
  | Open_sse_stream

type response =
  { status : int
  ; headers : (string * string) list
  ; body : response_body
  }

val create : server:Mcp_kit.Server.t -> host:string -> port:int -> t
val handle_post : t -> headers:(string * string) list -> body:string -> response
val handle_get : t -> headers:(string * string) list -> response
val handle_delete : t -> headers:(string * string) list -> response
val session_count : t -> int
