(* ported from deps/ui/src/shell/chrome.ml — see the src/ original *)
(* App chrome — mirrors components/container.cljs shell:

   <main#app-container-wrapper.theme-container-inner>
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

let header_height = 48
let leading_controls_width = 64

(* the web twin mounts #skip-to-main (a11y skip link, CSS-hidden until
   :focus) — dropped here: the native host has no tab-focus reveal
   and the button
   carries no handlers, so it would render as dead chrome *)

(* ---- native topbar (web .cp__header parity) ----

   Single ~48px row: leading group [sidebar toggle, search]; trailing
   group [rtc, home, back/forward, page-menu dots, right-sidebar toggle].
   The native `toolbar` kind renders in-canvas — two stacked placement
   toolbars produced doubled bars/borders — so one plain row is the
   parity form. the rtc-tx e2e carrier keeps a hidden DOM mount below so its emitters
   stay live; plugin toolbar items render in the trailing cluster. *)

let icon_btn ~key ?(acc = "") ~icon_name ~label ?shortcut_id ?tip_side ?disabled_signal
    ?foreground_signal ?style_class on_press =
  Ui_components.chrome_button
  (Ui_components.icon_button ~key ~label ~icon:(Icons.name_ref icon_name)
    ~variant:`ghost ~size:`icon ~width:32 ~height:32
    ~main:`center ~cross:`center
    ~accessibility_identifier:(if acc = "" then key else acc)
    ?disabled_signal ?foreground_signal ?style_class
    ~data_attrs:(
      (match shortcut_id with Some id -> Keymap_data.tooltip_attrs id | None -> [])
      @ (match tip_side with Some side -> ["data-tooltip-side", side] | None -> []))
    ~on_press:(fun _ -> on_press ())
    [])

(* The sidebar toggle belongs beside search in the leading toolbar. *)
let left_menu_btn ?(key = "left-menu-btn") () =
  icon_btn ~key ~acc:"left-menu" ~icon_name:"layout-sidebar"
    ~shortcut_id:"ui/toggle-left-sidebar"
    ~label:(I18n.t "header/toggle-left-sidebar")
    (fun () -> Runtime.send Action.Toggle_left_sidebar)

(* the DOM header's search button opened via the cmdk DOM-click
   handler; the semantic button calls the palette opener directly
   (Action.Toggle_search is a no-op reducer on native) *)
let search_btn ?(key = "search-btn") () =
  icon_btn ~key ~acc:"search-button" ~icon_name:"search"
    ~shortcut_id:"go/search" ~tip_side:"right"
    ~label:(I18n.t "nav/search") (fun () -> Cmdk_state.open_latest ())

(* The shared menu owns this trigger and follows its retained bounds. *)
let dots_btn : t =
 Lui_elements.scoped (fun context ->
  (icon_btn ~key:"dots-btn" ~acc:"toolbar-dots-btn" ~icon_name:"dots"
    ~style_class:"toolbar-dots-btn"
    ~label:(I18n.t "header/more") (fun () ->
      (* Re-pressing the owning trigger toggles its menu closed. *)
      if (Runtime.model ()).Model.page_menu <> None then (
        Runtime.send (Action.Page_menu_set None);
        Runtime.flush ())
      else (
          let x = Host.inner_width () -. 48. in
          Runtime.send
            (Action.Page_menu_set (Some (x, 48., 48., true, None)))))
  ))

let home_btn ms =
  icon_btn ~key:"home-btn" ~acc:"home-btn" ~icon_name:"home"
    ~label:(I18n.t "nav/home")
    (fun () ->
      match (Signal.get ms).Model.route with
      | Model.Home -> ()
      | _ ->
          Platform.set_location_hash "#/";
          Platform.dispatch "ls:navigate" Js.Json.null)

(* cljs header.cljs hides home on the :home route and custom home page. *)
let home_item (ms : Model.t Signal.signal) : t =
  let sidebar = Sidebar_state.ensure ms in
  reactive
    ~equal:(fun ((a : Model.t), ha) ((b : Model.t), hb) ->
      a.route = b.route
      && Sidebar_state.home_route_active a ha = Sidebar_state.home_route_active b hb)
    (fun (m : Model.t) home ->
      if m.route = Model.Home || Sidebar_state.home_route_active m home then
        box ~key:"home-off" []
      else home_btn ms)
    ms (Signal.value sidebar.Sidebar_state.home_page)

(* cljs header.cljs back-and-forward (Electron); native desktop always
   mounts the pair so history matches the packaged Electron chrome. *)
