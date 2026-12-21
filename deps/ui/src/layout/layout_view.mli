module L = Layout_model
type pane_source = {
  repo : string;
  blocks : Model.block list ref;
  unregister : unit -> unit;
}
val ensure_source : scope:string -> repo:string -> Model.block list -> unit
type ws_drag_state = {
  mutable wd_origin : (float * float) option;
  mutable wd_dragged : bool;
  mutable wd_ws : int;
  mutable wd_slots : (float * float * float * float) array option;
  mutable wd_measuring : bool;
  mutable wd_latest_x : float;
  mutable wd_last_before : int;
}
val main_tab_strip : Model.t Signal.signal -> Lui_elements.t
val render : Layout_state.t -> main_content:Lui_elements.t -> Lui_elements.t
val render_strip : Layout_state.t -> Lui_elements.t
val render_floating : Layout_state.t -> Lui_elements.t
val truncate_title : string -> string
val plugin_pane_renderer :
  (string -> string -> string option -> Lui_elements.t) ref
val display_title : (string -> string option) -> string -> string
