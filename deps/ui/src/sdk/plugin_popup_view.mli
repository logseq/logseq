type sized_popup_geometry = {
  popup_x : float;
  popup_y : float;
  popup_width : int option;
  popup_height : int option;
}

val sized_popup_geometry :
  viewport_width:float ->
  viewport_height:float ->
  top_inset:float ->
  width_fraction:float option ->
  height_fraction:float option ->
  sized_popup_geometry

val overlay : ?top_inset:float Signal.signal -> Lui_ui.ui_context -> Lui_elements.t
val context_menu_overlay : Lui_ui.ui_context -> Lui_elements.t
val destinations : unit -> (string * string) list
val sidebar : key:string -> Lui_elements.t
val pane : leaf:int -> key:string -> unavailable:(unit -> Lui_elements.t) -> Lui_elements.t
val widgets : Plugin_protocol.surface_kind -> Lui_elements.t
