module P = Outliner_projection
module S = Editor_state
type guide = { ancestor : P.ancestor; inset : int; }
type ref_count_request = {
  request_repo : string;
  request_uuid : string;
  request_callback : int option -> unit;
}
type ref_count_request_group = {
  mutable group_requests : ref_count_request list;
}
val threading_elbow :
  library:bool ->
  threading:Plugin_protocol.bullet_threading_config Signal.signal ->
  active_chain:string list Signal.signal ->
  source:P.row Signal.signal -> Lui_elements.general Lui_elements.el
val can_preview_journal : P.row -> bool
val journal_preview :
  library:bool -> Outliner_projection.row -> float -> Lui_elements.t
val reference_rows : ?zoom_root:string -> Lui_ui.ui_context -> Tree.row_setup
val block_row :
  setup:Tree.row_setup ->
  state:Outline_viewport_state.t ->
  library:bool ->
  threading:Plugin_protocol.bullet_threading_config Signal.signal ->
  active_chain:string list Signal.signal ->
  source:P.row Signal.signal -> Lui_elements.t
val view :
  state:Outline_viewport_state.t ->
  library:bool ->
  header:(source:P.section Signal.signal -> Lui_elements.t) ->
  footer:(source:P.section Signal.signal ->
          body_spacing:float Signal.signal option ->
          spacing:float Signal.signal option -> Lui_elements.t) ->
  ?section_minimum_height:float ->
  ?single_block_min_height:int ->
  ?section_body_minimum_height:float ->
  ?padding_horizontal:int -> ?on_end:(unit -> unit) -> unit -> Lui_elements.t
val media_box : Model.block -> (int * int) option
