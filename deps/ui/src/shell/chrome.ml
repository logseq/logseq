(* App chrome — mirrors components/container.cljs shell:

   <main#app-container-wrapper.theme-container-inner>
     <button#skip-to-main>
     <div#app-container>
       <div#left-container>
         <header#head .cp__header> ... nav buttons ... </header>
         <div#main-container .cp__sidebar-main-layout>
           <div#main-content-container .scrollbar-spacing>
             <div .cp__sidebar-main-content> [page] </div>
           </div>
         </div>
       </div>
     </div>
   </main>
*)

open Lui_elements

module P = Lui_protocol


let skip_to_main : t =
 Lui_elements.scoped (fun _ ->
  (Ui_components.button ~variant:`primary ~key:"skip" ~accessibility_identifier:"skip-to-main"
    ~transition:"top 0.3s"
    ~text:(I18n.t "nav/skip-to-main-content") []
  ))

(* cljs shui/button :ghost :size :sm — semantic classes only; the button
   kind's ~variant:`ghost ~size:`icon carries the layout bundle that the
   tailwind classes used to paint *)

let ghost_btn_cls ?(mid = "") ?(tail = "") () =
  "ui__button as-ghost " ^ mid ^ tail

(* cljs icon-btn: data-tooltip/data-tooltip-keys feed the tooltip
   reader (popups/tooltip.ml el_closest [data-tooltip],[aria-label]);
   ~label lands as aria-label *and* the tooltip text *)
let icon_btn ~tip ?shortcut_id ?tip_side ?disabled_signal ~key ~id ~cls ~icon ~on_click () =
  (* chrome 32px icon button: 8px pad, 20px glyph, radius, opacity
     states — what the deleted .cp__header/.left-sidebar-top icon-btn
     rules styled *)
  Ui_components.chrome_button
    (Ui_components.icon_button ~key ~variant:`ghost ~size:`icon ~width:32 ~height:32
       ~padding:4 ~corner_radius:6
       ?accessibility_identifier:(if id = "" then None else Some id)
       ~label:tip ~style_class:cls ~icon:(Icons.name_ref icon)
    ~data_attrs:(
      ["data-tooltip", tip]
      @ (match shortcut_id with Some id -> Keymap_data.tooltip_attrs id | None -> [])
      @ (match tip_side with Some side -> ["data-tooltip-side", side] | None -> []))
       ?disabled_signal
       ~on_press:(fun _ -> on_click None) [])

(* cljs header.cljs with-shortcut :go/search — title + ⌘K keycap *)
(* The shared leading toolbar mounts this control in its active owner. *)
let header_height = 48

let search_button ?(key = "search-btn") () =
  icon_btn ~key ~id:"search-button" ~cls:(ghost_btn_cls ()) ~shortcut_id:"go/search"
    ~icon:"search" ~tip:(I18n.t "nav/search") ~tip_side:"right"
    ~on_click:(fun _ -> Cmdk_state.open_latest ()) ()

(* cljs ui/tooltip (t :header/more) — .toolbar-dots-btn stays the
   imperative query_selector anchor for the dropdown position *)
let dots_button : t =
 Lui_elements.scoped (fun _ ->
  Ui_components.chrome_button
  (Ui_components.icon_button ~key:"dots-btn" ~variant:`ghost ~size:`icon
    ~accessibility_identifier:"toolbar-dots-btn"
    ~style_class:(ghost_btn_cls ~tail:"toolbar-dots-btn" ())
    ~label:(I18n.t "header/more") ~icon:(`app "dots")
    ~on_press:(fun _ ->
      (* cljs header.cljs popup-show! {align "end" align-offset -32}:
         menu's right edge = trigger right + 32 (before viewport
         clamp), flush under the trigger. Press again closes — the
         trigger is the popover's layer-owned element so its presses
         never count as outside-dismiss. *)
      if (Runtime.model ()).Model.page_menu = None then
        (* The app menu anchors by the toolbar target identifier, so the
           DOM rectangle is web-only legacy state. Native has no DOM query
           layer; using zero coordinates keeps one portable code path. *)
        Runtime.send (Action.Page_menu_set (Some (0., 0., 0., true, None)))
      else Runtime.send (Action.Page_menu_set None))
    []
  ))

(* components/rtc/indicator.cljs — cloud status button + hidden rtc-tx
   element the e2e reads EDN from. Visible once the worker broadcasts
   rtc-sync-state (i.e. sync is running on the current graph). *)

let rtc_tx_text (r : Model.rtc) =
  let tx = function Some n -> string_of_int n | None -> "nil" in
  Printf.sprintf "{:local-tx %s, :remote-tx %s}"
    (tx r.rtc_local_tx) (tx r.rtc_remote_tx)

