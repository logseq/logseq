val apply_op : string -> Wire.t list -> Wire.t Js.Promise.t
val list_items : Wire.t -> Wire.t list
val sibling_of : string -> string -> string -> string option Js.Promise.t
val children_of : string -> string -> Wire.t list Js.Promise.t
val url_like : string -> bool
val infer_property_type : Wire.t -> string
val stringify_wire : Wire.t -> Wire.t
val str_wire : Wire.t -> Wire.t
val property_name_of_ident : string -> string
val entry_ops :
  reset:bool ->
  string ->
  string * string * Wire.t -> Wire.t -> Wire.t option -> Wire.t list
val insert_block :
  Js.Json.t -> Js.Json.t -> Js.Json.t -> 'a -> Js.Json.t Js.Promise.t
val flatten_batch :
  int ->
  string option ->
  (string * string * int * string option * (string * string * Wire.t) list)
  list ->
  Wire.t ->
  (string * string * int * string option * (string * string * Wire.t) list)
  list
val flat_map_of :
  string -> int -> string option -> Title_refs.parsed -> Wire.t
val insert_batch_block :
  Js.Json.t -> Js.Json.t -> Js.Json.t -> 'a -> Js.Json.t Js.Promise.t
val append_block_in_page :
  Js.Json.t -> Js.Json.t -> Js.Json.t -> 'a -> Js.Json.t Js.Promise.t
val update_block :
  Js.Json.t -> Js.Json.t -> Js.Json.t -> 'a -> Js.Json.t Js.Promise.t
val remove_block : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val create_page :
  Js.Json.t -> Js.Json.t -> Js.Json.t -> 'a -> Js.Json.t Js.Promise.t
val create_journal_page :
  Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val create_tag : Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val delete_page : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val upsert_block_property :
  Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t Js.Promise.t
val remove_block_property :
  Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val upsert_property :
  Js.Json.t -> Js.Json.t -> Js.Json.t -> 'a -> Js.Json.t Js.Promise.t
val remove_property : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val add_tag_extends :
  Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val remove_tag_extends :
  Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val set_property_node_tags :
  Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val add_block_tag :
  Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val add_tag_property :
  Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val add_property_value_choices :
  Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val upsert_nodes :
  Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val import_edn : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val remove_block_tag :
  Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val remove_tag_property :
  Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val set_block_icon :
  Js.Json.t -> Js.Json.t -> Js.Json.t -> 'a -> Js.Json.t Js.Promise.t
val remove_block_icon : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val prepend_block_in_page :
  Js.Json.t -> Js.Json.t -> Js.Json.t -> 'a -> Js.Json.t Js.Promise.t
val move_block :
  Js.Json.t -> Js.Json.t -> Js.Json.t -> 'a -> Js.Json.t Js.Promise.t
val rename_page :
  Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val restore_page : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val delete_recycled_page_permanently :
  Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val new_block_uuid : 'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val force_save_graph : 'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val set_file_content :
  Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val download_graph_db : 'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val download_graph_pages : 'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
