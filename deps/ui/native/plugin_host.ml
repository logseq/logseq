(* Native has no LSPluginCore sandbox. Queries report no loaded plugins;
   commands and SDK requests must report the missing capability. *)

open Promise_ext

type ui_item = { it_pid : string; it_type : string; it_opts : Js.Json.t }

let unavailable capability = "native:LSPluginCore." ^ capability ^ ":unavailable"

let report_unavailable capability =
  Toast.error (I18n.t1 "plugin/remote-error" (unavailable capability))

let reject_unavailable capability =
  Js.Promise.reject (Failure (unavailable capability))

let getf (o : Js.Json.t) (k : string) : Js.Json.t =
  match o with
  | Js.Json.JObject kvs -> (
      match List.assoc_opt k kvs with
      | Some v -> v
      | None -> Js.Json.JNull)
  | _ -> Js.Json.JNull

let jstr o k = Option.value ~default:"" (Js.Json.decodeString (getf o k))
let jbool o k = Option.value ~default:false (Js.Json.decodeBoolean (getf o k))

module Dirty = State_cell.Make (struct
  type t = int
  let name = "plugin_host dirty"
end)

(* one cell per scheduler, memoized: re-creating the cell on every call
   overwrote the reference, so opening the plugins manager reset it —
   bumps then wrote to a cell the sidebar never subscribed to, freezing
   every plugin surface until restart *)
let dirty_signal (owner : Signal.scheduler) : int Signal.signal =
  Signal.value (Dirty.get_or_init owner 0)

let dirty_value (owner : Signal.scheduler) : int Signal.signal =
  dirty_signal owner
let toolbar_items () : ui_item list = []
let diagnostic_plugins () : (string * string) list = []
let slot_id it = "pl-injected-ui-item-pl-" ^ jstr it.it_opts "key" ^ "-" ^ it.it_pid
let inject_toolbar_ui () = ()
let pinned () : string list = []
let toggle_pinned (_ : string) = report_unavailable "togglePinned"
let slash_cmd_tags () : (string * string) list = []
let exec_slash_command ?insert:_ _pid _tag = report_unavailable "execSlashCommand"
let fire_route_changed (_ : Model.route) = ()

let popup_keydown_hook = ref (fun (_ : Js.Json.t) -> ())
let key_listener_installed = ref false

let setup () =
  if not !key_listener_installed then begin
    key_listener_installed := true;
    (* capture phase: only a popup whose live plugin explicitly subscribes
       to portable key events may own strokes; visibility alone is never
       keyboard ownership *)
    Platform.add_document_listener ~capture:true "keydown" (fun event ->
      !popup_keydown_hook event)
  end

let jobj pairs = Js.Json.object_ (Js.Dict.fromList pairs)
let jstr_ s = Js.Json.string s

let get_app_info _a _b _c _d =
  Sdk_util.resolved
    (jobj [ "version", jstr_ Version.app; "supportDb", Js.Json.boolean true ])

let get_info key b c d =
  let* info = get_app_info key b c d in
  match Sdk_util.arg_string key with
  | Some field -> Sdk_util.resolved (getf info field)
  | None -> Sdk_util.resolved info

let check_current_is_db_graph _a _b _c _d =
  Sdk_util.resolved (Js.Json.boolean (Runtime.repo () <> ""))

let theme_mode () =
  match Ui_services.theme_mode () with
  | "system" -> if Ui_services.theme_prefers_dark () then "dark" else "light"
  | mode -> mode

(* App-state keys are public SDK values. Never read arbitrary storage keys. *)
let get_state_from_store path _b _c _d =
  let key =
    match Sdk_util.arg_wire path with
    | Wire.String k | Wire.Array [Wire.String k] -> k
    | _ -> ""
  in
  match key with
  | "ui/theme" -> Sdk_util.resolved (jstr_ (theme_mode ()))
  | "ui/system-theme?" ->
      Sdk_util.resolved (Js.Json.boolean (Ui_services.theme_mode () = "system"))
  | "ui/radix-color" ->
      (match Ui_services.storage_get "radix-color" with
       | Some color -> Sdk_util.resolved (Js.Json.parseExn color)
       | None -> Sdk_util.resolved_nil)
  | _ -> Sdk_util.resolved_nil

let get_user_configs _a _b _c _d =
  let graph = Runtime.repo () in
  let config = (Runtime.model ()).Model.graph_config in
  let language = Ui_services.doc_preferred_lang () in
  let theme = theme_mode () in
  let* date_format =
    if graph = "" then Js.Promise.resolve Export_page.default_date_formatter
    else Export_page.date_formatter graph
  in
  let enabled key = Js.Json.boolean (Wire.get config key <> Some (Wire.Bool false)) in
  Sdk_util.resolved
    (jobj
       [ "preferredThemeMode", jstr_ theme
       ; "preferredFormat", jstr_ "markdown"
       ; "preferredDateFormat", jstr_ date_format
       ; "preferredStartOfWeek", Js.Json.number (float_of_int (Sdk_config.start_of_week config))
       ; "preferredLanguage", jstr_ language
       ; "currentGraph", jstr_ graph
       ; "showBrackets", enabled "ui/show-brackets?"
       ; "enabledFlashcards", enabled "feature/enable-flashcards?"
       ])

let api_methods =
  [ "get_app_info", get_app_info
  ; "get_info", get_info
  ; "check_current_is_db_graph", check_current_is_db_graph
  ; "get_state_from_store", get_state_from_store
  ; "get_user_configs", get_user_configs
  ]

let meth _o method_ _args : Js.Json.t = invalid_arg (unavailable method_)
let installed : Js.Json.t Js.Dict.t = Js.Dict.empty ()

let bump () =
  match !(Dirty.st) with
  | Some s -> Runtime.signal_set s (Runtime.signal_get s + 1)
  | None -> ()

module Popup_visible = State_cell.Make (struct
  (* plugin id, surface key, chrome contribution key that opened it —
     the anchor target is the toolbar button for that contribution *)
  type t = (string * string * string option) option
  let name = "plugin popup visible"
end)

let popup_visible_value owner = Signal.value (Popup_visible.get_or_init owner None)

let popup_anchor_rects : (string, Plugin_protocol.popup_anchor) Hashtbl.t = Hashtbl.create 8
let popup_anchor_table_key id key = id ^ "\000" ^ key
let popup_anchor_rect id key = Hashtbl.find_opt popup_anchor_rects (popup_anchor_table_key id key)

let close_popup () =
  match !(Popup_visible.st) with
  | None -> ()
  | Some cell ->
      (match Runtime.signal_get cell with
       | Some _ -> Runtime.signal_set cell None; bump ()
       | None -> ())

type active_context_menu = {
  menu_epoch : int;
  menu_plugin_id : string;
  menu_request : Plugin_protocol.context_menu_request;
}

module Context_menu = State_cell.Make (struct
  type t = active_context_menu option
  let name = "plugin context menu"
end)

type owned_context_menu = {
  menu : active_context_menu;
  owner_generation : int;
}

