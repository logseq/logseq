type key_ev = {
  key : string;
  meta : bool;
  ctrl : bool;
  shift : bool;
  alt : bool;
  composing : bool;
  query_text_selected : bool;
}
type key_answer = { prevent : bool; stop : bool; }
val url_pattern : string
type click_ev = {
  search_button : bool;
  shift : bool;
  mod_key : bool;
  inside_modal : bool;
  item_key : string option;
}
type move_ev = { inside_cmdk : bool; item_index : int option; moved : bool; }
type handlers = {
  key : key_ev -> key_answer;
  click : click_ev -> unit;
  mousemove : move_ev -> unit;
  composition : bool -> unit;
}
type cmd = {
  id : string;
  label : string;
  i18n : bool;
  sc : string;
  dev : bool;
}
type icon_choice =
    Icon_remove
  | Icon_emoji of string
  | Icon_tabler of string * string option
type editor_target = {
  target_uuid : string;
  target_scope : string;
  target_caret : int;
  target_submit_on_enter : bool;
  target_reopen : (int -> unit) option;
}
type selection_target = {
  selection_uuids : string list;
  selection_scope : string;
  selection_footer : string option;
  selection_anchor : string option;
  selection_action_bar : bool;
  selection_repo : string;
  selection_route : string;
}
type t = {
  publishing : unit -> bool;
  breadcrumb_titles : refs:Wire.t option -> Wire.t -> string list;
  is_mac : unit -> bool;
  matches_shortcut : string -> key_ev -> bool;
  dev_build : unit -> bool;
  random : unit -> float;
  now_ms : unit -> float;
  console_error : string -> exn -> unit;
  i18n : string -> string;
  i18n_en : string -> string;
  i18n_locale : string -> string option;
  i18nf : string -> string list -> string;
  normalize : string -> string;
  first_url : string -> string option;
  render_icon : size:int -> Node_icon.t -> Lui_elements.t;
  today_journal_day : unit -> int;
  rel_journal_day : int -> int;
  shift_journal_day : int -> int -> int;
  journal_title_of_day : int -> string;
  search_revision : unit -> int * string option * bool;
  repo : unit -> string option;
  route_is_page : unit -> bool;
  route_is_block_zoom : unit -> bool;
  route_page_uuid : unit -> string option;
  route_page_journal_day : unit -> int option;
  invoke : string -> Wire.t list -> Wire.t Ui_task.t;
  search_index_notice : string -> unit;
  mark_nav : unit -> unit;
  nav_hash : string -> string;
  on_page_loaded : string -> (unit -> unit) -> unit;
  journals_target : unit -> string Ui_task.t;
  resolve_route : unit -> unit;
  jump_to_anchor : string -> unit;
  set_input_value : string -> unit;
  focus_search_input : unit -> unit;
  focus_input_init : string -> unit;
  scroll_row_index : int -> unit;
  reset_search_scroll : unit -> unit;
  set_timeout : (unit -> unit) -> int -> unit;
  install_listeners : Signal.scope -> handlers -> unit;
  toast : string -> string -> unit;
  fuzzy_search :
    'a. extract:('a -> string) -> limit:int -> 'a list -> string -> 'a list;
  fuzzy_search_multi :
    'a.
      extract_fns:('a -> string) list ->
      limit:int -> 'a list -> string -> 'a list;
  commands : unit -> cmd list;
  plugin_commands : unit -> cmd list;
  installed_themes : unit -> Wire.t list;
  selected_theme_url : unit -> string option;
  select_theme : Wire.t -> unit;
  exec_palette_command : string -> unit;
  hook_app : string -> unit;
  editor_ready : unit -> bool;
  editing_uuid : unit -> string option;
  editing_target : unit -> editor_target option;
  restore_editing : editor_target -> unit;
  editing : unit -> bool;
  selection_target : unit -> selection_target option;
  restore_selection : selection_target -> unit;
  selected_uuids : unit -> string list;
  selected_set : unit -> string list;
  find_parent_uuid : string -> string option;
  mk_op : string -> Wire.t list -> Wire.t;
  create_page_op : string -> Wire.t;
  create_class_op : string -> Wire.t;
  move_blocks_bottom_op : string list -> string -> Wire.t;
  apply_ops : Wire.t list -> unit Ui_task.t;
  refresh_page : unit -> unit;
  entity_has_prop : uuid:string -> prop:string -> bool Ui_task.t;
  open_tag_dialog : uuid:string -> db_id:int -> title:string -> unit;
  open_property_dialog : unit -> unit;
  open_named_property : uuids:string list -> ident:string -> unit;
  toggle_hidden_props : unit -> unit;
  pick_emoji : block_uuid:string -> on_chosen:(string -> unit) -> unit;
  pick_icon :
    block_uuid:string -> del:bool -> on_chosen:(icon_choice -> unit) -> unit;
  appearance_popup : unit -> unit;
  open_themes_select : unit -> unit;
  dialogs_open : string -> unit;
  dialogs_close : string -> unit;
  dialogs_is_open : string -> bool;
  settings_open_at : string -> unit;
  settings_toggle_wide : unit -> unit;
  settings_toggle_document : unit -> unit;
  settings_toggle_recent : unit -> unit;
  settings_toggle_theme : unit -> unit;
  config_bool : string -> bool -> bool;
  config_toggle : string -> bool -> unit;
  sidebar_add_search : string -> unit;
  sidebar_open_uuid : string -> unit;
  layout_open_tab_uuid : string -> unit;
  sidebar_open_today : unit -> unit;
  sidebar_open_uuids : string list -> unit;
  sidebar_clear : unit -> unit;
  sidebar_close_top : unit -> unit;
  sidebar_ensure_contents : unit -> unit;
  sidebar_toggle_cards : unit -> unit;
  sidebar_toggle_favorite : unit -> unit;
  sidebar_recent_ids : string -> int list;
  exit_edit : unit -> unit;
  append_block : unit -> unit;
  clear_selection : unit -> unit;
  select_all : unit -> unit;
  copy_selection : unit -> unit;
  copy_selection_text : unit -> unit;
  cut_selection : unit -> unit;
  editor_command : string -> unit;
  delete_selection : unit -> unit;
  extend_selection : bool -> unit;
  move_selection_focus : bool -> unit;
  indent : bool -> unit;
  move_blocks_vert : bool -> unit;
  select_single : string -> unit;
  open_selected_block : unit -> unit;
  toggle_collapse : string -> unit;
  set_collapsed : string -> bool -> unit;
  toggle_open_blocks : unit -> unit;
  cycle_todo : string list -> unit;
  undo : unit -> unit;
  redo : unit -> unit;
  quick_add : unit -> unit;
  toggle_own_list : string list -> unit;
  add_comment : unit -> unit;
  ensure_comments : repo:string -> uuids:string list -> unit;
  toggle_left_sidebar : unit -> unit;
  toggle_right_sidebar : unit -> unit;
  toggle_help : unit -> unit;
  rtc_start : string -> unit;
  rtc_stop : unit -> unit;
  export_graph_html : unit -> unit;
  publish_page : unit -> unit;
  clear_notifications : unit -> unit;
  export_data : string -> string option -> unit;
  import_data : unit -> unit;
  show_data : string -> string option -> unit;
}
