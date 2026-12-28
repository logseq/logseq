(* A header tab owns a workspace. Each split document has its own editing
   scope and scroll container. The focused pane drives the route. *)

open Lui_elements
module L = Layout_model
let t = I18n.t

(* ---------- split workspace ----------

   Every pane is a child of one canvas and keeps its node while it moves.
   Its place comes from the column widths, so opening, closing, reordering
   and resizing never remount a document. *)

let header_height = 36

let leaf_title (leaf : L.leaf) =
  Pane_content.payload_title (Pane_items.find_item leaf.leaf_id) leaf.payload

let title_revision ctx st =
  let own = Logseq_el.own ctx in
  own (Signal.cutoff ( = ) (own (Signal.map2 (fun gen (s : Settings_state.t) ->
    gen, s.date_format) (Signal.value st.Layout_state.gen) (Settings_state.signal ()))))

let surface = "var(--ls-primary-background-color, hsl(var(--background)))"

(* ---------- pane header ---------- *)

let pane_menu st id =
  let layout = Runtime.signal_get st.Layout_state.layout in
  let item key action = Views_popup.MItem (t key, action) in
  let count = L.column_count layout and stacked = L.is_stacked layout id in
  match L.column_index layout id, Ui_services.dom_by_id (Printf.sprintf "pane-%d-grip" id) with
  | Some index, Some anchor ->
      let when_ condition item = if condition then [ item ] else [] in
      Views_popup.show_menu ~anchor
        (when_ (stacked || index > 0) (item "ui/move-pane-left" (fun () -> Layout_state.shift_leaf st id (-1)))
        @ when_ (stacked || index < count - 1)
            (item "ui/move-pane-right" (fun () -> Layout_state.shift_leaf st id 1))
        @ [ item "ui/move-pane-to-tab" (fun () -> Layout_state.extract_leaf st id) ]
        @ when_ (Layout_state.can_split_down st id)
            (item "ui/split-down" (fun () -> Layout_state.split_down st id))
        @ when_ (Layout_state.can_minimize layout id)
            (item "ui/minimize-pane" (fun () -> Layout_state.minimize_leaf st id))
        @ [ Views_popup.MSep
          ; item "ui/close-pane" (fun () -> Layout_state.close_leaf st id) ])
  | _ -> ()

let pane_grip st id =
  let pressed = ref None in
  let title () = Option.fold ~none:"" ~some:leaf_title
      (L.find_leaf_in (Runtime.signal_get st.Layout_state.layout) id) in
  Ui_components.with_props
    [ Ui_components.Prop.hover_background Ui_navigation.field_background ]
    (row ~key:"grip" ~accessibility_identifier:(Printf.sprintf "pane-%d-grip" id)
      ~width:22 ~height:28 ~main:`center ~cross:`center ~corner_radius:7 ~shrink:0.
      ~style_class:"ls-pane-grip"
      ~data_attrs:["data-tooltip", t "ui/move-pane"; "aria-label", t "ui/move-pane"]
      ~pointer_capture:true
      ~on_pointer_down:(fun (d : pointer_detail) ->
        if d.button = 0 then pressed := Some (d.x, d.y))
      ~on_pointer_move:(fun (d : pointer_detail) ->
        match !pressed, !Pane_drag.active with
        | _, Some _ -> Pane_drag.move st d.x d.y
        | Some (x, y), None when Float.hypot (d.x -. x) (d.y -. y) > 4. ->
            pressed := None;
            let active = (Runtime.signal_get st.layout).active_ws in
            Pane_drag.start st ~cargo:(Pane id) ~leaf:id ~title:(title ()) ~return_to:active ~partner:active
              ~reveal:(fun ready -> ready ()) ~x:d.x ~y:d.y
        | _ -> ())
      ~on_pointer_up:(fun (d : pointer_detail) ->
        pressed := None;
        if Option.is_some !Pane_drag.active then begin
          Pane_drag.move st d.x d.y;
          Pane_drag.finish st
        end else if d.button = 0 then pane_menu st id)
      ~on_pointer_cancel:(fun _ -> pressed := None; Pane_drag.cancel st)
      [ icon ~name:(`app "grip-vertical") ~point_size:14
          ~foreground:"hsl(var(--muted-foreground))" [] ])

let pane_header ?(solo=false) st id toolbar =
  let layout = Signal.value st.Layout_state.layout in
  let leaf l = L.find_leaf_in l id in
  let control ?disabled key label name action =
    Ui_navigation.toolbar_button ~key ~label:(t label) ~icon:name
      ~accessibility_identifier:(Printf.sprintf "pane-%d-%s" id key)
      ?disabled_signal:disabled (fun () -> action ()) in
  let title l _gen = Option.fold ~none:"" ~some:leaf_title (leaf l) in
  Lui_elements.scoped (fun ctx ->
    let missing stack = Logseq_el.own ctx (Signal.cutoff Bool.equal (Logseq_el.own ctx
      (Signal.map (fun l -> Option.fold ~none:true ~some:(fun leaf -> stack leaf = []) (leaf l))
        layout))) in
    row ~key:"pane-header" ~height:header_height ~min_height:header_height ~gap:2
      ~padding_horizontal:6 ~cross:`center ~style_class:"ls-pane-header"
      ~opacity:(reactive (fun l -> if Layout_state.main_leaf_id l = id then 1. else 0.45) layout)
      ~transition:(Ui_navigation.transition "opacity 150ms ease")
      [ row ~key:"lead" ~cross:`center ~gap:2 ~grow:1. ~min_width:0 ~style_class:"ls-pane-lead"
          ((if solo then [] else [pane_grip st id]) @ (match toolbar with
          | Some controls -> [controls]
          | None ->
          [ control ~disabled:(missing (fun (l : L.leaf) -> l.back)) "back" "ui/back" "arrow-left"
              (fun () -> Layout_state.go_back st id)
          ; control ~disabled:(missing (fun (l : L.leaf) -> l.fwd)) "forward" "ui/forward" "arrow-right"
              (fun () -> Layout_state.go_fwd st id)
          ; row ~key:"title" ~grow:1. ~min_width:0 ~height:26 ~cross:`center ~padding_horizontal:6
              ~accessibility_identifier:(Printf.sprintf "pane-%d-title" id)
              ~on_pointer_down:(fun (d : pointer_detail) ->
                if d.button = 0 then Layout_state.focus st id)
              [ text ~value:(reactive title layout (title_revision ctx st))
                  ~font_size:"0.75rem" ~font_weight:500 ~min_width:0
                  ~truncate:true ~white_space:`nowrap ~text_overflow:`ellipsis [] ] ]))
      ; if solo then Logseq_el.nothing else row ~key:"tail" ~cross:`center ~gap:2 ~shrink:0. ~style_class:"ls-pane-tail"
          [ control ~disabled:(Logseq_el.own ctx (Signal.cutoff Bool.equal (Logseq_el.own ctx
              (Signal.map (fun l -> not (Layout_state.can_minimize l id)) layout))))
              "minimize" "ui/minimize-pane" "minus" (fun () -> Layout_state.minimize_leaf st id)
          ; control "close" "ui/close-pane" "x" (fun () -> Layout_state.close_leaf st id) ] ])

(* ---------- canvas ---------- *)

type place = { x : int; w : int; top : int; bottom : int; column : int (* height *) }
type geometry = { width : int; columns : (int * int) list; places : (L.id * place) list }

(* Round shared edges, so neighbors keep one even gap. *)
let alone = Layout_state.single_pane

(* The header and the space around the panes are one surface. *)
let split_background = "var(--ls-secondary-background-color)"
let header_background ctx =
  let st = ctx.Layout_plugin.state in
  Signal.map (fun layout -> if alone layout then surface else split_background)
    (Signal.value st.Layout_state.layout)

let inset layout = if alone layout then 0 else 2 * Pane_motion.workspace_inset

let geometry_input st (layout, preview) width =
  max 0 (width - inset layout), Layout_state.workspace_height st layout,
  Layout_state.columns layout preview

(* A provider places the columns. The host stacks the panes inside them. *)
let arrange (width, height, columns) =
  let rectangles = Workspace_sdk.Layout.arrange ~width (List.map snd columns) in
  let stack (rows, _) (x, w) =
    let round v = int_of_float (Float.round v) in
    let last = List.length rows - 1 in
    Pane_motion.positions (Pane_motion.heights ~height:(float height) (List.map snd rows))
    |> List.map2 (fun (id, _) row -> id, row) rows
    |> List.mapi (fun i (id, (y, h)) ->
      id, { x; w; top = round y; column = height;
            bottom = if i = last then 0 else max 0 (height - round (y +. h)) }) in
  let places = List.concat (List.map2 stack columns rectangles) in
  let right = List.fold_left (fun edge (x, w) -> max edge (x + w)) 0 rectangles in
  { width = max width right; columns = rectangles; places }

let geometry_signal ctx st =
  let own s = Logseq_el.own ctx s in
  (* Scroll, navigation history and content changes leave geometry intact. *)
  let inputs = own (Signal.cutoff ( = ) (own (Signal.map2 (fun state (w, _) ->
      geometry_input st state w)
    (own (Signal.map2 (fun l p -> l, p)
      (Signal.value st.Layout_state.layout) (Signal.value st.preview)))
    (own (Signal.map2 (fun w h -> w, h)
      (Signal.value st.canvas_width) (Signal.value st.canvas_height)))))) in
  own (Signal.map2 (fun input _ -> arrange input) inputs
    (Workspace_sdk.Layout.revision ctx))

let measure_canvas st (frame : frame) =
  let width = int_of_float frame.width in
  if width > 0 && width <> Signal.get_state st.Layout_state.canvas_width then
    Signal.set st.canvas_width width;
  let height = int_of_float frame.height in
  if height > 0 && height <> Signal.get_state st.canvas_height then
    Signal.set st.canvas_height height

let at_place id pick places element =
  let find g = match List.assoc_opt id g.places with
    | Some p -> pick p | None -> { x = 0; w = 0; top = 0; bottom = 0; column = 0 } in
  let inset prop edge element = Ui_parts.float_prop prop
      ~value:(reactive (fun g -> float (edge (find g))) places) element in
  Ui_components.with_props [ Ui_components.Prop.position `absolute ] element
  |> inset Lui_protocol.InsetTop (fun p -> p.top)
  |> inset Lui_protocol.InsetBottom (fun p -> p.bottom)
  |> inset Lui_protocol.InsetLeft (fun p -> p.x)
  |> fun element -> Ui_parts.int_prop Lui_protocol.WidthValue
       ~value:(reactive (fun g -> (find g).w) places) element

