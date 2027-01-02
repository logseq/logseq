module U = Unicode_samples

open Plugin_ui

let failures = ref []

let check name condition =
  if not condition then failures := name :: !failures

let contains needle haystack =
  let n = String.length needle and h = String.length haystack in
  let rec loop i =
    if i + n > h then false
    else if String.sub haystack i n = needle then true
    else loop (i + 1)
  in
  n = 0 || loop 0

let text_style ?(size = 16.) content color =
  Text { content; style = { size = Some size; weight = Some 300; line_height = Some 20.; color = Some color; mono = false; align = None } }

let test_canvas prefix =
  let canvas layout =
    Canvas
      { children =
          [| Canvas_path
               { key = "edge"; x = 2.; y = 3.;
                 commands = [| Move_to { x = 1.; y = 2. }; Line_to { x = 3.; y = 4. } |];
                 stroke = "#ff0000"; stroke_width = 1.5 }
           ; Canvas_node
               { key = "node"; x = 10.; y = 20.; measure = false;
                 child =
                   Button
                     { label = "node"; on_press = 1; on_navigate = None; navigation_target = false; variant = Ghost; icon = None;
                       children =
                         [| Column
                              { layout; gap = 4; padding = 0; padding_horizontal = None; padding_vertical = None; main = None; cross = None; background = None;
                                border_color = None; border_width = 0; corner_radius = 0;
                                shadow = false;
                                width = None; max_width = None; height = None; width_viewport = None; height_viewport = None; shrink = None;
                                children = [| text_style (prefix ^ "A&B<node>") "#112233" |] } |] } }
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
      check "viewport transform" (contains "translate(14 26)" svg);
      check "scaled stroke" (contains "stroke-width=\"3\"" svg);
      check "scaled text font serialized" (contains "font-size=\"32\"" svg && contains "font-weight=\"300\"" svg);
      check "text escaped" (contains (prefix ^ "A&amp;B&lt;node&gt;") svg);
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
      if !failures <> [] then begin
        prerr_endline svg;
        List.iter (fun failure -> prerr_endline ("FAILED: " ^ failure)) !failures;
        exit 1
      end;
      print_endline "host export svg ok"

let () = List.iter test_canvas [""; (U.chinese ^ U.e_nfd ^ U.woman_technologist_medium); (U.hebrew ^ " " ^ U.devanagari ^ " " ^ U.yosh)]
