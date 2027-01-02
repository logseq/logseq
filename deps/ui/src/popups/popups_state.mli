module S = String
module U = I18n
type ac_kind =
    Slash
  | Page_ref
  | Tag_search
  | Template_search
  | Embed_ref
  | Emoji_search
type tag_choice = {
  label : string;
  title : string;
  alias : string option;
  class_id : int;
  show_chip : bool;
  flashcard_class : bool;
  icon : string option;
}
type item_action =
    Journal of string
  | Emit of string * int
  | Insert_emoji of string
  | Switch of ac_kind
  | Editor_cmd of string
  | Embed_target of int
  | Tag_apply of tag_choice
  | Tag_create of string
  | Template_apply of string
  | Run_query of bool
  | Plugin_slash of string * string
  | Portable_command of Plugin_protocol.command_handle
  | Configured of Wire.t
  | Noop
type ac_desc =
    Desc_none
  | Desc_key of string
  | Desc_self
  | Desc_fmt of string
  | Desc_custom of string
  | Desc_help
type ac_item = {
  ai_key : string;
  ai_label : string;
  ai_english : string;
  ai_icon : string option;
  ai_group : string option;
  ai_info : string option;
  ai_title : string option;
  ai_help : bool;
  ai_node : bool;
  ai_node_icon : (Node_icon.t * bool) option;
  ai_title_icon : string option;
  ai_breadcrumb : string option;
  ai_idx : int;
  ai_hdr : string option;
  ai_act : item_action;
}
val webview_asset_creators_hook :
  (unit -> (string * string * string * string option) list) ref
val mk_item :
  key:string ->
  label:string ->
  ?english:string ->
  ?icon:string ->
  ?group:string ->
  ?info:string ->
  ?desc:ac_desc ->
  ?node:bool ->
  ?node_icon:string * bool ->
  ?node_entity:Wire.t ->
  ?title_icon:string -> ?breadcrumb:string -> item_action -> ac_item
val empty_key : string
val empty_item : ac_item
type ac = {
  kind : ac_kind;
  anchor : Editor_sink.popup_anchor option;
  flip : (float * float) option;
  flipx : float option;
  query : string;
  tpos : int;
  tlen : int;
  items : ac_item list;
  previous_results : (string * ac_item list) option;
  chosen : int;
  auuid : string;
  editor : Editor_state.editing option;
  title_editor : Edit_view.standalone_editor option;
  replaced_source : string option;
}
val displayed_results : ac -> string * ac_item list
val ac_height_limit : ac_kind -> flipped:bool -> float -> float
type cm_picker = Picker_emoji | Picker_icon
type cm_item =
    Ci_item of string * (string * string list) option * string
  | Ci_sub of string * cm_sub
  | Ci_sep
  | Ci_colors
  | Ci_headings
