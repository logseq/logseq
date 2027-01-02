open Plugin_protocol

type services = {
  get_editing_context : unit -> (editing_context, error) result Ui_task.t;
  current : unit -> bool;
}
type read_services = {
  editing_state : unit -> (editing_context option, error) result Ui_task.t;
  current_block : unit -> (entity option, error) result Ui_task.t;
  current_page : unit -> (page_result, error) result Ui_task.t;
  get_block : identity -> (entity option, error) result Ui_task.t;
  get_block_tree : identity -> (entity option, error) result Ui_task.t;
  get_page : identity -> (entity option, error) result Ui_task.t;
  page_linked_references : identity -> ((entity * entity list) list option, error) result Ui_task.t;
  sibling_block : sibling_direction -> identity -> (entity option, error) result Ui_task.t;
  current_page_blocks_tree : unit -> (entity list, error) result Ui_task.t;
  selected_blocks : unit -> (entity list, error) result Ui_task.t;
  block_property : identity -> property_ident -> (Json.t, error) result Ui_task.t;
  page_properties : identity -> (Json.t, error) result Ui_task.t;
  today_page : unit -> (entity option, error) result Ui_task.t;
  all_pages : unit -> (entity list, error) result Ui_task.t;
  block_properties : identity -> (Json.t, error) result Ui_task.t;
  page_blocks_tree : identity -> (entity list, error) result Ui_task.t;
  block_children : identity -> (entity list, error) result Ui_task.t;
  query : query -> (Json.t, error) result Ui_task.t;
  schema_read : schema_read -> (Json.t, error) result Ui_task.t;
  simple_query : query -> (Json.t, error) result Ui_task.t;
  log : log_level -> string -> (unit, error) result Ui_task.t;
}
type write_services = {
  apply : check:(unit -> (unit, error) result) -> mutation -> (reply, error) result Ui_task.t;
}
(* platform asset store, injected by the shell because the bytes live in
   platform storage (web lightning-fs, native files). Paths arrive
   pre-validated by Plugin_protocol; implementations confine resolution
   to <graph>/assets/. Read resolves to the object the plugin receives
   ({encoding, data}) or Json.Null when the file does not exist — a
   missing file is data, not an error, so plugins can probe without
   tripping failure paths. *)
type asset_services = {
  asset_read : string -> (Json.t, error) result Ui_task.t;
  asset_write : string -> asset_encoding -> string -> (unit, error) result Ui_task.t;
  asset_list : string -> (string list, error) result Ui_task.t;
  asset_delete : string -> (unit, error) result Ui_task.t;
}
(* platform HTTP service. fetch stays inside the invoking activation and is
   therefore short-timeout; fetch_stream only allocates/registers the stream
   and returns a start thunk — the broker fires that thunk when the invoking
   activation retires, so chunk events are separate later invocations. *)
type ui_action_services = {
  clipboard_write_text : string -> (unit, error) result Ui_task.t;
  show_toast : string -> string -> (string, error) result Ui_task.t;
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
  network_fetch : allow_private:bool -> network_request -> (network_response, error) result Ui_task.t;
  network_fetch_stream : plugin_id -> allow_private:bool -> network_request -> ((int * (unit -> unit)), error) result Ui_task.t;
  network_cancel_stream : plugin_id -> int -> bool;
}
type t = { identity : unit ref }
type query_window = {
  query_spec : query;
  query_limit : int;
  query_revision : int;
  rows : (Json.t * Json.t) list;
}

type session = {
  broker : t;
  plugin : plugin_id;
  capabilities : capability list;
  mutable closed : bool;
  mutable invocations : invocation list;
  mutable registering : bool;
  mutable commands : (command_descriptor * callback_id) list;
  mutable providers : (workspace_slot * (string * callback_id)) list;
  mutable chrome : (chrome_descriptor * callback_id) list;
  mutable events : (event_kind * callback_id) list;
  query_windows : (int, query_window) Hashtbl.t;
  mutable pane_repo : string option;
  mutable next_opening : int;
  hidden_panes : (string, unit) Hashtbl.t;
  mutable surfaces : (surface_descriptor * Plugin_ui.node option) list;
  mutable macro_trees : (string * Plugin_ui.node) list;
  renderers : string list;
  mutable settings_schema : settings_entry list;
  mutable settings_values : (string * Json.t) list;
}
and invocation = {
  session : session;
  services : services;
  reads : read_services option;
  writes : write_services option;
  service_deadline : float;
  mutable retired : bool;
  mutable calls : int;
  mutable diagnostic_bytes : int;
  mutable cancel_hooks : (unit -> unit) list;
}

let create () = { identity = ref () }

(* open sessions are the host-side registry for manifest-declared inline
   renderer ownership. The registry is small (one entry per loaded plugin)
   and close_session removes entries physically. *)
let live_sessions : session list ref = ref []

(* host-installed notification fired after a surface tree is replaced;
   the shared layer cannot depend on the host signal system, so the host
   registers a bump here *)
let surface_change_hook = ref (fun () -> ())
let bullet_threading_hook : (Plugin_protocol.bullet_threading_config -> unit) ref =
  ref (fun _ -> ())

let surface_visibility_hook : (Plugin_protocol.plugin_id -> string -> bool -> unit) ref =
  ref (fun _ _ _ -> ())
let surface_anchor_hook : (Plugin_protocol.plugin_id -> string -> Plugin_protocol.popup_anchor option -> unit) ref =
  ref (fun _ _ _ -> ())
let context_menu_hook : (Plugin_protocol.plugin_id -> Plugin_protocol.context_menu_request -> (unit, Plugin_protocol.error) result) ref =
  ref (fun _ _ -> Error Plugin_protocol.Unsupported)
let macro_change_hook = ref (fun () -> ())

(* Native-only raster export of the live canvas inside a declarative
   surface. The shell validates the request and returns the deferred host
   operation; the broker starts that operation only when the invocation is
   retired, so rasterization and save-dialog wait time can never be charged
   to the QuickJS activation budget. Other hosts fail closed. *)
let surface_export_png_hook : (Plugin_protocol.plugin_id -> string -> string -> ((unit -> unit), Plugin_protocol.error) result) ref =
  ref (fun _ _ _ -> Error Plugin_protocol.Unsupported)

(* SVG export consumes the declarative tree directly: canvas paths are
   already vector data, unlike the raster PNG path which must re-render
   the retained host scene. It uses the same post-invocation lifecycle as
   PNG export. *)
let surface_export_svg_hook : (Plugin_protocol.plugin_id -> string -> Plugin_ui.node -> string -> ((unit -> unit), Plugin_protocol.error) result) ref =
  ref (fun _ _ _ _ -> Error Plugin_protocol.Unsupported)

(* host-installed navigation sink; the shared layer cannot depend on the
   host router, so the host registers a handler here. *)
(* None until the app shell installs its router integration; navigation
   requests then fail closed with Unsupported instead of silently
   resolving without effect. *)
(* fires after a plugin writes one of its own settings, carrying the
   writer's identity — the host wires it to the settings-changed event
   fan-out, which must reach only that plugin: other plugins' settings
   did not change *)
let settings_event_hook : (plugin_id -> unit) ref = ref (fun _ -> ())

