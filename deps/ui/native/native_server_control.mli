(** Native desktop API/MCP server lifecycle control and observable settings state. *)

type control

val empty_patch : Ui_services.server_config_patch
val init : lifecycle:(Native_api_dispatcher.lifecycle -> unit) -> Native_api_dispatcher.invoke -> control
val autostart : control -> unit
val receive_switches : control -> http:bool -> mcp:bool -> status:string -> unit
val shutdown : unit -> unit

(** Test/control surface; the public UI consumes the Ui_services hook. *)
val start : control -> (unit, string) result
val stop : control -> (unit, string) result
val restart : control -> (unit, string) result
val set_config : control -> Ui_services.server_config_patch -> (unit, string) result
val get_state : control -> Ui_services.server_state
