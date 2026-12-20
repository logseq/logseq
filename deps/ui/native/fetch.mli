module HeadersInit :
  sig
    type t = (string * string) array
    val makeWithArray : (string * string) array -> t
  end
module BodyInit : sig type t = string val make : string -> t end
type http_method = Get | Post | Put | Delete
type requestMethod = http_method
type bodyInit = BodyInit.t
type request_redirect = Follow | Error
module RequestInit :
  sig
    type t = {
      http_method : http_method;
      headers : HeadersInit.t;
      body : BodyInit.t option;
      redirect : request_redirect;
    }
    val make :
      ?method_:http_method ->
      ?headers:HeadersInit.t ->
      ?body:BodyInit.t -> ?redirect:request_redirect -> unit -> t
  end
module Response :
  sig
    type t = { status : int; body : string; }
    val status : t -> int
    val ok : t -> bool
    val text : t -> string Js.Promise.t
    val json : t -> Js.Json.t Js.Promise.t
  end
type response = Response.t
val fetchWithInit : string -> RequestInit.t -> Response.t Js.Promise.t
val fetch : string -> Response.t Js.Promise.t
