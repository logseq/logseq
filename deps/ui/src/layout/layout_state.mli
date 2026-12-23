module L = Layout_model
type t = {
  layout : L.t Signal.state;
  gen : int Signal.state;
  mutable repo : string option;
  mutable last_synced_route : Model.route option;
  mutable restore_pending : bool;
  mutable persisted_structure : string option;
}
val st_ref : t option ref
val payload_uuid : L.payload -> string option
val layout_uuids : L.t -> string list
val entity_key_hit : string list -> Wire.t -> bool
val shows : t -> Model.route -> bool
val sync_pane_from_route : t -> Model.route -> unit
val route_committed : t -> Model.route -> unit
val activate_workspace_for_route : t -> Model.route -> unit
type scroll_restore_context = Fresh_route_commit | Stored_position
val restores_scroll : scroll_restore_context -> L.payload -> float -> bool
val current_hash : ?initial:bool -> t -> string option
val canonicalize_page : t -> string -> unit
val discard_current : t -> string option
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
val can_back : L.t -> bool
val can_fwd : L.t -> bool
val nav_back : t -> unit
val nav_fwd : t -> unit
val open_in_new_workspace : t -> L.payload -> unit
val new_workspace : t -> unit
val switch_workspace : t -> L.id -> unit
val close_workspace : t -> L.id -> unit
val reorder_workspace : t -> L.id -> L.id -> unit
val ensure : Model.t Signal.signal -> t
val get : unit -> t