let standalone_toolbar controls =
  row ~height:header_height ~cross:`center ~padding_horizontal:8 [controls]

let pane_view st canvas ~places id =
  let layout = Signal.value st.Layout_state.layout in
  (* A focus change must keep the control under the pointer mounted until click.
     Only route-only screens need to exchange the main renderer on activation. *)
  let carried preview = Option.bind preview (fun p -> p.Layout_state.carried) = Some id in
  Lui_elements.scoped (fun ctx ->
  (* The last pane drops its frame and header, and looks like a page. *)
  let own s = Logseq_el.own ctx s in
  let lone = own (Signal.cutoff Bool.equal (own (Signal.map alone layout))) in
  let framed yes no lone = if lone then no else yes in
  Ui_components.with_props [ Ui_components.Prop.overflow `hidden ]
  (Ui_components.with_signal_props
    [ Ui_components.Prop.s_shadow (own (Signal.map (fun lone ->
        if lone then "none" else "0 1px 3px rgb(0 0 0 / 0.06)") lone)) ]
  (Ui_parts.int_prop Lui_protocol.CornerRadius ~value:(reactive (framed 10 0) lone)
  (Ui_parts.int_prop Lui_protocol.BorderWidth ~value:(reactive (framed 1 0) lone)
  (Ui_parts.class_signal lone (fun lone -> if lone then "ls-lone-pane" else "ls-pane")
    (column ~key:(Printf.sprintf "leaf-%d" id) ~min_height:0
      ~accessibility_identifier:(reactive
        (framed (Printf.sprintf "leaf-%d" id) "single-pane") lone)
      ~border_color:"var(--ls-pane-border, hsl(var(--border)))"
      ~background:surface
      (* The card shows the pane that is being dragged. *)
      ~opacity:(reactive (fun p -> if carried p then 0. else 1.) (Signal.value st.preview))
      ~data_attrs:(reactive (fun l ->
        [ "data-leaf-id", string_of_int id; Pane_driver.pane_attr, string_of_int id
        ; "data-active", string_of_bool (id = Layout_state.main_leaf_id l) ]) layout)
      [ canvas.Layout_plugin.pane_content id ~frame:(fun toolbar body ->
        column ~grow:1. ~min_width:0 ~min_height:0
        [ reactive (fun single -> match single, toolbar with
            | false, _ -> pane_header st id toolbar
            | true, None ->
                (match L.find_leaf_in (Runtime.signal_get st.layout) id with
                 | Some leaf when Core_plugins.is_handbook leaf.payload -> pane_header ~solo:true st id None
                 | _ -> Logseq_el.nothing)
            | true, Some controls -> standalone_toolbar controls) lone
        ; column ~key:"document" ~grow:1. ~min_height:0 ~min_width:0 ~style_class:"ls-pane-document"
          ~on_pointer_down:(fun (d : pointer_detail) -> if d.button = 0 then Layout_state.focus st id)
          ~on_focus_within:(fun focused -> if focused then Layout_state.focus st id)
          [body] ]) ])))))
  |> at_place id Fun.id places)

(* The divider is the gap itself. It shows only a resize cursor, and a
   focus ring for the keyboard. *)
let divider_reach = 3

