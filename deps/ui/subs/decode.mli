val prop_label : Wire.t -> string -> string option
val map_assoc : string -> 'a -> (Wire.t * 'a) list -> (Wire.t * 'a) list
val nest_get_blocks : Wire.t -> Wire.t option
val order_list_type_of_wire : Wire.t -> string option
val reactions_of_wire : Wire.t -> (string * int) list
val count_refs : Wire.t -> string -> int
val renderable_child : Wire.t -> bool
val order_str_of_wire : Wire.t -> string option
val hl_of_wire : Wire.t option -> Model.hl option
val annotation_hl_of_wire : Wire.t -> Model.hl option
val tag_hidden : Wire.t -> bool
val block_of_wire :
  ?order_index:int ->
  ?parent_order:string option * string option ->
  ?parent_query_id:int option -> Wire.t -> Model.block
val blocks_of_wire : Wire.t -> Model.block list
val mark_default_collapsed : Model.block -> Model.block
val pages_only : Model.block list -> Model.block list
val view_blocks : library:bool -> Model.block list -> Model.block list
val has_ident_page : Wire.t -> string -> bool
val is_tag_page : Wire.t -> bool
val is_property_page : Wire.t -> bool
val page_tag_titles : Wire.t -> string list
val page_of_summary : Wire.t -> Model.page option
val page_recycle_state : Wire.t -> bool * bool
val page_of_route_info : Wire.t -> Model.page option
val repos_of_list_db : Wire.t -> string list
val toast_of_wire :
  ?translate:(string -> string list -> string) ->
  Wire.t -> Model.toast option
val rtc_of_wire : Wire.t -> Model.rtc
