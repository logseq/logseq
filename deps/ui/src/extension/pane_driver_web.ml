(* Browser driver for pane motion. The panes themselves move, clipped to
   their frame. Copies stand in only for a pane that has already left the
   layout or that hangs from the pointer. *)

module M = Pane_motion

type element
type style
type box = { left : float; top : float; width : float; height : float }

external query_all : string -> element Js.Array.array_like = "querySelectorAll"
  [@@mel.scope "document"]
external by_id : string -> element Js.nullable = "getElementById" [@@mel.scope "document"]
external create : string -> element = "createElement" [@@mel.scope "document"]
external body : element = "body" [@@mel.scope "document"]
external append : element -> element -> unit = "appendChild" [@@mel.send]
external prepend : element -> element -> unit = "prepend" [@@mel.send]
external remove : element -> unit = "remove" [@@mel.send]
external box : element -> box = "getBoundingClientRect" [@@mel.send]
external style : element -> style = "style" [@@mel.get]
external computed : element -> style = "getComputedStyle"
external property : style -> string -> string = "getPropertyValue" [@@mel.send]
external set_property : style -> string -> string -> unit = "setProperty" [@@mel.send]
external remove_property : style -> string -> string = "removeProperty" [@@mel.send]
external attribute : element -> string -> string Js.nullable = "getAttribute" [@@mel.send]
external set_attribute : element -> string -> string -> unit = "setAttribute" [@@mel.send]
external remove_attribute : element -> string -> unit = "removeAttribute" [@@mel.send]
external set_text : element -> string -> unit = "textContent" [@@mel.set]
external set_class : element -> string -> unit = "className" [@@mel.set]
external clone : element -> bool -> element = "cloneNode" [@@mel.send]
external find : element -> string -> element Js.nullable = "querySelector" [@@mel.send]
external descendants : element -> string -> element Js.Array.array_like = "querySelectorAll"
  [@@mel.send]
external scroll_top : element -> float = "scrollTop" [@@mel.get]
external set_scroll_top : element -> float -> unit = "scrollTop" [@@mel.set]
external scroll_left : element -> float = "scrollLeft" [@@mel.get]
external set_scroll_left : element -> float -> unit = "scrollLeft" [@@mel.set]
external text_content : element -> string = "textContent" [@@mel.get]
external connected : element -> bool = "isConnected" [@@mel.get]
external microtask : (unit -> unit) -> unit = "queueMicrotask"
external request_frame : (float -> unit) -> int = "requestAnimationFrame"

let array = Js.Array.from
let set el name value = set_property (style el) name value
let clear el name = ignore (remove_property (style el) name)
let px v = Js.Float.toFixed ~digits:2 v ^ "px"
let num v = Js.Float.toFixed ~digits:5 v

(* Unlike [visibility], this keeps the element focusable. *)
let conceal el = set_property (style el) "filter" "opacity(0)"
let reveal el = ignore (remove_property (style el) "filter")
let rect el : M.rect = let b = box el in { x = b.left; y = b.top; w = b.width; h = b.height }

(* ---------- state ---------- *)

type moving = {
  element : element;
  track : M.track;
  plate : element option;
  rise : M.track; (* [y]: the document moves when the header comes or goes *)
  mutable final : M.rect;
  mutable shift : float * float; (* the translation already applied *)
}

(* A split and a single page mount different documents. The replaced one
   finishes the motion at the new size while its successor loads. *)
type actor = {
  body : element;
  successor : element;
  path : M.track;
  since : float;
  mutable offset : float * float; (* the translation of the live document *)
  mutable swapped : bool;
}

type genie = {
  edge : element;
  sheet : element; (* the page on a wider ground *)
  size : M.rect;
  at_pane : M.rect;
  at_thumb : unit -> M.rect;
  opening : bool;
  thumb : element option;
  revealed : element option;
  since : float;
}

type phase =
  | Held
  | Flying of M.track * int
  | Landed of float (* the live pane shows under the fading card *)
  | Fading of float

type card = {
  paper : element;
  tab : element;
  width : float;
  height : float;
  grab : float * float; (* pointer position on the paper *)
  scale : M.track; (* only [w] is used *)
  fold : M.track;
  tilt : M.tilt;
  mutable px : float;
  mutable py : float;
  mutable last : M.rect;
  mutable phase : phase;
}

