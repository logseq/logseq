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
                                width = None; min_width = Some 500; max_width = None; height = None; min_height = Some 300; max_height = None;
                                width_viewport = None; height_viewport = None; grow = None; shrink = None; flex_basis = None;
                                children =
                                  [| text_style (prefix ^ "A&B<node>") "#112233"
                                   ; text_style ~strikethrough:true "struck" "#112233"
                                   ; Rich_text
                                       { runs =
                                           [| Inline_text { text = "done"; bold = false; italic = false; strikethrough = true; background = None } |] } |] } |] } }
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
      check "text strikethrough serialized" (contains "text-decoration=\"line-through\"" svg);
      check "rich text strikethrough serialized" (contains "<tspan text-decoration=\"line-through\">done</tspan>" svg);
      check "column scaled min dimensions reflected in container box"
        (contains "width=\"1000\" height=\"600\" fill=\"#eeeeee\"" svg);
      check "svg clipped to viewport" (contains "clip-path=\"url(#viewport)\"" svg);
      if !failures <> [] then begin
        prerr_endline svg;
        List.iter (fun failure -> prerr_endline ("FAILED: " ^ failure)) !failures;
        exit 1
      end;
      print_endline "host export svg ok"

let mk_column ?(gap = 0) ?(padding = 0) ?width ?min_width ?max_width ?height ?min_height ?max_height
    ?background children =
  Column
    { layout = None; gap; padding; padding_horizontal = None; padding_vertical = None
    ; main = None; cross = None; background; border_color = None; border_width = 0
    ; corner_radius = 0; shadow = false; width; min_width; max_width; height; min_height
    ; max_height; width_viewport = None; height_viewport = None; grow = None; shrink = None
    ; flex_basis = None; children }

let mk_row ?(gap = 0) ?(padding = 0) ?width ?min_width ?max_width ?height ?min_height ?max_height
    ?background children =
  Row
    { gap; padding; padding_horizontal = None; padding_vertical = None
    ; main = None; cross = None; background; border_color = None; border_width = 0
    ; corner_radius = 0; shadow = false; width; min_width; max_width; height; min_height
    ; max_height; width_viewport = None; height_viewport = None; grow = None; shrink = None
    ; flex_basis = None; flex_wrap = false; children }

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

let index_of needle haystack =
  let n = String.length needle and h = String.length haystack in
  let rec loop i =
    if i + n > h then None
    else if String.sub haystack i n = needle then Some i
    else loop (i + 1)
  in
  if n = 0 then Some 0 else loop 0

let test_constrained_stacks () =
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
  test_constrained_stacks ()
