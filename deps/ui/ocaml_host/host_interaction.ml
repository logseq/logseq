(* Interaction policy shared by the native loop and its regression tests. *)
(* The block editor receives extension events, so LUI's TextChanged
   session only tracks ordinary fields. Keep marked text local to its sink. *)
module Editor_ime = struct
  let create () = ref None

  let current session ~focused =
    match !session with
    | Some (sink, ime) when sink = focused -> Some ime
    | _ -> None

  let feed session ~sink event =
    let before = Option.value (current session ~focused:sink) ~default:Lui_ime.initial in
    let after, _ = Lui_ime.feed_event before event in
    session := if Lui_ime.composing after then Some (sink, after) else None
end

let windows_window_shortcut (mods : Lui_window.Input.mods) ~repeat key =
  if repeat || not mods.ctrl || mods.alt || mods.meta then None
  else match key, mods.shift with
    | "r", false -> Some `Restart
    | "n", true -> Some `New_window
    | _ -> None

(* Alt+Shift+K / J leave a native code block. macOS also reports Option
   chords as text input, which must not reach the destination editor. *)
let code_block_leave_chord (key : Lui_window.Input.key) (mods : Lui_window.Input.mods) =
  mods.alt && mods.shift && not (mods.ctrl || mods.meta)
  && match key with Lui_window.Input.Other (13 | 14) -> true | _ -> false

let text_entry kind =
  match kind with
  | "input" | "search-field" | "text-field" | "secure-field"
  | "textarea" | "combobox" | "extension:logseq-editor" -> true
  | _ -> false

(* Shared shortcuts can run before the focused input sees Copy. *)
let read_copy_allowed ~target ~focused = not (text_entry target || text_entry focused)

let handle_key_or_default input ~handle_key ~handle_default =
  match input with
  | Lui_window.Input.Key_down _ when handle_key input -> true
  | _ -> handle_default input

let navigation_step key mods =
  let open Lui_window.Input in
  if mods <> mods_none then None
  else match key with
  | Home -> Some `Start
  | End -> Some `End
  | Page_up -> Some (`Page (-1.))
  | Page_down -> Some (`Page 1.)
  | Arrow_up -> Some (`Line (-1.))
  | Arrow_down -> Some (`Line 1.)
  | _ -> None

let navigation_offset ~offset ~cap ~height ~scale step =
  let target = match step with
    | `Start -> 0.
    | `End -> cap
    | `Page direction -> offset +. direction *. 0.875 *. height
    | `Line direction -> offset +. direction *. 40. *. scale in
  Float.max 0. (Float.min cap target)

let outliner_vertical_key_first ~menu_open ~overlay_open ~selection_bar_chrome
    ~selection_active ~initial_selection_available ~focused_in_main =
  not menu_open
  && (not overlay_open || selection_bar_chrome)
  && (selection_active || (initial_selection_available && focused_in_main))

(* During a preserve-scroll zoom transition the host scale is published
   before layout rescales the mounted scroll offsets. Read those still
   old-scale device pixels with the scale that produced them. *)
let logical_scroll_offset ~current_scale ~pending_rescale offset =
  let scale = Option.value pending_rescale ~default:current_scale in
  offset /. scale

(* A pane can remain mounted, with its own focus and scroll state, after
   the user switches panes using the keyboard. *)
let rec in_active_pane store id =
  if id = 0 then true
  else if Option.is_some (Lui_query.data_attr store id "data-leaf-id") then
    Lui_query.data_attr store id "data-active" = Some "true"
  else match Lui_store.parent store id with
    | None -> true
    | Some parent -> in_active_pane store parent

(* A popup owns its own keys. A modal may page its contents, but
   must never fall through to the document behind it. *)
let navigation_pane store ~overlay ~modal ~focused_pane ~main ~scrollable =
  if overlay = 0 then
    if focused_pane <> 0 && in_active_pane store focused_pane then focused_pane
    else let target = main () in
      if in_active_pane store target then target else 0
  else if modal <> Some overlay then 0
  else if focused_pane <> 0 && Lui_query.in_scope store ~scope:overlay focused_pane then
    focused_pane
  else
    List.find_opt scrollable (Lui_store.preorder ~root:overlay store)
    |> Option.value ~default:0

let context_anchor store menu pointer =
  if menu <> 0 && Lui_store.kind store menu = "context-menu" then Some pointer
  else None

let property_menu_trigger store id =
  id <> 0 && Lui_store.kind store id = "menu-item"
  && Option.fold ~none:false ~some:(String.starts_with ~prefix:"property-submenu-trigger-")
       (Lui_store.string_prop store id "accessibility-identifier")

(* Closing a property submenu restores focus to its trigger for keyboard
   navigation. Pointer dismissal must not paint that focus as a hover. *)
let property_menu_paint_state store ~keyboard ~hovered id (state : Lui_paint.state) =
  if (state.focused || state.hovered) && not keyboard && property_menu_trigger store id then
    let over = hovered = id || (hovered <> 0 && Lui_query.is_desc store hovered id) in
    {state with hovered=over; focused=false; focus_within=false; focus_visible=false}
  else state

(* Only rows inside an open menu can expand on hover. A gap between
   panels is not an exit. Crossing a sibling row closes the child. *)
