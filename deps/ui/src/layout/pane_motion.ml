(* Motion for the pane workspace. This module only computes geometry from
   time. Each platform draws the result: the browser moves the live panes,
   the desktop host moves pictures of them. *)

type rect = { x : float; y : float; w : float; h : float }

type curve =
  | Spring of float (* response in seconds, critically damped *)
  | Ease_out of float (* duration in seconds *)

let arrange = Spring 0.25 (* open, close, minimize, balance *)
let carry = Spring 0.32 (* reorder while dragging, drop *)
let make_room = Ease_out 0.2 (* a dragged tab opens a gap *)

let lerp a b t = a +. (b -. a) *. t
let clamp lo hi v = Float.max lo (Float.min hi v)

(* Cubic Bezier (0, 0, 0.58, 1). The x polynomial is monotonic. *)
let ease_out progress =
  let x = clamp 0. 1. progress in
  let rec solve lo hi n =
    let s = (lo +. hi) /. 2. in
    if n = 0 then s
    else
      let at = s *. s *. (3. *. (1. -. s) *. 0.58 +. s) in
      if at < x then solve s hi (n - 1) else solve lo s (n - 1) in
  if x = 0. || x = 1. then x
  else let s = solve 0. 1. 24 in s *. s *. (3. -. 2. *. s)

(* Position and velocity [t] seconds after leaving [x] at [v]. *)
let follow curve ~x ~v ~target t =
  match curve with
  | Spring response ->
      let w = 2. *. Float.pi /. response in
      let a = x -. target in
      let b = v +. w *. a and decay = exp (-.w *. t) in
      target +. (a +. b *. t) *. decay, (b -. w *. (a +. b *. t)) *. decay
  | Ease_out duration ->
      let at t = lerp x target (ease_out (t /. duration)) in
      let step = 0.002 in
      at t, (at (t +. step) -. at t) /. step

type channel = { mutable at : float; mutable speed : float }
type track = { cx : channel; cy : channel; cw : channel; ch : channel;
               mutable start : rect; mutable push : rect;
               mutable target : rect; mutable curve : curve; mutable began : float }

let rect_of t = { x = t.cx.at; y = t.cy.at; w = t.cw.at; h = t.ch.at }
let zero = { x = 0.; y = 0.; w = 0.; h = 0. }

let track ~now curve (from : rect) target =
  let c at = { at; speed = 0. } in
  { cx = c from.x; cy = c from.y; cw = c from.w; ch = c from.h;
    start = from; push = zero; target; curve; began = now }

let same (a : rect) (b : rect) =
  let near p q = Float.abs (p -. q) < 0.6 in
  near a.x b.x && near a.y b.y && near a.w b.w && near a.h b.h

(* Continue from the visible frame and its velocity. Measured targets carry
   rounding noise, which must not restart the motion on every frame. *)
let retarget ~now track curve target =
  if not (same track.target target) then begin
    track.start <- rect_of track;
    track.push <- { x = track.cx.speed; y = track.cy.speed;
                    w = track.cw.speed; h = track.ch.speed };
    track.target <- target;
    track.curve <- curve;
    track.began <- now
  end

let advance ~now track =
  let t = Float.max 0. (now -. track.began) in
  let step (c : channel) x v target =
    let x, v = follow track.curve ~x ~v ~target t in
    c.at <- x; c.speed <- v in
  let s = track.start and v = track.push and g = track.target in
  step track.cx s.x v.x g.x; step track.cy s.y v.y g.y;
  step track.cw s.w v.w g.w; step track.ch s.h v.h g.h

let settled track =
  let near (c : channel) target = Float.abs (c.at -. target) < 0.4 && Float.abs c.speed < 8. in
  let g = track.target in
  near track.cx g.x && near track.cy g.y && near track.cw g.w && near track.ch g.h

(* A new column grows out of the seam on its left, a stacked pane from below. *)
let entry ~(bounds : rect) before after id =
  let rec left previous = function
    | [] -> previous
    | (other, _) :: _ when other = id -> previous
    | (other, _) :: rest ->
        left (match List.assoc_opt other before with None -> previous | r -> r) rest in
  let target : rect = List.assoc id after in
  let above (other, (r : rect)) =
    Float.abs (r.x -. target.x) < 1. && r.y < target.y && List.mem_assoc other before in
  if List.exists above after then
    { target with y = bounds.y +. bounds.h; h = 0. }
  else
    let x = match left None after with
      | Some (r : rect) -> r.x +. r.w
      | None -> bounds.x in
    { target with x = Float.min x (bounds.x +. bounds.w); w = 0. }

(* The document is laid out once at its final width, and its frame clips
   it. The text keeps the margin it would have at the visible width, so it
   starts where it was and never leaves the pane. *)
let reading_column = 960.
let side_padding = 48.

let content_x ~column ~(frame : rect) ~(final : rect) =
  let margin w = Float.max 0. ((w -. side_padding -. column) /. 2.) in
  frame.x +. margin frame.w -. margin final.w

(* ---------- minimize ---------- *)

(* The spring reaches its end here for the first time. It would swing past
   and come back, which shows as a flash in a thumbnail. *)
let genie_duration = 0.305

