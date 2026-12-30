module D = Properties_data
module W = Wire
type overlay = { el : Ui_services.el; on_escape : unit -> unit; }
val overlay_generation : int ref
val same_el : Ui_services.el -> Ui_services.el -> bool
val install_outside_close : unit -> unit
val overlay_contains : Ui_services.el -> bool
val toast_error : string -> unit
type view_overlay = {
  vo_key : string;
  vo_view : Lui_elements.t;
  vo_on_escape : unit -> unit;
  vo_transient : bool;
}
val view_overlays_state : view_overlay list Signal.state option ref
val view_overlays : Lui_ui.ui_context -> view_overlay list Signal.signal
val push_view_overlay :
  ?transient:bool ->
  Lui_ui.ui_context ->
  key:string -> view:Lui_elements.t -> on_escape:(unit -> unit) -> unit
val close_all_view_overlays : unit -> unit
val close_transient_view_overlays : unit -> unit
val view_overlay_open_key : string -> bool
val view_overlay_open : unit -> bool
val push_view_overlay_ctxfree :
  transient:bool ->
  key:string -> view:Lui_elements.t -> on_escape:(unit -> unit) -> bool
val remove_view_overlay : string -> unit
val close_overlays : unit -> unit
val overlay_open : unit -> bool
module String_set :
  sig
    type elt = String.t
    type t = Set.Make(String).t
    val empty : t
    val add : elt -> t -> t
    val singleton : elt -> t
    val remove : elt -> t -> t
    val union : t -> t -> t
    val inter : t -> t -> t
    val disjoint : t -> t -> bool
    val diff : t -> t -> t
    val cardinal : t -> int
    val elements : t -> elt list
    val min_elt : t -> elt
    val min_elt_opt : t -> elt option
    val max_elt : t -> elt
    val max_elt_opt : t -> elt option
    val choose : t -> elt
    val choose_opt : t -> elt option
    val find : elt -> t -> elt
    val find_opt : elt -> t -> elt option
    val find_first : (elt -> bool) -> t -> elt
    val find_first_opt : (elt -> bool) -> t -> elt option
    val find_last : (elt -> bool) -> t -> elt
    val find_last_opt : (elt -> bool) -> t -> elt option
    val iter : (elt -> unit) -> t -> unit
    val fold : (elt -> 'acc -> 'acc) -> t -> 'acc -> 'acc
    val map : (elt -> elt) -> t -> t
    val filter : (elt -> bool) -> t -> t
    val filter_map : (elt -> elt option) -> t -> t
    val partition : (elt -> bool) -> t -> t * t
    val split : elt -> t -> t * bool * t
    val is_empty : t -> bool
    val is_singleton : t -> bool
    val mem : elt -> t -> bool
    val equal : t -> t -> bool
    val compare : t -> t -> int
    val subset : t -> t -> bool
    val for_all : (elt -> bool) -> t -> bool
    val exists : (elt -> bool) -> t -> bool
    val to_list : t -> elt list
    val of_list : elt list -> t
    val to_seq_from : elt -> t -> elt Seq.t
    val to_seq : t -> elt Seq.t
    val to_rev_seq : t -> elt Seq.t
    val add_seq : elt Seq.t -> t -> t
    val of_seq : elt Seq.t -> t
  end
type show_empty_mode = Show_empty_global | Show_empty_blocks
type show_empty_state = {
  se_mode : show_empty_mode;
  se_ids : String_set.t;
  se_show : bool;
}
val empty_show_empty : show_empty_state
val show_empty : show_empty_state ref
val show_empty_enabled : String_set.elt -> bool
val toggle_hidden :
  ?selected:String_set.elt list -> ?editing:String_set.elt -> unit -> unit
val choice_display_version : Lui_ui.ui_context -> int -> int Signal.signal
val refresh_choice_display : int -> unit
val hidden_rows_signal : Lui_ui.ui_context -> int Signal.signal
val hidden_row_visible : string -> bool
val toggle_hidden_row : string -> unit
type status_change =
  { id : int; title : string; created_at : float; choice : W.t option }

type area_data = {
  left : W.t list;
  task_time : (int * status_change list) option;
  right : W.t list;
  below : W.t list;
  rows : W.t list;
  hidden : W.t list;
  class_rows : W.t list;
  bidi : W.t list;
  owner_bg_color : string option;
  owner_heading : [ `Auto | `Level of int ] option;
}
val panel_row_height : int
val page_panel_margin : int
val block_panel_margin : int
val collapsed_pills_height : int
val visible_pill : D.W.t -> bool
val panel_height : margin:int -> area_data -> int
val block_properties_height : area_data -> int
val empty_area_data : area_data
type area = {
  mutable a_consumers : int;
  a_state : area_data Signal.state;
  a_fetch : unit -> unit Js.Promise.t;
  a_scheduler : Signal.scheduler;
  a_initial_load : unit Js.Promise.t option;
}
val areas : (string, area) Hashtbl.t
type snapshot = {
  hidden : bool;
  task_history : bool;
  data : area_data;
  mutable last_used : int;
  mutable stale : bool;
}
val primed : (string, snapshot) Hashtbl.t
val primed_height_revision : int ref
(** Increases when a cached value that changes its row height arrives or is dropped. *)
val primed_area : String_set.elt -> area_data option
val prime_area : ?task_history:bool -> String_set.elt -> area_data -> unit
val is_panel_row : D.W.t -> bool
val page_area_key : string -> string
val class_schema_row : D.W.t -> W.t option
val fetch_page_area :
  uuid:String_set.elt ->
  is_tag:bool -> db_id:int option -> area_data Js.Promise.t
val prepare_page_area : Model.page -> (unit -> unit) Js.Promise.t
val area_data_of_block_wire : W.t -> area_data
val prime_empty_block_areas : string list -> unit
val block_needs_area : Model.block -> bool
val block_area_primed : string -> bool
val block_area_fresh : string -> bool
(** False while a primed snapshot still paints but awaits a refresh. *)
val prime_block_areas :
  current:(unit -> bool) -> String.t list -> unit Js.Promise.t
val prime_block_tree_areas :
  current:(unit -> bool) -> Model.block list -> unit Js.Promise.t
val prime_tree_areas : current:(unit -> bool) -> Model.block list -> unit Js.Promise.t
val prime_tree_in_background : ?current:(unit -> bool) -> Model.block list -> unit
(** Loads the missing property values of these trees without blocking the caller.
    Loads again if a property value changes first; stops if the graph changes. *)
val area :
  Lui_ui.ui_context ->
  key:String_set.elt ->
  fetch:((area_data -> unit) -> unit Js.Promise.t) -> area
val area_state :
  Lui_ui.ui_context ->
  key:String_set.elt ->
  fetch:((area_data -> unit) -> unit Js.Promise.t) -> area_data Signal.state
val block_key : string -> string
val block_data : Lui_ui.ui_context -> string -> area
val refresh_key : string -> unit
val drop_row : owner_uuid:string -> title:string -> unit
val refresh_entity : string -> unit
val refresh_affected : W.t list -> unit
val refresh_all : unit -> unit
val refresh_all_now : unit -> unit Js.Promise.t
val chain_worker : unit -> unit
val ensure_primed_repo : unit -> unit