let rtc_indicator (ms : Model.t Signal.signal) : t =
  Lui_elements.scoped (fun ctx ->
    let rtc = Logseq_el.own ctx (Signal.map (fun (m : Model.t) -> m.rtc) ms) in
    let auth = Rtc_flows.auth_signal ctx in
    let resolved_repo = Rtc_flows.resolved_rtc_repo_signal ctx in
    let graph = Logseq_el.own ctx (Signal.map (fun (m : Model.t) -> m.repo, Option.is_some m.rtc) ms) in
    reactive (fun (repo, has_rtc) _ resolved ->
      Rtc_flows.refresh_db_rtc_uuid repo;
      match repo with
      | Some repo when Rtc_flows.logged_in ()
          && (Ui_services.env_rtc_test_mode ()
              || (Rtc_flows.rtc_group () && (resolved = Some repo || has_rtc))) ->
          box ~key:"rtc"
            [ box ~key:"rtc-tx" ~display:`none ~accessibility_identifier:"rtc-tx"
                ~data_attrs:["data-testid", "rtc-tx"]
                [text ~value:(reactive (Option.fold ~none:"" ~some:rtc_tx_text) rtc) []]
            ; Rtc_indicator.button repo rtc ]
      | _ -> Logseq_el.nothing)
      graph auth resolved_repo)

(* cljs indicator.cljs downloading-detail / uploading-detail — ghost
   buttons visible while the latest rtc.log download|upload entry's
   sub-type isn't *-completed; gated on logged-in only (header.cljs) *)
let transfer_detail_widget ~downloading (ms : Model.t Signal.signal) : t
    =
 Lui_elements.scoped (fun ctx ->
  (reactive
    (fun (active : bool) ->
      if not (Rtc_flows.logged_in () && active) then
        (* the download and upload widgets sit as siblings in the header —
           their keys must differ or a document-refresh reconcile hits
           duplicate reload keys and crashes the shell *)
        box ~key:(if downloading then "td-off-dl" else "td-off-ul") ~display:`none []
      else
        Ui_components.button ~key:(if downloading then "td-dl" else "td-ul") ~variant:`ghost
          ~style_class:"ui__button as-ghost"
          ~data_attrs:[ ("style", "opacity:0.5") ]
          ~text:
            (I18n.t
               (if downloading then "sync/downloading"
                else "sync/uploading"))
          [])
    (Logseq_el.own ctx
       (Signal.map
          (fun (m : Model.t) ->
            if downloading then m.rtc_downloading else m.rtc_uploading)
          ms))))

(* cljs header.cljs local-graph-sync-button — cloud ghost button that
   uploads the open local graph to the sync server. Visible when the
   current repo is a local (non-remote, non-rtc) graph and the user is
   logged in + rtc-group. The rtc-graph-uuid lookup is async, same as
   cljs use-db-rtc-uuid (the button can flash on a remote graph until
   the uuid resolves — cljs has the same window) *)
(* legacy native/chrome.ml local_graph_upload_action — the native button
   stays hidden until the rtc-graph-uuid lookup AND the first cloud list
   resolve, and only appears when no same-named cloud graph exists *)
let local_graph_upload_action ctx repo cloud_graphs : t =
  let open Promise_ext in
  let session = Rtc_flows.graph_session () in
  let still_current () =
    Ui_effect.alive ctx.Lui_ui.ui_scope
    && Option.equal ( == ) session (Rtc_flows.graph_session ())
  in
  let lookup =
    let* uuid = Runtime.invoke1 "thread-api/get-rtc-graph-uuid" (Wire.String repo) in
    match uuid with
    | Wire.Nil when still_current () ->
        let* remote = Runtime.invoke2 "thread-api/get-key-value"
          (Wire.String repo) (Wire.kw "logseq.kv/graph-remote?") in
        if (remote = Wire.Nil || remote = Wire.Bool false) && still_current () then
          (Graphs_ops.ensure_remote_graphs ();
           Js.Promise.resolve true)
        else Js.Promise.resolve false
    | _ -> Js.Promise.resolve false
  in
  let uploadable =
    Ui_effect.load ~sched:ctx.Lui_ui.ui_scheduler ~scope:ctx.Lui_ui.ui_scope
      (Subs_state.task_of_promise lookup)
  in
  let name = Graphs_ops.short_name repo in
  if_ ~test:(reactive (fun local graphs ->
    match local, graphs with
    | Ui_effect.Ready true, Some graphs ->
        not (List.exists (fun (graph : Graphs_ops.remote_graph) -> graph.name = name) graphs)
    | _ -> false) uploadable cloud_graphs)
    (Ui_components.icon_button ~key:"lgs" ~variant:`ghost ~size:`icon
       ~style_class:(ghost_btn_cls ())
       ~label:(I18n.t "graph/use-sync-beta") ~icon:(`app "cloud")
       ~on_press:(fun _ -> Graphs_ops.ask_upload repo)
       [])

let local_graph_sync_button (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  let auth = Rtc_flows.auth_signal ctx in
  if Lui_ui.host ctx = Lui_protocol.GenericHost then begin
    let cloud_graphs = Graphs_ops.cached_remote_graphs_signal ctx in
    let local_repo = Logseq_el.own ctx (Signal.map (fun (m : Model.t) ->
      match m.repo with
      | Some repo when m.phase = Model.Ready && m.rtc = None && List.mem repo m.repos ->
          Some repo
      | _ -> None) ms)
    in
    let transfer = Graphs_ops.transfer_signal ~scheduler:ctx.ui_scheduler in
    let hidden = box ~key:"lgs-off" ~display:`none [] in
    reactive (fun repo _ ->
      match repo with
      | Some repo when Rtc_flows.logged_in () && Rtc_flows.rtc_group () ->
          let uploading = function Some (Graphs_ops.Uploading current) -> current = repo
            | _ -> false in
          reactive ~equal:(fun a b -> uploading a = uploading b)
            (fun transfer ->
              if uploading transfer then hidden
              else local_graph_upload_action ctx repo cloud_graphs)
            transfer
      | _ -> hidden) local_repo auth
  end else
  (reactive
    (fun (((repo : string option), (repos : string list), (_rtc : Model.rtc option)),
          (_auth : int)) ->
      (* m.rtc joins the input so the db-sync-start broadcast after an
         upload re-renders — refresh_db_rtc_uuid then resolves the new
         uuid and hides the button. auth bumps on login/logout so the
         button appears without a model change. *)
      Rtc_flows.refresh_db_rtc_uuid repo;
      let uploadable =
        match repo with
        | Some r ->
            Rtc_flows.logged_in () && Rtc_flows.rtc_group ()
            && List.mem r repos
            && !Rtc_flows.db_rtc_uuid = None
        | None -> false
      in
      if uploadable then
        (* the title attr has no typed-prop equivalent — ~label covers
           the a11y name and feeds the tooltip layer *)
        Ui_components.icon_button ~key:"lgs" ~variant:`ghost ~size:`icon
          ~style_class:(ghost_btn_cls ())
          ~label:(I18n.t "graph/use-sync-beta") ~icon:(`app "cloud")
          ~on_press:(fun _ ->
            match (Runtime.model ()).Model.repo with
            | Some r -> Graphs_ops.ask_upload r
            | None -> ())
          []
      else box ~key:"lgs-off" ~display:`none [])
    (Logseq_el.own ctx
       (Signal.map2
          (fun (m : Model.t) a -> ((m.repo, m.repos, m.rtc), a))
          ms auth))))

(* cljs components/svg.cljs loader-fn — the ui/loading spinner
   (.lui-spinner default is size-5 = the old w-5 h-5 animate-spin svg) *)
let loader_svg : t = spinner ~key:"ldr" []

(* cljs header.cljs search-index-progress — renders while the worker
   reports its FTS index build for the current repo *)
let index_progress (ms : Model.t Signal.signal) : t =
  reactive
    ~equal:(fun (a : Model.t) (b : Model.t) ->
      a.index_build = b.index_build)
    (fun (m : Model.t) ->
      let ib = m.Model.index_build in
      if
        (ib.ib_visible || ib.ib_running) && m.repo = Some ib.ib_repo
      then
        (* the progress kind emits the fill via --lui-progress-position;
           the __bar class keeps the chip's track sizing on web *)
        row ~key:"sip" ~cross:`center ~gap:8 ~corner_radius:4
          ~padding_horizontal:8 ~padding_vertical:4
          ~background:"var(--ls-tertiary-background-color)"
          ~style_class:"search-index-progress"
          ~data_attrs:
            [ ("style", "opacity:0.9;-webkit-app-region:no-drag") ]
          [ box ~key:"sip-l" 
              [ box ~key:"sip-i" ~style_class:"icon" [ loader_svg ] ]
          ; text ~key:"sip-t" ~white_space:`nowrap
              ~font_size:"0.75rem"
              ~style_class:"search-index-progress__text"
              ~value:
                (I18n.tf "search/index-progress"
                   [ string_of_int ib.ib_progress ])
              []
          ; progress ~key:"sip-b" ~width:64 ~height:4 ~corner_radius:4
              ~background:"var(--ls-quaternary-background-color)"
              ~style_class:"search-index-progress__bar"
              ~value:(Float.of_int ib.ib_progress /. 100.0)
              []
          ]
      else spacer ~key:"sip-none" [])
    ms

(* cljs header.cljs with-shortcut :ui/toggle-left-sidebar *)
(* shifts chrome elements right of the macOS traffic lights on native;
   identity elsewhere (installed by native chrome_hooks) *)
let native_inset_clearance : (t -> t) ref = ref (fun x -> x)

(* Native supplies the dock-aware gap between the fixed search control and
   the workspace strip; web keeps the constant gap below. *)
let native_tab_strip_spacer : (Model.t Signal.signal -> t) ref =
  ref (fun _ -> spacer ~key:"ws-dock-spacer-off" ~width:0 ~height:0 [])

let tab_strip_spacing ms =
  Lui_elements.scoped (fun context ->
    if Lui_ui.host context = Lui_protocol.GenericHost then !native_tab_strip_spacer ms
    else spacer ~key:"ws-leading-gap" ~width:8 ~height:1 [])

let left_menu_button ?(key = "left-menu-btn") () =
  icon_btn ~key ~id:"left-menu" ~shortcut_id:"ui/toggle-left-sidebar"
    ~cls:(ghost_btn_cls ())
    ~icon:"layout-sidebar" ~tip:(I18n.t "header/toggle-left-sidebar")
    ~on_click:(fun _ -> Runtime.send Action.Toggle_left_sidebar) ()

(* cljs header.cljs: home button hidden on the :home route and on a
   custom home page *)
let home_button ms =
  let sidebar = Sidebar_state.ensure ms in
  reactive
    ~equal:(fun ((a : Model.t), ha) ((b : Model.t), hb) ->
      a.route = b.route
      && Sidebar_state.home_route_active a ha = Sidebar_state.home_route_active b hb)
    (fun (m : Model.t) home ->
      if m.route = Model.Home || Sidebar_state.home_route_active m home then
        spacer ~key:"home-none" []
      else
          icon_btn ~key:"home-btn" ~id:"" ~cls:(ghost_btn_cls ())
            ~icon:"home" ~tip:(I18n.t "nav/home")
            ~on_click:(fun _ ->
              Ui_services.nav_set_hash "#/";
              Ui_services.dom_dispatch_json "ls:navigate" Json.Null)
            ())
    ms (Signal.value sidebar.Sidebar_state.home_page)

(* base native chrome: the desktop host always mounts back/forward
   history controls; the browser supplies its own on web *)
let back_and_forward ms =
  Lui_elements.scoped (fun context ->
    if Lui_ui.host context = Lui_protocol.GenericHost then
      let st = Layout_state.ensure ms in
      let layout = Signal.value st.layout in
      row ~key:"nav-hist" ~cross:`center ~transition:"layout 300ms ease-in-out"
        [ icon_btn ~key:"nav-back" ~id:"nav-back" ~cls:"navigation nav-left"
            ~shortcut_id:"go/backward" ~icon:"arrow-left"
            ~tip:(I18n.t "header/go-back")
            ~disabled_signal:(reactive (fun l -> not (Layout_state.can_back l)) layout)
            ~on_click:(fun _ -> Layout_state.nav_back st) ()
        ; icon_btn ~key:"nav-fwd" ~id:"nav-fwd" ~cls:"navigation nav-right"
            ~shortcut_id:"go/forward" ~icon:"arrow-right"
            ~tip:(I18n.t "header/go-forward")
            ~disabled_signal:(reactive (fun l -> not (Layout_state.can_fwd l)) layout)
            ~on_click:(fun _ -> Layout_state.nav_fwd st) () ]
    else spacer ~key:"nav-hist-none" [])

(* cljs open-right-sidebar! seeds a "contents" item when the sidebar
   is empty (state/sidebar-add-content-when-open!) *)
let right_toggle_button ms =
  Ui_components.header_right_sidebar_toggle
  (icon_btn ~key:"rs-toggle" ~id:"rs-toggle" ~shortcut_id:"ui/toggle-right-sidebar"
    ~cls:(ghost_btn_cls ~tail:"toggle-right-sidebar" ())
    ~icon:"layout-sidebar-right"
    ~tip:(I18n.t "command.ui/toggle-right-sidebar") ~tip_side:"left"
    ~on_click:(fun _ ->
      Runtime.send Action.Toggle_right_sidebar;
      Sidebar_state.ensure_contents (Sidebar_state.ensure ms))
    ())

let recent_controls_visible (model : Model.t) =
  Rtc_flows.logged_in () && Rtc_flows.rtc_group ()
  && (match List.find_opt (fun (graph : Graphs_ops.remote_graph) ->
       model.repo = Some (Graph.full_graph_name graph.name)) (Graphs_ops.remote_graphs ()) with
    | None -> false
    | Some {uuid = remote_uuid; _} ->
        !Rtc_flows.db_rtc_uuid <> None
        || (match model.rtc with
            | Some rtc -> rtc.rtc_graph_uuid = Some remote_uuid
                && remote_uuid <> ""
            | None -> false))

let recent_slider (ms : Model.t Signal.signal) : t = Lui_elements.custom (fun ctx parent ->
  Settings_state.ensure ctx;
  let preferences = Signal.value (Settings_state.state ()) in
  let refresh () = Settings_state.refresh_recent (Lazy_children.all_mounted_uuids ctx) in
  Lui_elements.mount ctx ?parent (if_ ~test:(reactive (fun state model ->
      Rtc_flows.refresh_db_rtc_uuid model.Model.repo;
      state.Settings_state.highlight_recent && recent_controls_visible model) preferences ms)
    (Lui_elements.scoped (fun context ->
     Signal.on_dispose context.Lui_ui.ui_scope Settings_state.clear_recent;
     (keyed ~source:(reactive (fun model -> [model.Model.route]) ms)
      ~key:Fun.id ~cmp:Stdlib.compare ~mount:(fun _ ->
    row ~key:"recent-slider" ~gap:4 ~cross:`center ~width:280
      ~on_appear:(fun _ ->
        let route = (Runtime.model ()).Model.route in
        ignore (Ui_effect.timeout ~scope:context.ui_scope 0 (fun () ->
          if (Runtime.model ()).Model.route = route then refresh ())))
      [ Ui_parts.string_prop Lui_protocol.AccessibilityLabel
          ~value:(reactive (fun state ->
              if state.Settings_state.recent_days = 0 then I18n.t "header/highlight-recent-blocks"
              else I18n.tf "header/highlight-recent-blocks-days-ago" [string_of_int state.recent_days]) preferences)
        (slider ~key:"recent-days" ~grow:1. ~label:(I18n.t "header/highlight-recent-blocks")
          ~data_attrs:(reactive (fun state -> ["data-tooltip",
            if state.Settings_state.recent_days = 0 then I18n.t "header/highlight-recent-blocks"
            else I18n.tf "header/highlight-recent-blocks-days-ago" [string_of_int state.recent_days]]) preferences)
          ~value:(reactive (fun state -> float_of_int state.Settings_state.recent_days /. 100.) preferences)
          ~on_change:(fun value ->
            Settings_state.set_recent_days (int_of_float (Float.round (value *. 100.)));
            refresh ()) [])
      ; Ui_components.icon_button ~key:"recent-close" ~variant:`ghost ~size:`icon
          ~icon:(`app "x") ~label:(I18n.t "header/quit-highlight-recent-blocks")
          ~on_press:(fun _ -> Settings_state.toggle_recent ()) [] ]))))))