let back_and_forward () =
  row ~key:"nav-hist" ~cross:`center
    [ icon_btn ~key:"nav-back" ~acc:"nav-back" ~icon_name:"arrow-left"
        ~style_class:"navigation nav-left"
        ~shortcut_id:"go/backward"
        ~label:(I18n.t "header/go-back")
        (fun () -> Ui_services.nav_back ())
    ; icon_btn ~key:"nav-fwd" ~acc:"nav-fwd" ~icon_name:"arrow-right"
        ~style_class:"navigation nav-right"
        ~shortcut_id:"go/forward"
        ~label:(I18n.t "header/go-forward")
        (fun () -> Ui_services.nav_forward ())
    ]

(* cljs open-right-sidebar! seeds a "contents" item when the sidebar
   is empty (state/sidebar-add-content-when-open!) *)
let right_toggle_btn ms =
  Ui_components.header_right_sidebar_toggle
  (icon_btn ~key:"rs-toggle" ~icon_name:"layout-sidebar-right"
    ~shortcut_id:"ui/toggle-right-sidebar" ~tip_side:"left"
    ~label:(I18n.t "command.ui/toggle-right-sidebar")
    (fun () ->
      Runtime.send Action.Toggle_right_sidebar;
      Sidebar_state.ensure_contents (Sidebar_state.ensure ms)))

let rtc_connected (rtc : Model.rtc) =
  Platform.online () && rtc.rtc_ws_state = "open"

let rtc_details ~repo r =
  let line key value = text ~key ~value ~font_size:"0.875rem" [] in
  let count key n =
    line key (Printf.sprintf "%d %s" n (I18n.t key))
  in
  let assets = Asset_progress.in_flight repo in
  let up, down = Asset_progress.transfer_counts repo in
  let missing = List.length r.Model.rtc_missing_files in
  let pending_assets = max 0 (r.rtc_pending_asset - missing) in
  let label = I18n.t (if rtc_connected r then "sync/online" else "sync/offline") in
  let asset_row p =
    let value =
      match Asset_progress.fraction p with
      | Some part -> Printf.sprintf "%d%%  %s" (int_of_float (part *. 100.)) p.ap_id
      | None -> p.ap_id
    in
    line p.ap_id value
  in
  Lui_elements.scoped (fun ctx ->
    let debug = Signal.state ctx.ui_scheduler false in
    column ~key:"rtc-details" ~padding:12 ~gap:8 ~min_width:252 ~max_width:340
      ([ line "connection" label
       ; count "sync/pending-local-changes" r.rtc_pending_local
       ; count "sync/pending-server-changes" r.rtc_pending_server
       ] @
       (if r.rtc_failed_local > 0 then
          [ line "failed" (I18n.t "sync/failed-local-changes-warning") ] else []) @
       (if pending_assets > 0 then [count "sync/pending-asset-uploads" pending_assets] else []) @
       (if missing > 0 then
          count "sync/missing-asset-files" missing ::
          List.mapi (fun i file -> line ("missing-" ^ string_of_int i) file) r.rtc_missing_files
        else []) @
       (if up > 0 then [count "sync/assets-uploading" up] else []) @
       (if down > 0 then [count "sync/assets-downloading" down] else []) @
       List.map asset_row assets @
       (match !Rtc_flows.last_sync_ms with
        | Some ms ->
            [line "last-sync"
              (I18n.t1 "sync/last-synced-time-label"
                 (Ui_services.time_fmt_date (Int64.to_float ms)))]
        | None -> []) @
       [ Ui_components.button ~key:"rtc-debug" ~variant:`ghost ~size:`sm
           ~text:(I18n.t "sync/more-debug-info")
           ~on_press:(fun _ -> Signal.update debug not) []
       ; if_ ~test:(Signal.value debug)
           (line "transactions"
              (Printf.sprintf "local-tx: %s\nremote-tx: %s\nws-state: %s"
                 (Option.fold ~none:"nil" ~some:string_of_int r.rtc_local_tx)
                 (Option.fold ~none:"nil" ~some:string_of_int r.rtc_remote_tx)
                 r.rtc_ws_state))
       ] @
       (if rtc_connected r then []
        else
          [ Ui_components.button ~key:"rtc-start" ~variant:`primary ~size:`sm
              ~text:(I18n.t "sync/start-sync")
              ~on_press:(fun _ -> Rtc_ops.start repo) [] ])))

let rtc_item_btn (ms : Model.t Signal.signal) : t =
  Lui_elements.scoped (fun ctx ->
    let opened = Signal.state ctx.ui_scheduler false in
    let dismiss _ = Signal.set opened false in
    let assets = Asset_progress.signal ~scheduler:ctx.ui_scheduler in
    let logs = Rtc_flows.log_signal ~scheduler:ctx.ui_scheduler in
    box ~key:"rtc-status"
      [ icon_btn ~key:"rtc-tb" ~icon_name:"cloud"
    ~label:(I18n.t "sync/status-label") ~acc:"rtc-sync"
    ~foreground_signal:
      (Signal.map
         (fun (m : Model.t) ->
           match m.Model.rtc with
           | Some r
             when rtc_connected r
                  && (r.rtc_pending_local > 0 || r.rtc_pending_asset > 0
                     || r.rtc_pending_server > 0) ->
               "accent"
           | Some r when rtc_connected r ->
               "secondary"
           | _ ->
               "muted-foreground")
         ms)
    (fun () -> Signal.update opened not)
      ; if_ ~test:(Signal.value opened)
          (Ui_components.popover_card ~key:"rtc-popup" ~anchor:`below
             ~anchor_alignment:`end_ ~on_dismiss:dismiss
             [ scroll ~orientation:`vertical ~max_height:360
                 [ reactive (fun (m : Model.t) _ _ ->
                      match m.repo, m.rtc with
                      | Some repo, Some rtc -> rtc_details ~repo rtc
                      | _ -> Logseq_el.nothing)
                     ms assets logs ] ])
      ])

