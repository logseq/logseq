type api_fn =
    Js.Json.t ->
    Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t Js.Promise.t
val install : unit -> unit
val api_methods : (string * api_fn) list
