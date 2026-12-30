type response_body =
  | Empty
  | Json of string
  | Text of string
  | Sse_messages of string list
  | Open_sse_stream

type response = {
  status : int;
  headers : (string * string) list;
  body : response_body;
}

type transport = {
  handle_post : headers:(string * string) list -> body:string -> response;
  handle_get : headers:(string * string) list -> response;
  handle_delete : headers:(string * string) list -> response;
  session_count : unit -> int;
}

type scoped_tool = {
  name : string;
  title : string;
  description : string;
  input_schema : Yojson.Safe.t;
  output_schema : Yojson.Safe.t;
}

type t = {
  create_desktop_transport :
    invoke:Native_api_dispatcher.invoke -> host:string -> port:int -> transport;
  create_scoped_transport :
    version:int ->
    tools:scoped_tool list ->
    call:(cancelled:(unit -> bool) -> string -> Yojson.Safe.t -> Yojson.Safe.t) ->
    host:string ->
    port:int ->
    transport;
}

let registered : t option ref = ref None

let loader : unit Lazy.t ref =
  ref (lazy (failwith "Native MCP plugin loader is unavailable"))

let set_loader load = loader := lazy (load ())

let register backend =
  if Option.is_some !registered then
    failwith "Native MCP plugin already registered";
  registered := Some backend

let load () =
  match !registered with
  | Some backend -> backend
  | None -> (
      Lazy.force !loader;
      match !registered with
      | Some backend -> backend
      | None -> failwith "Native MCP plugin was not registered")

let create_desktop_transport ~invoke ~host ~port =
  (load ()).create_desktop_transport ~invoke ~host ~port

let create_scoped_transport ~version ~tools ~call ~host ~port =
  (load ()).create_scoped_transport ~version ~tools ~call ~host ~port
