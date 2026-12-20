(* Web cmdk host — thin shell over the shared Cmdk_host_core, supplying
   the browser env: JS primitives, plugin-runtime themes, and the
   Web_dom keydown extraction (which needs keyCode and selection
   positions the portable event record does not carry). *)

module Svs = Cmdk_services
module D = Web_dom

external js_random : unit -> float = "random" [@@mel.scope "Math"]

(* String.prototype.normalize() — NFC *)
external str_normalize : string -> string = "normalize" [@@mel.send]

let url_pattern = Js.Re.fromString Svs.url_pattern
let first_url text =
  Option.bind (Js.Re.exec ~str:text url_pattern)
    (fun result -> Js.Nullable.toOption (Js.Re.captures result).(0))

(* Js.Promise -> Ui_task *)
let task_of (p : 'a Js.Promise.t) : 'a Ui_task.t =
  Ui_task.create (fun ~resolve ~reject ->
      ignore
        (Js.Promise.catch
           (fun e ->
             reject
               (Failure
                  (Option.value (Js.Json.stringifyAny e)
                     ~default:"worker invoke failed"));
             Js.Promise.resolve ())
           (Js.Promise.then_
              (fun v ->
                resolve v;
                Js.Promise.resolve ())
              p)))

let install_keydown scope key_handler =
  let add_document_listener name listener capture =
    D.add_document_listener name listener capture;
    Signal.on_dispose scope (fun () -> D.remove_document_listener name listener capture)
  in
  add_document_listener "keydown"
    (fun ev ->
      let key = D.ev_key ev in
      let query_text_selected = key = "c" &&
        Option.exists (fun target ->
          D.el_closest target ".cp__cmdk-search-input" <> None
          && D.el_selection_start target <> D.el_selection_end target)
          (D.ev_target ev) in
      let a =
        key_handler
          { Svs.key; meta = D.ev_meta ev
          ; ctrl = D.ev_ctrl ev; shift = D.ev_shift ev
          ; alt = D.ev_alt ev
          ; composing = D.ev_composing ev || D.ev_key_code ev = 229
              || key = "Process"
          ; query_text_selected }
      in
      if a.Svs.prevent then D.ev_prevent_default ev;
      if a.Svs.stop then D.ev_stop_propagation ev)
    true

let env : Cmdk_host_core.env =
  { random = js_random
  ; normalize = str_normalize
  ; first_url
  ; publishing = Ui_services.env_publishing
  ; is_mac = Ui_services.env_is_mac
  ; dev_build = (fun () -> Ui_services.env_dev_build ())
  ; console_error = (fun label e -> Ui_services.log_error (label, e))
  ; task_of
  ; commands_desktop = false
  ; installed_themes =
      (fun () ->
        List.map
          (fun theme -> Sdk_convert.wire_of_json (Sdk_json.of_js theme))
          !Plugin_host.installed_themes)
  ; selected_theme_url = (fun () -> !Plugin_host.selected_theme)
  ; select_theme = (fun theme -> Plugin_host.core_select_theme
      (Sdk_json.to_js (Sdk_convert.json_of_wire ~camel:false theme)))
  ; exec_palette_command = Plugin_host.exec_palette_command
  ; hook_app =
      (fun name -> Plugin_host.hook_app name Js.Json.null Js.Json.null)
  ; editor_ready = Editor_state.ready
  ; editing_uuid = Editor_state.editing_uuid
  ; editing = (fun () -> Editor_state.editing () <> None)
  ; selected_uuids = Editor_actions.selected_uuids
  ; selected_set =
      (fun () -> Editor_state.String_set.elements (Editor_state.selected ()))
  ; find_parent_uuid =
      (fun u ->
        match Editor_state.find_parent u with
        | Some (Some p, _) -> p.Model.block_uuid
        | _ -> None)
  ; mk_op = Outliner_ops.op
  ; create_page_op = Outliner_ops.create_page
  ; create_class_op = Outliner_ops.create_class
  ; move_blocks_bottom_op = Outliner_ops.move_blocks_bottom
  ; apply_ops =
      (fun ops -> task_of (Outliner_ops.apply_and_refresh ops))
  ; refresh_page = (fun () -> ignore (Outliner_ops.refresh_page ()))
  ; entity_has_prop =
      (fun ~uuid ~prop ->
        task_of
          (Js.Promise.then_
             (fun first ->
               Js.Promise.resolve
                 (Properties_data.getf (Properties_data.untag first) prop
                  <> None))
             (Properties_data.entity_by_uuid uuid)))
  ; open_tag_dialog = Dialogs_state.open_tag
  ; open_property_dialog = Properties_dialog.open_for_current
  ; open_named_property =
      (fun ~uuids ~ident ->
        match uuids with
        | u :: _ -> Properties_dialog.open_for_block_with_property ~uuids u ~ident
        | [] -> ())
  ; toggle_hidden_props =
      (fun () ->
        Properties_state.toggle_hidden
          ~selected:
            (Editor_state.String_set.elements (Editor_state.selected ()))
          ?editing:(Editor_state.editing_uuid ())
          ();
        Properties_state.refresh_all ())
  ; pick_emoji =
      (fun ~block_uuid ~on_chosen ->
        match Ui_services.dom_query ("[data-blockid='" ^ block_uuid ^ "']") with
        | Some anchor ->
            ignore
              (Icon_picker.open_picker_with_opts ~anchor ~del:false
                 ~opts:{ Icon_picker.emoji_only = true; sub = false }
                 ~on_chosen:(fun c ->
                   match c with Icon_picker.Emoji id -> on_chosen id | _ -> ()))
        | None -> ())
  ; pick_icon =
      (fun ~block_uuid ~del ~on_chosen ->
        match Ui_services.dom_query ("[data-blockid='" ^ block_uuid ^ "']") with
        | Some anchor ->
            Icon_picker.open_picker ~anchor ~del
              ~on_chosen:(fun c -> on_chosen (icon_choice c))
        | None -> ())
  ; appearance_popup =
      Runtime.toggle_appearance
  ; open_themes_select =
      (fun () ->
        Themes_select_view.open_
          ~select:(fun theme ->
            Plugin_host.core_select_theme
              (Sdk_json.to_js (Sdk_convert.json_of_wire ~camel:false theme)))
          ~selected:!Plugin_host.selected_theme
          ~themes:
            (List.map
               (fun theme -> Sdk_convert.wire_of_json (Sdk_json.of_js theme))
               !Plugin_host.installed_themes)
          ())

  ; dialogs_open = Dialogs_state.open_
  ; dialogs_close = Dialogs_state.close_named
  ; dialogs_is_open = Dialogs_state.is_open
  ; settings_open_at = Settings_state.open_at
  ; settings_toggle_wide = Settings_state.toggle_wide_mode
  ; settings_toggle_document = Settings_state.toggle_document_mode
  ; settings_toggle_recent = Settings_state.toggle_recent
  ; settings_toggle_theme = (fun () -> Settings_view.toggle_theme ())
  ; config_bool = (fun name default -> Settings_state.config_bool name ~default)
  ; config_toggle = (fun name default -> Settings_state.config_toggle name ~default)
  ; sidebar_add_search =
      (fun q ->
        with_sidebar (fun sst ->
          Sidebar_state.add_search_item sst q;
          Option.iter (fun scroller -> scroller.Ui_services.set_scroll_top 0.)
            (Ui_services.dom_query ".cp__right-sidebar-scrollable .sidebar-item-list")))
  ; sidebar_open_uuid =
      (fun uuid -> with_sidebar (fun sst -> Sidebar_state.open_uuid sst uuid))
  ; layout_open_tab_uuid =
      (fun uuid ->
        match !Layout_state.st_ref with
        | Some lst ->
            Layout_state.open_in_new_workspace lst (Layout_model.Page uuid)
        | None -> ())
  ; layout_open_split_uuid =
      (fun uuid ->
        match !Layout_state.st_ref with
        | Some lst ->
            let layout = Runtime.signal_get lst.Layout_state.layout in
            Layout_state.open_split lst (Layout_state.target_leaf_id layout) Layout_model.H (Layout_model.Page uuid)
        | None -> ())
  ; layout_open_floating_uuid =
      (fun uuid ->
        match !Layout_state.st_ref with
        | Some lst ->
            Layout_state.open_floating lst (Layout_model.Page uuid) ~x:160. ~y:120. ~w:640. ~h:440.
        | None -> ())
  ; sidebar_open_today = (fun () -> with_sidebar Sidebar_state.open_today_journal)
  ; sidebar_open_uuids =
      (fun us ->
        with_sidebar (fun sst ->
            Sidebar_state.ensure_right_open ();
            List.iter (fun u -> Sidebar_state.open_uuid sst u) us))
  ; sidebar_clear =
      (* cljs :sidebar/clear — clear-sidebar-blocks! then hide-right-sidebar! *)
      (fun () -> with_sidebar Sidebar_state.clear_items)
  ; sidebar_close_top =
      (fun () ->
        with_sidebar (fun sst ->
            match Runtime.signal_get sst.Sidebar_state.items with
            | top :: _ -> Sidebar_state.remove_item sst top.Sidebar_state.key
            | [] -> ()))
  ; sidebar_ensure_contents =
      (* cljs toggle-contents!: remove when present, otherwise add *)
      (fun () ->
        with_sidebar (fun sst ->
            match
              List.find_opt
                (fun (it : Sidebar_state.item) -> it.key = "contents")
                (Runtime.signal_get sst.Sidebar_state.items)
            with
            | Some _ -> Sidebar_state.remove_item sst "contents"
            | None ->
                Sidebar_state.ensure_right_open ();
                Sidebar_state.open_sticky_item sst "contents"))
  ; sidebar_toggle_cards = Sidebar_state.toggle_cards
  ; sidebar_toggle_favorite =
      (fun () -> with_sidebar Sidebar_state.toggle_favorite)
  ; sidebar_recent_ids = Sidebar_state.recent_ids_of_storage
  ; exit_edit = (fun () -> Editor_actions.exit_edit ~select:false)
  ; append_block = Editor_actions.append_block
  ; clear_selection = Editor_actions.clear_selection
  ; select_all = Editor_actions.select_all
  ; copy_selection = Editor_actions.copy_selection_text
  ; copy_selection_text = (fun () -> Editor_actions.copy_selection_text ~plain:true ())
  ; cut_selection = Editor_actions.cut_selection_text
  ; select_theme =
      (fun theme ->
        Plugin_host.core_select_theme
          (Sdk_json.to_js (Sdk_convert.json_of_wire ~camel:false theme)))
  ; install_keydown

  ; editor_command = Editor_keys.dispatch_command
  ; cycle_todo = Editor_cmds.cycle_todos
  ; sidebar_scroller_selector = ".cp__right-sidebar-scrollable .sidebar-item-list"
  }

let services = Cmdk_host_core.services_with_env env
