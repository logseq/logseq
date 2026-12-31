(* Vendored from lui platform/native/lui_window/lui_window_text.ml @5e63d56
   (private exe module there — replace with a lui.* public lib when one ships).
   Renamed to text_engine for this host.
*)

(* Platform text engine for the window host: turns the paint
   pipeline's text_ops requests into glyph ops on the scene's shared
   atlases and measures leaf text for the layout stub.

   The engine is device-pixel correct: fonts are created at logical
   (point) size, glyph positions are scaled by the backing scale and
   snapped to device pixels, and rasterization happens at the full
   scale so Retina text stays sharp. *)

open Lui_scene

module Lui_text = Host_platform.Text
module Int_tbl = Hashtbl.Make (Int)

let scene_text_params =
  (* CoreText masks already contain display-encoded coverage. Linux
     grayscale Cairo outlines also use direct coverage so the scene
     transfer curve does not wash out dark stems. *)
  let linux_grayscale =
    Host_platform.platform_code = 4
    && Sys.getenv_opt "LUI_TEXT_ANTIALIAS" = Some "gray"
  in
  if Host_platform.is_macos || linux_grayscale then default_text_params
  else
    match Lui_text_dwrite.rendering_params () with
    | Some params ->
        { gamma_ratios = gamma_ratios params.gamma;
          contrast = params.contrast;
          subpixel_contrast = params.subpixel_contrast }
    | None -> { default_text_params with gamma_ratios = gamma_ratios 2.2 }

(* Cache key for one rasterized glyph in an atlas. *)

(* Atlas position plus the bitmap's draw offsets — everything the
   glyph record needs, so a cached glyph never re-rasterizes. *)
type slot = {
  sl_x : int;
  sl_y : int;
  sl_w : int;
  sl_h : int;
  sl_left : int;
  sl_top : int;
  sl_colored : bool;
  sl_subpixel : bool;
}

type flow_piece = { piece_node : int; piece_lo : int; piece_hi : int }
type flow_projection = { flow_lo : int; flow_hi : int; content_lo : int; content_hi : int }
type flow_range = {
  range_node : int;
  range_projection : flow_projection;
  range_visible : bool;
  range_object : (float * float * float) option;
}
type flow_body = {
  flow_spans : Lui_text.span list;
  flow_ranges : flow_range list;
  flow_range_table : (int, flow_projection) Hashtbl.t;
  flow_pieces : flow_piece array;
  flow_objects : flow_range list;
  mutable title_layout :
    (float * Lui_text.font * float * int option * Lui_text.layout) option;
  mutable flow_results :
    (float * float * Lui_text.font * float option * int option
     * Lui_paint.text_flow_layout) list;
}

type flow_surface = {
  surface_layout : Lui_text.layout;
  surface_x : float;
  surface_y : float;
  surface_ranges : (int, flow_projection) Hashtbl.t;
}

type font_spec = {
  fs_size : float option;
  fs_weight : int option;
  fs_family : string option;
  fs_italic : bool option;
  fs_white_space : string option;
  fs_decoration : string option;
  fs_letter_spacing : float option;
  fs_line_height : (int * Lui_protocol.wire_value) option;
}

type font_cache = {
  fonts : Lui_text.font Int_tbl.t;
  font_specs : font_spec Int_tbl.t;
  font_metrics : Lui_text.metrics Int_tbl.t;
  line_heights : float option Int_tbl.t;
  mutable last_font : (string option * int * bool * float * Lui_text.font) option;
  mutable font_stamp : (Lui_store.t * int * int) option;
}