let pane_divider st ~places id =
  let gap = int_of_float Pane_motion.gap in
  let sizes () = List.map (fun (_, w) -> float w)
      (arrange (geometry_input st (Runtime.signal_get st.Layout_state.layout, None)
        (Signal.get_state st.canvas_width))).columns in
  let index () = L.column_index (Runtime.signal_get st.layout) id in
  let grab = ref None in
  let resize sizes index delta =
    match Pane_motion.resize sizes index delta with
    | Pane_motion.Sizes sizes -> Layout_state.set_widths st sizes
    | Collapse column ->
        (match List.nth_opt (L.fractions (L.active (Runtime.signal_get st.layout)).root) column with
         | Some (L.Leaf leaf, _) -> grab := None; Layout_state.minimize_leaf st leaf.leaf_id
         | _ -> ()) in
  let nudge delta = Option.iter (fun index ->
    let sizes = sizes () in
    let pair = List.nth sizes index +. List.nth sizes (index + 1) in
    let a = List.nth sizes index in
    let wanted = Pane_motion.clamp Pane_motion.min_pane (pair -. Pane_motion.min_pane)
        (a +. delta *. pair) in
    resize sizes index (wanted -. a)) (index ()) in
  row ~key:(Printf.sprintf "divider-%d" id) ~style_class:"ls-pane-divider"
    ~accessibility_identifier:(Printf.sprintf "pane-divider-%d" id)
    ~data_attrs:["role", "separator"; "aria-orientation", "vertical"; "tabindex", "0";
                 "aria-label", t "ui/resize-panes"; "aria-controls", Printf.sprintf "leaf-%d" id]
    ~pointer_capture:true
    ~on_navigation_key:(fun (event : navigation_key) -> match event.key with
      | "ArrowLeft" -> nudge (-0.05)
      | "ArrowRight" -> nudge 0.05
      | "Home" -> nudge (-1.)
      | "End" -> nudge 1.
      | "Enter" -> Layout_state.equalize st
      | _ -> ())
    ~on_pointer_down:(fun (d : pointer_detail) ->
      if d.button = 0 then grab := Option.map (fun index -> d.x, index, sizes ()) (index ()))
    ~on_pointer_move:(fun (d : pointer_detail) ->
      Option.iter (fun (x, index, sizes) ->
        resize sizes index (d.x -. x)) !grab)
    ~on_pointer_up:(fun _ -> grab := None)
    ~on_pointer_cancel:(fun _ -> grab := None) []
  |> Ui_parts.string_prop Lui_protocol.AccessibilityLabel ~value:(t "ui/resize-panes")
  |> Ui_components.with_props
      [ Ui_components.Prop.z_index 1
      ; Ui_components.Prop.focus_shadow "inset 0 0 0 2px hsl(var(--ring))" ]
  |> at_place id (fun p -> { p with x = p.x + p.w - divider_reach; w = gap + 2 * divider_reach;
                              top = 0; bottom = 0 }) places

(* The gap under a stacked pane. It moves the split and never folds a pane. *)
let row_divider st ~places id =
  let gap = int_of_float Pane_motion.gap in
  let grab = ref None in
  let split () = L.row_split (Runtime.signal_get st.Layout_state.layout) id in
  let resize ((s : L.split), share) delta =
    let height = Layout_state.workspace_height st (Runtime.signal_get st.layout) in
    let room = Float.max 1. (share *. (float height +. Pane_motion.gap)) in
    let least = Float.min 0.5 ((Pane_motion.min_row +. Pane_motion.gap) /. room) in
    Layout_state.set_ratio st s.split_id
      (Pane_motion.clamp least (1. -. least) (s.ratio +. delta /. room)) in
  let nudge delta = Option.iter (fun (((s : L.split), _) as target) ->
    resize ({ s with ratio = s.ratio +. delta }, snd target) 0.) (split ()) in
  row ~key:(Printf.sprintf "row-divider-%d" id) ~style_class:"ls-pane-divider ls-pane-row-divider"
    ~accessibility_identifier:(Printf.sprintf "pane-row-divider-%d" id)
    ~data_attrs:["role", "separator"; "aria-orientation", "horizontal"; "tabindex", "0";
                 "aria-label", t "ui/resize-panes"; "aria-controls", Printf.sprintf "leaf-%d" id]
    ~pointer_capture:true
    ~on_navigation_key:(fun (event : navigation_key) -> match event.key with
      | "ArrowUp" -> nudge (-0.05)
      | "ArrowDown" -> nudge 0.05
      | _ -> ())
    ~on_pointer_down:(fun (d : pointer_detail) ->
      if d.button = 0 then grab := Option.map (fun target -> d.y, target) (split ()))
    ~on_pointer_move:(fun (d : pointer_detail) ->
      Option.iter (fun (y, target) -> resize target (d.y -. y)) !grab)
    ~on_pointer_up:(fun _ -> grab := None)
    ~on_pointer_cancel:(fun _ -> grab := None) []
  |> Ui_parts.string_prop Lui_protocol.AccessibilityLabel ~value:(t "ui/resize-panes")
  |> Ui_components.with_props
      [ Ui_components.Prop.z_index 1
      ; Ui_components.Prop.focus_shadow "inset 0 0 0 2px hsl(var(--ring))" ]
  |> at_place id (fun p -> { p with
      top = p.column - p.bottom - divider_reach; bottom = p.bottom - gap - divider_reach }) places

(* Moving frames go under the panes. Documents that a remount replaced play
   out their motion above them. *)
let plates = box ~key:"plates" ~style_class:"ls-pane-plates" ~inert:true []
let actors = box ~key:"actors" ~style_class:"ls-pane-actors" ~inert:true []

(* Folds belong to the active workspace and sit outside its horizontal scroller. *)
let fold_style = function
  | L.Home -> "calendar", "blue"
  | L.Screen L.All_pages -> "files", "blue"
  | L.Block _ -> "point", "blue"
  | L.Browser _ -> "world", "green"
  | L.Terminal _ -> "terminal", "slate"
  | L.Pdf _ -> "file-type-pdf", "tomato"
  | L.Plugin ("logseq.handbook", _) -> "help", "teal"
  | L.Plugin _ as p when p = Core_plugins.chats -> "messages", "purple"
  | L.Plugin _ as p when p = Core_plugins.cards -> "cards", "orange"
  | L.Plugin _ as p when p = Core_plugins.picker -> "search", "slate"
  | L.Plugin _ -> "puzzle", "purple"
  | L.Page _ | L.Anchored_page _ -> "book-2", "blue"
  | L.File _ | L.Screen _ -> "file", "slate"

let fold_name (leaf : L.leaf) =
  match leaf.payload with
  | L.Browser url -> Option.value (Plugin_protocol.network_url_host url)
      ~default:(t "settings.core-plugins/browser")
  | L.Terminal _ -> Printf.sprintf {js|%s · %d|js} (leaf_title leaf) leaf.leaf_id
  | L.File path -> Filename.basename path
  | _ -> leaf_title leaf

let fold_title layout (leaf : L.leaf) =
  let title = fold_name leaf in
  let duplicates = List.exists (fun (m : L.minimized) ->
      m.pane.leaf_id <> leaf.leaf_id && fold_name m.pane = title) (L.active layout).minimized in
  if duplicates then Printf.sprintf {js|%s · %d|js} title leaf.leaf_id else title

