(* Declarative-plugin-canvas SVG export.

   PNG export necessarily repaints the retained host tree. SVG export instead
   starts from the plugin's typed UI tree, where connector ink is already
   vector geometry. The serializer deliberately covers the portable canvas
   vocabulary rather than trying to invert scene glyph bitmaps.

   Fidelity contract: positioned canvas children, paths, circles, container
   boxes, text content/font size/weight/family/color, opacity and image
   references are represented as SVG. Text is shaped by the SVG viewer, not
   by the host text engine, so glyph advances, wrapping, fallback fonts and
   complex-script shaping can differ from the PNG. KaTeX math and host-native
   control chrome are approximations; asset: image references remain textual
   references rather than embedded bytes. *)

type dims = { w : float; h : float }

let add a b = { w = a.w +. b.w; h = a.h +. b.h }

let escape text =
  let b = Buffer.create (String.length text + 16) in
  String.iter
    (fun ch ->
      match ch with
      | '&' -> Buffer.add_string b "&amp;"
      | '<' -> Buffer.add_string b "&lt;"
      | '>' -> Buffer.add_string b "&gt;"
      | '"' -> Buffer.add_string b "&quot;"
      | '\'' -> Buffer.add_string b "&apos;"
      | _ -> Buffer.add_char b ch)
    text;
  Buffer.contents b

let num value =
  if Float.abs (value -. Float.round value) < 0.0005 then
    string_of_int (int_of_float (Float.round value))
  else begin
    let s = Printf.sprintf "%.3f" value in
    let rec trim i =
      if i > 0 && s.[i] = '0' then trim (i - 1)
      else if i >= 0 && s.[i] = '.' then i - 1
      else i
    in
    let last = trim (String.length s - 1) in
    if last < 0 then "0" else String.sub s 0 (last + 1)
  end

let attr name value = " " ^ name ^ "=\"" ^ escape value ^ "\""

