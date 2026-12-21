type t =
    Boot_graph_ready of string * Wire.t
  | Graph_closed
  | Repos_loaded of string list
  | Page_loaded of Model.page
  | Page_load_failed
  | Journals_loaded of Model.page list
  | Journals_spliced of Model.page list
  | Ref_count_loaded of int
  | Unlinked_exists of bool
  | Navigate_to of Model.route
  | Page_route_canonicalized of string
  | Worker_event of string * Wire.t
  | Refresh_page
  | Toggle_left_sidebar
  | Toggle_right_sidebar
  | Toggle_search
  | Block_content_changed of string * string
  | Title_edit_start
  | Title_edit_start_at of (float * float)
  | Title_edit_done
  | Page_menu_set of (float * float * float * bool * string option) option
  | Appearance_set of bool
  | Dismiss_all
  | Toast_push of Model.toast
  | Toast_dismiss of int
  | Toast_dismiss_key of string
  | Toasts_clear
  | Unlinked_toggle_open
  | Help_toggle
  | Rtc_state of Model.rtc
  | Rtc_state_clear
  | Search_index_notice of string
  | Search_index_progress of Model.index_progress_event
  | Search_index_hide of string * string
  | Rtc_flow_flags of { downloading : bool; uploading : bool; }
  | Graph_config_loaded of string * Wire.t
  | Boot_failed of string
  | Noop
val tag : t -> string
