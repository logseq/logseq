(* Right sidebar contents — mirrors components/right_sidebar.cljs DOM
   contract (docs/e2e-contract.md §3.3):

   button.toggle-right-sidebar  (floating; header is chrome.ml's — kept
     inside this region so the class stays clickable while closed)
   .cp__right-sidebar.open      (wrapper in chrome.ml; only renders
     .cp__right-sidebar-inner when open)
     .resizer
     .cp__right-sidebar-inner#right-sidebar-container
       .cp__right-sidebar-scrollable
         .cp__right-sidebar-topbar > .cp__right-sidebar-settings
         .sidebar-item-list > .sidebar-item.item-type-<kind>*)

open Lui_elements
module D = Logseq_el
module P = Lui_protocol

let t = Sidebar_state.t


(* Sidebar glyphs use the shared canonical registry and semantic wrapper. *)
let icon_ ?key ?(cls = "") ?(size = 16) name =
  icon ?key
    ~name:(Icons.name_ref name)
    ~point_size:size
    ~style_class:("ui__icon" ^ if cls = "" then "" else " " ^ cls)
    []

(* .toggle-right-sidebar now lives in chrome.ml's header .r, matching
   cljs header.cljs layout. *)

(* ---------- topbar ---------- *)

let topbar_btn key label on_click =
  Ui_components.with_props
    [ Ui_components.Prop.font_weight 400
    ; Ui_components.Prop.hover_background
        "var(--lx-gray-03, var(--ls-tertiary-background-color, var(--rx-gray-03)))"
    ; Ui_components.Prop.hover_foreground "inherit"
    ]
  (Ui_components.button ~variant:`ghost ~key:("tb-" ^ key) ~text:label
    ~height:32 ~padding_horizontal:10 ~padding_vertical:4 ~corner_radius:6
    ~background:"var(--ls-secondary-background-color)"
    ~on_press:(fun _ -> on_click ()) [])

let topbar st =
  Lui_elements.scoped (fun ctx ->
    (Ui_components.with_props
    [ Ui_components.Prop.inset_top 0.
    ; Ui_components.Prop.inset_left 0.
    ; Ui_components.Prop.inset_right 0.
    ; Ui_components.Prop.z_index 999
    ; Ui_components.Prop.user_select `none ]
    (row ~key:"rs-topbar" ~main:`space_between ~cross:`center
       ~data_attrs_signal:
         (Signal.constant ctx.Lui_ui.ui_scheduler
            [ ( "style"
              , "position:sticky;top:0;-webkit-app-region:drag" )
            ; ("data-window-titlebar", "true") ])
       ~height:48 ~padding_horizontal:4
       ~background:
         "var(--ls-right-sidebar-topbar-color, var(--lx-gray-02, \
          var(--ls-secondary-background-color, #d8e1e8)))"
       ~style_class:"cp__right-sidebar-topbar"
       [ row ~key:"rs-settings" ~gap:4
           ~style_class:"cp__right-sidebar-settings hide-scrollbar"
           ~data_attrs:[ ("style", "margin:0;overflow:auto") ]
           [ topbar_btn "contents" (t "page/contents") (fun () ->
                 Sidebar_state.open_sticky_item st "contents")
           ; topbar_btn "help" (t "nav/help") (fun () ->
                 Sidebar_state.open_sticky_item st "help")
           ]
       ])))

(* ---------- item menus ---------- *)

let menu_item st label on_click =
  Menu_item.el ~key:("mi-" ^ label)
    ~cls:"ui__dropdown-menu-item"
    ~attrs:[ ("role", "menuitem") ]
    ~label
    ~on_click:(fun () ->
      Sidebar_state.close_menu st;
      on_click ())
    ()

(* cljs right_sidebar.cljs actions-menu-content: Close / [multi] Close
   others / [multi] Close all / sep / Collapse / [multi] Collapse others /
   [multi] Collapse all / sep / Expand / [multi] Expand all /
   [page] sep + Open as page *)
let item_menu st (it : Sidebar_state.item) =
  let multi =
    List.length (Runtime.signal_get st.Sidebar_state.items) > 1
  in
  let collapsed = it.Sidebar_state.collapsed in
  (* cljs page? = type :page|:contents — block items have a page_ref
     (breadcrumb parent) but are still :block *)
  let page_ =
    it.Sidebar_state.kind = "page" || it.Sidebar_state.kind = "contents"
  in
  let sep key = Menu_item.separator ~mv:4 ~mh:0 ~key () in
  let surface children =
    let anchor = !Sidebar_state.im_anchor in
    match anchor with
    | Sidebar_state.Item_trigger ->
        popover ~key:("imenu-" ^ it.key) ~role:`menu ~min_width:128
          ~data_attrs:["data-app-menu", "true"]
          ~target:(Anchor { side = `below; source = Target ("sbi-more-" ^ it.key);
            align = `center; offset = 0.; align_offset = 0.5 })
          ~transition:Ui_components.popover_transition
          ~on_dismiss:(fun _ -> Sidebar_state.close_menu st)
          ~style_class:"ui__dropdown-menu-content" children
    | Sidebar_state.Item_rect rect ->
        popover ~key:("imenu-" ^ it.key) ~role:`menu ~min_width:128
          ~data_attrs:["data-app-menu", "true"]
          ~target:(Anchor { side = `below; source = (let x, y, width, height = rect in Rect { x; y; width; height });
            align = `center; offset = 0.; align_offset = 0. })
          ~transition:Ui_components.popover_transition
          ~on_dismiss:(fun _ -> Sidebar_state.close_menu st)
          ~style_class:"ui__dropdown-menu-content" children in
  Ui_components.menu_surface
  (surface
    (menu_item st (t "ui/close")
       (fun () -> Sidebar_state.remove_item st it.key)
     :: (if multi then
           [ menu_item st (t "sidebar.right/close-others")
               (fun () -> Sidebar_state.remove_rest st it.key)
           ; menu_item st (t "sidebar.right/close-all")
               (fun () -> Sidebar_state.clear_items st) ]
         else [])
     @ (if multi && not collapsed then [ sep "s1" ] else [])
     @ (if not collapsed then
          [ menu_item st (t "sidebar.right/collapse")
              (fun () -> Sidebar_state.set_collapsed st it.key true) ]
        else [])
     @ (if multi then
          [ menu_item st (t "sidebar.right/collapse-others")
              (fun () -> Sidebar_state.collapse_others st it.key true)
          ; menu_item st (t "sidebar.right/collapse-all")
              (fun () -> Sidebar_state.collapse_all st true) ]
        else [])
     @ (if multi && collapsed then [ sep "s2" ] else [])
     @ (if collapsed then
          [ menu_item st (t "sidebar.right/expand")
              (fun () -> Sidebar_state.set_collapsed st it.key false) ]
        else [])
     @ (if multi then
          [ menu_item st (t "sidebar.right/expand-all")
              (fun () -> Sidebar_state.collapse_all st false) ]
        else [])
     @ (if page_ then
          [ sep "s3"
          ; menu_item st (t "sidebar.right/open-as-page")
              (fun () -> Sidebar_state.open_as_page st it) ]
        else [])))

let item_menu_host st (it : Sidebar_state.item) =
  reactive
    (fun menu ->
      if menu = "item-" ^ it.Sidebar_state.key then item_menu st it
      else spacer ~key:("imenu-none-" ^ it.key) [])
    (Signal.value st.Sidebar_state.open_menu)

(* ---------- item header / breadcrumb ---------- *)

