module Svs = Cmdk_services
val nav_back_hook : (unit -> unit) ref
val nav_fwd_hook : (unit -> unit) ref
val workspace_new_hook : (unit -> unit) ref
val workspace_close_hook : (unit -> unit) ref
val workspace_cycle_hook : (int -> unit) ref
val workspace_index_hook : (int -> unit) ref
val pane_split_hook : (unit -> unit) ref
val pane_focus_hook : (int -> unit) ref
module Find_in_page :
  sig
    type state = {
      query : string;
      match_case : bool;
      total : int;
      current : int;
      revision : int;
      composing : bool;
    }
    type action =
        Query of string
      | Match_case of bool
      | Results of { revision : int; total : int; }
      | Previous
      | Next
      | Clear
      | Close
      | Composing of bool
    val initial : state
    val invalidate : state -> state
    val update : state -> action -> state
    val key_action : state -> shift:bool -> string -> action option
  end
module Json = Cmdk_json
type group_id =
    G_create
  | G_current_page
  | G_nodes
  | G_recently_updated
  | G_commands
  | G_files
  | G_filters
  | G_codes
  | G_themes
type badge_kind = No_badge | Text_badge | Header_badge
type action =
    Create_page of string
  | Create_tag of string
  | Open_page of string
  | Open_block of string
  | Open_file of string
  | Run of string
  | Set_filter of group_id
  | Select_theme of Wire.t
type item = {
  ikey : string;
  idx : int;
  gid : group_id;
  ititle : string;
  info : string option;
  header : string option;
  iicon : Node_icon.t option;
  inline_icon : Node_icon.t option;
  isc : string;
  ibadge : badge_kind;
  act : action;
  ihl : bool;
  imouse : bool;
  iq : string;
}
type group = {
  gid : group_id;
  gtitle : string;
  gitems : item list;
  gtotal : int;
  glimit : int;
  gexpanded : bool;
  gfilter_active : bool;
}
val pfts_open : string
val pfts_close : string
val find_sub : string -> string -> int -> int
type pending_enter = { enter_input : string; enter_fire : unit -> unit; }
type view = {
  open_ : bool;
  input : string;
  results_query : string;
  move_mode : bool;
  editing_at_open : string option;
  restore_edit_at_open : Svs.editor_target option;
  restore_selection_at_open : Svs.selection_target option;
  groups : group list;
  expanded : group_id list;
  locked : bool;
  hl : int;
  mouse : bool;
  filter : group_id option;
  filter_results : group option;
  recents : item list;
  files : item list;
  edited : bool;
  tip : int;
  sidebar : bool;
}
type split_picker = { trigger : string; finish : ?anchor:string -> string -> bool }

type t = {
  vs : view Signal.state;
  req : Ui_effect.request;
  reveal_req : Ui_effect.request;
  recents_req : Ui_effect.request;
  svs : Svs.t;
  source_rows : Wire.t list ref;
  source_total : int ref;
  source_query : string ref;
  composing : bool ref;
  searching : (string * int) option ref;
  next_search : (unit -> unit) option ref;
  pending_enter : pending_enter option ref;
  mutable split_picker : split_picker option;
}
val initial_view : view
val latest_vs : view Signal.signal option ref
val latest_t : t option ref
val latest_st : t option ref
val services_ref : Svs.t option ref
val install : Svs.t -> unit
val make : ?register:bool -> Signal.scheduler -> Svs.t -> t
val get : t -> view
val open_signal : unit -> bool Signal.signal option
val is_open : unit -> bool
val decorate : view -> view
val set : t -> view -> unit
val set_in : t -> (view -> view) -> unit
val item_dom_key : item -> string
val flat_items : view -> item array
val item_at : view -> int -> item option
val highlighted_item : view -> item option
val command_table : unit -> Svs.cmd list
val query_is_blank : String.t -> bool
val commands_matched : String.t -> Svs.cmd list
val commands_items : Svs.t -> String.t -> item list
val create_items : String.t -> item list
val filter_items : unit -> item list
val file_items : string list -> String.t -> item list
val str_field : Wire.t -> string -> string option
val breadcrumb_of : Wire.t -> string option
val badge_of : Wire.t -> bool -> string -> badge_kind
val item_of_row : Wire.t -> int -> item
val recents_item_of_wire : Wire.t -> item option
val load_recents : t -> string -> unit
val search_opts :
  ?page:string ->
  ?code_only:bool ->
  ?exact_built_in_properties:bool -> dev:bool -> bool -> int -> Wire.t
val nodes_limit : bool -> group_id list -> int
val current_page_limit : group_id list -> int
val renumber : group list -> group list
val keep_cmdk_row : string -> Wire.t -> bool
val run_search :
  Svs.t -> string -> string -> bool -> int -> (item list * int) Ui_task.t
val node_exists : ?source_rows:Wire.t list -> String.t -> item list -> bool
val group_order :
  ?source_rows:Wire.t list ->
  view -> String.t -> item list -> int -> group list
val same_item_identity : item -> item -> bool
val apply_results :
  ?source_rows:Wire.t list ->
  ?files:item list ->
  ?keep_highlight:bool ->
  ?provisional:bool -> t -> String.t -> 'a -> 'b -> item list -> int -> unit
val refresh : ?clear:bool -> ?coalesce:bool -> t -> unit
val upsert_create : ?source_rows:Wire.t list -> view -> view
val search_debounce_ms : int
val on_input : t -> string -> unit
val on_composition : t -> bool -> unit
val cancel_requests : t -> unit
val open_palette : ?move:bool -> t -> unit
val close : t -> unit
val clear_filter : t -> unit
val make_sidebar : Signal.scheduler -> Svs.t -> string -> t
val open_search_sidebar : t -> unit
val clear_or_close : t -> bool
val set_hl : t -> int -> bool -> unit
val move_hl : t -> int -> unit
val toggle_expand : t -> group_id -> bool -> unit
val toast : t -> string -> string -> unit
type block_reveal = {
  target_uuid : string;
  page_uuid : string option;
  zoom : bool;
}
val goto_today_journal : t -> string -> unit Ui_task.t
val created_uuid : Wire.t -> string option
val editor_action : t -> string -> (unit -> unit) option
val run_item : ?destination:[ `Current | `Sidebar | `Tab ] -> t -> item -> unit
val run_highlighted : ?destination:[ `Current | `Sidebar | `Tab ] -> t -> unit
val copy_highlighted_ref : t -> bool
val open_current_item_link : t -> unit
val open_commands : t -> unit
val dispatch_id : string -> unit
val hl_group : t -> group_id option
val open_latest : ?move:bool -> unit -> unit
val pick_split : trigger:string -> (?anchor:string -> string -> bool) -> unit
val open_in_page : unit -> unit
