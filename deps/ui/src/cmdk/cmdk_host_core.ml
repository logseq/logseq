(* Shared cmdk services implementation — the full services record the
   portable cmdk_state/cmdk_view need, written once against Ui_services
   and the app modules both runtimes share. The genuinely
   platform-divergent pieces (regex/normalize/random primitives, promise
   rejection semantics, the keydown extraction, the theme backends, and
   a handful of command wirings) arrive through the [env] record each
   runtime supplies: src/cmdk/cmdk_host.ml for the browser,
   native/cmdk_host.ml for the native host. *)

module Svs = Cmdk_services

type env =
  { random : unit -> float
  ; normalize : string -> string
  ; first_url : string -> string option
  ; publishing : unit -> bool
  ; is_mac : unit -> bool
  ; dev_build : unit -> bool
  ; console_error : string -> exn -> unit
  ; task_of : 'a. 'a Js.Promise.t -> 'a Ui_task.t
  ; commands_desktop : bool
  ; installed_themes : unit -> Wire.t list
  ; selected_theme_url : unit -> string option
  ; select_theme : Wire.t -> unit
  ; install_keydown : Signal.scope -> (Svs.key_ev -> Svs.key_answer) -> unit
  ; editor_command : string -> unit
  ; cycle_todo : string list -> unit
  ; sidebar_scroller_selector : string
  }

let cmd_of (c : Commands_data.cmd) : Svs.cmd =
  { Svs.id = c.Commands_data.id
  ; label = c.Commands_data.label
  ; i18n = c.Commands_data.i18n
  ; sc = Commands_data.display c.Commands_data.sc
  ; dev = c.Commands_data.dev }

let route_page () =
  match Runtime.route () with
  | Model.Page p | Model.Block_zoom p -> Some p
  | _ -> None

let editing_target_of (e : Editor_state.editing) : Svs.editor_target =
  let caret = (e.Editor_state.model).Edit_model.caret in
  { Svs.target_uuid = e.Editor_state.uuid
  ; target_scope = e.Editor_state.scope
  ; target_caret =
      Outliner_ops.caret_after_title_trim e.Editor_state.uuid
        e.Editor_state.buffer caret
  ; target_submit_on_enter = e.Editor_state.submit_on_enter
  ; target_reopen = e.Editor_state.reopen
  }

let quoted value = Printf.sprintf "%S" value

let route_key (route : Model.route) =
  match route with
  | Model.Home -> "home"
  | Model.Page uuid -> "page:" ^ quoted uuid
  | Model.Block_zoom uuid -> "block-zoom:" ^ quoted uuid
  | Model.Journals -> "journals"
  | Model.Library -> "library"
  | Model.All_pages -> "all-pages"
  | Model.All_graphs -> "all-graphs"
  | Model.Import -> "import"
  | Model.Bug_report -> "bug-report"
  | Model.Bug_report_clipboard -> "bug-report-clipboard"
  | Model.Settings -> "settings"
  | Model.Plugins -> "plugins"
  | Model.Login -> "login"
  | Model.File path -> "file:" ^ quoted path
  | Model.Plugin_page id -> "plugin-page:" ^ quoted id
  | Model.Not_found hash -> "not-found:" ^ quoted hash

let selection_target_of
    (snapshot : Editor_state.selection_snapshot) : Svs.selection_target =
  { Svs.selection_uuids =
      Editor_state.String_set.elements snapshot.Editor_state.snapshot_selected
  ; selection_scope = snapshot.Editor_state.snapshot_scope
  ; selection_footer = snapshot.Editor_state.snapshot_footer
  ; selection_anchor = snapshot.Editor_state.snapshot_anchor
  ; selection_action_bar = snapshot.Editor_state.snapshot_action_bar
  ; selection_repo = Runtime.repo ()
  ; selection_route = route_key (Runtime.route ())
  }

