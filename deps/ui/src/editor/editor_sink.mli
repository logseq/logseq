val identifier : string
val key_passthrough : (string -> string -> bool) ref
val key_prevent_default : (Edit_model.key_event -> bool) ref
type impl = {
  conduit : string -> Edit_input.conduit option;
  focus_input : string -> unit;
  is_focused : string -> bool;
  can_focus : string -> bool;
  caret_geometry : string -> int -> (float * float * float) option;
  container_rect : string -> (float * float * float * float) option;
  invalidate : string -> unit;
  select_range : string -> int -> int -> unit;
}
val current : impl ref
val register : impl -> unit
val conduit : string -> Edit_input.conduit option
val focus_input : string -> unit
val is_focused : string -> bool
val can_focus : string -> bool
type popup_anchor = { left : float; top : float; line_top : float; }
val position_popup :
  string ->
  offset:int ->
  current_session:(unit -> bool) ->
  place:(popup_anchor -> unit) -> cancel:(unit -> unit) -> unit
val container_rect : string -> (float * float * float * float) option
val invalidate : string -> unit
val select_range : string -> int -> int -> unit
val no_impl : impl
