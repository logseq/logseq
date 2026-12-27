val t : string -> string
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
  open_menu : string Signal.state;
  groups_collapsed : string list Signal.state;
  left_width : float Signal.state;
  viewport_w : float Signal.state;
}
val st_ref : t option ref
val model_signal : Model.t Signal.signal option ref
val loaded_repo : string option ref
val last_page_key : string option ref
val load_favorites : string -> t -> unit
val load_recents : string -> t -> unit
val on_sync : t -> Wire.t list -> unit
val on_model : t -> Model.t -> unit
val lp_ctx : (string * float * float * float) option ref
val toggle_menu : t -> string -> unit
val click_target : string -> Ui_services.ev -> Ui_services.el option
val left_width_min : int
val left_width_max : int
val on_left_split_resize : t -> float -> unit
val left_docked : bool -> float -> bool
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
val tab_modifier : ctrl:bool -> meta:bool -> bool
val open_ref_in_tab : string -> unit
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
val page_key : Model.page -> string
val publish_navigation_page : t -> Model.page -> unit
val close_menu : t -> unit
val register_kb_action : string -> (unit -> unit) -> unit
val ensure : Model.t Signal.signal -> t
val current : unit -> t option
val group_collapsed_sig : t -> string -> bool Signal.signal
val toggle_group_collapsed : t -> string -> unit
val toggle_nav : t -> string -> bool -> unit
val page_set_hits : Wire.t list -> bool
