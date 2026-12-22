val toolbar_button :
  key:string -> ?accessibility_identifier:string -> icon:string -> label:string ->
  on_press:(unit -> unit) -> Lui_elements.t list -> Lui_elements.t

val button :
  string ->
  Model.rtc option Signal.signal ->
  [< `general | `tree_item ] Lui_elements.el
