(* Page dropdown/context menu — hand-rolled Logseq_el markup because e2e
   requires div[role='menuitem'] > div.text, which LUI menu nodes do
   not emit. Confirms ride the shared Dialogs_state stack. *)

open Lui_elements
open Promise_ext




(* cljs dropdown-menu-item renders its :icon before the title *)
let icon_item ?(data_attrs = []) ?disabled ?(destructive = false) key label icon_name on_click =
  Menu_item.el ~key ~label ~data_attrs ?disabled ~destructive
    ~icon:(Icons.name_ref icon_name)
    ~on_click ()
  |> Ui_components.with_props [Ui_components.Prop.disabled_opacity 0.5]

let separator key = Menu_item.separator ~key ~mv:4 ~mh:(-4) ()

let public_item uuid : t = Lui_elements.scoped (fun ctx ->
  let value = Signal.state ctx.Lui_ui.ui_scheduler None in
  let graph = Runtime.repo () in
  let alive = ref true in
  Signal.on_dispose ctx.Lui_ui.ui_scope (fun () -> alive := false);
  ignore (let* data = Runtime.invoke3 "thread-api/pull" (Wire.String graph)
      (Wire.String "[:logseq.property/publishing-public?]")
      (Wire.Array [Wire.kw "block/uuid"; Wire.Uuid uuid]) in
    if !alive && Runtime.repo () = graph then
      Runtime.signal_set value (Some (Wire.get data "logseq.property/publishing-public?" = Some (Wire.Bool true)));
    Js.Promise.resolve ());
  (reactive (function
    | None -> column []
    | Some public -> icon_item "public" (I18n.t (if public then "page/make-private" else "page/make-public"))
        (if public then "lock" else "world")
        (fun () -> Runtime.send (Action.Page_menu_set None);
          ignore (Page_ops.set_public uuid (not public)))) (Signal.value value)))

(* items for the current route page; convert only for non-tag pages.
   Recycle navigates to the builtin "Recycle" page by name — cljs
   header.cljs shows it whenever the page identity resolves. *)
