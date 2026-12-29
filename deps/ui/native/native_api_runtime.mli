(** Main-thread execution bridge for SDK methods called by the native
    desktop API server. *)

val invoke_on_main :
  ?timeout_seconds:float ->
  string ->
  Js.Json.t array ->
  (Js.Json.t, string) result
(** Invoke an SDK method on the app main thread and synchronously return
    its settled JSON value to the calling transport thread. *)

val call_on_main :
  timeout_seconds:float -> (unit -> Js.Json.t Js.Promise.t) -> (Js.Json.t, string) result