let fold_menu st id =
  Option.iter (fun anchor ->
    Views_popup.show_menu ~anchor ~align_end:true
      [ Views_popup.MItem (t "ui/restore-pane", fun () -> Layout_state.restore_leaf st id)
      ; MItem (t "ui/move-pane-to-tab", fun () -> Layout_state.extract_leaf st id)
      ; MSep
      ; MItem (t "ui/close-pane", fun () -> Layout_state.close_leaf st id) ])
    (Ui_services.dom_by_id (Pane_driver.thumb_id id))

(* Read only content already in memory. Never wake a terminal or web view for a preview. *)
let fold_preview st id title name hue =
  let detail = match L.find_leaf_in (Runtime.signal_get st.Layout_state.layout) id with
    | Some {payload = L.Plugin ("logseq.handbook", Some key); _} -> Handbook.topic_title key
    | Some {payload = L.File path; _} -> Some path
    | Some {payload = L.Browser url; _} when url <> "" -> Some url
    | Some {payload = (L.Page _ | L.Anchored_page _ | L.Block _); _} ->
        Option.bind (Pane_items.find_item id) (fun item ->
          List.find_map (fun (block : Model.block) ->
            let line = String.trim block.block_title in
            if line = "" || line = title then None else Some (Pane_content.block_label line)) item.blocks)
    | _ -> None in
  let width = min 252 (Runtime.signal_get st.canvas_width - 32) in
  let extra = match detail with
    | None -> []
    | Some value -> [Ui_components.with_props [Ui_components.Prop.opacity 0.72]
        (text ~value ~font_size:"13px" ~line_height:"19px"
           ~min_width:0 ~line_clamp:3 ~text_overflow:`ellipsis [])] in
  Ui_components.with_props
    [ Ui_components.Prop.position `absolute; Ui_components.Prop.inset_right 0.
    ; Ui_components.Prop.inset_bottom 40.; Ui_components.Prop.pointer_enabled false
    ; Ui_components.Prop.shadow "0 6px 22px rgb(0 0 0 / 0.12)" ]
    (column ~accessibility_identifier:"pane-fold-preview" ~width ~padding:14 ~gap:9
       ~background:surface ~corner_radius:12 ~border_width:1 ~border_color:"hsl(var(--border))"
       ([ row ~gap:8 ~cross:`center
            [ icon ~name:(`app name) ~point_size:17 ~foreground:("var(--rx-" ^ hue ^ "-11)") []
            ; text ~value:title ~min_width:0 ~truncate:true ~font_size:"15px" ~font_weight:600 [] ] ]
        @ extra @ [box ~height:1 ~background:"hsl(var(--border))" [];
          row ~gap:6 ~cross:`center ~opacity:0.58
            [Icons.icon ~size:14. "layout-columns";text ~font_size:"12px" ~value:(t "ui/restore-pane") []]]))

let fold st ~limit ~hover id =
  let describe l _gen = Option.map (fun (leaf : L.leaf) ->
    fold_title l leaf, fold_style leaf.payload) (L.find_leaf_in l id) in
  let button = function
    | None -> Logseq_el.nothing
    | Some (title, (name, hue)) ->
        let color step = "var(--rx-" ^ hue ^ "-" ^ step ^ ")" in
        let label =
          if limit < 74 then [] else
            [ text ~value:title ~font_size:"12px" ~line_height:"16px" ~font_weight:500
                ~min_width:0 ~max_width:(limit - 44) ~truncate:true ~white_space:`nowrap
                ~text_overflow:`ellipsis ~foreground:"var(--ls-primary-text-color)" [] ] in
        let key = Pane_driver.thumb_id id in
        Ui_components.with_props
          [ Ui_components.Prop.shadow "0 2px 6px rgb(0 0 0 / 0.10)"
          ; Ui_components.Prop.hover_background (color "04") ]
          (Ui_components.button ~key ~variant:`ghost ~text:""
            ~accessibility_identifier:key ~height:31 ~min_width:36 ~max_width:limit
            ~padding_horizontal:9 ~padding_vertical:0 ~gap:6 ~corner_radius:9
            ~border_width:1 ~border_color:(color "05") ~background:(color "02")
            ~style_class:"ls-pane-thumb" ~label:title ~data_attrs:["data-tooltip", ""]
            ~on_pointer_enter:(fun () -> hover (Some (id, title, name, hue)))
            ~on_pointer_leave:(fun () -> hover None)
            ~on_context_menu:(fun _ -> hover None; fold_menu st id)
            ~on_press:(fun () -> Layout_state.restore_leaf st id)
            (icon ~name:(`app name) ~point_size:16 ~foreground:(color "11") [] :: label))
  in
  Lui_elements.scoped (fun ctx ->
    let description = Logseq_el.own ctx (Signal.map2 describe
      (Signal.value st.Layout_state.layout) (title_revision ctx st)) in
    reactive ~equal:( = ) button description)

let folds st =
  let describe l width =
    let ids = List.map (fun (m : L.minimized) -> m.pane.leaf_id) (L.active l).minimized in
    let available = max 41 (width - 32) in
    let count = List.length ids in
    let capacity = max 1 (available / 41) in
    let hidden = if count <= capacity then 0 else count - max 0 (capacity - 1) in
    let limit = max 36 (min 144 (available / max 1 count - 5)) in
    List.take hidden ids, List.drop hidden ids, limit in
  let render (hidden, ids, limit) =
    let more = match hidden with
      | [] -> []
      | _ ->
          let key = "pane-folds-more" in
          let menu () =
            let layout = Runtime.signal_get st.Layout_state.layout in
            Option.iter (fun anchor ->
              Views_popup.show_menu ~anchor ~align_end:true
                (List.filter_map (fun id ->
                  Option.map (fun leaf -> Views_popup.MItem
                    (fold_title layout leaf, fun () -> Layout_state.restore_leaf st id))
                    (L.find_leaf_in layout id)) hidden))
              (Ui_services.dom_by_id key) in
          [ Ui_components.button ~key ~variant:`outline ~text:("+" ^ string_of_int (List.length hidden))
              ~accessibility_identifier:key ~label:(t "header/more") ~width:36 ~height:31
              ~padding:0 ~background:surface ~corner_radius:9 ~on_press:menu [] ] in
    match more, ids with
    | [], [] -> Logseq_el.nothing
    | _ -> Lui_elements.scoped (fun ctx ->
        let peek = Signal.state ctx.ui_scheduler None and timer = ref None in
        let cancel () = Option.iter Ui_services.timers_clear_timeout !timer; timer := None in
        Signal.on_dispose ctx.ui_scope cancel;
        let hover entry =
          cancel ();
          Runtime.signal_set peek None;
          if Option.is_some entry && Runtime.signal_get st.canvas_width >= 180 then
            timer := Some (Ui_services.timers_timeout (fun () ->
              timer := None; Runtime.signal_set peek entry; Runtime.flush ()) 320) in
        Ui_components.with_props
          [ Ui_components.Prop.position `absolute; Ui_components.Prop.inset_right 16.
          ; Ui_components.Prop.inset_bottom 14.; Ui_components.Prop.z_index 10 ]
          (row ~key:"pane-folds" ~accessibility_identifier:"pane-folds"
            ~cross:`center ~gap:5 (more @ List.map (fold st ~limit ~hover) ids @
              [reactive (function None -> Logseq_el.nothing
                | Some (id, title, name, hue) -> fold_preview st id title name hue) (Signal.value peek)])))
  in
  Lui_elements.scoped (fun ctx ->
    let layout = Signal.value st.Layout_state.layout in
    let items = Logseq_el.own ctx (Signal.map2 describe layout (Signal.value st.canvas_width)) in
    reactive ~equal:( = ) render items)

let split_canvas st canvas =
  Lui_elements.scoped (fun ctx ->
    let own s = Logseq_el.own ctx s in
    let layout = Signal.value st.Layout_state.layout in
    let places = geometry_signal ctx st in
    let ids f = own (Signal.cutoff ( = ) (own (Signal.map f layout))) in
    let columns l = List.map (fun (column, _) ->
      List.map (fun ((leaf : L.leaf), _) -> leaf.leaf_id) (L.rows column))
      (L.fractions (L.active l).root) in
    let all_but_last = function [] -> [] | ids -> List.rev (List.tl (List.rev ids)) in
    (* Mount in creation order. Moving a node would drop its scroll offset. *)
    let panes = ids L.stable_pane_ids in
    let dividers = ids (fun l ->
      List.sort Int.compare (all_but_last (List.map List.hd (columns l)))) in
    let row_dividers = ids (fun l ->
      List.sort Int.compare (List.concat_map all_but_last (columns l))) in
    (* The window can shrink around the canvas, and a new pane can grow it. *)
    let reveal_on_resize () =
      let previous = ref 0. in
      fun (frame : frame) ->
        if frame.width <> !previous then begin
          previous := frame.width;
          if !Pane_drag.active = None then
            Layout_state.reveal_pane (Layout_state.main_leaf_id (Runtime.signal_get st.layout))
        end in
    Pane_drag.listen_for_escape ~scope:ctx.ui_scope st;
    Layout_state.persist_when_hidden ~scope:ctx.ui_scope st;
    Ui_services.dom_subscribe_document_event ~scope:ctx.ui_scope "dblclick" (fun event ->
      if Option.is_some (Option.bind event.target (fun el -> el.closest ".ls-pane-divider")) then
        Layout_state.equalize st);
    (* The panes sit directly under the header. *)
    Ui_parts.int_prop Lui_protocol.PaddingBottom ~value:(reactive (fun l -> inset l / 2) layout)
    (Ui_parts.int_prop Lui_protocol.PaddingHorizontal ~value:(reactive (fun l -> inset l / 2) layout)
    (Ui_components.with_props [Ui_components.Prop.position `relative]
    (column ~key:"tiling-root" ~grow:1. ~min_width:0 ~min_height:0
      ~style_class:"ls-workspace-split" ~on_frame:(measure_canvas st)
      ~background:split_background
      [ scroll ~key:"pane-scroll" ~orientation:`horizontal ~grow:1. ~min_height:0 ~min_width:0
          ~accessibility_identifier:"workspace-panes"
          ~on_frame:(reveal_on_resize ())
          [ Ui_parts.int_prop Lui_protocol.MinWidth ~value:(reactive (fun g -> g.width) places)
            (Ui_components.with_props [ Ui_components.Prop.position `relative ]
              (column ~grow:1. ~min_height:0 ~on_frame:(reveal_on_resize ())
                ~accessibility_identifier:Pane_driver.canvas_id
                [ plates
                ; keyed ~source:panes ~key:Fun.id ~cmp:Int.compare
                    ~mount:(fun id -> pane_view st canvas ~places (Signal.get id))
                ; keyed ~source:dividers ~key:Fun.id ~cmp:Int.compare
                    ~mount:(fun id -> pane_divider st ~places (Signal.get id))
                ; keyed ~source:row_dividers ~key:Fun.id ~cmp:Int.compare
                    ~mount:(fun id -> row_divider st ~places (Signal.get id))
                ; actors ])) ]
      ; folds st
      ; Selection_bar.view ~panes:true ~model:(Runtime.model_signal ()) () ]))))

let single_tool_leaf layout =
  match (L.active layout).root with
  | L.Leaf leaf when Core_plugins.owns_pane leaf.L.payload -> Some leaf
  | _ -> None

let single_tool_key layout =
  Option.map (fun (leaf : L.leaf) -> leaf.leaf_id, leaf.payload) (single_tool_leaf layout)

(* One page fills the workspace. It steps aside for a tab dragged over it.
   A standalone tool has no route document, so it uses the same host pane
   content here as it does inside a split. *)
let single_canvas st canvas =
  Lui_elements.scoped (fun ctx ->
    let places = geometry_signal ctx st in
    let layout = Signal.value st.Layout_state.layout in
    let slot before =
      let width g = match g.places with
        | [ id, { w; _ }; _ ] when before && id = Layout_state.incoming -> w + 5
        | [ _; id, { w; _ } ] when not before && id = Layout_state.incoming -> w + 5
        | _ -> 0 in
      Ui_parts.int_prop Lui_protocol.WidthValue ~value:(reactive width places)
        (row ~key:(if before then "slot-left" else "slot-right") ~shrink:0.
          ~background:split_background []) in
    Pane_drag.listen_for_escape ~scope:ctx.ui_scope st;
    Ui_components.with_props [ Ui_components.Prop.position `relative ]
    (row ~key:"single-canvas" ~grow:1. ~min_width:0 ~min_height:0
      ~accessibility_identifier:Pane_driver.canvas_id ~on_frame:(measure_canvas st)
      ~background:split_background
      [ plates
      ; slot true
      ; Ui_components.with_props [ Ui_components.Prop.overflow `hidden ]
        (column ~key:"single-pane" ~grow:1. ~width:0 ~min_width:0 ~min_height:0
          ~accessibility_identifier:"single-pane" ~background:surface
          ~data_attrs:(reactive (fun l ->
            [ Pane_driver.pane_attr, string_of_int (Layout_state.main_leaf_id l) ]) layout)
          [ column ~key:"document" ~grow:1. ~min_height:0 ~min_width:0
              ~style_class:"ls-pane-document"
              [ reactive ~equal:(fun a b -> single_tool_key a = single_tool_key b)
                  (fun l ->
                    match single_tool_leaf l with
                    | Some leaf -> canvas.Layout_plugin.pane_content leaf.L.leaf_id
                        ~frame:(fun toolbar body -> match toolbar with
                          | None when Core_plugins.is_handbook leaf.payload ->
                              column ~grow:1. ~min_height:0
                                [pane_header ~solo:true st leaf.leaf_id None; body]
                          | None -> body
                          | Some controls -> column ~grow:1. ~min_height:0
                              [standalone_toolbar controls; body])
                    | None -> canvas.Layout_plugin.route_content)
                  layout ] ])
      ; slot false
      ; actors ]))

(* ---------- header controls ---------- *)

let render_split_controls ctx : t =
  let st = ctx.Layout_plugin.state in
  let blocked layout = not (Layout_state.can_split (L.active layout)) in
  Ui_components.chrome_button
    (Ui_components.icon_button ~key:"split-add" ~accessibility_identifier:"split-add"
      ~variant:`ghost ~size:`icon ~width:32 ~height:32
      ~label:(t "ui/split-right") ~icon:(`app "layout-columns")
      ~disabled:(reactive blocked (Signal.value st.layout))
      ~data_attrs:(["data-tooltip", t "ui/split-right"] @ Keymap_data.tooltip_attrs "tabs/split")
      ~on_press:(fun () -> Layout_state.pick_split st) [])

(* ---------- header workspace tabs ---------- *)

open Tab_metrics

type tab_window = {
  first : int;
  visible : L.workspace list;
  limit : int;
  show_more : bool;
  show_new : bool;
}

type tab_drag = {
  scope : Signal.scope;
  workspace : L.id;
  source : int;
  window : tab_window;
  viewport_width : float;
  origin : float;
  origin_y : float;
  partner : L.id option; (* the tab that a pull out of the strip splits *)
  mutable x : float;
  mutable slots : (float * float * float * float) array option;
}

(* Only the final drop changes the workspace layout. *)
let tab_preview drag slots =
  Tab_reorder.preview ~gap:(float tab_gap) ~source:drag.source
    ~delta:(drag.x -. drag.origin) slots

type tab_gestures = {
  preview : Tab_reorder.preview option Signal.signal;
  width : int option Signal.signal;
  measure : frame -> unit;
  start : L.id -> int -> tab_window -> partner:L.id option -> pointer_detail -> unit;
  move : L.id -> pointer_detail -> unit;
  drop : L.id -> pointer_detail -> unit;
  check_window : tab_window -> unit;
  cancel : unit -> unit;
}

(* Keep the gesture on the strip. Activating an inactive workspace can
   replace its tab's render scope while the pointer is still down. *)
let tab_gestures context st =
  let drag = ref None in
  let preview = Signal.state context.Lui_ui.ui_scheduler None in
  let width = Signal.state context.ui_scheduler None in
  let measured = ref None in
  let publish_width () =
    if !measured <> Signal.get_state width then Signal.set width !measured in
  let cancel () =
    Option.iter (fun d -> Signal.dispose_scope d.scope) !drag;
    drag := None;
    Signal.set preview None;
    publish_width () in
  (* Activation can hide a toolbar button. Keep the measured slots stable
     until release unless the window itself resizes. Ignore pre-mount frames. *)
  let measure (frame : frame) =
    if frame.width > 0. then begin
      measured := Some (int_of_float frame.width);
      match !drag with
      | Some d when d.viewport_width <> Ui_services.dom_viewport_width () -> cancel ()
      | Some _ -> ()
      | None -> publish_width ()
    end in
  let check_window window =
    let same_tab (a : L.workspace) (b : L.workspace) = a.ws_id = b.ws_id in
    match !drag with
    | Some d when d.window.first <> window.first
               || not (List.equal same_tab d.window.visible window.visible) -> cancel ()
    | _ -> () in
  let show d slots = Signal.set preview (Some (tab_preview d slots)) in
  let start workspace source (window : tab_window) ~partner (pointer : pointer_detail) =
    let origin = pointer.x in
    if Option.is_some !drag then cancel ();
    let scope = Signal.child_scope "tab-drag" context.ui_scope in
    let d = { scope; workspace; source; window; origin; origin_y = pointer.y; partner;
              x = origin; slots = None;
              viewport_width = Ui_services.dom_viewport_width () } in
    drag := Some d;
    let measure (w : L.workspace) =
      Ui_services.dom_measure_rect (Printf.sprintf "ws-%d" w.ws_id) in
    Ui_effect.task ~scope (Ui_task.all (Array.of_list (List.map measure window.visible)))
      ~ok:(fun slots ->
        d.slots <- Some slots;
        if d.x <> d.origin then show d slots)
      ~error:(fun _ -> cancel ()) in
  let pull_distance = 26. in
  let move workspace (pointer : pointer_detail) =
    if Option.is_some !Pane_drag.active then Pane_drag.move st pointer.x pointer.y else
    match !drag with
    | Some { workspace = ws; origin_y; partner = Some partner; _ }
      when ws = workspace && Float.abs (pointer.y -. origin_y) > pull_distance ->
        cancel ();
        let layout = Runtime.signal_get st.Layout_state.layout in
        Option.iter (fun (w : L.workspace) ->
          Option.iter (fun leaf ->
            Pane_drag.start st ~cargo:(Tab ws) ~leaf:w.focus ~title:(leaf_title leaf)
              ~return_to:ws ~partner ~x:pointer.x ~y:pointer.y ~reveal:(fun ready ->
                let switch l = L.switch_workspace l partner in
                !Layout_state.prepare (switch layout) (fun () ->
                  if Option.is_some !Pane_drag.active then begin
                    (Pane_driver.current ()).transition Cut
                      (fun () -> Layout_state.commit st switch);
                    ready ()
                  end)))
            (L.find_leaf w.focus w.root))
          (List.find_opt (fun (w : L.workspace) -> w.ws_id = ws) layout.workspaces)
    | Some d when d.workspace = workspace ->
        d.x <- pointer.x;
        Option.iter (show d) d.slots
    | _ -> () in
  let drop workspace (pointer : pointer_detail) =
    if Option.is_some !Pane_drag.active then begin
      Pane_drag.move st pointer.x pointer.y;
      Pane_drag.finish st
    end else
    match !drag with
    | Some d when d.workspace = workspace ->
        d.x <- pointer.x;
        cancel ();
        Option.iter (fun slots ->
          let p = tab_preview d slots in
          if p.Tab_reorder.from_index <> p.to_index then begin
            let layout = Runtime.signal_get st.Layout_state.layout in
            let others = List.filter (fun (w : L.workspace) -> w.ws_id <> workspace)
                layout.L.workspaces in
            let before = match List.nth_opt others (d.window.first + p.to_index) with
              | Some tab -> tab.ws_id | None -> -1 in
            Layout_state.reorder_workspace st workspace before
          end) d.slots
    | _ -> () in
  { preview = Signal.value preview; width = Signal.value width; measure;
    start; move; drop; check_window; cancel }

let hover_opacity context hover =
  let target over = if over then 1. else 0. in
  if Ui_services.env_css_animations () then Logseq_el.own context (Signal.map target hover)
  else Ui_effect.transition_progress context ~duration_ms:140 ~target hover

let is_split = Layout_state.is_split

let workspace_label (w : L.workspace) =
  String.concat {js| · |js} (List.map leaf_title (L.workspace_leaves w))

let open_workspace_menu st ws_id =
  let layout = Runtime.signal_get st.Layout_state.layout in
  let active = ws_id = layout.L.active_ws in
  let item key action = Views_popup.MItem (t key, action) in
  let actions = match List.find_opt (fun (w : L.workspace) -> w.ws_id = ws_id) layout.workspaces with
    | Some w ->
        let split =
          if active && Layout_state.can_split w then
            [item "ui/split-right" (fun () -> Layout_state.pick_split st)]
            @ (if Layout_state.can_split_down st w.focus then
                 [item "ui/split-down" (fun () -> Layout_state.split_down st w.focus)] else [])
          else if Layout_state.joinable layout ws_id then
            [item "ui/open-as-split" (fun () -> Layout_state.join_workspace st ws_id)]
          else [] in
        let separate = if is_split w then
            [item "ui/separate-tabs" (fun () -> Layout_state.separate_workspace st ws_id)]
          else [] in
        let close = if List.length layout.workspaces < 2 then [] else
            [Views_popup.MSep; item "ui/close-tab" (fun () -> Layout_state.close_workspace st ws_id)] in
        (match split @ separate @ close with
         | Views_popup.MSep :: rest -> rest
         | items -> items)
    | None -> [] in
  match Ui_services.dom_by_id (Printf.sprintf "ws-%d" ws_id), actions with
  | Some anchor, _ :: _ -> Views_popup.show_menu ~anchor actions
  | _ -> ()

(* A pulled-out tab joins the tab it was picked up over. An active tab
   has no page under it, so it joins its opener or its nearest neighbor. *)
let drag_partner st (w : L.workspace) =
  let layout = Runtime.signal_get st.Layout_state.layout in
  let accepts (other : L.workspace) = other.ws_id <> w.ws_id && Layout_state.can_split other in
  if List.length (L.workspace_leaves w) > 1 || w.floating <> [] || not (Layout_state.can_split w)
  then None
  else
    let active = L.active layout in
    if accepts active then Some active.ws_id
    else
      let index = Option.value ~default:0
          (List.find_index (fun (o : L.workspace) -> o.ws_id = w.ws_id) layout.workspaces) in
      let distance i (o : L.workspace) =
        if Some o.ws_id = w.opener then 0 else 2 * abs (i - index) - (if i < index then 1 else 0) in
      List.mapi (fun i o -> distance i o, o) layout.workspaces
      |> List.filter (fun (_, o) -> accepts o)
      |> List.sort (fun (a, _) (b, _) -> Int.compare a b)
      |> function (_, o) :: _ -> Some o.ws_id | [] -> None

let workspace_tab st (w : L.workspace) ~active ~closable ~hovered_tab
    ~window ~gestures index =
  let key = Printf.sprintf "ws-%d" w.ws_id in
  let label = workspace_label w in
  let paired = is_split w in
  let badge = Workspace_sdk.Tab.badge ~id:w.ws_id ~index:(window.first + index)
      ~active ~paired ~closable in
  Lui_elements.scoped (fun context ->
    let hover = Logseq_el.own context
      (Signal.map (( = ) (Some w.ws_id)) (Signal.value hovered_tab)) in
    let surface =
      if active then Ui_theme.Semantic.active_tab_bg
      else Ui_theme.Semantic.tab_hover_bg in
    let opacity = hover_opacity context hover in
    (* Fade a solid fill with the close affordance. Interpolating from
       transparent black darkens the surface halfway through the fade. *)
    let background =
      if active then Logseq_el.nothing else
        Ui_components.with_props
          [ Ui_components.Prop.position `absolute
          ; Ui_components.Prop.inset_top 0.
          ; Ui_components.Prop.inset_bottom 0.
          ; Ui_components.Prop.inset_left 0.
          ; Ui_components.Prop.inset_right 0.
          ; Ui_components.Prop.pointer_enabled false ]
          (box ~key:"hover" ~inert:true ~corner_radius:13 ~background:surface
             ~opacity:(reactive Fun.id opacity) ~transition:"opacity 140ms ease-out" [])
    in
    Ui_components.with_props
      [ Ui_components.Prop.overflow `hidden
      ; Ui_components.Prop.position `relative ]
      (row ~key ~accessibility_identifier:key
         ~cross:`center ~height:26 ~padding_horizontal:10 ~corner_radius:13
         ~border_width:1
         ~border_color:(if active then Ui_theme.Semantic.active_tab_border else "hsl(var(--foreground) / 0.09)")
         ~max_width:window.limit ~shrink:0. ~min_width:48
         ~data_attrs:["data-tooltip", label; "data-workspace-id", string_of_int w.ws_id;
                      "tabindex", "-1"; "aria-current", (if active then "page" else "false")]
         ~background:(if active then surface else "transparent")
         ~on_pointer_enter:(fun _ -> Signal.set hovered_tab (Some w.ws_id))
         ~on_pointer_leave:(fun _ ->
           Signal.update hovered_tab (fun id -> if id = Some w.ws_id then None else id))
         [ background
         ; (* the drag/activation surface is its own row: the close button
              must stay OUTSIDE it, because the capture row retargets the
              whole pointer sequence to itself and the button's press would
              never complete *)
           Ui_components.with_props [Ui_components.Prop.position `relative]
           (row ~key:"drag" ~grow:1. ~cross:`center ~min_width:0
             ~gap:(if paired then 4 else 0)
             ~pointer_capture:true
             ~on_pointer_down:(fun (d : pointer_detail) ->
               if d.button = 0 then begin
                 (* activation on down is the Rex feel: a background tab
                    springs forward immediately and the drag can continue *)
                 let partner = drag_partner st w in
                 if not active then Layout_state.switch_workspace st w.ws_id;
                 gestures.start w.ws_id index window ~partner d
               end)
             ~on_pointer_move:(fun (d : pointer_detail) -> gestures.move w.ws_id d)
             ~on_pointer_up:(fun (d : pointer_detail) ->
               if d.button = 0 then gestures.drop w.ws_id d)
             ~on_pointer_cancel:(fun _ -> gestures.cancel (); Pane_drag.cancel st)
             [ (if not paired then Logseq_el.nothing else
                  icon ~key:"pair" ~name:(`app "layout-columns") ~point_size:12
                    ~foreground:"hsl(var(--muted-foreground))" [])
             ; (match badge with
                | None -> Logseq_el.nothing
                | Some value ->
                    text ~key:"badge" ~value ~font_size:"0.6875rem" ~max_width:48
                      ~margin_right:4 ~truncate:true ~foreground:Ui_components.control_secondary [])
             ; text ~key:"t" ~value:(Pane_content.truncate_title label) ~grow:1.
                 ~font_size:"0.75rem" ~line_height:"1.125rem" ~white_space:`nowrap
                 ~truncate:true ~min_width:0 ~text_overflow:`ellipsis
                 ~transition:"color 180ms ease-out"
                 ~foreground:"var(--ls-primary-text-color)"
                 []
             ])
         ; (if not closable then Logseq_el.nothing else
              (* Overlay the title edge so hover never moves another tab.
                 Keep the control mounted for both directions of the fade. *)
              Ui_components.with_props
                [ Ui_components.Prop.position `absolute
                ; Ui_components.Prop.inset_right 2.
                ; Ui_components.Prop.inset_top 4. ]
                (box ~key:"wxw" ~width:18 ~height:16 ~main:`center ~cross:`center
                   ~background:surface
                   ~inert:(reactive not hover)
                   ~opacity:(reactive Fun.id opacity)
                   ~transition:"opacity 140ms ease-out"
                   [ Ui_components.with_props
                       [ Ui_components.Prop.position `absolute
                       ; Ui_components.Prop.inset_right 18.
                       ; Ui_components.Prop.pointer_enabled false ]
                       (box ~inert:true ~width:12 ~height:16
                          ~background:("linear-gradient(90deg, transparent, " ^ surface ^ ")") [])
                   ; Ui_components.with_props [Ui_components.Prop.position `relative]
                     (Ui_components.button ~key:"wx" ~variant:`ghost ~text:""
                       ~accessibility_identifier:(key ^ "-close")
                       ~label:(t "ui/close-tab") ~tooltip:(t "ui/close-tab")
                       ~padding:0 ~width:16 ~height:16 ~min_width:16 ~min_height:16
                       ~main:`center ~cross:`center ~corner_radius:8
                       ~on_press:(fun _ -> Layout_state.close_workspace st w.ws_id)
                       [ icon ~key:"wxi" ~name:(`app "x") ~point_size:13
                           ~foreground:"hsl(var(--muted-foreground))" [] ]) ])) ])
    |> Tab_reorder.motion ~animate_idle_layout:false
         (Signal.constant context.Lui_ui.ui_scheduler index) gestures.preview)

let workspace_menu st layout dismiss =
  let row_height = 32 in
  let item (w : L.workspace) =
    let key = Printf.sprintf "ws-item-%d" w.ws_id in
    let title = workspace_label w in
    Ui_components.menu_item ~key ~accessibility_identifier:key ~text:title
      ~selection_placement:`leading ~checked:(w.ws_id = layout.L.active_ws)
      ~style_class:"ui__dropdown-menu-item" ~height:row_height
      ~on_press:(fun _ -> dismiss (); Layout_state.switch_workspace st w.ws_id) [] in
  Ui_components.menu_surface
    (popover ~key:"ws-list" ~role:`menu ~min_width:220 ~max_width:360
       ~target:(Anchor { source = Target "ws-more"; side = `below;
                         align = `end_; offset = 4.; align_offset = 0. })
       ~on_dismiss:dismiss ~transition:Ui_components.popover_transition
       [ scroll ~orientation:`vertical ~max_height:(11 * row_height)
           [ column (List.map item layout.L.workspaces) ] ])

(* Reserve buttons before dividing the available width. Until the first
   frame arrives only mount the active tab. *)
let tab_window (layout : L.t) width previous =
  let total = List.length layout.workspaces in
  let active = List.find_index (fun (w : L.workspace) -> w.ws_id = layout.active_ws)
      layout.workspaces |> Option.get in
  let plan = Workspace_sdk.Layout.tabs ~count:total ~active ~width ~previous in
  { first = plan.first;
    visible = List.take plan.count (List.drop plan.first layout.workspaces);
    limit = plan.limit; show_more = plan.show_more; show_new = plan.show_new }

let render_tab_strip ctx : t =
  let ms = ctx.Layout_plugin.model in
  let st = ctx.Layout_plugin.state in
  Lui_elements.scoped (fun context ->
    let scheduler = context.Lui_ui.ui_scheduler in
    let tab_action (ev : Ui_services.ev) action =
      if not ev.default_prevented then
        let tab = Option.bind ev.target (fun el -> el.closest "[data-workspace-id]") in
        Option.iter (fun id ->
          ev.prevent_default ();
          action st (int_of_string id))
          (Option.bind tab (fun el -> el.Ui_services.attr "data-workspace-id")) in
    let listen = Ui_services.dom_subscribe_document_event ~scope:context.Lui_ui.ui_scope in
    listen "auxclick" (fun ev ->
      if ev.button = 1 then tab_action ev Layout_state.close_workspace);
    listen ~capture:true "contextmenu" (fun ev -> tab_action ev open_workspace_menu);
    let journals = Logseq_el.own context (Signal.cutoff Bool.equal
      (Logseq_el.own context (Signal.map (fun (model : Model.t) ->
        match model.route with Model.Home | Model.Journals -> true | _ -> false) ms))) in
    let gestures = tab_gestures context st in
    let hovered_tab = Signal.state scheduler None in
    let menu = Signal.state scheduler false in
    let dismiss () = Signal.set menu false in
    let start = ref 0 in
    let viewport = Logseq_el.own context (Signal.map2 (fun width rev -> width, rev)
      gestures.width (Workspace_sdk.Layout.revision context)) in
    let window = Logseq_el.own context (Signal.map2 (fun layout (width, _) ->
      let window = tab_window layout width !start in
      gestures.check_window window;
      start := window.first;
      layout, window)
      (Signal.value st.Layout_state.layout) viewport) in
    let new_tab () =
      Ui_components.icon_button ~key:"ws-new" ~accessibility_identifier:"ws-new"
        ~variant:`ghost ~size:`icon
        ~width:control_size ~height:control_size ~padding:2 ~corner_radius:4
        ~label:(t "ui/new-tab") ~icon:(`app "plus")
        ~on_press:(fun _ -> Layout_state.new_workspace st) []
      |> Ui_components.chrome_button in
    let more layout =
      [ Ui_components.icon_button ~key:"ws-more" ~accessibility_identifier:"ws-more"
          ~variant:`ghost ~size:`icon ~width:control_size ~height:control_size
          ~padding:2 ~corner_radius:4 ~label:(t "header/more") ~icon:(`app "chevron-down")
          ~on_press:(fun _ -> Signal.update menu not) []
        |> Ui_components.chrome_button
      ; reactive (fun show -> if show then workspace_menu st layout dismiss
          else Logseq_el.nothing) (Signal.value menu) ] in
    row ~key:"ws-strip" ~height:32 ~min_height:32 ~cross:`center ~min_width:0
      ~grow:1. ~width:0 ~on_frame:gestures.measure ~style_class:"ls-tab-strip"
      [ reactive (fun (layout, window) _gen on_journals _tabs ->
          let closable = List.length layout.L.workspaces > 1 in
          let active = L.active layout in
          let solitary_journals =
            on_journals && not closable && not (is_split active) && Layout_state.can_split active in
          let items =
            if solitary_journals then []
            else
              let tab index (w : L.workspace) =
                workspace_tab st w ~gestures ~window index
                  ~closable ~hovered_tab ~active:(w.ws_id = layout.active_ws) in
              List.mapi tab window.visible
              @ (if window.show_new then [new_tab ()] else [])
              @ (if window.show_more then more layout else [])
          in
          row ~key:"ws-items" ~cross:`center ~gap:tab_gap ~padding_horizontal:strip_padding ~min_width:0
            items)
          window (title_revision context st) journals (Workspace_sdk.Tab.revision context) ])

let render_canvas ctx canvas : t =
  let st = ctx.Layout_plugin.state in
  let split l =
    let tiled = L.tiled (L.active l) and tool = Option.is_some (single_tool_leaf l) in
    Workspace_sdk.Layout.canvas ~tiled ~tool = `Panes in
  Lui_elements.scoped (fun context ->
    (* Read the owner when its restored layout is published. The app model
       switches graphs before the new layout is ready. *)
    let mode = Logseq_el.own context (Signal.map2 (fun l _ -> st.repo, split l)
      (Signal.value st.Layout_state.layout) (Workspace_sdk.Layout.revision context)) in
    reactive ~equal:( = )
      (fun (_, panes) -> if panes then split_canvas st canvas else single_canvas st canvas) mode)
