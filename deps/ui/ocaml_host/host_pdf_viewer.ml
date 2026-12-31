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

type drag_selection_key = {
  start_page : int;
  end_page : int;
  start_point : float * float;
  end_point : float * float;
}

type drag_selection_cache = {
  cached_key : drag_selection_key;
  cached_pages : (int * Yojson.Safe.t list) list;
}

type drag = {
  node : int;
  area : bool;
  x0 : float;
  y0 : float;
  mutable x1 : float;
  mutable y1 : float;
  mutable live_selection : drag_selection_cache option;
}

type pending_area_payload = {
  pending_area_id : string;
  pending_area_page : int;
  pending_area_rect : Yojson.Safe.t;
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

type toolbar_layout_state = {
  layout_pager : (int * int) option;
  layout_positions : (string * (float * float)) list;
  layout_overflow : string list;
}

type viewer_state = {
  mutable anchor_page : int;
  mutable scroll_x : float;
  mutable scroll_y : float;
  mutable scrollbar_grab : float option;
  mutable keyboard_scroll_focus : int option;
  mutable drag : drag option;
  mutable menu : menu option;
  mutable selection : text_selection option;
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
  mutable toolbar_layout : toolbar_layout_state;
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
  state.scrollbar_grab <- None;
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
        state.menu <- None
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
          scrollbar_grab = None; keyboard_scroll_focus = None;
          drag = None; menu = None; selection = None; key; page_count;
          document; shortcut_keys = Keymap_data.chord ();
          page_request = attrs.page_request; scroll_page = None; page_sizes = Hashtbl.create 16;
          rendered_scale = 0.; pending_scale = None; last_jump = None;
          highlight_flash = None;
          search = None; search_job = None; last_command = None; reveal = None;
          panel_bounds = None;
          toolbar_layout = { layout_pager = None; layout_positions = []; layout_overflow = [] } }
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

let toolbar_action_names attrs =
  let annotations = attrs.can_annotate || attrs.can_register in
  (if annotations then [ "highlight"; "area" ] else [])
  @ [ "outline"; "search"; "zoom-out"; "zoom-in"; "auto-fit" ]
  @ (if annotations then [ "annots" ] else [])
  @ [ "settings"; "popout" ]

let button_width scale name =
  float (if name = "pager-space" then Pdf.pager_width else Pdf.toolbar_button_size) *. scale

let page_inset = 12.
let toolbar_gap = 4.
let toolbar_leading = 8.
(* The close glyph has a nine-point optical inset in its 28pt hit target. *)
let toolbar_trailing = page_inset -. float Pdf.close_icon_inset

let toolbar_tail_names = [ "pager-space"; "prev"; "next"; "close" ]

type toolbar_plan = {
  row_buttons : string list;
  overflow_actions : string list;
}

let plan_toolbar ~width ~scale ~toolbar_left action_names =
  (* Reserve the trailing controls first. Include a gap after each button
     and add the last gap back to the budget. *)
  let gap = toolbar_gap in
  let budget = width /. scale -. toolbar_left -. toolbar_leading -. toolbar_trailing +. gap in
  let pitch name = button_width 1. name +. gap in
  let remaining = List.fold_left (fun space name -> space -. pitch name) budget in
  let compact_pager = [ "pager-space"; "close" ] in
  let tail, forced_overflow =
    if remaining ("more" :: toolbar_tail_names) >= 0. then toolbar_tail_names, []
    else if remaining ("more" :: compact_pager) >= 0. then compact_pager, [ "prev"; "next" ]
    else [ "close" ], [ "prev"; "next" ]
  in
  if forced_overflow = [] && remaining (action_names @ tail) >= 0. then
    { row_buttons = action_names @ tail; overflow_actions = [] }
  else
    let slots = max 0 (int_of_float (remaining ("more" :: tail) /. pitch "more")) in
    (* Keep the two zoom controls together. *)
    let count = if slots > 0 && List.nth_opt action_names slots = Some "zoom-in" then slots - 1 else slots in
    { row_buttons = List.take count action_names @ ("more" :: tail)
    ; overflow_actions = List.drop count action_names @ forced_overflow }

let current_toolbar_plan ctx attrs width =
  plan_toolbar ~width ~scale:ctx.Lui_paint.scale
    ~toolbar_left:(float attrs.toolbar_left) (toolbar_action_names attrs)

let toolbar_height ctx = float Chrome.header_height *. ctx.Lui_paint.scale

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

let geometry ctx _attrs r =
  let s = ctx.Lui_paint.scale in
  let toolbar_h = toolbar_height ctx in
  let margin = page_inset *. s in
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

let page_pitch state attrs geom page =
  (unscrolled_page state attrs geom page).h +. geom.page_margin

(* Use page fractions so dragging never measures all the intervening pages.
   Walk back just one viewport to find the last legal anchor. *)
let scrollbar state attrs geom =
  let r = geom.content and s = geom.device_scale in
  let pitch = page_pitch state attrs geom in
  let rec end_position page remaining =
    let height = pitch page in
    if remaining < height then float page -. remaining /. height
    else if page = 1 then 0.
    else end_position (page - 1) (remaining -. height)
  in
  let limit = end_position state.page_count (r.h -. geom.page_margin) in
  if limit <= 0. || r.h <= Lui_theme.scrollbar_min_thumb *. s then None
  else
    let total = float state.page_count +. geom.page_margin /. pitch 1 in
    let height = Float.max (Lui_theme.scrollbar_min_thumb *. s) (r.h *. (1. -. limit /. total)) in
    let position = float (state.anchor_page - 1) +. state.scroll_y /. pitch state.anchor_page in
    let y = r.y +. (r.h -. height) *. Float.min 1. (position /. limit) in
    let width = Lui_theme.scrollbar_width *. s in
    Some (rect (r.x +. r.w -. width -. Lui_theme.scrollbar_margin *. s) y width height, limit)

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

let page_available state page = page >= 1 && page <= state.page_count

let step_page id state attrs step =
  let page = current_page state attrs + step in
  if page_available state page then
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

type pinch_anchor = viewer_state * int * float * float

let zoom_at_pointer ?pinch id attrs current_attrs state geom ~x ~y ~factor =
  let vertical_distance page =
    Float.max (page.y -. y) (Float.max 0. (y -. page.y -. page.h))
  in
  let nearest () =
    List.fold_left (fun best ((_, page) as candidate) ->
      match best with
      | Some (_, previous) when vertical_distance previous <= vertical_distance page -> best
      | _ -> Some candidate) None (pages_in_view state current_attrs geom)
  in
  (* A short page cannot scroll until it fills the viewport. Keep the
     original page point even while intermediate offsets are clamped. *)
  let anchor =
    match pinch with
    | Some { contents = Some (owner, number, u, v) } when owner == state ->
        Some (number, u, v)
    | _ ->
        Option.map (fun (number, before) ->
          let u = (x -. before.x) /. before.w and v = (y -. before.y) /. before.h in
          Option.iter (fun slot -> slot := Some (state, number, u, v)) pinch;
          number, u, v) (nearest ())
  in
  Option.iter (fun (number, u, v) ->
    let current = page_scale state current_attrs geom number in
    (* A fitted scale can already be outside the manual zoom limits. *)
    let next =
      if factor > 1. then Float.max current (Float.min max_zoom_scale (current *. factor))
      else Float.min current (Float.max min_zoom_scale (current *. factor))
    in
    if next <> current then begin
      let scale_text = Printf.sprintf "%.12g" next in
      let scaled = { attrs with scale_text } in
      let after = unscrolled_page state scaled geom number in
      state.anchor_page <- number;
      state.scroll_x <- Float.max 0.
        (Float.min (horizontal_limit geom after) (after.x +. u *. after.w -. x));
      state.scroll_y <- after.y +. v *. after.h -. y;
      normalize_scroll state scaled geom;
      let pages = pages_in_view state scaled geom in
      remember_anchor_scale state scaled geom;
      request_scale id state attrs scale_text;
      report_viewport_page id state scaled geom.content pages
    end) anchor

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

let highlight_color name =
  let r, g, b, a = Pdf.highlight_rgba name in
  color r g b a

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

let selection_fields attrs page_number (x0, y0) (x1, y1) =
  match json_parse (Host_pdf.selection_json attrs.path page_number x0 y0 x1 y1) with
  | Some (`Assoc fields) -> fields
  | _ -> []

let selection_text fields =
  match List.assoc_opt "text" fields with
  | Some (`String text) -> text
  | _ -> ""

let selection_in_page attrs page_number start finish =
  try
    let fields = selection_fields attrs page_number start finish in
    let text = Pdf_selection_text.normalize (selection_text fields) in
    if String.trim text = "" then None else Some (text, fields)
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

let selection_pages_for_key attrs key =
  if key.start_page <> key.end_page then
    match cross_page_selection attrs
        (key.start_page, key.start_point) (key.end_page, key.end_point) with
    | Some (_, pages) -> pages
    | None -> []
  else
    match selection_in_page attrs key.start_page key.start_point key.end_point with
    | Some (_, fields) -> [ key.start_page, highlight_rect_values fields ]
    | None -> []

let live_selection_key state attrs geom drag =
  match page_at state attrs geom drag.x0 drag.y0 with
  | None -> None
  | Some (start_page, start_bounds) ->
      let end_page, end_bounds =
        match page_at state attrs geom drag.x1 drag.y1 with
        | Some (end_page, end_bounds) when not attrs.highlight_mode && end_page <> start_page ->
            end_page, end_bounds
        | _ -> start_page, start_bounds
      in
      Some
        { start_page; end_page;
          start_point = pdf_point start_bounds ~x:drag.x0 ~y:drag.y0;
          end_point = pdf_point end_bounds ~x:drag.x1 ~y:drag.y1 }

let cached_drag_selection drag key compute =
  match drag.live_selection with
  | Some cached when cached.cached_key = key -> cached.cached_pages
  | _ ->
      let pages = compute key in
      drag.live_selection <- Some { cached_key = key; cached_pages = pages };
      pages

let live_drag_selection state attrs geom drag =
  if drag.area || (drag.x0 = drag.x1 && drag.y0 = drag.y1) then []
  else
    match live_selection_key state attrs geom drag with
    | None -> []
    | Some key -> cached_drag_selection drag key (selection_pages_for_key attrs)

let selection_fill_ops page rects alpha =
  rects
  |> List.filter_map (highlight_rect page)
  |> List.map (fun box -> solid_fill (color 59 130 246 70) box alpha)

let pending_area_ops state node_id page_number page alpha =
  match state.menu with
  | Some menu when menu.node = node_id -> (
      match menu.pending_area with
      | Some area when area.pending_area_page = page_number ->
          selection_fill_ops page [area.pending_area_rect] alpha
      | _ -> [])
  | _ -> []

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

let area_border_ops ~dashed tint r alpha =
  let thickness = if dashed then 3. else 2. in
  let dash = if dashed then 7. else Float.max r.w r.h in
  let gap = 4. in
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
                           if area && attrs.dashed then area_border_ops ~dashed:true tint r alpha
                           else if area then
                             solid_fill (with_alpha tint 44) r alpha
                             :: area_border_ops ~dashed:false (with_alpha tint 222) r alpha
                           else
                             [ solid_fill (with_alpha tint 128) r alpha ]))
          | _ -> [])
        items
  | _ -> []

