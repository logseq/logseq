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

let tab_height = 34
let gap = 2
let transition value = if Ui_services.env_reduced_motion () then "opacity 0ms" else value

let field_background = Ui_components.row_hover
let field_focus = "inset 0 0 0 1px " ^ Ui_theme.gray_token 8
let field_active = Ui_theme.application_background

let toolbar_button ~key ~accessibility_identifier ~label ~icon ?disabled_signal on_press =
  let size = 28 in
  with_props [Prop.focus_shadow focus; Prop.hover_background field_background]
    (Ui_components.icon_button ~key ~accessibility_identifier ~label ~tooltip:label
       ~variant:`ghost ~size:`icon ~icon:(`app icon)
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

let tabs ctx ~items ~selected ~on_select ~on_close ~on_reorder ~close_label =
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
             ~padding_horizontal:9 ~padding_vertical:0 ~gap:9 ~min_width:0 ~grow:1.
             ~corner_radius:8 ~main:`start ~cross:`center ~on_navigate:navigate
             ~accessibility_identifier:(reactive (fun i -> group ^ string_of_int i) index)
             ~on_press:(fun () -> on_select id)
             [ if_ ~test:(reactive (fun (_, (it : Plugin_ui.navigation_item)) -> Option.is_some it.icon) entry)
                 (icon ~name:(reactive (fun (_, (it : Plugin_ui.navigation_item)) ->
                   `app (Option.value ~default:"world" it.icon)) entry) ~point_size:16 [])
             ; text ~value:(reactive label entry) ~min_width:0 ~grow:1.
                 ~font_size ~font_weight:500 ~white_space:`nowrap
                 ~truncate:true ~text_overflow:`ellipsis ~foreground:text_color [] ]) in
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
        (row ~min_width:0 ~height:tab_height ~corner_radius:8 ~cross:`center
          ~background:(reactive (fun sel -> if active sel then current else "transparent") selected)
          ~on_pointer_enter:(fun () -> Signal.set hovered true)
          ~on_pointer_leave:(fun () -> Signal.set hovered false)
          ~on_focus_within:(Signal.set focused)
          (target :: action))
      |> Tab_reorder.motion ~axis:`vertical ~animate_idle_layout:false index (Signal.value preview)) in
  column ~gap ~min_width:0
    [keyed ~source:(reactive (List.mapi (fun i item -> i, item)) items)
       ~key:(fun (_, (it : Plugin_ui.navigation_item)) -> it.id) ~cmp:String.compare ~mount]

let view ~(nav : Plugin_ui.navigation Signal.signal) ~on_select ?on_close ?on_reorder ~close_label () =
  scoped (fun ctx ->
    let derive f =
      Signal.own_signal ctx.ui_scope (Signal.map f nav) in
    let items = derive (fun n -> n.items) in
    match (Signal.get nav).kind with
    | Shortcut_dock -> dock ~items ~on_select
    | Tab_list ->
        let selected = derive (fun n -> n.selected) in
        column ~gap:6 ~min_width:0
          [reactive (fun (n : Plugin_ui.navigation) ->
             match n.heading with
             | None -> box []
             | Some title ->
                 row ~height:21 ~padding_horizontal:9 ~cross:`center
                   [text ~value:title ~font_size:"0.75rem" ~font_weight:600 ~foreground:heading
                      ~min_width:0 ~white_space:`nowrap ~truncate:true ~text_overflow:`ellipsis []]) nav;
           tabs ctx ~items ~selected ~on_select ~on_close ~on_reorder ~close_label;
           reactive (fun (n : Plugin_ui.navigation) ->
             match n.items, n.empty_label with
             | [], Some label -> text ~value:label ~font_size ~foreground:heading ~padding:9 []
             | _ -> box []) nav])