let breadcrumb ?text_overflow crumbs =
  Ui_components.with_props
    [Ui_components.Prop.opacity 0.7; Ui_components.Prop.hover_opacity 1.]
    (text ~key:"bc" ~style_class:"breadcrumb breadcrumb-item"
       ~min_width:0 ~grow:1. ~truncate:(Option.is_some text_overflow) ?text_overflow
       ~value:(String.concat " / " crumbs) [])

let search_title query =
  if Cmdk_state.query_is_blank query then t "search/blank-input" else query

let item_title ?search (it : Sidebar_state.item) =
  match it.breadcrumb, it.kind with
  | _, "block-ref" -> text ~key:"pt-block-refs" ~value:(t "reference/blocks") []
  | [], "page" ->
      let icon =
        match it.Sidebar_state.page with
        | Some page -> Icon_picker.page_icon_el ~size:14. page
        | None -> Icon_picker.icon_el ~size:14.
            (Option.value it.icon ~default:(Node_icon.tabler "file"))
      in
      let icon_els =
        [row ~key:"pt-ti" ~style_class:"icon-cp-container"
           ~cross:`center ~foreground:"inherit" [icon]]
      in
      row ~key:"pt" ~style_class:"page-title" ~cross:`center ~gap:4
        (icon_els
        @ [ Lui_elements.scoped (fun ctx ->
              text ~text_overflow:`ellipsis
                ~value:(reactive Fun.id (Editor_state.title_signal ctx it.uuid it.title)) [])
          ])
  | [], "help" ->
      row ~key:"pt-help" ~cross:`center ~gap:8
        [ icon_ "help"; text ~value:it.title [] ]
  | [], "shortcut-settings" ->
      (* cljs: (icon "command") + (t :help.shortcuts/label) *)
      row ~key:"pt-shortcuts" ~cross:`center ~gap:8
        [ icon_ "command"; text ~value:it.title [] ]
  | [], "search" ->
      let query = Cmdk_view.sidebar_title_query (Option.get search) in
      row ~key:"pt-search" ~cross:`center ~gap:8
        [ icon_ "search"
        ; text ~text_overflow:`ellipsis ~value:(reactive search_title query) [] ]
  | [], _ -> text ~key:"pt-plain" ~value:it.title []
  | crumbs, _ -> breadcrumb ~text_overflow:`ellipsis crumbs

let close_on_middle st key (detail : pointer_detail) =
  if detail.button = 1 then
      Sidebar_state.remove_item st key

let item_drag st (it : Sidebar_state.item) : t =
 Lui_elements.scoped (fun context ->
  let key = it.Sidebar_state.key in
  let gesture = ref Drag_drop.empty in
  let clear_preview () =
    if Drag_drop.preview !gesture <> None then Drag_drop.Preview.hide () in
  Signal.on_dispose context.Lui_ui.ui_scope clear_preview;
  let request = Ui_effect.request () in
  let keys () =
    List.map (fun (item : Sidebar_state.item) -> item.key)
      (Runtime.signal_get st.Sidebar_state.items) in
  let drop ~reload ~order x y =
    let ticket = Ui_effect.issue request in
    let current () = Ui_effect.is_current request ticket
      && Option.fold ~none:false ~some:Runtime.reload_origin_current reload
      && keys () = order in
    let measurements = Array.of_list (List.map (fun key ->
      Ui_services.dom_measure_rect ("sbi-" ^ key)) order) in
    Ui_effect.task ~scope:context.Lui_ui.ui_scope (Ui_task.all measurements)
      ~ok:(fun rects ->
        if current () && Array.exists (Drag_drop.contains ~x ~y) rects then begin
          let gap = ref 0 in
          Array.iter (fun (_, top, _, height) ->
            if y >= top +. height /. 2. then incr gap) rects;
          let rec source_index index = function
            | source :: _ when source = key -> index
            | _ :: rest -> source_index (index + 1) rest
            | [] -> invalid_arg "Sidebar drag source is missing" in
          let destination = !gap - (if source_index 0 order < !gap then 1 else 0) in
          Sidebar_state.move_item st key destination
        end)
      ~error:(fun error -> if current () then raise error)
  in
  (Ui_components.with_props
    [ Ui_components.Prop.cursor `pointer; Ui_components.Prop.user_select `none
    ; Ui_components.Prop.padding_left 2; Ui_components.Prop.padding_right 4 ]
    (box ~key:("drag-" ^ key) ~accessibility_identifier:("sidebar-panel-drag-" ^ key)
      ~width:22 ~min_width:22 ~height:32 ~pointer_capture:true
      ~on_pointer_down:(function
        | detail when detail.button = 0 ->
            ignore (Ui_effect.issue request);
            clear_preview ();
            gesture := Drag_drop.arm ~context:()
              ~source:(Runtime.capture_reload_origin (), keys ()) ~x:detail.x ~y:detail.y
        | _ -> ())
      ~on_pointer_move:(fun detail ->
        let x = detail.x and y = detail.y in
        gesture := Drag_drop.move ~distance:5. ~context:() ~x ~y ~target:(Some ()) !gesture;
        if Drag_drop.preview !gesture <> None then
          Drag_drop.Preview.show ~label:it.title ~x ~y)
      ~on_pointer_up:(fun detail ->
        close_on_middle st key detail;
        if detail.button = 0 then begin
          let started = Drag_drop.source !gesture <> None in
          clear_preview ();
          let next, result = Drag_drop.release ~context:() ~target:(Some ()) !gesture in
          gesture := next;
          match result with
          | Some ((reload, order), ()) -> drop ~reload ~order detail.x detail.y
          | None when started -> Sidebar_state.toggle_collapsed st key
          | None -> ()
        end)
      ~on_pointer_cancel:(fun _ ->
        clear_preview ();
        gesture := Drag_drop.cancel !gesture;
        ignore (Ui_effect.issue request))
      [ Ui_components.with_props
          [ Ui_components.Prop.opacity 0.5; Ui_components.Prop.hover_opacity 1. ]
          (row ~key:("arrow-" ^ key) ~height:32 ~main:`center ~cross:`center
          ~style_class:
            (if it.Sidebar_state.collapsed then "rotating-arrow collapsed"
             else "rotating-arrow not-collapsed")
          [ Lui_elements.icon ~key:("arw-" ^ key)
              ~name:(`app
                (if Ui_services.env_css_transform_icons ()
                   || it.Sidebar_state.collapsed
                 then "rotating-arrow"
                 else "rotating-arrow-clockwise"))
              ~point_size:16
              ~foreground:"var(--ls-primary-text-color)"
              ~transition:"transform 100ms ease-in" [] ]) ])))

let panel_action_button ~key ~icon ~label ?accessibility_identifier ?style_class
    ~on_pointer_up ~on_press () =
  let style = Slot_style.make
      ~hover_background:"var(--ls-sidebar-panel-action-hover-background, hsl(var(--secondary) / 0.7))" () in
  if not (Ui_services.env_native_block_controls ()) then
    Ui_components.icon_button ~key ~style ~variant:`ghost ~size:`icon ~icon:(Icons.name_ref icon)
      ~main:`center ~cross:`center ~label ?accessibility_identifier ?style_class
      ~width:32 ~height:32 ~padding:0 ~foreground:"hsl(var(--muted-foreground))"
      ~on_pointer_up ~on_press []
  else
    Lui_elements.scoped (fun ctx ->
      let button_hovered = Signal.state ctx.Lui_ui.ui_scheduler false in
      let icon_hovered = Signal.state ctx.Lui_ui.ui_scheduler false in
      (* The 18px icon has its own hover feedback inside the 32px button. *)
      let glyph = Lui_elements.icon ~name:(Icons.name_ref icon)
          ~point_size:18 ~width:18 ~height:18
          ~foreground:(reactive (fun button_hovered icon_hovered ->
            if icon_hovered then
              "var(--ls-sidebar-panel-icon-hover-foreground, hsl(var(--secondary-foreground)))"
            else if button_hovered then
              "var(--ls-sidebar-panel-action-hover-foreground, hsl(var(--secondary-foreground)))"
            else
              "var(--ls-sidebar-panel-action-foreground, hsl(var(--muted-foreground)))")
            (Signal.value button_hovered) (Signal.value icon_hovered))
          ~on_pointer_enter:(fun () -> Signal.set icon_hovered true)
          ~on_pointer_leave:(fun () -> Signal.set icon_hovered false) [] in
      Ui_components.button ~text:"" ~label ~style ~key ~variant:`ghost ~main:`center ~cross:`center
        ?accessibility_identifier ?style_class ~width:32 ~height:32 ~padding:0
        ~on_pointer_enter:(fun _ -> Signal.set button_hovered true)
        ~on_pointer_leave:(fun _ -> Signal.set button_hovered false)
        ~on_pointer_up ~on_press [glyph])

let item_header ?search st idx (it : Sidebar_state.item) =
  let n = string_of_int idx in
  let background =
    match it.kind, it.collapsed with
    | "block", true -> "var(--ls-tertiary-background-color)"
    | "block", false ->
        "linear-gradient(0deg, var(--ls-secondary-background-color), var(--ls-tertiary-background-color))"
    | _ -> "var(--color-level-2)"
  in
  let title =
    let key = "ht-" ^ it.key in
    match it.breadcrumb, it.kind with
    | [], "contents" ->
        (* Center the full title row in the button. Its hit area follows
           the browser's 20px line box. *)
        row ~key ~grow:1. ~cross:`center ~gap:8 ~min_height:20
          [ icon_ "list-details"; text ~value:(t "page/contents") [] ]
    | _ -> row ~key ~grow:1. ~min_width:0 ~cross:`center [ item_title ?search it ]
  in
  Ui_components.with_props [Ui_components.Prop.padding_left 8]
    (row ~key:("hd-" ^ it.key) ~main:`space_between ~cross:`center
    ~height:32 ~min_height:32 ~corner_radius:6
    ~background
    ~style_class:"sidebar-item-header color-level"
    ~on_pointer_up:(close_on_middle st it.key)
    [ item_drag st it
    ; Ui_components.with_props
        [ Ui_components.Prop.padding_left 4
        ; Ui_components.Prop.padding_right 8
        ; Ui_components.Prop.hover_background "transparent"
        ; Ui_components.Prop.hover_foreground "inherit"
        ; Ui_components.Prop.pressed_opacity 1.
        ]
        (Ui_components.button ~text:"" ~key:("hdr-" ^ it.key) ~variant:`ghost ~grow:1. ~min_width:0
        ~height:32
        (* page/block sidebar items can carry an empty title — a button
           with neither text nor accessibility label is rejected and
           kills the whole mount batch *)
        ~label:(if it.kind = "search" then search_title it.title
                else if it.title = "" then t "ui/untitled" else it.title)
        ~accessibility_identifier:("sidebar-panel-header-" ^ n)
        ~on_pointer_up:(close_on_middle st it.key)
        ~on_navigate:(function
          | Key { key = key; shift = true } ->
              let destination = match key with
                | "ArrowUp" -> Some (idx - 1)
                | "ArrowDown" -> Some (idx + 1)
                | "Home" -> Some 0
                | "End" -> Some (List.length (Runtime.signal_get st.Sidebar_state.items) - 1)
                | _ -> None
              in
              Option.iter (Sidebar_state.move_item st it.key) destination
          | _ -> ())
        ~on_press:(fun _ -> Sidebar_state.toggle_collapsed st it.key)
        [ title ])
    ; row ~key:("ia-" ^ it.key) ~cross:`center
        ~style_class:"item-actions"
        [ panel_action_button ~key:("more-" ^ it.key) ~icon:"dots"
            ~label:(t "sidebar.right/more")
            ~accessibility_identifier:("sbi-more-" ^ it.key)
            ~on_pointer_up:(close_on_middle st it.key)
            ~style_class:"sidebar-item-more"
            ~on_press:(fun _ -> Sidebar_state.toggle_item_menu st it.key)
            ()
        ; panel_action_button ~key:("close-" ^ it.key) ~icon:"x"
            ~label:(t "ui/close")
            ~on_pointer_up:(close_on_middle st it.key)
            ~on_press:(fun _ -> Sidebar_state.remove_item st it.key)
            () ]
    ])

(* cljs onboarding.cljs help pane: .help.cp__sidebar-help-docs is a
   flat sequence of p.mt-4.mb-1 > b section titles and ul lists of
   li > a rows (circle markers). Links point at external docs; the
   first li is an action opening the shortcut-settings pane. *)
let help_pane st =
  let list_item ~key children =
    let item children = box ~key ~style_class:"ls-hp-item" children in
    match Sys.backend_type with
    | Native | Bytecode ->
        (* Match the browser's centered stroke inside the 7px marker box. *)
        let marker =
          Ui_components.with_props
            [ Ui_components.Prop.position `absolute
            ; Ui_components.Prop.inset_left (-18.)
            ; Ui_components.Prop.inset_top 10. ]
            (box ~key:"marker" ~width:7 ~height:7 ~inert:true
               [ icon ~name:Icons.help_list_marker_icon ~point_size:7
                   ~foreground:"var(--lx-gray-12, var(--ls-primary-text-color))" [] ])
        in
        Ui_components.with_props [ Ui_components.Prop.position `relative ]
          (item (marker :: children))
    | Other _ -> item children
  in
  let ext_item ~key label url =
    list_item ~key
      [ link ~url ~target:`blank ~text:label [] ]
  in
  let icon_item ~key label ic =
    list_item ~key
      [ Ui_components.with_props
          [ Ui_components.Prop.font_size "16px"
          ; Ui_components.Prop.line_height "24px"
          ; Ui_components.Prop.font_weight 400 ]
        (Ui_components.button ~text:"" ~variant:`ghost ~label ~style_class:"ls-hp-iconrow"
          ~height:24 ~padding:0 ~main:`start ~cross:`center ~gap:4
          ~foreground:"var(--lx-accent-11, var(--ls-link-text-color))"
          ~data_attrs:[ ("style", "cursor:pointer") ]
          ~on_press:(fun _ ->
            Sidebar_state.open_sticky_item st "shortcut-settings")
          [ text ~value:label ~font_size:"16px" ~line_height:"24px" []
          ; icon_ ~size:18 ic ])
      ]
  in
  let icon_ext_item ~key label ic url =
    list_item ~key
      [ link ~url ~target:`blank
          [ row ~cross:`center ~gap:4
              [ text ~value:label []
              ; icon_ ~size:18 ic ] ] ]
  in
  let section key title items =
    column ~key ~gap:4
      [ text ~key:"title" ~style_class:"ls-hp-title"
          ~font_size:"16px" ~line_height:"24px" ~font_weight:700
          ~foreground:"var(--ls-primary-text-color)" ~value:title []
      ; column ~key:"links" ~gap:4 ~margin_left:19
          ~style_class:"ls-hp-list" items ]
  in
  Ui_components.with_props [ Ui_components.Prop.padding_top 16 ]
  (column ~key:"help-docs" ~gap:16 ~margin_left:8
    ~style_class:"help cp__sidebar-help-docs"
    [ section "usage" (t "help/usage-title")
       [ icon_item ~key:"li-shortcuts" (t "help.shortcuts/label")
           "command"
       ; ext_item ~key:"li-docs" (t "help/docs")
           "https://docs.logseq.com/"
       ; ext_item ~key:"li-start" (t "help/start")
           "https://docs.logseq.com/#/page/tutorial"
       ; ext_item ~key:"li-faq" "FAQ"
           "https://docs.logseq.com/#/page/faq" ]
    ; section "community" (t "help/community-title")
        [ ext_item ~key:"li-awesome" (t "help/awesome-logseq")
            "https://github.com/logseq/awesome-logseq"
        ; ext_item ~key:"li-blog" (t "help/blog") "https://blog.logseq.com"
        ; icon_ext_item ~key:"li-forum" (t "help/forum-community")
            "message-circle" "https://discuss.logseq.com" ]
    ; section "development" (t "help/development-title")
        [ ext_item ~key:"li-roadmap" (t "help/roadmap")
            "https://discuss.logseq.com/t/logseq-product-roadmap/34267"
        ; ext_item ~key:"li-bug" (t "help/bug")
            "https://github.com/logseq/db-test/issues/new?labels=from:in-app&template=bug_report.yaml"
        ; ext_item ~key:"li-feature" (t "help/feature")
            "https://discuss.logseq.com/c/feedback/feature-requests/"
        ; ext_item ~key:"li-changelog" (t "help/changelog")
            "https://docs.logseq.com/#/page/changelog" ]
    ; section "about" (t "help/about-title")
        [ ext_item ~key:"li-about" (t "help/about")
            "https://blog.logseq.com/about/" ]
    ; section "terms" (t "help/terms-title")
        [ ext_item ~key:"li-privacy" (t "help/privacy")
            "https://blog.logseq.com/privacy-policy/"
        ; ext_item ~key:"li-terms" (t "help/terms")
            "https://blog.logseq.com/terms/" ] ])

(* Both shells use one retained trigger and the same menu geometry. *)
let help_trigger ~on_press () =
  let background="var(--lx-gray-02, var(--ls-secondary-background-color))" in
  Ui_components.with_props
    [Ui_components.Prop.opacity 0.7;Ui_components.Prop.hover_opacity 1.;
     Ui_components.Prop.font_weight 700;
     Ui_components.Prop.hover_background background;
     Ui_components.Prop.hover_foreground "hsl(var(--foreground))";
     Ui_components.Prop.pressed_opacity 1.]
    (Ui_components.button ~text:"" ~key:"help" ~variant:`ghost ~label:(t "help/toggle-menu")
      ~data_attrs:["data-tooltip", t "help.shortcuts/desc"]
      ~accessibility_identifier:"help-menu-trigger" ~style_class:"cp__sidebar-help-btn"
      ~width:32 ~height:32 ~min_width:32 ~min_height:32 ~padding:0 ~gap:0
      ~main:`center ~cross:`center ~corner_radius:16 ~background
      ~foreground:"hsl(var(--foreground))"
      ~on_press:(fun _ -> on_press ())
      [icon_ ~size:30 "help-small"])

let help_menu ~close ~open_handbook ~open_bug_report () =
  let item key title icon_name action =
    Ui_components.with_props
      [Ui_components.Prop.font_size "16px";Ui_components.Prop.line_height "24px";
       Ui_components.Prop.font_weight 400;Ui_components.Prop.foreground "var(--ls-primary-text-color)";
       Ui_components.Prop.hover_background "var(--ls-tertiary-background-color, var(--rx-gray-05))"]
      (Ui_components.button ~text:"" ~key ~variant:`ghost ~label:title
        ~height:32 ~min_height:32 ~corner_radius:0 ~min_width:0
        ~padding_horizontal:16 ~padding_vertical:4 ~main:`start ~cross:`center ~gap:8
        ~on_press:(fun _ -> close ();action ())
        [row ~opacity:0.4 [Icons.icon ~size:20. icon_name];text ~value:title []]) in
  let external_item key label icon_name url =
    item key (t label) icon_name (fun () -> Ui_services.env_open_url url) in
  let separator key=divider ~key ~height:1 ~margin_vertical:8
    ~background:"hsl(var(--border))" [] in
  Ui_components.with_props
    [Ui_components.Prop.shadow "0 1px 3px 0 rgb(0 0 0 / 0.1), 0 1px 2px -1px rgb(0 0 0 / 0.1)"]
    (popover ~key:"help-menu" ~style_class:"cp__sidebar-help-menu-popup"
      ~accessibility_identifier:"help-menu"
      ~data_attrs:["data-app-menu", "true"]
      ~transition:Ui_components.popover_transition ~role:`dialog
      ~target:(Anchor { side = `above; source = Target "help-menu-trigger";
        align = `end_; offset = 8.; align_offset = 0. })
      ~width:260 ~padding:0 ~border_width:1 ~border_color:"hsl(var(--border))"
      ~corner_radius:8 ~background:"var(--ls-secondary-background-color, var(--rx-gray-03))"
      ~on_dismiss:(fun _ -> close ())
      [Ui_components.with_props [Ui_components.Prop.padding_top 12]
        (column ~key:"hm-wrap"
          [item "hm-handbook" (t "help/handbook") "book-2" open_handbook;
           item "hm-shortcuts" (t "help.shortcuts/label") "command" Sidebar_state.open_shortcuts;
           external_item "hm-docs" "help/docs" "help" "https://docs.logseq.com/";
           separator "hm-hr1";
           item "hm-bug" (t "help/bug") "bug" open_bug_report;
           external_item "hm-feature" "help/feature" "git-pull-request"
             "https://discuss.logseq.com/c/feedback/feature-requests/";
           external_item "hm-feedback" "help/submit-feedback" "messages" "https://discuss.logseq.com/c/feedback/13";
           separator "hm-hr2";
           external_item "hm-discord" "help/ask-community" "brand-discord" "https://discord.com/invite/KpN4eHY";
           external_item "hm-forum" "help/support-forum" "message" "https://discuss.logseq.com/";
           separator "hm-hr3";
           external_item "hm-notes" "help/release-notes" "asterisk" "https://docs.logseq.com/#/page/changelog"]);
       Ui_components.with_props
         [Ui_components.Prop.padding_left 44;Ui_components.Prop.padding_bottom 12;
          Ui_components.Prop.font_size "12px";Ui_components.Prop.line_height "16px"]
         (column ~key:"hm-ft" ~gap:4 ~opacity:0.3
           ([text ~value:("Logseq " ^ Version.app) []] @
            match Version.revision () with
            | "" -> [] | revision -> [text ~value:(I18n.tf "help/revision" [revision]) []]))])

(* Shortcut reference shares rich rendering and the interactive Keymap with
   Settings; the enclosing sidebar is its only scrolling surface. *)
let shortcut_help () =
  let open Ui_components in
  let table_view ~key title trailing rows =
    let cell ~header ~right child =
      table_cell ~padding_horizontal:10 ~padding_vertical:7 ~min_width:0 ~grow:1.
        ~font_size:(if header then "0.8125rem" else "0.875rem") ~line_height:"1.25rem"
        ~font_weight:(if header && not right then 600 else 400)
        ~foreground:(if header && right then control_secondary else control_foreground)
        ~border_width:0 ~background:"transparent"
        ~text_alignment:(if right then `end_ else `start) [child] in
    let pair ~key ~header (left,right) =
      table_row ~key ~background:"transparent"
        [cell ~header ~right:false left;cell ~header ~right:true right] in
    Settings_controls.group ~key ~padding:0
      [table ~min_width:0 ~margin:0 ~border_width:0 ~style_class:"cp__shortcut-reference-table"
         (pair ~key:"header" ~header:true (text ~value:title [],trailing) ::
          List.mapi (fun i -> pair ~key:(string_of_int i) ~header:false) rows)] in
  let keycap = Settings_shortcuts.reference_keycap in
  let gesture key = text ~font_size:"0.8125rem" ~foreground:control_secondary ~value:(t key) [] in
  let triggers =
    [t "help/slash-autocomplete",keycap "/";
     t "help/search",row ~main:`end_ [Settings_shortcuts.shortcut_hint
       ~render:Settings_shortcuts.reference_binding ~key:"search-shortcut" "go/search"];
     t "help/reference-autocomplete",keycap "[[]]";
     t "help/open-link-in-sidebar",gesture "help/open-link-in-sidebar-action";
     t "help/context-menu",gesture "help/context-menu-action"] in
  let mono="ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace" in
  let code value = text ~as_:`Code ~font_family:mono ~font_size:"0.8125rem"
    ~line_height:"1.125rem" ~padding:0 ~background:"transparent" ~foreground:control_secondary ~value [] in
  let syntax =
    ["**" ^ t "format/bold" ^ "**";
     "_" ^ t "format/italics" ^ "_";
     "~~" ^ t "format/strikethrough" ^ "~~";
     "^^" ^ t "format/highlight" ^ "^^";
     t "help/inline-math-example-prefix" ^ " $E = mc^2$"] in
  let example_row raw=code raw,text (Render_inline.parse raw) in
  let link_label=t "ui/link" in
  let syntax=List.map example_row syntax @
    [code "$$E = mc^2$$",text [Render_inline.katex_el ~block:false ~display:false "E = mc^2"]] @
    List.map example_row ["`" ^ t "format/code" ^ "`"] @
    [code "[Link](https://www.example.com)",
     text [Render_inline.external_link ~label:link_label "https://www.example.com"
       [row ~display:`contents [text ~value:link_label []]]]] in
  let example="(println \"Hello world!\")" in
  let pre ?style_class children =
    text ~as_:`Pre ?style_class ~white_space:`pre_wrap ~padding:0 ~margin:0
      ~background:"transparent" ~font_family:mono ~font_size:"0.8125rem" ~line_height:"1.125rem" children in
  let raw_block=pre
    [text ~foreground:control_secondary ~value:("```clojure\n  " ^ example ^ "\n```") []] in
  let preview_block=pre ~style_class:"code"
    [text ~as_:`Code ~font_family:mono ~font_size:"0.8125rem" ~padding:0
      ~data_attrs:["data-lang","clojure"] ~value:example []] in
  let image_url="https://asset.logseq.com/static/img/logo.png" in
  let syntax=syntax @ [raw_block,preview_block;
    code ("![image](" ^ image_url ^ ")"),
    row ~main:`end_ [image ~url:image_url ~alt:(t "ui/image") ~width:32 ~height:32 []]] in
  scoped (fun ctx ->
    with_props [Prop.font_family (Settings_state.interface_font_family
                  ~apple:(Lui_ui.host ctx = Lui_protocol.SwiftUIHost) ());
                Prop.font_size "0.875rem";Prop.line_height "1.25rem"]
    (column ~key:"shortcut-help" ~min_width:0 ~padding_horizontal:10 ~gap:14
      ~foreground:control_foreground ~style_class:"cp__shortcut-page"
      [table_view ~key:"shortcut-triggers" (t "help.shortcuts/triggers")
        (text ~value:(t "help.shortcuts/shortcut-column") [])
        (List.map (fun (label,value) -> text ~value:label [],value) triggers);
       table_view ~key:"shortcut-syntax" (t "help/markdown-syntax")
         (Ui_components.with_props [Ui_components.Prop.white_space `nowrap]
           (link ~url:"https://www.markdownguide.org/basic-syntax"
             ~text:(t "help/learn-more" ^ {js| →|js}) [])) syntax;
       Settings_shortcuts.keymap_pane ~placement:`Sidebar ()]))

(* cljs sidebar-page-properties: ghost toggle + db-properties-cp +
   hr.my-4. collapsed? = (not class?) — class pages start expanded.
   The area mounts declaratively inside the host div. *)
let sidebar_props_row st (it : Sidebar_state.item) =
  match it.Sidebar_state.kind with
  | "contents" | "page" -> (
      match it.Sidebar_state.page with
      | None -> []
      | Some p ->
          let collapsed = it.Sidebar_state.props_collapsed in
          let uuid = Option.value p.Model.page_uuid ~default:"" in
          let body =
            if collapsed then []
            else
              [ (* the data-sb-* attrs of the cljs host had no readers —
                   Properties_area.sidebar_area re-emits the sbprops-<id>
                   host itself *)
                box ~key:("parea-" ^ it.key)
                  ~style_class:"ls-page-properties ls-properties-area"
                  ~accessibility_identifier:("sbprops-" ^ uuid)
                  [ Properties_area.sidebar_area ~scope:(Sidebar_state.item_scope it) ~uuid
                      ~db_id:p.Model.page_db_id
                      ~title:p.Model.page_title
                      ~is_tag:p.Model.page_is_tag ]
              ; divider ~key:("phr-" ^ it.key) ~padding_vertical:16 [] ]
          in
          (* Master insets properties and cancels the following page-inner gap. *)
          [ box ~key:("props-" ^ it.key) ~margin_top:8 ~margin_bottom:(-16)
            [ column ~gap:8
                (row ~cross:`center
                   [ Ui_components.with_props
                       [ Ui_components.Prop.font_size "12px"
                       ; Ui_components.Prop.font_weight 400
                       ; Ui_components.Prop.line_height "16px" ]
                     (Ui_components.button ~variant:`ghost ~size:`sm
                   ~style_class:"ui__button"
                   ~main:`start ~padding_horizontal:4
                   ~foreground:"hsl(var(--muted-foreground))"
                   ~text:
                     (t
                        (if collapsed then "page/open-properties"
                         else "page/hide-properties"))
                   ~on_press:(fun _ ->
                     Sidebar_state.toggle_props st it.key)
                   []) ]
                 :: body)
            ] ])
  | _ -> []

let object_tabs_host (it : Sidebar_state.item) =
  match it.Sidebar_state.page with
  | Some page when page.Model.page_is_tag || page.Model.page_is_property ->
      [ Page.object_tabs_el ~key_prefix:("tabs-" ^ it.key) page ]
  | _ -> []

let item_body ?search ~blocks st idx (it : Sidebar_state.item) =
  let n = string_of_int idx in
  let scope = Sidebar_state.item_scope it in
  let flags (rows : Model.block list) =
    match it.uuid, rows with
    | Some u, [b] when b.block_uuid = Some u -> b.block_children <> [], true
    | _ -> rows <> [], false
  in
  (* cljs right_sidebar page items render the full page-inner body:
     .cp__page-inner-wrap > .page-inner > (props + tabs + blocks + refs).
     The panel inset and page spacing are shared with the native layout. *)
  match it.Sidebar_state.kind with
  | "search" ->
      (* cljs build-sidebar-item :search mounts a cmdk-block, not the
         page-inner block tree *)
      box ~key:("body-" ^ it.key)
        ~accessibility_identifier:("sidebar-panel-content-" ^ n)
        ~style_class:
          ("sidebar-panel-content"
           ^ (if it.Sidebar_state.collapsed then " hidden" else " initial"))
        ~data_attrs:[ ("style", "padding-top:8px") ]
        [ box ~key:("cmdkb-" ^ it.key)
            ~style_class:"cp__cmdk__block rounded-md"
            [ Cmdk_view.sidebar ~commit_query:(Sidebar_state.update_search_query st it.key)
                (Option.get search) ]
        ]
  | "shortcut-settings" ->
      column ~key:("body-" ^ it.key)
        ~accessibility_identifier:("sidebar-panel-content-" ^ n)
        ~style_class:("sidebar-panel-content" ^ (if it.collapsed then " hidden" else " initial"))
        [shortcut_help ()]
  | "help" ->
      (* cljs :help items mount onboarding/help directly in
         .sidebar-panel-content — no page-inner/blocks wrap *)
      Ui_components.with_props [ Ui_components.Prop.padding_top 8 ]
      (box ~key:("body-" ^ it.key)
        ~accessibility_identifier:("sidebar-panel-content-" ^ n)
        ~style_class:
          ("sidebar-panel-content"
           ^ (if it.Sidebar_state.collapsed then " hidden" else " initial"))
        ~padding_horizontal:8
        [ help_pane st ])
  | _ ->
  Ui_components.with_props [ Ui_components.Prop.padding_top 8 ]
  (box ~key:("body-" ^ it.key)
    ~accessibility_identifier:("sidebar-panel-content-" ^ n)
    ~style_class:
      ("sidebar-panel-content"
       ^ (if it.Sidebar_state.collapsed then " hidden" else " initial"))
    ~padding_horizontal:8
    [ Ui_components.with_props [ Ui_components.Prop.position `relative ]
      (column ~key:("wrap-" ^ it.key) ~grow:1.
        (* The ordinary block preview has an extra top margin on its page wrapper. *)
        ~margin_top:(if it.kind = "block" then 8 else 0)
        ~margin_horizontal:12 ~margin_bottom:20
        ~style_class:"page cp__page-inner-wrap"
        [ Ui_components.with_props
            [ Ui_components.Prop.position `relative
            ; Ui_components.Prop.padding_bottom 64 ]
            (column ~key:("inner-" ^ it.key) ~gap:16
               ~style_class:"page-inner"
            (sidebar_props_row st it
             @ object_tabs_host it
             @ (if it.kind = "block-ref" then [breadcrumb it.breadcrumb] else [])
             @ [ box ~key:("pbi-" ^ it.key)
                 ~style_class:"ls-page-blocks"
                 ~margin_left:(-20) ~min_height:60
                 ~data_attrs:[ ("style", "overflow:hidden") ]
                 [ (* data-cid is read by editor_actions' [data-cid]
                      closest queries *)
                   Ui_components.with_props
                     [ Ui_components.Prop.position `relative ]
                     (box ~key:("pbin-" ^ it.key)
                        ~style_class:"page-blocks-inner"
                     ~data_attrs:[ ("data-cid", scope) ]
                     [ Lui_elements.scoped (fun ctx ->
                         let reference_row = Flat_outliner.reference_rows ctx in
                         let setup row_ctx source =
                           (* The dedicated panel already lists its root's references below the tree. *)
                           if it.kind = "block-ref" && (Signal.get source).Model.block_uuid = it.uuid then
                             source, { Tree.right_of_block = Fun.const None; below_block = Fun.const None }
                           else reference_row row_ctx source in
                         keyed ~source:blocks ~key:Tree.block_key ~cmp:String.compare
                           ~mount:(Tree.block_row_sig ~scope ~setup))
                     ; Lui_elements.scoped (fun ctx ->
                         Editor_state.ensure ctx;
                         Add_button.el ?puuid:it.uuid ~scope
                           ~previous_blank:(reactive (Add_button.previous_blank ~scope)
                             blocks (Editor_state.collapse_sig ()))
                           ~library:(Option.exists (fun page -> page.Model.page_is_library) it.page)
                           ~flags:(fun ctx -> Logseq_el.own ctx (Signal.map flags blocks)) ())
                     ])
                 ]
             ]
            (* linked references sit inside .page-inner in cljs *)
            @ (match it.kind, it.uuid with
               | "block-ref", Some uuid ->
                   [ Page.references_view ~page_uuid:uuid ~has_refs:true () ]
               | "page", Some uuid when it.linked_refs <> [] ->
                   [ Page.references_view ~page_uuid:uuid
                       ~has_refs:(it.linked_refs <> []) () ]
               | _ -> [])))
        ])
    ])


(* Keep the panel mounted for outline edits. Its keyed rows receive the
   new block list independently of changes to the header or properties. *)
let same_panel (i, (a : Sidebar_state.item)) (j, (b : Sidebar_state.item)) =
  let chrome item =
    { item with Sidebar_state.blocks = []
    ; page = Option.map (fun page -> { page with Model.page_blocks = [] }) item.Sidebar_state.page }
  in
  i = j && (a == b || chrome a = chrome b)

let sidebar_item ?search ~blocks st idx (it : Sidebar_state.item) =
  Ui_components.with_props
    [ Ui_components.Prop.position `relative
    ; Ui_components.Prop.shadow
        "0 10px 15px -3px rgb(0 0 0 / 0.1), 0 4px 6px -4px rgb(0 0 0 / 0.1)" ]
    (column ~key:("item-" ^ it.key) ~corner_radius:6 ~margin_bottom:8
    ~min_height:(if it.collapsed then 32 else 100)
    ~background:Ui_components.sidebar_panel_background
    ~style_class:
      ("sidebar-item content color-level item-type-"
       ^ it.kind
       ^ if it.Sidebar_state.collapsed then " collapsed" else "")
    ~accessibility_identifier:("sbi-" ^ it.Sidebar_state.key)
    [ Ui_components.with_props
        [ Ui_components.Prop.position `relative ]
        (column ~key:("wrap-" ^ it.key) ~grow:1.
        [ item_header ?search st idx it
        ; Ui_components.with_props
            (if it.collapsed then [Ui_components.Prop.display `none] else [])
            (item_body ?search ~blocks st idx it)
        ; item_menu_host st it ])
    ])

(* ---------- plugin surfaces ---------- *)

(* Portable plugin panels: validated declarative trees pushed by plugins
   through the broker, rendered here as host-owned widgets. Mounting is
   two-level keyed: the outer key is the stable surface identity, the
   inner key is the tree structural fingerprint — a re-render that only
   changes values updates reactive props in place (a focused input keeps
   focus), while a shape change remounts just this panel. *)
let plugin_surface_panel ?(fill = false) ?(frameless = false) surface_s =
  let open Lui_elements in
  let surface = Signal.get surface_s in
  let key = surface.Plugin_host.surface_id ^ "/" ^
    Plugin_protocol.surface_key surface.Plugin_host.surface_descriptor in
  let dispatch ~slot ~args =
    match Plugin_protocol.plugin_id surface.Plugin_host.surface_id with
    | Error _ -> ()
    | Ok id ->
        let services, reads, writes = Plugin_read_services.capture_editor ~id in
        ignore
          (Plugin_host.invoke_surface_event ~writes ~id:surface.Plugin_host.surface_id
             ~slot ~args services reads) in
  column ~key:("plugin-surface-" ^ key) ~corner_radius:6 ~margin_bottom:(if fill then 0 else 8)
    ?grow:(if fill then Some 1. else None)
    ?min_width:(if fill then Some 0 else None)
    ?min_height:(if fill then Some 0 else None)
    ~background:Ui_components.sidebar_panel_background
    ~style_class:"sidebar-item content color-level item-type-plugin"
    ~accessibility_identifier:("sbi-plugin-" ^ key)
    ((if frameless then []
     else
       [ row ~key:("psh-" ^ key) ~padding_horizontal:12 ~padding_vertical:8
           ~cross:`center
           [ text ~role:`headline
               ~value:(Plugin_protocol.surface_title surface.Plugin_host.surface_descriptor) [] ] ])
    @ [ keyed
        ~source:(reactive
          (fun current ->
             match current.Plugin_host.surface_tree with
             | Some tree -> [ Plugin_surface_view.fingerprint_string tree, tree ]
             | None -> [])
          surface_s)
        ~key:(fun (fingerprint, _) -> fingerprint)
        ~cmp:String.compare
        ~mount:(fun entry ->
          Lui_elements.scoped (fun ctx ->
            let _, tree = Signal.get entry in
            let tree_s = Logseq_el.own ctx
              (Signal.map (fun (_, tree) -> tree) entry) in
            let content =
              [ Plugin_surface_view.render_signaled dispatch tree_s [] tree ] in
            if fill then
              (* box is a plain container, so a growing plugin tree inside
                 it has no flexible parent. Popup filling needs a real
                 column here; the unsized sidebar path keeps the historical
                 box layout. *)
              column ~key:("psb-" ^ key)
                ~padding_horizontal:(if frameless then 0 else 12)
                ~padding_vertical:(if frameless then 0 else 4)
                ~grow:1. ~min_width:0 ~min_height:0 content
            else
              box ~key:("psb-" ^ key)
                ~padding_horizontal:(if frameless then 0 else 12)
                ~padding_vertical:(if frameless then 0 else 4) content))
    ])

let plugin_popup_overlay ctx =
  let open Lui_elements in
  let visible_s = Plugin_host.popup_visible_value ctx.Lui_ui.ui_scheduler in
  keyed
    ~source:(reactive
      (fun visible _dirty ->
        match visible with
        | None -> []
        | Some (id, key, chrome_key) ->
            List.filter_map (fun (surface : Plugin_host.portable_surface) ->
              if surface.Plugin_host.surface_id = id
                 && Plugin_protocol.surface_key surface.Plugin_host.surface_descriptor = key
              then Some ((id, key, chrome_key), surface)
              else None)
              (Plugin_host.portable_surfaces ()))
      visible_s
      (Plugin_host.dirty_value ctx.Lui_ui.ui_scheduler))
    ~key:(fun ((id, key, _), _) -> id ^ "/" ^ key)
    ~cmp:String.compare
    ~mount:(fun entry ->
      Lui_elements.scoped (fun scope_ctx ->
        let (id, _key, chrome_key), surface = Signal.get entry in
        let descriptor = surface.Plugin_host.surface_descriptor in
        let width_fraction = Plugin_protocol.surface_width_of descriptor in
        let height_fraction = Plugin_protocol.surface_height_of descriptor in
        let frameless = Plugin_protocol.surface_chrome_of descriptor = Plugin_protocol.Frameless in
        let sized = width_fraction <> None || height_fraction <> None in
        (* anchored below the toolbar button that opened it — same
           placement as the original v-calendar popup; the popover
           dismisses on outside clicks. Surfaces that declare a viewport
           fraction size (mindmaps and other canvas-scale content) instead
           float centered over the window at that size — a 300px anchored
           popover makes them unusable. *)
        let pixel fraction viewport =
          int_of_float (Float.round (viewport *. fraction)) in
        let static_width =
          match width_fraction with
          | Some fraction -> Some (pixel fraction (Ui_services.dom_viewport_width ()))
          | None when not sized -> Some 300
          | None -> None in
        let static_height =
          match height_fraction with
          | Some fraction -> Some (pixel fraction (Ui_services.dom_viewport_height ()))
          | None -> None in
        (* Sized popups are point-positioned rather than Cover-positioned.
           Cover is a fullscreen surface mode: its child is stretched by
           platform popup rules and then laid out before the reactive size
           props land, which is exactly how the mindmap became a wide but
           content-height blank strip. A point target makes the declared
           size authoritative at creation; the signal recenters it if the
           viewport itself changes. *)
        let anchored, target, target_signal =
          if sized then
            let centered =
              Logseq_el.own scope_ctx
                (Signal.map2
                   (fun viewport_width viewport_height ->
                     let width =
                       match width_fraction with
                       | Some fraction -> viewport_width *. fraction
                       | None -> Float.min 300. (viewport_width *. 0.8) in
                     let height =
                       match height_fraction with
                       | Some fraction -> viewport_height *. fraction
                       | None -> Float.min 240. (viewport_height *. 0.8) in
                     At (Float.max 0. ((viewport_width -. width) /. 2.),
                         Float.max 0. ((viewport_height -. height) /. 2.)))
                   (Ui_services.viewport_width_signal
                      ~scheduler:scope_ctx.Lui_ui.ui_scheduler ~scope:scope_ctx.Lui_ui.ui_scope)
                   (Ui_services.viewport_height_signal
                      ~scheduler:scope_ctx.Lui_ui.ui_scheduler ~scope:scope_ctx.Lui_ui.ui_scope)) in
            true, None, Some centered
          else
            let key = Plugin_protocol.surface_key descriptor in
            match Plugin_host.popup_anchor_rect id key with
            | Some rect ->
                true,
                Some (Anchor { side = `above;
                  source = Rect { x = rect.Plugin_protocol.anchor_x; y = rect.Plugin_protocol.anchor_y;
                    width = rect.Plugin_protocol.anchor_width; height = rect.Plugin_protocol.anchor_height };
                  align = `center; offset = 8.; align_offset = 0. }), None
            | None ->
                (match Plugin_host.popup_anchor_target id chrome_key with
                 | Some target ->
                     (* Keep the retained target even before it mounts. The
                        backend resolves it reactively; while unresolved its
                        anchor rect is empty, so the surface is absent rather
                        than a Cover-mode fullscreen layer. *)
                     true,
                     Some (Anchor { side = `below; source = Target target;
                       align = `end_; offset = 4.; align_offset = 0. }), None
                 | None ->
                     (* Never degrade a plugin popup to Cover: Cover stretches
                        across the viewport and can become an invisible
                        input-eating layer. An unanchored plugin surface is
                        simply absent until its real anchor exists. *)
                     false, None, None) in
        let frame =
          popover ~key:"plugin-popup" ~style_class:"cp__plugin-popup"
            (* Plugin popups are non-modal floating cards. In particular the
               link-preview hover card must not acquire dialog/modal scrim
               semantics; upstream hover cards have no backdrop at all. *)
            ?target ?target_signal
            ?width:static_width ?height:static_height
            ~padding:(if frameless then 0 else 8)
            ~border_width:(if frameless then 0 else 1)
            ~border_color:"var(--ls-border-color, hsl(var(--border)))"
            ~corner_radius:(if frameless then 0 else 8)
            ~background:"var(--ls-primary-background-color, hsl(var(--background)))"
            ~on_dismiss:(fun _ -> Plugin_host.close_popup ())
            [ plugin_surface_panel ~fill:sized ~frameless
                (Logseq_el.own scope_ctx (Signal.map (fun (_, surface) -> surface) entry)) ]
        in
        let frame =
          match width_fraction with
          | None -> frame
          | Some fraction ->
              Ui_parts.int_prop Lui_protocol.WidthValue
                ~value_signal:(Logseq_el.own scope_ctx
                  (Signal.map
                     (fun viewport -> int_of_float (Float.round (viewport *. fraction)))
                     (Ui_services.viewport_width_signal
                        ~scheduler:scope_ctx.Lui_ui.ui_scheduler ~scope:scope_ctx.Lui_ui.ui_scope)))
                frame
        in
        let frame =
          match height_fraction with
          | None -> frame
          | Some fraction ->
              Ui_parts.int_prop Lui_protocol.HeightValue
                ~value_signal:(Logseq_el.own scope_ctx
                  (Signal.map
                     (fun viewport -> int_of_float (Float.round (viewport *. fraction)))
                     (Ui_services.viewport_height_signal
                        ~scheduler:scope_ctx.Lui_ui.ui_scheduler ~scope:scope_ctx.Lui_ui.ui_scope)))
                frame
        in
        if not anchored then
          (* A logically-open popup that cannot anchor renders nothing, yet
             it still owns a keyed surface entry and — worse — stays open
             forever because no visible surface exists to dismiss. Close it
             on appear so the popup state cannot persist as an invisible
             zombie layer. on_appear fires after mount, outside view
             construction, so mutating the popup signal here is safe. *)
          spacer ~key:"plugin-popup-unanchored"
            ~on_appear:(fun _ -> Plugin_host.close_popup ()) []
        else if frameless then
          (* Anchored frameless popups are plugin-owned hover/preview cards:
             upstream paints them with filter:drop-shadow(0 0 12px
             rgba(0,0,0,.2)) and no frame of their own. Viewport-fraction
             surfaces (mindmap-scale content) fill the window instead, where
             a surrounding shadow would only clip at the screen edges. *)
          if sized then frame
          else
            Ui_components.with_props
              [Ui_components.Prop.shadow "0 0 12px rgb(0 0 0 / 0.2)"]
              frame
        else
          Ui_components.with_props
            [Ui_components.Prop.shadow "0 10px 15px -3px rgb(0 0 0 / 0.2), 0 4px 6px -4px rgb(0 0 0 / 0.2)"]
            frame))

let plugin_surfaces ctx =
  let open Lui_elements in
  keyed
    ~source:(reactive
      (fun _dirty ->
        List.filter (fun (surface : Plugin_host.portable_surface) ->
          Plugin_protocol.surface_kind_of surface.Plugin_host.surface_descriptor = Plugin_protocol.Panel)
          (Plugin_host.portable_surfaces ()))
      (Plugin_host.dirty_value ctx.Lui_ui.ui_scheduler))
    ~key:(fun (surface : Plugin_host.portable_surface) ->
      surface.Plugin_host.surface_id ^ "/" ^
      Plugin_protocol.surface_key surface.Plugin_host.surface_descriptor)
    ~cmp:String.compare
    ~mount:(fun surface_s -> column ~key:"plugin-surface-mount"
      ~padding_horizontal:8 ~margin_left:4
      [ plugin_surface_panel surface_s ])

(* ---------- inner ---------- *)

(* reactive MinWidth = the dock's expanded width in px — while the
   docked track animates to/from ~0 the inner column keeps its
   expanded layout and is clipped by the pane's overflow:hidden
   (slide-out) instead of reflowing/shrinking its text *)
let inner ?viewport st ms ~cap_dock_width =
  let viewport =
    match viewport with
    | Some width -> width
    | None -> Signal.value st.Sidebar_state.viewport_w
  in
  Ui_parts.int_prop Lui_protocol.MinWidth
    ~value:(reactive (fun (m : Model.t) rf vw lw ->
         let fraction =
           if cap_dock_width then
             Sidebar_state.effective_right_fraction
               ~left_open:m.Model.left_sidebar_open ~left_width:lw ~viewport:vw rf
           else rf
         in
         int_of_float (Float.round (fraction *. vw)))
       ms
       (Signal.value st.Sidebar_state.right_fraction)
       viewport
       (Signal.value st.Sidebar_state.left_width))
    (column ~key:"rs-inner" ~accessibility_identifier:"right-sidebar-container"
       ~grow:1. ~min_height:0
       ~background:"var(--lx-gray-02, var(--ls-secondary-background-color))"
       ~style_class:"cp__right-sidebar-inner"
    [ topbar st
    ; Lui_elements.scoped (fun scroll_ctx ->
        scroll ~key:"rs-scroll" ~orientation:`vertical ~grow:1. ~min_height:0
          ~accessibility_identifier:"rs-scroll"
          ~on_appear:(fun () ->
            (* A replacement mount can briefly overlap the outgoing placement
               while independent conditional branches react to the same width
               publication. Defer one turn so the accessibility identifier
               resolves to the surviving scroller. *)
            ignore (Ui_effect.timeout ~scope:scroll_ctx.Lui_ui.ui_scope 0 (fun () ->
              Sidebar_state.restore_right_scroll st)))
          ~style_class:"cp__right-sidebar-scrollable"
        [ Ui_components.with_props [ Ui_components.Prop.padding_bottom 150 ]
          (column ~key:"rs-items" ~padding_horizontal:8
            ~margin_left:4 ~style_class:"sidebar-item-list scrollbar-spacing"
            [ keyed
                ~source:(reactive (fun items -> List.mapi (fun i it -> (i, it)) items)
                    (Signal.value st.Sidebar_state.items))
                ~key:(fun (_, (it : Sidebar_state.item)) -> it.key)
                ~cmp:String.compare
                ~mount:(fun entry -> Lui_elements.scoped (fun ctx ->
                  let _, it = Signal.get entry in
                  let search = if it.Sidebar_state.kind = "search" then
                    Some (Cmdk_view.make_sidebar
                      ~services:(fun root -> Cmdk_host.services ~root ())
                      ~is_collapsed:(fun () -> (snd (Signal.get entry)).Sidebar_state.collapsed)
                      ~query:(Logseq_el.own ctx (Signal.map
                        (fun (_, (item : Sidebar_state.item)) -> item.title) entry)) ctx)
                    else None in
                  let blocks = Logseq_el.own ctx (Signal.map
                    (fun (_, (item : Sidebar_state.item)) -> item.blocks) entry) in
                  reactive ~equal:same_panel
                    (fun (idx, it) -> sidebar_item ?search ~blocks st idx it) entry))
            ; Lui_elements.scoped (fun ctx -> plugin_surfaces ctx) ]) ])
    ])

let render ?(cap_dock_width=false) ?viewport (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  let st = Sidebar_state.ensure ms in
  Sidebar_state.bind_editor_sources st ctx;
  (Logseq_el.fragment
     [ (* the hand-rolled .resizer separator is gone — the docked
          split's divider owns the drag affordance *)
       if_
         ~test:
           (Logseq_el.own ctx
              (Signal.map
                 (fun (m : Model.t) -> m.Model.right_sidebar_open)
                 ms))
         (inner st ms ~cap_dock_width ?viewport)
     ]))
