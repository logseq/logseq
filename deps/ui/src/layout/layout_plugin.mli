module L = Layout_model

type context = {
  model : Model.t Signal.signal;
  state : Layout_state.t;
}

(* A tool can supply controls in place of the default title and navigation.
   The layout owns the surrounding drag, minimize and close controls. *)
type frame = Lui_elements.t option -> Lui_elements.t -> Lui_elements.t

type canvas_content = {
  route_content : Lui_elements.t;
  pane_content : frame:frame -> L.id -> Lui_elements.t;
}

type provider = {
  render_canvas : context -> canvas_content -> Lui_elements.t;
  render_tab_strip : context -> Lui_elements.t;
  render_split_controls : context -> Lui_elements.t;
  header_background : context -> string Signal.signal;
}

val install_default : provider -> unit
val register_provider : provider -> unit
val reset_provider : unit -> unit
val current_provider : unit -> provider
val render_canvas : context -> canvas_content -> Lui_elements.t
val render_tab_strip : context -> Lui_elements.t
val render_split_controls : context -> Lui_elements.t
val header_background : context -> string Signal.signal