let active_context_menu_ref : owned_context_menu option ref = ref None
let context_menu_epoch = ref 0
let prepare_context_menu_hook : (unit -> unit) ref = ref (fun () -> ())
let restore_context_menu_focus_hook : (unit -> unit) ref = ref (fun () -> ())

let install_context_menu_hooks ~prepare ~restore_focus =
  prepare_context_menu_hook := prepare;
  restore_context_menu_focus_hook := restore_focus

let context_menu_value owner =
  Signal.value
    (Context_menu.get_or_init owner
       (Option.map (fun owned -> owned.menu) !active_context_menu_ref))

let set_context_menu next =
  active_context_menu_ref := next;
  let value = Option.map (fun owned -> owned.menu) next in
  Option.iter (fun cell -> Runtime.signal_set cell value) !(Context_menu.st);
  bump ()


let default_threading_config : Plugin_protocol.bullet_threading_config =
  { threading_enabled = false; threading_width = None; threading_color = None }

(* threading state is memoized per scheduler: a single global cell would
   bind the first mounting instance's scheduler, and a later instance in
   the same process (tests, reload) would observe a disposed signal *)
let latest_threading_config = ref default_threading_config
let threading_cells :
  (Signal.scheduler * Plugin_protocol.bullet_threading_config Signal.state) list ref = ref []

let bullet_threading_value owner =
  match List.find_opt (fun (scheduler, _) -> scheduler == owner) !threading_cells with
  | Some (_, cell) -> Signal.value cell
  | None ->
      let cell = Signal.state owner !latest_threading_config in
      threading_cells := (owner, cell) :: !threading_cells;
      Signal.value cell

let () =
  Plugin_broker.bullet_threading_hook := (fun config ->
    latest_threading_config := config;
    List.iter (fun (_, cell) -> Runtime.signal_set cell config) !threading_cells;
    bump ())

let () = Plugin_broker.surface_change_hook := bump

let () =
  Plugin_broker.surface_visibility_hook := (fun plugin key visible ->
    match !(Popup_visible.st) with
    | None -> ()
    | Some cell ->
        let id = Plugin_protocol.plugin_id_value plugin in
        if visible then begin
          Runtime.signal_set cell (Some (id, key, None));
          bump ()
        end else
          (* hide only closes the popup it names — clearing
             unconditionally would close whatever happens to be open *)
          (match Runtime.signal_get cell with
           | Some (open_id, open_key, _) when open_id = id && open_key = key ->
               Runtime.signal_set cell None;
               bump ()
           | _ -> ()))

let () =
  Plugin_broker.surface_anchor_hook := (fun plugin key anchor ->
    let table_key = popup_anchor_table_key (Plugin_protocol.plugin_id_value plugin) key in
    (match anchor with
     | Some anchor -> Hashtbl.replace popup_anchor_rects table_key anchor
     | None -> Hashtbl.remove popup_anchor_rects table_key);
    bump ())

(* Minimal HTTPS fetch through the platform curl binary — the daemon's
   HTTP client is localhost-only and the switch has no TLS stack, so
   marketplace JSON arrives via a background curl process whose result
   is enqueued back onto the app thread (the daemon_client ipc
   pattern). *)
let https_get (url : string) : string option =
  match
    (try
       Some
         (Unix.open_process_args_in "curl"
            [| "curl"; "-sfL"; "--max-time"; "15"; url |])
     with _ -> None)
  with
  | None -> None
  | Some ic -> (
      let b = Buffer.create 16384 in
      (try
         while true do
           Buffer.add_channel b ic 4096
         done
       with End_of_file -> ());
      match Unix.close_process_in ic with
      | Unix.WEXITED 0 ->
          let s = Buffer.contents b in
          if s = "" then None else Some s
      | _ -> None)

(* background curl -> parse -> enqueue the callback on the app thread *)
let https_json (url : string) (k : Js.Json.t -> unit) : unit =
  ignore
    (Thread.create
       (fun () ->
         let j =
           match https_get url with
           | Some body -> (
               try Js.Json.parseExn body with _ -> Js.Json.null)
           | None -> Js.Json.null
         in
         Host.enqueue (fun () -> k j))
       ())

let marketplace_url =
  "https://raw.githubusercontent.com/logseq/marketplace/master/plugins.json"

let marketplace : Js.Json.t Js.Promise.t option ref = ref None

(* cljs plugin-handler/load-marketplace-plugins: packages list, kept on
   the web platform filter; the fetch lands async while the view already
   renders its loading state *)
let marketplace_pkgs ?(refresh = false) (owner : Signal.scheduler) : Js.Json.t Js.Promise.t =
  if refresh then marketplace := None;
  match !marketplace with
  | Some p -> p
  | None -> (
      let p, resolve, _reject = Js.Promise.pending () in
      marketplace := Some p;
      https_json marketplace_url (fun j ->
          let pkgs =
            match Js.Json.decodeArray (getf j "packages") with
            | Some xs ->
                Array.of_list
                  (List.filter
                     (fun pkg ->
                       jbool pkg "web" || not (jbool pkg "effect"))
                     (Array.to_list xs))
            | None -> [||]
          in
          bump ();
          resolve (Js.Json.array pkgs));
      ignore (dirty_signal owner);
      p)

(* cljs plugin-handler/load-marketplace-stats *)
let stats_url =
  "https://raw.githubusercontent.com/logseq/marketplace/master/stats.json"

let marketplace_stats : Js.Json.t Js.Promise.t option ref = ref None

let fetch_stats ?(refresh = false) () : Js.Json.t Js.Promise.t =
  if refresh then marketplace_stats := None;
  match !marketplace_stats with
  | Some p -> p
  | None ->
      let p, resolve, _reject = Js.Promise.pending () in
      marketplace_stats := Some p;
      https_json stats_url (fun j ->
          bump ();
          resolve j);
      p
let call_button_action _pid _action _key = report_unavailable "callButtonAction"
let check_or_update _id _repo _only_check = report_unavailable "checkOrUpdate"
let supports_auto_updates = false
let auto_updates () = false
let set_auto_updates _ = report_unavailable "autoCheckUpdates"
let plugin_logs _ = []
let clear_plugin_logs _ = report_unavailable "clearPluginLogs"
let watch_plugin_logs ~scope:_ _ _ = ()
let update_version _id = None
let plugin_settings_schema _pid : Js.Json.t list = []
let plugin_settings_json _pid : Js.Json.t = jobj []
let plugin_set_setting _pid _k _v = report_unavailable "setSetting"
let replace_plugin_settings _pid _j = report_unavailable "replaceSettings"
let json_pretty (j : Js.Json.t) : string = Js.Json.stringify j

(* cljs plugin-handler/pkg-asset: http(s) urls pass through; relative
   assets resolve under the marketplace packages/ dir *)
let pkg_asset id asset =
  if asset = "" then ""
  else if String.length asset >= 4 && String.sub asset 0 4 = "http"
  then asset
  else
    let rec strip s =
      if String.length s > 0 && (s.[0] = '.' || s.[0] = '/') then
        strip (String.sub s 1 (String.length s - 1))
      else s
    in
    let a = strip asset in
    if a = "" then "" else
      "https://raw.githubusercontent.com/logseq/marketplace/master/packages/"
      ^ id ^ "/" ^ a

