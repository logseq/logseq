module L = Layout_model
type t = {
  layout : L.t Signal.state;
  gen : int Signal.state;
  mutable repo : string option;
  mutable route_follow_once : bool;
  mutable last_main_leaf : int;
  mutable restore_pending : bool;
}
val st_ref : t option ref
val flush_persist : t -> unit
val scroller_dom_id : L.t -> L.id -> string
val leaf_of_focus : t -> L.id
val go_back : t -> L.id -> unit
val go_fwd : t -> L.id -> unit
val open_split : t -> L.id -> L.direction -> L.payload -> unit
val close_leaf : t -> L.id -> unit
val open_in_strip : t -> L.payload -> unit
val close_strip_leaf : t -> L.id -> unit
val strip_has_panes : t -> bool
val focus : t -> L.id -> unit
val set_ratio : t -> L.id -> Float.t -> unit
val set_scroll : t -> L.id -> float -> unit
val open_floating :
  t -> L.payload -> x:float -> y:float -> w:float -> h:float -> unit
val close_floating : t -> L.id -> unit
val raise_floating : t -> L.id -> unit
val toggle_zoom : t -> L.id -> unit
val nav_back : t -> unit
val nav_fwd : t -> unit
val open_in_new_workspace : t -> L.payload -> unit
val apply : t -> (L.t -> L.t) -> unit
val main_leaf_id : L.t -> L.id
val target_leaf_id : L.t -> L.id
val new_workspace : t -> unit
val switch_workspace : t -> L.id -> unit
val close_workspace : t -> L.id -> unit
val reorder_workspace : t -> L.id -> L.id -> unit
val ensure : Model.t Signal.signal -> t
val get : unit -> t
val init : Model.t Signal.signal -> t