(* Sessions cache a snapshot. Persist only the edited key so a stale
   session cannot overwrite another window's settings. *)
let settings_load_hook : (plugin_id -> (string * Json.t) list) ref = ref (fun _ -> [])
let settings_persist_hook : (plugin_id -> string -> Json.t -> unit) ref = ref (fun _ _ _ -> ())

let navigation_hook = ref None

(* None until the shell installs its asset store; asset requests fail
   closed with Unsupported before that. *)
let asset_services_hook : (unit -> asset_services option) ref = ref (fun () -> None)

(* None until the shell installs its platform HTTP service. Network requests
   fail closed with Unsupported before that; manifest capability and domain
   policy are broker-enforced before this hook is consulted. *)
let channel_services_hook : channel_services option ref = ref None
let network_services_hook : (unit -> network_services option) ref = ref (fun () -> None)

(* Platform clipboard/toast hooks. These are generic host UI actions, not
   kanban- or plugin-domain services, and fail closed until a shell binds
   its platform implementation. *)
let ui_action_services_hook : (unit -> ui_action_services option) ref = ref (fun () -> None)

(* Host projection: graph identity and user preferences plugins are
   allowed to see. The shell installs this with its live state; requests
   fail closed with Unsupported before that. *)
let workspace_hook = ref None
let host_info_hook = ref None

(* Set by the shell once it actually renders/consumes chrome
   contributions. Registration fails closed with Unsupported before
   that — a successful registration must never be a silent dead end. *)
let chrome_wired = ref false
let require_owner t session =
  if t.identity != session.broker.identity then invalid_arg "Foreign plugin session"

let open_session ?(renderers = []) broker plugin capabilities =
  let session =
    { broker; plugin; capabilities; closed = false; invocations = [];
      registering = true; commands = []; providers = []; chrome = []; surfaces = []; pane_repo = None; next_opening = 0; hidden_panes = Hashtbl.create 4;
      query_windows = Hashtbl.create 4; macro_trees = []; renderers;
      settings_schema = []; settings_values = []; events = [] }
  in
  live_sessions := session :: !live_sessions;
  session

let session_current t session =
  require_owner t session;
  not session.closed

let has_sidebar session =
  List.mem_assoc `Sidebar session.providers ||
  List.exists (fun (d, _) -> surface_kind d = Sidebar_surface) session.surfaces

let activate_commands t session =
  require_owner t session;
  if session.closed then Error Cancelled
  else if not session.registering then Error Invalid_request
  else if List.exists (fun (d, tree) ->
    (surface_kind d <> Popup_surface) &&
    surface_instance_slot d = None && Option.is_none tree) session.surfaces then Error Invalid_request
  else begin
    (* The native host publishes renderer ownership after installing the
       runner. Firing here would dispatch into an empty command slot. *)
    session.registering <- false;
    Ok ()
  end

let commands t session =
  require_owner t session;
  if session.closed || session.registering then [] else List.map fst session.commands

let all_surfaces t session =
  require_owner t session;
  if session.closed || session.registering then [] else session.surfaces

(* Hidden panes still participate in layout reconciliation, but a missing
   tree there is intentional and must not trigger the failed-opening UI. *)
let surfaces t session =
  let entries = all_surfaces t session in
  if Hashtbl.length session.hidden_panes = 0 then entries
  else List.filter (fun (d, _) -> not (Hashtbl.mem session.hidden_panes (surface_key d))) entries

let surface_tree t session ~key =
  require_owner t session;
  match List.find_opt (fun (descriptor, _) -> surface_key descriptor = key) session.surfaces with
  | Some (_, tree) -> tree
  | None -> None

let renderer_matches token name arguments =
  if String.length token > 0 && token.[0] = ':' then
    name = "renderer" &&
    (match arguments with
     | first :: _ -> String.starts_with ~prefix:token first
     | [] -> false)
  else token = name

let renderer_owner_session name arguments =
  let rec scan = function
    | [] -> None
    | session :: rest ->
        if (not session.closed) && (not session.registering)
           && List.exists (fun token -> renderer_matches token name arguments) session.renderers
        then Some (session.plugin, session)
        else scan rest
  in
  scan !live_sessions

let renderer_owner name arguments =
  Option.map fst (renderer_owner_session name arguments)

let macro_tree_for plugin key =
  let wanted = Plugin_protocol.plugin_id_value plugin in
  let rec scan = function
    | [] -> None
    | session :: rest ->
        if (not session.closed) && Plugin_protocol.plugin_id_value session.plugin = wanted then
          (match List.find_opt (fun (stored, _) -> stored = key) session.macro_trees with
           | Some (_, node) -> Some node
           | None -> None)
        else scan rest
  in
  scan !live_sessions

let providers t session =
  require_owner t session;
  if session.closed || session.registering then [] else session.providers

let chrome t session =
  require_owner t session;
  if session.closed || session.registering then [] else List.map fst session.chrome

let events t session =
  require_owner t session;
  session.events

(* a transport that can no longer deliver events must release the
   session's subscriptions — webview instances use this on detach so a
   remounted frame can subscribe afresh instead of colliding with its
   own undeliverable registrations *)
let clear_events t session =
  if session_current t session then session.events <- []

let chrome_callback t session ~key =
  require_owner t session;
  if session.closed then Error Cancelled
  else if not (List.mem Editor_command session.capabilities) then Error Permission_denied
  else if session.registering then Error Invalid_request
  else match List.find_opt (fun (descriptor, _) -> chrome_key descriptor = key) session.chrome with
    | Some (_, callback) -> Ok callback
    | None -> Error Invalid_request

let command_callback t session ~key =
  require_owner t session;
  if session.closed then Error Cancelled
  else if not (List.mem Editor_command session.capabilities) then Error Permission_denied
  else if session.registering then Error Invalid_request
  else match List.find_opt (fun (descriptor, _) -> command_key descriptor = key) session.commands with
    | Some (_, callback) -> Ok callback
    | None -> Error Invalid_request

let begin_invocation ?reads ?writes t session services =
  require_owner t session;
  if session.closed then invalid_arg "Closed plugin session";
  (* Leave time within the ten-second QuickJS wall budget for the caller
     to handle a timeout, including when it makes several sequential calls. *)
  let service_deadline =
    if List.exists (function Local_services g -> g.imports <> [] | _ -> false) session.capabilities
    then Ui_services.time_now () +. 8500. else 0. in
  let invocation = { session; services; reads; writes; service_deadline; retired = false; calls = 0;
                     diagnostic_bytes = 0; cancel_hooks = [] } in
  session.invocations <- invocation :: session.invocations;
  invocation

let check t session invocation =
  require_owner t session;
  if invocation.session != session then Error Permission_denied
  else if session.closed || invocation.retired then Error Cancelled
  else if not (invocation.services.current ()) then Error Stale_context
  else Ok ()

let cancel t invocation =
  require_owner t invocation.session;
  if not invocation.retired then begin
    invocation.retired <- true;
    invocation.session.invocations <-
      List.filter (fun live -> live != invocation) invocation.session.invocations;
    let hooks = invocation.cancel_hooks in
    invocation.cancel_hooks <- [];
    List.iter (fun hook -> hook ()) hooks
  end

let required_capabilities = function
  | Get_plugin_info | Log _ -> []
  | Get_editing_context | Get_editing_state -> [Editor_read]
  | Get_current_block | Get_current_page | Get_current_page_blocks_tree
  | Get_selected_blocks -> [Editor_read; Graph_read]
  | Get_block _ | Get_block_tree _ | Get_page _ | Get_page_linked_references _
  | Get_sibling_block _ | Get_block_properties _ | Get_page_blocks_tree _
  | Get_block_children _ | Get_block_property _ | Get_page_properties _
  | Get_today_page | Get_all_pages -> [Graph_read]
  | Schema_read _ -> [Graph_read]
  | Mutate (Create_tag _ | Define_property _ | Assign_property _ | Block_tag _ | Tag_extends _
           | Tag_property _ | Property_choices _ | Property_classes _ | Delete_property _) ->
      [Graph_read; Graph_write]
  | Mutate _ -> [Graph_write]
  | Query_window _ | Release_window _ | Subscribe_event (Event_query_changed, _)
  | Datascript_query _ | Simple_query _ -> [Graph_read; Db_query]
  | Workspace_request _ | Subscribe_event (Event_workspace_changed, _)
  | Register_editor_command _ | Register_chrome _ | Register_workspace _ -> [Editor_command]
  | Subscribe_event (Event_channel, _) | Channel_open _ | Terminal_open _ | Service_call _ | Channel_exec _ | Channel_write _ | Channel_close _ ->
      [Local_services { commands = []; sockets = []; imports = []; exports = []; source_hash = None }]
  | Subscribe_event (Event_network, _) -> [Network { network_domains = []; network_private = false }]
  | Subscribe_event (Event_link_hover, _) -> [Graph_read]
  | Subscribe_event (Event_db_changed, _) -> [Graph_read; Db_query]
  | Subscribe_event _ -> []
  | Allocate_callback _ -> []
  | Register_surface _ -> [Editor_command]
  | Set_ui_tree _ | Set_surface_visible _ | Set_surface_anchor _ | Export_surface_png _ | Export_surface_svg _ | Set_bullet_threading _ -> [Editor_command]
  | Register_settings_schema _ -> []
  | Get_settings | Update_setting _ -> []
  (* Navigation that can materialize a page is a write: main-pane journal
     and title routes create the target on the fly, so a plugin with no
     write authority must not reach them. Navigation stays read-only
     — their path is lookup-only and never persists anything. *)
  | Navigate (Navigate_journal _) | Navigate (Navigate_page (Page_name _)) -> [Graph_write]
  | Navigate _ | Navigate_backward | Navigate_forward -> []
  | Get_host_info -> []
  | Write_asset _ | Read_asset _ | List_assets _ | Delete_asset _ -> [Assets]
  | Network_fetch _ | Network_fetch_stream _ | Network_cancel_stream _ -> [Network { network_domains = []; network_private = false }]
  | Write_clipboard_text _ | Show_toast _ | Show_context_menu _ -> [Editor_command]

(* shared write path for plugin settings — used both by the runtime
   dispatch and by host-side settings UI editing *)
let write_setting session key value =
  match List.find_opt (fun entry -> settings_key entry = key) session.settings_schema with
  | None -> Error Invalid_request
  | Some entry ->
      if not (valid_setting_value entry value) then Error Invalid_request
      else match !settings_persist_hook session.plugin key value with
        | () ->
            session.settings_values <-
              (key, value) :: List.remove_assoc key session.settings_values;
            !settings_event_hook session.plugin;
            Ok Setting_updated
        | exception error ->
            Ui_services.log_error ("Failed to persist plugin setting", error);
            Error Runtime_failure

let register_settings session schema =
  let stored = !settings_load_hook session.plugin in
  let resolve entry =
    let key = settings_key entry in
    let value = match List.assoc_opt key stored with
      | Some value when valid_setting_value entry value -> Some value
      | Some _ ->
          Printf.eprintf "[plugin:%s] incompatible persisted setting: %s\n%!"
            (plugin_id_value session.plugin) key;
          settings_default entry
      | None -> settings_default entry in
    Option.map (fun value -> key, value) value in
  session.settings_values <- List.filter_map resolve schema;
  session.settings_schema <- schema

(* The manager also exposes unset keys so users can supply their first value. *)
let settings_snapshot t session =
  require_owner t session;
  List.map (fun entry ->
    entry, Option.value (List.assoc_opt (settings_key entry) session.settings_values)
      ~default:Json.Null) session.settings_schema

let write_setting_host t session key value =
  require_owner t session;
  write_setting session key value


let network_grant session request =
  match validate_network_request request with
  | Error _ -> None
  | Ok () -> (
      match List.find_map (function Network grant -> Some grant | _ -> None) session.capabilities with
      | None -> None
      | Some grant ->
          if List.exists (fun domain -> network_domain_matches domain request.network_host) grant.network_domains
             && (grant.network_private || not (network_private_host request.network_host))
          then Some grant
          else None)

let network_allowed session request = network_grant session request <> None

let remote_image_grant session source =
  if String.starts_with ~prefix:"asset:" source then Some false
  else
    match Plugin_protocol.network_url_host source with
    | None -> None
    | Some host ->
        let matching =
          List.filter_map
            (function
              | Plugin_protocol.Network grant
                when List.exists
                       (fun domain -> Plugin_protocol.network_domain_matches domain host)
                       grant.Plugin_protocol.network_domains
                     && (grant.Plugin_protocol.network_private
                         || not (Plugin_protocol.network_private_host host)) ->
                  Some grant.Plugin_protocol.network_private
              | _ -> None)
            session.capabilities
        in
        if matching = [] then None else Some (List.exists Fun.id matching)

exception Invalid_image
exception Unregistered_layout

let column_layout session key =
  List.find_map (function
    | `Column_layout, (registered, callback) when key = registered -> Some callback
    | _ -> None) session.providers

