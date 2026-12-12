type server
type incoming_message
type server_response

external create_server : ((incoming_message -> server_response -> unit)[@u]) -> server
  = "createServer"
[@@mel.module "http"]

external listen : server -> int -> string -> ((unit -> unit)[@u]) -> unit = "listen"
[@@mel.send]

external method_ : incoming_message -> string = "method" [@@mel.get]
external url : incoming_message -> string = "url" [@@mel.get]
external headers : incoming_message -> string Js.Dict.t = "headers" [@@mel.get]

external on_data :
  incoming_message -> (_[@mel.as "data"]) -> ((Node_buffer.t -> unit)[@u]) -> unit = "on"
[@@mel.send]

external on_end : incoming_message -> (_[@mel.as "end"]) -> ((unit -> unit)[@u]) -> unit
  = "on"
[@@mel.send]

external write_head : server_response -> int -> string Js.Dict.t -> unit = "writeHead"
[@@mel.send]

external end_string : server_response -> string -> unit = "end" [@@mel.send]
external end_buffer : server_response -> Node_buffer.t -> unit = "end" [@@mel.send]

type body =
  | Text of string
  | Binary of Node_buffer.t

type request =
  { http_method : string
  ; target : string
  ; headers : string Js.Dict.t
  ; body : Node_buffer.t
  }

type response =
  { status : int
  ; response_body : body
  ; content_type : string
  ; extra_headers : (string * string) list
  }

let read_body message callback =
  let chunks = ref [] in
  on_data message (fun[@u] chunk -> chunks := chunk :: !chunks);
  on_end message (fun[@u] () -> callback (Node_buffer.concat_list (List.rev !chunks)))

let respond response { status; response_body; content_type; extra_headers } =
  let headers = Js.Dict.empty () in
  Js.Dict.set headers "content-type" content_type;
  List.iter (fun (name, value) -> Js.Dict.set headers name value) extra_headers;
  write_head response status headers;
  match response_body with
  | Text value -> end_string response value
  | Binary value -> end_buffer response value

external on_upgrade :
  server -> (_[@mel.as "upgrade"]) -> ((Node_ws.upgrade_request -> Node_ws.net_socket -> Node_ws.head -> unit)[@u]) -> unit = "on"
[@@mel.send]

let serve ~host ~port handler =
  let server =
    create_server (fun[@u] message response ->
        read_body message (fun body ->
            let request =
              { http_method = method_ message
              ; target = url message
              ; headers = headers message
              ; body
              }
            in
            respond response (handler request)))
  in
  listen server port host (fun[@u] () -> ());
  server
