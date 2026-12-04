(* Rasterize KaTeX layout commands produced by the trusted embedded
   QuickJS runtime. Coordinates arrive in root ems with y positive up. *)

module Lui_text = Host_platform.Text

type ink = { r : int; g : int; b : int }

(* Serialize rasterization and access to the PNG cache. *)
let raster_mutex = Mutex.create ()

let clamp255 v = max 0 (min 255 (int_of_float (v +. 0.5)))

let unpremultiply alpha channel =
  clamp255 (float channel *. 255. /. float (max 1 alpha))

let blend_pixel image x y r g b alpha =
  if x >= 0 && y >= 0 && x < image.Image.width && y < image.Image.height && alpha > 0 then begin
    let sa = float alpha /. 255. in
    Image.read_rgba image x y (fun er eg eb ea ->
      let da = float ea /. 255. in
      let out_a = sa +. (da *. (1. -. sa)) in
      if out_a <= 0. then Image.write_rgba image x y 0 0 0 0
      else
        let channel s e =
          clamp255 (((float s *. sa) +. (float e *. da *. (1. -. sa))) /. out_a)
        in
        Image.write_rgba image x y (channel r er) (channel g eg) (channel b eb)
          (clamp255 (out_a *. 255.)))
  end

let fill_rect image ink x0 y0 x1 y1 =
  for y = max 0 (int_of_float (Float.round y0)) to min (image.Image.height - 1) (int_of_float (Float.round y1) - 1) do
    for x = max 0 (int_of_float (Float.round x0)) to min (image.Image.width - 1) (int_of_float (Float.round x1) - 1) do
      blend_pixel image x y ink.r ink.g ink.b 255
    done
  done

let draw_mask image ink baseline pen bitmap =
  let bytes_per_pixel = if bitmap.Lui_text.color then 4 else 1 in
  let stride = bitmap.Lui_text.w * bytes_per_pixel in
  for yy = 0 to bitmap.Lui_text.h - 1 do
    for xx = 0 to bitmap.Lui_text.w - 1 do
      let offset = (yy * stride) + (xx * bytes_per_pixel) in
      let alpha = Bytes.get_uint8 bitmap.Lui_text.pixels (offset + bytes_per_pixel - 1) in
      if alpha > 0 then begin
        let cr, cg, cb =
          if bitmap.Lui_text.color then
            let channel index =
              unpremultiply alpha (Bytes.get_uint8 bitmap.Lui_text.pixels (offset + index))
            in
            channel 0, channel 1, channel 2
          else ink.r, ink.g, ink.b
        in
        blend_pixel image (int_of_float pen + bitmap.Lui_text.left + xx)
          (int_of_float baseline + bitmap.Lui_text.top + yy) cr cg cb alpha
      end
    done
  done

let draw_text image ink ~unit ~pad ~layout_height (item : Native_katex.text_item) =
  let size = Float.max 1. (item.size *. unit) in
  let weight = if item.bold then 700 else 400 in
  let font = Lui_text.create ~families:[ item.font; "KaTeX_Main" ] ~weight ~italic:item.italic ~size () in
  let lines = Lui_text.shape font item.text in
  let origin_x = pad +. (item.x *. unit) in
  let baseline = pad +. ((layout_height -. item.y) *. unit) in
  Array.iter (fun (line : Lui_text.line) ->
    Array.iter (fun (run : Lui_text.run) ->
      Array.iter (fun glyph ->
        match Lui_text.rasterize ~scale:1. run.font glyph.Lui_text.id with
        | Some bitmap ->
            draw_mask image ink (baseline +. glyph.Lui_text.y)
              (origin_x +. glyph.Lui_text.x) bitmap
        | None -> ())
      run.Lui_text.glyphs)
    line.Lui_text.runs)
  lines

let xml_escape s =
  let b = Buffer.create (String.length s) in
  String.iter (fun c ->
    match c with
    | '&' -> Buffer.add_string b "&amp;"
    | '<' -> Buffer.add_string b "&lt;"
    | '>' -> Buffer.add_string b "&gt;"
    | '"' -> Buffer.add_string b "&quot;"
    | c -> Buffer.add_char b c) s;
  Buffer.contents b

