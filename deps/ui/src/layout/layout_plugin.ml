(* Typed workspace-layout provider registry.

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

let default_provider : provider option ref = ref None
let replacement_provider : provider option ref = ref None

let install_default provider = default_provider := Some provider
let register_provider provider = replacement_provider := Some provider
let reset_provider () = replacement_provider := None

let current_provider () =
  match !replacement_provider, !default_provider with
  | Some provider, _ -> provider
  | None, Some provider -> provider
  | None, None -> invalid_arg "workspace layout provider used before installation"

let render_canvas context canvas = (current_provider ()).render_canvas context canvas
let render_tab_strip context = (current_provider ()).render_tab_strip context
let render_split_controls context = (current_provider ()).render_split_controls context
let header_background context = (current_provider ()).header_background context
