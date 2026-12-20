(* Left sidebar contents — mirrors components/left_sidebar.cljs DOM
   contract (docs/e2e-contract.md §3.2):

   #left-sidebar(.is-open|.is-closing)
     .left-sidebar-inner.as-container > .wrap
       .sidebar-header-container   (navigations group + .as-edit menu)
       .sidebar-contents-container (favorites, recents, toolbar)
     .shade-mask

   The wrapper .cp__sidebar-left-layout + is-open class lives in
   chrome.ml; this file owns everything inside it. *)

open Lui_elements
module D = Logseq_el
module P = Lui_protocol

let t = Sidebar_state.t

(* Sidebar page/nav link text size. Themes may pin an exact value through
   typography.sidebarItem.size (compiled as --lx-sidebar-item-size); when no
   theme defines it the fallback keeps the stock 0.875rem and the var chain
   resolves exactly like the plain literal did. *)
let sidebar_link_font_size = "var(--lx-sidebar-item-size, 0.875rem)"

(* Container activation must opt into Press as well as pointer details;
   otherwise a passive text or icon leaf can own the native click. *)
let arm_press ~on_press_detail (elem : Lui_elements.t) : Lui_elements.t =
 Lui_elements.custom (fun ctx parent ->
  let node = Lui_elements.mount ctx ?parent elem in
  enable ctx node P.PressEnabled;
  enable ctx node P.PointerEnabled;
  ignore (on_event ctx node
    (function P.PressDetail _ -> true | _ -> false)
    (function P.PressDetail (_, detail) -> on_press_detail detail | _ -> assert false));
  node)


(* Sidebar glyphs use the shared canonical registry and semantic wrapper. *)
let icon_ ?key ?(cls = "") ?(size = 16) ?(attrs = []) ?transition name =
  icon ?key
    ~name:(Icons.name_ref name)
    ~point_size:size
    ~data_attrs:attrs
    ?transition
    ~style_class:("ui__icon" ^ if cls = "" then "" else " " ^ cls)
    []

(* ---------- popup menu helpers ---------- *)

(* Popovers own outside dismissal, Escape and focus return through their
   shared layer lifecycle. Sidebar state only handles the dismiss action. *)