let draw_svg image ink ~unit ~pad ~layout_height (item : Native_katex.svg_item) =
  if Array.length item.Native_katex.view_box = 4 && item.paths <> [] && item.sw > 0. && item.sh > 0. then begin
    (* Round the edges so overlapping SVG slices cannot gain a pixel gap. *)
    let left = int_of_float (Float.round (pad +. (item.sx *. unit))) in
    let right = int_of_float (Float.round (pad +. ((item.sx +. item.sw) *. unit))) in
    let width = max 1 (right - left) in
    let height = max 1 (int_of_float (Float.round (item.sh *. unit))) in
    let vb = item.view_box in
    let paths =
      item.paths
      |> List.map (fun path ->
           Printf.sprintf "<path d=\"%s\" fill=\"currentColor\"/>" (xml_escape path))
      |> String.concat ""
    in
    let source =
      Printf.sprintf
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"%d\" height=\"%d\" viewBox=\"%g %g %g %g\" preserveAspectRatio=\"%s\" color=\"rgb(%d,%d,%d)\">%s</svg>"
        width height vb.(0) vb.(1) vb.(2) vb.(3) item.preserve ink.r ink.g ink.b paths
    in
    match Lui_svg.render source ~w:width ~h:height with
    | Error _ -> ()
    | Ok rendered ->
        let top = int_of_float (Float.round (pad +. ((layout_height -. item.sy) *. unit))) in
        for yy = 0 to min height rendered.Lui_scene.ih - 1 do
          for xx = 0 to min width rendered.Lui_scene.iw - 1 do
            let offset = (yy * rendered.Lui_scene.iw * 4) + (xx * 4) in
            let a = Char.code (Bytes.get rendered.Lui_scene.ipix (offset + 3)) in
            if a > 0 then begin
              let channel index =
                unpremultiply a (Bytes.get_uint8 rendered.Lui_scene.ipix (offset + index))
              in
              blend_pixel image (left + xx) (top + yy)
                (channel 0) (channel 1) (channel 2) a
            end
          done
        done
  end

let ink_of_hex value =
  let digit c =
    if c >= '0' && c <= '9' then Char.code c - Char.code '0'
    else if c >= 'a' && c <= 'f' then 10 + Char.code c - Char.code 'a'
    else if c >= 'A' && c <= 'F' then 10 + Char.code c - Char.code 'A'
    else -1 in
  if String.length value = 7 && value.[0] = '#' then
    let pair index = (digit value.[index] * 16) + digit value.[index + 1] in
    let r = pair 1 and g = pair 3 and b = pair 5 in
    if r >= 0 && g >= 0 && b >= 0 then Some { r; g; b } else None
  else None

let png_bytes_with_ink ?ink ?(font_size = Native_katex.default_font_size) ~dark ~tex ~display () =
  match Native_katex.layout ~tex ~display with
  | Error _ -> None
  | Ok layout ->
      let unit = Native_katex.raster_unit ~font_size () in
      let pad = Native_katex.raster_pad in
      let width = int_of_float (Native_katex.raster_extent ~font_size layout.width) in
      let height = int_of_float (Native_katex.raster_extent ~font_size (layout.height +. layout.depth)) in
      let image = Image.create_rgb ~alpha:true ~max_val:255 width height in
      Image.fill_rgb ~alpha:0 image 0 0 0;
      let ink = match Option.bind ink ink_of_hex with Some value -> value | None -> if dark then { r = 235; g = 235; b = 235 } else { r = 32; g = 32; b = 32 } in
      List.iter (fun item ->
        match item with
        | Native_katex.Text value -> draw_text image ink ~unit ~pad ~layout_height:layout.height value
        | Native_katex.Rule value ->
            let x0 = pad +. (value.Native_katex.rx *. unit) in
            let x1 = x0 +. (value.rw *. unit) in
            let y1 = pad +. ((layout.height -. value.ry) *. unit) in
            let y0 = y1 -. (value.rh *. unit) in
            fill_rect image ink x0 y0 x1 y1
        | Native_katex.Svg value -> draw_svg image ink ~unit ~pad ~layout_height:layout.height value)
        layout.items;
      let encoded = Buffer.create 4096 in
      ImageLib.PNG.write (ImageUtil.chunk_writer_of_buffer encoded) image;
      Some (Buffer.to_bytes encoded)

let png_cache = Hashtbl.create 64