(* cljs rtc-indicator-visible?: the cloud mounts only while a synced
   (rtc-enabled) graph exists — here the worker's rtc-sync-state
   broadcast, so [m.rtc = None] stays hidden like the web's demo *)
let rtc_item (ms : Model.t Signal.signal) : t =
  reactive
    ~equal:(fun (a : Model.t) (b : Model.t) ->
      (a.rtc = None) = (b.rtc = None))
    (fun (m : Model.t) ->
      match m.Model.rtc with
      | None -> box ~key:"rtc-off" []
      | Some _ -> rtc_item_btn ms)
    ms

let graph_transfer ~download (ms : Model.t Signal.signal) : t =
  let label = I18n.t (if download then "sync/downloading" else "sync/uploading") in
  let active (m : Model.t) = if download then m.rtc_downloading else m.rtc_uploading in
  if_ ~test:(reactive active ms)
    (Lui_elements.scoped (fun ctx ->
       let opened = Signal.state ctx.ui_scheduler false in
       let logs = Rtc_flows.log_signal ~scheduler:ctx.ui_scheduler in
       box ~key:(if download then "graph-downloading" else "graph-uploading")
         [ Ui_components.button ~key:"transfer-trigger" ~variant:`ghost ~size:`sm
             ~text:label ~on_press:(fun _ -> Signal.update opened not) []
         ; if_ ~test:(Signal.value opened)
             (Ui_components.popover_card ~key:"transfer-popup" ~anchor:`below
                ~anchor_alignment:`end_ ~on_dismiss:(fun _ -> Signal.set opened false)
                [ scroll ~orientation:`vertical ~max_height:300
                    [ reactive (fun _ ->
                        let downloads, uploads = !Rtc_flows.transfer_logs in
                        let stages = if download then downloads else List.rev uploads in
                        column ~padding:12 ~gap:6 ~min_width:240
                          (List.filter_map (fun log ->
                             match Wire.map_get_int log "percent" with
                             | Some percent ->
                                 Some (row ~gap:8 ~cross:`center
                                   [ progress ~width:120 ~value:(float_of_int percent /. 100.) []
                                   ; text ~value:(Printf.sprintf "%d%%" percent) [] ])
                             | None ->
                                 Option.map (fun message -> text ~value:message [])
                                   (Wire.map_get_string log "message")) stages))
                        logs ] ])
         ]))

(* Sidebar and search controls share the fixed leading overlay. *)
let leading_controls () =
  [ left_menu_btn (); search_btn () ]

(* The header lives inside the center pane like web. Keep its leading
   controls fixed at the window corner so they do not slide while the
   left dock animates; reserve their width in the center header only
   when the dock is closed and the center pane starts at x=0. *)
let leading_spacer (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun context ->
  let inset = Host.titlebar_left_signal
    ~scheduler:context.Lui_ui.ui_scheduler ~scope:context.Lui_ui.ui_scope in
  (Ui_parts.int_prop Lui_protocol.WidthValue
    ~value:(reactive
       (fun (m : Model.t) inset ->
          leading_controls_width + if m.left_sidebar_open then 0 else inset)
       ms inset)
    (spacer ~key:"head-leading" ~height:header_height ~min_height:header_height [])))

let leading_overlay inset : t =
 Lui_elements.scoped (fun context ->
  (Ui_parts.int_prop Lui_protocol.MarginLeft
    ~value:(reactive Fun.id inset)
    (Ui_components.with_props
       [ Ui_components.Prop.position `fixed
       ; Ui_components.Prop.inset_top 0.
       ; Ui_components.Prop.inset_left 0.
       ; Ui_components.Prop.z_index 30 ]
       (row ~key:"leading-overlay" ~width:leading_controls_width ~height:header_height ~min_height:header_height
          ~cross:`center ~padding_horizontal:0 (leading_controls ())))))

let local_graph_upload_action repo cloud_graphs : t =
  Lui_elements.scoped (fun ctx ->
    let open Promise_ext in
    let session = Rtc_flows.graph_session () in
    let still_current () =
      Ui_effect.alive ctx.ui_scope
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
      Ui_effect.load ~sched:ctx.ui_scheduler ~scope:ctx.ui_scope
        (Subs_state.task_of_promise lookup)
    in
    let name = Graphs_ops.short_name repo in
    if_ ~test:(reactive (fun local graphs ->
      match local, graphs with
      | Ui_effect.Ready true, Some graphs ->
          not (List.exists (fun (graph : Graphs_ops.remote_graph) -> graph.name = name) graphs)
      | _ -> false) uploadable cloud_graphs)
      (icon_btn ~key:"local-graph-sync" ~icon_name:"cloud"
        ~label:(I18n.t "graph/use-sync-beta") (fun () -> Graphs_ops.ask_upload repo)))