let color_actions = [ "yellow"; "red"; "green"; "blue"; "purple" ]

let menu_actions menu =
  if menu.hl_id <> "" then
    [ "copy" ] @ (if menu.copy_text = None then [] else [ "copy-text" ])
    @ [ "open"; "delete" ]
  else if menu.copy_text <> None then [ "copy-text" ]
  else []

let menu_colors menu =
  if menu.hl_id <> "" || menu.pending_text <> None || menu.pending_area <> None then
    color_actions
  else []

let menu_label attrs action =
  match action with
  | "copy" -> label_of attrs "copy-ref" "Copy reference"
  | "open" -> label_of attrs "linked-ref" "Open reference"
  | "copy-text" -> label_of attrs "copy-text" "Copy text"
  | "delete" -> label_of attrs "delete" "Delete"
  | _ -> action

let menu_layout ctx frame menu =
  let scale = ctx.Lui_paint.scale in
  let actions = menu_actions menu and colors = menu_colors menu in
  let palette_height = if colors = [] then 0. else 30. *. scale in
  let row_height = 28. *. scale in
  let padding = 8. *. scale in
  let width = Float.min (182. *. scale) frame.w in
  let height = 2. *. padding +. palette_height +. row_height *. float (List.length actions) in
  let gap = 12. *. scale in
  let x = Float.max frame.x (Float.min (menu.menu_x -. width /. 2.) (frame.x +. frame.w -. width)) in
  let below = menu.menu_y +. gap in
  let y = if below +. height <= frame.y +. frame.h then below
    else Float.max frame.y (Float.min (frame.y +. frame.h) (menu.menu_y -. gap) -. height) in
  let outer = rect x y width height in
  let left = x +. padding in
  let inner_width = width -. 2. *. padding in
  let color_width = inner_width /. float (List.length color_actions) in
  let swatches = List.mapi (fun index action ->
    action, rect (left +. float index *. color_width) (y +. padding) color_width palette_height)
    colors in
  let rows = List.mapi (fun index action ->
    action, rect left (y +. padding +. palette_height +. float index *. row_height)
      inner_width row_height) actions in
  outer, swatches, rows