(* cljs plugin-handler/gh-repo-url *)
let gh_repo_url repo = "https://github.com/" ^ repo

type pkg_stat = { stars : int; downloads : int }

(* stats.json is keyed by package id; total downloads is summed from
   the release triples *)
let package_stat stats id =
  match Js.Json.decodeObject stats with
  | None -> None
  | Some _ -> (
      let s = getf stats id in
      match Js.Json.decodeObject s with
      | None -> None
      | Some _ ->
          let stars =
            Option.value ~default:0.
              (Js.Json.decodeNumber (getf s "stargazers_count"))
            |> int_of_float
          in
          let downloads =
            match Js.Json.decodeArray (getf s "releases") with
            | Some rels ->
                Array.fold_left
                  (fun acc rel ->
                    match Js.Json.decodeArray rel with
                    | Some r when Array.length r > 2 -> (
                        match Js.Json.decodeNumber r.(2) with
                        | Some n -> acc + int_of_float n
                        | None -> acc)
                    | _ -> acc)
                  0 rels
            | None -> 0
          in
          Some { stars; downloads })
let install_marketplace _pkg = report_unavailable "installMarketplace"
let unregister_plugin _pid = report_unavailable "unregisterPlugin"
let set_plugin_disabled _pid _on = report_unavailable "setDisabled"

let open_settings_pid : string option ref = ref None
let pending_dialog_tab : string option ref = ref None
let hook_app (_ : string) (_ : Js.Json.t) (_ : Js.Json.t) = ()

let fire_sidebar_visible_changed (_ : bool) = ()
let fire_current_graph_changed () = ()
let simple_commands_of_type (_ : string) : (string * string * string) list = []
let exec_simple_command ?args:_ ?ctx:_ (_ : string) (_ : string) =
  report_unavailable "execSimpleCommand"
let item_slot (_ : ui_item) : string = ""
let ui_items_of_type (_ : string) : ui_item list = []
let make_asset_url (_ : Js.Json.t) (_ : Js.Json.t) (_ : Js.Json.t)
    (_ : Js.Json.t) : Js.Json.t Js.Promise.t = reject_unavailable "makeAssetUrl"
let open_pdf_viewer (_ : Js.Json.t) (_ : Js.Json.t) (_ : Js.Json.t)
    (_ : Js.Json.t) : Js.Json.t Js.Promise.t = reject_unavailable "openPDFViewer"

type read_plugin = Plugin_runner.t
let load_read_plugin = Plugin_runner.start_read
let unload_read_plugin = Plugin_runner.discard

type command_plugin = { id : string; generation : int; runner : Plugin_runner.t;
  failed_panes : (string, int) Hashtbl.t;
  pending_reveals : (string, unit ref) Hashtbl.t }
let command_plugins : (string, command_plugin option ref) Hashtbl.t = Hashtbl.create 8
let command_generation = ref 0

(* The portable store is real installed-plugin state on native even though
   the legacy LSPluginCore package surface is unavailable. The toolbar uses
   this both to show the manager button and as the stable fallback anchor
   for plugin popups whose plugin contributes no toolbar button. *)
(* A disabled package has no runner. Keep its manager reachable so that
   unloading the last workspace provider can be undone. *)
let has_packages = ref (fun () -> false)
let has_installed_plugins () =
  !has_packages () ||
  Hashtbl.fold (fun _ slot present ->
    present || Option.fold ~none:false
      ~some:(fun plugin -> Plugin_runner.current plugin.runner) !slot)
    command_plugins false

let load_command_plugin ~renderers ~id ~grants ~source =
  let key = Plugin_protocol.plugin_id_value id in
  (match Hashtbl.find_opt command_plugins key with
   | Some slot when Option.fold ~none:false ~some:(fun plugin ->
       not (Plugin_runner.current plugin.runner)) !slot -> Hashtbl.remove command_plugins key
   | _ -> ());
  if Hashtbl.mem command_plugins key then Ui_task.resolve (Error Plugin_protocol.Invalid_request)
  else if !command_generation = max_int then Ui_task.resolve (Error Plugin_protocol.Resource_limit)
  else begin
    incr command_generation;
    let generation = !command_generation and slot = ref None in
    Hashtbl.add command_plugins key slot;
    let remove () =
      match Hashtbl.find_opt command_plugins key with
      | Some live when live == slot -> Hashtbl.remove command_plugins key
      | Some _ | None -> () in
    let activation = Plugin_runner.start_commands ~renderers ~id ~grants ~source in
    Ui_task.create ~cancel:(fun () ->
      remove ();
      Ui_task.cancel_or_dispose activation (Result.iter Plugin_runner.discard);
      bump ())
      (fun ~resolve ~reject ->
        ignore (Ui_task.catch
          (Ui_task.bind activation (fun result ->
            let result = match result with
              | Error error -> remove (); Error error
              | Ok runner ->
                  let reserved = match Hashtbl.find_opt command_plugins key with
                    | Some live -> live == slot | None -> false in
                  if not reserved then begin
                    Error Plugin_protocol.Cancelled
                  end else begin
                    let plugin = { id=key; generation; runner; failed_panes=Hashtbl.create 4; pending_reveals=Hashtbl.create 4 } in
                    slot := Some plugin;
                    if renderers <> [] then !Plugin_broker.macro_change_hook ();
                    Ok plugin
                  end in
            bump (); resolve result; Ui_task.resolve ()))
          (fun error -> remove (); reject error; Ui_task.resolve ())))
  end

let retire_command_plugin shutdown plugin =
  shutdown plugin.runner;
  (match Hashtbl.find_opt command_plugins plugin.id with
  | Some slot when Option.fold ~none:false
      ~some:(fun live -> live.generation = plugin.generation) !slot ->
      Hashtbl.remove command_plugins plugin.id;
      Option.iter (fun cell ->
        match Runtime.signal_get cell with
        | Some (open_id, _, _) when open_id = plugin.id -> Runtime.signal_set cell None
        | _ -> ()) !(Popup_visible.st)
  | Some _ | None -> ());
  (match !active_context_menu_ref with
   | Some owned
     when owned.menu.menu_plugin_id = plugin.id
          && owned.owner_generation = plugin.generation ->
       set_context_menu None;
       !restore_context_menu_focus_hook ()
   | Some _ | None -> ());
  bump ()

let close_command_plugin = retire_command_plugin Plugin_runner.close
let unload_command_plugin = retire_command_plugin Plugin_runner.discard

(* global fan-out to every live plugin's subscriptions of the kind.
   Graph events are rate-limited: tx batches land many times per second
   while typing, but plugins only need an advisory edge to re-query. *)
let last_graph_fire = ref 0.
(* trailing-edge guard: intermediate graph edges may drop for rate
   limiting, but the final state of a burst must always deliver —
   otherwise the plugin's view of the graph stays stale until some
   unrelated later edit happens to fire *)
let graph_trailing_pending = ref false

