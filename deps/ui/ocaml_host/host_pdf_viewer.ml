(* Self-drawn PDF viewer extension for the OCaml host. The app owns
   annotation persistence; this module owns only document rasterization,
   viewer geometry, pointer gestures and host events. *)

open Lui_scene

type attrs = {
  path : string;
  identity : string;
  repo : string;
  instance : string;
  filename : string;
  page : int;
  page_request : int;
  scale_text : string;
  theme : string;
  hls_json : Yojson.Safe.t;
  ref_hl : string;
  ref_hl_request : int option;
  can_annotate : bool;
  can_register : bool;
  highlight_mode : bool;
  area_mode : bool;
  colored : bool;
  dashed : bool;
  automenu : bool;
  last_color : string;
  popout : bool;
  toolbar_left : int;
  labels : (string * string) list;
  panel : string;
  command : Yojson.Safe.t option;
}

type geometry = {
  toolbar_h : float;
  content : rect;
  page_margin : float;
  device_scale : float;
}

type drag = {
  node : int;
  area : bool;
  x0 : float;
  y0 : float;
  mutable x1 : float;
  mutable y1 : float;
}

type pending_area_payload = {
  pending_area_id : string;
  pending_area_page : int;
  pending_area_rect : string;
  pending_area_png : string;
}

type menu = {
  node : int;
  hl_id : string;
  copy_text : string option;
  pending_text : string option;
  pending_area : pending_area_payload option;
  menu_x : float;
  menu_y : float;
}

type text_selection = {
  actions : menu;
  pages : (int * Yojson.Safe.t list) list;
}

let last_pointer = ref (0., 0.)

type search = {
  query : string;
  match_case : bool;
  hits : (int * Host_pdf.box list) array;
  mutable selected : int;
}

type reveal = Search_hit of Host_pdf.box list | Bookmark of float * float

type highlight_flash = {
  id : string;
  started : float;
  mutable timer : int option;
}

type viewer_state = {
  mutable anchor_page : int;
  mutable scroll_x : float;
  mutable scroll_y : float;
  mutable keyboard_scroll_focus : int option;
  mutable drag : drag option;
  mutable menu : menu option;
  mutable selection : text_selection option;
  mutable settings_open : bool;
  key : string * string;
  document : Host_pdf.retained option;
  mutable page_request : int;
  mutable scroll_page : int option;
  page_count : int;
  shortcut_keys : Keymap_data.chord;
  page_sizes : (int, float * float) Hashtbl.t;
  mutable rendered_scale : float;
  mutable pending_scale : (string * string) option;
  mutable last_jump : int option;
  mutable highlight_flash : highlight_flash option;
  mutable search : search option;
  mutable search_job : bool Atomic.t option;
  mutable last_command : int option;
  mutable reveal : (int * reveal) option;
  mutable panel_bounds : (int * int * int) option;
  mutable toolbar_layout : (int * int) option * (string * (float * float)) list;
}

let states : (int, viewer_state) Hashtbl.t = Hashtbl.create 4
let has_viewer () = Hashtbl.length states > 0

type cached_page = { image : image; mutable used_at : int }

let image_cache : (string * int * int * bool, cached_page) Hashtbl.t = Hashtbl.create 16
let image_cache_bytes = ref 0
let image_cache_clock = ref 0
let image_cache_limit = 64 * 1024 * 1024

let json_parse text =
  try Some (Yojson.Safe.from_string text) with _ -> None

let string_member json key =
  match json with
  | `Assoc fields -> (
      match List.assoc_opt key fields with
      | Some (`String value) -> value
      | _ -> "")
  | _ -> ""

let bool_string value = value = "true"

let labels_of json =
  match json_parse (string_member json "labels") with
  | Some (`Assoc fields) ->
      List.filter_map
        (fun (key, value) ->
          match value with
          | `String label -> Some (key, label)
          | _ -> None)
        fields
  | _ -> []

let label_of attrs key fallback =
  Option.value (List.assoc_opt key attrs.labels) ~default:fallback

let attrs_of store id =
  match Option.bind (Lui_store.string_prop store id "attrs") json_parse with
  | None -> None
  | Some json ->
      let path = string_member json "path" in
      if path = "" then None
      else
        let hls_json =
          match string_member json "hls" with
          | "" -> `List []
          | text -> (
              match json_parse text with
              | Some (`List _ as value) -> value
              | _ -> `List [])
        in
        let can_annotate = bool_string (string_member json "can_annotate") in
        Some
          {
            path;
            identity = string_member json "identity";
            repo = string_member json "repo";
            instance = string_member json "instance";
            filename = string_member json "filename";
            page = max 1 (try int_of_string (string_member json "page") with _ -> 1);
            page_request = Option.value ~default:0
                (int_of_string_opt (string_member json "page_request"));
            scale_text = string_member json "scale";
            theme = string_member json "theme";
            hls_json;
            ref_hl = string_member json "ref_hl";
            ref_hl_request = int_of_string_opt (string_member json "ref_hl_request");
            can_annotate;
            can_register = bool_string (string_member json "can_register");
            highlight_mode = can_annotate && bool_string (string_member json "hl_mode");
            area_mode = can_annotate && bool_string (string_member json "area_mode");
            colored = bool_string (string_member json "colored");
            dashed = bool_string (string_member json "dashed");
            automenu = bool_string (string_member json "automenu");
            last_color =
              (match string_member json "last_color" with
               | "" -> "yellow"
               | color -> color);
            popout = bool_string (string_member json "popout");
            toolbar_left = Option.value ~default:0
                (int_of_string_opt (string_member json "toolbar_left"));
            labels = labels_of json;
            panel = string_member json "panel";
            command = json_parse (string_member json "command");
          }

let emit_fields id attrs name fields =
  let identity =
    [ "repo", `String attrs.repo; "identity", `String attrs.identity;
      "instance", `String attrs.instance; "nodeId", `Int id ]
  in
  Native_embed.platform_event (name ^ "\n" ^ Yojson.Safe.to_string (`Assoc (identity @ fields)))

let clear_search state =
  Option.iter (fun flag -> Atomic.set flag true) state.search_job;
  state.search_job <- None;
  state.search <- None;
  match state.reveal with
  | Some (_, Search_hit _) -> state.reveal <- None
  | _ -> ()

let clear_highlight_flash state =
  Option.iter (fun flash -> Option.iter Host.clear_timeout flash.timer) state.highlight_flash;
  state.highlight_flash <- None

let dispose_state id state =
  Hashtbl.remove states id;
  clear_search state;
  clear_highlight_flash state;
  let _, path = state.key in
  Option.iter Host_pdf.release state.document;
  if not (Seq.exists (fun other -> snd other.key = path) (Hashtbl.to_seq_values states)) then
    Hashtbl.filter_map_inplace
      (fun (cached_path, _, _, _) page ->
        if cached_path = path then begin
          image_cache_bytes := !image_cache_bytes - Bytes.length page.image.ipix;
          None
        end else Some page)
      image_cache

let release_unmounted store =
  let retired = Hashtbl.fold (fun id state acc ->
    if Lui_store.mem store id && Lui_store.kind store id = "extension:logseq-pdf"
    then acc else (id, state) :: acc) states [] in
  List.iter (fun (id, state) -> dispose_state id state) retired

let jump_to_page state page =
  clear_highlight_flash state;
  state.selection <- None;
  state.menu <- None;
  state.anchor_page <- max 1 (min page state.page_count);
  state.scroll_page <- None;
  state.scroll_x <- 0.;
  state.scroll_y <- 0.

let state_for id attrs =
  let key = (attrs.instance, attrs.path) in
  match Hashtbl.find_opt states id with
  | Some state when state.key = key ->
      if state.page_request <> attrs.page_request then begin
        state.page_request <- attrs.page_request;
        jump_to_page state attrs.page;
        state.drag <- None;
        state.menu <- None;
        state.settings_open <- false
      end;
      state
  | old ->
      Option.iter (dispose_state id) old;
      let page_count, document =
        match Host_pdf.retain attrs.path with
        | count, entry -> max 1 count, Some entry
        | exception _ -> attrs.page, None in
      let state =
        { anchor_page = min attrs.page page_count; scroll_x = 0.; scroll_y = 0.;
          keyboard_scroll_focus = None;
          drag = None; menu = None; selection = None; settings_open = false; key; page_count;
          document; shortcut_keys = Keymap_data.chord ();
          page_request = attrs.page_request; scroll_page = None; page_sizes = Hashtbl.create 16;
          rendered_scale = 0.; pending_scale = None; last_jump = None;
          highlight_flash = None;
          search = None; search_job = None; last_command = None; reveal = None;
          panel_bounds = None; toolbar_layout = (None, []) }
      in
      Hashtbl.replace states id state;
      state

let numeric_scale value =
  try
    let scale = float_of_string (String.trim value) in
    if Float.is_finite scale && scale > 0. then Some scale else None
  with _ -> None

let min_zoom_scale = 0.05
let max_zoom_scale = 5.

(* Use the requested scale for geometry while the app echoes pdf-scale. *)
let zoom_attrs state attrs =
  match state.pending_scale with
  | Some (previous, next) when attrs.scale_text = previous ->
      { attrs with scale_text = next }
  | _ ->
      state.pending_scale <- None;
      attrs

let request_scale id state attrs scale_text =
  state.pending_scale <- Some (attrs.scale_text, scale_text);
  emit_fields id attrs "pdf-scale" [ "scale", `String scale_text ]

let logical ctx value = value *. ctx.Lui_paint.scale

let button_names attrs =
  let annotation =
    if attrs.can_annotate || attrs.can_register then [ "area"; "highlight" ] else []
  in
  let annots = if attrs.can_annotate || attrs.can_register then [ "annots" ] else [] in
  [ "settings" ]
  @ annotation
  @ [ "zoom-out"; "zoom-in"; "auto-fit" ]
  @ [ "outline"; "search" ]
  @ annots
  @ [ "popout"; "pager-space"; "prev"; "next"; "close" ]

let button_width scale fit = function
  | "pager-space" -> 68. *. scale *. fit
  | "close" -> 48. *. scale *. fit
  | _ -> float Pdf.toolbar_button_size *. scale *. fit

let button_rows ctx attrs width =
  let s = ctx.Lui_paint.scale in
  let gap = 4. *. s in
  let max_width = Float.max 0. (width -. (16. *. s)) in
  let first_width = Float.max 0. (max_width -. (float attrs.toolbar_left *. s)) in
  let width_of items =
    List.fold_left (fun sum (_, width) -> sum +. width) 0. items
    +. (gap *. float_of_int (max 0 (List.length items - 1)))
  in
  let rec wrap available current current_width rows = function
    | [] ->
        if current = [] then List.rev rows else List.rev (List.rev current :: rows)
    | (name, width) :: rest ->
        let next_width =
          if current = [] then width else current_width +. gap +. width
        in
        if next_width > available && (current <> [] || available < max_width) then
          wrap max_width [] 0. (List.rev current :: rows) ((name, width) :: rest)
        else wrap available ((name, width) :: current) next_width rows rest
  in
  let items = List.map (fun name -> name, button_width s 1. name) (button_names attrs) in
  if width_of items <= first_width then [ items ]
  else
    let rec split before = function
      | [] -> (List.rev before, [])
      | (("pager-space", _) as item) :: rest -> (List.rev before, item :: rest)
      | item :: rest -> split (item :: before) rest
    in
    let actions, pager = split [] items in
    wrap first_width [] 0. [] actions @ wrap max_width [] 0. [] pager

let toolbar_row_pitch = 32.

let toolbar_height ctx attrs width =
  let s = ctx.Lui_paint.scale in
  let rows = max 1 (List.length (button_rows ctx attrs width)) in
  (float Chrome.header_height +. (float (rows - 1) *. toolbar_row_pitch)) *. s

let panel_bounds ctx frame toolbar_h =
  let scale = ctx.Lui_paint.scale in
  ( int_of_float (toolbar_h /. scale) + 2,
    max 0 (int_of_float (frame.w /. scale) - 12),
    max 0 (int_of_float ((frame.h -. toolbar_h) /. scale) - 12) )

let panel_bounds_fields (top, width, height) =
  [ "top", `Int top; "width", `Int width; "height", `Int height ]

let page_size state attrs page =
  match Hashtbl.find_opt state.page_sizes page with
  | Some size -> size
  | None ->
      let size = try Host_pdf.page_size attrs.path page with _ -> (612., 792.) in
      let width, height = size in
      let size =
        if Float.is_finite width && Float.is_finite height && width > 0. && height > 0.
        then size else (612., 792.)
      in
      Hashtbl.add state.page_sizes page size;
      size

let bounded_raster_scale state attrs page scale =
  let width, height = page_size state attrs page in
  (* Respect the native texture size and fit each RGBA page in the cache budget.
     The page geometry keeps the requested zoom independently of raster resolution. *)
  let edge_limit = 16_384. /. Float.max width height in
  let area_limit = sqrt (float (image_cache_limit / 4) /. (width *. height)) in
  Float.min scale (Float.min edge_limit area_limit)

let geometry ctx attrs r =
  let s = ctx.Lui_paint.scale in
  let toolbar_h = toolbar_height ctx attrs r.w in
  let margin = 12. *. s in
  let content = rect r.x (r.y +. toolbar_h) r.w (Float.max 0. (r.h -. toolbar_h)) in
  { toolbar_h; content; page_margin = margin; device_scale = s }

let page_scale state attrs geom page =
  let s = geom.device_scale and margin = geom.page_margin and content = geom.content in
  let page_width, page_height = page_size state attrs page in
  let fit_width =
    if page_width > 0. && content.w > (2. *. margin) then
      (content.w -. (2. *. margin)) /. (page_width *. s)
    else 1.
  in
  let fit_height =
    if page_height > 0. && content.h > (2. *. margin) then
      (content.h -. (2. *. margin)) /. (page_height *. s)
    else 1.
  in
  match String.trim attrs.scale_text with
    | "page-actual" -> 1.
    | "page-width" -> fit_width
    | "page-height" -> fit_height
    | "page-fit" -> Float.min fit_width fit_height
    | "" | "auto" ->
        let horizontal =
          if page_height >= page_width then fit_width
          else Float.min fit_width fit_height
        in
        Float.min 1.25 horizontal
    | value ->
        Option.value
          (numeric_scale value |> Option.map (Float.min max_zoom_scale))
          ~default:(Float.min 1.25 fit_width)

