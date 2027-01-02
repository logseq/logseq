module U = Unicode_samples

open Plugin_ui

let failures = ref []

let check name condition =
  if not condition then failures := name :: !failures

let index_of needle haystack =
  let n = String.length needle and h = String.length haystack in
  let rec loop i =
    if i + n > h then None
    else if String.sub haystack i n = needle then Some i
    else loop (i + 1)
  in
  if n = 0 then Some 0 else loop 0

let contains needle haystack = Option.is_some (index_of needle haystack)

let text_style ?(size = 16.) ?(strikethrough = false) content color =
  Text
    { content
    ; style =
        { size = Some size; weight = Some 300; line_height = Some 20.; color = Some color
        ; mono = false; align = None; strikethrough; max_lines = None; white_space = None
        ; ellipsis = false } }

let test_canvas prefix =
  let canvas layout =
    Canvas
      { children =
          [| Canvas_path
               { key = "edge"; x = 2.; y = 3.;
                 commands = [| Move_to { x = 1.; y = 2. }; Line_to { x = 3.; y = 4. } |];
                 stroke = "#ff0000"; stroke_width = 1.5 }
           ; Canvas_layer
               { key = "shapes"; x = 5.; y = 6.;
                 shapes =
                   [| Shape_circle { cx = 10.; cy = 12.; r = 4.; fill = Some "#00ff00"; stroke = Some "#111111"; stroke_width = 1. }
                    ; Shape_rect { x = 1.; y = 2.; width = 20.; height = 10.; radius = 3.; fill = Some "#abcdef"; stroke = Some "#222222"; stroke_width = 1. }
                    ; Shape_rect { x = 30.; y = 2.; width = 10.; height = 8.; radius = 0.; fill = None; stroke = Some "#333333"; stroke_width = 1.5 }
                    ; Shape_line { x1 = 0.; y1 = 0.; x2 = 15.; y2 = 25.; stroke = "#0000ff"; stroke_width = 2. }
                    ; Shape_path
                        { commands = [| Move_to { x = 2.; y = 3. }; Line_to { x = 8.; y = 3. }; Line_to { x = 5.; y = 9. }; Close |]
                        ; fill = Some "#fedcba"; stroke = Some "#444444"; stroke_width = 1. } |] }
           ; Canvas_node
               { key = "node"; x = 10.; y = 20.; measure = false;
                 child =
                   Button
                     { label = "node"; on_press = 1; on_navigate = None; navigation_target = false; variant = Ghost; icon = None;
                       children =
                         [| Column
                              { layout; gap = 4; padding = 0; padding_horizontal = None; padding_vertical = None; main = None; cross = Some "stretch"; background = Some "#eeeeee";
                                border_color = None; border_width = 0; corner_radius = 0;
                                shadow = false;
                                hover_background = None; hover_border_color = None; hover_opacity = None;
                                pressed_background = None; pressed_opacity = None; cursor = None;
                                width = None; min_width = Some 500; max_width = None; height = None; min_height = Some 300; max_height = None;
                                width_viewport = None; height_viewport = None; grow = None; shrink = None; flex_basis = None;
                                on_press = None; on_context_menu = None;
                                children =
                                  [| Keyed { key = "title"; child = text_style (prefix ^ "A&B<node>") "#112233" }
                                   ; text_style ~strikethrough:true "struck" "#112233"
                                   ; Rich_text
                                       { runs =
                                           [| Inline_text { text = "done"; bold = false; italic = false; strikethrough = true; background = None } |] } |] } |] } }
           ; Canvas_node
               { key = "picker-set"; x = 120.; y = 20.; measure = false;
                 child =
                   Date_picker
                     { value = Some "2026-04-15"; include_time = false;
                       on_pick = 2; on_clear = Some 3 } }
           ; Canvas_node
               { key = "picker-unset"; x = 120.; y = 400.; measure = false;
                 child =
                   Date_picker
                     { value = None; include_time = true;
                       on_pick = 4; on_clear = None } }
           |];
        background = Some "#445566"; offset_x = 10.; offset_y = 20.; scale = 2.;
        pan_enabled = false; zoom_enabled = false; cursor = None; on_pointer = None; on_wheel = None; on_viewport = None; on_measure = None }
  in
  check "SVG rejects unavailable measured child frames"
    (Host_export_svg.render ~width:100. ~height:80. (canvas (Some "pair")) = None);
  let canvas = canvas None in
  let tree = Overlay { alignment = Center; children = [| Scroll { child = canvas; viewport = None; orientation = Plugin_ui.Scroll_vertical } |] } in
  match Host_export_svg.render ~width:100. ~height:80. tree with
  | None ->
      check "nested canvas serializes" false
  | Some svg ->
      check "svg viewport" (contains "<svg" svg && contains "width=\"100\"" svg && contains "height=\"80\"" svg);
      check "canvas background" (contains "fill=\"#445566\"" svg);
      check "typed path serialized" (contains "<path" svg && contains "M2 4 L6 8" svg);
      check "layer group transform" (contains "<g transform=\"translate(20 32)\">" svg);
      check "layer circle serialized"
        (contains "<circle cx=\"20\" cy=\"24\" r=\"8\" fill=\"#00ff00\" stroke=\"#111111\" stroke-width=\"2\"" svg);
      check "layer rounded rect serialized"
        (contains "<rect x=\"2\" y=\"4\" width=\"40\" height=\"20\" rx=\"6\" fill=\"#abcdef\" stroke=\"#222222\" stroke-width=\"2\"" svg);
      check "layer crisp stroked rect serialized"
        (contains "<rect x=\"60\" y=\"4\" width=\"20\" height=\"16\" fill=\"none\" stroke=\"#333333\" stroke-width=\"3\"/>" svg);
      check "layer line serialized"
        (contains "<line x1=\"0\" y1=\"0\" x2=\"30\" y2=\"50\" stroke=\"#0000ff\" stroke-width=\"4\" stroke-linecap=\"round\"/>" svg);
      check "layer closed filled path serialized"
        (contains "<path d=\"M4 6 L16 6 L10 18 Z\" fill=\"#fedcba\" stroke=\"#444444\" stroke-width=\"2\"" svg);
      check "viewport transform" (contains "translate(14 26)" svg);
      check "scaled stroke" (contains "stroke-width=\"3\"" svg);
      check "scaled text font serialized" (contains "font-size=\"32\"" svg && contains "font-weight=\"300\"" svg);
      check "text escaped" (contains (prefix ^ "A&amp;B&lt;node&gt;") svg);
      check "date picker value serialized" (contains ">2026-04-15</text>" svg);
      check "date picker datetime placeholder serialized" (contains ">YYYY-MM-DDTHH:mm</text>" svg);
      check "text strikethrough serialized" (contains "text-decoration=\"line-through\"" svg);
      check "rich text strikethrough serialized" (contains "<tspan text-decoration=\"line-through\">done</tspan>" svg);
      check "column scaled min dimensions reflected in container box"
        (contains "width=\"1000\" height=\"600\" fill=\"#eeeeee\"" svg);
      check "svg clipped to viewport" (contains "clip-path=\"url(#viewport)\"" svg);
      (* Select, Popover, and Split SVG export coverage *)
      let controls_canvas =
        Canvas
          { children =
              [| Canvas_node
                   { key = "select"; x = 0.; y = 0.; measure = false;
                     child =
                       Select
                         { value = Some "high"; placeholder = "Priority"; label = Some "Priority";
                           disabled = false;
                           options =
                             [| { opt_value = "low"; opt_label = "Low"; opt_icon = None; opt_disabled = false }
                              ; { opt_value = "high"; opt_label = prefix ^ "High"; opt_icon = Some "flag"; opt_disabled = false } |];
                           on_change = 1 } }
               ; Canvas_node
                   { key = "popover-open"; x = 0.; y = 40.; measure = false;
                     child =
                       Popover
                         { open_ = true; side = Popover_below; align = Popover_start; offset = 4.;
                           trigger = text_style (prefix ^ "Trigger") "#112233";
                           content = text_style (prefix ^ "PopupBody") "#445566";
                           on_dismiss = 2 } }
               ; Canvas_node
                   { key = "popover-closed"; x = 0.; y = 90.; measure = false;
                     child =
                       Popover
                         { open_ = false; side = Popover_above; align = Popover_end; offset = 6.;
                           trigger = text_style "ClosedTrigger" "#112233";
                           content = text_style "HiddenBody" "#445566";
                           on_dismiss = 3 } }
               ; Canvas_node
                   { key = "split"; x = 0.; y = 130.; measure = false;
                     child =
                       Split
                         { sizing = Split_first_width 120; gap = 6; label = Some "Details";
                           first = text_style (prefix ^ "LeftPane") "#112233";
                           second = text_style (prefix ^ "RightPane") "#223344";
                           on_resize = None } }
               |];
            background = None; offset_x = 0.; offset_y = 0.; scale = 1.;
            pan_enabled = false; zoom_enabled = false; cursor = None;
            on_pointer = None; on_wheel = None; on_viewport = None; on_measure = None }
      in
      let wrapped =
        Split
          { sizing = Split_fraction 0.3; gap = 4; label = None;
            first = text_style "Sidebar" "#112233";
            second =
              Popover
                { open_ = false; side = Popover_below; align = Popover_start; offset = 4.;
                  trigger = controls_canvas;
                  content = text_style "Ignored" "#112233";
                  on_dismiss = 4 };
            on_resize = None }
      in
      (match Host_export_svg.render ~width:400. ~height:300. wrapped with
       | None -> check "canvas inside split+popover serializes" false
       | Some controls_svg ->
           check "select renders selected option label" (contains (prefix ^ "High") controls_svg);
           check "open popover renders trigger and body"
             (contains (prefix ^ "Trigger") controls_svg && contains (prefix ^ "PopupBody") controls_svg);
           check "closed popover omits hidden content"
             (contains "ClosedTrigger" controls_svg && not (contains "HiddenBody" controls_svg));
           check "split renders both panes"
             (contains (prefix ^ "LeftPane") controls_svg && contains (prefix ^ "RightPane") controls_svg));
      (* Regression 1: find_canvas skips canvases inside closed popovers *)
      let marker_canvas marker =
        Canvas
          { children =
              [| Canvas_node { key = "m"; x = 0.; y = 0.; measure = false; child = text_style marker "#112233" } |];
            background = None; offset_x = 0.; offset_y = 0.; scale = 1.;
            pan_enabled = false; zoom_enabled = false; cursor = None;
            on_pointer = None; on_wheel = None; on_viewport = None; on_measure = None }
      in
      let hidden_then_visible =
        Column
          { layout = None; gap = 0; padding = 0; padding_horizontal = None; padding_vertical = None;
            main = None; cross = None; background = None; border_color = None;
            border_width = 0; corner_radius = 0; shadow = false; on_press = None; on_context_menu = None;
            hover_background = None; hover_border_color = None; hover_opacity = None;
            pressed_background = None; pressed_opacity = None; cursor = None;
            width = None; min_width = None; max_width = None; height = None; min_height = None; max_height = None;
            width_viewport = None; height_viewport = None; grow = None; shrink = None; flex_basis = None;
            children =
              [| Popover
                   { open_ = false; side = Popover_below; align = Popover_start; offset = 4.;
                     trigger = text_style "ClosedHost" "#112233";
                     content = marker_canvas (prefix ^ "HiddenCanvas");
                     on_dismiss = 5 }
               ; marker_canvas (prefix ^ "VisibleCanvas") |] }
      in
      (match Host_export_svg.render ~width:200. ~height:120. hidden_then_visible with
       | None -> check "visible canvas after closed popover exports" false
       | Some svg ->
           check "closed popover canvas is skipped in favor of visible canvas"
             (contains (prefix ^ "VisibleCanvas") svg && not (contains (prefix ^ "HiddenCanvas") svg)));
      let only_closed_canvas =
        Popover
          { open_ = false; side = Popover_below; align = Popover_start; offset = 4.;
            trigger = text_style "ClosedOnly" "#112233";
            content = marker_canvas (prefix ^ "OnlyHidden");
            on_dismiss = 6 }
      in
      check "canvas solely inside closed popover is not exported"
        (Host_export_svg.render ~width:200. ~height:120. only_closed_canvas = None);
      let open_popover_canvas =
        Popover
          { open_ = true; side = Popover_below; align = Popover_start; offset = 4.;
            trigger = text_style "OpenHost" "#112233";
            content = marker_canvas (prefix ^ "OpenCanvas");
            on_dismiss = 7 }
      in
      (match Host_export_svg.render ~width:200. ~height:120. open_popover_canvas with
       | None -> check "canvas inside open popover exports" false
       | Some svg -> check "open popover canvas content exported" (contains (prefix ^ "OpenCanvas") svg));
      (* Regression 4: split panes constrain layout width and clip paint to allocated rectangles *)
      let clipped_split_canvas =
        let wide_first =
          Column
            { layout = None; gap = 0; padding = 0; padding_horizontal = None; padding_vertical = None;
              main = None; cross = None; background = Some "#eeeeee"; border_color = None;
              border_width = 0; corner_radius = 0; shadow = false; on_press = None; on_context_menu = None;
              hover_background = None; hover_border_color = None; hover_opacity = None;
              pressed_background = None; pressed_opacity = None; cursor = None;
              width = None; min_width = None; max_width = None; height = None; min_height = None; max_height = None; width_viewport = None; height_viewport = None; grow = None; flex_basis = None;
              shrink = None;
              children = [| text_style "VeryLongFirstPaneLabelThatExceedsAllocatedSplitWidth" "#112233" |] }
        in
        let nested_split =
          Split
            { sizing = Split_first_width 120; gap = 4; label = None;
              first =
                Split
                  { sizing = Split_fraction 0.5; gap = 4; label = None;
                    first = text_style "NestedA" "#112233";
                    second = text_style "NestedB" "#223344";
                    on_resize = None };
              second = text_style "OuterRight" "#334455";
              on_resize = None }
        in
        Canvas
          { children =
              [| Canvas_node
                   { key = "overflow-split"; x = 0.; y = 0.; measure = false;
                     child =
                       Split
                         { sizing = Split_first_width 100; gap = 4; label = None;
                           first = wide_first;
                           second = text_style "ShortRight" "#223344";
                           on_resize = None } }
               ; Canvas_node { key = "nested-split"; x = 0.; y = 40.; measure = false; child = nested_split } |];
            background = None; offset_x = 0.; offset_y = 0.; scale = 1.;
            pan_enabled = false; zoom_enabled = false; cursor = None;
            on_pointer = None; on_wheel = None; on_viewport = None; on_measure = None }
      in
      (match Host_export_svg.render ~width:400. ~height:200. clipped_split_canvas with
       | None -> check "clipped split canvas exports" false
       | Some split_svg ->
           check "first pane clip path bounds width to 100"
             (contains "<clipPath id=\"clip-1\"><rect x=\"0\" y=\"0\" width=\"100\"" split_svg);
           check "second pane clip path starts after first pane and gap (104)"
             (contains "<clipPath id=\"clip-2\"><rect x=\"104\" y=\"0\"" split_svg);
           check "first pane column box width is constrained to 100"
             (contains "<g clip-path=\"url(#clip-1)\"><rect x=\"0\" y=\"0\" width=\"100\"" split_svg
              && contains "fill=\"#eeeeee\"" split_svg);
           check "second pane is wrapped in its own clip group"
             (contains "<g clip-path=\"url(#clip-2)\"><text x=\"104\"" split_svg);
           check "nested split inside 120px pane splits remaining 116px into two 58px clips"
             (contains "<clipPath id=\"clip-4\"><rect x=\"0\" y=\"40\" width=\"58\"" split_svg
              && contains "<clipPath id=\"clip-5\"><rect x=\"62\" y=\"40\" width=\"58\"" split_svg));
      (* Regression 5: open popovers paint as overlays after later siblings inside viewport clip *)
      let overlay_order_canvas =
        Canvas
          { children =
              [| Canvas_node
                   { key = "col"; x = 0.; y = 0.; measure = false;
                     child =
                       Column
                         { layout = None; gap = 4; padding = 0; padding_horizontal = None; padding_vertical = None;
                           main = None; cross = None; background = None; border_color = None;
                           border_width = 0; corner_radius = 0; shadow = false; on_press = None; on_context_menu = None;
                           hover_background = None; hover_border_color = None; hover_opacity = None;
                           pressed_background = None; pressed_opacity = None; cursor = None;
                           width = None; min_width = None; max_width = None; height = None; min_height = None; max_height = None; width_viewport = None; height_viewport = None; grow = None; flex_basis = None;
                           shrink = None;
                           children =
                             [| Popover
                                  { open_ = true; side = Popover_below; align = Popover_start; offset = 4.;
                                    trigger = text_style (prefix ^ "PopTrigger") "#112233";
                                    content =
                                      Popover
                                        { open_ = true; side = Popover_right; align = Popover_start; offset = 4.;
                                          trigger = text_style (prefix ^ "OuterCard") "#445566";
                                          content = text_style (prefix ^ "NestedCard") "#778899";
                                          on_dismiss = 9 };
                                    on_dismiss = 8 }
                              ; Button
                                  { label = prefix ^ "LaterButton"; on_press = 10; on_navigate = None;
                                    navigation_target = false; variant = Primary; icon = None;
                                    children = [||] } |] } } |];
            background = None; offset_x = 0.; offset_y = 0.; scale = 1.;
            pan_enabled = false; zoom_enabled = false; cursor = None;
            on_pointer = None; on_wheel = None; on_viewport = None; on_measure = None }
      in
      (match Host_export_svg.render ~width:400. ~height:300. overlay_order_canvas with
       | None -> check "overlay order canvas exports" false
       | Some order_svg ->
           let idx s = index_of s order_svg in
           let ordered =
             match idx (prefix ^ "PopTrigger"), idx (prefix ^ "LaterButton"),
                   idx (prefix ^ "OuterCard"), idx (prefix ^ "NestedCard"), idx "</g>\n</svg>" with
             | Some t, Some b, Some o, Some n, Some e -> t < b && b < o && o < n && n < e
             | _ -> false
           in
           check "open popover and nested popover render above later sibling inside viewport clip" ordered);
      if !failures <> [] then begin
        prerr_endline svg;
        List.iter (fun failure -> prerr_endline ("FAILED: " ^ failure)) !failures;
        exit 1
      end;
      print_endline "host export svg ok"

