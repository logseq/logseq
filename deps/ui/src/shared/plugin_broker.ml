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
type network_services = {
  network_fetch : allow_private:bool -> network_request -> (network_response, error) result Ui_task.t;
  network_fetch_stream : plugin_id -> allow_private:bool -> network_request -> ((int * (unit -> unit)), error) result Ui_task.t;
  network_cancel_stream : plugin_id -> int -> bool;
}
type t = { identity : unit ref }
type session = {
  broker : t;
  plugin : plugin_id;
  capabilities : capability list;
  mutable closed : bool;
  mutable invocations : invocation list;
  mutable registering : bool;
  mutable commands : (command_descriptor * callback_id) list;
  mutable chrome : (chrome_descriptor * callback_id) list;
  mutable events : (event_kind * callback_id) list;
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
   host router, so the host registers a handler here. The bool is true
   when the target should open in the right sidebar instead of the main
   view. *)
(* None until the app shell installs its router integration; navigation
   requests then fail closed with Unsupported instead of silently
   resolving without effect. *)
(* fires after a plugin writes one of its own settings, carrying the
   writer's identity — the host wires it to the settings-changed event
   fan-out, which must reach only that plugin: other plugins' settings
   did not change *)
let settings_event_hook : (plugin_id -> unit) ref = ref (fun _ -> ())

(* persistence is platform-specific (the native host writes files, the
   web host would use storage): the broker owns the semantics, the host
   owns the bytes. Load is consulted once when a session opens, persist
   fires after every accepted write with the full current values *)
let settings_load_hook : (plugin_id -> (string * Json.t) list) ref = ref (fun _ -> [])
let settings_persist_hook : (plugin_id -> (string * Json.t) list -> unit) ref = ref (fun _ _ -> ())

let navigation_hook = ref None

(* None until the shell installs its asset store; asset requests fail
   closed with Unsupported before that. *)
let asset_services_hook : (unit -> asset_services option) ref = ref (fun () -> None)

(* None until the shell installs its platform HTTP service. Network requests
   fail closed with Unsupported before that; manifest capability and domain
   policy are broker-enforced before this hook is consulted. *)
let network_services_hook : (unit -> network_services option) ref = ref (fun () -> None)

(* Platform clipboard/toast hooks. These are generic host UI actions, not
   kanban- or plugin-domain services, and fail closed until a shell binds
   its platform implementation. *)
let ui_action_services_hook : (unit -> ui_action_services option) ref = ref (fun () -> None)

(* Host projection: graph identity and user preferences plugins are
   allowed to see. The shell installs this with its live state; requests
   fail closed with Unsupported before that. *)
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
      registering = true; commands = []; chrome = []; surfaces = [];
      macro_trees = []; renderers;
      settings_schema = []; settings_values = !settings_load_hook plugin; events = [] }
  in
  live_sessions := session :: !live_sessions;
  session

let session_current t session =
  require_owner t session;
  not session.closed

let activate_commands t session =
  require_owner t session;
  if session.closed then Error Cancelled
  else if not session.registering then Error Invalid_request
  else begin
    session.registering <- false;
    if session.renderers <> [] then !macro_change_hook ();
    Ok ()
  end

let commands t session =
  require_owner t session;
  if session.closed || session.registering then [] else List.map fst session.commands

let surfaces t session =
  require_owner t session;
  if session.closed || session.registering then [] else session.surfaces

let surface_tree t session ~key =
  require_owner t session;
  match List.find_opt (fun (descriptor, _) -> surface_key descriptor = key) session.surfaces with
  | Some (_, tree) -> tree
  | None -> None

let session_renderers _t session = session.renderers

let macro_tree _t session ~key =
  match List.find_opt (fun (stored, _) -> stored = key) session.macro_trees with
  | Some (_, node) -> Some node
  | None -> None

