type tip = {
  tip_label : string;
  tip_keys : string;
  tip_binding : string option;
  tip_x : float;
  tip_y : float;
  tip_visible : bool;
  tip_hover_area : (float * float * float * float) option;
}
val state : tip option Signal.state option ref
val armed_on : Ui_services.el option ref
val timer : int ref
val hide : unit -> unit
val el : Lui_elements.t
val on_mousemove : Ui_services.ev -> unit
val install : scheduler:Signal.scheduler -> unit