let document_mode_button : t = Lui_elements.scoped (fun ctx ->
  Settings_state.ensure ctx;
  let preferences = Signal.value (Settings_state.state ()) in
  (if_ ~test:(reactive (fun _ -> Settings_state.document_mode ()) preferences)
    (Ui_components.button ~key:"document-mode" ~variant:`secondary ~size:`sm ~text:"D"
      ~label:(I18n.t "editor.document-mode/title")
      ~data_attrs:["data-tooltip", String.concat "\n"
        [I18n.t "editor.document-mode/title";
         I18n.tf "editor.document-mode/new-block-hint" [Keymap_data.tooltip_keys "editor/new-line"];
         I18n.tf "editor.document-mode/toggle-desc" [Keymap_data.tooltip_keys "ui/toggle-document-mode"]]]
      ~on_press:(fun _ -> Settings_state.toggle_document_mode ()) [])))

let header_breadcrumb_items (m : Model.t) =
  (* Only UUID-routed namespace pages have a breadcrumb in the header. *)
  match m.route, m.route_page with
  | Model.Page name, Some page
    when Wire.is_uuid_string name && page.page_parents <> []
         && not (Page.is_block_route page) ->
      let href uuid = "#/block/" ^ Option.value uuid ~default:"" in
      List.mapi (fun i (block : Model.block) ->
        (string_of_int i, block.block_title, href block.block_uuid))
        page.page_parents
      @ [ "leaf", page.page_title, href page.page_uuid ]
  | _ -> []

