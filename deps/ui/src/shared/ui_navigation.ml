(* Shared sidebar primitives. The host keeps pointer and focus feedback local.
   Only a completed action crosses the plugin bridge. *)
open Lui_elements
module Prop = Ui_components.Prop
let with_props = Ui_components.with_props

let text_color = "var(--ls-left-sidebar-text-color)"
let heading = "var(--ls-left-sidebar-heading-color)"
let current = "var(--ls-left-sidebar-current-background)"
let strong = "var(--ls-left-sidebar-current-color)"
let hover = "var(--ls-left-sidebar-hover-background)"
let font_size = "var(--lx-sidebar-item-size, 0.8125rem)"
let focus = "inset 0 0 0 2px var(--ls-left-sidebar-focus-color, var(--ls-focus-ring-color))"
let row_style ~active =
  let size = font_size in
  let open Prop in
  [ cursor `pointer; font_size size; font_weight 500
  ; line_height "1rem"; foreground (if active then strong else text_color)
  ; hover_foreground strong; hover_background (if active then current else hover) ]

let row_height = 28
let padding = 8
let icon_size = 14
let icon_gap = 6
let transition value = if Ui_services.env_reduced_motion () then "opacity 0ms" else value

let field_background = Ui_components.row_hover
let field_focus = "inset 0 0 0 1px " ^ Ui_theme.gray_token 8
let field_active = Ui_theme.application_background

let toolbar_button ~key ~accessibility_identifier ~label ~icon ?label_signal ?icon_signal ?disabled_signal on_press =
  let size = 28 in
  with_props [Prop.focus_shadow focus; Prop.hover_background field_background]
    (Ui_components.icon_button ~key ~accessibility_identifier ~label ?label_signal ~tooltip:label ?tooltip_signal:label_signal
       ~variant:`ghost ~size:`icon ~icon:(`app icon) ?icon_signal
       ~width:size ~height:size ~min_width:size ~min_height:size ~padding:4
       ~corner_radius:7 ~transition:(transition "background-color 120ms ease-out")
       ?disabled_signal ~on_press [])

let next_group = ref 0
let fresh_id kind =
  incr next_group;
  kind ^ "-" ^ string_of_int !next_group

let focus_control id =
  Option.iter (fun (el : Ui_services.el) -> el.focus ()) (Ui_services.dom_query ("#" ^ id))

let search ~text_signal ~placeholder ?placeholder_signal ~on_input ?on_submit ~clear_label () =
  scoped (fun ctx ->
    let id = fresh_id "nav-search" in
    Ui_services.dom_subscribe_field_key ~scope:ctx.ui_scope ~identifier:id (function
      | "Escape" when Signal.get text_signal <> "" -> on_input ""; true
      | _ -> false);
    Ui_components.search_row ~key:"search" ~height:34 ~radius:9 ~pad_left:32 ~pad_right:28
      ~borderless:true ~background:field_background ~font_size:"0.875rem"
      ~focus_background:field_active ~focus_shadow:field_focus
      ~input_identifier:id ~input_data_attrs:["data-search-keys", "escape"]
      ~clear_label ~on_clear:(fun () -> focus_control id) ~placeholder ?placeholder_signal
      ~text_signal ~on_text:on_input ?on_submit ())