let rec fire_event ?only kind args =
  let throttle = kind = Plugin_protocol.Event_graph_changed in
  let now = Unix.gettimeofday () in
  if throttle && now -. !last_graph_fire < 0.3 then begin
    if not !graph_trailing_pending then begin
      graph_trailing_pending := true;
      ignore (Host.set_timeout (fun () ->
        graph_trailing_pending := false;
        fire_event Plugin_protocol.Event_graph_changed (Json.Object [])) 300)
    end
  end
  else begin
    if throttle then last_graph_fire := now;
    (* deferred delivery: events fire from inside broadcast and dispatch
       paths, where invoking a plugin synchronously would reenter the
       invocation machinery mid-cycle. The timer queues behind the
       in-flight work and the runner's FIFO preserves ordering from
       there *)
    ignore (Host.set_timeout (fun () ->
      Plugin_runner.iter_instances (fun id runner ->
        let targeted = match only with None -> true | Some keep -> id = keep in
        (* capture only when the plugin actually subscribes: capture_editor
           snapshots editing state on the invoking thread, and doing that
           per-instance-per-broadcast during a deadline-sensitive command
           invocation was enough to push batch writes over the wall clock
           budget *)
        if targeted && Plugin_runner.current runner
           && Plugin_runner.has_subscription runner kind then
          match Plugin_protocol.plugin_id id with
          | Error _ -> ()
          | Ok pid ->
              let services, reads, writes = Plugin_read_services.capture_editor ~id:pid in
              Plugin_runner.fire_event ~writes runner kind ~args services reads)) 0)
  end

let json_string_field event key =
  match getf event key with
  | value -> (match Js.Json.decodeString value with Some value -> value | None -> "")

let json_bool_field event key =
  match Js.Json.decodeBoolean (getf event key) with
  | Some value -> value
  | None -> false

let popup_keydown event =
  if Option.is_some !active_context_menu_ref then ()
  else
  match !(Popup_visible.st) with
  | None -> ()
  | Some cell -> (
      match Runtime.signal_get cell with
      | Some (plugin_id, _, _) ->
          let key = json_string_field event "key" in
          let args =
            Json.Object
              [ "key", Json.String key
              ; "code", Json.String (json_string_field event "code")
              ; "shift", Json.Bool (json_bool_field event "shiftKey")
              ; "ctrl", Json.Bool (json_bool_field event "ctrlKey")
              ; "alt", Json.Bool (json_bool_field event "altKey")
              ; "meta", Json.Bool (json_bool_field event "metaKey")
              ; "repeat", Json.Bool (json_bool_field event "repeat") ]
          in
          (* Escape is the host-owned evacuation hatch for every plugin
             overlay. Never let editing state, a missing anchor, or the
             asynchronous plugin event path strand the user inside one. *)
          if key = "Escape" then close_popup ();
          let editing_active = Editor_state.editing () <> None in
          (* A floating surface is not a keyboard owner merely by existing.
             Ordinary popup inputs receive keys through normal focus dispatch;
             capture is only for a plugin that explicitly subscribed to the
             portable key event. Otherwise a hover card (or a surface whose
             anchor failed to resolve) would swallow every non-editing
             keystroke in the window. *)
          let key_subscribed = ref false in
          Plugin_runner.iter_instances (fun id runner ->
            if id = plugin_id && Plugin_runner.current runner
               && Plugin_runner.has_subscription runner Plugin_protocol.Event_key
            then key_subscribed := true);
          if (not editing_active) && !key_subscribed then begin
            fire_event ~only:plugin_id Plugin_protocol.Event_key args;
            (* The QuickJS invocation cannot synchronously return a consume
               flag. Escape is delivered to both sides; other strokes are
               capture-owned by the popup. *)
            if key <> "Escape" then begin
              Platform.request_prevent ();
              Platform.request_stop ()
            end
          end
      | None -> ())

let () = popup_keydown_hook := popup_keydown

let fire_theme_mode_changed mode =
  fire_event Plugin_protocol.Event_theme_changed
    (Json.Object ["mode", Json.String mode])

let subscribed kind =
  let found = ref false in
  Plugin_runner.iter_instances (fun _ runner ->
    if Plugin_runner.current runner && Plugin_runner.has_subscription runner kind then found := true);
  !found

let query_edge = ref None
let notify_queries repo reset =
  if subscribed Plugin_protocol.Event_query_changed then match !query_edge with
  | Some (pending_repo, previous) when pending_repo = repo ->
      query_edge := Some (repo, previous || reset)
  | _ ->
      query_edge := Some (repo, reset);
      ignore (Host.set_timeout (fun () ->
        match !query_edge with
        | Some (pending_repo, reset) when pending_repo = repo ->
            query_edge := None;
            if (Runtime.model ()).repo = Some repo then
              Plugin_runner.iter_instances (fun id runner ->
                let kind = Plugin_protocol.Event_query_changed in
                if Plugin_runner.current runner && Plugin_runner.has_subscription runner kind then
                  match Plugin_protocol.plugin_id id with
                  | Error _ -> ()
                  | Ok pid ->
                      let services, reads = Plugin_read_services.capture ~id:pid in
                      Plugin_runner.fire_event runner kind ~args:(Json.Object ["reset", Json.Bool reset]) services reads)
        | _ -> ()) 0)

(* DB subscribers receive each transaction on its originating graph. Query
   observers only need a coalesced invalidation for their latest projection. *)
let fire_db_hooks payload =
  (match Wire.map_get_string payload "repo" with
   | Some repo when (Runtime.model ()).repo = Some repo ->
       let reset = match Wire.get payload "tx-data" with
         | Some (Wire.Array datoms) -> List.length datoms > 512
         | _ -> true in
       notify_queries repo reset
   | _ -> ());
  let kind = Plugin_protocol.Event_db_changed in
  let recipients = ref [] in
  Plugin_runner.iter_instances (fun id runner ->
    if Plugin_runner.current runner && Plugin_runner.has_subscription runner kind then
      recipients := (id, runner) :: !recipients);
  match !recipients, Wire.map_get_string payload "repo", Wire.get payload "delta" with
  | (_ :: _ as subscribers), Some repo, Some delta when (Runtime.model ()).repo = Some repo ->
      let entries field = match Wire.get delta field with
        | Some (Wire.Map pairs) -> pairs
        | _ -> [] in
      let blocks = entries "blocks" and deleted = entries "deleted" in
      let report = match Wire.get payload "tx-data" with
        | Some (Wire.Array datoms) when List.length blocks + List.length deleted <= 512 ->
            let meta = Option.value (Wire.get payload "tx-meta") ~default:(Wire.Map []) in
            let value = Json.Object [
              "blocks", Sdk_convert.json_of_wire (Wire.Array (List.map snd blocks));
              "deletedBlockUuids", Sdk_convert.json_of_wire (Wire.Array (List.map fst deleted));
              "txData", Sdk_convert.tx_data_json datoms;
              "txMeta", Sdk_convert.json_of_wire meta] in
            (match Plugin_protocol.validate_value value with Ok () -> Some value | Error _ -> None)
        | _ -> None in
      if report = None then notify_queries repo true;
      let args = Option.value report ~default:(Json.Object [
        "blocks", Json.Array [||]; "deletedBlockUuids", Json.Array [||];
        "txData", Json.Array [||]; "truncated", Json.Bool true]) in
      ignore (Host.set_timeout (fun () ->
        if (Runtime.model ()).repo = Some repo then
          List.iter (fun (id, runner) ->
            if Plugin_runner.current runner then
              match Plugin_protocol.plugin_id id with
              | Error _ -> ()
              | Ok pid ->
                  let services, reads, writes = Plugin_read_services.capture_editor ~id:pid in
                  Plugin_runner.fire_event ~writes runner kind ~args services reads)
            subscribers) 0)
  | _ -> ()