let header (ms : Model.t Signal.signal) =
  if Ui_services.env_publishing () then
    row ~accessibility_identifier:"head" ~style_class:"cp__header"
      ~gap:12 ~cross:`center
      [ link ~url:"#/" ~target:`self_ ~text:(I18n.t "nav/home") []
      ; link ~url:"#/all-pages" ~target:`self_ ~text:(I18n.t "nav.all-pages/label") []
      ; search_button () ]
  else
  (* resolved: cljs's inline fontSize:50 on .cp__header is dropped —
     no typed-prop equivalent and the icon kind sizes itself *)
  row ~key:"head" ~accessibility_identifier:"head"
    ~style_class:"cp__header"
    ~main:`space_between ~cross:`center
    ~height:header_height ~min_height:header_height
    ~data_attrs:[ ("style", "line-height:1;white-space:nowrap") ]
    [ (* the menu control lives in the fixed leading_overlay so it
         never moves while the sidebar animates; this spacer reserves
         its box. search sits inline ahead of the tabs — the tiling
         header keeps it adjacent to the strip it opens tabs from *)
      !native_inset_clearance
        (row ~key:"head-leading" ~height:header_height ~min_height:header_height ~cross:`center
           ~padding_horizontal:8
           [ spacer ~key:"head-leading-sp" ~width:32 ~height:header_height ~min_height:header_height [] ])
    ; Ui_components.with_props [ Ui_components.Prop.padding_right 6 ]
      (row ~key:"head-r" ~grow:1. ~min_width:0 ~main:`space_between ~cross:`center
        ~gap:8 ~style_class:"r"
        [ Ui_components.with_props [ Ui_components.Prop.overflow `hidden ]
          (row ~key:"head-mid" ~grow:1. ~min_width:0 ~cross:`center ~gap:0
            [ search_button ()
            ; tab_strip_spacing ms
            ; Layout_view.main_tab_strip ms
            ; reactive
                ~equal:(fun a b ->
                  (a.Model.route = b.Model.route && a.route_page == b.route_page)
                  || header_breadcrumb_items a = header_breadcrumb_items b)
                (fun m ->
                  row ~key:"head-bc" ~min_width:0 ~margin_left:8 ~cross:`center
                    (Page.breadcrumb_row ~padding_vertical:0 (header_breadcrumb_items m)))
                ms ])
        ; (* plugin toolbar icons and window actions keep a clear gap
             from the tab strip — the visual grouping boundary *)
          Ui_components.with_props [ Ui_components.Prop.padding_left 16 ]
          (row ~key:"head-acts" ~cross:`center
            [ recent_slider ms; document_mode_button
            ; (* cljs header.cljs: inside the same rtc-indicator-visible?
                 gate — collaborators then the cloud indicator *)
              Collaborators.widget ms
            ; rtc_indicator ms
            ; transfer_detail_widget ~downloading:true ms
            ; transfer_detail_widget ~downloading:false ms
            ; local_graph_sync_button ms
            ; index_progress ms
            ; home_button ms
            ; back_and_forward ms
            ; (* cljs header.cljs hook-ui-items :toolbar renders
                 .ui-items-container only when a plugin actually
                 contributes a toolbar item *)
              Left_sidebar_view.plugins_toolbar ms
            ; dots_button; right_toggle_button ms ])
        ])
    ]

(* cljs right_sidebar.cljs: #right-sidebar.cp__right-sidebar.h-screen
   carries .open/.closed; only renders contents while open. The pane
   stays mounted — the docked split's track owns its width (0 while
   closed), which is what lets the close animation play. *)