let local_graph_sync_button (ms : Model.t Signal.signal) : t =
  Lui_elements.scoped (fun ctx ->
    let cloud_graphs = Graphs_ops.cached_remote_graphs_signal ctx in
    let local_repo = Logseq_el.own ctx (Signal.map (fun (m : Model.t) ->
      match m.repo with
      | Some repo when m.phase = Model.Ready && m.rtc = None && List.mem repo m.repos ->
          Some repo
      | _ -> None) ms)
    in
    let auth = Rtc_flows.auth_signal ctx in
    let transfer = Graphs_ops.transfer_signal ~scheduler:ctx.ui_scheduler in
    let hidden = box ~key:"local-graph-sync-off" ~display:`none [] in
    reactive (fun repo _ ->
      match repo with
      | Some repo when Rtc_flows.logged_in () && Rtc_flows.rtc_group () ->
          let uploading = function Some (Graphs_ops.Uploading current) -> current = repo
            | _ -> false in
          reactive ~equal:(fun a b -> uploading a = uploading b)
            (fun transfer ->
              if uploading transfer then hidden else local_graph_upload_action repo cloud_graphs)
            transfer
      | _ -> hidden) local_repo auth)

let topbar (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun context ->
  (row ~key:"head" ~accessibility_identifier:"head"
      ~style_class:"cp__header" ~cross:`center ~main:`space_between
      ~height:header_height ~min_height:header_height
      ~data_attrs:[ ("data-window-titlebar", "true") ]
      [ leading_spacer ms
      ; Ui_components.with_props [Ui_components.Prop.overflow `hidden;Ui_components.Prop.padding_right 6]
          (row ~key:"head-acts" ~cross:`center ~grow:1. ~min_width:0 ~main:`end_
            ~style_class:"cp__header-r"
            [ Collaborators.widget ms
            ; graph_transfer ~download:true ms
            ; graph_transfer ~download:false ms
            ; rtc_item ms
            ; local_graph_sync_button ms
            ; home_item ms
            ; back_and_forward ()
            ; Left_sidebar_view.plugins_toolbar ms
            ; dots_btn
            ; right_toggle_btn ms ]) ]))

let performance_bar_height = 29

(* FPS presentation telemetry is Metal-only; on hosts without it the
   bar can only render the meaningless "n/a FPS" residue, so hide the
   strip — reactively: Unavailable is the initial sample on every host,
   and Metal transitions out of it once the first frame measures. *)
let performance_bar () : t =
 Lui_elements.custom (fun ctx parent ->
  match Ui_services.native_performance () with
  | None ->
      Lui_elements.mount ctx ?parent
        (box ~key:"native-performance-bar-off" ~display:`none [])
  | Some service ->
      let sample = Signal.state ctx.Lui_ui.ui_scheduler (service.current ()) in
      let cancel =
        service.subscribe (fun value ->
          Signal.set sample value;
          Ui_services.request_flush ())
      in
      Signal.on_dispose ctx.Lui_ui.ui_scope cancel;
      let visible (value : Ui_services.native_performance_sample) =
        match value.Ui_services.fps with
        | Ui_services.Unavailable -> false
        | Ui_services.Idle | Ui_services.Measuring | Ui_services.Measured _ -> true
      in
      let height_prop value = if visible value then performance_bar_height else 0 in
      Lui_elements.mount ctx ?parent
        (Ui_parts.int_prop Lui_protocol.HeightValue
          ~value:(reactive height_prop (Signal.value sample))
        (Ui_parts.int_prop Lui_protocol.MinHeight
          ~value:(reactive height_prop (Signal.value sample))
        (column ~key:"native-performance-bar" ~accessibility_identifier:"native-performance-bar"
           ~gap:0 ~cross:`stretch
           ~background:"var(--ls-primary-background-color)"
           [reactive
             (fun value ->
               if not (visible value) then Logseq_el.nothing
               else column ~key:"native-performance-content" ~gap:0
                 [box ~key:"performance-rule" ~height:1 ~background:"var(--lx-gray-05, var(--ls-border-color))" [];
                  Ui_components.native_performance
                    ~label:(I18n.t "profiler.native/metrics-dialog-label")
                    ~unavailable:(I18n.t "profiler.native/fps-unavailable-label")
                    ~idle:(I18n.t "profiler.native/fps-idle-label")
                    ~measuring:(I18n.t "profiler.native/fps-measuring-label")
                    ~format_fps:(I18n.t1 "profiler.native/fps-label") ()])
             (Signal.value sample)]))))

(* components/rtc/indicator.cljs — cloud status button + hidden rtc-tx
   element the e2e reads EDN from. Visible once the worker broadcasts
   rtc-sync-state (i.e. sync is running on the current graph). *)
let rtc_tx_text (r : Model.rtc) =
  let tx = function Some n -> string_of_int n | None -> "nil" in
  Printf.sprintf "{:local-tx %s, :remote-tx %s}"
    (tx r.rtc_local_tx) (tx r.rtc_remote_tx)

(* hidden rtc-tx element (data-testid) is an e2e EDN contract; the
   mount keeps the sync emitters alive — the semantic toolbar twin is
   rtc_item *)
