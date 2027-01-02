(* Localized settings search and category navigation. *)
open Lui_elements

module T = I18n
module S = Settings_state
module C = Settings_controls

let nav_gap = 2
let sidebar_width = 214
let titlebar_height = Ui_components.window_header_height

let nav_menu_height items =
  let count = List.length items in
  (count * Ui_components.nav_item_height) + ((count - 1) * nav_gap)

let nav_aside_height items =
  24 + 28 + 30 + 16 + nav_menu_height items

let article_min_height = 192

let tab_title items tab =
  match List.find_opt (fun (id, _, _, _) -> id = tab) items with
  | Some (_, l, _, _) -> l
  | None -> (T.t "settings/general")

let open_category id =
  if id = "plugins-setting" then
    Option.iter (fun (pid, _) -> Plugins_view.open_settings ~browse:true pid)
      (List.nth_opt (Plugins_view.settings_plugins ()) 0)
  else S.set_tab id

(* Search localized labels without mounting inactive panes or reading their
   controls. Row identifiers also work when a setting has a custom label. *)
let tokens_available () = Rtc_flows.logged_in () && Rtc_flows.rtc_group ()

let search_entries ~updates ~titlebar ~cli items =
  let rows tab entries =
    List.map (fun (key, label) -> tab, T.t label, "settings-" ^ key) entries
  in
  List.map (fun (tab, label, _, _) -> tab, label, "") items
  @ rows "general"
      ([ "ver", "settings.general/current-version"; "lang", "settings.general/language" ]
       @ (if titlebar then ["native-titlebar", "settings.general/native-titlebar"] else [])
       @ [ "appearance", "settings.general/appearance"; "scheme", "settings.general/color-scheme"
         ; "theme", "settings.general/theme"; "accent", "settings.general/accent-color"
         ; "preview", "settings.general/preview"; "font", "settings.general/editor-font"
         ; "cfg", "settings.general/custom-configuration"; "css", "settings.general/custom-theme" ])
  @ rows "editor"
      [ "dfmt", "settings.editor/custom-date-format"; "brackets", "settings.editor/show-brackets"
      ; "wide", "settings.editor/wide-mode"; "outdent", "settings.editor/preferred-outdenting"
      ; "fullb", "settings.editor/show-full-blocks"; "task-history", "settings.editor/show-task-history"
      ; "pasting", "settings.editor/preferred-pasting-file"
      ; "autoexp", "settings.editor/auto-expand-block-refs"
      ; "sttip", "settings.editor/enable-shortcut-tooltip"; "tooltips", "settings.editor/enable-tooltip"
      ; "puball", "settings.editor/enable-all-pages-public" ]
  @ rows "advanced"
      ([ "syncurl", "settings.sync-server/url"; "puburl", "settings-page/publish-server-url" ]
       @ (if S.supports_automatic_backups () then
            ["automatic-backups", "settings.advanced/automatic-backups"] else [])
       @ (if updates then ["auto-update", "settings.advanced/auto-updater"] else [])
       @ (if cli then ["cli", "settings.advanced/install-cli"] else []))
  @ rows "features"
      ([ "homep", "settings.features/home-default-page"; "plugs", "settings/plugins" ]
       @ (if Worker_client.supports_markdown_mirror () && Runtime.repo () <> "" then
            ["markdown-mirror", "settings.features/markdown-mirror"] else []))

  @ rows "core-plugins"
      (List.map (fun (p : Core_plugins.plugin) -> p.key, p.label) (Core_plugins.available ()))
  @ rows "developer"
      (["devm", "settings.advanced/developer-mode"]
       @ (if Option.is_some (Ui_services.desktop_server ()) then
            ["httpsrv", "server/title"; "mcp", "settings.ai/enable-mcp-server"] else [])
       @ (if tokens_available () then ["tokens", "settings/personal-access-tokens"] else []))