let panes : (int, moving) Hashtbl.t = Hashtbl.create 8
let actors : (int, actor) Hashtbl.t = Hashtbl.create 2
let genies : (int, genie) Hashtbl.t = Hashtbl.create 2
let card : card option ref = ref None

(* The last picture of each minimized pane. Its document is unmounted, so
   it would otherwise return blank. *)
let pictures : (int, element * (unit -> unit)) Hashtbl.t = Hashtbl.create 2
let hidden : (int, unit) Hashtbl.t = Hashtbl.create 2

(* A slow frame, for example while a page mounts, pauses the clock instead
   of skipping the start of the motion. *)
let clock = ref 0.
let last_stamp = ref None
let running = ref false

let layer = lazy (
  let el = create "div" in
  set_attribute el "inert" "";
  set_attribute el "aria-hidden" "true";
  set_class el "ls-pane-motion";
  append body el;
  el)

let pane_elements () =
  array (query_all ("[" ^ Pane_driver.pane_attr ^ "]"))
  |> Array.to_list
  |> List.filter_map (fun el ->
    Option.bind (Js.Nullable.toOption (attribute el Pane_driver.pane_attr)) int_of_string_opt
    |> Option.map (fun id -> id, el))

(* The laid-out rectangle, without the translation we added. *)
let final_rect id el : M.rect =
  let r = rect el in
  match Hashtbl.find_opt panes id with
  | Some m when m.element == el -> let dx, dy = m.shift in { r with x = r.x -. dx; y = r.y -. dy }
  | _ -> r

let visible_rect id el =
  match Hashtbl.find_opt panes id with
  | Some m -> M.rect_of m.track
  | None -> rect el

(* A copy keeps its ids for the stylesheet. It is appended last, so lookups
   still find the live element first. *)
let copy el =
  let twin = clone el true in
  remove_attribute twin Pane_driver.pane_attr;
  (* The layer is outside the app, so inherited text styles must come along. *)
  let look = computed el in
  List.iter (fun name -> set twin name (property look name))
    [ "font-family"; "font-size"; "line-height"; "color" ];
  let scrollers root = array (descendants root ".lui-scroll, .ls-pane-scroll, #main-content-container") in
  let originals = scrollers el and copies = scrollers twin in
  twin, fun () ->
    Array.iteri (fun i (source : element) ->
      if i < Array.length copies then begin
        let top = scroll_top source and left = scroll_left source in
        if top > 0. then set_scroll_top copies.(i) top;
        if left > 0. then set_scroll_left copies.(i) left
      end) originals

let reset_copy twin (size : M.rect) =
  List.iter (fun (name, value) -> set twin name value)
    [ "position", "absolute"; "inset", "auto"; "left", "0"; "top", "0"
    ; "width", px size.w; "height", px size.h; "margin", "0"; "opacity", "1"
    ; "transform", "none"; "clip-path", "none"; "filter", "none"; "flex", "none" ]

(* ---------- panes ---------- *)

let finish_pane id m =
  List.iter (clear m.element) [ "transform"; "clip-path"; "will-change"; "border-color";
                                "box-shadow"; "overflow" ];
  List.iter (fun part ->
    Option.iter (fun el -> clear el "transform") (Js.Nullable.toOption (find m.element part)))
    [ ".ls-pane-lead"; ".ls-pane-tail" ];
  Option.iter (fun el -> clear el "transform") (Js.Nullable.toOption (find m.element ".ls-pane-document"));
  Option.iter remove m.plate;
  Hashtbl.remove panes id

