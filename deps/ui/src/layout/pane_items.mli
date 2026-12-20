module L = Layout_model
type pane_cache_key = int
val find_item : pane_cache_key -> Sidebar_state.item option
val pane_scope : int -> string
type leaf_source = {
  repo : string;
  blocks : Model.block list ref;
  state : Model.block list Signal.state;
  unregister : unit -> unit;
}
val blocks_signal : pane_cache_key -> Model.block list Signal.signal option
val init : Layout_state.t -> unit
