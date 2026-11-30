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

module Wd = Web_dom
module P = Lui_protocol


let skip_to_main : t =
 fun context parent ->
  (Ui_components.button ~variant:`primary ~key:"skip" ~accessibility_identifier:"skip-to-main"
    ~transition:"top 0.3s"
    ~text:(I18n.t "nav/skip-to-main-content") []
  ) context parent

(* cljs shui/button :ghost :size :sm — semantic classes only; the button
   kind's ~variant:`ghost ~size:`icon carries the layout bundle that the
   tailwind classes used to paint *)

let ghost_btn_cls ?(mid = "") ?(tail = "") () =
  "ui__button as-ghost " ^ mid ^ tail

(* cljs icon-btn: data-tooltip/data-tooltip-keys feed the tooltip
   reader (popups/tooltip.ml el_closest [data-tooltip],[aria-label]);
   ~label lands as aria-label *and* the tooltip text *)
let icon_btn ~tip ?shortcut_id ?tip_side ~key ~id ~cls ~icon ~on_click () =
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
       ~on_press:(fun _ -> on_click None) [])

(* cljs header.cljs with-shortcut :go/search — title + ⌘K keycap *)
(* The shared leading toolbar mounts this control in its active owner. *)
let search_button ?(key = "search-btn") () =
  icon_btn ~key ~id:"search-button" ~cls:(ghost_btn_cls ()) ~shortcut_id:"go/search"
    ~icon:"search" ~tip:(I18n.t "nav/search") ~tip_side:"right"
    ~on_click:(fun _ -> Cmdk_state.open_latest ()) ()

(* cljs ui/tooltip (t :header/more) — .toolbar-dots-btn stays the
   imperative query_selector anchor for the dropdown position *)
let dots_button : t =
 fun context parent ->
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
        match Web_dom.query_selector ".toolbar-dots-btn" with
        | Some el ->
            let r = Web_dom.el_bounding_rect el in
            Runtime.send
              (Action.Page_menu_set
                 (Some
                    ( Web_dom.rect_right r +. 32.
                    , Web_dom.rect_top r
                    , Web_dom.rect_bottom r
                    , true
                    , None )))
        | None -> ()
      else Runtime.send (Action.Page_menu_set None))
    []
  ) context parent

(* components/rtc/indicator.cljs — cloud status button + hidden rtc-tx
   element the e2e reads EDN from. Visible once the worker broadcasts
   rtc-sync-state (i.e. sync is running on the current graph). *)

let rtc_tx_text (r : Model.rtc) =
  let tx = function Some n -> string_of_int n | None -> "nil" in
  Printf.sprintf "{:local-tx %s, :remote-tx %s}"
    (tx r.rtc_local_tx) (tx r.rtc_remote_tx)

(* cljs header.cljs rtc-indicator-visible? — the indicator shows when
   the open repo is a remote/rtc graph: logged in, rtc-group, and the
   graph's rtc uuid known (db-rtc-uuid) or sync already broadcasting
   state. The uuid resolution lives in Rtc_flows (shared with
   Collaborators) *)
let last_rtc : Model.rtc option ref = ref None

(* cljs indicator.cljs details — dropdown under the cloud button:
   online/offline, pending counts, last-synced, debug toggle and a
   Start sync action when the lock isn't open *)
let rtc_details_popup : Wd.el option ref = ref None

let close_rtc_details () =
  match !rtc_details_popup with
  | Some el ->
      Wd.el_remove el;
      rtc_details_popup := None
  | None -> ()

let el_ ?(cls = "") ?(text = "") () =
  let d = Wd.create_element "div" in
  Wd.el_set_class d cls;
  if text <> "" then Wd.el_set_text_content d text;
  d

let pend_row cls_key n =
  let d = el_ () in
  let s = Wd.create_element "span" in
  Wd.el_set_attr s "style" "font-weight:500;margin-right:4px";
  Wd.el_set_text_content s (string_of_int n);
  let l = Wd.create_element "span" in
  Wd.el_set_text_content l (I18n.t cls_key);
  Wd.el_append_child d s;
  Wd.el_append_child d l;
  d

let rtc_debug_text (r : Model.rtc option) =
  let lock =
    match r with Some r -> if r.rtc_lock then ":open" else ":close"
    | None -> ":close"
  in
  let num f = match r with Some r -> string_of_int (f r) | None -> "0" in
  Printf.sprintf
    "{:pending-local-ops %s\n :pending-asset-ops %s\n :pending-server-ops \
     %s\n :local-tx %s\n :remote-tx %s\n :rtc-state %s}"
    (num (fun r -> r.rtc_pending_local))
    (num (fun r -> r.rtc_pending_asset))
    (num (fun r -> r.rtc_pending_server))
    (match r with
     | Some r -> (
         match r.rtc_local_tx with
         | Some n -> string_of_int n
         | None -> "nil")
     | None -> "nil")
    (match r with
     | Some r -> (
         match r.rtc_remote_tx with
         | Some n -> string_of_int n
         | None -> "nil")
     | None -> "nil")
    lock

external ev_target : Js.Json.t -> Js.Json.t = "target" [@@mel.get]

external el_contains : Wd.el -> Js.Json.t -> bool = "contains"
  [@@mel.send]

external ev_key : Js.Json.t -> string = "key" [@@mel.get]

(* tabler alert-triangle glyph — cljs ui/icon inside the
   missing-asset-files rows *)
let alert_triangle_svg () =
  let s = Web_dom.create_element "span" in
  Web_dom.el_set_inner_html s
    "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"14\" \
     height=\"14\" viewBox=\"0 0 24 24\" fill=\"none\" \
     stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" \
     stroke-linejoin=\"round\" class=\"tabler-icon \
     tabler-icon-alert-triangle \"><path d=\"M12 9v4\"/><path \
     d=\"M10.363 3.591l-8.106 13.534a1.914 1.914 0 0 0 1.636 2.871h16.214a1.914 \
     1.914 0 0 0 1.636 -2.87l-8.106 -13.536a1.914 1.914 0 0 0 -3.274 0z\"\
     /><path d=\"M12 16h.01\"/></svg>";
  s

(* cljs missing-asset-files: <details.assets-missing-files> listing the
   files waiting for an upload *)
let missing_files_details (files : string list) =
  let det = Web_dom.create_element "details" in
  Web_dom.el_set_class det "assets-missing-files";
  let sum = Web_dom.create_element "summary" in
  Web_dom.el_set_text_content sum
    (I18n.t1 "sync/missing-asset-files-count"
       (string_of_int (List.length files)));
  Web_dom.el_append_child det sum;
  let inner = Web_dom.create_element "div" in
  Web_dom.el_set_attr inner "style"
    "display:flex;flex-direction:column;gap:4px;font-size:0.875rem";
  List.iter
    (fun f ->
      let row = Web_dom.create_element "div" in
      Web_dom.el_set_attr row "style"
        "display:flex;flex-direction:row;gap:4px;align-items:center";
      Web_dom.el_append_child row (alert_triangle_svg ());
      let sp = Web_dom.create_element "span" in
      Web_dom.el_set_attr sp "style"
        "overflow:hidden;text-overflow:ellipsis;white-space:nowrap";
      Web_dom.el_set_text_content sp f;
      Web_dom.el_append_child row sp;
      Web_dom.el_append_child inner row)
    files;
  Web_dom.el_append_child det inner;
  det

(* cljs assets-progressing rows resolve block titles via <get-blocks;
   fill each title span when the worker answers *)
let enrich_asset_title (sp : Web_dom.el) (repo : string) (asset_id : string) =
  ignore
    (let open Promise_ext in
    let* w =
      Runtime.invoke2 "thread-api/get-blocks" (Wire.String repo)
        (Wire.List
           [ Wire.Map
               [ (Wire.Keyword "id", Wire.String asset_id)
               ; ( Wire.Keyword "opts"
                 , Wire.Map [ (Wire.Keyword "children?", Wire.Bool false) ] )
               ]
           ])
    in
    (match w with
     | Wire.Array items | Wire.List items ->
         List.iter
           (fun item ->
             match Wire.get item "block" with
             | Some b -> (
                 match Wire.map_get_string b "block/title" with
                 | Some t when t <> "" -> Web_dom.el_set_text_content sp t
                 | _ -> ())
             | _ -> ())
           items
     | _ -> ());
    Js.Promise.resolve ())

(* one-shot guards: the same click that opened the menu bubbles up to
   document, and the doc listeners themselves can't be unbound *)
let rtc_doc_hooked = ref false
let rtc_open_guard = ref false

let hook_rtc_doc_close () =
  if not !rtc_doc_hooked then (
    rtc_doc_hooked := true;
    Wd.on_document_event "click" (fun ev ->
        match !rtc_details_popup with
        | Some el
          when (not !rtc_open_guard) && not (el_contains el (ev_target ev))
          -> close_rtc_details ()
        | _ -> ());
    Wd.on_document_event "keydown" (fun ev ->
        if ev_key ev = "Escape" && !rtc_details_popup <> None then
          close_rtc_details ()))

let open_rtc_details () =
  close_rtc_details ();
  hook_rtc_doc_close ();
  rtc_open_guard := true;
  ignore (Wd.set_timeout (fun () -> rtc_open_guard := false) 0);
  let r = !last_rtc in
  let open_ =
    match r with
    | Some r -> Ui_services.env_online () && r.rtc_lock
    | None -> false
  in
  let menu = Wd.create_element "div" in
  Wd.el_set_class menu "ui__dropdown-menu-content";
  Wd.el_set_attr menu "style"
    "z-index:50;min-width:8rem;border-radius:6px;border:1px solid \
     hsl(var(--border));background:hsl(var(--popover));padding:4px;\
     color:hsl(var(--popover-foreground));box-shadow:0 4px 6px -1px \
     rgba(0,0,0,0.1),0 2px 4px -2px rgba(0,0,0,0.1)";
  Wd.el_set_attr menu "role" "menu";
  (match Wd.query_selector ".cp__rtc-sync-indicator .cloud" with
   | Some anchor ->
       let rect = Wd.el_bounding_rect anchor in
       let left = Float.max 8.0 (Wd.rect_right rect -. 240.0) in
       Wd.el_set_attr menu "style"
         (Printf.sprintf
            "position:fixed;left:%.0fpx;top:%.0fpx;width:240px"
            left (Wd.rect_bottom rect +. 4.0))
   | None -> ());
  let info = el_ () in
  Wd.el_set_attr info "style"
    "display:flex;flex-direction:column;gap:4px;padding:8px;color:\
      var(--lx-gray-11, hsl(var(--muted-foreground)))";
  Wd.el_append_child info
    (let e =
       el_
         ~text:
           (I18n.t
              (if Ui_services.env_online () then "sync/online"
               else "sync/offline"))
         ()
     in
     Wd.el_set_attr e "style" "font-weight:500;margin-bottom:8px";
     e);
  let p_local =
    match r with Some r -> r.rtc_pending_local | None -> 0
  and p_asset =
    match r with Some r -> r.rtc_pending_asset | None -> 0
  and p_server =
    match r with Some r -> r.rtc_pending_server | None -> 0
  in
  (* cljs asset-status-rows: missing files, remaining pending uploads,
     live upload/download transfers — each row only while positive *)
  let missing_files =
    match r with Some r -> r.rtc_missing_files | None -> []
  in
  let missing_count = List.length missing_files in
  let p_upload = max 0 (p_asset - missing_count) in
  let n_up, n_down =
    match (Runtime.model ()).Model.repo with
    | Some repo -> Asset_progress.transfer_counts repo
    | None -> (0, 0)
  in
  Web_dom.el_append_child info (pend_row "sync/pending-local-changes" p_local);
  if missing_count > 0 then
    Web_dom.el_append_child info (pend_row "sync/missing-asset-files" missing_count);
  if p_upload > 0 then
    Web_dom.el_append_child info (pend_row "sync/pending-asset-uploads" p_upload);
  if n_up > 0 then
    Web_dom.el_append_child info (pend_row "sync/assets-uploading" n_up);
  if n_down > 0 then
    Web_dom.el_append_child info (pend_row "sync/assets-downloading" n_down);
  Web_dom.el_append_child info (pend_row "sync/pending-server-changes" p_server);
  if missing_files <> [] then
    Web_dom.el_append_child info (missing_files_details missing_files);
  (* cljs assets-progressing: <details> per direction with
     percent + block title *)
  let in_flight =
    match (Runtime.model ()).Model.repo with
    | Some repo -> Asset_progress.in_flight repo
    | None -> []
  in
  if in_flight <> [] then begin
    let wrap = Web_dom.create_element "div" in
    Web_dom.el_set_class wrap "assets-sync-progress";
    Web_dom.el_set_attr wrap "style"
      "display:flex;flex-direction:column;gap:8px";
    List.iter
      (fun (dir, label_key) ->
        let rows =
          List.filter
            (fun (p : Asset_progress.t) ->
              p.ap_direction = dir)
            in_flight
        in
        if rows <> [] then begin
          let det = Web_dom.create_element "details" in
          let sum = Web_dom.create_element "summary" in
          Web_dom.el_set_text_content sum
            (I18n.t1 label_key (string_of_int (List.length rows)));
          Web_dom.el_append_child det sum;
          let inner = Web_dom.create_element "div" in
          Web_dom.el_set_attr inner "style"
    "display:flex;flex-direction:column;gap:4px;font-size:0.875rem";
          List.iter
            (fun (p : Asset_progress.t) ->
              let row = Web_dom.create_element "div" in
              Web_dom.el_set_attr row "style"
        "display:flex;flex-direction:row;gap:4px;align-items:center";
              let pct = Web_dom.create_element "span" in
              Web_dom.el_set_class pct "indicator-progress-pie";
              Web_dom.el_set_text_content pct
                (string_of_int
                   (int_of_float
                      (100.0 *. Float.of_int p.ap_loaded
                      /. Float.of_int p.ap_total))
                ^ "%");
              Web_dom.el_append_child row pct;
              let sp = Web_dom.create_element "span" in
              Web_dom.el_set_attr sp "style"
        "overflow:hidden;text-overflow:ellipsis;white-space:nowrap";
              Web_dom.el_set_text_content sp p.ap_id;
              (match (Runtime.model ()).Model.repo with
               | Some repo -> enrich_asset_title sp repo p.ap_id
               | None -> ());
              Web_dom.el_append_child row sp;
              Web_dom.el_append_child inner row)
            rows;
          Web_dom.el_append_child det inner;
          Web_dom.el_append_child wrap det
        end)
      [ ("download", "sync/assets-downloading-count")
      ; ("upload", "sync/assets-uploading-count") ];
    Web_dom.el_append_child info wrap
  end;
  (match !Rtc_flows.last_sync_ms with
   | Some ms ->
       Wd.el_append_child info
         ((let e = el_
            ~text:
              (I18n.t1 "sync/last-synced-time-label"
                 (Ui_services.time_fmt_date (Int64.to_float ms)))
            () in
          Wd.el_set_attr e "style" "font-size:0.875rem";
          e))
   | None -> ());
  (* More debug info toggle *)
  let dbg_link = Wd.create_element "a" in
  Wd.el_set_class dbg_link "fade-link";
  Wd.el_set_attr dbg_link "style" "font-size:0.875rem";
  Wd.el_set_text_content dbg_link (I18n.t "sync/more-debug-info");
  let dbg_on = ref false in
  let dbg_el = ref (Wd.create_element "div") in
  Wd.el_append_child info dbg_link;
  Wd.el_on dbg_link "click" (fun _ ->
      dbg_on := not !dbg_on;
      if !dbg_on then (
        let d = el_ () in
        let pre = Wd.create_element "pre" in
        Wd.el_set_attr pre "style" "user-select:text";
        Wd.el_set_text_content pre (rtc_debug_text r);
        Wd.el_append_child d pre;
        dbg_el := d;
        Wd.el_append_child info d)
      else Wd.el_remove !dbg_el);
  (match Wd.query_selector "body" with Some b -> Wd.el_append_child b menu | None -> ());
  (* Start sync (cljs: shown when rtc-state <> :open) *)
  if not open_ then (
    let row = el_ () in
    Wd.el_set_attr row "style" "margin-top:16px";
    let btn = Wd.create_element "button" in
    Wd.el_set_class btn
      (Settings_controls.btn_cls ~variant:`Solid ~size:`Sm ());
    Wd.el_set_attr btn "type" "button";
    Wd.el_set_text_content btn (I18n.t "sync/start-sync");
    Wd.el_on btn "click" (fun _ ->
        close_rtc_details ();
        match (Runtime.model ()).Model.repo with
        | Some repo -> Rtc_ops.start repo
        | None -> ());
    Wd.el_append_child row btn;
    Wd.el_append_child info row);
  Wd.el_append_child menu info;
  rtc_details_popup := Some menu

let toggle_rtc_details () =
  match !rtc_details_popup with
  | Some _ -> close_rtc_details ()
  | None -> open_rtc_details ()

let rtc_indicator (ms : Model.t Signal.signal) : t =
 fun ctx parent ->
  (reactive
    (fun ((repo : string option), (r : Model.rtc option)) ->
      Rtc_flows.refresh_db_rtc_uuid repo;
      last_rtc := r;
      let visible =
        (* master hides the indicator entirely when logged out —
           rtc-test mode does not lift that gate *)
        Rtc_flows.logged_in ()
        && ((Rtc_flows.rtc_group () && repo <> None
             && (!Rtc_flows.db_rtc_uuid <> None || r <> None))
            || (Ui_services.env_rtc_test_mode () && repo <> None))
      in
      if not visible then
        box ~key:"rtc-off" ~display:`none []
      else (
        let open_ =
          Ui_services.env_online ()
          && (match r with Some r -> r.rtc_lock | None -> false)
        in
        let syncing =
          open_
          && (match r with Some r -> r.rtc_pending_server > 0
              | None -> false)
        in
        let idle =
          open_
          && (match r with
             | Some r ->
                 r.rtc_pending_local = 0 && r.rtc_pending_asset = 0
                 && r.rtc_pending_server = 0
             | None -> true)
        in
        let queuing =
          match r with
          | Some r -> r.rtc_pending_local > 0 || r.rtc_pending_asset > 0
          | None -> false
        in
        let cls =
          ghost_btn_cls ()
          ^ "cloud"
          ^ (if open_ then " on" else "")
          ^ (if syncing then " syncing" else "")
          ^ (if idle then " idle" else "")
          ^ (if queuing then " queuing" else "")
        in
        (* e2e reads [data-testid="rtc-tx"]; ~accessibility_identifier
           keeps the #rtc-tx id as well *)
        box ~key:"rtc" 
          [ box ~key:"rtc-tx" ~display:`none
              ~accessibility_identifier:"rtc-tx"
              ~data_attrs:[ ("data-testid", "rtc-tx") ]
              [ (match r with
                 | Some r -> text ~key:"rtc-tx-v" ~value:(rtc_tx_text r) []
                 | None -> spacer ~key:"rtc-tx-v" []) ]
          ; row ~key:"rtc-ind" ~cross:`center ~gap:4
              ~style_class:"cp__rtc-sync-indicator"
              [ Ui_components.with_props
                  [ Ui_components.Prop.position `relative ]
                  (Ui_components.icon_button ~key:"rtc-btn" ~variant:`ghost ~size:`icon
                     ~style_class:cls ~label:"rtc sync"
                     ~icon:(`app "cloud")
                     ~on_press:(fun _ -> toggle_rtc_details ())
                     [])
              ]
          ]))
    (Logseq_el.own ctx
       (Signal.map (fun (m : Model.t) -> (m.repo, m.rtc)) ms)))
    ctx parent

