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

let layout_and_typography_probe application scheduler =
  let base_column ?(cross = None) ?(width = None) ?(min_width = None) ?(max_width = None)
      ?(height = None) ?(min_height = None) ?(max_height = None)
      ?(grow = None) ?(shrink = None) ?(flex_basis = None) children =
    Plugin_ui.Column
      { layout = None; gap = 4; padding = 8; padding_horizontal = None; padding_vertical = None
      ; main = None; cross; background = None; border_color = None; border_width = 0
      ; corner_radius = 0; shadow = false; width; min_width; max_width; height; min_height
      ; max_height; width_viewport = None; height_viewport = None; grow; shrink; flex_basis
      ; on_press = None; on_context_menu = None; children }
  in
  let base_row ?(cross = None) ?(width = None) ?(min_width = None) ?(max_width = None)
      ?(height = None) ?(min_height = None) ?(max_height = None)
      ?(grow = None) ?(shrink = None) ?(flex_basis = None) children =
    Plugin_ui.Row
      { gap = 4; padding = 6; padding_horizontal = None; padding_vertical = None
      ; main = None; cross; background = None; border_color = None; border_width = 0
      ; corner_radius = 0; shadow = false; width; min_width; max_width; height; min_height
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
  let mk_col ?layout ~on_press ~on_context_menu children =
    Plugin_ui.Column
      { layout; gap = 4; padding = 0; padding_horizontal = None; padding_vertical = None
      ; main = None; cross = None; background = None; border_color = None; border_width = 0
      ; corner_radius = 0; shadow = false; width = None; min_width = None; max_width = None; height = None
      ; min_height = None; max_height = None; width_viewport = None; height_viewport = None
      ; grow = None; shrink = None; flex_basis = None
      ; on_press; on_context_menu; children }
  in
  let mk_row ~on_press ~on_context_menu children =
    Plugin_ui.Row
      { gap = 4; padding = 0; padding_horizontal = None; padding_vertical = None
      ; main = None; cross = None; background = None; border_color = None; border_width = 0
      ; corner_radius = 0; shadow = false; width = None; min_width = None; max_width = None; height = None
      ; min_height = None; max_height = None; width_viewport = None; height_viewport = None
      ; grow = None; shrink = None; flex_basis = None; flex_wrap = false
      ; on_press; on_context_menu; children }
  in
  let tree1 =
    mk_col ~layout:"pair" ~on_press:(Some 10) ~on_context_menu:(Some 11)
      [| mk_row ~on_press:None ~on_context_menu:(Some 12) [| probe_text "row" |] |]
  in
  let tree2 =
    mk_col ~layout:"pair" ~on_press:(Some 20) ~on_context_menu:(Some 21)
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

let run path =
  let scheduler, application = start_graph () in
  container_events_probe application scheduler;
  canvas_reconcile_probe application scheduler;
  plugin_viewport_probe application scheduler;
  wheel_registration_probe application scheduler;
  wheel_delivery_probe application scheduler;
  wheel_zoom_probe application scheduler;
  math_render_probe application scheduler;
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
             | Plugin_ui.Canvas_path _ -> false)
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
          | Plugin_ui.Canvas_node _ -> false) (Array.to_list canvas.children))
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
        | Text _ | Text_input _ | Checkbox _ | Link _ | Image _ | Media _ | Math _ | Circle _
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
  print_endline "ui probe ok"

let () = run Sys.argv.(1)
