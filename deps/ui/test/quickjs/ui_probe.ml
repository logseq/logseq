open Probe_support
open Plugin_protocol

let success = function Ok value -> value | Error error -> failwith (error_name error)

let observe task =
  let result = ref None in
  ignore (Ui_task.catch
    (Ui_task.bind task (fun value -> result := Some (Ok value); Ui_task.resolve ()))
    (fun error -> result := Some (Error error); Ui_task.resolve ()));
  result

let await result =
  spin (fun () -> Option.is_some !result);
  match Option.get !result with Ok value -> value | Error error -> raise error
let task pending = await (observe pending)

let source path =
  let channel = open_in_bin path in
  Fun.protect ~finally:(fun () -> close_in channel)
    (fun () -> really_input_string channel (in_channel_length channel))

let rec find_text node =
  let open Plugin_ui in
  match node with
  | Keyed { child; _ } -> find_text child
  | Text text -> Some text.content
  | Column column ->
      List.filter_map find_text (Array.to_list column.children) |> (fun l -> match l with [] -> None | x :: _ -> Some x)
  | Row row ->
      List.filter_map find_text (Array.to_list row.children) |> (fun l -> match l with [] -> None | x :: _ -> Some x)
  | Scroll scroll -> find_text scroll.child
  | _ -> None

let probe_style =
  { Plugin_ui.size = None; weight = None; line_height = None; color = None; mono = false; align = None;
    strikethrough = false; max_lines = None; white_space = None; ellipsis = false }

let probe_text content = Plugin_ui.Text { content; style = probe_style }

let probe_canvas children =
  Plugin_ui.Canvas
    { children = Array.of_list children
    ; background = None
    ; offset_x = 0.
    ; offset_y = 0.
    ; scale = 1.
    ; pan_enabled = false
    ; zoom_enabled = false
    ; cursor = None
    ; on_pointer = None
    ; on_wheel = None
    ; on_viewport = None
    ; on_measure = None }

let probe_canvas_node key x content =
  Plugin_ui.Canvas_node
    { key; x; y = 0.; measure = false; child = probe_text content }

let runtime_texts application root =
  let rec walk node acc =
    let acc =
      match Hashtbl.find_opt application.Lui_runtime.runtime_properties node with
      | Some properties -> (
          match Lui_protocol.Property_map.find_opt Lui_protocol.TextValue properties with
          | Some (Lui_protocol.StringValue value) -> value :: acc
          | _ -> acc)
      | None -> acc
    in
    List.fold_left (fun acc child -> walk child acc) acc
      (Lui_runtime.children application node)
  in
  List.rev (walk root [])

let runtime_keys application root =
  let rec walk node acc =
    let acc =
      match Hashtbl.find_opt application.Lui_runtime.runtime_properties node with
      | Some properties -> (
          match Lui_protocol.Property_map.find_opt Lui_protocol.DataAttrs properties with
          | Some (Lui_protocol.StringValue value) -> value :: acc
          | _ -> acc)
      | None -> acc
    in
    List.fold_left (fun acc child -> walk child acc) acc
      (Lui_runtime.children application node)
  in
  List.rev (walk root [])

let runtime_urls application root =
  let rec walk node acc =
    let acc =
      match Hashtbl.find_opt application.Lui_runtime.runtime_properties node with
      | Some properties -> (
          match Lui_protocol.Property_map.find_opt Lui_protocol.UrlValue properties with
          | Some (Lui_protocol.StringValue value) -> value :: acc
          | _ -> acc)
      | None -> acc
    in
    List.fold_left (fun acc child -> walk child acc) acc
      (Lui_runtime.children application node)
  in
  List.rev (walk root [])

