val terminal_provider : (string -> string array -> (unit, Plugin_protocol.error) result) ref
val cancel_plugin : string -> unit
val register_service : string ->
  (Json.t -> (Json.t, Plugin_protocol.error) result Ui_task.t) -> (unit -> unit)
val install : emit:(string -> Json.t -> (unit -> unit) -> unit) -> unit
