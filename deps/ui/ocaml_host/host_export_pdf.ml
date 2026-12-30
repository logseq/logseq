(* Paginated vector PDF export.

   The exporter deliberately reuses the PNG export's offscreen contract:
   re-layout the retained store at the target width with virtualization
   disabled, paint one complete scene, then replay that scene. The raster
   exporter continues onward into Lui_raster; this module instead evaluates
   the same display list into a CGPDFContext. Text is not recovered from
   glyph bitmaps: Text_engine emits a parallel semantic run stream while
   shaping, and each scene Glyphs op replays its matching run group through
   CoreText so the PDF keeps searchable/selectable subsetted fonts. *)

(* The native executable installs its patch-application pipeline here.
   Export-triggered materialization must reach the retained host store in
   the same synchronous operation; merely flushing the LUI application only
   queues patches for the next frame. *)
let apply_generated_patches =
  ref (fun (_ : Lui_protocol.patch_batch list) -> ())

type env = {
  store : unit -> Lui_store.t;
  scale : unit -> float;
  images : Host_images.t;
  live_rect : int -> Lui_scene.rect option;
}

type page_size =
  | A4
  | Letter

type painted = {
  scene : Lui_scene.t;
  target_rect : Lui_scene.rect;
  content_bottom : float;
  rect_of : int -> Lui_scene.rect option;
  text_events : Text_engine.vector_text_event list;
  store_nodes : Lui_store.t;
  target_node : int;
  scope_rows : int list;
}

let find_printable_main_content store =
  (* The scroll container spans the window so the sidebar can overlay it.
     Its keyed main-inner child is the centered reading column; exporting
     the scroll container would scale the page down with two empty window
     margins. Fall back to the PNG boundary for unusual routes without the
     reading column. *)
  let found = ref 0 in
  Lui_store.iter_preorder store (fun id ->
      if !found = 0 && Lui_store.string_prop store id "key" = Some "main-inner" then
        found := id);
  if !found <> 0 then Some !found else Host_export_png.find_main_content store

let node_has_class store id wanted =
  match Lui_store.string_prop store id "style-class" with
  | None -> false
  | Some classes -> List.mem wanted (String.split_on_char ' ' classes)

let pdf_export_excluded store id =
  node_has_class store id "pdf-export-exclude"

let data_attr store id name =
  match Lui_store.string_prop store id "data-attrs" with
  | Some raw -> (
      match List.assoc_opt name (Lui_protocol.data_attrs_decode raw) with
      | Some value when value <> "" -> Some value
      | _ -> None)
  | None -> None

(* Journal days are sections in one shared reading column. Their projection
   rows are not descendants of the section chrome, so page scoping uses the
   data-page-uuid/data-pu vertical span measured after export layout. *)