let genie_progress t =
  let response = 0.36 and damping = 0.87 in
  let w = 2. *. Float.pi /. response in
  let wd = w *. sqrt (1. -. damping *. damping) in
  let value = 1. -. exp (-.damping *. w *. t)
    *. (cos (wd *. t) +. damping *. w /. wd *. sin (wd *. t)) in
  if t >= genie_duration then 1. else clamp 0. 1. value

(* The outline of the row at [v], 0 at the top and 1 at the bottom. The edge
   nearest the fold leads. Every row follows its own curve toward the thumbnail. *)
let genie ~(pane : rect) ~(thumb : rect) p v =
  let below = thumb.y +. thumb.h /. 2. > pane.y +. pane.h /. 2. in
  let top = lerp pane.y thumb.y (if below then p *. p else p) in
  let bottom = lerp (pane.y +. pane.h) (thumb.y +. thumb.h) (if below then p else p *. p) in
  let s = if below then v else 1. -. v in
  let row = 1. -. Float.pow (1. -. p) (1. +. 0.85 *. s +. 2.2 *. s *. s) in
  let left = lerp pane.x thumb.x row in
  let right = lerp (pane.x +. pane.w) (thumb.x +. thumb.w) row in
  lerp top bottom v, left, right

(* ---------- drag card ---------- *)

let card_scale = 0.65

(* The card hangs from the pointer like a sheet of paper. Its lower edge
   trails the motion and swings back when the pointer stops. *)
type tilt = { mutable angle : float; mutable spin : float;
              mutable last_x : float; mutable speed_x : float }

let tilt x = { angle = 0.; spin = 0.; last_x = x; speed_x = 0. }

let swing t ~dt x =
  if dt > 0. then begin
    let w = 11. and damping = 0.44 in
    let measured = (x -. t.last_x) /. dt in
    t.last_x <- x;
    (* Pointer samples do not line up with frames. *)
    let speed = lerp t.speed_x measured (Float.min 1. (dt /. 0.025)) in
    let push = (speed -. t.speed_x) /. dt in
    t.speed_x <- speed;
    let steps = max 1 (int_of_float (ceil (dt /. 0.004))) in
    let h = dt /. float steps in
    for _ = 1 to steps do
      t.spin <- t.spin +. h *. (w *. w *. (0.00107 *. speed -. t.angle)
        -. 2. *. damping *. w *. t.spin +. 0.00186 *. w *. push);
      t.angle <- clamp (-7.) 7. (t.angle +. h *. t.spin)
    done
  end

let at_rest t = Float.abs t.angle < 0.02 && Float.abs t.spin < 0.2

(* ---------- columns ---------- *)

let workspace_inset = 6
let gap = 5.
let min_pane = 320.

(* A share includes its trailing divider. Count a virtual divider at the
   right edge so hiding a column cannot move unrelated dividers. *)
let widths ~width shares =
  let n = List.length shares in
  let room = width +. gap and minimum = min_pane +. gap in
  if room <= minimum *. float n then List.map (fun _ -> min_pane) shares
  else
    (* Once pinned, a column stays pinned. Work from smallest share up
       without searching the original list for every column. *)
    let rec scale left total = function
      | [] -> 0.
      | share :: rest when share *. left /. total < minimum -. 0.01 ->
          scale (left -. minimum) (total -. share) rest
      | _ -> left /. total in
    let factor = scale room (List.fold_left ( +. ) 0. shares) (List.sort Float.compare shares) in
    List.map (fun share -> Float.max min_pane (share *. factor -. gap)) shares

(* Stacked panes share the height of their column and never overflow it. *)
let min_row = 160.
let heights ~height shares =
  List.map (fun share -> Float.max 0. (share *. (height +. gap) -. gap)) shares

(* A divider scales every row in each subtree by the same factor. *)
let row_ratio ~room ~above ~below ratio =
  let minimum rows =
    let smallest = List.fold_left (fun acc (_, share) -> Float.min acc share)
        1. rows in
    (min_row +. gap) /. smallest in
  let above = minimum above and below = minimum below in
  if above +. below > room then above /. (above +. below)
  else clamp (above /. room) (1. -. below /. room) ratio

let positions sizes =
  let _, placed = List.fold_left_map (fun x w -> x +. w +. gap, (x, w)) 0. sizes in
  placed

(* The slot under the pointer in a row of [count] even columns. *)
let slot ~width ~count x =
  max 0 (min (count - 1) (int_of_float (x /. (Float.max 1. width /. float count))))

type resize = Sizes of float list | Collapse of int

(* Move the divider after column [index]. Only its two neighbors change.
   Pulling well past the minimum puts the squeezed pane away. *)
let resize sizes index delta =
  let a = List.nth sizes index and b = List.nth sizes (index + 1) in
  let wanted = a +. delta in
  if wanted < min_pane *. 0.4 then Collapse index
  else if a +. b -. wanted < min_pane *. 0.4 then Collapse (index + 1)
  else
    let a' = clamp min_pane (a +. b -. min_pane) wanted in
    Sizes (List.mapi (fun i w ->
      if i = index then a' else if i = index + 1 then a +. b -. a' else w) sizes)