let menu_box ~key ~at ?min_width ~extra_cls ~dismiss children =
  Ui_components.menu_surface (popover ~key ~target:(let x, y = at in At (x, y)) ~role:`menu ?min_width ~on_dismiss:dismiss
    ~data_attrs:["data-app-menu", "true"]
    ~transition:Ui_components.popover_transition
    ~style_class:("ui__dropdown-menu-content" ^ extra_cls)
    children)

(* combo shortcut inside a menu item (ui/dropdown-shortcut):
   .shui-shortcut-combo.shui-shortcut-glow > kbd*, pushed to the row end
   (cljs ml-auto pl-2) *)
let menu_sc caps =
  row ~key:"sc" ~main:`end_ ~cross:`center ~grow:1.
    [ Ui_components.shortcut_combo ~key:"sc-box" ~glow:true
        (List.concat
           (List.mapi
              (fun i cap ->
                (if i > 0 then
                   [ Ui_components.keycap_separator
                       ~key:("sep" ^ string_of_int i) ]
                 else [])
                @ [ Ui_components.keycap ~key:("k" ^ string_of_int i)
                      ~boxed:false ~glow:true ~min_slot:20
                      ~value:(cap) ])
              caps)) ]
;;

(* ---------- nav edit (checkbox) menu ---------- *)

let nav_labels =
  [ ("flashcards", "nav/flashcards")
  ; ("all-pages", "nav.all-pages/label")
  ; ("tag/tasks", "nav/tasks")
  ; ("tag/assets", "nav/assets")
  ]

let nav_edit_menu st =
  (* menu_item carries the checkbox state via ~checked_signal; role /
     aria-checked ride data_attrs so the e2e
     `[role='menuitemcheckbox'][aria-checked]` hook sees them *)
  let mk (nav, label) =
    Ui_components.with_props [Ui_components.Prop.selected_background "transparent"]
    (Ui_components.menu_item ~key:("cb-" ^ nav) ~style_class:"ui__dropdown-menu-item"
      ~text:(t label)
      ~data_attrs:
        (reactive
           (fun cur ->
             [ ("role", "menuitemcheckbox")
             ; ("aria-checked", if List.mem nav cur then "true" else "false")
             ])
           (Signal.value st.Sidebar_state.nav_checked))
      ~selection_placement:`leading ~gap:8
      ~checked:(reactive (fun cur -> List.mem nav cur)
        (Signal.value st.Sidebar_state.nav_checked))
      ~on_press:(fun _ ->
        Sidebar_state.toggle_nav st nav
          (not
             (List.mem nav
                (Runtime.signal_get st.Sidebar_state.nav_checked))))
      [])
  in
  box ~key:"nav-edit-menu"
    [ Ui_components.menu_surface
        (popover ~key:"menu-box" ~role:`menu
          ~data_attrs:["data-app-menu", "true"]
          ~target:(Anchor { side = `below; source = Target "nav-edit-trigger";
            align = `center; offset = 0.; align_offset = 1. }) ~min_width:128
          ~transition:Ui_components.popover_transition
          ~style_class:"ui__dropdown-menu-content"
          ~on_dismiss:(fun _ -> Sidebar_state.close_menu st)
          (List.map mk nav_labels)) ]

(* ---------- plugins dropdown (toolbar-plugins-manager) ---------- *)

let plugins_menu st =
  let owner =
    (Signal.signal_owner (Signal.value st.Sidebar_state.open_menu))
  in
  let extra_item key label icn f =
    Ui_parts.pressable
      ~on_press:(fun _ ->
        Sidebar_state.close_menu st;
        f ())
      (row ~key:("pm-x-" ^ key) ~cross:`center ~gap:4
         ~style_class:"ui__dropdown-menu-item"
         ~data_attrs:[ ("role", "menuitem") ]
         [ icon_ icn; text ~value:label [] ])
  in
  let pinned = Plugin_host.pinned () in
  let item_row (it : Plugin_host.ui_item) =
    let key = Plugin_host.jstr it.it_opts "key" in
    let pkey = it.it_pid ^ ":" ^ key in
    let pinned_ = List.mem pkey pinned in
    Ui_parts.pressable
      ~on_press:(fun _ -> Plugin_host.toggle_pinned pkey)
      (row ~key:("pm-i-" ^ pkey) ~cross:`center
         ~style_class:"ui__dropdown-menu-item"
         ~data_attrs:[ ("role", "menuitem") ]
         [ row ~key:("wrap-" ^ pkey) ~cross:`center
             [ (* plugin UI injects into this slot by element id
                  (Plugin_host.inject_toolbar_ui → get_element_by_id) *)
               box ~key:("slot-" ^ pkey)
                 ~accessibility_identifier:(Plugin_host.slot_id it)
                 []
             ; text ~key:("lbl-" ^ pkey) ~value:key
                 ~padding_horizontal:2 []
             ; row ~key:("pin-" ^ pkey) ~cross:`center
                 [ icon_ (if pinned_ then "pinned" else "pin") ]
             ]
         ])
  in
  box ~key:"plugins-menu"
    [ menu_box ~key:"menu-box" ~extra_cls:"toolbar-plugins-manager-content"
        ~min_width:200 ~dismiss:(fun _ -> Sidebar_state.close_menu st)
        (* cljs anchors right:16px; ~at is left-edge so place it at
           viewport-right - 16 - min-width (the positioner clamps wider
           content against the right edge the same way right:16 did) *)
        ~at:(Ui_services.dom_viewport_width () -. 216., 64.)
        (reactive
           (fun _dirty ->
             column ~key:"pm-body"
               (List.map item_row (Plugin_host.toolbar_items ())))
           (Plugin_host.dirty_value owner)
        :: [ extra_item "plugins" (t "nav/plugins") "apps"
               (fun () -> Dialogs_state.open_ "plugins")
           ; extra_item "themes" (t "nav/themes") "palette"
               (fun () -> Dialogs_state.open_ "plugins")
           ; extra_item "settings" (t "nav/settings") "adjustments"
               (fun () -> Sidebar_state.open_dialog "settings")
           ])
    ]

(* cljs left_sidebar.cljs x-menu-content: dropdown at the pointer with
   "Unfavorite" (favorites only) + "Open in sidebar", icons and keycap
   shortcuts; content-props class w-60 *)
let lp_menu_items st ~close ~target ~recent =
  let item key label icon_name caps on_click =
    Menu_item.dropdown_el ~key:("lp-" ^ key) ~label ~height:33
      ~icon:(Icons.name_ref icon_name)
      ~after:(match caps with [] -> [] | _ -> [ menu_sc caps ])
      ~on_click:(fun () -> close (); on_click ()) ()
  in
  (if recent then []
   else
     [ item "unfavorite" (t "page/unfavorite") "star-off"
         (Keymap_record.keycaps "mod+shift+f")
         (fun () ->
           if Wire.is_uuid_string target then Sidebar_state.unfavorite st target)
     ])
  @ [ item "open-sidebar" (t "sidebar.right/open") "layout-sidebar-right"
        [ {js|⇧|js}; "Click" ]
        (fun () -> Sidebar_state.open_ref st target) ]
;;

let lp_menu st =
  match !Sidebar_state.lp_ctx with
  | None -> spacer ~key:"lp-none" []
  | Some (target, recent, ax, atop, abot) ->
      let items =
        lp_menu_items st ~target ~recent
          ~close:(fun () -> Sidebar_state.close_menu st)
      in
      (* cljs popup-show! anchors the dropdown to the event target:
         centered on it below (ls-anchor-cx translates the positioner
         back half its width), flipping above when the space below runs
         out (ls-anchor-top lifts it by its own height) *)
      let w = 240. in
      let flip = Popups_state.anchor_above atop abot in
      let x =
        Float.max ((w /. 2.) +. 5.)
          (Float.min ax
             (Ui_services.dom_viewport_width () -. (w /. 2.) -. 5.))
      in
      Ui_components.menu_surface
        (dropdown_menu_view (Ui_components.dropdown_menu ~key:"lp-menu" ~target:(Menu_at (x, if flip then atop else abot))
           ~width:240
           ~transition:Ui_components.popover_transition
           ~on_dismiss:(fun _ -> Sidebar_state.close_menu st)
           ~style_class:
             ("ui__dropdown-menu-content ls-anchor-cx"
             ^ if flip then " ls-anchor-top" else "")
           items))
;;

(* ---------- repos dropdown (cljs graphs-selector popup) ---------- *)

(* cljs repo.cljs repos-dropdown-content: "Switch to:" header (only
   when >1 repo), the switch list minus the current graph, then the
   quick-actions footer. Remote rows render only for a logged-in user. *)
let repos_menu_content st refresh_button (m : Model.t) transfer remote_graphs : t =
  let cur = Option.value m.Model.repo ~default:"" in
  let by_seen a b =
    compare
      (Option.value (Graphs_meta.last_seen b) ~default:0.)
      (Option.value (Graphs_meta.last_seen a) ~default:0.)
  in
  let remote = if Rtc_flows.logged_in () then remote_graphs else [] in
  let local_names = List.map Graphs_view.short_name m.Model.repos in
  let remote_only =
    List.filter
      (fun (graph : Graphs_ops.remote_graph) -> not (List.mem graph.name local_names))
      remote
  in
  let switch_repos =
    List.sort by_seen
      (List.filter (fun r -> r <> cur) m.Model.repos)
  in
  let n_repos = List.length m.Model.repos + List.length remote_only in
  let close () = Sidebar_state.close_menu st in
  let remote_status ({uuid; ready; _} : Graphs_ops.remote_graph) =
    if not ready then Some (I18n.t "graph/preparing")
    else if transfer = Some (Graphs_ops.Downloading uuid) then
      Some (I18n.t "graph/downloading")
    else None
  in
  let remote_icon ({e2ee; _} : Graphs_ops.remote_graph) =
    Icons.name_ref (if e2ee then "lock" else "cloud")
  in
  let graph_label name = function
    | Some status -> name ^ {js| · |js} ^ status
    | None -> name
  in
  let repo_item repo =
    let name = Graphs_view.short_name repo in
    let cloud = List.find_opt (fun (graph : Graphs_ops.remote_graph) -> graph.name = name) remote in
    let status = Option.bind cloud remote_status in
    let open_new_window detail =
      if detail.P.modifiers land 2 <> 0 then begin
        close ();
        Graphs_view.open_in_another_tab repo
      end
    in
    Menu_item.el ~key:("rp-" ^ repo) ~cls:Menu_item.graphs_cls
      ~label:(graph_label name status) ~disabled:(Option.is_some status)
      ?icon:(Option.map remote_icon cloud)
      ?on_press_detail:(if Ui_services.env_native_drag () then Some open_new_window else None)
      ~on_click:(fun () ->
        (* Native pointer activation sends PressDetail before Press. *)
        if Runtime.signal_get st.Sidebar_state.open_menu = "repos" then begin
          close ();
          ignore (Graphs_ops.navigate_journal repo)
        end)
      ()
  in
  let remote_item ({name; uuid; _} as graph : Graphs_ops.remote_graph) =
    let status = remote_status graph in
    let label = graph_label name status in
    Menu_item.el ~key:("rr-" ^ uuid) ~cls:Menu_item.graphs_cls ~label
      ~disabled:(Option.is_some status || Option.is_some transfer)
      ~icon:(remote_icon graph)
      ~on_click:(fun () ->
        close ();
        ignore (Graphs_ops.download_remote graph))
      ()
  in
  let action key label icn act =
    (* cljs repos-footer: ghost button rows — icon + label, w-full *)
    Ui_components.with_props
      [ Ui_components.Prop.opacity 0.7
      ; Ui_components.Prop.hover_opacity 0.9 ]
      (Ui_components.button ~text:"" ~key ~variant:`ghost ~size:`sm
      ~label ~height:32 ~corner_radius:4 ~main:`start ~gap:6
      ~on_press:(fun _ ->
        close ();
        act ())
        [ icon_ ~size:18 icn; text ~key:"t" ~value:label [] ])
  in
  column ~key:"wrap"
        [ (if n_repos <= 1 then Logseq_el.nothing
           else
             Ui_components.with_props
               [ Ui_components.Prop.font_size "0.875rem"
               ; Ui_components.Prop.font_weight 500 ]
               (row ~key:"hd" ~main:`space_between ~cross:`center
                  ~padding:8 ~opacity:0.5
                  [ Ui_components.with_props [Ui_components.Prop.padding_bottom 4]
                      (text ~key:"h4" ~value:(I18n.t "graph.switch/prompt") [])
                  ; if Rtc_flows.logged_in () then refresh_button else Logseq_el.nothing ]))
        ; (if n_repos <= 1 then Logseq_el.nothing
           else
             scroll ~key:"lst" ~orientation:`vertical ~max_height:320
               ~margin_horizontal:(-8)
               [Ui_components.with_props [Ui_components.Prop.padding_bottom 8]
                 (column ~padding_horizontal:8
                   (List.map repo_item switch_repos @ List.map remote_item remote_only))])
        ; (if n_repos <= 1 then Logseq_el.nothing else
             separator ~key:"qa-separator" ~height:1 ~margin_horizontal:(-8)
               ~background:"hsl(var(--border))" [])
        ; Ui_components.with_props
            [ Ui_components.Prop.padding_top 12
            ; Ui_components.Prop.padding_right 8
            ; Ui_components.Prop.padding_bottom 6
            ; Ui_components.Prop.padding_left 4 ]
          (column ~key:"qa" ~margin_horizontal:(-8)
            ~margin_top:(if n_repos<=1 then -6 else 0)
            [ action "qa-new" (I18n.t "graph/create-db") "database-plus"
                (fun () -> Dialogs_state.open_ "new-graph")
            ; action "qa-imp" (I18n.t "import/notes") "database-import"
                (fun () -> Ui_services.nav_set_hash "#/import")
            ; if Ui_services.env_native_drag () then
                action "qa-add-existing" (I18n.t "graph.add-existing/action") "folder-plus"
                  (fun () -> Dialogs_state.open_ "add-existing-graph")
              else Logseq_el.nothing
            ; action "qa-all" (I18n.t "graph/all-graphs") "layout-2" (fun () ->
                  Ui_services.nav_set_hash
                    (Runtime.nav_hash "#/graphs")) ]) ]

let repos_menu st (ms : Model.t Signal.signal) : t =
  Lui_elements.scoped (fun ctx ->
  let transfer = Graphs_ops.transfer_signal ~scheduler:ctx.ui_scheduler in
  let remote_graphs = Graphs_ops.remote_graphs_signal ctx in
  let loading = Graphs_ops.remote_loading_signal ctx in
  let refresh () =
    if not (Graphs_ops.remote_loading ()) then
      ignore (Graphs_ops.list_remote_graphs ())
  in
  refresh ();
  let refresh_label = I18n.t "graph/refresh-remote-graphs" in
  let refresh_button =
    Ui_components.button ~key:"refresh-remote-graphs" ~variant:`ghost ~size:`sm
      ~width:24 ~height:24 ~padding:4 ~text:"" ~label:refresh_label ~tooltip:refresh_label
      ~disabled:(reactive Fun.id loading)
      ~on_press:(fun _ -> refresh ())
      [ reactive
          (fun pending ->
            if pending then spinner ~width:16 ~height:16 []
            else icon_ "refresh")
          loading ]
  in
  Ui_components.menu_surface (popover ~key:"repos-menu" ~target:(Anchor { side = `below; source = Target "graph-selector";
                                                          align = `start; offset = 0.; align_offset = (-4.) })
    ~role:`menu ~min_width:300 ~max_width:400
    ~data_attrs:["data-app-menu", "true"]
    ~padding_horizontal:8
    ~transition:Ui_components.popover_transition
    ~on_dismiss:(fun _ -> Sidebar_state.close_menu st)
    ~style_class:"ui__dropdown-menu-content repos-list"
    [ reactive (repos_menu_content st refresh_button) ms transfer remote_graphs ]))

let menu_host st =
 Lui_elements.scoped (fun _ ->
  (reactive
    (fun menu ->
      match menu with
      | "nav-edit" -> nav_edit_menu st
      | "plugins" -> plugins_menu st
      | m when String.length m > 3 && String.sub m 0 3 = "lp-" ->
          lp_menu st
      | _ -> Logseq_el.nothing)
    (Signal.value st.Sidebar_state.open_menu)))

(* ---------- navigations ---------- *)

(* cljs shui/shortcut separate-keys: space-separated bindings render one
   kbd per key inside .shui-shortcut-separate *)
let shortcut_hint hov binding =
  let keys = String.split_on_char ' ' binding in
  row ~key:("sc-" ^ binding) ~cross:`center
    [ row ~key:"wrap" ~style_class:"keyboard-shortcut" ~cross:`center
        ~display:`inline_flex ~gap:2 ~margin_left:4 ~margin_right:8
        ~opacity_signal:
          (Signal.map (fun h -> if h then 1. else 0.) (Signal.value hov))
        [ Ui_components.shortcut_separate ~key:"sep" ~glow:false
            (List.mapi
               (fun i k ->
                 Ui_components.keycap ~key:("k" ^ string_of_int i)
                   ~boxed:true ~glow:true ~min_slot:20
                   ~value:((String.uppercase_ascii k)))
               keys) ] ]

let sidebar_foreground = "hsl(var(--foreground))"

(* cljs sidebar-item: wrapper div gets the nav class (+ `active`), the
   inner `a.item` also gets `active` when the route matches *)
let nav_link ~sched ~key ~class_ ~active ~title ~icon_name ?shortcut ?on_shift_click ?href ?link_id
    ?(opens_dialog = false) ~on_click
    ?(more = Logseq_el.nothing) () =
 Lui_elements.scoped (fun context ->
  let act = if active then " active" else "" in
  let hov = Signal.state sched false in
  let tail =
    match shortcut with Some s -> [ shortcut_hint hov s ] | None -> []
  in
  let icon =
    Ui_components.with_props
      [ Ui_components.Prop.margin_left 0
      ; Ui_components.Prop.margin_right 8
      ; Ui_components.Prop.foreground sidebar_foreground
      ; Ui_components.Prop.opacity 0.7 ]
      (icon_ icon_name)
  in
  let leading =
    [ icon
    ; text ~grow:1. ~foreground:sidebar_foreground ~white_space:`nowrap
        ~text_overflow:`ellipsis ~value:title [] ]
  in
  let style_class = "item group" ^ act in
  let on_pointer_enter _ =
    Signal.set hov true;
    Runtime.flush ()
  in
  let on_pointer_leave _ =
    Signal.set hov false;
    Runtime.flush ()
  in
  let children = leading @ tail @ [ more ] in
  let item =
    if opens_dialog then
      button ~text:"" ~label:title ~variant:`ghost ~main:`start ~cross:`center
        ~container_relative_frame:`horizontal ~text_alignment:`start
        ~padding:0 ~gap:0 ~border_width:0 ~corner_radius:6 ~height:32
        ~background:"transparent" ~style_class ~on_pointer_enter ~on_pointer_leave
        ~on_press:(fun _ -> on_click ()) children
    else
      row ~cross:`center ~corner_radius:6 ~height:32
        ?container_relative_frame:(Option.map (fun _ -> `horizontal) href)
        ~style_class ~on_pointer_enter ~on_pointer_leave
        ?background:(if active then
          Some "var(--lx-gray-04, var(--ls-quaternary-background-color))" else None)
        children
  in
  (* Links and real buttons activate through the browser; the
     pressable div rows would be focusable-but-inert, so they join the
     tab order and register their click closure for the document
     keydown dispatch in Sidebar_state. *)
  let needs_kb =
    (* the document keydown dispatch targets these rows through
       closest/query, which native snapshot hosts cannot run — there the
       row must stay out of the tab order rather than focusable-but-inert *)
    (not (Ui_services.env_native_block_controls ()))
    && (match href, on_shift_click with
        | Some _, _ -> false
        | None, None when opens_dialog -> false
        | _ -> true)
  in
  if needs_kb then
    Sidebar_state.register_kb_action key (fun shift ->
      (* mirror arm_press: shift activates the sidebar-open action *)
      match shift, on_shift_click with
      | true, Some shift_click -> shift_click ()
      | _ -> on_click ());
  (box ~key ~style_class:(class_ ^ act)
    ~data_attrs:(if needs_kb then
        [ ("tabindex", "0"); ("data-kb-action", key) ] else [])
    [ (match href, on_shift_click with
       | Some url, _ -> (fun content ->
           (* cljs sidebar-item always navigates via the SPA path; web
              Link alone can paint :active without calling on_click.
              On the retained host, only the press may start navigation:
              a default href would bypass the title save in on_click. *)
           let url = if Lui_ui.host context = Lui_protocol.GenericHost
             then None else Some url in
           link ?url ?accessibility_identifier:link_id ~target:`self_
             ~container_relative_frame:`horizontal
             ~on_press:(fun _ -> on_click ()) [content])
       | None, None when opens_dialog -> Fun.id
       | None, None -> Ui_parts.pressable ~on_press:(fun _ -> on_click ())
       | None, Some shift_click -> arm_press ~on_press_detail:(function
           | d ->
               if d.modifiers land 2 <> 0 then shift_click () else on_click ()))
        (Ui_components.with_props
           [ Ui_components.Prop.cursor `pointer
           ; Ui_components.Prop.font_size sidebar_link_font_size
           ; Ui_components.Prop.font_weight 500
           ; Ui_components.Prop.line_height "1rem"
           ; Ui_components.Prop.padding_left 6
           ; Ui_components.Prop.padding_right 2
           ; Ui_components.Prop.opacity 0.8
           ; Ui_components.Prop.hover_opacity 1.
           ; Ui_components.Prop.hover_background
               "var(--lx-gray-04, \
                var(--ls-quaternary-background-color))" ]
           item) ]))

let all_pages_nav_id = "all-pages-nav"

let nav_route ~sched ~class_ ~active ~title ~icon_name ?shortcut hash =
  let all_pages = hash = "#/all-pages" in
  nav_link ~sched ~key:("nl-" ^ class_) ~class_ ~active ~title ~icon_name
    ?shortcut
    ?href:(if all_pages then Some (Runtime.nav_hash hash) else None)
    ?link_id:(if all_pages then Some all_pages_nav_id else None)
    ~on_click:(fun () ->
      Page_ops.after_title_edit (fun () ->
        Ui_services.nav_set_hash (Runtime.nav_hash hash);
        Ui_services.dom_dispatch "ls:navigate"))
    ()

let tag_nav ~sched ~active_route class_ label uuids =
  match List.assoc_opt class_ uuids with
  | Some uuid ->
      Some
        (nav_link ~sched ~key:("tag-" ^ class_) ~class_:("tag-view-nav " ^ class_)
           ~active:(active_route = Model.Page uuid)
           ~title:(t label) ~icon_name:"hash"
           ~on_click:(fun () ->
             Page_ops.after_title_edit (fun () -> Sidebar_state.navigate_to_page uuid))
           ())
  | None -> None

let due_count_badge () =
  reactive
    (fun (n : int) ->
      if n > 0 then
        text ~value:(string_of_int n) ~margin_left:4 ~padding_horizontal:12
          ~padding_vertical:2 ~font_size:"0.75rem" ~font_weight:500 ~corner_radius:9999
          []
      else Logseq_el.nothing)
    (Cards_state.Due_count.signal ())

(* active nav per route — cljs sidebar-navigations-loaded *)
let nav_items ~sched ~active_route ~flashcards (checked, tag_uuids) =
  List.filter_map
    (fun nav ->
      match nav with
      | "flashcards" -> (
          (* cljs: hidden unless :feature/enable-flashcards?, and a
             due-count pill rides the item *)
          if not flashcards then None
          else
            Some
              (nav_link ~sched ~key:"nl-flashcards" ~class_:"flashcards-nav"
                 ~active:false ~title:(t "nav/flashcards") ~icon_name:"cards"
                 ~shortcut:"g f" ~opens_dialog:true
                 ~on_click:(fun () ->
                   Cards_state.update_due_count ();
                   Sidebar_state.open_cards ())
                 ~more:(due_count_badge ())
                 ()))
      | "all-pages" ->
          Some
            (nav_route ~sched ~class_:all_pages_nav_id
               ~active:(active_route = Model.All_pages) ~title:(t "nav.all-pages/label")
               ~icon_name:"files" "#/all-pages")
      | "tag/tasks" -> tag_nav ~sched ~active_route "tasks" "nav/tasks" tag_uuids
      | "tag/assets" ->
          tag_nav ~sched ~active_route "assets" "nav/assets" tag_uuids
      | _ -> None)
    checked

let nav_group ms st =
 Lui_elements.scoped (fun ctx ->
  (* sidebar badge cell — idle until the nav mounts it *)
  Cards_state.Due_count.mount ctx 0;
  if not (Cards_state.Due_count.ready ()) then ()
  else Cards_state.update_due_count ();
  let nav_hov = Signal.state ctx.Lui_ui.ui_scheduler false in
  (box ~key:"nav-group" ~padding_horizontal:12
    ~style_class:"sidebar-content-group is-expand"
    [ column ~key:"nav-inner" ~style_class:"sidebar-content-group-inner"
        [ Ui_components.with_props
            [ Ui_components.Prop.inset_top (-4.)
            ; Ui_components.Prop.z_index 2
            ; Ui_components.Prop.user_select `none
            ; Ui_components.Prop.cursor `default ]
            (row ~key:"nav-hd" ~cross:`center ~main:`space_between
               ~data_attrs_signal:
                 (Signal.constant ctx.Lui_ui.ui_scheduler
                    [ ("style", "position:sticky;top:-4px") ])
               ~height:32 ~corner_radius:6 ~padding_horizontal:4
               ~on_pointer_enter:(fun _ ->
                 Signal.set nav_hov true;
                 Runtime.flush ())
               ~on_pointer_leave:(fun _ ->
                 Signal.set nav_hov false;
                 Runtime.flush ())
               ~style_class:"hd non-collapsable enter-show-more"
               ~data_attrs:
                 [ ("style", "padding-left:8px;padding-right:4px") ]
               [ box ~key:"nav-name" ~style_class:"a" ~margin_left:4
                   [ Ui_components.with_props
                       [ Ui_components.Prop.font_size "0.875rem"
                       ; Ui_components.Prop.line_height "1.25rem"
                       ; Ui_components.Prop.font_weight 500 ]
                       (row ~cross:`center ~grow:1. ~opacity:0.5
                          ~style_class:"wrap-th"
                          [ (* web .wrap-th > .lui-text: sm:text-xs
                               (12px/16px) — the smaller label reads
                               as a section header, not a button *)
                            text ~font_size:"0.75rem"
                              ~line_height:"1rem"
                              ~foreground:sidebar_foreground
                              ~value:(t "sidebar.left/navigations") [] ]) ]
               ; row ~key:"nav-more" ~style_class:"b" ~cross:`center
                   ~width:28 ~height:32 ~main:`center
                   ~opacity:(reactive (fun h -> if h then 0.8 else 0.)
                     (Signal.value nav_hov))
                   ~transition:"opacity 0.15s"
                   [ Ui_parts.pressable
                       ~on_press:(fun _ ->
                         Sidebar_state.toggle_menu st "nav-edit")
                       (Ui_components.with_props
                          [ Ui_components.Prop.position `relative
                          ; Ui_components.Prop.inset_top (-2.)
                          ; Ui_components.Prop.opacity 0.6
                          ; Ui_components.Prop.hover_opacity 0.8 ]
                          (row ~grow:1. ~style_class:"as-edit" ~accessibility_identifier:"nav-edit-trigger"
                             [ Ui_components.with_props
                                 [ Ui_components.Prop.margin_left 7
                                 ; Ui_components.Prop.foreground sidebar_foreground
                                 ; Ui_components.Prop.opacity 0.7 ]
                                 (icon_ ~size:14 "filter-edit") ])) ] ])
        ; box ~key:"nav-bd" ~style_class:"bd"
            [ reactive
                ~equal:(fun ((a : Model.t),checked_a,tags_a,home_a) ((b : Model.t),checked_b,tags_b,home_b) ->
                  a.route=b.route && a.graph_config=b.graph_config
                  && checked_a=checked_b && tags_a=tags_b && home_a=home_b
                  && Sidebar_state.home_route_active a home_a = Sidebar_state.home_route_active b home_b)
                (fun (model : Model.t) checked tag_uuids home ->
                  let route=model.route in
                  column ~key:"navs" ~gap:2 ~margin_top:4
                    ~style_class:"sidebar-navigations"
                    ~data_attrs:[ ("style", "margin-top:4px") ]
                    (* cljs journals item navigates on click; its anchor
                       carries no href. go-to-journals! targets
                       #/all-journals when a default-home page owns #/ *)
                    ((match home, Sidebar_state.configured_home model with
                      | Some _, Some name ->
                          nav_link ~sched:ctx.Lui_ui.ui_scheduler ~key:"nl-home"
                            ~class_:"home-nav"
                            ~active:(Sidebar_state.home_route_active model home)
                            ~title:name
                            ~icon_name:"home" ~shortcut:"g h"
                            ~on_click:(fun () ->
                              Page_ops.after_title_edit (fun () ->
                                Ui_services.nav_set_hash (Runtime.nav_hash "#/");
                                Ui_services.dom_dispatch "ls:navigate")) ()
                      | _ -> nav_link ~sched:ctx.Lui_ui.ui_scheduler ~key:"nl-journals"
                       ~class_:"journals-nav"
                       ~active:(route = Model.Journals || route = Model.Home)
                       ~title:(t "nav/journals") ~icon_name:"calendar"
                       ~shortcut:"g j"
                       ~on_shift_click:(fun () ->
                         Page_ops.cancel_title_navigation ();
                         Sidebar_state.open_today_journal st)
                       ~on_click:(fun () ->
                         Page_ops.after_title_edit (fun () ->
                           ignore
                             (Js.Promise.then_
                                (fun h ->
                                  Ui_services.nav_set_hash
                                    (Runtime.nav_hash h);
                                  Ui_services.dom_dispatch "ls:navigate";
                                  Js.Promise.resolve ())
                                (Router.go_to_journals_target ()))))
                       ())
                    :: nav_items ~sched:ctx.Lui_ui.ui_scheduler ~active_route:route
                         ~flashcards:(Model.flashcards_enabled model)
                         (checked, tag_uuids)
                  ))
                ms (Signal.value st.Sidebar_state.nav_checked) (Signal.value st.nav_tag_uuids)
                  (Signal.value st.home_page)
            ]
        ]
    ]))

(* ---------- favorites / recents ---------- *)


let page_item_el st (p : Model.page) ~li_class ~recent ~key =
  let go_page shift =
    if shift then
      match p.Model.page_uuid with
      | Some u -> Sidebar_state.open_uuid st u
      | None -> ()
    else
      (* cljs page-name -> redirect-to-page! prefers :block/uuid so the
         hash is #/page/<uuid>, matching master's recent/favorite clicks. *)
      Sidebar_state.navigate_to_page
        ?open_known:(if Ui_services.env_native_block_controls () then Some Router.open_sidebar_page else None)
        (match p.Model.page_uuid with
         | Some u -> u
         | None -> p.Model.page_title)
  in
  let pointer = Drag_drop.Pointer.create () in
  let drag_down (detail : pointer_detail) =
    match p.Model.page_uuid with
    | Some source when not recent && detail.button = 0 ->
        let repo = Runtime.repo () in
        let candidate (event : Ui_services.ev) =
          let width =
            Sidebar_state.left_inner_width
              (Runtime.signal_get st.Sidebar_state.left_width)
              (Runtime.signal_get st.Sidebar_state.viewport_w) in
          if Runtime.repo () <> repo || event.x < 0. || event.x > float_of_int width
          then None
          else Sidebar_state.favorite_destination st ~source
              ~allow_end:(event.y > detail.y) ~x:event.x ~y:event.y in
        let publish next =
          if Runtime.signal_get st.Sidebar_state.favorite_drop <> next then
            Runtime.signal_set st.Sidebar_state.favorite_drop next in
        Drag_drop.Pointer.start pointer ~distance:5. ~x:detail.x ~y:detail.y ~label:(Model.navigation_title p)
          ~move:(fun event -> publish (candidate event))
          ~drop:(fun event ->
            let destination = candidate event in
            Runtime.publish_together (fun () ->
              publish None;
              Sidebar_state.finish_favorite_drag st ~repo destination))
          ~on_cancel:(fun () -> publish None)
    | _ -> ()
  in
  let lp_ref =
    match p.Model.page_uuid with
    | Some u -> u
    | None -> p.Model.page_title
  in
  (* The row remains passive; the dots menu owns its own trigger and popup. *)
  let page_menu_items =
    lp_menu_items st ~target:lp_ref ~recent ~close:(fun () -> ())
  in
  let css_transform = Ui_services.env_css_transform_icons () in
  (* Web measures the 75%-scaled trigger. In native, inset the menu
     anchor by half the 8px difference from the 32px hit box. *)
  let menu_offset = if css_transform then 0. else -4. in
  let native = Ui_services.env_native_block_controls () in
  let page_action hovered =
    let trigger =
      menu_trigger ~key:"sidebar-page-actions-trigger"
        ~label:(t "ui/show-more")
        ~accessibility_identifier:("sidebar-page-actions-" ^ lp_ref)
        ~icon:(if css_transform
               then Icons.name_ref "dots" else Icons.sidebar_page_actions_icon)
        ~style_class:"capsule sidebar-page-actions ui__button"
        ~data_attrs:[("style", "transform:scale(0.75);font-size:0.875rem")]
        (Ui_components.dropdown_menu ~key:"sidebar-page-actions-menu"
            ~width:240
            (* The popup owns its foreground independently of the trigger cell. *)
            ?foreground:(if native then Some Ui_theme.application_foreground else None)
            ~target:(Menu_anchor {side=`below; align=`center; offset=menu_offset})
            ~on_dismiss:(fun _ -> ()) page_menu_items)
    in
    if native then
      let trigger =
        Ui_components.with_props [Ui_components.Prop.background "transparent"] trigger in
      Ui_parts.float_prop Lui_protocol.IconOpacity
        ~value:(reactive (fun hovered -> if hovered then 0.4 else 0.) hovered) trigger
      |> Ui_parts.float_prop Lui_protocol.HoverIconOpacity ~value:0.8
      |> Ui_parts.float_prop Lui_protocol.PressedIconOpacity ~value:1.
    else trigger
  in
  Lui_elements.scoped (fun ctx ->
  let scope = ctx.Lui_ui.ui_scope in
  Signal.on_unmount scope (fun () -> Drag_drop.Pointer.cancel pointer);
  let in_pointer_order handle detail =
    (* The native host queues window events and dispatches typed presses
       synchronously. Use the same queue so a press cannot overtake motion. *)
    if native && not recent then
      Ui_services.timers_later ~ms:0 (fun () ->
        if not (Signal.scope_is_disposed scope) then handle detail)
    else handle detail
  in
  let hovered = Signal.state ctx.Lui_ui.ui_scheduler false in
  let on_hover value =
    if native then Some (fun _ -> Signal.set hovered value) else None
  in
  let navigation_opacity element =
    if native then
      Ui_parts.float_prop Lui_protocol.Opacity
        ~value:(reactive (fun h -> if h then 1. else 0.8) (Signal.value hovered))
        element
    else element
  in
  let hover_background = "var(--lx-gray-04, var(--ls-quaternary-background-color))" in
  (* Keep the fade inside the navigation target so only the button owns menu clicks. *)
  let backdrop =
    Ui_components.with_props
      [ Ui_components.Prop.position `absolute
      ; Ui_components.Prop.inset_top 0.
      ; Ui_components.Prop.inset_right 4.
      ; Ui_components.Prop.pointer_enabled false ]
      (row ~style_class:"sidebar-page-actions-mask"
         [ box ~width:16 ~height:32
             ~background:("linear-gradient(90deg, transparent, " ^ hover_background ^ ")") []
         ; box ~width:32 ~height:32 ~background:hover_background [] ])
  in
  let mask =
    if native then
      Ui_parts.float_prop Lui_protocol.Opacity
        ~value:(reactive (fun h -> if h then 1. else 0.) (Signal.value hovered)) backdrop
    else backdrop
  in
  Ui_components.with_props
    [ Ui_components.Prop.position `relative
    ; Ui_components.Prop.font_weight 500
    ; Ui_components.Prop.cursor `pointer
    ; Ui_components.Prop.user_select `none
    ; Ui_components.Prop.hover_background hover_background ]
    (column ~key ~style_class:li_class ~corner_radius:6
      ?on_pointer_enter:(on_hover true) ?on_pointer_leave:(on_hover false)
      ~data_attrs:[("tabindex", "0")]
    ([ navigation_opacity
        (* Window listeners finish reorders, leaving the row's press target
           available for clicks that did not become a drag. *)
        (arm_press ~on_press_detail:(in_pointer_order (fun d ->
             if recent || not (Drag_drop.Pointer.dragged pointer) then
               go_page (d.Lui_protocol.modifiers land 2 <> 0)))
          (box ~style_class:"sidebar-page-navigation"
            ~data_attrs:
              [ ("data-lp-ref", lp_ref)
              ; ("data-lp-recent", if recent then "1" else "0") ]
            ~on_pointer_down:(in_pointer_order drag_down)
            [ row ~cross:`center ~main:`space_between
           ~style_class:"link-item group"
           ~height:32 ~padding_horizontal:8 ~corner_radius:6
           ~data_attrs:
             [ ("data-lp-ref", lp_ref)
             ; ("data-lp-recent", if recent then "1" else "0")
             ; ( "style"
               , "display:flex;align-items:center;justify-content:\
                  space-between;height:32px;padding:0 8px;\
                  border-radius:6px" ) ]
           [ row ~cross:`center ~style_class:"page-icon" ~margin_right:4 ~shrink:0.
               [ Icon_picker.page_icon_el ~size:16. p ]
           ; Ui_components.with_props
               [ Ui_components.Prop.overflow `hidden ]
               (text ~style_class:"page-title" ~value:(Model.navigation_title p)
                  ~foreground:"hsl(var(--foreground))"
                  ~font_size:sidebar_link_font_size ~line_height:"1.25rem"
                  ~white_space:`nowrap ~text_overflow:`ellipsis ~grow:1.
                  ~min_width:0
                  (* the hover-time truncation measurement in
                     Sidebar_state.on_measure_mousemove promotes this
                     into data-tooltip only when the title actually
                     overflows its clipped span *)
                  ~data_attrs:[("data-full-title", Model.navigation_title p)]
                  []) ]
            ; mask ]))
        (* The menu button is outside the navigation target. *)
        ; Ui_components.with_props
            [ Ui_components.Prop.position `absolute
            ; Ui_components.Prop.inset_top 0.
            ; Ui_components.Prop.inset_right 4. ]
          (row ~key:"sidebar-page-actions" ~cross:`center
              ~style_class:"sidebar-page-actions-slot"
              [ Ui_components.with_props
                  (if native then
                     [ Ui_components.Prop.foreground sidebar_foreground
                     ; Ui_components.Prop.hover_foreground
                         "hsl(var(--secondary-foreground))" ]
                   else [])
                  (box ~width:32 ~height:32 [page_action (Signal.value hovered)]) ])
        ] @ (if recent then [] else
          Drag_drop.marker ~source:(Signal.value st.Sidebar_state.favorite_drop) (function
            | Some drop when p.Model.page_uuid = Some drop.Sidebar_state.drop_target ->
                Some drop.Sidebar_state.drop_placement
            | _ -> None)))))

(* Include visible presentation in the key so renames/icon changes remount
   the row, while the stable uuid preserves node identity during reorder. *)
let sidebar_page_key (p : Model.page) =
  ( Option.value p.Model.page_uuid ~default:p.Model.page_title
  , Model.navigation_title p
  , Model.page_node_icon p )

let content_group st ~key ~class_ ~label ~empty_label ~items_sig ~li_class ~ul_class
    ~recent =
  let collapsed = Sidebar_state.group_collapsed_sig st class_ in
  let chevron collapsed =
    Icons.name_ref
      (if Ui_services.env_css_transform_icons () || collapsed then "chevron-right"
       else "chevron-down")
  in
  let contents =
    [ reactive
        (fun pages ->
          if pages = [] then
            Ui_components.with_props
              [ Ui_components.Prop.display `block
              ; Ui_components.Prop.opacity 0.55
              ; Ui_components.Prop.padding_left 8
              ; Ui_components.Prop.padding_top 4
              ; Ui_components.Prop.padding_bottom 8 ]
              (text ~key:(key ^ "-empty") ~value:empty_label
                 ~font_size:"0.75rem" ~line_height:"1rem"
                 ~foreground:sidebar_foreground [])
          else
            list ~key:(key ^ "-ul") ~style_class:ul_class
              ~data_attrs:
                [ ( "style"
                  , "list-style:none;padding:0;margin:0;\
                    font-size:0.875rem" ) ]
              [ keyed ~source:items_sig
                  ~key:sidebar_page_key ~cmp:Stdlib.compare
                  ~mount:(fun page_sig ->
                    let p = Signal.get page_sig in
                    page_item_el st p ~li_class ~recent
                      ~key:
                        (key ^ "-"
                         ^ Option.value p.Model.page_uuid
                             ~default:p.Model.page_title)) ])
        items_sig ]
  in
  let body =
    if Ui_services.env_css_animations () then
      (* Keep the grid track mounted during the fold, but immediately
         exclude collapsed links from focus and pointer navigation. *)
      Ui_parts.class_signal collapsed
        (fun c -> "bd ls-foldable-content" ^ if c then " is-collapsed" else "")
        (box ~key:(key ^ "-bd") ~inert:(reactive Fun.id collapsed)
           [ box ~min_width:0 ~min_height:0 contents ])
    else
      if_ ~test:(reactive not collapsed)
        (box ~key:(key ^ "-bd") ~style_class:"bd" contents)
  in
  let cls_sig =
    Signal.map2
      (fun ps collapsed ->
        "sidebar-content-group " ^ class_
        ^ (if ps = [] then "" else " has-children")
        ^ if collapsed then "" else " is-expand")
      items_sig
      collapsed
  in
  Ui_parts.class_signal cls_sig (fun cls -> cls)
    (box ~key
       [ column ~key:(key ^ "-inner")
           ~style_class:"sidebar-content-group-inner"
           [ Ui_parts.pressable
               ~on_press:(fun _ ->
                 Sidebar_state.toggle_group_collapsed st class_)
               (Ui_components.with_props
                  [ Ui_components.Prop.position `sticky
                  ; Ui_components.Prop.inset_top (-4.)
                  ; Ui_components.Prop.z_index 2
                  ; Ui_components.Prop.background "var(--left-sidebar-bg-color)"
                  ; Ui_components.Prop.padding_left 8
                  ; Ui_components.Prop.padding_right 4
                  ; Ui_components.Prop.user_select `none
                  ; Ui_components.Prop.cursor `pointer ]
                  (row ~key:(key ^ "-hd") ~cross:`center
                        ~main:`space_between ~height:32 ~corner_radius:6
                        ~style_class:"hd"
                     [ box ~key:(key ^ "-a") ~style_class:"a"
                         [ Ui_components.with_props
                             [ Ui_components.Prop.font_size "0.875rem"
                             ; Ui_components.Prop.line_height "1.25rem"
                             ; Ui_components.Prop.font_weight 500 ]
                             (row ~cross:`center ~grow:1. ~opacity:0.75
                                ~style_class:"wrap-th"
                                [ (* web .wrap-th > .lui-text:
                                     sm:text-xs (12px/16px) *)
                                  text ~font_size:"0.75rem"
                                    ~line_height:"1rem"
                                    ~foreground:sidebar_foreground
                                    ~value:label [] ]) ]
                     ; row ~key:(key ^ "-b") ~style_class:"b" ~cross:`center
                         ~width:28 ~height:32 ~main:`center
                         (* Apply the state opacity once for both renderers. *)
                         ~opacity:(reactive (fun pages collapsed ->
                           if not collapsed then 0.4
                           else if pages = [] then 0.7
                           else 0.5) items_sig collapsed)
                         ~transition:"opacity 0.15s"
                         [ Ui_components.with_props
                             [ Ui_components.Prop.opacity 1. ]
                             (icon ~style_class:"ui__icon more" ~point_size:15
                                ~name:(reactive chevron collapsed)
                                ~data_attrs:[ ("style", "margin-left:2.5px;margin-right:10.5px") ]
                                []) ] ]))
           ; body
           ]
       ])