let paint env ~target ~layout_width () : painted option =
  if not Host_platform.is_macos then None
  else
  let store = env.store () in
  let node_id =
    match target with
    | `Page -> find_printable_main_content store
    | `Page_uuid _ -> find_printable_main_content store
    | `Block uuid -> Host_export_png.find_block_node store uuid
    | `Blocks _ -> None
  in
  match node_id with
  | None -> None
  | Some node_id -> (
      let block_scope =
        match target with
        | `Block _ -> Some (Host_export_png.scope_for_block_target store node_id)
        | `Page | `Page_uuid _ | `Blocks _ -> None
      in
      let live =
        match env.live_rect node_id with
        | Some _ as live -> live
        | None -> (
            (* A selected root can be outside the interactive viewport and
               therefore have no live frame yet. Its export width still comes
               from the reading column; the offscreen relayout below computes
               the root's own geometry. *)
            match target with
            | `Block _ -> (
                match find_printable_main_content store with
                | Some main -> env.live_rect main
                | None -> None)
            | `Page | `Page_uuid _ | `Blocks _ -> None)
      in
      match live with
      | None -> None
      | Some live ->
        let scale = 1. in
        let logical_w = live.Lui_scene.w /. env.scale () in
        if logical_w < 1. then None
        else begin
          (* PDF user space uses print points. CSS/LUI logical px map to
             paper at 3/4 pt per px (96 px/in against 72 pt/in). Relayout
             at the corresponding print-column width instead of shrinking
             the wide desktop column as a bitmap-like unit. *)
          let width = Float.min logical_w layout_width in
          let height = 100000. in
          let engine = Lui_layout.create () in
          let scene_cell = ref None in
          let text_engine =
            Text_engine.create
              ~scene:(fun () -> Option.get !scene_cell)
              ~scale:(fun () -> scale)
              ~store:(fun () -> store)
          in
          Text_engine.start_vector_text_capture text_engine;
          let measure id text w _h =
            Some (Text_engine.measure_text ~width:w text_engine id text)
          in
          Lui_layout.sync ~scale ~measure
            ~vport:(fun _ -> Some (0., height))
            ~width ~height engine store;
          let rect_of id =
            match Lui_layout.rect engine id with
            | Some r -> r
            | None -> Lui_scene.rect 0. 0. 0. 0.
          in
          let target_r =
            match Lui_layout.rect engine node_id with
            | Some r -> r
            | None -> Lui_scene.rect 0. 0. 0. 0.
          in
          if target_r.Lui_scene.w < 1. || target_r.Lui_scene.h < 1. then None
          else begin
            let export_images =
              let executor job =
                try Lui_resource.executor_domain job with
                | Failure _ -> job ()
              in
              Host_images.create ~executor ~visible:(fun _ -> true) ~defer_webp:true
                ~on_change:(fun _ -> ()) ()
            in
            Fun.protect ~finally:(fun () -> Host_images.dispose export_images) @@ fun () ->
            let export_image_of id =
              match Host_images.image_of export_images id with
              | Some image -> (
                  (* defer_webp stages an animated WebP as dimensions plus an
                     empty pixel buffer so interactive paint can cheaply show
                     a placeholder. PDF needs the real first-frame preview;
                     without this resolution the writer rejects the short
                     buffer and the whole export aborts. *)
                  match Host_images.resolve_export_image export_images image with
                  | Some _ as resolved -> resolved
                  | None -> None)
              | None -> Host_images.image_of env.images id
            in
            (match block_scope with
             | Some scope ->
                 Hashtbl.iter
                   (fun id () ->
                     if Lui_store.kind store id = "image" then
                       Host_images.sync_image_node export_images store id)
                   scope.Host_export_png.target_nodes
             | None -> Host_images.sync_subtree export_images store node_id);
            let deadline = Unix.gettimeofday () +. 10. in
            while Host_images.loading_count export_images > 0
                  && Unix.gettimeofday () < deadline do
              Host_images.pump export_images;
              Unix.sleepf 0.01
            done;
            let image_measure id =
              Option.map
                (fun image ->
                  (float_of_int image.Lui_scene.iw, float_of_int image.Lui_scene.ih))
                (export_image_of id)
            in
            Lui_layout.sync ~scale ~measure ~image_measure
              ~vport:(fun _ -> Some (0., height))
              ~width ~height engine store;
            let target_r =
              match Lui_layout.rect engine node_id with
              | Some r -> r
              | None -> Lui_scene.rect 0. 0. 0. 0.
            in
            (* Journal sections are interleaved with virtualized projection
               rows rather than being their DOM ancestor. Scope by the
               vertical span of rows and chrome carrying the page uuid; replay
               then paginates only that contiguous slice of the shared column. *)
            let target_r, scoped_bottom =
              match target with
              | `Page_uuid uuid ->
                  let top = ref Float.infinity and bottom = ref Float.neg_infinity in
                  Lui_store.iter_preorder ~root:node_id store (fun id ->
                    if data_attr store id "data-page-uuid" = Some uuid
                       || data_attr store id "data-pu" = Some uuid
                    then
                      match Lui_layout.rect engine id with
                      | Some r when r.Lui_scene.w > 0.5 && r.Lui_scene.h > 0.5 ->
                          top := Float.min !top r.Lui_scene.y;
                          bottom := Float.max !bottom (r.Lui_scene.y +. r.Lui_scene.h)
                      | _ -> ());
                  if !top < Float.infinity && !bottom > !top then
                    { target_r with Lui_scene.y = !top; h = !bottom -. !top }, Some !bottom
                  else target_r, None
              | `Page | `Block _ | `Blocks _ -> target_r, None
            in
            let content_bottom = ref (Option.value scoped_bottom ~default:(target_r.Lui_scene.y +. target_r.Lui_scene.h)) in
            (match block_scope with
             | Some scope ->
                 let inner_bottom =
                   Host_export_png.scoped_bottom scope ~exclude:node_id
                     (fun id -> Lui_layout.rect engine id)
                 in
                 if inner_bottom > target_r.Lui_scene.y then
                   content_bottom := inner_bottom
             | None ->
                 let inner_bottom = ref 0. in
                 Lui_store.iter_preorder ~root:node_id store (fun id ->
                     if id <> node_id then
                       match Lui_layout.rect engine id with
                       | Some r ->
                           let b = r.Lui_scene.y +. r.Lui_scene.h in
                           if b > !inner_bottom then inner_bottom := b
                       | None -> ());
                 if !inner_bottom > target_r.Lui_scene.y
                    && !inner_bottom < !content_bottom
                 then content_bottom := !inner_bottom);
            let clear =
              match Theme_vars.color_of "--ls-primary-background-color" with
              | Some c -> c
              | None -> Lui_scene.color 255 255 255 255
            in
            let scene =
              Lui_scene.create
                ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:512 ~h:512)
                ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:512 ~h:512)
            in
            scene.Lui_scene.text <- Text_engine.scene_text_params;
            scene_cell := Some scene;
            let target_entry_ops = ref (-1) in
            let target_nodes =
              match block_scope with
              | Some scope -> scope.Host_export_png.target_nodes
              | None ->
                  let nodes = Hashtbl.create 128 in
                  Lui_store.iter_preorder ~root:node_id store (fun id ->
                      Hashtbl.replace nodes id ());
                  nodes
            in
            let target_ancestors = Hashtbl.create 16 in
            let rec mark_ancestor id =
              if not (Hashtbl.mem target_ancestors id) then begin
                Hashtbl.replace target_ancestors id ();
                match Lui_store.parent store id with
                | Some parent -> mark_ancestor parent
                | None -> ()
              end
            in
            mark_ancestor node_id;
            (match block_scope with
             | Some scope -> List.iter mark_ancestor scope.Host_export_png.row_nodes
             | None -> ());
            let rec hooks =
              Lui_paint.
                { color_of = Theme_vars.color_of
                ; layout =
                    (fun id ->
                      if id = node_id && !target_entry_ops < 0 then
                        target_entry_ops := List.length scene.Lui_scene.ops;
                      Lui_paint.placement_of_rect (rect_of id))
                ; state_of = (fun _ -> Lui_paint.state_neutral)
                ; hidden =
                    (fun id ->
                      pdf_export_excluded store id
                      || ((not (Hashtbl.mem target_nodes id))
                          && not (Hashtbl.mem target_ancestors id)))
                ; scroll_of = (fun _ -> None)
                ; scrollbar_width = default_hooks.scrollbar_width
                ; mounted_children = (fun _ -> None)
                ; text_ops =
                    (fun id r fg s ->
                      Text_engine.text_ops text_engine id r fg s)
                ; text_flow = Text_engine.text_flow text_engine
                ; text_flow_ops = Text_engine.text_flow_ops text_engine
                ; image_of =
                    (fun id ->
                      if Lui_store.kind store id = "image" then
                        export_image_of id
                      else
                        Host_icons.image_of ~hooks store scale id (rect_of id))
                ; image_in =
                    (fun id r ->
                      if Lui_store.kind store id = "image" then
                        export_image_of id
                      else Host_icons.image_of ~hooks store scale id r)
                ; shadow_of =
                    (fun name ->
                      Lui_theme.shadow_of
                        ~resolve:(fun _mode s -> Theme_vars.color_of s)
                        !Theme_vars.mode name)
                }
            in
            let scene_w = int_of_float (Float.ceil (width *. scale)) in
            let scene_h = int_of_float (Float.ceil (Float.min height (!content_bottom +. 2.))) in
            Lui_paint.paint hooks store scene ~width:scene_w ~height:scene_h ~scale ~clear;
            if !target_entry_ops > 0 then begin
              let rec drop n xs =
                if n <= 0 then xs
                else match xs with [] -> [] | _ :: tl -> drop (n - 1) tl
              in
              scene.Lui_scene.ops <- drop !target_entry_ops scene.Lui_scene.ops
            end;
            Some
              { scene
              ; target_rect = target_r
              ; content_bottom = !content_bottom
              ; rect_of = (fun id -> Lui_layout.rect engine id)
              ; text_events = Text_engine.vector_text_events text_engine
              ; store_nodes = store
              ; target_node = node_id
              ; scope_rows =
                  (match block_scope with
                   | Some scope -> scope.Host_export_png.row_nodes
                   | None -> [])
              }
          end
        end)

