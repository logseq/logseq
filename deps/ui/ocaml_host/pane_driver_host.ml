(* Desktop driver for pane motion. The document is laid out once, in its
   final place. While panes move, each frame redraws the retained display
   list with the pane's operations shifted and clipped. A pane that has left
   the document is drawn from a picture of it. *)

module M = Pane_motion
module L = Layout_model
open Lui_scene

external halve : Bytes.t -> int -> int -> Bytes.t = "logseq_native_halve_image"
(* destination (pixels, width, height), source (pixels, width, height),
   and the matrix from destination to source pixels *)
external warp : Bytes.t * int * int -> Bytes.t * int * int -> float array -> unit
  = "logseq_native_warp_image"

type picture = { levels : image array; (* each half the size of the last *) pw : float; ph : float }

type moving = {
  track : M.track;
  column : float;
  rise : M.track; (* [y]: the document moves when the header comes or goes *)
}

type genie = {
  sheet : picture;
  at_pane : M.rect;
  at_thumb : M.rect;
  opening : bool;
  pane : int;
  since : float;
}

type phase = Held | Flying of M.track * int | Landed of float | Fading of float

type card_images =
  | Painted of picture * picture
  | Composited of Native_window.overlay * Native_window.overlay

type card = {
  images : card_images;
  width : float;
  height : float;
  grab : float * float;
  zoom : M.track; (* only [w] is used *)
  fold : M.track;
  tilt : M.tilt;
  mutable px : float;
  mutable py : float;
  mutable last : M.rect;
  mutable phase : phase;
  mutable rotated : image option;
}

(* A layout change that waits for its documents. The old picture stays until
   they have loaded, so a remounted page never shows half built. *)
type held = { ops : op array; glyphs : glyph array; segments : (int * (int * int * int)) list }

type pending = {
  mutable revision : int;
  mutable changed : bool;
  mutable quiet : int; (* frames without a change *)
  since : float;
  documents : (int * int) list; (* the node of each mounted document *)
  held : held;
  motion : bool;
  leaving : int option; (* a pane on its way to the header *)
  before : (int * M.rect) list;
  frames : (int * (M.rect * M.rect)) list; (* old place, visible frame *)
  headers : (int * float) list;
  mutable curve : M.curve;
  delay : float;
  start : ((int * M.rect) list -> unit) list;
}

type host = {
  store : unit -> Lui_store.t;
  scene : unit -> Lui_scene.t; (* the last frame *)
  rect_of : int -> Lui_scene.rect option;
  scale : unit -> float;
  color : string -> color;
  composite : bool;
  request_frame : unit -> unit;
  now : unit -> float;
  (* Elements with their own layout transitions must not chase a pane. *)
  snap_layout : unit -> unit;
}

let host : host option ref = ref None
let panes : (int, moving) Hashtbl.t = Hashtbl.create 8
let genies : (int, genie) Hashtbl.t = Hashtbl.create 2
let hidden : (int, unit) Hashtbl.t = Hashtbl.create 2