let install_theme mode accent =
  let snapshot = Ui_theme.snapshot mode in
  Theme_vars.install_snapshot
    (Theme_vars.J.to_string
       (`Assoc
         [ "mode", `String (if mode = Ui_theme.Dark then "dark" else "light")
         ; "vars", `Assoc (List.map (fun (k, v) -> k, `String v) snapshot.vars)
         ]));
  Theme_vars.set_dark (mode = Ui_theme.Dark);
  Theme_vars.set_accent accent

let hex_of_scene (c : Lui_scene.color) =
  Printf.sprintf "#%02x%02x%02x" c.r c.g c.b

let test_semantic_tokens () =
  List.iter
    (fun mode ->
      let mode_name = if mode = Ui_theme.Dark then "dark" else "light" in
      List.iter
        (fun accent ->
          install_theme mode accent;
          List.iter
            (fun token ->
              let var_ref = Ui_theme.semantic_color_var token in
              check
                (Printf.sprintf "Ui_theme.semantic_color_var %s/%s/%s" mode_name accent token)
                (var_ref = Some ("var(--lui-" ^ token ^ ")"));
              let resolved = Theme_vars.color_of token in
              check
                (Printf.sprintf "Theme_vars.color_of resolves %s/%s/%s" mode_name accent token)
                (Option.is_some resolved);
              check
                (Printf.sprintf "Theme_vars.color_of matches --lui- %s/%s/%s" mode_name accent token)
                (resolved = Theme_vars.color_of ("var(--lui-" ^ token ^ ")"));
              check
                (Printf.sprintf "Theme_vars.color_of matches --color- %s/%s/%s" mode_name accent token)
                (resolved = Theme_vars.color_of ("var(--color-" ^ token ^ ")")))
            Plugin_ui.semantic_colors;
          check
            (Printf.sprintf "Theme_vars.color_of resolves transparent %s/%s" mode_name accent)
            (Theme_vars.color_of "transparent" = Some (Lui_scene.color 0 0 0 0)))
        [ "none"; "logseq"; "orange"; "blue" ])
    [ Ui_theme.Light; Ui_theme.Dark ];
  install_theme Ui_theme.Dark "logseq";
  let semantic_canvas =
    Canvas
      { children =
          [| Canvas_path
               { key = "edge"; x = 0.; y = 0.;
                 commands = [| Move_to { x = 0.; y = 0. }; Line_to { x = 10.; y = 10. } |];
                 stroke = "info"; stroke_width = 2. }
           ; Canvas_node
               { key = "card"; x = 4.; y = 4.; measure = false;
                 child =
                   Column
                     { layout = None; gap = 4; padding = 6; padding_horizontal = None;
                       padding_vertical = None; main = None; cross = None;
                       background = Some "popover"; border_color = Some "border";
                       border_width = 1; corner_radius = 4; shadow = false; on_press = None; on_context_menu = None;
                       hover_background = None; hover_border_color = None; hover_opacity = None;
                       pressed_background = None; pressed_opacity = None; cursor = None;
                       width = None; min_width = None; max_width = None; height = None; min_height = None; max_height = None; grow = None; flex_basis = None;
                       width_viewport = None; height_viewport = None; shrink = None;
                       children =
                         [| text_style "Popover" "popover-foreground"
                          ; Circle { diameter = 12; fill = "muted"; stroke = Some "surface-raised"; stroke_width = 1. }
                         |] } }
          |];
        background = Some "surface"; offset_x = 0.; offset_y = 0.; scale = 1.;
        pan_enabled = false; zoom_enabled = false; cursor = None;
        on_pointer = None; on_wheel = None; on_viewport = None; on_measure = None }
  in
  (match Host_export_svg.render ~width:120. ~height:90. semantic_canvas with
   | None -> check "semantic canvas serializes" false
   | Some svg ->
       let expect_hex label token attr_name =
         let c = Option.get (Theme_vars.color_of token) in
         check label (contains (Printf.sprintf "%s=\"%s\"" attr_name (hex_of_scene c)) svg)
       in
       expect_hex "svg resolves surface background" "surface" "fill";
       expect_hex "svg resolves popover fill" "popover" "fill";
       expect_hex "svg resolves border stroke" "border" "stroke";
       expect_hex "svg resolves popover-foreground text" "popover-foreground" "fill";
       expect_hex "svg resolves info path stroke" "info" "stroke";
       expect_hex "svg resolves muted circle fill" "muted" "fill";
       expect_hex "svg resolves surface-raised circle stroke" "surface-raised" "stroke");
  (* Portable theme with translucent raised & elevated surfaces preserves alpha
     through Theme_vars.color_of and SVG export while keeping HSL channel slash
     alpha working for callers like scrim and secondary buttons. *)
  let translucent_doc =
    Json.Object
      [ "specVersion", Json.Number 1.
      ; "appearance", Json.String "adaptive"
      ; "shared", Json.Object
          [ "colors", Json.Object
              [ "surface", Json.Object
                  [ "canvas", Json.String "#00000000"
                  ; "raised", Json.String "#22334480"
                  ; "elevated", Json.String "#11223399"
                  ]
              ]
          ]
      ]
  in
  let validated =
    match Theme_document.validate translucent_doc with
    | Ok doc -> doc
    | Error err -> failwith ("translucent portable theme rejected: " ^ Theme_document.error_name err)
  in
  let compiled =
    match Theme_compile.compile validated with
    | Ok res -> res
    | Error err -> failwith ("translucent portable theme compile failed: " ^ Theme_compile.error_name err)
  in
  let install_compiled mode (snap : Ui_theme.snapshot) =
    let palette = Ui_theme.css_palette mode ~accent:"logseq" in
    let resolved =
      Ui_theme_vars.resolve_layers ~root:palette.root ~body:palette.body
        ~application:palette.application ~overrides:(snap.vars @ snap.palette_overrides)
    in
    let vars = Hashtbl.fold (fun k v acc -> (k, `String v) :: acc) resolved [] in
    Theme_vars.install_snapshot
      (Theme_vars.J.to_string
         (`Assoc
           [ "mode", `String (if mode = Ui_theme.Dark then "dark" else "light")
           ; "vars", `Assoc vars
           ]));
    Theme_vars.set_dark (mode = Ui_theme.Dark)
  in
  install_compiled Ui_theme.Dark compiled.dark_snapshot;
  check "portable theme surface keeps raised RGBA alpha"
    (Theme_vars.color_of "surface" = Some (Lui_scene.color 0x22 0x33 0x44 0x80));
  check "portable theme secondary keeps raised RGBA alpha"
    (Theme_vars.color_of "secondary" = Some (Lui_scene.color 0x22 0x33 0x44 0x80));
  check "portable theme popover keeps elevated RGBA alpha"
    (Theme_vars.color_of "popover" = Some (Lui_scene.color 0x11 0x22 0x33 0x99));
  check "portable theme background keeps transparent canvas alpha"
    (Theme_vars.color_of "background" = Some (Lui_scene.color 0 0 0 0));
  check "portable theme keeps HSL channels for slash-alpha callers"
    (match Theme_vars.color_of "hsl(var(--secondary) / 0.7)", Theme_vars.color_of "scrim" with
     | Some sec, Some scrim -> sec.a > 170 && sec.a < 185 && scrim.a > 220
     | _ -> false);
  (match Host_export_svg.render ~width:120. ~height:90. semantic_canvas with
   | None -> check "translucent semantic canvas serializes" false
   | Some svg ->
       check "svg preserves translucent surface fill-opacity"
         (contains "fill=\"#223344\" fill-opacity=\"0.502\"" svg);
       check "svg preserves translucent popover fill-opacity"
         (contains "fill=\"#112233\" fill-opacity=\"0.6\"" svg));
  install_theme Ui_theme.Light "logseq";
  if !failures <> [] then begin
    List.iter (fun failure -> prerr_endline ("FAILED: " ^ failure)) !failures;
    exit 1
  end;
  print_endline "host export svg semantic tokens ok"

