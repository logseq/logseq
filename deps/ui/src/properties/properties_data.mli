module W = Wire
val repo : unit -> W.t
val getf : W.t -> string -> W.t option
val gets : W.t -> string -> string option
val geti : W.t -> string -> int option
val int_map_get : W.t -> int -> W.t option
val getb : W.t -> string -> bool
val getk : W.t -> string -> string option
val untag : W.t -> W.t
val entity_id_of : W.t -> int option
val entity_uuid_of : W.t -> string option
val entity_title_of : W.t -> string option
val ident_entry_id : W.t -> int option
val ident_entry_ident : W.t -> string option
val tag_idents : W.t -> string list
val row_ident : W.t -> string option
val row_prop : W.t -> W.t
val row_value : W.t -> W.t
val row_title : W.t -> string
val row_type : W.t -> string
val value_type_icon : string -> string option
val property_type_icon : string -> string -> string option
val row_many : W.t -> bool
val row_supports_many : W.t -> bool
val row_supports_choices : W.t -> bool
val row_with_value : W.t -> W.t -> W.t
val row_closed_values : W.t -> W.t list
val row_is_class_schema : W.t -> bool
val description_ident : string
val row_description : W.t -> W.t
val row_hidden : W.t -> bool
val row_hide_empty : W.t -> bool
val row_position : W.t -> string
val row_effective_value : W.t -> W.t
val row_with_effective_value : W.t -> W.t
val value_is_ref : W.t -> bool
val ref_uuid : W.t -> string option
val ref_dbid : W.t -> int option
val ref_is_class : W.t -> bool
val ref_is_page : W.t -> bool
val ref_has_page_menu : W.t -> bool
val value_elems : W.t -> W.t list
val number_of_text : string -> float option
val ref_title : W.t -> string
val value_display : W.t -> string
val choice_label : W.t -> string
val property_value_options : W.t list -> (int * string) list
val empty_placeholder_p : W.t -> bool
val value_empty_p : W.t -> bool
val text_value_blocks : W.t -> (string * W.t) list
val display_props :
  ?page_title:bool ->
  ?tag_dialog:bool ->
  ?sidebar:bool -> show_hidden:bool -> W.t -> Wire.t Js.Promise.t
val positioned_rows : W.t -> string -> W.t list
val split_display : W.t -> W.t list * W.t list
val bidirectional : int -> Wire.t Js.Promise.t
val property_values :
  property_ident:string -> block:W.t -> Wire.t Js.Promise.t
val closed_values : W.t -> Wire.t Js.Promise.t
val reorder_closed_value :
  ident:string ->
  source:string -> target:string -> after:bool -> Wire.t Js.Promise.t
val node_selector_data :
  ?node_limit:int ->
  choices_only:bool ->
  property_id:int -> block:W.t -> unit -> Wire.t Js.Promise.t
val search_blocks :
  ?limit:int -> ?node_class_ids:int list -> string -> Wire.t Js.Promise.t
val all_properties : W.t -> Wire.t Js.Promise.t
val all_properties_unscoped : unit -> Wire.t Js.Promise.t
val class_properties : W.t -> Wire.t Js.Promise.t
val all_classes : unit -> Wire.t Js.Promise.t
val uuid_ref : string -> W.t
val entity : W.t -> Wire.t Js.Promise.t
val entity_by_uuid : string -> Wire.t Js.Promise.t
val displays_checkbox : Wire.t -> int -> bool
val choice_checkbox_scope : string -> int -> (int list * int list) option Js.Promise.t
val hide_empty_properties : Model.t -> bool
val show_task_history : unit -> bool
val unpack_property_areas : W.t -> (string * W.t) list
val render_data_batch :
  show_hidden_for:(String.t -> bool) ->
  String.t list -> (string * W.t) list Js.Promise.t
val flush_render_data : unit -> unit
val block_render_data : show_hidden:bool -> string -> W.t Js.Promise.t
val apply : string -> Wire.t list -> Wire.t Js.Promise.t
val set_block_property :
  block_uuid:string -> ident:string -> value:W.t -> Wire.t Js.Promise.t
val remove_block_property :
  block_uuid:string -> ident:string -> Wire.t Js.Promise.t
val delete_property_value :
  block_uuid:string -> ident:string -> value:W.t -> Wire.t Js.Promise.t
val batch_remove_property :
  block_uuids:string list -> ident:string -> Wire.t Js.Promise.t
val batch_set_property :
  block_uuids:string list -> ident:string -> value:W.t -> Wire.t Js.Promise.t
val select_property_value :
  block_uuids:string list -> ident:string -> id:int -> Wire.t Js.Promise.t
val add_number_value :
  block_uuids:string list ->
  ident:string -> number:float -> Wire.t Js.Promise.t
val batch_delete_property_value :
  block_uuids:string list -> ident:string -> value:W.t -> Wire.t Js.Promise.t
val upsert_property :
  ?ident:string ->
  schema:W.t -> property_name:string -> unit -> Wire.t Js.Promise.t
val upsert_property_no_name :
  ?ident:string -> schema:W.t -> unit -> Wire.t Js.Promise.t
val create_property_text_block :
  block_uuid:string ->
  ident:string ->
  title:string -> ?new_block_id:string -> unit -> Wire.t Js.Promise.t
val class_add_property :
  class_uuid:string -> ident:string -> Wire.t Js.Promise.t
val class_remove_property :
  class_uuid:string -> ident:string -> Wire.t Js.Promise.t
val upsert_closed_value :
  ident:string ->
  ?choice_id:string ->
  value:string ->
  ?icon:W.t ->
  ?description:string -> ?scoped_class_id:int -> unit -> Wire.t Js.Promise.t
val delete_closed_value :
  ident:string -> choice_uuid:string -> Wire.t Js.Promise.t
val add_existing_to_closed_values :
  ident:string -> string list -> Wire.t Js.Promise.t
val transact : W.t list -> Wire.t Js.Promise.t
val save_block : uuid:string -> title:string -> Wire.t Js.Promise.t
val set_choice_scope :
  choice_id:int -> class_id:int -> add:bool -> Wire.t Js.Promise.t
val reorder_display_property :
  block_id:int ->
  active_ident:string ->
  over_ident:string ->
  direction:string -> property_idents:string list -> Wire.t Js.Promise.t
val create_page : string -> Wire.t Js.Promise.t
val resolve_journal_day : int -> int Js.Promise.t
val create_class : string -> Wire.t Js.Promise.t
val create_result_uuid : W.t -> string option
val db_id_of_uuid : string -> int option Js.Promise.t