(* Read with the layout change. Painting cannot call the app's services. *)
let columns : (int, float) Hashtbl.t = Hashtbl.create 8
let column id = Option.value (Hashtbl.find_opt columns id) ~default:M.reading_column
let card : card option ref = ref None
let overlays = ref [||]

(* The last picture of each minimized pane. Its document is unmounted, so
   it would otherwise return while it still loads. *)
let pictures : (int, picture) Hashtbl.t = Hashtbl.create 2
let pending : pending option ref = ref None
let clock = ref 0.
let last_frame = ref None
let settling = ref false

let moving () = Hashtbl.length panes > 0 || Hashtbl.length genies > 0
  || Option.is_some !card || Option.is_some !pending
let active () = moving () || !settling

(* Landing unhides the live document after the scene has been assembled.
   Start its first raster immediately, while the sheet is still opaque. *)
let just_landed () =
  match !card with
  | Some { phase = Landed since; _ } -> since = !clock
  | _ -> false

let changing_layout () = Option.is_some !pending

let header_height = 36.

(* ---------- places ---------- *)

let place h identifier =
  Option.bind (Lui_store.find_identifier (h.store ()) identifier) h.rect_of
  |> Option.map (fun (r : Lui_scene.rect) ->
    let s = h.scale () in
    ({ x = r.x /. s; y = r.y /. s; w = r.w /. s; h = r.h /. s } : M.rect))

let pane_identifier id = Printf.sprintf "leaf-%d" id

let layout () = Runtime.signal_get (Layout_state.get ()).Layout_state.layout

let pane_place h id =
  match place h (pane_identifier id) with
  | Some _ as r -> r
  | None -> if Layout_state.main_leaf_id (layout ()) = id then place h "single-pane" else None

let header_of h id =
  if Lui_store.find_identifier (h.store ()) (pane_identifier id) <> None then header_height else 0.

let places h =
  List.filter_map (fun (leaf : L.leaf) ->
    Option.map (fun r -> leaf.leaf_id, r) (pane_place h leaf.leaf_id)) (L.all_leaves (layout ()))

let visible h =
  List.map (fun (id, r) -> id, match Hashtbl.find_opt panes id with
    | Some m -> M.rect_of m.track
    | None -> r) (places h)

(* ---------- display list ---------- *)

let device s (r : M.rect) = rect_snap (rect (r.x *. s) (r.y *. s) (r.w *. s) (r.h *. s))

let close (a : rect) (b : rect) =
  let near p q = Float.abs (p -. q) < 1.6 in
  near a.x b.x && near a.y b.y && near a.w b.w && near a.h b.h

(* The operations of a pane, from its shadow to the end of its clip. *)
let segment ops (r : rect) =
  let n = Array.length ops in
  let rec find i = if i = n then None else match ops.(i) with
    | Push_clip c when close c.crect r -> Some i
    | _ -> find (i + 1) in
  Option.map (fun clip ->
    let rec stop i depth = if i >= n then n - 1 else match ops.(i) with
      | Push_clip _ -> stop (i + 1) (depth + 1)
      | Pop_clip -> if depth = 1 then i else stop (i + 1) (depth - 1)
      | _ -> stop (i + 1) depth in
    let rec start i = if i > 0 then match ops.(i - 1) with
        | Shadow s when close s.scast r -> start (i - 1)
        | _ -> i else i in
    start clip, clip, stop clip 0) (find 0)

(* Moved glyphs are appended, so the retained runs keep their ranges. *)
type glyphs_out = { mutable source : glyph array; mutable added : glyph list; mutable count : int }

let shift out dx dy op =
  let move (r : rect) = { r with x = r.x +. dx; y = r.y +. dy } in
  match op with
  | Fill f ->
      let g = match f.fpaint, f.fgradient with
        | (Linear | Oklab), (a, b, c, d) -> a +. dx, b +. dy, c +. dx, d +. dy
        | _, g -> g in
      Fill { f with frect = move f.frect; fgradient = g }
  | Shadow f -> Shadow { f with srect = move f.srect; scast = move f.scast }
  | Image f -> Image { f with irect2 = move f.irect2 }
  | Push_clip c -> Push_clip { c with crect = move c.crect }
  | Pop_clip -> Pop_clip
  | Effect f -> Effect { f with edrect = move f.edrect }
  | Hole f -> Hole { f with hrect = move f.hrect }
  | Vector f -> Vector { f with vbounds = move f.vbounds;
      vspans = Array.map (fun s -> { s with vsrect = move s.vsrect }) f.vspans }
  | Glyphs g ->
      let start = out.count in
      for i = g.gstart to min g.gend (Array.length out.source) - 1 do
        let glyph = out.source.(i) in
        out.added <- { glyph with gbox = { glyph.gbox with
          gx = glyph.gbox.gx +. dx; gy = glyph.gbox.gy +. dy } } :: out.added;
        out.count <- out.count + 1
      done;
      let a, b, c, d = g.ggradient in
      Glyphs { g with gstart = start; gend = out.count;
        ggradient = (if g.gpaint = Solid then g.ggradient else a +. dx, b +. dy, c +. dx, d +. dy) }

let bounds glyphs = function
  | Fill f -> Some f.frect
  | Shadow f -> Some f.srect
  | Image f -> Some f.irect2
  | Vector f -> Some f.vbounds
  | Glyphs g when g.gend > g.gstart && g.gend <= Array.length glyphs ->
      let a = glyphs.(g.gstart).gbox and b = glyphs.(g.gend - 1).gbox in
      Some (rect a.gx a.gy (b.gx +. b.gw -. a.gx) (Float.max a.gh b.gh))
  | _ -> None

let inside (r : rect) glyphs op =
  Option.exists (fun (b : rect) ->
    rect_contains r (b.x +. b.w /. 2.) (b.y +. b.h /. 2.)) (bounds glyphs op)

let tail_width = 60.

(* A pane frame between its old and its new place. *)
let draw_pane ?(rise = 0.) out s ~column ~header:height ops (first, clip, last) (final : M.rect) (frame : M.rect) emit =
  let whole = device s final and shown = device s frame in
  let left = M.content_x ~column ~frame ~final in
  let dx = Float.round ((left -. final.x) *. s) and dy = shown.y -. whole.y in
  let lead = Float.round (shown.x -. whole.x) in
  let tail = Float.round (shown.x +. shown.w -. whole.x -. whole.w) in
  let resize (r : rect) = { x = r.x +. lead; y = r.y +. dy; w = r.w +. shown.w -. whole.w;
                            h = r.h +. shown.h -. whole.h } in
  let header = { whole with h = height *. s } in
  let rise = Float.round (rise *. s) in
  for i = first to last do
    emit (match ops.(i) with
      | Shadow f when i < clip -> Shadow { f with srect = resize f.srect; scast = resize f.scast }
      | Push_clip c when i = clip -> Push_clip { c with crect = shown }
      | Fill f when close f.frect whole -> Fill { f with frect = shown }
      | op ->
          let area = match op with
            | Push_clip c -> Some c.crect
            | _ -> bounds out.source op in
          let dx = match area with
            | Some b when rect_contains header (b.x +. b.w /. 2.) (b.y +. b.h /. 2.)
                && b.h <= header.h ->
                if b.x >= whole.x +. whole.w -. tail_width *. s then tail else lead
            | _ -> dx in
          let framed = Option.exists (fun (b : rect) ->
            b.y +. b.h /. 2. < header.y +. header.h || close b whole) area in
          shift out dx (if framed then dy else dy +. rise) op)
  done

(* ---------- pictures ---------- *)

let raster_of_ops scene ~w ~h draw =
  let width = max 1 (int_of_float (ceil w)) and height = max 1 (int_of_float (ceil h)) in
  let part = Lui_scene.create ~mask_atlas:scene.mask_atlas ~color_atlas:scene.color_atlas in
  let out = { source = Array.of_list scene.glyphs; added = []; count = 0 } in
  let ops = ref [] in
  draw out (fun op -> ops := op :: !ops);
  let picture = { part with width; height; scale = scene.scale; clear = color 0 0 0 0;
    ops = List.rev !ops; glyphs = List.rev out.added; effects = scene.effects; wide = scene.wide;
    text = scene.text } in
  Lui_raster.render ~workers:4 ~scene:picture ()

let picture_of_raster (raster : Lui_raster.Image.t) =
  let width = raster.w and height = raster.h in
  let pixels = Lui_raster.Image.rgba raster in
  let rec levels acc pixels w h n =
    let acc = Lui_scene.new_image ~w ~h pixels :: acc in
    if n = 0 || w < 4 || h < 4 then Array.of_list (List.rev acc)
    else levels acc (halve pixels w h) (w / 2) (h / 2) (n - 1) in
  { levels = levels [] pixels width height 3; pw = float width; ph = float height }

let next_overlay = Atomic.make 0

let overlay_of_raster (raster : Lui_raster.Image.t) : Native_window.overlay =
  { key = Atomic.fetch_and_add next_overlay 1; width = raster.w; height = raster.h; pixels = raster.pix;
    x = 0.; y = 0.; w = float raster.w; h = float raster.h;
    anchor_x = 0.; anchor_y = 0.; angle = 0.; opacity = 1. }

let level picture scale =
  let n = Array.length picture.levels in
  let rec pick i s = if i = n - 1 || s > 0.5 then i else pick (i + 1) (s *. 2.) in
  picture.levels.(pick 0 scale)

let fill ?(opacity = 1.) ?(radius = 0.) ?border r color =
  Fill { frect = r; fradii = corners r (radius, radius, radius, radius) false; fcontinuous = false;
    fcolor = color; fpaint = Solid; fcolor2 = color; fgradient = 0., 0., 0., 0.;
    fborder = uniform_border (if border = None then 0. else 2.);
    fborder_color = Option.value border ~default:color; fdashed = false; fwide = 0; fopacity = opacity }

let shadow ?(opacity = 1.) ~radius ~drop ~blur alpha (r : rect) =
  let radii = corners r (radius, radius, radius, radius) false in
  Shadow { srect = { r with y = r.y +. drop }; sradii = radii; scontinuous = false;
    scolor = color 0 0 0 (int_of_float (alpha *. 255.)); sblur = blur; sinset = false; scast = r;
    scast_radii = radii; scast_continuous = false; swide = 0; sopacity = opacity }

let image ?(opacity = 1.) ?(radius = 0.) ?src image r =
  let src = Option.value src ~default:(rect 0. 0. (float image.iw) (float image.ih)) in
  Image { irect2 = r; iradii = corners r (radius, radius, radius, radius) false;
    icontinuous = false; iimage = image; isrc = src; igrayscale = false; iopacity = opacity }

(* The pane as it looks now. *)
let capture h (r : M.rect) =
  let scene = h.scene () and s = h.scale () in
  let ops = Array.of_list scene.ops in
  let place = device s r in
  Option.map (fun (_, clip, last) ->
    raster_of_ops scene ~w:(r.w *. s) ~h:(r.h *. s) (fun out emit ->
      for i = clip to last do emit (shift out (-.place.x) (-.place.y) ops.(i)) done) |> picture_of_raster)
    (segment ops place)

(* Room for the shadow around a card, which turns with it. *)
let margin = 40.
let chip_margin = 20.

(* A card of width [w]. [top] leaves room for the header of a page. *)
let capture_card h (r : M.rect) ~w ~top header =
  let scene = h.scene () and s = h.scale () in
  let ops = Array.of_list scene.ops in
  let place = device s r in
  Option.map (fun (_, clip, last) ->
    let m = margin *. s in
    let sheet = rect m m (Float.round (w *. s)) place.h in
    let radius = 10. *. s in
    raster_of_ops scene ~w:(sheet.w +. 2. *. m) ~h:(sheet.h +. 2. *. m) (fun out emit ->
      emit (shadow ~radius ~drop:(10. *. s) ~blur:(22. *. s) 0.22 sheet);
      emit (fill ~radius sheet (h.color "surface"));
      emit (Push_clip { crect = sheet; ccontinuous = false;
        cradii = corners sheet (radius, radius, radius, radius) false });
      for i = clip to last do
        emit (shift out (m -. place.x) (m +. Float.round (top *. s) -. place.y) ops.(i))
      done;
      header out emit;
      emit Pop_clip;
      emit (fill ~radius ~border:(color 0 0 0 20) sheet (color 0 0 0 0)))) (segment ops place)

(* The words of a header or a tab, moved so they start at [x] and center on [y]. *)
let words h identifier ~x ~y out emit =
  Option.iter (fun (r : M.rect) ->
    let s = h.scale () in
    let area = device s r in
    let start = ref None in
    List.iter (function
      | Glyphs _ as op when inside area out.source op ->
          let b = Option.get (bounds out.source op) in
          if !start = None then start := Some b.x;
          emit (shift out (Float.round (x -. Option.get !start))
            (Float.round (y -. area.y -. area.h /. 2.)) op)
      | _ -> ()) (h.scene ()).ops) (place h identifier)

let words_width h identifier =
  match place h identifier with
  | None -> 0.
  | Some r ->
      let s = h.scale () in
      let area = device s r in
      let glyphs = Array.of_list (h.scene ()).glyphs in
      let low, high = List.fold_left (fun (low, high) -> function
        | Glyphs _ as op when inside area glyphs op ->
            let b = Option.get (bounds glyphs op) in
            Float.min low b.x, Float.max high (b.x +. b.w)
        | _ -> low, high) (infinity, neg_infinity) (h.scene ()).ops in
      if high > low then (high -. low) /. s else 0.

(* ---------- frames ---------- *)

let thumb_place h id = place h (Pane_driver.thumb_id id)

let draw_genie s emit (g : genie) =
  let t = M.genie_progress (!clock -. g.since) in
  let p = if g.opening then 1. -. t else t in
  let at v = M.genie ~pane:g.at_pane ~thumb:g.at_thumb p v in
  let top, _, _ = at 0. and bottom, _, _ = at 1. in
  let y0 = int_of_float (Float.round (top *. s)) in
  let y1 = max (y0 + 1) (int_of_float (Float.round (bottom *. s))) in
  let opacity = 1. -. M.clamp 0. 1. ((p -. 0.85) /. 0.15) in
  let step = 2 in
  let height = float (y1 - y0) in
  let edge = color 0 0 0 30 in
  let rec rows y =
    if y < y1 then begin
      let h = min step (y1 - y) in
      let v = (float (y - y0) +. float h /. 2.) /. height in
      let _, left, right = at v in
      let x = left *. s and w = Float.max 1. ((right -. left) *. s) in
      let img = level g.sheet (Float.min (w /. g.sheet.pw) (height /. g.sheet.ph *. 2.)) in
      let per_row = float img.ih /. height in
      let r = rect x (float y) w (float h) in
      (* The edge is gone when the live pane takes over. *)
      if opacity *. p > 0. then emit (fill ~opacity:(opacity *. Float.min 1. (p *. 5.)) { r with x = x -. 1.; w = w +. 2. } edge);
      if opacity > 0. then emit (image ~opacity img r
        ~src:(rect 0. (float (y - y0) *. per_row) (float img.iw) (float h *. per_row)));
      rows (y + h)
    end in
  rows y0;
  !clock -. g.since < M.genie_duration

let fade_time = 0.14
let one w : M.rect = { x = 0.; y = 0.; w; h = 0. }
let quick = M.Ease_out 0.14

let place_card (c : card) =
  M.advance ~now:!clock c.zoom;
  M.advance ~now:!clock c.fold;
  let scale = (M.rect_of c.zoom).w *. M.lerp 1. 0.3 (M.rect_of c.fold).w in
  let gx, gy = c.grab in
  c.last <- { x = c.px -. gx *. scale; y = c.py -. gy *. scale;
              w = c.width *. scale; h = c.height *. scale }

(* Rotate the paper about the pointer into a buffer just large enough. *)
let draw_rotated s emit paper (c : card) opacity =
  let angle = c.tilt.angle *. Float.pi /. 180. in
  let sin_a = sin angle and cos_a = cos angle in
  let scale = c.last.w /. c.width in
  let gx = fst c.grab *. scale *. s and gy = snd c.grab *. scale *. s in
  let w = c.last.w *. s and h = c.last.h *. s in
  let pad = margin *. scale *. s in
  let corner x y = (x -. gx) *. cos_a -. (y -. gy) *. sin_a, (x -. gx) *. sin_a +. (y -. gy) *. cos_a in
  let points = [ corner (-.pad) (-.pad); corner (w +. pad) (-.pad);
                 corner (-.pad) (h +. pad); corner (w +. pad) (h +. pad) ] in
  let low f = floor (List.fold_left (fun m p -> Float.min m (f p)) infinity points) -. 1. in
  let high f = ceil (List.fold_left (fun m p -> Float.max m (f p)) neg_infinity points) +. 1. in
  let x0 = low fst and y0 = low snd in
  let bw = int_of_float (high fst -. x0) and bh = int_of_float (high snd -. y0) in
  let buffer = match c.rotated with
    | Some i when i.iw >= bw && i.ih >= bh && i.iw < bw * 2 -> i
    | _ ->
        (* Leave room for the next few angles. *)
        let w = bw + 48 and h = bh + 48 in
        let i = Lui_scene.new_image ~w ~h (Bytes.make (w * h * 4) '\000') in
        c.rotated <- Some i;
        i in
  let source = level paper scale in
  let k = float source.iw /. (w +. 2. *. pad) in
  let gx = gx +. pad and gy = gy +. pad in
  let left = c.last.x *. s -. pad +. gx and top = c.last.y *. s -. pad +. gy in
  let ox = Float.round (left +. x0) and oy = Float.round (top +. y0) in
  let fx = ox -. left and fy = oy -. top in
  (* inverse rotation, from buffer pixels to paper pixels *)
  warp (buffer.ipix, buffer.iw, buffer.ih) (source.ipix, source.iw, source.ih)
    [| cos_a *. k; sin_a *. k; (fx *. cos_a +. fy *. sin_a +. gx) *. k;
       -.sin_a *. k; cos_a *. k; (-.fx *. sin_a +. fy *. cos_a +. gy) *. k |];
  image_changed buffer;
  emit (image ~opacity buffer (rect ox oy (float buffer.iw) (float buffer.ih)))

let draw_card s emit (c : card) =
  let fold = (M.rect_of c.fold).w in
  let fade = match c.phase with
    | Fading since | Landed since -> M.clamp 0. 1. (1. -. (!clock -. since) /. fade_time)
    | _ -> 1. in
  let opacity = (1. -. fold) *. fade and chip_opacity = fold *. fade in
  let scale = c.last.w /. c.width in
  let pad = margin *. scale in
  let r = rect ((c.last.x -. pad) *. s) ((c.last.y -. pad) *. s)
      ((c.last.w +. 2. *. pad) *. s) ((c.last.h +. 2. *. pad) *. s) in
  let chip_x = Float.round ((c.px -. 24.) *. s) and chip_y = Float.round ((c.py -. 13.) *. s) in
  match c.images with
  | Composited (paper, chip) ->
      (* Keep both snapshots above the live panes. Rotate around the grip,
         including the transparent shadow margin in the anchor. *)
      let gx, gy = c.grab in
      let paper = { paper with x = r.x; y = r.y; w = r.w; h = r.h;
        anchor_x = (gx +. margin) /. (c.width +. 2. *. margin);
        anchor_y = (gy +. margin) /. (c.height +. 2. *. margin);
        angle = c.tilt.angle *. Float.pi /. 180.; opacity } in
      overlays := if chip_opacity <= 0. then [| paper |] else
        [| paper; { chip with x = chip_x -. chip_margin *. s; y = chip_y -. chip_margin *. s;
                             opacity = chip_opacity } |]
  | Painted (paper, chip) ->
      if opacity > 0. then begin
        if Float.abs c.tilt.angle < 0.05 then emit (image ~opacity (level paper scale) r)
        else draw_rotated s emit paper c opacity
      end;
      if chip_opacity > 0. then begin
        let r = rect chip_x chip_y chip.pw chip.ph in
        emit (shadow ~opacity:chip_opacity ~radius:(13. *. s) ~drop:(4. *. s) ~blur:(7. *. s) 0.14 r);
        emit (image ~opacity:chip_opacity chip.levels.(0) r)
      end

let finish_card (c : card) =
  (match c.phase with Flying (_, id) -> Hashtbl.remove hidden id | _ -> ());
  card := None

let step_card h dt (c : card) =
  match c.phase with
  | Held -> M.swing c.tilt ~dt c.px; place_card c
  | Fading since | Landed since -> if !clock -. since >= fade_time then finish_card c
  | Flying (track, id) ->
      match pane_place h id with
      | None when !pending = None -> finish_card c
      | target ->
          Option.iter (M.retarget ~now:!clock track track.curve) target;
          M.advance ~now:!clock track;
          M.advance ~now:!clock c.fold;
          c.last <- M.rect_of track;
          c.tilt.angle <- c.tilt.angle *. exp (-.dt *. 14.);
          if !pending = None && M.settled track then begin
            (* The live pane is under the card before the card fades. *)
            Hashtbl.remove hidden id;
            c.tilt.angle <- 0.;
            c.phase <- Landed !clock
          end

(* ---------- waiting for documents ---------- *)

let pane_node h id =
  let store = h.store () in
  match Lui_store.find_identifier store (pane_identifier id) with
  | Some _ as node -> node
  | None -> Lui_store.find_identifier store "single-pane"

let document_node h id =
  let store = h.store () in
  let rec last = function [] -> None | [ x ] -> Some x | _ :: rest -> last rest in
  Option.bind (pane_node h id) (fun node ->
    Option.bind (last (Lui_store.child_ids store node)) (fun host ->
      last (Lui_store.child_ids store host)))

let documents h ids =
  List.filter_map (fun id -> Option.map (fun node -> id, node) (document_node h id)) ids

let loading h node =
  let store = h.store () in
  let label = I18n.t "ui/loading" in
  let rec busy id = Lui_store.kind store id = "spinner"
    || Lui_store.string_prop store id "text" = Some label
    || Lui_store.string_prop store id "value" = Some label
    || List.exists busy (Lui_store.child_ids store id) in
  busy node

let hold h =
  let scene : Lui_scene.t = h.scene () and s = h.scale () in
  let ops = Array.of_list scene.ops in
  (* Layout moves glyphs in place. *)
  { ops; glyphs = Array.of_list (List.map (fun g -> { g with gbox = { g.gbox with gx = g.gbox.gx } })
      scene.glyphs);
    segments = List.filter_map (fun (id, r) ->
      Option.map (fun seg -> id, seg) (segment ops (device s r))) (places h) }

let longest_wait = 0.35

let begin_pending h ~now =
  Option.iter (fun p ->
    let revision = Lui_store.revision (h.store ()) in
    if revision <> p.revision then begin
      p.revision <- revision; p.changed <- true; p.quiet <- 0
    end else p.quiet <- p.quiet + 1;
    let after = places h |> List.sort (fun (_, (a : M.rect)) (_, (b : M.rect)) -> Float.compare a.x b.x) in
    let fresh = List.filter (fun (id, node) -> List.assoc_opt id p.documents <> Some node)
        (documents h (List.map fst after)) in
    (* A new width takes a second pass to reach every row. *)
    let ready = p.changed && p.quiet >= 1 && (fresh = []
      || p.quiet >= 2 && not (List.exists (fun (_, node) -> loading h node) fresh)) in
    (* A change without a visible effect must not wait at all. *)
    if ready || (not p.changed && p.quiet >= 3) || now -. p.since > longest_wait then begin
      pending := None;
      let canvas = Option.value (place h Pane_driver.canvas_id) ~default:M.zero in
      if p.motion then List.iter (fun (id, final) ->
        if not (Hashtbl.mem hidden id) then
          match Hashtbl.find_opt panes id with
          | Some m -> M.retarget ~now:!clock m.track p.curve final
          | None ->
              let from = match List.assoc_opt id p.before with
                | Some r -> r
                | None when p.before = [] -> final
                | None -> M.entry ~bounds:canvas p.before after id in
              if not (M.same from final) then
                Hashtbl.replace panes id
                  { track = M.track ~now:(!clock +. p.delay) p.curve from final;
                    column = column id;
                    rise = (let now = header_of h id in
                      let y = Option.value (List.assoc_opt id p.headers) ~default:now -. now in
                      M.track ~now:(!clock +. p.delay) p.curve { M.zero with y } M.zero) }) after;
      List.iter (fun start -> start after) p.start
    end) !pending

(* Redraw the scene for this instant. The caller restores the retained one. *)
let decorate ~now (scene : Lui_scene.t) =
  overlays := [||];
  match !host with
  | Some h when active () ->
      let dt = match !last_frame with
        | Some last -> M.clamp 0. (1. /. 30.) (now -. last)
        | None -> 0. in
      last_frame := Some now;
      clock := !clock +. dt;
      let worked = moving () in
      settling := false;
      begin_pending h ~now;
      let s = h.scale () in
      let ops = Array.of_list scene.ops in
      let source = Array.of_list scene.glyphs in
      let out = { source; added = []; count = Array.length source } in
      let changes = List.filter_map (fun (id, final) ->
        Option.map (fun seg -> id, final, seg) (segment ops (device s final))) (places h) in
      let waiting = Option.map (fun p -> p.held) !pending in
      let changes = List.filter_map (fun (id, final, seg) ->
        if Hashtbl.mem hidden id || waiting <> None then Some (seg, None)
        else Option.bind (Hashtbl.find_opt panes id) (fun m ->
          M.retarget ~now:!clock m.track m.track.curve final;
          M.advance ~now:!clock m.track;
          M.advance ~now:!clock m.rise;
          if M.settled m.track then begin Hashtbl.remove panes id; None end
          else Some (seg, Some (id, m, final)))) changes in
      let shown = places h in
      Hashtbl.iter (fun id _ -> if not (List.mem_assoc id shown) then Hashtbl.remove panes id)
        (Hashtbl.copy panes);
      (* A thumbnail appears as its page arrives. *)
      let fades = Hashtbl.fold (fun id (g : genie) fades ->
        if g.opening then fades else
          let p = M.genie_progress (!clock -. g.since) in
          let r = g.at_thumb in
          (id, device s { x = r.x -. 7.; y = r.y -. 7.; w = r.w +. 14.; h = r.h +. 14. },
           M.clamp 0. 1. ((p -. 0.85) /. 0.15)) :: fades) genies [] in
      let fades = match !pending with
        | Some { leaving = Some id; _ } ->
            Option.fold ~none:fades ~some:(fun (r : M.rect) ->
              (id, device s { x = r.x -. 7.; y = r.y -. 7.; w = r.w +. 14.; h = r.h +. 14. }, 0.)
              :: fades) (thumb_place h id)
        | _ -> fades in
      let result = ref [] in
      let emit op = result := op :: !result in
      (* Old panes take the place of the first new one. *)
      let held = ref waiting in
      let draw_held () = Option.iter (fun (old : held) ->
        held := None;
        out.source <- old.glyphs;
        let frames = Option.fold ~none:[] ~some:(fun p -> p.frames) !pending in
        List.iter (fun (id, (first, clip, last)) ->
          if not (Hashtbl.mem hidden id) then
            match List.assoc_opt id frames with
            | Some (final, frame) when not (M.same final frame) ->
                draw_pane out s ~column:(column id)
                  ~header:(Option.fold ~none:0. ~some:(fun p ->
                    Option.value (List.assoc_opt id p.headers) ~default:0.) !pending) old.ops (first, clip, last) final frame emit
            | _ -> for i = first to last do emit (shift out 0. 0. old.ops.(i)) done) old.segments;
        out.source <- source) !held in
      let rec copy i =
        if i < Array.length ops then
          match List.find_opt (fun ((first, _, _), _) -> first = i) changes with
          | Some (((_, _, last) as seg), change) ->
              draw_held ();
              Option.iter (fun (id, m, final) ->
                draw_pane ~rise:(M.rect_of m.rise).y out s ~column:m.column ~header:(header_of h id)
                  ops seg final (M.rect_of m.track) emit) change;
              copy (last + 1)
          | None ->
              let op = ops.(i) in
              (* The renderer reads an opacity of zero as unset. *)
              (match List.find_opt (fun (_, area, _) -> inside area source op) fades with
               | Some (_, _, 0.) -> ()
               | Some (_, _, alpha) -> emit (Lui_paint.scale_op alpha op)
               | None -> emit op);
              copy (i + 1) in
      copy 0;
      Hashtbl.iter (fun id g -> if not (draw_genie s emit g) then begin
        Hashtbl.remove genies id;
        Hashtbl.remove hidden g.pane
      end) (Hashtbl.copy genies);
      Option.iter (step_card h dt) !card;
      Option.iter (draw_card s emit) !card;
      scene.ops <- List.rev !result;
      if out.added <> [] then scene.glyphs <- scene.glyphs @ List.rev out.added;
      Lui_scene.touch scene;
      (* One more frame returns to the retained list. *)
      if not (moving ()) then begin settling := worked; last_frame := None end
  | _ -> ()

(* ---------- driver ---------- *)

let curve_of : Pane_driver.move -> M.curve = function
  | Arrange | Cut | Minimize _ | Restore _ -> M.arrange
  | Carry -> M.carry
  | Make_room -> M.make_room

let animate h ?(delay = 0.) ?(start = []) ?(motion = true) ?leaving curve change =
  (match !pending with
   | Some p -> p.curve <- curve; pending := Some { p with start = p.start @ start; motion; leaving }
   | None ->
       let before = visible h and at = places h in
       pending := Some { revision = Lui_store.revision (h.store ()); changed = false; quiet = 0;
         since = h.now (); documents = documents h (List.map fst at); held = hold h; motion; leaving; before;
         headers = List.map (fun (id, _) -> id, header_of h id) at;
         frames = List.map2 (fun (id, final) (_, frame) -> id, (final, frame)) at before;
         curve; delay; start });
  h.snap_layout ();
  change ();
  Hashtbl.reset columns;
  List.iter (fun (leaf : L.leaf) ->
    Hashtbl.replace columns leaf.leaf_id (Layout_view.reading_column leaf.leaf_id))
    (L.all_leaves (layout ()));
  h.request_frame ()

let transition h (move : Pane_driver.move) change =
  let curve = curve_of move in
  match move with
  | Minimize id ->
      let page = Option.bind (List.assoc_opt id (visible h)) (fun at ->
        Option.map (fun picture -> at, picture)
          (Option.bind (pane_place h id) (capture h))) in
      animate h ~delay:0.06 ~leaving:id curve change ~start:[ fun _ ->
        Hashtbl.remove panes id;
        Option.iter (fun (at_pane, sheet) ->
          Hashtbl.iter (fun other _ ->
            if thumb_place h other = None then Hashtbl.remove pictures other) (Hashtbl.copy pictures);
          Hashtbl.replace pictures id sheet;
          Option.iter (fun at_thumb ->
            Hashtbl.replace genies id { sheet; at_pane; at_thumb; opening = false; pane = id;
                                        since = !clock }) (thumb_place h id)) page ]
  | Restore id ->
      let from = thumb_place h id in
      Hashtbl.replace hidden id ();
      animate h curve change ~start:[ fun after ->
        match from, List.assoc_opt id after with
        | Some at_thumb, Some at_pane ->
            let picture = match Hashtbl.find_opt pictures id with
              | Some _ as picture -> picture
              | None -> capture h at_pane in
            Hashtbl.remove pictures id;
            (match picture with
             | Some sheet -> Hashtbl.replace genies id { sheet; at_pane; at_thumb; opening = true;
                                                         pane = id; since = !clock }
             | None -> Hashtbl.remove hidden id)
        | _ -> Hashtbl.remove hidden id ]
  | Cut -> animate h ~motion:false curve change
  | Arrange | Carry | Make_room -> animate h curve change

let title_x = 90.

let lift h ~leaf ~tab ~x ~y =
  Option.iter (fun (r : M.rect) ->
    let s = h.scale () in
    let source, width = match tab with
      | Some (_, width) ->
          Printf.sprintf "ws-%d" (layout ()).active_ws, width
      | None -> Printf.sprintf "pane-%d-title" leaf, r.w in
    let top = if tab = None then 0. else header_height in
    let header out emit = if tab <> None then
      words h source ~x:((margin +. title_x) *. s) ~y:((margin +. header_height /. 2.) *. s) out emit in
    let chip =
      let w = Float.min 180. (24. +. words_width h source) in
      let pad = if h.composite then chip_margin *. s else 0. in
      let r = rect pad pad (w *. s) (26. *. s) in
      raster_of_ops (h.scene ()) ~w:(r.w +. 2. *. pad) ~h:(r.h +. 2. *. pad) (fun out emit ->
        if h.composite then
          emit (shadow ~radius:(13. *. s) ~drop:(4. *. s) ~blur:(7. *. s) 0.14 r);
        emit (fill ~radius:(13. *. s) ~border:(color 0 0 0 23) r (h.color "surface"));
        words h source ~x:(pad +. 12. *. s) ~y:(pad +. 13. *. s) out emit) in
    Option.iter (fun paper ->
      let from_tab = tab <> None in
      let grab = if from_tab then 20., 20. else x -. r.x, y -. r.y in
      let images =
        if h.composite then Composited (overlay_of_raster paper, overlay_of_raster chip)
        else Painted (picture_of_raster paper, picture_of_raster chip) in
      let c = { images; width; height = r.h; grab;
                zoom = M.track ~now:!clock M.carry (one (if from_tab then 0.3 else 1.)) (one M.card_scale);
                fold = M.track ~now:!clock quick (one (if from_tab then 1. else 0.)) (one 0.);
                tilt = M.tilt x; px = x; py = y; last = r; phase = Held; rotated = None } in
      if not from_tab then Hashtbl.replace hidden leaf ();
      card := Some c;
      place_card c;
      h.request_frame ()) (capture_card h r ~w:width ~top header)) (pane_place h leaf)

let drag h ~x ~y = Option.iter (fun c -> c.px <- x; c.py <- y; h.request_frame ()) !card

let fold title = Option.iter (fun c ->
  M.retarget ~now:!clock c.fold quick (one (if title = None then 0. else 1.))) !card

let drop h ~leaf change =
  match !card, leaf with
  | Some c, Some id ->
      Hashtbl.replace hidden id ();
      M.retarget ~now:!clock c.fold quick (one 0.);
      c.phase <- Flying (M.track ~now:!clock M.carry c.last c.last, id);
      animate h M.carry change
  | Some c, None ->
      c.phase <- Fading !clock;
      (* The page is a tab now. Tabs switch without motion. *)
      animate h ~motion:false M.carry (fun () -> Hashtbl.reset hidden; change ())
  | None, _ -> change ()

let install h =
  host := Some h;
  Pane_driver.installed := { transition = transition h; lift = lift h; drag = drag h; fold;
                             drop = drop h }
