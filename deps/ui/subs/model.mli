type route =
    Home
  | Page of string
  | Page_block of string * string
  | Block_zoom of string
  | Journals
  | Library
  | All_pages
  | All_graphs
  | Import
  | Bug_report
  | Bug_report_clipboard
  | Settings
  | Plugins
  | Login
  | File of string
  | Plugin_page of string
  | Not_found of string
type icon =
  Node_icon.t = {
  icon_kind : string;
  icon_id : string;
  icon_color : string option;
}
type comment_author = {
  author_uuid : string option;
  author_name : string option;
  author_avatar : string option;
}
type block = {
  block_uuid : string option;
  block_db_id : int option;
  block_title : string;
  block_ref_count : int;
  block_level : int;
  block_tag_ids : int list;
  block_tags : string list;
  block_display_type : string option;
  block_order_list : string option;
  block_order_index : int option;
  block_order_marker : string option;
  block_order : string option;
  block_code_lang : string option;
  block_tag_uuids : string list;
  block_tag_idents : string list;
  block_chip_idents : string list;
  block_tag_db_ids : int list;
  block_page_name : string option;
  block_page_uuid : string option;
  block_reactions : (string * int) list;
  block_reactions_loaded : bool;
  block_reaction_users : (string * comment_author option) list;
  block_created_by : comment_author option;
  block_created_at : float option;
  block_is_comments_area : bool;
  block_is_comment : bool;
  block_comment_targets : int;
  block_comment_target_ids : int list;
  block_icon : icon option;
  block_tag_icons : icon list;
  block_children : block list;
  block_link : int option;
  block_embed_children : block list;
  block_original : (string * string) option;
  block_is_page : bool;
  block_heading : [ `Auto | `Level of int ] option;
  block_default_collapsed : bool;
  block_asset_type : string option;
  block_asset_url : string option;
  block_asset_remote_metadata : bool;
  block_cover : string option;
  block_asset_width : int option;
  block_asset_height : int option;
  block_asset_resize : int option;
  block_asset_align : string option;
  block_is_query : bool;
  block_db_collapsable : bool;
  block_has_reactions : bool;
  block_ls_type : string option;
  block_hl_type : string option;
  block_hl_page : int option;
  block_hl_color : string option;
  block_bg_color : string option;
  block_hl : hl option;
  block_asset_ref : int option;
  block_hl_image : int option;
}
and hl_rect = {
  hl_x1 : float;
  hl_y1 : float;
  hl_x2 : float;
  hl_y2 : float;
  hl_w : float;
  hl_h : float;
}
and hl = {
  hl_id : string option;
  hl_page : int;
  hl_bounding : hl_rect;
  hl_rects : hl_rect list;
  hl_text : string;
  hl_image : int64 option;
  hl_color : string option;
}
type pdf_asset = {
  pdf_key : string;
  pdf_block_uuid : string option;
  pdf_block_db_id : int option;
  pdf_block_external_url : string option;
  pdf_identity : string;
  pdf_filename : string;
  pdf_url : string;
  pdf_original_path : string;
}
val journal_entity : block -> bool
val editable_for_block : bool -> block -> bool
type page = {
  page_title : string;
  page_navigation_title : string option;
  page_uuid : string option;
  page_db_id : int option;
  page_is_tag : bool;
  page_is_property : bool;
  page_icon : icon option;
  page_journal_day : int option;
  page_is_library : bool;
  page_internal : bool;
  page_built_in : bool;
  page_add_object : bool;
  page_tags : string list;
  page_tag_idents : string list;
  page_tag_uuids : string list;
  page_tag_db_ids : int list;
  page_hidden_tag_ids : int list;
  page_tag_icons : icon list;
  page_blocks : block list;
  page_outline_pending : bool;
  page_linked_refs : block list;
  page_parents : block list;
  page_db_collapsable : bool;
  page_recycled : bool;
  page_can_restore : bool;
}
val navigation_title : page -> string
val page_node_icon : page -> Node_icon.t option
val page_outliner_blocks : page -> block list -> block list
type phase = Booting | Ready | Failed of string
type rtc_user = {
  ru_uuid : string;
  ru_name : string;
  ru_email : string option;
  ru_editing_block : string option;
}
type rtc_missing_file = {
  rmf_file : string;
  rmf_asset_type : string option;
  rmf_block_uuid : string option;
  rmf_block_title : string option;
}
type rtc = {
  rtc_lock : bool;
  rtc_graph_uuid : string option;
  rtc_ws_state : string;
  rtc_local_tx : int option;
  rtc_remote_tx : int option;
  rtc_pending_local : int;
  rtc_failed_local : int;
  rtc_pending_asset : int;
  rtc_pending_server : int;
  rtc_online_users : rtc_user list;
  rtc_missing_files : rtc_missing_file list;
}
type index_build = {
  ib_visible : bool;
  ib_running : bool;
  ib_status : string;
  ib_progress : int;
  ib_repo : string;
  ib_build_id : string option;
  ib_notify_repo : string option;
}
type index_progress_event = {
  ip_repo : string;
  ip_status : string;
  ip_stage : string;
  ip_progress : int;
  ip_build_id : string option;
}
type toast_code =
    Code of { code_text : string; code_copy_first : bool; }
  | Link of string