let draw_pane canvas id m =
  let frame = M.rect_of m.track and final = m.final in
  let left = M.content_x ~column:(Layout_view.reading_column id) ~frame ~final in
  let dx = left -. final.x and dy = frame.y -. final.y in
  m.shift <- dx, dy;
  let lead = frame.x -. left in
  let tail = frame.x +. frame.w -. (left +. final.w) in
  set m.element "transform" ("translate3d(" ^ px dx ^ "," ^ px dy ^ ",0)");
  set m.element "clip-path" ("inset(0 " ^ px (-.tail) ^ " " ^ px (final.h -. frame.h) ^ " "
    ^ px lead ^ " round 10px)");
  let part name shift =
    Option.iter (fun el -> set el "transform" ("translateX(" ^ px shift ^ ")"))
      (Js.Nullable.toOption (find m.element name)) in
  part ".ls-pane-lead" lead;
  part ".ls-pane-tail" tail;
  if not (Hashtbl.mem actors id) then
    Option.iter (fun el -> set el "transform" ("translateY(" ^ px (M.rect_of m.rise).y ^ ")"))
      (Js.Nullable.toOption (find m.element ".ls-pane-document"));
  Option.iter (fun plate ->
    let c : M.rect = canvas in
    set plate "transform" ("translate3d(" ^ px (frame.x -. c.x) ^ "," ^ px (frame.y -. c.y) ^ ",0)");
    set plate "width" (px (Float.max 0. frame.w));
    set plate "height" (px frame.h);
    set plate "visibility" (if Hashtbl.mem hidden id then "hidden" else "visible")) m.plate

let canvas_rect () = Option.map rect (Js.Nullable.toOption (by_id Pane_driver.canvas_id))

let step_pane canvas id m =
  if not (connected m.element) then finish_pane id m
  else begin
    let final = final_rect id m.element in
    m.final <- final;
    M.retarget ~now:!clock m.track m.track.curve final;
    M.advance ~now:!clock m.track;
    M.advance ~now:!clock m.rise;
    if M.settled m.track then finish_pane id m else draw_pane canvas id m
  end

let start_pane ~delay ~rise canvas curve id el from =
  let final = final_rect id el in
  match Hashtbl.find_opt panes id with
  | Some m when m.element == el ->
      m.final <- final;
      M.retarget ~now:!clock m.track curve final
  | previous ->
      Option.iter (finish_pane id) previous;
      let near a b = Float.abs (a -. b) < 1. in
      if not (near from.M.x final.x && near from.y final.y
              && near from.w final.w && near from.h final.h) then begin
        let plate = Option.map (fun host ->
          let plate = create "div" in
          set_class plate "ls-pane-plate";
          append host plate;
          plate) (Js.Nullable.toOption
            (Js.Nullable.bind (by_id Pane_driver.canvas_id)
              ~f:(fun [@u] canvas -> find canvas ".ls-pane-plates"))) in
        let m = { element = el; track = M.track ~now:(!clock +. delay) curve from final; plate; final;
                  rise = M.track ~now:(!clock +. delay) curve { M.zero with y = rise } M.zero;
                  shift = 0., 0. } in
        set el "will-change" "transform, clip-path";
        set el "border-color" "transparent";
        set el "box-shadow" "none";
        set el "overflow" "visible";
        Hashtbl.replace panes id m;
        draw_pane canvas id m
      end

(* ---------- replaced documents ---------- *)

let document el = Js.Nullable.toOption (find el ".ls-pane-document")

let loading el =
  Js.Nullable.toOption (find el ".lui-spinner") <> None
  || Js.String.includes ~search:(I18n.t "ui/loading") (text_content el)

let longest_wait = 1.

let finish_actor id a =
  remove a.body;
  reveal a.successor;
  clear a.successor "transform";
  Hashtbl.remove actors id

(* The picture and the live document share one path, so the change from one
   to the other does not move anything. *)
let step_actor (canvas : M.rect) id a =
  if not (connected a.successor) then finish_actor id a
  else begin
    let px', py' = match Hashtbl.find_opt panes id with
      | Some m -> m.shift
      | None -> 0., 0. in
    let r = rect a.successor in
    let final = { r with M.x = r.x -. px' -. fst a.offset; y = r.y -. py' -. snd a.offset } in
    M.retarget ~now:!clock a.path a.path.curve final;
    M.advance ~now:!clock a.path;
    if not a.swapped && !clock -. a.since > 0.05
       && (not (loading a.successor) || !clock -. a.since > longest_wait) then begin
      a.swapped <- true;
      remove a.body;
      reveal a.successor
    end;
    if a.swapped && M.settled a.path then finish_actor id a
    else begin
      let frame = M.rect_of a.path in
      let left = M.content_x ~column:(Layout_view.reading_column id) ~frame ~final in
      a.offset <- left -. final.x -. px', frame.y -. final.y -. py';
      set a.successor "transform" ("translate(" ^ px (fst a.offset) ^ "," ^ px (snd a.offset) ^ ")");
      if not a.swapped then begin
        set a.body "width" (px final.w);
        set a.body "height" (px final.h);
        set a.body "transform" ("translate3d(" ^ px (left -. canvas.x) ^ "," ^ px (frame.y -. canvas.y) ^ ",0)");
        set a.body "clip-path" ("inset(0 " ^ px (left +. final.w -. frame.x -. frame.w) ^ " 0 "
          ^ px (frame.x -. left) ^ " round 0 0 10px 10px)");
        conceal a.successor
      end
    end
  end

