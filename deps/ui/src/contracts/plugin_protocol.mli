type plugin_id
type callback_id
type command_descriptor
type chrome_kind = Chrome_toolbar | Chrome_shortcut | Chrome_command_palette | Chrome_block_context_menu
type chrome_descriptor
type command_handle
type editing_context
type entity
type page_result
type query
type property_ident
type program

type identity = Entity_id of int | Uuid of string | Page_name of string
type sibling_direction = Previous_sibling | Next_sibling
type insertion_position = First_child | Last_child | Before | After
type insert_options
type property_key
type property_ref
type property_value = Text_value of string | Number_value of float | Checkbox_value of bool
type property_patch = (property_ref * property_value option) list
type property_set
type batch_block
type page_edge = Prepend | Append
type move_position = Move_before | Move_after | Move_into
type schema_read =
  | All_tags | All_properties | Tags_by_name of string
  | Find_tag of identity | Tag_objects of identity | Find_property of string
type property_schema = {
  property_type : string option;
  cardinality : string option;
  hide : bool option;
  public : bool option;
}
type mutation =
  | Create_tag of string * string option * (property_key * property_schema) list
  | Block_tag of identity * identity * bool
  | Tag_extends of identity * identity * bool
  | Tag_property of identity * identity * bool
  | Property_classes of identity * identity list
  | Property_choices of identity * identity list
  | Define_property of property_key * property_schema * string option
  | Delete_property of property_key
  | Assign_property of {
      target : identity;
      key : property_ref;
      values : property_value list;
      reset : bool;
      entity_id : bool;
    }
  | Insert_block of identity * string * insert_options
  | Patch_block_properties of identity * property_patch
  | Create_block_with_properties of identity * string * insert_options * property_set
  | Insert_batch_blocks of identity * batch_block list * insertion_position
  | Insert_page_block of identity * string * page_edge * property_set
  | Update_block of identity * string * property_patch
  | Upsert_block_property of identity * property_ref * property_value
  | Remove_block_property of identity * property_ref
  | Remove_block of identity
  | Move_block of identity * identity * move_position
  | Create_page of string * string option
  | Rename_page of identity * string
  | Delete_page of identity
type log_level = Log_debug | Log_info | Log_warn | Log_error
type settings_type = Settings_boolean | Settings_number | Settings_string | Settings_enum of string list
type settings_entry
type surface_chrome = Framed | Frameless
type surface_kind = Popup_surface | Pane_surface | Sidebar_surface | Sidebar_widget | Review_widget
type surface_descriptor
type network_capability =
  { network_domains : string list
  ; network_private : bool
  }
type local_services = { commands : string list; sockets : string list; imports : string list; exports : string list; source_hash : string option }
type channel_target = Command of string * string list | Socket of string | Interval of int
type capability = Editor_read | Editor_command | Graph_read | Db_query | Graph_write | Assets | Network of network_capability | Local_services of local_services
type asset_encoding = Asset_utf8 | Asset_base64
type network_request =
  { network_url : string
  ; network_method : string
  ; network_headers : (string * string) list
  ; network_body : string option
  ; network_host : string
  }
type network_response =
  { network_status : int
  ; network_response_headers : (string * string) list
  ; network_response_body : string
  }
type popup_anchor =
  { anchor_x : float
  ; anchor_y : float
  ; anchor_width : float
  ; anchor_height : float
  }
type context_menu_tone =
  | Context_menu_default
  | Context_menu_destructive
type context_menu_item =
  | Context_menu_action of {
      id : string;
      label : string;
      icon : string option;
      shortcut : string option;
      tone : context_menu_tone;
      disabled : bool;
    }
  | Context_menu_separator
type context_menu_request = {
  menu_x : float;
  menu_y : float;
  menu_items : context_menu_item list;
  menu_on_select : int;
  menu_on_dismiss : int option;
}
type event_kind = Event_query_changed | Event_workspace_changed | Event_settings_changed | Event_theme_changed | Event_graph_changed | Event_key | Event_network | Event_channel | Event_link_hover | Event_macro_render | Event_db_changed | Event_external_model
type navigation_target =
  | Navigate_page of identity
  | Navigate_block of identity
  | Navigate_journal of string
type bullet_threading_config =
  { threading_enabled : bool
  ; threading_width : float option
  ; threading_color : string option
  }