let hex_pairs value =
  let validHex c =
    (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
  in
  let n = String.length value in
  if n >= 7 && value.[0] = '#' && (n = 7 || n = 9)
     && String.for_all validHex (String.sub value 1 (n - 1))
  then
    let byte at = int_of_string ("0x" ^ String.sub value at 2) in
    Some (byte 1, byte 3, byte 5, if n = 9 then byte 7 else 255)
  else None

let color_parts value =
  match hex_pairs value with
  | Some parts -> parts
  | None -> (
      match Theme_vars.color_of value with
      | Some (c : Lui_scene.color) -> (c.r, c.g, c.b, c.a)
      | None -> (0, 0, 0, 255))

let paint_attrs name value =
  let r, g, b, a = color_parts value in
  let base = attr name (Printf.sprintf "#%02x%02x%02x" r g b) in
  if a >= 255 then base
  else base ^ attr (name ^ "-opacity") (num (float_of_int a /. 255.))

let fill_attrs value = paint_attrs "fill" value
let stroke_attrs value = paint_attrs "stroke" value

let font_family mono =
  if mono then "monospace" else "Inter, sans-serif"

let text_size (style : Plugin_ui.text_style) = Option.value style.size ~default:14.
let text_line_height (style : Plugin_ui.text_style) =
  Option.value style.line_height ~default:(text_size style *. 1.2)

(* A compact width estimate used only for layout inside declarative node
   boxes. Canvas child positions themselves are already typed data, so this
   estimate does not move nodes relative to one another. *)
let text_width content size =
  let len = String.length content in
  let rec loop i units =
    if i >= len then units
    else
      let c = Char.code content.[i] in
      let step, width =
        if c < 0x80 then
          1, if c = 32 || c = 9 then 0.34 else 0.56
        else if c < 0xe0 then 2, 0.72
        else if c < 0xf0 then 3, 0.95
        else 4, 0.95
      in
      loop (i + step) (units +. width)
  in
  loop 0 0. *. size

let text_dims ?(weight = 400) content (style : Plugin_ui.text_style) =
  ignore weight;
  let size = text_size style in
  { w = Float.max 1. (text_width content size); h = text_line_height style }

let dimension explicit min_v max_v fallback =
  match explicit, min_v, max_v with
  | Some value, _, _ -> float_of_int value
  | None, _, Some maximum -> float_of_int maximum
  | None, Some minimum, None -> float_of_int minimum
  | None, None, None -> fallback

open Plugin_ui

let default_text_style =
  { size = None
  ; weight = None
  ; line_height = None
  ; color = None
  ; mono = false
  ; align = None
  ; strikethrough = false
  ; max_lines = None
  ; white_space = None
  ; ellipsis = false }

let constrain_dim ~explicit ~min_v ~max_v natural =
  let value = match explicit with Some x -> float_of_int x | None -> natural in
  let value = match max_v with Some maximum -> Float.min value (float_of_int maximum) | None -> value in
  match min_v with Some minimum -> Float.max value (float_of_int minimum) | None -> value

let size_constraints_can_shrink width max_width height max_height =
  width <> None || max_width <> None || height <> None || max_height <> None

let navigation_text (nav : Plugin_ui.navigation) =
  let separator = match nav.kind with Shortcut_dock -> "    " | Tab_list -> "\n" in
  let labels = List.map (fun (item : Plugin_ui.navigation_item) -> item.label) nav.items in
  let lines = Option.to_list nav.heading @ (if labels = [] then Option.to_list nav.empty_label else labels) in
  Text {content = String.concat separator lines;
    style = {default_text_style with size = Some 13.; weight = Some 500; line_height = Some 34.}}

let select_display_label (options : Plugin_ui.select_option array) value placeholder =
  match value with
  | Some selected -> (
      match Array.find_opt (fun opt -> opt.opt_value = selected) options with
      | Some opt -> opt.opt_label, false
      | None -> placeholder, true)
  | None -> placeholder, true

let rec measure ?max_w node =
  match node with
  | Navigation nav -> measure ?max_w (navigation_text nav)
  | Text { content; style } -> text_dims content style
  | Button { label; children; _ } ->
      if Array.length children = 0 then
        let style = { default_text_style with size = Some 14.; weight = Some 500; line_height = Some 20. } in
        let text = text_dims label style in
        { w = text.w +. 32.; h = 40. }
      else begin
        let content = measure_row_children 4. (Array.to_list children) in
        { w = content.w +. 32.; h = content.h +. 16. }
      end
  | Text_input _ -> { w = 180.; h = 32. }
  | Checkbox { label; _ } ->
      let style = { default_text_style with size = Some 14.; line_height = Some 20. } in
      let text = text_dims label style in
      { w = text.w +. 24.; h = 20. }
  | Date_picker { include_time; _ } ->
      { w = 300.; h = if include_time then 380. else 340. }
  | Select { value; placeholder; options; _ } ->
      let display, _ = select_display_label options value placeholder in
      let style = { default_text_style with size = Some 14.; line_height = Some 20. } in
      let text = text_dims display style in
      { w = Float.max 120. (text.w +. 40.); h = 32. }
  | Popover { trigger; _ } -> measure ?max_w trigger
  | Split { sizing; gap; first; second; _ } ->
      let first_w, second_w, gap, height = split_layout ?max_w ~sizing ~gap first second in
      { w = first_w +. gap +. second_w; h = height }
  | Link { label; _ } ->
      let style = { default_text_style with size = Some 14.; line_height = Some 20. } in
      text_dims label style
  | Image image ->
      let width = dimension image.width image.min_width image.max_width 100. in
      let height = dimension image.height image.min_height image.max_height width in
      { w = width; h = height }
  | Media media ->
      let fallback_width, fallback_height =
        match media.media_kind with
        | Audio_media -> 320., 40.
        | Video_media -> 400., 225.
      in
      { w = Option.value media.width ~default:(int_of_float fallback_width) |> float_of_int
      ; h = Option.value media.height ~default:(int_of_float fallback_height) |> float_of_int }
  | Math { tex; font_size; display; _ } ->
      let size = Option.value font_size ~default:15. in
      { w = Float.max 24. (text_width tex (size *. 0.72));
        h = size *. if display then 2.2 else 1.4 }
  | Circle { diameter; _ } -> { w = float_of_int diameter; h = float_of_int diameter }
  | Slider _ -> { w = 120.; h = 24. }
  | Overlay { children; _ } ->
      Array.fold_left
        (fun acc child ->
          let d = measure ?max_w child in
          { w = Float.max acc.w d.w; h = Float.max acc.h d.h })
        { w = 0.; h = 0. } children
  | Keyed { child; _ } | Aligned { child; _ } | Hoverable { child; _ } | Scroll { child } -> measure ?max_w child
  | Column column ->
      snd (measure_column_box ?max_w ~gap:column.gap ~padding:column.padding
             ~width:column.width ~min_width:column.min_width ~max_width:column.max_width
             ~height:column.height ~min_height:column.min_height ~max_height:column.max_height
             (Array.to_list column.children))
  | Row row ->
      snd (measure_row_box ?max_w ~gap:row.gap ~padding:row.padding
             ~width:row.width ~min_width:row.min_width ~max_width:row.max_width
             ~height:row.height ~min_height:row.min_height ~max_height:row.max_height
             (Array.to_list row.children))
  | Grid grid ->
      let columns = max 1 grid.columns in
      let items = Array.to_list grid.children in
      let widths = Array.make columns 0. in
      let rows = ref [] in
      let rec collect row acc = function
        | [] ->
            if row <> [] then rows := List.rev row :: !rows;
            acc
        | child :: rest ->
            let d = measure child in
            let index = List.length row mod columns in
            widths.(index) <- Float.max widths.(index) d.w;
            if List.length row + 1 = columns then begin
              rows := List.rev (d :: row) :: !rows;
              collect [] (acc +. d.h) rest
            end else collect (d :: row) (acc +. d.h) rest
      in
      ignore (collect [] 0. items);
      let content_w = Array.fold_left (+.) 0. widths +. float_of_int ((columns - 1) * grid.gap) in
      let row_count = max 1 ((Array.length grid.children + columns - 1) / columns) in
      let content_h =
        if items = [] then 0.
        else float_of_int row_count *. 24. +. float_of_int ((row_count - 1) * grid.gap)
      in
      { w = constrain_dim ~explicit:None ~min_v:grid.min_width ~max_v:None (content_w +. (2. *. float_of_int grid.padding))
      ; h = constrain_dim ~explicit:None ~min_v:grid.min_height ~max_v:None (content_h +. (2. *. float_of_int grid.padding)) }
  | Divider -> { w = 1.; h = 1. }
  | Spacer { size = Px n } -> { w = float_of_int n; h = float_of_int n }
  | Spacer _ -> { w = 0.; h = 0. }
  | Progress _ -> { w = 120.; h = 6. }
  | Block _ -> { w = 320.; h = 80. }
  | Canvas _ -> { w = 0.; h = 0. }
  | Rich_text _ -> { w = 240.; h = 20. }
  | Drop_target target -> measure ?max_w target.target_child
  | Drag_source source -> measure ?max_w source.source_child

and measure_column_box ?max_w ~gap ~padding ~width ~min_width ~max_width ~height ~min_height ~max_height children =
  let natural = measure_column_children ?max_w gap padding children in
  let constrained =
    { w = constrain_dim ~explicit:width ~min_v:min_width ~max_v:max_width natural.w
    ; h = constrain_dim ~explicit:height ~min_v:min_height ~max_v:max_height natural.h }
  in
  let dims =
    match max_w with
    | Some limit -> { constrained with w = Float.min constrained.w limit }
    | None -> constrained
  in
  (natural, dims)

and measure_row_box ?max_w ~gap ~padding ~width ~min_width ~max_width ~height ~min_height ~max_height children =
  let natural = measure_row_in gap padding children in
  let constrained =
    { w = constrain_dim ~explicit:width ~min_v:min_width ~max_v:max_width natural.w
    ; h = constrain_dim ~explicit:height ~min_v:min_height ~max_v:max_height natural.h }
  in
  let dims =
    match max_w with
    | Some limit -> { constrained with w = Float.min constrained.w limit }
    | None -> constrained
  in
  (natural, dims)

and measure_row_children gap children =
  let rec loop width height count = function
    | [] ->
        { w = width +. (if count > 1 then float_of_int (count - 1) *. gap else 0.); h = height }
    | child :: rest ->
        let d = measure child in
        loop (width +. d.w) (Float.max height d.h) (count + 1) rest
  in
  loop 0. 0. 0 children

and measure_row_in gap padding children =
  let content = measure_row_children (float_of_int gap) children in
  add content { w = 2. *. float_of_int padding; h = 2. *. float_of_int padding }

and measure_column_children ?max_w gap padding children =
  let child_max_w =
    Option.map (fun limit -> Float.max 0. (limit -. (2. *. float_of_int padding))) max_w
  in
  let rec loop width height count = function
    | [] ->
        { w = width +. (2. *. float_of_int padding);
          h = height +. (if count > 1 then float_of_int (count - 1) *. float_of_int gap else 0.)
              +. (2. *. float_of_int padding) }
    | child :: rest ->
        let d = measure ?max_w:child_max_w child in
        loop (Float.max width d.w) (height +. d.h) (count + 1) rest
  in
  loop 0. 0. 0 children

and split_layout ?max_w ~sizing ~gap first second =
  let gap = float_of_int gap in
  let first_w, second_w, first_d, second_d =
    match sizing, max_w with
    | Split_first_width width, None ->
        let fw = float_of_int width in
        let first_d = measure ~max_w:fw first and second_d = measure second in
        fw, second_d.w, first_d, second_d
    | Split_first_width width, Some limit ->
        let avail = Float.max 0. (limit -. gap) in
        let fw = Float.min (float_of_int width) avail in
        let sw = Float.max 0. (avail -. fw) in
        let first_d = measure ~max_w:fw first and second_d = measure ~max_w:sw second in
        fw, sw, first_d, second_d
    | Split_fraction fraction, Some limit ->
        let avail = Float.max 0. (limit -. gap) in
        let fw = avail *. fraction in
        let sw = avail *. (1. -. fraction) in
        let first_d = measure ~max_w:fw first and second_d = measure ~max_w:sw second in
        fw, sw, first_d, second_d
    | Split_fraction fraction, None ->
        let first_d = measure first and second_d = measure second in
        let total = Float.max (first_d.w +. second_d.w) 1. in
        total *. fraction, total *. (1. -. fraction), first_d, second_d
  in
  first_w, second_w, gap, Float.max first_d.h second_d.h

let rect_element x y (d : dims) ?(rx = 0.) fill stroke stroke_width opacity b =
  if d.w > 0. && d.h > 0. then begin
    Buffer.add_string b "<rect";
    Buffer.add_string b (attr "x" (num x));
    Buffer.add_string b (attr "y" (num y));
    Buffer.add_string b (attr "width" (num d.w));
    Buffer.add_string b (attr "height" (num d.h));
    if rx > 0. then Buffer.add_string b (attr "rx" (num rx));
    (match fill with
     | Some color -> Buffer.add_string b (fill_attrs color)
     | None -> Buffer.add_string b (attr "fill" "none"));
    (match stroke with
     | Some color when stroke_width > 0. ->
         Buffer.add_string b (stroke_attrs color);
         Buffer.add_string b (attr "stroke-width" (num stroke_width))
     | _ -> ());
    if opacity < 1. then Buffer.add_string b (attr "opacity" (num opacity));
    Buffer.add_string b "/>"
  end

let render_text b x y ?(weight = 400) content (style : Plugin_ui.text_style) =
  let size = text_size style in
  let line_height = text_line_height style in
  let baseline = y +. ((line_height -. size) /. 2.) +. (0.8 *. size) in
  Buffer.add_string b "<text";
  Buffer.add_string b (attr "x" (num x));
  Buffer.add_string b (attr "y" (num baseline));
  Buffer.add_string b (attr "font-family" (font_family style.mono));
  Buffer.add_string b (attr "font-size" (num size));
  Buffer.add_string b (attr "font-weight" (string_of_int (Option.value style.weight ~default:weight)));
  (match style.color with
   | Some color -> Buffer.add_string b (fill_attrs color)
   | None -> Buffer.add_string b (fill_attrs "foreground"));
  if style.strikethrough then Buffer.add_string b (attr "text-decoration" "line-through");
  Buffer.add_string b (attr "xml:space" "preserve");
  Buffer.add_string b ">";
  Buffer.add_string b (escape content);
  Buffer.add_string b "</text>"

let path_d commands =
  let b = Buffer.create 128 in
  Array.iter
    (fun command ->
      match command with
      | Move_to { x; y } ->
          if Buffer.length b > 0 then Buffer.add_char b ' ';
          Buffer.add_string b "M";
          Buffer.add_string b (num x);
          Buffer.add_char b ' ';
          Buffer.add_string b (num y)
      | Line_to { x; y } ->
          Buffer.add_string b " L";
          Buffer.add_string b (num x);
          Buffer.add_char b ' ';
          Buffer.add_string b (num y)
      | Cubic_to { x1; y1; x2; y2; x; y } ->
          if Buffer.length b > 0 then Buffer.add_char b ' ';
          Buffer.add_string b "C";
          List.iter
            (fun (x, y) ->
              Buffer.add_string b (num x);
              Buffer.add_char b ' ';
              Buffer.add_string b (num y);
              Buffer.add_char b ' ')
            [ x1, y1; x2, y2; x, y ];
          if Buffer.length b > 0 then Buffer.truncate b (Buffer.length b - 1)
      | Close ->
          Buffer.add_string b " Z")
    commands;
  Buffer.contents b

let scaled_path_commands factor commands =
  Array.map
    (fun command ->
      match command with
      | Move_to { x; y } -> Move_to { x = x *. factor; y = y *. factor }
      | Line_to { x; y } -> Line_to { x = x *. factor; y = y *. factor }
      | Cubic_to { x1; y1; x2; y2; x; y } ->
          Cubic_to { x1 = x1 *. factor; y1 = y1 *. factor;
                     x2 = x2 *. factor; y2 = y2 *. factor;
                     x = x *. factor; y = y *. factor }
      | Close -> Close)
    commands

let render_paint_shape b scale shape =
  let paint_fill_stroke fill stroke stroke_width ~round_caps =
    (match fill with
     | Some color -> Buffer.add_string b (fill_attrs color)
     | None -> Buffer.add_string b (attr "fill" "none"));
    match stroke with
    | Some color when stroke_width > 0. ->
        Buffer.add_string b (stroke_attrs color);
        Buffer.add_string b (attr "stroke-width" (num (stroke_width *. scale)));
        if round_caps then begin
          Buffer.add_string b (attr "stroke-linecap" "round");
          Buffer.add_string b (attr "stroke-linejoin" "round")
        end
    | _ -> ()
  in
  match shape with
  | Shape_circle { cx; cy; r; fill; stroke; stroke_width } ->
      Buffer.add_string b "<circle";
      Buffer.add_string b (attr "cx" (num (cx *. scale)));
      Buffer.add_string b (attr "cy" (num (cy *. scale)));
      Buffer.add_string b (attr "r" (num (r *. scale)));
      paint_fill_stroke fill stroke stroke_width ~round_caps:true;
      Buffer.add_string b "/>\n"
  | Shape_rect { x; y; width; height; radius; fill; stroke; stroke_width } ->
      let w = width *. scale and h = height *. scale in
      let rx = Float.min (radius *. scale) (Float.min (w /. 2.) (h /. 2.)) in
      Buffer.add_string b "<rect";
      Buffer.add_string b (attr "x" (num (x *. scale)));
      Buffer.add_string b (attr "y" (num (y *. scale)));
      Buffer.add_string b (attr "width" (num w));
      Buffer.add_string b (attr "height" (num h));
      if rx > 0. then Buffer.add_string b (attr "rx" (num rx));
      paint_fill_stroke fill stroke stroke_width ~round_caps:(rx > 0.);
      Buffer.add_string b "/>\n"
  | Shape_line { x1; y1; x2; y2; stroke; stroke_width } ->
      if stroke_width > 0. then begin
        Buffer.add_string b "<line";
        Buffer.add_string b (attr "x1" (num (x1 *. scale)));
        Buffer.add_string b (attr "y1" (num (y1 *. scale)));
        Buffer.add_string b (attr "x2" (num (x2 *. scale)));
        Buffer.add_string b (attr "y2" (num (y2 *. scale)));
        Buffer.add_string b (stroke_attrs stroke);
        Buffer.add_string b (attr "stroke-width" (num (stroke_width *. scale)));
        Buffer.add_string b (attr "stroke-linecap" "round");
        Buffer.add_string b "/>\n"
      end
  | Shape_path { commands; fill; stroke; stroke_width } ->
      Buffer.add_string b "<path";
      Buffer.add_string b (attr "d" (path_d (scaled_path_commands scale commands)));
      paint_fill_stroke fill stroke stroke_width ~round_caps:true;
      Buffer.add_string b "/>\n"

(* The declarative tree carries a provider token but no live child frames. *)
exception Missing_layout_frames

type render_ctx = {
  defs : Buffer.t;
  body : Buffer.t;
  mutable next_clip_id : int;
  mutable overlays : (Buffer.t -> unit) list;
}

let add_clip_rect ctx x y (d : dims) ~rx =
  ctx.next_clip_id <- ctx.next_clip_id + 1;
  let id = "clip-" ^ string_of_int ctx.next_clip_id in
  Buffer.add_string ctx.defs "<clipPath";
  Buffer.add_string ctx.defs (attr "id" id);
  Buffer.add_string ctx.defs "><rect";
  Buffer.add_string ctx.defs (attr "x" (num x));
  Buffer.add_string ctx.defs (attr "y" (num y));
  Buffer.add_string ctx.defs (attr "width" (num (Float.max 0. d.w)));
  Buffer.add_string ctx.defs (attr "height" (num (Float.max 0. d.h)));
  if rx > 0. then Buffer.add_string ctx.defs (attr "rx" (num rx));
  Buffer.add_string ctx.defs "/></clipPath>";
  id

let add_clip ctx x y d = add_clip_rect ctx x y d ~rx:0.

(* Clip stack contents to the stack's measured footprint whenever explicit
   size constraints shrink the box below its natural content dimensions, so
   overflowing children never paint over following siblings. *)
let with_clipped_box ctx b x y ~natural ~dims ~border_width ~corner_radius f =
  let overflows =
    natural.w > dims.w +. 0.0005 || natural.h > dims.h +. 0.0005
  in
  if not overflows then f None
  else if dims.w <= 0. || dims.h <= 0. then ()
  else begin
    let bw = float_of_int border_width in
    let clip_x, clip_y, clip_w, clip_h, rx =
      if dims.w > 2. *. bw && dims.h > 2. *. bw then
        ( x +. bw, y +. bw, dims.w -. (2. *. bw), dims.h -. (2. *. bw),
          Float.max 0. (float_of_int corner_radius -. bw) )
      else (x, y, dims.w, dims.h, float_of_int corner_radius)
    in
    let clip_id = add_clip_rect ctx clip_x clip_y { w = clip_w; h = clip_h } ~rx in
    Buffer.add_string b "<g";
    Buffer.add_string b (attr "clip-path" ("url(#" ^ clip_id ^ ")"));
    Buffer.add_string b ">";
    f (Some (clip_x +. clip_w, clip_y +. clip_h));
    Buffer.add_string b "</g>"
  end

let rec flush_overlays ctx b =
  match List.rev ctx.overlays with
  | [] -> ()
  | pending ->
      ctx.overlays <- [];
      List.iter (fun paint -> paint b) pending;
      flush_overlays ctx b

let rec render_node ctx b ?max_w x y node =
  match node with
  | Navigation nav -> render_node ctx b ?max_w x y (navigation_text nav)
  | Text { content; style } -> render_text b x y content style
  | Button { label; variant; children; _ } ->
      let d = measure node in
      (match variant with
       | Ghost -> ()
       | Default | Primary ->
           rect_element x y d ~rx:6. (Some "primary") None 0. 1. b
       | Secondary ->
           rect_element x y d ~rx:6. (Some "secondary") None 0. 1. b
       | Outline | Toned _ ->
           rect_element x y d ~rx:6. (Some "background") (Some "border") 1. 1. b
       | Destructive ->
           rect_element x y d ~rx:6. (Some "destructive") None 0. 1. b);
      if Array.length children = 0 then begin
        let style = { default_text_style with size = Some 14.; weight = Some 500; line_height = Some 20.; color = Some "foreground" } in
        let td = text_dims label style in
        render_text b (x +. ((d.w -. td.w) /. 2.)) (y +. ((d.h -. td.h) /. 2.)) label style
      end else begin
        let content_width = (measure_row_children 4. (Array.to_list children)).w in
        let child_x = x +. 16. +. Float.max 0. ((d.w -. 32. -. content_width) /. 2.) in
        ignore (render_row_items ctx b child_x (y +. 8.) 4. (Array.to_list children))
      end
  | Text_input { value; placeholder; _ } ->
      let d = measure node in
      rect_element x y d ~rx:6. (Some "background") (Some "border") 1. 1. b;
      let content = if value <> "" then value else placeholder in
      let style = { default_text_style with size = Some 14.; line_height = Some 20.; color = Some "foreground" } in
      render_text b (x +. 10.) (y +. 6.) content style
  | Checkbox { checked; label; _ } ->
      rect_element x y { w = 16.; h = 16. } ~rx:3. (Some "background") (Some "border") 1. 1. b;
      if checked then begin
        Buffer.add_string b "<path d=\"M4 8 L7 11 L12 4\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.8\" stroke-linecap=\"round\" stroke-linejoin=\"round\"/>"
      end;
      let style = { default_text_style with size = Some 14.; line_height = Some 20.; color = Some "foreground" } in
      render_text b (x +. 22.) (y -. 1.) label style
  | Date_picker { value; include_time; _ } ->
      let d = measure node in
      rect_element x y d ~rx:6. (Some "background") (Some "border") 1. 1. b;
      let label =
        match value with
        | Some value -> value
        | None -> if include_time then "YYYY-MM-DDTHH:mm" else "YYYY-MM-DD"
      in
      let style = { default_text_style with size = Some 14.; weight = Some 500; line_height = Some 20.; color = Some "foreground" } in
      render_text b (x +. 12.) (y +. 12.) label style
  | Select { value; placeholder; disabled; options; _ } ->
      let d = measure node in
      let opacity = if disabled then 0.5 else 1. in
      rect_element x y d ~rx:6. (Some "background") (Some "border") 1. opacity b;
      let display, is_placeholder = select_display_label options value placeholder in
      let color = if is_placeholder then Some "muted-foreground" else Some "foreground" in
      let style = { default_text_style with size = Some 14.; line_height = Some 20.; color } in
      render_text b (x +. 12.) (y +. 6.) display style;
      let cx = x +. d.w -. 18. and cy = y +. (d.h /. 2.) -. 2. in
      Buffer.add_string b
        (Printf.sprintf "<path d=\"M%s %s L%s %s L%s %s\" fill=\"none\"%s stroke-width=\"1.5\" stroke-linecap=\"round\" stroke-linejoin=\"round\"/>"
           (num cx) (num cy) (num (cx +. 4.)) (num (cy +. 4.)) (num (cx +. 8.)) (num cy)
           (stroke_attrs "foreground"))
  | Popover { open_; side; align; offset; trigger; content; _ } ->
      render_node ctx b ?max_w x y trigger;
      if open_ then begin
        let td = measure ?max_w trigger in
        let td = match max_w with Some limit -> { td with w = Float.min td.w limit } | None -> td in
        let cd = measure content in
        let card = { w = Float.max 128. (cd.w +. 8.); h = cd.h +. 8. } in
        let align_axis base span target =
          match align with
          | Popover_start -> base
          | Popover_center -> base +. ((span -. target) /. 2.)
          | Popover_end -> base +. span -. target
        in
        let px, py =
          match side with
          | Popover_below -> align_axis x td.w card.w, y +. td.h +. offset
          | Popover_above -> align_axis x td.w card.w, y -. card.h -. offset
          | Popover_right -> x +. td.w +. offset, align_axis y td.h card.h
          | Popover_left -> x -. card.w -. offset, align_axis y td.h card.h
        in
        ctx.overlays <-
          (fun overlay_buf ->
            rect_element px py card ~rx:6. (Some "background") (Some "border") 1. 1. overlay_buf;
            render_node ctx overlay_buf (px +. 4.) (py +. 4.) content)
          :: ctx.overlays
      end
  | Split { sizing; gap; first; second; _ } ->
      let first_w, second_w, gap, height = split_layout ?max_w ~sizing ~gap first second in
      let render_pane px pw child =
        if pw > 0. && height > 0. then begin
          let clip_id = add_clip ctx px y { w = pw; h = height } in
          Buffer.add_string b "<g";
          Buffer.add_string b (attr "clip-path" ("url(#" ^ clip_id ^ ")"));
          Buffer.add_string b ">";
          render_node ctx b ~max_w:pw px y child;
          Buffer.add_string b "</g>"
        end
      in
      render_pane x first_w first;
      if height > 0. then
        rect_element (x +. first_w +. (gap /. 2.)) y { w = 1.; h = height } (Some "border") None 0. 1. b;
      render_pane (x +. first_w +. gap) second_w second
  | Link { label; _ } ->
      let style = { default_text_style with size = Some 14.; line_height = Some 20.; color = Some "primary" } in
      render_text b x y label style;
      let d = measure node in
      rect_element x (y +. d.h -. 1.) { w = d.w; h = 1. } (Some "primary") None 0. 1. b
  | Image image ->
      let d = measure node in
      Buffer.add_string b "<image";
      Buffer.add_string b (attr "x" (num x));
      Buffer.add_string b (attr "y" (num y));
      Buffer.add_string b (attr "width" (num d.w));
      Buffer.add_string b (attr "height" (num d.h));
      Buffer.add_string b (attr "href" image.image_source);
      Buffer.add_string b (attr "preserveAspectRatio" "xMidYMid meet");
      if image.alt <> "" then Buffer.add_string b (attr "aria-label" image.alt);
      Buffer.add_string b "/>"
  | Media media ->
      let d = measure node in
      rect_element x y d ~rx:4. (Some "muted") (Some "border") 1. 1. b;
      let label = (match media.media_kind with Audio_media -> "audio" | Video_media -> "video") ^ " playback" in
      let style = { default_text_style with size = Some 12.; weight = Some 500; line_height = Some 16.; color = Some "foreground" } in
      render_text b (x +. 10.) (y +. ((d.h -. 16.) /. 2.)) label style
  | Math { tex; color; font_size; _ } ->
      let style = { default_text_style with size = font_size; line_height = Option.map (fun s -> s *. 1.4) font_size; color } in
      render_text b x y tex style
  | Circle { diameter; fill; stroke; stroke_width } ->
      let radius = float_of_int diameter /. 2. in
      Buffer.add_string b "<circle";
      Buffer.add_string b (attr "cx" (num (x +. radius)));
      Buffer.add_string b (attr "cy" (num (y +. radius)));
      Buffer.add_string b (attr "r" (num radius));
      Buffer.add_string b (fill_attrs fill);
      (match stroke with
       | Some stroke when stroke_width > 0. ->
           Buffer.add_string b (stroke_attrs stroke);
           Buffer.add_string b (attr "stroke-width" (num stroke_width))
       | _ -> ());
      Buffer.add_string b "/>"
  | Slider { value; _ } ->
      rect_element x (y +. 10.) { w = 120.; h = 4. } ~rx:2. (Some "border") None 0. 1. b;
      rect_element x (y +. 10.) { w = 120. *. value; h = 4. } ~rx:2. (Some "primary") None 0. 1. b;
      Buffer.add_string b "<circle";
      Buffer.add_string b (attr "cx" (num (x +. (120. *. value))));
      Buffer.add_string b (attr "cy" (num (y +. 12.)));
      Buffer.add_string b (attr "r" "7");
      Buffer.add_string b (fill_attrs "background");
      Buffer.add_string b (stroke_attrs "border");
      Buffer.add_string b "/>"
  | Overlay { children; _ } | Grid { children; _ } ->
      Array.iter (render_node ctx b ?max_w x y) children
  | Keyed { child; _ } | Aligned { child; _ } | Scroll { child } -> render_node ctx b ?max_w x y child
  | Hoverable { child; opacity; _ } ->
      Buffer.add_string b "<g";
      Buffer.add_string b (attr "opacity" (num opacity));
      Buffer.add_string b ">";
      render_node ctx b ?max_w x y child;
      Buffer.add_string b "</g>"
  | Column { layout = Some _; _ } -> raise Missing_layout_frames
  | Column column ->
      let children = Array.to_list column.children in
      let natural, dims =
        measure_column_box ?max_w ~gap:column.gap ~padding:column.padding
          ~width:column.width ~min_width:column.min_width ~max_width:column.max_width
          ~height:column.height ~min_height:column.min_height ~max_height:column.max_height
          children
      in
      render_column ctx b x y ~natural ~dims
        ~width_known:(Option.is_some max_w || Option.is_some column.width || dims.w <> natural.w)
        ~size_constrained:(size_constraints_can_shrink column.width column.max_width column.height column.max_height)
        ~gap:column.gap ~padding:column.padding ~cross:column.cross
        ~background:column.background ~border_color:column.border_color
        ~border_width:column.border_width ~corner_radius:column.corner_radius
        children
  | Row row ->
      let children = Array.to_list row.children in
      let natural, dims =
        measure_row_box ?max_w ~gap:row.gap ~padding:row.padding
          ~width:row.width ~min_width:row.min_width ~max_width:row.max_width
          ~height:row.height ~min_height:row.min_height ~max_height:row.max_height
          children
      in
      render_row ctx b ?max_w x y ~natural ~dims
        ~size_constrained:(size_constraints_can_shrink row.width row.max_width row.height row.max_height)
        ~gap:row.gap ~padding:row.padding ~cross:row.cross
        ~background:row.background ~border_color:row.border_color
        ~border_width:row.border_width ~corner_radius:row.corner_radius
        children
  | Divider ->
      let width =
        match max_w with
        | Some limit -> Float.max 0. limit
        | None -> Float.max 1. (measure node).w
      in
      rect_element x y { w = width; h = 1. } (Some "border") None 0. 1. b
  | Spacer _ -> ()
  | Progress { value } ->
      rect_element x y { w = 120.; h = 6. } ~rx:3. (Some "border") None 0. 1. b;
      rect_element x y { w = 120. *. value; h = 6. } ~rx:3. (Some "primary") None 0. 1. b
  | Block { uuid; _ } ->
      let d = measure node in
      rect_element x y d ~rx:4. (Some "background") (Some "border") 1. 1. b;
      let style = { default_text_style with size = Some 12.; line_height = Some 16.; color = Some "foreground"; mono = true } in
      render_text b (x +. 8.) (y +. 8.) ("block " ^ uuid) style
  | Canvas _ -> ()
  | Rich_text { runs } ->
      let style = { default_text_style with size = Some 13.; line_height = Some 18.; color = Some "foreground" } in
      let size = text_size style in
      let line_height = text_line_height style in
      let baseline = y +. ((line_height -. size) /. 2.) +. (0.8 *. size) in
      Buffer.add_string b "<text";
      Buffer.add_string b (attr "x" (num x));
      Buffer.add_string b (attr "y" (num baseline));
      Buffer.add_string b (attr "font-family" (font_family false));
      Buffer.add_string b (attr "font-size" (num size));
      Buffer.add_string b (attr "font-weight" "400");
      Buffer.add_string b (fill_attrs "foreground");
      Buffer.add_string b (attr "xml:space" "preserve");
      Buffer.add_string b ">";
      Array.iter
        (function
          | Plugin_ui.Inline_text { text; bold; italic; strikethrough; _ } ->
              if bold || italic || strikethrough then begin
                Buffer.add_string b "<tspan";
                if bold then Buffer.add_string b (attr "font-weight" "700");
                if italic then Buffer.add_string b (attr "font-style" "italic");
                if strikethrough then Buffer.add_string b (attr "text-decoration" "line-through");
                Buffer.add_string b ">";
                Buffer.add_string b (escape text);
                Buffer.add_string b "</tspan>"
              end else
                Buffer.add_string b (escape text)
          | Plugin_ui.Inline_link { text; _ } -> Buffer.add_string b (escape text)
          | Plugin_ui.Inline_image { alt; _ } -> Buffer.add_string b (escape alt))
        runs;
      Buffer.add_string b "</text>"
  | Drop_target target -> render_node ctx b ?max_w x y target.target_child
  | Drag_source source -> render_node ctx b ?max_w x y source.source_child

and render_row_items ctx b x y gap children =
  let cursor = ref x in
  List.iter
    (fun child ->
      let d = measure child in
      render_node ctx b !cursor y child;
      cursor := !cursor +. d.w +. gap)
    children;
  !cursor

and render_column_items ctx b ?max_w x y width gap cross ?clip_bottom children =
  let cursor = ref y in
  List.iter
    (fun child ->
      let d = measure ?max_w child in
      let visible =
        match clip_bottom with
        | Some limit -> !cursor < limit -. 0.0005
        | None -> true
      in
      if visible then begin
        let child_x =
          match cross with
          | Some "center" -> x +. ((width -. d.w) /. 2.)
          | Some "end" -> x +. width -. d.w
          | _ -> x
        in
        render_node ctx b ?max_w child_x !cursor child
      end;
      cursor := !cursor +. d.h +. float_of_int gap)
    children

and container_box b x y d ?(rx = 0.) background border_color border_width =
  if background <> None || (border_width > 0 && border_color <> None) then
    rect_element x y d ~rx background border_color (float_of_int border_width) 1. b

and render_column ctx b x y ~width_known ~natural ~dims ~size_constrained ~gap ~padding ~cross ~background ~border_color ~border_width ~corner_radius children =
  container_box b x y dims ~rx:(float_of_int corner_radius) background border_color border_width;
  let padding_f = float_of_int padding in
  let content_width = Float.max 0. (dims.w -. (2. *. padding_f)) in
  let child_max_w = if width_known then Some content_width else None in
  let render_items clip_bounds =
    let clip_bottom = Option.map snd clip_bounds in
    render_column_items ctx b ?max_w:child_max_w (x +. padding_f) (y +. padding_f) content_width gap cross ?clip_bottom children
  in
  if size_constrained then begin
    let effective_border = if border_color <> None then border_width else 0 in
    with_clipped_box ctx b x y ~natural ~dims ~border_width:effective_border ~corner_radius render_items
  end else
    render_items None

and render_row ctx b ?max_w x y ~natural ~dims ~size_constrained ~gap ~padding ~cross ~background ~border_color ~border_width ~corner_radius children =
  container_box b x y dims ~rx:(float_of_int corner_radius) background border_color border_width;
  ignore max_w;
  let padding_f = float_of_int padding in
  let content_height = Float.max 0. (dims.h -. (2. *. padding_f)) in
  let render_items clip_bounds =
    let clip_right = Option.map fst clip_bounds in
    let cursor = ref (x +. padding_f) in
    List.iter
      (fun child ->
        let cd = measure child in
        let visible =
          match clip_right with
          | Some limit -> !cursor < limit -. 0.0005
          | None -> true
        in
        if visible then begin
          let child_y =
            match cross with
            | Some "center" -> y +. padding_f +. ((content_height -. cd.h) /. 2.)
            | Some "end" -> y +. dims.h -. padding_f -. cd.h
            | _ -> y +. padding_f
          in
          render_node ctx b !cursor child_y child
        end;
        cursor := !cursor +. cd.w +. float_of_int gap)
      children
  in
  if size_constrained then begin
    let effective_border = if border_color <> None then border_width else 0 in
    with_clipped_box ctx b x y ~natural ~dims ~border_width:effective_border ~corner_radius render_items
  end else
    render_items None

let rec find_canvas node =
  match node with
  | Canvas _ -> Some node
  | Button button -> Array.find_map find_canvas button.children
  | Overlay overlay -> Array.find_map find_canvas overlay.children
  | Column column -> Array.find_map find_canvas column.children
  | Row row -> Array.find_map find_canvas row.children
  | Grid grid -> Array.find_map find_canvas grid.children
  | Keyed keyed -> find_canvas keyed.child
  | Aligned aligned -> find_canvas aligned.child
  | Hoverable hoverable -> find_canvas hoverable.child
  | Scroll scroll -> find_canvas scroll.child
  | Drop_target target -> find_canvas target.target_child
  | Drag_source source -> find_canvas source.source_child
  | Popover popover -> (
      match find_canvas popover.trigger with
      | Some _ as found -> found
      | None -> if popover.open_ then find_canvas popover.content else None)
  | Split split -> (
      match find_canvas split.first with
      | Some _ as found -> found
      | None -> find_canvas split.second)
  | Navigation _ | Text _ | Text_input _ | Checkbox _ | Date_picker _ | Select _ | Link _ | Image _ | Media _ | Math _ | Circle _
  | Slider _ | Divider | Spacer _ | Progress _ | Block _ | Rich_text _ -> None

let render_canvas ~width ~height tree =
  match find_canvas tree with
  | None -> None
  | Some (Canvas canvas) ->
      if width < 1. || height < 1. then None
      else begin
        let ctx = { defs = Buffer.create 256; body = Buffer.create 8192; next_clip_id = 0; overlays = [] } in
        Array.iter
          (fun child ->
            match child with
            | Canvas_path { x; y; commands; stroke; stroke_width; _ } ->
                let tx = canvas.offset_x +. (x *. canvas.scale) in
                let ty = canvas.offset_y +. (y *. canvas.scale) in
                Buffer.add_string ctx.body "<path";
                Buffer.add_string ctx.body (attr "d" (path_d (scaled_path_commands canvas.scale commands)));
                Buffer.add_string ctx.body (attr "transform" (Printf.sprintf "translate(%s %s)" (num tx) (num ty)));
                Buffer.add_string ctx.body (attr "fill" "none");
                Buffer.add_string ctx.body (stroke_attrs stroke);
                Buffer.add_string ctx.body (attr "stroke-width" (num (stroke_width *. canvas.scale)));
                Buffer.add_string ctx.body (attr "stroke-linecap" "round");
                Buffer.add_string ctx.body (attr "stroke-linejoin" "round");
                Buffer.add_string ctx.body "/>\n"
            | Canvas_layer { x; y; shapes; _ } ->
                if Array.length shapes > 0 then begin
                  let tx = canvas.offset_x +. (x *. canvas.scale) in
                  let ty = canvas.offset_y +. (y *. canvas.scale) in
                  if tx <> 0. || ty <> 0. then begin
                    Buffer.add_string ctx.body "<g";
                    Buffer.add_string ctx.body (attr "transform" (Printf.sprintf "translate(%s %s)" (num tx) (num ty)));
                    Buffer.add_string ctx.body ">\n"
                  end else
                    Buffer.add_string ctx.body "<g>\n";
                  Array.iter (render_paint_shape ctx.body canvas.scale) shapes;
                  Buffer.add_string ctx.body "</g>\n"
                end
            | Canvas_node { x; y; child; _ } ->
                let tx = canvas.offset_x +. (x *. canvas.scale) in
                let ty = canvas.offset_y +. (y *. canvas.scale) in
                render_node ctx ctx.body tx ty (Plugin_surface_view.scale_node canvas.scale child))
          canvas.children;
        flush_overlays ctx ctx.body;
        let b = Buffer.create (Buffer.length ctx.defs + Buffer.length ctx.body + 512) in
        Buffer.add_string b "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n";
        Buffer.add_string b "<svg xmlns=\"http://www.w3.org/2000/svg\"";
        Buffer.add_string b (attr "width" (num width));
        Buffer.add_string b (attr "height" (num height));
        Buffer.add_string b (attr "viewBox" (Printf.sprintf "0 0 %s %s" (num width) (num height)));
        Buffer.add_string b ">\n";
        Buffer.add_string b "<defs><clipPath id=\"viewport\"><rect x=\"0\" y=\"0\"";
        Buffer.add_string b (attr "width" (num width));
        Buffer.add_string b (attr "height" (num height));
        Buffer.add_string b "/></clipPath>";
        Buffer.add_buffer b ctx.defs;
        Buffer.add_string b "</defs>\n";
        let background =
          match canvas.background with
          | Some color -> color
          | None -> "background"
        in
        rect_element 0. 0. { w = width; h = height } (Some background) None 0. 1. b;
        Buffer.add_string b "<g clip-path=\"url(#viewport)\">\n";
        Buffer.add_buffer b ctx.body;
        Buffer.add_string b "</g>\n</svg>\n";
        Some (Buffer.contents b)
      end
  | Some _ -> None

let render ~width ~height tree =
  try render_canvas ~width ~height tree with Missing_layout_frames -> None