let start_actor ~delay canvas curve id ~body ~from ~restore_scroll successor =
  Option.iter (finish_actor id) (Hashtbl.find_opt actors id);
  Option.iter (fun host ->
    List.iter (fun (name, value) -> set body name value)
      [ "position", "absolute"; "left", "0"; "top", "0"; "flex", "none"; "filter", "none" ];
    append host body;
    restore_scroll ();
    let a = { body; successor; path = M.track ~now:(!clock +. delay) curve from (rect successor);
              since = !clock; offset = 0., 0.; swapped = false } in
    Hashtbl.replace actors id a;
    step_actor canvas id a)
    (Js.Nullable.toOption (Js.Nullable.bind (by_id Pane_driver.canvas_id)
      ~f:(fun [@u] canvas -> find canvas ".ls-pane-actors")))

(* ---------- minimize ---------- *)

let genie_rows = 28

(* CSS cannot bend a page row by row. The outline is exact. Inside it the
   page takes the closest shear and scale. *)
let draw_genie g =
  let t = M.genie_progress (!clock -. g.since) in
  let p = if g.opening then 1. -. t else t in
  let thumb = g.at_thumb () in
  let rows = Array.init (genie_rows + 1) (fun i ->
    let v = float i /. float genie_rows in
    v, M.genie ~pane:g.at_pane ~thumb p v) in
  let n = float (Array.length rows) in
  let sum f = Array.fold_left (fun acc row -> acc +. f row) 0. rows in
  let center (_, (_, l, r)) = (l +. r) /. 2. in
  let mean_center = sum center /. n in
  let slope = sum (fun ((v, _) as row) -> (v -. 0.5) *. (center row -. mean_center))
    /. sum (fun (v, _) -> (v -. 0.5) *. (v -. 0.5)) in
  let scale_x = Float.max 0.01 (sum (fun (_, (_, l, r)) -> r -. l) /. n /. g.size.w) in
  let _, (top, _, _) = rows.(0) and _, (bottom, _, _) = rows.(genie_rows) in
  let scale_y = Float.max 0.01 ((bottom -. top) /. g.size.h) in
  let origin = mean_center -. slope /. 2. in
  (* The page sits in the middle third of the sheet. *)
  let local (v, (_, x, _)) side =
    let x = match side with `Left -> x | `Right -> let _, (_, _, r) = rows.(int_of_float
      (Float.round (v *. float genie_rows))) in r in
    px ((x -. origin -. slope *. v) /. scale_x +. g.size.w *. 1.5) ^ " " ^ px (v *. g.size.h) in
  let left = Array.map (fun row -> local row `Left) rows in
  let right = Array.map (fun row -> local row `Right) rows in
  let right = Array.init (Array.length right) (fun i -> right.(Array.length right - 1 - i)) in
  set g.sheet "clip-path" ("polygon(" ^ Js.Array.join ~sep:"," (Array.append left right) ^ ")");
  set g.sheet "transform" ("matrix(" ^ String.concat "," (List.map num
    [ scale_x; 0.; slope /. g.size.h; scale_y; origin -. scale_x *. g.size.w *. 1.5; top ]) ^ ")");
  let arrived = M.clamp 0. 1. ((p -. 0.85) /. 0.15) in
  set g.edge "opacity" (num (1. -. arrived));
  Option.iter (fun thumb -> set thumb "opacity" (num arrived)) g.thumb;
  !clock -. g.since < M.genie_duration

let finish_genie id g =
  remove g.edge;
  Option.iter (fun el -> clear el "opacity") g.thumb;
  Option.iter reveal g.revealed;
  Hashtbl.remove hidden id;
  Hashtbl.remove genies id

