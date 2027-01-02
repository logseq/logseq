type portable_surface = {
  surface_id : string;
  surface_descriptor : Plugin_protocol.surface_descriptor;
  surface_tree : Plugin_ui.node option;
  surface_failed : bool;
}
val retry_pane : id:string -> key:string -> unit
val workspace_changed : unit -> unit
val sync_panes : repo:string option -> (string * int * bool) list Lazy.t -> unit
val portable_surfaces : unit -> portable_surface list
val invoke_surface_event :
  ?writes:Plugin_broker.write_services ->
  id:string ->
  slot:int ->
  args:Json.t ->
  Plugin_broker.services ->
  Plugin_broker.read_services -> ('a, Plugin_protocol.error) result Ui_task.t
type portable_chrome_item = {
  chrome_plugin_id : string;
  chrome_descriptor : Plugin_protocol.chrome_descriptor;
}
val set_toolbar_limit : int -> unit
val toolbar_groups : unit -> portable_chrome_item list * portable_chrome_item list
val portable_chrome_items : unit -> portable_chrome_item list
type portable_plugin_info = {
  info_id : string;
  info_settings : (Plugin_protocol.settings_entry * Json.t) list;
  info_alive : bool;
  info_error : Plugin_protocol.error option;
}
val portable_plugin_infos : unit -> portable_plugin_info list
val write_portable_setting : id:'a -> 'b -> 'c -> bool
val invoke_chrome_toolbar : id:string -> key:string -> unit
val invoke_chrome_toolbar_click : id:string -> key:string -> unit
val invoke_chrome_block_context :
  id:string ->
  key:string ->
  ?occurrence_id:'a option -> ?occurrence_type:'b option -> string -> unit
val fire_shortcut_chord : string -> bool
val portable_commands : unit -> Plugin_protocol.command_handle list
val command_pending : unit -> bool
val command_current : Plugin_protocol.command_handle -> bool
val invoke_command :
  ?writes:Plugin_broker.write_services ->
  Plugin_protocol.command_handle ->
  Plugin_broker.services ->
  Plugin_broker.read_services -> ('a, Plugin_protocol.error) result Ui_task.t
external new_ee3 : unit -> Js.Json.t = "EventEmitter3"
  [@@mel.new] [@@mel.scope "window"]
external getf : Js.Json.t -> string -> Js.Json.t = "" [@@mel.get_index]
val meth : Js.Json.t -> string -> Js.Json.t array -> Js.Json.t
val jstr : Js.Json.t -> string -> string
val jstr_ : string -> Js.Json.t
val jbool : Js.Json.t -> string -> bool
val clear_plugin_logs : string -> unit
val plugin_logs : string -> Js.Json.t list
val watch_plugin_logs :
  scope:Signal.scope -> string -> (unit -> unit) -> unit
val has_installed_plugins : unit -> bool
val json_pretty : Js.Json.t -> string
type ui_item = { it_pid : string; it_type : string; it_opts : Js.Json.t; }
module Dirty :
  sig
    val st : int Signal.state option ref
    val mount : Lui_ui.ui_context -> int -> unit
    val get_or_init : Signal.scheduler -> int -> int Signal.state
    val ready : unit -> bool
    val state : unit -> int Signal.state
    val value : unit -> int
    val signal : unit -> int Signal.signal
    val set : (int -> int) -> unit
  end
module Popup_visible :
  sig
    val st : (string * string * string option) option Signal.state option ref
    val mount :
      Lui_ui.ui_context -> (string * string * string option) option -> unit
    val get_or_init :
      Signal.scheduler ->
      (string * string * string option) option ->
      (string * string * string option) option Signal.state
    val ready : unit -> bool
    val state : unit -> (string * string * string option) option Signal.state
    val value : unit -> (string * string * string option) option
    val signal :
      unit -> (string * string * string option) option Signal.signal
    val set :
      ((string * string * string option) option ->
       (string * string * string option) option) ->
      unit
  end
val popup_visible_value :
  Signal.scheduler -> (string * string * string option) option Signal.signal
val close_popup : unit -> unit
type active_context_menu = {
  menu_epoch : int;
  menu_plugin_id : string;
  menu_request : Plugin_protocol.context_menu_request;
}
val context_menu_value :
  Signal.scheduler -> active_context_menu option Signal.signal
val select_context_menu : epoch:int -> id:string -> unit
val dismiss_context_menu : epoch:int -> unit
val dismiss_context_menu_without_focus : unit -> unit
val install_context_menu_hooks :
  prepare:(unit -> unit) -> restore_focus:(unit -> unit) -> unit
val bullet_threading_value :
  Signal.scheduler -> Plugin_protocol.bullet_threading_config Signal.signal
val popup_anchor_target : string -> string option -> 'a option
val popup_anchor_rect : string -> string -> 'a option
val dirty_signal : Signal.scheduler -> int Signal.state
val dirty_value : Signal.scheduler -> int Signal.signal
val toolbar_items : unit -> ui_item list
val inject_ui : unit -> unit
val inject_toolbar_ui : unit -> unit
val ui_items_of_type : string -> ui_item list
val pid_of_event : Js.Json.t -> string
val save_plugin_json : Js.Json.t -> unit
val track : Js.Json.t -> unit
val toggle_pinned : string -> unit
val set_plugin_disabled : string -> bool -> unit
val plugin_disabled : Js.Json.t -> bool
val marketplace_pkgs :
  ?refresh:bool -> Signal.scheduler -> Js.Json.t Js.Promise.t
val pkg_asset : string -> string -> string
val gh_repo_url : string -> string
type pkg_stat = { stars : int; downloads : int; }
val package_stat : Js.Json.t -> string -> pkg_stat option
val fetch_stats : ?refresh:bool -> unit -> Js.Json.t Js.Promise.t
val supports_auto_updates : bool
val auto_updates : unit -> bool
val set_auto_updates : bool -> unit
type simple_cmd = {
  sc_cmd : Js.Json.t;
  sc_event : string;
  sc_palette : bool;
  sc_type : string;
}
val pending_dialog_tab : string option ref
val call_button_action : Js.Dict.key -> string -> string -> unit
val slash_cmd_tags : unit -> (string * string) list
val exec_simple_command :
  ?args:Js.Json.t -> ?ctx:Js.Json.t Js.Dict.t -> string -> string -> unit
val exec_palette_command : string -> unit
val palette_commands : unit -> Commands_data.cmd list
val exec_slash_command : ?insert:(string -> unit) -> string -> string -> unit
val fire_db_hooks : Wire.t -> unit
val plugin_settings_schema : string -> Js.Json.t list
val installed : Js.Json.t Js.Dict.t
val install_marketplace : Js.Json.t -> unit
val check_or_update : string -> string -> bool -> unit
val open_settings_pid : string option ref
val bump : unit -> unit
val hook_app : string -> Js.Json.t -> Js.Json.t -> unit
val pinned : unit -> string list
val installed_themes : Js.Json.t list ref
val selected_theme : string option ref
val core_select_theme : Js.Json.t -> unit
val slot_id : ui_item -> string
val item_slot : ui_item -> string
val make_asset_url :
  Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t Js.Promise.t
val open_pdf_viewer :
  Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t Js.Promise.t
val fire_route_changed : Model.route -> unit
val select_plugin_theme : string -> unit
val plugin_settings_json : Js.Dict.key -> Js.Json.t
val plugin_set_setting : Js.Dict.key -> string -> Js.Json.t -> unit
val replace_plugin_settings : Js.Dict.key -> Js.Json.t -> unit
val unregister_plugin : string -> unit
val update_version : string -> string option
val diagnostic_plugins : unit -> (Js.Dict.key * string) list
val setup : unit -> unit
val simple_commands_of_type : string -> (string * string * string) list
val fire_theme_mode_changed : string -> unit
val fire_sidebar_visible_changed : bool -> unit
val fire_current_graph_changed : unit -> unit
val api_methods :
  (string *
   (Js.Json.t ->
    Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t Js.Promise.t))
  list
