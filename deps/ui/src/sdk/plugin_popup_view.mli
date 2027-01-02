val overlay : Lui_ui.ui_context -> Lui_elements.t
val context_menu_overlay : Lui_ui.ui_context -> Lui_elements.t
val destinations : unit -> (string * string) list
val sidebar : key:string -> Lui_elements.t
val pane : leaf:int -> key:string -> unavailable:(unit -> Lui_elements.t) -> Lui_elements.t
val widgets : Plugin_protocol.surface_kind -> Lui_elements.t
