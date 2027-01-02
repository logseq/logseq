type dispatch = slot:int -> args:Json.t -> unit
val asset_url_hook : (string -> string) ref
type wheel_handler =
    momentum:bool ->
    x:float ->
    y:float ->
    delta_x:float ->
    delta_y:float -> ctrl:bool -> shift:bool -> alt:bool -> meta:bool -> unit
val dispatch_wheel :
  ?momentum:bool ->
  string ->
  x:float ->
  y:float ->
  delta_x:float ->
  delta_y:float -> ctrl:bool -> shift:bool -> alt:bool -> meta:bool -> bool
val fingerprint_string : Plugin_ui.node -> string
type path_segment = Child_index of int | Canvas_key of string | Node_key of string
type path = path_segment list
val at_path : Plugin_ui.node -> path -> Plugin_ui.node option
val lui_command : Plugin_ui.path_command -> Lui_elements.paint_path_command
val scale_node : float -> Plugin_ui.node -> Plugin_ui.node
val layout_color : Json.t -> string -> string -> string
val int_layout : Json.t -> string -> int -> int
type drag_gesture = {
  gesture_key : string;
  gesture_group : string;
  gesture_start_x : float;
  gesture_start_y : float;
  mutable gesture_x : float;
  mutable gesture_y : float;
  gesture_tolerance : int;
  mutable gesture_active : bool;
  mutable gesture_target : string option;
  mutable gesture_timer : int option;
}
type drag_runtime = { mutable drag_gesture_state : drag_gesture option; }
val sidebar_fingerprint : Plugin_ui.node -> string
val render_signaled :
  ?navigation_deadline:float ref ->
  ?sidebar:bool ->
  (slot:Plugin_ui.callback_ref -> args:Json.t -> unit) ->
  Plugin_ui.node Signal.signal ->
  path_segment list -> Plugin_ui.node -> Lui_elements.t
val render : dispatch -> Plugin_ui.node -> Lui_elements.t
val keep_newer_input_echo : 'a -> 'a list -> 'a list option
