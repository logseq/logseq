val overlay : Lui_ui.ui_context -> Lui_elements.t
val destinations : unit -> (string * string) list
val pane : key:string -> unavailable:(unit -> Lui_elements.t) -> Lui_elements.t
