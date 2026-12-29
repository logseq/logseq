val normalize : string -> string
val of_event : Ui_services.ev -> string
val context_menu : key:string -> alt:bool -> shift:bool -> meta:bool -> ctrl:bool -> bool
val canonical_stroke : string list -> string -> string
val is_text : key:string -> meta:bool -> ctrl:bool -> alt:bool -> bool
val text_event : Ui_services.ev -> bool
val display_label : mac:bool -> string -> string
val shift_held : Ui_services.ev -> bool