let hover_submenu ui store path =
  let module Ui = Lui_window.Ui in
  let menu = Ui.open_menu ui in
  if menu <> 0 && Ui.pressed ui = 0 then
    match List.find_opt (Lui_paint.menu_row store) path with
    | None -> ()
    | Some row ->
        let parent = Lui_overlay.parent_menu store row in
        if parent <> Some menu && Option.exists (Lui_query.is_desc store menu) parent then
          Ui.dismiss_menu_on_outside_press ui store path;
        if parent = Some (Ui.open_menu ui) && Lui_paint.submenu_trigger store row
           && Ui.accepts_accessibility_input ui store row then
          ignore (Ui.open_accessible_menu ui store row)

let handle_menu_pointer ui store path input dispatch =
  match input with
  | Lui_window.Input.Move _ ->
      (* The first move back to a sibling must reach the parent menu. *)
      hover_submenu ui store path;
      dispatch ()
  | Button_up (_, _, Left, _) ->
      let actions = dispatch () in
      (* A trigger opened by hover stays open when clicked. *)
      hover_submenu ui store path;
      actions
  | _ -> dispatch ()

let native_menu_position store menu ~rect_of ~window_scale =
  let parent = Lui_store.parent store menu in
  let has_trigger = Option.fold ~none:false
    ~some:(fun id -> Lui_store.kind store id = "menu-trigger") parent in
  let side = Lui_store.string_prop store menu "anchor" in
  match side, has_trigger with
  | _ when Lui_store.prop store menu "x" <> None || Lui_store.prop store menu "y" <> None ->
      `At_point
  | None, false -> `At_point
  | _ ->
      let rect =
        match Lui_store.string_prop store menu "anchor-rect" with
        | Some value ->
            Option.map (fun (x, y, width, height) -> Lui_scene.rect x y width height)
              (Lui_protocol.anchor_rect_of_string value)
        | None ->
            let target = if side <> None && Lui_store.kind store menu = "popover" then
                Lui_query.popover_anchor store menu
              else parent in
            Option.bind target rect_of in
      match rect with
      | None -> `Awaiting_anchor
      | Some rect ->
          let align = Option.value (Lui_store.string_prop store menu "anchor-alignment")
            ~default:"start" in
          let offset = Option.value (Lui_store.float_prop store menu "anchor-offset")
            ~default:(if side = None then 0. else 4.) in
          let align_offset =
            Option.value (Lui_store.float_prop store menu "anchor-alignment-offset") ~default:0. in
          let points length = `Float (length *. window_scale) in
          `At_anchor (`Assoc ["x", points rect.x; "y", points rect.y;
            "width", points rect.w; "height", points rect.h;
            "side", `String (Option.value side ~default:"below"); "align", `String align;
            "offset", points offset; "align_offset", points align_offset])