let page_items (p : Model.page) =
  (* cljs page_menu.cljs: delete hidden for contents page and
     :logseq.property/built-in? pages *)
  let del =
    if p.page_built_in || String.lowercase_ascii p.page_title = "contents"
       || Ui_services.env_publishing () then []
    else
      [ icon_item ~destructive:true ~data_attrs:["data-page-action", "delete"]
          "del" (I18n.t "page/delete") "trash" (fun () ->
            match p.page_uuid with
            | Some u ->
                (* cljs: permanent wording for class/property entities
                   and today's journal *)
                let permanent =
                  p.page_is_tag || p.page_is_property
                  || (match p.page_journal_day with
                      | Some d -> d = Dates.today_journal_day ()
                      | None -> false)
                in
                Runtime.send (Action.Page_menu_set None);
                Runtime.flush ();
                let repo = Runtime.repo () in
                Dialogs_state.ask
                  ~title:
                    (if permanent then (I18n.t "page.delete/permanent-confirm-title")
                     else (I18n.t "page.delete/confirm-title"))
                  ~desc:("- " ^ p.page_title)
                  ?warning:(if permanent then None else Some (I18n.t "page.delete/incoming-links-warning"))
                  ~destructive:true
                  ~confirm_label:(I18n.t "page/delete")
                  ~on_confirm:(fun () ->
                    if Runtime.repo () = repo then
                      ignore (Page_ops.delete u)) ()
            | None -> ())
        |> Ui_components.with_props [Ui_components.Prop.foreground "inherit"] ]
  in
  let fav =
    match Plugin_slots.favorites (), p.page_uuid with
    | Some favorites, Some uuid ->
        [ Menu_item.el ~key:"fav" ~icon:(Icons.name_ref "star")
            ~label:(reactive (fun favorites ->
                if List.exists (fun (page : Model.page) -> page.page_uuid=Some uuid) favorites
                then (I18n.t "page/unfavorite") else (I18n.t "page/add-to-favorites"))
              favorites.Plugin_slots.pages)
            ~on_click:(fun () ->
              Runtime.send (Action.Page_menu_set None);
              favorites.toggle uuid) () ]
    | _ -> []
  in
  let export_page =
    match (Runtime.model ()).Model.route with
    | Model.Block_zoom _ -> []
    | _ ->
        [ icon_item "exp-page" (I18n.t "export/page") "file-export" (fun () ->
              Runtime.send (Action.Page_menu_set None);
              (match p.page_uuid with
               | Some u ->
                   (* cljs export-blocks gets [page-uuid] as the selection —
                      top-level-uuids is always non-empty, hiding the PNG tab *)
                   Export_state.arm u p.page_db_id ~has_top_level:true
               | None -> ());
              Ui_services.dom_open_dialog "export-page") ]
  in
  let publish_page = match Ui_services.env_publishing (), p.page_uuid with
    | false, Some uuid ->
      [icon_item "pub-page" (I18n.t "publish/dialog-title") "world" (fun () ->
        Runtime.send (Action.Page_menu_set None);
        Publish_view.open_dialog uuid p.page_db_id)]
    | _ -> []
  in
  (* cljs page_menu.cljs: convert-to-tag only for internal pages that are
     not built-in; convert-tag-to-page for non-built-in classes *)
  let convert =
    match p.page_is_tag, p.page_internal, p.page_built_in with
    | _, _, true -> []
    | true, _, _ -> (
        match p.page_db_id with
        | Some id ->
            [ icon_item "cvt2p" (I18n.t "page.convert/tag-to-page-action") "file-text" (fun () ->
                  Runtime.send (Action.Page_menu_set None);
                  Runtime.flush ();
                  let repo = Runtime.repo () in
                  Dialogs_state.ask
                    ~title:(I18n.t "page.convert/tag-to-page-action")
                    ~desc:(I18n.t "page.convert/tag-to-page-confirm-desc")
                    ~destructive:true
                    ~confirm_label:(I18n.t "page.convert/tag-to-page-action")
                    ~on_confirm:(fun () ->
                      if Runtime.repo () = repo then
                        ignore (Page_ops.convert_tag_to_page id)) ()) ]
        | None -> [])
    | false, true, _ -> (
        match p.page_db_id with
        | Some id ->
            [ icon_item "cvt" (I18n.t "page/convert-to-tag") "tag" (fun () ->
                  Runtime.send (Action.Page_menu_set None);
                  ignore (Page_ops.convert_to_tag id)) ]
        | None -> [])
    | false, false, _ -> []
  in
  (* cljs page_menu.cljs: "(Dev) Show page data" in developer-mode *)
  let dev =
    match
      Ui_services.storage_get "developer-mode"
    with
    | Some "true" | Some "\"true\"" ->
        [ icon_item "dev-page-data" "(Dev) Show page data" "code" (fun () ->
              Runtime.send (Action.Page_menu_set None);
              Exporter.show_data "dev/show-page-data" p.page_uuid) ]
    | _ -> []
  in
  let plugin_items =
    (* cljs page-menu-item simple commands append after the builtin
       entries; ctx carries the clicked page name. The global Plugins
       preference hides them while a restart is pending. *)
    if Settings_state.plugin_system () then
      List.map
        (fun (pid, key, label) ->
          icon_item ("plugin-" ^ pid ^ "-" ^ key) label "apps" (fun () ->
              Runtime.send (Action.Page_menu_set None);
              Plugin_host.exec_simple_command
                ~ctx:
                  (Js.Dict.fromList
                     [ ("page", Js.Json.string p.Model.page_title) ])
                pid key))
        (Plugin_host.simple_commands_of_type "page-menu-item")
    else []
  in
  let rename =
    match p.page_uuid, p.page_built_in, p.page_journal_day with
    | Some _, false, None ->
        [ icon_item "rename" (I18n.t "page/rename") "pencil" (fun () ->
              Runtime.send (Action.Page_menu_set None);
              Runtime.send Action.Title_edit_start;
              Runtime.flush ()) ]
    | _ -> []
  in
  let copy_url = if Platform.desktop then
      [icon_item "copy-url" (I18n.t "page/copy-url") "link" (fun () ->
        Runtime.send (Action.Page_menu_set None); Page_ops.copy_url p.page_uuid)] else [] in
  let history =
    match p.page_uuid with
    | Some uuid ->
        [ icon_item "history" (I18n.t "page/history") "history" (fun () ->
              Runtime.send (Action.Page_menu_set None);
              let current_uuid =
                match (Runtime.model ()).Model.route_page with
                | Some page -> page.Model.page_uuid
                | None -> None
              in
              if current_uuid <> Some uuid then begin
                Runtime.mark_nav ();
                Ui_services.nav_set_hash
                  (Runtime.nav_hash ("#/page/" ^ uuid))
              end;
              History_view.toggle_inline ~page_uuid:uuid ~page_title:p.page_title) ]
    | None -> []
  in
  let public = if Platform.desktop then Option.to_list (Option.map public_item p.page_uuid) else [] in
  (* cljs header.cljs: a zoomed block is not a page entity, so only the
     favorite/publish fallback entries belong in its page menu. *)
  let zoomed_block =
    match (Runtime.model ()).Model.route with
    | Model.Block_zoom _ -> true
    | _ -> false
  in
  if p.page_recycled then
    let restore =
      match p.page_uuid with
      | Some uuid when p.page_can_restore ->
          [ icon_item "restore" (I18n.t "storage.recycle/restore") "rotate-clockwise" (fun () ->
                Runtime.send (Action.Page_menu_set None);
                ignore (Page_ops.restore_recycled uuid p.page_title)) ]
      | Some _ | None -> []
    in
    restore
    @ [ icon_item "open-recycle" (I18n.t "storage.recycle/open") "trash" (fun () ->
            Runtime.send (Action.Page_menu_set None);
            Page_ops.open_recycle ()) ]
  else if zoomed_block then fav @ publish_page
  else
    fav @ rename @ history @ copy_url @ export_page @ publish_page @ public @ del @ convert @ dev
    @ plugin_items

(* Keep separators and the first/last non-separator graphemes intact. *)
let mask_email email =
  let n = String.length email in
  let units = match Platform.edit_units with
    | `Bytes -> Edit_model.Bytes | `U16 -> Edit_model.U16 in
  let sep i = email.[i] = '@' || email.[i] = '.' in
  let first = ref (-1) and last = ref (-1) in
  let next_off = Edit_model.next_off units email in
  let offset = ref 0 in
  while !offset < n do
    if not (sep !offset) then begin
      if !first < 0 then first := !offset;
      last := !offset
    end;
    offset := next_off !offset
  done;
  let masked = Buffer.create n in
  offset := 0;
  while !offset < n do
    let next = next_off !offset in
    if sep !offset || !offset = !first || !offset = !last then
      Buffer.add_substring masked email !offset (next - !offset)
    else Buffer.add_char masked '*';
    offset := next
  done;
  Buffer.contents masked


(* cljs header.cljs logged-in user block: separator + inert menuitem
   with username, masked email (eye toggle) and a hover-reveal logout
   ghost button (cljs prevents the menuitem's own select) *)
let user_item ?(on_sign_out = fun () -> ()) () : Lui_elements.t =
 Lui_elements.scoped (fun ctx ->
  let username = Option.value (Rtc_flows.username ()) ~default:"" in
  let email = Option.value (Rtc_flows.email ()) ~default:"" in
  let masked = Signal.state ctx.Lui_ui.ui_scheduler true in
  let hovered = Signal.state ctx.Lui_ui.ui_scheduler false in
  let maskedv = (Signal.value masked) in
  (* e2e requires div[role='menuitem'] — role/tabindex ride data_attrs;
     data-menu-tail keeps it out of the open-time initial highlight *)
  (box ~key:"acct-user" ~style_class:"ui__dropdown-menu-item group"
    ~on_pointer_enter:(fun _ -> Signal.set hovered true)
    ~on_pointer_leave:(fun _ -> Signal.set hovered false)
    ~data_attrs:
      [ ("style", "width:100%")
      ; ("role", "menuitem"); ("tabindex", "-1"); ("data-menu-tail", "") ]
    [ Ui_components.with_props
        [ Ui_components.Prop.position `relative ]
        (column ~key:"u-span"
        [ (* cljs: bold username + logout icon on the same row
             (hover-reveal via .group) *)
          row ~key:"u-top" ~main:`space_between ~cross:`center ~grow:1.
            [ text ~key:"u-name" ~font_weight:700 ~value:username []
            ; Ui_parts.float_prop Lui_protocol.Opacity
                ~value:(reactive (fun h -> if h then 1. else 0.) (Signal.value hovered))
                (Ui_components.icon_button ~key:"u-logout" ~variant:`ghost ~size:`icon
                   ~style_class:"ui__button as-ghost"
                   ~label:(I18n.t "ui/logout") ~icon:(`app "logout")
                   ~on_press:(fun _ ->
                     (let* () = Rtc_flows.sign_out () in
                      on_sign_out ();
                      Runtime.send (Action.Page_menu_set None);
                      Runtime.flush ();
                      Js.Promise.resolve ())
                     |> Js.Promise.catch (fun _ ->
                          Toast.error (I18n.t "account/sign-out-error");
                          Js.Promise.resolve ())
                     |> ignore)
                   [])
            ]
        ; row ~key:"u-mail" ~cross:`center
            [ text ~key:"u-addr-t"
                ~value:(reactive (fun m -> if m then mask_email email else email) maskedv)
                []
            ; Ui_parts.prop_signal Lui_protocol.AccessibilityLabel maskedv
                (fun m ->
                  I18n.t
                    (if m then "account/show-email-address"
                     else "account/hide-email-address"))
                (Ui_components.icon_button ~key:"u-eye" ~variant:`ghost ~size:`icon
                   ~label:(I18n.t "account/show-email-address")
                   ~style_class:"ui__button as-ghost"
                   ~icon:
                     (reactive
                        (fun m -> if m then `app "eye" else `app "eye-off")
                        maskedv)
                   ~on_press:(fun _ ->
                     Signal.set masked (not (Runtime.signal_get masked));
                     Runtime.flush ())
                   [])
            ]
        ])
    ]))

(* app-wide entries mirror the cljs header dots menu
   (components/header.cljs toolbar-dots-menu): dialogs dispatch
   ls:open-dialog, Recycle navigates to its page. Logged in: cljs drops
   the Login item and appends hr + the user block instead. *)
let global_items () =
  let close () = Runtime.send (Action.Page_menu_set None) in
  [ icon_item "settings" (I18n.t "nav/settings") "settings" (fun () ->
        close ();
        Ui_services.dom_open_dialog "settings")
  ]
  @ (if Settings_state.plugin_system () then
       [ icon_item ~disabled:true "plugins" (I18n.t "nav/plugins") "apps" (fun () ->
             close ();
             Ui_services.dom_open_dialog "plugins") ]
     else [])
  @ [ icon_item "appearance" (I18n.t "nav/appearance") "color-swatch" (fun () ->
        Runtime.send (Action.Appearance_set true))
  ; icon_item "recycle" (I18n.t "storage.recycle/title") "trash" (fun () ->
        close ();
        Page_ops.open_recycle ())
  ; icon_item "export" (I18n.t "export/graph") "database-export" (fun () ->
        close ();
        Ui_services.dom_open_dialog "export-graph")
  ; icon_item "help" (I18n.t "nav/help") "help" (fun () ->
        close ();
        Handbook.open_help ())
  ; icon_item "import" (I18n.t "import/title") "file-upload" (fun () ->
        close ();
        Ui_services.nav_set_hash "#/import")
  ]
  @
  if Rtc_flows.logged_in () && Ui_services.env_component_menus () then
    let label = match Rtc_flows.username (), Rtc_flows.email () with
      | Some username, _ when username <> "" -> username
      | _, Some email -> mask_email email
      | _ -> I18n.t "ui/logout" in
    [ separator "acct-hr";
      icon_item "acct" label "user" (fun () ->
        close ();
        Option.iter (fun anchor ->
          Views_popup.show_custom ~anchor ~align_end:true ~cls:""
            (user_item ~on_sign_out:Views_popup.close_all ()))
          (Ui_services.dom_by_id "toolbar-dots-btn")) ]
  else if Rtc_flows.logged_in () then
    [ separator "acct-hr"; user_item () ]
  else
    (* cljs mounts the session tail after the menu's nav list syncs, so
       base-ui's initial focus lands on the last item before it (Import);
       data-menu-tail excludes it from the initial highlight only —
       ArrowDown still reaches it *)
    [ icon_item ~data_attrs:[ ("data-menu-tail", "") ] "login" (I18n.t "ui/login")
        "user" (fun () ->
          close ();
          Ui_services.dom_open_dialog "login") ]

let view (ax, atop, abot, with_app_items) (p : Model.page option) =
  let inner_width = Ui_services.dom_viewport_width () in
  let flip =
    (not with_app_items) && Popups_state.anchor_above atop abot
  in
  let source =
    if with_app_items then Target "toolbar-dots-btn"
    else Rect {x = Float.max 148. (Float.min ax (inner_width -. 148.)); y = atop;
      width = 0.001; height = Float.max 0.001 (abot -. atop)}
  in
  (* More owns its trigger on both hosts; pointer menus keep a frozen
     target rectangle. Typed anchors handle centering and upward placement. *)
  let surface = Ui_components.menu_surface (popover ~key:"page-menu"
    ~target:(Anchor {side = (if flip then `above else `below); source;
      align = (if with_app_items then `end_ else `center); offset = 0.;
      align_offset = (if with_app_items then -33. else 0.)})
    ~role:`menu ~width:(if with_app_items then 256 else 280)
    ~data_attrs:["data-app-menu", "true"]
    ~on_appear:(fun _ ->
      if with_app_items then
        (if not (Editor_keys.page_menu_navigated ()) then
         match List.rev (Editor_keys.page_menu_items
          ".ls-dots-menu [role='menuitem']:not([aria-disabled='true']):not([data-menu-tail])") with
         | target :: _ -> target.Ui_services.focus ()
         | [] -> ())
      else
        Option.iter (fun menu ->
          menu.Ui_services.set_attr "tabindex" "-1";
          menu.Ui_services.focus ())
          (Ui_services.dom_query ".ls-context-menu-content"))
    ~transition:Ui_components.popover_transition
    ~on_dismiss:(fun _ -> Runtime.send (Action.Page_menu_set None))
    ~style_class:
      (if with_app_items then "ui__dropdown-menu-content ls-dots-menu"
       else "ui__dropdown-menu-content ls-context-menu-content")
    (* cljs header.cljs toolbar-dots-menu = page items + hr + app
       items; a page right-click shows page items only *)
    (match p, with_app_items with
     | Some p, true ->
         page_items p @ [ separator "pg-app" ] @ global_items ()
     | Some p, false -> page_items p
     | None, _ -> global_items ())) in
  (* Keep the menu below its live anchor even when the new row would
     otherwise push it to the side of a short window. *)
  match source with
  | Parent | Rect _ -> surface
  | Target id ->
      Lui_elements.scoped (fun ctx ->
        match Ui_services.dom_by_id id with
        | None -> surface
        | Some trigger ->
            let height = Ui_services.viewport_height_signal ~scheduler:ctx.ui_scheduler ~scope:ctx.ui_scope in
            let available viewport =
              let _, y, _, h = trigger.Ui_services.rect () in
              max 0 (int_of_float (viewport -. y -. h -. 5.)) in
            Ui_parts.int_prop Lui_protocol.MaxHeight ~value:(reactive available height) surface)

(* Context menus have an explicit target. Only journal views can use
   today's journal as an implicit toolbar target. *)
let resolve_menu_page (m : Model.t) uuid =
  let by_uuid u (p : Model.page) = p.page_uuid = Some u in
  match uuid, m.route_page with
  | Some u, Some p when by_uuid u p -> m.route_page
  | Some u, _ -> List.find_opt (by_uuid u) m.journals
  | None, _ ->
    match m.route with
    | Model.Page _ | Model.Block_zoom _ | Model.Library -> m.route_page
    | Model.Home | Model.Journals ->
      List.find_opt
        (fun (p : Model.page) ->
          p.page_journal_day = Some (Dates.today_journal_day ()))
        m.journals
    | _ -> None

(* stop overlay clicks from leaking to the dialog handler *)
let dialog_view (m : Model.t) =
  match m.page_menu with
  | Some (ax, atop, abot, with_app, uuid) ->
      view (ax, atop, abot, with_app) (resolve_menu_page m uuid)
  | None -> Logseq_el.nothing