(* cljs indicator.cljs downloading-detail / uploading-detail — ghost
   buttons visible while the latest rtc.log download|upload entry's
   sub-type isn't *-completed; gated on logged-in only (header.cljs) *)
let transfer_detail_widget ~downloading (ms : Model.t Signal.signal) : t
    =
 fun ctx parent ->
  (reactive
    (fun (active : bool) ->
      if not (Rtc_flows.logged_in () && active) then
        box ~key:"td-off" ~display:`none []
      else
        Ui_components.button ~key:"td" ~variant:`ghost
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
          ms)))
    ctx parent

(* cljs header.cljs local-graph-sync-button — cloud ghost button that
   uploads the open local graph to the sync server. Visible when the
   current repo is a local (non-remote, non-rtc) graph and the user is
   logged in + rtc-group. The rtc-graph-uuid lookup is async, same as
   cljs use-db-rtc-uuid (the button can flash on a remote graph until
   the uuid resolves — cljs has the same window) *)
let local_graph_sync_button (ms : Model.t Signal.signal) : t =
 fun ctx parent ->
  let auth = Rtc_flows.auth_signal ~scheduler:ctx.Lui_ui.ui_scheduler in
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
          ms auth)))
    ctx parent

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
let left_menu_button ?(key = "left-menu-btn") () =
  icon_btn ~key ~id:"left-menu" ~shortcut_id:"ui/toggle-left-sidebar"
    ~cls:(ghost_btn_cls ())
    ~icon:"menu-2" ~tip:(I18n.t "header/toggle-left-sidebar")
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
              Web_dom.dispatch_custom "ls:navigate" Js.Json.null)
            ())
    ms (Signal.value sidebar.Sidebar_state.home_page)