let png_bytes ?ink ?font_size ~dark ~tex ~display () =
  let font_size = Option.value font_size ~default:Native_katex.default_font_size in
  let key = (dark, tex, display, ink, int_of_float (font_size *. 1000.)) in
  Mutex.lock raster_mutex;
  Fun.protect ~finally:(fun () -> Mutex.unlock raster_mutex) (fun () ->
    match Hashtbl.find_opt png_cache key with
    | Some encoded -> Some encoded
    | None ->
        let encoded = png_bytes_with_ink ?ink ~font_size ~dark ~tex ~display () in
        (match encoded with
         | Some bytes ->
             if Hashtbl.length png_cache >= 128 then Hashtbl.reset png_cache;
             Hashtbl.add png_cache key bytes
         | None -> ());
        encoded)

let pointer_hit ~store ~rect_of ~text_layout ~scale ~node ~x ~y =
  let source_kind id =
    Option.bind (Lui_store.string_prop store id "data-attrs") (fun raw ->
      List.assoc_opt Logseq_katex.source_attr (Lui_protocol.data_attrs_decode raw))
  in
  let formula id =
    Option.map (fun (resource : Native_katex.resource) -> resource.tex, resource.display)
      (Option.bind (Lui_store.string_prop store id "url") Native_katex.resource_of_url) in
  let inline_formula id =
    if source_kind id = Some "inline" then formula id else None in
  let classes id =
    match Lui_store.string_prop store id "style-class" with
    | None -> []
    | Some classes -> String.split_on_char ' ' classes in
  let embedded classes =
    List.exists (fun cls -> List.mem cls classes) ["macro"; "cloze"; "preview-ref-link"] in
  let rec owner id =
    let classes = classes id in
    if embedded classes then None
    else if List.mem "block-content" classes then Some id
    else Option.bind (Lui_store.parent store id) owner in
  let inline_hit id (tex, display) offset =
    Option.bind (owner id) (fun root ->
      let occurrence = ref None and count = ref 0 in
      let rec visit child =
        let cls = classes child in
        if not (List.mem "block-content" cls || embedded cls) then begin
          if inline_formula child = Some (tex, display) then begin
            if child = id then occurrence := Some !count;
            incr count
          end;
          List.iter (fun node -> visit (Lui_store.node_id node)) (Lui_store.children store child)
        end
      in
      List.iter (fun node -> visit (Lui_store.node_id node)) (Lui_store.children store root);
      Option.map (fun occurrence -> Edit_runs.{tex; display; occurrence; count = !count; offset})
        !occurrence)
  in
  let glyph_hit block (tex, display) =
    let r = rect_of node in
    if not (Lui_scene.rect_contains r x y) then None
    else match Native_katex.layout ~tex ~display with
      | Error _ -> None
      | Ok layout ->
          Option.bind (Native_katex.source_offset_at layout
            ~x:((x -. r.x) /. r.w) ~y:((y -. r.y) /. r.h)) (fun offset ->
            if block then Some Edit_runs.{tex; display; occurrence = 0; count = 1; offset}
            else inline_hit node (tex, display) (offset + if display then 2 else 1))
  in
  let prose_hit text =
    Option.bind (Lui_store.parent store node) (fun parent ->
      let rec neighbors prev = function
        | id :: rest when id = node -> prev, List.nth_opt rest 0
        | id :: rest -> neighbors (Some id) rest
        | [] -> None, None in
      let prev, next = neighbors None (List.map Lui_store.node_id (Lui_store.children store parent)) in
      let prev_formula = Option.bind prev (fun id -> Option.map (fun f -> id, f) (inline_formula id))
      and next_formula = Option.bind next (fun id -> Option.map (fun f -> id, f) (inline_formula id)) in
      if prev_formula = None && next_formula = None then None
      else
        (* The same screen coordinate can fall on the wider edit-mode pill.
           Resolve clicks at the edge of prose against its read-mode layout. *)
        let layout, x0, y0 = text_layout node text in
        let off = Lui_text.hit_test layout ((x -. x0) /. scale, (y -. y0) /. scale) in
        match prev_formula, next_formula with
        | Some (id, ((tex, display) as f)), _ when off = 0 ->
            inline_hit id f (String.length tex + if display then 4 else 2)
        | _, Some (id, f) when off = String.length text -> inline_hit id f 0
        | _ -> None)
  in
  match source_kind node with
  | Some "block" -> Option.bind (formula node) (glyph_hit true)
  | Some "inline" -> Option.bind (formula node) (glyph_hit false)
  | _ when Lui_store.kind store node = "text" ->
      Option.bind (Lui_store.string_prop store node "text") prose_hit
  | _ -> None