let rtc_indicator (ms : Model.t Signal.signal) : t =
  reactive (fun (r : Model.rtc option) ->
      match r with
      | None -> box ~key:"rtc-off" ~display:`none []
      | Some r ->
          let open_ = Platform.online () && r.rtc_lock in
          let syncing = open_ && r.rtc_pending_server > 0 in
          let idle =
            open_ && r.rtc_pending_local = 0
            && r.rtc_pending_asset = 0 && r.rtc_pending_server = 0
          in
          let queuing =
            r.rtc_pending_local > 0 || r.rtc_pending_asset > 0
          in
          let cls =
            "cloud ui__button"
            ^ (if open_ then " on" else "")
            ^ (if syncing then " syncing" else "")
            ^ (if idle then " idle" else "")
            ^ (if queuing then " queuing" else "")
          in
          box ~key:"rtc" 
            [ box ~key:"rtc-tx" ~display:`none
                ~accessibility_identifier:"rtc-tx"
                ~data_attrs:[ ("data-testid", "rtc-tx") ]
                [ Lui_elements.text ~key:"rtc-tx-v"
                    ~value:(rtc_tx_text r) [] ]
            ; row ~key:"rtc-ind" ~cross:`center ~gap:4
                ~style_class:"cp__rtc-sync-indicator"
                [ Ui_components.icon_button ~key:"rtc-btn" ~variant:`ghost
                    ~size:`icon ~style_class:cls ~label:"rtc sync"
                    ~icon:(`app "cloud") [] ]
            ])
    (Signal.map (fun (m : Model.t) -> m.rtc) ms)

(* rtc/plugin toolbar items have no semantic topbar slots yet — keep
   their DOM mounts hidden so emitters and the rtc-tx e2e element stay
   alive. *)
let hidden_chrome (ms : Model.t Signal.signal) : t =
  box ~key:"chrome-hidden" ~display:`none
    [ rtc_indicator ms ]

(* cljs right_sidebar.cljs: #right-sidebar.cp__right-sidebar.h-screen
   carries .open/.closed; only renders contents while open. The pane
   stays mounted — the docked split's track owns its width (0 while
   closed). *)
let right_sidebar (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun context ->
  let viewport=Signal.value (Sidebar_state.ensure ms).Sidebar_state.viewport_w in
  (Ui_parts.class_signal ms
    (fun (m : Model.t) -> "cp__right-sidebar " ^ if m.right_sidebar_open then "open" else "closed")
    (Ui_parts.int_prop Lui_protocol.MinWidth
       ~value:(reactive (fun (m : Model.t) width -> if m.right_sidebar_open && width>=640. then 320 else 0) ms viewport)
     (Ui_parts.int_prop Lui_protocol.MaxWidth
       ~value:(reactive (fun width -> if width>=640. then int_of_float (width*.Sidebar_state.right_fraction_max) else 0) viewport)
       (box ~key:"right-sidebar" ~accessibility_identifier:"right-sidebar"
          ~container_relative_frame:`both
          ~inert:(reactive (fun (m : Model.t) width -> not m.right_sidebar_open || width<640.) ms viewport)
          ~min_height:0 ~style_class:"cp__right-sidebar closed"
          [Ui_components.with_props [Ui_components.Prop.overflow `hidden]
             (row ~key:"rs-dock" ~min_height:0 ~grow:1. ~cross:`stretch
                ~background:"muted" [Right_sidebar_view.render ~cap_dock_width:true ms])])) )))

(* A stable sidebar surface uses the same dock breakpoint and inner width
   as Web. Its own split reveals the small-window panel without squeezing text. *)
