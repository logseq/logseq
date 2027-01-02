type ui_item = { it_pid : string; it_type : string; it_opts : Js.Json.t; }
val report_unavailable : string -> unit
val getf : Js.Json.t -> string -> Js.Json.t
val jstr : Js.Json.t -> string -> string
val jbool : Js.Json.t -> string -> bool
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
val dirty_signal : Signal.scheduler -> int Signal.signal
val dirty_value : Signal.scheduler -> int Signal.signal
val toolbar_items : unit -> ui_item list
val diagnostic_plugins : unit -> (string * string) list
val slot_id : ui_item -> string
val inject_toolbar_ui : unit -> unit
val pinned : unit -> string list
val toggle_pinned : string -> unit
val slash_cmd_tags : unit -> (string * string) list
val exec_slash_command : ?insert:'a -> 'b -> 'c -> unit
val fire_route_changed : Model.route -> unit
val api_methods :
  (string *
   (Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t Js.Promise.t)) list
val setup : unit -> unit
val jstr_ : string -> Js.Json.t
val meth : 'a -> string -> 'b -> Js.Json.t
val installed : Js.Json.t Js.Dict.t
val bump : unit -> unit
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
val popup_anchor_rect :
  string -> string -> Plugin_protocol.popup_anchor option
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
val marketplace_pkgs :
  ?refresh:bool -> Signal.scheduler -> Js.Json.t Js.Promise.t
val fetch_stats : ?refresh:bool -> unit -> Js.Json.t Js.Promise.t
val call_button_action : 'a -> 'b -> 'c -> unit
val check_or_update : 'a -> 'b -> 'c -> unit
val supports_auto_updates : bool
val auto_updates : unit -> bool
val set_auto_updates : 'a -> unit
val plugin_logs : 'a -> 'b list
val clear_plugin_logs : 'a -> unit
val watch_plugin_logs : scope:'a -> 'b -> 'c -> unit
val update_version : 'a -> 'b option
val plugin_settings_schema : 'a -> Js.Json.t list
val plugin_settings_json : 'a -> Js.Json.t
val plugin_set_setting : 'a -> 'b -> 'c -> unit
val replace_plugin_settings : 'a -> 'b -> unit
val json_pretty : Js.Json.t -> string
val pkg_asset : string -> string -> string
val gh_repo_url : string -> string
type pkg_stat = { stars : int; downloads : int; }
val package_stat : Js.Json.t -> string -> pkg_stat option
val install_marketplace : 'a -> unit
val unregister_plugin : 'a -> unit
val set_plugin_disabled : 'a -> 'b -> unit
val open_settings_pid : string option ref
val pending_dialog_tab : string option ref
val hook_app : string -> Js.Json.t -> Js.Json.t -> unit
val fire_sidebar_visible_changed : bool -> unit
val simple_commands_of_type : string -> (string * string * string) list
val exec_simple_command : ?args:'a -> ?ctx:'b -> string -> string -> unit
val item_slot : ui_item -> string
val ui_items_of_type : string -> ui_item list
val make_asset_url :
  Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t Js.Promise.t
val open_pdf_viewer :
  Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t -> Js.Json.t Js.Promise.t
type read_plugin = Plugin_runner.t
val load_read_plugin :
  id:Plugin_protocol.plugin_id ->
  grants:Plugin_protocol.capability list ->
  source:string -> (Plugin_runner.t, Plugin_protocol.error) result Ui_task.t
val unload_read_plugin : Plugin_runner.t -> unit
type command_plugin = {
  id : string;
  generation : int;
  runner : Plugin_runner.t;
  failed_panes : (string, int) Hashtbl.t;
  pending_reveals : (string, unit ref) Hashtbl.t;
}
val has_packages : (unit -> bool) ref
val has_installed_plugins : unit -> bool
val load_command_plugin :
  renderers:string list ->
  id:Plugin_protocol.plugin_id ->
  grants:Plugin_protocol.capability list ->
  source:string -> (command_plugin, Plugin_protocol.error) result Ui_task.t
val unload_command_plugin : command_plugin -> unit
val fire_theme_mode_changed : string -> unit
val fire_db_hooks : Wire.t -> unit
val portable_commands : unit -> Plugin_protocol.command_handle list
type portable_chrome_item = {
  chrome_plugin_id : string;
  chrome_descriptor : Plugin_protocol.chrome_descriptor;
}
val set_toolbar_limit : int -> unit
val toolbar_groups : unit -> portable_chrome_item list * portable_chrome_item list
val portable_chrome_items : unit -> portable_chrome_item list
val command_current : Plugin_protocol.command_handle -> bool
val invoke_external : id:string -> group:string -> key:string -> payload:string option -> unit
val command_pending : unit -> bool
val invoke_command :
  ?writes:Plugin_broker.write_services ->
  Plugin_protocol.command_handle ->
  Plugin_broker.services ->
  Plugin_broker.read_services ->
  (Plugin_protocol.program, Plugin_protocol.error) result Ui_task.t
type portable_plugin_info = {
  info_id : string;
  info_settings : (Plugin_protocol.settings_entry * Json.t) list;
  info_alive : bool;
  info_error : Plugin_protocol.error option;
}
val portable_plugin_infos : unit -> portable_plugin_info list
val write_portable_setting : id:string -> string -> Json.t -> bool
val popup_anchor_target : string -> string option -> string option
val invoke_chrome_block_context :
  id:string ->
  key:string ->
  ?occurrence_id:string option ->
  ?occurrence_type:string option -> string -> unit
val invoke_chrome_toolbar_click : id:string -> key:string -> unit
val palette_commands : unit -> Commands_data.cmd list
val exec_palette_command : string -> unit
val fire_shortcut_chord : string -> bool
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
  Plugin_broker.read_services ->
  (Plugin_protocol.program, Plugin_protocol.error) result Ui_task.t
val invoke_chrome_toolbar : id:string -> key:string -> unit
