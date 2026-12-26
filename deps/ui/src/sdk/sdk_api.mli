type api_fn =
    Js.Json.t ->
    Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t Js.Promise.t
val install : unit -> unit
val api_methods : (string * api_fn) list
val build_inserts : Wire.t -> bool -> Wire.t list * Wire.t
val build_move : Wire.t -> bool -> Wire.t list * Wire.t
