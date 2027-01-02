type plugin_id = string
type callback_id = { owner : int; slot : int }
type command_descriptor = { key : string; label : string }
type chrome_kind = Chrome_toolbar | Chrome_shortcut | Chrome_command_palette | Chrome_block_context_menu
type chrome_descriptor = {
  chrome_kind : chrome_kind;
  chrome_key : string;
  chrome_label : string;
  chrome_binding : string option;
  chrome_icon : string option;
  chrome_text : string option;
  chrome_flip : bool;
}
type command_handle = { plugin : plugin_id; generation : int; descriptor : command_descriptor }
type editing_context = { block_uuid : string; text : string }
type entity = Json.t
type page_result = Json.t
type query = { text : string; inputs : Json.t array }
type property_ident = string
type action = Insert_text of string | Replace_block of string | Show_date_picker | Exit_editing
type program = action list
type identity = Entity_id of int | Uuid of string | Page_name of string
type sibling_direction = Previous_sibling | Next_sibling
type insertion_position = First_child | Last_child | Before | After
type insert_options =
  { position : insertion_position; custom_uuid : string option; auto_ordered_list : bool }
type property_key = string
type property_ref = string
type property_value = Text_value of string | Number_value of float | Checkbox_value of bool
type property_patch = (property_ref * property_value option) list
type property_set = (property_ref * property_value) list
type batch_block = { content : string; properties : property_set; children : batch_block list }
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
type settings_entry = {
  settings_key : string;
  settings_type : settings_type;
  settings_title : string;
  settings_default : Json.t option;
}
type surface_chrome = Framed | Frameless
type surface_kind = Popup_surface | Pane_surface | Sidebar_surface | Sidebar_widget | Review_widget
type surface_descriptor = {
  surface_kind : surface_kind;
  instance_slot : int option;
  (* V2 factories use the same callback for lifecycle and scoped actions.
     Children retain the dispatcher but are never themselves factories. *)
  pane_dispatcher : int option;
  observe_frame : bool;
  opening : (string * int) option;
  agent_open : bool;
  surface_key : string;
  surface_title : string;
  surface_chrome : surface_chrome;
  (* optional popup size as a fraction of the host viewport, in (0, 1].
     Absent means the host default: small anchored popovers for toolbar
     popups. Plugins with canvas-scale content (mindmaps, calendars sized
     by the user rather than by an anchor) request a large surface here —
     the original web plugins opened as near-fullscreen overlays, and a
     300px anchored popover makes them unusable. *)
  surface_width : float option;
  surface_height : float option;
}
type network_capability = {
  network_domains : string list;
  network_private : bool;
}
type local_services = { commands : string list; sockets : string list; imports : string list; exports : string list; source_hash : string option }
type channel_target = Command of string * string list | Socket of string | Interval of int
type capability = Editor_read | Editor_command | Graph_read | Db_query | Graph_write | Assets | Network of network_capability | Local_services of local_services
type asset_encoding = Asset_utf8 | Asset_base64

type network_request = {
  network_url : string;
  network_method : string;
  network_headers : (string * string) list;
  network_body : string option;
  network_host : string;
}
type network_response = {
  network_status : int;
  network_response_headers : (string * string) list;
  network_response_body : string;
}

type navigation_target =
  | Navigate_page of identity
  | Navigate_block of identity
  | Navigate_journal of string
