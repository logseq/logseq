open Lui_scene
module Tiles = Lui_raster.Tile_renderer

let rows = Tiles.band_height

(* A band can move without repainting if its ordered drawing operations and
   their clips move by exactly the same number of device pixels. Glyph boxes
   are mutated by retained paint, so snapshot the coordinates separately. *)
type band = { mutable draws : (op * clip_op list) list; mutable uncertain : bool }
type frame = {
  width : int; height : int; phase : int; clear : color; text : text_params;
  bands : band array;
  glyphs : glyph array; x : int array; y : int array;
  mask : Atlas.t * int * int;
  color : Atlas.t * int * int;
}

type t = frame option ref
let create () = ref None

let mark (a : Atlas.t) = a, a.gen, a.version

let snapshot (scene : Lui_scene.t) phase =
  let last = (scene.height - 1) / rows in
  let bands = Array.init (last + 1) (fun _ -> {draws=[]; uncertain=false}) in
  let glyphs = Array.of_list scene.glyphs in
  let x = Array.map (fun g -> int_of_float (Float.round g.gbox.gx)) glyphs
  and y = Array.map (fun g -> int_of_float (Float.round g.gbox.gy)) glyphs in
  let clips = ref [] in
  let add op top bottom =
    let first = max 0 top and stop = min scene.height bottom in
    if first < stop then begin
      let draw = op, !clips in
      for i = min last ((first + phase) / rows) to min last ((stop - 1 + phase) / rows) do
        let b = bands.(i) in
        match op with
        | Fill _ | Glyphs _ -> b.draws <- draw :: b.draws
        | _ -> b.uncertain <- true
      done
    end in
  let box op r margin =
    if r.w > 0. && r.h > 0. then
      add op (int_of_float (floor (r.y -. margin))) (int_of_float (ceil (r.y +. r.h +. margin))) in
  List.iter (fun op -> match op with
    | Push_clip clip -> clips := clip :: !clips
    | Pop_clip -> clips := List.tl !clips
    | Fill f -> box op f.frect 1.
    | Glyphs g ->
        let top = ref max_int and bottom = ref min_int in
        for i = g.gstart to g.gend - 1 do
          top := min !top y.(i);
          bottom := max !bottom (y.(i) + glyphs.(i).gvh)
        done;
        add op !top !bottom
    | Image i -> box op i.irect2 1.
    | Vector v -> box op v.vbounds 1.
    | Hole h -> box op h.hrect 1.
    | Shadow s -> if s.sinset then box op s.scast 1. else box op s.srect (1.5 *. s.sblur +. 1.)
    | Effect _ -> invalid_arg "Tile rendering does not support shader effects") scene.ops;
  { width=scene.width; height=scene.height; phase; clear=scene.clear; text=scene.text;
    glyphs; x; y; bands; mask=mark scene.mask_atlas; color=mark scene.color_atlas }

let changes (a, gen, version) (b, _, _) =
  if a != b then [], true else Atlas.changes a ~gen ~version

let unchanged (rects, full) g =
  not full && (rects = [] || not (List.exists (fun r ->
    r.x0 < g.gu + g.guw && r.x1 > g.gu && r.y0 < g.gv + g.gvh && r.y1 > g.gv) rects))

let plain = 0., 0., 0., 0.

let top frame i =
  if i = Array.length frame.bands then frame.height else max 0 (i * rows - frame.phase)

let reusable previous current dy =
  let mask = changes previous.mask current.mask and color = changes previous.color current.color in
  let rec glyphs i j stop =
    if j = stop then true else
    let a = previous.glyphs.(i) and b = current.glyphs.(j) in
    previous.x.(i) = current.x.(j) && previous.y.(i) = current.y.(j) + dy
    && a.gu = b.gu && a.gv = b.gv && a.guw = b.guw && a.gvh = b.gvh
    && (a.gcolor == b.gcolor || a.gcolor = b.gcolor) && a.gcolored = b.gcolored && a.gsubpixel = b.gsubpixel
    && a.gthin = b.gthin && unchanged (if b.gcolored || b.gsubpixel then color else mask) b
    && glyphs (i+1) (j+1) stop in
  fun index ->
    let old = index + (previous.phase + dy - current.phase) / rows in
    let y0 = top current index and y1 = top current (index+1) in
    (* Vertical edges of a plain background or clip outside both bands
       cannot affect the interior, even when fixed to the viewport. *)
    let same_rect flat (a : rect) (b : rect) =
      let covers (r : rect) start stop = r.y +. 1. <= float start && r.y +. r.h -. 1. >= float stop in
      a.x = b.x && a.w = b.w &&
      ((a.y = b.y +. float dy && a.h = b.h)
       || (flat && covers a (y0+dy) (y1+dy) && covers b y0 y1)) in
    let same_clip a b =
      a.cradii = b.cradii && a.ccontinuous = b.ccontinuous &&
      same_rect (a.cradii = plain) a.crect b.crect in
    let same (a, ca) (b, cb) =
      List.equal same_clip ca cb &&
      match a, b with
      | Fill a, Fill b ->
          a.fpaint = Solid && {a with frect=b.frect} = b &&
          same_rect (a.fradii = plain && a.fborder = plain) a.frect b.frect
      | Glyphs a, Glyphs b ->
          a.gpaint = Solid && b.gpaint = Solid && a.gopacity = b.gopacity
          && a.gend - a.gstart = b.gend - b.gstart && glyphs a.gstart b.gstart b.gend
      | _ -> false in
    old >= 0 && old < Array.length previous.bands
    && top previous old = y0 + dy && top previous (old+1) = y1 + dy
    && not previous.bands.(old).uncertain && not current.bands.(index).uncertain
    && List.equal same previous.bands.(old).draws current.bands.(index).draws

