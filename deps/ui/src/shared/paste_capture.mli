val active : unit -> bool
val dispatch : Ui_services.ev -> bool
val acquire : scope:Signal.scope -> (Ui_services.ev -> unit) -> unit
