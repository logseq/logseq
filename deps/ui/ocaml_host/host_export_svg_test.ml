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
      check "viewport transform" (contains "translate(14 26)" svg);
      check "scaled stroke" (contains "stroke-width=\"3\"" svg);
      check "scaled text font serialized" (contains "font-size=\"32\"" svg && contains "font-weight=\"300\"" svg);
      check "text escaped" (contains (prefix ^ "A&amp;B&lt;node&gt;") svg);
      check "date picker value serialized" (contains ">2026-04-15</text>" svg);
      check "date picker datetime placeholder serialized" (contains ">YYYY-MM-DDTHH:mm</text>" svg);
      check "svg clipped to viewport" (contains "clip-path=\"url(#viewport)\"" svg);
      if !failures <> [] then begin
        prerr_endline svg;
        List.iter (fun failure -> prerr_endline ("FAILED: " ^ failure)) !failures;
        exit 1
      end;
      print_endline "host export svg ok"

let () = List.iter test_canvas [""; (U.chinese ^ U.e_nfd ^ U.woman_technologist_medium); (U.hebrew ^ " " ^ U.devanagari ^ " " ^ U.yosh)]
