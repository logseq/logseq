val push_state : Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val exit_editing_mode : 'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val open_in_right_sidebar :
  Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val show_msg :
  Js.Json.t -> Js.Json.t -> Js.Json.t -> 'a -> Js.Json.t Js.Promise.t
val close_msg : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val set_theme_mode : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val set_state_from_store :
  Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val get_selected_blocks : 'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val get_current_graph : 'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val get_current_graph_configs :
  Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t Js.Promise.t
val set_current_graph_configs :
  Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val replace_state :
  Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val get_current_route : 'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val query_element_rect :
  Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val query_element_by_id :
  Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val check_editing : 'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val get_editing_block_content :
  'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val get_editing_cursor_position :
  'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val insert_at_editing_cursor :
  Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val restore_editing_cursor : 'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val edit_block : Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val select_block : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val clear_selected_blocks : 'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val set_block_collapsed :
  Js.Json.t -> Js.Json.t -> 'a -> 'b -> Js.Json.t Js.Promise.t
val save_focused_code_editor_content :
  'a -> 'b -> 'c -> 'd -> Js.Json.t Js.Promise.t
val set_left_sidebar_visible :
  Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val set_right_sidebar_visible :
  Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val clear_right_sidebar_blocks :
  Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val open_external_link :
  Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val check_slot_valid : Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
val resolve_theme_css_props_vals :
  Js.Json.t -> 'a -> 'b -> 'c -> Js.Json.t Js.Promise.t
