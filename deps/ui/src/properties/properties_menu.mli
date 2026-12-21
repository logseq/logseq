module D = Properties_data
module S = Properties_state
module W = Wire
type menu_ctx = {
  owner_uuid : string;
  owner_id : int option;
  owner_is_tag : bool;
  owner_title : string;
  has_owner : bool;
  refresh : unit -> unit;
  row : W.t;
}
val menuitem :
  ?cls:string -> ?icon:string -> string -> (unit -> unit) -> Lui_elements.t
type submenu_hover = {
  cancel_close : unit -> unit;
  dismiss : unit -> unit;
  set_child : (unit -> unit) option -> unit;
}
type submenu_key_entry = {
  trigger_id : string;
  panel_id : string;
  open_from_keyboard : unit -> unit;
  close_from_keyboard : unit -> unit;
}
type submenu_coordinator = {
  mutable active : (int * (unit -> bool)) option;
  ids : (string, int) Hashtbl.t;
}
val install_horizontal_keys : unit -> unit
val type_names : (string * string) list
type choice_scope_context = {
  class_owner : bool;
  scope_ids : int list;
  tag_exclusion_ids : int list;
  owner_exclusion_ids : int list;
}
val menu_view :
  owner_uuid:string ->
  owner_id:int option ->
  owner_is_tag:bool ->
  owner_title:string ->
  refresh:(unit -> unit) -> close:(unit -> unit) -> W.t -> Lui_elements.t
val open_menu :
  anchor:Ui_services.el ->
  owner_uuid:string ->
  owner_id:int option ->
  owner_is_tag:bool ->
  owner_title:string ->
  refresh:(unit -> unit) ->
  ?more_options:Lui_elements.t list ->
  ?with_title:bool ->
  ?has_owner:bool ->
  ?anchor_alignment:Lui_elements.anchor_alignment -> W.t -> unit
val positions : (string * string) list
val text_form_view : ?disabled:bool -> ?icon_field:(submenu_hover * string * Node_icon.t option) -> ?extra_fields:Lui_elements.t list -> title_v:string -> desc_v:string -> title_placeholder:string -> desc_placeholder:string -> (string -> string -> Node_icon.t option -> unit Js.Promise.t) -> Lui_elements.t