let right_sidebar (ms : Model.t Signal.signal) =
  Ui_parts.class_signal ms
    (fun (m : Model.t) ->
      "cp__right-sidebar "
      ^ if m.right_sidebar_open then "open" else "closed")
    (Ui_components.with_props
       [ Ui_components.Prop.z_index 9 (* --ls-z-index-level-1 *)
       ; Ui_components.Prop.height_viewport 1.
       ; Ui_components.Prop.position `relative
       ; Ui_components.Prop.user_select `none
       ; Ui_components.Prop.overflow `hidden ]
       (Ui_parts.int_prop Lui_protocol.MinWidth
          ~value:(reactive (fun (m : Model.t) vw ->
            if m.right_sidebar_open && vw >= 640. then 320 else 0)
            ms (Signal.value (Sidebar_state.ensure ms).Sidebar_state.viewport_w))
        (Ui_parts.int_prop Lui_protocol.MaxWidth
          ~value:(reactive (fun viewport -> int_of_float (viewport *. Sidebar_state.right_fraction_max))
            (Signal.value (Sidebar_state.ensure ms).Sidebar_state.viewport_w))
        (box ~key:"right-sidebar" ~accessibility_identifier:"right-sidebar"
          ~inert:(reactive (fun (m : Model.t) -> not m.right_sidebar_open) ms)
          ~style_class:"cp__right-sidebar closed"
          ~data_attrs:[ ("style", "container-type:inline-size") ]
          [ Layout_view.render_strip (Layout_state.ensure ms) ]))))

(* left_sidebar.cljs:570 — div#left-sidebar.cp__sidebar-left-layout
   holds .left-sidebar-inner (contents) + .shade-mask. The element is
   the docked split's first pane >=640px and a fixed overlay below;
   the split kind's divider replaced the hand-rolled resizer. The
   sidebar's own top row hosts the toggle + search buttons while
   docked-open (the header only mounts its copies when closed). *)
let left_sidebar ?(overlay = false) (ms : Model.t Signal.signal) (st : Sidebar_state.t) =
  let inner_col key_prefix =
    Ui_components.with_props
      [Ui_components.Prop.position `relative;Ui_components.Prop.overflow `auto;
       Ui_components.Prop.z_index 3]
      (column ~key:(key_prefix ^ "-inner") ~grow:1. ~min_height:0
         ~min_width:(reactive Sidebar_state.left_inner_width
           (Signal.value st.Sidebar_state.left_width) (Signal.value st.Sidebar_state.viewport_w))
         ~max_width:(reactive Sidebar_state.left_inner_width
           (Signal.value st.Sidebar_state.left_width) (Signal.value st.Sidebar_state.viewport_w))
         ~background:"var(--left-sidebar-bg-color)"
         ~style_class:"left-sidebar-inner as-container"
         [ (* no ls-top reservation: the full-width header above the
              dock already owns the menu controls — a second 48pt row
              here would double the titlebar clearance *)
           Ui_components.with_props [Ui_components.Prop.position `relative]
             (column ~key:(key_prefix ^ "-wrap") ~grow:1. ~min_height:0 ~margin_top:4
               ~style_class:"wrap"
               [ column ~key:(key_prefix ^ "-head") ~gap:4 ~margin_bottom:4
                   ~style_class:"sidebar-header-container"
                   [ Left_sidebar_view.graphs_selector st ms
                   ; Left_sidebar_view.nav_group ms st ]
               ; Left_sidebar_view.contents ms ]) ])
  in
  let dock_row key_prefix with_shade =
    row ~key:"ls-dock" ~container_relative_frame:`both ~grow:1. ~min_height:0 ~cross:`stretch
      ([ inner_col key_prefix
       ; box ~key:"ls-border" ~width:1
           ~background:"var(--lx-gray-03, var(--ls-tertiary-background-color))" [] ]
       @ if with_shade then
           [ Ui_parts.pressable
               ~on_press:(fun _ -> Runtime.send Action.Toggle_left_sidebar)
               (box ~key:"shade" ~grow:1.
                  ~background:"var(--ls-mask-color, rgba(0, 0, 0, 0.32))"
                  ~style_class:"shade-mask" []) ]
         else [])
  in
  Ui_parts.class_signal ms
    (fun (m : Model.t) ->
      "cp__sidebar-left-layout"
      ^ if m.left_sidebar_open then " is-open" else "")
    (Ui_parts.int_prop Lui_protocol.MinWidth
       ~value:(reactive (fun (m : Model.t) viewport ->
         if overlay then int_of_float viewport
         else if Sidebar_state.left_docked m.left_sidebar_open viewport then Sidebar_state.left_width_min else 0)
         ms (Signal.value st.Sidebar_state.viewport_w))
     (Ui_parts.int_prop Lui_protocol.MaxWidth
       ~value:(reactive (fun viewport ->
         if overlay || viewport<640. then int_of_float viewport else Sidebar_state.left_width_max)
         (Signal.value st.Sidebar_state.viewport_w))
     (Ui_components.with_props [ Ui_components.Prop.height_viewport 1. ]
     (box ~key:"left-sidebar" ~accessibility_identifier:"left-sidebar"
       ~inert:(reactive (fun (m : Model.t) -> not m.left_sidebar_open) ms)
       ~min_height:0 ~style_class:"cp__sidebar-left-layout"
       [ (* the overlay form stacks the dock row at full height so the
            shade cross-stretches beside the 74-percent panel; the stack
            is what gives the row its height — a bare row inside the box
            collapses to its content and the shade paints nothing *)
         (if overlay then
            stack ~key:"ls-stack" ~grow:1. ~min_height:0
              [ dock_row "ls" true ]
          else dock_row "ls" false) ]))))

(* The left dock retains pixels while the right dock or window resizes.
   Below 640px it becomes an overlay and releases its split track. *)
let left_split (ms : Model.t Signal.signal) (st : Sidebar_state.t)
    (content : t) : t =
  Ui_parts.class_signal
    (Signal.map2
       (fun (m : Model.t) vw -> (m, vw))
       ms (Signal.value st.Sidebar_state.viewport_w))
    (fun (m, vw) ->
      if Sidebar_state.left_docked m.Model.left_sidebar_open vw then
        "cp__left-split"
      else "cp__left-split is-collapsed")
    (split ~key:"left-split" ~grow:1. ~min_height:0
       ~gap:0 ~resize_handle_width:3 ~resize_handle_offset:0.5
       ~sizing:
         (reactive
            (fun (m : Model.t) width vw ->
              First_width (if Sidebar_state.left_docked m.Model.left_sidebar_open vw then width else 0.))
            ms (Signal.value st.Sidebar_state.left_width)
            (Signal.value st.Sidebar_state.viewport_w))
       ~motion:{duration_ms=150; easing=`standard; origin=None}
       ~on_resize:(Sidebar_state.on_left_split_resize st)
       (if Ui_services.env_publishing () then Logseq_el.nothing
        else
          reactive
            (fun (_m : Model.t) vw ->
              (* below 640px the dock releases its split track and the
                 sidebar lives in the shell overlay stack instead — one
                 mount at a time, so editor scopes and the accessibility
                 identifier never duplicate *)
              (* the docked split track owns the sidebar at >=640px even
                 while closed (width 0 keeps the close animation alive);
                 below it the sidebar lives in the shell overlay stack *)
              if vw >= 640. then left_sidebar ms st
              else Logseq_el.nothing)
            ms (Signal.value st.Sidebar_state.viewport_w))
       content)

(* docked right split: the right dock is the SECOND pane, so the split
   value is 1 - <persisted fraction>; a closed dock pins the value at
   1.0 and the animation swings it open/closed. *)
let right_split (ms : Model.t Signal.signal) (st : Sidebar_state.t)
    (first : t) (second : t) : t =
  Ui_parts.class_signal ms
    (fun (m : Model.t) ->
      "cp__right-split"
      ^ if m.right_sidebar_open then "" else " is-collapsed")
    (split ~key:"right-split" ~grow:1. ~min_height:0
       ~gap:0 ~resize_handle_width:3 ~resize_handle_offset:2.5
       ~sizing:
         (reactive
            (fun (m : Model.t) fraction vw ->
              (* below 640px the right dock has no overlay form — the track
                 collapses entirely instead of squeezing the detail frame *)
              Fraction (if m.Model.right_sidebar_open && vw >= 640. then 1. -. fraction else 1.))
            ms (Signal.value st.Sidebar_state.right_fraction)
            (Signal.value st.Sidebar_state.viewport_w))
       ~motion:{duration_ms=150; easing=`standard; origin=None}
       ~on_resize:(Sidebar_state.on_right_split_resize st)
       first second)