type toast = {
  toast_id : int;
  toast_text : string;
  toast_code : toast_code option;
  toast_kind : string;
  toast_key : string option;
  toast_duration : int option;
}
type journals_status = Journal_pending | Journal_loaded | Journal_failed
type t = {
  phase : phase;
  repo : string option;
  graph_config : Wire.t;
  route : route;
  route_page : page option;
  page_missing : bool;
  journals : page list;
  journals_status : journals_status;
  context_revision : int;
  page_ref_count : int;
  unlinked_exists : bool;
  repos : string list;
  theme_dark : bool;
  left_sidebar_open : bool;
  editing_title : bool;
  title_edit_click : (float * float) option;
  page_menu : (float * float * float * bool * string option) option;
  appearance : bool;
  toasts : toast list;
  toast_next : int;
  unlinked_open : bool;
  unlinked_blocks : block list;
  rtc : rtc option;
  index_build : index_build;
  rtc_downloading : bool;
  rtc_uploading : bool;
  data_gen : int;
}
val sidebar_enabled : t -> bool
val sidebar_visible : t -> bool
val flashcards_enabled : t -> bool
val initial : t
val heading_level : block -> int option
val empty_block : uuid:string -> title:string -> is_page:bool -> block
val block_has_uuid : String.t -> block -> bool
val block_followed_by : page -> before:String.t -> String.t -> block option
type order_marker_style = Decimal | Alphabetic | Roman
val child_order_marker :
  'a option * string option -> 'a option -> int -> string option
val renumber_siblings : ?parent:block -> block list -> block list
val split_insert_blocks :
  ?above:bool ->
  ?inherit_order_list:bool ->
  block list ->
  uuid:String.t ->
  before:string -> new_block:block -> sibling:bool -> block list option
val split_insert :
  ?above:bool ->
  ?inherit_order_list:bool ->
  page ->
  uuid:String.t ->
  before:string -> new_block:block -> sibling:bool -> page option
val delete_in_blocks :
  ?before:String.t -> block list -> String.t -> block list option
val delete_block : ?before:String.t -> page -> String.t -> page option
val indent_in_blocks : block list -> string list -> block list option
val indent_blocks : page -> string list -> page option
val outdent_in_blocks :
  logical:bool -> block list -> string list -> block list option
val outdent_blocks : logical:bool -> page -> string list -> page option
val delete_selected_in_blocks : block list -> string list -> block list option
val reorder_in_blocks :
  block list -> string list ->
  [ `Up | `Down | `Before of string | `After of string ] -> block list option
val move_selected_top_blocks : page -> string list -> bool -> page
val merge_blocks : block list -> block list -> block list