let favorites_group st =
  content_group st ~key:"fav" ~class_:"favorites" ~label:(t "sidebar.left/favorites")
    ~empty_label:(t "sidebar.left/favorites-empty")
    ~items_sig:(Signal.value st.Sidebar_state.favorites)
    ~ul_class:"favorites"
    ~li_class:"favorite-item" ~recent:false

let recents_group st =
  content_group st ~key:"recent" ~class_:"recent"
    ~label:(t "sidebar.left/recent-pages")
    ~empty_label:(t "sidebar.left/recent-pages-empty")
    ~items_sig:(Signal.value st.Sidebar_state.recents)
    ~ul_class:""
    ~li_class:"recent-item" ~recent:true

(* cljs plugins.cljs hook-ui-items :toolbar — the puzzle trigger lives
   in the header .ui-items-container. cljs gates it on (seq toolbar
   items); the e2e lifecycle test also clicks it right after disabling
   the last toolbar plugin, so we additionally keep it while at least
   one plugin is installed (cljs keeps :plugin/installed-plugins entries
   for disabled plugins). Click opens the plugins dropdown. *)
let plugins_toolbar (ms : Model.t Signal.signal) : t =
  let st = Sidebar_state.ensure ms in
  let owner =
    (Signal.signal_owner (Signal.value st.Sidebar_state.open_menu))
  in
  reactive
    (fun _dirty ->
      (* portable chrome: one toolbar button per contribution, press
         fires the owning plugin's registered callback *)
      let portable_toolbar =
        List.filter
          (fun item ->
            Plugin_protocol.chrome_kind_of item.Plugin_host.chrome_descriptor
            = Plugin_protocol.Chrome_toolbar)
          (Plugin_host.portable_chrome_items ())
      in
      match
        ( Plugin_host.toolbar_items () <> []
        , Plugin_host.has_installed_plugins ()
        , portable_toolbar )
      with
      | false, false, [] -> Logseq_el.nothing
      | _ ->
          (* same chrome button component and sizing as every other
             topbar trailing icon — plugin UI must be indistinguishable
             from host UI: 32×32 ghost, 4px padding, radius 6, resting
             opacity .7 through chrome_button, tooltip from the label.
             Contributions may carry a text glyph (Tags' `#`) instead of
             a vector icon, or ask for the mirrored icon variant. *)
          let chrome_identifier ~key ?owner () =
            "plugin-toolbar-"
            ^ (match owner with Some id -> id ^ "-" | None -> "")
            ^ key
          in
          let chrome_icon_button ~key ~icon_name ?(flip = false) ~label ?owner on_press =
            let identifier = chrome_identifier ~key ?owner () in
            Ui_components.chrome_button
              (Ui_components.icon_button ~key ~label
                 ~icon:(if flip then Icons.name_ref_flip_h icon_name else Icons.name_ref icon_name)
                 ~variant:`ghost ~size:`icon ~width:32 ~height:32
                 ~padding:4 ~corner_radius:6
                 ~main:`center ~cross:`center
                 ~accessibility_identifier:identifier
                 ~data_attrs:[ "data-tooltip", label ]
                 ~on_press:(fun _ -> on_press ())
                 [])
          in
          let chrome_text_button ~key ~glyph ~label ?owner on_press =
            let identifier = chrome_identifier ~key ?owner () in
            Ui_components.chrome_button
              (Ui_components.button ~key ~text:glyph ~label
                 ~variant:`ghost ~width:32 ~height:32
                 ~padding:4 ~corner_radius:6
                 ~main:`center ~cross:`center
                 ~style:(Slot_style.typography ~font_size:"20px" ())
                 ~accessibility_identifier:identifier
                 ~data_attrs:[ "data-tooltip", label ]
                 ~on_press:(fun _ -> on_press ())
                 [])
          in
          let portable_button item =
            let key =
              Plugin_protocol.chrome_key item.Plugin_host.chrome_descriptor
            in
            let descriptor = item.Plugin_host.chrome_descriptor in
            let on_press () =
              Plugin_host.invoke_chrome_toolbar_click
                ~id:item.Plugin_host.chrome_plugin_id ~key
            in
            let label = Plugin_protocol.chrome_label_of descriptor in
            match Plugin_protocol.chrome_text_of descriptor with
            | Some glyph ->
                chrome_text_button ~key ~glyph ~label
                  ~owner:item.Plugin_host.chrome_plugin_id on_press
            | None ->
                chrome_icon_button ~key
                  ~icon_name:(match Plugin_protocol.chrome_icon_of descriptor with
                    | Some name -> name
                    | None -> "puzzle")
                  ~flip:(Plugin_protocol.chrome_flip_of descriptor)
                  ~label ~owner:item.Plugin_host.chrome_plugin_id on_press
          in
          row ~key:"ui-items" ~cross:`center
            (List.map portable_button portable_toolbar
             @ [ chrome_icon_button ~key:"plugins-manager" ~icon_name:"puzzle"
                   ~label:(I18n.t "nav/plugins")
                   (fun () ->
                     Runtime.signal_set st.Sidebar_state.open_menu "plugins";
                     Plugin_host.inject_toolbar_ui ()) ]))
    (Plugin_host.dirty_value owner)

(* ---------- root ---------- *)
(* chrome.ml owns the #left-sidebar.cp__sidebar-left-layout shell +
   shade-mask + resizer; these pieces fill its .wrap skeleton *)

let current_graph_context_menu st repo ~x ~y : t =
  let close () = Sidebar_state.close_menu st in
  dropdown_menu_view
    (Ui_components.dropdown_menu ~key:"current-graph-context-menu"
       ~target:(Menu_at (x, y)) ~min_width:240
       ~on_dismiss:(fun _ -> close ())
       [ Menu_item.dropdown_el ~key:"open-graph-folder"
           ~label:(I18n.t "graph/open-folder-action")
           ~icon:(Icons.name_ref "folder-pin")
           ~on_click:(fun () ->
             close ();
             Daemon_client.open_graph_folder repo) ()
       ; dropdown_menu_divider ~key:"graph-context-divider" []
       ; Ui_components.dropdown_menu_item ~key:"delete-local-graph"
           ~variant:`destructive ~text:(I18n.t "graph/delete-local-action")
           ~icon:(Icons.name_ref "trash") ~disabled:(not (Graphs_ops.removable repo))
           ~on_press:(fun () ->
             close ();
             Graphs_ops.ask_delete repo) [] ])

(* cljs repo/graphs-selector: icon + graph display name + selector chevron *)
let graphs_selector st (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  let remote_graphs = Graphs_ops.remote_graphs_signal ctx in
  let graph_icon (m : Model.t) graphs =
    let remote = List.exists (fun (graph : Graphs_ops.remote_graph) ->
      m.repo = Some (Graph.full_graph_name graph.name)) graphs in
    Icons.name_ref (if remote then "cloud" else "topology-star")
  in
  let context_target = Signal.state ctx.ui_scheduler None in
  let open_context_menu (pointer : P.pointer_detail) =
    let m = Runtime.model () in
    match m.Model.repo with
    | Some repo when List.mem repo m.Model.repos ->
        Signal.set context_target (Some (repo, pointer.x, pointer.y));
        Runtime.signal_set st.Sidebar_state.open_menu "repos-context"
    | _ -> ()
  in
  let name_of (m : Model.t) =
    match m.repo with
    | Some repo -> Graphs_ops.short_name repo
    | None -> t "graph.switch/select-prompt"
  in
  (box ~key:"gsel" ~padding_horizontal:12
    [ row ~key:"gsel-box" ~cross:`center ~main:`space_between
        ~style_class:"cp__graphs-selector"
        (* data-tooltip="" suppresses the hover tooltip: the service
           otherwise falls back to this button's required aria-label,
           and master shows no tooltip on the selector *)
        [ Ui_components.with_props
            [ Ui_components.Prop.position `relative
            ; Ui_components.Prop.overflow `hidden
            ; Ui_components.Prop.padding_right 16
            ; Ui_components.Prop.opacity 0.9
            ; Ui_components.Prop.hover_opacity 0.9
            ; Ui_components.Prop.hover_background "var(--lx-gray-04)"
            ; Ui_components.Prop.hover_foreground "hsl(var(--foreground))"
            ; Ui_components.Prop.pressed_opacity 0.7 ]
            (Ui_components.button ~text:"" ~key:"gsel-a" ~accessibility_identifier:"graph-selector"
               ~variant:`ghost ~grow:1. ~height:32
               ~label:(t "graph.switch/select-prompt")
               ~foreground:"hsl(var(--foreground))"
               ~main:`start ~cross:`center
               ~padding_horizontal:4 ~padding_vertical:4 ~corner_radius:6
               ~style_class:"item"
               ~data_attrs:(reactive (fun menu _model ->
                   [ ("data-tooltip", ""); ("aria-haspopup", "menu")
                   ; ("aria-expanded", string_of_bool (menu = "repos")) ])
                   (Signal.value st.Sidebar_state.open_menu) ms)
               ?on_context_menu:
                 (if Ui_services.env_native_drag () then Some open_context_menu else None)
               ~on_press:(fun _ ->
                 (* the trigger is inside the popover layer's owned set,
                    so its presses never hit outside-dismiss — a plain
                    toggle is the whole open/close contract *)
                 Runtime.signal_set st.Sidebar_state.open_menu
                   (if Runtime.signal_get st.open_menu = "repos" then ""
                    else "repos"))
                  [ Ui_components.with_props
                        [ Ui_components.Prop.overflow `hidden ]
                      (row ~key:"gsel-th" ~cross:`center ~main:`center
                          ~width:24 ~min_width:24 ~height:24 ~opacity:0.8
                          ~background:"var(--lx-gray-04)" ~corner_radius:2
                          ~style_class:"thumb" ~margin_left:(-2)
                          [ Ui_components.with_props
                              [ Ui_components.Prop.margin_right 0
                              ; Ui_components.Prop.opacity 0.7 ]
                              (icon ~name:(reactive graph_icon ms remote_graphs)
                                 ~point_size:16 ~style_class:"ui__icon" []) ])
                  ; Ui_components.with_props
                      [ Ui_components.Prop.overflow `hidden
                      ; Ui_components.Prop.padding_left 4
                      ; Ui_components.Prop.padding_right 16
                      ; Ui_components.Prop.min_width 0 ]
                      (text ~key:"gsel-n"
                          ~white_space:`nowrap ~text_overflow:`ellipsis
                          ~font_weight:500 ~font_size:"0.875rem"
                          ~line_height:"1.25rem"
                          ~value:(reactive name_of ms) ~grow:1. [])
                  ; Ui_components.with_props
                          [ Ui_components.Prop.position `absolute
                          ; Ui_components.Prop.inset_right 4.
                          ; Ui_components.Prop.inset_top 8.
                          ; Ui_components.Prop.width 16
                          ; Ui_components.Prop.height 16
                          ; Ui_components.Prop.margin_right 0
                          ; Ui_components.Prop.opacity 0.4 ]
                          (icon_ ~size:18 "selector") ])
        ; if_ ~test:(reactive (fun menu -> menu = "repos") (Signal.value st.Sidebar_state.open_menu))
            (repos_menu st ms)
        ; reactive
            (fun menu target (m : Model.t) ->
              match menu, target with
              | "repos-context", Some (repo, x, y)
                when m.repo = Some repo && List.mem repo m.repos ->
                  current_graph_context_menu st repo ~x ~y
              | _ -> Logseq_el.nothing)
            (Signal.value st.Sidebar_state.open_menu) (Signal.value context_target) ms
        ] ]))
;;

let contents (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun _ ->
  let st = Sidebar_state.ensure ms in
  (Ui_components.with_props
    [ Ui_components.Prop.position `relative
    ; Ui_components.Prop.padding_top 4
    ; Ui_components.Prop.padding_left 12
    ; Ui_components.Prop.padding_right 12 ]
    (scroll ~key:"ls-contents" ~grow:1. ~min_height:0 ~orientation:`vertical
       ~accessibility_identifier:"left-sidebar-scroll"
       ~style_class:"sidebar-contents-container"
       [ column ~key:"ls-groups" ~gap:4 ~min_width:0
           [ favorites_group st; recents_group st ] ])))

let menus (ms : Model.t Signal.signal) : t =
  let st = Sidebar_state.ensure ms in
  menu_host st
