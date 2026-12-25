val t : string -> string
type item = {
  key : string;
  kind : string;
  uuid : string option;
  title : string;
  icon : Node_icon.t option;
  breadcrumb : string list;
  breadcrumb_watch : Wire.t list * bool;
  blocks : Model.block list;
  linked_refs : Model.block list;
  page_ref : string option;
  page : Model.page option;
  props_collapsed : bool;
  collapsed : bool;
}
val item_scope : item -> string
type item_source = {
  repo : string;
  blocks : Model.block list ref;
  refresh : Ui_effect.request;
  unregister : unit -> unit;
}
type favorite_drop = {
  drop_source : string;
  drop_target : string;
  drop_placement : Drag_drop.placement;
  drop_at_end : bool;
}
type t = {
  favorites : Model.page list Signal.state;
  home_page : Model.page option Signal.state;
  favorite_drop : favorite_drop option Signal.state;
  recents : Model.page list Signal.state;
  nav_checked : string list Signal.state;
  nav_tag_uuids : (string * string) list Signal.state;
  items : item list Signal.state;
  block_sources : (string, item_source) Hashtbl.t;
  open_menu : string Signal.state;
  groups_collapsed : string list Signal.state;
  left_width : float Signal.state;
  right_fraction : float Signal.state;
  viewport_w : float Signal.state;
  restored_repo : string option ref;
  restoring : bool ref;
  history_repo : string option ref;
  history_state : (string * Wire.t) list option ref;
}
val st_ref : t option ref
val right_sidebar_storage_key : string -> string
val saved_right_sidebar : string -> Wire.t
val saved_sidebar_items : Wire.t -> Wire.t list
val right_sidebar_snapshot :
  ?save_item_order:bool ->
  previous:Wire.t -> repo:string -> open_:bool -> item list -> Wire.t
val persist_right_sidebar : ?save_item_order:bool -> t -> unit
val bind_editor_sources : t -> Lui_ui.ui_context -> unit
val set_items : ?save_item_order:bool -> t -> item list -> unit
val model_signal : Model.t Signal.signal option ref
val loaded_repo : string option ref
val last_page_key : string option ref
val load_favorites : string -> t -> unit
val load_recents : string -> t -> unit
val on_sync : t -> Wire.t list -> unit
val on_model : t -> Model.t -> unit
val lp_ctx : (string * bool * float * float * float) option ref
val toggle_menu : t -> string -> unit
val click_target : string -> Ui_services.ev -> Ui_services.el option
val left_width_min : int
val left_width_max : int
val right_fraction_max : float
val on_left_split_resize : t -> float -> unit
val on_right_split_resize : ?viewport:float -> t -> float -> unit
val left_docked : bool -> float -> bool
val effective_right_fraction :
  left_open:bool -> left_width:float -> viewport:float -> Float.t -> Float.t
val small_overlay_width : float -> float
val left_inner_width : float -> float -> int
val recent_ids_of_storage : string -> int list
val push_recent : string -> int -> unit
val pages_of_wire : Wire.t -> Model.page list
val configured_home : Model.t -> string option
val home_route_active : Model.t -> Model.page option -> bool
val load_nav_tag_uuids : string -> t -> unit
val page_ref_target : Ui_services.ev -> Ui_services.el option
val page_ref_destination : Ui_services.el -> string option
val navigate_to_page :
  ?open_known:(string -> Wire.t option -> unit) -> string -> unit
val open_dialog : string -> unit
val open_cards : unit -> unit
val toggle_cards : unit -> unit
val ensure_right_open : unit -> unit
val item_of_page : Model.page -> item
val page_item_of_ref : string -> string -> item option Js.Promise.t
val pull_entity : string -> string -> Wire.t Js.Promise.t
val is_page_entity : Wire.t -> bool
val block_of_pair : Wire.t -> Wire.t
val breadcrumb_titles : Wire.t -> string list
val block_item_of_uuid : string -> string -> item option Js.Promise.t
val contents_item : string -> item option Js.Promise.t
val static_item : string -> string -> string -> item option
val has_item : t -> string -> bool
val push_item : t -> item -> unit
val add_search_item : t -> string -> unit
val update_search_query : t -> string -> string -> unit
val remove_item : t -> string -> unit
val toggle_props : t -> string -> unit
val move_item : t -> string -> int -> unit
val toggle_collapsed : t -> string -> unit
val set_collapsed : t -> string -> bool -> unit
val collapse_others : t -> string -> bool -> unit
val collapse_all : t -> bool -> unit
val remove_rest : t -> string -> unit
val clear_items : t -> unit
val open_ref : t -> string -> unit
val tab_modifier : ctrl:bool -> meta:bool -> bool
val open_ref_in_tab : string -> unit
val open_uuid : ?edit:bool -> t -> String.t -> unit
val open_block_references : t -> string -> unit
val open_today_journal : t -> unit
val open_sticky_item : t -> string -> unit
val open_shortcuts : unit -> unit
val ensure_contents : t -> unit
val refresh_item : string -> item -> item Js.Promise.t
val refresh_items : ?matches:(item -> bool) -> string -> t -> unit
val favorite_order : source:'a -> target:'a -> 'a list -> 'a list
val favorite_order_end : source:'a -> 'a list -> 'a list
val favorite_destination :
  t ->
  source:string ->
  allow_end:bool -> x:float -> y:float -> favorite_drop option
val finish_favorite_drag : t -> repo:string -> favorite_drop option -> unit
val toggle_favorite_uuid : t -> string -> unit
val toggle_favorite : t -> unit
val unfavorite : t -> string -> unit
val same_panel_content : item -> item -> bool
val item_hits : Wire.t list -> item -> bool
val page_key : Model.page -> string
val publish_navigation_page : t -> Model.page -> unit
val bind_history : t -> unit
val close_menu : t -> unit
type item_menu_anchor =
    Item_trigger
  | Item_rect of (float * float * float * float)
val im_anchor : item_menu_anchor ref
val toggle_item_menu : t -> string -> unit
val register_kb_action : string -> (bool -> unit) -> unit
val ensure : Model.t Signal.signal -> t
val current : unit -> t option
val group_collapsed_sig : t -> string -> bool Signal.signal
val toggle_group_collapsed : t -> string -> unit
val toggle_nav : t -> string -> bool -> unit
val open_as_page : t -> item -> unit
val fetch_blocks : Model.page -> Model.page Js.Promise.t