let workspace_pending = ref false
let workspace_changed () =
  if not !workspace_pending && subscribed Plugin_protocol.Event_workspace_changed then begin
    workspace_pending := true;
    ignore (Host.set_timeout (fun () ->
      workspace_pending := false;
      fire_event Plugin_protocol.Event_workspace_changed (Json.Object [])) 16)
  end

let fire_graph_changed () =
  fire_event Plugin_protocol.Event_graph_changed (Json.Object [])

let fire_settings_changed plugin =
  (* the plugins manager reflects written values through the dirty
     signal; plugin-side and manager-side writes both come through here *)
  bump ();
  fire_event ~only:(Plugin_protocol.plugin_id_value plugin)
    Plugin_protocol.Event_settings_changed (Json.Object [])

let () = Plugin_broker.settings_event_hook := fire_settings_changed

(* Link hover is a debounced host input primitive: QuickJS has no timer
   facility, and the event contract intentionally exposes stable hover
   intent rather than raw pointer noise. The 200 ms dwell/cancel timing
   is part of the input primitive; card composition remains plugin-side. *)
let hover_enter_timer = ref None
let hover_leave_timer = ref None
let hover_entered = ref false
let hover_target = ref None
let hover_pending_enter = ref None

let cancel_timer slot =
  match !slot with
  | Some id -> Host.clear_timeout id; slot := None
  | None -> ()

let json_field json key =
  match json with
  | Json.Object fields -> List.assoc_opt key fields
  | _ -> None

let json_string json key =
  match json_field json key with
  | Some (Json.String value) -> value
  | _ -> ""

let hover_identity args =
  json_string args "url" ^ "\n" ^ json_string args "text"

let hover_with_phase phase args =
  match args with
  | Json.Object fields ->
      Json.Object (List.map (fun (key, value) -> if key = "phase" then key, Json.String phase else key, value) fields)
  | _ -> args

let cancel_enter () =
  cancel_timer hover_enter_timer;
  hover_pending_enter := None

let () =
  Plugin_renderer_hooks.fire_link_hover_hook := (fun args ->
    let phase = json_string args "phase" in
    let identity = hover_identity args in
    let fire value = fire_event Plugin_protocol.Event_link_hover value in
    let schedule_enter () =
      cancel_enter ();
      hover_pending_enter := Some identity;
      hover_enter_timer := Some (Host.set_timeout (fun () ->
        hover_enter_timer := None;
        hover_pending_enter := None;
        hover_entered := true;
        hover_target := Some (identity, args);
        fire args) 200)
    in
    if phase = "enter" then begin
      cancel_timer hover_leave_timer;
      let switching =
        match !hover_target with
        | Some (current, _) -> !hover_entered && current <> identity
        | None -> false
      in
      if switching then begin
        (* Pointer input can deliver the next link's enter before the
           previous link's leave. The enter is proof that the old target
           ended; retire it explicitly instead of letting the global
           entered flag suppress the new dwell. *)
        match !hover_target with
        | Some (_, previous) -> fire (hover_with_phase "leave" previous)
        | None -> ()
      end;
      if switching then begin
        hover_entered := false;
        hover_target := None
      end;
      if not !hover_entered && !hover_pending_enter <> Some identity then
        schedule_enter ()
    end else if phase = "leave" then begin
      if !hover_pending_enter = Some identity then cancel_enter ();
      let current =
        match !hover_target with
        | Some (current, _) when !hover_entered -> current = identity
        | _ -> false
      in
      if current && !hover_leave_timer = None then
        hover_leave_timer := Some (Host.set_timeout (fun () ->
          hover_leave_timer := None;
          hover_entered := false;
          hover_target := None;
          fire args) 200)
    end);
  Plugin_renderer_hooks.fire_macro_hook := (fun plugin ~slot ~name ~arguments ~block_uuid ->
    fire_event ~only:(Plugin_protocol.plugin_id_value plugin)
      Plugin_protocol.Event_macro_render
      (Json.Object
         [ ("slot", Json.String slot)
         ; ("name", Json.String name)
         ; ("arguments", Json.Array (Array.of_list (List.map (fun value -> Json.String value) arguments)))
         ; ("blockUuid", Json.String block_uuid) ]))
let () =
  Plugin_network.stream_cancelled_hook := (fun plugin_id stream_id ->
    Plugin_runner.iter_instances (fun id runner ->
      if id = plugin_id then Plugin_runner.drop_network_stream runner stream_id));
  (* Channel events already run on the owner mailbox. Deliver directly to
     the current runner so a scheduled broadcast cannot outlive its owner. *)
  Plugin_local.install ~emit:(fun plugin_id args consumed ->
    let found = ref false in
    Plugin_runner.iter_instances (fun id runner ->
      if id = plugin_id && Plugin_runner.current runner
         && Plugin_runner.has_subscription runner Plugin_protocol.Event_channel then
        let pid = Result.get_ok (Plugin_protocol.plugin_id id) in
        let services, reads, writes = Plugin_read_services.capture_editor ~id:pid in
        found := true;
        Plugin_runner.fire_event ~writes ~consumed runner Plugin_protocol.Event_channel ~args services reads);
    if not !found then consumed ());
  Plugin_network.install ~emit:(fun plugin_id args ->
    fire_event ~only:plugin_id Plugin_protocol.Event_network args)
let cancel_plugin_io runner =
  let owner = ref None in
  Plugin_runner.iter_instances (fun id candidate ->
    if candidate == runner then owner := Some id);
  Option.iter (fun id -> Plugin_network.cancel_plugin id; Plugin_local.cancel_plugin id) !owner
let () =
  Plugin_runner.close_hook_ref := (fun runner ->
    cancel_plugin_io runner;
    bump ())
let () = Runtime.graph_changed_hook := fire_graph_changed

let portable_commands () =
  Hashtbl.fold (fun id slot result ->
    match !slot with
    | Some plugin when Plugin_runner.current plugin.runner ->
        let id = match Plugin_protocol.plugin_id id with Ok id -> id | Error _ -> assert false in
        List.map (Plugin_protocol.command_handle ~id ~generation:plugin.generation)
          (Plugin_runner.commands plugin.runner) @ result
    | Some _ | None -> result) command_plugins []

type portable_chrome_item = {
  chrome_plugin_id : string;
  chrome_descriptor : Plugin_protocol.chrome_descriptor;
}