let mk_column ?(gap = 0) ?(padding = 0) ?width ?min_width ?max_width ?height ?min_height ?max_height
    ?background children =
  Column
    { layout = None; gap; padding; padding_horizontal = None; padding_vertical = None
    ; main = None; cross = None; background; border_color = None; border_width = 0
    ; corner_radius = 0; shadow = false
    ; hover_background = None; hover_border_color = None; hover_opacity = None
    ; pressed_background = None; pressed_opacity = None; cursor = None
    ; width; min_width; max_width; height; min_height
    ; max_height; width_viewport = None; height_viewport = None; grow = None; shrink = None
    ; flex_basis = None; on_press = None; on_context_menu = None; children }

let mk_row ?(gap = 0) ?(padding = 0) ?width ?min_width ?max_width ?height ?min_height ?max_height
    ?background children =
  Row
    { gap; padding; padding_horizontal = None; padding_vertical = None
    ; main = None; cross = None; background; border_color = None; border_width = 0
    ; corner_radius = 0; shadow = false
    ; hover_background = None; hover_border_color = None; hover_opacity = None
    ; pressed_background = None; pressed_opacity = None; cursor = None
    ; width; min_width; max_width; height; min_height
    ; max_height; width_viewport = None; height_viewport = None; grow = None; shrink = None
    ; flex_basis = None; flex_wrap = false; on_press = None; on_context_menu = None; children }

