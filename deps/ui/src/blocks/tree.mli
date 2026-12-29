module S = Editor_state
type row_extras = {
  right_of_block : Model.block -> Lui_elements.t option;
  below_block : Model.block -> Lui_elements.t option;
}
type row_setup =
  Lui_ui.ui_context -> Model.block Signal.signal -> Model.block Signal.signal * row_extras
val reference_button :
  ?accessibility_identifier:string -> uuid:string -> count:int -> expanded:bool Signal.state ->  unit -> Lui_elements.t
val reference_panel :
  uuid:string -> expanded:bool Signal.state -> Lui_elements.t -> Lui_elements.t
val block_key : Model.block -> string
val block_heading_lvl : Model.block -> int option
val block_heading_tag : Model.block -> string option
val node_icon : library:bool -> Model.block -> Model.icon option
val icon_el : string -> Model.icon -> Lui_elements.t
val bullet_height : library:bool -> Model.block -> int
val web_heading_offset : string -> int option -> (string * string) list
val children_indent : int
val collapse_control_width : int
val guide_offset : ?fold_width:int -> library:bool -> Model.block -> int
val native_collapse_rail_props : Ui_components.Prop.t list
val threading_chain_state : Signal.scheduler -> string list Signal.state
val heading_control_offset : int option -> int option
val preview_marker :
  library:bool ->
  scope:string ->
  String.t -> Model.block -> [< `general | `tree_item ] Lui_elements.el
val query_owner : Model.block -> string option
val tag_chip :
  key:string ->
  editable:bool ->
  owner_uuid:string ->
  tag:string -> tuuid:string -> ident:string -> dbid:int -> Lui_elements.t
val tags_el : ?editable:bool -> string -> Model.block -> Lui_elements.t
val guide_line_left : width:int -> float -> float
(** Left inset of a guide line centered on the given offset. *)
val property_guide : ?fold_width:int -> library:bool -> flat:bool -> Model.block -> Lui_elements.t
val positioned_line :
  ?static_area_data:Properties_state.area_data ->
  ?include_live_data:bool ->
  ?editable:bool ->
  Lui_ui.ui_context ->
  scope:string ->
  uuid:Properties_area.S.String_set.elt ->
  key:string ->
  extras:Lui_elements.t list ->
  Model.block -> Lui_elements.t -> [< `general | `tree_item ] Lui_elements.el
val block_row :
  ?depth:int ->
  ?scope:S.String_set.elt ->
  ?editable:bool ->
  ?library:bool ->
  ?virtualize:bool -> ?extras:row_extras -> Model.block -> Lui_elements.t
val block_row_sig :
  ?depth:int ->
  ?scope:S.String_set.elt ->
  ?editable:bool ->
  ?library:bool ->
  ?virtualize:bool ->
  ?depth_signal:int Signal.signal ->
  ?flat:bool ->
  ?on_toggle:(unit -> unit) ->
  ?static_area_data:Properties_state.area_data ->
  ?include_live_data:bool ->
  ?page_title:string ->
  ?setup:row_setup ->
  ?inherited_query:string option Signal.signal ->
  ?threading:Plugin_protocol.bullet_threading_config Signal.signal ->
  ?active_chain:string list Signal.signal ->
  ?wide_order_gutter:bool Signal.signal ->
  Model.block Signal.signal -> Lui_elements.t
val block_row_static :
  ?depth:int ->
  ?library:bool ->
  ?siblings:Model.block list ->
  ?wide_order_gutter:bool ->
  ?highlight:string ->
  collapse_scope:S.String_set.elt ->
  persist_collapse:bool -> Model.block -> Lui_elements.t
val projected_block_row :
  page_title:string option ->
  setup:row_setup ->
  scope:S.String_set.elt ->
  library:bool ->
  depth_signal:int Signal.signal ->
  inherited_query_signal:string option Signal.signal ->
  threading:Plugin_protocol.bullet_threading_config Signal.signal ->
  active_chain:string list Signal.signal ->
  source:Model.block Signal.signal -> Lui_elements.t
val contains_sub : string -> string -> bool
val threading_inputs : Signal.scheduler -> Plugin_protocol.bullet_threading_config Signal.signal * string list Signal.signal
val child_list : ?setup:row_setup -> ?inherited_query:string option Signal.signal -> depth:int -> editable:bool -> library:bool -> virtualize:bool -> string -> S.String_set.elt -> Model.block Signal.signal -> Lui_elements.t
val content_el : ?page_title:string -> ?query_function:(Lui_ui.ui_context -> string -> Wire.t Signal.signal) -> ?highlight:string -> mirror:string option Signal.signal -> live:[`Plain | `Rich of string | `Stored] -> scope:string -> editable:bool -> string -> Model.block -> Lui_elements.t
