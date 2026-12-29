val on_appearance_change : (bool -> unit) -> unit

val install :
  request_flush:(unit -> unit) ->
  dom:Ui_services.dom ->
  timers:Ui_services.timers -> files:Ui_services.files -> unit