(* cljs header.cljs: (when (util/electron?) (back-and-forward)).
   Native always mounts the pair; browser web must not. *)
let back_and_forward () =
  row ~key:"nav-hist" ~cross:`center
    [ icon_btn ~key:"nav-back" ~id:"" ~shortcut_id:"go/backward"
        ~cls:(ghost_btn_cls ~tail:"navigation nav-left" ())
        ~icon:"arrow-left" ~tip:(I18n.t "header/go-back")
        ~on_click:(fun _ -> Ui_services.nav_back ()) ()
    ; icon_btn ~key:"nav-fwd" ~id:"" ~shortcut_id:"go/forward"
        ~cls:(ghost_btn_cls ~tail:"navigation nav-right" ())
        ~icon:"arrow-right" ~tip:(I18n.t "header/go-forward")
        ~on_click:(fun _ -> Ui_services.nav_forward ()) ()
    ]

let back_and_forward_if_electron () =
  if Daemon_client.is_electron () then back_and_forward ()
  else Logseq_el.nothing

(* cljs open-right-sidebar! seeds a "contents" item when the sidebar
   is empty (state/sidebar-add-content-when-open!) *)
let right_toggle_button ms =
  Ui_components.header_right_sidebar_toggle
  (icon_btn ~key:"rs-toggle" ~id:"" ~shortcut_id:"ui/toggle-right-sidebar"
    ~cls:(ghost_btn_cls ~tail:"toggle-right-sidebar" ())
    ~icon:"layout-sidebar-right"
    ~tip:(I18n.t "command.ui/toggle-right-sidebar") ~tip_side:"left"
    ~on_click:(fun _ ->
      Runtime.send Action.Toggle_right_sidebar;
      Sidebar_state.ensure_contents (Sidebar_state.ensure ms))
    ())

let recent_controls_visible (model : Model.t) =
  Rtc_flows.logged_in () && Rtc_flows.rtc_group ()
  && (match List.find_opt (fun (name, _, _, _) ->
       model.repo = Some (Graph.full_graph_name name)) !Graphs_ops.remote_graphs with
    | None -> false
    | Some (_, remote_uuid, _, _) ->
        !Rtc_flows.db_rtc_uuid <> None
        || (match model.rtc with
            | Some rtc -> rtc.rtc_graph_uuid = Some remote_uuid
                && remote_uuid <> ""
            | None -> false))

let recent_slider (ms : Model.t Signal.signal) : t = fun ctx parent ->
  Settings_state.ensure ctx;
  let preferences = Signal.value (Settings_state.state ()) in
  let refresh () = Settings_state.refresh_recent (Lazy_children.all_mounted_uuids ctx) in
  (if_ ~test:(reactive (fun state model ->
      Rtc_flows.refresh_db_rtc_uuid model.Model.repo;
      state.Settings_state.highlight_recent && recent_controls_visible model) preferences ms)
    (fun context parent ->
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
          ~on_press:(fun _ -> Settings_state.toggle_recent ()) [] ])) context parent)) ctx parent

let document_mode_button : t = fun ctx parent ->
  Settings_state.ensure ctx;
  let preferences = Signal.value (Settings_state.state ()) in
  (if_ ~test:(reactive (fun _ -> Settings_state.document_mode ()) preferences)
    (Ui_components.button ~key:"document-mode" ~variant:`secondary ~size:`sm ~text:"D"
      ~label:(I18n.t "editor.document-mode/title")
      ~data_attrs:["data-tooltip", String.concat "\n"
        [I18n.t "editor.document-mode/title";
         I18n.tf "editor.document-mode/new-block-hint" [Keymap_data.tooltip_keys "editor/new-line"];
         I18n.tf "editor.document-mode/toggle-desc" [Keymap_data.tooltip_keys "ui/toggle-document-mode"]]]
      ~on_press:(fun _ -> Settings_state.toggle_document_mode ()) [])) ctx parent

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
    ~height:48 ~min_height:48
    ~data_attrs:[ ("style", "line-height:1;white-space:nowrap") ]
    [ (* the menu/search controls live in the fixed leading_overlay so
         they never move while the sidebar animates (cljs keeps them in
         its full-width header); this spacer reserves their 80x48 box *)
      spacer ~key:"head-leading" ~width:80 ~height:48 ~min_height:48 []
    ; Ui_components.with_props [ Ui_components.Prop.padding_right 6 ]
      (row ~key:"head-r" ~grow:1. ~min_width:0 ~main:`space_between ~cross:`center
        ~gap:8 ~style_class:"r"
        [ Ui_components.with_props [ Ui_components.Prop.overflow `hidden ]
          (row ~key:"head-crumb" ~grow:1. ~min_width:0
            [ reactive
                ~equal:(fun (a : Model.t) (b : Model.t) ->
                  (* only the zoomed-block trail renders here *)
                  Option.map
                    (fun (p : Model.page) ->
                      List.map
                        (fun (pb : Model.block) -> pb.Model.block_uuid)
                        p.Model.page_parents)
                    a.Model.route_page
                  = Option.map
                      (fun (p : Model.page) ->
                        List.map
                          (fun (pb : Model.block) -> pb.Model.block_uuid)
                          p.Model.page_parents)
                      b.Model.route_page)
                (fun (m : Model.t) ->
                  (* cljs header.cljs ready-block-breadcrumb: the header
                     trail only renders for a uuid-routed PAGE entity
                     with a :block/parent — name routes, zoomed blocks
                     and block (object) routes render nothing *)
                  match m.Model.route, m.Model.route_page with
                  | Model.Page name, Some p
                    when Wire.is_uuid_string name
                         && p.Model.page_parents <> []
                         && not (Page.is_block_route p) ->
                      let item key ~href ~text =
                        link ~key ~style_class:"breadcrumb-item"
                          ~url:href ~target:`self_ ~text []
                      in
                      row ~key:"head-bc" ~style_class:"breadcrumb" ~cross:`center ~min_width:0
                        (List.mapi
                           (fun i (pb : Model.block) ->
                             item
                               ("hbc-" ^ string_of_int i)
                               ~href:
                                 ("#/block/"
                                 ^ Option.value pb.Model.block_uuid
                                     ~default:"")
                               ~text:pb.Model.block_title)
                           p.Model.page_parents
                        @ [ item "hbc-cur"
                              ~href:
                                ("#/block/"
                                ^ Option.value p.Model.page_uuid
                                    ~default:"")
                              ~text:p.Model.page_title ])
                  | _ -> spacer ~key:"head-bc-empty" [])
                ms ])
        ; row ~key:"head-acts" ~cross:`center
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
            ; (* cljs header.cljs hook-ui-items :toolbar renders
                 .ui-items-container only when a plugin actually
                 contributes a toolbar item *)
              Left_sidebar_view.plugins_toolbar ms
            ; (* cljs: (when (util/electron?) (back-and-forward)) *)
              back_and_forward_if_electron ()
            ; dots_button; right_toggle_button ms ]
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
          ~value:(reactive (fun (m : Model.t) -> if m.right_sidebar_open then 320 else 0) ms)
        (Ui_parts.int_prop Lui_protocol.MaxWidth
          ~value:(reactive (fun viewport -> int_of_float (viewport *. Sidebar_state.right_fraction_max))
            (Signal.value (Sidebar_state.ensure ms).Sidebar_state.viewport_w))
        (box ~key:"right-sidebar" ~accessibility_identifier:"right-sidebar"
          ~inert:(reactive (fun (m : Model.t) -> not m.right_sidebar_open) ms)
          ~style_class:"cp__right-sidebar closed"
          ~data_attrs:[ ("style", "container-type:inline-size") ]
          [ Right_sidebar_view.render ms ]))))

(* left_sidebar.cljs:570 — div#left-sidebar.cp__sidebar-left-layout
   holds .left-sidebar-inner (contents) + .shade-mask. The element is
   the docked split's first pane >=640px and a fixed overlay below;
   the split kind's divider replaced the hand-rolled resizer. The
   sidebar's own top row hosts the toggle + search buttons while
   docked-open (the header only mounts its copies when closed). *)
let left_sidebar (ms : Model.t Signal.signal) (st : Sidebar_state.t) =
  Ui_parts.class_signal ms
    (fun (m : Model.t) ->
      "cp__sidebar-left-layout"
      ^ if m.left_sidebar_open then " is-open" else "")
    (Ui_parts.int_prop Lui_protocol.MinWidth
       ~value:(reactive (fun (m : Model.t) viewport ->
         if Sidebar_state.left_docked m.left_sidebar_open viewport then Sidebar_state.left_width_min else 0)
         ms (Signal.value st.Sidebar_state.viewport_w))
     (Ui_parts.int_prop Lui_protocol.MaxWidth
       ~value:(reactive (fun viewport ->
         if viewport>=640. then Sidebar_state.left_width_max else int_of_float viewport)
         (Signal.value st.Sidebar_state.viewport_w))
     (Ui_components.with_props [ Ui_components.Prop.height_viewport 1. ]
     (box ~key:"left-sidebar" ~accessibility_identifier:"left-sidebar"
       ~inert:(reactive (fun (m : Model.t) -> not m.left_sidebar_open) ms)
       ~min_height:0 ~style_class:"cp__sidebar-left-layout"
       [ row ~key:"ls-dock" ~container_relative_frame:`both ~min_height:0 ~cross:`stretch
         [ Ui_components.with_props
           [Ui_components.Prop.position `relative;Ui_components.Prop.overflow `auto;
            Ui_components.Prop.z_index 3]
           (column ~key:"ls-inner" ~grow:1. ~min_height:0
              ~min_width:(reactive Sidebar_state.left_inner_width
                (Signal.value st.Sidebar_state.left_width) (Signal.value st.Sidebar_state.viewport_w))
              ~max_width:(reactive Sidebar_state.left_inner_width
                (Signal.value st.Sidebar_state.left_width) (Signal.value st.Sidebar_state.viewport_w))
              ~background:"var(--left-sidebar-bg-color)"
              ~style_class:"left-sidebar-inner as-container"
              [ row ~key:"ls-top" ~height:48 ~min_height:48 ~cross:`center
                  ~style_class:"left-sidebar-top"
                  [ spacer ~key:"sidebar-leading" [] ]
              ; Ui_components.with_props [Ui_components.Prop.position `relative]
                  (column ~key:"ls-wrap" ~grow:1. ~min_height:0 ~margin_top:4
                    ~style_class:"wrap"
                    [ column ~key:"ls-head" ~gap:4 ~margin_bottom:4
                        ~style_class:"sidebar-header-container"
                        [ Left_sidebar_view.graphs_selector st ms
                        ; Left_sidebar_view.nav_group ms st ]
                    ; Left_sidebar_view.contents ms ]) ])
       ; box ~key:"ls-border" ~width:1
           ~background:"var(--lx-gray-03, var(--ls-tertiary-background-color))" [] ]
       ; Ui_parts.pressable
           ~on_press:(fun _ -> Runtime.send Action.Toggle_left_sidebar)
           (box ~key:"shade" ~style_class:"shade-mask" []) ]))))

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
        else left_sidebar ms st)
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
            (fun (m : Model.t) fraction ->
              Fraction (if m.Model.right_sidebar_open then 1. -. fraction else 1.))
            ms (Signal.value st.Sidebar_state.right_fraction))
       ~motion:{duration_ms=150; easing=`standard; origin=None}
       ~on_resize:(Sidebar_state.on_right_split_resize st)
       first second)

