val later : ms:int -> (unit -> unit) -> unit
val open_url : string -> unit
val prefers_dark : unit -> bool
val json_props : (string * Js.Json.t) list -> Js.Json.t
val make_blob : Js.Json.t array -> Js.Json.t -> Webapi.Blob.t
val u8_of_buffer : Js.Typed_array.ArrayBuffer.t -> string
val file_text : Js.Json.t -> string Js.Promise.t
val binary_to_u8 : string -> Js.Typed_array.Uint8Array.t
val download_text : filename:string -> mime:string -> string -> unit
val download_binary : filename:string -> mime:string -> string -> unit
val open_file_picker :
  ?accept:string ->
  ?multiple:bool -> ?directory:bool -> (Js.Json.t array -> unit) -> unit
val confirm : string -> bool
val file_name : Js.Json.t -> string
val file_size : Js.Json.t -> float
val file_buffer : Js.Json.t -> Js.Typed_array.Uint8Array.t Js.Promise.t
val pick_req : int ref
val pick_pending : (int, bool * (Js.Json.t array -> unit)) Hashtbl.t