let plugin_viewport_probe application scheduler =
  let scope = Signal.scope "plugin-viewport-probe" in
  let context = Lui_ui.context application scope in
  let button icon children = Plugin_ui.Button {
    label = "Send"; on_press = 1; on_navigate = None; navigation_target = false; variant = Primary; icon; children } in
  let view token child = Plugin_ui.Scroll {
    child; viewport = Some (`End, token); orientation = Scroll_vertical } in
  let tree = view 0 (button None [||]) in
  let state = Signal.state scheduler tree in
  let dispatch ~slot:_ ~args:_ = () in
  let root = Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value state) [] tree) in
  let rec find prop node =
    match Hashtbl.find_opt application.Lui_runtime.runtime_properties node
          |> Option.map (Lui_protocol.Property_map.mem prop) with
    | Some true -> Some node
    | _ -> List.find_map (find prop) (Lui_runtime.children application node) in
  let viewport () = Option.get (find Lui_protocol.ScrollEndPin root) in
  let compact () =
    match find Lui_protocol.HeightValue root with
    | None -> false
    | Some node ->
        let props = Hashtbl.find application.Lui_runtime.runtime_properties node in
        Lui_protocol.Property_map.find_opt Lui_protocol.HeightValue props = Some (Lui_protocol.IntValue 28) in
  let update tree = Signal.set state tree; ignore (Lui_runtime.flush application) in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  let original = viewport () in
  check "plugin text button uses the compact height" (compact ());
  update (view 0 (button (Some "plus") [||]));
  check "plugin icon button uses the compact height" (compact ());
  check "changing content preserves the viewport" (original = viewport ());
  update (view 1 (button None [| probe_text "Preview" |]));
  check "reset token replaces the viewport" (original <> viewport ());
  check "composite buttons size to their content" (not (compact ()));
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value state)

let select_probe application scheduler =
  let scope = Signal.scope "plugin-select-probe" in
  let context = Lui_ui.context application scope in
  let options =
    [| { Plugin_ui.opt_value = "todo"; opt_label = "Todo"; opt_icon = Some "circle"; opt_disabled = false }
     ; { Plugin_ui.opt_value = "active"; opt_label = "Active"; opt_icon = Some "check"; opt_disabled = false }
     ; { Plugin_ui.opt_value = "locked"; opt_label = "Locked"; opt_icon = None; opt_disabled = true } |]
  in
  let make ?(value = None) ?(placeholder = "Pick status") ?(disabled = false) ?(slot = 11) () =
    Plugin_ui.Select
      { value; placeholder; label = Some "Status"; disabled; options; on_change = slot }
  in
  let tree = make () in
  let state = Signal.state scheduler tree in
  let dispatched = ref [] in
  let dispatch ~slot ~args = dispatched := (slot, args) :: !dispatched in
  let root =
    Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value state) [] tree)
  in
  let rec collect_kind target node acc =
    let acc =
      if Hashtbl.find_opt application.Lui_runtime.mounted_nodes node = Some target
      then node :: acc else acc
    in
    List.fold_left (fun acc child -> collect_kind target child acc) acc
      (Lui_runtime.children application node)
  in
  let prop_of node prop =
    Option.bind (Hashtbl.find_opt application.Lui_runtime.runtime_properties node)
      (Lui_protocol.Property_map.find_opt prop)
  in
  let update next =
    Signal.set state next;
    ignore (Lui_runtime.flush application)
  in
  let fire_event ev =
    ignore (Lui_runtime.dispatch application ev);
    ignore (Lui_runtime.flush application);
    Host.drain ()
  in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  let select_id =
    match collect_kind Lui_protocol.Select root [] with
    | [id] -> id
    | _ -> failwith "select probe: expected one Select node"
  in
  check "select initial text is empty when value unset"
    (prop_of select_id Lui_protocol.TextValue = Some (Lui_protocol.StringValue ""));
  check "select placeholder set"
    (prop_of select_id Lui_protocol.PlaceholderValue = Some (Lui_protocol.StringValue "Pick status"));
  check "select accessibility label set"
    (prop_of select_id Lui_protocol.AccessibilityLabel = Some (Lui_protocol.StringValue "Status"));
  check "select menu initially closed"
    (collect_kind Lui_protocol.DropdownMenu root [] = []);
  check "select value/placeholder/disabled changes preserve structural fingerprint"
    (Plugin_surface_view.fingerprint_string tree
     = Plugin_surface_view.fingerprint_string (make ~value:(Some "active") ~placeholder:"Other" ~disabled:true ()));
  fire_event (Lui_protocol.Press select_id);
  let menu_id =
    match collect_kind Lui_protocol.DropdownMenu root [] with
    | [id] -> id
    | _ -> failwith "select probe: expected DropdownMenu after pressing Select"
  in
  let items = List.rev (collect_kind Lui_protocol.MenuItem menu_id []) in
  check "select menu renders all option items" (List.length items = 3);
  let item_active = List.nth items 1 in
  let item_locked = List.nth items 2 in
  check "select option icon mapped to app icon"
    (prop_of item_active Lui_protocol.InlineIconName = Some (Lui_protocol.StringValue "app:check"));
  check "select disabled option disables menu item"
    (prop_of item_locked Lui_protocol.Enabled = Some (Lui_protocol.BoolValue false));
  fire_event (Lui_protocol.Press item_active);
  check "selecting option dispatches value payload and closes menu"
    (!dispatched = [11, Json.Object ["value", Json.String "active"]]
     && collect_kind Lui_protocol.DropdownMenu root [] = []);
  update (make ~value:(Some "active") ~slot:19 ());
  check "updating selected value preserves Select node identity"
    (collect_kind Lui_protocol.Select root [] = [select_id]);
  check "updating selected value updates trigger text in place"
    (prop_of select_id Lui_protocol.TextValue = Some (Lui_protocol.StringValue "Active"));
  (* Reopen and verify slot refresh + disabled closing *)
  fire_event (Lui_protocol.Press select_id);
  let menu_id2 =
    match collect_kind Lui_protocol.DropdownMenu root [] with
    | [id] -> id
    | _ -> failwith "select probe: expected DropdownMenu on reopen"
  in
  let items2 = List.rev (collect_kind Lui_protocol.MenuItem menu_id2 []) in
  check "selected option reflects current value"
    (prop_of (List.nth items2 1) Lui_protocol.Selected = Some (Lui_protocol.BoolValue true));
  update (make ~value:(Some "active") ~disabled:true ~slot:19 ());
  check "disabling select preserves identity, disables trigger, and closes open menu"
    (collect_kind Lui_protocol.Select root [] = [select_id]
     && prop_of select_id Lui_protocol.Enabled = Some (Lui_protocol.BoolValue false)
     && collect_kind Lui_protocol.DropdownMenu root [] = []);
  update (make ~value:(Some "active") ~disabled:false ~slot:19 ());
  check "re-enabling select after disable keeps menu closed until pressed again"
    (collect_kind Lui_protocol.Select root [] = [select_id]
     && prop_of select_id Lui_protocol.Enabled = Some (Lui_protocol.BoolValue true)
     && collect_kind Lui_protocol.DropdownMenu root [] = []);
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value state)

let popover_probe application scheduler =
  let scope = Signal.scope "plugin-popover-probe" in
  let context = Lui_ui.context application scope in
  let make ~open_ ~content ?(slot = 42) () =
    Plugin_ui.Column
      { layout = None; gap = 4; padding = 0; padding_horizontal = None; padding_vertical = None;
        main = None; cross = None; background = None; border_color = None;
        border_width = 0; corner_radius = 0; shadow = false; on_press = None; on_context_menu = None;
        hover_background = None; hover_border_color = None; hover_opacity = None;
        pressed_background = None; pressed_opacity = None; cursor = None;
        width = None; min_width = None; max_width = None; height = None; min_height = None; max_height = None; width_viewport = None; height_viewport = None; grow = None; flex_basis = None;
        shrink = None;
        children =
          [| Plugin_ui.Popover
               { open_; side = Plugin_ui.Popover_right; align = Plugin_ui.Popover_center; offset = 8.;
                 trigger =
                   Plugin_ui.Button
                     { label = "Trigger"; on_press = 1; on_navigate = None;
                       navigation_target = false; variant = Plugin_ui.Default;
                       icon = None; children = [||] };
                 content; on_dismiss = slot } |] }
  in
  let body_a text =
    Plugin_ui.Column
      { layout = None; gap = 2; padding = 0; padding_horizontal = None; padding_vertical = None;
        main = None; cross = None; background = None; border_color = None;
        border_width = 0; corner_radius = 0; shadow = false; on_press = None; on_context_menu = None;
        hover_background = None; hover_border_color = None; hover_opacity = None;
        pressed_background = None; pressed_opacity = None; cursor = None;
        width = None; min_width = None; max_width = None; height = None; min_height = None; max_height = None; width_viewport = None; height_viewport = None; grow = None; flex_basis = None;
        shrink = None; children = [| probe_text text |] }
  in
  let body_b =
    Plugin_ui.Row
      { gap = 4; padding = 0; padding_horizontal = None; padding_vertical = None;
        main = None; cross = None; background = None; border_color = None;
        border_width = 0; corner_radius = 0; shadow = false; on_press = None; on_context_menu = None;
        hover_background = None; hover_border_color = None; hover_opacity = None;
        pressed_background = None; pressed_opacity = None; cursor = None;
        width = None; min_width = None; max_width = None; height = None; min_height = None; max_height = None; width_viewport = None; height_viewport = None; grow = None; flex_basis = None;
        shrink = None; flex_wrap = false;
        children = [| probe_text "alpha"; probe_text "beta" |] }
  in
  let initial = make ~open_:false ~content:(body_a "initial") () in
  check "popover open and content changes keep enclosing structural fingerprint stable"
    (Plugin_surface_view.fingerprint_string initial
     = Plugin_surface_view.fingerprint_string (make ~open_:true ~content:body_b ()));
  let state = Signal.state scheduler initial in
  let dispatched = ref [] in
  let dispatch ~slot ~args = dispatched := (slot, args) :: !dispatched in
  let root =
    Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value state) [] initial)
  in
  let rec collect_kind target node acc =
    let acc =
      if Hashtbl.find_opt application.Lui_runtime.mounted_nodes node = Some target
      then node :: acc else acc
    in
    List.fold_left (fun acc child -> collect_kind target child acc) acc
      (Lui_runtime.children application node)
  in
  let prop_of node prop =
    Option.bind (Hashtbl.find_opt application.Lui_runtime.runtime_properties node)
      (Lui_protocol.Property_map.find_opt prop)
  in
  let update next =
    Signal.set state next;
    ignore (Lui_runtime.flush application)
  in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  let trigger_id =
    match collect_kind Lui_protocol.Button root [] with
    | [id] -> id
    | _ -> failwith "popover probe: expected one trigger Button"
  in
  check "closed popover mounts no Popover node"
    (collect_kind Lui_protocol.Popover root [] = []);
  update (make ~open_:true ~content:(body_a "initial") ());
  check "opening popover does not remount trigger"
    (collect_kind Lui_protocol.Button root [] = [trigger_id]);
  let popover_id =
    match collect_kind Lui_protocol.Popover root [] with
    | [id] -> id
    | _ -> failwith "popover probe: expected one Popover node when open"
  in
  check "popover anchor side/align/offset reach LUI props"
    (prop_of popover_id Lui_protocol.AnchorValue = Some (Lui_protocol.StringValue "right")
     && prop_of popover_id Lui_protocol.AnchorAlignmentValue = Some (Lui_protocol.StringValue "center")
     && prop_of popover_id Lui_protocol.AnchorOffset = Some (Lui_protocol.FloatValue 8.));
  let content_text_id =
    match collect_kind Lui_protocol.Text popover_id [] with
    | [id] -> id
    | _ -> failwith "popover probe: expected content Text node"
  in
  update (make ~open_:true ~content:(body_a "updated") ~slot:99 ());
  check "updating popover content value keeps trigger, popover, and content mounted"
    (collect_kind Lui_protocol.Button root [] = [trigger_id]
     && collect_kind Lui_protocol.Popover root [] = [popover_id]
     && collect_kind Lui_protocol.Text popover_id [] = [content_text_id]
     && runtime_texts application popover_id = ["updated"]);
  update (make ~open_:true ~content:body_b ~slot:99 ());
  check "changing popover content structure reconciles body without remounting trigger or popover"
    (collect_kind Lui_protocol.Button root [] = [trigger_id]
     && collect_kind Lui_protocol.Popover root [] = [popover_id]
     && runtime_texts application popover_id = ["alpha"; "beta"]);
  ignore (Lui_runtime.dispatch application (Lui_protocol.Dismiss popover_id));
  ignore (Lui_runtime.flush application);
  check "popover dismiss dispatches latest onDismiss slot"
    (!dispatched = [99, Json.Null]);
  update (make ~open_:false ~content:body_b ~slot:99 ());
  check "closing popover unmounts Popover while preserving trigger"
    (collect_kind Lui_protocol.Popover root [] = []
     && collect_kind Lui_protocol.Button root [] = [trigger_id]);
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value state)

let split_probe application scheduler =
  let scope = Signal.scope "plugin-split-probe" in
  let context = Lui_ui.context application scope in
  let make sizing ?(slot = 77) first second =
    Plugin_ui.Split
      { sizing; gap = 8; label = Some "Workspace split"; first; second; on_resize = Some slot }
  in
  let prop_of node prop =
    Option.bind (Hashtbl.find_opt application.Lui_runtime.runtime_properties node)
      (Lui_protocol.Property_map.find_opt prop)
  in
  let rec collect_kind target node acc =
    let acc =
      if Hashtbl.find_opt application.Lui_runtime.mounted_nodes node = Some target
      then node :: acc else acc
    in
    List.fold_left (fun acc child -> collect_kind target child acc) acc
      (Lui_runtime.children application node)
  in
  (* Fraction sizing mode *)
  let initial = make (Plugin_ui.Split_fraction 0.4) (probe_text "left") (probe_text "right") in
  check "split sizing value changes preserve structural fingerprint"
    (Plugin_surface_view.fingerprint_string initial
     = Plugin_surface_view.fingerprint_string
         (make (Plugin_ui.Split_fraction 0.65) (probe_text "left2") (probe_text "right2")));
  let state = Signal.state scheduler initial in
  let dispatched = ref [] in
  let dispatch ~slot ~args = dispatched := (slot, args) :: !dispatched in
  let root =
    Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value state) [] initial)
  in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  let split_id =
    match collect_kind Lui_protocol.Split root [] with
    | [id] -> id
    | _ -> failwith "split probe: expected one Split node"
  in
  let child_texts = List.rev (collect_kind Lui_protocol.Text split_id []) in
  check "split mounts both panes with gap, label, and fraction sizing"
    (List.length child_texts = 2
     && prop_of split_id Lui_protocol.Gap = Some (Lui_protocol.IntValue 8)
     && prop_of split_id Lui_protocol.AccessibilityLabel = Some (Lui_protocol.StringValue "Workspace split")
     && prop_of split_id Lui_protocol.ProgressValue = Some (Lui_protocol.FloatValue 0.4)
     && prop_of split_id Lui_protocol.FirstPaneWidth = None);
  Signal.set state (make (Plugin_ui.Split_fraction 0.65) ~slot:81 (probe_text "left-updated") (probe_text "right-updated"));
  ignore (Lui_runtime.flush application);
  check "split fraction update keeps split and child panes mounted"
    (collect_kind Lui_protocol.Split root [] = [split_id]
     && List.rev (collect_kind Lui_protocol.Text split_id []) = child_texts
     && prop_of split_id Lui_protocol.ProgressValue = Some (Lui_protocol.FloatValue 0.65)
     && runtime_texts application split_id = ["left-updated"; "right-updated"]);
  ignore (Lui_runtime.dispatch application (Lui_protocol.ValueChanged (split_id, 0.72)));
  ignore (Lui_runtime.dispatch application (Lui_protocol.ValueChanged (split_id, 0.0)));
  ignore (Lui_runtime.dispatch application (Lui_protocol.ValueChanged (split_id, 1.0)));
  ignore (Lui_runtime.flush application);
  check "split fraction resize dispatches clamped fraction payload to latest slot"
    (List.rev !dispatched
     = [ 81, Json.Object ["fraction", Json.Number 0.72]
       ; 81, Json.Object ["fraction", Json.Number 0.05]
       ; 81, Json.Object ["fraction", Json.Number 0.95] ]);
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value state);
  (* First_width sizing mode *)
  let scope_px = Signal.scope "plugin-split-px-probe" in
  let context_px = Lui_ui.context application scope_px in
  let initial_px = make (Plugin_ui.Split_first_width 240) ~slot:88 (probe_text "nav") (probe_text "body") in
  let state_px = Signal.state scheduler initial_px in
  let dispatched_px = ref [] in
  let dispatch_px ~slot ~args = dispatched_px := (slot, args) :: !dispatched_px in
  let root_px =
    Lui_elements.mount context_px
      (Plugin_surface_view.render_signaled dispatch_px (Signal.value state_px) [] initial_px)
  in
  Signal.mount scope_px;
  ignore (Lui_runtime.flush application);
  let split_px_id =
    match collect_kind Lui_protocol.Split root_px [] with
    | [id] -> id
    | _ -> failwith "split probe: expected pixel Split node"
  in
  check "split firstWidth sets FirstPaneWidth"
    (prop_of split_px_id Lui_protocol.FirstPaneWidth = Some (Lui_protocol.FloatValue 240.)
     && prop_of split_px_id Lui_protocol.ProgressValue = None);
  Signal.set state_px (make (Plugin_ui.Split_first_width 320) ~slot:88 (probe_text "nav") (probe_text "body"));
  ignore (Lui_runtime.flush application);
  check "split firstWidth update keeps node mounted"
    (collect_kind Lui_protocol.Split root_px [] = [split_px_id]
     && prop_of split_px_id Lui_protocol.FirstPaneWidth = Some (Lui_protocol.FloatValue 320.));
  ignore (Lui_runtime.dispatch application (Lui_protocol.ValueChanged (split_px_id, 280.6)));
  ignore (Lui_runtime.dispatch application (Lui_protocol.ValueChanged (split_px_id, 12.)));
  ignore (Lui_runtime.flush application);
  check "split firstWidth resize dispatches rounded clamped integer payload"
    (List.rev !dispatched_px
     = [ 88, Json.Object ["firstWidth", Json.Number 281.]
       ; 88, Json.Object ["firstWidth", Json.Number 40.] ]);
  (* scale_node check for Split and Popover *)
  (match Plugin_surface_view.scale_node 2. initial_px with
   | Plugin_ui.Split { sizing = Split_first_width 480; gap = 16; _ } -> ()
   | _ -> failwith "split scale_node should scale firstWidth and gap");
  (match Plugin_surface_view.scale_node 2. initial with
   | Plugin_ui.Split { sizing = Split_fraction 0.4; gap = 16; _ } -> ()
   | _ -> failwith "split scale_node should preserve fraction");
  Signal.dispose_scope scope_px;
  Lui_runtime.drop_subtree application root_px;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value state_px)

let zoomed_canvas_controls_probe application scheduler =
  let scope = Signal.scope "plugin-zoomed-controls-probe" in
  let context = Lui_ui.context application scope in
  let sized_text size content =
    Plugin_ui.Text
      { content;
        style = { probe_style with size = Some size; line_height = Some 20. } }
  in
  let make_canvas ~split_width ~split_fraction ~pop_content () =
    Plugin_ui.Canvas
      { children =
          [| Plugin_ui.Canvas_node
               { key = "split-px"; x = 0.; y = 0.; measure = false;
                 child =
                   Plugin_ui.Split
                     { sizing = Plugin_ui.Split_first_width split_width; gap = 6; label = Some "ZoomPx";
                       first = sized_text 14. "L"; second = sized_text 14. "R"; on_resize = Some 91 } }
           ; Plugin_ui.Canvas_node
               { key = "split-frac"; x = 0.; y = 40.; measure = false;
                 child =
                   Plugin_ui.Split
                     { sizing = Plugin_ui.Split_fraction split_fraction; gap = 4; label = Some "ZoomFrac";
                       first = sized_text 14. "FL"; second = sized_text 14. "FR"; on_resize = Some 92 } }
           ; Plugin_ui.Canvas_node
               { key = "pop"; x = 0.; y = 80.; measure = false;
                 child =
                   Plugin_ui.Popover
                     { open_ = true; side = Plugin_ui.Popover_below; align = Plugin_ui.Popover_start; offset = 4.;
                       trigger = sized_text 16. "Trigger";
                       content = pop_content;
                       on_dismiss = 93 } } |];
        background = None; offset_x = 0.; offset_y = 0.; scale = 2.;
        pan_enabled = false; zoom_enabled = false; cursor = None;
        on_pointer = None; on_wheel = None; on_viewport = None; on_measure = None }
  in
  let initial = make_canvas ~split_width:240 ~split_fraction:0.4 ~pop_content:(sized_text 16. "Body-1") () in
  let state = Signal.state scheduler initial in
  let dispatched = ref [] in
  let dispatch ~slot ~args = dispatched := (slot, args) :: !dispatched in
  let root =
    Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value state) [] initial)
  in
  let rec collect_kind target node acc =
    let acc =
      if Hashtbl.find_opt application.Lui_runtime.mounted_nodes node = Some target
      then node :: acc else acc
    in
    List.fold_left (fun acc child -> collect_kind target child acc) acc
      (Lui_runtime.children application node)
  in
  let prop_of node prop =
    Option.bind (Hashtbl.find_opt application.Lui_runtime.runtime_properties node)
      (Lui_protocol.Property_map.find_opt prop)
  in
  let find_split label =
    collect_kind Lui_protocol.Split root []
    |> List.find (fun id ->
         prop_of id Lui_protocol.AccessibilityLabel = Some (Lui_protocol.StringValue label))
  in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  (* Regression 2: zoomed canvas scales Split_first_width in lens and unscales resize callback *)
  let split_px_id = find_split "ZoomPx" in
  let split_frac_id = find_split "ZoomFrac" in
  check "zoomed canvas scales initial Split_first_width and gap by 2x"
    (prop_of split_px_id Lui_protocol.FirstPaneWidth = Some (Lui_protocol.FloatValue 480.)
     && prop_of split_px_id Lui_protocol.Gap = Some (Lui_protocol.IntValue 12));
  check "zoomed canvas leaves Split_fraction unscaled"
    (prop_of split_frac_id Lui_protocol.ProgressValue = Some (Lui_protocol.FloatValue 0.4));
  (* Regression 3: zoomed canvas scales Popover body alongside trigger and offset *)
  let popover_id =
    match collect_kind Lui_protocol.Popover root [] with
    | [id] -> id
    | _ -> failwith "zoomed controls probe: expected one Popover"
  in
  check "zoomed canvas scales popover anchor offset"
    (prop_of popover_id Lui_protocol.AnchorOffset = Some (Lui_protocol.FloatValue 8.));
  let pop_body_text_id =
    match collect_kind Lui_protocol.Text popover_id [] with
    | [id] -> id
    | _ -> failwith "zoomed controls probe: expected one Text inside Popover"
  in
  let trigger_text_id =
    collect_kind Lui_protocol.Text root []
    |> List.find (fun id -> prop_of id Lui_protocol.TextValue = Some (Lui_protocol.StringValue "Trigger"))
  in
  check "zoomed canvas scales both trigger and popover body font size to 32px"
    (prop_of trigger_text_id Lui_protocol.FontSize = Some (Lui_protocol.StringValue "32px")
     && prop_of pop_body_text_id Lui_protocol.FontSize = Some (Lui_protocol.StringValue "32px")
     && prop_of pop_body_text_id Lui_protocol.TextValue = Some (Lui_protocol.StringValue "Body-1"));
  (* Live updates while mounted at 2x zoom *)
  Signal.set state (make_canvas ~split_width:300 ~split_fraction:0.6 ~pop_content:(sized_text 16. "Body-2") ());
  ignore (Lui_runtime.flush application);
  check "zoomed canvas live update scales updated Split_first_width to 600 and preserves node"
    (find_split "ZoomPx" = split_px_id
     && prop_of split_px_id Lui_protocol.FirstPaneWidth = Some (Lui_protocol.FloatValue 600.)
     && prop_of split_frac_id Lui_protocol.ProgressValue = Some (Lui_protocol.FloatValue 0.6));
  check "zoomed canvas live popover body text update preserves scaled font size and node identity"
    (collect_kind Lui_protocol.Text popover_id [] = [pop_body_text_id]
     && prop_of pop_body_text_id Lui_protocol.FontSize = Some (Lui_protocol.StringValue "32px")
     && prop_of pop_body_text_id Lui_protocol.TextValue = Some (Lui_protocol.StringValue "Body-2"));
  ignore (Lui_runtime.dispatch application (Lui_protocol.ValueChanged (split_px_id, 640.)));
  ignore (Lui_runtime.dispatch application (Lui_protocol.ValueChanged (split_frac_id, 0.7)));
  ignore (Lui_runtime.flush application);
  check "zoomed canvas split resize converts rendered firstWidth back to canvas units and keeps fraction"
    (List.rev !dispatched
     = [ 91, Json.Object ["firstWidth", Json.Number 320.]
       ; 92, Json.Object ["fraction", Json.Number 0.7] ]);
  (* Structural update to popover body at 2x zoom, including nested Split_first_width *)
  dispatched := [];
  let nested_body =
    Plugin_ui.Split
      { sizing = Plugin_ui.Split_first_width 100; gap = 4; label = Some "PopSplit";
        first = sized_text 20. "NestedLeft"; second = sized_text 14. "NestedRight";
        on_resize = Some 94 }
  in
  Signal.set state (make_canvas ~split_width:300 ~split_fraction:0.6 ~pop_content:nested_body ());
  ignore (Lui_runtime.flush application);
  check "structural popover body update preserves popover node and scales nested split & text"
    (collect_kind Lui_protocol.Popover root [] = [popover_id]);
  let nested_split_id =
    match collect_kind Lui_protocol.Split popover_id [] with
    | [id] -> id
    | _ -> failwith "zoomed controls probe: expected nested Split inside Popover"
  in
  let nested_texts = List.rev (collect_kind Lui_protocol.Text popover_id []) in
  check "nested split and text inside zoomed popover body receive 2x scale"
    (prop_of nested_split_id Lui_protocol.FirstPaneWidth = Some (Lui_protocol.FloatValue 200.)
     && prop_of nested_split_id Lui_protocol.Gap = Some (Lui_protocol.IntValue 8)
     && List.length nested_texts = 2
     && prop_of (List.nth nested_texts 0) Lui_protocol.FontSize = Some (Lui_protocol.StringValue "40px")
     && prop_of (List.nth nested_texts 1) Lui_protocol.FontSize = Some (Lui_protocol.StringValue "28px"));
  ignore (Lui_runtime.dispatch application (Lui_protocol.ValueChanged (nested_split_id, 260.)));
  ignore (Lui_runtime.flush application);
  check "nested split inside zoomed popover unscales resize width back to canvas units"
    (!dispatched = [94, Json.Object ["firstWidth", Json.Number 130.]]);
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value state)

let controls_broker_probe () =
  let broker = Plugin_broker.create () in
  let id = success (plugin_id "controls-broker-probe") in
  let session = Plugin_broker.open_session broker id [Editor_command] in
  let invocation =
    Plugin_broker.begin_invocation broker session
      { Plugin_broker.get_editing_context = (fun () -> Ui_task.resolve (Error Unsupported))
      ; current = (fun () -> true) }
  in
  let desc =
    success (Plugin_protocol.surface_descriptor
      (Json.Object ["key", Json.String "p"; "title", Json.String "P"; "kind", Json.String "pane"]))
  in
  ignore (success (task (Plugin_broker.dispatch broker session invocation (Register_surface desc))));
  let remote_img = Json.Object ["type", Json.String "image"; "url", Json.String "https://blocked.example/a.png"] in
  let text_ok = Json.Object ["type", Json.String "text"; "content", Json.String "ok"] in
  let cb slot = Json.Object ["slot", Json.Number slot] in
  let popover_with_blocked_content =
    Json.Object
      [ "type", Json.String "popover"; "open", Json.Bool true
      ; "trigger", text_ok; "content", remote_img; "onDismiss", cb 1. ]
  in
  let split_with_blocked_second =
    Json.Object
      [ "type", Json.String "split"; "first", text_ok; "second", remote_img ]
  in
  check "broker rejects ungranted image inside popover content"
    (task (Plugin_broker.dispatch broker session invocation (Set_ui_tree ("p", popover_with_blocked_content)))
     = Error Invalid_request);
  check "broker rejects ungranted image inside split pane"
    (task (Plugin_broker.dispatch broker session invocation (Set_ui_tree ("p", split_with_blocked_second)))
     = Error Invalid_request);
  let valid_tree =
    Json.Object
      [ "type", Json.String "split"
      ; "fraction", Json.Number 0.35
      ; "first", Json.Object
          [ "type", Json.String "select"
          ; "value", Json.String "a"
          ; "options", Json.Array [| Json.Object ["value", Json.String "a"; "label", Json.String "A"] |]
          ; "onChange", cb 2. ]
      ; "second", Json.Object
          [ "type", Json.String "popover"
          ; "open", Json.Bool false
          ; "trigger", text_ok
          ; "content", text_ok
          ; "onDismiss", cb 3. ] ]
  in
  check "broker accepts valid select/popover/split tree"
    (task (Plugin_broker.dispatch broker session invocation (Set_ui_tree ("p", valid_tree)))
     = Ok Ui_tree_updated);
  Plugin_broker.close_session broker session

let wheel_registration_probe application scheduler =
  let scope = Signal.scope "wheel-registration-probe" in
  let context = Lui_ui.context application scope in
  let canvas =
    match probe_canvas [] with
    | Plugin_ui.Canvas canvas -> Plugin_ui.Canvas { canvas with on_wheel = Some 0 }
    | _ -> assert false
  in
  let tree = Plugin_ui.Scroll { child = canvas; viewport = None; orientation = Plugin_ui.Scroll_vertical } in
  let tree_state = Signal.state scheduler tree in
  let dispatch ~slot:_ ~args:_ = () in
  let root =
    Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value tree_state) [] tree)
  in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  check "canvas wheel handler key reaches the native hit-test surface"
    (List.exists (String.starts_with ~prefix:"data-plugin-canvas-wheel\x1fplugin-canvas-wheel-") (runtime_keys application root));
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value tree_state)

let wheel_delivery_probe application scheduler =
  let scope = Signal.scope "wheel-delivery-probe" in
  let context = Lui_ui.context application scope in
  let canvas =
    match probe_canvas [] with
    | Plugin_ui.Canvas canvas ->
        Plugin_ui.Canvas { canvas with on_wheel = Some 0; offset_x = 10.; scale = 2. }
    | _ -> assert false
  in
  let tree = Plugin_ui.Scroll { child = canvas; viewport = None; orientation = Plugin_ui.Scroll_vertical } in
  let tree_state = Signal.state scheduler tree in
  let dispatched = ref [] in
  let dispatch ~slot:_ ~args = dispatched := args :: !dispatched in
  let root =
    Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value tree_state) [] tree)
  in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  let key =
    match
      List.filter_map
        (fun attr ->
          if String.starts_with ~prefix:"data-plugin-canvas-wheel\x1f" attr then
            Some (String.sub attr 25 (String.length attr - 25))
          else None)
        (runtime_keys application root)
    with
    | [key] -> key
    | _ -> failwith "wheel delivery probe: canvas wheel key missing"
  in
  (* wheel delivery must be deferred (entry ownership on native comes from
     the mailbox drain, never the raw input call) and delta-coalescing: a
     burst merges into one delivery instead of queueing one plugin
     invocation per tick. The queueing scheduler models the host deferral;
     the production wiring executes it inside the entry lock. *)
  let queued = ref [] in
  let flush_backup = !Runtime.schedule_flush in
  Runtime.schedule_flush := (fun callback -> queued := callback :: !queued);
  let wheel dx dy x y =
    check "wheel key still registered"
      (Plugin_surface_view.dispatch_wheel key ~x ~y ~delta_x:dx ~delta_y:dy
         ~ctrl:false ~shift:false ~alt:false ~meta:false)
  in
  wheel 1. 4. 30. 40.;
  wheel 2. 5. 32. 42.;
  wheel 3. 6. 34. 44.;
  check "wheel delivery is deferred, never synchronous" (!dispatched = []);
  check "burst schedules exactly one delivery" (List.length !queued = 1);
  List.iter (fun callback -> callback ()) !queued;
  queued := [];
  let field name args =
    match args with
    | Json.Object fields -> (
        match List.assoc_opt name fields with
        | Some (Json.Number n) -> n
        | _ -> failwith ("wheel arg missing number field " ^ name))
    | _ -> failwith "wheel args are not an object"
  in
  (match !dispatched with
   | [args] ->
       check "coalesced wheel sums deltas"
         (field "deltaX" args = 6. && field "deltaY" args = 15.);
       check "coalesced wheel keeps latest position"
         (field "x" args = (34. -. 10.) /. 2. && field "y" args = (44. -. 0.) /. 2.)
   | _ -> failwith "wheel burst must deliver exactly one merged event");
  (* a tick after the drain starts a fresh accumulation *)
  dispatched := [];
  wheel 7. 8. 50. 60.;
  List.iter (fun callback -> callback ()) !queued;
  queued := [];
  (match !dispatched with
   | [args] ->
       check "post-drain wheel delivers unmerged deltas"
         (field "deltaX" args = 7. && field "deltaY" args = 8.)
   | _ -> failwith "post-drain wheel must deliver exactly one event");
  Runtime.schedule_flush := flush_backup;
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value tree_state)


let wheel_zoom_probe application scheduler =
  let scope = Signal.scope "wheel-zoom-probe" in
  let context = Lui_ui.context application scope in
  let canvas =
    match probe_canvas [] with
    | Plugin_ui.Canvas canvas ->
        Plugin_ui.Canvas { canvas with zoom_enabled = true; on_viewport = Some 0 }
    | _ -> assert false
  in
  let tree = Plugin_ui.Scroll { child = canvas; viewport = None; orientation = Plugin_ui.Scroll_vertical } in
  let tree_state = Signal.state scheduler tree in
  let dispatched = ref [] in
  let dispatch ~slot:_ ~args = dispatched := args :: !dispatched in
  let root =
    Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value tree_state) [] tree)
  in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  let key =
    match
      List.filter_map
        (fun attr ->
          if String.starts_with ~prefix:"data-plugin-canvas-wheel\x1f" attr then
            Some (String.sub attr 25 (String.length attr - 25))
          else None)
        (runtime_keys application root)
    with
    | [key] -> key
    | _ -> failwith "wheel zoom probe: canvas wheel key missing"
  in
  check "zoom canvas wheel key registered without a plugin wheel callback"
    (Plugin_surface_view.dispatch_wheel key ~x:100. ~y:50. ~delta_x:0. ~delta_y:1.
       ~ctrl:false ~shift:false ~alt:false ~meta:false);
  spin (fun () -> !dispatched <> []);
  let field name args =
    match args with
    | Json.Object fields -> (
        match List.assoc_opt name fields with
        | Some (Json.Number n) -> n
        | _ -> failwith ("viewport arg missing number field " ^ name))
    | _ -> failwith "viewport args are not an object"
  in
  let close expected actual = Float.abs (expected -. actual) < 0.001 in
  (match !dispatched with
   | [args] ->
       let scale = field "scale" args in
       check "host wheel zoom applies a visible scale step" (close 1.197217 scale);
       check "host wheel zoom preserves the pointer anchor"
         (close (-19.7217) (field "offsetX" args) && close (-9.8608) (field "offsetY" args))
   | _ -> failwith "host wheel zoom must emit exactly one viewport event");
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value tree_state)

let math_render_probe application scheduler =
  let scope = Signal.scope "math-render-probe" in
  let context = Lui_ui.context application scope in
  let tree =
    probe_canvas
      [ Plugin_ui.Canvas_node
          { key = "math"
          ; x = 0.
          ; y = 0.
          ; measure = false
          ; child =
              Plugin_ui.Button
                { label = "math node"
                ; on_press = 0
                ; on_navigate = None
                ; navigation_target = false
                ; variant = Plugin_ui.Ghost
                ; icon = None
                ; children =
                    [| Plugin_ui.Column
                         { layout = None
                         ; gap = 4
                         ; padding = 0
                         ; padding_horizontal = None
                         ; padding_vertical = None
                         ; main = None
                         ; cross = None
                         ; background = None
                         ; border_color = None
                         ; border_width = 0
                         ; corner_radius = 0
                         ; shadow = false
                         ; hover_background = None
                         ; hover_border_color = None
                         ; hover_opacity = None
                         ; pressed_background = None
                         ; pressed_opacity = None
                         ; cursor = None
                         ; width = None
                         ; min_width = None
                         ; max_width = None
                         ; height = None
                         ; min_height = None
                         ; max_height = None
                         ; width_viewport = None
                         ; height_viewport = None
                         ; grow = None
                         ; shrink = None
                         ; flex_basis = None
                         ; on_press = None
                         ; on_context_menu = None
                         ; children =
                             [| Plugin_ui.Text { content = " "; style = probe_style }
                              ; Plugin_ui.Math { tex = "E=mc^2"; display = false; color = None; font_size = None }
                              ; Plugin_ui.Math { tex = "x^2"; display = true; color = None; font_size = None } |] } |] } } ]
  in
  let tree_state = Signal.state scheduler tree in
  let dispatch ~slot:_ ~args:_ = () in
  let root =
    Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value tree_state) [] tree)
  in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  check "plugin math typesets through the host image resource"
    (List.length (List.filter (String.starts_with ~prefix:"logseq-math:") (runtime_urls application root)) = 2);
  check "plugin math does not render raw source text"
    (not (List.mem "E=mc^2" (runtime_texts application root)));
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value tree_state)

let hover_styles_probe application scheduler =
  let base_column ?hover_background ?hover_border_color ?hover_opacity
      ?pressed_background ?pressed_opacity ?cursor children =
    Plugin_ui.Column
      { layout = None
      ; gap = 4
      ; padding = 8
      ; padding_horizontal = None
      ; padding_vertical = None
      ; main = None
      ; cross = None
      ; background = Some "#101010"
      ; border_color = Some "#202020"
      ; border_width = 1
      ; corner_radius = 6
      ; shadow = false
      ; on_press = None; on_context_menu = None
      ; hover_background
      ; hover_border_color
      ; hover_opacity
      ; pressed_background
      ; pressed_opacity
      ; cursor
      ; width = None
      ; min_width = None
      ; max_width = None
      ; height = None
      ; min_height = None
      ; max_height = None
      ; width_viewport = None
      ; height_viewport = None
      ; grow = None
      ; shrink = None
      ; flex_basis = None
      ; children }
  in
  let base_row ?hover_background ?hover_border_color ?hover_opacity
      ?pressed_background ?pressed_opacity ?cursor children =
    Plugin_ui.Row
      { gap = 4
      ; padding = 8
      ; padding_horizontal = None
      ; padding_vertical = None
      ; main = None
      ; cross = None
      ; background = Some "#101010"
      ; border_color = Some "#202020"
      ; border_width = 1
      ; corner_radius = 6
      ; shadow = false
      ; on_press = None; on_context_menu = None
      ; hover_background
      ; hover_border_color
      ; hover_opacity
      ; pressed_background
      ; pressed_opacity
      ; cursor
      ; width = None
      ; min_width = None
      ; max_width = None
      ; height = None
      ; min_height = None
      ; max_height = None
      ; width_viewport = None
      ; height_viewport = None
      ; grow = None
      ; shrink = None
      ; flex_basis = None
      ; flex_wrap = false
      ; children }
  in
  let styled_row =
    base_row
      ~hover_background:"#223344"
      ~hover_border_color:"border"
      ~hover_opacity:0.9
      ~pressed_background:"secondary"
      ~pressed_opacity:0.7
      ~cursor:`text
      [| probe_text "row" |]
  in
  let styled_column =
    base_column
      ~hover_background:"accent"
      ~hover_border_color:"#334455"
      ~hover_opacity:0.85
      ~pressed_background:"#112233"
      ~pressed_opacity:0.65
      ~cursor:`pointer
      [| styled_row |]
  in
  let plain_tree = base_column [| base_row [| probe_text "plain" |] |] in
  let prop_of node prop =
    match Hashtbl.find_opt application.Lui_runtime.runtime_properties node with
    | Some properties -> Lui_protocol.Property_map.find_opt prop properties
    | None -> None
  in
  let check_styled_nodes label col_node =
    let row_node =
      match Lui_runtime.children application col_node with
      | row :: _ -> row
      | [] -> failwith (label ^ ": missing child row node")
    in
    check (label ^ " column emits HoverBackground")
      (prop_of col_node Lui_protocol.HoverBackground = Some (Lui_protocol.StringValue (Option.get (Ui_theme.semantic_color_var "accent"))));
    check (label ^ " column emits HoverBorder")
      (prop_of col_node Lui_protocol.HoverBorder = Some (Lui_protocol.StringValue "#334455"));
    check (label ^ " column emits HoverOpacity")
      (prop_of col_node Lui_protocol.HoverOpacity = Some (Lui_protocol.FloatValue 0.85));
    check (label ^ " column emits PressedBackground")
      (prop_of col_node Lui_protocol.PressedBackground = Some (Lui_protocol.StringValue "#112233"));
    check (label ^ " column emits PressedOpacity")
      (prop_of col_node Lui_protocol.PressedOpacity = Some (Lui_protocol.FloatValue 0.65));
    check (label ^ " column emits Cursor")
      (prop_of col_node Lui_protocol.Cursor = Some (Lui_protocol.StringValue "pointer"));
    check (label ^ " row emits HoverBackground")
      (prop_of row_node Lui_protocol.HoverBackground = Some (Lui_protocol.StringValue "#223344"));
    check (label ^ " row emits HoverBorder")
      (prop_of row_node Lui_protocol.HoverBorder = Some (Lui_protocol.StringValue (Option.get (Ui_theme.semantic_color_var "border"))));
    check (label ^ " row emits HoverOpacity")
      (prop_of row_node Lui_protocol.HoverOpacity = Some (Lui_protocol.FloatValue 0.9));
    check (label ^ " row emits PressedBackground")
      (prop_of row_node Lui_protocol.PressedBackground = Some (Lui_protocol.StringValue (Option.get (Ui_theme.semantic_color_var "secondary"))));
    check (label ^ " row emits PressedOpacity")
      (prop_of row_node Lui_protocol.PressedOpacity = Some (Lui_protocol.FloatValue 0.7));
    check (label ^ " row emits Cursor")
      (prop_of row_node Lui_protocol.Cursor = Some (Lui_protocol.StringValue "text"))
  in
  let interaction_props =
    [ Lui_protocol.HoverBackground
    ; Lui_protocol.HoverBorder
    ; Lui_protocol.HoverOpacity
    ; Lui_protocol.PressedBackground
    ; Lui_protocol.PressedOpacity
    ; Lui_protocol.Cursor ]
  in
  let check_plain_nodes label col_node =
    let row_node =
      match Lui_runtime.children application col_node with
      | row :: _ -> row
      | [] -> failwith (label ^ ": missing plain child row node")
    in
    List.iter (fun prop ->
      check (label ^ " plain column omits interaction prop") (prop_of col_node prop = None);
      check (label ^ " plain row omits interaction prop") (prop_of row_node prop = None))
      interaction_props
  in
  let dispatch ~slot:_ ~args:_ = () in
  (* Signaled renderer *)
  (let scope = Signal.scope "hover-styles-signaled-probe" in
   let context = Lui_ui.context application scope in
   let tree_state = Signal.state scheduler styled_column in
   let root =
     Lui_elements.mount context
       (Plugin_surface_view.render_signaled dispatch (Signal.value tree_state) [] styled_column)
   in
   Signal.mount scope;
   ignore (Lui_runtime.flush application);
   check_styled_nodes "signaled" root;
   Signal.dispose_scope scope;
   Lui_runtime.drop_subtree application root;
   ignore (Lui_runtime.flush application);
   Signal.dispose_signal (Signal.value tree_state));
  (* Static renderer (wired through Plugin_renderer_hooks.render_tree_hook) *)
  (let scope = Signal.scope "hover-styles-static-probe" in
   let context = Lui_ui.context application scope in
   let root = Lui_elements.mount context (!Plugin_renderer_hooks.render_tree_hook dispatch styled_column) in
   Signal.mount scope;
   ignore (Lui_runtime.flush application);
   check_styled_nodes "static" root;
   Signal.dispose_scope scope;
   Lui_runtime.drop_subtree application root;
   ignore (Lui_runtime.flush application));
  (* Plain containers emit none of the interaction props *)
  (let scope = Signal.scope "hover-styles-plain-probe" in
   let context = Lui_ui.context application scope in
   let tree_state = Signal.state scheduler plain_tree in
   let root_sig =
     Lui_elements.mount context
       (Plugin_surface_view.render_signaled dispatch (Signal.value tree_state) [] plain_tree)
   in
   let root_static = Lui_elements.mount context (!Plugin_renderer_hooks.render_tree_hook dispatch plain_tree) in
   Signal.mount scope;
   ignore (Lui_runtime.flush application);
   check_plain_nodes "signaled" root_sig;
   check_plain_nodes "static" root_static;
   Signal.dispose_scope scope;
   Lui_runtime.drop_subtree application root_sig;
   Lui_runtime.drop_subtree application root_static;
   ignore (Lui_runtime.flush application);
   Signal.dispose_signal (Signal.value tree_state));
  (* Fingerprint excludes hover/pressed/cursor so reactive style updates never
     remount containers or drop focus from nested controls *)
  let fp = Plugin_surface_view.fingerprint_string in
  let col_base = base_column [||] in
  List.iter (fun (name, variant) ->
    check ("column fingerprint ignores " ^ name) (fp col_base = fp variant))
    [ "hover_background", base_column ~hover_background:"accent" [||]
    ; "hover_border_color", base_column ~hover_border_color:"#334455" [||]
    ; "hover_opacity", base_column ~hover_opacity:0.8 [||]
    ; "pressed_background", base_column ~pressed_background:"#112233" [||]
    ; "pressed_opacity", base_column ~pressed_opacity:0.5 [||]
    ; "cursor pointer", base_column ~cursor:`pointer [||]
    ; "cursor default", base_column ~cursor:`default [||]
    ; "cursor text", base_column ~cursor:`text [||] ];
  let row_base = base_row [||] in
  List.iter (fun (name, variant) ->
    check ("row fingerprint ignores " ^ name) (fp row_base = fp variant))
    [ "hover_background", base_row ~hover_background:"accent" [||]
    ; "hover_border_color", base_row ~hover_border_color:"#334455" [||]
    ; "hover_opacity", base_row ~hover_opacity:0.8 [||]
    ; "pressed_background", base_row ~pressed_background:"#112233" [||]
    ; "pressed_opacity", base_row ~pressed_opacity:0.5 [||]
    ; "cursor pointer", base_row ~cursor:`pointer [||] ];
  check "sidebar fingerprint also ignores hover/pressed/cursor"
    (Plugin_surface_view.sidebar_fingerprint col_base
     = Plugin_surface_view.sidebar_fingerprint (base_column ~hover_background:"accent" ~cursor:`pointer [||]));

  (* Mounted regression test (matching Plugin_popup_view.surface_panel's keyed
     fingerprint mount): changing or clearing hover/pressed/cursor props on
     Column and Row updates the mounted nodes in place and preserves a focused
     nested Text_input's exact node ID with zero DropNode/CreateNode remounts. *)
  (let recorded_ops = ref [] in
   let rec_backend =
     { Lui_protocol.backend_profile =
         Lui_protocol.profile Lui_protocol.MacOS Lui_protocol.GenericHost
     ; apply_batch = (fun batch -> recorded_ops := batch.Lui_protocol.ops @ !recorded_ops; true) }
   in
   let rec_app = Lui_runtime.create scheduler rec_backend in
   let rec_prop node prop =
     match Hashtbl.find_opt rec_app.Lui_runtime.runtime_properties node with
     | Some properties -> Lui_protocol.Property_map.find_opt prop properties
     | None -> None
   in
   let rec find_kind target node =
     match Hashtbl.find_opt rec_app.Lui_runtime.mounted_nodes node with
     | Some kind when kind = target -> Some node
     | _ -> List.find_map (find_kind target) (Lui_runtime.children rec_app node)
   in
   let make_input_tree ~value
       ?col_hbg ?col_hbc ?col_hop ?col_pbg ?col_pop ?col_cur
       ?row_hbg ?row_hbc ?row_hop ?row_pbg ?row_pop ?row_cur () =
     base_column
       ?hover_background:col_hbg ?hover_border_color:col_hbc ?hover_opacity:col_hop
       ?pressed_background:col_pbg ?pressed_opacity:col_pop ?cursor:col_cur
       [| base_row
            ?hover_background:row_hbg ?hover_border_color:row_hbc ?hover_opacity:row_hop
            ?pressed_background:row_pbg ?pressed_opacity:row_pop ?cursor:row_cur
            [| Plugin_ui.Text_input
                 { search = false
                 ; multiline = false
                 ; value
                 ; placeholder = "Type"
                 ; on_change = 1
                 ; on_submit = None } |] |]
   in
   let tree_1 =
     make_input_tree ~value:""
       ~col_hbg:"accent" ~col_hbc:"border" ~col_hop:0.85
       ~col_pbg:"secondary" ~col_pop:0.65 ~col_cur:`pointer
       ~row_hbg:"#223344" ~row_hbc:"border" ~row_hop:0.9
       ~row_pbg:"secondary" ~row_pop:0.7 ~row_cur:`text ()
   in
   let tree_state = Signal.state scheduler tree_1 in
   let scope = Signal.scope "hover-styles-inplace-focus-probe" in
   let context = Lui_ui.context rec_app scope in
   let keyed_entries =
     Signal.own_signal scope
       (Signal.map (fun tree -> [ Plugin_surface_view.fingerprint_string tree, tree ])
          (Signal.value tree_state))
   in
   let host =
     Lui_elements.box
       [ Lui_elements.keyed
           ~source:keyed_entries
           ~key:fst
           ~cmp:String.compare
           ~mount:(fun entry ->
             Lui_elements.scoped (fun ctx ->
               let _, tree = Signal.get entry in
               let tree_s = Logseq_el.own ctx (Signal.map snd entry) in
               Plugin_surface_view.render_signaled dispatch tree_s [] tree)) ]
   in
   let root = Lui_elements.mount context host in
   Signal.mount scope;
   ignore (Lui_runtime.flush rec_app);
   let col_id = Option.get (find_kind Lui_protocol.Column root) in
   let row_id = Option.get (find_kind Lui_protocol.Row root) in
   let input_id = Option.get (find_kind Lui_protocol.Input root) in
   check "initial keyed mount sets column hover border"
     (rec_prop col_id Lui_protocol.HoverBorder = Some (Lui_protocol.StringValue (Option.get (Ui_theme.semantic_color_var "border"))));
   check "initial keyed mount sets row cursor"
     (rec_prop row_id Lui_protocol.Cursor = Some (Lui_protocol.StringValue "text"));
   let no_structural_remount ops =
     not (List.exists (function
       | Lui_protocol.CreateNode _ | Lui_protocol.DropNode _ | Lui_protocol.DetachSubtree _ -> true
       | _ -> false) ops)
   in
   (* Update all 6 props on both Column and Row while editing the nested input *)
   recorded_ops := [];
   let tree_2 =
     make_input_tree ~value:"a"
       ~col_hbg:"#112233" ~col_hbc:"primary" ~col_hop:0.75
       ~col_pbg:"card" ~col_pop:0.5 ~col_cur:`default
       ~row_hbg:"card" ~row_hbc:"accent" ~row_hop:0.8
       ~row_pbg:"#334455" ~row_pop:0.6 ~row_cur:`pointer ()
   in
   Signal.set tree_state tree_2;
   ignore (Lui_runtime.flush rec_app);
   check "style update emits zero CreateNode/DropNode remounts" (no_structural_remount !recorded_ops);
   check "style update preserves Column, Row, and focused Input node IDs"
     (find_kind Lui_protocol.Column root = Some col_id
      && find_kind Lui_protocol.Row root = Some row_id
      && find_kind Lui_protocol.Input root = Some input_id
      && Lui_runtime.node_live rec_app input_id);
   check "nested input value updates in place during style change"
     (rec_prop input_id Lui_protocol.TextValue = Some (Lui_protocol.StringValue "a"));
   check "column props update in place"
     (rec_prop col_id Lui_protocol.HoverBackground = Some (Lui_protocol.StringValue "#112233")
      && rec_prop col_id Lui_protocol.HoverBorder = Some (Lui_protocol.StringValue (Option.get (Ui_theme.semantic_color_var "primary")))
      && rec_prop col_id Lui_protocol.HoverOpacity = Some (Lui_protocol.FloatValue 0.75)
      && rec_prop col_id Lui_protocol.PressedBackground = Some (Lui_protocol.StringValue (Option.get (Ui_theme.semantic_color_var "card")))
      && rec_prop col_id Lui_protocol.PressedOpacity = Some (Lui_protocol.FloatValue 0.5)
      && rec_prop col_id Lui_protocol.Cursor = Some (Lui_protocol.StringValue "default"));
   check "row props update in place"
     (rec_prop row_id Lui_protocol.HoverBackground = Some (Lui_protocol.StringValue (Option.get (Ui_theme.semantic_color_var "card")))
      && rec_prop row_id Lui_protocol.HoverBorder = Some (Lui_protocol.StringValue (Option.get (Ui_theme.semantic_color_var "accent")))
      && rec_prop row_id Lui_protocol.HoverOpacity = Some (Lui_protocol.FloatValue 0.8)
      && rec_prop row_id Lui_protocol.PressedBackground = Some (Lui_protocol.StringValue "#334455")
      && rec_prop row_id Lui_protocol.PressedOpacity = Some (Lui_protocol.FloatValue 0.6)
      && rec_prop row_id Lui_protocol.Cursor = Some (Lui_protocol.StringValue "pointer"));
   (* Clear all 6 props on both Column and Row -> must emit RemoveProp and keep input mounted *)
   recorded_ops := [];
   let tree_3 = make_input_tree ~value:"ab" () in
   Signal.set tree_state tree_3;
   ignore (Lui_runtime.flush rec_app);
   check "clearing interaction props emits zero remounts" (no_structural_remount !recorded_ops);
   check "clearing interaction props preserves Column, Row, and Input node IDs"
     (find_kind Lui_protocol.Column root = Some col_id
      && find_kind Lui_protocol.Row root = Some row_id
      && find_kind Lui_protocol.Input root = Some input_id);
   check "nested input value updates in place when styles clear"
     (rec_prop input_id Lui_protocol.TextValue = Some (Lui_protocol.StringValue "ab"));
   List.iter (fun prop ->
     check "cleared column interaction prop is removed from runtime" (rec_prop col_id prop = None);
     check "cleared column interaction prop emits RemoveProp"
       (List.mem (Lui_protocol.RemoveProp (col_id, prop)) !recorded_ops);
     check "cleared row interaction prop is removed from runtime" (rec_prop row_id prop = None);
     check "cleared row interaction prop emits RemoveProp"
       (List.mem (Lui_protocol.RemoveProp (row_id, prop)) !recorded_ops))
     interaction_props;
   (* Re-apply a subset of interaction props from absent -> present in place *)
   recorded_ops := [];
   let tree_4 =
     make_input_tree ~value:"abc"
       ~col_hbc:"accent" ~col_cur:`pointer
       ~row_hbg:"secondary" ~row_pop:0.75 ()
   in
   Signal.set tree_state tree_4;
   ignore (Lui_runtime.flush rec_app);
   check "re-applying interaction props emits zero remounts" (no_structural_remount !recorded_ops);
   check "re-applying interaction props preserves Column, Row, and Input node IDs"
     (find_kind Lui_protocol.Column root = Some col_id
      && find_kind Lui_protocol.Row root = Some row_id
      && find_kind Lui_protocol.Input root = Some input_id);
   check "re-applied subset sets only present props"
     (rec_prop col_id Lui_protocol.HoverBorder = Some (Lui_protocol.StringValue (Option.get (Ui_theme.semantic_color_var "accent")))
      && rec_prop col_id Lui_protocol.Cursor = Some (Lui_protocol.StringValue "pointer")
      && rec_prop col_id Lui_protocol.HoverBackground = None
      && rec_prop row_id Lui_protocol.HoverBackground = Some (Lui_protocol.StringValue (Option.get (Ui_theme.semantic_color_var "secondary")))
      && rec_prop row_id Lui_protocol.PressedOpacity = Some (Lui_protocol.FloatValue 0.75)
      && rec_prop row_id Lui_protocol.Cursor = None);
   Signal.dispose_scope scope;
   Lui_runtime.drop_subtree rec_app root;
   ignore (Lui_runtime.flush rec_app);
   Signal.dispose_signal (Signal.value tree_state));
  (* scale_node leaves colors, opacities, and cursor untouched *)
  (match Plugin_surface_view.scale_node 2. styled_column with
   | Plugin_ui.Column c ->
       check "scale_node preserves column hover/pressed/cursor"
         (c.gap = 8 && c.padding = 16
          && c.hover_background = Some "accent"
          && c.hover_border_color = Some "#334455"
          && c.hover_opacity = Some 0.85
          && c.pressed_background = Some "#112233"
          && c.pressed_opacity = Some 0.65
          && c.cursor = Some `pointer);
       (match c.children.(0) with
        | Plugin_ui.Row r ->
            check "scale_node preserves row hover/pressed/cursor"
              (r.gap = 8 && r.padding = 16
               && r.hover_background = Some "#223344"
               && r.hover_border_color = Some "border"
               && r.hover_opacity = Some 0.9
               && r.pressed_background = Some "secondary"
               && r.pressed_opacity = Some 0.7
               && r.cursor = Some `text)
        | _ -> failwith "scaled child is not a Row")
   | _ -> failwith "scaled root is not a Column")

let layout_and_typography_probe application scheduler =
  let base_column ?(cross = None) ?(width = None) ?(min_width = None) ?(max_width = None)
      ?(height = None) ?(min_height = None) ?(max_height = None)
      ?(grow = None) ?(shrink = None) ?(flex_basis = None) children =
    Plugin_ui.Column
      { layout = None; gap = 4; padding = 8; padding_horizontal = None; padding_vertical = None
      ; main = None; cross; background = None; border_color = None; border_width = 0
      ; corner_radius = 0; shadow = false
      ; hover_background = None; hover_border_color = None; hover_opacity = None
      ; pressed_background = None; pressed_opacity = None; cursor = None
      ; width; min_width; max_width; height; min_height
      ; max_height; width_viewport = None; height_viewport = None; grow; shrink; flex_basis
      ; on_press = None; on_context_menu = None; children }
  in
  let base_row ?(cross = None) ?(width = None) ?(min_width = None) ?(max_width = None)
      ?(height = None) ?(min_height = None) ?(max_height = None)
      ?(grow = None) ?(shrink = None) ?(flex_basis = None) children =
    Plugin_ui.Row
      { gap = 4; padding = 6; padding_horizontal = None; padding_vertical = None
      ; main = None; cross; background = None; border_color = None; border_width = 0
      ; corner_radius = 0; shadow = false
      ; hover_background = None; hover_border_color = None; hover_opacity = None
      ; pressed_background = None; pressed_opacity = None; cursor = None
      ; width; min_width; max_width; height; min_height
      ; max_height; width_viewport = None; height_viewport = None; grow; shrink; flex_basis
      ; flex_wrap = false; on_press = None; on_context_menu = None; children }
  in
  let base_grid ?(cross = None) ?(min_width = None) ?(min_height = None) ?(grow = None) children =
    Plugin_ui.Grid { columns = 2; gap = 4; padding = 4; cross; min_width; min_height; grow; children }
  in
  let styled_text ?(strikethrough = false) ?(max_lines = None) ?(white_space = None) ?(ellipsis = false) content =
    Plugin_ui.Text
      { content
      ; style = { probe_style with strikethrough; max_lines; white_space; ellipsis } }
  in
  (* fingerprint covers every new layout and typography prop *)
  let fp = Plugin_surface_view.fingerprint_string in
  let plain_col = base_column [||] in
  check "column fingerprint changes with cross stretch" (fp plain_col <> fp (base_column ~cross:(Some "stretch") [||]));
  check "column fingerprint changes with min_width" (fp plain_col <> fp (base_column ~min_width:(Some 0) [||]));
  check "column fingerprint changes with min_height" (fp plain_col <> fp (base_column ~min_height:(Some 40) [||]));
  check "column fingerprint changes with max_height" (fp plain_col <> fp (base_column ~max_height:(Some 200) [||]));
  check "column fingerprint changes with grow" (fp plain_col <> fp (base_column ~grow:(Some 1.) [||]));
  check "column fingerprint changes with flex_basis" (fp plain_col <> fp (base_column ~flex_basis:(Some 0) [||]));
  let plain_row = base_row [||] in
  check "row fingerprint changes with cross stretch" (fp plain_row <> fp (base_row ~cross:(Some "stretch") [||]));
  check "row fingerprint changes with min_width" (fp plain_row <> fp (base_row ~min_width:(Some 10) [||]));
  check "row fingerprint changes with min_height" (fp plain_row <> fp (base_row ~min_height:(Some 10) [||]));
  check "row fingerprint changes with max_height" (fp plain_row <> fp (base_row ~max_height:(Some 90) [||]));
  check "row fingerprint changes with grow" (fp plain_row <> fp (base_row ~grow:(Some 2.) [||]));
  check "row fingerprint changes with flex_basis" (fp plain_row <> fp (base_row ~flex_basis:(Some 80) [||]));
  let plain_grid = base_grid [||] in
  check "grid fingerprint changes with cross" (fp plain_grid <> fp (base_grid ~cross:(Some "stretch") [||]));
  check "grid fingerprint changes with min_width" (fp plain_grid <> fp (base_grid ~min_width:(Some 100) [||]));
  check "grid fingerprint changes with min_height" (fp plain_grid <> fp (base_grid ~min_height:(Some 50) [||]));
  check "grid fingerprint changes with grow" (fp plain_grid <> fp (base_grid ~grow:(Some 1.) [||]));
  let plain_text = styled_text "hello" in
  check "text fingerprint changes with strikethrough" (fp plain_text <> fp (styled_text ~strikethrough:true "hello"));
  check "text fingerprint changes with max_lines" (fp plain_text <> fp (styled_text ~max_lines:(Some 2) "hello"));
  check "text fingerprint changes with white_space" (fp plain_text <> fp (styled_text ~white_space:(Some "nowrap") "hello"));
  check "text fingerprint changes with ellipsis" (fp plain_text <> fp (styled_text ~ellipsis:true "hello"));
  let rich strike =
    Plugin_ui.Rich_text
      { runs = [| Plugin_ui.Inline_text { text = "task"; bold = false; italic = false; strikethrough = strike; background = None } |] }
  in
  check "rich-text fingerprint changes with inline strikethrough" (fp (rich false) <> fp (rich true));
  (* scale_node scales px layout metrics while keeping dimensionless flex ratios unchanged *)
  let scaled_col =
    Plugin_surface_view.scale_node 2.
      (base_column ~width:(Some 100) ~min_width:(Some 0) ~max_width:(Some 200)
         ~height:(Some 50) ~min_height:(Some 25) ~max_height:(Some 150)
         ~grow:(Some 1.5) ~shrink:(Some 0.5) ~flex_basis:(Some 60)
         [| base_row ~min_width:(Some 30) ~min_height:(Some 15) ~max_height:(Some 80)
              ~grow:(Some 2.) ~flex_basis:(Some 40) [||]
          ; base_grid ~min_width:(Some 45) ~min_height:(Some 20) ~grow:(Some 3.) [||] |])
  in
  (match scaled_col with
   | Plugin_ui.Column c ->
       check "scale_node scales column px metrics and preserves grow/shrink"
         (c.width = Some 200 && c.min_width = Some 0 && c.max_width = Some 400
          && c.height = Some 100 && c.min_height = Some 50 && c.max_height = Some 300
          && c.flex_basis = Some 120 && c.grow = Some 1.5 && c.shrink = Some 0.5);
       (match c.children.(0) with
        | Plugin_ui.Row r ->
            check "scale_node scales row px metrics and preserves grow"
              (r.min_width = Some 60 && r.min_height = Some 30 && r.max_height = Some 160
               && r.flex_basis = Some 80 && r.grow = Some 2.)
        | _ -> failwith "expected scaled row");
       (match c.children.(1) with
        | Plugin_ui.Grid g ->
            check "scale_node scales grid min dimensions and preserves grow"
              (g.min_width = Some 90 && g.min_height = Some 40 && g.grow = Some 3.)
        | _ -> failwith "expected scaled grid")
   | _ -> failwith "expected scaled column");
  (* verify rendered LUI properties in BOTH render_signaled and static render *)
  let prop_of node prop =
    match Hashtbl.find_opt application.Lui_runtime.runtime_properties node with
    | Some properties -> Lui_protocol.Property_map.find_opt prop properties
    | None -> None
  in
  let with_mounted label tree verify =
    let dispatch ~slot:_ ~args:_ = () in
    List.iter
      (fun (mode, build) ->
        let scope = Signal.scope ("layout-typo-" ^ label ^ "-" ^ mode) in
        let context = Lui_ui.context application scope in
        let root = Lui_elements.mount context (build context) in
        Signal.mount scope;
        ignore (Lui_runtime.flush application);
        verify mode root;
        Signal.dispose_scope scope;
        Lui_runtime.drop_subtree application root;
        ignore (Lui_runtime.flush application))
      [ ( "signaled"
        , fun context ->
            let state = Signal.state scheduler tree in
            Signal.on_dispose context.Lui_ui.ui_scope (fun () -> Signal.dispose_signal (Signal.value state));
            Plugin_surface_view.render_signaled dispatch (Signal.value state) [] tree )
      ; ("static", fun _ -> (!Plugin_renderer_hooks.render_tree_hook) dispatch tree) ]
  in
  let layout_tree =
    base_column ~cross:(Some "stretch") ~min_width:(Some 120) ~min_height:(Some 40)
      ~max_height:(Some 300) ~grow:(Some 2.) ~flex_basis:(Some 80)
      [| base_row ~cross:(Some "stretch") ~min_width:(Some 0) ~min_height:(Some 0)
           ~max_height:(Some 180) ~grow:(Some 1.) ~flex_basis:(Some 0)
           [| styled_text ~strikethrough:true ~max_lines:(Some 2) ~white_space:(Some "nowrap") ~ellipsis:true "clamped"
            ; styled_text "plain"
            ; rich true |]
       ; base_grid ~cross:(Some "stretch") ~min_width:(Some 160) ~min_height:(Some 60) ~grow:(Some 1.5)
           [| styled_text ~white_space:(Some "pre-wrap") "a\nb" |] |]
  in
  with_mounted "props" layout_tree (fun mode root ->
    check (mode ^ ": column forwards stretch, min/max, grow, flex_basis")
      (prop_of root Lui_protocol.CrossAlignment = Some (Lui_protocol.StringValue "stretch")
       && prop_of root Lui_protocol.MinWidth = Some (Lui_protocol.IntValue 120)
       && prop_of root Lui_protocol.MinHeight = Some (Lui_protocol.IntValue 40)
       && prop_of root Lui_protocol.MaxHeight = Some (Lui_protocol.IntValue 300)
       && prop_of root Lui_protocol.GrowValue = Some (Lui_protocol.FloatValue 2.)
       && prop_of root Lui_protocol.FlexBasis = Some (Lui_protocol.IntValue 80));
    match Lui_runtime.children application root with
    | [ row_node; grid_node ] ->
        check (mode ^ ": row forwards stretch, zero min/basis, max_height, grow")
          (prop_of row_node Lui_protocol.CrossAlignment = Some (Lui_protocol.StringValue "stretch")
           && prop_of row_node Lui_protocol.MinWidth = Some (Lui_protocol.IntValue 0)
           && prop_of row_node Lui_protocol.MinHeight = Some (Lui_protocol.IntValue 0)
           && prop_of row_node Lui_protocol.MaxHeight = Some (Lui_protocol.IntValue 180)
           && prop_of row_node Lui_protocol.GrowValue = Some (Lui_protocol.FloatValue 1.)
           && prop_of row_node Lui_protocol.FlexBasis = Some (Lui_protocol.IntValue 0));
        check (mode ^ ": grid forwards cross, min_width, min_height, grow")
          (prop_of grid_node Lui_protocol.CrossAlignment = Some (Lui_protocol.StringValue "stretch")
           && prop_of grid_node Lui_protocol.MinWidth = Some (Lui_protocol.IntValue 160)
           && prop_of grid_node Lui_protocol.MinHeight = Some (Lui_protocol.IntValue 60)
           && prop_of grid_node Lui_protocol.GrowValue = Some (Lui_protocol.FloatValue 1.5));
        (match Lui_runtime.children application row_node with
         | [ clamped_node; plain_node; rich_row_node ] ->
             check (mode ^ ": text forwards strikethrough, line_clamp, white_space, ellipsis and overflow hidden")
               (prop_of clamped_node Lui_protocol.TextDecoration = Some (Lui_protocol.StringValue "line-through")
                && prop_of clamped_node Lui_protocol.LineClamp = Some (Lui_protocol.IntValue 2)
                && prop_of clamped_node Lui_protocol.WhiteSpace = Some (Lui_protocol.StringValue "nowrap")
                && prop_of clamped_node Lui_protocol.TextOverflow = Some (Lui_protocol.StringValue "ellipsis")
                && prop_of clamped_node Lui_protocol.Overflow = Some (Lui_protocol.StringValue "hidden"));
             check (mode ^ ": plain text omits optional typography props")
               (prop_of plain_node Lui_protocol.TextDecoration = None
                && prop_of plain_node Lui_protocol.LineClamp = None
                && prop_of plain_node Lui_protocol.WhiteSpace = None
                && prop_of plain_node Lui_protocol.TextOverflow = None
                && prop_of plain_node Lui_protocol.Overflow = None);
             (match Lui_runtime.children application rich_row_node with
              | [ run_node ] ->
                  check (mode ^ ": rich-text inline run forwards strikethrough")
                    (prop_of run_node Lui_protocol.TextDecoration = Some (Lui_protocol.StringValue "line-through"))
              | _ -> failwith (mode ^ ": expected single rich-text run"))
         | _ -> failwith (mode ^ ": expected three row children"));
        (match Lui_runtime.children application grid_node with
         | [ pre_node ] ->
             check (mode ^ ": text forwards pre-wrap white_space")
               (prop_of pre_node Lui_protocol.WhiteSpace = Some (Lui_protocol.StringValue "pre-wrap"))
         | _ -> failwith (mode ^ ": expected single grid child"))
    | _ -> failwith (mode ^ ": expected row and grid children"));
  (* canvas ancestor flex_fill fallback vs explicit prop override *)
  let canvas_fallback_tree = base_column [| probe_canvas [] |] in
  with_mounted "canvas-fallback" canvas_fallback_tree (fun mode root ->
    check (mode ^ ": canvas ancestor gets flex_fill fallback when props omitted")
      (prop_of root Lui_protocol.GrowValue = Some (Lui_protocol.FloatValue 1.)
       && prop_of root Lui_protocol.MinWidth = Some (Lui_protocol.IntValue 0)
       && prop_of root Lui_protocol.MinHeight = Some (Lui_protocol.IntValue 0)));
  let canvas_override_tree =
    base_column ~grow:(Some 0.) ~min_width:(Some 320) ~min_height:(Some 180)
      [| base_row ~grow:(Some 2.) ~min_width:(Some 200)
           [| base_grid ~grow:(Some 0.5) ~min_height:(Some 90) [| probe_canvas [] |] |] |]
  in
  with_mounted "canvas-override" canvas_override_tree (fun mode root ->
    check (mode ^ ": explicit column props override canvas flex_fill fallback")
      (prop_of root Lui_protocol.GrowValue = Some (Lui_protocol.FloatValue 0.)
       && prop_of root Lui_protocol.MinWidth = Some (Lui_protocol.IntValue 320)
       && prop_of root Lui_protocol.MinHeight = Some (Lui_protocol.IntValue 180));
    match Lui_runtime.children application root with
    | [ row_node ] ->
        check (mode ^ ": explicit row grow/min_width override while omitted min_height falls back to 0")
          (prop_of row_node Lui_protocol.GrowValue = Some (Lui_protocol.FloatValue 2.)
           && prop_of row_node Lui_protocol.MinWidth = Some (Lui_protocol.IntValue 200)
           && prop_of row_node Lui_protocol.MinHeight = Some (Lui_protocol.IntValue 0));
        (match Lui_runtime.children application row_node with
         | [ grid_node ] ->
             check (mode ^ ": explicit grid grow/min_height override while omitted min_width falls back to 0")
               (prop_of grid_node Lui_protocol.GrowValue = Some (Lui_protocol.FloatValue 0.5)
                && prop_of grid_node Lui_protocol.MinWidth = Some (Lui_protocol.IntValue 0)
                && prop_of grid_node Lui_protocol.MinHeight = Some (Lui_protocol.IntValue 90))
         | _ -> failwith (mode ^ ": expected grid child in canvas override"))
    | _ -> failwith (mode ^ ": expected row child in canvas override"))

let canvas_reconcile_probe application scheduler =
  let scope = Signal.scope "canvas-reconcile-probe" in
  let context = Lui_ui.context application scope in
  let tree_a =
    probe_canvas
      [ probe_canvas_node "root" 0. "Root"
      ; probe_canvas_node "alpha" 100. "Alpha"
      ; probe_canvas_node "grandchild" 200. "Grandchild"
      ; probe_canvas_node "great" 300. "Great grandchild" ]
  in
  let tree_b =
    probe_canvas
      [ probe_canvas_node "grandchild" 20. "Grandchild updated"
      ; probe_canvas_node "alpha" 120. "Alpha"
      ; probe_canvas_node "new-root" 220. "New root" ]
  in
  let tree_state = Signal.state scheduler tree_a in
  let dispatch ~slot:_ ~args:_ = () in
  let root =
    Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value tree_state) [] tree_a)
  in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  let canvas_keys () =
    List.filter_map
      (fun node -> Hashtbl.find_opt application.Lui_runtime.runtime_reload_keys node)
      (Lui_runtime.children application root)
  in
  check "probe canvas mounts all initial keys"
    (canvas_keys () = [ "root"; "alpha"; "grandchild"; "great" ]);
  Signal.set tree_state tree_b;
  ignore (Lui_runtime.flush application);
  check "removed canvas keys unmount and reordered survivors keep order"
    (canvas_keys () = [ "grandchild"; "alpha"; "new-root" ]);
  let texts = runtime_texts application root in
  check "surviving canvas key updates lensed text after reindexing"
    (List.mem "Grandchild updated" texts && not (List.mem "Grandchild" texts));
  check "removed canvas text does not remain visible"
    (not (List.mem "Root" texts) && not (List.mem "Great grandchild" texts));
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value tree_state)

let probe_column ?(layout = None) ?(padding = 0) children =
  Plugin_ui.Column
    { layout
    ; gap = 4
    ; padding
    ; padding_horizontal = None
    ; padding_vertical = None
    ; main = None
    ; cross = None
    ; background = None
    ; border_color = None
    ; border_width = 0
    ; corner_radius = 0
    ; shadow = false; on_press = None; on_context_menu = None
    ; hover_background = None; hover_border_color = None; hover_opacity = None
    ; pressed_background = None; pressed_opacity = None; cursor = None
    ; width = None
    ; min_width = None
    ; max_width = None
    ; height = None
    ; min_height = None
    ; max_height = None
    ; width_viewport = None
    ; height_viewport = None
    ; grow = None
    ; shrink = None
    ; flex_basis = None
    ; children = Array.of_list children }

let probe_row children =
  Plugin_ui.Row
    { gap = 4
    ; padding = 0
    ; padding_horizontal = None
    ; padding_vertical = None
    ; main = None
    ; cross = None
    ; background = None
    ; border_color = None
    ; border_width = 0
    ; corner_radius = 0
    ; shadow = false; on_press = None; on_context_menu = None
    ; hover_background = None; hover_border_color = None; hover_opacity = None
    ; pressed_background = None; pressed_opacity = None; cursor = None
    ; width = None
    ; min_width = None
    ; max_width = None
    ; height = None
    ; min_height = None
    ; max_height = None
    ; width_viewport = None
    ; height_viewport = None
    ; grow = None
    ; shrink = None
    ; flex_basis = None
    ; flex_wrap = false
    ; children = Array.of_list children }

let probe_grid columns children =
  Plugin_ui.Grid
    { columns; gap = 4; padding = 0; cross = None; min_width = None; min_height = None; grow = None
    ; children = Array.of_list children }

let keyed_node key child = Plugin_ui.Keyed { key; child }

let keyed_container_reconcile_probe application scheduler =
  let open Plugin_surface_view in
  let make_card key title ~input_val ~checked ~progress ~slider_val ~opacity
      ~on_change ~on_submit ~on_toggle ~on_press ~on_slider ~on_hover ?(padding = 0) ?extra () =
    let base =
      [ probe_text title
      ; Plugin_ui.Text_input
          { search = false
          ; multiline = false
          ; value = input_val
          ; placeholder = "ph-" ^ key
          ; on_change
          ; on_submit = Some on_submit }
      ; Plugin_ui.Checkbox { checked; label = "chk-" ^ key; on_toggle }
      ; Plugin_ui.Button
          { label = "btn-" ^ title
          ; on_press
          ; on_navigate = None
          ; navigation_target = false
          ; variant = Plugin_ui.Default
          ; icon = None
          ; children = [||] }
      ; Plugin_ui.Progress { value = progress }
      ; Plugin_ui.Slider { value = slider_val; label = "sld-" ^ key; on_change = on_slider }
      ; Plugin_ui.Hoverable { child = probe_text ("hov-" ^ key); opacity; on_hover } ]
    in
    let children = match extra with Some node -> base @ [node] | None -> base in
    keyed_node key (probe_column ~padding children)
  in
  let wrap_scroll child =
    Plugin_ui.Scroll { child; viewport = None; orientation = Plugin_ui.Scroll_vertical }
  in
  let card_a1 =
    make_card "alpha" "Alpha v1" ~input_val:"draft-a1" ~checked:false ~progress:0.25
      ~slider_val:0.2 ~opacity:0.4 ~on_change:101 ~on_submit:102 ~on_toggle:103
      ~on_press:104 ~on_slider:105 ~on_hover:106 ()
  in
  let card_b1 =
    make_card "beta" "Beta v1" ~input_val:"draft-b1" ~checked:true ~progress:0.75
      ~slider_val:0.8 ~opacity:0.9 ~on_change:201 ~on_submit:202 ~on_toggle:203
      ~on_press:204 ~on_slider:205 ~on_hover:206 ()
  in
  let card_z =
    make_card "zero" "Zero" ~input_val:"draft-z" ~checked:false ~progress:0.1
      ~slider_val:0.1 ~opacity:0.5 ~on_change:401 ~on_submit:402 ~on_toggle:403
      ~on_press:404 ~on_slider:405 ~on_hover:406 ()
  in
  let card_a2 =
    make_card "alpha" "Alpha v2" ~input_val:"draft-a2" ~checked:true ~progress:0.9
      ~slider_val:0.7 ~opacity:1.0 ~on_change:301 ~on_submit:302 ~on_toggle:303
      ~on_press:304 ~on_slider:305 ~on_hover:306 ()
  in
  let card_b_expanded =
    make_card "beta" "Beta v1" ~input_val:"draft-b1" ~checked:true ~progress:0.75
      ~slider_val:0.8 ~opacity:0.9 ~on_change:201 ~on_submit:202 ~on_toggle:203
      ~on_press:204 ~on_slider:205 ~on_hover:206 ~extra:(probe_text "Expanded details") ()
  in
  let card_b_restyled =
    make_card "beta" "Beta v1" ~input_val:"draft-b1" ~checked:true ~progress:0.75
      ~slider_val:0.8 ~opacity:0.9 ~on_change:201 ~on_submit:202 ~on_toggle:203
      ~on_press:204 ~on_slider:205 ~on_hover:206 ~padding:8 ~extra:(probe_text "Expanded details") ()
  in
  let tree_1 = wrap_scroll (probe_column [card_a1; card_b1]) in
  let tree_2 = wrap_scroll (probe_column [card_z; card_b1; card_a2]) in
  let tree_3 = wrap_scroll (probe_column [card_z; card_b_expanded; card_a2]) in
  let tree_3b = wrap_scroll (probe_column [card_z; card_b_restyled; card_a2]) in
  let tree_4 = wrap_scroll (probe_column [card_b_restyled; card_a2]) in
  let tree_unkeyed = wrap_scroll (probe_column [probe_text "Alpha v2"; probe_text "Beta v1"]) in

  (* 1. Fingerprint invariants *)
  check "keyed scroll+column fingerprint unchanged on prepend and reorder"
    (fingerprint_string tree_1 = fingerprint_string tree_2);
  check "keyed scroll+column fingerprint unchanged when one child changes structure"
    (fingerprint_string tree_1 = fingerprint_string tree_3);
  check "keyed scroll+column fingerprint unchanged on child removal"
    (fingerprint_string tree_1 = fingerprint_string tree_4);
  check "scroll+column fingerprint unchanged across 0 <-> 1 keyed children and keyed/unkeyed transitions"
    (fingerprint_string tree_1 = fingerprint_string tree_unkeyed
     && fingerprint_string tree_1 = fingerprint_string (wrap_scroll (probe_column [])));
  check "column container prop change still changes container fingerprint"
    (fingerprint_string (probe_column [probe_text "a"])
     <> fingerprint_string (probe_column ~layout:(Some "tiles") [probe_text "a"]));
  check "row fingerprint unchanged on reorder, insertion, and empty boundary"
    (fingerprint_string (probe_row [keyed_node "c1" (probe_text "1"); keyed_node "c2" (probe_text "2")])
     = fingerprint_string (probe_row [keyed_node "c2" (probe_text "2"); keyed_node "c3" (probe_text "3"); keyed_node "c1" (probe_text "1")])
     && fingerprint_string (probe_row [keyed_node "c1" (probe_text "1")])
     = fingerprint_string (probe_row [probe_text "1"]));
  check "grid fingerprint unchanged on reorder, insertion, and empty boundary"
    (fingerprint_string (probe_grid 7 [keyed_node "d1" (probe_text "1"); keyed_node "d2" (probe_text "2")])
     = fingerprint_string (probe_grid 7 [keyed_node "d2" (probe_text "2"); keyed_node "d3" (probe_text "3"); keyed_node "d1" (probe_text "1")])
     && fingerprint_string (probe_grid 7 [keyed_node "d1" (probe_text "1")])
     = fingerprint_string (probe_grid 7 [probe_text "1"]));
  check "grid columns prop change still changes grid fingerprint"
    (fingerprint_string (probe_grid 7 [keyed_node "d1" (probe_text "1")])
     <> fingerprint_string (probe_grid 5 [keyed_node "d1" (probe_text "1")]));
  check "adding a canvas inside a keyed child changes parent container fingerprint for flex_fill"
    (fingerprint_string (probe_column [keyed_node "a" (probe_text "x")])
     <> fingerprint_string (probe_column [keyed_node "a" (probe_canvas [])]));

  (* 2. at_path resolution across Node_key after reorder/insertion/removal *)
  let text_at tree path =
    match at_path tree path with
    | Some (Plugin_ui.Text t) -> Some t.content
    | _ -> None
  in
  let alpha_text_path = [Child_index 0; Node_key "alpha"; Child_index 0] in
  let beta_text_path = [Child_index 0; Node_key "beta"; Child_index 0] in
  let zero_text_path = [Child_index 0; Node_key "zero"; Child_index 0] in
  check "at_path resolves Node_key before reorder"
    (text_at tree_1 alpha_text_path = Some "Alpha v1"
     && text_at tree_1 beta_text_path = Some "Beta v1"
     && text_at tree_1 zero_text_path = None);
  check "at_path follows Node_key after prepend and reorder"
    (text_at tree_2 alpha_text_path = Some "Alpha v2"
     && text_at tree_2 beta_text_path = Some "Beta v1"
     && text_at tree_2 zero_text_path = Some "Zero");
  check "at_path returns None once a keyed child is removed"
    (text_at tree_4 zero_text_path = None
     && text_at tree_4 alpha_text_path = Some "Alpha v2");
  let mixed = probe_column [probe_text "Header"; keyed_node "k1" (probe_text "Card"); probe_text "Footer"] in
  check "at_path handles mixed keyed and unkeyed siblings"
    (text_at mixed [Child_index 0] = Some "Header"
     && text_at mixed [Node_key "k1"] = Some "Card"
     && text_at mixed [Child_index 2] = Some "Footer");

  (* 3. Live mounted LUI tree wrapped in root keyed ~key:fingerprint_string
     (mirroring Plugin_popup_view) — proves Scroll, Column, surviving cards,
     and nested Text_input keep identical mounted LUI node IDs, update
     lensed props in place, and dispatch updated callback slots. *)
  let scope = Signal.scope "keyed-container-reconcile-probe" in
  let context = Lui_ui.context application scope in
  let tree_state = Signal.state scheduler tree_1 in
  let dispatched = ref [] in
  let dispatch ~slot ~args = dispatched := (slot, args) :: !dispatched in
  let root_elem =
    Lui_elements.box
      [ Lui_elements.keyed
          ~source:(Signal.map (fun tree -> [fingerprint_string tree, tree]) (Signal.value tree_state))
          ~key:fst
          ~cmp:String.compare
          ~mount:(fun entry ->
            Lui_elements.scoped (fun ctx ->
              let _, tree = Signal.get entry in
              let tree_s = Logseq_el.own ctx (Signal.map snd entry) in
              render_signaled dispatch tree_s [] tree)) ]
  in
  let root = Lui_elements.mount context root_elem in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);

  let prop_of node prop =
    match Hashtbl.find_opt application.Lui_runtime.runtime_properties node with
    | Some props -> Lui_protocol.Property_map.find_opt prop props
    | None -> None
  in
  let rec find_kind target_kind node =
    if Hashtbl.find_opt application.Lui_runtime.mounted_nodes node = Some target_kind
    then Some node
    else List.find_map (find_kind target_kind) (Lui_runtime.children application node)
  in
  let rec find_with_prop prop node =
    if Option.is_some (prop_of node prop) then Some node
    else List.find_map (find_with_prop prop) (Lui_runtime.children application node)
  in
  let mounted_scroll () = List.hd (Lui_runtime.children application root) in
  let mounted_column () = List.hd (Lui_runtime.children application (mounted_scroll ())) in
  let mounted_cards () = Lui_runtime.children application (mounted_column ()) in
  let update tree =
    Signal.set tree_state tree;
    ignore (Lui_runtime.flush application)
  in

  let scroll_id_1 = mounted_scroll () in
  let column_id_1 = mounted_column () in
  let alpha_id_1, beta_id_1 =
    match mounted_cards () with
    | [a; b] -> a, b
    | cards -> failwith ("expected 2 mounted cards, got " ^ string_of_int (List.length cards))
  in
  let alpha_input_id_1 = Option.get (find_kind Lui_protocol.Input alpha_id_1) in
  let beta_input_id_1 = Option.get (find_kind Lui_protocol.Input beta_id_1) in
  let alpha_checkbox_id = Option.get (find_kind Lui_protocol.Checkbox alpha_id_1) in
  let alpha_progress_id = Option.get (find_kind Lui_protocol.Progress alpha_id_1) in
  let alpha_slider_id = Option.get (find_kind Lui_protocol.Slider alpha_id_1) in
  let alpha_hover_id = Option.get (find_with_prop Lui_protocol.Opacity alpha_id_1) in
  let alpha_button_id () = Option.get (find_kind Lui_protocol.Button alpha_id_1) in

  (* Update 1: prepend "zero", swap "beta" before "alpha", update alpha's
     lensed values and rotate alpha's callback slots *)
  update tree_2;
  check "Scroll LUI node ID preserved across keyed prepend and reorder"
    (mounted_scroll () = scroll_id_1);
  check "Column LUI node ID preserved across keyed prepend and reorder"
    (mounted_column () = column_id_1);
  let zero_id_2, beta_id_2, alpha_id_2 =
    match mounted_cards () with
    | [z; b; a] -> z, b, a
    | cards -> failwith ("expected 3 mounted cards after prepend, got " ^ string_of_int (List.length cards))
  in
  check "surviving keyed cards keep exact LUI node IDs in reordered positions"
    (beta_id_2 = beta_id_1 && alpha_id_2 = alpha_id_1 && zero_id_2 <> alpha_id_1 && zero_id_2 <> beta_id_1);
  check "nested Text_input LUI node IDs preserved (focus/editing state intact)"
    (find_kind Lui_protocol.Input alpha_id_2 = Some alpha_input_id_1
     && find_kind Lui_protocol.Input beta_id_2 = Some beta_input_id_1);
  check "lensed Text inside reordered keyed card updated in place"
    (List.mem "Alpha v2" (runtime_texts application alpha_id_2)
     && not (List.mem "Alpha v1" (runtime_texts application alpha_id_2)));
  check "lensed Text_input value updated in place on surviving input"
    (prop_of alpha_input_id_1 Lui_protocol.TextValue = Some (Lui_protocol.StringValue "draft-a2"));
  check "lensed Checkbox checked state updated in place"
    (prop_of alpha_checkbox_id Lui_protocol.Checked = Some (Lui_protocol.BoolValue true));
  check "lensed Progress value updated in place"
    (prop_of alpha_progress_id Lui_protocol.ProgressValue = Some (Lui_protocol.FloatValue 0.9));
  check "lensed Slider value updated in place"
    (prop_of alpha_slider_id Lui_protocol.ProgressValue = Some (Lui_protocol.FloatValue 0.7));
  check "lensed Hoverable opacity updated in place"
    (prop_of alpha_hover_id Lui_protocol.Opacity = Some (Lui_protocol.FloatValue 1.0));

  (* Dispatch events on the surviving mounted controls inside reordered "alpha"
     and verify every callback routes to the NEW rotated slot (301..306). *)
  dispatched := [];
  let send_ev ev =
    ignore (Lui_runtime.dispatch application ev);
    ignore (Lui_runtime.flush application)
  in
  send_ev (Lui_protocol.TextChanged (alpha_input_id_1, "typed"));
  send_ev (Lui_protocol.Submit alpha_input_id_1);
  send_ev (Lui_protocol.ToggleChanged (alpha_checkbox_id, false));
  send_ev (Lui_protocol.Press (alpha_button_id ()));
  send_ev (Lui_protocol.ValueChanged (alpha_slider_id, 0.5));
  send_ev (Lui_protocol.PointerEnter alpha_hover_id);
  let slots = List.rev_map fst !dispatched in
  check "reordered surviving card dispatches updated callback slots through Node_key"
    (slots = [301; 302; 303; 304; 305; 306]);

  (* Update 2a: append a child inside "beta"'s Column — even "beta" and its input stay mounted *)
  update tree_3;
  let zero_id_3a, beta_id_3a, alpha_id_3a =
    match mounted_cards () with
    | [z; b; a] -> z, b, a
    | _ -> failwith "expected 3 mounted cards after appending child inside beta"
  in
  check "appending a child inside one keyed Column preserves that Column, its input, and siblings"
    (mounted_scroll () = scroll_id_1
     && mounted_column () = column_id_1
     && zero_id_3a = zero_id_2
     && alpha_id_3a = alpha_id_1
     && beta_id_3a = beta_id_1
     && find_kind Lui_protocol.Input alpha_id_3a = Some alpha_input_id_1
     && find_kind Lui_protocol.Input beta_id_3a = Some beta_input_id_1
     && List.mem "Expanded details" (runtime_texts application beta_id_3a));

  (* Update 2b: static prop change on "beta" remounts only "beta" while Scroll, Column, zero, and alpha stay mounted *)
  update tree_3b;
  let zero_id_3, beta_id_3, alpha_id_3 =
    match mounted_cards () with
    | [z; b; a] -> z, b, a
    | _ -> failwith "expected 3 mounted cards after structural edit on beta"
  in
  check "structural change in one keyed sibling remounts only that sibling"
    (mounted_scroll () = scroll_id_1
     && mounted_column () = column_id_1
     && zero_id_3 = zero_id_2
     && alpha_id_3 = alpha_id_1
     && find_kind Lui_protocol.Input alpha_id_3 = Some alpha_input_id_1
     && beta_id_3 <> beta_id_1
     && List.mem "Expanded details" (runtime_texts application beta_id_3));

  (* Update 3: remove "zero" — zero's LUI node drops while Scroll, Column, beta, alpha stay mounted *)
  update tree_4;
  check "removed keyed sibling drops its LUI node while survivors stay mounted"
    (not (Lui_runtime.node_live application zero_id_2)
     && mounted_scroll () = scroll_id_1
     && mounted_column () = column_id_1
     && mounted_cards () = [beta_id_3; alpha_id_1]);

  (* Update 4: empty container (1 -> 0 keyed children) and switch keyed -> unkeyed
     keep enclosing Scroll and Column mounted while reconciling children cleanly *)
  update (wrap_scroll (probe_column []));
  check "removing the last keyed child keeps Scroll and Column mounted"
    (mounted_scroll () = scroll_id_1
     && mounted_column () = column_id_1
     && mounted_cards () = []
     && not (Lui_runtime.node_live application beta_id_3)
     && not (Lui_runtime.node_live application alpha_id_1));
  update tree_unkeyed;
  let unkeyed_cards_1 = mounted_cards () in
  check "switching from empty/keyed to unkeyed children keeps Scroll and Column mounted"
    (mounted_scroll () = scroll_id_1
     && mounted_column () = column_id_1
     && List.length unkeyed_cards_1 = 2
     && runtime_texts application root = ["Alpha v2"; "Beta v1"]);
  update (wrap_scroll (probe_column [probe_text "Alpha v3"; probe_text "Beta v1"]));
  check "positional children update lensed text in place after keyed -> unkeyed transition"
    (mounted_cards () = unkeyed_cards_1
     && runtime_texts application root = ["Alpha v3"; "Beta v1"]);

  (* Update 5: regression for 0 <-> 1 keyed-children boundary with an unkeyed
     sibling search input inside a Scroll -> Column (filter returning 0 matches
     and then matching again must preserve both Scroll and Input node IDs). *)
  let filter_tree query ~on_change results =
    wrap_scroll
      (probe_column
         (Plugin_ui.Text_input
            { search = false
            ; multiline = false
            ; value = query
            ; placeholder = "Filter"
            ; on_change
            ; on_submit = None }
          :: results))
  in
  let result_row key label on_press =
    keyed_node key
      (Plugin_ui.Button
         { label
         ; on_press
         ; on_navigate = None
         ; navigation_target = false
         ; variant = Plugin_ui.Default
         ; icon = None
         ; children = [||] })
  in
  update
    (filter_tree "a" ~on_change:701
       [result_row "r1" "Apple" 711; result_row "r2" "Apricot" 712]);
  let filter_scroll_id = mounted_scroll () in
  let filter_col_id = mounted_column () in
  let filter_input_id, r1_id, r2_id =
    match mounted_cards () with
    | [inp; a; b] -> inp, a, b
    | cards -> failwith ("expected input + 2 results, got " ^ string_of_int (List.length cards))
  in
  check "filter input mounted at index 0"
    (find_kind Lui_protocol.Input filter_input_id = Some filter_input_id);
  (* Drop down to 1 keyed result *)
  update (filter_tree "ap" ~on_change:702 [result_row "r2" "Apricot" 722]);
  check "filtering from 2 to 1 keyed results preserves Scroll, Column, unkeyed input, and surviving result"
    (mounted_scroll () = filter_scroll_id
     && mounted_column () = filter_col_id
     && mounted_cards () = [filter_input_id; r2_id]
     && not (Lui_runtime.node_live application r1_id));
  (* Remove the last keyed result (1 -> 0 boundary) *)
  update (filter_tree "apz" ~on_change:703 []);
  check "removing the last keyed result preserves Scroll, Column, and unkeyed input node IDs"
    (mounted_scroll () = filter_scroll_id
     && mounted_column () = filter_col_id
     && mounted_cards () = [filter_input_id]
     && not (Lui_runtime.node_live application r2_id)
     && prop_of filter_input_id Lui_protocol.TextValue = Some (Lui_protocol.StringValue "apz"));
  dispatched := [];
  send_ev (Lui_protocol.TextChanged (filter_input_id, "ap"));
  check "unkeyed input remains interactive at zero keyed results"
    (List.rev_map fst !dispatched = [703]);
  (* Restore a keyed result (0 -> 1 boundary) *)
  update (filter_tree "ap" ~on_change:704 [result_row "r2" "Apricot" 724]);
  let restored_r2_id =
    match mounted_cards () with
    | [inp; restored] when inp = filter_input_id -> restored
    | _ -> failwith "expected preserved unkeyed input + restored keyed result"
  in
  check "restoring the first keyed result preserves Scroll, Column, and unkeyed input node IDs"
    (mounted_scroll () = filter_scroll_id
     && mounted_column () = filter_col_id
     && restored_r2_id <> r2_id
     && prop_of filter_input_id Lui_protocol.TextValue = Some (Lui_protocol.StringValue "ap"));
  dispatched := [];
  send_ev (Lui_protocol.TextChanged (filter_input_id, "a"));
  send_ev (Lui_protocol.Press (Option.get (find_kind Lui_protocol.Button restored_r2_id)));
  check "both unkeyed input and restored keyed result dispatch updated slots after 0 -> 1 transition"
    (List.rev_map fst !dispatched = [704; 724]);

  (* 4. 2D Kanban board (Row of keyed Columns of keyed cards) and Calendar Grid *)
  let board_1 =
    probe_row
      [ keyed_node "todo" (probe_column [keyed_node "c1" (probe_text "C1"); keyed_node "c2" (probe_text "C2")])
      ; keyed_node "done" (probe_column [keyed_node "c3" (probe_text "C3")]) ]
  in
  let board_2 =
    probe_row
      [ keyed_node "done" (probe_column [keyed_node "c3" (probe_text "C3 updated"); keyed_node "c2" (probe_text "C2 moved")])
      ; keyed_node "todo" (probe_column [keyed_node "c1" (probe_text "C1")]) ]
  in
  update board_1;
  let row_id = List.hd (Lui_runtime.children application root) in
  let todo_col_id, done_col_id =
    match Lui_runtime.children application row_id with
    | [t; d] -> t, d
    | _ -> failwith "expected 2 board columns"
  in
  let c1_id = List.hd (Lui_runtime.children application todo_col_id) in
  let c3_id = List.hd (Lui_runtime.children application done_col_id) in
  update board_2;
  check "reordering 2D keyed Row+Column board preserves Row, Columns, and unmoved cards"
    (List.hd (Lui_runtime.children application root) = row_id
     && Lui_runtime.children application row_id = [done_col_id; todo_col_id]
     && List.hd (Lui_runtime.children application todo_col_id) = c1_id
     && List.hd (Lui_runtime.children application done_col_id) = c3_id
     && List.mem "C3 updated" (runtime_texts application done_col_id));

  let grid_1 = probe_grid 7 [keyed_node "d1" (probe_text "Day 1"); keyed_node "d2" (probe_text "Day 2")] in
  let grid_2 = probe_grid 7 [keyed_node "d2" (probe_text "Day 2+"); keyed_node "d3" (probe_text "Day 3"); keyed_node "d1" (probe_text "Day 1")] in
  update grid_1;
  let grid_id = List.hd (Lui_runtime.children application root) in
  let d1_id, d2_id =
    match Lui_runtime.children application grid_id with
    | [a; b] -> a, b
    | _ -> failwith "expected 2 grid cells"
  in
  update grid_2;
  let grid_children_2 = Lui_runtime.children application grid_id in
  check "keyed Grid preserves Grid and surviving cell LUI node IDs across reorder and insert"
    (List.hd (Lui_runtime.children application root) = grid_id
     && List.length grid_children_2 = 3
     && List.nth grid_children_2 0 = d2_id
     && List.nth grid_children_2 2 = d1_id
     && List.mem "Day 2+" (runtime_texts application d2_id));

  (* 5. Drag_source children reconcile by source_key inside a Column *)
  let drag_card key title on_drop =
    Plugin_ui.Drag_source
      { source_key = key
      ; source_group = "cards"
      ; activation_delay_ms = 0
      ; activation_tolerance_px = 4
      ; source_child = probe_text title
      ; on_drag_start = None
      ; on_drag_over = None
      ; on_drop = Some on_drop
      ; on_drag_cancel = None }
  in
  let drag_1 = probe_column [drag_card "card-1" "One" 501; drag_card "card-2" "Two" 502] in
  let drag_2 = probe_column [drag_card "card-2" "Two!" 602; drag_card "card-1" "One!" 601] in
  update drag_1;
  let drag_col_id = List.hd (Lui_runtime.children application root) in
  let drag_1_id, drag_2_id =
    match Lui_runtime.children application drag_col_id with
    | [a; b] -> a, b
    | _ -> failwith "expected 2 drag cards"
  in
  update drag_2;
  check "Drag_source siblings reconcile by source_key and preserve mounted LUI node IDs"
    (List.hd (Lui_runtime.children application root) = drag_col_id
     && Lui_runtime.children application drag_col_id = [drag_2_id; drag_1_id]
     && runtime_texts application drag_1_id = ["One!"]
     && runtime_texts application drag_2_id = ["Two!"]);

  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value tree_state);

  (* 6. Sidebar mode with nested keyed Column preserves search field and keyed items *)
  let sb_scope = Signal.scope "keyed-sidebar-probe" in
  let sb_context = Lui_ui.context application sb_scope in
  let sb_tree items =
    wrap_scroll
      (probe_column
         [ Plugin_ui.Text_input
             { search = true; multiline = false; value = "q"; placeholder = "Search"
             ; on_change = 1; on_submit = None }
         ; probe_column items ])
  in
  let sb_1 = sb_tree [keyed_node "r1" (probe_text "R1"); keyed_node "r2" (probe_text "R2")] in
  let sb_2 = sb_tree [keyed_node "r2" (probe_text "R2"); keyed_node "r1" (probe_text "R1 updated")] in
  let sb_empty = sb_tree [] in
  let sb_restored = sb_tree [keyed_node "r2" (probe_text "R2 restored")] in
  let sb_state = Signal.state scheduler sb_1 in
  let sb_root =
    Lui_elements.mount sb_context
      (Lui_elements.box
         [ Lui_elements.keyed
             ~source:(Signal.map (fun tree -> [sidebar_fingerprint tree, tree]) (Signal.value sb_state))
             ~key:fst
             ~cmp:String.compare
             ~mount:(fun entry ->
               Lui_elements.scoped (fun ctx ->
                 let _, tree = Signal.get entry in
                 let tree_s = Logseq_el.own ctx (Signal.map snd entry) in
                 render_signaled ~sidebar:true dispatch tree_s [] tree)) ])
  in
  Signal.mount sb_scope;
  ignore (Lui_runtime.flush application);
  let sb_search_id = Option.get (find_kind Lui_protocol.SearchField sb_root) in
  let sb_scroll_id = List.hd (Lui_runtime.children application sb_root) in
  let sb_outer_col = List.hd (Lui_runtime.children application sb_scroll_id) in
  let sb_list_col = List.nth (Lui_runtime.children application sb_outer_col) 1 in
  let sb_r1_id, sb_r2_id =
    match Lui_runtime.children application sb_list_col with
    | [a; b] -> a, b
    | _ -> failwith "expected 2 sidebar keyed rows"
  in
  Signal.set sb_state sb_2;
  ignore (Lui_runtime.flush application);
  check "sidebar with nested keyed Column preserves search field and reordered keyed items"
    (find_kind Lui_protocol.SearchField sb_root = Some sb_search_id
     && List.hd (Lui_runtime.children application sb_root) = sb_scroll_id
     && Lui_runtime.children application sb_list_col = [sb_r2_id; sb_r1_id]
     && runtime_texts application sb_r1_id = ["R1 updated"]);
  Signal.set sb_state sb_empty;
  ignore (Lui_runtime.flush application);
  check "sidebar preserves scroll, search field, and list container at zero keyed results"
    (find_kind Lui_protocol.SearchField sb_root = Some sb_search_id
     && List.hd (Lui_runtime.children application sb_root) = sb_scroll_id
     && List.nth (Lui_runtime.children application sb_outer_col) 1 = sb_list_col
     && Lui_runtime.children application sb_list_col = []);
  Signal.set sb_state sb_restored;
  ignore (Lui_runtime.flush application);
  check "sidebar preserves scroll, search field, and list container when restoring keyed results"
    (find_kind Lui_protocol.SearchField sb_root = Some sb_search_id
     && List.hd (Lui_runtime.children application sb_root) = sb_scroll_id
     && List.nth (Lui_runtime.children application sb_outer_col) 1 = sb_list_col
     && runtime_texts application sb_list_col = ["R2 restored"]);
  Signal.dispose_scope sb_scope;
  Lui_runtime.drop_subtree application sb_root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value sb_state)

let canvas_paint_layer_probe application scheduler =
  let scope = Signal.scope "canvas-paint-layer-probe" in
  let context = Lui_ui.context application scope in
  let make_shapes color extra_count =
    let circles =
      Array.init 100 (fun i ->
        let f = float_of_int i in
        Plugin_ui.Shape_circle
          { cx = f *. 10.; cy = 20.; r = 5.; fill = Some color; stroke = Some "#111111"; stroke_width = 1. })
    in
    let rects =
      Array.init 50 (fun i ->
        let f = float_of_int i in
        Plugin_ui.Shape_rect
          { x = f *. 12.; y = 40.; width = 10.; height = 8.; radius = 2.; fill = Some color; stroke = None; stroke_width = 1. })
    in
    let lines =
      Array.init (50 + extra_count) (fun i ->
        let f = float_of_int i in
        Plugin_ui.Shape_line
          { x1 = 0.; y1 = 0.; x2 = f *. 5.; y2 = 60.; stroke = color; stroke_width = 1.5 })
    in
    let paths =
      Array.init 10 (fun i ->
        let f = float_of_int i in
        Plugin_ui.Shape_path
          { commands =
              [| Plugin_ui.Move_to { x = f *. 10.; y = 70. }
               ; Plugin_ui.Line_to { x = (f *. 10.) +. 8.; y = 70. }
               ; Plugin_ui.Line_to { x = (f *. 10.) +. 4.; y = 78. }
               ; Plugin_ui.Close |]
          ; fill = Some color
          ; stroke = Some "#222222"
          ; stroke_width = 1. })
    in
    Array.concat [ circles; rects; lines; paths ]
  in
  let make_tree shapes =
    match probe_canvas
      [ Plugin_ui.Canvas_layer { key = "graph-layer"; x = 4.; y = 6.; shapes }
      ; Plugin_ui.Canvas_path
          { key = "connector"
          ; x = 10.
          ; y = 20.
          ; commands = [| Plugin_ui.Move_to { x = 0.; y = 0. }; Plugin_ui.Line_to { x = 50.; y = 30. } |]
          ; stroke = "#334455"
          ; stroke_width = 2. } ]
    with
    | Plugin_ui.Canvas canvas -> Plugin_ui.Canvas { canvas with zoom_enabled = true }
    | _ -> assert false
  in
  let tree_state = Signal.state scheduler (make_tree (make_shapes "#112233" 0)) in
  let dispatch ~slot:_ ~args:_ = () in
  let root =
    Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value tree_state) [] (Signal.get (Signal.value tree_state)))
  in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  let rec collect_paint_nodes node acc =
    let acc =
      if Lui_ui.node_kind context node = Lui_protocol.Paint then node :: acc else acc
    in
    List.fold_left (fun acc child -> collect_paint_nodes child acc) acc
      (Lui_runtime.children application node)
  in
  let find_by_reload_key target_key =
    List.find_opt
      (fun node ->
        Hashtbl.find_opt application.Lui_runtime.runtime_reload_keys node = Some target_key)
      (collect_paint_nodes root [])
  in
  let prop_of node prop =
    Hashtbl.find_opt application.Lui_runtime.runtime_properties node
    |> Option.map (Lui_protocol.Property_map.find_opt prop)
    |> Option.join
  in
  let ops_of node =
    match prop_of node Lui_protocol.PaintOps with
    | Some (Lui_protocol.PaintOpsValue ops) -> ops
    | _ -> failwith "paint node missing PaintOps"
  in
  let int_prop_of node prop =
    match prop_of node prop with
    | Some (Lui_protocol.IntValue v) -> v
    | _ -> failwith "paint node missing int prop"
  in
  let paint_nodes = collect_paint_nodes root [] in
  check "batched layer plus path mounts exactly two Paint nodes" (List.length paint_nodes = 2);
  let layer_node = Option.get (find_by_reload_key "graph-layer") in
  let path_node = Option.get (find_by_reload_key "connector") in
  check "batched layer Paint node disables pointer events"
    (prop_of layer_node Lui_protocol.PointerEnabled = Some (Lui_protocol.BoolValue false));
  let initial_ops = ops_of layer_node in
  check "batched layer compiles all 210 shapes into 320 paint ops in one node"
    (List.length initial_ops = 320);
  let initial_width = int_prop_of layer_node Lui_protocol.WidthValue in
  let initial_path_width = int_prop_of path_node Lui_protocol.WidthValue in
  (* Recolor and add 10 lines: must update PaintOps in place without remounting *)
  Signal.set tree_state (make_tree (make_shapes "#ff00aa" 10));
  ignore (Lui_runtime.flush application);
  check "updating shapes preserves Paint node ID without remounting"
    (find_by_reload_key "graph-layer" = Some layer_node
     && List.length (collect_paint_nodes root []) = 2);
  let updated_ops = ops_of layer_node in
  check "updating shapes updates PaintOps count and colors in place"
    (List.length updated_ops = 330
     && (match updated_ops with
         | Lui_paint_ops.Fill_path { fill_color = "#ff00aa"; _ } :: _ -> true
         | _ -> false));
  (* Emptying and refilling shapes keeps the same Paint node mounted *)
  Signal.set tree_state (make_tree [||]);
  ignore (Lui_runtime.flush application);
  check "emptying layer shapes keeps Paint node mounted with empty ops"
    (find_by_reload_key "graph-layer" = Some layer_node && ops_of layer_node = []);
  Signal.set tree_state (make_tree (make_shapes "#00aa88" 0));
  ignore (Lui_runtime.flush application);
  check "restoring layer shapes preserves Paint node ID"
    (find_by_reload_key "graph-layer" = Some layer_node && List.length (ops_of layer_node) = 320);
  (* Zooming updates PaintOps and dimensions in place for both Canvas_layer and Canvas_path *)
  let wheel_key =
    match
      List.filter_map
        (fun attr ->
          if String.starts_with ~prefix:"data-plugin-canvas-wheel\x1f" attr then
            Some (String.sub attr 25 (String.length attr - 25))
          else None)
        (runtime_keys application root)
    with
    | [ key ] -> key
    | _ -> failwith "paint layer probe: canvas wheel key missing"
  in
  check "zoom wheel dispatches to paint-layer canvas"
    (Plugin_surface_view.dispatch_wheel wheel_key ~x:100. ~y:50. ~delta_x:0. ~delta_y:2.
       ~ctrl:false ~shift:false ~alt:false ~meta:false);
  ignore (Lui_runtime.flush application);
  check "zooming preserves both Canvas_layer and Canvas_path Paint node IDs"
    (find_by_reload_key "graph-layer" = Some layer_node
     && find_by_reload_key "connector" = Some path_node);
  check "zooming updates Paint node dimensions in place"
    (int_prop_of layer_node Lui_protocol.WidthValue > initial_width
     && int_prop_of path_node Lui_protocol.WidthValue > initial_path_width);
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value tree_state);
  (* Static one-shot renderer also compiles Canvas_layer to one Paint node *)
  let static_scope = Signal.scope "canvas-paint-layer-static-probe" in
  let static_ctx = Lui_ui.context application static_scope in
  let static_tree =
    probe_canvas [ Plugin_ui.Canvas_layer { key = "static-layer"; x = 0.; y = 0.; shapes = make_shapes "#445566" 0 } ]
  in
  let static_root = Lui_elements.mount static_ctx (Plugin_surface_view.render dispatch static_tree) in
  Signal.mount static_scope;
  ignore (Lui_runtime.flush application);
  let static_paints =
    let rec walk node acc =
      let acc = if Lui_ui.node_kind static_ctx node = Lui_protocol.Paint then node :: acc else acc in
      List.fold_left (fun acc child -> walk child acc) acc (Lui_runtime.children application node)
    in
    walk static_root []
  in
  check "static renderer mounts Canvas_layer as one Paint node with 320 ops"
    (match static_paints with
     | [ paint_node ] ->
         prop_of paint_node Lui_protocol.PointerEnabled = Some (Lui_protocol.BoolValue false)
         && List.length (ops_of paint_node) = 320
     | _ -> false);
  Signal.dispose_scope static_scope;
  Lui_runtime.drop_subtree application static_root;
  ignore (Lui_runtime.flush application)

let write_all fd text =
  let payload = Bytes.of_string text in
  let rec loop offset =
    if offset < Bytes.length payload then
      loop (offset + Unix.write fd payload offset (Bytes.length payload - offset))
  in
  loop 0

let progressive_stream_probe () =
  if not (Plugin_stream_transport.available ()) then
    print_endline "progressive stream transport unavailable; probe skipped"
  else begin
    let listener = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
    Unix.setsockopt listener Unix.SO_REUSEADDR true;
    Unix.bind listener (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
    Unix.listen listener 1;
    let port =
      match Unix.getsockname listener with
      | Unix.ADDR_INET (_, port) -> port
      | _ -> assert false
    in
    let lock = Mutex.create () in
    let changed = Condition.create () in
    let events = ref [] in
    let first_chunk_seen = ref false in
    let second_write_after_first_chunk = ref false in
    let server_error = ref None in
    let record _plugin payload =
      Mutex.lock lock;
      events := payload :: !events;
      (match payload with
       | Json.Object fields ->
           if Json.get "type" payload = Some (Json.String "chunk") then begin
             ignore fields;
             first_chunk_seen := true;
             Condition.broadcast changed
           end
       | _ -> ());
      Mutex.unlock lock
    in
    let server = Thread.create (fun () ->
      try
        let client, _ = Unix.accept listener in
        let buffer = Bytes.create 4096 in
        let request = Buffer.create 256 in
        let rec read_headers () =
          if not (String.length (Buffer.contents request) >= 4
                  && String.sub (Buffer.contents request) (String.length (Buffer.contents request) - 4) 4 = "\r\n\r\n")
          then begin
            let count = Unix.read client buffer 0 (Bytes.length buffer) in
            if count = 0 then failwith "client closed before request headers";
            Buffer.add_substring request (Bytes.unsafe_to_string buffer) 0 count;
            read_headers ()
          end
        in
        read_headers ();
        write_all client
          ("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nX-Policy: "
           ^ String.make 3000 'a'
           ^ "\r\nConnection: close\r\n\r\n");
        write_all client "alpha";
        Mutex.lock lock;
        while not !first_chunk_seen do Condition.wait changed lock done;
        Mutex.unlock lock;
        second_write_after_first_chunk := true;
        write_all client "beta";
        Unix.close client
      with error ->
        server_error := Some (Printexc.to_string error)) () in
    let previous_emit = !Plugin_network.emit_event in
    Plugin_network.emit_event := record;
    let plugin = success (plugin_id "network-probe") in
    let request =
      { network_url = "http://127.0.0.1:" ^ string_of_int port ^ "/stream"
      ; network_method = "GET"
      ; network_headers = []
      ; network_body = None
      ; network_host = "127.0.0.1"
      }
    in
    let stream_id, start = success (task (Plugin_network.fetch_stream plugin ~allow_private:true request)) in
    ignore stream_id;
    start ();
    let done_seen () =
      Mutex.lock lock;
      let seen =
        List.exists
          (function
            | Json.Object _ as payload -> Json.get "type" payload = Some (Json.String "done")
            | _ -> false)
          !events
      in
      Mutex.unlock lock;
      seen
    in
    spin done_seen;
    Thread.join server;
    Unix.close listener;
    Plugin_network.emit_event := previous_emit;
    (match !server_error with
     | None -> ()
     | Some error -> failwith ("stream server: " ^ error));
    Mutex.lock lock;
    let ordered = List.rev !events in
    Mutex.unlock lock;
    let types =
      List.filter_map
        (function
          | Json.Object _ as payload -> (
              match Json.get "type" payload with
              | Some (Json.String kind) -> Some kind
              | _ -> None)
          | _ -> None)
        ordered
    in
    let chunks =
      List.filter_map
        (function
          | Json.Object _ as payload -> (
              match Json.get "chunk" payload with
              | Some (Json.String chunk) -> Some chunk
              | _ -> None)
          | _ -> None)
        ordered
    in
    check "progressive stream wrote second part only after first chunk event"
      !second_write_after_first_chunk;
    check "progressive stream event order"
      (match types with
       | "response" :: rest ->
           let chunk_count = List.length (List.filter (( = ) "chunk") rest) in
           chunk_count >= 2 && List.exists (( = ) "done") rest
       | _ -> false);
    check "progressive stream preserves chunk order" (String.concat "" chunks = "alphabeta");
    let response_headers =
      List.find_map
        (function
          | Json.Object _ as payload ->
              if Json.get "type" payload = Some (Json.String "response") then Json.get "headers" payload
              else None
          | _ -> None)
        ordered
    in
    check "oversized response headers are omitted without failing the stream"
      (match response_headers with
       | Some headers ->
           Json.get "content-type" headers = Some (Json.String "text/plain")
           && Json.get "x-policy" headers = None
       | None -> false)
  end

let check_column_layout tree =
  let module C = Lui.Custom_layout in
  let token = match tree with
    | Plugin_ui.Column { layout = Some token; _ } -> token
    | _ -> failwith "missing authorized column layout" in
  let clock = ref 0. in
  let tick = ref 0. in
  let budget = Plugin_layout.create ~now:(fun () -> clock := !clock +. !tick; !clock) in
  let algorithm = Plugin_layout.algorithm budget token in
  let place width =
    C.plan ~width ~children:[|C.Constrained; C.Constrained|]
      ~natural_width:(fun _ -> failwith "constrained layout queried intrinsic width")
      ~height_at:(fun i ~width:_ -> if i = 0 then 37. else 42.) algorithm in
  let plan width = Plugin_layout.begin_frame budget; place width in
  let wide = Result.get_ok (plan 400.) in
  check "column callback allocates equal tracks" (wide.height = 42.
    && wide.frames.(0).width = 200. && wide.frames.(1).x = 200.);
  let narrow = Result.get_ok (plan 240.) in
  check "column callback receives measured heights" (narrow.height = 79.
    && narrow.frames.(1).x = 0. && narrow.frames.(1).y = 37.);
  tick := 0.006;
  check "two callbacks share a frame budget" (Result.is_error (plan 400.));
  tick := 0.;
  check "new frame renews the budget" (Result.is_ok (plan 400.));
  tick := 0.003;
  let invalidations = ref 0 in
  let frame () =
    Plugin_layout.begin_frame ~invalidate:(fun () -> incr invalidations) budget;
    List.map (fun width -> Result.is_ok (place width)) [420.; 440.; 460.] in
  check "first pair spends this frame" (frame () = [true; false; false]);
  check "second pair gets the next frame" (frame () = [true; true; false]);
  check "last pair recovers without changing width"
    (frame () = [true; true; true] && !invalidations = 2);
  tick := 0.;
  Plugin_layout.begin_frame ~invalidate:(fun () -> incr invalidations) budget;
  check "completed layouts need no retry" (!invalidations = 2);
  fun () -> check "unload retires column callbacks" (Result.is_error (plan 420.))

let runner_shutdown_probe () =
  let id = success (plugin_id "runner-shutdown-probe") in
  let source = {|export async function run(host) {
    await host.useSettingsSchema([{key:"order",type:"string"}]);
    let order = [];
    await host.subscribeEvent("theme", async (current, event) => {
      if (event.mode === "hold") {
        for (let i = 0; i < 100; i++) await Promise.resolve();
      }
      order.push(event.mode);
      await current.updateSetting("order", order.join(","));
      return [];
    });
    return [];
  }|} in
  let runner = success (task (Plugin_runner.start_commands ~renderers:[] ~id
    ~grants:[Editor_command] ~source)) in
  let services, reads, writes = Plugin_read_services.capture_editor ~id in
  let fire value consumed =
    Plugin_runner.fire_event ~consumed ~writes runner Event_theme_changed
      ~args:(Json.Object ["mode", Json.String value]) services reads in
  let order () =
    List.find_map
      (fun (entry, value) ->
        if settings_key entry = "order" then Some value else None)
      (Plugin_runner.settings_snapshot runner) in
  let normal_ack = ref 0 in
  let send value = fire value (fun () -> incr normal_ack) in
  send "hold";
  check "shutdown probe blocks its first invocation" (Plugin_runner.invoking runner);
  List.iter send ["one"; "two"; "three"];
  spin (fun () -> !normal_ack = 4);
  check "queued discrete callbacks keep FIFO order"
    (order () = Some (Json.String "hold,one,two,three"));
  let acks = Array.make 5 0 in
  Array.iteri (fun index mode -> fire mode (fun () -> acks.(index) <- acks.(index) + 1))
    [|"hold"; "four"; "five"; "six"; "seven"|];
  check "shutdown probe is busy before close" (Plugin_runner.invoking runner);
  Plugin_runner.discard runner;
  spin (fun () -> Array.for_all ((<) 0) acks);
  Host.drain ();
  check "close settles each invocation once" (Array.for_all ((=) 1) acks)

let runner_start_cancellation_probe () =
  let id = success (plugin_id "runner-start-cancel-probe") in
  let source = {|export async function run(host) { return []; }|} in
  let starting = Plugin_runner.start_commands ~renderers:[] ~id ~grants:[Editor_command] ~source in
  Ui_task.cancel starting;
  Host.drain ();
  let registered = ref false in
  Plugin_runner.iter_instances (fun live _ ->
    if live = "runner-start-cancel-probe" then registered := true);
  check "cancelling activation forgets its own runner instance" (not !registered)

let container_events_probe application scheduler =
  let scope = Signal.scope "container-events-probe" in
  let context = Lui_ui.context application scope in
  let mk_col ?layout ?cursor ?hover_background ~on_press ~on_context_menu children =
    Plugin_ui.Column
      { layout; gap = 4; padding = 0; padding_horizontal = None; padding_vertical = None
      ; main = None; cross = None; background = None; border_color = None; border_width = 0
      ; corner_radius = 0; shadow = false; width = None; min_width = None; max_width = None; height = None
      ; min_height = None; max_height = None; width_viewport = None; height_viewport = None
      ; grow = None; shrink = None; flex_basis = None
      ; hover_background; hover_border_color = None; hover_opacity = None
      ; pressed_background = None; pressed_opacity = None; cursor
      ; on_press; on_context_menu; children }
  in
  let mk_row ~on_press ~on_context_menu children =
    Plugin_ui.Row
      { gap = 4; padding = 0; padding_horizontal = None; padding_vertical = None
      ; main = None; cross = None; background = None; border_color = None; border_width = 0
      ; corner_radius = 0; shadow = false; width = None; min_width = None; max_width = None; height = None
      ; min_height = None; max_height = None; width_viewport = None; height_viewport = None
      ; grow = None; shrink = None; flex_basis = None; flex_wrap = false
      ; hover_background = None; hover_border_color = None; hover_opacity = None
      ; pressed_background = None; pressed_opacity = None; cursor = None
      ; on_press; on_context_menu; children }
  in
  let tree1 =
    mk_col ~layout:"pair" ~on_press:(Some 10) ~on_context_menu:(Some 11)
      [| mk_row ~on_press:None ~on_context_menu:(Some 12) [| probe_text "row" |] |]
  in
  let tree2 =
    mk_col ~layout:"pair" ~cursor:`text ~hover_background:"accent" ~on_press:(Some 20) ~on_context_menu:(Some 21)
      [| mk_row ~on_press:None ~on_context_menu:(Some 22) [| probe_text "row" |] |]
  in
  let tree3 =
    mk_col ~on_press:None ~on_context_menu:(Some 21)
      [| mk_row ~on_press:(Some 23) ~on_context_menu:None [| probe_text "row" |] |]
  in
  check "swapping container callback slots preserves fingerprint"
    (Plugin_surface_view.fingerprint_string tree1 = Plugin_surface_view.fingerprint_string tree2);
  check "toggling container handler presence changes fingerprint"
    (Plugin_surface_view.fingerprint_string tree2 <> Plugin_surface_view.fingerprint_string tree3);
  let state = Signal.state scheduler tree1 in
  let events = ref [] in
  let dispatch ~slot ~args = events := (slot, args) :: !events in
  let root =
    Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value state) [] tree1)
  in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  let props_of node = Hashtbl.find application.Lui_runtime.runtime_properties node in
  let data_attrs_of node =
    match Lui_protocol.Property_map.find_opt Lui_protocol.DataAttrs (props_of node) with
    | Some (Lui_protocol.StringValue raw) -> Lui_protocol.data_attrs_decode raw
    | _ -> []
  in
  let row_node = List.hd (Lui_runtime.children application root) in
  check "pressable column sets PressEnabled, ContextMenuEnabled, pointer cursor, and preserves layout + data-pressable attrs"
    (Lui_protocol.Property_map.find_opt Lui_protocol.PressEnabled (props_of root) = Some (Lui_protocol.BoolValue true)
     && Lui_protocol.Property_map.find_opt Lui_protocol.ContextMenuEnabled (props_of root) = Some (Lui_protocol.BoolValue true)
     && Lui_protocol.Property_map.find_opt Lui_protocol.Cursor (props_of root) = Some (Lui_protocol.StringValue "pointer")
     && List.assoc_opt "data-pressable" (data_attrs_of root) = Some ""
     && List.assoc_opt "data-plugin-layout" (data_attrs_of root) = Some "pair");
  check "context-menu-only row sets ContextMenuEnabled without pointer cursor or data-pressable"
    (Lui_protocol.Property_map.find_opt Lui_protocol.ContextMenuEnabled (props_of row_node) = Some (Lui_protocol.BoolValue true)
     && Lui_protocol.Property_map.find_opt Lui_protocol.PressEnabled (props_of row_node) = None
     && Lui_protocol.Property_map.find_opt Lui_protocol.Cursor (props_of row_node) = None
     && List.assoc_opt "data-pressable" (data_attrs_of row_node) = None);
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press root));
  ignore (Lui_runtime.dispatch application
    (Lui_protocol.ContextMenuPress
       (row_node, { Lui_protocol.x = 123.; y = 456.; modifiers = 1 lor 2 lor 4 lor 16; button = 2; target_class = "" })));
  ignore (Lui_runtime.flush application);
  (match List.rev !events with
   | [ (10, Json.Null)
     ; (12, Json.Object
         [ "x", Json.Number 123.; "y", Json.Number 456.; "button", Json.Number 2.
         ; "ctrl", Json.Bool true; "shift", Json.Bool true; "meta", Json.Bool true; "alt", Json.Bool true ]) ] -> ()
   | _ -> failwith "container events probe: unexpected initial event payload");
  (* Slot swap without remount: lazy slot_at must dispatch new slots 20 and 22 *)
  events := [];
  Signal.set state tree2;
  ignore (Lui_runtime.flush application);
  check "pressable container honors an explicit cursor and semantic hover updates"
    (Lui_protocol.Property_map.find_opt Lui_protocol.Cursor (props_of root) = Some (Lui_protocol.StringValue "text")
     && Lui_protocol.Property_map.find_opt Lui_protocol.HoverBackground (props_of root)
        = Some (Lui_protocol.StringValue (Option.get (Ui_theme.semantic_color_var "accent"))));
  check "slot swap keeps container child mounted" (List.hd (Lui_runtime.children application root) = row_node);
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press root));
  ignore (Lui_runtime.dispatch application
    (Lui_protocol.ContextMenuPress
       (row_node, { Lui_protocol.x = 10.; y = 20.; modifiers = 0; button = 2; target_class = "" })));
  ignore (Lui_runtime.flush application);
  (match List.rev !events with
   | [ (20, Json.Null)
     ; (22, Json.Object
         [ "x", Json.Number 10.; "y", Json.Number 20.; "button", Json.Number 2.
         ; "ctrl", Json.Bool false; "shift", Json.Bool false; "meta", Json.Bool false; "alt", Json.Bool false ]) ] -> ()
   | _ -> failwith "container events probe: lazy slot resolution failed");
  (* Static renderer parity (inline macro path): data-pressable excludes inner
     text clicks from block click-to-edit while preserving data-plugin-layout *)
  events := [];
  let static_root =
    Lui_elements.mount context (!Plugin_renderer_hooks.render_tree_hook dispatch tree1)
  in
  let static_row_press =
    Lui_elements.mount context (!Plugin_renderer_hooks.render_tree_hook dispatch tree3)
  in
  let static_plain =
    Lui_elements.mount context
      (!Plugin_renderer_hooks.render_tree_hook dispatch
         (mk_col ~on_press:None ~on_context_menu:None [| probe_text "plain" |]))
  in
  ignore (Lui_runtime.flush application);
  let static_row = List.hd (Lui_runtime.children application static_root) in
  let static_col_text = List.hd (Lui_runtime.children application static_row) in
  let static_pressable_row = List.hd (Lui_runtime.children application static_row_press) in
  let static_row_text = List.hd (Lui_runtime.children application static_pressable_row) in
  let static_plain_text = List.hd (Lui_runtime.children application static_plain) in
  check "static pressable column preserves layout attr and marks data-pressable"
    (List.assoc_opt "data-pressable" (data_attrs_of static_root) = Some ""
     && List.assoc_opt "data-plugin-layout" (data_attrs_of static_root) = Some "pair");
  check "static pressable row marks data-pressable while non-pressable column does not"
    (List.assoc_opt "data-pressable" (data_attrs_of static_pressable_row) = Some ""
     && List.assoc_opt "data-pressable" (data_attrs_of static_row_press) = None
     && List.assoc_opt "data-pressable" (data_attrs_of static_plain) = None);
  let snapshot_of node =
    let shallow id =
      let tag =
        match Hashtbl.find_opt application.Lui_runtime.mounted_nodes id with
        | Some kind -> Lui_wire_schema.node_kind_name kind
        | None -> "div"
      in
      let attrs =
        Js.Json.JObject
          (List.map (fun (k, v) -> (k, Js.Json.JString v)) (data_attrs_of id))
      in
      Js.Json.JObject
        [ "tag", Js.Json.JString tag
        ; "class", Js.Json.JString ""
        ; "id", Js.Json.JString ""
        ; "node-id", Js.Json.JNumber (float_of_int id)
        ; "attrs", attrs ]
    in
    let rec ancestors id =
      match Hashtbl.find_opt application.Lui_runtime.runtime_parents id with
      | Some parent -> shallow parent :: ancestors parent
      | None -> []
    in
    match shallow node with
    | Js.Json.JObject kvs ->
        Js.Json.JObject (("ancestors", Js.Json.JArray (Array.of_list (ancestors node))) :: kvs)
    | other -> other
  in
  check "clicking text inside pressable inline macro column matches block_edit_exclusions"
    (Dom_ext.closest (snapshot_of static_col_text) Editor_selectors.block_edit_exclusions <> None);
  check "clicking text inside pressable inline macro row matches block_edit_exclusions"
    (Dom_ext.closest (snapshot_of static_row_text) Editor_selectors.block_edit_exclusions <> None);
  check "clicking text inside non-pressable inline macro column still enters block editing"
    (Dom_ext.closest (snapshot_of static_plain_text) Editor_selectors.block_edit_exclusions = None);
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press static_root));
  ignore (Lui_runtime.dispatch application
    (Lui_protocol.ContextMenuPress
       (static_row, { Lui_protocol.x = 5.; y = 6.; modifiers = 16; button = 2; target_class = "" })));
  ignore (Lui_runtime.flush application);
  (match List.rev !events with
   | [ (10, Json.Null)
     ; (12, Json.Object
         [ "x", Json.Number 5.; "y", Json.Number 6.; "button", Json.Number 2.
         ; "ctrl", Json.Bool false; "shift", Json.Bool false; "meta", Json.Bool false; "alt", Json.Bool true ]) ] -> ()
   | _ -> failwith "container events probe: static render dispatch failed");
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  Lui_runtime.drop_subtree application static_root;
  Lui_runtime.drop_subtree application static_row_press;
  Lui_runtime.drop_subtree application static_plain;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value state)


