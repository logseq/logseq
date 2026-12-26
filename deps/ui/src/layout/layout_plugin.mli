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