let menu_hit ctx frame menu x y =
  let _, swatches, rows = menu_layout ctx frame menu in
  List.find_map (fun (action, target) -> if inside target x y then Some action else None)
    (swatches @ rows)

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

let button_rects ctx plan r =
  let s = ctx.Lui_paint.scale in
  let size = float Pdf.toolbar_button_size *. s in
  let gap = toolbar_gap *. s in
  let row = List.map (fun name -> name, button_width s name) plan.row_buttons in
  let total =
    List.fold_left (fun sum (_, width) -> sum +. width) 0. row
    +. (gap *. float_of_int (max 0 (List.length row - 1)))
  in
  let y = r.y +. ((float Chrome.header_height *. s -. size) /. 2.) in
  let start = r.x +. r.w -. (toolbar_trailing *. s) -. total in
  let rec loop x acc = function
    | (name, width) :: rest ->
        loop (x +. width +. gap) ((name, rect x y width size) :: acc) rest
    | [] -> List.rev acc
  in
  loop start [] row

let toolbar_buttons ctx state attrs frame =
  (* Anchor to the fitted paper edge. Zooming or scrolling to a page of a
     different size must not move the control under the pointer. *)
  let fitted = { attrs with scale_text = "auto" } in
  let page = unscrolled_page state fitted (geometry ctx fitted frame) 1 in
  let gutter = Float.max 0. (page.x -. frame.x -. page_inset *. ctx.scale) in
  let bar = { frame with w = frame.w -. gutter } in
  let plan = current_toolbar_plan ctx attrs bar.w in
  plan, button_rects ctx plan bar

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