type popup_anchor = {
  anchor_x : float;
  anchor_y : float;
  anchor_width : float;
  anchor_height : float;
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
type error =
  | Invalid_request
  | Unsupported
  | Permission_denied
  | Stale_context
  | Cancelled
  | Resource_limit
  | Runtime_failure

let max_message_bytes = 65536
let max_string_bytes = 32768
let max_nodes = 4096
let max_depth = 16
(* UI tree wire serialization limits for setUiTree. Decoupled from the
   generic RPC limits above because Plugin_ui allows up to 64 nested UI
   nodes and 4096 UI nodes: container nodes add 2 JSON nesting levels
   ({ children: [...] }), canvas nodes add 3 ({ children: [{ child }] }),
   plus the outer [key, tree] tuple and leaf props ({ slot }, inline runs,
   path commands), reaching up to ~198 JSON levels and tens of thousands
   of JSON values. Plugin_ui.decode remains the authoritative validator
   for UI node depth, node count, and schema. *)
let ui_max_message_bytes = 1024 * 1024
let ui_max_string_bytes = 65536
let ui_max_nodes = 65536
let ui_max_depth = 256
let max_calls = 32
(* Per-activation-round host-request budget for the QuickJS stub,
   deliberately decoupled from the per-request mutation complexity cap
   above: one activation round spans a whole microtask chain (register,
   tree pushes, reads, re-renders) and legitimately issues dozens of
   requests. Must match MAX_CALLS in quickjs_stub.c — the stub rejects
   bridge creation otherwise. *)
let max_activation_calls = 256
(* Must match MAX_CALLBACKS in quickjs_stub.c; the C side exports its value
   and the bridge asserts agreement at module initialization. *)
let max_callback_slots = 1024
let max_context_menu_items = 64

(* Single declaration of the JavaScript host surface: method name, wire
   operation, argument count, callback argument position (-1 when none) and
   whether it is only callable from the plugin entry slot. The native stub
   builds its host object from this list, so the JS name table and the
   operation numbers cannot drift from the decoder below. *)
type wire_budget = Rpc_budget | Ui_tree_budget

type host_method = {
  host_method_name : string;
  host_method_operation : int;
  host_method_arguments : int;
  host_method_callback_argument : int;
  host_method_entry_only : bool;
  host_method_budget : wire_budget;
}

let host_method ?(callback_argument = -1) ?(entry_only = false) ?(budget = Rpc_budget) name operation arguments =
  { host_method_name = name
  ; host_method_operation = operation
  ; host_method_arguments = arguments
  ; host_method_callback_argument = callback_argument
  ; host_method_entry_only = entry_only
  ; host_method_budget = budget }

let host_methods = [
  host_method "getEditingContext" 0 0;
  host_method "getPluginInfo" 1 0;
  host_method "getEditingState" 2 0;
  host_method "getCurrentBlock" 3 0;
  host_method "getCurrentPage" 4 0;
  host_method "getBlock" 5 1;
  host_method "getPage" 6 1;
  host_method "datascriptQuery" 7 2;
  host_method "querySimple" 60 1;
  host_method "log" 8 2;
  host_method ~callback_argument:1 ~entry_only:true "registerEditorCommand" 9 2;
  host_method "getSiblingBlock" 10 2;
  host_method "getBlockProperties" 11 1;
  host_method "insertBlock" 12 3;
  host_method "updateBlock" 13 3;
  host_method "upsertBlockProperty" 14 3;
  host_method "removeBlockProperty" 15 2;
  host_method "getPageBlocksTree" 16 1;
  host_method "getBlockChildren" 17 1;
  host_method "removeBlock" 18 1;
  host_method "moveBlock" 19 3;
  host_method "createPage" 20 2;
  host_method "renamePage" 21 2;
  host_method "deletePage" 22 1;
  host_method "getBlockTree" 23 1;
  host_method "getPageLinkedReferences" 24 1;
  host_method "patchBlockProperties" 25 2;
  host_method "createBlockWithProperties" 26 4;
  host_method "getCurrentPageBlocksTree" 27 0;
  host_method "getSelectedBlocks" 28 0;
  host_method "getBlockProperty" 29 2;
  host_method "getPageProperties" 30 1;
  host_method "getTodayPage" 31 0;
  host_method "getAllPages" 32 0;
  host_method "insertBatchBlock" 33 3;
  host_method "insertPageBlock" 34 4;
  host_method ~callback_argument:0 "allocateCallback" 35 1;
  host_method "registerSurface" 36 1;
  host_method ~budget:Ui_tree_budget "setUiTree" 37 2;
  host_method "useSettingsSchema" 38 1;
  host_method "getSettings" 39 0;
  host_method "updateSetting" 40 2;
  host_method "navigate" 41 1;
  host_method "getHostInfo" 43 0;
  host_method "workspace" 66 3;
  host_method "queryWindow" 67 1;
  host_method ~callback_argument:1 "registerChrome" 44 2;
  host_method ~callback_argument:1 "subscribeEvent" 45 2;
  host_method "setSurfaceVisible" 46 2;
  host_method "setBulletThreading" 47 1;
  host_method "navigateBack" 48 0;
  host_method "navigateForward" 49 0;
  host_method "exportSurfacePng" 54 2;
  host_method "exportSurfaceSvg" 55 2;
  host_method "processSpawn" 68 2;
  host_method "socketConnect" 69 1;
  host_method "channelWrite" 70 3;
  host_method "channelClose" 71 1;
  host_method "processExec" 72 2;
  host_method "terminalOpen" 74 2;
  host_method "channelTimer" 73 1;
  host_method "serviceCall" 75 2;
  host_method ~callback_argument:1 ~entry_only:true "provideService" 76 2;
  host_method ~callback_argument:0 ~entry_only:true "onDispose" 77 1;
  host_method "serviceCancelled" 78 0;
  host_method "networkFetch" 56 1;
  host_method "networkFetchStream" 57 1;
  host_method "setSurfaceAnchor" 58 2;
  host_method "networkCancelStream" 59 1;
  host_method "writeClipboardText" 61 1;
  host_method "showToast" 62 2;
  host_method "graphSchema" 63 1;
  host_method "releaseCallbacks" 64 1;
  host_method ~callback_argument:2 ~entry_only:true "registerWorkspaceProvider" 65 3;
  host_method "showContextMenu" 79 1;
]

let host_method_operation name =
  match List.find_opt
          (fun method_ -> method_.host_method_name = name) host_methods with
  | Some method_ -> method_.host_method_operation
  | None -> invalid_arg ("Unknown QuickJS host method: " ^ name)
(* asset payloads bypass the generic message budget: a whiteboard scene
   is a single large JSON document. The cap is on the wire string —
   base64 payloads included — and is deliberately generous; the host
   store applies its own quota. *)
let max_asset_bytes = 8 * 1024 * 1024

(* Network requests stay inside the generic bridge budgets: a text body
   is one string below the 32KiB per-string cap and leaves headroom for
   the URL, method and headers inside the 64KiB message cap. Stream chunks
   are deliberately smaller: every chunk is a separate serialized plugin
   invocation, and large incremental HTML parse units can exceed the
   runtime's per-invocation CPU budget even though they fit the wire.
   The stream total is a host-side cumulative cap because no single bridge
   message sees it. *)
let max_network_url_bytes = 2048
let max_network_header_count = 32
let max_network_header_name_bytes = 64
let max_network_header_value_bytes = 2048
let max_network_response_headers_bytes = 8 * 1024
let max_network_body_bytes = 24 * 1024
let max_network_response_body_bytes = 24 * 1024
let max_network_stream_chunk_bytes = 8 * 1024
let max_network_stream_bytes = 1024 * 1024
let network_fetch_timeout_ms = 8000
let network_stream_timeout_ms = 120000

let ( let* ) = Result.bind

let valid_utf8 text = Result.is_ok (Ui_unicode.of_string text)

let text_bytes text =
  match Ui_unicode.of_string text with
  | Error _ -> Error Invalid_request
  | Ok value -> Ok (Moji.measure Bytes value |> Moji.length_to_int)

let utf8_byte_length text = Result.get_ok (text_bytes text)

let fits_bytes limit text =
  match text_bytes text with Ok n -> n <= limit | Error _ -> false

let network_url_host url =
  let length = String.length url in
  match String.index_opt url ':' with
  | None -> None
  | Some colon ->
      let scheme = String.lowercase_ascii (String.sub url 0 colon) in
      if (scheme <> "http" && scheme <> "https")
         || colon + 2 >= length || url.[colon + 1] <> '/' || url.[colon + 2] <> '/'
      then None
      else
        let authority_start = colon + 3 in
        let stop = ref authority_start in
        while !stop < length && not (String.contains "/?#" url.[!stop]) do
          incr stop
        done;
        let authority = String.sub url authority_start (!stop - authority_start) in
        let valid_authority_char c =
          (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
          || (c >= '0' && c <= '9') || c = '-' || c = '.' || c = '_'
          || c = ':' || c = '[' || c = ']'
        in
        let invalid_authority =
          authority = "" || not (String.for_all valid_authority_char authority)
        in
        if invalid_authority then None
        else
          let host_port =
            if String.length authority > 0 && authority.[0] = '[' then
              match String.index_opt authority ']' with
              | None -> None
              | Some close ->
                  let host = String.sub authority 0 (close + 1) in
                  let rest =
                    String.sub authority (close + 1) (String.length authority - close - 1)
                  in
                  Some (host, rest)
            else
              match String.index_opt authority ':' with
              | None -> Some (authority, "")
              | Some port_colon ->
                  let rec second_colon index =
                    index < String.length authority
                    && (authority.[index] = ':' || second_colon (index + 1))
                  in
                  if second_colon (port_colon + 1) then None
                  else
                    Some
                      ( String.sub authority 0 port_colon
                      , String.sub authority port_colon (String.length authority - port_colon) )
          in
          (match host_port with
           | None -> None
           | Some (host, port_part) ->
              let valid_port =
                port_part = ""
                || (String.length port_part >= 2 && String.length port_part <= 6
                    && port_part.[0] = ':'
                    && String.for_all (fun c -> c >= '0' && c <= '9')
                         (String.sub port_part 1 (String.length port_part - 1))
                    && (match int_of_string_opt (String.sub port_part 1 (String.length port_part - 1)) with
                        | Some port -> port >= 0 && port <= 65535
                        | None -> false))
              in
              let host = String.lowercase_ascii host in
              if valid_port && host <> "" && String.length host <= 253 then Some host else None)

let valid_network_domain domain =
  let domain = String.lowercase_ascii domain in
  if domain = "*" then true
  else
    let wildcard, body =
      if String.length domain > 2 && String.sub domain 0 2 = "*."
      then (true, String.sub domain 2 (String.length domain - 2))
      else (false, domain)
    in
    let valid_char c =
      (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
      || c = '-' || c = '.' || c = '_' || c = ':' || c = '[' || c = ']'
    in
    String.length body >= 1 && String.length body <= 253
    && String.for_all valid_char body
    && not (String.contains body '*')
    && (not wildcard || String.contains body '.')

let network_domain_matches pattern host =
  let pattern = String.lowercase_ascii pattern in
  let host = String.lowercase_ascii host in
  if pattern = "*" || pattern = host then true
  else if String.length pattern > 2 && String.sub pattern 0 2 = "*." then
    let suffix = String.sub pattern 1 (String.length pattern - 1) in
    let host_length = String.length host and suffix_length = String.length suffix in
    host_length > suffix_length
    && String.sub host (host_length - suffix_length) suffix_length = suffix
  else false

(* Private-network classification is deliberately syntactic and total: it
   recognizes literal IPv4/IPv6 forms (including inet_aton-style shortened
   IPv4 forms accepted by socket libraries) plus obviously local hostnames.
   It does not resolve DNS; see the network-capability design document for
   that v1 limitation. *)
let parse_ipv4_number text =
  let length = String.length text in
  if length = 0 then None
  else
    let base, start =
      if length > 2 && text.[0] = '0' && (text.[1] = 'x' || text.[1] = 'X') then (16, 2)
      else if length > 1 && text.[0] = '0' then (8, 1)
      else (10, 0)
    in
    let digit_value c =
      if c >= '0' && c <= '9' then Char.code c - Char.code '0'
      else if c >= 'a' && c <= 'f' then 10 + Char.code c - Char.code 'a'
      else if c >= 'A' && c <= 'F' then 10 + Char.code c - Char.code 'A'
      else -1
    in
    let max_value = 0xffffffffL in
    let base64 = Int64.of_int base in
    let rec loop index value =
      if index = length then Some value
      else
        let digit = digit_value text.[index] in
        if digit < 0 || digit >= base then None
        else
          let value = Int64.add (Int64.mul value base64) (Int64.of_int digit) in
          if Int64.compare value max_value > 0 then None else loop (index + 1) value
    in
    if start >= length then None else loop start 0L

let parse_ipv4_address host =
  let parts = String.split_on_char '.' host in
  if List.exists (fun part -> part = "") parts then None
  else
    let values =
      List.fold_left
        (fun acc part ->
          match acc, parse_ipv4_number part with
          | Some values, Some value -> Some (value :: values)
          | _ -> None)
        (Some []) parts
    in
    let byte value = Int64.compare value 0xffL <= 0 in
    let short16 value = Int64.compare value 0xffffL <= 0 in
    let short24 value = Int64.compare value 0xffffffL <= 0 in
    let compose a b c d =
      Int64.logor
        (Int64.shift_left a 24)
        (Int64.logor (Int64.shift_left b 16) (Int64.logor (Int64.shift_left c 8) d))
    in
    match Option.map List.rev values with
    | Some [ a; b; c; d ] when byte a && byte b && byte c && byte d -> Some (compose a b c d)
    | Some [ a; b; c ] when byte a && byte b && short16 c ->
        Some (compose a b (Int64.logand (Int64.shift_right_logical c 8) 0xffL) (Int64.logand c 0xffL))
    | Some [ a; b ] when byte a && short24 b ->
        Some
          (compose a
             (Int64.logand (Int64.shift_right_logical b 16) 0xffL)
             (Int64.logand (Int64.shift_right_logical b 8) 0xffL)
             (Int64.logand b 0xffL))
    | Some [ a ] -> Some a
    | _ -> None

let private_ipv4_address value =
  let byte_at shift = Int64.to_int (Int64.logand (Int64.shift_right_logical value shift) 0xffL) in
  let a = byte_at 24 in
  let b = byte_at 16 in
  a = 0 || a = 10 || a = 127
  || (a = 169 && b = 254)
  || (a = 172 && b >= 16 && b <= 31)
  || (a = 192 && b = 168)
  || (a = 100 && b >= 64 && b <= 127)

let parse_hex_group text =
  let length = String.length text in
  if length < 1 || length > 4 then None
  else
    let rec loop index value =
      if index = length then Some value
      else
        let c = text.[index] in
        let digit =
          if c >= '0' && c <= '9' then Char.code c - Char.code '0'
          else if c >= 'a' && c <= 'f' then 10 + Char.code c - Char.code 'a'
          else if c >= 'A' && c <= 'F' then 10 + Char.code c - Char.code 'A'
          else -1
        in
        if digit < 0 then None else loop (index + 1) ((value lsl 4) lor digit)
    in
    loop 0 0

let parse_ipv6_side side =
  if side = "" then Some []
  else
    let parts = String.split_on_char ':' side in
    if List.exists (fun part -> part = "") parts then None
    else
      let rec loop acc = function
        | [] -> Some (List.rev acc)
        | [last] when String.contains last '.' -> (
            match parse_ipv4_address last with
            | None -> None
            | Some value -> Some
                (List.rev
                   (Int64.to_int (Int64.logand value 0xffffL)
                    :: Int64.to_int (Int64.logand (Int64.shift_right_logical value 16) 0xffffL)
                    :: acc)))
        | part :: rest ->
            if String.contains part '.' then None
            else
              match parse_hex_group part with
              | None -> None
              | Some group -> loop (group :: acc) rest
      in
      loop [] parts

let find_double_colon host =
  let length = String.length host in
  let rec loop index =
    if index + 1 >= length then None
    else if host.[index] = ':' && host.[index + 1] = ':' then Some index
    else loop (index + 1)
  in
  loop 0

let parse_ipv6_address host =
  let host =
    if String.length host >= 2 && host.[0] = '[' && host.[String.length host - 1] = ']'
    then String.sub host 1 (String.length host - 2)
    else host
  in
  if not (String.contains host ':') then None
  else
    match find_double_colon host with
    | Some index ->
        let left = String.sub host 0 index in
        let right = String.sub host (index + 2) (String.length host - index - 2) in
        (match parse_ipv6_side left, parse_ipv6_side right with
         | Some left_groups, Some right_groups ->
             let count = List.length left_groups + List.length right_groups in
             if count >= 8 then None
             else Some (left_groups @ List.init (8 - count) (fun _ -> 0) @ right_groups)
         | _ -> None)
    | None -> (
        match parse_ipv6_side host with
        | Some groups when List.length groups = 8 -> Some groups
        | _ -> None)

let private_ipv6_address groups =
  match groups with
  | [ a0; a1; a2; a3; a4; a5; a6; a7 ] ->
      let embedded_ipv4 =
        Int64.logor (Int64.shift_left (Int64.of_int a6) 16) (Int64.of_int a7)
      in
      (a0 = 0 && a1 = 0 && a2 = 0 && a3 = 0 && a4 = 0 && a5 = 0 && a6 = 0 && a7 = 0)
      || (a0 = 0 && a1 = 0 && a2 = 0 && a3 = 0 && a4 = 0 && a5 = 0 && a6 = 0 && a7 = 1)
      || (a0 land 0xffc0) = 0xfe80
      || (a0 land 0xfe00) = 0xfc00
      || (a0 = 0 && a1 = 0 && a2 = 0 && a3 = 0 && a4 = 0 && a5 = 0xffff
          && private_ipv4_address embedded_ipv4)
      || (a0 = 0 && a1 = 0 && a2 = 0 && a3 = 0 && a4 = 0 && a5 = 0
          && private_ipv4_address embedded_ipv4)
      || (a0 = 0x0064 && a1 = 0xff9b && a2 = 0 && a3 = 0 && a4 = 0 && a5 = 0
          && private_ipv4_address embedded_ipv4)
  | _ -> true

let host_has_suffix host suffix =
  let host_length = String.length host and suffix_length = String.length suffix in
  host = suffix
  || (host_length > suffix_length + 1
      && String.sub host (host_length - suffix_length) suffix_length = suffix
      && host.[host_length - suffix_length - 1] = '.')

let network_private_host host =
  let host = String.lowercase_ascii host in
  let host =
    if String.length host > 1 && host.[String.length host - 1] = '.'
    then String.sub host 0 (String.length host - 1)
    else host
  in
  if host = "" then true
  else
    match parse_ipv4_address host with
    | Some value -> private_ipv4_address value
    | None -> (
        match parse_ipv6_address host with
        | Some groups -> private_ipv6_address groups
        | None ->
            host = "localhost"
            || host_has_suffix host "localhost"
            || host_has_suffix host "local"
            || host_has_suffix host "internal"
            || host_has_suffix host "lan"
            || host_has_suffix host "home.arpa"
            || not (String.contains host '.'))

let valid_network_header_name name =
  String.length name >= 1 && String.length name <= max_network_header_name_bytes
  && String.for_all
       (fun c ->
         (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
         || List.mem c [ '!'; '#'; '$'; '%'; '&'; '\''; '*'; '+'; '-'; '.'; '^'; '_'; '`'; '|'; '~' ])
       name

let valid_network_header_value value =
  fits_bytes max_network_header_value_bytes value
  && not (String.exists (fun c -> Char.code c < 32 || Char.code c = 127) value)

let forbidden_network_header name =
  List.mem (String.lowercase_ascii name)
    [ "host"; "content-length"; "transfer-encoding"; "connection"; "proxy-authorization" ]

let validate_network_request request =
  let method_valid =
    List.mem request.network_method [ "GET"; "POST"; "PUT"; "PATCH"; "DELETE"; "HEAD" ]
  in
  let body_valid =
    match request.network_body with
    | None -> true
    | Some body -> fits_bytes max_network_body_bytes body
  in
  let headers_valid =
    List.length request.network_headers <= max_network_header_count
    && List.for_all
         (fun (name, value) ->
           valid_network_header_name name && valid_network_header_value value
           && not (forbidden_network_header name))
         request.network_headers
    && (let lowercase_names = List.map (fun (name, _) -> String.lowercase_ascii name) request.network_headers in
        List.length (List.sort_uniq String.compare lowercase_names) = List.length lowercase_names)
  in
  let* url_bytes = text_bytes request.network_url in
  if url_bytes > max_network_url_bytes then Error Resource_limit
  else if not method_valid || not headers_valid then Error Invalid_request
  else if not body_valid then Error Resource_limit
  else
    match network_url_host request.network_url with
    | Some host when host = request.network_host -> Ok ()
    | Some _ | None -> Error Invalid_request

let decode_network_request value =
  match value with
  | Json.Object fields ->
      let keys = List.sort_uniq String.compare (List.map fst fields) in
      if not (List.for_all (fun key -> List.mem key [ "url"; "method"; "headers"; "body" ]) keys)
      then Error Invalid_request
      else (
        match Json.get "url" value with
        | Some (Json.String url) -> (
            let method_result =
              match Json.get "method" value with
              | None -> Ok "GET"
              | Some (Json.String meth) -> Ok (String.uppercase_ascii meth)
              | Some _ -> Error Invalid_request
            in
            let headers_result =
              match Json.get "headers" value with
              | None -> Ok []
              | Some (Json.Object headers) ->
                  let rec collect index acc = function
                    | [] -> Ok (List.rev acc)
                    | (name, Json.String header_value) :: rest ->
                        if index >= max_network_header_count then Error Resource_limit
                        else collect (index + 1) ((name, header_value) :: acc) rest
                    | _ -> Error Invalid_request
                  in
                  collect 0 [] headers
              | Some _ -> Error Invalid_request
            in
            let body_result =
              match Json.get "body" value with
              | None -> Ok None
              | Some (Json.String body) -> Ok (Some body)
              | Some _ -> Error Invalid_request
            in
            match method_result, headers_result, body_result with
            | Ok network_method, Ok network_headers, Ok network_body -> (
                match network_url_host url with
                | None -> Error Invalid_request
                | Some network_host ->
                    let request =
                      { network_url = url; network_method; network_headers; network_body; network_host }
                    in
                    Result.map (fun () -> request) (validate_network_request request))
            | Error error, _, _ | _, Error error, _ | _, _, Error error -> Error error)
        | _ -> Error Invalid_request)
  | _ -> Error Invalid_request

let network_headers_value headers =
  let rec merge acc = function
    | [] -> List.rev acc
    | (name, value) :: rest ->
        let key = String.lowercase_ascii name in
        let acc =
          match List.assoc_opt key acc with
          | Some existing -> (key, existing ^ ", " ^ value) :: List.remove_assoc key acc
          | None -> (key, value) :: List.remove_assoc key acc
        in
        merge acc rest
  in
  Json.Object (List.map (fun (name, value) -> name, Json.String value) (merge [] headers))

let network_response_value response =
  Json.Object
    [ "status", Json.Number (float_of_int response.network_status)
    ; "headers", network_headers_value response.network_response_headers
    ; "body", Json.String response.network_response_body
    ]

let validate_value_with ~max_depth ~max_nodes ~max_message_bytes ~max_string_bytes value =
  let nodes = ref 0 and bytes = ref 0 in
  let string text =
    let* size = text_bytes text in
    bytes := !bytes + size;
    if size > max_string_bytes || !bytes > max_message_bytes then
      Error Resource_limit
    else Ok ()
  in
  let rec visit depth value =
    incr nodes;
    bytes := !bytes + 16;
    if depth > max_depth || !nodes > max_nodes || !bytes > max_message_bytes then
      Error Resource_limit
    else match value with
      | Json.Null | Json.Bool _ -> Ok ()
      | Json.Number n -> if Float.is_finite n then Ok () else Error Invalid_request
      | Json.String text -> string text
      | Json.Array values ->
          let rec loop i =
            if i = Array.length values then Ok ()
            else let* () = visit (depth + 1) values.(i) in loop (i + 1)
          in
          if Array.length values > max_nodes then Error Resource_limit else loop 0
      | Json.Object fields ->
          let seen = Hashtbl.create 8 in
          let rec loop = function
            | [] -> Ok ()
            | (key, value) :: rest ->
                if Hashtbl.mem seen key then Error Invalid_request
                else begin
                  Hashtbl.add seen key ();
                  let* () = string key in
                  let* () = visit (depth + 1) value in
                  loop rest
                end
          in
          loop fields
  in
  visit 0 value

let validate_value value =
  validate_value_with ~max_depth ~max_nodes ~max_message_bytes ~max_string_bytes value

let validate_ui_value value =
  validate_value_with
    ~max_depth:ui_max_depth
    ~max_nodes:ui_max_nodes
    ~max_message_bytes:ui_max_message_bytes
    ~max_string_bytes:ui_max_string_bytes
    value

let plugin_id id =
  if String.length id = 0 || String.length id > 128 then Error Invalid_request
  else if String.for_all (function
    | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-' | '_' | '.' -> true
    | _ -> false) id then Ok id
  else Error Invalid_request

let callback_id ~owner = { owner; slot = 0 }
let command_callback_id ~owner ~slot =
  if slot < 1 || slot > max_callback_slots then Error Invalid_request
  else Ok { owner; slot }
let callback_slot callback = callback.slot
let layout_token callback = Printf.sprintf "%d:%d" callback.owner callback.slot
let valid_surface_key key =
  let valid c =
    (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
    || c = '_' || c = '.' || c = '-'
  in
  String.length key >= 1 && String.length key <= 64 && String.for_all valid key

let valid_opening_key key =
  let length = String.length key in
  length >= 2 && length <= 20 && key.[0] = ':' && key.[1] <> '0' &&
  String.for_all (function '0'..'9' -> true | _ -> false) (String.sub key 1 (length - 1))

let surface_descriptor value =
  let* () = validate_value value in
  match value with
  | Json.Object _ -> (
      match Json.get "key" value, Json.get "title" value with
      | Some (Json.String key), Some (Json.String title)
        when valid_surface_key key && String.length title >= 1 && fits_bytes 128 title -> (
          let* action_slot = match Json.get "actionSlot" value with
            | None -> Ok None
            | Some (Json.Number n) when Json.get "instanceSlot" value = None &&
                Float.is_integer n && n >= 1. && n <= float max_callback_slots ->
                Ok (Some (int_of_float n))
            | _ -> Error Invalid_request in
          match Json.get "kind" value with
          | Some (Json.String (("pane" | "sidebar" | "sidebar-widget" | "review-widget") as kind)) when
              List.for_all (fun key -> Json.get key value = None) ["width"; "height"; "chrome"] ->
              let surface_kind = match kind with
                | "pane" -> Pane_surface
                | "sidebar" -> Sidebar_surface
                | "sidebar-widget" -> Sidebar_widget
                | _ -> Review_widget in
              let* instance_slot = match Json.get "instanceSlot" value with
                | None -> Ok None
                | Some (Json.Number n) when kind = "pane" && Float.is_integer n &&
                    n >= 1. && n <= float max_callback_slots -> Ok (Some (int_of_float n))
                | _ -> Error Invalid_request in
              let* pane_dispatcher = match Json.get "instanceVersion" value, instance_slot with
                | None, _ -> Ok action_slot
                | Some (Json.Number (2. | 3.)), Some _ -> Ok instance_slot
                | _ -> Error Invalid_request in
              let* agent_open = match Json.get "agentOpen" value with
                | None -> Ok false
                | Some (Json.Bool enabled) when kind = "pane" -> Ok enabled
                | _ -> Error Invalid_request in
              Ok { surface_key = key; surface_title = title; surface_kind;
                   instance_slot; pane_dispatcher; opening = None; agent_open;
                   observe_frame = (Json.get "instanceVersion" value = Some (Json.Number 3.));
                   surface_chrome = Frameless; surface_width = None; surface_height = None }
          | Some (Json.String "popup") when Json.get "instanceVersion" value = None -> (
              let fraction name =
                match Json.get name value with
                | None -> Ok None
                | Some (Json.Number n) when n > 0. && n <= 1. -> Ok (Some n)
                | Some _ -> Error Invalid_request
              in
              let chrome =
                match Json.get "chrome" value with
                | None | Some (Json.String "framed") -> Ok Framed
                | Some (Json.String "frameless") -> Ok Frameless
                | Some _ -> Error Invalid_request
              in
              match fraction "width", fraction "height", chrome with
              | Ok width, Ok height, Ok chrome ->
                  Ok { surface_key = key; surface_title = title; surface_kind = Popup_surface;
                       instance_slot = None; observe_frame = false; pane_dispatcher = action_slot; opening = None; agent_open = false;
                       surface_chrome = chrome; surface_width = width; surface_height = height }
              | Error error, _, _ | _, Error error, _ | _, _, Error error -> Error error)
          | _ -> Error Invalid_request)
      | _ -> Error Invalid_request)
  | _ -> Error Invalid_request

let surface_instance_slot d = d.instance_slot
let surface_pane_dispatcher d = d.pane_dispatcher
let surface_event d ~slot ~args =
  match d.pane_dispatcher with
  | None -> slot, args
  | Some dispatcher ->
      dispatcher, Json.Object [
        "key", Json.String d.surface_key;
        "action", Json.Number (float_of_int slot); "args", args ]
let surface_opening d = d.opening
let surface_observes_frame d = d.observe_frame
let surface_agent_open d = d.agent_open
let open_pane d ~leaf ~token =
  { d with opening = Some (d.surface_key, leaf); surface_key = ":" ^ string_of_int token;
           instance_slot = None; agent_open = false }

let surface_kind descriptor = descriptor.surface_kind
let surface_key descriptor = descriptor.surface_key

(* assets-relative path validation: segments of safe characters, no
   traversal, no leading slash — the host confines resolution to
   <graph>/assets/ so a rejected path can never escape the store *)
let valid_asset_segment segment =
  let n = String.length segment in
  n >= 1 && n <= 128 && segment <> "." && segment <> ".."
  && String.for_all (fun c ->
       (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
       || c = '-' || c = '_' || c = '.') segment

let valid_asset_path path =
  let n = String.length path in
  n >= 1 && n <= 512 && path.[0] <> '/'
  && List.for_all valid_asset_segment (String.split_on_char '/' path)

(* the empty path lists the assets root — valid only for List_assets *)
let valid_asset_dir path = path = "" || valid_asset_path path
let surface_chrome_of descriptor = descriptor.surface_chrome
let surface_width_of descriptor = descriptor.surface_width
let surface_height_of descriptor = descriptor.surface_height
let valid_settings_key key =
  String.length key >= 1 && String.length key <= 64
  && String.for_all (fun c -> (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
       || (c >= '0' && c <= '9') || c = '_' || c = '-' || c = '.') key

let settings_entry value =
  match value with
  | Json.Object _ -> (
      match Json.get "key" value, Json.get "type" value with
      | Some (Json.String key), Some (Json.String kind) when valid_settings_key key -> (
          let title = match Json.get "title" value with
            | Some (Json.String title) when fits_bytes 256 title -> title
            | _ -> "" in
          let settings_default = Json.get "default" value in
          let valid_default valid =
            match settings_default with
            | None -> true
            | Some value -> valid value in
          match kind with
          | "boolean" when valid_default (function Json.Bool _ -> true | _ -> false) ->
              Ok { settings_key = key; settings_type = Settings_boolean;
                   settings_title = title; settings_default }
          | "number" when valid_default (function Json.Number _ -> true | _ -> false) ->
              Ok { settings_key = key; settings_type = Settings_number;
                   settings_title = title; settings_default }
          | "string" when valid_default (function Json.String s -> fits_bytes 4096 s | _ -> false) ->
              Ok { settings_key = key; settings_type = Settings_string;
                   settings_title = title; settings_default }
          | "enum" -> (
              match Json.get "choices" value with
              | Some (Json.Array choices)
                when Array.length choices >= 1 && Array.length choices <= 64
                     && Array.for_all (function Json.String s -> fits_bytes 256 s | _ -> false) choices ->
                  let choice_list = List.filter_map (function Json.String s -> Some s | _ -> None)
                    (Array.to_list choices) in
                  let default_valid = match settings_default with
                    | None -> true
                    | Some (Json.String value) -> List.mem value choice_list
                    | Some _ -> false in
                  if default_valid then
                    Ok { settings_key = key; settings_type = Settings_enum choice_list;
                         settings_title = title; settings_default }
                  else Error Invalid_request
              | _ -> Error Invalid_request)
          | _ -> Error Invalid_request)
      | _ -> Error Invalid_request)
  | _ -> Error Invalid_request

let settings_key entry = entry.settings_key
let settings_title entry = entry.settings_title
let settings_type_of entry = entry.settings_type
let settings_default entry = entry.settings_default

let valid_setting_value entry value =
  match entry.settings_type with
  | Settings_boolean -> (match value with Json.Bool _ -> true | _ -> false)
  | Settings_number -> (match value with Json.Number _ -> true | _ -> false)
  | Settings_string -> (match value with Json.String s -> fits_bytes 4096 s | _ -> false)
  | Settings_enum choices -> (match value with Json.String s -> List.mem s choices | _ -> false)

let surface_title descriptor = descriptor.surface_title

let plugin_id_value id = id
let owns_callback ~owner callback = owner = callback.owner

let command_descriptor value =
  let* () = validate_value value in
  match value with
  | Json.Object fields when List.length fields = 2 ->
      (match Json.get "key" value, Json.get "label" value with
      | Some (Json.String key), Some (Json.String label) ->
          let label_text = Result.get_ok (Ui_unicode.of_string label) in
          let controls = Moji.Utf16.fold_units
            (fun found code -> found || code < 32 || (code >= 127 && code <= 159))
            false label_text in
          if String.length key > 64 || Moji.length_to_int (Moji.measure Bytes label_text) > 128
          then Error Resource_limit
          else if key = "" || label = "" ||
            not (String.for_all (function
              | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-' | '_' | '.' -> true
              | _ -> false) key) ||
            controls
          then Error Invalid_request
          else Ok { key; label }
      | _ -> Error Invalid_request)
  | _ -> Error Invalid_request

let command_key descriptor = descriptor.key
let command_label descriptor = descriptor.label
let command_handle ~id ~generation descriptor = { plugin = id; generation; descriptor }
let command_plugin handle = handle.plugin
let command_generation handle = handle.generation
let command_metadata handle = handle.descriptor

let valid_binding value =
  (* modifiers+key grammar: one or more modifiers then a single key
     segment, all lowercase — mod/ctrl/alt/shift only *)
  let parts = String.split_on_char '+' value in
  match List.rev parts with
  | key :: mods when key <> "" && List.length mods >= 1 ->
      String.length value <= 64
      && String.for_all (function 'a'..'z' | '0'..'9' | '+' | '-' | '[' | ']' | ';' | '\'' | ',' | '.' | '/' | '\\' | '=' -> true | _ -> false) value
      && List.for_all (fun m -> List.mem m ["mod"; "ctrl"; "alt"; "shift"; "meta"]) mods
      && not (List.mem key ["mod"; "ctrl"; "alt"; "shift"; "meta"])
  | _ -> false

let valid_icon value =
  String.length value <= 48
  && String.length value > 0
  && String.for_all (function 'a'..'z' | '0'..'9' | '-' -> true | _ -> false) value

let chrome_descriptor value =
  let* () = validate_value value in
  match value with
  | Json.Object fields ->
      let keys = List.sort_uniq String.compare (List.map fst fields) in
      let allowed = ["binding"; "flip"; "icon"; "key"; "kind"; "label"; "text"] in
      if not (List.for_all (fun k -> List.mem k allowed) keys) then Error Invalid_request
      else (
        match Json.get "kind" value, Json.get "key" value, Json.get "label" value with
        | Some (Json.String kind), Some (Json.String key), Some (Json.String label)
          when key <> "" && label <> "" && String.length key <= 64 && fits_bytes 128 label
               && String.for_all (function
                    | 'a'..'z' | 'A'..'Z' | '0'..'9' | '-' | '_' | '.' -> true
                    | _ -> false) key -> (
            let chrome_kind =
              if kind = "toolbar" then Some Chrome_toolbar
              else if kind = "shortcut" then Some Chrome_shortcut
              else if kind = "command-palette" then Some Chrome_command_palette
              else if kind = "block-context-menu" then Some Chrome_block_context_menu
              else None in
            match chrome_kind with
            | None -> Error Invalid_request
            | Some chrome_kind ->
                let binding = (match Json.get "binding" value with Some (Json.String b) -> Some b | _ -> None) in
                let icon = (match Json.get "icon" value with Some (Json.String i) -> Some i | _ -> None) in
                let* text =
                  match Json.get "text" value with
                  | None -> Ok None
                  | Some (Json.String t) when t <> "" && fits_bytes 8 t -> Ok (Some t)
                  | _ -> Error Invalid_request
                in
                let flip = (match Json.get "flip" value with Some (Json.Bool b) -> b | _ -> false) in
                let flip_valid = (match Json.get "flip" value with None | Some (Json.Bool _) -> true | _ -> false) in
                if chrome_kind = Chrome_shortcut && (match binding with Some b -> not (valid_binding b) | None -> true) then
                  Error Invalid_request
                else if (match icon with Some i -> not (valid_icon i) | None -> false) then
                  Error Invalid_request
                else if not flip_valid then
                  Error Invalid_request
                else if text <> None && icon <> None then
                  Error Invalid_request
                else if (chrome_kind = Chrome_toolbar || chrome_kind = Chrome_command_palette || chrome_kind = Chrome_block_context_menu) && binding <> None then
                  Error Invalid_request
                else
                  Ok { chrome_kind; chrome_key = key; chrome_label = label; chrome_binding = binding; chrome_icon = icon; chrome_text = text; chrome_flip = flip })
        | _ -> Error Invalid_request)
  | _ -> Error Invalid_request

let chrome_key descriptor = descriptor.chrome_key
let chrome_kind_of descriptor = descriptor.chrome_kind
let chrome_label_of descriptor = descriptor.chrome_label
let chrome_binding_of descriptor = descriptor.chrome_binding
let chrome_icon_of descriptor = descriptor.chrome_icon
let chrome_text_of descriptor = descriptor.chrome_text
let chrome_flip_of descriptor = descriptor.chrome_flip
let chrome_kind_name = function
  | Chrome_toolbar -> "toolbar"
  | Chrome_shortcut -> "shortcut"
  | Chrome_command_palette -> "command-palette"
  | Chrome_block_context_menu -> "block-context-menu"

let editing_context ~block_uuid ~text =
  let uuid_valid = String.length block_uuid = 36 &&
    String.for_all (function
      | 'a' .. 'f' | 'A' .. 'F' | '0' .. '9' | '-' -> true
      | _ -> false) block_uuid &&
    let rec check i =
      if i = 36 then true
      else if (block_uuid.[i] = '-') = List.mem i [8; 13; 18; 23]
      then check (i + 1) else false
    in check 0
  in
  if not uuid_valid then Error Invalid_request
  else let* () = validate_value (Json.String text) in Ok { block_uuid; text }

let editing_context_value context =
  Json.Object ["blockUuid", Json.String context.block_uuid; "text", Json.String context.text]

let entity value =
  let* () = validate_value value in
  match value with
  | Json.Object _ ->
      (match Json.get "id" value, Json.get "uuid" value with
      | Some (Json.Number id), Some (Json.String uuid)
        when id >= 1. && id <= 2147483647. && Float.floor id = id ->
          let* _ = editing_context ~block_uuid:uuid ~text:"" in
          Ok value
      | _ -> Error Invalid_request)
  | _ -> Error Invalid_request

let query ~text ~inputs =
  if String.length text = 0 then Error Invalid_request
  else
    let* () = validate_value (Json.Array [|Json.String text; Json.Array inputs|]) in
    Ok { text; inputs = Array.copy inputs }

let page_result value =
  let* () = validate_value value in
  match value with
  | Json.Null -> Ok value
  | Json.Object fields ->
      (match Json.get "id" value with
       | Some _ -> entity value
       | None ->
           match fields, Json.get "title" value, Json.get "name" value with
           | [_; _], Some (Json.String title), Some (Json.String name)
             when title = name -> Ok value
           | _ -> Error Invalid_request)
  | _ -> Error Invalid_request

let query_text query = query.text
let query_inputs query = Array.copy query.inputs

let property_ident value =
  let* () = validate_value (Json.String value) in
  let value = if String.starts_with ~prefix:":" value
    then String.sub value 1 (String.length value - 1) else value in
  let valid part = part <> "" && String.for_all
    (fun c -> c > ' ' && c <> '\127' && c <> ':') part in
  match String.split_on_char '/' value with
  | [namespace; name] when valid namespace && valid name -> Ok value
  | _ -> Error Invalid_request

let property_ident_value value = value

let decode_identity ~page = function
  | Json.Number id when id >= 1. && id <= 2147483647. && Float.floor id = id ->
      Ok (Entity_id (int_of_float id))
  | Json.Object ["uuid", Json.String uuid] ->
      let* _ = editing_context ~block_uuid:uuid ~text:"" in
      Ok (Uuid uuid)
  | Json.String text when String.length text > 0 ->
      (match editing_context ~block_uuid:text ~text:"" with
      | Ok _ -> Ok (Uuid text)
      | Error _ when page -> Ok (Page_name text)
      | Error error -> Error error)
  | _ -> Error Invalid_request

let property_key key =
  if String.length key > 64 then Error Resource_limit
  else if String.length key = 0 || not (String.for_all (function
    | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '-' -> true
    | _ -> false) key) then Error Invalid_request
  else Ok key

let property_key_value key = key

let property_ref key =
  if String.contains key '/' then property_ident key
  else property_key key

let property_ref_value key = key
let insertion_position options = options.position
let custom_uuid options = options.custom_uuid
let auto_ordered_list options = options.auto_ordered_list

let insert_options value =
  let* () = validate_value value in
  match value with
  | Json.Object fields ->
      let rec validate = function
        | [] -> Ok ()
        | ("customUUID", Json.String uuid) :: rest ->
            let* _ = editing_context ~block_uuid:uuid ~text:"" in validate rest
        | (("before" | "sibling" | "start" | "end" | "autoOrderedList"), Json.Bool _) :: rest -> validate rest
        | (("before" | "sibling" | "start" | "end" | "customUUID" | "autoOrderedList"), _) :: _ -> Error Invalid_request
        | (("properties" | "schema"), _) :: _ -> Error Unsupported
        | _ :: _ -> Error Invalid_request in
      let* () = validate fields in
      let flag name = Json.get name value = Some (Json.Bool true) in
      let before = flag "before" and sibling = flag "sibling"
      and start = flag "start" and finish = flag "end" in
      if (start && finish) || ((before || sibling) && (start || finish)) then Error Invalid_request
      else Ok { position = (if before then Before else if sibling then After
                             else if start then First_child else Last_child);
                custom_uuid = (match Json.get "customUUID" value with
                  | Some (Json.String uuid) -> Some uuid | _ -> None);
                auto_ordered_list = Json.get "autoOrderedList" value <> Some (Json.Bool false) }
  | _ -> Error Invalid_request

let decode_property_value = function
  | Json.String value -> Ok (Text_value value)
  | Json.Number value -> Ok (Number_value value)
  | Json.Bool value -> Ok (Checkbox_value value)
  | Json.Null -> Error Invalid_request
  | Json.Array _ | Json.Object _ -> Error Unsupported

let property_patch value =
  let* () = validate_value value in
  match value with
  | Json.Object fields when List.length fields <= max_calls ->
      let rec collect result = function
        | [] -> Ok (List.rev result)
        | (key, value) :: rest ->
            let* key = property_ref key in
            let* value = match value with Json.Null -> Ok None
              | _ -> Result.map Option.some (decode_property_value value) in
            collect ((key, value) :: result) rest in
      collect [] fields
  | Json.Object _ -> Error Resource_limit
  | _ -> Error Invalid_request

let property_set value =
  let* fields = property_patch value in
  let rec collect result = function
    | [] -> Ok (List.rev result)
    | (key, Some value) :: rest -> collect ((key, value) :: result) rest
    | (_, None) :: _ -> Error Invalid_request in
  collect [] fields

let property_set_entries value = value

let batch_content block = block.content
let batch_properties block = block.properties
let batch_children block = block.children

let batch_options value =
  let* () = validate_value value in
  match value with
  | Json.Object fields ->
      let rec check = function
        | [] -> Ok ()
        | ("keepUUID", Json.Bool true) :: _ -> Error Unsupported
        | (("before" | "sibling" | "keepUUID"), Json.Bool _) :: rest -> check rest
        | (("before" | "sibling" | "keepUUID"), _) :: _ -> Error Invalid_request
        | (("uuid" | "customUUID"), _) :: _ -> Error Unsupported
        | _ -> Error Invalid_request in
      let* () = check fields in
      Ok (if Json.get "before" value = Some (Json.Bool true) then Before
          else if Json.get "sibling" value = Some (Json.Bool true) then After else Last_child)
  | _ -> Error Invalid_request

let batch_blocks value =
  let* () = validate_value value in
  let count = ref 0 and assignments = ref 0 in
  let rec roots = function
    | Json.Array nodes ->
        let rec collect result index =
          if index = Array.length nodes then Ok (List.rev result)
          else let* node = node nodes.(index) in collect (node :: result) (index + 1) in
        collect [] 0
    | _ -> Error Invalid_request
  and node value =
    incr count;
    if !count > max_calls then Error Resource_limit
    else match value with
    | Json.Object fields ->
        if List.exists (fun (key, _) -> key = "uuid" || key = "customUUID") fields then Error Unsupported
        else if List.length fields <> 3 || List.exists (fun (key, _) ->
          key <> "content" && key <> "properties" && key <> "children") fields then Error Invalid_request
        else (match Json.get "content" value, Json.get "properties" value, Json.get "children" value with
          | Some (Json.String content), Some properties, Some children ->
              let* properties = property_set properties in
              assignments := !assignments + List.length properties;
              if !assignments > max_calls then Error Resource_limit
              else let* children = roots children in Ok { content; properties; children }
          | _ -> Error Invalid_request)
    | _ -> Error Invalid_request in
  roots value

let page_title text =
  if String.trim text = "" || String.exists (fun c -> Char.code c < 32 || c = '\127') text
  then Error Invalid_request else Ok text

let create_options = function
  | Json.Object fields ->
      let rec parse uuid = function
        | [] -> Ok uuid
        | ("customUUID", Json.String value) :: rest ->
            let* _ = editing_context ~block_uuid:value ~text:"" in parse (Some value) rest
        | ("redirect", Json.Bool false) :: rest -> parse uuid rest
        | (("redirect" | "journal" | "class" | "schema"), _) :: _ -> Error Unsupported
        | _ -> Error Invalid_request in
      parse None fields
  | _ -> Error Invalid_request

let move_options = function
  | Json.Object fields as value ->
      if List.exists (function ("before" | "children"), Json.Bool _ -> false | _ -> true) fields
      then Error Invalid_request
      else let before = Json.get "before" value = Some (Json.Bool true)
           and children = Json.get "children" value = Some (Json.Bool true) in
        if before && children then Error Invalid_request
        else Ok (if before then Move_before else if children then Move_into else Move_after)
  | _ -> Error Invalid_request

let valid_journal_date value =
  String.length value = 10
  && String.for_all (fun c -> c >= '0' && c <= '9') (String.concat "" [String.sub value 0 4; String.sub value 5 2; String.sub value 8 2])
  && value.[4] = '-' && value.[7] = '-'

let navigation_target value =
  match value with
  | Json.Object fields -> (
      let field key = List.assoc_opt key fields in
      match field "kind" with
      | Some (Json.String "page") -> (
          match field "title", field "uuid" with
          | Some (Json.String title), _ when String.length title > 0 ->
              Result.map (fun identity -> Navigate_page identity) (decode_identity ~page:true (Json.String title))
          | _, Some (Json.String uuid) ->
              Result.map (fun identity -> Navigate_page identity) (decode_identity ~page:true (Json.String uuid))
          | _ -> Error Invalid_request)
      | Some (Json.String "block") -> (
          match field "uuid" with
          | Some (Json.String uuid) ->
              Result.map (fun identity -> Navigate_block identity) (decode_identity ~page:false (Json.String uuid))
          | _ -> Error Invalid_request)
      | Some (Json.String "journal") -> (
          match field "date" with
          | Some (Json.String date) when valid_journal_date date ->
              Ok (Navigate_journal date)
          | _ -> Error Invalid_request)
      | _ -> Error Invalid_request)
  | _ -> Error Invalid_request

let event_kind_of_string = function
  | "settings" -> Ok Event_settings_changed
  | "theme" -> Ok Event_theme_changed
  | "db" -> Ok Event_db_changed
  | "query" -> Ok Event_query_changed
  | "workspace" -> Ok Event_workspace_changed
  | "graph" -> Ok Event_graph_changed
  | "key" -> Ok Event_key
  | "network" -> Ok Event_network
  | "channel" -> Ok Event_channel
  | "link-hover" -> Ok Event_link_hover
  | "macro-render" -> Ok Event_macro_render
  | "external-model" -> Ok Event_external_model
  | _ -> Error Invalid_request

(* asset writes carry payloads far beyond the generic message budget, so
   they validate with their own cap instead of validate_value; the other
   asset operations are small and go through the generic budget *)
let decode_asset_write value =
  match value with
  | Json.Array [|Json.String path; Json.String encoding; Json.String data|]
    when valid_asset_path path ->
      let* size = text_bytes data in
      if size > max_asset_bytes then Error Resource_limit
      else (
        match encoding with
        | "utf8" -> Ok (Write_asset (path, Asset_utf8, data))
        | "base64" -> Ok (Write_asset (path, Asset_base64, data))
        | _ -> Error Invalid_request)
  | _ -> Error Invalid_request

let decode_asset_request operation value =
  let* () = validate_value value in
  match operation, value with
  | 51, Json.Array [|Json.String path|] when valid_asset_path path -> Ok (Read_asset path)
  | 52, Json.Array [|Json.String path|] when valid_asset_dir path -> Ok (List_assets path)
  | 53, Json.Array [|Json.String path|] when valid_asset_path path -> Ok (Delete_asset path)
  | _ -> Error Invalid_request

let valid_export_filename name =
  name <> "" && fits_bytes 120 name
  && String.for_all (fun c ->
       let code = Char.code c in
       code >= 32 && c <> '/' && c <> '\\') name

let decode_popup_anchor = function
  | Json.Null -> Ok None
  | Json.Object fields ->
      let number key = match List.assoc_opt key fields with
        | Some (Json.Number value) when Float.is_finite value -> Some value
        | _ -> None in
      (match number "x", number "y", number "width", number "height" with
       | Some anchor_x, Some anchor_y, Some anchor_width, Some anchor_height
         when anchor_width >= 0. && anchor_height >= 0. ->
           Ok (Some { anchor_x; anchor_y; anchor_width; anchor_height })
       | _ -> Error Invalid_request)
  | _ -> Error Invalid_request

let valid_context_menu_coord value =
  Float.is_finite value && value >= 0. && value <= 32768.

let valid_context_menu_slot value =
  Float.is_integer value && value >= 1. && value <= float_of_int max_callback_slots

let valid_context_menu_text limit text =
  text <> "" && fits_bytes limit text
  && not (String.exists (fun c -> Char.code c < 32 || Char.code c = 127) text)

let decode_context_menu_item seen = function
  | Json.Object fields -> (
      match List.assoc_opt "type" fields with
      | Some (Json.String "separator") ->
          if List.length fields = 1 then Ok Context_menu_separator
          else Error Invalid_request
      | Some _ -> Error Invalid_request
      | None ->
          let allowed = [ "id"; "label"; "icon"; "shortcut"; "tone"; "disabled" ] in
          if not (List.for_all (fun (key, _) -> List.mem key allowed) fields) then
            Error Invalid_request
          else
            let* id = match List.assoc_opt "id" fields with
              | Some (Json.String id) when valid_context_menu_text 256 id && not (Hashtbl.mem seen id) ->
                  Ok id
              | _ -> Error Invalid_request
            in
            let* label = match List.assoc_opt "label" fields with
              | Some (Json.String label) when valid_context_menu_text 256 label -> Ok label
              | _ -> Error Invalid_request
            in
            let* icon = match List.assoc_opt "icon" fields with
              | None -> Ok None
              | Some (Json.String name) when valid_icon name -> Ok (Some name)
              | Some _ -> Error Invalid_request
            in
            let* shortcut = match List.assoc_opt "shortcut" fields with
              | None -> Ok None
              | Some (Json.String text) when valid_context_menu_text 32 text -> Ok (Some text)
              | Some _ -> Error Invalid_request
            in
            let* tone = match List.assoc_opt "tone" fields with
              | None | Some (Json.String "default") -> Ok Context_menu_default
              | Some (Json.String "destructive") -> Ok Context_menu_destructive
              | Some _ -> Error Invalid_request
            in
            let* disabled = match List.assoc_opt "disabled" fields with
              | None -> Ok false
              | Some (Json.Bool flag) -> Ok flag
              | Some _ -> Error Invalid_request
            in
            Hashtbl.add seen id ();
            Ok (Context_menu_action { id; label; icon; shortcut; tone; disabled }))
  | _ -> Error Invalid_request

let decode_context_menu_request = function
  | Json.Object fields ->
      let allowed = [ "x"; "y"; "items"; "onSelect"; "onDismiss" ] in
      if not (List.for_all (fun (key, _) -> List.mem key allowed) fields) then
        Error Invalid_request
      else
        let* menu_x = match List.assoc_opt "x" fields with
          | Some (Json.Number x) when valid_context_menu_coord x -> Ok x
          | _ -> Error Invalid_request
        in
        let* menu_y = match List.assoc_opt "y" fields with
          | Some (Json.Number y) when valid_context_menu_coord y -> Ok y
          | _ -> Error Invalid_request
        in
        let* menu_on_select = match List.assoc_opt "onSelect" fields with
          | Some (Json.Number slot) when valid_context_menu_slot slot -> Ok (int_of_float slot)
          | _ -> Error Invalid_request
        in
        let* menu_on_dismiss = match List.assoc_opt "onDismiss" fields with
          | None -> Ok None
          | Some (Json.Number slot) when valid_context_menu_slot slot -> Ok (Some (int_of_float slot))
          | Some _ -> Error Invalid_request
        in
        (match List.assoc_opt "items" fields with
         | Some (Json.Array items) ->
             let count = Array.length items in
             if count = 0 then Error Invalid_request
             else if count > max_context_menu_items then Error Resource_limit
             else
               let seen = Hashtbl.create count in
               let rec loop index has_action acc =
                 if index = count then
                   if has_action then
                     Ok { menu_x; menu_y; menu_items = List.rev acc; menu_on_select; menu_on_dismiss }
                   else Error Invalid_request
                 else
                   let* item = decode_context_menu_item seen items.(index) in
                   let has_action =
                     has_action
                     || match item with Context_menu_action _ -> true | Context_menu_separator -> false
                   in
                   loop (index + 1) has_action (item :: acc)
               in
               loop 0 false []
         | _ -> Error Invalid_request)
  | _ -> Error Invalid_request

let decode_property_schema fields =
  let rec parse schema = function
    | [] -> Ok schema
    | ("type", Json.String kind) :: rest
      when List.mem kind ["default"; "number"; "date"; "datetime"; "checkbox";
        "url"; "node"; "asset"; "json"; "string"] ->
        parse {schema with property_type = Some kind} rest
    | ("cardinality", Json.String (("one" | "many") as value)) :: rest ->
        parse {schema with cardinality = Some value} rest
    | ("hide", Json.Bool flag) :: rest -> parse {schema with hide = Some flag} rest
    | ("public", Json.Bool flag) :: rest -> parse {schema with public = Some flag} rest
    | _ -> Error Invalid_request in
  parse {property_type = None; cardinality = None; hide = None; public = None} fields

let decode_create_tag_opts = function
  | Json.Object [] -> Ok None
  | Json.Object ["uuid", Json.String uuid] ->
      let* _ = editing_context ~block_uuid:uuid ~text:"" in Ok (Some uuid)
  | _ -> Error Invalid_request

let default_property_schema =
  { property_type = None; cardinality = None; hide = None; public = None }

let decode_tag_properties = function
  | Json.Array specs when Array.length specs > max_calls -> Error Resource_limit
  | Json.Array specs ->
      let rec loop index seen acc =
        if index = Array.length specs then Ok (List.rev acc)
        else
          match specs.(index) with
          | Json.Object fields ->
              if List.exists (fun (key, _) -> key <> "name" && key <> "schema") fields then
                Error Invalid_request
              else
                let* name = match List.assoc_opt "name" fields with
                  | Some (Json.String name) -> property_key name
                  | _ -> Error Invalid_request in
                if List.mem name seen then Error Invalid_request
                else
                  let* schema = match List.assoc_opt "schema" fields with
                    | None -> Ok default_property_schema
                    | Some (Json.Object schema_fields) -> decode_property_schema schema_fields
                    | Some _ -> Error Invalid_request in
                  loop (index + 1) (name :: seen) ((name, schema) :: acc)
          | _ -> Error Invalid_request
      in
      loop 0 [] []
  | _ -> Error Invalid_request

(* Only these schema operations cross the portable boundary. Never forward
   arbitrary SDK names, attributes or outliner operations from guest code. *)
let decode_schema = function
  | [|Json.String "getAllTags"|] -> Ok (Schema_read All_tags)
  | [|Json.String "getAllProperties"|] -> Ok (Schema_read All_properties)
  | [|Json.String "getTagsByName"; Json.String name|] ->
      let* name = page_title name in Ok (Schema_read (Tags_by_name name))
  | [|Json.String "getProperty"; Json.String key|] ->
      let* key = page_title key in Ok (Schema_read (Find_property key))
  | [|Json.String "getTag"; tag|] ->
      let* tag = decode_identity ~page:true tag in Ok (Schema_read (Find_tag tag))
  | [|Json.String "getTagObjects"; tag|] ->
      let* tag = decode_identity ~page:true tag in Ok (Schema_read (Tag_objects tag))
  | [|Json.String "createTag"; Json.String name; opts|] ->
      let* name = page_title name in
      let* uuid = decode_create_tag_opts opts in
      Ok (Mutate (Create_tag (name, uuid, [])))
  | [|Json.String "createTagWithProperties"; Json.String name; opts; specs|] ->
      let* name = page_title name in
      let* uuid = decode_create_tag_opts opts in
      let* properties = decode_tag_properties specs in
      Ok (Mutate (Create_tag (name, uuid, properties)))
  | [|Json.String "upsertProperty"; Json.String name; Json.Object fields; opts|] ->
      let* key = property_key name in
      let* schema = decode_property_schema fields in
      let* title = match opts with
        | Json.Object [] -> Ok None
        | Json.Object ["name", Json.String title] -> Result.map Option.some (page_title title)
        | _ -> Error Invalid_request in
      Ok (Mutate (Define_property (key, schema, title)))
  | [|Json.String "assignProperty"; target; Json.String key; Json.Array values;
      Json.Bool reset; Json.Bool entity_id|] ->
      let* target = decode_identity ~page:false target in
      let* key = property_ref key in
      let rec decode acc = function
        | [] -> Ok (List.rev acc)
        | value :: rest ->
            let* scalar = decode_property_value value in decode (scalar :: acc) rest in
      if Array.length values > max_calls then Error Resource_limit else
      let* values = decode [] (Array.to_list values) in
      Ok (Mutate (Assign_property {target; key; values; reset; entity_id}))
  | [|Json.String "removeProperty"; Json.String name|] ->
      let* key = property_key name in Ok (Mutate (Delete_property key))
  | [|Json.String (("setPropertyNodeTags" | "addPropertyValueChoices") as method_); prop; Json.Array values|] ->
      let* prop = decode_identity ~page:true prop in
      let rec collect acc = function
        | [] -> Ok (List.rev acc)
        | value :: rest ->
            let* id = decode_identity ~page:false value in collect (id :: acc) rest in
      if Array.length values > max_calls then Error Resource_limit else
      let* ids = collect [] (Array.to_list values) in
      Ok (Mutate (if method_ = "setPropertyNodeTags" then Property_classes (prop, ids)
                  else Property_choices (prop, ids)))
  | [|Json.String method_; left; right|] ->
      let* left = decode_identity ~page:true left in
      let* right = decode_identity ~page:true right in
      (match method_ with
       | "addBlockTag" | "removeBlockTag" ->
           Ok (Mutate (Block_tag (left, right, method_ = "addBlockTag")))
       | "addTagExtends" | "removeTagExtends" ->
           Ok (Mutate (Tag_extends (left, right, method_ = "addTagExtends")))
       | "addTagProperty" | "removeTagProperty" ->
           Ok (Mutate (Tag_property (left, right, method_ = "addTagProperty")))
       | _ -> Error Invalid_request)
  | _ -> Error Invalid_request

let valid_command name =
  name <> "" && String.length name <= 64
  && String.for_all (function 'a'..'z' | 'A'..'Z' | '0'..'9' | '-' | '_' -> true | _ -> false) name

let valid_service_method name =
  match String.split_on_char '/' name with
  | [provider; service; major; method_name] ->
      Result.is_ok (plugin_id provider) && List.for_all valid_command [service; method_name] &&
      (match int_of_string_opt major with
       | Some n -> n > 0 && n <= 65535 && string_of_int n = major
       | None -> false)
  | _ -> false

(* Only canonical loopback URLs. Neither DNS nor a redirect can change the peer. *)
let valid_socket_url url =
  let prefix = "ws://127.0.0.1:" in
  String.starts_with ~prefix url && String.length url <= 1024
  && match String.index_from_opt url (String.length prefix) '/' with
     | None -> false
     | Some slash ->
         let port = String.sub url (String.length prefix) (slash - String.length prefix) in
         match int_of_string_opt port with
         | Some n when n > 0 && n <= 65535 && string_of_int n = port ->
             String.for_all (function
               | 'a'..'z' | 'A'..'Z' | '0'..'9' | '.' | '_' | '-' | '/' -> true
               | _ -> false) (String.sub url slash (String.length url - slash))
         | _ -> false

let valid_channel_id id = Float.is_integer id && id > 0. && id <= 2147483647.

(* UI tree updates carry declarative trees whose wire size/depth budget is
   bounded separately from generic 16-level / 64KiB RPC messages. Validate the
   wire envelope under the UI budget (catching total-bytes DoS, non-finite
   floats, invalid UTF-8, duplicate keys, and wire depth/node bounds for both
   QuickJS and webview transports) before Plugin_ui.decode enforces UI schema,
   UI-node depth, and UI-node count. *)
let decode_set_ui_tree value =
  match value with
  | Json.Array [|Json.String key; tree|] when valid_surface_key key || valid_opening_key key ->
      let* () = validate_ui_value value in
      Ok (Set_ui_tree (key, tree))
  | _ -> Error Invalid_request

let decode_request ~operation value =
  if operation = 50 then decode_asset_write value
  else if operation = 37 then decode_set_ui_tree value
  else if operation = 51 || operation = 52 || operation = 53 then decode_asset_request operation value
  else
  let* () = validate_value value in
  match operation, value with
  | 63, Json.Array [|Json.Array args|] -> decode_schema args
  | 0, Json.Array [||] -> Ok Get_editing_context
  | 1, Json.Array [||] -> Ok Get_plugin_info
  | 2, Json.Array [||] -> Ok Get_editing_state
  | 3, Json.Array [||] -> Ok Get_current_block
  | 4, Json.Array [||] -> Ok Get_current_page
  | 5, Json.Array [|value|] ->
      let* identity = decode_identity ~page:false value in Ok (Get_block identity)
  | 6, Json.Array [|value|] ->
      let* identity = decode_identity ~page:true value in Ok (Get_page identity)
  | 23, Json.Array [|value|] ->
      let* identity = decode_identity ~page:false value in Ok (Get_block_tree identity)
  | 24, Json.Array [|value|] ->
      let* identity = decode_identity ~page:true value in Ok (Get_page_linked_references identity)
  | 25, Json.Array [|value; properties|] ->
      let* identity = decode_identity ~page:false value in
      let* properties = property_patch properties in
      Ok (Mutate (Patch_block_properties (identity, properties)))
  | 26, Json.Array [|value; Json.String text; options; properties|] ->
      let* identity = decode_identity ~page:false value in
      let* options = insert_options options in
      let* properties = property_set properties in
      Ok (Mutate (Create_block_with_properties (identity, text, options, properties)))
  | 33, Json.Array [|value; roots; options|] ->
      let* identity = decode_identity ~page:false value in
      let* roots = batch_blocks roots in
      let* position = batch_options options in
      Ok (Mutate (Insert_batch_blocks (identity, roots, position)))
  | 34, Json.Array [|value; Json.String text; Json.String edge; properties|] ->
      let* identity = decode_identity ~page:true value in
      let* edge = match edge with "prepend" -> Ok Prepend | "append" -> Ok Append
        | _ -> Error Invalid_request in
      let* properties = property_set properties in
      Ok (Mutate (Insert_page_block (identity, text, edge, properties)))
  | 67, Json.Array [|Json.Array [|Json.Number id|]|]
      when Float.is_integer id && id >= 1. && id <= 1e9 ->
      Ok (Release_window (int_of_float id))
  | 67, Json.Array [|Json.Array [|Json.Number id; Json.Number revision; Json.Number limit;
      Json.String text; Json.Array inputs|]|]
      when Float.is_integer id && id >= 1. && id <= 1e9 &&
           Float.is_integer revision && revision >= 0. && revision <= 1e9 &&
           Float.is_integer limit && limit > 0. && limit <= 128. ->
      let* q = query ~text ~inputs in
      Ok (Query_window (int_of_float id, int_of_float revision, int_of_float limit, q))
  | 67, _ -> Error Invalid_request
  | 7, Json.Array [|Json.String text; Json.Array inputs|] ->
      let* query = query ~text ~inputs in Ok (Datascript_query query)
  | 60, Json.Array [|Json.Object fields|] -> (
      (* The legacy pagination arguments (sourceBlockUuid, cursor, limit) are
         host graph state this boundary does not carry: reject them instead of
         silently returning an unpaginated result. *)
      match fields with
      | [ "text", Json.String text ] ->
          let* query = query ~text ~inputs:[||] in Ok (Simple_query query)
      | [ "text", _ ] -> Error Invalid_request
      | _ -> Error Unsupported)
  | 27, Json.Array [||] -> Ok Get_current_page_blocks_tree
  | 28, Json.Array [||] -> Ok Get_selected_blocks
  | 29, Json.Array [|value; Json.String key|] ->
      let* identity = decode_identity ~page:false value in
      let* key = property_ident key in Ok (Get_block_property (identity, key))
  | 30, Json.Array [|value|] ->
      let* identity = decode_identity ~page:true value in Ok (Get_page_properties identity)
  | 31, Json.Array [||] -> Ok Get_today_page
  | 32, Json.Array [||] -> Ok Get_all_pages
  | 10, Json.Array [|Json.String direction; value|] ->
      let* relation = match direction with
        | "previous" -> Ok Previous_sibling
        | "next" -> Ok Next_sibling
        | _ -> Error Invalid_request in
      let* identity = decode_identity ~page:false value in
      Ok (Get_sibling_block (relation, identity))
  | 11, Json.Array [|value|] ->
      let* identity = decode_identity ~page:false value in Ok (Get_block_properties identity)
  | 12, Json.Array [|value; Json.String text; options|] ->
      let* identity = decode_identity ~page:false value in
      let* options = insert_options options in Ok (Mutate (Insert_block (identity, text, options)))
  | 13, Json.Array [|value; Json.String text; properties|] ->
      let* identity = decode_identity ~page:false value in
      let* properties = property_patch properties in Ok (Mutate (Update_block (identity, text, properties)))
  | 14, Json.Array [|value; Json.String key; property_value|] ->
      let* identity = decode_identity ~page:false value in
      let* key = property_ref key in
      let* property_value = decode_property_value property_value in
      Ok (Mutate (Upsert_block_property (identity, key, property_value)))
  | 15, Json.Array [|value; Json.String key|] ->
      let* identity = decode_identity ~page:false value in
      let* key = property_ref key in Ok (Mutate (Remove_block_property (identity, key)))
  | 16, Json.Array [|value|] ->
      let* identity = decode_identity ~page:true value in Ok (Get_page_blocks_tree identity)
  | 17, Json.Array [|value|] ->
      let* identity = decode_identity ~page:false value in Ok (Get_block_children identity)
  | 18, Json.Array [|value|] ->
      let* identity = decode_identity ~page:false value in Ok (Mutate (Remove_block identity))
  | 19, Json.Array [|source; target; options|] ->
      let* source = decode_identity ~page:false source in
      let* target = decode_identity ~page:false target in
      let* position = move_options options in Ok (Mutate (Move_block (source, target, position)))
  | 20, Json.Array [|Json.String title; options|] ->
      let* title = page_title title in
      let* uuid = create_options options in Ok (Mutate (Create_page (title, uuid)))
  | 21, Json.Array [|value; Json.String title|] ->
      let* identity = decode_identity ~page:true value in
      let* title = page_title title in Ok (Mutate (Rename_page (identity, title)))
  | 22, Json.Array [|value|] ->
      let* identity = decode_identity ~page:true value in Ok (Mutate (Delete_page identity))
  | 8, Json.Array [|Json.String level; Json.String text|] ->
      if utf8_byte_length text > 8192 then Error Resource_limit
      else
        (match level with
        | "debug" -> Ok (Log (Log_debug, text))
        | "info" -> Ok (Log (Log_info, text))
        | "warn" -> Ok (Log (Log_warn, text))
        | "error" -> Ok (Log (Log_error, text))
        | _ -> Error Invalid_request)
  | 36, Json.Array [|descriptor|] ->
      Result.map (fun descriptor -> Register_surface descriptor) (surface_descriptor descriptor)
  | 46, Json.Array [|Json.String key; Json.Bool visible|] when valid_surface_key key ->
      Ok (Set_surface_visible (key, visible))
  | 54, Json.Array [|Json.String key; Json.String filename|]
    when valid_surface_key key && valid_export_filename filename ->
      Ok (Export_surface_png (key, filename))
  | 55, Json.Array [|Json.String key; Json.String filename|]
    when valid_surface_key key && valid_export_filename filename ->
      Ok (Export_surface_svg (key, filename))
  | (68 | 72 | 74), Json.Array [|Json.String command; Json.Array args|]
    when valid_command command && Array.length args <= 64
         && Array.for_all (function Json.String s -> not (String.contains s '\000') | _ -> false) args ->
      let args = Array.to_list (Array.map (function Json.String s -> s | _ -> assert false) args) in
      Ok (match operation with
          | 68 -> Channel_open (Command (command, args))
          | 74 -> Terminal_open (command, args)
          | _ -> Channel_exec (command, args))
  | 69, Json.Array [|Json.String url|] when valid_socket_url url -> Ok (Channel_open (Socket url))
  | 70, Json.Array [|Json.Number id; Json.Bool binary; Json.String data|] when valid_channel_id id ->
      Ok (Channel_write (int_of_float id, binary, data))
  | 75, Json.Array [|Json.String name; (Json.Object _ as input)|]
    when valid_service_method name -> Ok (Service_call (name, input))
  | 73, Json.Array [|Json.Number ms|] when Float.is_integer ms && ms >= 500. && ms <= 60000. ->
      Ok (Channel_open (Interval (int_of_float ms)))
  | 71, Json.Array [|Json.Number id|] when valid_channel_id (abs_float id) -> Ok (Channel_close (int_of_float id))
  | 56, Json.Array [|request|] ->
      Result.map (fun request -> Network_fetch request) (decode_network_request request)
  | 57, Json.Array [|request|] ->
      Result.map (fun request -> Network_fetch_stream request) (decode_network_request request)
  | 61, Json.Array [|Json.String text|] -> Ok (Write_clipboard_text text)
  | 62, Json.Array [|Json.String message; Json.String severity|]
    when (match severity with "success" | "warning" | "error" -> true | _ -> false) ->
      Ok (Show_toast (message, severity))
  | 79, Json.Array [|descriptor|] ->
      Result.map (fun menu -> Show_context_menu menu) (decode_context_menu_request descriptor)
  | 59, Json.Array [|Json.Number stream_id|]
    when Float.is_integer stream_id && stream_id >= 0. && stream_id <= 2147483647. ->
      Ok (Network_cancel_stream (int_of_float stream_id))
  | 58, Json.Array [|Json.String key; anchor|] when valid_surface_key key ->
      Result.map (fun anchor -> Set_surface_anchor (key, anchor)) (decode_popup_anchor anchor)
  | 47, Json.Array [|config|] ->
      (match config with
       | Json.Object fields ->
           let field name = List.assoc_opt name fields in
           let enabled = match field "enabled" with
             | Some (Json.Bool value) -> value
             | _ -> true in
           let width = match field "width" with
             | Some (Json.Number value) -> Some value
             | _ -> None in
           let color = match field "color" with
             | Some (Json.String value) when fits_bytes 64 value -> Some value
             | _ -> None in
           Ok (Set_bullet_threading { threading_enabled = enabled; threading_width = width; threading_color = color })
       | _ -> Error Invalid_request)
  | 38, Json.Array [|Json.Array entries|] when Array.length entries <= 64 ->
      let rec loop index acc =
        if index = Array.length entries then Ok (Register_settings_schema (List.rev acc))
        else match settings_entry entries.(index) with
          | Ok entry -> loop (index + 1) (entry :: acc)
          | Error error -> Error error
      in loop 0 []
  | 39, Json.Array [||] -> Ok Get_settings
  | 40, Json.Array [|Json.String key; value|] when valid_settings_key key ->
      let* () = validate_value value in Ok (Update_setting (key, value))
  | 43, Json.Array [||] -> Ok Get_host_info
  | 66, Json.Array [|Json.String op; Json.String id; Json.String before|]
      when fits_bytes 96 id && fits_bytes 96 before &&
           (op = "moveTab" || before = "") &&
           (match op with
            | "snapshot" -> id = ""
            | "openPane" -> valid_surface_key id
            | "activateTab" | "closeTab" | "moveTab" | "focusPane" | "closePane"
            | "split" | "newTab" -> id <> ""
            | _ -> false) -> Ok (Workspace_request (op, id, before))
  | 66, _ -> Error Invalid_request
  | 48, Json.Array [||] -> Ok Navigate_backward
  | 49, Json.Array [||] -> Ok Navigate_forward
  | 41, Json.Array [|target|] ->
      let* target = navigation_target target in
      Ok (Navigate target)
  | (0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 10 | 11 | 12 | 13 | 14 | 15
     | 16 | 17 | 18 | 19 | 20 | 21 | 22 | 23 | 24 | 25 | 26 | 27 | 28 | 29 | 30 | 31 | 32 | 33 | 34
     | 36 | 38 | 39 | 40 | 41 | 43 | 46 | 47 | 48 | 49 | 54 | 55 | 56 | 57 | 58 | 59 | 61 | 62 | 68 | 69 | 70 | 71 | 72 | 73 | 74 | 75 | 79), _ -> Error Invalid_request
  | _ -> Error Unsupported

let capability_name = function
  | Editor_read -> "editor_read"
  | Editor_command -> "editor_command"
  | Graph_read -> "graph_read"
  | Db_query -> "db_query"
  | Graph_write -> "graph_write"
  | Assets -> "assets"
  | Network _ -> "network"
  | Local_services _ -> "local_services"

let reply_value = function
  | Editing_context context -> editing_context_value context
  | Plugin_info { info_plugin = id; info_capabilities = capabilities; workspace_open_pane } ->
      let normalized_capabilities = List.sort_uniq Stdlib.compare capabilities in
      let operations =
        [ "UI.pane"; "UI.paneFactory"; "UI.paneFactory.v2"; "UI.paneFactory.v3"; "UI.surfaceActions"; "UI.registerLayout"; "UI.showContextMenu"
        ; "Workspace.snapshot"; "Workspace.onChanged"
        ; "Workspace.activateTab"; "Workspace.closeTab"; "Workspace.moveTab"; "Workspace.focusPane"
        ; "Workspace.closePane"; "Workspace.newTab"; "Workspace.split"; "Workspace.addSidebarWidget"
        ; "Flashcards.addReviewWidget"; "DB.watchQuery"; "Workspace.registerSidebar"; "Workspace.registerLayout"
        ; "Workspace.registerTabBadge"; "Flashcards.registerAnswerFooter" ]
        @ (if workspace_open_pane then [ "Workspace.openPane" ] else [])
      in
      Json.Object ["id", Json.String id; "runtime", Json.String "quickjs";
        "workspace", Json.Object [
          "version", Json.Number 1.;
          "granted", Json.Bool (List.mem Editor_command capabilities);
          "operations", Json.Array (Array.of_list (List.map (fun op -> Json.String op) operations))];
        "grantedCapabilities", Json.Array (Array.of_list
          (List.map (fun capability -> Json.String (capability_name capability)) normalized_capabilities))]
  | Editing_state (Some context) -> editing_context_value context
  | Block (Some entity) | Page (Some entity) -> entity
  | Page_linked_references None -> Json.Null
  | Page_linked_references (Some groups) ->
      Json.Array (Array.of_list (List.map (fun (page, blocks) ->
        Json.Array [|page; Json.Array (Array.of_list blocks)|]) groups))
  | Editing_state None | Block None | Page None | Logged | Editor_command_registered
  | Surface_registered | Ui_tree_updated | Surface_exported | Settings_schema_registered | Setting_updated | Navigation_accepted | Chrome_registered | Workspace_registered | Event_subscribed | Context_menu_shown -> Json.Null
  | Settings value -> value
  | Callback_allocated slot -> Json.Object ["slot", Json.Number (float_of_int slot)]
  | Current_page value | Query_result value | Properties value | Host_info value
  | Property_value value | Page_properties value -> value
  | Entity_list values | Blocks values -> Json.Array (Array.of_list values)
  | Mutation_applied -> Json.Null
  | Block_created uuid -> Json.Object ["uuid", Json.String uuid]
  | Blocks_created uuids -> Json.Array (Array.of_list (List.map (fun uuid ->
      Json.Object ["uuid", Json.String uuid]) uuids))
  | Page_renamed -> Json.Bool true
  | Asset_written | Asset_deleted -> Json.Null
  | Asset_data value | Asset_entries value -> value
  | Network_response response -> network_response_value response
  | Network_stream_started stream_id -> Json.Object ["streamId", Json.Number (float_of_int stream_id)]

let program actions =
  let rec loop count bytes = function
    | [] -> Ok actions
    | _ when count >= max_calls -> Error Resource_limit
    | (Insert_text text | Replace_block text) :: rest ->
        let* size = text_bytes text in
        let bytes = bytes + size in
        if bytes > max_message_bytes then Error Resource_limit
        else let* () = validate_value (Json.String text) in loop (count + 1) bytes rest
    | [Show_date_picker] | [Exit_editing] -> Ok actions
    | (Show_date_picker | Exit_editing) :: _ -> Error Invalid_request
  in
  loop 0 0 actions

let decode_program value =
  let* () = validate_value value in
  let decode = function
    | Json.Object fields ->
        (match Json.get "kind" (Json.Object fields) with
        | Some (Json.String "insertText") ->
            (match fields, Json.get "text" (Json.Object fields) with
            | [_; _], Some (Json.String text) -> Ok (Insert_text text)
            | _ -> Error Invalid_request)
        | Some (Json.String "replaceBlock") ->
            (match fields, Json.get "text" (Json.Object fields) with
            | [_; _], Some (Json.String text) -> Ok (Replace_block text)
            | _ -> Error Invalid_request)
        | Some (Json.String "showDatePicker") when List.length fields = 1 -> Ok Show_date_picker
        | Some (Json.String "exitEditing") when List.length fields = 1 -> Ok Exit_editing
        | Some (Json.String ("showDatePicker" | "exitEditing")) -> Error Invalid_request
        | Some (Json.String _) -> Error Unsupported
        | _ -> Error Invalid_request)
    | _ -> Error Invalid_request
  in
  match value with
  | Json.Array values when Array.length values <= max_calls ->
      let rec loop i acc =
        if i = Array.length values then program (List.rev acc)
        else let* action = decode values.(i) in loop (i + 1) (action :: acc)
      in loop 0 []
  | Json.Array _ -> Error Resource_limit
  | _ -> Error Invalid_request

let actions program = program
let error_name = function
  | Invalid_request -> "Invalid_request"
  | Unsupported -> "Unsupported"
  | Permission_denied -> "Permission_denied"
  | Stale_context -> "Stale_context"
  | Cancelled -> "Cancelled"
  | Resource_limit -> "Resource_limit"
  | Runtime_failure -> "Runtime_failure"

let error_of_code = function
  | 0 -> Invalid_request
  | 1 -> Unsupported
  | 2 -> Permission_denied
  | 3 -> Stale_context
  | 4 -> Cancelled
  | 5 -> Resource_limit
  | 6 -> Runtime_failure
  | _ -> invalid_arg "Unknown plugin bridge error code"
