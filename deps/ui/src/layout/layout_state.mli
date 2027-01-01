module L = Layout_model
type preview = { carried : L.id option; index : int; }
type t = {
  layout : L.t Signal.state;
  preview : preview option Signal.state;
  canvas_width : int Signal.state;
  canvas_height : int Signal.state;
  gen : int Signal.state;
  mutable repo : string option;
  mutable last_synced_route : Model.route option;
  mutable enabled : bool;
  mutable restore_pending : bool;
  mutable persisted_layout : L.t;
}
val st_ref : t option ref
val workspace_token : unit -> string
val workspace_key : int -> string
val editing_scope : int -> string
val owns_editor : Model.route -> bool
val owns_selection : Model.route -> bool
val pane_of_scope : string -> int option
val single_pane : L.t -> bool
val focused_split : Model.route -> L.leaf option
val route_target : L.t -> L.id option
val payload_uuid : L.payload -> string option
val layout_uuids : L.t -> string list
val entity_key_hit : string list -> Wire.t -> bool
val shows : t -> Model.route -> bool
val ensure_route_target : t -> Model.route -> unit
val sync_pane_from_route : t -> Model.route -> unit
type scroll_restore_context = Fresh_route_commit | Stored_position
val route_committed : ?context:scroll_restore_context -> t -> Model.route -> unit
val restores_scroll : scroll_restore_context -> L.payload -> float -> bool
val current_hash : ?initial:bool -> t -> string option
val canonicalize_page : t -> string -> unit
val discard_current : t -> string option
val flush_persist : t -> unit
val pane_loaded : t -> L.id -> unit
val scroller_dom_id : L.t -> L.id -> string
val leaf_of_focus : t -> L.id
val capture_scrolls : t -> unit
val go_back : t -> L.id -> unit
val go_fwd : t -> L.id -> unit
val main_leaf_id : L.t -> L.id
val prepare : (L.t -> (unit -> unit) -> unit) ref
val can_split : L.workspace -> bool
val is_split : L.workspace -> bool
val splittable : L.leaf -> bool
val split_trigger : string
val pick_split : t -> unit
val workspace_height : t -> L.t -> int
val can_split_down : t -> L.id -> bool
val split_down : t -> L.id -> unit
val finish_split : t -> L.id -> L.payload option -> unit
val edit_when_shown : string option ref
val open_beside : ?edit:bool -> string -> unit
val open_split : t -> L.payload -> unit
val joinable : L.t -> L.id -> bool
val join_workspace : ?move:Pane_driver.move -> ?index:int -> t -> L.id -> unit
val separate_workspace : t -> L.id -> unit
val extract_leaf : ?before:L.id -> t -> L.id -> unit
val can_minimize : L.t -> L.id -> bool
val minimize_leaf : t -> L.id -> unit
val restore_leaf : t -> L.id -> unit
val equalize : t -> unit
val shift_leaf : t -> L.id -> int -> unit
val commit : ?focus:string -> t -> (L.t -> L.t) -> unit
val close_leaf : t -> L.id -> unit
val set_widths : t -> float list -> unit
val set_ratio : t -> L.id -> float -> unit
val incoming : L.id
val columns : L.t -> preview option -> ((L.id * float) list * float) list
val show_preview : t -> preview option -> unit
val reveal_pane : L.id -> unit
val focus : t -> L.id -> unit
val focus_pane_offset : t -> int -> switch:(source:int -> target:int -> navigating:bool -> bool) -> unit
val set_scroll : t -> L.id -> float -> unit
val open_floating :
  t -> L.payload -> x:float -> y:float -> w:float -> h:float -> unit
val close_floating : t -> L.id -> unit
val raise_floating : t -> L.id -> unit
val can_back : L.t -> bool
val can_fwd : L.t -> bool
val nav_back : t -> unit
val nav_fwd : t -> unit
val open_in_new_workspace : t -> L.payload -> unit
val open_handbook : string option -> bool
val visit_handbook : t -> L.id -> query:string -> string -> unit
val new_workspace : t -> unit
val switch_workspace : t -> L.id -> unit
val close_workspace : t -> L.id -> unit
val reorder_workspace : t -> L.id -> L.id -> unit
val ensure : Model.t Signal.signal -> t
val get : unit -> t
val persist_when_hidden : scope:Signal.scope -> t -> unit