let unscrolled_page state attrs geom page =
  let width, height = page_size state attrs page in
  let scale = page_scale state attrs geom page *. geom.device_scale in
  let w = width *. scale and h = height *. scale in
  let x = geom.content.x +. Float.max geom.page_margin ((geom.content.w -. w) /. 2.) in
  rect x (geom.content.y +. geom.page_margin) w h

let horizontal_limit geom page =
  Float.max 0. (page.w -. geom.content.w +. (2. *. geom.page_margin))

(* Offsets are relative to the first page intersecting the viewport top.
   Large jumps can set the anchor directly without measuring skipped pages. *)
let rec normalize_scroll state attrs geom =
  let page = state.anchor_page in
  if state.scroll_y < 0. then begin
    if page = 1 then state.scroll_y <- 0.
    else begin
      state.anchor_page <- page - 1;
      let previous = unscrolled_page state attrs geom (page - 1) in
      state.scroll_y <- state.scroll_y +. previous.h +. geom.page_margin;
      normalize_scroll state attrs geom
    end
  end else if page < state.page_count then begin
    let bounds = unscrolled_page state attrs geom page in
    let pitch = bounds.h +. geom.page_margin in
    if state.scroll_y >= pitch then begin
      state.anchor_page <- page + 1;
      state.scroll_y <- state.scroll_y -. pitch;
      normalize_scroll state attrs geom
    end
  end

let pages_in_view state attrs geom =
  let viewport = geom.content in
  let bottom = viewport.y +. viewport.h in
  let rec collect page y pages =
    if y >= bottom then (List.rev pages, 0.)
    else
      let bounds = unscrolled_page state attrs geom page in
      let page_bottom = y +. bounds.h in
      let pages =
        if page_bottom <= viewport.y then pages
        else
          let x = bounds.x -. Float.min state.scroll_x (horizontal_limit geom bounds) in
          (page, { bounds with x; y }) :: pages
      in
      if page = state.page_count then
        (List.rev pages, Float.max 0. (bottom -. page_bottom -. geom.page_margin))
      else collect (page + 1) (page_bottom +. geom.page_margin) pages
  in
  let collect () =
    collect state.anchor_page (viewport.y +. geom.page_margin -. state.scroll_y) []
  in
  let pages, gap = collect () in
  if gap > 0. then begin
    state.scroll_y <- state.scroll_y -. gap;
    normalize_scroll state attrs geom;
    fst (collect ())
  end else pages

let sync_zoom state attrs geom =
  let raster_scale = page_scale state attrs geom state.anchor_page *. geom.device_scale in
  if state.rendered_scale > 0. && state.rendered_scale <> raster_scale then begin
    let ratio = raster_scale /. state.rendered_scale in
    state.scroll_x <- state.scroll_x *. ratio;
    state.scroll_y <- state.scroll_y *. ratio
  end;
  state.rendered_scale <- raster_scale

let remember_anchor_scale state attrs geom =
  state.rendered_scale <- page_scale state attrs geom state.anchor_page *. geom.device_scale

let current_page state attrs = Option.value state.scroll_page ~default:attrs.page