and cm_sub = Sub_menu of cm_item list | Sub_picker of cm_picker
type cm_highlight = Main_item of int | Sub_item of int
type cm = {
  epoch : int;
  cx : float;
  cy : float;
  atop : float;
  abot : float;
  flip : bool;
  block_id : string;
  occurrence_id : string option;
  occurrence_type : string option;
  scope : string;
  multi : bool;
  entries : cm_item list;
  sub_open : int;
  sub_xy : float * float;
  sub_focus_first : bool;
  highlighted : cm_highlight option;
  tag : (string * int * bool) option;
  ref_target : (string * string) option;
  link_target : string option;
  math_tex : string option;
}
type preview_content = {
  pc_title : string;
  pc_page : Model.page option;
  pc_root_uuid : string option;
  pc_blocks : Model.block list;
  pc_ref_counts : (string * int) list option;
}
type pv = { pv_rect : float * float * float * float; pv_content : preview_content; }
type view = { ac : ac option; cm : cm option; pv : pv option; }
type t = {
  vs : view Signal.state;
  gen : int ref;
  pending_embed : (ac -> unit) option ref;
  session : int ref;
  cm_epoch : int ref;
  cm_space_epoch : int option ref;
  cache_repo : string option ref;
  mutable slash_values : [ `Idle | `Loading | `Ready of (Wire.t list * Wire.t list) ];
  mutable page_titles_state : [ `Idle | `Loading of int * int * int | `Ready of int * int ];
  page_exact_titles : (string, unit) Hashtbl.t;
  tag_titles : tag_choice list ref;
  tag_page_class : tag_choice list ref;
  tag_exact_titles : string list ref;
  templates : (string * string) list ref;
}
val active : t option ref
val make : Signal.scheduler -> t
val get : t -> view
val ac_visible : ac option -> bool
val non_cm_popup_signal : unit -> bool Signal.signal option
val ac_open : unit -> bool
val accepts_fullwidth_ref : unit -> bool
val inside : Ui_services.el -> bool
val any_open : unit -> bool
val ac_attached : unit -> bool
val set : t -> view -> unit
val set_ac : t -> ac option -> unit
val set_pv : t -> pv option -> unit
val prepare_context_menu : unit -> unit
val restore_cm_focus : unit -> unit
val invalidate_ac : t -> unit
val close_ac : t -> unit
val dismiss_ac : t -> unit
val close_ac_attached : string -> unit
val close_cm : t -> unit
val highlight_cm : t -> cm_highlight option -> unit
val close_pv : t -> unit
val preview_editor_scope : string -> bool
val suppress_preview_edit_exit : string -> unit
val consume_preview_edit_exit : unit -> bool
val fetch_preview : current:(unit -> bool) -> string -> string -> preview_content option Js.Promise.t
val ac_class_of_kind : ac_kind -> string
val trigger_len_of_kind : ac_kind -> int
val popup_ref_of_kind : ac_kind -> string
val trigger_text_of_kind : ac_kind -> string
val slash_items :
  statuses:Properties_data.W.t list ->
  priorities:Properties_data.W.t list -> has_heading:bool -> ac_item list
val with_headers : bool -> ac_item list -> ac_item list
val filter_slash_matches : String.t -> ac_item list -> ac_item list
type slash_filter = Slash_items of ac_item list | Slash_close
val filter_slash_result : String.t -> ac_item list -> slash_filter
val filter_slash : String.t -> ac_item list -> ac_item list
val nlp_weekdays : (string * int) list
val nlp_date_of : ?now:Dates.t -> string -> Dates.t
val nlp_en_names : string list
val nlp_i18n_key : string -> string
val page_items_for : t -> ac_kind -> string -> ac_item list
val page_item_of_row : ?kind:ac_kind -> int -> Wire.t -> ac_item
val class_titles_of : Wire.t list -> tag_choice list
val measure_ac : ?retries:int -> t -> ac_kind -> unit
val position_ac : t -> ac -> unit
val ac_update : t -> ac -> String.t -> unit
val open_ac :
  ?auuid:string ->
  ?tpos:int ->
  ?autopair:bool ->
  ?query:String.t ->
  ?replaced_source:string -> ?tag_ref:bool -> t -> ac_kind -> unit
val query_closed : ac -> string -> bool
val emoji_trigger_at : Edit_model.units -> string -> int -> bool
type page_ref_range = { start_off : int; end_off : int; }
val page_reference_at : Edit_model.t -> int -> page_ref_range option
val on_model_input :
  ?before:Edit_model.t -> ?typing:bool -> deleted:bool -> string -> unit
val detail_obj : (string * Json.t) list -> Json.t
val insert_text : ac -> string -> int -> unit
val apply_tag :
  t -> ac -> existing:tag_choice option -> inline:bool -> string -> unit
val apply_template : t -> ac -> string -> unit
val run_query : t -> ac -> advanced:bool -> unit
exception Unsupported_configured_input
val configured_steps :
  ?at_block_start:bool ->
  Wire.t -> (Edit_model.t -> Edit_model.t) list option
type configured_effect =
    Configured_property of Wire.t * Wire.t
  | Configured_nested_property of Wire.t * Wire.t * Wire.t
  | Configured_closed_value of string * Wire.t
  | Configured_heading of Wire.t
  | Configured_own_list of bool
  | Configured_children_list
type configured_ui =
    Configured_new_property of string option
  | Configured_date_picker
  | Configured_link_form of bool