let point_size = function
  | A4 -> 595.276, 841.890
  | Letter -> 612., 792.

let margin = 36.

let color_alpha_scaled (c : Lui_scene.color) opacity =
  let a = int_of_float (Float.round (float c.Lui_scene.a *. opacity)) in
  { c with Lui_scene.a = max 0 (min 255 a) }

let radius_of radii =
  let a, b, c, d = radii in
  Float.max (Float.abs a) (Float.max (Float.abs b) (Float.max (Float.abs c) (Float.abs d)))

let border_width widths =
  let a, b, c, d = widths in
  Float.max a (Float.max b (Float.max c d))

let take_text_group ~gstart ~gend ~glyph_array events events_ref =
  match !events_ref with
  | [] -> ()
  | first :: _ ->
      let group = first.Text_engine.vt_group in
      let rec take_prefix acc rest =
        match rest with
        | ev :: tl when ev.Text_engine.vt_group = group -> take_prefix (ev :: acc) tl
        | _ -> List.rev acc, rest
      in
      let group_events, rest = take_prefix [] !events_ref in
      let matches =
        match group_events with
        | [] -> false
        | ev :: _ ->
            let rec bounds i x0 y0 x1 y1 =
              if i >= gend then x0, y0, x1, y1
              else
                let g = glyph_array.(i) in
                let gx1 = g.Lui_scene.gbox.gx +. g.gbox.gw and gy1 = g.gbox.gy +. g.gbox.gh in
                bounds (i + 1) (Float.min x0 g.gbox.gx) (Float.min y0 g.gbox.gy)
                  (Float.max x1 gx1) (Float.max y1 gy1)
            in
            if gend <= gstart then false
            else
              let x0, y0, x1, y1 =
                bounds gstart Float.infinity Float.infinity Float.neg_infinity Float.neg_infinity
              in
              ev.Text_engine.vt_baseline >= y0 -. 4.
              && ev.Text_engine.vt_baseline <= y1 +. 8.
              && ev.Text_engine.vt_x >= x0 -. 32.
              && ev.Text_engine.vt_x <= x1 +. 32.
      in
      if matches then begin
        events_ref := rest;
        List.iter (fun ev -> events ev) group_events
      end

