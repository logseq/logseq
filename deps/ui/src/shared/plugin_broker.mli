type t
type session
type invocation
type services = {
  get_editing_context : unit -> (Plugin_protocol.editing_context, Plugin_protocol.error) result Ui_task.t;
  current : unit -> bool;
}
type read_services = {
  editing_state : unit -> (Plugin_protocol.editing_context option, Plugin_protocol.error) result Ui_task.t;
  current_block : unit -> (Plugin_protocol.entity option, Plugin_protocol.error) result Ui_task.t;
  current_page : unit -> (Plugin_protocol.page_result, Plugin_protocol.error) result Ui_task.t;
  get_block : Plugin_protocol.identity -> (Plugin_protocol.entity option, Plugin_protocol.error) result Ui_task.t;
  get_block_tree : Plugin_protocol.identity -> (Plugin_protocol.entity option, Plugin_protocol.error) result Ui_task.t;
  get_page : Plugin_protocol.identity -> (Plugin_protocol.entity option, Plugin_protocol.error) result Ui_task.t;
  page_linked_references : Plugin_protocol.identity ->
    ((Plugin_protocol.entity * Plugin_protocol.entity list) list option, Plugin_protocol.error) result Ui_task.t;
  sibling_block : Plugin_protocol.sibling_direction -> Plugin_protocol.identity ->
    (Plugin_protocol.entity option, Plugin_protocol.error) result Ui_task.t;
  current_page_blocks_tree : unit -> (Plugin_protocol.entity list, Plugin_protocol.error) result Ui_task.t;
  selected_blocks : unit -> (Plugin_protocol.entity list, Plugin_protocol.error) result Ui_task.t;
  block_property : Plugin_protocol.identity -> Plugin_protocol.property_ident ->
    (Json.t, Plugin_protocol.error) result Ui_task.t;
  page_properties : Plugin_protocol.identity -> (Json.t, Plugin_protocol.error) result Ui_task.t;
  today_page : unit -> (Plugin_protocol.entity option, Plugin_protocol.error) result Ui_task.t;
  all_pages : unit -> (Plugin_protocol.entity list, Plugin_protocol.error) result Ui_task.t;
  block_properties : Plugin_protocol.identity -> (Json.t, Plugin_protocol.error) result Ui_task.t;
  page_blocks_tree : Plugin_protocol.identity -> (Plugin_protocol.entity list, Plugin_protocol.error) result Ui_task.t;
  block_children : Plugin_protocol.identity -> (Plugin_protocol.entity list, Plugin_protocol.error) result Ui_task.t;
  query : Plugin_protocol.query -> (Json.t, Plugin_protocol.error) result Ui_task.t;
  schema_read : Plugin_protocol.schema_read -> (Json.t, Plugin_protocol.error) result Ui_task.t;
  simple_query : Plugin_protocol.query -> (Json.t, Plugin_protocol.error) result Ui_task.t;
  log : Plugin_protocol.log_level -> string -> (unit, Plugin_protocol.error) result Ui_task.t;
}
type write_services = {
  apply : check:(unit -> (unit, Plugin_protocol.error) result) -> Plugin_protocol.mutation ->
    (Plugin_protocol.reply, Plugin_protocol.error) result Ui_task.t;
}
type asset_services = {
  asset_read : string -> (Json.t, Plugin_protocol.error) result Ui_task.t;
  asset_write : string -> Plugin_protocol.asset_encoding -> string -> (unit, Plugin_protocol.error) result Ui_task.t;
  asset_list : string -> (string list, Plugin_protocol.error) result Ui_task.t;
  asset_delete : string -> (unit, Plugin_protocol.error) result Ui_task.t;
}
type ui_action_services = {
  clipboard_write_text : string -> (unit, Plugin_protocol.error) result Ui_task.t;
  show_toast : string -> string -> (string, Plugin_protocol.error) result Ui_task.t;
}

type channel_services = {
  channel_open : string -> Plugin_protocol.local_services -> Plugin_protocol.channel_target ->
    (int * (unit -> unit), Plugin_protocol.error) result;
  terminal_open : string -> Plugin_protocol.local_services -> string -> string list ->
    (unit, Plugin_protocol.error) result;
  service_call : timeout_ms:int -> string -> Plugin_protocol.local_services -> string -> Json.t ->
    (Json.t, Plugin_protocol.error) result Ui_task.t;
  channel_exec : string -> Plugin_protocol.local_services -> string -> string list ->
    (Json.t, Plugin_protocol.error) result Ui_task.t;
  channel_write : string -> int -> binary:bool -> string -> (unit, Plugin_protocol.error) result;
  channel_close : string -> int -> bool;
}

type network_services = {
  network_fetch : allow_private:bool -> Plugin_protocol.network_request ->
    (Plugin_protocol.network_response, Plugin_protocol.error) result Ui_task.t;
  network_fetch_stream : Plugin_protocol.plugin_id -> allow_private:bool -> Plugin_protocol.network_request ->
    ((int * (unit -> unit)), Plugin_protocol.error) result Ui_task.t;
  network_cancel_stream : Plugin_protocol.plugin_id -> int -> bool;
}