let main_content (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  let outline = Outline_viewport_state.ensure ctx ms in
  let all_pages =
    Signal.map (fun (m : Model.t) -> m.route = Model.All_pages) ms
    |> Signal.own_signal ctx.Lui_ui.ui_scope
  in
  (Ui_parts.class_signal ms
    (fun (m : Model.t) ->
      if m.left_sidebar_open then " is-left-sidebar-open" else "")
    (row ~key:"main-container" ~accessibility_identifier:"main-container"
       ~grow:1. ~min_width:0
       [ scroll ~key:"main-content"
              ?virtual_owner:(Outline_viewport_state.owner outline)
              ~accessibility_identifier:"main-content-container"
              ~orientation:`vertical ~grow:1. ~min_width:0
              (* production 32-point vertical spacing as a typed prop —
                 the web stylesheet rule is a no-op on native *)
              ~padding_vertical:32
              ~style_class:"scrollbar-spacing"
              ~data_attrs:
                [ ("style", "position:relative")
                ; (* cljs margin-less was the :graph route only, which
                     this app does not have *)
                  ("data-is-margin-less-pages", "false") ]
              ~data_attrs_signal:(Signal.map (fun all_pages ->
                [ "data-all-pages", string_of_bool all_pages ]) all_pages)
              [ (* cljs container.cljs: #main-content-container centers
                   the max-width column via flex justify-center — the
                   centering row owns the cross width while the column
                   grows up to the typed cap (data_attrs CSS is web-only) *)
             Ui_components.with_props
               [ Ui_components.Prop.padding_left 32; Ui_components.Prop.padding_right 16 ]
               (row ~key:"main-center" ~grow:1. ~min_width:0 ~main:`center
               [ column ~key:"main-inner" ~grow:1.
                  ~style_class:"cp__sidebar-main-content"
                  (* data_attrs CSS is web-only — the typed cap is what
                     constrains the reading column on native; wide-mode
                     widens it like .ls-wide-mode does on web *)
                  ~max_width:
                    (reactive
                       (fun (_m : Model.t) ->
                         match Ui_services.storage_get "wide-mode" with
                         | Some "true" | Some "1" -> 1440
                         | _ -> 960)
                       ms)
                  ~data_attrs:
                    [ ( "style"
                      , "width:100%;\
                         max-width:var(--ls-main-content-max-width);\
                         margin-inline:auto;container-type:inline-size" )
                    ]
                  ~data_attrs_signal:
                    (Signal.map
                       (fun (m : Model.t) ->
                         (* cljs container.cljs: margin-less for :graph;
                            full-width adds all-files/all-pages/my-publishing
                            (LUI routes: All_pages only today) *)
                         [ ("data-is-margin-less-pages", "false")
                         ; ( "data-is-full-width"
                           , string_of_bool
                               (match m.route with
                                | Model.All_pages -> true
                                | _ ->
                                    (match m.Model.route_page with
                                     | Some p -> p.Model.page_is_tag || p.Model.page_is_property
                                     | None -> false)) )
                         ])
                       ms)
                  [ (reactive
                         ~equal:Page.same_page_route
                         (fun (m : Model.t) ->
                           (* cljs container.cljs: div.mx-auto.pb-24 around
                              main-content — the graphs view also mounts its
                              host under this .mx-auto; home/margin-less
                              routes keep the flush variant. The class lives
                              on the content-wrap node itself: binding it from
                              outside the reactive would land on whichever
                              node the dynamic segment happens to return *)
                           let cls =
                             match m.route with
                             | Model.Journals | Model.Home | Model.Plugin_page _ ->
                                 "cp__content-wrap cp__content-wrap--flush"
                             | _ -> "cp__content-wrap"
                           in
                           let data_attrs =
                             (* cljs div.mx-auto centers the content
                                column on margin-less routes *)
                             match m.route with
                             | Model.Journals | Model.Home | Model.Plugin_page _ -> []
                             | _ ->
                                 [ ( "style"
                                   , "width:100%;margin-left:auto;margin-right:auto" )
                                 ]
                           in
                           match m.route with
                           | Model.Plugin_page _ ->
                               (* full-area webview plugin surfaces need
                                  an unbroken flex column so the island
                                  can grow to the viewport; other routes
                                  keep the plain block wrapper *)
                               column ~key:"content-wrap" ~style_class:cls ~grow:1. ~min_height:0
                                 ~data_attrs
                                 [ Page.region ms ]
                           | _ ->
                               box ~key:"content-wrap" ~style_class:cls ~data_attrs
                                 [ Page.region ms
                                 ; (* pb-24 scroll breathing room as a
                                      typed spacer — keeps the
                                      host/backend-agnostic bottom gap
                                      without a stylesheet rule *)
                                   if_ ~test:(Signal.map not all_pages)
                                     (box ~key:"cw-pad" ~height:96 [])
                                 ])
                         ms)
                  ]
               ])
           ]
       ])))

(* Overlay layer — cmdk palette, popups (autocomplete/slash/context
   menus), dialogs and toasts mount here (single shared container;
   the keyed wrapper keeps these dynamic segments off #app-container's
   child list so nav-time reconciles can't tear down a freshly
   mounted overlay mid-batch). cljs mounts them via portals, which
   are their own container nodes anyway. *)
