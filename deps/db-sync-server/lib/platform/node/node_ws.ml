type server
type socket
type upgrade_request
type net_socket
type head

type websocket_server_options

external websocket_server_options : noServer:bool -> websocket_server_options = "" [@@mel.obj]
external new_server : websocket_server_options -> server = "WebSocketServer" [@@mel.module "ws"] [@@mel.new]
external handle_upgrade : server -> upgrade_request -> net_socket -> head -> ((socket -> unit)[@u]) -> unit = "handleUpgrade" [@@mel.send]
external on_connection : server -> (_[@mel.as "connection"]) -> ((socket -> upgrade_request -> unit)[@u]) -> unit = "on" [@@mel.send]
external on_message : socket -> (_[@mel.as "message"]) -> ((Node_buffer.t -> unit)[@u]) -> unit = "on" [@@mel.send]
external on_close : socket -> (_[@mel.as "close"]) -> ((unit -> unit)[@u]) -> unit = "on" [@@mel.send]
external send : socket -> string -> unit = "send" [@@mel.send]
external close : socket -> unit = "close" [@@mel.send]

external upgrade_request_url : upgrade_request -> string = "url" [@@mel.get]
external upgrade_request_headers : upgrade_request -> string Js.Dict.t = "headers" [@@mel.get]
external net_socket_write : net_socket -> string -> unit = "write" [@@mel.send]
external net_socket_destroy : net_socket -> unit = "destroy" [@@mel.send]
external emit_connection : server -> (_[@mel.as "connection"]) -> socket -> upgrade_request -> bool = "emit" [@@mel.send]