let main_content (ms : Model.t Signal.signal) : t =
 fun ctx parent ->
  let outline = Outline_viewport_state.ensure ctx ms in
  let all_pages =
    Signal.map (fun (m : Model.t) -> m.route = Model.All_pages) ms
    |> Signal.own_signal ctx.Lui_ui.ui_scope
  in
  (Ui_parts.class_signal ms
    (fun (m : Model.t) ->
      if m.left_sidebar_open then " is-left-sidebar-open" else "")
    (row ~key:"main-container" ~accessibility_identifier:"main-container"
       ~grow:1.
       [ scroll ~key:"main-content"
              ?virtual_owner:(Outline_viewport_state.owner outline)
              ~accessibility_identifier:"main-content-container"
              ~orientation:`vertical ~grow:1.
              ~style_class:"scrollbar-spacing"
              ~data_attrs:
                [ ("style", "position:relative")
                ; (* cljs margin-less was the :graph route only, which
                     this app does not have *)
                  ("data-is-margin-less-pages", "false") ]
              ~data_attrs_signal:(Signal.map (fun all_pages ->
                [ "data-all-pages", string_of_bool all_pages ]) all_pages)
              [ (* cljs container.cljs: #main-content-container centers
                   the max-width column via flex justify-center — for
                   the grid-backed scroll kind the column's
                   margin-inline:auto rule in lui-core.css does the
                   centering *)
             column ~key:"main-inner" ~grow:1.
                  ~style_class:"cp__sidebar-main-content"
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
                                | _ -> false) )
                         ])
                       ms)
                  [ Ui_parts.class_signal ms
                      (fun (m : Model.t) ->
                        (* cljs container.cljs: div.mx-auto.pb-24 around
                           main-content — the graphs view also mounts its
                           host under this .mx-auto; home/margin-less
                           routes keep the flush variant *)
                        match m.route with
                        | Model.Journals | Model.Home ->
                            "cp__content-wrap cp__content-wrap--flush"
                        | _ -> "cp__content-wrap")
                      (box ~key:"content-wrap"
                         ~data_attrs_signal:
                           (Signal.map
                              (fun (m : Model.t) ->
                                (* cljs div.mx-auto centers the
                                   content column on margin-less
                                   routes *)
                                match m.route with
                                | Model.Journals | Model.Home -> []
                                | _ ->
                                    [ ( "style"
                                      , "margin-left:auto;margin-right:auto" )
                                    ])
                              ms)
                         [ Page.region ms
                         ; (* pb-24 scroll breathing room as a typed
                              spacer — keeps the host/backend-agnostic
                              bottom gap without a stylesheet rule *)
                           if_ ~test:(Signal.map not all_pages)
                             (box ~key:"cw-pad" ~height:96 [])
                         ])
                  ]
           ]
       ])) ctx parent

(* Overlay layer — cmdk palette, popups (autocomplete/slash/context
   menus), dialogs and toasts mount here (single shared container;
   the keyed wrapper keeps these dynamic segments off #app-container's
   child list so nav-time reconciles can't tear down a freshly
   mounted overlay mid-batch). cljs mounts them via portals, which
   are their own container nodes anyway. *)
let overlays (ms : Model.t Signal.signal) =
  Ui_components.overlay_typography (
  if Ui_services.env_publishing () then
    Ui_parts.viewport_cover
      (box ~style_class:"cp__overlays" [ Cmdk_view.render ~services:(Cmdk_host.services ()) ms; Toasts_view.render ms ])
  else
    Ui_parts.viewport_cover
      (box ~key:"overlays" ~style_class:"cp__overlays"
        [ Cmdk_view.render ~services:(Cmdk_host.services ()) ms
    ; Popups_view.render ms
    ; Left_sidebar_view.menus ms
    ; Dialogs_view.render ms
    ; Cards_view.render ms
    ; Toasts_view.render ms
    ; Properties_view.overlays
    ; Views_popup.layer
    ; reactive
        ~equal:(fun (a : Model.t) (b : Model.t) ->
          (* the menu reads only page scalars — comparing them skips the
             per-publish deep [=] on the whole route page record *)
          a.page_menu = b.page_menu && a.confirm = b.confirm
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
        ]))

let help_menu_popup ~open_handbook : t =
 fun context parent ->
  let close () = Runtime.send Action.Help_toggle; Runtime.flush () in
  Right_sidebar_view.help_menu ~close
    ~open_handbook ~open_bug_report:(fun () -> Ui_services.nav_set_hash "#/bug-report") () context parent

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
 fun context parent ->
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
  ) context parent

(* cljs container.cljs: the wrapper's state classes all have CSS
   consumers — :not(.ls-left-sidebar-open) collapses .cp__header > .l's
   sidebar-width reservation, .ls-wide-mode widens the content column,
   .ls-hl-colored restyles pdf block highlights. The storage-backed
   flags are re-read on each publish so the live DOM toggles in
   Settings_state (wide-mode) and Pdf_state (hl-colored) stay in sync. *)

(* cljs keeps the menu/search controls in its full-width header, so they
   never move while the left sidebar slides underneath. LUI's header lives
   inside the right split pane, so the controls mount as a fixed overlay
   instead: pixel-identical in both end states (80x48 at the top-left
   corner) and stable throughout the width animation. *)
let leading_overlay : t =
 fun ctx parent ->
  (* the buttons resolve their shortcut tooltips at construction time,
     so the element must build lazily at render, not at module init *)
  (Ui_components.with_props
    [ Ui_components.Prop.position `fixed
    ; Ui_components.Prop.inset_top 0.
    ; Ui_components.Prop.inset_left 0.
    ; Ui_components.Prop.z_index 30 ]
    (row ~key:"leading-overlay" ~height:48 ~min_height:48 ~cross:`center
       ~padding_horizontal:8
       [ left_menu_button (); search_button () ])) ctx parent

let shell (ms : Model.t Signal.signal) : t =
  let st = Sidebar_state.ensure ms in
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
    (Ui_components.with_props [Ui_components.Prop.height_viewport 1.]
     (stack ~key:"wrapper" ~accessibility_identifier:"app-container-wrapper"
       ~min_height:0
       ~style_class:"theme-container-inner"
       [ skip_to_main
    ; row ~key:"app" ~accessibility_identifier:"app-container" ~grow:1. ~min_height:0
        [ right_split ms st
            (left_split ms st
               (Ui_parts.prop_signal Lui_protocol.Overflow ms
                  (fun (m : Model.t) ->
                    (* cljs container.cljs: overflow-hidden while RIGHT
                       sidebar is open *)
                    if m.right_sidebar_open then "hidden" else "visible")
                  (Ui_components.with_props
                     [ Ui_components.Prop.height_viewport 1.
                     ; Ui_components.Prop.position `relative ]
                     (column ~key:"left-container"
                        ~accessibility_identifier:"left-container"
                        ~grow:1.
                        [ header ms; main_content ms ]))))
            (right_sidebar ms)
        ; box ~key:"asc" ~accessibility_identifier:"app-single-container"
            []
        ]
    ; (if Ui_services.env_publishing () then Logseq_el.nothing
       else leading_overlay)
    ; overlays ms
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