let search_settings ~updates ~titlebar ~cli items (ctx : Lui_ui.ui_context) =
  let query = Signal.map (fun (s : S.t) -> s.query) (S.signal ()) in
  let entries = search_entries ~updates ~titlebar ~cli items in
  let matches value =
    let term = String.trim value in
    List.filter (fun (_, label, _) -> T.contains_ci label term) entries
  in
  let clear () = S.set_query "" in
  let visit (tab, _, target) =
    clear ();
    open_category tab;
    Ui_services.timers_later ~ms:0 (fun () ->
      if target <> "" then
        Option.iter (fun el -> el.Ui_services.scroll_into_view ())
          (Ui_services.dom_query ("#" ^ target)))
  in
  let input_id = "settings-search" in
  let focus () =
    Option.iter (fun el -> el.Ui_services.focus ()) (Ui_services.dom_query ("#" ^ input_id))
  in
  Ui_services.dom_subscribe_field_key ~scope:ctx.ui_scope ~identifier:input_id (fun key ->
    let value = (S.value ()).query in
    if String.trim value = "" then false
    else match key with
    | "Escape" -> clear (); true
    | "Enter" -> Option.iter visit (List.nth_opt (matches value) 0); true
    | _ -> false);
  let field =
    Ui_components.search_row ~key:input_id ~input_identifier:input_id ~height:30
      ~input_data_attrs:["data-search-keys", "escape-enter"]
      ~borderless:true ~background:"var(--lx-gray-04)" ~radius:15
      ~focus_shadow:"0 0 0 2px hsl(var(--ring))"
      ~placeholder:(T.t "settings/search-placeholder") ~pad_right:26
      ~clear_label:(T.t "settings/clear-search") ~on_clear:focus
      ~text_signal:query ~on_text:S.set_query ()
  in
  let results value =
    let render (tab, label, target as entry) =
      Ui_components.button ~key:(tab ^ target) ~variant:`ghost ~text:"" ~label
        ~min_height:40 ~main:`space_between ~padding_horizontal:12 ~padding_vertical:6
        ~on_press:(fun _ -> visit entry)
        [ text ~value:label ~font_size:"0.875rem" ~min_width:0 []
        ; text ~value:(if target = "" then "" else tab_title items tab)
            ~font_size:"0.75rem" ~foreground:Ui_components.control_secondary [] ]
    in
    column ~key:"search-results" ~padding:16 ~gap:6 ~min_width:0
      (heading ~level:`h2 ~font_size:"1.125rem" ~font_weight:600
         ~value:(T.t "settings/search-results") [] ::
       match matches value with
       | [] -> [text ~value:(T.tf "settings/search-empty" [String.trim value])
                   ~foreground:Ui_components.control_secondary []]
       | items -> List.map render items)
  in
  field, query, clear, results

let nav_item ~clear ~key (id, label, icn, icon_background) =
  C.class_signal (S.signal ())
    (fun (s : S.t) ->
      if s.tab = id then "active settings-menu-item"
      else "settings-menu-item")
    (Ui_components.nav_item ~key ~data_id:id ~icon:icn
       ~icon_background
       ~text:label
       ~selected:(reactive (fun (s : S.t) -> s.tab = id) (S.signal ()))
       ~on_press:(fun _ -> clear (); open_category id) ())

let aside ~window ~items ~field ~clear ~viewport =
  let wide width = window || width >= 768. in
  Ui_parts.int_prop Lui_protocol.MinWidth
  ~value:(reactive (fun viewport -> if wide viewport then sidebar_width else 160) viewport)
  (Ui_parts.int_prop Lui_protocol.MaxWidth
    ~value:(reactive (fun viewport -> if wide viewport then sidebar_width else int_of_float viewport) viewport)
  (Ui_parts.int_prop Lui_protocol.MinHeight
    ~value:(reactive (fun viewport ->
      if wide viewport then 0
      else nav_aside_height items) viewport)
  (Ui_components.with_props [Ui_components.Prop.overflow `auto]
  (column ~key:"settings-aside"
  ~style_class:"settings-aside"
  ~data_attrs:["role", "complementary"]
  ~background:
    "var(--lx-gray-03-alpha, var(--rx-gray-03-alpha))"
  ~padding_horizontal:12 ~padding_vertical:(if window then 4 else 12) ~gap:8
  ((if window then [] else
    [ row ~key:"aside-h" ~style_class:"cp__settings-header"
      ~cross:`center ~height:28 ~min_height:28 ~padding_horizontal:8
      [ heading ~key:"aside-ht" ~level:`h1
          ~style_class:"cp__settings-modal-title"
          ~font_size:"1.125rem" ~font_weight:600 ~line_height:"1.5rem"
          ~value:(T.t "nav/settings") [] ] ])
  @ [ field
  ; list ~key:"aside-menu" ~style_class:"settings-menu" ~padding:0 ~gap:nav_gap
      ~min_height:(nav_menu_height items)
      (List.map (fun ((id, _, _, _) as item) -> nav_item ~clear ~key:("nav-" ^ id) item) items)
  ])))))


let history_button ~key ~label ~icon ~disabled ~go =
  Ui_components.icon_button ~key ~label ~icon:(`app icon) ~variant:`ghost
    ~width:30 ~height:28 ~padding:5 ~corner_radius:14
    ~tooltip:label ~disabled:(reactive disabled (S.signal ())) ~on_press:(fun _ -> go ()) []

let history () =
  row ~gap:0 ~corner_radius:15 ~background:"var(--lx-gray-04)" ~cross:`center
    [ history_button ~key:"history-back" ~label:(T.t "settings/back") ~icon:"chevron-left"
        ~disabled:(fun s -> s.S.past = []) ~go:S.back
    ; box ~width:1 ~height:14 ~background:"var(--ls-border-color)" []
    ; history_button ~key:"history-forward" ~label:(T.t "settings/forward") ~icon:"chevron-right"
        ~disabled:(fun s -> s.S.future = []) ~go:S.forward ]

let header ~items ~window ~keymap =
  let contents =
    [ history ()
    ; heading ~key:"art-ht" ~level:`h1 ~style_class:"cp__settings-category-title"
        ~font_size:"1rem" ~font_weight:600 ~line_height:"1.75rem"
        ~value:(reactive (fun (s : S.t) -> tab_title items s.tab) (S.signal ())) [] ]
  in
  let bar children =
    row ~key:"art-h" ~style_class:"cp__settings-header"
      ~cross:`center ~main:`start ~gap:(if window then 12 else 8)
      ~data_attrs:(if window then ["data-window-titlebar", "true"] else [])
      ?height:(if window then Some titlebar_height else if keymap then None else Some 40)
      ~padding_horizontal:(if keymap then 16 else 0) children
  in
  if window then
    bar (box ~width:sidebar_width ~height:titlebar_height ~background:C.group_background [] :: contents)
  else
    Ui_components.with_props
      [ Ui_components.Prop.padding_top (if keymap then 22 else 8)
      ; Ui_components.Prop.padding_bottom 8 ] (bar contents)
