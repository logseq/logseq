type worker
type proxy
external new_worker : string -> worker = "Worker" [@@mel.new]
external new_module_worker :
  string -> string Js.Dict.t -> worker = "Worker" [@@mel.new]
val module_worker_opts : unit -> string Js.Dict.t
external worker_post_message : worker -> string -> unit = "postMessage"
  [@@mel.send]
external set_onmessage :
  worker -> (Js.Json.t -> unit) -> unit = "onmessage" [@@mel.set]
external set_onerror : worker -> (Js.Json.t -> unit) -> unit = "onerror"
  [@@mel.set]
external set_onmessageerror :
  worker -> (Js.Json.t -> unit) -> unit = "onmessageerror" [@@mel.set]
external worker_terminate : worker -> unit = "terminate" [@@mel.send]
external wrap : worker -> proxy = "wrap" [@@mel.module "comlink"]
external remote_invoke :
  proxy -> string -> string -> string Js.Promise.t = "remoteInvoke"
  [@@mel.send]
external remote_invoke_binary :
  proxy -> string -> string Js.Undefined.t -> Js.Typed_array.Uint8Array.t
    Js.Undefined.t -> Js.Typed_array.Uint8Array.t Js.Nullable.t Js.Promise.t
  = "remoteInvokeBinary" [@@mel.send]
external export_zip_snapshot :
  proxy -> string -> (Js.Typed_array.Uint8Array.t * string) Js.Promise.t
  = "exportZipSnapshot" [@@mel.send]

external transfer : 'a -> 'b array -> 'a = "transfer"
  [@@mel.module "comlink"]

external expose : 'a -> worker -> unit = "expose"
  [@@mel.module "comlink"]
type portal
external new_portal : worker -> portal = "MagicPortal" [@@mel.new]
external portal_get : portal -> string -> 'a Js.Promise.t = "get" [@@mel.send]
external json_data : Js.Json.t -> Js.Json.t = "data" [@@mel.get]