let native_menu_spec ?anchor store menu ~x ~y =
  let kind = Lui_store.kind store menu in
  let ordinary_menu = kind = "context-menu" ||
    (kind = "dropdown-menu" && Lui_query.data_attr store menu "data-app-menu" <> Some "false") in
  let role_menu = kind = "popover" && Lui_query.data_attr store menu "data-app-menu" = Some "true" in
  let unsupported = ref false in
  (* Layout containers also admit Press events. Only a registered
     handler makes a node a menu action; otherwise visit its children. *)
  let handles_press id =
    Lui_store.bool_prop store id "press-enabled"
    && Lui_query.event_supported store id (Lui_protocol.Press id)
  in
  let rec inline_icon id =
    match Lui_store.string_prop store id "icon" with
    | Some _ as icon -> icon
    | None when Lui_store.kind store id = "icon" -> Lui_store.string_prop store id "name"
    | None -> List.find_map (fun child ->
        if Lui_overlay.menu_panel_kind store child then None else inline_icon child)
        (Lui_store.child_ids store id)
  in
  let rec label id =
    match Lui_store.string_prop store id "text" with
    | Some text when text <> "" -> Some text
    | _ ->
        (match Lui_store.string_prop store id "accessibility-label" with
         | Some text when text <> "" -> Some text
         | _ -> List.find_map (fun child ->
             if Lui_overlay.menu_panel_kind store child then None else label child)
             (Lui_store.child_ids store id))
  in
  let rec entries id =
    if Lui_store.prop store id "visible" = Some (Lui_protocol.BoolValue false)
       || Lui_store.string_prop store id "display" = Some "none"
    then []
    else
      let props () =
        [ "label", `String (Option.value (label id) ~default:"");
          "enabled", `Bool (Lui_query.node_enabled store id) ]
        @ Option.fold ~none:[] ~some:(fun icon -> ["icon", `String icon])
            (inline_icon id)
      in
      let item () =
        let checked = Lui_store.prop store id "selected" = Some (Lui_protocol.BoolValue true) in
        [`Assoc ([ "t", `String "item"; "tag", `Int id; "checked", `Bool checked ] @ props ())]
      in
      match Lui_store.kind store id with
      | "separator" | "divider" -> [`Assoc ["t", `String "sep"]]
      | "menu-item" -> item ()
      | "text" when role_menu && not (handles_press id) ->
          (match label id with
           | Some text -> [`Assoc ["t", `String "item"; "tag", `Int id;
                                    "label", `String text; "enabled", `Bool false]]
           | None -> [])
      | "menu-trigger" ->
          (match Lui_overlay.menu_panel store id with
           | Some panel ->
               let items = List.concat_map entries (Lui_store.child_ids store panel) in
               if items = [] then []
               else [`Assoc (["t", `String "sub"; "items", `List items] @ props ())]
           | None -> [])
      | "popover" | "dropdown-menu" | "context-menu"
      | "input" | "text-field" | "search-field" | "secure-field" | "textarea" | "combobox"
      | "checkbox" | "switch-control" | "select" | "slider" ->
          unsupported := true;
          []
      | _ when handles_press id ->
          (match label id with
           | Some _ -> item ()
           | None -> unsupported := true; [])
      | _ -> List.concat_map entries (Lui_store.child_ids store id)
  in
  if not (ordinary_menu || role_menu) then None
  else match List.concat_map entries (Lui_store.child_ids store menu) with
    | [] -> None
    | _ when !unsupported -> None
    | items ->
        Some (`Assoc
          (["standard", `Bool true; "cx", `Float x; "cy", `Float y;
            "items", `List items]
           @ Option.fold ~none:[] ~some:(fun value -> ["anchor", value]) anchor))

type hit_snapshot = {
  hit_store : Lui_store.t;
  hit_rects : Lui_window.Rects.t;
  hit_revision : int;
  hit_epoch : int;
  hit_index : Lui_spatial.t;
}
type hit_cache = { mutable hit_snapshot : hit_snapshot option }
let hit_cache () = {hit_snapshot=None}
let hit_index cache ~store ~rects ~epoch =
  let revision = Lui_store.revision store in
  match cache.hit_snapshot with
  | Some previous when previous.hit_store == store && previous.hit_rects == rects
      && previous.hit_revision = revision && previous.hit_epoch = epoch -> previous.hit_index
  | _ ->
    let index = Lui_spatial.build Lui_paint.spatial_env store
      ~rect_of:(Lui_window.Rects.get rects) in
    cache.hit_snapshot <- Some {hit_store=store;hit_rects=rects;
      hit_revision=revision;hit_epoch=epoch;hit_index=index};
    index

let point_hit_index ~store ~rects ~x ~y =
  let candidates = Hashtbl.create 32 in
  let rec retain id =
    if not (Hashtbl.mem candidates id) then begin
      Hashtbl.add candidates id ();
      Option.iter retain (Lui_store.parent store id)
    end in
  Hashtbl.iter (fun id (r : Lui_scene.rect) ->
    (* The hit walk rounds each edge to the nearest device pixel. *)
    if x >= r.x -. 0.5 && y >= r.y -. 0.5
       && x < r.x +. r.w +. 0.5 && y < r.y +. r.h +. 0.5
       && Lui_scene.rect_contains (Lui_scene.rect_snap r) x y
    then retain id) rects;
  let env = Lui_paint.spatial_env in
  (* Retain the full ancestry, including nodes that clip descendants and
     parents of popups that escape a clip. The shared walk decides the hit. *)
  Lui_spatial.build
    { env with shown = (fun store id -> Hashtbl.mem candidates id && env.shown store id) }
    store ~rect_of:(fun id -> Lui_scene.rect_snap (Lui_window.Rects.get rects id))

type editor_cache = {
  mutable store : Lui_store.t option;
  mutable revision : int;
  mutable candidate : string option;
}

let find_editor store matches =
  let exception Found of int in
  try
    Lui_store.iter_preorder store (fun id ->
      if Lui_store.kind store id = "extension:logseq-editor" && matches id then raise (Found id));
    None
  with Found id -> Some id

let editor_cache () = { store = None; revision = -1; candidate = None }
let editor_candidate cache store =
  let same_store = match cache.store with Some previous -> previous == store | None -> false in
  let revision = Lui_store.revision store in
  if not same_store || cache.revision <> revision then begin
    cache.candidate <- Option.bind
      (find_editor store (fun id -> Option.is_some (Lui_store.string_prop store id "block-id")))
      (fun id -> Lui_store.string_prop store id "block-id");
    cache.store <- Some store;
    cache.revision <- revision
  end;
  cache.candidate

let editor_fill ~clip ~color rect =
  let rect = clip rect in
  if Lui_scene.rect_empty rect then []
  else
    [ Lui_scene.Fill
        { frect = rect;
          fradii = (0., 0., 0., 0.); fcontinuous = false;
          fcolor = color; fpaint = Lui_scene.Solid; fcolor2 = color;
          fgradient = (0., 0., 0., 0.); fborder = (0., 0., 0., 0.);
          fborder_color = Lui_scene.color 0 0 0 0;
          fdashed = false; fwide = 0; fopacity = 1. } ]

let caret_ops ?(clip = Fun.id) ~scale ~color (rect : Lui_scene.rect) =
  editor_fill ~clip ~color { rect with w = 2. *. scale }

let advance_frame ui host ~now ~reduced_motion =
  Lui_host.set_reduced_motion host reduced_motion;
  Lui_host.tick host ~now;
  Lui_window.Ui.tick_scrollbars ui ~now_ms:(now *. 1000.)

let apply_event_batch host event batch =
  let direct_resize =
    match event with
    | Lui_protocol.ValueChanged (id, _) ->
        Lui_store.kind (Lui_host.store host) id = "split"
    | _ -> false
  in
  Lui_host.apply_batch ~animate_resize:(not direct_resize) host batch

let paints_window_control_face store id =
  Lui_query.data_attr store id "data-window-control-face" = Some "true"

let prepare_paint ui host =
  let store = Lui_host.store host in
  let hard, soft = Lui_window.Ui.paint_hints ui store in
  (* Crossing a row's padding changes its hover state even when the pointer
     never touches the labels and icons that inherit its foreground. Window
     controls also paint their parent's press and focus state in the child. *)
  let repaint = Lui_host.note_paint host in
  Hashtbl.iter (fun id () ->
    if Lui_store.mem_prop store id "hover-foreground" || paints_window_control_face store id then
      Lui_store.iter_preorder ~root:id store repaint
    else repaint id) hard;
  let rec mark_direct_boxed parent =
    List.iter (fun child ->
      Lui_host.note_moved host child;
      if Lui_paint.unboxed store child then mark_direct_boxed child)
      (Lui_store.child_ids store parent)
  in
  Hashtbl.iter (fun id () ->
    if Hashtbl.mem hard id then mark_direct_boxed id
    else
      let parent = Lui_store.parent_id store id in
      if parent = 0 || not (Hashtbl.mem soft parent) then
        Lui_host.note_moved host id) soft

let rec attribute_matches payload name i j =
  j = String.length name ||
  (String.unsafe_get payload (i + j) = String.unsafe_get name j
   && attribute_matches payload name i (j + 1))

let rec attribute_scan payload name first limit i =
  if i > limit then false
  else if String.unsafe_get payload i = first
          && attribute_matches payload name i 1 then true
  else attribute_scan payload name first limit (i + 1)

let has_attribute payload name =
  let nlen = String.length name and plen = String.length payload in
  if nlen = 0 then true
  else if nlen > plen then false
  else
    attribute_scan payload name (String.unsafe_get name 0) (plen - nlen) 0

let prop_has_attribute store id name prop =
  match Lui_store.string_prop store id prop with
  | Some attributes -> has_attribute attributes name
  | None -> false

let node_has_attribute store id name =
  prop_has_attribute store id name "attrs" || prop_has_attribute store id name "data-attrs"

let titlebar_node store id =
  prop_has_attribute store id "data-window-titlebar" "data-attrs"

let window_control store id =
  match Lui_store.kind store id with
  | "button" | "slider" -> true
  | _ -> Lui_store.bool_prop store id "press-enabled" || Lui_store.bool_prop store id "pointer-capture"
         || prop_has_attribute store id "data-window-no-drag" "data-attrs"

module Node_ids = Set.Make (Int)
module Node_map = Map.Make (Int)

type viewport_marker = Lazy_row | Pagination

type viewport_markers = {
  mutable markers : viewport_marker Node_map.t;
  mutable in_order : (int * viewport_marker) list option;
}

type geometry_nodes = {
  frames : (int, Lui_protocol.event option) Hashtbl.t;
  mutable scrollables : Node_ids.t;
  mutable drag_candidates : Node_ids.t;
  mutable autofocus_fields : Node_ids.t;
  mutable pdf_nodes : Node_ids.t;
  mutable canvas_wheel_nodes : Node_ids.t;
  mutable fit_containers : Node_ids.t;
  viewport : viewport_markers;
}

let geometry_nodes () =
  { frames = Hashtbl.create 8
  ; scrollables = Node_ids.empty
  ; drag_candidates = Node_ids.empty
  ; autofocus_fields = Node_ids.empty
  ; pdf_nodes = Node_ids.empty
  ; canvas_wheel_nodes = Node_ids.empty
  ; fit_containers = Node_ids.empty
  ; viewport = { markers = Node_map.empty; in_order = Some [] } }

(* The store already reflects the entire batch. Reclassify only nodes whose
   kind or relevant props were touched. A detach or replacement can remove
   descendants without listing each of them in the patch. *)
let update_geometry_nodes ?(dropped_scrollable=ignore) nodes store (batch : Lui_protocol.patch_batch) =
  let classify_scroll id =
    nodes.scrollables <-
      if Lui_window.Ui.scrollable store id then Node_ids.add id nodes.scrollables
      else Node_ids.remove id nodes.scrollables in
  let classify_drag ?data_attrs id =
    let is_titlebar = match data_attrs with
      | Some (Some attrs) -> has_attribute attrs "data-window-titlebar"
      | Some None -> false
      | None -> titlebar_node store id in
    nodes.drag_candidates <-
      if is_titlebar || window_control store id then Node_ids.add id nodes.drag_candidates
      else Node_ids.remove id nodes.drag_candidates in
  let classify_autofocus id =
    nodes.autofocus_fields <-
      if Lui_store.bool_prop store id "autofocus" then Node_ids.add id nodes.autofocus_fields
      else Node_ids.remove id nodes.autofocus_fields in
  let classify_canvas_wheel ?data_attrs id =
    let has = match data_attrs with
      | Some (Some attrs) -> has_attribute attrs "data-plugin-canvas-wheel"
      | Some None -> false
      | None -> prop_has_attribute store id "data-plugin-canvas-wheel" "data-attrs" in
    nodes.canvas_wheel_nodes <-
      if has then Node_ids.add id nodes.canvas_wheel_nodes
      else Node_ids.remove id nodes.canvas_wheel_nodes in
  let classify_viewport ?data_attrs id =
    let data = match data_attrs with
      | Some d -> d
      | None -> Lui_store.string_prop store id "data-attrs" in
    let attrs = Lui_store.string_prop store id "attrs" in
    let has name =
      (match attrs with Some a -> has_attribute a name | None -> false)
      || (match data with Some d -> has_attribute d name | None -> false) in
    let marker =
      if has "data-lazy-mount" then Some Lazy_row
      else if has "data-virt-count" then Some Pagination
      else None in
    nodes.viewport.markers <- match marker with
      | Some value -> Node_map.add id value nodes.viewport.markers
      | None -> Node_map.remove id nodes.viewport.markers in
  let viewport_before = nodes.viewport.markers in
  let structural = ref false in
  let order_changed = ref false in
  let created = ref Node_ids.empty in
  List.iter (function
    | Lui_protocol.CreateNode (id, _) | CreateExtension (id, _, _) ->
        structural := true;
        created := Node_ids.add id !created;
        let kind = Lui_store.kind store id in
        let data_attrs = Lui_store.string_prop store id "data-attrs" in
        classify_scroll id;
        classify_drag ~data_attrs id;
        classify_autofocus id;
        nodes.pdf_nodes <-
          if kind = "extension:logseq-pdf" then Node_ids.add id nodes.pdf_nodes
          else Node_ids.remove id nodes.pdf_nodes;
        classify_canvas_wheel ~data_attrs id;
        nodes.fit_containers <-
          if kind = "view-that-fits" then Node_ids.add id nodes.fit_containers
          else Node_ids.remove id nodes.fit_containers;
        classify_viewport ~data_attrs id
    | DropNode _ | DetachSubtree _ -> structural := true
    | SetProp (id, FrameEnabled, _) | RemoveProp (id, FrameEnabled) ->
        if Lui_store.bool_prop store id "frame-enabled" then Hashtbl.replace nodes.frames id None
        else Hashtbl.remove nodes.frames id
    | SetProp (id, (Overflow | RoleValue), _) | RemoveProp (id, (Overflow | RoleValue))
    | SetExtensionProp (id, ("overflow" | "role"), _)
    | RemoveExtensionProp (id, ("overflow" | "role")) ->
        if not (Node_ids.mem id !created) then classify_scroll id
    | SetProp (id, DataAttrs, _) | RemoveProp (id, DataAttrs)
    | SetExtensionProp (id, "data-attrs", _) | RemoveExtensionProp (id, "data-attrs") ->
        if not (Node_ids.mem id !created) then begin
          let data_attrs = Lui_store.string_prop store id "data-attrs" in
          classify_drag ~data_attrs id;
          classify_canvas_wheel ~data_attrs id;
          classify_viewport ~data_attrs id
        end
    | SetExtensionProp (id, "attrs", _) | RemoveExtensionProp (id, "attrs") ->
        if not (Node_ids.mem id !created) then classify_viewport id
    | SetProp (id, (PressEnabled | PointerCapture), _) | RemoveProp (id, (PressEnabled | PointerCapture))
    | SetExtensionProp (id, ("press-enabled" | "pointer-capture"), _)
    | RemoveExtensionProp (id, ("press-enabled" | "pointer-capture")) ->
        if not (Node_ids.mem id !created) then classify_drag id
    | SetProp (id, Autofocus, _) | RemoveProp (id, Autofocus)
    | SetExtensionProp (id, "autofocus", _) | RemoveExtensionProp (id, "autofocus") ->
        if not (Node_ids.mem id !created) then classify_autofocus id
    | InsertChild _ | MoveChild _ | RemoveChild _ -> order_changed := true
    | _ -> ()) batch.ops;
  if !structural then begin
    Node_ids.iter (fun id ->
      if not (Lui_store.mem store id) then dropped_scrollable id) nodes.scrollables;
    Hashtbl.filter_map_inplace (fun id frame -> if Lui_store.mem store id then Some frame else None) nodes.frames;
    nodes.scrollables <- Node_ids.filter (Lui_store.mem store) nodes.scrollables;
    nodes.drag_candidates <- Node_ids.filter (Lui_store.mem store) nodes.drag_candidates;
    nodes.autofocus_fields <- Node_ids.filter (Lui_store.mem store) nodes.autofocus_fields;
    nodes.pdf_nodes <- Node_ids.filter (Lui_store.mem store) nodes.pdf_nodes;
    nodes.canvas_wheel_nodes <- Node_ids.filter (Lui_store.mem store) nodes.canvas_wheel_nodes;
    nodes.fit_containers <- Node_ids.filter (Lui_store.mem store) nodes.fit_containers;
    nodes.viewport.markers <- Node_map.filter (fun id _ -> Lui_store.mem store id) nodes.viewport.markers
  end;
  if !structural || !order_changed || viewport_before != nodes.viewport.markers then
    nodes.viewport.in_order <- None

(* The custom paint loop bypasses Lui_window.populate. Report the same
   parent-relative logical frames, and dispatch only after enumeration. *)
let frame_changes nodes ~store ~rect_of ~scale =
  let changes = ref [] in
  Hashtbl.filter_map_inplace (fun id previous ->
    let r : Lui_scene.rect = rect_of id in
    let parent = match Lui_store.parent store id with
      | Some parent -> rect_of parent
      | None -> Lui_scene.rect 0. 0. 0. 0. in
    let frame = Lui_protocol.FrameChanged (id, (r.x -. parent.x) /. scale,
      (r.y -. parent.y) /. scale, r.w /. scale, r.h /. scale) in
    if previous <> Some frame then changes := frame :: !changes;
    Some (Some frame)) nodes.frames;
  List.rev !changes

let shifted_box (box : Lui_scene.rect) (x,y) =
  if x=0. && y=0. then box else {box with x=box.x-.x; y=box.y-.y}

let refresh_rects ?(transforms=Hashtbl.create 256) ~store ~base ~scroll_x ~scroll_y rects =
  let unshifted = 0.,0. in
  Hashtbl.clear transforms;
  Hashtbl.clear rects;
  Lui_store.iter_preorder store (fun id ->
    let inherited =
      match Lui_store.parent store id with
      | None -> unshifted
      | Some parent -> Hashtbl.find transforms parent
    in
    let offset_x,offset_y = inherited in
    (* The shared hit walk owns clipping and promoted-popup escape.
       Baking ancestor clips into these boxes loses popup hit regions. *)
    Hashtbl.replace rects id (shifted_box (base id) inherited);
    (* Resolve the children's transform once per parent. Ordinary wrappers
       share the inherited value rather than allocating identical tuples. *)
    if Lui_store.child_count store id>0 then begin
      let child_x = offset_x+.scroll_x id and child_y = offset_y+.scroll_y id in
      let children = if child_x=offset_x && child_y=offset_y then inherited
        else child_x,child_y in
      Hashtbl.replace transforms id children
    end)

(* Record raw node lifetime and inherited-scroll changes before the
   batch mutates the tree. The layout journal covers nodes with boxes. *)
let note_rect_edits touched store (batch : Lui_protocol.patch_batch) =
  let touch id = Hashtbl.replace touched id () in
  let touch_subtree id = Lui_store.iter_preorder ~root:id store touch in
  List.iter (function
    | Lui_protocol.CreateNode (id, _) | CreateExtension (id, _, _) ->
        touch id;
        if Lui_store.mem store id then touch_subtree id
    | DropNode id | DetachSubtree id | RemoveChild (_,id) -> touch_subtree id
    | InsertChild (parent,id,_) | MoveChild (parent,id,_) ->
        if Lui_store.parent store id <> Some parent then touch_subtree id
    | _ -> ()) batch.ops

let refresh_changed_rects ~moved ~touched ~store ~base ~shift rects =
  let refresh id =
    if Lui_store.mem store id then
      Hashtbl.replace rects id (shifted_box (base id) (shift id))
    else Hashtbl.remove rects id in
  Hashtbl.iter (fun id () -> refresh id) moved;
  Hashtbl.iter (fun id () -> if not (Hashtbl.mem moved id) then refresh id) touched

let seal_overlay (scene : Lui_scene.t) = scene.glyphs <- List.rev scene.glyphs

module Int_tbl = Hashtbl.Make (Int)

let scroll_shifts ~store ~scroll_epoch ~scroll_x ~scroll_y =
  let shifts : (float * float) Int_tbl.t = Int_tbl.create 256 in
  let revision = ref (-1) and epoch = ref (-1) in
  let rec read id =
    let current_store = store () in
    let current_revision = Lui_store.revision current_store and current_epoch = scroll_epoch () in
    if !revision <> current_revision || !epoch <> current_epoch then begin
      Int_tbl.reset shifts; revision := current_revision; epoch := current_epoch
    end;
    match Int_tbl.find shifts id with
    | shift -> shift
    | exception Not_found ->
      let shift = match Lui_store.parent current_store id with
        | None -> 0.,0.
        | Some parent ->
          let inherited = read parent in
          let dx = scroll_x parent and dy = scroll_y parent in
          if dx=0. && dy=0. then inherited
          else let x,y = inherited in x +. dx, y +. dy
      in
      Int_tbl.replace shifts id shift;
      shift
  in
  read

(* Both frames and ancestor viewports are in scroll-shifted device pixels.
   A promoted popup surface escapes clipping by its own ancestors — the
   paint and hit walks give it a fresh overlay clip context — so the
   surface itself is never clipped here. Descendants inside the popup are
   still clipped by the popup surface when it scrolls, but the ascent
   stops at that boundary instead of continuing into the popup's
   ancestors. *)
let clip_to_scroll_ancestors ~store ~rect_of id frame =
  let promoted id = Lui_paint.promotes store id (Lui_store.kind store id) in
  if promoted id then frame
  else
    let rec ascend id frame =
      match Lui_store.parent store id with
      | None -> frame
      | Some parent ->
        let frame =
          if Lui_window.Ui.scrollable store parent then
            Lui_scene.rect_intersect frame (rect_of parent)
          else frame
        in
        if promoted parent then frame
        else ascend parent frame
    in
    ascend id frame

let content_bounds = Lui_window.content_bounds

let measure_width width = if Float.is_finite width && width > 0. then width else 0.

let scroll_extent (viewport : Lui_scene.rect) ~right ~bottom =
  max 0. (right -. viewport.x -. viewport.w),
  max 0. (bottom -. viewport.y -. viewport.h)
(* Layout bounds are backing pixels. SDL window and display bounds are
   points on macOS. Resize downward from the existing top so editing does
   not move the title or text; only bottom overflow moves the panel up. *)
let capture_frame ~minimum ~usable_y ~usable_height ~y ~height ~backing
    ~(viewport : Lui_scene.rect) ~content_top ~content_bottom =
  let padding = content_top -. viewport.y in
  let content = content_bottom -. viewport.y +. padding in
  let delta = int_of_float (ceil ((content -. viewport.h) /. backing)) in
  let target = min (usable_height * 4 / 5) (max minimum (height + delta)) in
  let top = max usable_y (min y (usable_y + usable_height - target)) in
  top, target

let rect_approaches_viewport ~width ~height (r : Lui_scene.rect) =
  (* Zero-area elements still count when their position is inside the
     preload band: an image without dimensions or alt text otherwise cannot
     start loading and discover its intrinsic size. *)
  r.x <= width +. 256. && r.x +. r.w >= -256.
  && r.y <= height +. 768. && r.y +. r.h >= -256.

(* A mount and retained-scope reset can both apply between viewport sweeps. *)
let rearm_viewport_rows lazy_fired batch =
  List.iter (function
    | Lui_protocol.SetExtensionProp (id,"height",Lui_protocol.StringValue height) when height<>"auto" ->
      Hashtbl.remove lazy_fired id
    | _ -> ()) batch.Lui_protocol.ops

let viewport_candidates viewport store =
  match viewport.in_order with
  | Some ids -> ids
  | None ->
    let ids = match Node_map.min_binding_opt viewport.markers with
      | None -> []
      | Some ((first, _) as entry) when first = fst (Node_map.max_binding viewport.markers) ->
          [entry]
      | Some _ ->
          let reversed = ref [] in
          (* Mount and unmount events keep their original tree order. *)
          Lui_store.iter_preorder store (fun id ->
            match Node_map.find_opt id viewport.markers with
            | Some marker -> reversed := (id, marker) :: !reversed
            | None -> ());
          List.rev !reversed in
    viewport.in_order <- Some ids;
    ids

let viewport_events ?(pinned=fun _ -> false) viewport ~store ~rect_of ~height ~lazy_fired ~virt_end_fired ~emit =
  if viewport.in_order = None then begin
    let keep id value = if Node_map.mem id viewport.markers then Some value else None in
    Hashtbl.filter_map_inplace keep lazy_fired;
    Hashtbl.filter_map_inplace keep virt_end_fired
  end;
  let ids = viewport_candidates viewport store in
  let edge = height +. 768. in
  List.iter (fun (id, marker) ->
    let r : Lui_scene.rect = rect_of id in
    match marker with
    | Lazy_row ->
      let visible = r.y < edge && r.y +. r.h > -256. in
      (* Warmup content can already be mounted before the first entry
         event. Its automatic height identifies that mounted state. *)
      if not (Hashtbl.mem lazy_fired id) && visible then begin
        Hashtbl.replace lazy_fired id (); emit "lazy-mount" id
      end else if not visible
          && (Hashtbl.mem lazy_fired id || Lui_store.string_prop store id "height"=Some "auto")
          && not (pinned id) then begin
        Hashtbl.remove lazy_fired id; emit "lazy-unmount" id
      end
    | Pagination ->
      let bottom = r.y +. r.h in
      let previous = Option.value (Hashtbl.find_opt virt_end_fired id) ~default:(-1.) in
      (* A fast scroll can cross the next page boundary with its bottom
         higher on screen. Only the content extent measures growth. *)
      if bottom >= edge then Hashtbl.remove virt_end_fired id
      else if r.h > previous then begin
        Hashtbl.replace virt_end_fired id r.h; emit "virt-end" id
      end) ids

let lazy_mount_groups store ids =
  let target id =
    let rec ancestor parent =
      match Lui_store.string_prop store parent "events" with
      | Some events when events<>"" ->
        let marker = match Lui_store.string_prop store parent "attrs" with
          | Some attrs -> has_attribute attrs "data-lazy-mount" | None -> false in
        if not marker && List.mem "lazy-mount" (String.split_on_char ' ' events)
        then parent else id
      | _ -> match Lui_store.parent store parent with
        | Some next -> ancestor next | None -> id in
    match Lui_store.parent store id with Some parent -> ancestor parent | None -> id in
  let groups = Hashtbl.create 8 and order = ref [] in
  List.iter (fun id ->
    let parent = target id in
    match Hashtbl.find_opt groups parent with
    | Some children -> children := id :: !children
    | None -> Hashtbl.add groups parent (ref [id]); order := parent :: !order) ids;
  List.rev_map (fun parent -> parent,List.rev !(Hashtbl.find groups parent)) !order

type presentation = { mutable pending : bool }
type memory_replay_mode = Replay_off | Replay_changes | Replay_continuous
let memory_replay_mode ~enabled mode =
  match enabled,mode with
  | false,None -> Replay_off
  | true,None | true,Some "continuous" -> Replay_continuous
  | true,Some "changes" -> Replay_changes
  | false,Some _ -> invalid_arg "Replay mode requires a replay duration"
  | true,Some _ -> invalid_arg "Unknown native memory replay mode"

(* Retained backing content remains useful to window previews and accessibility
   while occluded. Updating it does not establish onscreen presentation. *)
let can_render ~replay ~visible ~backing = visible || backing || replay <> Replay_off

let should_paint ~replay ~visible ~backing ~dirty =
  match replay with
  | Replay_continuous -> true
  | Replay_changes | Replay_off -> can_render ~replay ~visible ~backing && dirty

type presentation_activity = Untracked | Latency_only | Retained_frames

let presentation_activity = function
  | Lui_window.Input.Button_down _ | Button_up _ -> Latency_only
  | Key_down _ | Text_input _ | Wheel _ | Wheel_mods _ -> Retained_frames
  | _ -> Untracked

let presentation () = {pending=false}
let present state ~ready ~submit scene =
  if ready then begin submit scene; state.pending <- false; true end
  else begin state.pending <- true; false end
let presentation_due state = state.pending

type 'key overlay_cache = {
  mutable overlay : ('key * int * Lui_scene.op list * Lui_scene.glyph list) option;
}
let overlay_cache () = {overlay=None}
let overlay_cached cache ~key (scene : Lui_scene.t) draw =
  let body = scene.glyphs in
  let base = List.length body in
  match cache.overlay with
  | Some (previous,previous_base,ops,glyphs) when previous=key ->
    scene.glyphs <- glyphs @ body;
    if previous_base=base then ops
    else List.map (function
      | Lui_scene.Glyphs range -> Lui_scene.Glyphs
          {range with gstart=range.gstart + base - previous_base;
                      gend=range.gend + base - previous_base}
      | op -> op) ops
  | _ ->
    let ops = draw () in
    (* Reuse the unchanged suffix while separating the overlay from the body.
       Metrics labels already share their glyphs; copying that suffix once to
       extract it and again to compare it would allocate on every sample. *)
    let rec prefix glyphs previous =
      if glyphs == body then []
      else match glyphs,previous with
        | glyph::rest,previous_glyph::previous_rest ->
          let tail = prefix rest previous_rest in
          let glyph = if glyph=previous_glyph then previous_glyph else glyph in
          if glyph==previous_glyph && tail==previous_rest then previous
          else glyph::tail
        | glyph::rest,[] -> glyph :: prefix rest []
        | [],_ -> invalid_arg "Overlay draw must prepend glyphs to the current scene" in
    let previous = match cache.overlay with Some (_,_,_,glyphs) -> glyphs | None -> [] in
    let glyphs = prefix scene.glyphs previous in
    scene.glyphs <- if body=[] then glyphs else glyphs @ body;
    cache.overlay <- Some (key,base,ops,glyphs);
    ops

let pointer_cursor ?(shift=false) ui store rects node =
  let shift_target id =
    match Lui_store.string_prop store id "style-class" with
    | Some classes ->
      let tokens = String.split_on_char ' ' classes in
      let class_is cls = List.mem cls tokens in
      class_is "journal-title" || class_is "page-title" || class_is "ls-page-title"
      || class_is "block-ref" || class_is "page-ref"
      || (class_is "bullet-container" && class_is "cursor")
    | None -> false
  in
  let rec up id depth =
    if id <= 0 || depth > 64 then "default"
    else
      let kind = Lui_store.kind store id in
      if (match Lui_store.string_prop store id "style-class" with
          | Some ("image-resize" | "ls-table-resize-handle") -> true
          | _ -> false) then "col-resize"
      else if shift && (kind = "link" || shift_target id) then "e-resize"
      else if kind = "row" && Lui_query.data_attr store id "role" = Some "separator"
              && Lui_query.data_attr store id "aria-orientation" = Some "vertical" then "col-resize"
      else
      match Lui_query.data_attr store id "data-plugin-cursor" with
      | Some c when c <> "" -> c
      | _ -> (
        match Lui_store.string_prop store id "cursor" with
        | Some c when c <> "" && c <> "auto" && c <> "inherit" -> c
        | _ ->
        if kind = "extension:logseq-editor" || kind = "text-field"
           || kind = "textarea" || kind = "input"
           || kind = "search-field" || kind = "secure-field"
        then "text"
        else if kind = "link" || (kind = "row" && shift_target id) then "pointer"
        else if kind = "button" || kind = "menu-item"
                || kind = "toggle" || kind = "checkbox"
        then "default"
        else if kind = "split" &&
          (let x,y=Lui_window.Ui.pointer ui in
           Lui_window.Ui.split_handle ui store rects id ~x ~y) then "col-resize"
        else if Lui_query.presented_overlay store id then "default"
        else
          match Lui_store.parent store id with
          | Some p -> up p (depth + 1)
          | None -> "default")
  in
  if Lui_window.Ui.resizing_split ui then "col-resize"
  else up node 0