(* Toolbar/shortcut items carry their owning plugin id so a press can
   resolve the live instance — descriptors alone lose that link once
   several plugins contribute the same kind. *)
let portable_chrome_items () =
  Hashtbl.fold (fun id slot result ->
    match !slot with
    | Some plugin when Plugin_runner.current plugin.runner ->
        List.map (fun chrome_descriptor -> { chrome_plugin_id = id; chrome_descriptor })
          (Plugin_runner.chrome plugin.runner) @ result
    | Some _ | None -> result) command_plugins []

(* Use the same partition for the header, overflow actions and popup
   anchors. Keep registration order within each plugin. *)
let toolbar_limit = ref 7

let set_toolbar_limit count =
  let count = max 0 (min 7 count) in
  if count <> !toolbar_limit then begin
    toolbar_limit := count;
    bump ()
  end

let toolbar_groups () =
  let items = portable_chrome_items ()
    |> List.filter (fun item ->
        Plugin_protocol.chrome_kind_of item.chrome_descriptor = Plugin_protocol.Chrome_toolbar)
    |> List.stable_sort (fun a b -> String.compare a.chrome_plugin_id b.chrome_plugin_id) in
  List.take !toolbar_limit items, List.drop !toolbar_limit items

let chrome_instance id =
  match Hashtbl.find_opt command_plugins id with
  | Some slot -> (
      match !slot with
      | Some plugin when Plugin_runner.current plugin.runner -> Some plugin
      | Some _ | None -> None)
  | None -> None

let invoke_chrome ?writes ?event_args ~id ~key services reads =
  match chrome_instance id with
  | None -> Ui_task.resolve (Error Plugin_protocol.Cancelled)
  | Some plugin ->
      let invocation = Plugin_runner.invoke_chrome ?writes ?event_args plugin.runner ~key services reads in
      Ui_task.create ~cancel:(fun () ->
        Ui_task.cancel invocation;
        if not (Plugin_runner.current plugin.runner) then close_command_plugin plugin)
        (fun ~resolve ~reject ->
          ignore (Ui_task.catch
            (Ui_task.bind invocation (fun result ->
              if not (Plugin_runner.current plugin.runner) then close_command_plugin plugin;
              resolve result; Ui_task.resolve ()))
            (fun error -> close_command_plugin plugin; reject error; Ui_task.resolve ())))

let command_instance handle =
  let id = Plugin_protocol.plugin_id_value (Plugin_protocol.command_plugin handle) in
  match Hashtbl.find_opt command_plugins id with
  | Some slot ->
      (match !slot with
      | Some plugin when plugin.generation = Plugin_protocol.command_generation handle
                         && Plugin_runner.current plugin.runner -> Some plugin
      | Some _ | None -> None)
  | None -> None

let command_current handle = Option.is_some (command_instance handle)

let command_pending () =
  Hashtbl.fold (fun _ slot pending ->
    pending || Option.fold ~none:false
      ~some:(fun plugin -> Plugin_runner.invoking plugin.runner) !slot)
    command_plugins false

let invoke_command ?writes handle services reads =
  match command_instance handle with
  | None -> Ui_task.resolve (Error Plugin_protocol.Cancelled)
  | Some plugin ->
      let key = Plugin_protocol.command_key (Plugin_protocol.command_metadata handle) in
      let invocation = Plugin_runner.invoke ?writes plugin.runner ~key services reads in
      Ui_task.create ~cancel:(fun () ->
        Ui_task.cancel invocation;
        if not (Plugin_runner.current plugin.runner) then close_command_plugin plugin)
        (fun ~resolve ~reject ->
          ignore (Ui_task.catch
            (Ui_task.bind invocation (fun result ->
              if not (Plugin_runner.current plugin.runner) then close_command_plugin plugin;
              resolve result; Ui_task.resolve ()))
            (fun error -> close_command_plugin plugin; reject error; Ui_task.resolve ())))

(* portable plugin management surface: every live instance with its
   settings schema and effective values, for the plugins view *)
type portable_plugin_info = {
  info_id : string;
  info_settings : (Plugin_protocol.settings_entry * Json.t) list;
  info_alive : bool;
  info_error : Plugin_protocol.error option;
}

let portable_plugin_infos () =
  (* crashed instances stay visible with their error: a plugin that
     vanished from the manager with no explanation was the worst
     debugging experience in device testing *)
  let result = ref [] in
  Plugin_runner.iter_instances (fun id runner ->
    result := { info_id = id
              ; info_settings = Plugin_runner.settings_snapshot runner
              ; info_alive = Plugin_runner.current runner
              ; info_error = Plugin_runner.last_error runner } :: !result);
  List.rev !result

let write_portable_setting ~id key value =
  let outcome = ref None in
  Plugin_runner.iter_instances (fun instance_id runner ->
    if instance_id = id && Plugin_runner.current runner then
      outcome := Some (Plugin_runner.write_setting runner key value));
  match !outcome with
  | Some result -> (match result with Ok _ -> true | Error _ -> false)
  | None -> false


let toggle_popup ?chrome_key id =
  match !(Popup_visible.st) with
  | None -> ()
  | Some cell ->
      let popups =
        match Hashtbl.find_opt command_plugins id with
        | Some slot -> (
            match !slot with
            | Some plugin ->
                List.filter_map (fun (descriptor, _) ->
                  if Plugin_protocol.surface_kind descriptor <> Plugin_protocol.Popup_surface then None
                  else Some (Plugin_protocol.surface_key descriptor))
                  (Plugin_runner.surfaces plugin.runner)
            | None -> [])
        | None -> [] in
      (* multi-item plugins (journals-calendar's Today button beside
         the calendar entry) must not open the popup from every item:
         only the plugin's first toolbar contribution — the primary
         surface entry — auto-toggles *)
      let first_toolbar_key =
        match Hashtbl.find_opt command_plugins id with
        | Some slot -> (
            match !slot with
            | Some plugin ->
                Plugin_runner.chrome plugin.runner
                |> List.filter_map (fun descriptor ->
                       if Plugin_protocol.chrome_kind_of descriptor = Plugin_protocol.Chrome_toolbar
                       then Some (Plugin_protocol.chrome_key descriptor) else None)
                |> (fun keys -> (match keys with k :: _ -> Some k | [] -> None))
            | None -> None)
        | None -> None
      in
      let is_primary_entry =
        match chrome_key, first_toolbar_key with
        | Some pressed, Some first -> pressed = first
        | None, _ -> true
        | Some _, None -> true
      in
      (match popups with
       | [key] when is_primary_entry ->
           (* only an unambiguous single popup auto-toggles; a plugin
              with several popups drives visibility explicitly through
              setPopupVisible *)
           let current = Signal.get_state cell in
           Runtime.signal_set cell
             (match current with
              | Some (open_id, open_key, _) when open_id = id && open_key = key -> None
              | _ -> Some (id, key, chrome_key));
           bump ()
       | _ -> ())