(* Submit the dirty runs together so workers only synchronize once per
   frame. A rectangular clip isolates each run. Each output tile belongs
   to one run, even when the first visible band is only partly on screen. *)
let pack (scene : Lui_scene.t) frame runs =
  let outputs = Array.make ((scene.height + rows - 1) / rows) (0, 0) in
  let count = ref 0 and height = ref 0 and ops = ref [] and glyphs = ref [] in
  let append op = ops := op :: !ops in
  List.iter (fun (first, stop) ->
    let base = ((!height + rows - 1) / rows) * rows in
    let delta = base - first in
    let shift = float delta in
    let h = stop - first in
    height := base + h;
    for j = 0 to (h - 1) / rows do
      outputs.(base / rows + j) <- first + j * rows, min rows (h - j * rows)
    done;
    append (Push_clip {crect=rect 0. (float base) (float scene.width) (float h);
                       cradii=plain; ccontinuous=false});
    List.iter (function
      | Glyphs run ->
          let gstart = !count in
          for i = run.gstart to run.gend - 1 do
            let g = frame.glyphs.(i) and y = frame.y.(i) in
            if y < stop && y + g.gvh > first then begin
              let moved = if delta = 0 then g else
                {g with gbox={g.gbox with gy=float (y + delta)}} in
              glyphs := moved :: !glyphs;
              incr count
            end
          done;
          if gstart < !count then begin
            let ggradient = match run.gpaint with
              | Linear | Oklab -> let x,y,u,v = run.ggradient in x,y+.shift,u,v+.shift
              | _ -> run.ggradient in
            append (Glyphs {run with gstart; gend= !count; ggradient})
          end
      | Fill f when f.frect.y > float stop +. 1.
                 || f.frect.y +. f.frect.h < float first -. 1. -> ()
      | op -> append (if delta = 0 then op else Lui_retained.translate_op 0. shift op)) scene.ops;
    append Pop_clip) runs;
  {scene with height= !height; ops=List.rev !ops; glyphs=List.rev !glyphs}, outputs

let dirty_runs old current dy =
  let reuse = reusable old current dy in
  let runs = ref [] and start = ref 0 in
  let finish i =
    if !start < i then runs := (top current !start, top current i) :: !runs;
    start := i + 1 in
  Array.iteri (fun i _ -> if reuse i then finish i) current.bands;
  finish (Array.length current.bands);
  List.rev !runs

let render ~workers tiles previous ~dy ~phase scene ~emit =
  let old = !previous in
  previous := None;
  let current = snapshot scene phase in
  let full () =
    Tiles.render ~workers tiles scene ~emit:(fun area image ->
      emit area.y0 (area.y1 - area.y0) image) in
  if dy = 0 && phase = 0 then full ()
  else begin
    Tiles.invalidate tiles;
    (match old with
     | Some old when old.width = current.width && old.height = current.height
                     && old.clear = current.clear && old.text = current.text ->
         (match dirty_runs old current dy with
          | [] -> ()
          | [0, h] when h = scene.height -> full ()
          | runs ->
              let packed, outputs = pack scene current runs in
              Tiles.render ~workers tiles packed ~emit:(fun area image ->
                let y, h = outputs.(area.y0 / rows) in
                emit y h image))
     | _ -> full ());
    (* Never compare a stationary scene to the packed coordinates. *)
    Tiles.invalidate tiles
  end;
  previous := Some current