let start_genie id ~twin ~restore_scroll ~at_pane ~at_thumb ~opening ~thumb ~revealed =
  Option.iter (finish_genie id) (Hashtbl.find_opt genies id);
  let edge = create "div" and sheet = create "div" in
  set_class edge "ls-pane-sheet-edge";
  set_class sheet "ls-pane-sheet";
  set sheet "width" (px (at_pane.M.w *. 3.));
  set sheet "height" (px at_pane.h);
  reset_copy twin at_pane;
  set twin "left" (px at_pane.w);
  append sheet twin;
  append edge sheet;
  append (Lazy.force layer) edge;
  restore_scroll ();
  let g = { edge; sheet; size = at_pane; at_pane; at_thumb; opening; thumb; revealed; since = !clock } in
  Hashtbl.replace genies id g;
  ignore (draw_genie g)

(* ---------- drag card ---------- *)

let one w : M.rect = { x = 0.; y = 0.; w; h = 0. }
let quick = M.Ease_out 0.14

let draw_card c =
  let fold = (M.rect_of c.fold).w in
  let r = c.last in
  let scale = r.w /. c.width in
  let gx, gy = c.grab in
  set c.paper "transform" ("translate3d(" ^ px r.x ^ "," ^ px r.y ^ ",0) translate(" ^ px (gx *. scale)
    ^ "," ^ px (gy *. scale) ^ ") rotate(" ^ num c.tilt.angle ^ "deg) translate("
    ^ px (-.gx *. scale) ^ "," ^ px (-.gy *. scale) ^ ") scale(" ^ num scale ^ ")");
  let fade = match c.phase with
    | Fading since | Landed since -> M.clamp 0. 1. (1. -. (!clock -. since) /. 0.14)
    | _ -> 1. in
  set c.paper "opacity" (num ((1. -. fold) *. fade));
  set c.tab "opacity" (num (fold *. fade));
  set c.tab "transform" ("translate3d(" ^ px (c.px -. 24.) ^ "," ^ px (c.py -. 13.) ^ ",0)")

let place_card c =
  M.advance ~now:!clock c.scale;
  M.advance ~now:!clock c.fold;
  let fold = (M.rect_of c.fold).w in
  let scale = (M.rect_of c.scale).w *. M.lerp 1. 0.3 fold in
  let gx, gy = c.grab in
  c.last <- { x = c.px -. gx *. scale; y = c.py -. gy *. scale;
              w = c.width *. scale; h = c.height *. scale }

let show id =
  Hashtbl.remove hidden id;
  Option.iter reveal (List.assoc_opt id (pane_elements ()))

let hide id =
  Hashtbl.replace hidden id ();
  Option.iter conceal (List.assoc_opt id (pane_elements ()))

let finish_card c =
  remove c.paper;
  remove c.tab;
  (match c.phase with
   | Flying (_, id) -> show id
   | _ -> ());
  card := None

let step_card dt c =
  (match c.phase with
   | Held ->
       M.swing c.tilt ~dt c.px;
       place_card c;
       draw_card c
   | Fading since | Landed since ->
       if !clock -. since >= 0.14 then finish_card c else draw_card c
   | Flying (track, id) ->
       (match List.assoc_opt id (pane_elements ()) with
        | None -> finish_card c
        | Some el ->
            conceal el;
            M.retarget ~now:!clock track track.curve (final_rect id el);
            M.advance ~now:!clock track;
            M.advance ~now:!clock c.fold;
            c.last <- M.rect_of track;
            c.tilt.angle <- c.tilt.angle *. exp (-.dt *. 14.);
            if M.settled track then begin
              show id;
              c.tilt.angle <- 0.;
              c.phase <- Landed !clock
            end;
            draw_card c))

(* ---------- frames ---------- *)

let busy () = Hashtbl.length panes > 0 || Hashtbl.length actors > 0 || Hashtbl.length genies > 0 || Option.is_some !card