let label_line ?(size = 14.) ?(line_height = 24.) content =
  Text
    { content
    ; style =
        { size = Some size; weight = None; line_height = Some line_height; color = Some "#112233"
        ; mono = false; align = None; strikethrough = false; max_lines = None; white_space = None
        ; ellipsis = false } }

let wrap_canvas child =
  Canvas
    { children = [| Canvas_node { key = "root"; x = 0.; y = 0.; measure = false; child } |]
    ; background = Some "#ffffff"; offset_x = 0.; offset_y = 0.; scale = 1.
    ; pan_enabled = false; zoom_enabled = false; cursor = None; on_pointer = None
    ; on_wheel = None; on_viewport = None; on_measure = None }

let test_constrained_stacks () =
  let dot = Circle { diameter = 20; fill = "#112233"; stroke = None; stroke_width = 0. } in
  let split =
    Split { sizing = Split_fraction 0.5; gap = 4; label = None;
            first = dot; second = dot; on_resize = None }
  in
  let wide = wrap_canvas (mk_column ~width:400 [| split |]) in
  (match Host_export_svg.render ~width:400. ~height:100. wide with
   | None -> check "split in a wide column renders" false
   | Some svg ->
       check "fractional panes share the column width after subtracting the gap"
         (contains "<rect x=\"0\" y=\"0\" width=\"198\"" svg
          && contains "<rect x=\"202\" y=\"0\" width=\"198\"" svg));
  (* 1. Nested maxHeight-capped column followed by a sibling: overflowing second
        label must not overlap the sibling at y=24. *)
  let capped_col_tree =
    wrap_canvas
      (mk_column
         [| mk_column ~max_height:24 [| label_line "First"; label_line "Second" |]
          ; label_line "Sibling" |])
  in
  (match Host_export_svg.render ~width:200. ~height:120. capped_col_tree with
   | None -> check "capped nested column renders" false
   | Some svg ->
       check "capped column emits clipPath in defs"
         (contains "<clipPath id=\"clip-1\"><rect x=\"0\" y=\"0\"" svg
          && contains "height=\"24\"/></clipPath>" svg);
       check "capped column wraps visible child in clip group"
         (contains "<g clip-path=\"url(#clip-1)\">" svg && contains ">First</text></g>" svg);
       check "capped column omits child past clip bottom so it cannot share sibling baseline"
         (not (contains "Second" svg));
       check "sibling after capped column renders outside clip group at y=24 baseline"
         (contains "y=\"40.2\"" svg && contains ">Sibling</text>" svg
          && match index_of "</g>" svg, index_of ">Sibling</text>" svg with
             | Some close_g, Some sib -> sib > close_g
             | _ -> false));
  (* 2. Partially visible child inside maxHeight=30 column is clipped cleanly
        while the following sibling renders outside the clip at y=30. *)
  let partial_col_tree =
    wrap_canvas
      (mk_column
         [| mk_column ~max_height:30 [| label_line "Top"; label_line "Partial" |]
          ; label_line "After" |])
  in
  (match Host_export_svg.render ~width:200. ~height:120. partial_col_tree with
   | None -> check "partially clipped column renders" false
   | Some svg ->
       check "partial column clips to height 30"
         (contains "<clipPath id=\"clip-1\"><rect x=\"0\" y=\"0\"" svg
          && contains "height=\"30\"/></clipPath>" svg);
       check "partial child renders inside clip group and sibling renders after it"
         (match index_of "<g clip-path=\"url(#clip-1)\">" svg,
                index_of ">Partial</text>" svg,
                index_of "</g>" svg,
                index_of ">After</text>" svg with
          | Some open_g, Some partial, Some close_g, Some after ->
              open_g < partial && partial < close_g && close_g < after
          | _ -> false);
       check "sibling after height-30 column starts at y=30 baseline"
         (contains "y=\"46.2\"" svg));
  (* 3. Nested width-constrained row followed by a sibling in an outer row:
        first child clips to width=40, second child past x=40 is skipped, and
        sibling starts at x=40 outside the clip group. *)
  let capped_row_tree =
    wrap_canvas
      (mk_row
         [| mk_row ~max_width:40 [| label_line "WideLabelText"; label_line "HiddenCell" |]
          ; label_line "NextCol" |])
  in
  (match Host_export_svg.render ~width:200. ~height:120. capped_row_tree with
   | None -> check "capped nested row renders" false
   | Some svg ->
       check "capped row emits width-40 clipPath"
         (contains "<clipPath id=\"clip-1\"><rect x=\"0\" y=\"0\" width=\"40\"" svg);
       check "capped row clips wide child and skips child starting past clip right"
         (contains "<g clip-path=\"url(#clip-1)\">" svg
          && contains ">WideLabelText</text></g>" svg
          && not (contains "HiddenCell" svg));
       check "sibling after capped row starts at x=40 outside clip group"
         (contains "x=\"40\"" svg
          && match index_of "</g>" svg, index_of ">NextCol</text>" svg with
             | Some close_g, Some next_col -> next_col > close_g
             | _ -> false));
  (* 4. Zero-height capped column paints no overflowing children while its
        sibling renders at y=0. *)
  let zero_col_tree =
    wrap_canvas
      (mk_column
         [| mk_column ~max_height:0 [| label_line "Invisible" |]
          ; label_line "Visible" |])
  in
  (match Host_export_svg.render ~width:200. ~height:120. zero_col_tree with
   | None -> check "zero-height column renders" false
   | Some svg ->
       check "zero-height column omits overflowing child" (not (contains "Invisible" svg));
       check "sibling after zero-height column renders at y=0 baseline"
         (contains "y=\"16.2\"" svg && contains ">Visible</text>" svg));
  if !failures <> [] then begin
    List.iter (fun failure -> prerr_endline ("FAILED: " ^ failure)) !failures;
    exit 1
  end;
  print_endline "host export svg constrained stacks ok"

let () =
  List.iter test_canvas [""; (U.chinese ^ U.e_nfd ^ U.woman_technologist_medium); (U.hebrew ^ " " ^ U.devanagari ^ " " ^ U.yosh)];
  test_constrained_stacks ();
  test_semantic_tokens ()