let menu_ops ctx node_id frame attrs menu alpha =
  let scale = ctx.Lui_paint.scale in
  let outer, swatches, rows = menu_layout ctx frame menu in
  let dark = Theme_vars.current_dark () in
  let bg, border, hover, foreground =
    if dark then color 39 39 42 255, color 82 82 91 255, color 63 63 70 255, color 244 244 245 255
    else color 227 231 232 255, color 178 178 178 255, color 206 206 206 255, color 52 52 52 255
  in
  let px, py = !last_pointer in
  let hovered target = inside target (px *. scale) (py *. scale) in
  let background =
    let radius = 9. *. scale in
    [ rounded_fill (color 134 134 134 100) radius (rect outer.x (outer.y +. 2. *. scale) outer.w outer.h) alpha
    ; rounded_fill border radius outer alpha
    ; rounded_fill bg radius (rect (outer.x +. 1.) (outer.y +. 1.) (outer.w -. 2.) (outer.h -. 2.)) alpha ]
  in
  let palette = List.concat_map (fun (action, target) ->
    let size = (if hovered target then 20. else 16.) *. scale in
    let x = target.x +. (target.w -. size) /. 2. in
    let y = target.y +. (target.h -. size) /. 2. in
    [ rounded_fill (with_alpha (highlight_color action) 255) (size /. 2.) (rect x y size size) alpha ])
    swatches in
  let items = List.concat_map (fun (action, target) ->
    let background =
      if hovered target then [ rounded_fill hover (4. *. scale) target alpha ] else [] in
    let label = rect (target.x +. 8. *. scale) target.y (target.w -. 8. *. scale) target.h in
    background @ label_ops ctx node_id label (menu_label attrs action) foreground alpha) rows in
  background @ palette @ items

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
            | Some (`String "metadata") -> open_metadata store id attrs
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
      let live_selection =
        match state.drag with
        | Some drag -> live_drag_selection state attrs geom drag
        | None -> []
      in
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
               selection_fill_ops page_dst
                 (Option.value (List.assoc_opt page_number selection.pages) ~default:[]) alpha)
        @ pending_area_ops state id page_number page_dst alpha
        @ selection_fill_ops page_dst
            (Option.value (List.assoc_opt page_number live_selection) ~default:[]) alpha
      in
      let drag_ops =
        match state.drag with
        | None -> []
        | Some drag when drag.area ->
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
        | Some _ -> []
      in
      let clip = Push_clip { crect = geom.content; cradii = (0., 0., 0., 0.); ccontinuous = false } in
      let plan, buttons = toolbar_buttons ctx state attrs frame in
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
      let page = current_page state attrs in
      let enabled = function
        | "prev" -> page_available state (page - 1)
        | "next" -> page_available state (page + 1)
        | _ -> true
      in
      let toolbar_layout =
        { layout_pager = pager_position; layout_positions = actions
        ; layout_overflow = List.filter enabled plan.overflow_actions }
      in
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
        let overflow = List.map (fun name -> `String name) toolbar_layout.layout_overflow in
        emit_fields id attrs "pdf-toolbar-layout"
          (("actions", `List actions) :: ("overflow", `List overflow) :: fields)
      end;
      let active name =
        (name = "highlight" && attrs.highlight_mode)
        || (name = "area" && attrs.area_mode)
        || name = attrs.panel
      in
      let toolbar_ops =
        List.concat_map (fun (name, br) ->
          let selected = active name || (name = "more" && List.exists active plan.overflow_actions) in
          let icon = if name = "popout" && attrs.popout then "window-minimize" else name in
          let background =
            if selected then [ rounded_fill (color 59 130 246 90) (6. *. ctx.scale) br alpha ]
            else []
          in
          if name = "pager-space" then []
          else background @ icon_ops br icon fg (if enabled name then alpha else alpha *. 0.32))
          buttons
      in
      let overlay_ops =
        (match state.menu with
         | Some menu when menu.node = id ->
             menu_ops ctx id frame attrs menu alpha
         | _ -> [])
      in
      let before = !image_cache_clock in
      let page_ops = List.concat_map page_ops pages in
      trim_image_cache ~before;
      let scrollbar_ops = match scrollbar state attrs geom with
        | None -> []
        | Some (thumb, _) -> [ rounded_fill fg (thumb.w /. 2.) thumb 0.6 ]
      in
      base @ [ clip ] @ page_ops @ drag_ops @ scrollbar_ops @ [ Pop_clip ]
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
  let rect = Yojson.Safe.to_string area.pending_area_rect in
  emit store node_id "pdf-hl-area"
    [ "\"id\":\"" ^ area.pending_area_id ^ "\"";
      "\"page\":" ^ string_of_int area.pending_area_page;
      "\"color\":\"" ^ color ^ "\"";
      "\"text\":\"\"";
      "\"bounding\":" ^ rect;
      "\"rects\":[" ^ rect ^ "]";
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

let hit_button ctx state attrs frame x y =
  let _, buttons = toolbar_buttons ctx state attrs frame in
  List.find_opt (fun (_, rect) -> inside rect x y) buttons

let change_scale attrs current_fit delta =
  let current = Option.value (numeric_scale attrs.scale_text) ~default:current_fit in
  let next = clamp_scale (current *. delta) in
  Printf.sprintf "%.2f" next

let master_rect_json page x1 y1 x2 y2 =
  `Assoc
    [ "x1", `Float (x1 *. page.w); "y1", `Float (y1 *. page.h);
      "x2", `Float (x2 *. page.w); "y2", `Float (y2 *. page.h);
      "w", `Float page.w; "h", `Float page.h ]

let scale_position_rect page json =
  match json with
  | `Assoc fields ->
      let number key =
        match List.assoc_opt key fields with
        | Some (`Float value) -> value
        | Some (`Int value) -> float value
        | _ -> 0.
      in
      master_rect_json page (number "x1") (number "y1") (number "x2") (number "y2")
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

let selection_payload attrs page_number page x0 y0 x1 y1 =
  match selection_in_page attrs page_number
      (pdf_point page ~x:x0 ~y:y0) (pdf_point page ~x:x1 ~y:y1) with
  | None -> None
  | Some (text, fields) ->
      let fields = List.filter (fun (key, _) -> key <> "text") fields in
      Some (Yojson.Safe.to_string (`Assoc
        ([ "id", `String (Host.random_uuid ());
           "page", `Int page_number;
           "color", `String attrs.last_color;
           "text", `String text ] @ scale_position_fields page fields)))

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
      if found = None && Lui_store.mem store id && Host_interaction.in_active_pane store id then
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
  let bounds = panel_bounds ctx frame (toolbar_height ctx) in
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

let is_panel_trigger = function "search" | "outline" | "settings" -> true | _ -> false

let run_toolbar_action ?return_focus id attrs state ctx frame geom = function
  | name when is_panel_trigger name -> toggle_panel ?return_focus id attrs ctx frame name
  | ("zoom-in" | "zoom-out") as name ->
      let delta = if name = "zoom-in" then 1.1 else 1. /. 1.1 in
      let current = zoom_attrs state attrs in
      let fit = page_scale state current geom (current_page state current) in
      request_scale id state attrs (change_scale current fit delta)
  | "auto-fit" ->
      request_scale id state attrs "auto"
  | "prev" -> step_page id state attrs (-1)
  | "next" -> step_page id state attrs 1
  | "close" -> emit_fields id attrs "pdf-close" []
  | "annots" -> emit_fields id attrs "pdf-annots" []
  | ("area" | "highlight") as name ->
      let active = if name = "area" then attrs.area_mode else attrs.highlight_mode in
      emit_fields id attrs "pdf-mode"
        [ "name", `String name; "on", `String (string_of_bool (not active)) ]
  | "popout" -> emit_fields id attrs "pdf-popout" []
  | _ -> ()

let activate_toolbar_action ~repaint store ~scale ~frame ~node_id:id ~instance ~trigger name =
  match attrs_of store id, Hashtbl.find_opt states id with
  | Some attrs, Some state
    when attrs.instance = string_of_int instance
         && state.key = (attrs.instance, attrs.path)
         && (List.mem_assoc name state.toolbar_layout.layout_positions
             || List.mem name state.toolbar_layout.layout_overflow) ->
      state.selection <- None;
      state.keyboard_scroll_focus <- Some trigger;
      if attrs.panel <> "" && not (is_panel_trigger name) then
        emit_fields id attrs "pdf-panel-outside" [];
      if Option.is_some state.menu then state.menu <- None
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
   | `Position position ->
       let page = min state.page_count (1 + int_of_float position) in
       state.anchor_page <- page;
       state.scroll_y <- (position -. float (page - 1)) *. page_pitch state current_attrs geom page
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

let owns_scroll_keys store =
  Option.is_some (current_viewer store (fun id _ ->
    (Hashtbl.find states id).keyboard_scroll_focus))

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
          when key = Lui_window.Input.Space && focused <> 0
               && (focused <> focus_at_press
                   || (not mods.shift && Lui_store.kind store focused = "toggle-button"
                       && Option.exists Pdf.is_toolbar_action_identifier
                            (Lui_store.string_prop store focused "accessibility-identifier"))) ->
            (* Drawing an annotation can leave its mode toggle focused. *)
            None
        | Some _ when Option.is_some state.drag || Option.is_some state.scrollbar_grab -> Some ()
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
  | Lui_window.Input.Key_down (Lui_window.Input.Escape, _, false) ->
      handle (fun id attrs ->
        if in_panel || attrs.panel = "settings" then begin
          emit_fields id attrs "pdf-panel-escape" [];
          Some ()
        end else
          let state = Hashtbl.find states id in
          if state.drag = None && state.scrollbar_grab = None && state.selection = None && state.menu = None then None
          else begin
            state.scrollbar_grab <- None;
            state.drag <- None;
            state.selection <- None;
            state.menu <- None;
            Some ()
          end)
  | Lui_window.Input.Key_down (Lui_window.Input.Return, mods, false)
    when in_finder && mods.shift && not (mods.ctrl || mods.alt || mods.meta) ->
      handle (fun id attrs ->
        emit_fields id attrs "pdf-find-previous" [];
        Some ())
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

(* Wheel events carry no pointer position, so scrolling a freshly mounted
   pdf depends on this tracking being fed even when input dispatch is
   gated on pdf presence. *)
let note_pointer x y = last_pointer := (x, y)

let find_pdf store ~scale ~hit_path x y =
  let rec find = function
    | id :: _ when Lui_store.kind store id = "extension:logseq-pdf" -> Some id
    | _ :: rest -> find rest
    | [] -> None
  in
  let path = hit_path ~x:(x *. scale) ~y:(y *. scale) in
  find path

let handle_gesture ?pinch store ~scale ~rect_of ~hit_path ~x ~y gesture =
  match find_pdf store ~scale ~hit_path x y with
  | None -> false
  | Some id -> (
      match attrs_of store id with
      | None -> false
      | Some attrs ->
          let state = state_for id attrs in
          let frame = rect_of id in
          let geom = geometry (pdf_context scale frame) attrs frame in
          let x = x *. scale and y = y *. scale in
          if state.drag = None && state.scrollbar_grab = None && inside geom.content x y then begin
            let current_attrs = zoom_attrs state attrs in
            sync_zoom state current_attrs geom;
            match gesture with
            | `Zoom factor ->
              if Float.is_finite factor && factor > 0. then
                zoom_at_pointer ?pinch id attrs current_attrs state geom ~x ~y ~factor
            | `Scroll deltas ->
              let dx, dy = deltas () in
              let points delta = Lui_scroll.Wheel.points delta *. scale in
              scroll_document id attrs state geom ~dx:(points dx) (`By (-. (points dy)))
          end;
          true)

let scrollbar_at state attrs ~scale frame x y =
  let current = zoom_attrs state attrs in
  let geom = geometry (pdf_context scale frame) current frame in
  let r = geom.content in
  let dragging = Option.is_some state.scrollbar_grab in
  if not dragging && (not (inside r x y) || x < r.x +. r.w -. geom.page_margin) then None
  else match scrollbar state current geom with
    | None -> None
    | Some (thumb, _) when not dragging && not (inside thumb x y)
                           && Option.is_some (page_at state current geom x y) -> None
    | Some (thumb, limit) -> Some (geom, thumb, limit)

let scrollbar_hit store id ~scale ~rect_of ~x ~y =
  match attrs_of store id with
  | None -> false
  | Some attrs ->
      let state = state_for id attrs in
      state.menu = None &&
      Option.is_some (scrollbar_at state attrs ~scale (rect_of id) (x *. scale) (y *. scale))

let handle_input store ~scroll_input ~momentum ~scale ~rect_of ~hit_path input =
  let find_pdf = find_pdf store ~scale ~hit_path in
  let scroll_thumb id attrs state x y =
    match scrollbar_at state attrs ~scale (rect_of id) x y with
      | None -> Option.is_some state.scrollbar_grab
      | Some (geom, thumb, limit) ->
          let r = geom.content in
          let grab = match state.scrollbar_grab with
            | Some grab -> grab
            | None when y >= thumb.y && y <= thumb.y +. thumb.h -> y -. thumb.y
            | None -> thumb.h /. 2.
          in
          state.scrollbar_grab <- Some grab;
          let fraction = (y -. r.y -. grab) /. (r.h -. thumb.h) in
          let target = if fraction >= 1. then `End else `Position (Float.max 0. fraction *. limit) in
          scroll_document id attrs state geom ~dx:0. target;
          true
  in
  match input with
  | Lui_window.Input.Button_down (x, y, Lui_window.Input.Left, _, mods) -> (
      let dx = x *. scale and dy = y *. scale in
      let path = hit_path ~x:dx ~y:dy in
      let in_panel id = panel_identifier store id
        || Option.exists Pdf.is_toolbar_action_identifier
             (Lui_store.string_prop store id "accessibility-identifier")
      in
      let dismissed_settings_in_viewer =
        if List.exists in_panel path then false
        else
          current_viewer store (fun id attrs ->
            if attrs.panel = "" then None else
            let in_viewer = List.mem id path in
            let settings_open = attrs.panel = "settings" in
            let frame = rect_of id in
            let is_trigger =
              in_viewer
              && match hit_button (pdf_context scale frame) (Hashtbl.find states id) attrs frame dx dy with
                 | Some ("settings", _) -> true
                 | Some (name, _) -> not settings_open && is_panel_trigger name
                 | _ -> false
            in
            if is_trigger then Some false
            else begin
              emit_fields id attrs "pdf-panel-outside" [];
              Some (settings_open && in_viewer)
            end)
          |> Option.value ~default:false
      in
      (* A press that only dismisses Settings must not arm a PDF drag or
         toolbar action for the matching release. *)
      if dismissed_settings_in_viewer then true
      else match find_pdf x y with
      | None -> false
      | Some id -> (
          match attrs_of store id with
          | None -> true
          | Some attrs ->
              let state = state_for id attrs in
              let dx = x *. scale and dy = y *. scale in
              if state.menu <> None || not (scroll_thumb id attrs state dx dy) then begin
                let area = attrs.can_annotate && (attrs.area_mode || mods.meta || mods.shift) in
                state.selection <- None;
                state.drag <- Some { node = id; area; x0 = dx; y0 = dy; x1 = dx; y1 = dy; live_selection = None }
              end;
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
                true
            | _ when Option.is_some state.scrollbar_grab ->
                Option.iter (fun attrs -> ignore (scroll_thumb id attrs state (x *. scale) (y *. scale)))
                  (attrs_of store id);
                true
            | _ -> acc || Option.is_some state.menu)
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
                     Some
                       { node = id; hl_id; copy_text = highlight_text attrs hl_id;
                         pending_text = None; pending_area = None; menu_x = dx; menu_y = dy }
                 | None, None -> None);
              true))
  | Lui_window.Input.Button_up (x, y, Lui_window.Input.Left, mods) -> (
      let result = ref false in
      Hashtbl.iter
        (fun id state ->
          match state.drag with
          | None when Option.is_some state.scrollbar_grab ->
              state.scrollbar_grab <- None;
              result := true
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
                       let hl_hit = Option.bind (page_at state attrs geom dx dy)
                         (fun (number, page) -> highlight_at attrs number page dx dy) in
                       match hl_hit with
                       | Some hl_id ->
                           state.menu <-
                             Some
                               { node = id; hl_id; copy_text = highlight_text attrs hl_id;
                                 pending_text = None; pending_area = None; menu_x = dx; menu_y = dy }
                       | None ->
                       let hit = hit_button host_ctx state attrs frame dx dy in
                       match hit with
                       | Some (action, _) when List.mem_assoc action Pdf.toolbar_actions ->
                           run_toolbar_action id raw_attrs state host_ctx frame geom action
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
  | (Lui_window.Input.Wheel (_, dy) | Lui_window.Input.Wheel_mods (_, dy, _)) as wheel -> (
      let zoom = match wheel with
        | Lui_window.Input.Wheel_mods (_, _, mods) -> mods.ctrl || mods.meta
        | _ -> false
      in
      let x, y = !last_pointer in
      let gesture =
        if zoom then
          `Zoom (if momentum || dy = 0. then 1. else if dy > 0. then 1.05 else 1. /. 1.05)
        else
          `Scroll (fun () ->
            match scroll_input wheel with
            | Lui_window.Input.Wheel (dx, dy)
            | Lui_window.Input.Wheel_mods (dx, dy, _) -> dx, dy
            | _ -> assert false)
      in
      handle_gesture store ~scale ~rect_of ~hit_path ~x ~y gesture)
  | _ -> false