let replay_page pdf scene glyph_array events_ref ~(target : Lui_scene.rect) ~page_y ~clip_bottom ~row_fill_keys ~chrome_colors ~scale ~page_w ~page_h =
  let open Lui_scene in
  let sx x = margin +. ((x -. target.x) *. scale) in
  let sy y = margin +. ((y -. page_y) *. scale) in
  let slen v = v *. scale in
  let xform (r : rect) = sx r.x, sy r.y, slen r.w, slen r.h in
  let printable_w = page_w -. (2. *. margin) in
  let printable_h = page_h -. (2. *. margin) in
  let content_clip_h = Float.min printable_h ((clip_bottom -. page_y) *. scale) in
  let clip_bottom_y = margin +. content_clip_h in
  let visible_vertical y h = y < clip_bottom_y && y +. h > margin in
  Host_pdf_writer.begin_page pdf;
  (* White paper outside the fitted content; the scene itself carries the
     application background rectangle when the tree paints one. *)
  Host_pdf_writer.fill_box pdf ~x:0. ~y:0. ~w:page_w ~h:page_h ~radius:0.
    ~fill:(Lui_scene.color 255 255 255 255) ~stroke:(Lui_scene.color 0 0 0 0) ~stroke_width:0.;
  Host_pdf_writer.push_clip pdf [| margin; margin; printable_w; content_clip_h; 0. |];
  let draw_fill (f : fill_op) =
    let x, y, w, h = xform f.frect in
    let opacity = f.fopacity in
    let fill = color_alpha_scaled f.fcolor opacity in
    let stroke = color_alpha_scaled f.fborder_color opacity in
    let stroke_width = slen (border_width f.fborder) in
    (* Selection and recent-edit fills are interaction state, not document
       content. They vertically match a block row and horizontally cover it;
       nested rows paint the highlight full-width while their layout frame is
       indented. Inline or child content backgrounds have different geometry
       and still print. *)
    let chrome_color =
      List.exists
        (fun (c : Lui_scene.color) ->
          c.r = f.fcolor.r && c.g = f.fcolor.g && c.b = f.fcolor.b)
        chrome_colors
    in
    let row_frame =
      match Hashtbl.find_opt row_fill_keys (f.frect.y, f.frect.h) with
      | Some (row_x, row_w) ->
          f.frect.x <= row_x +. 0.5
          && f.frect.x +. f.frect.w >= row_x +. row_w -. 0.5
      | None -> false
    in
    let row_chrome = fill.Lui_scene.a > 0 && chrome_color && row_frame in
    if visible_vertical y h && not row_chrome then
      Host_pdf_writer.fill_box pdf ~x ~y ~w ~h
        ~radius:(slen (radius_of f.fradii)) ~fill ~stroke ~stroke_width
  in
  let draw_vector (v : vector_op) =
    Array.iter
      (fun span ->
        let x, y, w, h = xform span.vsrect in
        let opacity = v.vopacity *. span.vsalpha in
        if visible_vertical y h then
          Host_pdf_writer.fill_box pdf ~x ~y ~w ~h ~radius:0.
            ~fill:(color_alpha_scaled v.vcolor opacity)
            ~stroke:(Lui_scene.color 0 0 0 0) ~stroke_width:0.)
      v.vspans
  in
  let draw_image (op : image_op) =
    let x, y, w, h = xform op.irect2 in
    let img = op.iimage in
    if visible_vertical y h then begin
      let needed = img.iw * img.ih * 4 in
      if img.iw > 0 && img.ih > 0 && Bytes.length img.ipix >= needed then
        Host_pdf_writer.draw_image pdf
          [| x; y; w; h; op.isrc.x; op.isrc.y; op.isrc.w; op.isrc.h; op.iopacity; 0. |]
          img.ipix img.iw img.ih
      else
        (* A damaged or deferred bitmap must never abort the document. Keep
           the image frame visible as a bordered placeholder; the surrounding
           alt/caption text remains selectable document text. *)
        Host_pdf_writer.fill_box pdf ~x ~y ~w ~h ~radius:0.
          ~fill:(Lui_scene.color 128 128 128 32)
          ~stroke:(Lui_scene.color 128 128 128 180)
          ~stroke_width:1.
    end
  in
  let draw_text_group (g : glyphs_op) =
    take_text_group ~gstart:g.gstart ~gend:g.gend ~glyph_array
      (fun ev ->
        let x = sx ev.Text_engine.vt_x in
        let baseline = sy ev.Text_engine.vt_baseline in
        let color = color_alpha_scaled ev.vt_color g.gopacity in
        if baseline >= margin && baseline <= clip_bottom_y then
          Host_pdf_writer.draw_text pdf
            (Host_pdf_writer.text_geometry ~x ~baseline ~font_scale:scale color)
            ev.vt_font ev.vt_text)
      events_ref
  in
  List.iter
    (fun op ->
      match op with
      | Fill f -> draw_fill f
      | Vector v -> draw_vector v
      | Image image -> draw_image image
      | Push_clip clip ->
          let x, y, w, h = xform clip.crect in
          Host_pdf_writer.push_clip pdf [| x; y; w; h; slen (radius_of clip.cradii) |]
      | Pop_clip -> Host_pdf_writer.pop_clip pdf
      | Glyphs glyphs -> draw_text_group glyphs
      | Shadow _ | Effect _ | Hole _ -> ())
    scene.ops;
  Host_pdf_writer.pop_clip pdf;
  Host_pdf_writer.end_page pdf