let popup_anchor_target id chrome_key =
  let visible, _ = toolbar_groups () in
  let matches item =
    item.chrome_plugin_id = id &&
    match chrome_key with
    | None -> true
    | Some key -> Plugin_protocol.chrome_key item.chrome_descriptor = key in
  match List.find_opt matches visible with
  | Some item -> Some ("plugin-toolbar-" ^ id ^ "-" ^ Plugin_protocol.chrome_key item.chrome_descriptor)
  | None -> Some "plugin-toolbar-plugins-manager"

let invoke_chrome_toolbar_now ~id ~key =
  match Plugin_protocol.plugin_id id with
  | Error _ -> ()
  | Ok pid ->
      let services, reads, writes = Plugin_read_services.capture_editor ~id:pid in
      ignore (invoke_chrome ~writes ~id ~key services reads)

let invoke_chrome_toolbar = invoke_chrome_toolbar_now

let invoke_chrome_block_context ~id ~key ?(occurrence_id = None) ?(occurrence_type = None) uuid =
  match Plugin_protocol.plugin_id id with
  | Error _ -> ()
  | Ok pid ->
      let services, reads, writes = Plugin_read_services.capture_editor ~id:pid in
      ignore
        (invoke_chrome ~writes ~id ~key services reads
           ~event_args:(Json.Object
              ([ "blockUuid", Json.String uuid ]
               @ (match occurrence_id with
                  | Some occurrence -> [ "occurrenceId", Json.String occurrence ]
                  | None -> [])
              @ (match occurrence_type with
                 | Some kind -> [ "occurrenceType", Json.String kind ]
                 | None -> []))))


let invoke_chrome_after_editor_drain ?event_args ~selected_override ~id ~key () =
  ignore
    (Editor_actions.after_pending_input (fun () ->
       (match Plugin_protocol.plugin_id id with
        | Error _ -> ()
        | Ok pid ->
            let services, reads, writes = Plugin_read_services.capture_editor_with_selection ~id:pid selected_override in
            ignore (invoke_chrome ~writes ?event_args ~id ~key services reads));
       Js.Promise.resolve ())
     |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("plugin chrome editor drain failed", error);
          Js.Promise.resolve ()))

let invoke_external ~id ~group ~key ~payload =
  let arg = Option.fold ~none:Json.Null ~some:(fun s -> Json.String s) payload in
  match group with
  | "models" ->
      fire_event ~only:id Plugin_protocol.Event_external_model
        (Json.Object ["key", Json.String key; "payload", arg])
  | "commands" ->
      let matches item =
        item.chrome_plugin_id = id && Plugin_protocol.chrome_key item.chrome_descriptor = key &&
        match Plugin_protocol.chrome_kind_of item.chrome_descriptor with
        | Chrome_command_palette | Chrome_shortcut -> true
        | Chrome_toolbar | Chrome_block_context_menu -> false in
      if List.exists matches (portable_chrome_items ()) then
        let event_args = Json.Object ["pid", Json.String id; "key", Json.String key;
                                      "args", Json.Array [|arg|]] in
        invoke_chrome_after_editor_drain ~event_args ~id ~key
          ~selected_override:(Editor_actions.selected_uuids ()) ()
  | _ -> ()

let invoke_chrome_toolbar_click ~id ~key =
  (* The selection is invocation context, just as in the original plugin
     host: capture it when the command is invoked, before opening the
     popup or draining the editor can clear the visual selection. The
     invocation itself still runs after the editor drain, and write
     coherence is measured against the post-drain live editor state. *)
  let selected_override = Editor_actions.selected_uuids () in
  toggle_popup ~chrome_key:key id;
  invoke_chrome_after_editor_drain ~selected_override ~id ~key ()

(* Portable command-palette contributions reuse chrome callbacks. They
   reuse the legacy plugin command id shape so cmdk needs no special UI. *)
let palette_commands () : Commands_data.cmd list =
  List.filter_map
    (fun item ->
      let descriptor = item.chrome_descriptor in
      if Plugin_protocol.chrome_kind_of descriptor = Plugin_protocol.Chrome_command_palette then
        Some
          { Commands_data.id = "plugin." ^ item.chrome_plugin_id ^ "/" ^ Plugin_protocol.chrome_key descriptor
          ; label = Plugin_protocol.chrome_label_of descriptor
          ; i18n = false
          ; dev = false
          ; sc = Commands_data.Unbound
          }
      else None)
    (portable_chrome_items ())

let exec_palette_command (cid : string) =
  if String.starts_with ~prefix:"plugin." cid then
    let rest = String.sub cid 7 (String.length cid - 7) in
    match String.rindex_opt rest '/' with
    | Some i ->
        let id = String.sub rest 0 i in
        let key = String.sub rest (i + 1) (String.length rest - i - 1) in
        let selected_override = Editor_actions.selected_uuids () in
        toggle_popup id;
        invoke_chrome_after_editor_drain ~selected_override ~id ~key ()
    | None -> ()