let date_picker_probe application scheduler =
  let find_by_a11y_id root target =
    let rec walk node =
      let matched =
        match Hashtbl.find_opt application.Lui_runtime.runtime_properties node with
        | Some properties ->
            Lui_protocol.Property_map.find_opt Lui_protocol.AccessibilityIdentifier properties
            = Some (Lui_protocol.StringValue target)
        | None -> false
      in
      if matched then Some node
      else List.find_map walk (Lui_runtime.children application node)
    in
    walk root
  in
  let text_prop node =
    match Hashtbl.find_opt application.Lui_runtime.runtime_properties node with
    | Some properties -> (
        match Lui_protocol.Property_map.find_opt Lui_protocol.TextValue properties with
        | Some (Lui_protocol.StringValue value) -> Some value
        | _ -> None)
    | None -> None
  in
  let data_attrs_prop node =
    match Hashtbl.find_opt application.Lui_runtime.runtime_properties node with
    | Some properties -> (
        match Lui_protocol.Property_map.find_opt Lui_protocol.DataAttrs properties with
        | Some (Lui_protocol.StringValue value) -> Some value
        | _ -> None)
    | None -> None
  in
  let enabled_prop node =
    match Hashtbl.find_opt application.Lui_runtime.runtime_properties node with
    | Some properties -> (
        match Lui_protocol.Property_map.find_opt Lui_protocol.Enabled properties with
        | Some (Lui_protocol.BoolValue value) -> value
        | _ -> true)
    | None -> true
  in
  let submit_text root target value =
    let field =
      match find_by_a11y_id root target with
      | Some id -> id
      | None -> failwith ("missing " ^ target)
    in
    ignore (Lui_runtime.dispatch application (Lui_protocol.TextChanged (field, value)));
    ignore (Lui_runtime.flush application);
    ignore (Lui_runtime.dispatch application (Lui_protocol.Submit field));
    ignore (Lui_runtime.flush application)
  in
  let make_picker ?value ?(include_time = false) ?on_clear on_pick =
    Plugin_ui.Date_picker { value; include_time; on_pick; on_clear }
  in
  let fp_date = Plugin_surface_view.fingerprint_string (make_picker ~value:"2026-04-15" 1) in
  let fp_date_other_value = Plugin_surface_view.fingerprint_string (make_picker ~value:"2026-06-10" 99) in
  let fp_date_clear = Plugin_surface_view.fingerprint_string (make_picker ~value:"2026-04-15" ~on_clear:2 1) in
  let fp_datetime = Plugin_surface_view.fingerprint_string (make_picker ~value:"2026-04-15T09:30" ~include_time:true 1) in
  check "date-picker fingerprint is stable across value and callback slot updates"
    (fp_date = fp_date_other_value);
  check "date-picker fingerprint distinguishes onClear presence"
    (fp_date <> fp_date_clear);
  check "date-picker fingerprint distinguishes includeTime"
    (fp_date <> fp_datetime);
  (* 1. Date-only calendar: mount, pick, echo reconciliation, live slot swap, clear, programmatic update *)
  let scope = Signal.scope "date-picker-probe" in
  let context = Lui_ui.context application scope in
  let initial = make_picker ~value:"2026-04-15" ~on_clear:20 10 in
  let state = Signal.state scheduler initial in
  let events = ref [] in
  let dispatch ~slot ~args = events := (slot, args) :: !events in
  let root =
    Lui_elements.mount context
      (Plugin_surface_view.render_signaled dispatch (Signal.value state) [] initial)
  in
  Signal.mount scope;
  ignore (Lui_runtime.flush application);
  let check_inline_focus () =
    let previous = Option.get (find_by_a11y_id root "calendar-prev") in
    let props = Hashtbl.find application.Lui_runtime.runtime_properties previous in
    check "inline date picker does not request focus on mount"
      (Lui_protocol.Property_map.find_opt Lui_protocol.Autofocus props
       <> Some (Lui_protocol.BoolValue true))
  in
  check_inline_focus ();
  let calendar_before = find_by_a11y_id root "date-time-picker" in
  check "date-picker mounts native calendar widget" (Option.is_some calendar_before);
  check "date-picker date-only omits time input"
    (Option.is_none (find_by_a11y_id root "calendar-time-input"));
  check "date-picker mounts clear button when onClear is set"
    (Option.is_some (find_by_a11y_id root "calendar-clear"));
  let day20 =
    match find_by_a11y_id root "calendar-day-2026-04-20" with
    | Some id -> id
    | None -> failwith "missing calendar-day-2026-04-20"
  in
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press day20));
  ignore (Lui_runtime.flush application);
  let expected_date_payload =
    Json.Object
      [ "date", Json.String "2026-04-20"
      ; "year", Json.Number 2026.
      ; "month", Json.Number 4.
      ; "day", Json.Number 20.
      ; "dayInt", Json.Number 20260420. ]
  in
  check "date-picker onPick dispatches canonical ISO, numeric fields, and dayInt"
    (!events = [ 10, expected_date_payload ]);
  (* Echoing the picked value back must not remount the calendar *)
  Signal.set state (make_picker ~value:"2026-04-20" ~on_clear:21 11);
  ignore (Lui_runtime.flush application);
  check "date-picker echo keeps mounted calendar instance intact"
    (find_by_a11y_id root "date-time-picker" = calendar_before);
  (* Swapped callback slots are resolved lazily via slot_at *)
  let day21 =
    match find_by_a11y_id root "calendar-day-2026-04-21" with
    | Some id -> id
    | None -> failwith "missing calendar-day-2026-04-21"
  in
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press day21));
  ignore (Lui_runtime.flush application);
  check "date-picker onPick dispatches to latest swapped slot"
    (match !events with
     | (11, Json.Object fields) :: _ ->
         List.assoc_opt "date" fields = Some (Json.String "2026-04-21")
         && List.assoc_opt "dayInt" fields = Some (Json.Number 20260421.)
     | _ -> false);
  let clear_btn =
    match find_by_a11y_id root "calendar-clear" with
    | Some id -> id
    | None -> failwith "missing calendar-clear"
  in
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press clear_btn));
  ignore (Lui_runtime.flush application);
  check "date-picker onClear dispatches Json.Null to latest swapped slot"
    (match !events with (21, Json.Null) :: _ -> true | _ -> false);
  (* Authoritative value jump remounts to the target month *)
  Signal.set state (make_picker ~value:"2026-06-10" ~on_clear:21 11);
  ignore (Lui_runtime.flush application);
  check "date-picker authoritative value change updates displayed month"
    (Option.is_some (find_by_a11y_id root "calendar-day-2026-06-10"));
  check_inline_focus ();
  Signal.dispose_scope scope;
  Lui_runtime.drop_subtree application root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value state);
  (* 2. Datetime calendar without onClear: mounts time input, omits clear, emits hour/minute *)
  let dt_scope = Signal.scope "date-picker-datetime-probe" in
  let dt_context = Lui_ui.context application dt_scope in
  let dt_initial = make_picker ~value:"2026-04-15T09:30" ~include_time:true 30 in
  let dt_state = Signal.state scheduler dt_initial in
  let dt_events = ref [] in
  let dt_dispatch ~slot ~args = dt_events := (slot, args) :: !dt_events in
  let dt_root =
    Lui_elements.mount dt_context
      (Plugin_surface_view.render_signaled dt_dispatch (Signal.value dt_state) [] dt_initial)
  in
  Signal.mount dt_scope;
  ignore (Lui_runtime.flush application);
  check "date-picker includeTime mounts time input"
    (Option.is_some (find_by_a11y_id dt_root "calendar-time-input"));
  check "date-picker omits clear button when onClear is absent"
    (Option.is_none (find_by_a11y_id dt_root "calendar-clear"));
  let dt_day22 =
    match find_by_a11y_id dt_root "calendar-day-2026-04-22" with
    | Some id -> id
    | None -> failwith "missing datetime calendar-day-2026-04-22"
  in
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press dt_day22));
  ignore (Lui_runtime.flush application);
  let expected_dt_payload =
    Json.Object
      [ "date", Json.String "2026-04-22T09:30"
      ; "year", Json.Number 2026.
      ; "month", Json.Number 4.
      ; "day", Json.Number 22.
      ; "dayInt", Json.Number 20260422.
      ; "hour", Json.Number 9.
      ; "minute", Json.Number 30. ]
  in
  check "date-picker includeTime onPick dispatches ISO datetime with hour and minute"
    (!dt_events = [ 30, expected_dt_payload ]);
  (* Finding #1: typed date-only submission preserves the chosen time; explicit date-time sets it *)
  submit_text dt_root "calendar-date-input" "2026-04-23";
  check "date-picker typed bare ISO date preserves existing non-midnight time"
    (match !dt_events with
     | (30, Json.Object fields) :: _ ->
         List.assoc_opt "date" fields = Some (Json.String "2026-04-23T09:30")
         && List.assoc_opt "hour" fields = Some (Json.Number 9.)
         && List.assoc_opt "minute" fields = Some (Json.Number 30.)
     | _ -> false);
  check "date-picker typed bare ISO date keeps time input value intact"
    (Option.bind (find_by_a11y_id dt_root "calendar-time-input") text_prop = Some "09:30");
  submit_text dt_root "calendar-date-input" "2026-04-24T16:40";
  check "date-picker typed explicit ISO datetime updates both date and time"
    (match !dt_events with
     | (30, Json.Object fields) :: _ ->
         List.assoc_opt "date" fields = Some (Json.String "2026-04-24T16:40")
         && List.assoc_opt "hour" fields = Some (Json.Number 16.)
         && List.assoc_opt "minute" fields = Some (Json.Number 40.)
     | _ -> false);
  check "date-picker typed explicit ISO datetime updates time input value"
    (Option.bind (find_by_a11y_id dt_root "calendar-time-input") text_prop = Some "16:40");
  submit_text dt_root "calendar-date-input" "2026-04-25";
  check "date-picker subsequent typed bare ISO date retains updated time"
    (match !dt_events with
     | (30, Json.Object fields) :: _ ->
         List.assoc_opt "date" fields = Some (Json.String "2026-04-25T16:40")
         && List.assoc_opt "hour" fields = Some (Json.Number 16.)
         && List.assoc_opt "minute" fields = Some (Json.Number 40.)
     | _ -> false);
  Signal.dispose_scope dt_scope;
  Lui_runtime.drop_subtree application dt_root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value dt_state);
  (* 3. Finding #2: Clear resets local selection and duplicate-pick state without tree updates *)
  let clear_scope = Signal.scope "date-picker-clear-reselect-probe" in
  let clear_context = Lui_ui.context application clear_scope in
  let clear_initial = make_picker ~on_clear:51 50 in
  let clear_state = Signal.state scheduler clear_initial in
  let clear_events = ref [] in
  let clear_root =
    Lui_elements.mount clear_context
      (Plugin_surface_view.render_signaled
         (fun ~slot ~args -> clear_events := (slot, args) :: !clear_events)
         (Signal.value clear_state) [] clear_initial)
  in
  Signal.mount clear_scope;
  ignore (Lui_runtime.flush application);
  let today = Dates.fields (Dates.date_now ()) in
  let today_id = Printf.sprintf "calendar-day-%04d-%02d-%02d" today.year today.month today.day in
  let today_iso = Printf.sprintf "%04d-%02d-%02d" today.year today.month today.day in
  let today_btn () =
    match find_by_a11y_id clear_root today_id with
    | Some id -> id
    | None -> failwith ("missing " ^ today_id)
  in
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press (today_btn ())));
  ignore (Lui_runtime.flush application);
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press (today_btn ())));
  ignore (Lui_runtime.flush application);
  check "date-picker deduplicates consecutive identical picks before clear"
    (List.length !clear_events = 1);
  let clear_btn2 =
    match find_by_a11y_id clear_root "calendar-clear" with
    | Some id -> id
    | None -> failwith "missing clear_root calendar-clear"
  in
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press clear_btn2));
  ignore (Lui_runtime.flush application);
  check "date-picker clear removes focused selection attribute"
    (match data_attrs_prop (today_btn ()) with
     | Some attrs -> not (List.mem_assoc "data-focused" (Lui_protocol.data_attrs_decode attrs))
     | None -> true);
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press (today_btn ())));
  ignore (Lui_runtime.flush application);
  check "date-picker clear re-enables picking the same date without a tree update (signaled)"
    (match !clear_events with
     | [ (50, Json.Object second); (51, Json.Null); (50, Json.Object first) ] ->
         List.assoc_opt "date" first = Some (Json.String today_iso)
         && List.assoc_opt "date" second = Some (Json.String today_iso)
     | _ -> false);
  Signal.dispose_scope clear_scope;
  Lui_runtime.drop_subtree application clear_root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value clear_state);
  (* 4. Static render path via Plugin_renderer_hooks.render_tree_hook (including pick -> clear -> same-day pick) *)
  let static_scope = Signal.scope "date-picker-static-probe" in
  let static_context = Lui_ui.context application static_scope in
  let static_events = ref [] in
  let static_root =
    Lui_elements.mount static_context
      (!Plugin_renderer_hooks.render_tree_hook
         (fun ~slot ~args -> static_events := (slot, args) :: !static_events)
         (make_picker ~value:"2026-04-15" ~on_clear:41 40))
  in
  Signal.mount static_scope;
  ignore (Lui_runtime.flush application);
  let static_day () =
    match find_by_a11y_id static_root "calendar-day-2026-04-18" with
    | Some id -> id
    | None -> failwith "missing static calendar-day-2026-04-18"
  in
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press (static_day ())));
  ignore (Lui_runtime.flush application);
  let static_clear =
    match find_by_a11y_id static_root "calendar-clear" with
    | Some id -> id
    | None -> failwith "missing static calendar-clear"
  in
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press static_clear));
  ignore (Lui_runtime.flush application);
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press (static_day ())));
  ignore (Lui_runtime.flush application);
  check "date-picker static render dispatches pick, clear, and same-day pick again"
    (match !static_events with
     | [ (40, Json.Object second); (41, Json.Null); (40, Json.Object first) ] ->
         List.assoc_opt "date" first = Some (Json.String "2026-04-18")
         && List.assoc_opt "dayInt" first = Some (Json.Number 20260418.)
         && List.assoc_opt "date" second = Some (Json.String "2026-04-18")
     | _ -> false);
  Signal.dispose_scope static_scope;
  Lui_runtime.drop_subtree application static_root;
  ignore (Lui_runtime.flush application);
  (* 5. Finding #3: Spring-forward DST gap times retain wall-clock fields *)
  let previous_tz = Sys.getenv_opt "TZ" in
  Fun.protect
    ~finally:(fun () ->
      match previous_tz with
      | Some tz -> Unix.putenv "TZ" tz
      | None -> Unix.putenv "TZ" "UTC")
    (fun () ->
      Unix.putenv "TZ" "America/New_York";
      let normalized =
        Dates.fields (Dates.make ~year:2027 ~month:3 ~day:14 ~hours:2 ~minutes:30 ())
      in
      check "America/New_York 2027-03-14T02:30 exercises a real spring-forward DST gap"
        (normalized.hours = 3 && normalized.minutes = 30);
      let dst_scope = Signal.scope "date-picker-dst-probe" in
      let dst_context = Lui_ui.context application dst_scope in
      let dst_initial = make_picker ~value:"2027-03-14T02:30" ~include_time:true 60 in
      let dst_state = Signal.state scheduler dst_initial in
      let dst_events = ref [] in
      let dst_root =
        Lui_elements.mount dst_context
          (Plugin_surface_view.render_signaled
             (fun ~slot ~args -> dst_events := (slot, args) :: !dst_events)
             (Signal.value dst_state) [] dst_initial)
      in
      Signal.mount dst_scope;
      ignore (Lui_runtime.flush application);
      check "date-picker opens at wall-clock 02:30 during DST spring-forward gap"
        (Option.bind (find_by_a11y_id dst_root "calendar-time-input") text_prop = Some "02:30");
      let dst_day =
        match find_by_a11y_id dst_root "calendar-day-2027-03-14" with
        | Some id -> id
        | None -> failwith "missing calendar-day-2027-03-14"
      in
      ignore (Lui_runtime.dispatch application (Lui_protocol.Press dst_day));
      ignore (Lui_runtime.flush application);
      check "date-picker picking DST gap day emits wall-clock 02:30 without shifting"
        (!dst_events
         = [ 60,
             Json.Object
               [ "date", Json.String "2027-03-14T02:30"
               ; "year", Json.Number 2027.
               ; "month", Json.Number 3.
               ; "day", Json.Number 14.
               ; "dayInt", Json.Number 20270314.
               ; "hour", Json.Number 2.
               ; "minute", Json.Number 30. ] ]);
      submit_text dst_root "calendar-date-input" "2027-03-15T04:15";
      submit_text dst_root "calendar-date-input" "2027-03-14T02:30";
      check "date-picker typed DST gap datetime emits wall-clock 02:30"
        (match !dst_events with
         | (60, Json.Object fields) :: _ ->
             List.assoc_opt "date" fields = Some (Json.String "2027-03-14T02:30")
             && List.assoc_opt "hour" fields = Some (Json.Number 2.)
             && List.assoc_opt "minute" fields = Some (Json.Number 30.)
         | _ -> false);
      Signal.dispose_scope dst_scope;
      Lui_runtime.drop_subtree application dst_root;
      ignore (Lui_runtime.flush application);
      Signal.dispose_signal (Signal.value dst_state));
  (* 6. Finding #4: Unified year bounds (1000..9999) across navigation, outside cells, text submission, and decoder round-trip *)
  let check_roundtrip ~include_time iso =
    let node =
      Json.Object
        [ "type", Json.String "date-picker"
        ; "value", Json.String iso
        ; "includeTime", Json.Bool include_time
        ; "onPick", Json.Object [ "slot", Json.Number 1. ] ]
    in
    Result.is_ok (Plugin_ui.decode node)
  in
  let min_scope = Signal.scope "date-picker-min-bound-probe" in
  let min_context = Lui_ui.context application min_scope in
  let min_initial = make_picker ~value:"1000-01-15" 70 in
  let min_state = Signal.state scheduler min_initial in
  let min_events = ref [] in
  let min_root =
    Lui_elements.mount min_context
      (Plugin_surface_view.render_signaled
         (fun ~slot ~args -> min_events := (slot, args) :: !min_events)
         (Signal.value min_state) [] min_initial)
  in
  Signal.mount min_scope;
  ignore (Lui_runtime.flush application);
  let prev_btn = Option.get (find_by_a11y_id min_root "calendar-prev") in
  check "date-picker disables previous-month button at 1000-01" (not (enabled_prop prev_btn));
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press prev_btn));
  ignore (Lui_runtime.flush application);
  check "date-picker pressing previous-month at 1000-01 stays in year 1000"
    (Option.bind (find_by_a11y_id min_root "calendar-year") text_prop = Some "1000");
  (match find_by_a11y_id min_root "calendar-day-0999-12-31" with
   | Some outside ->
       check "date-picker disables out-of-bounds outside day 0999-12-31"
         (not (enabled_prop outside));
       ignore (Lui_runtime.dispatch application (Lui_protocol.Press outside));
       ignore (Lui_runtime.flush application);
       check "date-picker pressing disabled 0999-12-31 emits nothing" (!min_events = [])
   | None -> failwith "expected disabled leading cell calendar-day-0999-12-31 in Jan 1000");
  let min_day1 = Option.get (find_by_a11y_id min_root "calendar-day-1000-01-01") in
  ignore (Lui_runtime.dispatch application (Lui_protocol.NavigationKey (min_day1, "ArrowLeft", false)));
  ignore (Lui_runtime.flush application);
  check "date-picker keyboard ArrowLeft from 1000-01-01 does not cross into year 999"
    (Option.bind (find_by_a11y_id min_root "calendar-year") text_prop = Some "1000");
  submit_text min_root "calendar-date-input" "0999-12-31";
  submit_text min_root "calendar-date-input" "0050-01-01";
  check "date-picker rejects text submissions before year 1000" (!min_events = []);
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press min_day1));
  ignore (Lui_runtime.flush application);
  check "date-picker boundary pick 1000-01-01 emits and round-trips through Plugin_ui.decode"
    (match !min_events with
     | [ (70, Json.Object fields) ] ->
         List.assoc_opt "date" fields = Some (Json.String "1000-01-01")
         && check_roundtrip ~include_time:false "1000-01-01"
     | _ -> false);
  Signal.dispose_scope min_scope;
  Lui_runtime.drop_subtree application min_root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value min_state);
  let max_scope = Signal.scope "date-picker-max-bound-probe" in
  let max_context = Lui_ui.context application max_scope in
  let max_initial = make_picker ~value:"9999-12-15" 71 in
  let max_state = Signal.state scheduler max_initial in
  let max_events = ref [] in
  let max_root =
    Lui_elements.mount max_context
      (Plugin_surface_view.render_signaled
         (fun ~slot ~args -> max_events := (slot, args) :: !max_events)
         (Signal.value max_state) [] max_initial)
  in
  Signal.mount max_scope;
  ignore (Lui_runtime.flush application);
  let next_btn = Option.get (find_by_a11y_id max_root "calendar-next") in
  check "date-picker disables next-month button at 9999-12" (not (enabled_prop next_btn));
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press next_btn));
  ignore (Lui_runtime.flush application);
  check "date-picker pressing next-month at 9999-12 stays in year 9999"
    (Option.bind (find_by_a11y_id max_root "calendar-year") text_prop = Some "9999");
  (match find_by_a11y_id max_root "calendar-day-10000-01-01" with
   | Some outside ->
       check "date-picker disables out-of-bounds trailing day 10000-01-01"
         (not (enabled_prop outside));
       ignore (Lui_runtime.dispatch application (Lui_protocol.Press outside));
       ignore (Lui_runtime.flush application);
       check "date-picker pressing disabled 10000-01-01 emits nothing" (!max_events = [])
   | None -> ());
  let max_day31 = Option.get (find_by_a11y_id max_root "calendar-day-9999-12-31") in
  ignore (Lui_runtime.dispatch application (Lui_protocol.NavigationKey (max_day31, "ArrowRight", false)));
  ignore (Lui_runtime.flush application);
  check "date-picker keyboard ArrowRight from 9999-12-31 does not cross into year 10000"
    (Option.bind (find_by_a11y_id max_root "calendar-year") text_prop = Some "9999");
  submit_text max_root "calendar-date-input" "10000-01-01";
  check "date-picker rejects text submissions after year 9999" (!max_events = []);
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press max_day31));
  ignore (Lui_runtime.flush application);
  check "date-picker boundary pick 9999-12-31 emits and round-trips through Plugin_ui.decode"
    (match !max_events with
     | [ (71, Json.Object fields) ] ->
         List.assoc_opt "date" fields = Some (Json.String "9999-12-31")
         && check_roundtrip ~include_time:false "9999-12-31"
     | _ -> false);
  Signal.dispose_scope max_scope;
  Lui_runtime.drop_subtree application max_root;
  ignore (Lui_runtime.flush application);
  Signal.dispose_signal (Signal.value max_state)