let is_block_row_node store id =
  Host_export_png.node_has_class store id "ls-block"
  ||
  (match Lui_store.string_prop store id "accessibility-identifier" with
   | Some identifier -> String.starts_with ~prefix:"ls-block-" identifier
   | None -> false)

type block_row = {
  row_x : float;
  row_top : float;
  row_w : float;
  row_bottom : float;
}

let scoped_row_ids painted =
  match painted.scope_rows with
  | [] ->
      let rows = ref [] in
      Lui_store.iter_preorder ~root:painted.target_node painted.store_nodes (fun id ->
          if is_block_row_node painted.store_nodes id then rows := id :: !rows);
      List.rev !rows
  | rows -> rows

let block_rows painted =
  let rows = ref [] in
  List.iter
    (fun id ->
      match painted.rect_of id with
      | Some r when r.Lui_scene.h > 1. ->
          rows :=
            { row_x = r.Lui_scene.x
            ; row_top = r.y
            ; row_w = r.w
            ; row_bottom = r.y +. r.h
            }
          :: !rows
      | _ -> ())
    (scoped_row_ids painted);
  List.sort_uniq
    (fun a b -> compare (a.row_top, a.row_bottom) (b.row_top, b.row_bottom))
    !rows

let block_bottom painted =
  let bottom = ref 0. in
  List.iter
    (fun id ->
      match painted.rect_of id with
      | Some r when r.Lui_scene.h > 1. ->
          bottom := Float.max !bottom (r.Lui_scene.y +. r.Lui_scene.h)
      | _ -> ())
    (scoped_row_ids painted);
  !bottom