val create : unit -> t
val open_session : ?renderers:string list -> t -> Plugin_protocol.plugin_id -> Plugin_protocol.capability list -> session
val session_current : t -> session -> bool
val activate_commands : t -> session -> (unit, Plugin_protocol.error) result
val commands : t -> session -> Plugin_protocol.command_descriptor list
val providers : t -> session -> (Plugin_protocol.workspace_slot * (string * Plugin_protocol.callback_id)) list
val chrome : t -> session -> Plugin_protocol.chrome_descriptor list
val settings_snapshot : t -> session -> (Plugin_protocol.settings_entry * Json.t) list
val write_setting_host : t -> session -> string -> Json.t -> (Plugin_protocol.reply, Plugin_protocol.error) result
val events : t -> session -> (Plugin_protocol.event_kind * Plugin_protocol.callback_id) list
val clear_events : t -> session -> unit
val chrome_callback : t -> session -> key:string -> (Plugin_protocol.callback_id, Plugin_protocol.error) result
val command_callback : t -> session -> key:string ->
  (Plugin_protocol.callback_id, Plugin_protocol.error) result
val begin_invocation : ?reads:read_services -> ?writes:write_services -> t -> session -> services -> invocation
val check : t -> session -> invocation -> (unit, Plugin_protocol.error) result
val dispatch : t -> session -> invocation -> Plugin_protocol.request ->
  (Plugin_protocol.reply, Plugin_protocol.error) result Ui_task.t
val get_sibling_block : t -> session -> invocation ->
  direction:Plugin_protocol.sibling_direction -> Plugin_protocol.identity ->
  (Plugin_protocol.entity option, Plugin_protocol.error) result Ui_task.t
val get_current_page_blocks_tree : t -> session -> invocation ->
  (Plugin_protocol.entity list, Plugin_protocol.error) result Ui_task.t
val get_selected_blocks : t -> session -> invocation ->
  (Plugin_protocol.entity list, Plugin_protocol.error) result Ui_task.t
val get_all_pages : t -> session -> invocation ->
  (Plugin_protocol.entity list, Plugin_protocol.error) result Ui_task.t
val get_block_property : t -> session -> invocation ->
  Plugin_protocol.identity -> Plugin_protocol.property_ident -> (Json.t, Plugin_protocol.error) result Ui_task.t
val get_page_properties : t -> session -> invocation ->
  Plugin_protocol.identity -> (Json.t, Plugin_protocol.error) result Ui_task.t
val get_today_page : t -> session -> invocation ->
  (Plugin_protocol.entity option, Plugin_protocol.error) result Ui_task.t
val get_block_tree : t -> session -> invocation -> Plugin_protocol.identity ->
  (Plugin_protocol.entity option, Plugin_protocol.error) result Ui_task.t
val get_page_linked_references : t -> session -> invocation -> Plugin_protocol.identity ->
  ((Plugin_protocol.entity * Plugin_protocol.entity list) list option, Plugin_protocol.error) result Ui_task.t
val accept_program : t -> session -> invocation -> Plugin_protocol.program ->
  (Plugin_protocol.program, Plugin_protocol.error) result
val surface_change_hook : (unit -> unit) ref
val bullet_threading_hook : (Plugin_protocol.bullet_threading_config -> unit) ref
val surface_visibility_hook : (Plugin_protocol.plugin_id -> string -> bool -> unit) ref
val surface_anchor_hook : (Plugin_protocol.plugin_id -> string -> Plugin_protocol.popup_anchor option -> unit) ref
val context_menu_hook : (Plugin_protocol.plugin_id -> Plugin_protocol.context_menu_request -> (unit, Plugin_protocol.error) result) ref
val macro_change_hook : (unit -> unit) ref
val surface_export_png_hook : (Plugin_protocol.plugin_id -> string -> string -> ((unit -> unit), Plugin_protocol.error) result) ref
val surface_export_svg_hook : (Plugin_protocol.plugin_id -> string -> Plugin_ui.node -> string -> ((unit -> unit), Plugin_protocol.error) result) ref
val settings_event_hook : (Plugin_protocol.plugin_id -> unit) ref
val settings_load_hook : (Plugin_protocol.plugin_id -> (string * Json.t) list) ref
val settings_persist_hook : (Plugin_protocol.plugin_id -> string -> Json.t -> unit) ref
val navigation_hook : (Plugin_protocol.navigation_target -> unit) option ref
val asset_services_hook : (unit -> asset_services option) ref
val channel_services_hook : channel_services option ref
val network_services_hook : (unit -> network_services option) ref
val ui_action_services_hook : (unit -> ui_action_services option) ref
val workspace_hook : (titles:bool -> string -> string -> string ->
  (Json.t, Plugin_protocol.error) result) option ref
val host_info_hook : (unit -> Json.t) option ref
val chrome_wired : bool ref
val sync_panes : t -> session -> repo:string option -> (string * int * bool) list Lazy.t -> (int * string * [ `Open | `Close | `Visibility of bool ]) list
val surfaces : t -> session -> (Plugin_protocol.surface_descriptor * Plugin_ui.node option) list
val surface_tree : t -> session -> key:string -> Plugin_ui.node option
val renderer_owner : string -> string list -> Plugin_protocol.plugin_id option
val renderer_owner_session : string -> string list -> (Plugin_protocol.plugin_id * session) option
val macro_tree_for : Plugin_protocol.plugin_id -> string -> Plugin_ui.node option
val retain_macro_slot : Plugin_protocol.plugin_id -> string -> unit
val release_macro_slot : Plugin_protocol.plugin_id -> string -> unit
val cancel : t -> invocation -> unit
val close_session : t -> session -> unit