let run path =
  let scheduler, application = start_graph () in
  container_events_probe application scheduler;
  canvas_reconcile_probe application scheduler;
  keyed_container_reconcile_probe application scheduler;
  canvas_paint_layer_probe application scheduler;
  plugin_viewport_probe application scheduler;
  select_probe application scheduler;
  popover_probe application scheduler;
  split_probe application scheduler;
  zoomed_canvas_controls_probe application scheduler;
  controls_broker_probe ();
  wheel_registration_probe application scheduler;
  wheel_delivery_probe application scheduler;
  wheel_zoom_probe application scheduler;
  math_render_probe application scheduler;
  date_picker_probe application scheduler;
  hover_styles_probe application scheduler;
  layout_and_typography_probe application scheduler;
  (match Plugin_protocol.surface_descriptor
      (Json.Object ["key", Json.String "main"; "title", Json.String "Probe";
        "kind", Json.String "popup"; "chrome", Json.String "frameless"]) with
   | Ok descriptor ->
       check "frameless surface descriptor"
         (Plugin_protocol.surface_chrome_of descriptor = Plugin_protocol.Frameless)
   | Error _ -> failwith "frameless surface descriptor rejected");
  (match Plugin_protocol.surface_descriptor
      (Json.Object ["key", Json.String "main"; "title", Json.String "Probe";
        "kind", Json.String "popup"; "chrome", Json.String "bare"]) with
   | Error _ -> check "invalid surface chrome rejected" true
   | Ok _ -> failwith "invalid surface chrome accepted");
  let module L = Workspace_sdk.Layout in
  let sections = Workspace_sdk.Sidebar.content in
  let tabs () = L.tabs ~count:6 ~active:3 ~width:(Some 800) ~previous:0 in
  let split () = L.arrange ~width:800 [0.5; 0.5] in
  let canvas () = L.canvas ~tiled:false ~tool:false in
  let initial_workspace = tabs (), split (), canvas (), sections () in
  let id = success (plugin_id "ui-probe") in
  let source = source path in
  (* Graph_write because the fixture exercises journal navigation, which
     can materialize the target page — the broker gates it as a write. *)
  let grants = [Editor_read; Editor_command; Graph_read; Graph_write; Db_query; Plugin_protocol.Network { network_domains = ["*"]; network_private = true }] in
  Plugin_broker.chrome_wired := true;
  let macro_updates = ref 0 and surface_updates = ref 0 in
  let macro = !Plugin_broker.macro_change_hook and surface = !Plugin_broker.surface_change_hook in
  Plugin_broker.macro_change_hook := (fun () -> incr macro_updates; macro ());
  Plugin_broker.surface_change_hook := (fun () -> incr surface_updates; surface ());
  let runner = task (Plugin_host.load_command_plugin ~renderers:[":linkpreview"] ~id ~grants ~source) |> success in
  Plugin_broker.macro_change_hook := macro;
  Plugin_broker.surface_change_hook := surface;
  check "A renderer publishes once when the command plugin is installed" (!macro_updates = 1);
  check "Unpublished surfaces do not refresh the mounted workspace" (!surface_updates = 0);
  check "installed layout overrides the cached canvas and tab geometry"
    (canvas () = `Panes && (tabs ()).first = 3 && (tabs ()).limit = 133 &&
     split () = [0,400; 405,400]);
  let custom_sidebar () = sections () = `Surface "ui-probe/reading" in
  check "sidebar is bound to its owning plugin" (custom_sidebar ());
  let sidebar_plugin code =
    let source = "export async function run(host) { " ^ code ^ " return []; }" in
    task (Plugin_host.load_command_plugin ~renderers:[] ~id:(success (plugin_id "sidebar-probe"))
      ~grants:[Editor_command] ~source) in
  let surface = "await host.registerSurface({key:'reading',title:'Reading',kind:'sidebar'});" in
  let projection = "await host.registerWorkspaceProvider('sidebar','compact',() => " ^
    "({header:['graph'],body:['recents','favorites']}));" in
  let alternate = success (sidebar_plugin projection) in
  check "a section provider can replace a custom tree"
    (sections () = `Sections ([`Graph], [`Recents; `Favorites]));
  Plugin_host.unload_command_plugin alternate;
  check "removing the section provider restores the tree" (custom_sidebar ());
  List.iter (fun code ->
    check "failed activation cannot replace the current sidebar"
      (Result.is_error (sidebar_plugin code) && custom_sidebar ()))
    [surface; surface ^ projection; projection ^ surface;
     surface ^ "await host.setUiTree('reading',{type:'bad'});"];
  let foreign =
    "await host.registerSurface({key:'other',title:'Other',kind:'pane'});" ^
    "await host.setUiTree('other',{type:'column',layout:'pair',children:[]});" in
  let duplicate = "await host.registerWorkspaceProvider('ui.layout','pair',()=>[]);" in
  List.iter (fun code ->
    check "column layouts require a unique local registration"
      (Result.is_error (sidebar_plugin code))) [foreign; duplicate ^ duplicate];
  let overlay body =
    let source = "export async function run(host) { await host.registerWorkspaceProvider(" ^
      "'layout', 'override', req => {" ^ body ^ "}); return []; }" in
    let id = success (plugin_id "override-probe") in
    task (Plugin_host.load_command_plugin ~renderers:[] ~id ~grants:[Editor_command] ~source)
    |> success in
  let second = overlay "return [[0,500],[505,320]];" in
  check "later provider takes precedence" (split () = [0,500; 505,320]);
  Plugin_host.unload_command_plugin second;
  check "unloading restores the previous provider" (split () = [0,400; 405,400]);
  List.iter (fun body ->
    let broken = overlay body in
    check "bad projection restores earlier provider" (split () = [0,400; 405,400]);
    check "failed contribution does not retire other plugin features"
      (Plugin_runner.current broken.Plugin_host.runner && canvas () = `Panes);
    Plugin_host.unload_command_plugin broken)
    ["return [[0,500],[2,320]];"; "return [[0,500]];"; "throw Error('bad layout');";
     "return Promise.resolve([]);"; "while (true) {}"];

  let surfaces = Plugin_host.portable_surfaces () in
  check "seven surfaces registered" (List.length surfaces = 7);
  check "only panes are workspace destinations"
    (Plugin_popup_view.destinations () = ["ui-probe/study", "Study"]);
  check "surface registration order"
    (List.map
       (fun surface -> Plugin_protocol.surface_key surface.Plugin_host.surface_descriptor)
       surfaces
     = [ "main"; "growth"; "churn"; "study"; "late-popup"; "reading"; "context-menu" ]);
  (* the growth panel re-rendered 40 structurally different trees; hoarding the
     path-keyed callback slots would be ~6500 live entries against a bounded
     table, so the runtime would already have retired with Resource_limit *)
  check "released callback slots stay bounded"
    (Plugin_runner.callback_count runner.Plugin_host.runner < 512);
  let surface = List.hd surfaces in
  check "surface id" (surface.Plugin_host.surface_id = "ui-probe");
  check "surface key" (Plugin_protocol.surface_key surface.Plugin_host.surface_descriptor = "main");
  check "surface title" (Plugin_protocol.surface_title surface.Plugin_host.surface_descriptor = "UI probe");

  let chrome_items = Plugin_host.portable_chrome_items ()
    |> List.map (fun item -> item.Plugin_host.chrome_descriptor) in
  check "eight toolbar contributions and one shortcut" (List.length chrome_items = 9);
  let toolbar, overflow = Plugin_host.toolbar_groups () in
  let keys = List.map (fun item -> Plugin_protocol.chrome_key item.Plugin_host.chrome_descriptor) in
  check "toolbar preserves order and caps visible buttons at seven"
    (keys toolbar = ["probe-toolbar"; "tool-2"; "tool-3"; "tool-4"; "tool-5"; "tool-6"; "tool-7"]);
  check "only excess toolbar actions move to the plugin menu" (keys overflow = ["tool-8"]);
  check "visible popup anchors to its own button"
    (Plugin_host.popup_anchor_target "ui-probe" (Some "tool-7") = Some "plugin-toolbar-ui-probe-tool-7");
  check "overflow popup anchors to the plugins button"
    (Plugin_host.popup_anchor_target "ui-probe" (Some "tool-8") = Some "plugin-toolbar-plugins-manager");
  Plugin_host.set_toolbar_limit 0;
  let compact, hidden = Plugin_host.toolbar_groups () in
  check "crowded titlebar retains all plugin actions in the menu"
    (compact = [] && keys hidden = keys toolbar @ keys overflow
     && Plugin_host.popup_anchor_target "ui-probe" None = Some "plugin-toolbar-plugins-manager");
  Plugin_host.set_toolbar_limit 7;
  check "roomier titlebar restores the previous buttons"
    (keys (fst (Plugin_host.toolbar_groups ())) = keys toolbar);
  check "toolbar contribution registered"
    (List.exists (fun descriptor ->
       Plugin_protocol.chrome_key descriptor = "probe-toolbar"
       && Plugin_protocol.chrome_kind_of descriptor = Plugin_protocol.Chrome_toolbar
       && Plugin_protocol.chrome_icon_of descriptor = Some "calendar") chrome_items);
  check "shortcut contribution registered"
    (List.exists (fun descriptor ->
       Plugin_protocol.chrome_key descriptor = "probe-shortcut"
       && Plugin_protocol.chrome_kind_of descriptor = Plugin_protocol.Chrome_shortcut
       && Plugin_protocol.chrome_binding_of descriptor = Some "ctrl+alt+a") chrome_items);

  let tree_of () =
    match (List.hd (Plugin_host.portable_surfaces ())).Plugin_host.surface_tree with
    | Some node -> node
    | None -> failwith "surface has no tree" in
  let children_of node =
    match node with
    | Plugin_ui.Column column -> column.children
    | _ -> failwith "root is not a column" in
  let surface_of key =
    match List.find_opt
            (fun surface ->
               Plugin_protocol.surface_key surface.Plugin_host.surface_descriptor = key)
            (Plugin_host.portable_surfaces ()) with
    | Some surface -> surface
    | None -> failwith ("missing surface " ^ key) in
  let after_unload = check_column_layout
      (Option.get (surface_of "study").Plugin_host.surface_tree) in
  let surface_text surface =
    match surface.Plugin_host.surface_tree with
    | Some node -> find_text node
    | None -> None in

  (* the trailing event field reflects host-fired change events, which
     are timing-dependent in the probe harness — strip it for stable
     assertions; activation completing at all proves the three
     subscriptions registered *)
  let strip_event text =
    match String.rindex_opt text ' ' with
    | None -> text
    | Some _ -> (
        match String.split_on_char ' ' text with
        | parts when List.length parts > 1 -> (
            let last = List.nth parts (List.length parts - 1) in
            if String.length last >= 6 && String.sub last 0 6 = "event:"
            then String.concat " " (List.filteri (fun i _ -> i < List.length parts - 1) parts)
            else text)
        | _ -> text)
  in
  let text_is expected node =
    match find_text node with
    | Some actual -> strip_event actual = expected
    | None -> false
  in
  check "input echo reconciliation keeps newest-first pending order"
    (Plugin_surface_view.keep_newer_input_echo "a" ["c"; "b"; "a"] = Some ["c"; "b"]);
  check "input echo mismatch is an authoritative reset"
    (Plugin_surface_view.keep_newer_input_echo "x" ["c"; "b"; "a"] = None);
  let initial = tree_of () in
  check "initial tree renders count zero" (text_is "count:0 text: enabled:true label:def" initial);
  let children = children_of initial in
  check "eight root children" (Array.length children = 8);
  check "canvas measurement contract decoded"
    (match children.(6) with
     | Plugin_ui.Canvas canvas ->
         (not canvas.pan_enabled) && Option.is_some canvas.on_measure
         && Array.length canvas.children = 1
         && (match canvas.children.(0) with
             | Plugin_ui.Canvas_node positioned ->
                 positioned.key = "measured" && positioned.measure
             | Plugin_ui.Canvas_path _ | Plugin_ui.Canvas_layer _ -> false)
     | _ -> false);
  check "grid child renders seven columns with layout and typography props"
    (match children.(4) with
     | Plugin_ui.Grid grid ->
         grid.columns = 7 && Array.length grid.children = 7
         && grid.cross = Some "stretch" && grid.min_width = Some 0
         && grid.min_height = Some 0 && grid.grow = Some 1.
         && (match grid.children.(0), grid.children.(1), grid.children.(2) with
             | Plugin_ui.Text t0, Plugin_ui.Text t1, Plugin_ui.Text t2 ->
                 t0.style.white_space = Some "nowrap" && t0.style.ellipsis
                 && t1.style.strikethrough && t1.style.max_lines = Some 1
                 && t2.style.white_space = Some "pre-wrap"
             | _ -> false)
     | _ -> false);
  let press_slot, input_slot, toggle_slot, nav_slot =
    match children.(1), children.(2), children.(3), children.(5) with
    | Plugin_ui.Button button, Plugin_ui.Text_input input, Plugin_ui.Checkbox checkbox, Plugin_ui.Button nav ->
        button.on_press, input.on_change, checkbox.on_toggle, nav.on_press
    | _ -> failwith "unexpected child kinds" in

  let services, reads, writes = Plugin_read_services.capture_editor ~id in
  let invoke key slot args =
    let descriptor = (surface_of key).Plugin_host.surface_descriptor in
    let slot, args = Plugin_protocol.surface_event descriptor ~slot ~args in
    Plugin_host.invoke_surface_event ~writes ~id:"ui-probe" ~slot ~args services reads in
  let fire ?(key = "main") slot args =
    match task (invoke key slot args) with
    | Ok _ -> ()
    | Error error -> failwith ("event: " ^ error_name error) in

  let sidebar_children () =
    children_of (Option.get (surface_of "reading").Plugin_host.surface_tree) in
  let review_slot = match (sidebar_children ()).(1) with
    | Plugin_ui.Button b -> b.on_press
    | _ -> failwith "missing sidebar button" in
  fire ~key:"reading" review_slot Json.Null;
  check "sidebar event publishes a new tree"
    (text_is "Reviews: 1" (sidebar_children ()).(0));
  fire press_slot Json.Null;
  check "button press increments" (text_is "count:1 text: enabled:true label:def" (tree_of ()));

  fire input_slot (Json.Object ["value", Json.String "hi"]);
  check "sidebar reacts to values shared with a popup"
    (text_is "hi" (sidebar_children ()).(2));
  check "input change updates text" (text_is "count:1 text:hi enabled:true label:def" (tree_of ()));

  fire toggle_slot Json.Null;
  check "checkbox toggle adds ten and updates settings" (text_is "count:11 text:hi enabled:false label:set" (tree_of ()));

  let navigated = ref [] in
  Plugin_broker.host_info_hook :=
    Some (fun () ->
      Json.Object
        [ "graph", Json.Object ["name", Json.String "testgraph"]
        ; "preferences", Json.Object ["dateFormat", Json.String "yyyy-MM-dd"] ]);
  Plugin_broker.navigation_hook :=
    Some (fun target -> navigated := target :: !navigated);
  fire nav_slot Json.Null;
  check "host info projection round-trips"
    (text_is "count:11 text:g:testgraph enabled:false label:set" (tree_of ()));
  let late_surface = surface_of "late-popup" in
  check "a popup keeps its chrome and size"
    (Plugin_protocol.surface_chrome_of late_surface.Plugin_host.surface_descriptor
        = Plugin_protocol.Frameless
     && Plugin_protocol.surface_width_of late_surface.Plugin_host.surface_descriptor = Some 0.5
     && Plugin_protocol.surface_height_of late_surface.Plugin_host.surface_descriptor = Some 0.5);
  check "a popup binds its view" (surface_text late_surface = Some "first");
  check "journal navigation recorded"
    (!navigated = [Plugin_protocol.Navigate_journal "2026-12-03"]);


  (* pen overlay regression (mark-map device failure): strokes committed
     through pointer-event invocations must ACCUMULATE in the pushed tree —
     starting or completing a new stroke must not drop earlier ones *)
  let pen_paths node =
    match children_of node |> fun ch -> ch.(7) with
    | Plugin_ui.Canvas canvas ->
        List.length (List.filter (fun child -> match child with
          | Plugin_ui.Canvas_path _ -> true
          | Plugin_ui.Canvas_node _ | Plugin_ui.Canvas_layer _ -> false) (Array.to_list canvas.children))
    | _ -> -1 in
  let pen_slot =
    match children_of (tree_of ()) |> fun ch -> ch.(7) with
    | Plugin_ui.Canvas canvas -> (
        match canvas.on_pointer with
        | Some slot -> slot
        | None -> failwith "pen canvas has no on_pointer")
    | _ -> failwith "child 7 is not the pen canvas" in
  check "pen canvas starts empty" (pen_paths (tree_of ()) = 0);
  let pointer phase x y =
    fire pen_slot
      (Json.Object
        [ "type", Json.String phase
        ; "x", Json.Number x
        ; "y", Json.Number y
        ; "deltaX", Json.Number 0.
        ; "deltaY", Json.Number 0. ]) in
  (* stroke one: down, several moves, up — the commit lands on up *)
  pointer "down" 10. 10.;
  pointer "move" 20. 15.;
  pointer "move" 30. 20.;
  pointer "up" 40. 25.;
  spin (fun () -> pen_paths (tree_of ()) = 1);
  check "first stroke committed" (pen_paths (tree_of ()) = 1);
  (* stroke two: the earlier stroke must survive the new stroke's
     in-progress flushes AND its commit *)
  pointer "down" 100. 100.;
  pointer "move" 110. 105.;
  check "first stroke survives second stroke start" (pen_paths (tree_of ()) = 2);
  pointer "move" 120. 110.;
  pointer "up" 130. 115.;
  spin (fun () -> pen_paths (tree_of ()) = 2);
  check "both strokes committed" (pen_paths (tree_of ()) = 2);
  (* ctrl+z through the key-event subscription path pops the last stroke *)
  Plugin_runner.fire_event ~writes runner.Plugin_host.runner Plugin_protocol.Event_key
    ~args:(Json.Object
      [ "key", Json.String "z"
      ; "code", Json.String "KeyZ"
      ; "shift", Json.Bool false
      ; "ctrl", Json.Bool true
      ; "alt", Json.Bool false
      ; "meta", Json.Bool false
      ; "repeat", Json.Bool false ])
    services reads;
  spin (fun () -> pen_paths (tree_of ()) = 1);
  check "ctrl+z undoes the last stroke" (pen_paths (tree_of ()) = 1);
  (* q-close regression (device: runtime died with Unsupported): a surface
     visibility mutation issued from inside an event callback must be
     servicable and the runtime must survive *)
  Plugin_runner.fire_event ~writes runner.Plugin_host.runner Plugin_protocol.Event_key
    ~args:(Json.Object
      [ "key", Json.String "q"
      ; "code", Json.String "KeyQ"
      ; "shift", Json.Bool false
      ; "ctrl", Json.Bool false
      ; "alt", Json.Bool false
      ; "meta", Json.Bool false
      ; "repeat", Json.Bool false ])
    services reads;
  (* events are FIFO: the press behind the q event only completes if the
     q invocation itself did not kill the runtime *)
  fire press_slot Json.Null;
  check "runtime survives event-callback surface mutation"
    (Plugin_runner.current runner.Plugin_host.runner
     && Option.is_none (Plugin_runner.last_error runner.Plugin_host.runner));
  check "plugin still interactive after q-close mutation"
    (text_is "count:12 text:g:testgraph enabled:false label:set" (tree_of ()));

  (* rapid user-driven events must queue and all land: a burst of presses
     exercises the busy/queued flush path that kills runtimes on device *)
  let burst = List.init 8 (fun _ ->
    observe (invoke "main" press_slot Json.Null)) in
  List.iter (fun pending -> ignore (await pending)) burst;
  spin (fun () -> text_is "count:20 text:g:testgraph enabled:false label:set" (tree_of ()));
  check "burst of rapid presses all land" (text_is "count:20 text:g:testgraph enabled:false label:set" (tree_of ()));

  let invalid =
    task (Plugin_host.invoke_surface_event ~id:"ui-probe" ~slot:99999 ~args:Json.Null services reads) in
  check "unknown slot rejected" (invalid = Error Invalid_request);
  check "plugin survives invalid slot" (text_is "count:20 text:g:testgraph enabled:false label:set" (tree_of ()));

  (* host-side settings write — the plugins manager path: the write must
     land in the session AND deliver the settings-changed event, whose
     handler re-reads settings and re-renders *)
  let find_event_text node =
    match find_text node with
    | None -> "missing"
    | Some text -> text in
  (match Plugin_runner.write_setting runner.Plugin_host.runner "label" (Json.String "host") with
   | Ok _ -> ()
   | Error error -> failwith ("host write: " ^ error_name error));
  (* the first settings edge (from the plugin-side toggle) is already in
     the tree, so presence of the kind proves nothing — wait for the host
     value itself, which can only appear after the event round-trip *)
  let host_value_visible () =
    match find_event_text (tree_of ()) with
    | text -> (
        match String.split_on_char ' ' text with
        | parts -> List.exists (fun part -> part = "label:host") parts) in
  spin host_value_visible;
  check "host-side settings write re-renders with fresh values" (host_value_visible ());
  check "host-side value visible" (text_is "count:20 text:g:testgraph enabled:false label:host" (tree_of ()));

  (* first-open regression shape: the toolbar handler performs an async
     editor read and only then writes view state. The invocation must
     retain its host context through that whole continuation so the final
     tree push is accepted rather than dropped as context-free. The same
     callback fire-and-forgets a surface export, matching the mark-map
     menu; the operation must reach the installed host exporter even
     though the plugin does not await it. *)
  let exported = ref [] in
  let exported_svg = ref [] in
  Plugin_broker.surface_export_png_hook :=
    (fun plugin key filename ->
      let plugin = Plugin_protocol.plugin_id_value plugin in
      Ok (fun () -> exported := (plugin, key, filename) :: !exported));
  Plugin_broker.surface_export_svg_hook :=
    (fun plugin key tree filename ->
      let rec contains_canvas node =
        let open Plugin_ui in
        match node with
        | Keyed node -> contains_canvas node.child
        | Canvas _ -> true
        | Button node -> Array.exists contains_canvas node.children
        | Overlay node -> Array.exists contains_canvas node.children
        | Column node -> Array.exists contains_canvas node.children
        | Row node -> Array.exists contains_canvas node.children
        | Grid node -> Array.exists contains_canvas node.children
        | Aligned node -> contains_canvas node.child
        | Hoverable node -> contains_canvas node.child
        | Scroll node -> contains_canvas node.child
        | Drop_target node -> contains_canvas node.target_child
        | Drag_source node -> contains_canvas node.source_child
        | Popover node -> contains_canvas node.trigger || contains_canvas node.content
        | Split node -> contains_canvas node.first || contains_canvas node.second
        | Text _ | Text_input _ | Checkbox _ | Date_picker _ | Select _ | Link _ | Image _ | Media _ | Math _ | Circle _
        | Navigation _ | Slider _ | Divider | Spacer _ | Progress _ | Block _ | Rich_text _ -> false
      in
      let has_canvas = contains_canvas tree in
      let plugin = Plugin_protocol.plugin_id_value plugin in
      Ok (fun () -> exported_svg := (plugin, key, filename, has_canvas) :: !exported_svg));
  spin (fun () -> not (Plugin_runner.invoking runner.Plugin_host.runner));
  Plugin_host.invoke_chrome_toolbar ~id:"ui-probe" ~key:"probe-toolbar";
  spin (fun () -> text_is "count:20 text:opened enabled:false label:host" (tree_of ()));
  check "async chrome read can push the resulting tree"
    (text_is "count:20 text:opened enabled:false label:host" (tree_of ()));
  spin (fun () -> !exported <> [] && !exported_svg <> []);
  check "fire-and-forget surface export reaches host operation"
    (List.mem ("ui-probe", "main", "probe.png") !exported);
  check "fire-and-forget SVG export reaches host operation with declarative tree"
    (List.mem ("ui-probe", "main", "probe.svg", true) !exported_svg);
  check "runtime survives fire-and-forget surface export"
    (Plugin_runner.current runner.Plugin_host.runner
     && Option.is_none (Plugin_runner.last_error runner.Plugin_host.runner));

  (* ctrl+alt+a is a three-modifier chord. The host keymap folds ctrl into
     mod off macOS (fold_ctrl_to_mod in editor_keys), so the stroke a real
     keydown of this physical chord produces is platform-dependent: macOS
     keeps Control distinct from Command and reports alt+ctrl+a, while
     Linux and Windows report the same chord as alt+mod+a. The plugin
     binding canonicalizes through the same folding, so fire the stroke
     the host keymap would actually emit here. *)
  let chord_stroke =
    if Ui_services.env_is_mac () then "alt+ctrl+a" else "alt+mod+a" in
  check "ctrl+alt+a plugin shortcut chord dispatches"
    (Plugin_host.fire_shortcut_chord chord_stroke);
  spin (fun () -> text_is "count:20 text:shortcut enabled:false label:host" (tree_of ()));
  check "ctrl+alt+a plugin shortcut invokes contribution"
    (text_is "count:20 text:shortcut enabled:false label:host" (tree_of ()));
  spin (fun () -> surface_text (surface_of "late-popup") = Some "second");
  check "a popup re-renders on state write"
    (surface_text (surface_of "late-popup") = Some "second");
  spin (fun () -> not (Plugin_runner.invoking runner.Plugin_host.runner));


  (* portable link-preview primitives: renderer ownership, asynchronous
     macro occurrence delivery/tree storage, debounced link-hover event
     delivery, and network-policy-approved remote images inside macro trees. *)
  check "manifest renderer owns prefixed macro"
    (match Plugin_broker.renderer_owner "renderer" [":linkpreview"; "https://example.com"] with
     | Some owner -> Plugin_protocol.plugin_id_value owner = "ui-probe"
     | None -> false);
  (* The probe drives the renderer hook directly, so it explicitly owns the
     slot lease that mounted editor occurrences normally own. *)
  Plugin_broker.retain_macro_slot id "macro-probe";
  !Plugin_renderer_hooks.fire_macro_hook id ~slot:"macro-probe" ~name:"renderer"
    ~arguments:[":linkpreview"; "https://example.com"] ~block_uuid:"block-probe";
  spin (fun () -> Plugin_broker.macro_tree_for id "macro-probe" <> None);
  check "macro renderer occurrence stores remote-image tree"
    (match Plugin_broker.macro_tree_for id "macro-probe" with
     | Some (Plugin_ui.Row row) ->
         row.width = Some 400 && row.height = Some 80
         && Array.exists (function Plugin_ui.Image image -> image.image_source = "https://example.com/cover.png" | _ -> false) row.children
     | _ -> false);

  let listener = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.setsockopt listener Unix.SO_REUSEADDR true;
  Unix.bind listener (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  Unix.listen listener 1;
  let port =
    match Unix.getsockname listener with
    | Unix.ADDR_INET (_, port) -> port
    | _ -> assert false
  in
  let server_error = ref None in
  let server = Thread.create (fun () ->
    try
      let client, _ = Unix.accept listener in
      let buffer = Bytes.create 4096 in
      ignore (Unix.read client buffer 0 (Bytes.length buffer));
      let body = "<html><head><title>probe</title></head><body>ok</body></html>" in
      write_all client
        (Printf.sprintf "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
           (String.length body) body);
      Unix.close client
    with error -> server_error := Some (Printexc.to_string error)) () in
  let hover_url = "http://127.0.0.1:" ^ string_of_int port ^ "/page" in
  !Plugin_renderer_hooks.fire_link_hover_hook
    (Json.Object
       [ "phase", Json.String "enter"
       ; "url", Json.String hover_url
       ; "text", Json.String "example"
       ; "rect", Json.Object ["x", Json.Number 10.; "y", Json.Number 20.; "width", Json.Number 100.; "height", Json.Number 20.] ]);
  let contains needle text =
    let n = String.length needle and len = String.length text in
    let rec scan i =
      i + n <= len
      && (String.sub text i n = needle || scan (i + 1))
    in
    scan 0
  in
  spin (fun () ->
    match find_text (tree_of ()) with
    | Some text -> contains (":status:200:text/html") text
    | None -> false);
  check "non-streaming network fetch resolves into the hover invocation" true;
  Thread.join server;
  Unix.close listener;
  (match !server_error with
   | None -> ()
   | Some error -> failwith ("network probe server: " ^ error));

  (* Adding 256 buttons must stay within a single invocation's host call budget. *)
  let churn_node () =
    match (surface_of "churn").Plugin_host.surface_tree with
    | Some node -> node
    | None -> failwith "churn surface has no tree" in
  let churn_slot =
    match churn_node () with
    | Plugin_ui.Column column -> (
        match column.children.(0) with
        | Plugin_ui.Button button -> button.on_press
        | _ -> failwith "churn header is not a button")
    | _ -> failwith "churn root is not a column" in
  let churn_children () =
    match churn_node () with
    | Plugin_ui.Column column -> Array.length column.children
    | _ -> -1 in
  let callbacks_before = Plugin_runner.callback_count runner.Plugin_host.runner in
  fire ~key:"churn" churn_slot Json.Null;
  check "flat layout has header plus 256 controls" (churn_children () = 257);
  check "first layout switch keeps the runtime open"
    (Plugin_runner.current runner.Plugin_host.runner
     && Option.is_none (Plugin_runner.last_error runner.Plugin_host.runner));
  check "flat layout uses one dispatcher"
    (Plugin_runner.callback_count runner.Plugin_host.runner = callbacks_before);
  fire ~key:"churn" churn_slot Json.Null;
  check "nested layout wraps the controls" (churn_children () = 2);
  check "second layout switch keeps the runtime open"
    (Plugin_runner.current runner.Plugin_host.runner
     && Option.is_none (Plugin_runner.last_error runner.Plugin_host.runner));
  check "nested layout keeps the dispatcher"
    (Plugin_runner.callback_count runner.Plugin_host.runner = callbacks_before);
  fire ~key:"churn" churn_slot Json.Null;
  check "bare layout restored" (churn_children () = 1);
  check "obsolete layout slots reclaimed"
    (Plugin_runner.callback_count runner.Plugin_host.runner <= callbacks_before);

  (* End-to-end clickable/context-menu container + lazy host context menu overlay *)
  let cm_scope = Signal.scope "plugin-context-menu-probe" in
  let cm_ctx = Lui_ui.context application cm_scope in
  let cm_model = Signal.state scheduler !model in
  let cm_overlay_root =
    Lui_elements.mount cm_ctx
      (Lui_elements.box
         [ Popups_view.render (Signal.value cm_model)
         ; Plugin_popup_view.context_menu_overlay cm_ctx ])
  in
  Signal.mount cm_scope;
  ignore (Lui_runtime.flush application);
  let rec collect_nodes node acc =
    let acc = node :: acc in
    List.fold_left (fun acc child -> collect_nodes child acc) acc
      (Lui_runtime.children application node)
  in
  let nodes_of_kind kind =
    List.filter (fun node ->
      Hashtbl.find_opt application.Lui_runtime.mounted_nodes node = Some kind)
      (collect_nodes cm_overlay_root [])
  in
  check "closed plugin context menu mounts zero dropdown nodes"
    (nodes_of_kind Lui_protocol.DropdownMenu = []);
  let focus_restores = ref 0 in
  let prepare_calls = ref 0 in
  Plugin_host.install_context_menu_hooks
    ~prepare:(fun () ->
      incr prepare_calls;
      Popups_state.prepare_context_menu ())
    ~restore_focus:(fun () -> incr focus_restores);
  let cm_tree () =
    match (surface_of "context-menu").Plugin_host.surface_tree with
    | Some node -> node
    | None -> failwith "context-menu surface has no tree"
  in
  let cm_col_slots () =
    match cm_tree () with
    | Plugin_ui.Column c -> (Option.get c.on_press, Option.get c.on_context_menu)
    | _ -> failwith "context-menu root is not a column"
  in
  let cm_row_press_slot () =
    match cm_tree () with
    | Plugin_ui.Column c -> (
        match c.children.(0) with
        | Plugin_ui.Row r -> Option.get r.on_press
        | _ -> failwith "context-menu child is not a row")
    | _ -> failwith "context-menu root is not a column"
  in
  let cm_baseline_callbacks = Plugin_runner.callback_count runner.Plugin_host.runner in
  let col_press_slot, _ = cm_col_slots () in
  fire ~key:"context-menu" col_press_slot Json.Null;
  check "column onPress updates state"
    (find_text (cm_tree ()) = Some "col-pressed");
  fire ~key:"context-menu" (cm_row_press_slot ()) Json.Null;
  check "row onPress updates state"
    (find_text (cm_tree ()) = Some "row-pressed");
  check "container onPress leaks zero callback slots"
    (Plugin_runner.callback_count runner.Plugin_host.runner = cm_baseline_callbacks);
  let open_menu x y =
    let _, cm_slot = cm_col_slots () in
    fire ~key:"context-menu" cm_slot
      (Json.Object
         [ "x", Json.Number x; "y", Json.Number y; "button", Json.Number 2.
         ; "ctrl", Json.Bool false; "shift", Json.Bool true; "meta", Json.Bool false; "alt", Json.Bool true ]);
    spin (fun () -> not (Plugin_runner.invoking runner.Plugin_host.runner));
    ignore (Lui_runtime.flush application)
  in
  open_menu 150. 260.;
  check "column onContextMenu received pointer event detail"
    (find_text (cm_tree ()) = Some "menu:150,260,2,false,true,false,true");
  check "prepare_context_menu ran on open" (!prepare_calls = 1);
  let dropdown =
    match nodes_of_kind Lui_protocol.DropdownMenu with
    | [ node ] -> node
    | nodes -> failwith ("expected 1 DropdownMenu, got " ^ string_of_int (List.length nodes))
  in
  let dd_props = Hashtbl.find application.Lui_runtime.runtime_properties dropdown in
  check "dropdown menu positioned at Menu_at (150, 260)"
    (Lui_protocol.Property_map.find_opt Lui_protocol.PopupX dd_props = Some (Lui_protocol.FloatValue 150.)
     && Lui_protocol.Property_map.find_opt Lui_protocol.PopupY dd_props = Some (Lui_protocol.FloatValue 260.));
  let menu_items = List.rev (nodes_of_kind Lui_protocol.MenuItem) in
  let dividers = nodes_of_kind Lui_protocol.Divider in
  check "context menu mounts 3 items and 1 divider"
    (List.length menu_items = 3 && List.length dividers = 1);
  let open_item = List.nth menu_items 0 in
  let disabled_item = List.nth menu_items 1 in
  let delete_item = List.nth menu_items 2 in
  let prop_of node p =
    Lui_protocol.Property_map.find_opt p (Hashtbl.find application.Lui_runtime.runtime_properties node)
  in
  check "context menu renders icon, shortcut, disabled, and destructive variant"
    (prop_of open_item Lui_protocol.InlineIconName = Some (Lui_protocol.StringValue "app:external-link")
     && prop_of open_item Lui_protocol.TooltipKeys = Some (Lui_protocol.StringValue "Enter")
     && prop_of disabled_item Lui_protocol.Enabled = Some (Lui_protocol.BoolValue false)
     && prop_of delete_item Lui_protocol.InlineIconName = Some (Lui_protocol.StringValue "app:trash")
     && prop_of delete_item Lui_protocol.VariantValue = Some (Lui_protocol.StringValue "destructive"));
  (* Simulate real LUI click on a menu item: Press followed immediately by Dismiss *)
  ignore (Lui_runtime.dispatch application (Lui_protocol.Press delete_item));
  ignore (Lui_runtime.dispatch application (Lui_protocol.Dismiss dropdown));
  ignore (Lui_runtime.flush application);
  spin (fun () -> find_text (cm_tree ()) = Some "selected:delete");
  spin (fun () -> not (Plugin_runner.invoking runner.Plugin_host.runner));
  check "selecting item closes menu, restores focus once, and fires only onSelect"
    (nodes_of_kind Lui_protocol.DropdownMenu = []
     && !focus_restores = 1
     && find_text (cm_tree ()) = Some "selected:delete");
  check "selecting item releases one-shot callback slot"
    (Plugin_runner.callback_count runner.Plugin_host.runner = cm_baseline_callbacks);
  (* Open again and dismiss via outside click / Escape *)
  open_menu 80. 90.;
  let dropdown2 = List.hd (nodes_of_kind Lui_protocol.DropdownMenu) in
  ignore (Lui_runtime.dispatch application (Lui_protocol.Dismiss dropdown2));
  ignore (Lui_runtime.flush application);
  spin (fun () -> find_text (cm_tree ()) = Some "dismissed");
  spin (fun () -> not (Plugin_runner.invoking runner.Plugin_host.runner));
  check "dismissing menu closes menu, restores focus, and fires onDismiss"
    (nodes_of_kind Lui_protocol.DropdownMenu = []
     && !focus_restores = 2
     && find_text (cm_tree ()) = Some "dismissed");
  check "dismissing menu releases one-shot callback slot"
    (Plugin_runner.callback_count runner.Plugin_host.runner = cm_baseline_callbacks);
  (* Replacing an open plugin menu dismisses the prior menu, reclaims its slot, and mounts the new one *)
  open_menu 40. 50.;
  open_menu 110. 120.;
  spin (fun () -> find_text (cm_tree ()) = Some "dismissed");
  spin (fun () -> not (Plugin_runner.invoking runner.Plugin_host.runner));
  let replaced_dropdown =
    match nodes_of_kind Lui_protocol.DropdownMenu with
    | [ node ] -> node
    | nodes -> failwith ("expected 1 replacement DropdownMenu, got " ^ string_of_int (List.length nodes))
  in
  check "replacing open plugin menu mounts new coordinates and reclaims prior slot"
    (prop_of replaced_dropdown Lui_protocol.PopupX = Some (Lui_protocol.FloatValue 110.)
     && prop_of replaced_dropdown Lui_protocol.PopupY = Some (Lui_protocol.FloatValue 120.)
     && Plugin_runner.callback_count runner.Plugin_host.runner = cm_baseline_callbacks + 1);
  (* Built-in Popups_state.prepare_context_menu dismisses open plugin menu *)
  Popups_state.prepare_context_menu ();
  ignore (Lui_runtime.flush application);
  spin (fun () -> not (Plugin_runner.invoking runner.Plugin_host.runner));
  check "host prepare_context_menu closes plugin menu and releases slot"
    (nodes_of_kind Lui_protocol.DropdownMenu = []
     && Plugin_runner.callback_count runner.Plugin_host.runner = cm_baseline_callbacks);
  open_menu 80. 90.;
  let restores_before_nav = !focus_restores in
  Platform_native.set_location_hash "#/page/context-menu-navigation";
  ignore (Lui_runtime.flush application);
  spin (fun () -> find_text (cm_tree ()) = Some "dismissed");
  spin (fun () -> not (Plugin_runner.invoking runner.Plugin_host.runner));
  check "navigation closes the plugin menu without restoring focus to the old page"
    (nodes_of_kind Lui_protocol.DropdownMenu = []
     && !focus_restores = restores_before_nav
     && Plugin_runner.callback_count runner.Plugin_host.runner = cm_baseline_callbacks);
  (* Startup showContextMenu rejection & zero slot leak regression:
     menus opened before activation publishes the runner must fail closed so
     replaced startup menus never lose onDismiss and failed activations never
     leave an orphan menu visible. *)
  let startup_rejected_id = success (plugin_id "startup-cm-reject") in
  let startup_rejected_source =
    {|export async function run(host) {
        let rejected = 0;
        for (const x of [10, 20]) {
          const { slot } = await host.allocateCallback(() => {});
          try {
            await host.showContextMenu({
              x, y: 20,
              items: [{ id: "a", label: "A" }],
              onSelect: slot, onDismiss: slot
            });
          } catch (error) {
            await host.releaseCallbacks([slot]);
            if (String(error).includes("Invalid_request")) rejected++;
          }
        }
        if (rejected !== 2) throw new Error("expected 2 Invalid_request rejections, got " + rejected);
        return [];
      }|} in
  let startup_plugin =
    task (Plugin_host.load_command_plugin ~renderers:[] ~id:startup_rejected_id
      ~grants:[Editor_command] ~source:startup_rejected_source)
    |> success in
  ignore (Lui_runtime.flush application);
  check "startup showContextMenu is rejected without mounting a menu or leaking slots"
    (nodes_of_kind Lui_protocol.DropdownMenu = []
     && Plugin_runner.callback_count startup_plugin.Plugin_host.runner = 0);
  Plugin_host.unload_command_plugin startup_plugin;

  let startup_fail_id = success (plugin_id "startup-cm-fail") in
  let startup_fail_source =
    {|export async function run(host) {
        const { slot } = await host.allocateCallback(() => {});
        await host.showContextMenu({
          x: 10, y: 20,
          items: [{ id: "a", label: "A" }],
          onSelect: slot, onDismiss: slot
        });
        return [];
      }|} in
  let startup_failed =
    task (Plugin_host.load_command_plugin ~renderers:[] ~id:startup_fail_id
      ~grants:[Editor_command] ~source:startup_fail_source) in
  ignore (Lui_runtime.flush application);
  check "uncaught startup showContextMenu fails activation cleanly without orphan menu"
    (Result.is_error startup_failed && nodes_of_kind Lui_protocol.DropdownMenu = []);

  Plugin_host.unload_command_plugin runner;
  after_unload ();
  check "unloading restores all built-in projections"
    ((tabs (), split (), canvas (), sections ()) = initial_workspace);
  check "unload removes surfaces" (Plugin_host.portable_surfaces () = []);

  let replacement = task (Plugin_host.load_command_plugin ~renderers:[":linkpreview"] ~id ~grants ~source) |> success in
  let popup = Plugin_host.Popup_visible.get_or_init scheduler None in
  let selection = Some ("ui-probe", "late-popup", None) in
  Runtime.signal_set popup selection;
  (* Open a context menu owned by the replacement generation, then confirm
     stale unload of the older runner preserves it while unloading the owner
     closes it and restores focus. *)
  let replacement_cm_slot =
    match (surface_of "context-menu").Plugin_host.surface_tree with
    | Some (Plugin_ui.Column c) -> Option.get c.on_context_menu
    | _ -> failwith "replacement context-menu root is not a column"
  in
  let replacement_descriptor = (surface_of "context-menu").Plugin_host.surface_descriptor in
  let rep_slot, rep_args =
    Plugin_protocol.surface_event replacement_descriptor ~slot:replacement_cm_slot
      ~args:(Json.Object
        [ "x", Json.Number 90.; "y", Json.Number 100.; "button", Json.Number 2.
        ; "ctrl", Json.Bool false; "shift", Json.Bool false; "meta", Json.Bool false; "alt", Json.Bool false ])
  in
  ignore (task (Plugin_host.invoke_surface_event ~writes ~id:"ui-probe" ~slot:rep_slot ~args:rep_args services reads) |> success);
  spin (fun () -> not (Plugin_runner.invoking replacement.Plugin_host.runner));
  ignore (Lui_runtime.flush application);
  check "replacement plugin opened its own context menu"
    (List.length (nodes_of_kind Lui_protocol.DropdownMenu) = 1);
  let restores_before_stale = !focus_restores in
  Plugin_host.unload_command_plugin runner;
  ignore (Lui_runtime.flush application);
  check "stale unload preserves the replacement popup" (Runtime.signal_get popup = selection);
  check "stale unload preserves the replacement context menu"
    (List.length (nodes_of_kind Lui_protocol.DropdownMenu) = 1
     && !focus_restores = restores_before_stale);
  Plugin_runner.close replacement.Plugin_host.runner;
  ignore (Lui_runtime.flush application);
  check "runner shutdown removes its menu and restores focus before unload"
    (nodes_of_kind Lui_protocol.DropdownMenu = []
     && !focus_restores = restores_before_stale + 1);
  Plugin_host.unload_command_plugin replacement;
  ignore (Lui_runtime.flush application);
  check "current unload closes its popup" (Runtime.signal_get popup = None);
  check "current unload closes its context menu and restores focus"
    (nodes_of_kind Lui_protocol.DropdownMenu = []
     && !focus_restores = restores_before_stale + 1);
  Signal.dispose_scope cm_scope;
  Signal.dispose_signal (Signal.value cm_model);
  Lui_runtime.drop_subtree application cm_overlay_root;
  ignore (Lui_runtime.flush application);
  runner_shutdown_probe ();
  runner_start_cancellation_probe ();

  let macro_changes = ref 0 in
  let previous_hook = !Plugin_broker.macro_change_hook in
  Plugin_broker.macro_change_hook := (fun () -> incr macro_changes);
  let sync_id = success (plugin_id "runner-sync-host-probe") in
  let sync_source =
    {|export async function run(host) {
        for (let i = 0; i < 8; i++) await host.getSettings();
        return [];
      }|} in
  let sync_loading =
    observe (Plugin_host.load_command_plugin ~renderers:[] ~id:sync_id
      ~grants:[Editor_command] ~source:sync_source) in
  Host.drain ();
  Plugin_broker.macro_change_hook := previous_hook;
  check "a command-only plugin leaves macro slots intact" (!macro_changes = 0);
  check "synchronous host replies drain without timer round-trips" (Option.is_some !sync_loading);
  (match await sync_loading with
   | Ok plugin -> Plugin_host.unload_command_plugin plugin
   | Error error -> failwith ("sync host probe load: " ^ error_name error));

  (* A runnable invocation that spans more than one QuickJS poll slice must
     hand control back to the native mailbox between slices. Each slice is a
     32-job poll; this activation chains 96 microtasks, so it needs three.
     Rescheduling within the current drain would let one Host.drain finish it
     all and starve the native pump's frame flush. *)
  let slice_id = success (plugin_id "runner-slice-probe") in
  let slice_source =
    {|export function run() {
        let chain = Promise.resolve();
        for (let i = 0; i < 96; i++) chain = chain.then(() => {});
        return chain.then(() => []);
      }|} in
  let loading =
    observe (Plugin_host.load_command_plugin ~renderers:[] ~id:slice_id
      ~grants:[Editor_command] ~source:slice_source) in
  Host.drain ();
  check "multi-slice activation yields the mailbox between slices" (Option.is_none !loading);
  (match await loading with
   | Ok plugin -> Plugin_host.unload_command_plugin plugin
   | Error error -> failwith ("slice probe load: " ^ error_name error));

  progressive_stream_probe ();

  (* Deep board UI tree + recoverable oversized setUiTree rejection through
     Plugin_host / Plugin_runner. *)
  let budget_id = success (plugin_id "ui-tree-budget-host-probe") in
  let budget_source =
    {|export async function run(host) {
        await host.registerSurface({ key: "board", title: "Board", kind: "pane" });
        const { slot } = await host.allocateCallback(async (eventHost, mode) => {
          if (mode === "oversized") {
            let deep = { type: "text", content: "too-deep" };
            for (let i = 0; i < 140; i++) deep = { type: "column", children: [deep] };
            let caught = null;
            try { await eventHost.setUiTree("board", deep); } catch (e) { caught = e; }
            if (caught !== "Resource_limit") throw new Error("expected Resource_limit, got " + String(caught));
            await eventHost.setUiTree("board", { type: "text", content: "recovered" });
          } else {
            await eventHost.setUiTree("board", { type: "text", content: "alive:" + String(mode) });
          }
          return [];
        });
        let board = { type: "button", label: "Deep board", onPress: { slot } };
        for (let i = 0; i < 14; i++) board = { type: "column", children: [board] };
        await host.setUiTree("board", board);
        return [];
      }|} in
  let budget_runner =
    task (Plugin_host.load_command_plugin ~renderers:[] ~id:budget_id
      ~grants:[Editor_command] ~source:budget_source) |> success in
  let budget_surface () =
    List.find (fun s -> s.Plugin_host.surface_id = "ui-tree-budget-host-probe")
      (Plugin_host.portable_surfaces ()) in
  let rec find_button_slot = function
    | Plugin_ui.Button b -> Some b.on_press
    | Plugin_ui.Column c -> Array.find_map find_button_slot c.children
    | _ -> None in
  let budget_slot =
    match (budget_surface ()).Plugin_host.surface_tree |> Option.to_result ~none:"missing" with
    | Ok tree -> (match find_button_slot tree with Some slot -> slot | None -> failwith "missing deep board button")
    | Error _ -> failwith "deep board tree not stored" in
  let budget_services, budget_reads, budget_writes = Plugin_read_services.capture_editor ~id:budget_id in
  (match task (Plugin_host.invoke_surface_event ~writes:budget_writes
                 ~id:"ui-tree-budget-host-probe" ~slot:budget_slot ~args:(Json.String "oversized")
                 budget_services budget_reads) with
   | Ok _ -> ()
   | Error error -> failwith ("oversized recovery event: " ^ error_name error));
  check "oversized setUiTree keeps host runner alive"
    (Plugin_runner.current budget_runner.Plugin_host.runner
     && Option.is_none (Plugin_runner.last_error budget_runner.Plugin_host.runner)
     && surface_text (budget_surface ()) = Some "recovered");
  (match task (Plugin_host.invoke_surface_event ~writes:budget_writes
                 ~id:"ui-tree-budget-host-probe" ~slot:budget_slot ~args:(Json.String "next")
                 budget_services budget_reads) with
   | Ok _ -> ()
   | Error error -> failwith ("post-recovery event: " ^ error_name error));
  check "subsequent render after oversized setUiTree succeeds"
    (surface_text (budget_surface ()) = Some "alive:next");
  Plugin_host.unload_command_plugin budget_runner;

  let paint_id = success (plugin_id "paint-budget-probe") in
  let paint_source =
    {|export async function run(host) {
        await host.registerSurface({key:"paint", title:"Paint", kind:"pane"});
        const shapes = Array.from({length:2048}, (_,i)=>({type:"circle",cx:i,cy:0,r:2,fill:"#334455"}));
        await host.setUiTree("paint", {type:"canvas",children:[{type:"layer",key:"dots",x:0,y:0,shapes}]});
        return [];
    }|} in
  let paint_runner =
    task (Plugin_host.load_command_plugin ~renderers:[] ~id:paint_id
      ~grants:[Editor_command] ~source:paint_source) |> success in
  check "large layer reaches native plugin surface"
    (List.exists (fun s -> s.Plugin_host.surface_id = "paint-budget-probe" &&
       match s.surface_tree with
       | Some (Plugin_ui.Canvas { children = [| Canvas_layer layer |]; _ }) ->
           Array.length layer.shapes = 2048
       | _ -> false) (Plugin_host.portable_surfaces ()));
  Plugin_host.unload_command_plugin paint_runner;
  print_endline "ui probe ok"

let () = run Sys.argv.(1)