(* Images are validated where the tree enters the host because the wire
   tree itself cannot express the plugin's network grant. The accepted
   tree carries only the resulting private-connection bit; the renderer
   forwards that bit to the platform image loader, which therefore never
   has to trust a plugin-supplied policy field. *)
let rec authorize_tree session node =
  let open Plugin_ui in
  let children values = Array.map (authorize_tree session) values in
  match node with
  | Keyed record -> Keyed { record with child = authorize_tree session record.child }
  | Image image ->
      (match remote_image_grant session image.image_source with
       | None -> raise Invalid_image
       | Some allow_private ->
           Image { image with image_allow_private = allow_private })
  | Media media ->
      (match remote_image_grant session media.media_source with
       | None -> raise Invalid_image
       | Some allow_private ->
           Media { media with media_allow_private = allow_private })
  | Button record -> Button { record with children = children record.children }
  | Overlay record -> Overlay { record with children = children record.children }
  | Grid record -> Grid { record with children = children record.children }
  | Column record ->
      let layout = Option.map (fun key ->
        match column_layout session key with
        | Some callback -> layout_token callback
        | None -> raise Unregistered_layout) record.layout in
      Column { record with layout; children = children record.children }
  | Row record -> Row { record with children = children record.children }
  | Aligned record -> Aligned { record with child = authorize_tree session record.child }
  | Hoverable record -> Hoverable { record with child = authorize_tree session record.child }
  | Scroll record -> Scroll { record with child = authorize_tree session record.child }
  | Canvas record ->
      Canvas
        { record with
          children =
            Array.map
              (function
                | Canvas_node child ->
                    Canvas_node { child with child = authorize_tree session child.child }
                | (Canvas_path _ | Canvas_layer _) as vector -> vector)
              record.children }
  | Rich_text { runs } ->
      Rich_text
        { runs =
            Array.map
              (function
                | Inline_image image ->
                    (match remote_image_grant session image.url with
                     | None -> raise Invalid_image
                     | Some allow_private ->
                         Inline_image { image with allow_private })
                | (Inline_text _ | Inline_link _) as run -> run)
              runs }
  | Drop_target target ->
      Drop_target { target with target_child = authorize_tree session target.target_child }
  | Drag_source source ->
      Drag_source { source with source_child = authorize_tree session source.source_child }
  | Popover record ->
      Popover { record with
        trigger = authorize_tree session record.trigger;
        content = authorize_tree session record.content }
  | Split record ->
      Split { record with
        first = authorize_tree session record.first;
        second = authorize_tree session record.second }
  | Navigation _ | Text _ | Text_input _ | Checkbox _ | Date_picker _ | Select _ | Link _ | Math _ | Circle _ | Slider _
  | Divider | Spacer _ | Progress _ | Block _ -> node

(* Media redirect resolution. Images never follow redirects (the platform
   loader disables them), but media players stream directly: a granted host
   could redirect the player — or its range/segment subrequests — onto hosts
   outside the manifest network grant, including private and loopback
   services the plugin never opted into. The broker therefore resolves the
   redirect chain itself through the brokered network service before the
   tree enters the host, validating every hop against the same grant and
   private-network rules the initial URL passed, and hands the player the
   validated final URL. HEAD carries no response body, so a hostile endpoint
   cannot hide a redirect behind the wire body cap; endpoints refusing HEAD
   are retried once with a zero-length range GET, the method players use. *)
let max_media_redirect_hops = 8

let redirect_status status = List.mem status [ 301; 302; 303; 307; 308 ]

let response_location headers =
  List.find_map
    (fun (name, value) ->
      if String.lowercase_ascii name = "location" then Some value else None)
    headers

(* Resolve a redirect Location as an RFC 3986 URI-reference. Authority
   confusion is impossible to smuggle through the percent/relative forms
   because the result is re-validated through network_url_host and the grant
   check before any use. *)
type redirect_uri_parts = {
  redirect_scheme : string option;
  redirect_authority : string option;
  redirect_path : string;
  redirect_query : string option;
  redirect_fragment : string option;
}

let split_uri_component input delimiter =
  match String.index_opt input delimiter with
  | None -> input, None
  | Some index ->
      ( String.sub input 0 index
      , Some (String.sub input (index + 1) (String.length input - index - 1)) )

let uri_scheme_end input =
  let length = String.length input in
  let alpha c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') in
  let scheme_char c =
    alpha c || (c >= '0' && c <= '9') || c = '+' || c = '-' || c = '.'
  in
  if length = 0 || not (alpha input.[0]) then None
  else
    let rec scan index =
      if index >= length then None
      else if input.[index] = ':' then Some index
      else if scheme_char input.[index] then scan (index + 1)
      else None
    in
    scan 1

let parse_redirect_reference input =
  let without_fragment, fragment = split_uri_component input '#' in
  let path_query, query = split_uri_component without_fragment '?' in
  let scheme, rest =
    match uri_scheme_end path_query with
    | Some colon ->
        ( Some (String.sub path_query 0 colon)
        , String.sub path_query (colon + 1) (String.length path_query - colon - 1) )
    | None -> None, path_query
  in
  let authority, path =
    if String.length rest >= 2 && String.sub rest 0 2 = "//" then
      let after_slashes = String.sub rest 2 (String.length rest - 2) in
      let path_start =
        match String.index_opt after_slashes '/' with
        | Some index -> index
        | None -> String.length after_slashes
      in
      ( Some (String.sub after_slashes 0 path_start)
      , String.sub after_slashes path_start (String.length after_slashes - path_start) )
    else None, rest
  in
  { redirect_scheme = scheme
  ; redirect_authority = authority
  ; redirect_path = path
  ; redirect_query = query
  ; redirect_fragment = fragment
  }

let serialize_redirect_uri parts =
  let buffer = Buffer.create 128 in
  Option.iter
    (fun scheme ->
      Buffer.add_string buffer scheme;
      Buffer.add_char buffer ':')
    parts.redirect_scheme;
  Option.iter
    (fun authority ->
      Buffer.add_string buffer "//";
      Buffer.add_string buffer authority)
    parts.redirect_authority;
  Buffer.add_string buffer parts.redirect_path;
  Option.iter
    (fun query ->
      Buffer.add_char buffer '?';
      Buffer.add_string buffer query)
    parts.redirect_query;
  Option.iter
    (fun fragment ->
      Buffer.add_char buffer '#';
      Buffer.add_string buffer fragment)
    parts.redirect_fragment;
  Buffer.contents buffer