let page_starts ~top ~bottom ~span rows =
  let rec loop start acc =
    if start >= bottom then List.rev acc
    else if start +. span >= bottom then List.rev (start :: acc)
    else begin
      let limit = start +. span in
      (* Break before the first row whose own bottom would cross the
         printable frame. Row tops are document boundaries; choosing only
         their tops clips a wrapped row at the foot and then repeats it on
         the next page. *)
      let overflow =
        List.find_opt
          (fun row -> row.row_top > start +. 1. && row.row_bottom > limit -. 0.5)
          rows
      in
      match overflow with
      | None -> loop limit (start :: acc)
      | Some row when row.row_top > start +. 8. && row.row_top < bottom ->
          loop row.row_top (start :: acc)
      | Some _ ->
          (* A row taller than the remaining/full frame cannot be placed
             whole. Hard clipping is the documented fallback for oversized
             content. *)
          loop limit (start :: acc)
    end
  in
  loop top []

let render_to_file env ~target ~(page_size : page_size) path =
  let page_w, page_h = point_size page_size in
  let printable_w = page_w -. (2. *. margin) in
  let printable_h = page_h -. (2. *. margin) in
  let px_to_pt = 0.75 in
  let layout_width = printable_w /. px_to_pt in
  match paint env ~target ~layout_width () with
  | None -> false
  | Some painted ->
      let target = painted.target_rect in
      if target.Lui_scene.w < 1. then false
      else begin
        let scale = Float.min px_to_pt (printable_w /. target.Lui_scene.w) in
        let span = printable_h /. scale in
        let rows = block_rows painted in
        let row_fill_keys = Hashtbl.create (List.length rows) in
        List.iter
          (fun row ->
            Hashtbl.replace row_fill_keys
              (row.row_top, row.row_bottom -. row.row_top)
              (row.row_x, row.row_w))
          rows;
        let chrome_colors =
          List.filter_map Theme_vars.color_of
            [ "var(--ls-block-highlight-color)"
            ; "var(--ls-secondary-background-color, var(--lx-gray-03))"
            ]
        in
        let semantic_bottom = block_bottom painted in
        let bottom =
          if semantic_bottom > target.Lui_scene.y then
            Float.min painted.content_bottom (semantic_bottom +. 12.)
          else painted.content_bottom
        in
        let starts = page_starts ~top:target.Lui_scene.y ~bottom ~span rows in
        let pdf = Host_pdf_writer.create path page_w page_h in
        Fun.protect
          ~finally:(fun () -> Host_pdf_writer.close pdf)
          (fun () ->
            let glyph_array = Array.of_list painted.scene.Lui_scene.glyphs in
            let starts_array = Array.of_list starts in
            Array.iteri
              (fun index page_y ->
                (* Clip/cull at the next block start rather than the physical
                   frame bottom. Otherwise the first row of the next page is
                   partially replayed at the foot of this page before being
                   repeated whole after the break. *)
                let clip_bottom =
                  if index + 1 < Array.length starts_array then starts_array.(index + 1)
                  else bottom
                in
                (* Replay is whole-scene per page with the printable frame as
                   the clip. Start each page with the complete semantic-text
                   queue so text below a page break is still available when
                   its Glyphs op is replayed in that page's translated frame. *)
                let events_ref = ref painted.text_events in
                replay_page pdf painted.scene glyph_array events_ref ~target ~page_y ~clip_bottom ~row_fill_keys ~chrome_colors ~scale ~page_w ~page_h)
              starts_array);
        true
      end

let read_file path =
  In_channel.with_open_bin path (fun ic ->
      really_input_string ic (in_channel_length ic))

(* Render only the first page of the finished PDF. This validates the same
   bytes the user will save and gives the export dialog a real document
   preview without rasterizing the whole document. *)
let first_page_png payload =
  let path = Filename.temp_file "logseq-export-preview-" ".pdf" in
  Fun.protect
    ~finally:(fun () -> try Sys.remove path with Sys_error _ -> ())
    (fun () ->
      let oc = open_out_bin path in
      Fun.protect ~finally:(fun () -> close_out_noerr oc)
        (fun () -> output_string oc payload);
      try
        let ppm = Host_pdf.render_ppm path 1 1. in
        match Host_image.decode ppm with
        | Ok image ->
            let rgba = Host_png.unpremultiply image.Lui_scene.ipix in
            Some
              (Host_png.encode_compressed ~w:image.Lui_scene.iw
                 ~h:image.Lui_scene.ih rgba)
        | Error _ -> None
      with _ -> None)

let with_first_page_preview payload =
  (payload, first_page_png payload)

let render_single env ~target ~page_size () =
  let path = Filename.temp_file "logseq-export-" ".pdf" in
  (try Sys.remove path with Sys_error _ -> ());
  let result = render_to_file env ~target ~page_size path in
  if not result then begin
    (try Sys.remove path with Sys_error _ -> ());
    None
  end else begin
    let bytes = read_file path in
    (try Sys.remove path with Sys_error _ -> ());
    Some (with_first_page_preview bytes)
  end

let fresh_pdf_path () =
  let path = Filename.temp_file "logseq-export-" ".pdf" in
  (try Sys.remove path with Sys_error _ -> ());
  path

let render_blocks env uuids ~page_size =
  let inputs = ref [] in
  let output = ref None in
  let cleanup () =
    List.iter (fun path -> try Sys.remove path with Sys_error _ -> ()) !inputs;
    Option.iter (fun path -> try Sys.remove path with Sys_error _ -> ()) !output
  in
  Fun.protect ~finally:cleanup (fun () ->
    List.iter
      (fun uuid ->
        let path = fresh_pdf_path () in
        if render_to_file env ~target:(`Block uuid) ~page_size path then
          inputs := path :: !inputs
        else (try Sys.remove path with Sys_error _ -> ()))
      uuids;
    match List.rev !inputs with
    | [] -> None
    | [ path ] -> Some (with_first_page_preview (read_file path))
    | paths ->
        let merged = fresh_pdf_path () in
        output := Some merged;
        if Host_pdf_writer.merge_files (Array.of_list paths) merged then
          Some (with_first_page_preview (read_file merged))
        else None)

let flush_materialization change =
  let batches = Native_embed.with_entry_lock (fun () ->
    change ();
    Native_embed.flush ();
    Native_embed.take_patches_dbg "pdf-export") in
  !apply_generated_patches batches

let with_materialized_rows f =
  Fun.protect
    ~finally:(fun () -> flush_materialization Lazy_children.export_windows_end)
    (fun () ->
      flush_materialization Lazy_children.export_windows_begin;
      f ())

let render env ~target ~page_size () =
  with_materialized_rows (fun () ->
    match target with
    | `Blocks uuids -> render_blocks env uuids ~page_size
    | (`Page | `Page_uuid _ | `Block _) as target ->
        render_single env ~target ~page_size ())
