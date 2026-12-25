module L = Layout_model
type pane_cache_key = int
val is_loading : L.id -> bool
val find_item : pane_cache_key -> Pane_document.t option
type leaf_source = {
  repo : string;
  blocks : Model.block list ref;
  state : Model.block list Signal.state;
  unregister : unit -> unit;
}
val blocks_signal : pane_cache_key -> Model.block list Signal.signal option
val init : Layout_state.t -> unit
type mounted = Route | Loading | Pane of L.leaf * Pane_document.t option
val document : Lui_ui.ui_context -> Layout_state.t -> L.id -> mounted option Signal.signal
val same_document : mounted option -> mounted option -> bool