let remove_last_uri_segment output output_length =
  let rec scan index =
    if index < 0 then 0
    else if Bytes.get output index = '/' then index
    else scan (index - 1)
  in
  scan (output_length - 1)

(* RFC 3986 section 5.2.4. The output never exceeds the input path because
   dot-segment rewrites only consume input or remove emitted segments. *)
let remove_dot_segments path =
  let output = Bytes.create (String.length path) in
  let output_length = ref 0 in
  let input = ref path in
  let starts_with prefix =
    String.length !input >= String.length prefix
    && String.sub !input 0 (String.length prefix) = prefix
  in
  let drop count =
    input := String.sub !input count (String.length !input - count)
  in
  let replace_prefix count replacement =
    input := replacement ^ String.sub !input count (String.length !input - count)
  in
  let append_input count =
    Bytes.blit_string !input 0 output !output_length count;
    output_length := !output_length + count;
    drop count
  in
  while String.length !input > 0 do
    if starts_with "../" then drop 3
    else if starts_with "./" then drop 2
    else if starts_with "/./" then replace_prefix 3 "/"
    else if !input = "/." then input := "/"
    else if starts_with "/../" then begin
      replace_prefix 4 "/";
      output_length := remove_last_uri_segment output !output_length
    end
    else if !input = "/.." then begin
      input := "/";
      output_length := remove_last_uri_segment output !output_length
    end
    else if !input = "." || !input = ".." then input := ""
    else
      let length = String.length !input in
      let segment_length =
        if !input.[0] = '/' then
          if length = 1 then 1
          else
            match String.index_from_opt !input 1 '/' with
            | Some index -> index
            | None -> length
        else
          match String.index_opt !input '/' with
          | Some index -> index
          | None -> length
      in
      append_input segment_length
  done;
  Bytes.sub_string output 0 !output_length

let merge_redirect_path base path =
  if base.redirect_authority <> None && base.redirect_path = "" then "/" ^ path
  else
    match String.rindex_opt base.redirect_path '/' with
    | Some slash ->
        String.sub base.redirect_path 0 (slash + 1) ^ path
    | None -> path

let resolve_redirect_location base location =
  let location = String.trim location in
  if location = "" then None
  else
    let base = parse_redirect_reference base in
    let reference = parse_redirect_reference location in
    match base.redirect_scheme, base.redirect_authority with
    | Some _, Some _ ->
        let target =
          match reference.redirect_scheme with
          | Some _ ->
              { reference with redirect_path = remove_dot_segments reference.redirect_path }
          | None -> (
              match reference.redirect_authority with
              | Some _ ->
                  { reference with
                    redirect_scheme = base.redirect_scheme
                  ; redirect_path = remove_dot_segments reference.redirect_path
                  }
              | None ->
                  let path, query =
                    if reference.redirect_path = "" then
                      ( base.redirect_path
                      , match reference.redirect_query with
                        | Some _ -> reference.redirect_query
                        | None -> base.redirect_query )
                    else
                      let merged =
                        if String.length reference.redirect_path > 0
                           && reference.redirect_path.[0] = '/'
                        then reference.redirect_path
                        else merge_redirect_path base reference.redirect_path
                      in
                      remove_dot_segments merged, reference.redirect_query
                  in
                  { redirect_scheme = base.redirect_scheme
                  ; redirect_authority = base.redirect_authority
                  ; redirect_path = path
                  ; redirect_query = query
                  ; redirect_fragment = reference.redirect_fragment
                  })
        in
        Some (serialize_redirect_uri target)
    | _, _ -> None

let media_probe_request url meth =
  match Plugin_protocol.network_url_host url with
  | None -> None
  | Some network_host ->
      let request =
        { Plugin_protocol.network_url = url
        ; network_method = meth
        ; network_headers = (if meth = "GET" then [ "range", "bytes=0-0" ] else [])
        ; network_body = None
        ; network_host
        }
      in
      (match Plugin_protocol.validate_network_request request with
       | Ok () -> Some request
       | Error _ -> None)

(* One redirect-resolution step. Ok `Final url ends the chain; Ok `Redirect
   target continues it; Error rejects the media. Transport failures and
   non-redirect responses end the chain at the last validated URL because
   the player could not progress past them either — the security invariant
   only constrains where the chain can lead, not whether the media exists. *)