(* Semantic text parallel to the raster glyph stream. Vector exporters
   consume these events instead of trying to invert atlas bitmaps. The
   font handle is the exact shaped platform font; coordinates are device
   pixels in the scene's top-left coordinate space. *)
type vector_text_event = {
  vt_group : int;
  vt_x : float;
  vt_baseline : float;
  vt_text : string;
  vt_font : Lui_text.font;
  vt_color : color;
}

type editing_layout_entry = {
  mutable cache : Lui_text.Cache.t;
  mutable node_revision : int;
  mutable last_used : int;
  mutable active_input : bool;
}

type t = {
  scene : unit -> Lui_scene.t;
  scale : unit -> float;
  store : unit -> Lui_store.t;
  coverage : unit -> Host_platform.display_coverage;
  slot_buckets :
    (Lui_text.font * int * int * Host_platform.display_coverage, slot option Int_tbl.t) Hashtbl.t;
  mutable slot_total : int;
  mutable last_slot_bucket :
    (Lui_text.font * int * int * Host_platform.display_coverage * slot option Int_tbl.t) option;
  layouts : Lui_text.Cache.t;
  font_cache : font_cache;
  editing_layouts : editing_layout_entry Int_tbl.t;
  mutable editing_clock : int;
  mutable layout_revision : int;
  flow_bodies : (int * int * int * flow_body option) Int_tbl.t;
  flow_candidates : unit Int_tbl.t;
  mutable flow_candidates_synced : bool;
  mutable flow_candidate_updates : int list;
  flow_placements : Lui_paint.text_placement Int_tbl.t;
  foreground_memo : Lui_theme.color option Int_tbl.t;
  mutable flow_placement_stamp : (Lui_store.t * int) option;
  mutable flow_revision : int;
  mutable synced_store : Lui_store.t option;
  mutable synced_store_rev : int;
  mutable synced_layout_rev : int;
  mutable input_node : int;
  mutable input_session : int;
  mutable input_caret : int;
  mutable input_anchor : int;
  mutable input_text : string;
  mutable input_ime : Lui_ime.state;
  mutable input_visible : bool;
  mutable input_next : float option;
  mutable input_pan : float;
  mutable input_pan_y : float;
  mutable vector_text_capture : bool;
  mutable vector_text_group : int;
  mutable vector_text_events : vector_text_event list;
}

let create_with_coverage ~coverage ~scene ~scale ~store =
  { scene; scale; store; coverage;
    slot_buckets = Hashtbl.create 32; slot_total = 0; last_slot_bucket = None;
    layouts = Lui_text.Cache.create ~max_total_layout_bytes:(64 * 1024 * 1024) 2048;
    font_cache = {fonts=Int_tbl.create 64; font_specs=Int_tbl.create 64; font_metrics=Int_tbl.create 64;
      line_heights=Int_tbl.create 64; last_font=None; font_stamp=None};
    editing_layouts = Int_tbl.create 4; editing_clock = 0;
    layout_revision = -1;
    flow_bodies = Int_tbl.create 64; flow_candidates = Int_tbl.create 64;
    flow_candidates_synced = false; flow_candidate_updates = [];
    flow_placements = Int_tbl.create 64;
    foreground_memo = Int_tbl.create 16;
    flow_placement_stamp = None; flow_revision = -1;
    synced_store = None; synced_store_rev = -1; synced_layout_rev = -1;
    input_node = 0; input_session = 0; input_caret = 0; input_anchor = 0;
    input_text = ""; input_ime = Lui_ime.initial; input_visible = false;
    input_next = None; input_pan = 0.; input_pan_y = 0.; vector_text_capture = false;
    vector_text_group = 0; vector_text_events = [] }

let create = create_with_coverage ~coverage:(fun () -> Host_platform.Grayscale)

let slot_count t = t.slot_total

let start_vector_text_capture t =
  t.vector_text_capture <- true;
  t.vector_text_group <- 0;
  t.vector_text_events <- []

let vector_text_events t = List.rev t.vector_text_events

let begin_vector_text_group t =
  t.vector_text_group <- t.vector_text_group + 1;
  t.vector_text_events

let rollback_vector_text_group t checkpoint =
  t.vector_text_events <- checkpoint

let editable_text store id =
  match Lui_store.kind store id with
  | "input" | "text-field" | "secure-field" | "search-field" | "textarea" | "combobox"
  | "number-stepper" | "extension:logseq-editor" -> true
  | _ ->
    match Lui_store.string_prop store id "style-class" with
    | Some cls -> String.starts_with ~prefix:"ed-" cls
      || cls = "block-editor" || String.starts_with ~prefix:"block-editor " cls
    | None -> false

(* Editing shapes belong to the current node version, including its caret
   prefixes and wrap offers. Keep that ownership and locality, but bound both
   the shaped memory inside one editor and the number of editor nodes with
   retained layouts. Measured layout bytes matter here: shaped glyph/caret
   arrays can be two orders of magnitude larger than their source text. The
   focused input gets a larger budget so an unchanged long line survives a
   caret blink; inactive editors use a small budget because their noninteractive
   measurements do not need deep caret-prefix history. *)
let inactive_editing_layout_cache_bytes = 512 * 1024
let active_editing_layout_cache_bytes = 8 * 1024 * 1024
let editing_layout_node_cap = 128

(* Shaped caret layouts can be two orders of magnitude larger than their
   source. Above this size an inactive per-editor budget cannot retain even
   one current layout, so immutable long editor lines would otherwise be
   reshaped on every paint. Shared static cache memory is already bounded,
   while small rapidly changing input text keeps per-editor locality. *)
let shared_inactive_editing_layout_min_bytes = 2048

let editing_layout_cache active_input =
  Lui_text.Cache.create
    ~max_total_layout_bytes:(if active_input then active_editing_layout_cache_bytes
                             else inactive_editing_layout_cache_bytes)
    32

let touch_editing_layout t entry =
  t.editing_clock <- t.editing_clock + 1;
  entry.last_used <- t.editing_clock

let enforce_editing_layout_cap t =
  if Int_tbl.length t.editing_layouts > editing_layout_node_cap then begin
    let oldest =
      Int_tbl.fold
        (fun node entry acc ->
          if node = t.input_node then acc else
          match acc with
          | None -> Some (node, entry.last_used)
          | Some (_, used) when entry.last_used < used ->
            Some (node, entry.last_used)
          | Some _ -> acc)
        t.editing_layouts None
    in
    match oldest with
    | Some (node, _) -> Int_tbl.remove t.editing_layouts node
    | None -> ()
  end

let set_editing_input entry active_input =
  if entry.active_input <> active_input then begin
    entry.cache <- editing_layout_cache active_input;
    entry.active_input <- active_input
  end

let demote_editing_input t id =
  match Int_tbl.find t.editing_layouts id with
  | entry -> set_editing_input entry false
  | exception Not_found -> ()

let synced_incremental t store =
  match t.synced_store with
  | Some previous ->
    previous == store
    && t.synced_store_rev = Lui_store.revision store
    && t.synced_layout_rev = Lui_store.layout_rev store
  | None -> false

let formatted_line store id =
  (match Lui_store.kind store id with "row" | "paragraph" -> true | _ -> false)
  && Lui_query.data_attr store id Render_inline.formatted_line_attr = Some "true"

let is_flow_candidate store id =
  match Lui_store.string_prop store id "style-class" with
  | Some ("ed-line" | "chats-paragraph" | "markdown-table-cell-text" | "property-value-title" | "block-title-wrap") -> true
  | _ -> Lui_store.prop store id "line-clamp" <> None || formatted_line store id

let clear_node_caches t =
  Int_tbl.reset t.font_cache.fonts;
  Int_tbl.reset t.font_cache.font_specs;
  Int_tbl.reset t.font_cache.font_metrics;
  Int_tbl.reset t.font_cache.line_heights;
  t.font_cache.last_font <- None;
  t.font_cache.font_stamp <- None;
  Int_tbl.reset t.flow_placements;
  t.flow_placement_stamp <- None;
  Int_tbl.reset t.flow_bodies;
  Int_tbl.reset t.flow_candidates;
  t.flow_candidates_synced <- false;
  t.flow_candidate_updates <- [];
  Int_tbl.reset t.editing_layouts

let note_batch t store (batch : Lui_protocol.patch_batch) =
  if not (synced_incremental t store) then
    clear_node_caches t
  else begin
    let invalidate_flow_root id =
      if Int_tbl.mem t.flow_bodies id then
        Int_tbl.remove t.flow_bodies id
    in
    let rec invalidate_flow_ancestors id =
      invalidate_flow_root id;
      match Lui_store.parent store id with
      | Some parent when parent <> id -> invalidate_flow_ancestors parent
      | _ -> ()
    in
    let drop_node id =
      Int_tbl.remove t.font_cache.fonts id;
      Int_tbl.remove t.font_cache.font_specs id;
      Int_tbl.remove t.font_cache.font_metrics id;
      Int_tbl.remove t.font_cache.line_heights id;
      Int_tbl.remove t.flow_placements id;
      Int_tbl.remove t.flow_bodies id;
      Int_tbl.remove t.flow_candidates id;
      Int_tbl.remove t.editing_layouts id
    in
    let drop_subtree id =
      if Lui_store.mem store id then
        Lui_store.iter_preorder ~root:id store drop_node
      else drop_node id
    in
    let drop_font_and_flow_subtree id =
      let clear node =
        Int_tbl.remove t.font_cache.fonts node;
        Int_tbl.remove t.font_cache.font_specs node;
        Int_tbl.remove t.font_cache.font_metrics node;
        Int_tbl.remove t.font_cache.line_heights node;
        invalidate_flow_root node
      in
      if Lui_store.mem store id then
        Lui_store.iter_preorder ~root:id store clear
      else clear id
    in
    let drop_flow_subtree id =
      if Lui_store.mem store id then
        Lui_store.iter_preorder ~root:id store invalidate_flow_root
      else invalidate_flow_root id
    in
    List.iter (function
      | Lui_protocol.CreateNode (id, _) | CreateExtension (id, _, _) ->
        if Lui_store.mem store id then begin
          invalidate_flow_ancestors id;
          drop_subtree id
        end;
        (* Before applying a batch, a newly mounted subtree has no cached
           ancestors or styles. Classify it once from its final properties. *)
        t.flow_candidate_updates <- id :: t.flow_candidate_updates
      | DropNode id | DetachSubtree id ->
        invalidate_flow_ancestors id;
        drop_subtree id
      | RemoveChild (parent, child) ->
        invalidate_flow_ancestors parent;
        invalidate_flow_ancestors child;
        drop_font_and_flow_subtree child
      | InsertChild (parent, child, _) | MoveChild (parent, child, _) ->
        if Lui_store.mem store parent then invalidate_flow_ancestors parent;
        if Lui_store.mem store child then begin
          invalidate_flow_ancestors child;
          if Lui_store.parent store child <> Some parent then
            drop_font_and_flow_subtree child
        end
      | SetProp (id, _, _) | RemoveProp (id, _)
      | SetExtensionProp (id, _, _) | RemoveExtensionProp (id, _)
        when not (Lui_store.mem store id) -> ()
      | SetProp (id, prop, _) | RemoveProp (id, prop) ->
        (match prop with
         | StyleClass ->
           t.flow_candidate_updates <- id :: t.flow_candidate_updates;
           invalidate_flow_ancestors id;
           drop_font_and_flow_subtree id
         | FontSize | FontWeight | FontStyle | FontFamily
         | LineHeight | LetterSpacing | WhiteSpace | TextDecoration ->
           invalidate_flow_ancestors id;
           drop_font_and_flow_subtree id
         | DisplayValue ->
           invalidate_flow_ancestors id;
           drop_flow_subtree id
         | Selected ->
           Int_tbl.remove t.font_cache.fonts id;
           Int_tbl.remove t.font_cache.font_metrics id;
           Int_tbl.remove t.font_cache.line_heights id;
           invalidate_flow_ancestors id
         | BorderWidth | PaddingValue | PaddingHorizontal | PaddingVertical
         | PaddingTop | PaddingRight | PaddingBottom | PaddingLeft ->
           Int_tbl.remove t.flow_placements id;
           invalidate_flow_ancestors id
         | DataAttrs | LineClamp ->
           t.flow_candidate_updates <- id :: t.flow_candidate_updates;
           invalidate_flow_ancestors id
         | TextValue | Gap | UrlValue
         | MarginValue | MarginHorizontal | MarginVertical
         | MarginTop | MarginRight | MarginBottom | MarginLeft
         | WidthValue | HeightValue ->
           invalidate_flow_ancestors id
         | _ -> ())
      | SetExtensionProp (id, name, _) | RemoveExtensionProp (id, name) ->
        Int_tbl.remove t.flow_placements id;
        (match name with
         | "style-class" | "line-clamp" ->
           t.flow_candidate_updates <- id :: t.flow_candidate_updates;
           invalidate_flow_ancestors id
         | "font-weight-bolder" | "font-size" | "font-weight" | "font-style" | "font-family"
         | "line-height" | "letter-spacing" | "white-space" | "text-decoration" ->
           invalidate_flow_ancestors id;
           drop_font_and_flow_subtree id
         | "display" ->
           invalidate_flow_ancestors id;
           drop_flow_subtree id
         | _ -> invalidate_flow_ancestors id))
      batch.ops
  end

let finish_batch t store =
  let rev = Lui_store.revision store in
  let lrev = Lui_store.layout_rev store in
  let theme = !Theme_vars.generation in
  t.synced_store <- Some store;
  t.synced_store_rev <- rev;
  t.synced_layout_rev <- lrev;
  t.layout_revision <- rev;
  t.flow_revision <- lrev;
  t.flow_placement_stamp <- Some (store, rev);
  if not t.flow_candidates_synced then begin
    Int_tbl.reset t.flow_candidates;
    Lui_store.iter_preorder store (fun id ->
      if is_flow_candidate store id then Int_tbl.replace t.flow_candidates id ());
    t.flow_candidates_synced <- true;
    t.flow_candidate_updates <- []
  end else if t.flow_candidate_updates <> [] then begin
    List.iter (fun id ->
      if Lui_store.mem store id && is_flow_candidate store id then
        Int_tbl.replace t.flow_candidates id ()
      else
        Int_tbl.remove t.flow_candidates id) t.flow_candidate_updates;
    t.flow_candidate_updates <- []
  end;
  match t.font_cache.font_stamp with
  | Some (previous, _, gen) when previous == store && gen = theme ->
    t.font_cache.font_stamp <- Some (store, rev, theme)
  | _ ->
    Int_tbl.reset t.font_cache.fonts;
    Int_tbl.reset t.font_cache.font_specs;
    Int_tbl.reset t.font_cache.font_metrics;
    Int_tbl.reset t.font_cache.line_heights;
    t.font_cache.last_font <- None;
    t.font_cache.font_stamp <- Some (store, rev, theme)

let layout_cache_for_text t id text_len =
  let store = t.store () in
  let store_revision = Lui_store.revision store in
  if store_revision <> t.layout_revision then begin
    t.layout_revision <- store_revision;
    Int_tbl.filter_map_inplace (fun node cached ->
      if Lui_store.mem store node && editable_text store node then Some cached else None)
      t.editing_layouts
  end;
  if editable_text store id then begin
    let active_input = id = t.input_node && id <> 0 in
    if (not active_input) && text_len >= shared_inactive_editing_layout_min_bytes then
      t.layouts
    else
      let node_revision = Lui_store.node_revision (Option.get (Lui_store.find_opt store id)) in
      match Int_tbl.find t.editing_layouts id with
      | entry ->
        touch_editing_layout t entry;
        set_editing_input entry active_input;
        if entry.node_revision <> node_revision then begin
          Lui_text.Cache.clear entry.cache;
          entry.node_revision <- node_revision
        end;
        entry.cache
      | exception Not_found ->
        let entry =
          { cache = editing_layout_cache active_input;
            node_revision; last_used = 0; active_input }
        in
        touch_editing_layout t entry;
        Int_tbl.add t.editing_layouts id entry;
        enforce_editing_layout_cap t;
        entry.cache
  end else t.layouts

(* ---- font + text prop plumbing ---- *)

let rec parse_len s =
  let n = String.length s in
  let stop =
    let rec find i =
      if i >= n then n
      else
        match s.[i] with
        | '0' .. '9' | '.' | '-' | '+' -> find (i + 1)
        | _ -> i
    in
    find 0
  in
  if stop = 0 then
    (* "var(--name, <fallback>)" — the app's declared default is a
       plain number; custom-prop resolution lives in the host's
       color_of hook, so here the fallback is the value *)
    if String.length s > 4 && String.sub s 0 4 = "var(" then
      match String.rindex_opt s ',' with
      | Some comma ->
        let fb =
          String.sub s (comma + 1) (n - comma - 1)
          |> String.trim
          |> fun t ->
            if String.length t > 0 && t.[String.length t - 1] = ')' then
              String.sub t 0 (String.length t - 1)
            else t
        in
        parse_len fb
      | None -> None
    else None
  else
    let unit =
      match String.sub s stop (String.length s - stop) |> String.trim with
      | "rem" | "em" -> 16.
      | _ -> 1.
    in
    (try Some (float_of_string (String.sub s 0 stop) *. unit)
     with _ -> None)

let num_prop store id name =
  match Lui_store.prop store id name with
  | Some (Lui_protocol.FloatValue f) -> Some f
  | Some (IntValue i) -> Some (float i)
  | Some (StringValue s) ->
      Option.bind (Theme_vars.resolve_value s) parse_len
  | _ -> None

(* A selected top-strip tab — the bare kind or a direct button child
   of a tabs strip — draws heavier ink. *)
let selected_tab_trigger store id =
  Lui_store.bool_prop store id "selected"
  && (match Lui_store.kind store id with
     | "tab" -> true
     | "button" -> (
       match Lui_store.parent store id with
       | Some pid -> Lui_store.kind store pid = "tabs"
       | None -> false)
     | _ -> false)

(* font-size and font-weight inherit like the CSS they model: a node
   without its own value uses the nearest ancestor's. kbd's smaller
   default still applies before the walk. *)
let inherited_num store id name =
  let rec walk id =
    match num_prop store id name with
    | Some v -> Some v
    | None -> (
      match Lui_store.parent store id with
      | Some pid when pid <> id -> walk pid
      | _ -> None)
  in
  walk id

let inherited_weight store id =
  let rec walk id =
    if Lui_store.bool_prop store id "font-weight-bolder" then
      (* CSS resolves bolder from the inherited weight before matching a face. *)
      let parent_weight =
        match Lui_store.parent store id with
        | Some pid when pid <> id -> Option.value ~default:400 (walk pid)
        | _ -> 400
      in
      Some (if parent_weight < 350 then 400
            else if parent_weight < 550 then 700
            else max 900 parent_weight)
    else
      match Lui_store.int_prop store id "font-weight" with
      | Some v -> Some v
      | None ->
        (match Lui_store.parent store id with
         | Some pid when pid <> id -> walk pid
         | _ -> None)
  in
  walk id

(* Font family tokens use the same theme snapshot as colors and sizes. *)
let var_fallback s = Theme_vars.resolve_value s

(* Font resolution repeats the same inherited family token for many text
   nodes in one store revision. Cache the pure theme substitution and the
   parsed family list; theme generation changes reset the snapshot-dependent
   entries. The cap keeps pathological distinct tokens bounded without
   changing resolution semantics. *)
module String_tbl = Hashtbl.Make (String)

let resolved_family_cache : string list String_tbl.t = String_tbl.create 16
let resolved_family_generation = ref (-1)
let resolved_family_cap = 256

let families_of_string s =
  let generation = !Theme_vars.generation in
  if !resolved_family_generation <> generation then begin
    String_tbl.reset resolved_family_cache;
    resolved_family_generation := generation
  end;
  match String_tbl.find resolved_family_cache s with
  | families -> families
  | exception Not_found ->
    let families =
      match var_fallback s with
      | Some value -> String.split_on_char ',' value |> List.map String.trim
      | None -> ["Inter"]
    in
    if String_tbl.length resolved_family_cache >= resolved_family_cap then
      String_tbl.reset resolved_family_cache;
    String_tbl.add resolved_family_cache s families;
    families

let inherited_str store id name =
  let rec walk id =
    match Lui_store.prop store id name with
    | Some (Lui_protocol.StringValue s) -> Some s
    | Some _ -> None
    | None -> (
      match Lui_store.parent store id with
      | Some pid when pid <> id -> walk pid
      | _ -> None)
  in
  walk id

let logged_family = ref false

let is_code_editor store id =
  Lui_store.kind store id = "textarea"
  && Lui_query.data_attr store id "data-native-code-editor" = Some "true"

(* Calc output rows align with logical source lines; wrapping the input
   would break that correspondence. *)
let nowrap_code_editor store id =
  is_code_editor store id
  && Lui_query.data_attr store id "data-lang" = Some "calc"

(* The per-instance wrap override and user config resolve inside the
   CodeMirror runtime; a disabled wrap keeps the host layout unwrapped. *)
let wrap_disabled store id =
  is_code_editor store id && Logseq_codemirror.wraps id = Some false

let gutter_inset store id =
  if not (is_code_editor store id) then 0.
  else
      let lines =
        match Logseq_codemirror.line_count id with
        | Some lines -> lines
        | None ->
            let text = Option.value ~default:"" (Lui_store.string_prop store id "text") in
            let lines = ref 1 in
            String.iteri (fun i c ->
              if c = '\n' || (c = '\r' &&
                 (i + 1 = String.length text || text.[i + 1] <> '\n')) then incr lines)
              text;
            !lines
      in
      let digits = String.length (string_of_int lines) in
      10. +. (9. *. float digits)

let with_code_gutter store id (placement : Lui_paint.text_placement) =
  { placement with tp_pad_left = placement.tp_pad_left +. gutter_inset store id }

let text_placement_of store id =
  with_code_gutter store id (Lui_paint.text_placement_of store id)

let font_of store id =
  let size =
    match inherited_num store id "font-size" with
    | Some v -> v
    | None -> (
      (* Keycaps set smaller type than the surrounding copy. *)
      match Lui_store.kind store id with
      | "kbd" -> 11.
      | _ -> 14.)
  in
  let weight =
    match inherited_weight store id with
    | Some w -> min 900 (max 100 w)
    | None ->
      (match Lui_store.kind store id with
       | "heading" -> 700
       | "tab" | "button" when selected_tab_trigger store id -> 600
       | "dialog" | "sheet" -> 600
       | _ -> 400)
  in
  (* The app declares font-family:"Inter" on the root (ui_theme.ml) and
     var(--ls-font-family-code, monospace) on code surfaces. Unresolved
     family → Inter, matching the web default; Lui_text.create expands
     "monospace" to the system mono and falls back to the system font
     for families CoreText can't match (i.e. Inter unregistered). *)
  let families =
    match inherited_str store id "font-family" with
    | Some s -> families_of_string s
    | None -> ["Inter"]
  in
  let italic =
    match inherited_str store id "font-style" with
    | Some "italic" | Some "oblique" -> true
    | _ -> false
  in
  let f = Lui_text.create ~families ~weight ~italic ~size () in
  (match Sys.getenv_opt "LOGSEQ_NATIVE_DEBUG", !logged_family with
   | Some _, false ->
     logged_family := true;
     Printf.eprintf "font_of: families=[%s] resolved=%s size=%g weight=%d\n%!"
       (String.concat "," families)
       (Lui_text.family f) size weight
   | _ -> ());
  f

let empty_font_spec =
  { fs_size = None; fs_weight = None; fs_family = None; fs_italic = None;
    fs_white_space = None; fs_decoration = None;
    fs_letter_spacing = None; fs_line_height = None }

let ensure_font_stamp cache store =
  let revision = Lui_store.revision store and theme = !Theme_vars.generation in
  match cache.font_stamp with
  | Some (previous, rev, gen) when previous == store && rev = revision && gen = theme -> ()
  | _ ->
      Int_tbl.reset cache.fonts;
      Int_tbl.reset cache.font_specs;
      Int_tbl.reset cache.font_metrics;
      Int_tbl.reset cache.line_heights;
      cache.last_font <- None;
      cache.font_stamp <- Some (store, revision, theme)

let rec cached_font_spec cache store id =
  match Int_tbl.find cache.font_specs id with
  | spec -> spec
  | exception Not_found ->
    let parent_spec =
      match Lui_store.parent store id with
      | Some pid when pid <> id -> cached_font_spec cache store pid
      | _ -> empty_font_spec
    in
    let fs_size =
      match num_prop store id "font-size" with
      | Some _ as v -> v
      | None -> parent_spec.fs_size
    in
    let fs_weight =
      if Lui_store.bool_prop store id "font-weight-bolder" then
        let parent_weight = Option.value ~default:400 parent_spec.fs_weight in
        Some (if parent_weight < 350 then 400
              else if parent_weight < 550 then 700
              else max 900 parent_weight)
      else
        match Lui_store.int_prop store id "font-weight" with
        | Some _ as v -> v
        | None -> parent_spec.fs_weight
    in
    let fs_family =
      match Lui_store.prop store id "font-family" with
      | Some (Lui_protocol.StringValue s) -> Some s
      | Some _ -> None
      | None -> parent_spec.fs_family
    in
    let fs_italic =
      match Lui_store.prop store id "font-style" with
      | Some (Lui_protocol.StringValue ("italic" | "oblique")) -> Some true
      | Some _ -> Some false
      | None -> parent_spec.fs_italic
    in
    let fs_white_space =
      match Lui_store.prop store id "white-space" with
      | Some (Lui_protocol.StringValue s) -> Some s
      | Some _ -> None
      | None -> parent_spec.fs_white_space
    in
    let fs_decoration =
      match Lui_store.prop store id "text-decoration" with
      | Some (Lui_protocol.StringValue s) -> Some s
      | Some _ -> None
      | None -> parent_spec.fs_decoration
    in
    let fs_letter_spacing =
      match num_prop store id "letter-spacing" with
      | Some _ as v -> v
      | None -> parent_spec.fs_letter_spacing
    in
    let fs_line_height =
      match Lui_store.prop store id "line-height" with
      | Some v -> Some (id, v)
      | None -> parent_spec.fs_line_height
    in
    let spec =
      if fs_size == parent_spec.fs_size
         && fs_weight == parent_spec.fs_weight
         && fs_family == parent_spec.fs_family
         && fs_italic == parent_spec.fs_italic
         && fs_white_space == parent_spec.fs_white_space
         && fs_decoration == parent_spec.fs_decoration
         && fs_letter_spacing == parent_spec.fs_letter_spacing
         && fs_line_height == parent_spec.fs_line_height
      then parent_spec
      else { fs_size; fs_weight; fs_family; fs_italic;
             fs_white_space; fs_decoration; fs_letter_spacing; fs_line_height }
    in
    Int_tbl.add cache.font_specs id spec;
    spec

let cached_spec t store id =
  let cache = t.font_cache in
  ensure_font_stamp cache store;
  cached_font_spec cache store id

let cached_text_decoration t store id =
  (cached_spec t store id).fs_decoration

let cached_white_space t store id =
  (cached_spec t store id).fs_white_space

let cached_letter_spacing t store id =
  (cached_spec t store id).fs_letter_spacing

let resolve_cached_font cache store id =
  let spec = cached_font_spec cache store id in
  let size =
    match spec.fs_size with
    | Some v -> v
    | None -> (
      match Lui_store.kind store id with
      | "kbd" -> 11.
      | _ -> 14.)
  in
  let weight =
    match spec.fs_weight with
    | Some w -> min 900 (max 100 w)
    | None ->
      (match Lui_store.kind store id with
       | "heading" -> 700
       | "tab" | "button" when selected_tab_trigger store id -> 600
       | "dialog" | "sheet" -> 600
       | _ -> 400)
  in
  let italic = Option.value ~default:false spec.fs_italic in
  match cache.last_font with
  | Some (lf, lw, li, ls, font)
    when lw = weight && li = italic && ls = size
         && (lf == spec.fs_family || lf = spec.fs_family) ->
    font
  | _ ->
    let families =
      match spec.fs_family with
      | Some s -> families_of_string s
      | None -> ["Inter"]
    in
    let f = Lui_text.create ~families ~weight ~italic ~size () in
    cache.last_font <- Some (spec.fs_family, weight, italic, size, f);
    (match Sys.getenv_opt "LOGSEQ_NATIVE_DEBUG", !logged_family with
     | Some _, false ->
       logged_family := true;
       Printf.eprintf "font_of: families=[%s] resolved=%s size=%g weight=%d\n%!"
         (String.concat "," families)
         (Lui_text.family f) size weight
     | _ -> ());
    f

(* Measurement, painting and caret positioning often resolve the same
   font against one store snapshot. Snapshot-wide invalidation also
   covers inherited changes and nodes moved to a different parent. *)
let cached_font t store id =
  let cache = t.font_cache in
  ensure_font_stamp cache store;
  match Int_tbl.find cache.fonts id with
  | font -> font
  | exception Not_found ->
      let font = resolve_cached_font cache store id in
      Int_tbl.add cache.fonts id font;
      font

(* Platform metrics are immutable for a resolved font. Cache them beside
   the snapshot-scoped font: inline measurement otherwise re-enters the
   native metrics FFI and allocates a fresh record for every range/pass. *)
let cached_metrics t store id =
  let cache = t.font_cache in
  let font = cached_font t store id in
  match Int_tbl.find cache.font_metrics id with
  | metrics -> metrics
  | exception Not_found ->
      let metrics = Lui_text.metrics font in
      Int_tbl.add cache.font_metrics id metrics;
      metrics

(* Unitless CSS line heights inherit as multipliers; lengths and percentages
   inherit the value computed at the declaring node. Numeric wire values are
   already resolved point lengths. *)
let resolve_line_height font_of store id owner_prop =
  let points owner spec =
    let s = String.trim spec in
    let length suffix factor =
      let raw =
        String.sub s 0 (String.length s - String.length suffix) |> String.trim
      in
      match float_of_string_opt raw with
      | Some value -> Some (factor *. value)
      | None -> invalid_arg ("Invalid native line height: " ^ s)
    in
    if s = "normal" then None
    else
      match float_of_string_opt s with
      | Some ratio -> Some (ratio *. Lui_text.size (font_of store id))
      | None ->
          if String.ends_with ~suffix:"rem" s then length "rem" 16.
          else if String.ends_with ~suffix:"em" s then
            length "em" (Lui_text.size (font_of store owner))
          else if String.ends_with ~suffix:"px" s then length "px" 1.
          else if String.ends_with ~suffix:"%" s then
            length "%" (Lui_text.size (font_of store owner) /. 100.)
          else invalid_arg ("Unsupported native line height: " ^ s)
  in
  match owner_prop with
  | None -> None
  | Some (_, Lui_protocol.FloatValue value) -> Some value
  | Some (_, IntValue value) -> Some (float value)
  | Some (node, StringValue value) ->
      Option.bind (Theme_vars.resolve_value value) (points node)
  | Some _ -> invalid_arg "Invalid native line-height property"

let line_height_of store id =
  let rec owner node =
    match Lui_store.prop store node "line-height" with
    | Some value -> Some (node, value)
    | None -> Option.bind (Lui_store.parent store node) owner
  in
  resolve_line_height font_of store id (owner id)

let cached_line_height t store id =
  (* Measurement, scene building and hit testing share the same inherited
     value until either the declaring style or the resolved font changes. *)
  let cache = t.font_cache in
  ensure_font_stamp cache store;
  match Int_tbl.find cache.line_heights id with
  | height -> height
  | exception Not_found ->
      let spec = cached_font_spec cache store id in
      let height = resolve_line_height (cached_font t) store id spec.fs_line_height in
      Int_tbl.add cache.line_heights id height;
      height

(* ---- atlas upload ---- *)

(* Quantized sRGB ink luma for the glyph cache (0 black .. 8 white). *)
let shade_of (c : color) =
  let lum =
    (0.2126 *. float c.r +. 0.7152 *. float c.g +. 0.0722 *. float c.b)
    /. 255.
  in
  min 8 (max 0 (int_of_float (lum *. 8. +. 0.5)))

let raster_shade shade =
  let gray = float shade /. 8. in
  (* CoreText takes linear luminance and converts it back to sRGB for drawing. *)
  if not Host_platform.is_macos then gray
  else if gray <= 0.04045 then gray /. 12.92
  else ((gray +. 0.055) /. 1.055) ** 2.4

let atlas_put ~colored atlas b =
  let rec try_alloc () =
    match Atlas.alloc_last atlas b.Lui_text.w b.Lui_text.h with
    | Some pos -> Some pos
    | None ->
      (* Atlas full: grow moves no lasting rects, so cached slots
         stay valid; then retry. *)
      if Atlas.grow atlas then try_alloc () else None
  in
  match try_alloc () with
  | None -> None
  | Some (x, y) ->
    Atlas.put atlas ~x ~y ~w:b.Lui_text.w ~h:b.Lui_text.h
      ~src:b.Lui_text.pixels
      ~stride:(b.Lui_text.w * (if colored then 4 else 1));
    Some (x, y)

let slot_bucket_of t run_font shade scale_i coverage =
  match t.last_slot_bucket with
  | Some (lf, lsh, lsc, lcov, bucket)
    when lf == run_font && lsh = shade && lsc = scale_i && lcov = coverage ->
      bucket
  | _ ->
      let bkey = (run_font, shade, scale_i, coverage) in
      let bucket =
        match Hashtbl.find_opt t.slot_buckets bkey with
        | Some b -> b
        | None ->
            let b = Int_tbl.create 64 in
            Hashtbl.replace t.slot_buckets bkey b;
            b
      in
      t.last_slot_bucket <- Some (run_font, shade, scale_i, coverage, bucket);
      bucket

(* Rasterize + upload each glyph for its position, shade, scale and coverage. *)
let slot_of t run_font gid sub shade scale scene =
  let coverage = t.coverage () in
  let scale_i = int_of_float (scale *. 1024.) in
  let bucket = slot_bucket_of t run_font shade scale_i coverage in
  let gkey = (gid lsl 4) lor sub in
  match Int_tbl.find bucket gkey with
  | slot -> slot
  | exception Not_found ->
    let n = Lui_text.subpixel_positions ~scale run_font in
    let dx = if n <= 1 then 0. else float sub /. float n in
    let slot =
      match
        Host_platform.rasterize_display coverage
          ~scale ~dx ~shade:(raster_shade shade) run_font gid
      with
      | Some b when b.Lui_text.w > 0 && b.Lui_text.h > 0 ->
        let colored = b.Lui_text.color in
        let subpixel = colored && not (Lui_text.is_color run_font) in
        let atlas =
          if colored then scene.color_atlas else scene.mask_atlas
        in
        (match atlas_put ~colored atlas b with
         | Some (x, y) ->
           Some
             { sl_x = x; sl_y = y; sl_w = b.w; sl_h = b.h;
               sl_left = b.left; sl_top = b.top;
               sl_colored = colored && not subpixel;
               sl_subpixel = subpixel }
         | None -> None)
      | _ -> None
    in
    Int_tbl.replace bucket gkey slot;
    t.slot_total <- t.slot_total + 1;
    slot

(* ---- paint hook ---- *)

(* Emit one positioned glyph; appends to [scene.glyphs] and returns
   whether one was added. *)
let emit_glyph t scene ~positions ~scale ~pen ~baseline ~font ~gid ~g_y ~fg =
  let ix = Float.floor pen in
  let n = positions in
  (* The closest phase can be the first slot of the next pixel.
     Clamping to this pixel's last slot shifts those glyphs left. *)
  let slot = int_of_float ((pen -. ix) *. float n +. 0.5) in
  let ix = ix +. float (slot / n) and sub = slot mod n in
  let found = slot_of t font gid sub (shade_of fg) scale scene in
  match found with
  | None -> false
  | Some s ->
    let gl =
      { gid = Lui_scene.new_glyph_id ();
        gbox = { gx = ix +. float s.sl_left;
          gy = baseline +. g_y *. scale +. float s.sl_top;
          gw = float s.sl_w; gh = float s.sl_h };
        gu = s.sl_x; gv = s.sl_y;
        guw = s.sl_w; gvh = s.sl_h;
        gcolor = fg; gwide = 0;
        gcolored = s.sl_colored;
        gsubpixel = s.sl_subpixel; gthin = false }
    in
    (* Lui_paint seals the frame by reversing this accumulator. *)
    scene.glyphs <- gl :: scene.glyphs;
    true

let math_image_source store id =
  if Lui_store.kind store id = "image" then
    Option.map (fun (resource : Native_katex.resource) -> resource.tex, resource.display)
      (Option.bind (Lui_store.string_prop store id "url") Native_katex.resource_of_url)
  else None

let inline_span_kind kind =
  kind = "extension:logseq-span" || kind = "extension:lui-dom-span"

let inline_extension_container_kind = function
  | "extension:logseq-span" | "extension:logseq-a" | "extension:logseq-b"
  | "extension:logseq-i" | "extension:logseq-em" | "extension:logseq-strong"
  | "extension:logseq-code" | "extension:logseq-small" | "extension:logseq-kbd"
  | "extension:logseq-u" | "extension:logseq-mark" | "extension:logseq-del"
  | "extension:logseq-ins" | "extension:logseq-sub" | "extension:logseq-sup"
  | "extension:logseq-tspan" | "extension:logseq-label" | "extension:logseq-em-emoji"
  | "extension:lui-dom-span" | "extension:lui-dom-a" | "extension:lui-dom-abbr"
  | "extension:lui-dom-b" | "extension:lui-dom-bdi" | "extension:lui-dom-bdo"
  | "extension:lui-dom-cite" | "extension:lui-dom-code" | "extension:lui-dom-data"
  | "extension:lui-dom-del" | "extension:lui-dom-dfn" | "extension:lui-dom-em"
  | "extension:lui-dom-i" | "extension:lui-dom-ins" | "extension:lui-dom-kbd"
  | "extension:lui-dom-mark" | "extension:lui-dom-q" | "extension:lui-dom-rp"
  | "extension:lui-dom-rt" | "extension:lui-dom-ruby" | "extension:lui-dom-s"
  | "extension:lui-dom-samp" | "extension:lui-dom-small" | "extension:lui-dom-strong"
  | "extension:lui-dom-sub" | "extension:lui-dom-sup" | "extension:lui-dom-time"
  | "extension:lui-dom-u" | "extension:lui-dom-var" | "extension:lui-dom-wbr" ->
      true
  | _ -> false

let inline_container_kind kind =
  inline_span_kind kind || inline_extension_container_kind kind

let rec contains_shaped_inline store id =
  let kind = Lui_store.kind store id in
  (* Shape adjacent text runs together across formatting boundaries.
     Explicit line breaks live in a column and keep their separate rows. *)
  kind = "text" || kind = "link"
  || match math_image_source store id with
     | Some (_, false) -> true
     | _ when inline_container_kind kind || kind = "row" ->
         Lui_store.exists_child store id (contains_shaped_inline store)
     | _ -> false

let is_title_flow store id =
  (match Lui_store.string_prop store id "style-class" with
   | Some "block-title-wrap" -> true
   | _ -> false)
  && inline_span_kind (Lui_store.kind store id)

let is_flow_root store id =
  match Lui_store.string_prop store id "style-class" with
  | Some ("ed-line" | "chats-paragraph" | "markdown-table-cell-text" | "property-value-title") -> true
  | Some "block-title-wrap" ->
      (inline_span_kind (Lui_store.kind store id) && contains_shaped_inline store id)
      || num_prop store id "line-clamp" <> None
  | _ -> num_prop store id "line-clamp" <> None || formatted_line store id

let supported_flow_kind kind =
  match kind with
  | "text" | "row" | "column" | "stack" | "box" | "link" | "paragraph" | "kbd" -> true
  | _ -> inline_container_kind kind

let has_unsupported_flow_edge store node =
  let nonzero key =
    match num_prop store node key with
    | Some value -> value <> 0.
    | None -> false
  in
  nonzero "margin" || nonzero "margin-vertical" || nonzero "margin-top"
  || nonzero "margin-bottom" || nonzero "width" || nonzero "height" || nonzero "gap"

let has_style_token s token =
  let n = String.length s and m = String.length token in
  let rec scan i =
    if i + m > n then false
    else
      let rec eq j =
        if j = m then true
        else if String.unsafe_get s (i + j) = String.unsafe_get token j then eq (j + 1)
        else false
      in
      let boundary_before = i = 0 || String.unsafe_get s (i - 1) = ' ' in
      let boundary_after = i + m = n || String.unsafe_get s (i + m) = ' ' in
      if boundary_before && boundary_after && eq 0 then true
      else scan (i + 1)
  in
  scan 0

let inline_object_ascent height (metrics : Lui_text.metrics) =
  Float.max 0. (Float.min height ((height +. metrics.ascent -. metrics.descent) /. 2.))

(* Text padding is store-local and immutable within a revision. Flow
   measurement and paint revisit the same inline nodes across several
   layout/paint passes before the store changes. *)
let cached_flow_placement t store id =
  let revision = Lui_store.revision store in
  (match t.flow_placement_stamp with
   | Some (previous, previous_revision)
     when previous == store && previous_revision = revision -> ()
   | _ ->
       Int_tbl.reset t.flow_placements;
       t.flow_placement_stamp <- Some (store, revision));
  match Int_tbl.find t.flow_placements id with
  | placement -> placement
  | exception Not_found ->
      let placement = Lui_paint.text_placement_of store id in
      Int_tbl.add t.flow_placements id placement;
      placement

let option_equal eq left right =
  match left, right with
  | None, None -> true
  | Some left, Some right -> eq left right
  | None, Some _ | Some _, None -> false

let inline_object_equal (left : Lui_text.inline_object) (right : Lui_text.inline_object) =
  left.object_width = right.object_width
  && left.object_ascent = right.object_ascent
  && left.object_descent = right.object_descent

let span_style_equal (left : Lui_text.span_style) (right : Lui_text.span_style) =
  option_equal (fun left right -> left == right) left.sfont right.sfont
  && left.scolor = right.scolor
  && left.skern = right.skern
  && left.sunder = right.sunder
  && option_equal inline_object_equal left.sobject right.sobject

let span_input_equal (left : Lui_text.span) (right : Lui_text.span) =
  left.range = right.range
  && span_style_equal left.style right.style

let projection_equal left right =
  left.flow_lo = right.flow_lo
  && left.flow_hi = right.flow_hi
  && left.content_lo = right.content_lo
  && left.content_hi = right.content_hi

let flow_range_equal left right =
  left.range_node = right.range_node
  && projection_equal left.range_projection right.range_projection
  && left.range_visible = right.range_visible
  && left.range_object = right.range_object

let piece_equal left right =
  left.piece_node = right.piece_node
  && left.piece_lo = right.piece_lo
  && left.piece_hi = right.piece_hi

let list_equal equal left right =
  let rec loop left right =
    match left, right with
    | [], [] -> true
    | left :: left_rest, right :: right_rest ->
        equal left right && loop left_rest right_rest
    | [], _ :: _ | _ :: _, [] -> false
  in
  loop left right

let array_equal equal left right =
  Array.length left = Array.length right
  && (let same = ref true in
      for index = 0 to Array.length left - 1 do
        same := !same && equal left.(index) right.(index)
      done;
      !same)

(* Equivalent spans can reuse the shaped title. Range rectangles also
   depend on insets that are not part of the flattened input. *)
let flow_input_equal left right =
  (match left.flow_spans, right.flow_spans with
   | [], [] -> true
   | left_span :: _, right_span :: _ -> left_span.text = right_span.text
   | [], _ :: _ | _ :: _, [] -> false)
  && list_equal span_input_equal left.flow_spans right.flow_spans
  && list_equal flow_range_equal left.flow_ranges right.flow_ranges
  && array_equal piece_equal left.flow_pieces right.flow_pieces
  && list_equal flow_range_equal left.flow_objects right.flow_objects

(* A node's revision marks every write to that node, including visibility
   and other paint-state writes that can affect flattened flow content. Walk
   only the root's ancestors and descendants: writes elsewhere cannot change
   its flattened flow input, while walking the whole patch journal once per
   root is itself quadratic on large documents. *)
let flow_cache_invalidated store root since_revision =
  let rec ancestor_invalid node fuel =
    if node = 0 || fuel <= 0 then false
    else match Lui_store.find_opt store node with
      | None -> true
      | Some store_node ->
        Lui_store.node_revision store_node > since_revision
        || ancestor_invalid (Option.value (Lui_store.node_parent store_node) ~default:0) (fuel - 1)
  in
  let rec descendant_invalid node =
    match Lui_store.find_opt store node with
    | None -> true
    | Some store_node ->
      Lui_store.node_revision store_node > since_revision
      || children_invalid (Lui_store.child_ids store node)
  and children_invalid children =
    match children with
    | [] -> false
    | child :: rest -> descendant_invalid child || children_invalid rest
  in
  ancestor_invalid root (Lui_store.node_count store + 1) || descendant_invalid root

let flow_body t id =
  let store = t.store () in
  let incremental = synced_incremental t store in
  let candidate =
    if incremental && t.flow_candidates_synced then
      Int_tbl.mem t.flow_candidates id
    else
      is_flow_candidate store id
  in
  if not candidate then None
  else
  let revision = Lui_store.layout_rev store in
  if not incremental && revision <> t.flow_revision then begin
    t.flow_revision <- revision;
    Int_tbl.filter_map_inplace (fun node cached ->
      if is_flow_root store node then Some cached else None)
      t.flow_bodies
  end;
  let theme_gen = !Theme_vars.generation in
  let store_revision = Lui_store.revision store in
  let recompute previous =
    if not (is_flow_root store id) then begin
      if incremental && Lui_store.mem store id then
        Int_tbl.replace t.flow_bodies id (revision, store_revision, theme_gen, None);
      None
    end else
    let buffer = Buffer.create 64 and spans = ref [] and ranges = ref [] and pieces = ref [] and objects = ref [] in
    let supported = ref true in
    let has_line_clamp = num_prop store id "line-clamp" <> None in
    let root_kern = Option.value (cached_letter_spacing t store id) ~default:0. in
    let root_pre_wrap = has_line_clamp && cached_white_space t store id = Some "pre-wrap" in
    let add_text pre_wrap text =
      if not has_line_clamp || pre_wrap then
        Buffer.add_string buffer text
      else String.iter (fun character ->
        match character with
        | ' ' | '\t' | '\n' | '\r' | '\012' ->
          let length=Buffer.length buffer in
          if length>0 && Buffer.nth buffer (length-1)<>' ' then Buffer.add_char buffer ' '
        | character -> Buffer.add_char buffer character) text in
    let rec visit visible kern pre_wrap node =
      if !supported then begin
      let visible = visible && Lui_store.string_prop store node "display" <> Some "none" in
      let kern =
        if node = id then kern
        else match num_prop store node "letter-spacing" with Some k -> k | None -> kern
      in
      let pre_wrap =
        if not has_line_clamp || node = id then pre_wrap
        else match Lui_store.prop store node "white-space" with
          | Some (Lui_protocol.StringValue s) -> s = "pre-wrap"
          | Some _ -> false
          | None -> pre_wrap
      in
      let padding=cached_flow_placement t store node in
      let atomic =
        if node=id || not visible then None else
        match Lui_store.kind store node,num_prop store node "width",num_prop store node "height" with
        | ("icon"|"image"|"row"),Some width,Some height when width>0. && height>0. ->
          Some (width,height)
        | "text",_,_ when Lui_store.string_prop store node "white-space"=Some "nowrap" ->
          Option.map (fun text ->
            let font=cached_font t store node in
            let layout=Lui_text.Cache.layout (layout_cache_for_text t node (String.length text)) font text
              ~caret_units:false ?line_height:(cached_line_height t store node) in
            let border=Option.value (num_prop store node "border-width") ~default:0. in
            layout.lay_width+.padding.tp_pad_left+.padding.tp_pad_right+.2.*.border,
            layout.lay_height+.padding.tp_pad_top+.padding.tp_pad_bottom+.2.*.border)
            (Lui_store.string_prop store node "text")
        | _ -> None in
      let object_ font width =
        if visible && node<>id && width>0. then begin
          let first=Buffer.length buffer in
          Buffer.add_string buffer "\xef\xbf\xbc";
          spans:=((first,Buffer.length buffer),{Lui_text.default_style with sfont=Some font;
            sobject=Some {Lui_text.object_width=width;object_ascent=0.;object_descent=0.}})::!spans
        end in
      (* Margins advance the line outside the painted and clickable range.
         Padding belongs inside it. Join each spacer to its run when wrapping. *)
      let left, right =
        if node = id || not visible then 0., 0. else
        let horizontal = Option.value (num_prop store node "margin-horizontal")
          ~default:(Option.value (num_prop store node "margin") ~default:0.) in
        let side key = Option.value (num_prop store node key) ~default:horizontal in
        side "margin-left", side "margin-right" in
      let before width =
        if width > 0. then begin
          object_ (cached_font t store node) width;
          Buffer.add_string buffer "\xe2\x81\xa0"
        end in
      let after width =
        if width > 0. then begin
          Buffer.add_string buffer "\xe2\x81\xa0";
          object_ (cached_font t store node) width
        end in
      before left;
      let start = Buffer.length buffer in
      (match atomic with
      | Some (width,height) ->
        let font=cached_font t store node in
        let metrics=cached_metrics t store node in
        let ascent = inline_object_ascent height metrics in
        Buffer.add_string buffer "\xef\xbf\xbc";
        let stop=Buffer.length buffer in
        spans:=((start,stop),{Lui_text.default_style with sfont=Some font;
          sobject=Some {Lui_text.object_width=width;object_ascent=ascent;object_descent=height-.ascent}})::!spans;
        pieces:={piece_node=node;piece_lo=start;piece_hi=stop}::!pieces;
        let range descendant={range_node=descendant;range_projection={flow_lo=start;flow_hi=stop;
          content_lo=start;content_hi=stop};range_visible=true;range_object=Some (width,height,ascent)} in
        let rec record descendant=
          ranges:=range descendant::!ranges;
          List.iter record (Lui_store.child_ids store descendant) in
        record node;objects:=range node::!objects
      | None ->
      if visible && node<>id then before padding.tp_pad_left;
      let content_start=Buffer.length buffer in
      if visible then begin
        if node<>id && (not (supported_flow_kind (Lui_store.kind store node))
          || left < 0. || right < 0. || has_unsupported_flow_edge store node) then supported:=false
        else begin
          let pad = match Lui_store.string_prop store node "style-class" with
            | Some value -> has_style_token value "ed-pad" | None -> false in
          (match Lui_store.string_prop store node "text" with
           | Some text when text<>"" && not pad ->
             let font=cached_font t store node in
             add_text pre_wrap text;
             let stop = Buffer.length buffer in
             spans := ((content_start,stop),{Lui_text.default_style with sfont=Some font;
               skern=kern}) :: !spans;
             pieces := {piece_node=node;piece_lo=content_start;piece_hi=stop} :: !pieces
           | _ -> ())
        end
      end;
      if !supported then begin
        List.iter (visit visible kern pre_wrap) (Lui_store.child_ids store node);
        let content_stop=Buffer.length buffer in
        if visible && node<>id then after padding.tp_pad_right;
        if node<>id then ranges := {range_node=node;range_projection={flow_lo=start;
          flow_hi=Buffer.length buffer;content_lo=content_start;content_hi=content_stop};
          range_visible=visible;range_object=None} :: !ranges
      end);
      after right
      end
    in
    visit true root_kern root_pre_wrap id;
    let body = if not !supported then None else
      let text = Buffer.contents buffer in
      let ranges=List.rev !ranges in
      let range_table=Hashtbl.create (List.length ranges) in
      List.iter (fun range -> Hashtbl.add range_table range.range_node
        range.range_projection) ranges;
      let pieces = !pieces in
      let flow_pieces =
        match pieces with
        | [] -> [||]
        | first :: _ ->
          let count = List.length pieces in
          let array = Array.make count first in
          let rec fill index = function
            | [] -> ()
            | piece :: rest ->
              array.(index) <- piece;
              fill (index - 1) rest
          in
          fill (count - 1) pieces;
          array
      in
      Some {flow_spans=List.rev_map (fun (range,style) -> {Lui_text.text;range;style}) !spans;
        flow_ranges=ranges;flow_range_table=range_table;
        flow_pieces;flow_objects=List.rev !objects;title_layout=None;flow_results=[]} in
    (match previous, body with
     | Some (_, _, _, Some old), Some current ->
       if flow_input_equal old current then
         current.title_layout <- old.title_layout
     | _ -> ());
    Int_tbl.replace t.flow_bodies id (revision, store_revision, theme_gen, body);
    body
  in
  match Int_tbl.find t.flow_bodies id with
  | (previous_rev, previous_store_rev, theme, body)
    when theme = theme_gen && (incremental || (previous_rev = revision && previous_store_rev = store_revision)) -> body
  | (_, previous_store_rev, theme, body)
    when theme = theme_gen && not (flow_cache_invalidated store id previous_store_rev) ->
      Int_tbl.replace t.flow_bodies id (revision, store_revision, theme_gen, body);
      body
  | stale -> recompute (Some stale)
  | exception Not_found -> recompute None

(* Layout snaps both edges independently, so the paint rectangle can be
   up to one device pixel narrower than the width used for measurement. *)
let text_fit_width width =
  if width > 0. then width +. 1. else width

(* Native measurement may offer a natural width and several snapped
   widths. Rows that fit can use the same glyphs and hit positions. *)
let fit_multiline shape width =
  let natural = shape 0. in
  (* LUI splits LF before shaping. Other mandatory breaks can be
     handled by the platform only when it receives a finite width. *)
  let text = natural.Lui_text.lay_text in
  let rec can_fit i =
    i = String.length text ||
    match text.[i] with
    | '\r' | '\011' | '\012' -> false
    | '\xc2' when Str_util.starts_at text i "\u{85}" -> false
    | '\xe2' when Str_util.starts_at text i "\u{2028}" || Str_util.starts_at text i "\u{2029}" -> false
    | _ -> can_fit (i + 1)
  in
  if width <= 0. || (natural.lay_width < width && can_fit 0) then natural
  else shape width

let flow_inputs t id offered =
  match flow_body t id with
  | None -> None
  | Some body ->
    let store=t.store () in
    let title = is_title_flow store id in
    let width=
      if cached_white_space t store id = Some "nowrap"
         && num_prop store id "line-clamp" = None then 0.
      else if Float.is_finite offered && offered>0. then
        (if title || formatted_line store id
            || Lui_store.string_prop store id "style-class" = Some "property-value-title"
         then text_fit_width offered else offered) /. t.scale ()
      else 0.
    in
    let line_height = cached_line_height t store id in
    let font = cached_font t store id in
    let max_lines = Option.map int_of_float (num_prop store id "line-clamp") in
    Some (body, title, width, font, line_height, max_lines)

let shape_flow t id body title width font line_height max_lines =
  let shape line_height =
    let text = Lui_text.span_text body.flow_spans in
    let layout width =
      let cache = layout_cache_for_text t id (String.length text) in
      Lui_text.Cache.layout_spans cache ~width ?line_height ?max_lines font body.flow_spans in
    if Lui_store.string_prop (t.store ()) id "style-class" = Some "ed-line"
       && String.contains text '\n'
    then fit_multiline layout width
    else layout width
  in
  match title, line_height, body.title_layout with
  | true, Some minimum, Some (w, f, height, lines, layout)
    when w = width && f == font && height = minimum && lines = max_lines -> layout
  | true, Some minimum, _ ->
      (* A retained title already owns its adjusted layout. Reuse it for
         painting and hit testing even after the shared cache evicts it. *)
      (* The title owns the result for both placement and paint. Inserting
         one-off wrapped titles in the shared cache evicts reusable labels. *)
      let layout = match max_lines with
        | None -> Lui_text.layout_spans ~width font body.flow_spans
        | Some _ -> shape None in
      let adjusted = Lui_text.with_minimum_natural_line_height minimum layout in
      body.title_layout <- Some (width, font, minimum, max_lines, adjusted);
      adjusted
  | _ -> shape (if title then None else line_height)

let shaped_flow t id offered =
  Option.map (fun (body,title,width,font,line_height,max_lines) ->
    body, shape_flow t id body title width font line_height max_lines)
    (flow_inputs t id offered)

let flow_span_rects layout first last =
  if first=last then [Lui_text.caret_rect layout first]
  else Lui_text.selection_rects layout (first,last)

let flow_node_rects t layout range =
  let projection=range.range_projection in
  let rects=flow_span_rects layout projection.flow_lo projection.flow_hi in
  if projection.flow_lo=projection.flow_hi then rects else
  let store=t.store () in
  let metrics=cached_metrics t store range.range_node in
  let padding=cached_flow_placement t store range.range_node in
  List.map (fun (rect:Lui_text.rect) ->
    let line=Option.get (Array.find_opt (fun (line:Lui_text.line_layout) ->
      abs_float (line.ll_top-.rect.ry)<0.001) layout.Lui_text.lay_lines) in
    match range.range_object with
    | Some (width,height,ascent) ->
      {Lui_text.rx=rect.rx;ry=line.ll_baseline-.ascent;rw=width;rh=height}
    | None ->
      {rect with Lui_text.ry=line.ll_baseline-.metrics.ascent-.padding.tp_pad_top;
        rh=metrics.ascent+.metrics.descent+.padding.tp_pad_top+.padding.tp_pad_bottom}) rects

let flow_line_coverage_end (line : Lui_text.line_layout) =
  let units = line.ll_units in
  let count = Array.length units in
  if count = 0 then line.ll_line.stop else units.(count - 1).ce

let rec flow_lower_line (lines : Lui_text.line_layout array) lo left right =
  if left >= right then left
  else
    let mid = (left + right) / 2 in
    if flow_line_coverage_end lines.(mid) <= lo then
      flow_lower_line lines lo (mid + 1) right
    else flow_lower_line lines lo left mid

let rec flow_lower_unit (units : Lui_text.cunit array) lo left right =
  if left >= right then left
  else
    let mid = (left + right) / 2 in
    if units.(mid).ce <= lo then flow_lower_unit units lo (mid + 1) right
    else flow_lower_unit units lo left mid

let rec flow_scan_units object_edge (units : Lui_text.cunit array) lo hi unit_index unit_count scratch =
  if unit_index < unit_count && units.(unit_index).cs < hi then begin
    let u = units.(unit_index) in
    if u.Lui_text.cs < hi && u.ce > lo then begin
      scratch.(6) <- 1.;
      scratch.(4) <- Float.min scratch.(4) u.cx0;
      (* Object width is nonnegative, so max(cx0 + width) is max(cx0) +
         width. Deferring the addition keeps one float box per covered
         line instead of one per overlapped unit. *)
      let edge_base = if object_edge then u.cx0 else u.cx1 in
      scratch.(5) <- Float.max scratch.(5) edge_base
    end;
    flow_scan_units object_edge units lo hi (unit_index + 1) unit_count scratch
  end

let rec flow_scan_lines (lines : Lui_text.line_layout array) line_index line_count lo hi
    (metrics : Lui_text.metrics) (padding : Lui_paint.text_placement)
    range_object scratch =
  if line_index < line_count then begin
    let line = lines.(line_index) in
    let units = line.ll_units in
    let unit_count = Array.length units in
    let coverage_start =
      if unit_count = 0 then line.ll_line.start else units.(0).cs
    in
    if coverage_start < hi then begin
      scratch.(4) <- infinity;
      scratch.(5) <- neg_infinity;
      scratch.(6) <- 0.;
      let object_edge = Option.is_some range_object in
      flow_scan_units object_edge units lo hi
        (flow_lower_unit units lo 0 unit_count) unit_count scratch;
      if scratch.(6) <> 0. then begin
        let y, height =
          match range_object with
          | Some (_, height, ascent) -> line.ll_baseline -. ascent, height
          | None ->
            line.ll_baseline -. metrics.ascent -. padding.tp_pad_top,
            metrics.ascent +. metrics.descent +. padding.tp_pad_top +. padding.tp_pad_bottom
        in
        let right =
          match range_object with
          | Some (width, _, _) -> scratch.(5) +. width
          | None -> scratch.(5)
        in
        scratch.(0) <- min scratch.(0) scratch.(4);
        scratch.(2) <- max scratch.(2) right;
        scratch.(1) <- min scratch.(1) y;
        scratch.(3) <- max scratch.(3) (y +. height)
      end;
      flow_scan_lines lines (line_index + 1) line_count lo hi metrics padding
        range_object scratch
    end
  end

(* Measurement only needs the union of a range's visual fragments. Scanning
   caret units directly avoids materializing highlight rectangles that paint
   needs for exact backgrounds and decorations. *)
let flow_node_rect t layout range scale scratch =
  let projection=range.range_projection in
  if projection.flow_lo=projection.flow_hi then
    let rect=Lui_text.caret_rect layout projection.flow_lo in
    Some
      { Lui_scene.x = rect.Lui_text.rx *. scale
      ; y = rect.ry *. scale
      ; w = rect.rw *. scale
      ; h = rect.rh *. scale }
  else
    let len=String.length layout.Lui_text.lay_text in
    let a=projection.flow_lo and b=projection.flow_hi in
    let lo=min (max (min a b) 0) len and hi=min (max (max a b) 0) len in
    if lo>=hi then None
    else
      let store=t.store () in
      let metrics=cached_metrics t store range.range_node in
      let padding=cached_flow_placement t store range.range_node in
      let lines=layout.Lui_text.lay_lines in
      let line_count=Array.length lines in
      (* Caret-unit byte ranges tile each line in sorted order. Binary
         search the first line and unit whose coverage ends after [lo],
         then stop at the first line starting at or after [hi]; large
         titles otherwise rescan every unit for every inline range. *)
      scratch.(0) <- infinity;
      scratch.(1) <- infinity;
      scratch.(2) <- neg_infinity;
      scratch.(3) <- neg_infinity;
      flow_scan_lines lines (flow_lower_line lines lo 0 line_count) line_count
        lo hi metrics padding range.range_object scratch;
      if scratch.(0)=infinity then None
      else
        Some
          { Lui_scene.x = scratch.(0) *. scale
          ; y = scratch.(1) *. scale
          ; w = (scratch.(2) -. scratch.(0)) *. scale
          ; h = (scratch.(3) -. scratch.(1)) *. scale }

let text_flow t id offered =
  (* A window shift can evict text from the shared shape cache while
     retained rows still have valid geometry. Consult the row first. *)
  match flow_inputs t id offered with
  | None -> None
  | Some (body,title,width,font,line_height,max_lines) ->
    let scale=t.scale () in
    (* LUI probes the intrinsic width with NaN before assigning a box.
       Only the finite-width placement pass needs descendant hit rectangles. *)
    let intrinsic = Float.is_nan offered && title && max_lines = None in
    let key = if intrinsic then -1. else width in
    let cached =
      List.find_opt (fun (cached_width,cached_scale,cached_font,cached_line_height,cached_max_lines,_) ->
        cached_width = key && cached_scale = scale && cached_font == font
        && cached_line_height = line_height && cached_max_lines = max_lines)
        body.flow_results
    in
    (match cached with
     | Some (_,_,_,_,_,flow) -> Some flow
     | None ->
       let layout =
         if intrinsic then
           let layout = Lui_text.layout_spans ~caret_units:false font body.flow_spans in
           match line_height with
           | Some minimum -> Lui_text.with_minimum_natural_line_height minimum layout
           | None -> layout
         else shape_flow t id body title width font line_height max_lines in
       let rect_scratch = Array.make 7 0. in
       let rec collect_rects acc = function
         | [] -> List.rev acc
         | range :: rest ->
             let acc =
               if not range.range_visible then acc
               else
                 match flow_node_rect t layout range scale rect_scratch with
                 | None -> acc
                 | Some rect -> (range.range_node, rect) :: acc
             in
             collect_rects acc rest
       in
       let rects = if intrinsic then [] else collect_rects [] body.flow_ranges in
       let flow =
         {Lui_paint.flow_width=layout.lay_width*.scale;flow_height=layout.lay_height*.scale;
          flow_rects=rects}
       in
       (* Flow nodes are measured and then collected again in the same layout
          pass. Keep a tiny per-body result cache keyed by the normalized
          shaping inputs; otherwise every pass rebuilds one rect list per
          inline range, which dominates allocation on reference-dense titles. *)
       let rec keep count = function
         | [] -> []
         | _ when count = 0 -> []
         | entry :: rest -> entry :: keep (count - 1) rest
       in
       body.flow_results <-
         (key,scale,font,line_height,max_lines,flow)
         :: keep 3 body.flow_results;
       Some flow)

let shaped_flow_in_rect t id rect =
  Option.bind (flow_body t id) (fun _ ->
    let store = t.store () in
    let rect = Lui_paint.text_flow_content_rect ~scale:(t.scale ()) store id rect in
    let width =
      if num_prop store id "line-clamp" = Some 1. then text_fit_width rect.w
      else rect.w in
    Option.map (fun (body,layout) -> body,layout,rect) (shaped_flow t id width))

let flow_surface t id rect =
  Option.map (fun (body,layout,(rect:Lui_scene.rect)) ->
    {surface_layout=layout;surface_x=rect.x;surface_y=rect.y;
     surface_ranges=body.flow_range_table})
    (shaped_flow_in_rect t id rect)

(* A wrapped range's union can cover unrelated text. Use the same shaped
   units as selection_rects to exclude those holes from the hit walk. *)
let flow_hit_filter t root rect ~x ~y =
  match flow_surface t root rect with
  | Some surface when Array.length surface.surface_layout.lay_lines > 1 ->
      let scale = t.scale () in
      let px = (x -. surface.surface_x) /. scale
      and py = (y -. surface.surface_y) /. scale in
      let unit_at_point =
        Array.find_map (fun (line : Lui_text.line_layout) ->
          if py < line.ll_top || py >= line.ll_top +. line.ll_height then None
          else Array.find_opt (fun u -> px >= u.Lui_text.cx0 && px < u.cx1) line.ll_units)
          surface.surface_layout.lay_lines in
      Some (fun node ->
        match Hashtbl.find_opt surface.surface_ranges node with
        | None -> false
        | Some range ->
            not (Option.exists (fun u ->
              u.Lui_text.cs < range.flow_hi && u.ce > range.flow_lo) unit_at_point))
  | _ -> None

(* The center of a wrapped link's union can fall between fragments.
   Accessibility presses still go through the ordinary hit and overlay checks. *)
let flow_press_rect t ~rect_of id visible =
  let store = t.store () in
  let rec find_root node =
    Option.bind (Lui_store.parent store node) (fun parent ->
      if is_flow_root store parent then flow_surface t parent (rect_of parent)
      else find_root parent) in
  match find_root id with
  | Some surface when Array.length surface.surface_layout.lay_lines > 1 ->
      (match Hashtbl.find_opt surface.surface_ranges id with
       | None -> visible
       | Some range ->
           let scale = t.scale () in
           flow_span_rects surface.surface_layout range.flow_lo range.flow_hi
           |> List.find_map (fun (r : Lui_text.rect) ->
             let clipped = Lui_scene.rect_intersect visible
               { x = surface.surface_x +. r.rx *. scale; y = surface.surface_y +. r.ry *. scale;
                 w = r.rw *. scale; h = r.rh *. scale } in
             if Lui_scene.rect_empty clipped then None else Some clipped)
           |> Option.value ~default:visible)
  | _ -> visible

(* Building caret units scans all glyphs for each cluster in an unwrapped
   line. Measurements and inactive code paint only need the shaped lines.
   Keep the regular cache for short strings and all interactive layouts. *)
let layout_string t store id ~width ~display_only s =
  let font = cached_font t store id and line_height = cached_line_height t store id in
  if display_only && String.length s > 2048 && is_code_editor store id then
    Lui_text.layout ~caret_units:false ~width ?line_height font s
  else if Lui_store.string_prop store id "style-class" = Some "block-title-lines" then
    fit_multiline (fun width -> Lui_text.Cache.layout t.layouts ~width ?line_height
      ~caret_units:(not display_only) font s) width
  else
    Lui_text.Cache.layout (layout_cache_for_text t id (String.length s)) ~width ?line_height
      ~caret_units:(not display_only) font s

let text_layout ?(display_only = false) t id (r : Lui_scene.rect) s =
  match flow_surface t id r with
  | Some surface -> surface.surface_layout,surface.surface_x,surface.surface_y
  | None ->
  let scale = t.scale () in
  let store = t.store () in
  (* Horizontal placement: the shared placement table decides the kind's
     alignment and content inset; props win over it. *)
  let tp = text_placement_of store id in
  let pad = tp.tp_pad_left *. scale in
  let x0 = r.x +. pad in
  let w' = Float.max 0. (r.w -. ((tp.tp_pad_left +. tp.tp_pad_right) *. scale)) in
  (* Flowing text wraps at its padded width so a long line never spills
     into the node's inset; labeled controls keep a single line. *)
  let wrap_w =
    if r.w <= 0. || cached_white_space t store id = Some "nowrap" then 0.
    else match Lui_store.kind store id with
    | "textarea" when nowrap_code_editor store id || wrap_disabled store id -> 0.
    | "textarea" -> w' /. scale
    | "text" | "label" | "paragraph" | "heading" | "dialog" | "sheet" | "drawer"
    | "popover" | "alert" ->
      text_fit_width w' /. scale
    | _ -> 0.
  in
  let layout = layout_string t store id ~width:wrap_w ~display_only s in
  (* Vertical centering inside the node's rect, device pixels. *)
  let text_h = layout.lay_height *. scale in
  let y0 =
    if tp.tp_top then r.y +. (tp.tp_pad_top *. scale)
    else r.y +. Float.max 0. ((r.h -. text_h +. (tp.tp_pad_top -. tp.tp_pad_bottom) *. scale) /. 2.)
  in
  (layout, x0, y0)

let final_shaped_row t (layout : Lui_text.layout) x y =
  let scale = t.scale () in
  let lines = layout.lay_lines in
  let count = Array.length lines in
  if count < 2 || layout.lay_rtl then None
  else
    let last = lines.(count - 1) in
    Some Lui_scene.{ x; y = y +. last.ll_top *. scale;
      w = last.ll_line.width *. scale; h = last.ll_height *. scale }

let final_inline_row t store ~rect_of ~explicit id rect =
  let inline_items ids =
    List.filter_map (fun child ->
      match Lui_store.string_prop store child "position", rect_of child with
      | Some ("absolute" | "fixed"), _ -> None
      | _, Some (r : Lui_scene.rect) when r.w > 0. && r.h > 0. -> Some (child, r)
      | _ -> None) ids
  in
  let ends_rtl (layout : Lui_text.layout) =
    let lines = layout.lay_lines in
    layout.lay_rtl
    || (Array.length lines > 0
        && let units = lines.(Array.length lines - 1).ll_units in
           Array.length units > 0 && units.(Array.length units - 1).crtl)
  in
  let rec final_row ~allow_single id r =
    match Lui_store.string_prop store id "text" with
    | Some s when s <> "" ->
        let layout, x, y = text_layout t id r s in
        (* A right-hand hit needs a shaped offset when the logical end is on the left. *)
        if explicit && ends_rtl layout then Error (id, r, s, [])
        else Ok (final_shaped_row t layout x y)
    | _ ->
        match List.rev (inline_items (Lui_store.child_ids store id)) with
        | [] -> Ok None
        | (last, last_rect) :: earlier ->
            (* Preserve a wrapped descendant's line edge through
               its containers, including a lone styled child. *)
            match final_row ~allow_single:false last last_rect with
            | Error (node, rect, text, siblings) ->
                let siblings = List.fold_left (fun acc (_, rect) -> rect :: acc) siblings earlier in
                Error (node, rect, text, siblings)
            | Ok wrapped ->
              let row = Option.value wrapped ~default:last_rect in
              let ends_before_row (_, (r : Lui_scene.rect)) = r.y +. r.h <= row.y in
              if not allow_single && Option.is_none wrapped
                 && not (List.exists ends_before_row earlier)
              then Ok None
              else
                let right = List.fold_left (fun right (_, (r : Lui_scene.rect)) ->
                  if r.y < row.y +. row.h && r.y +. r.h > row.y then
                    Float.max right (r.x +. r.w)
                  else right) (row.x +. row.w) earlier in
                Ok (Some { row with w = right -. row.x })
  in
  final_row ~allow_single:explicit id rect

let wrapped_title_final_row t id rect ~rect_of =
  match flow_surface t id rect with
  | Some surface ->
      final_shaped_row t surface.surface_layout surface.surface_x surface.surface_y
  | None ->
      let store = t.store () in
      let children = Lui_store.child_ids store id in
      if not (is_title_flow store id)
         || List.exists (fun child -> Lui_store.kind store child = "column") children
      then None
      else
        (* Titles without a shaped flow wrap their inline items separately. *)
        Result.value ~default:None (final_inline_row t store ~rect_of ~explicit:false id rect)

let trailing_row_hit ~x ~y (row : Lui_scene.rect) =
  y >= row.y && y < row.y +. row.h && x >= row.x +. row.w

let color_of_packed packed =
  { r = (packed lsr 24) land 0xff
  ; g = (packed lsr 16) land 0xff
  ; b = (packed lsr 8) land 0xff
  ; a = packed land 0xff }

(* Emit one selectable run at the visual position of its first shaped
   glyph. The PDF backend reshapes the run with the same CoreText font;
   glyph-level PDF positioning is a possible refinement, not required for
   the common unclustered Latin/CJK runs. *)
let emit_vector_text_run t ~scale ~line_x ~baseline source (run : Lui_text.run) color_of_cluster =
  if t.vector_text_capture && Array.length run.glyphs > 0 && not run.rinline then begin
    let len = String.length source in
    let start = max 0 (min len run.start) in
    let stop = max start (min len run.stop) in
    if stop > start then begin
      let first = run.glyphs.(0) in
      let color =
        match run.rcolor with
        | Some packed -> color_of_packed packed
        | None -> color_of_cluster first.cluster
      in
      let event =
        { vt_group = t.vector_text_group
        ; vt_x = line_x +. first.x *. scale
        ; vt_baseline = baseline
        ; vt_text = String.sub source start (stop - start)
        ; vt_font = run.font
        ; vt_color = color }
      in
      t.vector_text_events <- event :: t.vector_text_events
    end
  end

let wrapped_title_end_hit t id rect ~rect_of ~x ~y =
  Option.map (trailing_row_hit ~x ~y) (wrapped_title_final_row t id rect ~rect_of)

let text_flow_ops t ctx id (rect:Lui_scene.rect) fg =
  let vector_checkpoint = begin_vector_text_group t in
  match shaped_flow_in_rect t id rect with
  | None -> None
  | Some (body,layout,(rect:Lui_scene.rect)) ->
    let scene=t.scene () and scale=t.scale () and store=t.store () in
    let fallback_fg = Lui_paint.text_fg ctx store id in
    let foreground_memo = t.foreground_memo in
    Int_tbl.clear foreground_memo;
    let rec flow_foreground node =
      if node = id then None
      else match Int_tbl.find foreground_memo node with
      | result -> result
      | exception Not_found ->
        let state = Lui_paint.effective_state ctx.Lui_paint.hooks store node in
        let direct = Lui_paint.node_foreground ctx.Lui_paint.hooks store node state in
        let result =
          match direct with
          | Some _ -> direct
          | None ->
            (match Lui_store.parent store node with
             | Some parent when parent <> node -> flow_foreground parent
             | _ -> None)
        in
        Int_tbl.replace foreground_memo node result;
        result
    in
    let pieces = body.flow_pieces in
    let piece_count = Array.length pieces in
    let last_piece_index = ref (-1) in
    let last_piece_color = ref None in
    let piece_index cluster =
      let last = !last_piece_index in
      if last >= 0 && last < piece_count
         && cluster >= pieces.(last).piece_lo
         && cluster < pieces.(last).piece_hi
      then last
      else begin
        let lo = ref 0 and hi = ref (piece_count - 1) and found = ref (-1) in
        while !lo <= !hi && !found < 0 do
          let mid = !lo + ((!hi - !lo) / 2) in
          let piece = pieces.(mid) in
          if cluster < piece.piece_lo then hi := mid - 1
          else if cluster >= piece.piece_hi then lo := mid + 1
          else found := mid
        done;
        !found
      end
    in
    let piece_color cluster =
      let index = piece_index cluster in
      if index < 0 then None
      else if index = !last_piece_index then !last_piece_color
      else begin
        let piece = pieces.(index) in
        let color =
          Some (match flow_foreground piece.piece_node with
            | Some color -> color
            | None -> fallback_fg)
        in
        last_piece_index := index;
        last_piece_color := color;
        color
      end in
    let backgrounds=List.concat_map (fun range ->
      if not range.range_visible || range.range_object<>None
         || range.range_projection.flow_lo=range.range_projection.flow_hi then [] else
      let state=Lui_paint.effective_state ctx.Lui_paint.hooks store range.range_node in
      let style=Lui_paint.resolve_style store range.range_node state in
      if style.Lui_paint.rs_background=None && style.Lui_paint.rs_border=None
         && style.Lui_paint.rs_shadow=None then [] else
      List.concat_map (fun (r:Lui_text.rect) ->
        Lui_paint.box_ops ctx store range.range_node style
          {Lui_scene.x=rect.x+.r.rx*.scale;y=rect.y+.r.ry*.scale;
           w=r.rw*.scale;h=r.rh*.scale} 1.)
        (flow_node_rects t layout range)) body.flow_ranges in
    let visible_stop =
      let original=Lui_text.span_text body.flow_spans in
      if layout.lay_text=original then String.length original else max 0 (String.length layout.lay_text-3) in
    let objects=List.concat_map (fun range ->
      if range.range_projection.flow_lo>=visible_stop then [] else
      List.concat_map (fun (r:Lui_text.rect) ->
        let rect={Lui_scene.x=rect.x+.r.rx*.scale;y=rect.y+.r.ry*.scale;
          w=r.rw*.scale;h=r.rh*.scale} in
        let rec paint node =
          let state=Lui_paint.effective_state ctx.Lui_paint.hooks store node in
          let style=Lui_paint.resolve_style store node state in
          let own,_=Lui_paint.paint_own ctx store node state (Lui_store.kind store node) rect style 1. in
          own @ List.concat_map paint (Lui_store.child_ids store node) in
        paint range.range_node) (flow_node_rects t layout range)) body.flow_objects in
    let decorations=List.concat_map (fun range ->
      if not range.range_visible
         || range.range_projection.flow_lo=range.range_projection.flow_hi then [] else
      match Lui_store.string_prop store range.range_node "text-decoration" with
      | None -> []
      | Some deco ->
        let fg=Lui_paint.text_fg ctx store range.range_node in
        List.concat_map (fun (r:Lui_text.rect) ->
          let x=rect.x+.r.rx*.scale and y=rect.y+.r.ry*.scale in
          let width=r.rw*.scale and height=r.rh*.scale in
          let fill line_y =
            Lui_scene.Fill
              { frect=Lui_scene.rect x line_y width 2.;
                fradii=(0.,0.,0.,0.); fcontinuous=false; fcolor=fg;
                fpaint=Lui_scene.Solid; fcolor2=fg; fgradient=(0.,0.,0.,0.);
                fborder=(0.,0.,0.,0.); fborder_color=Lui_scene.color 0 0 0 0;
                fdashed=false; fwide=0; fopacity=1. }
          in
          String.split_on_char ' ' deco
          |> List.filter_map (fun token ->
            match String.trim token with
            | "underline" -> Some (fill (y+.height-.2.))
            | "line-through" -> Some (fill (y+.height*.0.55))
            | "overline" -> Some (fill y)
            | _ -> None))
          (flow_node_rects t layout range)) body.flow_ranges in
    let first=List.length scene.glyphs in
    Array.iter (fun (line:Lui_text.line_layout) ->
      let baseline = Float.round (rect.y +. line.ll_baseline *. scale) in
      Array.iter (fun (run:Lui_text.run) -> if not run.rinline then begin
        emit_vector_text_run t ~scale ~line_x:rect.x ~baseline
          (Lui_text.span_text body.flow_spans) run
          (fun cluster -> Option.value (piece_color cluster) ~default:fg);
        let positions = Lui_text.subpixel_positions ~scale run.font in
        Array.iter (fun (glyph:Lui_text.glyph) ->
          match piece_color glyph.cluster with
          | None -> ()
          | Some fg ->
            ignore (emit_glyph t scene ~positions ~scale
              ~pen:(rect.x +. glyph.x *. scale) ~baseline ~font:run.font
              ~gid:glyph.id ~g_y:glyph.y ~fg)) run.glyphs
      end)
        line.ll_line.runs) layout.lay_lines;
    let last=List.length scene.glyphs in
    let ops =
      if first=last then begin
        rollback_vector_text_group t vector_checkpoint;
        backgrounds @ objects
      end else backgrounds @ objects @
        [Glyphs {gstart=first;gend=last;gpaint=Solid;gcolor=fg;gcolor2=fg;
          ggradient=(0.,0.,0.,0.);gwide2=0;gopacity=1.}] @ decorations
    in
    Some ops

let text_ops ?ink_at ?positioned t id (r : Lui_scene.rect) fg s =
  let vector_checkpoint = begin_vector_text_group t in
  let scene = t.scene () in
  let scale = t.scale () in
  let store = t.store () in
  let tp = text_placement_of store id in
  let layout, x0, y0 = match positioned with
    | Some placement -> placement
    | None -> text_layout ~display_only:true t id r s in
  let w' = Float.max 0. (r.w -. ((tp.tp_pad_left +. tp.tp_pad_right) *. scale)) in
  let truncate =
    (* A single-line hint can exceed the width of a narrow sidebar.
       Preserve the full editing layout for typed and composing text. *)
    layout.lay_width *. scale > text_fit_width w'
    && (Lui_store.string_prop store id "text-overflow" = Some "ellipsis"
        || (Lui_store.kind store id = "search-field"
            && not (Option.exists ((<>) "") (Lui_store.string_prop store id "text"))
            && Lui_store.string_prop store id "placeholder" = Some s))
  in
  let gstart = List.length scene.glyphs in
  let draw_line (l : Lui_text.line) line_baseline =
    let baseline = Float.round (y0 +. line_baseline *. scale) in
    let lx =
      match tp.tp_align with
      | Lui_paint.Ta_start -> x0
      | Ta_center -> x0 +. Float.max 0. ((w' -. l.width *. scale) /. 2.)
      | Ta_end -> x0 +. Float.max 0. (w' -. l.width *. scale)
    in
    Array.iter
      (fun (run : Lui_text.run) -> if not run.rinline then begin
         emit_vector_text_run t ~scale ~line_x:lx ~baseline s run
           (fun cluster ->
             match ink_at with
             | Some color -> color cluster
             | None -> fg);
         let positions = Lui_text.subpixel_positions ~scale run.font in
         Array.iter
           (fun (g : Lui_text.glyph) ->
              let fg = match ink_at with
                | Some color -> color g.cluster
                | None -> fg
              in
              ignore
                (emit_glyph t scene ~positions ~scale
                   ~pen:(lx +. g.x *. scale)
                   ~baseline ~font:run.font ~gid:g.id ~g_y:g.y ~fg))
           run.glyphs
       end)
      l.runs
  in
  if truncate then
    Option.iter (fun line -> draw_line line layout.lay_lines.(0).ll_baseline)
      (Lui_text.truncate ~width:(w' /. scale) layout.lay_base s)
  else
    Array.iter (fun (l : Lui_text.line_layout) -> draw_line l.ll_line l.ll_baseline)
      layout.lay_lines;
  let gend = List.length scene.glyphs in
  if gend = gstart then begin
    rollback_vector_text_group t vector_checkpoint;
    []
  end else
    [ Glyphs
        { gstart; gend; gpaint = Solid;
          gcolor = fg; gcolor2 = fg; ggradient = (0., 0., 0., 0.);
          gwide2 = 0; gopacity = 1. } ]

(* ---- layout measure ---- *)

(* Kinds whose intrinsic size is their text; everything else falls
   back to the layout stub's fixed extents. *)
let textish = function
  | "text" | "heading" | "paragraph" | "label" | "kbd" | "link"
  | "button" | "toggle-button" | "text-field" | "secure-field"
  | "input" | "search-field" | "textarea" | "list-item" | "menu-item"
  | "select" | "combobox" | "checkbox" | "radio" | "switch" -> true
  | _ -> false

let pad_size store id ~scale (width, height) =
  let placement = with_code_gutter store id (Lui_paint.text_measure_placement_of store id) in
  ( width +. ((placement.tp_pad_left +. placement.tp_pad_right) *. scale),
    height +. ((placement.tp_pad_top +. placement.tp_pad_bottom) *. scale) )

let measure store id ~scale =
  if not (textish (Lui_store.kind store id)) then (0., 0.)
  else
    let text =
      match Lui_store.string_prop store id "text" with
      | Some s when s <> "" -> s
      | _ ->
        (match Lui_store.string_prop store id "placeholder" with
         | Some s -> s
         | None -> "")
    in
    if text = "" then (0., 0.)
    else
      let layout = Lui_text.layout ~caret_units:false ?line_height:(line_height_of store id) (font_of store id) text in
      let w,h=layout.lay_width,layout.lay_height in
      pad_size store id ~scale (w *. scale, h *. scale)

(* A lone text leaf can size the formula column after wrapping without
   reserving width that another inline item in the same row may need. *)
let rec fills_display_math_prose store id =
  match Option.bind (Lui_store.parent store id) (Lui_store.find_opt store) with
  | Some parent when Lui_store.node_child_count parent = 1 ->
      let parent = Lui_store.node_id parent in
      Lui_query.data_attr store parent Render_inline.display_math_prose_attr = Some "true"
      || fills_display_math_prose store parent
  | _ -> false

(* Device-pixel (w, h) of an arbitrary string in node [id]'s font —
   the caret offset and the composition overlay measure through this
   so they stay consistent with what [text_ops] paints. [width] is an
   offered wrap width in device px (0/non-finite = no wrap, the
   single-line measure the caret paths rely on). *)
let measure_text ?(width = 0.) t id s =
  let store = t.store () in
  let code = is_code_editor store id in
  if s = "" && not code then (0., 0.)
  else
    let scale = t.scale () in
    let width =
      if cached_white_space t store id = Some "nowrap"
         || nowrap_code_editor store id || wrap_disabled store id then 0.
      else if Float.is_finite width && width > 0. then width /. scale else 0.
    in
    let layout = layout_string t store id ~width ~display_only:true s in
    let w =
      if width > 0. && Array.length layout.lay_lines > 1
         && Lui_store.kind store id = "text" && not (String.contains s '\n')
         && fills_display_math_prose store id
      then width
      else layout.lay_width in
    (w *. scale, layout.lay_height *. scale)

let folded_text id source =
  match Logseq_codemirror.folding ~node:id source with
  | Some folded -> Native_code_folding.text folded
  | None -> source

(* Native input and paint use the same shaped text, including password masks. *)
let ordinary_input store id =
  Lui_store.is_editable_text_kind (Lui_store.kind store id)
  || Lui_store.kind store id = "combobox"

let active_input store ui id =
  id <> 0 && ordinary_input store id
  && Lui_window.Ui.focused ui = id
  && Lui_store.prop store id "enabled" <> Some (Lui_protocol.BoolValue false)
  && not (Lui_store.inert_in_chain store id)

type input_layout = {
  shaped : Lui_text.layout;
  origin_x : float;
  origin_y : float;
  inner : Lui_scene.rect;
  alignment : Lui_paint.text_align;
  to_shown : int -> int;
  from_shown : int -> int;
}

let input_layout ?folding ?(display_only = false) t id r text =
  let store = t.store () and scale = t.scale () in
  let secure = Lui_store.kind store id = "secure-field" in
  let shown, to_shown, from_shown =
    match folding with
    | Some folded ->
        Native_code_folding.text folded,
        Native_code_folding.to_display folded,
        Native_code_folding.to_source folded
    | None when secure ->
        Lui_paint.secure_mask text,
        Lui_paint.secure_masked_of_byte text,
        Lui_paint.secure_byte_of_masked text
    | None -> text, Fun.id, Fun.id
  in
  let shaped, origin_x, origin_y = text_layout ~display_only t id r shown in
  let p = text_placement_of store id in
  let inner =
    rect
      (r.x +. (p.tp_pad_left *. scale))
      (r.y +. (p.tp_pad_top *. scale))
      (Float.max 0. (r.w -. ((p.tp_pad_left +. p.tp_pad_right) *. scale)))
      (Float.max 0. (r.h -. ((p.tp_pad_top +. p.tp_pad_bottom) *. scale)))
  in
  {
    shaped;
    origin_x;
    origin_y;
    inner;
    alignment = p.tp_align;
    to_shown;
    from_shown;
  }

let input_line_offset g y scale =
  let lines = g.shaped.Lui_text.lay_lines in
  let rec find k =
    if k >= Array.length lines - 1 then max 0 k
    else if y < lines.(k + 1).Lui_text.ll_top then k
    else find (k + 1)
  in
  if Array.length lines = 0 then 0.
  else
    let width = lines.(find 0).Lui_text.ll_line.width *. scale in
    match g.alignment with
    | Lui_paint.Ta_start -> 0.
    | Ta_center -> Float.max 0. ((g.inner.w -. width) /. 2.)
    | Ta_end -> Float.max 0. (g.inner.w -. width)

let input_rect t g (r : Lui_text.rect) =
  let scale = t.scale () in
  rect
    (g.origin_x +. input_line_offset g r.ry scale +. (r.rx *. scale))
    (g.origin_y +. (r.ry *. scale))
    (r.rw *. scale) (r.rh *. scale)

let input_caret t g offset =
  input_rect t g (Lui_text.caret_rect g.shaped (g.to_shown offset))

let input_selection t g first last =
  List.map (input_rect t g)
    (Lui_text.selection_rects g.shaped (g.to_shown first, g.to_shown last))

let input_offset t id = if t.input_node = id then t.input_pan else 0.
let input_offset_y t id = if t.input_node = id then t.input_pan_y else 0.

let code_accessibility_bounds t id region ~clip ~text ~caret =
  let folding = Logseq_codemirror.folding ~node:id text in
  let layout = input_layout ?folding t id region text in
  let clip = rect_intersect clip layout.inner in
  if rect_empty clip then []
  else
    let scale = t.scale () and pan = input_offset t id in
    let bounds = ref [] in
    let add first last r =
      let visible = rect_intersect clip r in
      if not (rect_empty visible) then bounds := (first, last, visible) :: !bounds
    in
    Array.iter (fun (line : Lui_text.line_layout) ->
      let top = layout.origin_y +. line.ll_top *. scale in
      let height = line.ll_height *. scale in
      if top < clip.y +. clip.h && top +. height > clip.y then begin
        let left = layout.origin_x +. input_line_offset layout line.ll_top scale -. pan in
        Array.iter (fun (unit : Lui_text.cunit) ->
          let first = layout.from_shown unit.cs and last = layout.from_shown unit.ce in
          (* The ellipsis represents folded source, which has no drawn character bounds. *)
          if last - first = unit.ce - unit.cs
             && not (Option.exists (fun fold -> Native_code_folding.is_placeholder fold unit.cs) folding)
          then
            add first last (rect (left +. unit.cx0 *. scale) top
              ((unit.cx1 -. unit.cx0) *. scale) height))
          line.ll_units
      end)
      layout.shaped.lay_lines;
    let cursor = input_caret t layout caret in
    add caret caret { cursor with x = cursor.x -. pan; w = scale };
    !bounds

(* Newline selection boxes extend past the last glyph. A margin click
   still belongs to this row, even beyond the selection box. *)
let block_hit layout (x, y) =
  let offset = Lui_text.hit_test layout (x, y) in
  if offset = 0 || layout.lay_text.[offset - 1] <> '\n' then offset
  else match Array.find_opt (fun (line : Lui_text.line_layout) ->
    y < line.ll_top +. line.ll_height) layout.lay_lines with
    | Some line -> min offset line.ll_line.stop
    | None -> offset

let input_hit ?(hit = Lui_text.hit_test) ?(pan_y = 0.) t g ~pan ~x ~y =
  let scale = t.scale () in
  let y = (y -. g.origin_y +. pan_y) /. scale in
  let x = (x -. g.origin_x +. pan -. input_line_offset g y scale) /. scale in
  hit g.shaped (x, y)

let wrapped_title_text_hit t ~title ~title_rect ~rect_of ~node
    ~(rect : Lui_scene.rect) ~x ~y =
  let store = t.store () in
  let read_offset id attr = Option.bind (Lui_query.data_attr store id attr) int_of_string_opt in
  let source_byte node start offset =
    match read_offset node Render_inline.read_source_atomic_end_attr with
    | Some stop -> if offset = 0 then start else stop
    | None ->
        let delta = Option.bind (Lui_query.data_attr store node Render_inline.read_source_deltas_attr)
          (fun encoded ->
            String.split_on_char ',' encoded |> List.find_map (fun pair ->
              match String.split_on_char ':' pair with
              | [at; delta] when Option.exists (fun at -> at <= offset) (int_of_string_opt at) ->
                  int_of_string_opt delta
              | _ -> None)) in
        start + offset + Option.value delta ~default:0 in
  if not (is_title_flow store title) then None
  else
    let atomic_leading root (bounds : Lui_scene.rect) =
      let left_half = x < bounds.x +. bounds.w /. 2. in
      let scale = t.scale () in
      let first_top = ref infinity and last_bottom = ref neg_infinity in
      let hit_row = ref None in
      let painted_top_at_hit = ref infinity and painted_bottom_at_hit = ref neg_infinity in
      let rec has_visible_text text offset stop =
        offset < stop &&
        let decoded = String.get_utf_8_uchar text offset in
        not (Uucp.White.is_white_space (Uchar.utf_decode_uchar decoded))
        || has_visible_text text (offset + Uchar.utf_decode_length decoded) stop
      in
      let add_row id ~visible top bottom =
        if id = node && !hit_row = None && y < bottom then
          hit_row := Some (top, bottom);
        if visible then begin
          first_top := min !first_top top;
          last_bottom := max !last_bottom bottom;
          if top <= y && y < bottom then begin
            painted_top_at_hit := min !painted_top_at_hit top;
            painted_bottom_at_hit := max !painted_bottom_at_hit bottom
          end
        end
      in
      (* Images also occupy a painted row. Empty text rows only extend
         the layout and do not contribute to the visible midpoint. *)
      Lui_store.iter_preorder ~root store (fun id ->
        match (if id = node then Some rect else rect_of id) with
        | Some (box : Lui_scene.rect) when box.w > 0. && box.h > 0. ->
            if Lui_store.kind store id = "image" then
              add_row id ~visible:true box.y (box.y +. box.h)
            else begin
              match Lui_store.string_prop store id "text" with
              | Some text when text <> "" ->
                  let layout, _, origin_y = text_layout t id box text in
                  Array.iter (fun (line : Lui_text.line_layout) ->
                    let top = origin_y +. line.ll_top *. scale in
                    let bottom = top +. line.ll_height *. scale in
                    let shaped = line.ll_line in
                    let visible = shaped.width > 0.
                      && has_visible_text layout.lay_text shaped.start shaped.stop in
                    add_row id ~visible top bottom)
                    layout.lay_lines
              | _ -> ()
            end
        | _ -> ());
      (* Neighbors of different heights on the same scanline share its
         painted extent, so a rightward click cannot go back to the start.
         Text rows below the midpoint keep their own shaped bounds; merging
         them with a taller adjacent image would move late caption rows back
         across the midpoint. *)
      let shared_row =
        if !painted_top_at_hit < !painted_bottom_at_hit then
          Some (!painted_top_at_hit, !painted_bottom_at_hit)
        else !hit_row
      in
      let row =
        match !hit_row with
        | Some (_, bottom)
          when Lui_store.kind store node = "text" && !first_top < !last_bottom ->
            let middle_y = (!first_top +. !last_bottom) /. 2. in
            if middle_y >= bottom then shared_row else !hit_row
        | _ -> shared_row
      in
      match row with
      | Some (top, bottom) when !first_top < !last_bottom ->
          let middle_y = (!first_top +. !last_bottom) /. 2. in
          middle_y >= bottom || (middle_y > top && left_half)
      | _ -> left_half
    in
    (* Rendered Hiccup can put the pointer target below the source-tagged
       element. Treat that element's bounds as one atomic source token. *)
    let rec atomic_element_hit id =
      if id = title then None
      else
        match read_offset id Render_inline.read_source_start_attr,
              read_offset id Render_inline.read_source_atomic_end_attr with
        | Some start, Some stop ->
            Option.bind (rect_of id) (fun (r : Lui_scene.rect) ->
              if x < r.x || x >= r.x +. r.w || y < r.y || y >= r.y +. r.h then None
              else Some (if atomic_leading id r then start else stop))
        | _ -> Option.bind (Lui_store.parent store id) atomic_element_hit in
    let explicit_rows =
      match Lui_store.child_ids store title with
      | [column] when Lui_store.kind store column = "column" ->
          List.filter_map (fun row ->
            Option.map (fun stop -> row, stop)
              (read_offset row Render_inline.read_source_row_end_attr))
            (Lui_store.child_ids store column)
      | _ -> []
    in
    (* The explicit row can stretch past its content so a blank click may
       target the row or title container instead of a source-tagged leaf. *)
    let rtl_margin_hit (node, rect, text, siblings) =
      Option.bind (read_offset node Render_inline.read_source_start_attr) (fun start ->
        let layout = input_layout t node rect text in
        let scale = t.scale () in
        let local_y = (y -. layout.origin_y) /. scale in
        if local_y < 0. || List.exists (fun (r : Lui_scene.rect) ->
             y >= r.y && y < r.y +. r.h && x < r.x +. r.w) siblings
        then None
        else
          let line = Array.find_opt (fun (line : Lui_text.line_layout) ->
            local_y < line.ll_top +. line.ll_height) layout.shaped.lay_lines in
          Option.bind line (fun line ->
            let right = layout.origin_x +. input_line_offset layout local_y scale
                        +. line.ll_line.width *. scale in
            if x >= right then Some (source_byte node start (input_hit ~hit:block_hit t layout ~pan:0. ~x ~y))
            else None))
    in
    (* A wrapped run's bounds overlap neighboring runs. Hit the painted
       line and map its byte offset back through the run's source range. *)
    let flow_hit ?stop (body, (layout : Lui_text.layout), (bounds : Lui_scene.rect)) =
      let scale = t.scale () in
      let px = (x -. bounds.x) /. scale and py = (y -. bounds.y) /. scale in
      let offset = Lui_text.hit_test layout (px, py) in
      let past_end =
        offset = String.length layout.lay_text && Array.length layout.lay_lines > 0
        && let last = layout.lay_lines.(Array.length layout.lay_lines - 1) in
           py >= last.ll_top && px >= last.ll_line.width in
      if Option.is_some stop && past_end then stop
      else
        let source_at id first =
          Option.map (fun start -> source_byte id start (offset - first))
            (read_offset id Render_inline.read_source_start_attr) in
        match Hashtbl.find_opt body.flow_range_table node with
        | Some range when range.content_lo <= offset && offset <= range.content_hi ->
            source_at node range.content_lo
        | _ ->
            (* A margin hit targets the row. Its visual edge can be the
               logical start of a right-to-left run. *)
            Array.find_map (fun piece ->
              if piece.piece_lo <= offset && offset < piece.piece_hi then
                source_at piece.piece_node piece.piece_lo
              else None) body.flow_pieces
    in
    let row_hit = List.find_map (fun (row, stop) ->
      match rect_of row with
      | Some (r : Lui_scene.rect) when y >= r.y && y < r.y +. r.h ->
          (match shaped_flow_in_rect t row r with
           | Some flow -> flow_hit ~stop flow
           | None ->
               match final_inline_row t store ~rect_of ~explicit:true row r with
               | Ok edge when Option.exists (trailing_row_hit ~x ~y) edge -> Some stop
               | Ok _ -> None
               | Error rtl -> rtl_margin_hit rtl)
      | _ -> None) explicit_rows in
    match row_hit with
    | Some _ -> row_hit
    | None ->
        match read_offset node Render_inline.read_source_start_attr,
              Lui_store.string_prop store node "text" with
        | Some start, Some text when text <> "" ->
            (match shaped_flow_in_rect t title title_rect with
             | Some flow -> flow_hit flow
             | None ->
              let layout = input_layout t node rect text in
              let scale = t.scale () in
              let implicit_row = explicit_rows = [] in
              (* Explicit rows can stretch a text box past its shaped lines.
                 The text hit test uses the nearest line in that space. *)
              if x < rect.x || x >= rect.x +. rect.w
                 || y < rect.y || y >= rect.y +. rect.h
                 || (implicit_row && (y < layout.origin_y
                     || y >= layout.origin_y +. layout.shaped.lay_height *. scale))
              then None
              (* A one-line run can follow a soft wrap or an explicit break. *)
              else if Array.length layout.shaped.lay_lines < 2 && implicit_row
                      && Option.is_none (wrapped_title_final_row t title title_rect ~rect_of)
              then None
              else Some (source_byte node start (input_hit ~hit:block_hit t layout ~pan:0. ~x ~y)))
        | _ -> atomic_element_hit node

let bind_input t ui =
  Lui_window.Ui.set_measure ui (fun store id text ->
      let text =
        if Lui_store.kind store id = "secure-field" then
          Lui_paint.secure_mask text
        else folded_text id text
      in
      measure_text t id text);
  Lui_window.Ui.set_caret_ops ui (fun _store id text ~lw ~lh ->
      let folding = Logseq_codemirror.folding ~node:id text in
      let g = input_layout ?folding t id (rect 0. 0. lw lh) text in
      let map move offset = g.from_shown (move g.shaped (g.to_shown offset)) in
      {
        Lui_window.Ui.c_before = map Lui_text.caret_before;
        c_after = map Lui_text.caret_after;
        c_up = map Lui_text.caret_up;
        c_down = map Lui_text.caret_down;
        c_rect =
          (fun offset ->
            let r = input_caret t g offset in
            (r.x -. input_offset t id, r.y -. input_offset_y t id, r.h));
      });
  Lui_window.Ui.set_hit_text ui (fun _store id text ~lx ~ly ~lw ~lh ->
      let folding = Logseq_codemirror.folding ~node:id text in
      let g = input_layout ?folding t id (rect 0. 0. lw lh) text in
      g.from_shown (input_hit ~pan_y:(input_offset_y t id) t g ~pan:(input_offset t id) ~x:lx ~y:ly))

let fold_placeholder_at t ~ui id region ~x ~y =
  let active = active_input (t.store ()) ui id in
  if active && Lui_window.Ui.marked ui <> "" then None
  else
    Option.bind (Logseq_codemirror.projected_text id) (fun source ->
      Option.bind (Logseq_codemirror.folding ~node:id source) (fun folded ->
        let g = input_layout ~folding:folded t id region source in
        if not (rect_contains g.inner x y) then None
        else
          let pan = if active then input_offset t id else 0. in
          let offset = input_hit t g ~pan ~x ~y in
          let shown = Native_code_folding.text folded in
          (* A caret hit can land at either end of the ellipsis. Confirm
             the point lies within the glyph, including on wrapped lines. *)
          List.find_map (fun byte ->
            match Native_code_folding.placeholder_range folded byte with
            | Some (first, last) as range
              when List.exists (fun r -> rect_contains r (x +. pan) y)
                     (input_selection t g first last) -> range
            | _ -> None)
            [offset; Lui_query.utf8_prev shown offset]))

let tick_input t ui ~now =
  let id = Lui_window.Ui.focused ui in
  if not (active_input (t.store ()) ui id) then begin
    let old = t.input_node in
    demote_editing_input t old;
    t.input_node <- 0;
    t.input_next <- None;
    t.input_visible <- false;
    t.input_text <- "";
    t.input_ime <- Lui_ime.initial;
    t.input_pan <- 0.;
    t.input_pan_y <- 0.;
    if old = 0 then None else Some old
  end
  else
    let session, _, _ = Lui_window.Ui.text_revisions ui in
    let caret = Lui_window.Ui.caret ui
    and anchor = Lui_window.Ui.sel_anchor ui
    and text = Lui_window.Ui.shadow ui
    and ime = Lui_window.Ui.ime ui in
    let marked = ime.Lui_ime.marked_text in
    let composition_changed =
      marked != t.input_ime.marked_text
      || ime.cursor <> t.input_ime.cursor
      || ime.sel_len <> t.input_ime.sel_len
      || ime.active <> t.input_ime.active
    in
    if
      id <> t.input_node || session <> t.input_session || caret <> t.input_caret
      || anchor <> t.input_anchor || text != t.input_text || composition_changed
    then begin
      let previous_input = t.input_node in
      if id <> previous_input then
        demote_editing_input t previous_input;
      if id <> previous_input || session <> t.input_session then (
        t.input_pan <- 0.;
        t.input_pan_y <- 0.);
      t.input_node <- id;
      t.input_session <- session;
      t.input_caret <- caret;
      t.input_anchor <- anchor;
      t.input_text <- text;
      t.input_ime <- ime;
      t.input_visible <- caret = anchor || marked <> "";
      t.input_next <-
        (if caret = anchor && marked = "" then Some (now +. 0.5) else None);
      Some id
    end
    else
      match t.input_next with
      | Some next when now >= next ->
          let periods = 1 + int_of_float (floor ((now -. next) /. 0.5)) in
          if periods mod 2 = 1 then t.input_visible <- not t.input_visible;
          t.input_next <- Some (next +. (float periods *. 0.5));
          Some id
      | _ -> None

let input_deadline t = t.input_next

let cursor_bytes text count =
  let cursor = Result.get_ok (Moji.offset_of_int Scalars (max 0 count)) in
  match Moji.convert ~src:Scalars ~dst:Bytes text cursor with
  | Ok offset -> Moji.offset_to_int offset
  | Error Out_of_bounds -> Moji.length_to_int (Moji.measure Bytes text)
  | Error _ -> assert false

let utf8_cursor text count =
  cursor_bytes (Result.get_ok (Moji.Utf8.of_string text)) count

type composition = {
  source : string;
  start : int;
  source_end : int;
  display_end : int;
}

let input_display ui id =
  let text = Lui_window.Ui.shadow ui in
  let folding = Logseq_codemirror.folding ~node:id text in
  let caret = Lui_window.Ui.caret ui and anchor = Lui_window.Ui.sel_anchor ui in
  let first = min caret anchor and last = max caret anchor in
  let marked = Lui_window.Ui.marked ui in
  if marked = "" then (text, caret, first, last, None, folding)
  else
    let display =
      String.sub text 0 first ^ marked
      ^ String.sub text last (String.length text - last)
    in
    let ime = Lui_window.Ui.ime ui in
    let marked_text = Result.get_ok (Moji.Utf8.of_string marked) in
    let offset = first + cursor_bytes marked_text ime.Lui_ime.cursor in
    let stop = first + cursor_bytes marked_text (ime.cursor + ime.sel_len) in
    let inserted = String.length marked in
    let folding = Option.bind folding (fun folded ->
      Native_code_folding.compose folded display ~first ~last ~inserted) in
    let composition =
      { source = text; start = first; source_end = last; display_end = first + inserted }
    in
    (display, offset, offset, stop, Some composition, folding)

let pan_input t id g (caret : Lui_scene.rect) =
  let scale = t.scale () in
  let store = t.store () in
  let multiline = Lui_store.kind store id = "textarea" && not (is_code_editor store id) in
  let reveal ~maximum ~current ~origin ~extent ~start ~size =
    let current = Float.min maximum current in
    let offset =
      if start -. current < origin then start -. origin
      else if start +. size -. current > origin +. extent then
        start +. size -. origin -. extent
      else current
    in
    Float.max 0. (Float.min maximum offset)
  in
  if multiline then (
    t.input_pan <- 0.;
    t.input_pan_y <- reveal
      ~maximum:(Float.max 0. (g.shaped.lay_height *. scale -. g.inner.h))
      ~current:t.input_pan_y ~origin:g.inner.y ~extent:g.inner.h
      ~start:caret.y ~size:caret.h)
  else
    t.input_pan <- reveal
      ~maximum:(Float.max 0. ((g.shaped.lay_width +. 1.) *. scale -. g.inner.w))
      ~current:t.input_pan ~origin:g.inner.x ~extent:g.inner.w
      ~start:caret.x ~size:scale

let input_caret_rect t ui id r =
  let text, offset, _, _, _, folding = input_display ui id in
  let g = input_layout ?folding t id r text in
  let caret = input_caret t g offset in
  pan_input t id g caret;
  { caret with x = caret.x -. t.input_pan; y = caret.y -. t.input_pan_y; w = t.scale () }

let input_fill color region =
  Fill
    {
      frect = region;
      fradii = (0., 0., 0., 0.);
      fcontinuous = false;
      fcolor = color;
      fpaint = Solid;
      fcolor2 = color;
      fgradient = (0., 0., 0., 0.);
      fborder = (0., 0., 0., 0.);
      fborder_color = Lui_scene.color 0 0 0 0;
      fdashed = false;
      fwide = 0;
      fopacity = 1.;
    }

(* The displayed title can be a single shaped paragraph or independent
   styled runs. Keep offsets in visual text, never in Markdown source. *)
type read_run = { node : int; start : int; displayed : string }
type read_selection = { runs : read_run list; anchor : int; head : int }

let read_nodes selection f = List.iter (fun run -> f run.node) selection.runs

let read_geometry t box run =
  let store = t.store () in
  if not (Lui_store.mem store run.node) || rect_empty box then None
  else
    let g = input_layout t run.node box (Lui_query.text_of store run.node) in
    if g.shaped.lay_text = run.displayed then Some g else None

let read_hit t rect_of runs ~x ~y =
  let distance run =
    let r = rect_of run.node in
    let dx = max 0. (max (r.x -. x) (x -. r.x -. r.w))
    and dy = max 0. (max (r.y -. y) (y -. r.y -. r.h)) in
    dy, dx
  in
  match runs with
  | [] -> None
  | first :: rest ->
      let run = List.fold_left (fun best run ->
        if distance run < distance best then run else best) first rest in
      Option.map (fun g -> run.start + input_hit t g ~pan:0. ~x ~y)
        (read_geometry t (rect_of run.node) run)

let read_press t root rect_of ~x ~y =
  let store = t.store () in
  let runs = ref [] and offset = ref 0 in
  let rec visit node =
    let box = rect_of node in
    if not (rect_empty box) && Lui_store.string_prop store node "display" <> Some "none" then
      match flow_surface t node box, Lui_query.text_of store node with
      | None, "" -> List.iter visit (Lui_store.child_ids store node)
      | flow, text ->
          let displayed = match flow with
            | Some surface -> surface.surface_layout.lay_text
            | None -> text in
          runs := {node; start = !offset; displayed} :: !runs;
          offset := !offset + String.length displayed
  in
  visit root;
  let runs = List.rev !runs in
  Option.map (fun anchor -> {runs; anchor; head = anchor}) (read_hit t rect_of runs ~x ~y)

let read_move t rect_of selection ~x ~y =
  Option.map (fun head -> {selection with head}) (read_hit t rect_of selection.runs ~x ~y)

let read_select_all selection =
  let head = List.fold_left (fun _ run -> run.start + String.length run.displayed) 0 selection.runs in
  {selection with anchor = 0; head}

let read_range selection run =
  let first = max 0 (min selection.anchor selection.head - run.start)
  and last = min (String.length run.displayed) (max selection.anchor selection.head - run.start) in
  if first < last then Some (first, last) else None

(* Only flow pieces carry content. Gaps contain synthetic padding and
   word joiners, which must stay out of the clipboard. *)
let append_read_text t buffer run first last =
  match flow_body t run.node with
  | None -> Buffer.add_substring buffer run.displayed first (last - first)
  | Some body ->
      Array.iter (fun piece ->
        let lo = max first piece.piece_lo and hi = min last piece.piece_hi in
        if lo < hi then
          if List.exists (fun obj -> obj.range_node = piece.piece_node) body.flow_objects
          then Buffer.add_string buffer (Lui_query.text_of (t.store ()) piece.piece_node)
          else Buffer.add_substring buffer run.displayed lo (hi - lo))
        body.flow_pieces

let read_text ?at ?(copy = false) t rect_of selection =
  let store = t.store () in
  let rec source_of node =
    match Lui_query.data_attr store node "data-block-title" with
    | Some source -> Some source
    | None -> Option.bind (Lui_store.parent store node) source_of
  in
  let before = Buffer.create 64 and selected = Buffer.create 64 and after = Buffer.create 64 in
  let hit = ref (Option.is_none at) in
  let valid = List.for_all (fun run ->
    let len = String.length run.displayed in
    if not (Lui_store.mem store run.node) then false
    else match read_range selection run with
    | None when not copy -> true
    | None ->
        let outside = if run.start < min selection.anchor selection.head then before else after in
        append_read_text t outside run 0 len;
        true
    | Some (first, last) ->
        match read_geometry t (rect_of run.node) run with
        | None -> false
        | Some g ->
            Option.iter (fun (x,y) ->
              if List.exists (fun r -> rect_contains r x y) (input_selection t g first last)
              then hit := true) at;
            if copy && first > 0 then append_read_text t before run 0 first;
            append_read_text t selected run first last;
            if copy && last < len then append_read_text t after run last len;
            true) selection.runs in
  if not (valid && !hit) || Buffer.length selected = 0 then None
  else
    let selected = Buffer.contents selected in
    if not copy then Some selected else
    match source_of (List.hd selection.runs).node with
    | None -> Some selected
    | Some source -> Some (Edit_runs.rendered_copy ~source ~selected
        ~before:(Buffer.contents before) ~after:(Buffer.contents after))

let read_highlight t node box selection =
  let regions =
    let ( let* ) = Option.bind in
    let* run = List.find_opt (fun run -> run.node = node) selection.runs in
    let* first, last = read_range selection run in
    let* g = read_geometry t box run in
    Some (input_selection t g first last)
  in
  match regions with
  | None -> []
  | Some rects ->
      let color = Option.get (Theme_vars.color_of "var(--ls-selection-background-color)") in
      List.map (input_fill color) rects

let code_ink_token variable solarized =
  if !Theme_vars.code_uses_radix then "var(" ^ variable ^ ", " ^ solarized ^ ")"
  else solarized

let code_color style =
  let ink variable solarized = Some (code_ink_token variable solarized) in
  match style with
  | "header" -> ink "--lx-gray-11" "#586e75"
  | "keyword" | "bracket" -> ink "--rx-orange-11" "#cb4b16"
  | "atom" | "number" | "builtin" -> ink "--rx-pink-11" "#d33682"
  | "def" | "property" | "attribute" -> ink "--rx-sky-11" "#2aa198"
  | "variable" -> ink "--lx-gray-12" "#839496"
  | "variable-2" | "string-2" | "qualifier" -> ink "--rx-yellow-11" "#b58900"
  | "variable-3" | "type" | "operator" | "special" ->
      ink "--rx-purple-11" "#6c71c4"
  | "comment" | "error" | "invalidchar" -> ink "--lx-gray-10" "#586e75"
  | "quote" | "tag" | "link" -> ink "--lx-gray-10" "#93a1a1"
  | "string" | "meta" -> ink "--rx-grass-11" "#859900"
  | _ -> None

let code_ink ?composition ~color_of ~node ~foreground ~folding text =
  let source = match composition with Some edit -> edit.source | None -> text in
  let spans = Logseq_codemirror.highlighting ~node source in
  let bracket_ink =
    Logseq_codemirror.bracket_marks ~node source
    |> List.filter_map (fun (first, last, matched) ->
         (* CodeMirror's core bracket selectors override both themes. *)
         let token = if matched then "#00bb00" else "#aa2222" in
         Option.map (fun color ->
           (Lui_text.byte_of_utf16 source first, Lui_text.byte_of_utf16 source last, color))
           (color_of token))
  in
  if Array.length spans = 0 && Option.is_none folding && bracket_ink = [] then None
  else
    let colors = Hashtbl.create 16 in
    let colored =
      Array.map (fun (span : Native_code_backend.highlight_span) ->
        let color =
          match Hashtbl.find_opt colors span.style with
          | Some color -> color
          | None ->
              let color =
                String.split_on_char ' ' span.style
                |> List.fold_left (fun color name ->
                     match Option.bind (code_color name) color_of with
                     | Some color -> color
                     | None -> color) foreground
              in
              Hashtbl.add colors span.style color;
              color
        in
        span, color) spans
    in
    let rec at byte lo hi =
      if lo >= hi then foreground
      else
        let mid = lo + ((hi - lo) / 2) in
        let (span : Native_code_backend.highlight_span), color = colored.(mid) in
        if byte < span.first then at byte lo mid
        else if byte >= span.last then at byte (mid + 1) hi
        else color
    in
    let source_ink byte =
      match List.find_map (fun (first, last, color) ->
        if first <= byte && byte < last then Some color else None) bracket_ink with
      | Some color -> color
      | None -> at byte 0 (Array.length colored)
    in
    (* The syntax tree still describes the committed text. Map the visible
       suffix back to it and let the IME underline mark provisional text. *)
    let display_ink byte =
      match composition with
      | Some edit when byte >= edit.display_end ->
          source_ink (byte - edit.display_end + edit.source_end)
      | Some edit when byte >= edit.start -> foreground
      | _ -> source_ink byte
    in
    let placeholder = Option.value ~default:foreground
      (color_of "var(--lx-gray-11, #586e75)") in
    Some (fun byte ->
      match folding with
      | Some folded when Native_code_folding.is_placeholder folded byte -> placeholder
      | Some folded -> display_ink (Native_code_folding.to_source folded byte)
      | None -> display_ink byte)

let gutter_ops t ~color_of ~foreground ~folding region g source =
  let scene = t.scene () and scale = t.scale () in
  (* Match CodeMirror's Solarized and lsradix line-number gutters. *)
  let face_token, ink_token =
    match !Theme_vars.code_uses_radix, !Theme_vars.mode with
    | false, Lui_theme.Light -> "#eee8d5", "#839496"
    | false, Lui_theme.Dark -> "#073642", "#586e75"
    | true, Lui_theme.Light ->
        "var(--lx-gray-03, hsl(var(--secondary)))", "var(--lx-gray-09, #839496)"
    | true, Lui_theme.Dark ->
        "var(--lx-gray-03, hsl(var(--secondary)))", "var(--lx-gray-09, #586e75)"
  in
  let face = Option.value ~default:(color 232 233 235 255) (color_of face_token) in
  let ink = Option.value ~default:foreground (color_of ink_token) in
  let right = g.inner.x -. (5. *. scale) in
  let gutter = rect (region.x +. scale) (region.y +. scale)
      (max 0. (right -. region.x -. scale)) (max 0. (region.h -. (2. *. scale))) in
  if rect_empty gutter then []
  else
    let gstart = List.length scene.glyphs in
    let displayed = g.shaped.lay_text in
    let number = ref 0 and source_byte = ref 0 in
    Array.iter (fun (line : Lui_text.line_layout) ->
      let start = line.ll_line.start in
      if start = 0 || (start <= String.length displayed && displayed.[start - 1] = '\n') then begin
        (match folding with
         | None -> incr number
         | Some folded ->
             if start = 0 then incr number;
             let stop = Native_code_folding.to_source folded start in
             while !source_byte < stop do
               if source.[!source_byte] = '\n' then incr number;
               incr source_byte
             done);
        (* Retained paint can be translated by a later scroll. Its ancestor
           clip determines visibility when the scene is rendered. *)
        let baseline = Float.round (g.origin_y +. line.ll_baseline *. scale) in
        Array.iter (fun (digits : Lui_text.line) ->
          let x = right -. ((5. +. digits.width) *. scale) in
          Array.iter (fun (run : Lui_text.run) ->
            let positions = Lui_text.subpixel_positions ~scale run.font in
            Array.iter (fun (glyph : Lui_text.glyph) ->
              ignore (emit_glyph t scene ~positions ~scale
                ~pen:(x +. glyph.x *. scale) ~baseline ~font:run.font
                ~gid:glyph.id ~g_y:glyph.y ~fg:ink)) run.glyphs)
            digits.runs)
          (Lui_text.shape g.shaped.lay_base (string_of_int !number))
      end) g.shaped.lay_lines;
    let gend = List.length scene.glyphs in
    [ input_fill face gutter;
      Glyphs { gstart; gend; gpaint = Solid; gcolor = ink; gcolor2 = ink;
               ggradient = (0., 0., 0., 0.); gwide2 = 0; gopacity = 1. } ]

let control_text_ops t ~ui ~color_of id region foreground text =
  let store = t.store () in
  let code = is_code_editor store id in
  let paint_text ?composition ?folding ?positioned region text =
    let ink_at = if code then code_ink ?composition ~color_of ~node:id ~foreground ~folding text
      else None in
    let shown = match folding with
      | None -> text
      | Some folded -> Native_code_folding.text folded in
    text_ops ?ink_at ?positioned t id region foreground shown
  in
  let paint_gutter ~folding layout source =
    if code then gutter_ops t ~color_of ~foreground ~folding region layout source else []
  in
  if not (active_input store ui id) then
    if not code then
      if Lui_store.kind store id = "textarea" then
        let inner = Lui_paint.text_flow_content_rect ~scale:(t.scale ()) store id region in
        Push_clip {crect = inner; cradii = (0., 0., 0., 0.); ccontinuous = false}
        :: (paint_text region text @ [Pop_clip])
      else paint_text region text
    else
        let text = Option.value ~default:text (Logseq_codemirror.projected_text id) in
        let folding = Logseq_codemirror.folding ~node:id text in
        let layout = input_layout ?folding ~display_only:true t id region text in
        let positioned = layout.shaped, layout.origin_x, layout.origin_y in
        let gutter = paint_gutter ~folding layout text in
        gutter @ (Push_clip
          { crect = layout.inner; cradii = (0., 0., 0., 0.); ccontinuous = false }
          :: (paint_text ?folding ~positioned region text @ [ Pop_clip ]))
  else
    let hooks =
      {
        Lui_paint.default_hooks with
        color_of;
        state_of = Lui_window.Ui.state_of ui store;
      }
    in
    let caret_color =
      match Lui_paint.declared_foreground hooks store id with
      | Some color -> color
      | None -> Option.get (color_of "foreground")
    in
    let display, offset, first, last, composition, folding = input_display ui id in
    let g = input_layout ?folding t id region display in
    let caret = input_caret t g offset in
    pan_input t id g caret;
    let shift (r : Lui_scene.rect) =
      { r with x = r.x -. t.input_pan; y = r.y -. t.input_pan_y } in
    let clip =
      if code then g.inner
      else rect_intersect g.inner
        (rect 0. 0. (float (t.scene ()).width) (float (t.scene ()).height))
    in
    let selected_regions =
      List.filter_map
        (fun r ->
          let r = rect_intersect (shift r) clip in
          if rect_empty r then None else Some r)
        (input_selection t g first last)
    in
    (* Match the search-specific ::selection rule in lui-overlay.css. *)
    let cmdk_search = Lui_store.string_prop store id "style-class"
      = Some "cp__cmdk-search-input" in
    let selected =
      match selected_regions with
      | [] -> []
      | _ ->
          let token =
            if cmdk_search then
              "var(--lx-gray-06, var(--ls-tertiary-background-color, rgb(255 255 255 / 0.16)))"
            else if not code then "var(--ls-selection-background-color)"
            else
              (* Match the web editor's Solarized and lsradix selections. *)
              match !Theme_vars.code_uses_radix, !Theme_vars.mode with
              | false, Lui_theme.Light -> "#eee8d5"
              | false, Lui_theme.Dark -> "#073642"
              | true, Lui_theme.Light -> "var(--lx-gray-06, #eee8d5)"
              | true, Lui_theme.Dark -> "var(--lx-gray-06, rgb(4 38 47 / 99%))"
          in
          List.map (input_fill (Option.get (color_of token))) selected_regions
    in
    let ink =
      if code then display
      else if display = "" && composition = None then text
      else if Lui_store.kind (t.store ()) id = "secure-field" then
        Lui_paint.secure_mask display
      else display
    in
    let gutter = paint_gutter ~folding g display in
    let glyphs =
      if ink = display then
        paint_text ?composition ?folding
          ~positioned:(g.shaped, g.origin_x -. t.input_pan, g.origin_y -. t.input_pan_y)
          (shift region) ink
      else paint_text ?composition ?folding (shift region) ink
    in
    let selection_ink =
      if code || selected_regions = [] then []
      else
        let token =
          if cmdk_search then "var(--lx-gray-12, var(--ls-primary-text-color))"
          else "var(--ls-primary-text-color)"
        in
        let foreground = Option.get (color_of token) in
        (* Reuse glyph masks with constant selection ink. Clipping preserves
           partial ligatures and bidi gaps without reshaping the selected text. *)
        let selected_glyphs =
          List.map
            (function
              | Glyphs op ->
                  Glyphs
                    {
                      op with
                      gpaint = Linear;
                      gcolor = foreground;
                      gcolor2 = foreground;
                      ggradient = (0., 0., 1., 0.);
                    }
              | op -> op)
            glyphs
        in
        List.concat_map
          (fun region ->
            Push_clip
              { crect = region; cradii = (0., 0., 0., 0.); ccontinuous = false }
            :: (selected_glyphs @ [ Pop_clip ]))
          selected_regions
    in
    let underline =
      match composition with
      | None -> []
      | Some edit ->
          List.map
            (fun r ->
              let r = shift r in
              input_fill caret_color
                (rect r.x (r.y +. r.h -. t.scale ()) r.w (t.scale ())))
            (input_selection t g edit.start edit.display_end)
    in
    let cursor =
      if t.input_visible && first = last then
        [ input_fill caret_color { (shift caret) with w = t.scale () } ]
      else []
    in
    let active_line =
      if code && first = last && Logseq_codemirror.has_focus ~node:id then
        let ink =
          if !Theme_vars.mode = Lui_theme.Dark then color 255 255 255 15
          else color 0 0 0 15
        in
        [input_fill ink (rect g.inner.x caret.y g.inner.w caret.h)]
      else []
    in
    gutter @ (Push_clip
      { crect = g.inner; cradii = (0., 0., 0., 0.); ccontinuous = false }
      :: (active_line @ selected @ glyphs @ selection_ink @ underline @ cursor @ [ Pop_clip ]))
