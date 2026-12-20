type change = Ignore | Close | Set of string list * bool
val canonical : string -> string
val key : Ui_services.ev -> string option
val usable_while_typing : string -> bool
val update :
  strokes:string list -> committed:bool -> Ui_services.ev -> change
val keycaps : string -> string list