let shortcut (item : Plugin_ui.navigation_item) =
  match item.icon with
  | Some name -> icon ~name:(`app name) ~point_size:19 []
  | None ->
      text ~value:item.label ~min_width:0 ~font_size ~font_weight:500
        ~white_space:`nowrap ~truncate:true ~text_overflow:`ellipsis
        ~padding_horizontal:8 ~foreground:text_color []

let dock ~items ~on_select =
  row ~gap:7 ~flex_wrap:`wrap ~cross:`center
    [keyed ~source:items ~key:(fun (item : Plugin_ui.navigation_item) -> item.id)
       ~cmp:String.compare ~mount:(fun item ->
         let label (it : Plugin_ui.navigation_item) = it.label in
         let width (it : Plugin_ui.navigation_item) = if it.icon = None then 90 else 36 in
         let control = with_props [ Prop.hover_background current; Prop.focus_shadow focus;
                      Prop.pressed_background hover; Prop.cursor `pointer ]
           (button ~text:"" ~label:(reactive label item) ~tooltip:(reactive label item)
             ~grow:1. ~min_width:36 ~height:38 ~gap:0 ~padding:0
             ~corner_radius:10 ~variant:`ghost ~main:`center ~cross:`center
             ~border_width:0 ~background:field_active ~foreground:text_color
             ~transition:(transition "background-color 120ms ease-out")
             ~on_press:(fun () -> on_select (Signal.get item).id)
             [reactive shortcut item]) in
         Ui_parts.int_prop Lui_protocol.WidthValue ~value:(reactive width item) control)]

let sidebar_focus element =
  if Ui_services.env_native_block_controls () then
    Ui_components.with_props
      [Ui_components.Prop.focus_shadow focus]
      element
  else element

let disclosure_triangle progress =
  let angle = progress *. Float.pi /. 2. in
  let c = cos angle and s = sin angle in
  let point x y = (8. +. c *. x -. s *. y, 8. +. s *. x +. c *. y) in
  let x, y = point (-2.) (-3.) and u, v = point 3. 0. and a, b = point (-2.) 3. in
  [fill_path ~color:"var(--ls-left-sidebar-caret-color)"
     ~commands:[Move_to (x, y); Line_to (u, v); Line_to (a, b); Close]]

let sidebar_group ctx ~key ~class_ ~label ~collapsed ~toggle ~items_sig ~actions contents =
  let caret, body =
    if Ui_services.env_css_animations () then
      (paint ~width:16 ~height:16 ~style_class:"sidebar-caret"
         ~ops:(disclosure_triangle 0.) [],
       Ui_parts.class_signal collapsed
         (fun c -> "bd ls-foldable-content" ^ if c then " is-collapsed" else "")
         (box ~key:(key ^ "-bd") ~inert:(reactive Fun.id collapsed)
            [ box ~min_width:0 ~min_height:0 contents ]))
    else
      let progress = Ui_effect.transition_progress ctx ~duration_ms:150
        ~target:(fun closed -> if closed then 0. else 1.) collapsed in
      let height pages fraction =
        if fraction = 0. then 0
        else
          let rows = max 1 (List.length pages) in
          Float.to_int (Float.round (float (row_height * rows) *. fraction)) in
      (* A positive fraction can still round to zero, leaving the list unclipped. *)
      let visible pages fraction = height pages fraction > 0 in
      (paint ~width:16 ~height:16 ~ops:(reactive disclosure_triangle progress) [],
       if_ ~test:(reactive visible items_sig progress)
         (Ui_parts.int_prop Lui_protocol.MaxHeight ~value:(reactive height items_sig progress)
            (Ui_components.with_props [Ui_components.Prop.overflow `hidden]
               (box ~key:(key ^ "-bd") ~style_class:"bd"
                  ~inert:(reactive Fun.id collapsed) contents))))
  in
  let cls_sig =
    Signal.map2
      (fun ps collapsed ->
        "sidebar-content-group " ^ class_
        ^ (if ps = [] then "" else " has-children")
        ^ if collapsed then "" else " is-expand")
      items_sig
      collapsed
    |> Signal.own_signal ctx.Lui_ui.ui_scope
  in
  let has_actions = actions <> [] in
  let toggle_button =
    sidebar_focus (with_props
      [ Prop.padding_left padding; Prop.padding_right padding
      ; Prop.hover_background hover; Prop.hover_foreground strong ]
      (button ~key:(key ^ "-hd") ~variant:`ghost ~text:"" ~label:(reactive Fun.id label)
         ~main:`start ~cross:`center ~gap:2 ~height:row_height ~corner_radius:6
         ?grow:(if has_actions then Some 1. else None) ~min_width:0 ~border_width:0 ~padding:0
         ~background:"var(--left-sidebar-bg-color)"
         ~foreground:heading ?style_class:(if has_actions then None else Some "hd")
         ~data_attrs:(reactive (fun c ->
           ["aria-expanded", string_of_bool (not c); "data-tooltip", ""]) collapsed)
         ~on_press:toggle
         [ with_props [Prop.overflow `hidden]
             (text ~font_size:"0.75rem" ~line_height:"1rem" ~font_weight:500
                ~white_space:`nowrap ~text_overflow:`ellipsis ~min_width:0 ~value:(reactive Fun.id label) [])
         ; caret ])) in
  let header = with_props [Prop.position `sticky; Prop.inset_top (-4.); Prop.z_index 2]
    (if has_actions then
       row ~style_class:"hd" ~cross:`center ~background:"var(--left-sidebar-bg-color)" (toggle_button :: actions)
     else toggle_button) in
  Ui_parts.class_signal cls_sig Fun.id
    (box ~key [column ~key:(key ^ "-inner") ~style_class:"sidebar-content-group-inner" [header; body]])

