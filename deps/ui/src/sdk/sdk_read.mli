val get_block : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val get_page : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val get_page_blocks_tree :
  Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val get_current_page : 'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val resolve_tag_eid : Js.Json.t -> Wire.t
val get_tag : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val get_tags_by_name : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val get_tag_objects : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val get_all_tags : 'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val get_all_properties : 'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val get_property : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val get_block_properties :
  Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val get_page_properties :
  Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val get_block_property :
  Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val datascript_query_with_inputs : Js.Json.t -> Wire.t list -> Js.Json.t Js.Promise.t
val datascript_query :
  Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t Js.Promise.t
val dsl_query : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val get_today_page : 'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val get_all_pages : 'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val get_current_block : 'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val get_current_page_blocks_tree :
  'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val get_previous_sibling_block :
  Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val get_next_sibling_block :
  Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val get_page_linked_references :
  Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val list_tags : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val list_properties : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val list_pages : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val get_page_data : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val get_current_graph_favorites :
  'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val get_current_graph_recent : 'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val export_edn : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val get_file_content : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val search : Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val custom_query : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
