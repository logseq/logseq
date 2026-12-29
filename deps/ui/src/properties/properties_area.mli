module D = Properties_data
module S = Properties_state
module V = Properties_value
module Menu = Properties_menu
module W = Wire
type property_drag =
    Inserting of string * Drag_drop.placement
  | Saving of string list
val panel_view :
  V.ctx ->
  owner_is_tag:bool ->
  owner_title:string -> can_toggle:bool -> S.area_data -> Lui_elements.t
val new_property_btn :
  ?hosted_in_dialog:bool ->
  V.ctx -> for_class:bool -> owner_title:string -> Lui_elements.t
val block_key : string -> string
val block_data : Lui_ui.ui_context -> S.String_set.elt -> S.area
val block_area : scope:string -> uuid:S.String_set.elt -> guide:Lui_elements.t -> Lui_elements.t
val block_below_pills :
  scope:string -> uuid:S.String_set.elt -> Lui_elements.t
val open_positioned_menu : reference:(string * string) option -> Ui_services.el -> unit
val block_left_chips :
  page_title:bool ->
  first_line:(int * int) option ->
  scope:string -> uuid:S.String_set.elt -> Lui_elements.t
val task_time_button : S.area_data -> Lui_elements.t list
val block_right_data_signal :
  Lui_ui.ui_context -> S.String_set.elt -> S.area_data Signal.signal
val block_right_chips :
  scope:string -> uuid:S.String_set.elt -> Lui_elements.t
val static_block_area :
  scope:string -> uuid:S.String_set.elt -> S.area_data -> Lui_elements.t
val static_block_below_pills :
  scope:string -> uuid:S.String_set.elt -> S.area_data -> Lui_elements.t
val static_page_area :
  scope:string -> uuid:S.String_set.elt -> S.area_data -> Lui_elements.t
val static_block_left_chips :
  page_title:bool ->
  first_line:(int * int) option ->
  scope:string -> uuid:S.String_set.elt -> S.area_data -> Lui_elements.t
val static_block_right_chips :
  scope:string -> uuid:S.String_set.elt -> S.area_data -> Lui_elements.t
val page_key : string -> string
val title_actions :
  ?pane_scope:string ->
  hover:bool Signal.state ->
  ?slots:Lui_elements.t list -> Model.page -> Lui_elements.t
val page_state : Lui_ui.ui_context -> Model.page -> S.area_data Signal.state
val page_area : scope:string -> Model.page -> Lui_elements.t
val bidi_area : Model.page -> Lui_elements.t
val tag_dialog_area :
  scope:string ->
  uuid:S.String_set.elt -> db_id:int -> title:string -> Lui_elements.t
val drop_row : owner_uuid:string -> title:string -> unit