let step_page id state attrs step =
  let page = current_page state attrs + step in
  if page >= 1 && page <= state.page_count then
    emit_fields id attrs "pdf-page" [ "page", `Int page ]

let report_viewport_page id state attrs viewport pages =
  let current = current_page state attrs in
  (* Match pdf.js: compare whole percentages of visible area. Pages arrive in
     document order, and a fully visible current page keeps its priority. *)
  let best, _ = List.fold_left (fun ((_, best_percent) as best) (number, page) ->
    let visible = rect_intersect viewport page in
    if rect_empty visible then best
    else
      let percent = int_of_float (visible.h /. page.h *. (visible.w /. page.w) *. 100.) in
      if percent > best_percent || (percent = 100 && number = current)
      then (number, percent) else best) (current, -1) pages
  in
  if best <> current && attrs.instance <> "" then begin
    state.scroll_page <- Some best;
    emit_fields id attrs "pdf-scroll-page"
      [ "page", `Int best; "pageRequest", `Int attrs.page_request ]
  end

let clamp_scale scale = Float.max min_zoom_scale (Float.min max_zoom_scale scale)

let zoom_at_pointer id attrs current_attrs state geom ~x ~y ~dy =
  let vertical_distance page =
    Float.max (page.y -. y) (Float.max 0. (y -. page.y -. page.h))
  in
  let nearest =
    List.fold_left (fun best ((_, page) as candidate) ->
      match best with
      | Some (_, previous) when vertical_distance previous <= vertical_distance page -> best
      | _ -> Some candidate) None (pages_in_view state current_attrs geom)
  in
  Option.iter (fun (number, before) ->
    let current = page_scale state current_attrs geom number in
    (* A fitted scale can already be outside the manual zoom limits. *)
    let next =
      if dy > 0. then Float.max current (Float.min max_zoom_scale (current *. 1.05))
      else Float.min current (Float.max min_zoom_scale (current /. 1.05))
    in
    if next <> current then begin
      let scale_text = Printf.sprintf "%.12g" next in
      let scaled = { attrs with scale_text } in
      let after = unscrolled_page state scaled geom number in
      let u = (x -. before.x) /. before.w and v = (y -. before.y) /. before.h in
      state.anchor_page <- number;
      state.scroll_x <- Float.max 0.
        (Float.min (horizontal_limit geom after) (after.x +. u *. after.w -. x));
      state.scroll_y <- after.y +. v *. after.h -. y;
      normalize_scroll state scaled geom;
      let pages = pages_in_view state scaled geom in
      remember_anchor_scale state scaled geom;
      request_scale id state attrs scale_text;
      report_viewport_page id state scaled geom.content pages
    end) nearest

let clamp01 value = Float.min 1. (Float.max 0. value)

let pdf_point page ~x ~y =
  (clamp01 ((x -. page.x) /. page.w), clamp01 ((y -. page.y) /. page.h))

let inside rect x y =
  x >= rect.x && x <= rect.x +. rect.w && y >= rect.y && y <= rect.y +. rect.h

let page_at state attrs geom x y =
  if inside geom.content x y then
    List.find_opt (fun (_, bounds) -> inside bounds x y) (pages_in_view state attrs geom)
  else None

let trim_image_cache ~before =
  (* The visible working set can exceed the budget at high zoom. Evict
     only older rasters so adjacent visible pages can be reused together. *)
  if !image_cache_bytes > image_cache_limit then begin
    let older = Hashtbl.fold (fun key page pages ->
      if page.used_at <= before then (key, page) :: pages else pages)
        image_cache [] in
    let older = List.sort (fun (_, a) (_, b) -> Int.compare a.used_at b.used_at) older in
    let rec evict = function
      | (key, page) :: rest when !image_cache_bytes > image_cache_limit ->
          Hashtbl.remove image_cache key;
          image_cache_bytes := !image_cache_bytes - Bytes.length page.image.ipix;
          evict rest
      | _ -> ()
    in
    evict older
  end

let page_image attrs page raster_scale =
  let dark_theme = attrs.theme = "dark" in
  let key = (attrs.path, page, int_of_float (raster_scale *. 1000.), dark_theme) in
  incr image_cache_clock;
  match Hashtbl.find_opt image_cache key with
  | Some cached ->
      cached.used_at <- !image_cache_clock;
      Some cached.image
  | None ->
      (try
         let ppm = Host_pdf.render_ppm attrs.path page raster_scale in
         match Host_image.decode ppm with
         | Ok image ->
             if dark_theme then begin
               (* cljs applies filter: invert(100%) to .pdfViewer .page in
                  the dark PDF theme. PDF rasters are opaque, so channel
                  inversion preserves the premultiplied representation. *)
               for offset = 0 to Bytes.length image.ipix - 1 do
                 if offset mod 4 <> 3 then
                   Bytes.set image.ipix offset
                     (Char.chr (255 - Char.code (Bytes.get image.ipix offset)))
               done
             end;
             Hashtbl.add image_cache key { image; used_at = !image_cache_clock };
             image_cache_bytes := !image_cache_bytes + Bytes.length image.ipix;
             Some image
         | Error _ -> None
       with _ -> None)

let solid_fill fill_color r alpha =
  Lui_paint.fill r (0., 0., 0., 0.) ~paint:Solid ~c1:fill_color ~c2:fill_color
    ~grad:(0., 0., 0., 0.) ~border:(0., 0., 0., 0.)
    ~bcolor:(color 0 0 0 0) ~dashed:false ~alpha

let rounded_fill fill_color radius r alpha =
  let radii = (radius, radius, radius, radius) in
  Lui_paint.fill r radii ~paint:Solid ~c1:fill_color ~c2:fill_color
    ~grad:(0., 0., 0., 0.) ~border:(0., 0., 0., 0.)
    ~bcolor:(color 0 0 0 0) ~dashed:false ~alpha

let rect_of_json json =
  match json with
  | `Assoc fields ->
      let number key =
        match List.assoc_opt key fields with
        | Some (`Float value) -> value
        | Some (`Int value) -> float value
        | _ -> 0.
      in
      Some (number "x1", number "y1", number "x2", number "y2", number "w", number "h")
  | _ -> None

let highlight_color = function
  | "red" -> color 239 68 68 92
  | "green" -> color 34 197 94 92
  | "blue" -> color 59 130 246 92
  | "purple" -> color 168 85 247 92
  | _ -> color 250 204 21 96

let normalized (x1, y1, x2, y2, w, h) =
  if w > 1.5 && h > 1.5 then (x1 /. w, y1 /. h, x2 /. w, y2 /. h)
  else (x1, y1, x2, y2)

let highlight_page fields =
  match List.assoc_opt "page" fields with
  | Some (`Int page) -> page
  | Some (`Float page) -> int_of_float page
  | _ -> 0

let highlight_rect_values fields =
  match List.assoc_opt "rects" fields with
  | Some (`List (_ :: _ as rects)) -> rects
  | _ -> Option.to_list (List.assoc_opt "bounding" fields)

let highlight_rect page value =
  Option.map
    (fun raw ->
      let x1, y1, x2, y2 = normalized raw in
      rect (page.x +. x1 *. page.w) (page.y +. y1 *. page.h)
        (Float.max 1. ((x2 -. x1) *. page.w))
        (Float.max 1. ((y2 -. y1) *. page.h)))
    (rect_of_json value)

let locate_box page (x1, y1, x2, y2) =
  rect (page.x +. x1 *. page.w) (page.y +. y1 *. page.h)
    ((x2 -. x1) *. page.w) ((y2 -. y1) *. page.h)

let apply_reveal state attrs geom =
  match state.reveal with
  | Some (page, target) when page = attrs.page ->
      state.reveal <- None;
      jump_to_page state page;
      let viewport = geom.content in
      let page_rect = unscrolled_page state attrs geom page in
      (match target with
       | Search_hit boxes ->
           (match boxes with
            | box :: _ ->
                let r = locate_box page_rect box in
                if r.x -. state.scroll_x < viewport.x
                   || r.x +. r.w -. state.scroll_x > viewport.x +. viewport.w then
                  state.scroll_x <- r.x +. (r.w -. viewport.w) /. 2. -. viewport.x;
                state.scroll_y <- r.y +. (r.h -. viewport.h) /. 2. -. viewport.y
            | [] ->
                state.scroll_x <- 0.;
                state.scroll_y <- 0.)
       | Bookmark (x, y) ->
           state.scroll_x <- x *. page_rect.w;
           state.scroll_y <- y *. page_rect.h)
  | _ -> ()

let apply_highlight_jump state attrs geom =
  let page = unscrolled_page state attrs geom (min attrs.page state.page_count) in
  match attrs.ref_hl_request, attrs.hls_json with
  | Some request, `List highlights
    when state.last_jump <> Some request && attrs.ref_hl <> ""
      && geom.content.w > 0. && geom.content.h > 0. ->
      let viewport = geom.content in
      let target =
        List.find_map
          (function
            | `Assoc fields
              when List.assoc_opt "id" fields = Some (`String attrs.ref_hl)
                && highlight_page fields = attrs.page ->
                let rects =
                  highlight_rect_values fields
                  |> List.filter_map (highlight_rect page)
                  |> List.filter (fun r ->
                         Float.is_finite r.x && Float.is_finite r.y
                         && Float.is_finite r.w && Float.is_finite r.h)
                in
                (* A multi-line selection can span blank space. Prefer a painted
                   rectangle already in the horizontal viewport. *)
                let fits r =
                  r.x -. state.scroll_x >= viewport.x
                  && r.x +. r.w -. state.scroll_x <= viewport.x +. viewport.w
                in
                (match List.find_opt fits rects with
                 | Some r -> Some (r, true)
                 | None -> Option.map (fun r -> r, false) (List.nth_opt rects 0))
            | _ -> None)
          highlights
      in
      Option.iter
        (fun (r, fits_horizontally) ->
          let x =
            if fits_horizontally then state.scroll_x
            else r.x +. r.w /. 2. -. (viewport.x +. viewport.w /. 2.)
          in
          jump_to_page state attrs.page;
          state.scroll_x <- x;
          state.scroll_y <- r.y +. r.h /. 2. -. (viewport.y +. viewport.h /. 2.);
          state.last_jump <- Some request;
          state.highlight_flash <-
            Some { id = attrs.ref_hl; started = Host.timer_time (); timer = None })
        target
  | _ -> ()

let highlight_flash_opacity state repaint =
  match state.highlight_flash with
  | None -> None
  | Some flash ->
      let progress = (Host.timer_time () -. flash.started) /. 0.3 in
      if progress >= 1. then begin
        clear_highlight_flash state;
        None
      end else begin
        if flash.timer = None then
          flash.timer <- Some (Host.set_timeout (fun () ->
            flash.timer <- None;
            repaint ()) 16);
        let remaining = 1. -. progress in
        Some (`String flash.id, 1. -. remaining *. remaining)
      end

let highlight_is_area fields =
  match List.assoc_opt "type" fields with
  | Some (`String "area") -> true
  | _ -> false

let with_alpha tint alpha = color tint.r tint.g tint.b alpha

let search_highlight_ops state page_number page =
  match state.search with
  | Some search ->
      let hits = search.hits in
      let rec first lo hi =
        if lo = hi then lo else
          let mid = lo + (hi - lo) / 2 in
          if fst hits.(mid) < page_number then first (mid + 1) hi else first lo mid
      in
      let rec draw index passive active =
        if index >= Array.length hits || fst hits.(index) <> page_number then
          List.rev_append passive active
        else
          let current = index = search.selected in
          let tint = if current then color 244 130 22 145 else color 254 211 54 90 in
          let boxes = snd hits.(index) in
          let ops = List.map (fun box -> solid_fill tint (locate_box page box) 1.) boxes in
          if current then draw (index + 1) passive ops
          else draw (index + 1) (List.rev_append ops passive) active
      in
      draw (first 0 (Array.length hits)) [] []
  | None -> []

let dashed_border_ops tint r alpha =
  let thickness = 3. and dash = 7. and gap = 4. in
  let horizontal y =
    let rec loop x acc =
      if x >= r.x +. r.w then List.rev acc
      else
        let w = Float.min dash (r.x +. r.w -. x) in
        loop (x +. dash +. gap) (solid_fill tint (rect x y w thickness) alpha :: acc)
    in
    loop r.x []
  in
  let vertical x =
    let rec loop y acc =
      if y >= r.y +. r.h then List.rev acc
      else
        let h = Float.min dash (r.y +. r.h -. y) in
        loop (y +. dash +. gap) (solid_fill tint (rect x y thickness h) alpha :: acc)
    in
    loop (r.y +. thickness) []
  in
  horizontal r.y
  @ horizontal (r.y +. r.h -. thickness)
  @ vertical r.x
  @ vertical (r.x +. r.w -. thickness)

let highlight_ops attrs page_number page alpha flash =
  match attrs.hls_json with
  | `List items ->
      List.concat_map
        (fun item ->
          match item with
          | `Assoc fields -> (
              if highlight_page fields <> page_number then []
              else
                let alpha =
                  match flash with
                  | Some (id, opacity) when List.assoc_opt "id" fields = Some id -> alpha *. opacity
                  | _ -> alpha
                in
                let tint =
                  match List.assoc_opt "color" fields with
                  | Some (`String name) -> highlight_color name
                  | _ -> highlight_color "yellow"
                in
                let area = highlight_is_area fields in
                highlight_rect_values fields
                |> List.concat_map (fun value ->
                       match highlight_rect page value with
                       | None -> []
                       | Some r ->
                           if area && attrs.dashed then dashed_border_ops tint r alpha
                           else if area then
                             [ solid_fill (with_alpha tint 204) r alpha ]
                           else
                             [ solid_fill (with_alpha tint 128) r alpha ]))
          | _ -> [])
        items
  | _ -> []

let menu_width ctx = 166. *. ctx.Lui_paint.scale
let menu_row_h ctx = 26. *. ctx.Lui_paint.scale

let color_actions = [ "yellow"; "red"; "green"; "blue"; "purple" ]

let menu_actions menu =
  if menu.pending_text <> None then color_actions @ [ "copy-text" ]
  else if menu.pending_area <> None then color_actions
  else if menu.hl_id = "" then [ "copy-text" ]
  else
    color_actions @ [ "copy"; "open" ]
    @ (if menu.copy_text = None then [] else [ "copy-text" ])
    @ [ "delete" ]

let menu_label attrs action =
  match action with
  | "copy" -> label_of attrs "copy-ref" "Copy reference"
  | "open" -> label_of attrs "linked-ref" "Open reference"
  | "copy-text" -> label_of attrs "copy-text" "Copy text"
  | "delete" -> label_of attrs "delete" "Delete"
  | "yellow" | "red" | "green" | "blue" | "purple" -> label_of attrs action action
  | _ -> action

let menu_frame ctx frame menu =
  let width = menu_width ctx in
  let height = menu_row_h ctx *. float (List.length (menu_actions menu)) in
  let x = Float.min menu.menu_x (frame.x +. frame.w -. width -. 4.) in
  let y = Float.min menu.menu_y (frame.y +. frame.h -. height -. 4.) in
  rect (Float.max (frame.x +. 4.) x) (Float.max (frame.y +. 4.) y) width height

let menu_hit ctx frame menu x y =
  let outer = menu_frame ctx frame menu in
  if not (inside outer x y) then None
  else
    let row = int_of_float ((y -. outer.y) /. menu_row_h ctx) in
    List.nth_opt (menu_actions menu) row

let highlight_at attrs page_number bounds x y =
  let rec first = function
    | item :: rest -> (
        match item with
        | `Assoc fields -> (
            if highlight_page fields <> page_number then first rest
            else
              let hit_rect value =
                match highlight_rect bounds value with
                | None -> false
                | Some r -> inside r x y
              in
              let hit = List.exists hit_rect (highlight_rect_values fields) in
              if hit then
                match List.assoc_opt "id" fields with
                | Some (`String id) -> Some id
                | _ -> first rest
              else first rest)
        | _ -> first rest)
    | [] -> None
  in
  match attrs.hls_json with
  | `List items -> first (List.rev items)
  | _ -> None

let button_rects ctx attrs r =
  let s = ctx.Lui_paint.scale in
  let size = float Pdf.toolbar_button_size *. s in
  let gap = 4. *. s in
  let place_row row_index row =
    let total =
      List.fold_left (fun sum (_, width) -> sum +. width) 0. row
      +. (gap *. float_of_int (max 0 (List.length row - 1)))
    in
    let y = r.y +. ((float Chrome.header_height *. s -. size) /. 2.)
            +. (float row_index *. toolbar_row_pitch *. s) in
    let start = r.x +. r.w -. (8. *. s) -. total in
    let rec loop x acc = function
      | (name, width) :: rest ->
          loop (x +. width +. gap) ((name, rect x y width size) :: acc) rest
      | [] -> List.rev acc
    in
    loop start [] row
  in
  List.concat (List.mapi place_row (button_rows ctx attrs r.w))

let button_label = function
  | "close" -> "Close"
  | _ -> ""

let label_ops ctx node_id r label fg alpha =
  let ops = ctx.Lui_paint.hooks.text_ops node_id r fg label in
  List.map
    (fun op ->
      match op with
      | Fill fill -> Fill { fill with fopacity = fill.fopacity *. alpha }
      | Shadow shadow -> Shadow { shadow with sopacity = shadow.sopacity *. alpha }
      | Glyphs glyphs -> Glyphs { glyphs with gopacity = glyphs.gopacity *. alpha }
      | Image image -> Image { image with iopacity = image.iopacity *. alpha }
      | other -> other)
    ops

let icon_ops frame_rect name fg alpha =
  let pad = Float.max 4. (frame_rect.w *. 0.18) in
  let size = Float.max 1. (frame_rect.w -. (2. *. pad)) in
  let icon_name = if name = "popout" then "window-maximize" else name in
  match Host_pdf_icons.render icon_name (max 1 (int_of_float (Float.ceil size))) fg with
  | None -> []
  | Some image ->
      [ Image
          {
            irect2 = rect (frame_rect.x +. pad) (frame_rect.y +. pad) size size;
            iradii = (0., 0., 0., 0.);
            icontinuous = false;
            iimage = image;
            isrc = rect 0. 0. (float image.iw) (float image.ih);
            igrayscale = false;
            iopacity = alpha;
          } ]

let menu_ops ctx node_id frame attrs menu fg alpha =
  let dark = Theme_vars.current_dark () in
  let outer = menu_frame ctx frame menu in
  let bg = if dark then color 39 39 42 245 else color 255 255 255 245 in
  let line = if dark then color 82 82 91 160 else color 212 212 216 160 in
  solid_fill line (rect outer.x outer.y outer.w outer.h) alpha
  :: solid_fill bg
       (rect (outer.x +. 1.) (outer.y +. 1.) (outer.w -. 2.) (outer.h -. 2.)) alpha
  :: List.concat_map
       (fun (row, action) ->
         let y = outer.y +. (float row *. menu_row_h ctx) in
         let r = rect (outer.x +. 8.) y (outer.w -. 16.) (menu_row_h ctx) in
         let color swatch =
           solid_fill swatch
             (rect r.x (r.y +. (r.h -. 8.) /. 2.) 8. 8.) alpha
         in
         let swatches =
           match action with
           | "yellow" -> [ color (highlight_color "yellow") ]
           | "red" -> [ color (highlight_color "red") ]
           | "green" -> [ color (highlight_color "green") ]
           | "blue" -> [ color (highlight_color "blue") ]
           | "purple" -> [ color (highlight_color "purple") ]
           | _ -> []
         in
         swatches @ label_ops ctx node_id r (menu_label attrs action) fg alpha)
       (List.mapi (fun index item -> (index, item)) (menu_actions menu))


let theme_names = [ "light"; "warm"; "dark" ]
let flag_names = [ "dashed"; "colored"; "automenu" ]

let settings_frame ctx attrs frame =
  let s = ctx.Lui_paint.scale in
  let w = 260. *. s in
  rect (frame.x +. frame.w -. w -. (10. *. s))
    (frame.y +. toolbar_height ctx attrs frame.w +. (4. *. s)) w (175. *. s)

let theme_picker_rect ctx outer =
  rect (outer.x +. (10. *. ctx.Lui_paint.scale)) (outer.y +. (12. *. ctx.Lui_paint.scale))
    (outer.w -. (20. *. ctx.Lui_paint.scale)) (30. *. ctx.Lui_paint.scale)

let theme_circle_rect ctx outer index =
  let picker = theme_picker_rect ctx outer in
  let s = ctx.Lui_paint.scale in
  let diameter = 30. *. s in
  let center = picker.x +. (picker.w *. (float index +. 0.5) /. 3.) in
  rect (center -. (diameter /. 2.)) (picker.y +. ((picker.h -. diameter) /. 2.)) diameter diameter

let settings_flag_rect ctx outer index =
  let s = ctx.Lui_paint.scale in
  let h = if index = 2 then 34. else 22. in
  rect (outer.x +. (10. *. s)) (outer.y +. (56. *. s) +. (float index *. 25. *. s))
    (outer.w -. (20. *. s)) (h *. s)

let settings_metadata_rect ctx outer =
  let s = ctx.Lui_paint.scale in
  rect (outer.x +. 10. *. s) (outer.y +. 141. *. s)
    (outer.w -. 20. *. s) (26. *. s)

let settings_hit ctx attrs frame x y =
  let outer = settings_frame ctx attrs frame in
  if inside outer x y then
    let picker = theme_picker_rect ctx outer in
    if inside picker x y then
      let index = min 2 (max 0 (int_of_float (((x -. picker.x) /. picker.w) *. 3.))) in
      Some ("theme:" ^ List.nth theme_names index)
    else
      let rec find index = function
        | [] -> Some (if inside (settings_metadata_rect ctx outer) x y then "metadata" else "inside")
        | name :: rest ->
            if inside (settings_flag_rect ctx outer index) x y then Some ("flag:" ^ name)
            else find (index + 1) rest
      in
      find 0 flag_names
  else None

let switch_ops ctx r on alpha =
  let s = ctx.Lui_paint.scale in
  let h = Float.min (16. *. s) (r.h -. (4. *. s)) in
  let w = 30. *. s in
  let x = r.x +. r.w -. w in
  let y = r.y +. ((r.h -. h) /. 2.) in
  let track = if on then color 59 130 246 220 else color 120 120 128 90 in
  let knob_x = if on then x +. w -. h +. (2. *. s) else x +. (2. *. s) in
  [ rounded_fill track (h /. 2.) (rect x y w h) alpha;
    rounded_fill (color 255 255 255 245) ((h -. (4. *. s)) /. 2.) (rect knob_x (y +. (2. *. s)) (h -. (4. *. s)) (h -. (4. *. s))) alpha ]

let utf8_length s =
  let count = ref 0 in
  String.iter (fun c -> if Char.code c land 0xc0 <> 0x80 then incr count) s;
  !count

let wrap_balanced_label value =
  let total = utf8_length value in
  if total <= 30 then value
  else begin
    let best = ref None in
    let best_distance = ref max_int in
    let seen = ref 0 in
    String.iteri
      (fun index c ->
        if Char.code c land 0xc0 <> 0x80 then begin
          if c = ' ' then begin
            let distance = abs ((2 * !seen) - total) in
            if !seen > 0 && distance < !best_distance then begin
              best := Some index;
              best_distance := distance
            end
          end;
          incr seen
        end)
      value;
    match !best with
    | Some space ->
        String.sub value 0 space ^ "\n"
        ^ String.sub value (space + 1) (String.length value - space - 1)
    | None -> value
  end

let settings_ops ctx node_id frame attrs fg alpha =
  let dark = Theme_vars.current_dark () in
  let outer = settings_frame ctx attrs frame in
  let bg = if dark then color 39 39 42 245 else color 255 255 255 245 in
  let line = if dark then color 82 82 91 160 else color 199 199 199 180 in
  let popup_fg = if dark then color 228 228 231 255 else color 63 63 70 255 in
  let theme_ops =
    List.concat
      (List.mapi
         (fun index theme ->
           let r = theme_circle_rect ctx outer index in
           let swatch =
             match theme with
             | "warm" -> color 249 239 219 255
             | "dark" -> color 10 66 81 255
             | _ -> color 255 255 255 255
           in
           let check_color = if theme = "dark" then color 255 255 255 255 else popup_fg in
           rounded_fill line (r.w /. 2.) r alpha
           :: rounded_fill swatch ((r.w -. 2.) /. 2.)
                (rect (r.x +. 1.) (r.y +. 1.) (r.w -. 2.) (r.h -. 2.)) alpha
           :: if attrs.theme = theme then label_ops ctx node_id r "✓" check_color alpha else [])
         theme_names)
  in
  let flag_ops =
    List.concat
      (List.mapi
         (fun index name ->
           let r = settings_flag_rect ctx outer index in
           let on =
             match name with
             | "dashed" -> attrs.dashed
             | "colored" -> attrs.colored
             | _ -> attrs.automenu
           in
           let label_r = rect r.x r.y (r.w -. (36. *. ctx.Lui_paint.scale)) r.h in
           let clip = Push_clip { crect = label_r; cradii = (0., 0., 0., 0.); ccontinuous = false } in
           let label =
             let value = label_of attrs name name in
             if name = "automenu" then wrap_balanced_label value else value
           in
           [ clip ]
           @ label_ops ctx node_id label_r label popup_fg alpha
           @ [ Pop_clip ]
           @ switch_ops ctx r on alpha)
         flag_names)
  in
  solid_fill line outer alpha
  :: rounded_fill bg (8. *. ctx.Lui_paint.scale)
       (rect (outer.x +. 1.) (outer.y +. 1.) (outer.w -. 2.) (outer.h -. 2.)) alpha
  :: theme_ops @ flag_ops
  @ (let row = settings_metadata_rect ctx outer in
     let label = rect row.x row.y (row.w -. row.h) row.h in
     let icon = rect (row.x +. row.w -. row.h) row.y row.h row.h in
     label_ops ctx node_id label (label_of attrs "metadata" "Document metadata") popup_fg alpha
     @ icon_ops icon "metadata" popup_fg alpha)

let string_matches source index needle =
  let length = String.length source and width = String.length needle in
  if index + width > length then false
  else begin
    let rec loop offset =
      offset = width
      || (source.[index + offset] = needle.[offset] && loop (offset + 1))
    in
    loop 0
  end

exception Pdf_parse_error

type pdf_dict_entry = { pdf_key : string; pdf_value : string }

let is_pdf_space = function
  | '\000' | '\009' | '\010' | '\012' | '\013' | ' ' -> true
  | _ -> false

let is_pdf_delimiter = function
  | '(' | ')' | '<' | '>' | '[' | ']' | '{' | '}' | '/' | '%' -> true
  | _ -> false

let pdf_skip_space source index =
  let length = String.length source in
  let rec loop index =
    if index >= length then index
    else if is_pdf_space source.[index] then loop (index + 1)
    else if source.[index] = '%' then begin
      let rec comment cursor =
        if cursor >= length then cursor
        else
          match source.[cursor] with
          | '\010' | '\013' -> loop (cursor + 1)
          | _ -> comment (cursor + 1)
      in
      comment (index + 1)
    end
    else index
  in
  loop index

let pdf_name_token_end source index =
  let length = String.length source in
  let rec loop cursor =
    if cursor >= length then cursor
    else if is_pdf_space source.[cursor] || is_pdf_delimiter source.[cursor] then cursor
    else loop (cursor + 1)
  in
  loop (index + 1)

let pdf_regular_token_end source index =
  let length = String.length source in
  let rec loop cursor =
    if cursor >= length then cursor
    else if is_pdf_space source.[cursor] || is_pdf_delimiter source.[cursor] then cursor
    else loop (cursor + 1)
  in
  loop index

let pdf_literal_string_end source index =
  let length = String.length source in
  let rec loop cursor depth =
    if cursor >= length then raise Pdf_parse_error;
    match source.[cursor] with
    | '\\' ->
        if cursor + 1 >= length then raise Pdf_parse_error;
        loop (cursor + 2) depth
    | '(' -> loop (cursor + 1) (depth + 1)
    | ')' ->
        if depth = 1 then cursor + 1 else loop (cursor + 1) (depth - 1)
    | _ -> loop (cursor + 1) depth
  in
  if index >= length || source.[index] <> '(' then raise Pdf_parse_error;
  loop (index + 1) 1

let pdf_hex_string_end source index =
  let length = String.length source in
  let rec loop cursor =
    if cursor >= length then raise Pdf_parse_error;
    if source.[cursor] = '>' then cursor + 1 else loop (cursor + 1)
  in
  loop (index + 1)

let rec pdf_value_end source index =
  let index = pdf_skip_space source index in
  if index >= String.length source then raise Pdf_parse_error;
  match source.[index] with
  | '<' when index + 1 < String.length source && source.[index + 1] = '<' ->
      let _, end_index = pdf_dictionary source index in
      end_index
  | '<' -> pdf_hex_string_end source index
  | '(' -> pdf_literal_string_end source index
  | '[' -> pdf_array_end source (index + 1)
  | '/' -> pdf_name_token_end source index
  | _ ->
      let first_end = pdf_regular_token_end source index in
      if first_end = index then raise Pdf_parse_error;
      let first = String.sub source index (first_end - index) in
      (match int_of_string_opt first with
       | None -> first_end
       | Some _ ->
           let second_start = pdf_skip_space source first_end in
           if second_start >= String.length source
              || not (source.[second_start] >= '0' && source.[second_start] <= '9')
           then first_end
           else begin
             let second_end = pdf_regular_token_end source second_start in
             let second = String.sub source second_start (second_end - second_start) in
             match int_of_string_opt second with
             | None -> first_end
             | Some _ ->
                 let reference_start = pdf_skip_space source second_end in
                 let reference_end = pdf_regular_token_end source reference_start in
                 if reference_end = reference_start + 1 && source.[reference_start] = 'R'
                 then reference_end
                 else first_end
           end)

and pdf_array_end source index =
  let index = pdf_skip_space source index in
  if index >= String.length source then raise Pdf_parse_error;
  if source.[index] = ']' then index + 1
  else
    let value_end = pdf_value_end source index in
    pdf_array_end source value_end

and pdf_dictionary source index =
  if not (string_matches source index "<<") then raise Pdf_parse_error;
  let rec loop cursor entries =
    let cursor = pdf_skip_space source cursor in
    if cursor >= String.length source then raise Pdf_parse_error;
    if string_matches source cursor ">>" then List.rev entries, cursor + 2
    else if source.[cursor] = '/' then begin
      let key_end = pdf_name_token_end source cursor in
      let key = String.sub source (cursor + 1) (key_end - cursor - 1) in
      let value_start = pdf_skip_space source key_end in
      let value_end = pdf_value_end source value_start in
      let pdf_value = String.sub source value_start (value_end - value_start) in
      loop value_end ({ pdf_key = key; pdf_value } :: entries)
    end
    else raise Pdf_parse_error
  in
  loop (index + 2) []

let pdf_simple_token source index =
  let index = pdf_skip_space source index in
  let end_index = pdf_regular_token_end source index in
  if end_index = index then raise Pdf_parse_error;
  String.sub source index (end_index - index), end_index

let parse_xref_entries source =
  let rec subsection index table =
    let index = pdf_skip_space source index in
    if string_matches source index "trailer" then begin
      let dictionary_start = pdf_skip_space source (index + 7) in
      let entries, _ = pdf_dictionary source dictionary_start in
      table, entries
    end
    else begin
      let first_token, index = pdf_simple_token source index in
      let count_token, index = pdf_simple_token source index in
      let first = int_of_string first_token and count = int_of_string count_token in
      let rec entry_loop remaining object_number cursor =
        if remaining = 0 then cursor
        else begin
          let offset_token, cursor = pdf_simple_token source cursor in
          let _generation_token, cursor = pdf_simple_token source cursor in
          let kind, cursor = pdf_simple_token source cursor in
          if kind = "n" then
            match int_of_string_opt offset_token with
            | Some offset -> Hashtbl.replace table object_number offset
            | None -> ()
          else ();
          entry_loop (remaining - 1) (object_number + 1) cursor
        end
      in
      let index = entry_loop count first index in
      subsection index table
    end
  in
  let index = pdf_skip_space source 0 in
  if not (string_matches source index "xref") then raise Pdf_parse_error;
  subsection (index + 4) (Hashtbl.create 128)

let parse_pdf_int entry =
  let token, _ = pdf_simple_token entry.pdf_value 0 in
  int_of_string_opt token

let parse_pdf_reference_value value =
  try
    Scanf.sscanf value "%d %d R" (fun object_number _generation -> Some object_number)
  with _ -> None

let pdf_int_array value =
  let rec loop index values =
    let index = pdf_skip_space value index in
    if index >= String.length value then raise Pdf_parse_error;
    if value.[index] = ']' then List.rev values
    else begin
      let token, end_index = pdf_simple_token value index in
      match int_of_string_opt token with
      | Some value -> loop end_index (value :: values)
      | None -> raise Pdf_parse_error
    end
  in
  let index = pdf_skip_space value 0 in
  if index >= String.length value || value.[index] <> '[' then raise Pdf_parse_error;
  loop (index + 1) []

let bigarray_of_string data =
  let length = String.length data in
  let array = Bigarray.Array1.create Bigarray.char Bigarray.c_layout length in
  for index = 0 to length - 1 do
    Bigarray.Array1.set array index data.[index]
  done;
  array

let string_of_bigarray array length =
  String.init length (fun index -> Bigarray.Array1.get array index)

let inflate_zlib data expected_length =
  if expected_length <= 0 then None
  else
    let source = bigarray_of_string data in
    let output = Bigarray.Array1.create Bigarray.char Bigarray.c_layout expected_length in
    match Zl.Inf.Ns.inflate source output with
    | Ok (_, written) when written = expected_length -> Some (string_of_bigarray output written)
    | _ -> None

let parse_xref_stream_object source =
  let rec skip_tokens count index =
    if count = 0 then index
    else
      let _, end_index = pdf_simple_token source index in
      skip_tokens (count - 1) end_index
  in
  let dictionary_start = pdf_skip_space source (skip_tokens 3 0) in
  let entries, dictionary_end = pdf_dictionary source dictionary_start in
  let stream_start = pdf_skip_space source dictionary_end in
  if not (string_matches source stream_start "stream") then raise Pdf_parse_error;
  let data_start =
    let index = stream_start + 6 in
    if string_matches source index "\r\n" then index + 2
    else if index < String.length source && (source.[index] = '\n' || source.[index] = '\r') then index + 1
    else raise Pdf_parse_error
  in
  let length =
    match List.find_opt (fun entry -> entry.pdf_key = "Length") entries with
    | Some entry -> (
        match parse_pdf_int entry with
        | Some length -> length
        | None -> raise Pdf_parse_error)
    | None -> raise Pdf_parse_error
  in
  if length < 0 || data_start + length > String.length source then raise Pdf_parse_error;
  entries, String.sub source data_start length

let read_binary_field data offset width =
  let rec loop index value =
    if index = width then value
    else loop (index + 1) ((value lsl 8) + Char.code data.[offset + index])
  in
  if width = 0 then 0 else loop 0 0

let max_xref_inflated_length = 16 * 1024 * 1024

let xref_stream_layout entries =
  let width_entries =
    match List.find_opt (fun entry -> entry.pdf_key = "W") entries with
    | Some entry -> pdf_int_array entry.pdf_value
    | None -> raise Pdf_parse_error
  in
  match width_entries with
  | [ type_width; offset_width; generation_width ] ->
      if List.exists (fun width -> width < 0 || width > max_xref_inflated_length) width_entries
      then raise Pdf_parse_error;
      let row_width = type_width + offset_width + generation_width in
      let size =
        match List.find_opt (fun entry -> entry.pdf_key = "Size") entries with
        | Some entry -> (match parse_pdf_int entry with Some value -> value | None -> raise Pdf_parse_error)
        | None -> raise Pdf_parse_error
      in
      let index_entries =
        match List.find_opt (fun entry -> entry.pdf_key = "Index") entries with
        | Some entry -> pdf_int_array entry.pdf_value
        | None -> [ 0; size ]
      in
      if row_width <= 0 then raise Pdf_parse_error;
      let rec ranges remaining entry_count acc = function
        | first :: count :: rest
          when first >= 0 && count >= 0 && count <= 1000000
               && first <= max_int - count && count <= remaining ->
            ranges (remaining - count) (entry_count + count) ((first, count) :: acc) rest
        | [] when entry_count > 0 ->
            (type_width, offset_width, row_width, List.rev acc, entry_count * row_width)
        | _ -> raise Pdf_parse_error
      in
      ranges (max_xref_inflated_length / row_width) 0 [] index_entries
  | _ -> raise Pdf_parse_error

let parse_xref_stream_table ~type_width ~offset_width ~row_width ranges decoded =
  let table = Hashtbl.create 128 in
  let rec objects remaining object_number position =
    if remaining = 0 then position
    else begin
      let object_type =
        if type_width = 0 then 1 else read_binary_field decoded position type_width
      in
      if object_type = 1 then begin
        let offset = read_binary_field decoded (position + type_width) offset_width in
        Hashtbl.replace table object_number offset
      end;
      objects (remaining - 1) (object_number + 1) (position + row_width)
    end
  in
  ignore (List.fold_left (fun cursor (first, count) -> objects count first cursor) 0 ranges);
  table

let single_xref_filter_value value =
  if string_matches value 0 "[" then begin
    let start = pdf_skip_space value 1 in
    let stop = pdf_value_end value start in
    if not (string_matches value (pdf_skip_space value stop) "]") then raise Pdf_parse_error;
    String.sub value start (stop - start)
  end
  else value

let png_paeth left up upper_left =
  let estimate = left + up - upper_left in
  let left_distance = abs (estimate - left) in
  let up_distance = abs (estimate - up) in
  let upper_left_distance = abs (estimate - upper_left) in
  if left_distance <= up_distance && left_distance <= upper_left_distance then left
  else if up_distance <= upper_left_distance then up
  else upper_left

let decode_png_rows data ~row_bytes ~pixel_bytes ~decoded_length =
  let output = Bytes.create decoded_length in
  for row = 0 to decoded_length / row_bytes - 1 do
    let src = row * (row_bytes + 1) in
    let dst = row * row_bytes in
    let filter = String.get_uint8 data src in
    if filter > 4 then raise Pdf_parse_error;
    for col = 0 to row_bytes - 1 do
      let index = dst + col in
      let left = if col < pixel_bytes then 0 else Bytes.get_uint8 output (index - pixel_bytes) in
      let up = if row = 0 then 0 else Bytes.get_uint8 output (index - row_bytes) in
      let predicted =
        match filter with
        | 0 -> 0
        | 1 -> left
        | 2 -> up
        | 3 -> (left + up) / 2
        | _ ->
            let upper_left =
              if row = 0 || col < pixel_bytes then 0
              else Bytes.get_uint8 output (index - row_bytes - pixel_bytes)
            in
            png_paeth left up upper_left
      in
      Bytes.set_uint8 output index ((String.get_uint8 data (src + 1 + col) + predicted) land 255)
    done
  done;
  Bytes.unsafe_to_string output

let decode_flate_xref entries data decoded_length =
  let params =
    match List.find_opt (fun entry -> entry.pdf_key = "DecodeParms") entries with
    | None -> []
    | Some entry ->
        let value = single_xref_filter_value entry.pdf_value in
        if value = "null" then [] else fst (pdf_dictionary value 0)
  in
  let parameter key default =
    match List.find_opt (fun entry -> entry.pdf_key = key) params with
    | None | Some { pdf_value = "null"; _ } -> default
    | Some entry ->
        match int_of_string_opt entry.pdf_value with
        | Some value -> value
        | None -> raise Pdf_parse_error
  in
  match parameter "Predictor" 1 with
  | 1 -> inflate_zlib data decoded_length
  | predictor when predictor >= 10 && predictor <= 15 ->
      let columns = parameter "Columns" 1 in
      let colors = parameter "Colors" 1 in
      let bits = parameter "BitsPerComponent" 8 in
      let max_row_bits = decoded_length * 8 in
      if not (List.mem bits [1; 2; 4; 8; 16])
         || colors <= 0 || colors > max_row_bits / bits
      then raise Pdf_parse_error;
      let pixel_bits = colors * bits in
      if columns <= 0 || columns > max_row_bits / pixel_bits then raise Pdf_parse_error;
      let row_bytes = (columns * pixel_bits + 7) / 8 in
      let pixel_bytes = (pixel_bits + 7) / 8 in
      let row_count = decoded_length / row_bytes in
      (* Each PNG row adds a filter byte before its encoded samples. *)
      if decoded_length mod row_bytes <> 0 || row_count > max_xref_inflated_length - decoded_length
      then raise Pdf_parse_error;
      inflate_zlib data (decoded_length + row_count)
      |> Option.map (decode_png_rows ~row_bytes ~pixel_bytes ~decoded_length)
  | _ -> None

let decode_xref_stream entries data decoded_length =
  match List.find_opt (fun entry -> entry.pdf_key = "Filter") entries with
  | None -> if String.length data >= decoded_length then Some data else None
  | Some entry ->
      match single_xref_filter_value entry.pdf_value with
      | "/FlateDecode" | "/Fl" -> decode_flate_xref entries data decoded_length
      | _ -> None

let parse_xref_stream input =
  let entries, data = parse_xref_stream_object input in
  let table =
    try
      let type_width, offset_width, row_width, ranges, decoded_length =
        xref_stream_layout entries
      in
      match decode_xref_stream entries data decoded_length with
      | Some decoded -> parse_xref_stream_table ~type_width ~offset_width ~row_width ranges decoded
      | None -> Hashtbl.create 0
    with Pdf_parse_error -> Hashtbl.create 0
  in
  table, entries

let read_range input offset max_length =
  let size = in_channel_length input in
  if offset < 0 || offset >= size then ""
  else begin
    seek_in input offset;
    really_input_string input (min max_length (size - offset))
  end

let parse_startxref input =
  let size = in_channel_length input in
  let tail_length = min size (1024 * 1024) in
  seek_in input (size - tail_length);
  let tail = really_input_string input tail_length in
  let width = String.length "startxref" in
  let rec search index =
    if index < 0 then raise Pdf_parse_error;
    if string_matches tail index "startxref" then index else search (index - 1)
  in
  let index = search (String.length tail - width) in
  let token, _ = pdf_simple_token tail (index + width) in
  match int_of_string_opt token with
  | Some offset -> offset
  | None -> raise Pdf_parse_error

let read_xref_section input offset =
  let data = read_range input offset (8 * 1024 * 1024) in
  if data = "" then raise Pdf_parse_error;
  try
    let table, trailer = parse_xref_entries data in
    table, trailer
  with _ -> parse_xref_stream data

let collect_xref input startxref =
  let offsets = Hashtbl.create 256 in
  let seen = Hashtbl.create 8 in
  let rec loop offset depth =
    if depth >= 16 || offset < 0 || Hashtbl.mem seen offset then []
    else begin
      Hashtbl.add seen offset ();
      let table, trailer = read_xref_section input offset in
      Hashtbl.iter
        (fun object_number object_offset ->
          if not (Hashtbl.mem offsets object_number) then
            Hashtbl.add offsets object_number object_offset)
        table;
      let next =
        match List.find_opt (fun entry -> entry.pdf_key = "Prev") trailer with
        | Some entry -> (match parse_pdf_int entry with Some value -> value | None -> -1)
        | None -> -1
      in
      trailer :: (if next >= 0 then loop next (depth + 1) else [])
    end
  in
  offsets, loop startxref 0

let parse_object_value_start data object_number =
  let number_token, index = pdf_simple_token data 0 in
  let _generation_token, index = pdf_simple_token data index in
  let object_token, index = pdf_simple_token data index in
  if int_of_string_opt number_token <> Some object_number || object_token <> "obj" then
    raise Pdf_parse_error;
  pdf_skip_space data index

let parse_object_value data object_number =
  let value_start = parse_object_value_start data object_number in
  let value_end = pdf_value_end data value_start in
  String.sub data value_start (value_end - value_start)

let read_object input offsets object_number =
  match Hashtbl.find_opt offsets object_number with
  | None -> None
  | Some offset ->
      let data = read_range input offset (256 * 1024) in
      if data = "" then None else Some data

let read_object_value input offsets object_number =
  match read_object input offsets object_number with
  | None -> None
  | Some data -> (
      try Some (parse_object_value data object_number)
      with _ -> None)

let parse_embedded_dictionary value =
  try Some (fst (pdf_dictionary value 0)) with _ -> None

let dictionary_value entries key =
  List.find_map (fun entry ->
    if entry.pdf_key = key then Some entry.pdf_value else None) entries

let resolve_metadata_value input offsets = function
  | None -> Some "null"
  | Some value -> (
      match parse_pdf_reference_value value with
      | Some object_number -> read_object_value input offsets object_number
      | None -> Some value)

(* The outer option represents resolution, the inner option dictionary presence. *)
let metadata_dictionary = function
  | Some "null" -> Some None
  | Some value -> Option.map Option.some (parse_embedded_dictionary value)
  | None -> None

let dictionary_name entries key =
  match List.find_opt (fun entry -> entry.pdf_key = key) entries with
  | Some entry ->
      let value = entry.pdf_value in
      let start = pdf_skip_space value 0 in
      if start < String.length value && value.[start] = '/' then begin
        let end_index = pdf_name_token_end value start in
        Some (String.sub value (start + 1) (end_index - start - 1))
      end
      else None
  | None -> None

let parse_linearization header file_size =
  let rec locate index =
    if index >= String.length header then false
    else
      try
        let number_token, after_number = pdf_simple_token header index in
        match int_of_string_opt number_token with
        | Some _object_number -> (
            let generation_token, after_generation = pdf_simple_token header after_number in
            let object_token, after_object = pdf_simple_token header after_generation in
            match int_of_string_opt generation_token, object_token with
            | Some _, "obj" ->
                let dictionary_start = pdf_skip_space header after_object in
                let entries, _ = pdf_dictionary header dictionary_start in
                (match Option.bind (dictionary_value entries "Linearized") float_of_string_opt,
                       Option.bind (dictionary_value entries "L") int_of_string_opt with
                 | Some version, Some length ->
                     Float.is_finite version && version > 0. && length = file_size
                 | _ -> false)
            | _ -> locate (index + 1))
        | None -> locate (index + 1)
      with _ -> locate (index + 1)
  in
  locate 0

let metadata_structure_rows path =
  In_channel.with_open_bin path (fun input ->
    let header = read_range input 0 1024 in
    let linearized = "IsLinearized", `Bool (parse_linearization header (in_channel_length input)) in
    try
      let offsets, trailers = collect_xref input (parse_startxref input) in
      let trailer_value key = List.find_map (fun trailer -> dictionary_value trailer key) trailers in
      let resolve = resolve_metadata_value input offsets in
      let catalog = metadata_dictionary (resolve (trailer_value "Root")) |> Option.join in
      let catalog_field key = Option.bind catalog (fun entries -> resolve (dictionary_value entries key)) in
      let acroform = metadata_dictionary (catalog_field "AcroForm") in
      let form_flag f =
        match acroform with
        | Some None -> Some false
        | Some (Some entries) -> f entries
        | None -> None
      in
      let signatures = form_flag (fun entries ->
        match resolve (dictionary_value entries "SigFlags") with
        | Some "null" -> Some false
        | value -> Option.map (fun flags -> flags land 1 <> 0) (Option.bind value int_of_string_opt))
      in
      let encrypt =
        match metadata_dictionary (resolve (trailer_value "Encrypt")) with
        | Some None -> Some `Null
        | Some (Some entries) -> Option.map (fun filter -> `String filter) (dictionary_name entries "Filter")
        | None -> None
      in
      let bool_row key value = Option.map (fun flag -> key, `Bool flag) value in
      let xfa = form_flag (fun entries ->
        Option.map (fun value -> value <> "null") (resolve (dictionary_value entries "XFA"))) in
      linearized :: List.filter_map Fun.id
        [ Option.map (fun value -> "EncryptFilterName", value) encrypt
        ; bool_row "IsAcroFormPresent" (Option.map Option.is_some acroform)
        ; bool_row "IsXFAPresent" xfa
        ; bool_row "IsCollectionPresent" (Option.map Option.is_some (metadata_dictionary (catalog_field "Collection")))
        ; bool_row "IsSignaturesPresent" signatures ]
    with Pdf_parse_error | Sys_error _ | End_of_file -> [linearized])

let metadata_rows attrs =
  try
    let fields = Host_pdf.metadata attrs.path |> List.map (fun (key, text) -> key, `String text) in
    let optional key = key, Option.value ~default:`Null (List.assoc_opt key fields) in
    let info_rows =
      List.filter (fun (key, _) -> key <> "PDFFormatVersion" && key <> "Language") fields
    in
    let structure_rows =
      try metadata_structure_rows attrs.path with Sys_error _ | End_of_file -> []
    in
    Some (optional "PDFFormatVersion" :: optional "Language" :: structure_rows @ info_rows
          |> List.map (fun (key, value) -> `List [ `String key; value ]))
  with exn ->
    Printf.eprintf "PDF metadata failed: %s
%!" (Printexc.to_string exn);
    None

let open_metadata store id attrs =
  let instance = attrs.instance and path = attrs.path in
  let run () =
    match metadata_rows attrs with
    | None -> ()
    | Some rows ->
        Host.enqueue (fun () ->
          match attrs_of store id with
          | Some current when current.instance = instance && current.path = path ->
              emit_fields id current "pdf-metadata" [ "rows", `List rows ]
          | _ -> ())
  in
  ignore (Thread.create run ())

let publish_match id attrs state serial search =
  let total = Array.length search.hits in
  if total > 0 then (
    let page, boxes = search.hits.(search.selected) in
    state.reveal <- Some (page, Search_hit boxes);
    if page <> attrs.page then emit_fields id attrs "pdf-page" [ "page", `Int page ]);
  emit_fields id attrs "pdf-find-result"
    [ "serial", `Int serial; "current", `Int (search.selected + 1); "total", `Int total ]

let start_search store id attrs state serial query match_case previous =
  clear_search state;
  let cancelled = Atomic.make false in
  state.search_job <- Some cancelled;
  let run () =
    let result =
      try Ok (Host_pdf.search attrs.path ~query ~match_case
                ~cancelled:(fun () -> Atomic.get cancelled))
      with exn -> Error exn
    in
    if not (Atomic.get cancelled) then Host.enqueue (fun () ->
      match attrs_of store id with
      | Some current when current.instance = attrs.instance && current.path = attrs.path
                          && not (Atomic.get cancelled) && current.panel = "search"
                          && state.last_command = Some serial ->
          state.search_job <- None;
          (match result with
           | Error exn ->
               Printf.eprintf "PDF search failed: %s\n%!" (Printexc.to_string exn);
               emit_fields id current "pdf-find-result"
                 [ "serial", `Int serial; "current", `Int 0; "total", `Int 0 ]
           | Ok hits ->
               let total = Array.length hits in
               let rec starting_at index =
                 if index < 0 then total - 1
                 else if index >= total then 0
                 else
                   let page = fst hits.(index) in
                   if previous && page > current.page then starting_at (index - 1)
                   else if not previous && page < current.page then starting_at (index + 1)
                   else index
               in
               let selected = starting_at (if previous then total - 1 else 0) in
               let search = { query; match_case; hits; selected } in
               state.search <- Some search;
               publish_match id current state serial search)
      | _ -> ())
  in
  ignore (Thread.create run ())

let apply_command store id attrs state =
  if attrs.panel <> "search" && (state.search <> None || state.search_job <> None) then
    clear_search state;
  match attrs.command with
  | Some (`Assoc fields) ->
      (match List.assoc_opt "serial" fields with
       | Some (`Int serial) when state.last_command <> Some serial ->
           state.last_command <- Some serial;
           (match List.assoc_opt "action" fields with
            | Some (`String "clear") -> clear_search state
            | Some (`String "find") when attrs.panel = "search" ->
                let query = string_member (`Assoc fields) "query" in
                let match_case = List.assoc_opt "case" fields = Some (`Bool true) in
                let previous = List.assoc_opt "previous" fields = Some (`Bool true) in
                (match state.search with
                 | Some search when search.query = query && search.match_case = match_case ->
                     let count = Array.length search.hits in
                     if count > 0 then
                       search.selected <- (search.selected + count + (if previous then -1 else 1)) mod count;
                     publish_match id attrs state serial search
                 | _ -> start_search store id attrs state serial query match_case previous)
            | Some (`String "bookmark") ->
                (match List.assoc_opt "page" fields, List.assoc_opt "x" fields, List.assoc_opt "y" fields with
                 | Some (`Int page), Some x, Some y when page > 0 ->
                     let coord = function `Int n -> float n | `Float n -> n | _ -> 0. in
                     state.reveal <- Some (page, Bookmark (coord x, coord y))
                 | _ -> ())
            | _ -> ())
       | _ -> ())
  | _ -> ()

let paint ~repaint ctx store node frame =
  let id = Lui_store.node_id node in
  match attrs_of store id with
  | None -> []
  | Some attrs ->
      let state = state_for id attrs in
      let attrs = zoom_attrs state attrs in
      apply_command store id attrs state;
      let geom = geometry ctx attrs frame in
      let bounds =
        if attrs.panel = "" then None else Some (panel_bounds ctx frame geom.toolbar_h)
      in
      if bounds <> state.panel_bounds then begin
        state.panel_bounds <- bounds;
        Option.iter (fun bounds ->
          emit_fields id attrs "pdf-panel-bounds" (panel_bounds_fields bounds)) bounds
      end;
      sync_zoom state attrs geom;
      apply_highlight_jump state attrs geom;
      apply_reveal state attrs geom;
      let flash = highlight_flash_opacity state (fun () -> repaint id) in
      state.scroll_x <- Float.max 0. state.scroll_x;
      normalize_scroll state attrs geom;
      let pages = pages_in_view state attrs geom in
      remember_anchor_scale state attrs geom;
      if not (List.mem_assoc (current_page state attrs) pages) then
        report_viewport_page id state attrs geom.content pages;
      let dark = Theme_vars.current_dark () in
      let surface, toolbar_bg, fg =
        match attrs.theme with
        | "warm" -> color 249 239 219 255, color 252 246 234 255, color 68 64 60 255
        | "dark" -> color 10 66 81 255, color 8 55 68 255, color 224 242 245 255
        | "light" -> color 244 244 245 255, color 255 255 255 255, color 63 63 70 255
        | _ when dark -> color 24 24 27 255, color 39 39 42 255, color 228 228 231 255
        | _ -> color 244 244 245 255, color 255 255 255 255, color 63 63 70 255
      in
      let page_shadow = if dark then color 0 0 0 120 else color 0 0 0 42 in
      let alpha = 1. in
      let base =
        [ solid_fill surface frame alpha;
          solid_fill toolbar_bg (rect frame.x frame.y frame.w geom.toolbar_h) alpha ]
      in
      let page_ops (page_number, page_dst) =
        let scale = bounded_raster_scale state attrs page_number
          (page_scale state attrs geom page_number *. geom.device_scale) in
        let raster = match page_image attrs page_number scale with
        | Some image ->
            [ solid_fill page_shadow
                (rect (page_dst.x +. (2. *. ctx.scale)) (page_dst.y +. (3. *. ctx.scale)) page_dst.w page_dst.h)
                alpha;
              Image
                {
                  irect2 = page_dst;
                  iradii = (0., 0., 0., 0.);
                  icontinuous = false;
                  iimage = image;
                  isrc = rect 0. 0. (float image.iw) (float image.ih);
                  igrayscale = false;
                  iopacity = alpha;
                } ]
        | None ->
            [ solid_fill (color 255 255 255 255) page_dst alpha ]
            @ label_ops ctx id page_dst "PDF unavailable" fg alpha
        in
        raster @ highlight_ops attrs page_number page_dst alpha flash
        @ search_highlight_ops state page_number page_dst
        @ (match state.selection with
           | None -> []
           | Some selection ->
               Option.value (List.assoc_opt page_number selection.pages) ~default:[]
               |> List.filter_map (highlight_rect page_dst)
               |> List.map (fun box -> solid_fill (color 59 130 246 70) box alpha))
      in
      let drag_ops =
        match state.drag with
        | None -> []
        | Some drag ->
            (match List.find_opt (fun (_, page) -> inside page drag.x0 drag.y0) pages with
             | None -> []
             | Some (_, page) when inside geom.content drag.x0 drag.y0 ->
                 let x = Float.max page.x (Float.min drag.x0 drag.x1) in
                 let y = Float.max page.y (Float.min drag.y0 drag.y1) in
                 let right = Float.min (page.x +. page.w) (Float.max drag.x0 drag.x1) in
                 let bottom = Float.min (page.y +. page.h) (Float.max drag.y0 drag.y1) in
                 if right -. x < 1. || bottom -. y < 1. then []
                 else [ solid_fill (color 59 130 246 70) (rect x y (right -. x) (bottom -. y)) alpha ]
             | Some _ -> [])
      in
      let clip = Push_clip { crect = geom.content; cradii = (0., 0., 0., 0.); ccontinuous = false } in
      let buttons = button_rects ctx attrs frame in
      let position br =
        let top = (br.y -. frame.y) /. ctx.scale in
        let right = (frame.x +. frame.w -. br.x -. br.w) /. ctx.scale in
        top, right
      in
      let pager_position =
        match List.assoc_opt "pager-space" buttons with
        | Some pager when pager.x >= frame.x +. (4. *. ctx.scale) ->
            let top, right = position pager in
            Some (int_of_float top, int_of_float right)
        | _ -> None
      in
      let actions =
        List.filter_map (fun (name, br) ->
          if List.mem_assoc name Pdf.toolbar_actions
             && br.x >= frame.x && br.y +. br.h <= frame.y +. frame.h then
            Some (name, position br)
          else None) buttons
      in
      let toolbar_layout = pager_position, actions in
      if attrs.instance <> "" && toolbar_layout <> state.toolbar_layout then begin
        state.toolbar_layout <- toolbar_layout;
        let fields =
          match pager_position with
          | Some (top, right) ->
              [ "top", `Int top; "right", `Int right; "pageCount", `Int state.page_count ]
          | None -> []
        in
        let actions =
          List.map (fun (name, (top, right)) ->
            `Assoc [ "name", `String name; "top", `Float top; "right", `Float right ]) actions
        in
        emit_fields id attrs "pdf-toolbar-layout" (("actions", `List actions) :: fields)
      end;
      let toolbar_ops =
        List.concat_map
          (fun (name, br) ->
            let active =
              (name = "highlight" && attrs.highlight_mode)
              || (name = "area" && attrs.area_mode)
              || ((name = "search" || name = "outline") && name = attrs.panel)
            in
            let bg = if active then color 59 130 246 90 else color 0 0 0 0 in
            let chrome =
              if name = "close" then label_ops ctx id br (label_of attrs "close" "Close") fg alpha
              else if name = "pager-space" then []
              else
                icon_ops br
                  (if name = "popout" && attrs.popout then "window-minimize" else name)
                  fg alpha
            in
            rounded_fill bg (6. *. ctx.Lui_paint.scale) br alpha :: chrome)
          buttons
      in
      let overlay_ops =
        (match state.menu with
         | Some menu when menu.node = id ->
             menu_ops ctx id frame attrs menu fg alpha
         | _ -> [])
        @ if state.settings_open then settings_ops ctx id frame attrs fg alpha else []
      in
      let before = !image_cache_clock in
      let page_ops = List.concat_map page_ops pages in
      trim_image_cache ~before;
      base @ [ clip ] @ page_ops @ drag_ops @ [ Pop_clip ]
      @ toolbar_ops
      @ overlay_ops

let json_escape text =
  let buffer = Buffer.create (String.length text + 8) in
  String.iter
    (fun ch ->
      match ch with
      | '"' -> Buffer.add_string buffer "\\\""
      | '\\' -> Buffer.add_string buffer "\\\\"
      | '\n' -> Buffer.add_string buffer "\\n"
      | '\r' -> Buffer.add_string buffer "\\r"
      | '\t' -> Buffer.add_string buffer "\\t"
      | _ -> Buffer.add_char buffer ch)
    text;
  Buffer.contents buffer

let emit store node_id name extra =
  match attrs_of store node_id with
  | None -> ()
  | Some attrs ->
      let common =
        [ "\"repo\":\"" ^ json_escape attrs.repo ^ "\"";
          "\"identity\":\"" ^ json_escape attrs.identity ^ "\"";
          "\"instance\":\"" ^ json_escape attrs.instance ^ "\"";
          "\"nodeId\":" ^ string_of_int node_id ]
      in
      Native_embed.platform_event
        (name ^ "\n{" ^ String.concat "," (common @ extra) ^ "}")


let emit_hl store node_id name hl_id extra =
  emit store node_id name
    (("\"id\":\"" ^ json_escape hl_id ^ "\"") :: extra)

let highlight_text attrs hl_id =
  match attrs.hls_json with
  | `List items ->
      List.find_map
        (function
          | `Assoc fields
            when List.assoc_opt "id" fields = Some (`String hl_id) -> (
              match List.assoc_opt "text" fields with
              | Some (`String text) when String.trim text <> "" -> Some text
              | _ -> None)
          | _ -> None)
        items
  | _ -> None

let replace_payload_color payload color =
  match json_parse payload with
  | Some (`Assoc fields) ->
      let found = List.exists (fun (key, _) -> key = "color") fields in
      let fields =
        if found then
          List.map
            (fun (key, value) -> if key = "color" then (key, `String color) else (key, value))
            fields
        else ("color", `String color) :: fields
      in
      Some (Yojson.Safe.to_string (`Assoc fields))
  | _ -> None

let payload_text payload =
  match json_parse payload with
  | Some (`Assoc fields) -> (
      match List.assoc_opt "text" fields with
      | Some (`String text) when String.trim text <> "" -> Some text
      | _ -> None)
  | _ -> None

let emit_pending_area store node_id color area =
  emit store node_id "pdf-hl-area"
    [ "\"id\":\"" ^ area.pending_area_id ^ "\"";
      "\"page\":" ^ string_of_int area.pending_area_page;
      "\"color\":\"" ^ color ^ "\"";
      "\"text\":\"\"";
      "\"bounding\":" ^ area.pending_area_rect;
      "\"rects\":[" ^ area.pending_area_rect ^ "]";
      "\"png\":\"" ^ area.pending_area_png ^ "\"" ]

let run_menu_action store node_id action ?menu hl_id =
  let pending_text = Option.bind menu (fun menu -> menu.pending_text) in
  let pending_area = Option.bind menu (fun menu -> menu.pending_area) in
  match action with
  | "copy" -> emit_hl store node_id "pdf-hl-ref" hl_id []
  | "open" -> emit_hl store node_id "pdf-hl-link" hl_id []
  | "copy-text" ->
      let text =
        match menu with
        | Some menu -> menu.copy_text
        | None -> Option.bind (attrs_of store node_id) (fun attrs -> highlight_text attrs hl_id)
      in
      Option.iter (fun text -> ignore (Host_platform.Shell.clipboard_write text)) text
  | "delete" -> emit_hl store node_id "pdf-hl-del" hl_id []
  | "yellow" | "red" | "green" | "blue" | "purple" -> (
      match pending_text, pending_area with
      | Some payload, None ->
          Option.iter
            (fun payload ->
              Native_embed.platform_event ("pdf-hl-add\n" ^
                (match json_parse payload with
                 | Some (`Assoc fields) -> (
                     match attrs_of store node_id with
                     | Some attrs ->
                         let common =
                           [ ("repo", `String attrs.repo); ("identity", `String attrs.identity);
                             ("instance", `String attrs.instance); ("nodeId", `Int node_id) ]
                         in
                         Yojson.Safe.to_string (`Assoc (fields @ common))
                     | None -> payload)
                 | _ -> payload)))
            (replace_payload_color payload action)
      | None, Some area -> emit_pending_area store node_id action area
      | _ ->
          emit_hl store node_id "pdf-hl-color" hl_id
            [ "\"color\":\"" ^ action ^ "\"" ])
  | _ -> ()

let hit_button ctx attrs frame x y =
  List.find_opt (fun (_name, rect) -> inside rect x y) (button_rects ctx attrs frame)

let change_scale attrs current_fit delta =
  let current = Option.value (numeric_scale attrs.scale_text) ~default:current_fit in
  let next = clamp_scale (current *. delta) in
  Printf.sprintf "%.2f" next

let master_rect_json page x1 y1 x2 y2 =
  Printf.sprintf
    "{\"x1\":%.6f,\"y1\":%.6f,\"x2\":%.6f,\"y2\":%.6f,\"w\":%.6f,\"h\":%.6f}"
    (x1 *. page.w) (y1 *. page.h) (x2 *. page.w) (y2 *. page.h)
    page.w page.h

let scale_position_rect page json =
  match json with
  | `Assoc fields ->
      let number key =
        match List.assoc_opt key fields with
        | Some (`Float value) -> value
        | Some (`Int value) -> float value
        | _ -> 0.
      in
      `Assoc
        [ "x1", `Float (number "x1" *. page.w);
          "y1", `Float (number "y1" *. page.h);
          "x2", `Float (number "x2" *. page.w);
          "y2", `Float (number "y2" *. page.h);
          "w", `Float page.w;
          "h", `Float page.h ]
  | _ -> json

let scale_position_fields page fields =
  let replace key value fields =
    List.map (fun (name, existing) -> if name = key then (name, value) else (name, existing)) fields
  in
  let fields =
    match List.assoc_opt "bounding" fields with
    | Some value -> replace "bounding" (scale_position_rect page value) fields
    | None -> fields
  in
  match List.assoc_opt "rects" fields with
  | Some (`List rects) -> replace "rects" (`List (List.map (scale_position_rect page) rects)) fields
  | _ -> fields

let selection_fields attrs page_number (x0, y0) (x1, y1) =
  match json_parse (Host_pdf.selection_json attrs.path page_number x0 y0 x1 y1) with
  | Some (`Assoc fields) -> fields
  | _ -> []

let selection_text fields =
  match List.assoc_opt "text" fields with
  | Some (`String text) -> text
  | _ -> ""

let selection_payload attrs page_number page x0 y0 x1 y1 =
  try
    let fields = selection_fields attrs page_number
        (pdf_point page ~x:x0 ~y:y0) (pdf_point page ~x:x1 ~y:y1) in
    let text = Pdf_selection_text.normalize (selection_text fields) in
    if String.trim text = "" then None
    else
      let fields = List.filter (fun (key, _) -> key <> "text") fields in
      Some (Yojson.Safe.to_string (`Assoc
        ([ "id", `String (Host.random_uuid ());
           "page", `Int page_number;
           "color", `String attrs.last_color;
           "text", `String text ] @ scale_position_fields page fields)))
  with _ -> None

let cross_page_selection attrs ((page0, _) as start) ((page1, _) as finish) =
  let first, last = if page0 < page1 then start, finish else finish, start in
  try
    let fragments =
      Host_pdf.selection_across_pages_json attrs.path first last
      |> List.map (fun json ->
           match json_parse json with Some (`Assoc fields) -> fields | _ -> [])
    in
    let text =
      List.map selection_text fragments
      |> List.filter (fun text -> String.trim text <> "")
      |> String.concat "\n" |> Pdf_selection_text.normalize
    in
    if String.trim text = "" then None
    else
      let pages = List.mapi (fun offset fields ->
        fst first + offset, highlight_rect_values fields) fragments in
      Some (text, pages)
  with _ -> None

let base64_encode input =
  let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/" in
  let output = Buffer.create (((Bytes.length input + 2) / 3) * 4) in
  let byte index = if index < Bytes.length input then Char.code (Bytes.get input index) else 0 in
  let rec loop index =
    if index < Bytes.length input then (
      let b0 = byte index and b1 = byte (index + 1) and b2 = byte (index + 2) in
      let remain = Bytes.length input - index in
      Buffer.add_char output alphabet.[b0 lsr 2];
      Buffer.add_char output alphabet.[((b0 land 3) lsl 4) lor (b1 lsr 4)];
      Buffer.add_char output (if remain > 1 then alphabet.[((b1 land 15) lsl 2) lor (b2 lsr 6)] else '=');
      Buffer.add_char output (if remain > 2 then alphabet.[b2 land 63] else '=');
      loop (index + 3))
  in
  loop 0;
  Buffer.contents output

let area_png attrs raster_scale page_number page x0 y0 x1 y1 =
  let nx0, ny0 = pdf_point page ~x:x0 ~y:y0 in
  let nx1, ny1 = pdf_point page ~x:x1 ~y:y1 in
  let left = Float.min nx0 nx1 and right = Float.max nx0 nx1 in
  let top = Float.min ny0 ny1 and bottom = Float.max ny0 ny1 in
  if right -. left < 0.005 || bottom -. top < 0.005 then None
  else
    try
      let ppm = Host_pdf.render_ppm attrs.path page_number raster_scale in
      match Host_image.decode ppm with
      | Error _ -> None
      | Ok source ->
          let sx = int_of_float (left *. float source.iw) in
          let sy = int_of_float (top *. float source.ih) in
          let sw = max 1 (int_of_float ((right -. left) *. float source.iw)) in
          let sh = max 1 (int_of_float ((bottom -. top) *. float source.ih)) in
          let width = min sw (source.iw - sx) and height = min sh (source.ih - sy) in
          if width <= 0 || height <= 0 then None
          else
            let image = Image.create_rgb ~alpha:true ~max_val:255 width height in
            Image.fill_rgb ~alpha:0 image 0 0 0;
            for y = 0 to height - 1 do
              for x = 0 to width - 1 do
                let offset = (((sy + y) * source.iw) + sx + x) * 4 in
                let r = Char.code (Bytes.get source.ipix offset) in
                let g = Char.code (Bytes.get source.ipix (offset + 1)) in
                let b = Char.code (Bytes.get source.ipix (offset + 2)) in
                let a = Char.code (Bytes.get source.ipix (offset + 3)) in
                Image.write_rgba image x y r g b a
              done
            done;
            let encoded = Buffer.create 1024 in
            ImageLib.PNG.write (ImageUtil.chunk_writer_of_buffer encoded) image;
            Some (base64_encode (Buffer.to_bytes encoded))
    with _ -> None


external native_menu_popup : string -> int = "logseq_native_menu_popup"

let native_pdf_menu store node_id attrs hl_id ~x ~y =
  if not Host_platform.is_macos then false
  else begin
    let item tag label extra =
      Printf.sprintf "{\"label\":\"%s\",\"tag\":%d%s}"
        (json_escape label) tag extra
    in
    let dot hex = Printf.sprintf ",\"dot\":\"%s\"" hex in
    let copy_text_item =
      match highlight_text attrs hl_id with
      | Some _ -> [ item 7 (label_of attrs "copy-text" "Copy text") "" ]
      | None -> []
    in
    let items =
      [ item 0 (label_of attrs "yellow" "Yellow") (dot "#facc15")
      ; item 1 (label_of attrs "red" "Red") (dot "#ef4444")
      ; item 2 (label_of attrs "green" "Green") (dot "#22c55e")
      ; item 3 (label_of attrs "blue" "Blue") (dot "#3b82f6")
      ; item 4 (label_of attrs "purple" "Purple") (dot "#a855f7")
      ; item 5 (label_of attrs "copy-ref" "Copy reference") ""
      ; item 6 (label_of attrs "linked-ref" "Open reference") "" ]
      @ copy_text_item
      @ [ item 8 (label_of attrs "delete" "Delete") "" ]
    in
    let spec =
      Printf.sprintf
        "{\"cx\":%.1f,\"cy\":%.1f,\"atop\":%.1f,\"flip\":false,\"max_h\":420,\"items\":[%s]}"
        (x +. 72.) y y (String.concat "," items)
    in
    match native_menu_popup spec with
    | 0 -> run_menu_action store node_id "yellow" hl_id; true
    | 1 -> run_menu_action store node_id "red" hl_id; true
    | 2 -> run_menu_action store node_id "green" hl_id; true
    | 3 -> run_menu_action store node_id "blue" hl_id; true
    | 4 -> run_menu_action store node_id "purple" hl_id; true
    | 5 -> run_menu_action store node_id "copy" hl_id; true
    | 6 -> run_menu_action store node_id "open" hl_id; true
    | 7 -> run_menu_action store node_id "copy-text" hl_id; true
    | 8 -> run_menu_action store node_id "delete" hl_id; true
    | _ -> true
  end

let pdf_context scale frame =
  { Lui_paint.hooks = Lui_paint.default_hooks; scale; viewport = frame; deferred = Queue.create () }

let panel_identifier store id =
  Lui_store.string_prop store id "accessibility-identifier" = Some "native-pdf-panel"

let rec focus_in_panel store id =
  id <> 0 && Lui_store.mem store id
  && (panel_identifier store id
      || Option.fold ~none:false ~some:(focus_in_panel store) (Lui_store.parent store id))

let current_viewer store f =
  Hashtbl.fold
    (fun id _ found ->
      if found = None && Lui_store.mem store id then
        Option.bind (attrs_of store id) (fun attrs -> f id attrs)
      else found)
    states None

let toggle_panel ?return_focus id attrs ctx frame panel =
  let rec encode_bookmark (item : Host_pdf.bookmark) =
    let destination, zoom =
      match item.destination with
      | None -> `Null, []
      | Some (page, x, y, zoom) ->
          `List [ `Int page; `Float x; `Float y ],
          Option.fold ~none:[] ~some:(fun scale -> [ "zoom", `Float scale ]) zoom
    in
    `Assoc
      ([ "title", `String item.title;
         "destination", destination;
         "children", `List (List.map encode_bookmark item.children) ] @ zoom)
  in
  let bounds = panel_bounds ctx frame (toolbar_height ctx attrs frame.w) in
  let bookmarks =
    if panel <> "outline" || attrs.panel = panel then []
    else
      try Host_pdf.outline attrs.path |> List.map encode_bookmark
      with exn ->
        Printf.eprintf "PDF outline could not be loaded: %s\n%!" (Printexc.to_string exn);
        []
  in
  let focus = Option.fold ~none:[] ~some:(fun id -> [ "returnFocus", `Int id ]) return_focus in
  emit_fields id attrs "pdf-panel"
    ([ "name", `String panel; "bookmarks", `List bookmarks ] @ focus @ panel_bounds_fields bounds)

let is_panel_trigger = function "search" | "outline" -> true | _ -> false

let run_toolbar_action ?return_focus id attrs state ctx frame geom = function
  | ("search" | "outline") as panel -> toggle_panel ?return_focus id attrs ctx frame panel
  | ("zoom-in" | "zoom-out") as name ->
      let delta = if name = "zoom-in" then 1.1 else 1. /. 1.1 in
      let current = zoom_attrs state attrs in
      let fit = page_scale state current geom (current_page state current) in
      request_scale id state attrs (change_scale current fit delta)
  | "auto-fit" ->
      request_scale id state attrs "auto"
  | "popout" -> emit_fields id attrs "pdf-popout" []
  | _ -> ()

let activate_toolbar_action ~repaint store ~scale ~frame ~node_id:id ~instance ~trigger name =
  match attrs_of store id, Hashtbl.find_opt states id with
  | Some attrs, Some state
    when attrs.instance = string_of_int instance
         && state.key = (attrs.instance, attrs.path)
         && List.mem_assoc name (snd state.toolbar_layout) ->
      state.selection <- None;
      if attrs.panel <> "" && not (is_panel_trigger name) then
        emit_fields id attrs "pdf-panel-outside" [];
      if Option.is_some state.menu then state.menu <- None
      else if state.settings_open then state.settings_open <- false
      else begin
        let ctx = pdf_context scale frame in
        run_toolbar_action ~return_focus:trigger id attrs state ctx frame
          (geometry ctx attrs frame) name
      end;
      repaint id
  | _ -> ()

let pdf_shortcuts = ["pdf/next-page"; "pdf/previous-page"; "pdf/close"; "pdf/find"]

let scroll_document id attrs state geom ~dx vertical =
  let current_attrs = zoom_attrs state attrs in
  sync_zoom state current_attrs geom;
  let anchor_page = state.anchor_page in
  let scroll_x = state.scroll_x and scroll_y = state.scroll_y in
  state.scroll_x <- Float.max 0. (scroll_x +. dx);
  (match vertical with
   | `By dy -> state.scroll_y <- scroll_y +. dy
   | `Start ->
       state.anchor_page <- 1;
       state.scroll_y <- 0.
   | `End ->
       let last_page = unscrolled_page state current_attrs geom state.page_count in
       state.anchor_page <- state.page_count;
       state.scroll_y <- last_page.h +. 2. *. geom.page_margin -. geom.content.h);
  normalize_scroll state current_attrs geom;
  let pages = pages_in_view state current_attrs geom in
  remember_anchor_scale state current_attrs geom;
  let horizontal_max =
    List.fold_left (fun limit (_, page) -> Float.max limit (horizontal_limit geom page)) 0. pages
  in
  state.scroll_x <- Float.min state.scroll_x horizontal_max;
  if state.anchor_page <> anchor_page
     || state.scroll_x <> scroll_x || state.scroll_y <> scroll_y then
    report_viewport_page id state current_attrs geom.content pages

let handle_key store ~ui ~scale ~rect_of ?key_name input =
  let module Ui = Lui_window.Ui in
  let focused = Ui.focused ui in
  let in_panel = focus_in_panel store focused in
  let in_finder =
    focused <> 0 && Lui_store.mem store focused
    && Lui_store.string_prop store focused "accessibility-identifier" = Some "native-pdf-find-input"
  in
  let keyboard_blocked = lazy (Ui.open_menu ui <> 0 || Option.is_some (Ui.modal_scope ui store)) in
  let handle f =
    Option.is_some (current_viewer store (fun id attrs ->
      if Lazy.force keyboard_blocked then None else f id attrs))
  in
  let editable = Lui_text_input.editable store focused in
  let shortcut_handled =
    match input, key_name with
    | Lui_window.Input.Key_down (_, mods, _), Some key ->
      Option.is_some (current_viewer store (fun id attrs ->
        let state = Hashtbl.find states id in
        if editable then begin
          Keymap_data.reset_chord state.shortcut_keys;
          None
        end else
          match Keymap_data.match_key ~timeout_ms:1500. state.shortcut_keys ~ids:pdf_shortcuts
              ~key ~meta:mods.meta ~ctrl:mods.ctrl ~shift:mods.shift ~alt:mods.alt with
          | No_match -> None
          | _ when Lazy.force keyboard_blocked ->
              Keymap_data.reset_chord state.shortcut_keys;
              None
          (* Global chords can share this prefix. Only claim a complete
             PDF command, and clear the global chord when its stroke is eaten. *)
          | Prefix -> None
          | Command command ->
              Editor_keys.cancel_pending_chord ();
              (match command with
               | "pdf/close" -> emit_fields id attrs "pdf-close" []
               | "pdf/find" ->
                   let frame = rect_of id in
                   toggle_panel id attrs (pdf_context scale frame) frame "search"
               | _ -> step_page id state attrs (if command = "pdf/next-page" then 1 else -1));
              Some ()))
    | _ -> false
  in
  if shortcut_handled then true else
  match input with
  | Lui_window.Input.Key_down
      ((Lui_window.Input.Arrow_up | Lui_window.Input.Arrow_down
       | Lui_window.Input.Arrow_left | Lui_window.Input.Arrow_right
       | Lui_window.Input.Page_up | Lui_window.Input.Page_down
       | Lui_window.Input.Home | Lui_window.Input.End | Lui_window.Input.Space) as key,
       mods, _)
    when not (mods.ctrl || mods.alt || mods.meta) && not editable
         && (not mods.shift || key = Lui_window.Input.Space) ->
      handle (fun id attrs ->
        let state = Hashtbl.find states id in
        match state.keyboard_scroll_focus with
        | None -> None
        | Some focus_at_press
          when key = Lui_window.Input.Space && focused <> 0 && focused <> focus_at_press ->
            (* Space can activate a control that gained focus after the PDF click. *)
            None
        | Some _ when Option.is_some state.drag -> Some ()
        | Some _ ->
          let frame = rect_of id in
          let geom = geometry (pdf_context scale frame) attrs frame in
          let line = 40. *. geom.device_scale in
          let page = 0.875 *. geom.content.h in
          let dx, vertical =
            match key with
            | Lui_window.Input.Arrow_up -> 0., `By (-. line)
            | Lui_window.Input.Arrow_down -> 0., `By line
            | Lui_window.Input.Arrow_left -> -. line, `By 0.
            | Lui_window.Input.Arrow_right -> line, `By 0.
            | Lui_window.Input.Page_up -> 0., `By (-. page)
            | Lui_window.Input.Page_down -> 0., `By page
            | Lui_window.Input.Home -> 0., `Start
            | Lui_window.Input.End -> 0., `End
            | Lui_window.Input.Space -> 0., `By (if mods.shift then -. page else page)
            | _ -> 0., `By 0.
          in
          scroll_document id attrs state geom ~dx vertical;
          Some ())
  | Lui_window.Input.Key_down (Lui_window.Input.Escape, _, false) when in_panel ->
      handle (fun id attrs ->
        emit_fields id attrs "pdf-panel-escape" [];
        Some ())
  | Lui_window.Input.Key_down (Lui_window.Input.Return, mods, false)
    when in_finder && mods.shift && not (mods.ctrl || mods.alt || mods.meta) ->
      handle (fun id attrs ->
        emit_fields id attrs "pdf-find-previous" [];
        Some ())
  | Lui_window.Input.Key_down (Lui_window.Input.Escape, _, false) ->
      handle (fun id _ ->
        let state = Hashtbl.find states id in
        if state.selection = None && state.menu = None then None
        else begin
          state.selection <- None;
          state.menu <- None;
          Some ()
        end)
  | Lui_window.Input.Key_down (Lui_window.Input.Other scancode, mods, false)
    when Lui_window.Input.char_of_scancode scancode = Some 'c'
         && not (mods.shift || mods.alt)
         && (if Host_platform.is_macos then mods.meta && not mods.ctrl
             else mods.ctrl && not mods.meta)
         && not editable ->
      handle (fun id _ ->
        let state = Hashtbl.find states id in
        let menu = match state.menu with
          | Some _ as menu -> menu
          | None -> Option.map (fun selection -> selection.actions) state.selection in
        match menu with
        | Some ({ node; copy_text = Some _; _ } as menu) when node = id ->
            state.menu <- None;
            state.selection <- None;
            run_menu_action store id "copy-text" ~menu menu.hl_id;
            Some ()
        | _ -> None)
  | _ -> false

let handle_pointer_press ~focused ~hit_path =
  let path = hit_path () in
  let dismissed = ref false in
  Hashtbl.iter (fun id state ->
    state.keyboard_scroll_focus <- if List.mem id path then Some focused else None;
    if (Option.is_some state.menu || Option.is_some state.selection)
       && not (List.mem id path) then begin
      state.menu <- None;
      state.selection <- None;
      dismissed := true
    end) states;
  !dismissed

let handle_input store ~scale ~rect_of ~hit_path input =
  let find_pdf x y =
    let rec find = function
      | id :: _ when Lui_store.kind store id = "extension:logseq-pdf" -> Some id
      | _ :: rest -> find rest
      | [] -> None
    in
    let path = hit_path ~x:(x *. scale) ~y:(y *. scale) in
    find path
  in
  match input with
  | Lui_window.Input.Button_down (x, y, Lui_window.Input.Left, _, mods) -> (
      let dx = x *. scale and dy = y *. scale in
      let path = hit_path ~x:dx ~y:dy in
      if not (List.exists (panel_identifier store) path) then
        ignore (current_viewer store (fun id attrs ->
          if attrs.panel = "" then None else
          let frame = rect_of id in
          let is_trigger =
            List.mem id path
            && match hit_button (pdf_context scale frame) attrs frame dx dy with
               | Some (name, _) -> is_panel_trigger name
               | _ -> false
          in
          if not is_trigger then emit_fields id attrs "pdf-panel-outside" [];
          Some ()));
      match find_pdf x y with
      | None -> false
      | Some id -> (
          match attrs_of store id with
          | None -> true
          | Some attrs ->
              let state = state_for id attrs in
              let dx = x *. scale and dy = y *. scale in
              let area = attrs.can_annotate && (attrs.area_mode || mods.meta || mods.shift) in
              state.selection <- None;
              state.drag <- Some { node = id; area; x0 = dx; y0 = dy; x1 = dx; y1 = dy };
              true))
  | Lui_window.Input.Move (x, y) -> (
      last_pointer := (x, y);
      let updated =
        Hashtbl.fold
          (fun id state acc ->
            match state.drag with
            | Some drag when drag.node = id ->
                drag.x1 <- x *. scale;
                drag.y1 <- y *. scale;
                true || acc
            | _ -> acc)
          states false
      in
      updated)
  | Lui_window.Input.Button_down (x, y, Lui_window.Input.Right, _, _) -> (
      match find_pdf x y with
      | None -> false
      | Some _ -> true)
  | Lui_window.Input.Button_up (x, y, Lui_window.Input.Right, _) -> (
      match find_pdf x y with
      | None -> false
      | Some id -> (
          match attrs_of store id with
          | None -> true
          | Some attrs ->
              let state = state_for id attrs in
              let frame = rect_of id in
              let attrs = zoom_attrs state attrs in
              let geom = geometry (pdf_context scale frame) attrs frame in
              let dx = x *. scale and dy = y *. scale in
              let selected = Option.bind state.selection (fun selection ->
                Option.bind (page_at state attrs geom dx dy) (fun (number, page) ->
                  let boxes = Option.value (List.assoc_opt number selection.pages) ~default:[] in
                  if List.exists (fun box ->
                    Option.fold ~none:false ~some:(fun box -> inside box dx dy)
                      (highlight_rect page box)) boxes
                  then Some { selection.actions with menu_x = dx; menu_y = dy }
                  else None)) in
              let hit = Option.bind (page_at state attrs geom dx dy)
                  (fun (number, page) -> highlight_at attrs number page dx dy) in
              state.menu <-
                (match selected, hit with
                 | Some menu, _ -> Some menu
                 | None, Some hl_id ->
                     if native_pdf_menu store id attrs hl_id ~x ~y then None
                     else
                       Some
                         { node = id; hl_id; copy_text = highlight_text attrs hl_id;
                           pending_text = None; pending_area = None; menu_x = x *. scale; menu_y = y *. scale }
                 | None, None -> None);
              true))
  | Lui_window.Input.Button_up (x, y, Lui_window.Input.Left, mods) -> (
      let result = ref false in
      Hashtbl.iter
        (fun id state ->
          match state.drag with
          | None -> ()
          | Some drag when drag.node <> id -> ()
          | Some drag ->
              state.drag <- None;
              result := true;
              (match attrs_of store id with
               | None -> ()
               | Some raw_attrs ->
                   let attrs = zoom_attrs state raw_attrs in
                   let frame = rect_of id in
                   let host_ctx = pdf_context scale frame in
                   let geom = geometry host_ctx attrs frame in
                   let dx = x *. scale and dy = y *. scale in
                   let moved =
                     Float.abs (dx -. drag.x0) > 4. || Float.abs (dy -. drag.y0) > 4.
                   in
                   if not moved then (
                     let menu_handled =
                       match state.menu with
                       | Some menu when menu.node = id ->
                           state.menu <- None;
                           (match menu_hit host_ctx frame menu dx dy with
                            | Some action -> run_menu_action store id action ~menu menu.hl_id
                            | None -> ());
                           true
                       | _ -> false
                     in
                     if menu_handled then ()
                     else
                       let hl_hit =
                         if not state.settings_open then
                           Option.bind (page_at state attrs geom dx dy)
                             (fun (number, page) -> highlight_at attrs number page dx dy)
                         else None
                       in
                       match hl_hit with
                       | Some hl_id ->
                           state.menu <-
                             Some
                               { node = id; hl_id; copy_text = highlight_text attrs hl_id;
                                 pending_text = None; pending_area = None; menu_x = dx; menu_y = dy }
                       | None ->
                       if state.settings_open then (
                         match settings_hit host_ctx attrs frame dx dy with
                         | Some action ->
                             (match String.split_on_char ':' action with
                              | [ "theme"; value ] ->
                                  emit store id "pdf-flag" [ "\"name\":\"theme\""; "\"value\":\"" ^ value ^ "\"" ]
                              | [ "flag"; name ] ->
                                  let current =
                                    match name with
                                    | "dashed" -> attrs.dashed
                                    | "colored" -> attrs.colored
                                    | _ -> attrs.automenu
                                  in
                                  emit store id "pdf-flag"
                                    [ "\"name\":\"" ^ name ^ "\""; "\"value\":\"" ^ (if current then "false" else "true") ^ "\"" ]
                              | [ "metadata" ] ->
                                  state.settings_open <- false;
                                  open_metadata store id attrs
                              | _ -> ())
                         | None -> state.settings_open <- false)
                       else
                       let hit = hit_button host_ctx attrs frame dx dy in
                       match hit with
                       | Some ("close", _) -> emit store id "pdf-close" []
                       | Some ("settings", _) -> state.settings_open <- not state.settings_open
                       | Some (action, _) when List.mem_assoc action Pdf.toolbar_actions ->
                           run_toolbar_action id raw_attrs state host_ctx frame geom action
                       | Some ("annots", _) -> emit store id "pdf-annots" []
                       | Some ("highlight", _) ->
                           emit store id "pdf-mode"
                             [ "\"name\":\"highlight\""; "\"on\":" ^ if attrs.highlight_mode then "\"false\"" else "\"true\"" ]
                       | Some ("area", _) ->
                           emit store id "pdf-mode"
                             [ "\"name\":\"area\""; "\"on\":" ^ if attrs.area_mode then "\"false\"" else "\"true\"" ]
                       | Some ("next", _) -> step_page id state attrs 1
                       | Some ("prev", _) -> step_page id state attrs (-1)
                       | _ -> ())
                   else begin
                     state.menu <- None;
                     match page_at state attrs geom drag.x0 drag.y0 with
                     | None -> ()
                     | Some (page_number, page) ->
                       if drag.area then begin
                         let scale = bounded_raster_scale state attrs page_number
                           (page_scale state attrs geom page_number *. 2.) in
                         match area_png attrs scale page_number page drag.x0 drag.y0 dx dy with
                         | Some png ->
                             let nx0, ny0 = pdf_point page ~x:drag.x0 ~y:drag.y0 in
                             let nx1, ny1 = pdf_point page ~x:dx ~y:dy in
                             let left = Float.min nx0 nx1 and right = Float.max nx0 nx1 in
                             let top = Float.min ny0 ny1 and bottom = Float.max ny0 ny1 in
                             let rect_json = master_rect_json page left top right bottom in
                             let area_id = Host.random_uuid () in
                             state.menu <-
                               Some
                                 { node = id; hl_id = ""; copy_text = None;
                                   pending_text = None;
                                   pending_area =
                                     Some
                                       { pending_area_id = area_id;
                                         pending_area_page = page_number;
                                         pending_area_rect = rect_json;
                                         pending_area_png = png };
                                   menu_x = dx; menu_y = dy };
                             if attrs.area_mode then
                               emit store id "pdf-mode"
                                 [ "\"name\":\"area\""; "\"on\":\"false\"" ]
                         | None -> ()
                       end else if attrs.highlight_mode then begin
                         match selection_payload attrs page_number page drag.x0 drag.y0 dx dy with
                         | Some payload ->
                             Native_embed.platform_event ("pdf-hl-add\n" ^
                               (match json_parse payload with
                                | Some (`Assoc fields) ->
                                    let common =
                                      [ ("repo", `String attrs.repo); ("identity", `String attrs.identity);
                                        ("instance", `String attrs.instance); ("nodeId", `Int id) ]
                                    in
                                    Yojson.Safe.to_string (`Assoc (fields @ common))
                                | _ -> payload)
                             )
                         | None -> ()
                       end else begin
                         let pending_text, selected =
                           match page_at state attrs geom dx dy with
                           | Some (end_number, end_page) when end_number <> page_number ->
                               let start = pdf_point page ~x:drag.x0 ~y:drag.y0 in
                               let finish = pdf_point end_page ~x:dx ~y:dy in
                               None, cross_page_selection attrs (page_number, start) (end_number, finish)
                           | _ ->
                               let payload = selection_payload attrs page_number page drag.x0 drag.y0 dx dy in
                               let selected = Option.bind payload (fun payload ->
                                 Option.bind (payload_text payload) (fun text ->
                                   match json_parse payload with
                                   | Some (`Assoc fields) ->
                                       Some (text, [page_number, highlight_rect_values fields])
                                   | _ -> None)) in
                               payload, selected
                         in
                         Option.iter (fun (text, pages) ->
                           let menu =
                             { node = id; hl_id = ""; copy_text = Some text; pending_text;
                               pending_area = None; menu_x = dx; menu_y = dy } in
                           state.selection <- Some { actions = menu; pages };
                           state.menu <- if attrs.automenu || mods.alt then Some menu else None)
                           selected
                       end
                   end)
          )
        states;
      !result)
  | (Lui_window.Input.Wheel (dx, dy) | Lui_window.Input.Wheel_mods (dx, dy, _)) as wheel -> (
      let zoom = match wheel with
        | Lui_window.Input.Wheel_mods (_, _, mods) -> mods.ctrl || mods.meta
        | _ -> false
      in
      let x, y = !last_pointer in
      match find_pdf x y with
      | None -> false
      | Some id -> (
          match attrs_of store id with
          | None -> false
          | Some attrs ->
              let state = state_for id attrs in
              let frame = rect_of id in
              let geom = geometry (pdf_context scale frame) attrs frame in
              let x = x *. scale and y = y *. scale in
              if state.drag = None && inside geom.content x y then begin
                let current_attrs = zoom_attrs state attrs in
                sync_zoom state current_attrs geom;
                if zoom then begin
                  if dy <> 0. then zoom_at_pointer id attrs current_attrs state geom ~x ~y ~dy
                end else begin
                  (* Use the same points per SDL wheel unit as the Linux graph scroller. *)
                  let wheel_scale = if Host_platform.platform_code = 4 then 44. *. scale else scale in
                  scroll_document id attrs state geom
                    ~dx:(dx *. wheel_scale) (`By (-1. *. dy *. wheel_scale))
                end
              end;
              true))
  | _ -> false
