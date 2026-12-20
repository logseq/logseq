type owner = {
  active_when : Ui_services.ev -> bool;
  handler : Ui_services.ev -> unit;
}
val active : unit -> bool
val dispatch : Ui_services.ev -> unit
val acquire :
  ?active_when:(Ui_services.ev -> bool) ->
  scope:Signal.scope -> (Ui_services.ev -> unit) -> unit
val install : unit -> unit