(* Single-stroke chord match against shortcut-kind contributions,
   canonicalized exactly like the host keymap (sorted modifiers with the
   host's platform-dependent ctrl/mod folding). Returns true when a
   contribution claimed the chord — callers only consult this on strokes
   the host keymap left dead, so host bindings always win conflicts. *)
let canonical_key_name = function
  | "[" -> "open-square-bracket"
  | "]" -> "close-square-bracket"
  | " " -> "space"
  | "arrowleft" -> "left"
  | "arrowright" -> "right"
  | "arrowup" -> "up"
  | "arrowdown" -> "down"
  | key -> key

let canonical_chord_binding b =
  match List.rev (String.split_on_char '+' b) with
  | key :: ms -> Shortcut_key.canonical_stroke ms (canonical_key_name key)
  | [] -> b

let fire_shortcut_chord stroke =
  let hit =
    List.find_opt
      (fun item ->
        Plugin_protocol.chrome_kind_of item.chrome_descriptor = Plugin_protocol.Chrome_shortcut
        && (match Plugin_protocol.chrome_binding_of item.chrome_descriptor with
            | Some binding -> canonical_chord_binding binding = stroke
            | None -> false))
      (portable_chrome_items ())
  in
  match hit with
  | None -> false
  | Some item ->
      invoke_chrome_toolbar ~id:item.chrome_plugin_id
        ~key:(Plugin_protocol.chrome_key item.chrome_descriptor);
      true

type portable_surface = {
  surface_id : string;
  surface_descriptor : Plugin_protocol.surface_descriptor;
  surface_tree : Plugin_ui.node option;
  surface_failed : bool;
}

let portable_surfaces () =
  Hashtbl.fold (fun id slot result ->
    match !slot with
    | Some plugin when Plugin_runner.current plugin.runner ->
        List.map (fun (surface_descriptor, surface_tree) ->
          { surface_id = id; surface_descriptor; surface_tree;
            surface_failed = Hashtbl.mem plugin.failed_panes (Plugin_protocol.surface_key surface_descriptor) })
          (Plugin_runner.surfaces plugin.runner) @ result
    | Some _ | None -> result) command_plugins []

let surface_instance id =
  match Hashtbl.find_opt command_plugins id with
  | Some slot -> (
      match !slot with
      | Some plugin when Plugin_runner.current plugin.runner -> Some plugin
      | Some _ | None -> None)
  | None -> None

let surface_instance_for_generation id generation =
  match surface_instance id with
  | Some plugin when plugin.generation = generation -> Some plugin
  | Some _ | None -> None

let invoke_plugin_event ?writes plugin ~slot ~args services reads =
  let invocation = Plugin_runner.invoke_event ?writes plugin.runner ~slot ~args services reads in
  Ui_task.create ~cancel:(fun () ->
    Ui_task.cancel invocation;
    if not (Plugin_runner.current plugin.runner) then close_command_plugin plugin)
    (fun ~resolve ~reject ->
      ignore (Ui_task.catch
        (Ui_task.bind invocation (fun result ->
          if not (Plugin_runner.current plugin.runner) then close_command_plugin plugin;
          resolve result; Ui_task.resolve ()))
        (fun error -> close_command_plugin plugin; reject error; Ui_task.resolve ())))

let invoke_surface_event ?writes ~id ~slot ~args services reads =
  match surface_instance id with
  | None -> Ui_task.resolve (Error Plugin_protocol.Cancelled)
  | Some plugin -> invoke_plugin_event ?writes plugin ~slot ~args services reads

let send_pane_event plugin (slot, key, event) =
  (* Failed creations have no instance to suspend or resume. Only Retry
     can open them again. *)
  if (match event with `Visibility _ -> Hashtbl.mem plugin.failed_panes key | _ -> false)
  then () else
  let id = plugin.id in
  let ticket = ref () in
  (match event with
   | `Open | `Visibility true -> Hashtbl.replace plugin.pending_reveals key ticket
   | `Close | `Visibility false -> Hashtbl.remove plugin.pending_reveals key);
  let fields = match event with
    | `Visibility visible -> ["opened", Json.Bool true; "visible", Bool visible]
    | `Open | `Close ->
        Hashtbl.remove plugin.failed_panes key;
        let pane = if event = `Close then None else
          List.find_map (fun (d, _) ->
            if Plugin_protocol.surface_key d = key then Plugin_protocol.surface_opening d
            else None) (Plugin_runner.surfaces plugin.runner) in
        ("opened", Json.Bool (event = `Open)) ::
          (match pane with
           | Some (_, leaf) -> ["paneId", Json.String (Layout_state.workspace_key leaf)]
           | None -> []) in
  let args = Json.Object (("key", Json.String key) :: fields) in
  let services, reads = Plugin_read_services.capture ~id:(Result.get_ok (Plugin_protocol.plugin_id id)) in
  ignore (Ui_task.bind (invoke_surface_event ~id ~slot ~args services reads) (fun _ ->
    (* Older callbacks can finish after the host has queued another hide or reveal. *)
    if Plugin_runner.current plugin.runner &&
       Option.fold ~none:false ~some:(fun current -> current == ticket)
         (Hashtbl.find_opt plugin.pending_reveals key) then begin
      Hashtbl.remove plugin.pending_reveals key;
      (* A close or graph switch can retire the opening while creation is pending. *)
      match List.find_opt (fun (d, _) -> Plugin_protocol.surface_key d = key)
              (Plugin_runner.surfaces plugin.runner) with
      | Some (_, None) ->
          Hashtbl.replace plugin.failed_panes key slot;
          bump ()
      | _ -> ()
    end;
    Ui_task.resolve ()))

let retry_pane ~id ~key =
  Option.iter (fun plugin ->
    Option.iter (fun slot -> send_pane_event plugin (slot, key, `Open); bump ())
      (Hashtbl.find_opt plugin.failed_panes key)) (surface_instance id)

let observed_repo = ref None
let sync_panes ~repo openings =
  if repo <> !observed_repo then begin
    observed_repo := repo;
    Option.iter (fun graph -> notify_queries graph true) repo
  end;
  let send (plugin, events) =
    List.iter (fun event ->
      if Plugin_runner.current plugin.runner then send_pane_event plugin event) events in
  Hashtbl.fold (fun _ entry acc -> match !entry with
    | Some p when Plugin_runner.current p.runner ->
        let events = Plugin_runner.sync_panes p.runner ~repo openings in
        if events = [] then acc else (p, events) :: acc
    | _ -> acc) command_plugins [] |> List.iter send

let () =
  Plugin_renderer_hooks.dispatch_macro_hook := (fun plugin ~slot ~args ->
    let id = Plugin_protocol.plugin_id_value plugin in
    let services, reads, writes = Plugin_read_services.capture_editor ~id:plugin in
    ignore (invoke_surface_event ~writes ~id ~slot ~args services reads))

let dispatch_context_menu_event ~id ~generation ~slot ~args =
  match Plugin_protocol.plugin_id id, surface_instance_for_generation id generation with
  | Ok pid, Some plugin ->
      let services, reads, writes = Plugin_read_services.capture_editor ~id:pid in
      ignore (invoke_plugin_event ~writes plugin ~slot ~args services reads)
  | _ -> ()

let dismiss_context_menu_without_focus () =
  match !active_context_menu_ref with
  | Some owned ->
      set_context_menu None;
      Option.iter (fun slot ->
        dispatch_context_menu_event
          ~id:owned.menu.menu_plugin_id
          ~generation:owned.owner_generation
          ~slot ~args:Json.Null)
        owned.menu.menu_request.Plugin_protocol.menu_on_dismiss
  | None -> ()

let select_context_menu ~epoch ~id =
  match !active_context_menu_ref with
  | Some owned when owned.menu.menu_epoch = epoch ->
      set_context_menu None;
      !restore_context_menu_focus_hook ();
      dispatch_context_menu_event
        ~id:owned.menu.menu_plugin_id
        ~generation:owned.owner_generation
        ~slot:owned.menu.menu_request.Plugin_protocol.menu_on_select
        ~args:(Json.Object [ "id", Json.String id ])
  | Some _ | None -> ()

let dismiss_context_menu ~epoch =
  match !active_context_menu_ref with
  | Some owned when owned.menu.menu_epoch = epoch ->
      set_context_menu None;
      !restore_context_menu_focus_hook ();
      Option.iter (fun slot ->
        dispatch_context_menu_event
          ~id:owned.menu.menu_plugin_id
          ~generation:owned.owner_generation
          ~slot ~args:Json.Null)
        owned.menu.menu_request.Plugin_protocol.menu_on_dismiss
  | Some _ | None -> ()

let () =
  Plugin_broker.context_menu_hook := (fun plugin request ->
    let id = Plugin_protocol.plugin_id_value plugin in
    (* Context menus are transient interaction overlays tied to a live,
       published runner. Reject requests issued during activation before the
       runner is ready so startup menus can never drop onDismiss or outlive
       a failed/cancelled load. *)
    match surface_instance id with
    | None -> Error Plugin_protocol.Invalid_request
    | Some owner ->
        !prepare_context_menu_hook ();
        dismiss_context_menu_without_focus ();
        incr context_menu_epoch;
        set_context_menu
          (Some
             { owner_generation = owner.generation
             ; menu =
                 { menu_epoch = !context_menu_epoch
                 ; menu_plugin_id = id
                 ; menu_request = request } });
        Ok ())