type workspace_slot = [ `Column_layout | `Layout | `Sidebar | `Tab | `Answer_footer ]

type request =
  | Get_editing_context
  | Get_plugin_info
  | Get_editing_state
  | Get_current_block
  | Get_current_page
  | Get_block of identity
  | Get_block_tree of identity
  | Get_page of identity
  | Get_page_linked_references of identity
  | Get_sibling_block of sibling_direction * identity
  | Get_current_page_blocks_tree
  | Get_selected_blocks
  | Get_block_property of identity * property_ident
  | Get_page_properties of identity
  | Get_today_page
  | Get_all_pages
  | Get_block_properties of identity
  | Get_page_blocks_tree of identity
  | Get_block_children of identity
  | Schema_read of schema_read
  | Mutate of mutation
  | Query_window of int * int * int * query
  | Release_window of int
  | Datascript_query of query
  | Simple_query of query
  | Log of log_level * string
  | Register_editor_command of command_descriptor * callback_id
  | Allocate_callback of callback_id
  | Register_surface of surface_descriptor
  | Set_ui_tree of string * Json.t
  | Set_surface_visible of string * bool
  | Export_surface_png of string * string
  | Export_surface_svg of string * string
  | Set_bullet_threading of bullet_threading_config
  | Register_settings_schema of settings_entry list
  | Get_settings
  | Update_setting of string * Json.t
  | Navigate of navigation_target
  | Navigate_backward
  | Navigate_forward
  | Get_host_info
  | Workspace_request of string * string * string
  | Register_workspace of workspace_slot * string * callback_id
  | Register_chrome of chrome_descriptor * callback_id
  | Subscribe_event of event_kind * callback_id
  | Write_asset of string * asset_encoding * string
  | Read_asset of string
  | List_assets of string
  | Delete_asset of string
  | Network_fetch of network_request
  | Network_fetch_stream of network_request
  | Network_cancel_stream of int
  | Channel_open of channel_target
  | Terminal_open of string * string list
  | Service_call of string * Json.t
  | Channel_exec of string * string list
  | Channel_write of int * bool * string
  | Channel_close of int
  | Set_surface_anchor of string * popup_anchor option
  | Write_clipboard_text of string
  | Show_toast of string * string
  | Show_context_menu of context_menu_request
type reply =
  | Editing_context of editing_context
  | Plugin_info of {
      info_plugin : plugin_id;
      info_capabilities : capability list;
      workspace_open_pane : bool;
    }
  | Editing_state of editing_context option
  | Block of entity option
  | Page of entity option
  | Page_linked_references of (entity * entity list) list option
  | Current_page of page_result
  | Query_result of Json.t
  | Entity_list of entity list
  | Property_value of Json.t
  | Page_properties of Json.t
  | Logged
  | Editor_command_registered
  | Callback_allocated of int
  | Surface_registered
  | Ui_tree_updated
  | Surface_exported
  | Settings_schema_registered
  | Settings of Json.t
  | Setting_updated
  | Navigation_accepted
  | Host_info of Json.t
  | Chrome_registered
  | Workspace_registered
  | Event_subscribed
  | Properties of Json.t
  | Mutation_applied
  | Block_created of string
  | Blocks_created of string list
  | Blocks of entity list
  | Page_renamed
  | Asset_written
  | Asset_data of Json.t
  | Asset_entries of Json.t
  | Asset_deleted
  | Network_response of network_response
  | Network_stream_started of int
  | Context_menu_shown
type action = Insert_text of string | Replace_block of string | Show_date_picker | Exit_editing
type error =
  | Invalid_request
  | Unsupported
  | Permission_denied
  | Stale_context
  | Cancelled
  | Resource_limit
  | Runtime_failure

val max_message_bytes : int
val max_string_bytes : int
val max_nodes : int
val max_depth : int
val ui_max_message_bytes : int
val ui_max_string_bytes : int
val ui_max_nodes : int
val ui_max_depth : int
val max_calls : int
val max_activation_calls : int
val max_callback_slots : int
val max_context_menu_items : int

type wire_budget = Rpc_budget | Ui_tree_budget

type host_method = {
  host_method_name : string;
  host_method_operation : int;
  host_method_arguments : int;
  host_method_callback_argument : int;
  host_method_entry_only : bool;
  host_method_budget : wire_budget;
}
val host_methods : host_method list
val host_method_operation : string -> int
val max_network_url_bytes : int
val max_network_header_count : int
val max_network_header_name_bytes : int
val max_network_header_value_bytes : int
val max_network_response_headers_bytes : int
val max_network_body_bytes : int
val max_network_response_body_bytes : int
val max_network_stream_chunk_bytes : int
val max_network_stream_bytes : int
val network_fetch_timeout_ms : int
val network_stream_timeout_ms : int
val text_bytes : string -> (int, error) result
val fits_bytes : int -> string -> bool
val valid_socket_url : string -> bool
val valid_service_method : string -> bool
val valid_command : string -> bool
val valid_utf8 : string -> bool
val utf8_byte_length : string -> int
val network_url_host : string -> string option
val valid_network_domain : string -> bool
val network_domain_matches : string -> string -> bool
val network_private_host : string -> bool
val validate_network_request : network_request -> (unit, error) result
val decode_network_request : Json.t -> (network_request, error) result
val network_headers_value : (string * string) list -> Json.t
val network_response_value : network_response -> Json.t
val validate_value : Json.t -> (unit, error) result
val validate_ui_value : Json.t -> (unit, error) result
val plugin_id : string -> (plugin_id, error) result
val plugin_id_value : plugin_id -> string
val callback_id : owner:int -> callback_id
val command_callback_id : owner:int -> slot:int -> (callback_id, error) result
val callback_slot : callback_id -> int
val layout_token : callback_id -> string
val command_descriptor : Json.t -> (command_descriptor, error) result
val chrome_descriptor : Json.t -> (chrome_descriptor, error) result
val chrome_key : chrome_descriptor -> string
val chrome_kind_name : chrome_kind -> string
val chrome_kind_of : chrome_descriptor -> chrome_kind
val chrome_label_of : chrome_descriptor -> string
val chrome_binding_of : chrome_descriptor -> string option
val chrome_icon_of : chrome_descriptor -> string option
val chrome_text_of : chrome_descriptor -> string option
val chrome_flip_of : chrome_descriptor -> bool
val command_key : command_descriptor -> string
val command_label : command_descriptor -> string
val command_handle : id:plugin_id -> generation:int -> command_descriptor -> command_handle
val command_plugin : command_handle -> plugin_id
val command_generation : command_handle -> int
val command_metadata : command_handle -> command_descriptor
val valid_surface_key : string -> bool
val valid_asset_path : string -> bool
val valid_asset_dir : string -> bool
val max_asset_bytes : int
val surface_descriptor : Json.t -> (surface_descriptor, error) result
val surface_instance_slot : surface_descriptor -> int option
val surface_event : surface_descriptor -> slot:int -> args:Json.t -> int * Json.t
val surface_pane_dispatcher : surface_descriptor -> int option
val surface_observes_frame : surface_descriptor -> bool
val surface_opening : surface_descriptor -> (string * int) option
val surface_agent_open : surface_descriptor -> bool
val open_pane : surface_descriptor -> leaf:int -> token:int -> surface_descriptor
val surface_kind : surface_descriptor -> surface_kind
val surface_key : surface_descriptor -> string
val surface_chrome_of : surface_descriptor -> surface_chrome
val surface_width_of : surface_descriptor -> float option
val surface_height_of : surface_descriptor -> float option
val surface_title : surface_descriptor -> string
val settings_key : settings_entry -> string
val settings_title : settings_entry -> string
val settings_type_of : settings_entry -> settings_type
val settings_default : settings_entry -> Json.t option
val valid_setting_value : settings_entry -> Json.t -> bool
val owns_callback : owner:int -> callback_id -> bool
val editing_context : block_uuid:string -> text:string -> (editing_context, error) result
val entity : Json.t -> (entity, error) result
val page_result : Json.t -> (page_result, error) result
val query : text:string -> inputs:Json.t array -> (query, error) result
val query_text : query -> string
val query_inputs : query -> Json.t array
val property_ident : string -> (property_ident, error) result
val property_ident_value : property_ident -> string
val event_kind_of_string : string -> (event_kind, error) result
val decode_request : operation:int -> Json.t -> (request, error) result
val insert_options : Json.t -> (insert_options, error) result
val insertion_position : insert_options -> insertion_position
val custom_uuid : insert_options -> string option
val auto_ordered_list : insert_options -> bool
val property_key : string -> (property_key, error) result
val property_key_value : property_key -> string
val property_ref : string -> (property_ref, error) result
val property_ref_value : property_ref -> string
val property_set : Json.t -> (property_set, error) result
val property_set_entries : property_set -> (property_ref * property_value) list
val batch_blocks : Json.t -> (batch_block list, error) result
val batch_options : Json.t -> (insertion_position, error) result
val batch_content : batch_block -> string
val batch_properties : batch_block -> property_set
val batch_children : batch_block -> batch_block list
val reply_value : reply -> Json.t
val program : action list -> (program, error) result
val decode_program : Json.t -> (program, error) result
val actions : program -> action list
val error_name : error -> string
val error_of_code : int -> error