let left_sidebar (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun context ->
  let st=Sidebar_state.ensure ms in
  let viewport=Signal.value st.Sidebar_state.viewport_w in
  (* No titlebar row here — the window-level topbar owns nav controls so
     they stay put while this pane's width animates. *)
  let panel = row ~key:"ls-dock" ~grow:1. ~min_height:0 ~cross:`stretch
    [column ~key:"ls-inner" ~grow:1. ~min_height:0
       ~min_width:(reactive Sidebar_state.left_inner_width (Signal.value st.Sidebar_state.left_width) viewport)
       ~max_width:(reactive Sidebar_state.left_inner_width (Signal.value st.Sidebar_state.left_width) viewport)
       ~background:"var(--left-sidebar-bg-color)" ~style_class:"left-sidebar-inner as-container"
       [row ~key:"ls-top" ~height:48 ~min_height:48 ~cross:`center
          ~style_class:"left-sidebar-top"
          ~data_attrs:[ ("data-window-titlebar", "true") ]
          [ spacer ~key:"sidebar-leading" [] ]
       ; column ~key:"ls-wrap" ~grow:1. ~min_height:0 ~margin_top:4
          [column ~key:"ls-head" ~gap:4 ~margin_bottom:4 ~style_class:"sidebar-header-container"
             [Left_sidebar_view.graphs_selector st ms;Left_sidebar_view.nav_group ms st];
           Left_sidebar_view.contents ms]];
     box ~key:"ls-border" ~width:1 ~background:"var(--lx-gray-03, var(--ls-tertiary-background-color))" []] in
  let shade=Ui_parts.float_prop Lui_protocol.Opacity
    ~value:(reactive (fun (m : Model.t) width ->
      if m.left_sidebar_open && width<640. then (if m.theme_dark then 0.15 else 0.7) else 0.) ms viewport)
    (Ui_parts.pressable ~on_press:(fun _ -> Runtime.send Action.Toggle_left_sidebar)
      (box ~key:"shade" ~style_class:"shade-mask" ~background:"#000000" [])) in
  (Ui_parts.class_signal ms
    (fun (m : Model.t) -> "cp__sidebar-left-layout" ^ if m.left_sidebar_open then " is-open" else "")
    (Ui_parts.string_prop Lui_protocol.Position
       ~value:(reactive (fun width -> if width<640. then "fixed" else "relative") viewport)
     (Ui_parts.int_prop Lui_protocol.ZIndex ~value:(reactive (fun width -> if width<640. then 4 else 1) viewport)
      (Ui_parts.int_prop Lui_protocol.MinWidth
         ~value:(reactive (fun (m : Model.t) width ->
           if Sidebar_state.left_docked m.left_sidebar_open width then Sidebar_state.left_width_min else 0) ms viewport)
       (Ui_parts.int_prop Lui_protocol.MaxWidth
         ~value:(reactive (fun width -> if width<640. then int_of_float width else Sidebar_state.left_width_max) viewport)
        (Ui_components.with_props
           [Ui_components.Prop.width_viewport 1.;Ui_components.Prop.inset_top 0.;Ui_components.Prop.inset_left 0.]
         (box ~key:"left-sidebar" ~accessibility_identifier:"left-sidebar"
            ~container_relative_frame:`vertical
            ~inert:(reactive (fun (m : Model.t) -> not m.left_sidebar_open) ms)
            ~min_height:0 ~style_class:"cp__sidebar-left-layout"
            [split ~key:"sidebar-reveal"
               ~container_relative_frame:`both
               ~resize_handle_width:0 ~gap:0
               ~sizing:(reactive (fun (m : Model.t) width window ->
                 First_width (if window<640. then (if m.left_sidebar_open then window*.0.74 else 0.) else width))
                 ms (Signal.value st.Sidebar_state.left_width) viewport)
               ~motion:{duration_ms=300; easing=`standard; origin=None} panel shade]))))))))

(* The host advances transitions; shared state owns the pane widths. *)
let left_split (ms : Model.t Signal.signal) (st : Sidebar_state.t)
    (content : t) : t =
 Lui_elements.scoped (fun context ->
  (split ~key:"left-split" ~grow:1.
    ~gap:0 ~resize_handle_width:3 ~resize_handle_offset:0.5
    ~sizing:
      (reactive
         (fun (m : Model.t) width viewport ->
           First_width (if Sidebar_state.left_docked m.Model.left_sidebar_open viewport then width else 0.))
         ms (Signal.value st.Sidebar_state.left_width) (Signal.value st.Sidebar_state.viewport_w))
    ~motion:{duration_ms=300; easing=`standard; origin=None}
    ~on_resize:(Sidebar_state.on_left_split_resize st)
    (left_sidebar ms) content))

let right_split (ms : Model.t Signal.signal) (st : Sidebar_state.t)
    (first : t) (second : t) : t =
  split ~key:"right-split" ~grow:1.
    ~gap:0 ~resize_handle_width:3 ~resize_handle_offset:2.5
    ~sizing:
      (reactive
         (fun (m : Model.t) fraction viewport ->
           if m.Model.right_sidebar_open && viewport>=640. then
             Fraction
               (1. -. Sidebar_state.effective_right_fraction
                  ~left_open:m.Model.left_sidebar_open
                  ~left_width:(Runtime.signal_get st.Sidebar_state.left_width)
                  ~viewport fraction)
           else Fraction 1.)
         ms (Signal.value st.Sidebar_state.right_fraction) (Signal.value st.Sidebar_state.viewport_w))
    ~motion:{duration_ms=300; easing=`standard; origin=None}
    ~on_resize:(Sidebar_state.on_right_split_resize st)
    first second

(* #main-content-container scroll — the detail column's page area.
   The split's second pane wraps this in the titlebar column below. *)
let main_scroll (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  let outline = Outline_viewport_state.ensure ctx ms in
  let st = Sidebar_state.ensure ms in
  Settings_state.ensure ctx;
  let preferences = Signal.value (Settings_state.state ()) in
  (scroll ~key:"main-content" ~orientation:`vertical ~grow:1. ~min_height:0
    ?virtual_owner:(Outline_viewport_state.owner outline)
    ~padding_horizontal:16 ~padding_vertical:32
    ~accessibility_identifier:"main-content-container"
    ~style_class:"scrollbar-spacing"
    ~data_attrs:[ ("data-is-margin-less-pages", "false") ]
    [ (* Production uses 32-point leading and 16-point trailing
         padding. Center the reading column within that content area. *)
      row ~key:"main-content-row" ~main:`center ~min_width:0 ~margin_left:16
        [ column ~key:"main-inner" ~grow:1. ~min_width:0
            ~style_class:"cp__sidebar-main-content"
            ~max_width:(reactive
              (fun (m : Model.t) _preferences viewport_width ->
                let wide_mode = Settings_state.storage_bool "wide-mode" ~default:false in
                match m.route with
                | Model.All_pages -> int_of_float viewport_width
                | _ -> if wide_mode then 1440 else 960)
              ms preferences (Signal.value st.Sidebar_state.viewport_w))
            ~data_attrs:(reactive (fun (m : Model.t) ->
              [ ("data-is-margin-less-pages", "false");
                ("data-is-full-width", string_of_bool (m.route = Model.All_pages)) ]) ms)
            [ column ~key:"content-wrap" ~min_width:0
                [ Page.region ms;
                  reactive ~equal:(fun (a : Model.t) (b : Model.t) ->
                      a.route = b.route)
                    (fun (m : Model.t) ->
                      match m.route with
                      | Model.Journals | Model.Home -> spacer ~key:"content-end" []
                      | _ -> spacer ~key:"content-end" ~height:120 []) ms ] ] ] ]))

(* The detail column contains the page and its document event carrier. *)
let detail_column (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun context ->
  let transfer = Graphs_ops.transfer_signal ~scheduler:context.ui_scheduler in
  let uploading = function Some (Graphs_ops.Uploading _) -> true | _ -> false in
  (Ui_parts.class_signal ms
    (fun (m : Model.t) ->
      if m.left_sidebar_open then "is-left-sidebar-open" else "")
    (column ~key:"left-container"
       ~accessibility_identifier:"left-container" ~grow:1.
       ~min_height:0
       [ (* invisible logseq-dom carrier: hosts forward
            document events through this extension node *)
         Logseq_el.carrier
       ; hidden_chrome ms
       ; topbar ms
       ; reactive ~equal:(fun a b -> uploading a = uploading b)
           (fun transfer ->
             if uploading transfer then
               column ~key:"graph-upload" ~grow:1. ~main:`center ~cross:`center
                 [ row ~cross:`center ~gap:8 ~data_attrs:[("role", "status")]
                     [ spinner []
                     ; text ~value:(I18n.t "sync/creating-remote-graph") [] ] ]
             else main_scroll ms)
           transfer ])))

(* Overlay layer — cmdk palette, popups (autocomplete/slash/context
   menus), dialogs and toasts mount here (single shared container;
   the keyed wrapper keeps these dynamic segments off #app-container's
   child list so nav-time reconciles can't tear down a freshly
   mounted overlay mid-batch). cljs mounts them via portals, which
   are their own container nodes anyway. *)
let overlays (ms : Model.t Signal.signal) =
  (* .cp__overlays is an imperative handle — popups_state el_closest
     walks ancestors to it; the class anchor is unchanged.
     A fixed cover overlay hosts the independently promoted popups.
     The permanent carrier has no popup chrome or presentation motion;
     viewport_cover gives its descendants the full window for placement.
     data-overlay-layer also excludes the carrier from dismissal. *)
  Ui_parts.viewport_cover
    (Ui_parts.hit_transparent
       (overlay ~key:"overlays" ~style_class:"cp__overlays"
    ~data_attrs:[ ("data-overlay-layer", "true") ]
    [ (* Extension fragments mount inside a standard container. *)
      Ui_components.overlay_typography
        (box ~key:"overlays-wrap" ~grow:1.
        [ Cmdk_view.render ~services:(Cmdk_host.services ()) ms
    ; Left_sidebar_view.menus ms
    ; Dialogs_view.render ms
    ; Cards_view.render ms
    ; Popups_view.render ms
    ; Toasts_view.render ms
    ; Properties_view.overlays
    ; Views_popup.layer
    ; reactive ~equal:(fun (a : Model.t) (b : Model.t) ->
          (* the menu reads only page scalars — comparing them skips the
             per-publish deep [=] on the whole route page record *)
          a.page_menu = b.page_menu && a.confirm = b.confirm
          && a.data_gen = b.data_gen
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
                 b.route_page) (fun m -> Page_menu.dialog_view m) ms
    ; reactive ~equal:(fun (a : Model.t) (b : Model.t) ->
          a.appearance = b.appearance) (fun m ->
          if m.Model.appearance then Settings_page.appearance_body ms
          else spacer ~key:"app-none" []) ms
    ]) ]))

let help_menu_popup ~open_handbook () : t =
  let close () = Runtime.send Action.Help_toggle; Runtime.flush () in
  Right_sidebar_view.help_menu ~close
    ~open_handbook ~open_bug_report:(fun () -> Ui_services.nav_set_hash "#/bug-report") ()

let help_area (ms : Model.t Signal.signal) : t =
  Handbook.host ~controls:(fun open_handbook close_handbook -> Logseq_el.fragment
    [ Ui_components.with_props
            [Ui_components.Prop.position `fixed;Ui_components.Prop.inset_right 32.;
             Ui_components.Prop.inset_bottom (float_of_int (16+performance_bar_height));
             Ui_components.Prop.z_index 999]
            (Right_sidebar_view.help_trigger ~on_press:(fun () ->
               close_handbook ();Runtime.send Action.Help_toggle;Runtime.flush ()) ())
    ; reactive ~equal:(fun (a : Model.t) (b : Model.t) -> a.help_open = b.help_open) (fun (m : Model.t) ->
          if m.help_open then
            (* the dismiss catcher box is gone: the popover's own
               on_dismiss fires on outside press (and, on web, outside
               click on the positioner) *)
            box ~key:"help-open" [ help_menu_popup ~open_handbook () ]
          else spacer ~key:"help-closed" []) ms
    ]) ()

(* cljs page.cljs not-found: replaces the whole app chrome. Rendered
   as a fixed overlay (remounting the whole app tree inside a dyn
   hits a retained-store crash on the swap). *)
let not_found_page : t =
 Lui_elements.scoped (fun context ->
  ((* .cp__not-found (shared native stylesheet) carries the
     fixed-overlay positioning the inline style used to *)
  column ~key:"nf-full" ~main:`center ~cross:`center
    ~style_class:"cp__not-found"
    [ heading ~key:"nf-h1" ~level:`h1 ~font_size:"3.75rem" ~font_weight:700
        ~value:"404" []
    ; heading ~key:"nf-h2" ~level:`h2 ~font_size:"1.5rem" ~font_weight:600
        ~value:(I18n.t "page/not-found-title") []
    ; paragraph ~key:"nf-p"
        ~value:(I18n.t "page/not-found-desc") []
    ; Ui_components.button ~key:"nf-btn" ~variant:`outline ~height:40
        ~padding_horizontal:16 ~padding_vertical:8
        ~style_class:"ui__button as-outline" ~icon:(`app "home")
        ~icon_placement:`leading ~text:(I18n.t "page/go-back-home")
        ~on_press:(fun _ -> Platform.set_location_hash "#/") []
    ]
  ))

let shell_contents (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun context ->
  let st = Sidebar_state.ensure ms in
  let inset = Host.titlebar_left_signal
    ~scheduler:context.Lui_ui.ui_scheduler ~scope:context.Lui_ui.ui_scope in
  let toolbar_left =
    Logseq_el.own context (Signal.map (fun left -> left + leading_controls_width) inset) in
  let pdf = Pdf.container_el ~key:"asc" ~id:"app-single-container" ~toolbar_left in
  (stack ~key:"shell-content"
    [ leading_overlay inset
    ; Ui_components.with_props [Ui_components.Prop.width_viewport 1.;Ui_components.Prop.height_viewport 1.]
        (column ~key:"app" ~accessibility_identifier:"app-container" ~grow:1. ~min_height:0 ~gap:0
           [ row ~key:"panes" ~grow:1. ~min_height:0 ~cross:`stretch
               (if Pdf.popout_mode () then
                  [pdf;
                   if_ ~test:(reactive (fun asset -> asset = None) (Pdf.asset_signal context))
                     (right_split ms st (left_split ms st (detail_column ms)) (right_sidebar ms));
                   Host_metrics.panel ()]
                else
                  [pdf;
                   right_split ms st (left_split ms st (detail_column ms)) (right_sidebar ms);
                   Host_metrics.panel ()])
           ; performance_bar () ])
    ; overlays ms
    ; Lui_elements.scoped (fun popup_ctx -> Right_sidebar_view.plugin_popup_overlay popup_ctx)
    ; help_area ms
    ; reactive ~equal:(fun (a : Model.t) (b : Model.t) ->
              match a.route, b.route with
              | Model.Not_found _, Model.Not_found _ -> true
              | Model.Not_found _, _ | _, Model.Not_found _ -> false
              | _ -> true) (fun (m : Model.t) ->
              match m.route with
              | Model.Not_found _ -> not_found_page
              | _ -> spacer ~key:"nf-none" []) ms
    ]))

(* Reconcile the mounted interface after dictionary loading while retaining
   the reducer, graph worker, editor sessions and dock state. *)
let shell (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun context ->
  let revision = Signal.state context.Lui_ui.ui_scheduler 0 in
  let refresh () =
    Menu_commands.refresh_labels ();
    Signal.update revision succ;
    Runtime.flush ()
  in
  Platform_native.document_refresh := Some refresh;
  Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
    match !Platform_native.document_refresh with
    | Some current when current == refresh -> Platform_native.document_refresh := None
    | _ -> ());
  let body =
    Ui_parts.class_signal ms
      (fun (m : Model.t) ->
        "theme-container-inner"
        ^ (if Pdf_state.hl_colored () then " ls-hl-colored" else "")
        ^ if m.left_sidebar_open then " ls-left-sidebar-open" else "")
      (* Keep inherited theme props on the stable root. The inner stack
         reconciles its shell and overlay children on a locale change. *)
      (Ui_components.with_props
         [ Ui_components.Prop.height_viewport 1. ]
         (stack ~key:"wrapper" ~accessibility_identifier:"app-container-wrapper"
            [ reactive (fun _ -> shell_contents ms) (Signal.value revision) ]))
  in
  body)