let overlays ?(quick_capture = false) (ms : Model.t Signal.signal) =
  Ui_components.overlay_typography (
  if Ui_services.env_publishing () then
    Ui_parts.viewport_cover
      (box ~style_class:"cp__overlays" [ Cmdk_view.render ~services:(Cmdk_host.services ()) ms; Toasts_view.render ms ])
  else
    Ui_parts.viewport_cover
      (Ui_components.with_props [ Ui_components.Prop.pointer_enabled false ]
      (box ~key:"overlays" ~style_class:"cp__overlays"
        [ Cmdk_view.render ~services:(Cmdk_host.services ()) ms
    ; Popups_view.render ms
    ; Left_sidebar_view.menus ms
    ; Dialogs_view.render ~quick_capture ms
    ; Cards_view.render ms
    ; Toasts_view.render ms
    ; Properties_view.overlays
    ; Views_popup.layer
    ; reactive
        ~equal:(fun (a : Model.t) (b : Model.t) ->
          (* the menu reads only page scalars — comparing them skips the
             per-publish deep [=] on the whole route page record *)
          a.page_menu = b.page_menu
          && a.data_gen = b.data_gen
          && List.map
               (fun (p : Model.page) -> (p.page_uuid, p.page_journal_day))
               a.journals
             = List.map
                 (fun (p : Model.page) ->
                   (p.page_uuid, p.page_journal_day))
                 b.journals
          && Option.map
               (fun (p : Model.page) ->
                 ( p.page_uuid
                 , p.page_db_id
                 , p.page_is_tag
                 , p.page_internal
                 , p.page_built_in ))
               a.route_page
             = Option.map
                 (fun (p : Model.page) ->
                   ( p.page_uuid
                   , p.page_db_id
                   , p.page_is_tag
                   , p.page_internal
                   , p.page_built_in ))
                 b.route_page)
        (fun m -> Page_menu.dialog_view m)
        ms
    ; reactive
        ~equal:(fun (a : Model.t) (b : Model.t) ->
          a.appearance = b.appearance)
        (fun m ->
          if m.Model.appearance then Settings_page.appearance_body ms
          else spacer ~key:"app-none" [])
        ms
        ])))

let help_menu_popup ~open_handbook : t =
 Lui_elements.scoped (fun _ ->
  let close () = Runtime.send Action.Help_toggle; Runtime.flush () in
  (Right_sidebar_view.help_menu ~close
    ~open_handbook ~open_bug_report:(fun () -> Ui_services.nav_set_hash "#/bug-report") ()))