let tabs ctx ~sidebar ~items ~selected ~on_select ~on_close ~on_reorder ~close_label =
  let tab_height, gap, pad, spacing, point_size, radius =
    if sidebar then row_height, 0, padding, icon_gap, icon_size, 6
    else 34, 2, 9, 9, 16, 8 in
  let scheduler = ctx.Lui_ui.ui_scheduler in
  let group = fresh_id "nav" ^ "-" in
  let preview = Signal.state scheduler None in
  let drag = ref None in
  let cancel () = drag := None; Signal.set preview None in
  if Option.is_some on_reorder then
    Tab_reorder.listen_for_escape ~scope:ctx.ui_scope ~active:(fun () -> Option.is_some !drag)
      ~cancel;
  let move (d : pointer_detail) =
    match !drag with
    | Some (origin, source, slots, initial) when initial == Signal.get items ->
        let delta = d.y -. origin in
        if abs_float delta >= 4. || Option.is_some (Signal.get_state preview) then
          Signal.set preview (Some (Tab_reorder.preview ~gap:(float gap) ~source ~delta slots))
    | Some _ -> cancel ()
    | None -> () in
  let focus_index i = focus_control (group ^ string_of_int i) in
  let mount entry =
    scoped (fun context ->
      let index = Signal.own_signal context.ui_scope (Signal.map fst entry) in
      let id = (snd (Signal.get entry) : Plugin_ui.navigation_item).id in
      let active selected = selected = Some id in
      let hovered = Signal.state scheduler false and focused = Signal.state scheduler false in
      let show hovered focused selected = hovered || focused || active selected in
      let close action =
        let n = List.length (Signal.get items) and i = Signal.get index in
        if n > 1 then focus_index (if i + 1 < n then i + 1 else i - 1);
        action id in
      let navigate key =
        let n = List.length (Signal.get items) and i = Signal.get index in
        match key with
        | Previous | Key {key = "ArrowUp"; _} -> focus_index ((i + n - 1) mod n)
        | Next | Key {key = "ArrowDown"; _} -> focus_index ((i + 1) mod n)
        | Key {key = "Home"; _} -> focus_index 0
        | Key {key = "End"; _} -> focus_index (n - 1)
        | Key {key = "Delete"; _} -> Option.iter close on_close
        | _ -> () in
      let start (d : pointer_detail) =
        if d.button = 0 && Option.is_some on_reorder then begin
          focus_index (Signal.get index);
          let initial = Signal.get items in
          let slots = Array.init (List.length initial) (fun i ->
            float (i * (tab_height + gap)), 0., float tab_height, 0.) in
          drag := Some (d.y, Signal.get index, slots, initial)
        end in
      let finish (d : pointer_detail) =
        if d.button = 0 && Option.is_some !drag then begin
          move d;
          let result = Signal.get_state preview in
          cancel ();
          match result, on_reorder with
          | Some p, Some reorder when p.from_index <> p.to_index ->
              let target : Plugin_ui.navigation_item = List.nth (Signal.get items) p.to_index in
              reorder id target.id
          | None, _ -> on_select id
          | _ -> ()
        end in
      let label (_, (item : Plugin_ui.navigation_item)) = item.label in
      let select =
        with_props [ Prop.cursor `pointer; Prop.focus_shadow focus; Prop.overflow `hidden ]
          (button ~text:"" ~label:(reactive label entry)
             ~selected:(reactive active selected) ~variant:`ghost
             ~background:"transparent" ~border_width:0 ~height:tab_height
             ~padding_horizontal:pad ~padding_vertical:0 ~gap:spacing ~min_width:0 ~grow:1.
             ~corner_radius:radius ~main:`start ~cross:`center ~on_navigate:navigate
             ~accessibility_identifier:(reactive (fun i -> group ^ string_of_int i) index)
             ~on_press:(fun () -> on_select id)
             [ if_ ~test:(reactive (fun (_, (it : Plugin_ui.navigation_item)) -> Option.is_some it.icon) entry)
                 (icon ~name:(reactive (fun (_, (it : Plugin_ui.navigation_item)) ->
                   `app (Option.value ~default:"world" it.icon)) entry) ~point_size [])
             ; text ~value:(reactive label entry) ~min_width:0 ~grow:1.
                 ~font_size ~font_weight:500 ~white_space:`nowrap
                 ~truncate:true ~text_overflow:`ellipsis
                 ~foreground:(reactive (fun sel -> if active sel then strong else text_color) selected) [] ]) in
      let target =
        match on_reorder with
        | None -> select
        | Some _ -> row ~min_width:0 ~grow:1. ~pointer_capture:true
            ~accessibility_identifier:(reactive (fun i -> group ^ "hit-" ^ string_of_int i) index)
            ~on_pointer_down:start ~on_pointer_move:move ~on_pointer_up:finish
            ~on_pointer_cancel:(fun _ -> cancel ()) [Ui_parts.hit_transparent select] in
      let action = match on_close with
        | None -> []
        | Some action ->
            [box ~width:26 ~height:tab_height ~main:`center ~cross:`center
               ~opacity:(reactive (fun h f sel -> if show h f sel then 1. else 0.)
                 (Signal.value hovered) (Signal.value focused) selected)
               ~inert:(reactive (fun h f sel -> not (show h f sel))
                 (Signal.value hovered) (Signal.value focused) selected)
               ~transition:(transition "opacity 120ms ease-out")
               [with_props [Prop.hover_background hover; Prop.focus_shadow focus]
                  (button ~text:"" ~label:(reactive (fun it -> close_label ^ " " ^ label it) entry)
                    ~tooltip:close_label ~icon:(`app "x") ~variant:`ghost ~padding:0 ~width:22
                    ~height:22 ~min_width:0 ~min_height:0 ~corner_radius:6 ~border_width:0
                    ~background:"transparent" ~foreground:heading ~on_press:(fun () -> close action) [])]] in
      with_props [Prop.position `relative; Prop.hover_background hover]
        (row ~min_width:0 ~height:tab_height ~corner_radius:radius ~cross:`center
          ~background:(reactive (fun sel -> if active sel then current else "transparent") selected)
          ~on_pointer_enter:(fun () -> Signal.set hovered true)
          ~on_pointer_leave:(fun () -> Signal.set hovered false)
          ~on_focus_within:(Signal.set focused)
          (target :: action))
      |> Tab_reorder.motion ~axis:`vertical ~animate_idle_layout:false index (Signal.value preview)) in
  column ~gap ~min_width:0
    [keyed ~source:(reactive (List.mapi (fun i item -> i, item)) items)
       ~key:(fun (_, (it : Plugin_ui.navigation_item)) -> it.id) ~cmp:String.compare ~mount]

let view ~sidebar ~(nav : Plugin_ui.navigation Signal.signal) ~on_select ?on_close ?on_reorder
    ~on_action ~close_label () =
  scoped (fun ctx ->
    let derive f = Signal.own_signal ctx.ui_scope (Signal.map f nav) in
    let items = derive (fun n -> n.items) in
    let initial = Signal.get nav in
    match initial.kind with
    | Shortcut_dock -> dock ~items ~on_select
    | Tab_list ->
        let selected = derive (fun n -> n.selected) in
        let body = [
          tabs ctx ~sidebar ~items ~selected ~on_select ~on_close ~on_reorder ~close_label;
          reactive (fun (n : Plugin_ui.navigation) ->
            match n.items, n.empty_label with
            | [], Some label ->
                with_props [Prop.padding_left padding; Prop.padding_top 4; Prop.padding_bottom 8]
                  (text ~value:label ~font_size:"0.75rem" ~foreground:text_color [])
            | _ -> box []) nav ] in
        match initial.heading with
        | None -> column ~min_width:0 body
        | Some _ ->
            let label = derive (fun n -> Option.get n.heading) in
            let key = fresh_id "nav-group" in
            let collapsed = Signal.state ctx.ui_scheduler false in
            let actions = List.mapi (fun i (a : Plugin_ui.navigation_action) ->
              let key = key ^ "-action-" ^ string_of_int i in
              toolbar_button ~key ~accessibility_identifier:key ~label:a.action_label
                ~icon:a.action_icon (fun () -> on_action i)) initial.heading_actions in
            if sidebar then
              sidebar_group ctx ~key ~class_:"plugin-navigation" ~label
                ~collapsed:(Signal.value collapsed)
                ~toggle:(fun () -> Signal.set collapsed (not (Signal.get_state collapsed)))
                ~items_sig:items ~actions body
            else
              column ~gap:6 ~min_width:0
                (row ~cross:`center ~padding_horizontal:9 ~min_height:21
                   (text ~value:(reactive Fun.id label) ~font_size:"0.75rem" ~font_weight:600
                      ~foreground:heading ~grow:1. ~min_width:0 ~white_space:`nowrap
                      ~truncate:true ~text_overflow:`ellipsis [] :: actions) :: body))
