(* Native implementation of the cmdk services seam — same record
   as src/cmdk/cmdk_host.ml, wired to the native emulation modules
   (native/js.ml Promise/Json/Date, native/web_dom.ml element ops,
   native icon_picker/sidebar_state/plugin_host/fuzzy/dates). *)

module Svs = Cmdk_services
module D = Ui_services

let js_random () = Random.float 1.

(* native str_normalize is documented as identity (no ICU) *)
let str_normalize (s : string) = s

let url_pattern = Regexp.compile Svs.url_pattern
let first_url text =
  Option.bind (Regexp.exec url_pattern text) (fun result -> result.groups.(0))

(* Js.Promise -> Ui_task — native Promise.error is already exn *)
let task_of (p : 'a Js.Promise.t) : 'a Ui_task.t =
  Ui_task.create (fun ~resolve ~reject ->
      ignore
        (Js.Promise.catch
           (fun e ->
             reject e;
             Js.Promise.resolve ())
           (Js.Promise.then_
              (fun v ->
                resolve v;
                Js.Promise.resolve ())
              p)))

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

let icon_choice = function
  | Icon_picker.Remove -> Svs.Icon_remove
  | Icon_picker.Emoji id -> Svs.Icon_emoji id
  | Icon_picker.Tabler (id, color) -> Svs.Icon_tabler (id, color)

let with_sidebar f =
  match !Sidebar_state.st_ref with
  | Some sst -> f sst
  | None -> ()

let display_theme_mode () =
  match Ui_services.theme_mode () with
  | "system" -> if Ui_services.theme_prefers_dark () then "dark" else "light"
  | mode -> mode

let services ?(root = ".cp__cmdk__modal") () : Svs.t =
  { Svs.publishing = Platform.publishing
  ; is_mac = Platform.is_mac
  ; matches_shortcut = (fun cid ev -> Keymap_data.matches_key cid
        ~key:ev.Svs.key ~meta:ev.meta ~ctrl:ev.ctrl ~shift:ev.shift ~alt:ev.alt)
  ; dev_build = (fun () -> Platform.dev_build)
  ; random = js_random
  ; now_ms = Js.Date.now
  ; console_error = (fun label e -> Platform.console_error (label, e))
  ; i18n = I18n.t
  ; i18n_en = I18n.en_text
  ; i18n_locale = I18n.t_locale
  ; i18nf = I18n.tf
  ; normalize = str_normalize
  ; first_url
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
  ; invoke = (fun name args -> task_of (Runtime.invoke name args))
  ; search_index_notice =
      (fun repo -> Runtime.send (Action.Search_index_notice repo))
  ; mark_nav = Runtime.mark_nav
  ; nav_hash = Runtime.nav_hash
  ; on_page_loaded = Runtime.on_page_loaded
  ; journals_target = (fun () -> task_of (Router.go_to_journals_target ()))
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
        Ui_services.dom_subscribe_document_event ~scope ~capture:true "keydown"
          (fun ev ->
            let a =
              h.key
                { key = (match ev.Ui_services.key with Some k -> k | None -> "")
                ; meta = ev.Ui_services.meta
                ; ctrl = ev.Ui_services.ctrl; shift = ev.Ui_services.shift
                ; alt = ev.Ui_services.alt
                ; composing = ev.Ui_services.composing
                    || ev.Ui_services.key = Some "Process"
                ; query_text_selected = ev.Ui_services.detail "queryTextSelected" = Some "true" }
            in
            if a.prevent then ev.Ui_services.prevent_default ();
            if a.stop then ev.Ui_services.stop_propagation ());
        Ui_services.dom_subscribe_document_event ~scope ~capture:true "click"
          (fun ev ->
            match ev.Ui_services.target with
            | Some el ->
                h.click
                  { search_button =
                      el.Ui_services.closest "#search-button" <> None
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
  ; commands = (fun () -> List.map cmd_of (Commands_data.current_table ~desktop:true ()))
  ; plugin_commands =
      (fun () -> List.map cmd_of (Plugin_host.palette_commands ()))
  ; installed_themes =
      (fun () ->
        List.map
          (fun (info : Theme_host.info) ->
            Wire.Map
              [ Wire.Keyword "name", Wire.String info.name
              ; Wire.Keyword "pid", Wire.String info.id
              ; Wire.Keyword "mode", Wire.String (display_theme_mode ())
              ; Wire.Keyword "url", Wire.String ("portable:" ^ info.id) ])
          (Theme_host.list ()))
  ; selected_theme_url =
      (fun () -> Option.map (fun id -> "portable:" ^ id) (Ui_theme.active_theme_id ()))
  ; select_theme = (fun theme ->
      match Wire.get theme "url" with
      | Some Wire.Nil ->
          Theme_host.clear ();
          Ui_services.storage_remove "ui/custom-theme";
          Option.iter
            (fun mode ->
              Settings_view.apply_theme_dom mode;
              Ui_services.theme_set_pref mode)
            (Wire.map_get_string theme "mode")
      | Some (Wire.String url) when String.starts_with ~prefix:"portable:" url ->
          ignore (Theme_host.activate (String.sub url 9 (String.length url - 9)))
      | _ -> Plugin_host.report_unavailable "selectTheme")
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
            match Wire.get theme "url" with
            | Some Wire.Nil ->
                Theme_host.clear ();
                Ui_services.storage_remove "ui/custom-theme";
                Option.iter
                  (fun mode ->
                    Settings_view.apply_theme_dom mode;
                    Ui_services.theme_set_pref mode)
                  (Wire.map_get_string theme "mode")
            | Some (Wire.String url) when String.starts_with ~prefix:"portable:" url ->
                ignore (Theme_host.activate (String.sub url 9 (String.length url - 9)))
            | _ -> Plugin_host.report_unavailable "selectTheme")
          ~selected:(Option.map (fun id -> "portable:" ^ id) (Ui_theme.active_theme_id ()))
          ~themes:(List.map
                     (fun (info : Theme_host.info) ->
                       Wire.Map
                         [ Wire.Keyword "name", Wire.String info.name
                         ; Wire.Keyword "pid", Wire.String info.id
                         ; Wire.Keyword "mode", Wire.String (display_theme_mode ())
                         ; Wire.Keyword "url", Wire.String ("portable:" ^ info.id) ])
                     (Theme_host.list ()))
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
            (Ui_services.dom_query ".cp__right-sidebar-scrollable")))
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
  ; editor_command = (function
        | "window/close" -> Host.request_window_close ()
        | command -> Editor_keys.dispatch_command command)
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
  ; cycle_todo = List.iter Editor_commands.cycle_todo
  ; undo = Editor_actions.undo
  ; redo = Editor_actions.redo
  ; quick_add = Editor_actions.quick_add
  ; toggle_own_list =
      (fun us -> List.iter (fun u -> Editor_commands.toggle_own_list u 0) us)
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