let rec frame stamp =
  let now = stamp /. 1000. in
  let dt = match !last_stamp with
    | Some last -> M.clamp 0. (1. /. 30.) (now -. last)
    | None -> 0. in
  last_stamp := Some now;
  clock := !clock +. dt;
  Option.iter (fun canvas ->
    List.iter (fun (id, m) -> step_pane canvas id m)
      (List.of_seq (Hashtbl.to_seq panes));
    List.iter (fun (id, a) -> step_actor canvas id a)
      (List.of_seq (Hashtbl.to_seq actors))) (canvas_rect ());
  List.iter (fun (id, g) -> if not (draw_genie g) then finish_genie id g)
    (List.of_seq (Hashtbl.to_seq genies));
  Option.iter (step_card dt) !card;
  if busy () then ignore (request_frame frame)
  else begin running := false; last_stamp := None end

let run () =
  if not !running then begin
    running := true;
    ignore (request_frame frame)
  end

(* ---------- driver ---------- *)

let curve_of : Pane_driver.move -> M.curve = function
  | Arrange | Cut | Minimize _ | Restore _ -> M.arrange
  | Carry -> M.carry
  | Make_room -> M.make_room

let thumb id = Js.Nullable.toOption (by_id (Pane_driver.thumb_id id))

(* Run [f] on the changed document before it is painted. A flush inside an
   event does nothing until the handler returns, which a microtask follows. *)
let changed change f =
  change ();
  microtask (fun () -> Runtime.flush_now (); f ())

let animate ?flying ?(delay = 0.) ?(arriving = ignore) curve change =
  (* An earlier change can still be waiting to reach the document. *)
  Runtime.flush_now ();
  let mounted = pane_elements () in
  let tops = List.filter_map (fun (id, el) ->
    Option.map (fun body -> id, (rect body).M.y) (document el)) mounted in
  (* Only a page that becomes a pane is mounted again. *)
  let replaced = match mounted with [ _, el ] -> attribute el "data-leaf-id" = Js.Nullable.null
    | _ -> false in
  let before = List.map (fun (id, el) ->
    let body = if replaced then document el else None in
    id, el, visible_rect id el,
    Option.map (fun body -> let twin, restore = copy body in twin, rect body, restore) body)
    mounted in
  changed change (fun () ->
    Option.iter (fun canvas ->
      let after = List.map (fun (id, el) -> id, el, final_rect id el) (pane_elements ())
        |> List.sort (fun (_, _, (a : M.rect)) (_, _, (b : M.rect)) -> Float.compare a.x b.x) in
      let rects = List.map (fun (id, _, r) -> id, r) after in
      let frames = List.map (fun (id, _, r, _) -> id, r) before in
      List.iter (fun (id, el, final) ->
        if Some id <> flying && not (Hashtbl.mem hidden id) then begin
          let known = List.find_opt (fun (other, _, _, _) -> other = id) before in
          let from = match known with
            | Some (_, _, r, _) -> r
            | None when before = [] -> final
            | None -> M.entry ~bounds:canvas frames rects id in
          let rise = match known, document el with
            | Some (_, _, r, _), Some body when List.mem_assoc id tops ->
                List.assoc id tops -. r.y -. (rect body).y +. final.y
            | _ -> 0. in
          start_pane ~delay ~rise canvas curve id el from;
          match known, document el with
          | Some (_, old, _, Some (body, from, restore_scroll)), Some successor
            when old != el ->
              start_actor ~delay canvas curve id ~body ~from ~restore_scroll successor
          | _ -> ()
        end) after) (canvas_rect ());
    arriving ();
    run ())

(* Keep the old picture over the new one until its documents have loaded. *)
let cut change =
  match Js.Nullable.toOption (by_id Pane_driver.canvas_id) with
  | None -> change ()
  | Some canvas ->
      let size = rect canvas in
      let twin, restore_scroll = copy canvas in
      reset_copy twin size;
      set twin "left" (px size.x);
      set twin "top" (px size.y);
      (* Below a card that hangs from the pointer. *)
      prepend (Lazy.force layer) twin;
      restore_scroll ();
      let rec wait frames =
        ignore (request_frame (fun _ ->
          let busy = List.exists (fun (_, el) -> loading el) (pane_elements ()) in
          if frames >= 60 || (frames >= 2 && not busy) then remove twin else wait (frames + 1))) in
      changed change (fun () -> wait 0)

