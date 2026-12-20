type worker
type proxy
external new_worker : string -> worker = "Worker"
external new_module_worker : string -> string Js.Dict.t -> worker = "Worker"
val module_worker_opts : unit -> string Js.Dict.t
external worker_post_message : worker -> string -> unit = "postMessage"
external set_onmessage : worker -> (Js.Json.t -> unit) -> unit = "onmessage"
external set_onerror : worker -> (Js.Json.t -> unit) -> unit = "onerror"
external set_onmessageerror : worker -> (Js.Json.t -> unit) -> unit
  = "onmessageerror"
external worker_terminate : worker -> unit = "terminate"
external wrap : worker -> proxy = "wrap"
external remote_invoke : proxy -> string -> string -> string Js.Promise.t
  = "remoteInvoke"
external remote_invoke_binary :
  proxy ->
  string ->
  string Js.Undefined.t ->
  Js.Typed_array.Uint8Array.t Js.Undefined.t ->
  Js.Typed_array.Uint8Array.t Js.Nullable.t Js.Promise.t
  = "remoteInvokeBinary"
external expose : 'a -> worker -> unit = "expose"
type portal
external new_portal : worker -> portal = "MagicPortal"
external portal_get : portal -> string -> 'a Js.Promise.t = "get"
external json_data : Js.Json.t -> Js.Json.t = "data"