let rec media_probe network ~allow_private request =
  Ui_task.bind (network.network_fetch ~allow_private request) (fun result ->
    match result with
    | Error Plugin_protocol.Resource_limit when request.Plugin_protocol.network_method = "GET" ->
        (* A range GET answered with a full large body is a final media
           response, not a redirect: redirect responses carry no large
           bodies. HEAD probes never reach this case because they have no
           body at all. *)
        Ui_task.resolve (Ok `Final)
    | Error _ -> Ui_task.resolve (Ok `Final)
    | Ok response ->
        if redirect_status response.Plugin_protocol.network_status then
          match response_location response.Plugin_protocol.network_response_headers with
          | Some location -> (
              match resolve_redirect_location request.Plugin_protocol.network_url location with
              | Some target -> Ui_task.resolve (Ok (`Redirect target))
              | None -> Ui_task.resolve (Error Plugin_protocol.Invalid_request))
          | None -> Ui_task.resolve (Ok `Final)
        else if List.mem response.Plugin_protocol.network_status [ 405; 501 ]
                && request.Plugin_protocol.network_method = "HEAD" then
          match media_probe_request request.Plugin_protocol.network_url "GET" with
          | Some get_request -> media_probe network ~allow_private get_request
          | None -> Ui_task.resolve (Error Plugin_protocol.Invalid_request)
        else Ui_task.resolve (Ok `Final))

(* Plugins re-render trees holding media on every state echo, and
   re-resolving a redirect chain per render would multiply control traffic
   into the media path. Resolution depends on the plugin's exact network
   grant, so the key carries the plugin identity and a canonical rendering of
   that grant. Expiry is counted in resolutions rather than wall time: the
   cache exists to collapse the burst of identical probes a chatty plugin
   re-render produces, and staleness only ever costs availability of a signed
   final URL — never policy, since validation is deterministic for a given
   chain. A shared clock dependency would couple the broker to platform
   services it does not otherwise need. *)
let media_resolution_cache : (string, string * int) Hashtbl.t = Hashtbl.create 16
let media_resolution_clock = ref 0
let media_resolution_cache_window = 64

let length_prefixed value =
  string_of_int (String.length value) ^ ":" ^ value

let add_length_prefixed buffer value =
  Buffer.add_string buffer (length_prefixed value)

let network_grant_scope session =
  let render_grant grant =
    let buffer = Buffer.create 64 in
    Buffer.add_char buffer (if grant.Plugin_protocol.network_private then 'p' else 'u');
    List.iter
      (add_length_prefixed buffer)
      (List.sort_uniq String.compare grant.Plugin_protocol.network_domains);
    Buffer.contents buffer
  in
  let grants =
    List.filter_map
      (function Plugin_protocol.Network grant -> Some grant | _ -> None)
      session.capabilities
  in
  match List.sort_uniq String.compare (List.map render_grant grants) with
  | [] -> "-"
  | rendered -> String.concat "" (List.map length_prefixed rendered)

let media_resolution_cache_key session url =
  length_prefixed (Plugin_protocol.plugin_id_value session.plugin)
  ^ "|" ^ length_prefixed (network_grant_scope session)
  ^ "|" ^ url

let cached_media_resolution session url =
  let key = media_resolution_cache_key session url in
  match Hashtbl.find_opt media_resolution_cache key with
  | Some (final, stamp) when stamp + media_resolution_cache_window > !media_resolution_clock ->
      (* Grants are part of the key, but the playback URL is still authorized
         on every hit: a cache entry must never become a capability token
         detached from the session's current policy. *)
      (match remote_image_grant session final with
       | Some _ -> Some (Ok final)
       | None ->
           Hashtbl.remove media_resolution_cache key;
           Some (Error Plugin_protocol.Permission_denied))
  | Some _ ->
      Hashtbl.remove media_resolution_cache key;
      None
  | None -> None

let store_media_resolution session url final =
  if Hashtbl.length media_resolution_cache >= 64 then Hashtbl.reset media_resolution_cache;
  Hashtbl.replace media_resolution_cache (media_resolution_cache_key session url)
    (final, !media_resolution_clock)

let rec resolve_media_source network session url hops =
  if hops <= 0 then Ui_task.resolve (Error Plugin_protocol.Permission_denied)
  else
    match media_probe_request url "HEAD" with
    | None -> Ui_task.resolve (Error Plugin_protocol.Invalid_request)
    | Some request ->
        let allow_private =
          match remote_image_grant session url with
          | Some allow_private -> allow_private
          | None -> false
        in
        Ui_task.bind (media_probe network ~allow_private request) (fun step ->
          match step with
          | Error error -> Ui_task.resolve (Error error)
          | Ok `Final -> Ui_task.resolve (Ok url)
          | Ok (`Redirect target) ->
              (match remote_image_grant session target with
               | None -> Ui_task.resolve (Error Plugin_protocol.Permission_denied)
               | Some _ -> resolve_media_source network session target (hops - 1)))

let resolve_media_source_cached network session url =
  match cached_media_resolution session url with
  | Some result -> Ui_task.resolve result
  | None ->
      Ui_task.bind (resolve_media_source network session url max_media_redirect_hops)
        (fun result ->
          match result with
          | Ok final ->
              incr media_resolution_clock;
              store_media_resolution session url final;
              Ui_task.resolve (Ok final)
          | Error error -> Ui_task.resolve (Error error))

let remote_media_url url =
  not (String.starts_with ~prefix:"asset:" url)
  && Plugin_protocol.network_url_host url <> None

(* Tree media walks. The first collects the distinct remote sources the
   player would stream; the second rewrites them to their validated final
   redirect targets after brokered resolution. Both mirror the recursion of
   authorize_tree exactly — every container carrying children appears in
   all three or a media node nested there would escape the policy. *)
let rec collect_media_sources acc node =
  let open Plugin_ui in
  let children acc values = Array.fold_left collect_media_sources acc values in
  match node with
  | Keyed record -> collect_media_sources acc record.child
  | Media media ->
      if remote_media_url media.media_source && not (List.mem media.media_source acc)
      then media.media_source :: acc
      else acc
  | Button record -> children acc record.children
  | Overlay record -> children acc record.children
  | Grid record -> children acc record.children
  | Column record -> children acc record.children
  | Row record -> children acc record.children
  | Aligned record -> collect_media_sources acc record.child
  | Hoverable record -> collect_media_sources acc record.child
  | Scroll record -> collect_media_sources acc record.child
  | Canvas record ->
      Array.fold_left
        (fun acc item ->
          match item with
          | Canvas_node child -> collect_media_sources acc child.child
          | Canvas_path _ | Canvas_layer _ -> acc)
        acc record.children
  | Drop_target target -> collect_media_sources acc target.target_child
  | Drag_source source -> collect_media_sources acc source.source_child
  | Popover record ->
      let acc = collect_media_sources acc record.trigger in
      if record.open_ then collect_media_sources acc record.content else acc
  | Split record ->
      collect_media_sources (collect_media_sources acc record.first) record.second
  | Navigation _ | Text _ | Text_input _ | Checkbox _ | Date_picker _ | Select _ | Link _ | Image _ | Math _ | Circle _ | Slider _
  | Divider | Spacer _ | Progress _ | Block _ | Rich_text _ -> acc

let rec rewrite_media_sources mapping node =
  let open Plugin_ui in
  let children values = Array.map (rewrite_media_sources mapping) values in
  let rewrite url =
    match List.assoc_opt url mapping with
    | Some final -> final
    | None -> url
  in
  match node with
  | Keyed record -> Keyed { record with child = rewrite_media_sources mapping record.child }
  | Media media -> Media { media with media_source = rewrite media.media_source }
  | Button record -> Button { record with children = children record.children }
  | Overlay record -> Overlay { record with children = children record.children }
  | Grid record -> Grid { record with children = children record.children }
  | Column record -> Column { record with children = children record.children }
  | Row record -> Row { record with children = children record.children }
  | Aligned record -> Aligned { record with child = rewrite_media_sources mapping record.child }
  | Hoverable record -> Hoverable { record with child = rewrite_media_sources mapping record.child }
  | Scroll record -> Scroll { record with child = rewrite_media_sources mapping record.child }
  | Canvas record ->
      Canvas
        { record with
          children =
            Array.map
              (function
                | Canvas_node child ->
                    Canvas_node { child with child = rewrite_media_sources mapping child.child }
                | (Canvas_path _ | Canvas_layer _) as vector -> vector)
              record.children }
  | Drop_target target ->
      Drop_target { target with target_child = rewrite_media_sources mapping target.target_child }
  | Drag_source source ->
      Drag_source { source with source_child = rewrite_media_sources mapping source.source_child }
  | Popover record ->
      Popover { record with
        trigger = rewrite_media_sources mapping record.trigger;
        content = rewrite_media_sources mapping record.content }
  | Split record ->
      Split { record with
        first = rewrite_media_sources mapping record.first;
        second = rewrite_media_sources mapping record.second }
  | Navigation _ | Text _ | Text_input _ | Checkbox _ | Date_picker _ | Select _ | Link _ | Image _ | Math _ | Circle _ | Slider _
  | Divider | Spacer _ | Progress _ | Block _ | Rich_text _ -> node

(* Resolution is asynchronous, so tree updates for one surface can overlap.
   A per-surface generation keeps ordering exactly as if application were
   synchronous: only the latest issued update may store its resolved tree. *)
let ui_tree_generations : (string * string, int) Hashtbl.t = Hashtbl.create 32
(* Generations must never be reused for a key after the entry is dropped:
   macro slots can be released and retained again while an older redirect
   resolution is still in flight. A process-wide clock keeps every issued
   generation unique, so removing a released slot's entry cannot resurrect
   that older resolution under the same generation number. *)
let ui_tree_generation_clock = ref 0

(* Only a live layout can create an instance key. Normal surface registration
   excludes ":" so an old callback can never target a later opening. *)
let sync_panes t session ~repo openings =
  let entries = all_surfaces t session in
  let factories = List.filter_map (fun (d, _) ->
    Option.map (fun slot -> surface_key d, (d, slot)) (surface_instance_slot d)) entries in
  if factories = [] then [] else
  let events = ref [] in
  let emit slot d event = events := (slot, surface_key d, event) :: !events in
  let plugin = plugin_id_value session.plugin in
  let openings = Lazy.force openings in
  let pending = Hashtbl.create 8 in
  List.iter (fun (key, id, visible) -> Hashtbl.replace pending (key, id) visible) openings;
  let kept = List.filter_map (fun ((d, _) as entry) ->
    match surface_opening d with
    | None -> Some entry
    | Some (key, id) ->
        let address = plugin ^ "/" ^ key, id in
        let slot = snd (List.assoc key factories) and token = surface_key d in
        if session.pane_repo = repo && Hashtbl.mem pending address then begin
          let visible = Hashtbl.find pending address in
          Hashtbl.remove pending address;
          if surface_pane_dispatcher d = None ||
             visible <> Hashtbl.mem session.hidden_panes token then Some entry
          else begin
            emit slot d (`Visibility visible);
            if visible then Hashtbl.remove session.hidden_panes token
            else begin
              Hashtbl.replace session.hidden_panes token ();
              Hashtbl.remove ui_tree_generations (plugin, token)
            end;
            Some (d, None)
          end
        end else begin
          Hashtbl.remove session.hidden_panes token;
          emit slot d `Close;
          Hashtbl.remove ui_tree_generations (plugin, token);
          None
        end) entries in
  session.pane_repo <- repo;
  let by_name = List.map (fun (key, factory) -> plugin ^ "/" ^ key, factory) factories in
  (* Restored, inactive tabs need no instance until their first reveal. *)
  let added = List.filter_map (fun (name, leaf, visible) ->
    let address = name, leaf in
    if not visible || not (Hashtbl.mem pending address) then None else
    match List.assoc_opt name by_name with
    | None -> None
    | Some (d, slot) ->
        Hashtbl.remove pending address;
        session.next_opening <- session.next_opening + 1;
        let child = open_pane d ~leaf ~token:session.next_opening in
        emit slot child `Open;
        Some (child, None)) openings in
  if !events <> [] then session.surfaces <- kept @ added;
  List.rev !events

let bump_ui_tree_generation session key =
  let lease = Plugin_protocol.plugin_id_value session.plugin, key in
  incr ui_tree_generation_clock;
  let generation = !ui_tree_generation_clock in
  Hashtbl.replace ui_tree_generations lease generation;
  generation

let current_ui_tree_generation session key =
  match Hashtbl.find_opt ui_tree_generations (Plugin_protocol.plugin_id_value session.plugin, key) with
  | Some generation -> generation
  | None -> 0

(* Mounted inline macro occurrences lease their generated slot key. A
   tree that arrives after the last occurrence unmounted is dropped rather
   than spending the bounded per-session tree quota on unreachable UI. *)
let macro_leases : (string * string, int) Hashtbl.t = Hashtbl.create 32

let macro_lease_key plugin key = Plugin_protocol.plugin_id_value plugin, key

let retain_macro_slot plugin key =
  let lease = macro_lease_key plugin key in
  let count = Option.value (Hashtbl.find_opt macro_leases lease) ~default:0 in
  Hashtbl.replace macro_leases lease (count + 1)

let macro_slot_leased plugin key =
  match Hashtbl.find_opt macro_leases (macro_lease_key plugin key) with
  | Some count -> count > 0
  | None -> false

let release_macro_slot plugin key =
  let lease = macro_lease_key plugin key in
  match Hashtbl.find_opt macro_leases lease with
  | None -> ()
  | Some count when count > 1 -> Hashtbl.replace macro_leases lease (count - 1)
  | Some _ ->
      Hashtbl.remove macro_leases lease;
      Hashtbl.remove ui_tree_generations lease;
      let plugin_id = fst lease in
      List.iter
        (fun session ->
          if Plugin_protocol.plugin_id_value session.plugin = plugin_id then
            session.macro_trees <-
              List.filter (fun (stored, _) -> stored <> key) session.macro_trees)
        !live_sessions;
      !macro_change_hook ()


(* Keep the bounded projection on the host. Only rows whose contents changed
   cross into QuickJS. A stale receiver gets a complete replacement window. *)
let query_delta session id revision limit spec value =
  let open Json in
  let rec collect rows i acc =
    if i = min limit (Array.length rows) then Ok (List.rev acc)
    else match rows.(i) with
      | Array fields when Array.length fields > 0 ->
          let key = fields.(0) in
          (match key with
           | (String _ | Number _) when not (List.mem_assoc key acc) ->
               collect rows (i + 1) ((key, rows.(i)) :: acc)
           | _ -> Error Invalid_request)
      | _ -> Error Invalid_request in
  let compute rows =
    let previous = Hashtbl.find_opt session.query_windows id in
    let reset, old, version = match previous with
      | Some w when revision = w.query_revision && w.query_spec = spec && w.query_limit = limit ->
          false, w.rows, w.query_revision
      | Some w -> true, [], w.query_revision
      | None -> true, [], 0 in
    if not reset && old = rows then Ok (Query_result Null)
    else if previous = None && Hashtbl.length session.query_windows >= 16 then Error Invalid_request
    else
      let keys = List.map fst rows in
      let changed = List.filter_map (fun (key, row) ->
        if List.assoc_opt key old = Some row then None else Some row) rows in
      let removed = List.filter_map (fun (key, _) ->
        if List.mem_assoc key rows then None else Some key) old in
      let order = if reset || keys <> List.map fst old then Array (Array.of_list keys) else Null in
      let query_revision = version + 1 in
      let delta = Object [
        "revision", Number (float_of_int query_revision); "reset", Bool reset;
        "rows", Array (Array.of_list changed); "removed", Array (Array.of_list removed);
        "order", order ] in
      Result.map (fun () ->
        Hashtbl.replace session.query_windows id
          { query_spec = spec; query_limit = limit; query_revision; rows };
        Query_result delta) (Result.map_error (fun _ -> Invalid_request) (validate_value delta)) in
  match value with
  | Array rows -> Result.bind (collect rows 0 []) compute
  | _ -> Error Invalid_request

let service t invocation request =
  let map task f = Ui_task.bind task (fun result -> Ui_task.resolve (Result.map f result)) in
  match request with
  | Get_editing_context ->
      map (invocation.services.get_editing_context ()) (fun value -> Editing_context value)
  | Release_window id ->
      Hashtbl.remove invocation.session.query_windows id;
      Ui_task.resolve (Ok (Query_result Json.Null))
  | Get_plugin_info ->
      Ui_task.resolve
        (Ok
           (Plugin_info
              { info_plugin = invocation.session.plugin
              ; info_capabilities = invocation.session.capabilities
              ; workspace_open_pane = Option.is_some !workspace_hook
              }))
  | Mutate mutation ->
      if invocation.session.registering then Ui_task.resolve (Error Unsupported)
      else (match invocation.writes with
        | None -> Ui_task.resolve (Error Unsupported)
        | Some writes -> writes.apply
            ~check:(fun () -> check t invocation.session invocation) mutation)
  | Register_editor_command (descriptor, callback) ->
      let session = invocation.session in
      let result =
        if not session.registering then Error Unsupported
        else if List.exists (fun (existing, _) -> command_key existing = command_key descriptor)
                  session.commands then Error Invalid_request
        else if List.length session.commands >= max_calls then Error Resource_limit
        else begin
          session.commands <- session.commands @ [descriptor, callback];
          Ok Editor_command_registered
        end in
      Ui_task.resolve result
  | Register_workspace (kind, key, callback) ->
      let session = invocation.session in
      Ui_task.resolve (
        if not session.registering then Error Unsupported
        else if not (valid_surface_key key) ||
                (match kind with
                 | `Column_layout -> Option.is_some (column_layout session key)
                 | `Sidebar -> has_sidebar session
                 | `Layout | `Tab | `Answer_footer -> List.mem_assoc kind session.providers)
        then Error Invalid_request
        else begin
          session.providers <- (kind, (key, callback)) :: session.providers;
          Ok Workspace_registered
        end)
  | Register_chrome (descriptor, callback) ->
      let session = invocation.session in
      let result =
        if not session.registering then Error Unsupported
        else if not !chrome_wired then Error Unsupported
        else if List.exists (fun (existing, _) -> chrome_key existing = chrome_key descriptor)
                  session.chrome then Error Invalid_request
        else if List.length session.chrome >= max_calls then Error Resource_limit
        else begin
          session.chrome <- session.chrome @ [descriptor, callback];
          Ok Chrome_registered
        end in
      Ui_task.resolve result
  | Subscribe_event (kind, callback) ->
      let session = invocation.session in
      let result =
        if List.exists (fun (existing, _) -> existing = kind) session.events then Error Invalid_request
        else begin
          session.events <- session.events @ [kind, callback];
          Ok Event_subscribed
        end in
      Ui_task.resolve result
  | Allocate_callback callback ->
      Ui_task.resolve (Ok (Callback_allocated (callback_slot callback)))
  | Register_surface descriptor ->
      let session = invocation.session in
      let result =
        if not session.registering then Error Unsupported
        else if surface_kind descriptor = Sidebar_surface && has_sidebar session then Error Invalid_request
        else if List.exists (fun (existing, _) ->
                  surface_key existing = surface_key descriptor) session.surfaces then Error Invalid_request
        else begin
          session.surfaces <- session.surfaces @ [ descriptor, None ];
          Ok Surface_registered
        end in
      Ui_task.resolve result
  | Set_ui_tree (key, tree) ->
      let session = invocation.session in
      let decode_node () =
        match Plugin_ui.decode tree with
        | Error error -> Error error
        | Ok node -> (
            try Ok (authorize_tree session node)
            with
            | Invalid_image -> Error Plugin_ui.Invalid_url
            | Unregistered_layout -> Error (Plugin_ui.Invalid_field "layout"))
      in
      let store node =
        (* A hide supersedes an in-flight publication before the queued
           lifecycle callback can detach its SDK binding. *)
        if Hashtbl.mem session.hidden_panes key then Ok Ui_tree_updated
        else if List.exists (fun (descriptor, _) -> surface_key descriptor = key) session.surfaces
        then begin
          session.surfaces <-
            List.map (fun (d, current) ->
              if surface_key d = key then (d, Some node) else (d, current)) session.surfaces;
          if not session.registering then !surface_change_hook ();
          Ok Ui_tree_updated
        end
        else if session.renderers = [] then Error Invalid_request
        else if not (String.starts_with ~prefix:"macro-" key) then Error Invalid_request
        else if not (macro_slot_leased session.plugin key) then Error Invalid_request
        else if List.length session.macro_trees >= 256
                && not (List.exists (fun (stored, _) -> stored = key) session.macro_trees)
        then Error Resource_limit
        else begin
          session.macro_trees <-
            (key, node) :: List.filter (fun (stored, _) -> stored <> key) session.macro_trees;
          !macro_change_hook ();
          Ok Ui_tree_updated
        end
      in
      (match decode_node () with
       | Error _ -> Ui_task.resolve (Error Invalid_request)
       | Ok node ->
           (* Media redirect resolution is asynchronous, so every update —
              including ones that need no resolution — carries a generation:
              an in-flight resolution must never overwrite a newer tree. *)
           let generation = bump_ui_tree_generation session key in
           let sources = collect_media_sources [] node in
           (match !network_services_hook (), sources with
            | Some network, _ :: _ ->
                let resolutions =
                  List.map
                    (fun url ->
                      Ui_task.bind (resolve_media_source_cached network session url)
                        (fun result -> Ui_task.resolve (url, result)))
                    sources
                in
                Ui_task.bind (Ui_task.all (Array.of_list resolutions)) (fun results ->
                  let failure, mapping =
                    Array.fold_left
                      (fun (failure, mapping) (url, result) ->
                        match result with
                        | Ok final -> failure, (url, final) :: mapping
                        | Error error -> Some error, mapping)
                      (None, []) results
                  in
                  match failure with
                  | Some _ -> Ui_task.resolve (Error Invalid_request)
                  | None ->
                      (* A superseded or closed update is consumed but not
                         stored: the newer update carries the tree the
                         plugin last asked for. *)
                      if session.closed || current_ui_tree_generation session key <> generation
                      then Ui_task.resolve (Ok Ui_tree_updated)
                      else Ui_task.resolve (store (rewrite_media_sources mapping node)))
            | _, [] | None, _ -> Ui_task.resolve (store node)))
  | Set_surface_visible (key, visible) ->
      let session = invocation.session in
      Ui_task.resolve
        (if List.exists (fun (descriptor, _) -> surface_kind descriptor = Popup_surface
             && surface_key descriptor = key) session.surfaces
         then begin
           !surface_visibility_hook session.plugin key visible;
           Ok Ui_tree_updated
         end
         else Error Invalid_request)
  | Set_surface_anchor (key, anchor) ->
      let session = invocation.session in
      Ui_task.resolve
        (if List.exists (fun (descriptor, _) -> surface_kind descriptor = Popup_surface
             && surface_key descriptor = key) session.surfaces
         then begin
           !surface_anchor_hook session.plugin key anchor;
           Ok Ui_tree_updated
         end
         else Error Invalid_request)
  | Export_surface_png (key, filename) ->
      let session = invocation.session in
      Ui_task.resolve
        (if List.exists (fun (descriptor, _) -> surface_key descriptor = key) session.surfaces
         then
           Result.map
             (fun start_export ->
               invocation.cancel_hooks <- start_export :: invocation.cancel_hooks;
               Surface_exported)
             (!surface_export_png_hook session.plugin key filename)
         else Error Invalid_request)
  | Export_surface_svg (key, filename) ->
      let session = invocation.session in
      Ui_task.resolve
        (match List.find_opt (fun (descriptor, _) -> surface_key descriptor = key) session.surfaces with
         | Some (_, Some tree) ->
             Result.map
               (fun start_export ->
                 invocation.cancel_hooks <- start_export :: invocation.cancel_hooks;
                 Surface_exported)
               (!surface_export_svg_hook session.plugin key tree filename)
         | Some (_, None) | None -> Error Invalid_request)
  | Set_bullet_threading config ->
      !bullet_threading_hook config;
      Ui_task.resolve (Ok Ui_tree_updated)
  | Register_settings_schema schema ->
      let session = invocation.session in
      let result =
        if not session.registering then Error Unsupported
        else if session.settings_schema <> [] then Error Invalid_request
        else match register_settings session schema with
          | () -> Ok Settings_schema_registered
          | exception error ->
              Ui_services.log_error ("Failed to load plugin settings", error);
              Error Runtime_failure in
      Ui_task.resolve result
  | Get_settings ->
      Ui_task.resolve (Ok (Settings (Json.Object invocation.session.settings_values)))
  | Update_setting (key, value) ->
      Ui_task.resolve (write_setting invocation.session key value)
  | Navigate target -> (
      match !navigation_hook with
      | Some hook ->
          hook target;
          Ui_task.resolve (Ok Navigation_accepted)
      | None -> Ui_task.resolve (Error Unsupported))
  | Navigate_backward ->
      !Cmdk_state.nav_back_hook ();
      Ui_task.resolve (Ok Navigation_accepted)
  | Navigate_forward ->
      !Cmdk_state.nav_fwd_hook ();
      Ui_task.resolve (Ok Navigation_accepted)
  | Workspace_request (op, id, before) ->
      let id = if op = "openPane" then
        Plugin_protocol.plugin_id_value invocation.session.plugin ^ "/" ^ id
        else id in
      let caps = invocation.session.capabilities in
      let titles = List.mem Graph_read caps && List.mem Editor_read caps in
      Ui_task.resolve (match !workspace_hook with
        | Some request -> Result.map (fun v -> Host_info v) (request ~titles op id before)
        | None -> Error Unsupported)
  | Get_host_info -> (
      match !host_info_hook with
      | Some project -> Ui_task.resolve (Ok (Host_info (project ())))
      | None -> Ui_task.resolve (Error Unsupported))
  | Write_asset (path, encoding, data) -> (
      match !asset_services_hook () with
      | None -> Ui_task.resolve (Error Unsupported)
      | Some store ->
          map (store.asset_write path encoding data) (fun () -> Asset_written))
  | Read_asset path -> (
      match !asset_services_hook () with
      | None -> Ui_task.resolve (Error Unsupported)
      | Some store -> map (store.asset_read path) (fun value -> Asset_data value))
  | List_assets path -> (
      match !asset_services_hook () with
      | None -> Ui_task.resolve (Error Unsupported)
      | Some store ->
          map (store.asset_list path) (fun entries ->
            Asset_entries (Json.Array (Array.of_list (List.map (fun name -> Json.String name) entries)))))
  | Delete_asset path -> (
      match !asset_services_hook () with
      | None -> Ui_task.resolve (Error Unsupported)
      | Some store -> map (store.asset_delete path) (fun () -> Asset_deleted))
  | (Channel_open _ | Terminal_open _ | Service_call _ | Channel_exec _ | Channel_write _ | Channel_close _) as operation ->
      let owner = plugin_id_value invocation.session.plugin in
      let grant = List.find_map (function Local_services g -> Some g | _ -> None) invocation.session.capabilities in
      (match !channel_services_hook, grant with
       | _, None -> Ui_task.resolve (Error Permission_denied)
       | None, _ -> Ui_task.resolve (Error Unsupported)
       | Some service, Some grant ->
           match operation with
           | Channel_open (Command (name, _)) | Terminal_open (name, _) | Channel_exec (name, _) when not (List.mem name grant.commands) ->
               Ui_task.resolve (Error Permission_denied)
           | Channel_open (Socket url) when not (valid_socket_url url && List.mem url grant.sockets) ->
               Ui_task.resolve (Error Permission_denied)
           | Channel_open target ->
               Ui_task.resolve (Result.map (fun (id, start) ->
                 invocation.cancel_hooks <- start :: invocation.cancel_hooks;
                 Query_result (Json.Object ["channelId", Json.Number (float_of_int id)]))
                 (service.channel_open owner grant target))
           | Terminal_open (name, args) ->
               Ui_task.resolve (Result.map (fun () -> Ui_tree_updated)
                 (service.terminal_open owner grant name args))
           | Service_call (name, input) ->
               if not (List.mem name grant.imports) then Ui_task.resolve (Error Permission_denied)
               else
                 let timeout_ms = int_of_float (invocation.service_deadline -. Ui_services.time_now ()) in
                 let provider = service.service_call ~timeout_ms owner grant name input in
                 (* Cancelling a mapped task only removes its observation. *)
                 invocation.cancel_hooks <- (fun () -> Ui_task.cancel provider) :: invocation.cancel_hooks;
                 map provider (fun value -> Query_result value)
           | Channel_exec (name, args) ->
               map (service.channel_exec owner grant name args) (fun value -> Query_result value)
           | Channel_write (id, binary, data) ->
               Ui_task.resolve (Result.map (fun () -> Ui_tree_updated) (service.channel_write owner id ~binary data))
           | Channel_close id ->
               Ui_task.resolve (if service.channel_close owner id then Ok Ui_tree_updated else Error Invalid_request)
           | _ -> assert false)
  | Network_fetch request -> (
      match !network_services_hook () with
      | None -> Ui_task.resolve (Error Unsupported)
      | Some network ->
          let allow_private =
            match network_grant invocation.session request with
            | Some grant -> grant.network_private
            | None -> false
          in
          map (network.network_fetch ~allow_private request) (fun response -> Network_response response))
  | Network_fetch_stream request -> (
      match !network_services_hook () with
      | None -> Ui_task.resolve (Error Unsupported)
      | Some network ->
          let allow_private =
            match network_grant invocation.session request with
            | Some grant -> grant.network_private
            | None -> false
          in
          map (network.network_fetch_stream invocation.session.plugin ~allow_private request)
            (fun (stream_id, start_stream) ->
              invocation.cancel_hooks <- start_stream :: invocation.cancel_hooks;
              Network_stream_started stream_id))
  | Write_clipboard_text text -> (
      match !ui_action_services_hook () with
      | None -> Ui_task.resolve (Error Unsupported)
      | Some actions -> map (actions.clipboard_write_text text) (fun () -> Ui_tree_updated))
  | Show_toast (message, severity) -> (
      match !ui_action_services_hook () with
      | None -> Ui_task.resolve (Error Unsupported)
      | Some actions ->
          map (actions.show_toast message severity) (fun key ->
            Query_result (Json.Object ["key", Json.String key])))
  | Show_context_menu menu ->
      Ui_task.resolve
        (Result.map (fun () -> Context_menu_shown)
           (!context_menu_hook invocation.session.plugin menu))
  | Network_cancel_stream stream_id -> (
      match !network_services_hook () with
      | None -> Ui_task.resolve (Error Unsupported)
      | Some network ->
          if stream_id < 0 || not (network.network_cancel_stream invocation.session.plugin stream_id) then
            Ui_task.resolve (Error Invalid_request)
          else Ui_task.resolve (Ok Ui_tree_updated))
  | request ->
      match invocation.reads with
      | None -> Ui_task.resolve (Error Unsupported)
      | Some reads ->
          match request with
          | Get_editing_state -> map (reads.editing_state ()) (fun value -> Editing_state value)
          | Get_current_block -> map (reads.current_block ()) (fun value -> Block value)
          | Get_current_page -> map (reads.current_page ()) (fun value -> Current_page value)
          | Get_block identity -> map (reads.get_block identity) (fun value -> Block value)
          | Get_block_tree identity -> map (reads.get_block_tree identity) (fun value -> Block value)
          | Get_page identity -> map (reads.get_page identity) (fun value -> Page value)
          | Get_block_properties identity -> map (reads.block_properties identity) (fun value -> Properties value)
          | Get_page_blocks_tree identity -> map (reads.page_blocks_tree identity) (fun value -> Blocks value)
          | Get_block_children identity -> map (reads.block_children identity) (fun value -> Blocks value)
          | Get_page_linked_references identity ->
              map (reads.page_linked_references identity) (fun value -> Page_linked_references value)
          | Get_sibling_block (direction, identity) ->
              map (reads.sibling_block direction identity) (fun value -> Block value)
          | Get_current_page_blocks_tree ->
              map (reads.current_page_blocks_tree ()) (fun value -> Entity_list value)
          | Get_selected_blocks -> map (reads.selected_blocks ()) (fun value -> Entity_list value)
          | Get_block_property (identity, key) ->
              map (reads.block_property identity key) (fun value -> Property_value value)
          | Get_page_properties identity ->
              map (reads.page_properties identity) (fun value -> Page_properties value)
          | Get_today_page -> map (reads.today_page ()) (fun value -> Page value)
          | Get_all_pages -> map (reads.all_pages ()) (fun value -> Entity_list value)
          | Query_window (id, revision, limit, spec) ->
              Ui_task.bind (reads.query spec) (fun result ->
                Ui_task.resolve (Result.bind result (query_delta invocation.session id revision limit spec)))
          | Datascript_query query -> map (reads.query query) (fun value -> Query_result value)
          | Schema_read request -> map (reads.schema_read request) (fun value -> Query_result value)
          | Simple_query query -> map (reads.simple_query query) (fun value -> Query_result value)
          | Log (level, text) ->
              invocation.diagnostic_bytes <- invocation.diagnostic_bytes + String.length text;
              if invocation.diagnostic_bytes > 8192 then Ui_task.resolve (Error Resource_limit)
              else map (reads.log level text) (fun () -> Logged)
          | Release_window _ | Get_editing_context | Get_plugin_info | Register_editor_command _ | Mutate _
          | Allocate_callback _ | Register_surface _ | Set_ui_tree _
          | Register_settings_schema _ | Get_settings | Update_setting _
          | Navigate _ | Navigate_backward | Navigate_forward
          | Workspace_request _ | Get_host_info | Register_chrome _ | Register_workspace _
          | Write_asset _ | Read_asset _ | List_assets _ | Delete_asset _
          | Channel_open _ | Terminal_open _ | Service_call _ | Channel_exec _ | Channel_write _ | Channel_close _
          | Network_fetch _ | Network_fetch_stream _ | Network_cancel_stream _
          | Write_clipboard_text _ | Show_toast _ | Show_context_menu _
           | Subscribe_event _ | Set_surface_visible _ | Set_surface_anchor _ | Export_surface_png _ | Export_surface_svg _ | Set_bullet_threading _ -> assert false

let capability_covers granted required =
  match granted, required with
  | Local_services _, Local_services _ | Network _, Network _ -> true
  | _ -> granted = required


let dispatch t session invocation request =
  match check t session invocation with
  | Error error -> Ui_task.resolve (Error error)
  | Ok () when not (List.for_all (fun required ->
                     List.exists (fun granted -> capability_covers granted required) session.capabilities)
                    (required_capabilities request)) ->
      Ui_task.resolve (Error Permission_denied)
  | Ok () when (match request with Network_fetch request | Network_fetch_stream request -> not (network_allowed session request) | _ -> false) ->
      Ui_task.resolve (Error Permission_denied)
  | Ok () when invocation.calls >= max_activation_calls -> Ui_task.resolve (Error Resource_limit)
  | Ok () ->
      invocation.calls <- invocation.calls + 1;
      let request_task = service t invocation request in
      let task = Ui_task.bind request_task (fun result ->
        Ui_task.resolve (match check t session invocation, result with
          | Error error, _ | Ok (), Error error -> Error error
          | Ok (), Ok reply ->
              (* asset read payloads follow the asset budget, not the
                 generic message budget. They originate from the host
                 store itself — capped at max_asset_bytes on write — so
                 re-validating the full value tree would only spend time
                 re-measuring what the store already bounded *)
              (match reply with
               | Asset_data _ -> Ok reply
               | _ -> Result.map (fun () -> reply) (validate_value (reply_value reply))))) in
      invocation.cancel_hooks <-
        (fun () -> Ui_task.cancel task; Ui_task.cancel request_task) :: invocation.cancel_hooks;
      task

let get_sibling_block t session invocation ~direction identity =
  Ui_task.bind (dispatch t session invocation (Get_sibling_block (direction, identity)))
    (function
      | Ok (Block block) -> Ui_task.resolve (Ok block)
      | Error error -> Ui_task.resolve (Error error)
      | Ok _ -> invalid_arg "Unexpected sibling block reply")

let read_entities t session invocation request =
  Ui_task.bind (dispatch t session invocation request) (function
    | Ok (Entity_list values) -> Ui_task.resolve (Ok values)
    | Error error -> Ui_task.resolve (Error error)
    | Ok _ -> invalid_arg "Unexpected entity list reply")

let get_current_page_blocks_tree t session invocation =
  read_entities t session invocation Get_current_page_blocks_tree

let get_selected_blocks t session invocation =
  read_entities t session invocation Get_selected_blocks

let get_all_pages t session invocation =
  read_entities t session invocation Get_all_pages

let get_block_property t session invocation identity key =
  Ui_task.bind (dispatch t session invocation (Get_block_property (identity, key))) (function
    | Ok (Property_value value) -> Ui_task.resolve (Ok value)
    | Error error -> Ui_task.resolve (Error error)
    | Ok _ -> invalid_arg "Unexpected property value reply")

let get_page_properties t session invocation identity =
  Ui_task.bind (dispatch t session invocation (Get_page_properties identity)) (function
    | Ok (Page_properties value) -> Ui_task.resolve (Ok value)
    | Error error -> Ui_task.resolve (Error error)
    | Ok _ -> invalid_arg "Unexpected page properties reply")

let get_today_page t session invocation =
  Ui_task.bind (dispatch t session invocation Get_today_page) (function
    | Ok (Page value) -> Ui_task.resolve (Ok value)
    | Error error -> Ui_task.resolve (Error error)
    | Ok _ -> invalid_arg "Unexpected today page reply")

let get_block_tree t session invocation identity =
  Ui_task.bind (dispatch t session invocation (Get_block_tree identity)) (function
    | Ok (Block block) -> Ui_task.resolve (Ok block)
    | Error error -> Ui_task.resolve (Error error)
    | Ok _ -> invalid_arg "Unexpected block tree reply")

let get_page_linked_references t session invocation identity =
  Ui_task.bind (dispatch t session invocation (Get_page_linked_references identity)) (function
    | Ok (Page_linked_references groups) -> Ui_task.resolve (Ok groups)
    | Error error -> Ui_task.resolve (Error error)
    | Ok _ -> invalid_arg "Unexpected page references reply")

let accept_program t session invocation program =
  match check t session invocation with
  | Error error -> Error error
  | Ok () when not (List.mem Editor_command session.capabilities)
               && (actions program <> [] || Option.is_none invocation.reads) -> Error Permission_denied
  | Ok () -> cancel t invocation; Ok program

let close_session t session =
  require_owner t session;
  if not session.closed then begin
    session.closed <- true;
    live_sessions := List.filter (fun live -> live != session) !live_sessions;
    List.iter (fun (d, _) ->
      Hashtbl.remove ui_tree_generations (plugin_id_value session.plugin, surface_key d)) session.surfaces;
    session.surfaces <- [];
    Hashtbl.clear session.query_windows;
    session.macro_trees <- [];
    session.commands <- [];
    if session.renderers <> [] then !macro_change_hook ();
    List.iter (cancel t) session.invocations
  end