let transition (move : Pane_driver.move) change =
  let curve = curve_of move in
  match move with
  | Minimize id ->
      let sheet = Option.map (fun el ->
          let twin, restore = copy el in twin, visible_rect id el, restore)
          (List.assoc_opt id (pane_elements ())) in
      (* The neighbors follow once the pane is on its way. *)
      animate ~delay:0.06 curve change ~arriving:(fun () ->
        Option.iter (fun (page, at_pane, restore_scroll) ->
          Option.iter (finish_pane id) (Hashtbl.find_opt panes id);
          Hashtbl.iter (fun other _ -> if thumb other = None then Hashtbl.remove pictures other)
            (Hashtbl.copy pictures);
          Hashtbl.replace pictures id (page, restore_scroll);
          let target = thumb id in
          let resting = Option.map rect target in
          start_genie id ~twin:page ~restore_scroll ~at_pane ~opening:false ~thumb:target
            ~revealed:None ~at_thumb:(fun () -> match target with
              | Some el when connected el -> rect el
              | _ -> Option.value resting ~default:at_pane)) sheet)
  | Restore id ->
      let from = Option.map rect (thumb id) in
      Hashtbl.replace hidden id ();
      animate curve change ~arriving:(fun () ->
        match from, List.assoc_opt id (pane_elements ()) with
        | Some thumb_rect, Some el ->
            let twin, restore_scroll = match Hashtbl.find_opt pictures id with
              | Some picture -> picture
              | None -> copy el in
            Hashtbl.remove pictures id;
            start_genie id ~twin ~restore_scroll ~at_pane:(final_rect id el)
              ~at_thumb:(fun () -> thumb_rect) ~opening:true ~thumb:None ~revealed:(Some el);
            Hashtbl.replace hidden id ();
            conceal el
        | _ -> Hashtbl.remove hidden id)
  | Cut -> cut change
  | Arrange | Carry | Make_room -> animate curve change

let header_height = 36.

let lift ~leaf ~tab:slot ~x ~y =
  Option.iter finish_card !card;
  Option.iter (fun el ->
    let r = visible_rect leaf el in
    let from_tab = Option.is_some slot in
    let width = Option.fold ~none:r.w ~some:snd slot in
    let paper = create "div" and tab = create "div" in
    set_class paper "ls-pane-card";
    set_class tab "ls-pane-card-tab";
    set paper "width" (px width);
    set paper "height" (px r.h);
    let twin, restore_scroll = copy el in
    reset_copy twin { r with w = width };
    append paper twin;
    (match slot with
     | None -> hide leaf
     | Some (title, _) ->
         (* The page gets the header it will have in the split. *)
         let header = create "div" in
         set_class header "ls-pane-card-header";
         set_text header title;
         set_text tab title;
         set twin "top" (px header_height);
         set twin "height" (px (r.h -. header_height));
         append paper header);
    let host = Lazy.force layer in
    append host paper;
    append host tab;
    restore_scroll ();
    let grab = if from_tab then 20., 20. else x -. r.x, y -. r.y in
    let start = if from_tab then 0.3 else 1. in
    let c = { paper; tab; width; height = r.h; grab;
              scale = M.track ~now:!clock M.carry (one start) (one M.card_scale);
              fold = M.track ~now:!clock quick (one (if from_tab then 1. else 0.)) (one 0.);
              tilt = M.tilt x; px = x; py = y; last = r; phase = Held } in
    card := Some c;
    place_card c;
    draw_card c;
    run ()) (List.assoc_opt leaf (pane_elements ()))

let drag ~x ~y = Option.iter (fun c -> c.px <- x; c.py <- y) !card

let fold title = Option.iter (fun c ->
  Option.iter (set_text c.tab) title;
  M.retarget ~now:!clock c.fold quick (one (if title = None then 0. else 1.))) !card

let drop ~leaf change =
  match !card, leaf with
  | Some c, Some id ->
      hide id;
      M.retarget ~now:!clock c.fold quick (one 0.);
      c.phase <- Flying (M.track ~now:!clock M.carry c.last c.last, id);
      animate ~flying:id M.carry change ~arriving:(fun () -> hide id)
  | Some c, None ->
      (* The page is a tab now. Tabs switch without motion. *)
      c.phase <- Fading !clock;
      List.iter show (List.of_seq (Hashtbl.to_seq_keys hidden));
      cut change
  | None, _ -> change ()

let install () =
  Pane_driver.installed := { transition; lift; drag; fold; drop }