let renderer_token_valid token =
  let body = if String.length token > 0 && token.[0] = ':' then String.sub token 1 (String.length token - 1) else token in
  String.length body >= 1 && String.length body <= 64
  && String.for_all (fun c -> (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c = '-' || c = '_') body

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
  let invocation = { session; services; reads; writes; retired = false; calls = 0;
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
  | Mutate _ -> [Graph_write]
  | Datascript_query _ | Simple_query _ -> [Graph_read; Db_query]
  | Register_editor_command _ | Register_chrome _ -> [Editor_command]
  | Subscribe_event (Event_network, _) -> [Network { network_domains = []; network_private = false }]
  (* link-hover payloads carry only the gesture's phase, the anchor's URL
     and rendered label text, and viewport geometry — no graph data beyond
     what the reader already sees on screen, same exposure class as
     macro-render occurrences, so no graph-read authority is required. *)
  | Subscribe_event _ -> []
  | Allocate_callback _ -> []
  | Register_surface _ -> [Editor_command]
  | Set_ui_tree _ | Set_surface_visible _ | Set_surface_anchor _ | Export_surface_png _ | Export_surface_svg _ | Set_bullet_threading _ -> [Editor_command]
  | Register_settings_schema _ -> []
  | Get_settings | Update_setting _ -> []
  (* Navigation that can materialize a page is a write: main-pane journal
     and title routes create the target on the fly, so a plugin with no
     write authority must not reach them. Sidebar intents stay read-only
     — their path is lookup-only and never persists anything. *)
  | Navigate (Navigate_journal _) | Navigate (Navigate_page (Page_name _)) -> [Graph_write]
  | Navigate _ | Open_sidebar _ | Navigate_backward | Navigate_forward -> []
  | Get_host_info -> []
  | Write_asset _ | Read_asset _ | List_assets _ | Delete_asset _ -> [Assets]
  | Network_fetch _ | Network_fetch_stream _ | Network_cancel_stream _ -> [Network { network_domains = []; network_private = false }]
  | Write_clipboard_text _ | Show_toast _ -> [Editor_command]

(* shared write path for plugin settings — used both by the runtime
   dispatch and by host-side settings UI editing *)
let write_setting session key value =
  match List.find_opt (fun entry -> settings_key entry = key) session.settings_schema with
  | None -> Error Invalid_request
  | Some entry ->
      if not (valid_setting_value entry value) then Error Invalid_request
      else begin
        session.settings_values <-
          (key, value) :: List.remove_assoc key session.settings_values;
        !settings_persist_hook session.plugin session.settings_values;
        !settings_event_hook session.plugin;
        Ok Setting_updated
      end

(* resolved settings for host UI: every schema key with its effective
   value (written value or declared default) *)
let settings_snapshot t session =
  require_owner t session;
  List.filter_map (fun entry ->
    let key = settings_key entry in
    match List.assoc_opt key session.settings_values with
    | Some value -> Some (entry, value)
    | None -> (
        match settings_default entry with
        | Some value -> Some (entry, value)
        (* schema entries without a default still render: the manager UI
           must expose a control for every declared setting, otherwise an
           unset setting is unreachable *)
        | None -> Some (entry, Json.Null)))
    session.settings_schema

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

(* Images are validated where the tree enters the host because the wire
   tree itself cannot express the plugin's network grant. The accepted
   tree carries only the resulting private-connection bit; the renderer
   forwards that bit to the platform image loader, which therefore never
   has to trust a plugin-supplied policy field. *)
let rec authorize_images session node =
  let open Plugin_ui in
  let children values = Array.map (authorize_images session) values in
  match node with
  | Image image ->
      (match remote_image_grant session image.image_source with
       | None -> raise Invalid_image
       | Some allow_private ->
           Image { image with image_allow_private = allow_private })
  | Button record -> Button { record with children = children record.children }
  | Overlay record -> Overlay { record with children = children record.children }
  | Grid record -> Grid { record with children = children record.children }
  | Column record -> Column { record with children = children record.children }
  | Row record -> Row { record with children = children record.children }
  | Aligned record -> Aligned { record with child = authorize_images session record.child }
  | Hoverable record -> Hoverable { record with child = authorize_images session record.child }
  | Scroll record -> Scroll { record with child = authorize_images session record.child }
  | Canvas record ->
      Canvas
        { record with
          children =
            Array.map
              (function
                | Canvas_node child ->
                    Canvas_node { child with child = authorize_images session child.child }
                | Canvas_path _ as path -> path)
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
      Drop_target { target with target_child = authorize_images session target.target_child }
  | Drag_source source ->
      Drag_source { source with source_child = authorize_images session source.source_child }
  | Text _ | Text_input _ | Checkbox _ | Link _ | Math _ | Circle _ | Slider _
  | Divider | Spacer _ | Progress _ | Block _ -> node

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
      let plugin_id = fst lease in
      List.iter
        (fun session ->
          if Plugin_protocol.plugin_id_value session.plugin = plugin_id then
            session.macro_trees <-
              List.filter (fun (stored, _) -> stored <> key) session.macro_trees)
        !live_sessions;
      !macro_change_hook ()


let service t invocation request =
  let map task f = Ui_task.bind task (fun result -> Ui_task.resolve (Result.map f result)) in
  match request with
  | Get_editing_context ->
      map (invocation.services.get_editing_context ()) (fun value -> Editing_context value)
  | Get_plugin_info -> Ui_task.resolve (Ok (Plugin_info
        (invocation.session.plugin, invocation.session.capabilities)))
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
            try Ok (authorize_images session node)
            with Invalid_image -> Error Plugin_ui.Invalid_url)
      in
      let store_surface () =
        match decode_node () with
        | Error _ -> Error Invalid_request
        | Ok node ->
            session.surfaces <-
              List.map (fun (d, current) ->
                if surface_key d = key then (d, Some node) else (d, current)) session.surfaces;
            !surface_change_hook ();
            Ok Ui_tree_updated
      in
      let store_macro () =
        if session.renderers = [] then Error Invalid_request
        else if not (String.starts_with ~prefix:"macro-" key) then Error Invalid_request
        else if not (macro_slot_leased session.plugin key) then Error Invalid_request
        else if List.length session.macro_trees >= 256
                && not (List.exists (fun (stored, _) -> stored = key) session.macro_trees)
        then Error Resource_limit
        else
          match decode_node () with
          | Error _ -> Error Invalid_request
          | Ok node ->
              session.macro_trees <-
                (key, node) :: List.filter (fun (stored, _) -> stored <> key) session.macro_trees;
              !macro_change_hook ();
              Ok Ui_tree_updated
      in
      Ui_task.resolve
        (if List.exists (fun (descriptor, _) -> surface_key descriptor = key) session.surfaces
         then store_surface ()
         else store_macro ())
  | Set_surface_visible (key, visible) ->
      let session = invocation.session in
      Ui_task.resolve
        (if List.exists (fun (descriptor, _) -> surface_key descriptor = key) session.surfaces
         then begin
           !surface_visibility_hook session.plugin key visible;
           Ok Ui_tree_updated
         end
         else Error Invalid_request)
  | Set_surface_anchor (key, anchor) ->
      let session = invocation.session in
      Ui_task.resolve
        (if List.exists (fun (descriptor, _) -> surface_key descriptor = key) session.surfaces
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
        else begin
          session.settings_schema <- schema;
          Ok Settings_schema_registered
        end in
      Ui_task.resolve result
  | Get_settings ->
      let session = invocation.session in
      let resolved = List.filter_map (fun entry ->
        let key = settings_key entry in
        match List.assoc_opt key session.settings_values with
        | Some value -> Some (key, value)
        | None -> (
            match settings_default entry with
            | Some value -> Some (key, value)
            | None -> None))
        session.settings_schema in
      Ui_task.resolve (Ok (Settings (Json.Object resolved)))
  | Update_setting (key, value) ->
      Ui_task.resolve (write_setting invocation.session key value)
  | Navigate target -> (
      match !navigation_hook with
      | Some hook ->
          hook target ~in_sidebar:false;
          Ui_task.resolve (Ok Navigation_accepted)
      | None -> Ui_task.resolve (Error Unsupported))
  | Open_sidebar target -> (
      match !navigation_hook with
      | Some hook ->
          hook target ~in_sidebar:true;
          Ui_task.resolve (Ok Navigation_accepted)
      | None -> Ui_task.resolve (Error Unsupported))
  | Navigate_backward ->
      Ui_services.nav_back ();
      Ui_task.resolve (Ok Navigation_accepted)
  | Navigate_forward ->
      Ui_services.nav_forward ();
      Ui_task.resolve (Ok Navigation_accepted)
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
          | Datascript_query query -> map (reads.query query) (fun value -> Query_result value)
          | Simple_query query -> map (reads.simple_query query) (fun value -> Query_result value)
          | Log (level, text) ->
              invocation.diagnostic_bytes <- invocation.diagnostic_bytes + String.length text;
              if invocation.diagnostic_bytes > 8192 then Ui_task.resolve (Error Resource_limit)
              else map (reads.log level text) (fun () -> Logged)
          | Get_editing_context | Get_plugin_info | Register_editor_command _ | Mutate _
          | Allocate_callback _ | Register_surface _ | Set_ui_tree _
          | Register_settings_schema _ | Get_settings | Update_setting _
          | Navigate _ | Open_sidebar _ | Navigate_backward | Navigate_forward
          | Get_host_info | Register_chrome _
          | Write_asset _ | Read_asset _ | List_assets _ | Delete_asset _
          | Network_fetch _ | Network_fetch_stream _ | Network_cancel_stream _
          | Write_clipboard_text _ | Show_toast _
           | Subscribe_event _ | Set_surface_visible _ | Set_surface_anchor _ | Export_surface_png _ | Export_surface_svg _ | Set_bullet_threading _ -> assert false

let capability_covers granted required =
  match granted, required with
  | Network _, Network _ -> true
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
    session.macro_trees <- [];
    session.commands <- [];
    if session.renderers <> [] then !macro_change_hook ();
    List.iter (cancel t) session.invocations
  end