let help_area (ms : Model.t Signal.signal) : t =
  Handbook.host ~controls:(fun open_handbook close_handbook -> Logseq_el.fragment
    [ Ui_components.with_props
        [ Ui_components.Prop.position `fixed
        ; Ui_components.Prop.inset_bottom 16.
        ; Ui_components.Prop.inset_right 32.
        ; Ui_components.Prop.z_index 999 ]
        (Right_sidebar_view.help_trigger ~on_press:(fun () ->
           close_handbook ();Runtime.send Action.Help_toggle;Runtime.flush ()) ())
    ; reactive
        ~equal:(fun (a : Model.t) (b : Model.t) -> a.help_open = b.help_open)
        (fun (m : Model.t) ->
          if m.help_open then help_menu_popup ~open_handbook
          else spacer ~key:"help-none" [])
        ms
    ]) ()

(* cljs page.cljs not-found: replaces the whole app chrome. Rendered
   as a fixed overlay (remounting the whole app tree inside a reactive
   hits a retained-store crash on the swap). *)
let not_found_page : t =
 Lui_elements.scoped (fun _ ->
  (Ui_components.with_props
    [ Ui_components.Prop.position `fixed
    ; Ui_components.Prop.inset 0.
    ; Ui_components.Prop.z_index 99999 ]
    (column ~key:"nf-full" ~main:`center ~cross:`center
       ~background:"var(--ls-primary-background-color)"
       ~data_attrs:[ ("style", "min-height:100vh") ]
    [ heading ~key:"nf-h1" ~level:`h1 ~font_size:"3.75rem" ~font_weight:700
        ~foreground:"var(--lx-gray-12, var(--ls-primary-text-color, var(--rx-gray-12)))"
        ~margin_bottom:16 ~value:"404" []
    ; heading ~key:"nf-h2" ~level:`h2 ~font_size:"1.5rem" ~font_weight:600
        ~foreground:"var(--lx-gray-10, var(--ls-secondary-text-color))"
        ~margin_bottom:24
        ~value:(I18n.t "page/not-found-title") []
    ; paragraph ~key:"nf-p" ~foreground:"var(--ls-secondary-text-color, #6b7280)"
        ~margin_bottom:32
        ~value:(I18n.t "page/not-found-desc") []
    ; Ui_components.button ~key:"nf-btn" ~variant:`outline ~height:40
        ~padding_horizontal:16 ~padding_vertical:8
        ~style_class:"ui__button as-outline" ~icon:(`app "home")
        ~icon_placement:`leading ~text:(I18n.t "page/go-back-home")
        ~on_press:(fun _ -> Ui_services.nav_set_hash "#/") []
    ])
  ))

(* cljs container.cljs: the wrapper's state classes all have CSS
   consumers — :not(.ls-left-sidebar-open) collapses .cp__header > .l's
   sidebar-width reservation, .ls-wide-mode widens the content column,
   .ls-hl-colored restyles pdf block highlights. The storage-backed
   flags are re-read on each publish so the live DOM toggles in
   Settings_state (wide-mode) and Pdf_state (hl-colored) stay in sync. *)

(* Native-host extras installed at startup by the SDL host — the shared
   shell mounts them only when running on the native backend, so web never
   references the native-only modules. *)
let native_pane_prefix : (unit -> t) ref = ref (fun () -> Logseq_el.nothing)
let native_pane_suffix : (unit -> t) ref = ref (fun () -> Logseq_el.nothing)
let native_shell_bottom : (unit -> t) ref = ref (fun () -> Logseq_el.nothing)
let install_document_refresh : (scope:Signal.scope -> (unit -> unit) -> unit) ref =
  ref (fun ~scope:_ _ -> ())

(* Locale/document refresh wrapper for secondary native windows
   (settings, quick capture): same install mechanism the main shell
   uses, factored so hosts without the full shell can opt in *)
let localized contents =
  Lui_elements.scoped (fun context ->
    let revision = Signal.state context.Lui_ui.ui_scheduler 0 in
    !install_document_refresh ~scope:context.Lui_ui.ui_scope
      (fun () -> Signal.update revision succ);
    reactive (fun _ -> contents ()) (Signal.value revision))

(* cljs keeps the menu/search controls in its full-width header, so they
   never move while the left sidebar slides underneath. LUI's header lives
   inside the right split pane, so the controls mount as a fixed overlay
   instead: pixel-identical in both end states (80x48 at the top-left
   corner) and stable throughout the width animation. *)
let leading_overlay : t =
 Lui_elements.scoped (fun _ ->
  (* the buttons resolve their shortcut tooltips at construction time,
     so the element must build lazily at render, not at module init *)
  (Ui_components.with_props
    [ Ui_components.Prop.position `fixed
    ; Ui_components.Prop.inset_top 0.
    ; Ui_components.Prop.inset_left 0.
    ; Ui_components.Prop.z_index 30 ]
    (!native_inset_clearance
       (row ~key:"leading-overlay" ~height:header_height ~min_height:header_height ~cross:`center
          ~padding_horizontal:8
          [ left_menu_button () ]))))

let topbar ms = header ms

let dots_btn = dots_button
let search_btn = search_button

let rec shell (ms : Model.t Signal.signal) : t =
  let st = Sidebar_state.ensure ms in
  let lst = Layout_state.ensure ms in
  Pane_items.init lst;
  Lui_elements.scoped (fun refresh_ctx ->
    let revision = Signal.state refresh_ctx.Lui_ui.ui_scheduler 0 in
    !install_document_refresh ~scope:refresh_ctx.Lui_ui.ui_scope
      (fun () -> Signal.update revision succ);
    reactive (fun _ -> shell_inner ms st lst) (Signal.value revision))

and shell_inner (ms : Model.t Signal.signal) st lst : t =
  Ui_parts.class_signal ms
    (fun (m : Model.t) ->
      let wide_mode =
        match Ui_services.storage_get "wide-mode" with
        | Some v -> Ui_services.storage_unquote v = "true" || v = "true"
        | None -> false
      in
      "theme-container-inner"
      ^ (if m.left_sidebar_open then " ls-left-sidebar-open" else "")
      ^ (if wide_mode then " ls-wide-mode" else "")
      ^ (if Pdf_state.hl_colored () then " ls-hl-colored" else ""))
    (Ui_components.with_props
       [ Ui_components.Prop.height_viewport 1.
       ; (* view.ml also applies these body tokens to the shell root, but
            shell_inner remounts on every document refresh — the fresh
            wrapper node must carry them itself or the application
            typography and body colors are lost after the first refresh *)
         Ui_components.Prop.foreground Ui_theme.application_foreground
       ; Ui_components.Prop.background
           "var(--lx-gray-01, var(--ls-primary-background-color, hsl(var(--background))))"
       ; Ui_components.Prop.font_size "var(--ls-page-text-size)"
       ; Ui_components.Prop.font_weight Ui_theme.typography.weight_regular
       ; Ui_components.Prop.line_height "var(--lx-line-height)"
       ]
     (stack ~key:"wrapper" ~accessibility_identifier:"app-container-wrapper"
       ~min_height:0
       ~style_class:"theme-container-inner"
       [ Lui_elements.scoped (fun host_ctx ->
        if Lui_ui.host host_ctx = Lui_protocol.GenericHost then Logseq_el.nothing
        else skip_to_main)
    ; column ~key:"app-col" ~grow:1. ~min_height:0
        [ header ms
        ; row ~key:"app" ~accessibility_identifier:"app-container" ~grow:1. ~min_height:0
        [ Lui_elements.scoped (fun host_ctx ->
            if Lui_ui.host host_ctx = Lui_protocol.GenericHost then !native_pane_prefix ()
            else Logseq_el.nothing)
        ; right_split ms st
            (left_split ms st
               (Ui_parts.prop_signal Lui_protocol.Overflow ms
                  (fun (m : Model.t) ->
                    (* cljs container.cljs: overflow-hidden while RIGHT
                       sidebar is open *)
                    if m.right_sidebar_open then "hidden" else "visible")
                  (Ui_components.with_props
                     [ (* no height_viewport here — the header now lives
                          above the panes row in app-col, so a full-height
                          claim would overflow the window bottom by the
                          header height *)
                       Ui_components.Prop.position `relative ]
                     (column ~key:"left-container"
                        ~accessibility_identifier:"left-container"
                        ~grow:1.
                        [ (* invisible logseq-dom carrier: the native host
                             forwards window-level document events through
                             this extension node *)
                          Logseq_el.carrier
                        ; Lui_elements.scoped (fun context ->
                            let transfer =
                              Graphs_ops.transfer_signal ~scheduler:context.ui_scheduler
                            in
                            let uploading = function
                              | Some (Graphs_ops.Uploading _) -> true
                              | _ -> false
                            in
                            (* legacy native/chrome.ml detail_column: while a
                               graph upload is in flight the native shell
                               replaces the main content with a full-screen
                               progress view. The web shell never had this —
                               it signals progress inline — so the replacement
                               stays native-only *)
                            reactive ~equal:(fun a b -> uploading a = uploading b)
                              (fun transfer ->
                                if Lui_ui.host context = Lui_protocol.GenericHost
                                   && uploading transfer then
                                  column ~key:"graph-upload" ~grow:1. ~main:`center
                                    ~cross:`center
                                    [ row ~cross:`center ~gap:8
                                        ~data_attrs:[("role", "status")]
                                        [ spinner []
                                        ; text
                                            ~value:(I18n.t "sync/creating-remote-graph")
                                            [] ] ]
                                else
                                  Layout_view.render lst
                                    ~main_content:(main_content ms))
                              transfer) ]))))
            (right_sidebar ms)
        ; Lui_elements.scoped (fun host_ctx ->
            if Lui_ui.host host_ctx = Lui_protocol.GenericHost then !native_pane_suffix ()
            else box ~key:"asc" ~accessibility_identifier:"app-single-container" [])
        ]
    ; Lui_elements.scoped (fun host_ctx ->
        if Lui_ui.host host_ctx = Lui_protocol.GenericHost then !native_shell_bottom ()
        else Logseq_el.nothing)
        ]
    ; Lui_elements.scoped (fun host_ctx ->
        if Lui_ui.host host_ctx = Lui_protocol.GenericHost then
          box ~key:"native-extras" ~display:`none []
        else Logseq_el.nothing)
    ; (if Ui_services.env_publishing () then Logseq_el.nothing
       else leading_overlay)
    ; (if Ui_services.env_publishing () then Logseq_el.nothing
       else
         reactive
           (fun (m : Model.t) vw ->
             if m.Model.left_sidebar_open && vw < 640. then
               Ui_components.with_props
                 [ Ui_components.Prop.position `fixed
                 ; Ui_components.Prop.inset_top 0.
                 ; Ui_components.Prop.inset_left 0.
                 ; Ui_components.Prop.z_index 20 ]
                 (left_sidebar ~overlay:true ms st)
             else spacer ~key:"ls-overlay-none" [])
           ms (Signal.value st.Sidebar_state.viewport_w))
    ; overlays ms
    ; (if Ui_services.env_publishing () then Logseq_el.nothing else Block_selection.marquee)
    ; (if Ui_services.env_publishing () then Logseq_el.nothing
       else Drag_drop.Preview.view ~flush:Runtime.flush)
    ; Layout_view.render_floating (Layout_state.ensure ms)
    ; Lui_elements.scoped (fun popup_ctx -> Right_sidebar_view.plugin_popup_overlay popup_ctx)
    ; (if Ui_services.env_publishing () then Logseq_el.nothing else help_area ms)
    ; reactive
            ~equal:(fun (a : Model.t) (b : Model.t) ->
              match a.route, b.route with
              | Model.Not_found _, Model.Not_found _ -> true
              | Model.Not_found _, _ | _, Model.Not_found _ -> false
              | _ -> true)
            (fun (m : Model.t) ->
              match m.route with
              | Model.Not_found _ -> not_found_page
              | _ -> spacer ~key:"route-none" [])
            ms
       ]))