let restore_selection_target (target : Svs.selection_target) =
  let context_current =
    Runtime.repo () = target.Svs.selection_repo
    && route_key (Runtime.route ()) = target.Svs.selection_route
  in
  let superseded =
    Editor_state.selection_active ()
    && Editor_state.selection_scope () = target.Svs.selection_scope
  in
  if context_current && not superseded then
    Editor_actions.restore_selection_snapshot
      { Editor_state.snapshot_selected =
          Editor_state.String_set.of_list target.Svs.selection_uuids
      ; snapshot_scope = target.Svs.selection_scope
      ; snapshot_footer = target.Svs.selection_footer
      ; snapshot_anchor = target.Svs.selection_anchor
      ; snapshot_action_bar = target.Svs.selection_action_bar
      }

let icon_choice = function
  | Icon_picker.Remove -> Svs.Icon_remove
  | Icon_picker.Emoji id -> Svs.Icon_emoji id
  | Icon_picker.Tabler (id, color) -> Svs.Icon_tabler (id, color)

let with_sidebar f =
  match !Sidebar_state.st_ref with
  | Some sst -> f sst
  | None -> ()

let services_with_env (env : env) ?(root = ".cp__cmdk__modal") () : Svs.t =
  { Svs.publishing = env.publishing
  ; breadcrumb_titles = Title_refs.breadcrumb_titles
  ; is_mac = env.is_mac
  ; matches_shortcut = (fun cid ev -> Keymap_data.matches_key cid
        ~key:ev.Svs.key ~meta:ev.meta ~ctrl:ev.ctrl ~shift:ev.shift ~alt:ev.alt)
  ; dev_build = env.dev_build
  ; random = env.random
  ; now_ms = Js.Date.now
  ; console_error = env.console_error
  ; i18n = I18n.t
  ; i18n_en = I18n.en_text
  ; i18n_locale = I18n.t_locale
  ; i18nf = I18n.tf
  ; normalize = env.normalize
  ; first_url = env.first_url
  ; render_icon = (fun ~size value -> Icon_picker.icon_el ~size:(float_of_int size) value)
  ; today_journal_day = Dates.today_journal_day
  ; rel_journal_day =
      (fun delta -> Dates.journal_day_of (Dates.shift_day (Dates.date_now ()) delta))
  ; shift_journal_day =
      (fun day delta ->
        Dates.make ~year:(day / 10000) ~month:(day / 100 mod 100) ~day:(day mod 100) ()
        |> fun date -> Dates.journal_day_of (Dates.shift_day date delta))
  ; journal_title_of_day =
      (fun day ->
        Dates.journal_title_of
          (Ui_services.time_of_fields
             { year = day / 10000
             ; month = day / 100 mod 100
             ; day = day mod 100
             ; wday = 0
             ; hours = 0
             ; minutes = 0
             ; seconds = 0
             ; ms = 0
             }))
  ; search_revision = (fun () ->
      let model = Runtime.model () in
      let build = model.Model.index_build in
      model.context_revision, build.ib_build_id, build.ib_running)
  ; repo = (fun () -> (Runtime.model ()).Model.repo)
  ; route_is_page =
      (fun () -> (Runtime.model ()).Model.route_page <> None)
  ; route_is_block_zoom =
      (fun () ->
        match (Runtime.model ()).Model.route with
        | Model.Block_zoom _ -> true
        | _ -> false)
  ; route_page_uuid =
      (fun () ->
        Option.bind (Runtime.model ()).Model.route_page
          (fun p -> p.Model.page_uuid))
  ; route_page_journal_day =
      (fun () ->
        Option.bind (Runtime.model ()).Model.route_page
          (fun p -> p.Model.page_journal_day))
  ; invoke = (fun name args -> env.task_of (Runtime.invoke name args))
  ; search_index_notice =
      (fun repo -> Runtime.send (Action.Search_index_notice repo))
  ; mark_nav = Runtime.mark_nav
  ; nav_hash = Runtime.nav_hash
  ; on_page_loaded = Runtime.on_page_loaded
  ; journals_target = (fun () -> env.task_of (Router.go_to_journals_target ()))
  ; resolve_route = Router.resolve
  ; jump_to_anchor = Router.jump_to_anchor
  ; set_input_value =
      (fun v ->
        match Ui_services.dom_query (root ^ " .cp__cmdk-search-input") with
        | Some el -> el.Ui_services.set_value v
        | None -> ())
  ; focus_search_input =
      (fun () ->
        match Ui_services.dom_query (root ^ " .cp__cmdk-search-input") with
        | Some el -> el.Ui_services.focus ()
        | None -> ())
  ; focus_input_init =
      (fun q ->
        let rec go tries =
          match Ui_services.dom_query (root ^ " .cp__cmdk-search-input") with
          | Some el ->
              el.Ui_services.focus ();
              if q <> "" then (
                el.Ui_services.set_value q;
                el.Ui_services.select_text ())
          | None ->
              if tries > 0 then
                ignore
                  (Ui_services.timers_timeout (fun () -> go (tries - 1)) 20)
        in
        ignore (Ui_services.timers_timeout (fun () -> go 20) 0))
  ; scroll_row_index =
      (fun i ->
        match Ui_services.dom_query (root ^ " .cp__cmdk-scroller") with
        | Some scroller -> (
            match
              scroller.Ui_services.query
                (Printf.sprintf "[data-item-index=\"%d\"]" i)
            with
            | Some row ->
                Ui_services.dom_scroll_row_into_view ~scroller ~row
            | None -> ())
        | None -> ())
  ; reset_search_scroll =
      (fun () -> match Ui_services.dom_query (root ^ " .cp__cmdk-scroller") with
        | Some el -> el.Ui_services.set_scroll_top 0.
        | None -> ())
  ; set_timeout =
      (fun f ms -> ignore (Ui_services.timers_timeout f ms))
  ; install_listeners =
      (fun scope h ->
        let open Svs in
        List.iter (fun (name, composing) ->
          Ui_services.dom_subscribe_document_event ~scope ~capture:true name
            (fun ev -> match ev.Ui_services.target with
              | Some el when el.Ui_services.closest root <> None
                  && el.Ui_services.closest ".cp__cmdk-search-input" <> None -> h.composition composing
              | _ -> ())) ["compositionstart", true; "compositionend", false];
        env.install_keydown scope h.key;
        Ui_services.dom_subscribe_document_event ~scope ~capture:true "click"
          (fun ev ->
            match ev.Ui_services.target with
            | Some el ->
                h.click
                  { search_button =
                      el.Ui_services.closest "#search-button" <> None
                  ; mod_key = (if env.is_mac () then ev.Ui_services.meta else ev.Ui_services.ctrl)
                  ; shift = ev.Ui_services.shift
                  ; inside_modal =
                      el.Ui_services.closest root <> None
                  ; item_key =
                      (match
                         el.Ui_services.closest (root ^ " [data-item-key]")
                       with
                       | Some wrap -> wrap.Ui_services.attr "data-item-key"
                       | None -> None) }
            | None -> ());
        Ui_services.dom_subscribe_document_event ~scope ~capture:true "mousemove"
          (fun ev ->
            match ev.Ui_services.target with
            | Some el ->
                h.mousemove
                  { inside_cmdk = el.Ui_services.closest root <> None
                  ; item_index =
                      (match
                         el.Ui_services.closest
                           (root ^ " [data-item-index]")
                       with
                       | Some wrap ->
                           Option.bind (wrap.Ui_services.attr "data-item-index")
                             int_of_string_opt
                       | None -> None)
                  ; moved =
                      ev.Ui_services.movement_x <> 0.
                      || ev.Ui_services.movement_y <> 0.
                  }
            | None -> ()))
  ; toast = (fun msg kind -> Toast.show ~kind msg)
  ; fuzzy_search = Fuzzy.fuzzy_search
  ; fuzzy_search_multi = Fuzzy.fuzzy_search_multi
  ; commands = (fun () -> List.map cmd_of (Commands_data.current_table ~desktop:env.commands_desktop ()))
  ; plugin_commands =
      (fun () -> List.map cmd_of (Plugin_host.palette_commands ()))
  ; installed_themes = env.installed_themes
  ; selected_theme_url = env.selected_theme_url
  ; select_theme = env.select_theme
  ; exec_palette_command = Plugin_host.exec_palette_command
  ; hook_app =
      (fun name -> Plugin_host.hook_app name Js.Json.null Js.Json.null)
  ; editor_ready = Editor_state.ready
  ; editing_uuid = Editor_state.editing_uuid
  ; editing_target =
      (fun () -> Option.map editing_target_of (Editor_state.editing ()))
  ; restore_editing =
      (fun target ->
        match target.Svs.target_reopen with
        | Some reopen -> reopen target.Svs.target_caret
        | None ->
            Editor_actions.focus_or_enter_edit
              ~submit_on_enter:target.Svs.target_submit_on_enter
              ~scope:target.Svs.target_scope
              target.Svs.target_uuid target.Svs.target_caret)
  ; editing = (fun () -> Editor_state.editing () <> None)
  ; selection_target =
      (fun () -> Option.map selection_target_of (Editor_state.selection_snapshot ()))
  ; restore_selection = restore_selection_target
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
      (fun ops -> env.task_of (Outliner_ops.apply_and_refresh ops))
  ; refresh_page = (fun () -> ignore (Outliner_ops.refresh_page ()))
  ; entity_has_prop =
      (fun ~uuid ~prop ->
        env.task_of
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
          ~select:env.select_theme
          ~selected:(env.selected_theme_url ())
          ~themes:(env.installed_themes ())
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
            (Ui_services.dom_query env.sidebar_scroller_selector)))
  ; sidebar_open_uuid =
      (fun uuid -> with_sidebar (fun sst -> Sidebar_state.open_uuid sst uuid))
  ; layout_open_tab_uuid =
      (fun uuid ->
        match !Layout_state.st_ref with
        | Some lst ->
            Layout_state.open_in_new_workspace lst (Layout_model.Page uuid)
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
  ; editor_command = env.editor_command
  ; delete_selection = Editor_actions.delete_selection
  ; extend_selection = Editor_actions.extend_selection
  ; move_selection_focus = Editor_actions.move_selection_focus
  ; indent =
      (fun up -> Editor_actions.indent_or_outdent ~indent:up)
  ; move_blocks_vert = Editor_actions.move_blocks_up_down
  ; select_single = Editor_actions.select_single
  ; open_selected_block = Editor_actions.open_selected_block ~at_end:true
  ; toggle_collapse = Editor_actions.toggle_collapse
  ; set_collapsed = Editor_actions.set_collapsed
  ; toggle_open_blocks = Editor_actions.toggle_open_blocks
  ; cycle_todo = env.cycle_todo
  ; undo = Editor_actions.undo
  ; redo = Editor_actions.redo
  ; quick_add = Editor_actions.quick_add
  ; toggle_own_list = Editor_cmds.toggle_numbered_list
  ; ensure_comments =
      (fun ~repo ~uuids ->
        if Runtime.repo () = repo then Comments_ops.ensure_for ~on_ready:(fun _ -> ()) uuids)
  ; add_comment = Comments.add_comment
  ; toggle_left_sidebar = (fun () -> Runtime.send Action.Toggle_left_sidebar)
  ; toggle_right_sidebar = (fun () ->
      Runtime.send Action.Toggle_right_sidebar;
      Option.iter Sidebar_state.ensure_contents !Sidebar_state.st_ref)
  ; toggle_help = (fun () -> Runtime.send Action.Help_toggle)
  ; rtc_start = Rtc_ops.start
  ; rtc_stop = Rtc_ops.stop
  ; export_graph_html = (fun () -> ignore (Exporter.export_html ()))
  ; publish_page = (fun () ->
        let model = Runtime.model () in
        match model.Model.route, model.Model.route_page with
        | Model.Page _, Some page ->
            Option.iter (fun uuid ->
                Publish_view.open_dialog uuid page.Model.page_db_id) page.Model.page_uuid
        | _ -> ())
  ; clear_notifications = (fun () -> Runtime.send Action.Toasts_clear)
  ; export_data = Exporter.export_command
  ; import_data = Importer.import_data
  ; show_data = Exporter.show_data
  }
