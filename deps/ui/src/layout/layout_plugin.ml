(* Typed workspace layout renderer.

   Layout_state remains the single owner of the workspace tree, navigation
   history and persistence. A provider receives that live state handle and
   only decides how the canvas, workspace strip and split controls render. *)

module L = Layout_model

type context = {
  model : Model.t Signal.signal;
  state : Layout_state.t;
}

(* A tool can supply controls in place of the default title and navigation.
   The layout owns the surrounding drag, minimize and close controls. *)
type frame = Lui_elements.t option -> Lui_elements.t -> Lui_elements.t

type canvas_content = {
  (* The route-owned application content supplied by the shell. *)
  route_content : Lui_elements.t;
  (* Host-owned content for one stable pane id. It resolves route panes and
     registered tool panes without copying layout state into the provider. *)
  pane_content : frame:frame -> L.id -> Lui_elements.t;
}

type provider = {
  render_canvas : context -> canvas_content -> Lui_elements.t;
  render_tab_strip : context -> Lui_elements.t;
  render_split_controls : context -> Lui_elements.t;
  header_background : context -> string Signal.signal;
}