type configured_checkpoint = {
  configured_uuid : string;
  configured_caret : int;
  configured_editor : Editor_state.editing;
  configured_repo : string;
  configured_route : Model.route;
  configured_input_seq : int;
  configured_popup_session : int ref;
  configured_popup_generation : int;
  configured_lease : unit -> bool;
}
val configured_checkpoint_current : configured_checkpoint -> bool
type configured_ui_entry =
    configured_checkpoint -> current:(unit -> bool) -> configured_ui -> bool
val install_configured_ui : configured_ui_entry -> unit
type configured_terminal =
    Configured_search of ac_kind
  | Configured_exit
  | Configured_ui of configured_ui
type configured_step =
    Configured_models of (Edit_model.t -> Edit_model.t) list
  | Configured_effect of configured_effect
  | Configured_terminal of configured_terminal
val configured_program :
  ?at_block_start:bool -> Wire.t -> configured_step list option
val run_configured :
  t ->
  ac ->
  unsupported:(unit -> unit) -> configured_step list -> unit Js.Promise.t
type command_ticket = {
  ticket_current : unit -> bool;
  ticket_execute :
    unsupported:(unit -> unit) -> configured_step list -> unit Js.Promise.t;
  ticket_services : Plugin_broker.services;
  ticket_reads : Plugin_broker.read_services;
  ticket_writes : Plugin_broker.write_services;
  ticket_handle : Plugin_protocol.command_handle;
  ticket_at_start : bool;
  mutable ticket_consumed : bool;
}
val apply_item : t -> ac -> meta:bool -> ac_item -> unit
val apply_index : t -> int -> unit
val ac_keydown : t -> Ui_services.ev -> bool
val ac_mousemove : t -> Ui_services.el -> unit
val colors : string list
val color_hex : string -> string
val anchor_above : float -> float -> bool
val anchor_at_point : x:'a -> y:'b -> 'a * 'b * 'b
val icon_of_cmd : string -> string
val open_cm :
  ?allow_cut:bool ->
  ?allow_delete:bool ->
  ?occurrence_id:string option ->
  ?occurrence_type:string option ->
  ?keyboard:bool ->
  t ->
  scope:string ->
  ax:float ->
  atop:float -> abot:float -> block_id:string -> multi:bool -> unit
val open_cm_edit :
  ?math_tex:string ->
  ?keyboard:bool ->
  t ->
  scope:string ->
  ax:float -> atop:float -> abot:float -> block_id:string -> unit
val open_cm_read :
  t ->
  scope:string ->
  ax:float -> atop:float -> abot:float -> block_id:string -> unit
val open_cm_link_block :
  t ->
  scope:string ->
  ax:float -> atop:float -> abot:float -> block_id:string -> unit
val open_cm_link :
  t ->
  scope:string ->
  ax:float ->
  atop:float ->
  abot:float ->
  block_id:string ->
  target:string ->
  unit
val open_cm_tag :
  t ->
  scope:string ->
  ax:float ->
  atop:float ->
  abot:float ->
  block_id:string ->
  tag_uuid:string -> tag_id:int -> tag_title:string -> priv:bool -> unit
val open_cm_property_ref :
  t ->
  scope:string ->
  ax:float ->
  atop:float -> abot:float -> ref_uuid:string -> ref_title:string -> unit
val open_cm_sub : t -> index:int -> x:float -> y:float -> unit
val close_cm_sub : ?restore_trigger:bool -> t -> unit
val arm_cm_sub_focus : t -> unit
val disarm_cm_sub_focus : t -> unit
val cm_sub_at : t -> int -> cm_sub option
val run_cm_item : t -> string -> unit
val run_cm_color : t -> string -> unit
val run_cm_heading : t -> string -> unit
val run_portable_command : t -> ac -> Plugin_protocol.command_handle -> (unit, Plugin_protocol.error) result Ui_task.t
val prepare_command : t -> ac -> Plugin_protocol.command_handle -> (command_ticket, Plugin_protocol.error) result
val invoke_command : command_ticket -> (unit, Plugin_protocol.error) result Ui_task.t
val execute_command : command_ticket -> Plugin_protocol.program -> (unit, Plugin_protocol.error) result Ui_task.t
